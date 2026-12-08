// screen: one Mac virtual screen streamed to one PC monitor. Video while it
// moves, the exact pixels once it holds still.
//
// A virtual display (Apple's private CGVirtualDisplay, the API BetterDisplay
// uses), captured with ScreenCaptureKit and served to one TCP client over one
// connection (common/proto.h):
//   - hardware HEVC of every change, so motion arrives in ~15 ms;
//   - the exact pixels of each 64x64 tile once it has stopped changing for
//     100 ms, lossless (common/tilecodec.h), which the PC lays over the video.
// Video alone can't be exact: every encoder this Mac has stores color at a
// quarter of the resolution (4:2:0), which dulls small colored marks and
// fringes text. The PC sends its mouse and keyboard back on the same
// connection; one input state (input.m) serves every screen.
//
// With an interface scale (ui 125), macOS lays the desktop out at w/1.25 x
// h/1.25 points, renders it Retina-style at twice that, and capture scales it
// to the stream size, which also smooths text (1x text has hard, thin edges).
#import "screen.h"
#import <CoreMedia/CoreMedia.h>
#import <QuartzCore/QuartzCore.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <VideoToolbox/VideoToolbox.h>
#import <arpa/inet.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <stdatomic.h>
#import <sys/socket.h>
#import <sys/uio.h>
#import "../common/auth.h"
#import "../common/proto.h"
#import "../common/tilecodec.h"
#import "input.h"
#import "testsrc.h"

@interface CGVirtualDisplayDescriptor : NSObject
@property(retain, nonatomic) NSString *name;
@property(nonatomic) unsigned int maxPixelsHigh;
@property(nonatomic) unsigned int maxPixelsWide;
@property(nonatomic) CGSize sizeInMillimeters;
@property(nonatomic) unsigned int serialNum;
@property(nonatomic) unsigned int productID;
@property(nonatomic) unsigned int vendorID;
@property(nonatomic) CGPoint redPrimary;
@property(nonatomic) CGPoint greenPrimary;
@property(nonatomic) CGPoint bluePrimary;
@property(nonatomic) CGPoint whitePoint;
@property(copy, nonatomic) void (^terminationHandler)(id, id);
- (void)setDispatchQueue:(dispatch_queue_t)q;
@end
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)w height:(unsigned int)h refreshRate:(double)r;
@end
@interface CGVirtualDisplaySettings : NSObject
@property(retain, nonatomic) NSArray *modes;
@property(nonatomic) unsigned int hiDPI;
@end
@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)d;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)s;
@property(readonly, nonatomic) unsigned int displayID;
@end

// A tile is sent exactly once it has held still this long: shorter wastes the
// link on content that is still moving, longer leaves video on screen longer.
static const uint64_t kSettleNs = 100 * NSEC_PER_MSEC;
// Tiles go out only while less than this sits unsent in a socket, so a video
// frame never queues behind more than ~2 ms of tiles on gigabit.
static const int kMaxUnsent = 256 << 10;
// Frames each screen may have inside the encoder at once. The Mac has one
// hardware encoder for every screen, good for ~340 megapixels a second in
// low-latency mode (12/07 probes: 7 ms a 1080p frame, 15 ms a 3440x1440 one,
// ~3 ms per megapixel; the speed-over-quality flag changed nothing). All three
// screens changing at 60 Hz ask for ~640, so frames queued: 104 ms uncapped,
// 53 ms at two in flight, 30 ms at one, the same ~22 fps each either way. One
// screen alone keeps 60 fps and 15 ms at one in flight. A busy screen holds
// only its newest frame waiting and encodes that next, so the picture skips
// frames instead of falling behind.
static const int kMaxInFlight = 1;
// Low-latency rate control at a high ceiling. Measured 12/07 on a 3440x1440
// page of 1x text (scratch probes) and on the live screen:
//   low-latency, 60 Mbps:   44 dB luma PSNR, ~12 ms per frame
//   low-latency, 200 Mbps:  52 dB, ~12 ms (300 Mbps: every frame dropped)
//   constant quality 0.9:   50 dB, but the encoder holds ~2 frames before
//     releasing one: 19 ms at 92 fps, 106 ms when the screen changes rarely
// Only low-latency mode releases each frame as soon as it is encoded.
static const double kMbps = 200;

