// testsrc: the synthetic screen behind `sender --test`. A desktop photo, a menu
// bar with small colored status dots (the case 4:2:0 video gets wrong), and a
// window of text. The script: two seconds of motion (a box slides, a line is
// typed), one second still (everything settles and goes exact), half a second
// more motion over tiles that were already exact (exercises dropping them),
// then still for good.
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import "testsrc.h"

static void text(CGContextRef c, NSString *s, CGFloat x, CGFloat y, CGFloat size, CGColorRef color) {
  CTFontRef f = CTFontCreateWithName(CFSTR("Helvetica"), size, NULL);
  NSDictionary *a = @{(id)kCTFontAttributeName : (__bridge id)f, (id)kCTForegroundColorAttributeName : (__bridge id)color};
  CTLineRef line = CTLineCreateWithAttributedString((CFAttributedStringRef)[[NSAttributedString alloc] initWithString:s attributes:a]);
  CGContextSetTextPosition(c, x, y);
  CTLineDraw(line, c);
  CFRelease(line); CFRelease(f);
}

static CGColorRef rgb(CGColorSpaceRef cs, double r, double g, double b) {
  CGFloat v[4] = {r, g, b, 1};
  return CGColorCreate(cs, v);
}

void testSourceStart(int W, int H, double hz, const char *dir, dispatch_queue_t q, void (^deliver)(CVPixelBufferRef)) {
  CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGBitmapInfo bi = kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little;  // BGRA in memory
  CGContextRef base = CGBitmapContextCreate(NULL, W, H, 8, (size_t)W * 4, cs, bi);

  // a real photo if macOS ships one, else a noisy gradient: either is the hard case for lossless
  CGImageRef photo = NULL;
  NSArray *pics = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:@"/System/Library/Desktop Pictures" error:nil];
  for (NSString *p in pics) {
    if (![p.pathExtension.lowercaseString isEqual:@"heic"]) continue;
    NSURL *u = [NSURL fileURLWithPath:[@"/System/Library/Desktop Pictures" stringByAppendingPathComponent:p]];
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)u, NULL);
    if (src) { photo = CGImageSourceCreateImageAtIndex(src, 0, NULL); CFRelease(src); }
    if (photo) { printf("test screen: photo %s\n", p.UTF8String); break; }
  }
  if (photo) {
    double s = fmax((double)W / CGImageGetWidth(photo), (double)H / CGImageGetHeight(photo));
    double pw = CGImageGetWidth(photo) * s, ph = CGImageGetHeight(photo) * s;
    CGContextDrawImage(base, CGRectMake((W - pw) / 2, (H - ph) / 2, pw, ph), photo);
  } else {
    uint32_t *px = CGBitmapContextGetData(base), r = 1;
    for (int y = 0; y < H; y++)
      for (int x = 0; x < W; x++) {
        r = r * 1664525 + 1013904223;
        px[y * W + x] = 0xff000000u | ((x * 255 / W) << 16) | ((y * 255 / H) << 8) | ((r >> 24) & 0x1f);
      }
  }
  CGColorRef white = rgb(cs, 1, 1, 1), ink = rgb(cs, 0.12, 0.12, 0.12), link = rgb(cs, 0.0, 0.4, 0.85);
  CGColorRef dots[3] = {rgb(cs, 1.0, 0.373, 0.341), rgb(cs, 0.996, 0.737, 0.18), rgb(cs, 0.157, 0.784, 0.251)};
  // menu bar, with three status dots like the Stoplight app's
  CGContextSetRGBFillColor(base, 0.1, 0.1, 0.12, 0.85);
  CGContextFillRect(base, CGRectMake(0, H - 24, W, 24));
  text(base, @"Finder   File   Edit   View   Go   Window   Help", 14, H - 17, 13, white);
  for (int i = 0; i < 3; i++) {
    CGContextSetFillColorWithColor(base, dots[i]);
    CGContextFillEllipseInRect(base, CGRectMake(W - 300 + i * 14, H - 17, 9, 9));
  }
  text(base, @"Sun Dec 7  9:41 PM", W - 150, H - 17, 13, white);
  // a window of text
  CGContextSetRGBFillColor(base, 1, 1, 1, 1);
  CGContextFillRect(base, CGRectMake(200, H - 1060, 1500, 960));
  for (int i = 0; i < 40; i++)
    text(base, [NSString stringWithFormat:@"Line %d: the quick brown fox jumps over the lazy dog, 0123456789 (%@)", i,
                                          i % 3 ? @"plain" : @"https://thornlabs.io"],
         230, H - 140 - i * 22, 13, i % 3 ? ink : link);

  NSDictionary *attrs = @{(id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA), (id)kCVPixelBufferWidthKey : @(W),
                          (id)kCVPixelBufferHeightKey : @(H), (id)kCVPixelBufferIOSurfacePropertiesKey : @{}};
  CVPixelBufferPoolRef pool = NULL;
  CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)attrs, &pool);
  CGContextRef frame = CGBitmapContextCreate(NULL, W, H, 8, (size_t)W * 4, cs, bi);
  NSString *typing = @"Typed into an exact region: tiles must drop their exact copy, show video, then settle again.";
  __block int n = 0;
  __block bool wroteFinal = false;
  int A = (int)(2 * hz), B = (int)(3 * hz), C = (int)(3.5 * hz);
  dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
  dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), (uint64_t)(NSEC_PER_SEC / hz), 0);
  dispatch_source_set_event_handler(t, ^{
    int i = n++;
    bool moving = i <= A || (i >= B && i <= C);
    if (!moving) return;  // still: like ScreenCaptureKit, nothing new to deliver
    memcpy(CGBitmapContextGetData(frame), CGBitmapContextGetData(base), (size_t)W * H * 4);
    int k = i <= A ? i : A + (i - B);  // progress through the motion
    CGContextSetRGBFillColor(frame, 1.0, 0.5, 0.1, 1);
    CGContextFillRect(frame, CGRectMake(W / 2 + (k * 9) % (W / 2 - 140), 300, 120, 120));  // right half, any width
    NSUInteger shown = MIN(typing.length, (NSUInteger)(k / 2));
    text(frame, [typing substringToIndex:shown], 230, H - 140 - 41 * 22, 13, ink);
    CVPixelBufferRef pb = NULL;
    CVPixelBufferPoolCreatePixelBuffer(NULL, pool, &pb);
    CVBufferSetAttachment(pb, kCVImageBufferCGColorSpaceKey, cs, kCVAttachmentMode_ShouldPropagate);
    CVPixelBufferLockBaseAddress(pb, 0);
    uint8_t *d = CVPixelBufferGetBaseAddress(pb), *s = CGBitmapContextGetData(frame);
    size_t stride = CVPixelBufferGetBytesPerRow(pb);
    for (int y = 0; y < H; y++) memcpy(d + y * stride, s + (size_t)y * W * 4, (size_t)W * 4);
    CVPixelBufferUnlockBaseAddress(pb, 0);
    if (i == C && !wroteFinal) {
      wroteFinal = true;
      FILE *f = fopen([NSString stringWithFormat:@"%s/final.bgra", dir].UTF8String, "wb");
      fwrite(s, 4, (size_t)W * H, f);
      fclose(f);
      printf("test screen: still for good, truth written\n");
    }
    deliver(pb);
    CVPixelBufferRelease(pb);
  });
  dispatch_resume(t);
  CFBridgingRetain(t);  // lives for the process
}
