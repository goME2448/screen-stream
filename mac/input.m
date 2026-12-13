// input: replays the PC's mouse and keyboard on the Mac. The player sends
// 8-byte events back over the same TCP connection the video goes out on;
// they are posted as if from real hardware, mouse positions mapped onto the
// virtual screen each connection streams (stream pixels scaled to that
// screen's points). Posting needs Accessibility permission for the app that
// launched the sender (Terminal has it). One input state serves every screen.
//
// Keys travel as Windows scan codes (physical positions) and are mapped here
// to Mac key codes, so the Mac's own layout decides what each key types.
// Modifiers follow the PHYSICAL layout of a Mac keyboard: the key beside the
// space bar (Alt on a PC) is Command, the next one out (Windows) is Option.
//
// Hand-off: macOS has one pointer, so the PC's mouse and the Mac's own
// trackpad take turns with it, each keeping its own spot: moving the PC's
// mouse takes the pointer to the virtual screen, touching the trackpad puts it
// back exactly where the Mac left it. The keyboards never take turns: both
// type into whatever window was last clicked, by either pointer, and typing
// never moves the pointer (JT, 12/12). Our own events carry a tag (kMagic) so
// the event tap can tell them from real hardware.
//
// The Dock: macOS moves it to whichever screen's bottom edge the pointer is
// pushed against. To keep it on one screen, neither pointer may reach the last
// row of any other screen's bottom edge (where nothing lies below it).
#import <ApplicationServices/ApplicationServices.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <sys/socket.h>
#import <stdatomic.h>
#import "input.h"

typedef struct __attribute__((packed)) {
  uint8_t type;   // 1 move, 2 button, 3 wheel, 4 key, 5 release everything
  uint8_t a;      // button: 0 left 1 right 2 middle; key: bit0 extended, bit1 up, bit2 repeat
  uint16_t code;  // button: 1 down 0 up; key: scan code
  int16_t x, y;   // move/button: stream pixels; wheel: Windows units (120 a notch)
} InMsg;

static CGEventSourceRef gSrc;
static CGEventFlags gFlags;
static bool gBtn[3];
static bool gKeyDown[128];
static CGPoint gPos;
static double gLastClickT[3];
static CGPoint gLastClickP[3];
static int gClicks[3];
static dispatch_queue_t gInQ;  // one serial queue: events post in order

static const int64_t kMagic = 0x53537472;  // "SStr", stamped on every event we post
enum { OWNER_MAC = 0, OWNER_PC = 1 };
static atomic_int gOwner = OWNER_MAC;
static CGPoint gMacPos;  // where the Mac's pointer was when the PC took over
static CFMachPortRef gTap;
static _Atomic CGDirectDisplayID gDock;  // 0: the Dock follows the pointer

// Windows set-1 scan code -> Mac virtual key code, -1 if unmapped
static int macKey(uint16_t sc, bool ext) {
  if (ext) switch (sc) {
    case 0x1C: return 0x4C;  // keypad enter
    case 0x1D: return 0x3E;  // right ctrl -> right control
    case 0x35: return 0x4B;  // keypad /
    case 0x38: return 0x36;  // right alt -> right command
    case 0x47: return 0x73;  // home
    case 0x48: return 0x7E;  // up
    case 0x49: return 0x74;  // page up
    case 0x4B: return 0x7B;  // left
    case 0x4D: return 0x7C;  // right
    case 0x4F: return 0x77;  // end
    case 0x50: return 0x7D;  // down
    case 0x51: return 0x79;  // page down
    case 0x52: return 0x72;  // insert -> help
    case 0x53: return 0x75;  // delete -> forward delete
    case 0x5B: return 0x3A;  // left windows -> option
    case 0x5C: return 0x3D;  // right windows -> right option
    default: return -1;
  }
  static const int16_t t[0x59] = {
    -1,   0x35, 0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19, 0x1D, 0x1B, 0x18, 0x33, 0x30,  // 00-0F
    0x0C, 0x0D, 0x0E, 0x0F, 0x11, 0x10, 0x20, 0x22, 0x1F, 0x23, 0x21, 0x1E, 0x24, 0x3B, 0x00, 0x01,  // 10-1F
    0x02, 0x03, 0x05, 0x04, 0x26, 0x28, 0x25, 0x29, 0x27, 0x32, 0x38, 0x2A, 0x06, 0x07, 0x08, 0x09,  // 20-2F
    0x0B, 0x2D, 0x2E, 0x2B, 0x2F, 0x2C, 0x3C, 0x43, 0x37, 0x31, 0x39, 0x7A, 0x78, 0x63, 0x76, 0x60,  // 30-3F (38 alt -> command)
    0x61, 0x62, 0x64, 0x65, 0x6D, 0x47, -1,   0x59, 0x5B, 0x5C, 0x4E, 0x56, 0x57, 0x58, 0x45, 0x53,  // 40-4F
    0x54, 0x55, 0x52, 0x41, -1,   -1,   0x0A, 0x67, 0x6F,                                            // 50-58
  };
  return sc < 0x59 ? t[sc] : -1;
}