static uint64_t nowNs(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

@interface Screen () <SCStreamOutput, SCStreamDelegate> {
 @public
  int idx, W, H, cols, rows, tiles;
  double hz;
  NSString *label;
  CGVirtualDisplay *vd;
  CGDirectDisplayID display;
  VTCompressionSessionRef enc;
  dispatch_queue_t capQ;  // capture and encode submission
  dispatch_queue_t outQ;  // every socket write and all tile bookkeeping: one order on the wire
  dispatch_source_t refineTimer;
  atomic_int client;
  atomic_bool closing;
  // capture queue only
  CVPixelBufferRef last, pending;
  uint32_t seq, lastSeq, pendingSeq;
  uint64_t pendingAt;
  int inFlight;
  bool needKey;
  // output queue only. Per tile: the content hash in the newest frame, when it
  // last changed, the hash of the exact copy the PC holds (0: the PC shows
  // video there), and the frame that changed a tile the PC still holds exactly
  // (0: none), whose INVAL must ride with that frame's video.
  uint64_t *tHash, *tChanged, *tSent, *tScratch;
  uint32_t *tPend;
  CVPixelBufferRef latest;
  bool wantKey;  // a new client gets nothing but a keyframe first
  FILE *truth;   // test mode: every frame's tile hashes, for the client to check against
  dispatch_block_t onFirstClient;  // test mode: the script starts when the client can see all of it
  SCStream *stream;
  SCStreamConfiguration *cfg;
  atomic_uint_fast64_t captured, encoded, skipped, vidBytes, tileBytes, tilesSent, encNs, encNsMax;
}
@end

static void dropClient(Screen *s, int fd) {
  if (atomic_compare_exchange_strong(&s->client, &fd, -1)) {
    shutdown(fd, SHUT_RDWR);  // wakes the input reader, which is blocked in recv
    close(fd);
    printf("%s: client disconnected\n", s->label.UTF8String);
  }
}

// output queue only
static void sendMsg(Screen *s, uint8_t type, const void *a, size_t alen, const void *b, size_t blen) {
  int fd = atomic_load(&s->client);
  if (fd < 0) return;
  MsgHdr h = {type, {0, 0, 0}, (uint32_t)(alen + blen)};
  struct iovec v[3] = {{&h, sizeof h}, {(void *)a, alen}, {(void *)b, blen}};
  int vi = 0;
  while (vi < 3) {
    ssize_t n = writev(fd, v + vi, 3 - vi);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) { dropClient(s, fd); return; }
    while (vi < 3 && (size_t)n >= v[vi].iov_len) { n -= v[vi].iov_len; vi++; }
    if (vi < 3) { v[vi].iov_base = (uint8_t *)v[vi].iov_base + n; v[vi].iov_len -= (size_t)n; }
  }
}

// VideoToolbox emits length-prefixed NAL units with the parameter sets held in
// the format description; the PC's decoder wants start codes, and the
// parameter sets in front of every keyframe so a late joiner can decode.
static NSData *annexB(CMSampleBufferRef sb, BOOL *isKey) {
  static const uint8_t sc[4] = {0, 0, 0, 1};
  NSMutableData *out = [NSMutableData data];
  CFArrayRef att = CMSampleBufferGetSampleAttachmentsArray(sb, false);
  BOOL key = !(att && CFArrayGetCount(att) &&
               CFDictionaryContainsKey(CFArrayGetValueAtIndex(att, 0), kCMSampleAttachmentKey_NotSync));
  *isKey = key;
  CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sb);
  int lenSize = 4;
  size_t count = 0;
  CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, 0, NULL, NULL, &count, &lenSize);
  if (key) {
    for (size_t i = 0; i < count; i++) {
      const uint8_t *ps; size_t sz;
      CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, i, &ps, &sz, NULL, NULL);
      [out appendBytes:sc length:4];
      [out appendBytes:ps length:sz];
    }
  }
  CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
  size_t len = CMBlockBufferGetDataLength(bb);
  NSMutableData *raw = [NSMutableData dataWithLength:len];
  CMBlockBufferCopyDataBytes(bb, 0, len, raw.mutableBytes);
  const uint8_t *d = raw.bytes;
  size_t off = 0;
  while (off + (size_t)lenSize <= len) {
    uint32_t n = 0;
    for (int i = 0; i < lenSize; i++) n = (n << 8) | d[off + i];
    off += (size_t)lenSize;
    if (off + n > len) break;
    [out appendBytes:sc length:4];
    [out appendBytes:d + off length:n];
    off += n;
  }
  return out;
}

// output queue: a frame's video, preceded by the INVAL for every exact tile it changed
static void sendVideo(Screen *s, uint32_t seq, NSData *au, BOOL key) {
  if (atomic_load(&s->client) < 0) return;
  if (s->wantKey) {
    if (!key) return;  // the decoder can't start on a frame that references others
    s->wantKey = false;
  }
  uint16_t *list = (uint16_t *)s->tScratch;  // free between frames
  int n = 0;
  for (int i = 0; i < s->tiles; i++)
    if (s->tPend[i] && s->tPend[i] <= seq) { list[n++] = (uint16_t)i; s->tPend[i] = 0; }
  if (n) sendMsg(s, MSG_INVAL, list, (size_t)n * 2, NULL, 0);
  sendMsg(s, MSG_VIDEO, &seq, 4, au.bytes, au.length);
  atomic_fetch_add(&s->vidBytes, au.length);
}

// output queue: note which tiles a new frame changed
static void onFrame(Screen *s, CVPixelBufferRef pb, uint32_t seq) {
  CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
  const uint8_t *base = CVPixelBufferGetBaseAddress(pb);
  size_t stride = CVPixelBufferGetBytesPerRow(pb);
  uint64_t *nh = s->tScratch;
  int cols = s->cols, W = s->W, H = s->H;
  dispatch_apply((size_t)s->rows, DISPATCH_APPLY_AUTO, ^(size_t ty) {
    for (int tx = 0; tx < cols; tx++)
      nh[ty * cols + tx] = proto_tile_hash(base + ty * TILE * stride + (size_t)tx * TILE * 4, stride, proto_tile_w(W, tx),
                                           proto_tile_h(H, (int)ty));
  });
  CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
  uint64_t now = nowNs();
  for (int i = 0; i < s->tiles; i++) {
    if (nh[i] == s->tHash[i]) continue;
    s->tHash[i] = nh[i];
    s->tChanged[i] = now;
    if (s->tSent[i]) { s->tSent[i] = 0; s->tPend[i] = seq; }
  }
  if (s->truth) { fwrite(&seq, 4, 1, s->truth); fwrite(nh, 8, (size_t)s->tiles, s->truth); fflush(s->truth); }
  if (s->latest) CVPixelBufferRelease(s->latest);
  s->latest = CVPixelBufferRetain(pb);
}

// output queue, every few ms: send settled tiles the PC doesn't hold exactly
static void refine(Screen *s) {
  int fd = atomic_load(&s->client);
  if (fd < 0 || s->wantKey || !s->latest) return;
  uint64_t now = nowNs(), t0 = now;
  static _Thread_local uint8_t buf[sizeof(MsgTile) + TILE * TILE * 4];  // screens refine on their own queues
  const uint8_t *base = NULL;
  size_t stride = 0;
  for (int i = 0; i < s->tiles; i++) {
    if (s->tSent[i] == s->tHash[i] || now - s->tChanged[i] < kSettleNs) continue;
    int unsent = 0;
    socklen_t l = sizeof unsent;
    if (getsockopt(fd, SOL_SOCKET, SO_NWRITE, &unsent, &l) == 0 && unsent > kMaxUnsent) break;
    if (nowNs() - t0 > 3 * NSEC_PER_MSEC) break;  // let queued video frames out
    if (!base) {
      CVPixelBufferLockBaseAddress(s->latest, kCVPixelBufferLock_ReadOnly);
      base = CVPixelBufferGetBaseAddress(s->latest);
      stride = CVPixelBufferGetBytesPerRow(s->latest);
    }
    int tx = i % s->cols, ty = i / s->cols;
    MsgTile th = {(uint16_t)tx, (uint16_t)ty};
    size_t n = tc_encode(base + (size_t)ty * TILE * stride + (size_t)tx * TILE * 4, stride, proto_tile_w(s->W, tx),
                         proto_tile_h(s->H, ty), buf);
    sendMsg(s, MSG_TILE, &th, sizeof th, buf, n);
    if (atomic_load(&s->client) != fd) break;
    s->tSent[i] = s->tHash[i];
    s->tPend[i] = 0;  // the new exact copy replaces the old one: nothing to drop
    atomic_fetch_add(&s->tilesSent, 1);
    atomic_fetch_add(&s->tileBytes, n + sizeof th + sizeof(MsgHdr));
  }
  if (base) CVPixelBufferUnlockBaseAddress(s->latest, kCVPixelBufferLock_ReadOnly);
}

static void submit(Screen *s, CVPixelBufferRef pb, uint32_t seq, uint64_t at, bool forceKey);

// capture queue: an encoder slot came free (or the frame never got in)
static void slotFree(Screen *s, bool rekey) {
  s->inFlight--;
  if (rekey) s->needKey = true;  // a dropped keyframe: the client is still waiting for one
  if (!s->pending) return;
  CVPixelBufferRef pb = s->pending;
  s->pending = NULL;
  submit(s, pb, s->pendingSeq, s->pendingAt, false);
  CVPixelBufferRelease(pb);
}