static CGEventFlags modBit(int k) {
  switch (k) {
    case 0x38: case 0x3C: return kCGEventFlagMaskShift;
    case 0x3B: case 0x3E: return kCGEventFlagMaskControl;
    case 0x3A: case 0x3D: return kCGEventFlagMaskAlternate;
    case 0x37: case 0x36: return kCGEventFlagMaskCommand;
    default: return 0;
  }
}

static void post(CGEventRef e) {
  if (!e) return;
  CGEventSetFlags(e, gFlags);
  CGEventSetIntegerValueField(e, kCGEventSourceUserData, kMagic);
  CGEventPost(kCGHIDEventTap, e);
  CFRelease(e);
}

static void releaseAll(void);
static void releaseButtons(void);

// Pulls p up off the bottom row of a screen the Dock must not move to.
static bool keepOffBottom(CGPoint *p) {
  CGDirectDisplayID dock = atomic_load(&gDock), d;
  uint32_t n = 0;
  if (!dock || CGGetDisplaysWithPoint(*p, 1, &d, &n) != kCGErrorSuccess || !n || d == dock) return false;
  CGFloat bottom = CGRectGetMaxY(CGDisplayBounds(d));
  if (p->y < bottom - 2) return false;
  uint32_t below = 0;  // another screen underneath makes it a way through, not an edge
  CGGetDisplaysWithPoint(CGPointMake(p->x, bottom + 0.5), 0, NULL, &below);
  if (below) return false;
  p->y = bottom - 2;
  return true;
}

// both run on gInQ
static void takeForPC(void) {
  if (atomic_load(&gOwner) == OWNER_PC) return;
  CGEventRef here = CGEventCreate(NULL);
  gMacPos = CGEventGetLocation(here);
  CFRelease(here);
  atomic_store(&gOwner, OWNER_PC);
  printf("pointer -> PC\n");
}

static void giveBackToMac(void) {
  if (atomic_load(&gOwner) == OWNER_MAC) return;
  releaseButtons();  // keys stay down: the PC's keyboard is still in use
  atomic_store(&gOwner, OWNER_MAC);
  CGWarpMouseCursorPosition(gMacPos);
  CGAssociateMouseAndMouseCursorPosition(true);
  printf("pointer -> Mac\n");
}

// The real trackpad or mouse while the PC holds the pointer: hand it back. The
// event itself is dropped (it would move the pointer from its spot on the
// virtual screen). The Mac's keyboard isn't watched: it types where it is.
static CGEventRef tapCB(CGEventTapProxy proxy, CGEventType t, CGEventRef e, void *ctx) {
  if (t == kCGEventTapDisabledByTimeout || t == kCGEventTapDisabledByUserInput) { CGEventTapEnable(gTap, true); return e; }
  if (CGEventGetIntegerValueField(e, kCGEventSourceUserData) == kMagic) return e;
  if (atomic_load(&gOwner) == OWNER_PC) {
    dispatch_async(gInQ, ^{ giveBackToMac(); });
    return NULL;
  }
  if (t == kCGEventMouseMoved || t == kCGEventLeftMouseDragged || t == kCGEventRightMouseDragged ||
      t == kCGEventOtherMouseDragged) {
    CGPoint p = CGEventGetLocation(e);
    if (keepOffBottom(&p)) {
      CGEventSetLocation(e, p);
      CGWarpMouseCursorPosition(p);
      CGAssociateMouseAndMouseCursorPosition(true);  // no pause after the warp
    }
  }
  return e;
}

typedef struct { CGDirectDisplayID display; int w, h; } Target;