// capture queue. t0 is when the frame arrived, so the encode time logged
// includes any wait for a slot.
static void encode(Screen *s, CVPixelBufferRef pb, uint32_t seq, uint64_t t0, BOOL forceKey) {
  NSDictionary *props = forceKey ? @{(__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES} : nil;
  CMTime pts = CMTimeMakeWithSeconds(CACurrentMediaTime(), 1000000);
  s->inFlight++;
  OSStatus err = VTCompressionSessionEncodeFrameWithOutputHandler(
      s->enc, pb, pts, kCMTimeInvalid, (__bridge CFDictionaryRef)props, NULL,
      ^(OSStatus st, VTEncodeInfoFlags f, CMSampleBufferRef sb) {
        bool ok = st == noErr && sb;
        dispatch_async(s->capQ, ^{ slotFree(s, !ok && forceKey); });
        if (!ok) return;  // a dropped frame: its INVALs wait for the next one
        uint64_t dt = nowNs() - t0;
        atomic_fetch_add(&s->encoded, 1);
        atomic_fetch_add(&s->encNs, dt);
        uint64_t m = atomic_load(&s->encNsMax);
        while (dt > m && !atomic_compare_exchange_weak(&s->encNsMax, &m, dt)) {}
        BOOL key;
        NSData *au = annexB(sb, &key);
        dispatch_async(s->outQ, ^{ sendVideo(s, seq, au, key); });
      });
  if (err) slotFree(s, forceKey);  // refused outright: the handler never runs
}

// capture queue: encode now, or hold as the screen's newest waiting frame
static void submit(Screen *s, CVPixelBufferRef pb, uint32_t seq, uint64_t at, bool forceKey) {
  if (!s->enc || atomic_load(&s->closing)) return;
  s->needKey |= forceKey;
  if (s->inFlight >= kMaxInFlight) {
    if (s->pending) { CVPixelBufferRelease(s->pending); atomic_fetch_add(&s->skipped, 1); }
    s->pending = CVPixelBufferRetain(pb);
    s->pendingSeq = seq;
    s->pendingAt = at;
    return;
  }
  bool key = s->needKey;
  s->needKey = false;
  encode(s, pb, seq, at, key);
}

// capture queue: one new frame of the screen
static void frameArrived(Screen *s, CVPixelBufferRef pb) {
  if (atomic_load(&s->closing)) return;
  uint32_t seq = ++s->seq;
  atomic_fetch_add(&s->captured, 1);
  if (s->last) CVPixelBufferRelease(s->last);
  s->last = CVPixelBufferRetain(pb);
  s->lastSeq = seq;
  // queued before the encode, so the tile bookkeeping always sees a frame
  // before its video comes back to the output queue
  CVPixelBufferRetain(pb);
  dispatch_async(s->outQ, ^{ onFrame(s, pb, seq); CVPixelBufferRelease(pb); });
  if (atomic_load(&s->client) < 0) return;
  submit(s, pb, seq, nowNs(), false);
}

static void gone(Screen *s, const char *why) {
  printf("%s: %s\n", s->label.UTF8String, why);
  dispatch_async(dispatch_get_main_queue(), ^{
    if (!atomic_load(&s->closing) && s.onGone) s.onGone(s);
  });
}

// Capture can stop under us (a screen briefly vanished once on 12/07, cause
// unknown), so it is restartable: up to 30 tries a second apart.
static void startCapture(Screen *s, int attempt) {
  if (atomic_load(&s->closing)) return;
  [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *c, NSError *e) {
    if (atomic_load(&s->closing)) return;
    SCDisplay *disp = nil;
    for (SCDisplay *x in c.displays) if (x.displayID == s->display) disp = x;
    if (!disp) {
      if (attempt >= 30) { gone(s, e ? e.localizedDescription.UTF8String : "the virtual screen never showed up for capture"); return; }
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ startCapture(s, attempt + 1); });
      return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      if (atomic_load(&s->closing)) return;
      s->stream = [[SCStream alloc] initWithFilter:[[SCContentFilter alloc] initWithDisplay:disp excludingWindows:@[]]
                                     configuration:s->cfg delegate:s];
      [s->stream addStreamOutput:s type:SCStreamOutputTypeScreen sampleHandlerQueue:s->capQ error:nil];
      [s->stream startCaptureWithCompletionHandler:^(NSError *err) {
        if (!err) { printf("%s: capturing\n", s->label.UTF8String); return; }
        printf("%s: capture failed: %s\n", s->label.UTF8String, err.localizedDescription.UTF8String);
        if (attempt >= 30) { gone(s, "capture would not start"); return; }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ startCapture(s, attempt + 1); });
      }];
    });
  }];
}

static void setProp(Screen *s, CFStringRef k, CFTypeRef v, const char *name) {
  OSStatus st = VTSessionSetProperty(s->enc, k, v);
  if (st) printf("  (encoder ignored %s: %d)\n", name, (int)st);
}