// Stream pixels to global points. With --ui the screen has fewer points than
// the stream has pixels, so this scales. A point past the screen's edge is
// kept if it lands on another screen (a drag the PC carries across monitors,
// arranged on the Mac as on the PC), else pinned to this screen.
static bool toGlobal(Target t, int16_t x, int16_t y, CGPoint *out) {
  CGRect b = CGDisplayBounds(t.display);
  if (CGRectIsEmpty(b)) return false;  // the screen was closed with events still queued
  CGPoint p = CGPointMake(b.origin.x + x * b.size.width / t.w, b.origin.y + y * b.size.height / t.h);
  uint32_t n = 0;
  CGGetDisplaysWithPoint(p, 0, NULL, &n);
  if (!n) p = CGPointMake(MIN(MAX(p.x, b.origin.x), CGRectGetMaxX(b) - 1), MIN(MAX(p.y, b.origin.y), CGRectGetMaxY(b) - 1));
  keepOffBottom(&p);
  *out = p;
  return true;
}

static void key(int k, bool down, bool repeat) {
  CGEventFlags bit = modBit(k);
  if (bit) {
    if (down) gFlags |= bit; else gFlags &= ~bit;
    CGEventRef e = CGEventCreateKeyboardEvent(gSrc, (CGKeyCode)k, down);
    CGEventSetType(e, kCGEventFlagsChanged);
    post(e);
  } else {
    CGEventRef e = CGEventCreateKeyboardEvent(gSrc, (CGKeyCode)k, down);
    if (repeat) CGEventSetIntegerValueField(e, kCGKeyboardEventAutorepeat, 1);
    post(e);
  }
  gKeyDown[k] = down;
}

static void button(int b, bool down) {
  static const CGEventType downT[3] = {kCGEventLeftMouseDown, kCGEventRightMouseDown, kCGEventOtherMouseDown};
  static const CGEventType upT[3] = {kCGEventLeftMouseUp, kCGEventRightMouseUp, kCGEventOtherMouseUp};
  static const CGMouseButton mb[3] = {kCGMouseButtonLeft, kCGMouseButtonRight, kCGMouseButtonCenter};
  if (down) {
    // macOS counts double and triple clicks from this field, not from timing
    double t = CACurrentMediaTime();
    bool near = fabs(gPos.x - gLastClickP[b].x) < 5 && fabs(gPos.y - gLastClickP[b].y) < 5;
    gClicks[b] = (t - gLastClickT[b] < 0.5 && near) ? gClicks[b] + 1 : 1;
    gLastClickT[b] = t; gLastClickP[b] = gPos;
  }
  CGEventRef e = CGEventCreateMouseEvent(gSrc, down ? downT[b] : upT[b], gPos, mb[b]);
  CGEventSetIntegerValueField(e, kCGMouseEventClickState, gClicks[b]);
  post(e);
  gBtn[b] = down;
}

static void releaseButtons(void) {
  for (int b = 0; b < 3; b++) if (gBtn[b]) button(b, false);
}

static void releaseAll(void) {
  for (int k = 0; k < 128; k++) if (gKeyDown[k]) key(k, false, false);
  releaseButtons();
  gFlags = 0;
}

static void handle(InMsg m, Target tg) {
  // the PC's mouse takes the pointer; its keys just type, wherever focus is
  if (m.type >= 1 && m.type <= 3 && atomic_load(&gOwner) != OWNER_PC) takeForPC();
  switch (m.type) {
    case 1: {
      if (!toGlobal(tg, m.x, m.y, &gPos)) break;
      CGEventType t = gBtn[0] ? kCGEventLeftMouseDragged : gBtn[1] ? kCGEventRightMouseDragged
                    : gBtn[2] ? kCGEventOtherMouseDragged : kCGEventMouseMoved;
      CGMouseButton b = gBtn[1] ? kCGMouseButtonRight : gBtn[2] ? kCGMouseButtonCenter : kCGMouseButtonLeft;
      post(CGEventCreateMouseEvent(gSrc, t, gPos, b));
      break;
    }
    case 2:
      if (m.a > 2) break;
      if (!toGlobal(tg, m.x, m.y, &gPos)) break;
      button(m.a, m.code != 0);
      break;
    case 3:
      // one Windows notch (120) scrolls ~48 points, close to a Mac mouse wheel click
      post(CGEventCreateScrollWheelEvent(gSrc, kCGScrollEventUnitPixel, 2, (int32_t)(m.y * 0.4), (int32_t)(-m.x * 0.4)));
      break;
    case 4: {
      int k = macKey(m.code, m.a & 1);
      if (k >= 0) key(k, !(m.a & 2), m.a & 4);
      break;
    }
    case 5:
      releaseAll();
      break;
  }
}