static bool makeEncoder(Screen *s) {
  NSDictionary *spec = @{
    (__bridge NSString *)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder : @YES,
    (__bridge NSString *)kVTVideoEncoderSpecification_EnableLowLatencyRateControl : @YES,
  };
  OSStatus st = VTCompressionSessionCreate(NULL, s->W, s->H, kCMVideoCodecType_HEVC, (__bridge CFDictionaryRef)spec,
                                           NULL, NULL, NULL, NULL, &s->enc);
  if (st) { printf("%s: no low-latency hardware HEVC encoder: %d\n", s->label.UTF8String, (int)st); return false; }
  setProp(s, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue, "RealTime");
  setProp(s, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse, "AllowFrameReordering");
  setProp(s, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel, "ProfileLevel");
  setProp(s, kVTCompressionPropertyKey_ExpectedFrameRate, (__bridge CFTypeRef) @(s->hz), "ExpectedFrameRate");
  setProp(s, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFTypeRef) @(kMbps * 1e6), "AverageBitRate");
  // a floor that does not bind at 200 Mbps; it guards sharpness if the ceiling is ever lowered
  setProp(s, kVTCompressionPropertyKey_MaxAllowedFrameQP, (__bridge CFTypeRef) @22, "MaxAllowedFrameQP");
  setProp(s, kVTCompressionPropertyKey_MaxKeyFrameInterval, (__bridge CFTypeRef) @((int)(s->hz * 60)), "MaxKeyFrameInterval");
  // Frames arrive as sRGB; the encoder converts them with the BT.709 matrix,
  // studio range, which is what the PC's video processor assumes on the way
  // back. The transfer function must say sRGB: told BT.709, the encoder
  // re-curves the input and the video came out ~7 levels darker than the
  // exact tiles (12/07 probe), so tiles flashed brighter as they settled.
  setProp(s, kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2, "ColorPrimaries");
  setProp(s, kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_sRGB, "TransferFunction");
  setProp(s, kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2, "YCbCrMatrix");
  VTCompressionSessionPrepareToEncodeFrames(s->enc);
  return true;
}

// The screen's one mode. With a ui scale the desktop is laid out at the
// stream size / ui% in points and rendered at 2x that, so the display's pixel
// buffer is bigger than the stream (or equal, at 200%) and capture shrinks it.
static bool applyUi(Screen *s, double ui) {
  unsigned LW = ui > 0 ? (unsigned)lround(s->W * 100.0 / ui) : (unsigned)s->W;
  unsigned LH = ui > 0 ? (unsigned)lround(s->H * 100.0 / ui) : (unsigned)s->H;
  CGVirtualDisplaySettings *vs = [[NSClassFromString(@"CGVirtualDisplaySettings") alloc] init];
  vs.hiDPI = ui > 0 ? 1 : 0;
  vs.modes = @[ [[NSClassFromString(@"CGVirtualDisplayMode") alloc] initWithWidth:LW height:LH refreshRate:s->hz] ];
  return [s->vd applySettings:vs];
}

static bool makeDisplay(Screen *s, NSString *name, uint32_t serial, double ui) {
  CGVirtualDisplayDescriptor *d = [[NSClassFromString(@"CGVirtualDisplayDescriptor") alloc] init];
  [d setDispatchQueue:dispatch_get_main_queue()];
  d.name = name;
  // room for 100%, the most pixels any scale the panel offers needs, so a
  // change of scale never needs a new display
  d.maxPixelsWide = ui > 0 ? (unsigned)s->W * 2 : (unsigned)s->W;
  d.maxPixelsHigh = ui > 0 ? (unsigned)s->H * 2 : (unsigned)s->H;
  d.sizeInMillimeters = CGSizeMake(s->W * 0.2325, s->H * 0.2325);  // ~110 ppi, like the real panels
  d.vendorID = 0x7454; d.productID = 0x2001; d.serialNum = serial;
  // sRGB primaries and white: the PC's monitors show sRGB. Left unset (as
  // before 12/07) macOS built the screen's color profile from zeros.
  d.redPrimary = CGPointMake(0.64, 0.33);
  d.greenPrimary = CGPointMake(0.30, 0.60);
  d.bluePrimary = CGPointMake(0.15, 0.06);
  d.whitePoint = CGPointMake(0.3127, 0.3290);
  __weak Screen *ws = s;
  d.terminationHandler = ^(id a, id b) {
    Screen *ss = ws;
    if (ss && !atomic_load(&ss->closing)) gone(ss, "macOS removed the virtual screen");
  };
  s->vd = [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:d];
  if (!s->vd || !applyUi(s, ui)) { printf("%s: macOS refused the virtual display\n", s->label.UTF8String); return false; }
  s->display = s->vd.displayID;
  return true;
}

@implementation Screen
+ (instancetype)screenWithId:(int)ident width:(int)w height:(int)h name:(NSString *)name serial:(uint32_t)serial
                          hz:(double)hz ui:(double)ui testDir:(const char *)testDir {
  Screen *s = [Screen new];
  s->idx = ident; s->W = w; s->H = h; s->hz = hz;
  s->label = [NSString stringWithFormat:@"%@ %dx%d", name, w, h];
  s->cols = (w + TILE - 1) / TILE; s->rows = (h + TILE - 1) / TILE; s->tiles = s->cols * s->rows;
  s->tHash = calloc(s->tiles, 8); s->tChanged = calloc(s->tiles, 8); s->tSent = calloc(s->tiles, 8);
  s->tScratch = calloc(s->tiles, 8); s->tPend = calloc(s->tiles, 4);
  atomic_store(&s->client, -1);
  s->capQ = dispatch_queue_create("capture", DISPATCH_QUEUE_SERIAL);
  s->outQ = dispatch_queue_create("output", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
  if (!testDir && !makeDisplay(s, name, serial, ui)) return nil;
  if (!makeEncoder(s)) return nil;

  if (testDir) {
    NSString *dir = [NSString stringWithFormat:@"%s/%d", testDir, ident];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    s->truth = fopen([dir stringByAppendingPathComponent:@"hashes.bin"].UTF8String, "wb");
    __weak Screen *ws = s;
    dispatch_queue_t q = s->capQ;
    s->onFirstClient = ^{
      testSourceStart(w, h, hz, dir.UTF8String, q, ^(CVPixelBufferRef pb) { Screen *ss = ws; if (ss) frameArrived(ss, pb); });
    };
  } else {
    s->cfg = [[SCStreamConfiguration alloc] init];
    s->cfg.width = w; s->cfg.height = h;
    s->cfg.minimumFrameInterval = CMTimeMake(1000, (int32_t)(hz * 1000));
    // RGB, not the encoder's native 4:2:0: the exact tiles need every pixel's
    // own color. sRGB, which is what the PC's monitors show.
    s->cfg.pixelFormat = kCVPixelFormatType_32BGRA;
    s->cfg.colorSpaceName = kCGColorSpaceSRGB;
    // with a ui scale, capture the full Retina pixels and let capture scale them down
    s->cfg.captureResolution = SCCaptureResolutionBest;
    s->cfg.queueDepth = 6;
    s->cfg.showsCursor = YES;
    startCapture(s, 0);
  }
  s->refineTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, s->outQ);
  dispatch_source_set_timer(s->refineTimer, DISPATCH_TIME_NOW, 4 * NSEC_PER_MSEC, NSEC_PER_MSEC);
  __weak Screen *ws = s;
  dispatch_source_set_event_handler(s->refineTimer, ^{ Screen *ss = ws; if (ss) refine(ss); });
  dispatch_resume(s->refineTimer);
  return s;
}

- (int)ident { return idx; }
- (int)width { return W; }
- (int)height { return H; }
- (CGDirectDisplayID)display { return display; }
- (NSString *)label { return label; }

// Teardown order: no new frames (capture stopped), no client, then the
// encoder flushed and dropped on the capture queue, then the output queue
// drained, then the display released (which removes it from the Mac).
- (void)stop {
  if (atomic_exchange(&closing, true)) return;
  printf("%s: closing\n", label.UTF8String);
  int fd = atomic_exchange(&client, -1);
  if (fd >= 0) { shutdown(fd, SHUT_RDWR); close(fd); }
  if (refineTimer) { dispatch_source_cancel(refineTimer); refineTimer = nil; }
  Screen *s = self;
  void (^finish)(void) = ^{
    dispatch_async(s->capQ, ^{
      if (s->enc) {
        VTCompressionSessionCompleteFrames(s->enc, kCMTimeInvalid);
        VTCompressionSessionInvalidate(s->enc);
        CFRelease(s->enc);
        s->enc = NULL;
      }
      dispatch_async(s->outQ, ^{
        dispatch_async(dispatch_get_main_queue(), ^{
          s->stream = nil;
          s->vd = nil;
          printf("%s: closed\n", s->label.UTF8String);
        });
      });
    });
  };
  if (stream) [stream stopCaptureWithCompletionHandler:^(NSError *e) { finish(); }];
  else finish();
}

- (void)dealloc {
  if (enc) { VTCompressionSessionInvalidate(enc); CFRelease(enc); }
  if (last) CVPixelBufferRelease(last);
  if (pending) CVPixelBufferRelease(pending);
  if (latest) CVPixelBufferRelease(latest);
  if (truth) fclose(truth);
  free(tHash); free(tChanged); free(tSent); free(tScratch); free(tPend);
}

- (void)stream:(SCStream *)st didOutputSampleBuffer:(CMSampleBufferRef)sb ofType:(SCStreamOutputType)t {
  if (t != SCStreamOutputTypeScreen) return;
  CFArrayRef att = CMSampleBufferGetSampleAttachmentsArray(sb, false);
  if (!att || !CFArrayGetCount(att)) return;
  NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(att, 0);
  if ([info[SCStreamFrameInfoStatus] integerValue] != SCFrameStatusComplete) return;
  CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb);
  if (pb) frameArrived(self, pb);
}

- (void)setUi:(double)ui {
  if (!vd || ui <= 0) return;  // test mode, or a screen made at plain 1x
  if (!applyUi(self, ui)) printf("%s: macOS refused the %g%% size\n", label.UTF8String, ui);
  else printf("%s: interface size now %g%%\n", label.UTF8String, ui);
}

- (void)stream:(SCStream *)st didStopWithError:(NSError *)e {
  if (atomic_load(&closing)) return;
  printf("%s: capture stopped: %s; restarting\n", label.UTF8String, e.localizedDescription.UTF8String);
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ startCapture(self, 1); });
}