bool inputInit(void) {
  if (!gInQ) {
    // a private source: the Mac's own keyboard state never leaks into these events
    gSrc = CGEventSourceCreate(kCGEventSourceStatePrivate);
    gInQ = dispatch_queue_create("input", DISPATCH_QUEUE_SERIAL);
  }
  if (gTap) return true;
  if (!AXIsProcessTrusted()) return false;  // the tap and every posted event need Accessibility
  printf("input: ready (Accessibility granted)\n");
  CGEventMask mask = CGEventMaskBit(kCGEventMouseMoved) | CGEventMaskBit(kCGEventLeftMouseDown) |
                     CGEventMaskBit(kCGEventLeftMouseUp) | CGEventMaskBit(kCGEventRightMouseDown) |
                     CGEventMaskBit(kCGEventRightMouseUp) | CGEventMaskBit(kCGEventOtherMouseDown) |
                     CGEventMaskBit(kCGEventOtherMouseUp) | CGEventMaskBit(kCGEventLeftMouseDragged) |
                     CGEventMaskBit(kCGEventRightMouseDragged) | CGEventMaskBit(kCGEventOtherMouseDragged) |
                     CGEventMaskBit(kCGEventScrollWheel);
  gTap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault, mask, tapCB, NULL);
  if (gTap) {
    CFRunLoopSourceRef src = CFMachPortCreateRunLoopSource(NULL, gTap, 0);
    CFRunLoopAddSource(CFRunLoopGetMain(), src, kCFRunLoopCommonModes);
    CFRelease(src);
    printf("input: hand-off on (the trackpad takes the pointer back)\n");
  } else {
    printf("input: NO hand-off (could not watch the Mac's own input)\n");
  }
  return gTap != NULL;
}

void inputSetDock(CGDirectDisplayID d) { atomic_store(&gDock, d); }

// The Dock's own window spans the whole screen it is on.
CGDirectDisplayID inputDockDisplay(void) {
  CGDirectDisplayID found = 0;
  CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID);
  int level = CGWindowLevelForKey(kCGDockWindowLevelKey);
  for (CFIndex i = 0; list && i < CFArrayGetCount(list) && !found; i++) {
    NSDictionary *w = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, i);
    CGRect r;
    if (![w[(__bridge NSString *)kCGWindowOwnerName] isEqual:@"Dock"] ||
        [w[(__bridge NSString *)kCGWindowLayer] intValue] != level ||
        !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(__bridge NSString *)kCGWindowBounds], &r))
      continue;
    uint32_t n = 0;
    CGGetDisplaysWithPoint(CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r)), 1, &found, &n);
    if (!n) found = 0;
  }
  if (list) CFRelease(list);
  return found;
}

// A hand's push: down to the bottom edge, then on against it for half a
// second, then the pointer goes back where it was.
void inputMoveDock(CGDirectDisplayID d) {
  dispatch_async(gInQ, ^{
    CGRect b = CGDisplayBounds(d);
    if (CGRectIsEmpty(b)) return;
    CGEventRef here = CGEventCreate(NULL);
    CGPoint back = CGEventGetLocation(here);
    CFRelease(here);
    CGFloat bottom = CGRectGetMaxY(b) - 1;
    for (int i = 0; i < 60; i++) {
      CGEventRef e = CGEventCreateMouseEvent(gSrc, kCGEventMouseMoved, CGPointMake(CGRectGetMidX(b), MIN(bottom, bottom - 20 + i * 2)),
                                             kCGMouseButtonLeft);
      CGEventSetIntegerValueField(e, kCGMouseEventDeltaY, 4);
      post(e);
      usleep(10000);
    }
    CGWarpMouseCursorPosition(back);
    CGAssociateMouseAndMouseCursorPosition(true);
  });
}

void inputServe(int fd, CGDirectDisplayID display, int w, int h) {
  Target tg = {display, w, h};
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
    InMsg m;
    uint8_t *p = (uint8_t *)&m;
    size_t have = 0;
    for (;;) {
      ssize_t n = recv(fd, p + have, sizeof m - have, 0);
      if (n <= 0) break;
      have += (size_t)n;
      if (have < sizeof m) continue;
      have = 0;
      InMsg copy = m;
      dispatch_async(gInQ, ^{ handle(copy, tg); });
    }
    // the PC went away mid-press: never leave a key or button stuck down
    dispatch_async(gInQ, ^{ releaseAll(); });
  });
}