- (void)printStats {
  uint64_t cap = atomic_exchange(&captured, 0), enc_ = atomic_exchange(&encoded, 0), skip = atomic_exchange(&skipped, 0);
  uint64_t vb = atomic_exchange(&vidBytes, 0), tb = atomic_exchange(&tileBytes, 0), tn = atomic_exchange(&tilesSent, 0);
  uint64_t ens = atomic_exchange(&encNs, 0), emax = atomic_exchange(&encNsMax, 0);
  if (!cap && !enc_ && !tn) return;
  __block int exact = 0;
  Screen *s = self;
  dispatch_sync(outQ, ^{ for (int i = 0; i < s->tiles; i++) exact += s->tSent[i] && s->tSent[i] == s->tHash[i]; });
  printf("%s 5s: captured %.1f/s, encoded %.1f/s (avg %.2f ms, max %.2f ms), skipped %llu, video %.1f Mbps, tiles %llu (%.1f Mbps), exact %d%%%s\n",
         label.UTF8String, cap / 5.0, enc_ / 5.0, enc_ ? ens / 1e6 / enc_ : 0, emax / 1e6, skip, vb * 8 / 5.0 / 1e6, tn,
         tb * 8 / 5.0 / 1e6, exact * 100 / tiles, atomic_load(&client) < 0 ? " (no client)" : "");
}
@end

static void attach(Screen *s, int c, bool input) {
  __block bool ok = true;
  // HELLO must be the first thing on the wire, and the PC holds nothing yet
  dispatch_sync(s->outQ, ^{
    if (atomic_load(&s->closing)) { ok = false; return; }
    int old = atomic_exchange(&s->client, c);
    if (old >= 0) { shutdown(old, SHUT_RDWR); close(old); }
    memset(s->tSent, 0, sizeof(uint64_t) * s->tiles);
    memset(s->tPend, 0, sizeof(uint32_t) * s->tiles);
    s->wantKey = true;
    MsgHello h = {PROTO_MAGIC, PROTO_VERSION, (uint16_t)s->W, (uint16_t)s->H, TILE};
    sendMsg(s, MSG_HELLO, &h, sizeof h, NULL, 0);
  });
  if (!ok) { close(c); return; }
  printf("%s: client connected\n", s->label.UTF8String);
  if (input) inputServe(c, s->display, s->W, s->H);
  if (s->onFirstClient) { s->onFirstClient(); s->onFirstClient = nil; }
  // a still screen produces no new frames, so hand the newcomer the last one now
  dispatch_async(s->capQ, ^{
    if (s->last) submit(s, s->last, s->lastSeq, nowNs(), true);
    else s->needKey = true;
  });
}

bool authAccept(int fd, const char *key) {
  uint8_t hello[AUTH_HELLO], reply[AUTH_REPLY], want[AUTH_TAG], mine[AUTH_TAG];
  memcpy(hello, AUTH_MAGIC, 4);
  arc4random_buf(hello + 4, AUTH_NONCE);
  if (send(fd, hello, sizeof hello, 0) != sizeof hello) return false;
  if (recv(fd, reply, sizeof reply, MSG_WAITALL) != sizeof reply) return false;
  auth_tag(key, "pc", hello + 4, reply, want);
  if (!auth_same(want, reply + AUTH_NONCE, AUTH_TAG)) return false;
  auth_tag(key, "mac", hello + 4, reply, mine);
  return send(fd, mine, sizeof mine, 0) == sizeof mine;
}

bool refusalWorthLogging(int kind) {
  static _Atomic double last[4];
  double now = CFAbsoluteTimeGetCurrent();
  if (kind < 0 || kind > 3 || now - last[kind] < 60) return false;
  last[kind] = now;
  return true;
}

bool streamServe(const char *ip, int port, const char *peer, const char *key, bool input, Screen * (^lookup)(int ident)) {
  int ls = socket(AF_INET, SOCK_STREAM, 0), one = 1;
  setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
  struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(port)};
  inet_pton(AF_INET, ip, &a.sin_addr);
  if (bind(ls, (struct sockaddr *)&a, sizeof a) || listen(ls, 8)) { close(ls); return false; }
  char *peerCopy = strdup(peer), *keyCopy = strdup(key);
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    for (;;) {
      struct sockaddr_in from;
      socklen_t fl = sizeof from;
      int c = accept(ls, (struct sockaddr *)&from, &fl);
      if (c < 0) { usleep(10000); continue; }
      char who[INET_ADDRSTRLEN] = "?";
      inet_ntop(AF_INET, &from.sin_addr, who, sizeof who);
      if (strcmp(who, peerCopy)) {
        if (refusalWorthLogging(0)) printf("refused a connection from %s (only %s may connect)\n", who, peerCopy);
        close(c);
        continue;
      }
      int buf = 8 << 20;
      setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
      setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
      setsockopt(c, SOL_SOCKET, SO_SNDBUF, &buf, sizeof buf);
      // a PC that stops reading would block the output queue forever; after
      // 5 s a write fails and the client is dropped (it reconnects)
      struct timeval stv = {5, 0};
      setsockopt(c, SOL_SOCKET, SO_SNDTIMEO, &stv, sizeof stv);
      // the pairing handshake, then 8 bytes naming the screen; a client that
      // says nothing for 2 s is dropped
      struct timeval tv = {2, 0};
      setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
      if (!authAccept(c, keyCopy)) {
        if (refusalWorthLogging(1)) printf("a stream connection from %s failed the pairing check\n", who);
        close(c);
        continue;
      }
      uint8_t m[8];
      ssize_t n = recv(c, m, sizeof m, MSG_WAITALL);
      if (n != sizeof m || m[0] != 0) { printf("a client from %s didn't name a screen\n", who); close(c); continue; }
      int ident = m[2] | m[3] << 8;
      tv.tv_sec = 0;
      setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
      __block Screen *s = nil;
      dispatch_sync(dispatch_get_main_queue(), ^{ s = lookup(ident); });
      if (!s) { printf("a client asked for screen %d, which isn't open\n", ident); close(c); continue; }
      attach(s, c, input);
    }
  });
  return true;
}

static bool overlaps(CGRect a, CGRect b) {  // sharing an edge is fine; sharing area is not
  return a.origin.x < CGRectGetMaxX(b) && CGRectGetMaxX(a) > b.origin.x && a.origin.y < CGRectGetMaxY(b) && CGRectGetMaxY(a) > b.origin.y;
}

void arrangeScreens(NSArray<Screen *> *screens, Edge edge) {
  if (!screens.count) return;
  NSArray<Screen *> *row = [screens sortedArrayUsingComparator:^NSComparisonResult(Screen *a, Screen *b) {
    return a.pcRect.origin.x < b.pcRect.origin.x ? NSOrderedAscending : a.pcRect.origin.x > b.pcRect.origin.x ? NSOrderedDescending : NSOrderedSame;
  }];
  // The row as on the desk: left to right with no gap (even if a monitor
  // between two is off), each at its own height relative to the PC's main
  // monitor, in points. Keeping the heights is what lets a drag the PC
  // carries from one monitor to the next land where the PC's pointer is.
  size_t n = row.count;
  CGRect f[n], placed[n];
  double x = 0;
  for (size_t i = 0; i < n; i++) {
    CGRect b = CGDisplayBounds(row[i].display);
    double k = b.size.width / row[i].width;  // points per PC pixel
    f[i] = CGRectMake(x, row[i].pcRect.origin.y * k, b.size.width, b.size.height);
    x += b.size.width;
  }
  CGRect main = CGDisplayBounds(CGMainDisplayID());
  if (edge == EdgeLeft || edge == EdgeRight) {
    // Beside the laptop: the row's near end touches its side, with the PC's
    // main monitor's top level with the laptop's, unless that leaves the near
    // end clear of the laptop's side; then the near end's top is level.
    size_t near = edge == EdgeRight ? 0 : n - 1;
    double dx = edge == EdgeRight ? CGRectGetMaxX(main) - f[0].origin.x : main.origin.x - CGRectGetMaxX(f[n - 1]);
    double dy = main.origin.y;
    if (f[near].origin.y + dy >= CGRectGetMaxY(main) || CGRectGetMaxY(f[near]) + dy <= main.origin.y) dy = main.origin.y - f[near].origin.y;
    for (size_t i = 0; i < n; i++) placed[i] = CGRectOffset(f[i], round(dx), round(dy));
  } else {
    // Above or below the laptop, centered on one monitor: the PC's main
    // monitor when it is on, else the one reaching closest to the laptop. If
    // the main monitor's neighbors would overlap the laptop (a monitor
    // narrower than the laptop beside a taller one), the closest one is used
    // instead, which never overlaps.
    bool above = edge == EdgeTop;
    size_t closest = 0, primary = n;
    for (size_t i = 0; i < n; i++) {
      if (above ? CGRectGetMaxY(f[i]) > CGRectGetMaxY(f[closest]) : f[i].origin.y < f[closest].origin.y) closest = i;
      if (row[i].pcRect.origin.x == 0 && row[i].pcRect.origin.y == 0) primary = i;
    }
    for (int attempt = 0; attempt < 2; attempt++) {
      size_t a = attempt == 0 && primary < n ? primary : closest;
      double dx = round(CGRectGetMidX(main) - CGRectGetMidX(f[a]));
      double dy = round(above ? main.origin.y - CGRectGetMaxY(f[a]) : CGRectGetMaxY(main) - f[a].origin.y);
      bool clash = false;
      for (size_t i = 0; i < n; i++) {
        placed[i] = CGRectOffset(f[i], dx, dy);
        clash |= overlaps(placed[i], main);
      }
      if (!clash) break;
    }
  }
  CGDisplayConfigRef cfg;
  if (CGBeginDisplayConfiguration(&cfg)) return;
  for (size_t i = 0; i < n; i++)
    CGConfigureDisplayOrigin(cfg, row[i].display, (int32_t)lround(placed[i].origin.x), (int32_t)lround(placed[i].origin.y));
  CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
}
