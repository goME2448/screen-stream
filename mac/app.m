// app: the Mac's control center, a menu bar icon. Clicking it opens a drawing
// of the PC's monitors (panel.m); clicking a monitor turns it into a Mac
// screen, clicking it again gives it back to Windows.
//
// The PC runs a small agent (pc/agent.cpp) that dials the Mac and stays
// connected (common/proto.h, "control connection"): it reports its monitors,
// and opens or closes the full-screen player windows when told. So the Mac
// decides everything and the PC needs no open port. Nothing is on when
// this app starts: it never takes over the PC's monitors on its own.
//
// If the PC drops off (sleep, reboot, network), screens that are on are kept
// for kGraceSec and reopened if it comes back; after that they are turned off,
// so Mac windows are never stranded on screens nobody can see.
#import <AppKit/AppKit.h>
#import <ServiceManagement/ServiceManagement.h>
#import <arpa/inet.h>
#import <ifaddrs.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <sys/socket.h>
#import "../common/auth.h"
#import "../common/proto.h"
#import "input.h"
#import "panel.h"
#import "screen.h"

static const double kHz = 60;
static const double kUiDefault = 125;   // a PC screen's interface size, in percent, until the panel changes it
static const double kGraceSec = 15;
// Monitors smaller than this aren't offered: small panels (a virtual display
// driver's placeholder, a case's stats screen) aren't screens anyone works on.
static const double kMinPixels = 1280 * 720;
// The PC's Tailscale address is typed into the panel once and kept in the
// pcAddress default. Only it may connect: a connection can drive the Mac's
// keyboard and mouse, and Tailscale ties each address to a device key.
static NSString *const kPcAddressKey = @"pcAddress";
static NSString *const kEdgeKey = @"edge";  // Edge (screen.h): the laptop edge that leads to the PC
static NSString *const kUiKey = @"uiSizes";  // monitor serial (serialOf) -> its interface size in percent
static NSString *const kDockKey = @"dock";   // where the Dock stays: "laptop", a monitor serial, or "any"

// The Mac's own tailnet address (100.64.0.0/10), or nil before Tailscale is up.
// Listening only there keeps the ports off the LAN and the internet. Only a
// tunnel interface (utun, which is what Tailscale makes) counts: some Wi-Fi
// networks hand out addresses in the same range.
static NSString *tailnetAddress(void) {
  struct ifaddrs *list = NULL, *i;
  NSString *found = nil;
  if (getifaddrs(&list)) return nil;
  for (i = list; i && !found; i = i->ifa_next) {
    if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET || strncmp(i->ifa_name, "utun", 4)) continue;
    uint32_t a = ntohl(((struct sockaddr_in *)i->ifa_addr)->sin_addr.s_addr);
    if ((a & 0xFFC00000) != 0x64400000) continue;  // 100.64.0.0/10
    char buf[INET_ADDRSTRLEN];
    inet_ntop(AF_INET, &((struct sockaddr_in *)i->ifa_addr)->sin_addr, buf, sizeof buf);
    found = @(buf);
  }
  freeifaddrs(list);
  return found;
}

// The pairing key (common/auth.h), made once and kept in the pairingKey
// default; the PC's installer is given it. Returns it canonical.
static NSString *pairingKey(void) {
  NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
  char k[AUTH_KEY_LEN + 1];
  NSString *saved = [d stringForKey:@"pairingKey"];
  if (saved && auth_key_normalize(saved.UTF8String, k)) return @(k);
  for (int i = 0; i < AUTH_KEY_LEN; i++) k[i] = AUTH_ALPHABET[arc4random_uniform(32)];
  k[AUTH_KEY_LEN] = 0;
  [d setObject:@(k) forKey:@"pairingKey"];
  return @(k);
}

// in fives, the way it is shown and typed: ABCDE-FGHJK-...
static NSString *grouped(NSString *key) {
  NSMutableArray *parts = [NSMutableArray array];
  for (NSUInteger i = 0; i < key.length; i += 5) [parts addObject:[key substringWithRange:NSMakeRange(i, MIN(5, key.length - i))]];
  return [parts componentsJoinedByString:@"-"];
}

static NSString *keyOf(CGRect r) {
  return [NSString stringWithFormat:@"%d,%d,%d,%d", (int)r.origin.x, (int)r.origin.y, (int)r.size.width, (int)r.size.height];
}

// one identity per PC monitor, stable across runs
static uint32_t serialOf(NSString *name, CGRect r) {
  uint32_t h = 2166136261u;
  for (const char *p = [NSString stringWithFormat:@"%@|%@", name, keyOf(r)].UTF8String; *p; p++) h = (h ^ (uint8_t)*p) * 16777619u;
  return h ? h : 1;
}
static NSString *serialKey(Monitor *m) { return [NSString stringWithFormat:@"%u", serialOf(m.name, m.rect)]; }

// the Mac's own screen: the built-in one, else whichever has the menu bar
static CGDirectDisplayID laptopDisplay(void) {
  CGDirectDisplayID ids[16];
  uint32_t n = 0;
  CGGetActiveDisplayList(16, ids, &n);
  for (uint32_t i = 0; i < n; i++) if (CGDisplayIsBuiltin(ids[i])) return ids[i];
  return CGMainDisplayID();
}

// a monitor's interface size: its saved choice if it is still one the panel offers
static double uiOf(Monitor *m) {
  NSString *k = serialKey(m);
  int ui = [[[NSUserDefaults standardUserDefaults] dictionaryForKey:kUiKey][k] intValue];
  for (size_t i = 0; i < sizeof kUiChoices / sizeof *kUiChoices; i++)
    if (ui == kUiChoices[i]) return ui;
  return kUiDefault;
}

@interface App : NSObject <NSApplicationDelegate>
@end

@implementation App {
  NSStatusItem *item;
  NSPopover *popover;
  Panel *panel;
  NSArray<Monitor *> *monitors;                   // the PC's, left to right
  NSMutableDictionary<NSString *, Screen *> *on;  // monitor key -> its Mac screen
  int nextId;
  NSString *macIp, *pcIp, *key;
  bool streamUp, ctlUp, reopen;
  int ctlFd;                   // main queue; -1 when the PC isn't connected
  dispatch_queue_t ctlOut;     // control writes, in order
  dispatch_source_t grace;
  bool screenOk, inputOk;
  CGDirectDisplayID dockOn;  // the display the Dock is held to, 0 if none
}

- (void)applicationDidFinishLaunching:(NSNotification *)n {
  on = [NSMutableDictionary dictionary];
  monitors = @[];
  ctlFd = -1;
  ctlOut = dispatch_queue_create("control-out", DISPATCH_QUEUE_SERIAL);
  pcIp = [[NSUserDefaults standardUserDefaults] stringForKey:kPcAddressKey];
  key = pairingKey();
  [[NSUserDefaults standardUserDefaults] registerDefaults:@{kEdgeKey : @(EdgeTop), kDockKey : @"laptop"}];

  item = [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
  item.button.image = [NSImage imageWithSystemSymbolName:@"display.2" accessibilityDescription:@"PC screens"];
  item.button.image.template = YES;
  item.button.target = self;
  item.button.action = @selector(iconClicked:);

  panel = [Panel new];
  __weak App *ws = self;
  panel.onToggle = ^(Monitor *m) { [ws toggle:m]; };
  panel.onUi = ^(Monitor *m, double ui) { [ws setUi:ui of:m]; };
  panel.onAll = ^(BOOL turnOn) { [ws all:turnOn]; };
  panel.onLogin = ^(BOOL enable) { [ws setLogin:enable]; };
  panel.onAllow = ^(NSString *pane) {
    NSString *u = [@"x-apple.systempreferences:com.apple.preference.security?" stringByAppendingString:pane];
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:u]];
  };
  panel.onQuit = ^{ [ws quit]; };
  panel.onAddress = ^BOOL(NSString *a) { return [ws setPcAddress:a]; };
  panel.edge = [[NSUserDefaults standardUserDefaults] integerForKey:kEdgeKey];
  panel.onEdge = ^(NSInteger e) {
    [[NSUserDefaults standardUserDefaults] setInteger:e forKey:kEdgeKey];
    App *me = ws;
    if (me) arrangeScreens(me->on.allValues, (Edge)e);
  };
  panel.dock = [[NSUserDefaults standardUserDefaults] stringForKey:kDockKey];
  panel.onDock = ^(NSString *d) {
    [[NSUserDefaults standardUserDefaults] setObject:d forKey:kDockKey];
    [ws applyDock];
  };
  popover = [NSPopover new];
  popover.behavior = NSPopoverBehaviorTransient;
  popover.contentViewController = panel;
  [self refresh];

  // Ask once for the two permissions; the panel keeps a way back to Settings.
  screenOk = CGPreflightScreenCaptureAccess();
  if (!screenOk) CGRequestScreenCaptureAccess();
  inputOk = inputInit();
  [self applyDock];
  if (!inputOk) AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef) @{(__bridge NSString *)kAXTrustedCheckOptionPrompt : @YES});

  if (![[NSUserDefaults standardUserDefaults] boolForKey:@"loginItemSet"]) {
    NSError *e = nil;
    if ([SMAppService.mainAppService registerAndReturnError:&e])
      [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"loginItemSet"];
    else printf("open at login: %s\n", e.localizedDescription.UTF8String);
  }

  [NSTimer scheduledTimerWithTimeInterval:2 repeats:YES block:^(NSTimer *t) { [self tick]; }];
  [NSTimer scheduledTimerWithTimeInterval:5 repeats:YES block:^(NSTimer *t) {
    for (Screen *s in self->on.allValues) [s printStats];
  }];
  [self tick];
}

// every 2 s: bind once Tailscale is up, keep asking about permissions, ping the PC
- (void)tick {
  bool before = screenOk && inputOk && macIp;
  if (pcIp && (!streamUp || !ctlUp)) {
    NSString *ip = tailnetAddress();
    if (ip) {
      macIp = ip;
      __weak App *ws = self;
      if (!streamUp) streamUp = streamServe(ip.UTF8String, PROTO_STREAM_PORT, pcIp.UTF8String, key.UTF8String, true, ^Screen *(int ident) {
        App *me = ws;
        for (Screen *s in me ? me->on.allValues : @[]) if (s.ident == ident) return s;
        return nil;
      });
      if (!ctlUp) ctlUp = [self serveControl];
      if (streamUp && ctlUp) printf("listening on %s for the PC at %s\n", ip.UTF8String, pcIp.UTF8String);
    }
  }
  if (!inputOk) inputOk = inputInit();
  if (!screenOk) screenOk = CGPreflightScreenCaptureAccess();
  if ((screenOk && inputOk && macIp) != before) [self refresh];
  if (ctlFd >= 0) [self send:CTL_PING bytes:NULL length:0];
}

- (void)iconClicked:(id)sender {
  if (popover.shown) { [popover performClose:nil]; return; }
  [self refresh];
  if (!pcIp) [NSApp activate];  // so the address field takes typing
  [popover showRelativeToRect:item.button.bounds ofView:item.button preferredEdge:NSRectEdgeMinY];
  [popover.contentViewController.view.window makeKeyWindow];
}

// everything the icon and the panel show, from the current state
- (void)refresh {
  bool pc = ctlFd >= 0;
  item.button.appearsDisabled = !pc;
  item.button.toolTip = !pc ? @"PC screens: waiting for the PC" : [NSString stringWithFormat:@"PC screens: %lu on", (unsigned long)on.count];
  for (Monitor *m in monitors) {
    m.on = on[keyOf(m.rect)] != nil;
    m.ui = uiOf(m);
    m.serial = serialKey(m);
  }
  NSMutableArray *missing = [NSMutableArray array];
  if (!screenOk) [missing addObject:@{@"title" : @"Allow Screen Recording, then reopen…", @"pane" : @"Privacy_ScreenCapture"}];
  if (!inputOk) [missing addObject:@{@"title" : @"Allow Accessibility…", @"pane" : @"Privacy_Accessibility"}];
  // while the PC isn't connected, say how to set it up (or pair it again)
  panel.pcCommand = !pcIp || pc ? nil
                                : [NSString stringWithFormat:@"powershell -ExecutionPolicy Bypass -File install-agent.ps1 -Mac %@ -Key %@",
                                                             macIp ?: @"<this Mac's Tailscale address>", grouped(key)];
  NSString *status = !pcIp    ? @"Set up"
                     : !macIp ? @"Waiting for Tailscale…"
                     : pc     ? @"Connected"
                              : [NSString stringWithFormat:@"Waiting for the PC at %@…", pcIp];
  [panel showMonitors:monitors status:status enabled:pc && screenOk loginOn:SMAppService.mainAppService.status == SMAppServiceStatusEnabled
              missing:missing askAddress:!pcIp];
  popover.contentSize = panel.preferredContentSize;
}

// Takes a Tailscale IPv4 address (100.64.0.0/10) only. Set once: changing it
// later means `defaults delete io.thornlabs.screenstream pcAddress` and a
// relaunch, because the listening sockets already hold the old one.
- (BOOL)setPcAddress:(NSString *)a {
  struct in_addr in;
  if (pcIp || inet_pton(AF_INET, a.UTF8String, &in) != 1 || (ntohl(in.s_addr) & 0xFFC00000) != 0x64400000) return NO;
  pcIp = a;
  [[NSUserDefaults standardUserDefaults] setObject:a forKey:kPcAddressKey];
  [self tick];
  [self refresh];
  return YES;
}

- (void)setLogin:(BOOL)enable {
  NSError *e = nil;
  bool ok = enable ? [SMAppService.mainAppService registerAndReturnError:&e] : [SMAppService.mainAppService unregisterAndReturnError:&e];
  if (!ok) printf("open at login: %s\n", e.localizedDescription.UTF8String);
  [self refresh];
}

- (void)quit {
  for (NSString *k in on.allKeys) [self turnOff:k tellPC:YES];
  // let the CLOSE messages out and the displays go before exiting
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; });
}

- (void)toggle:(Monitor *)m {
  NSString *k = keyOf(m.rect);
  if (on[k]) [self turnOff:k tellPC:YES];
  else [self turnOn:m];
}

- (void)all:(BOOL)turnOn {
  for (Monitor *m in monitors) {
    NSString *k = keyOf(m.rect);
    if (turnOn && !on[k]) [self turnOn:m];
    if (!turnOn && on[k]) [self turnOff:k tellPC:YES];
  }
}

#pragma mark screens

- (void)turnOn:(Monitor *)m {
  int w = (int)m.rect.size.width, h = (int)m.rect.size.height;
  if (w < 64 || h < 64 || w > 8192 || h > 8192 || (w & 1) || (h & 1)) { printf("can't stream a %dx%d monitor\n", w, h); return; }
  nextId = nextId % 65535 + 1;
  Screen *s = [Screen screenWithId:nextId width:w height:h name:[m.name stringByAppendingString:@" (PC)"]
                            serial:serialOf(m.name, m.rect) hz:kHz ui:uiOf(m) testDir:NULL];
  if (!s) return;
  s.pcRect = m.rect;
  __weak App *ws = self;
  s.onGone = ^(Screen *gone) { [ws screenGone:gone]; };
  on[keyOf(m.rect)] = s;
  [self arrangeSoon];
  [self sendOpen:s];
  [self refresh];
}

// remembered per monitor; a screen that is on changes size in place
- (void)setUi:(double)ui of:(Monitor *)m {
  NSMutableDictionary *all = [[[NSUserDefaults standardUserDefaults] dictionaryForKey:kUiKey] mutableCopy] ?: [NSMutableDictionary dictionary];
  all[serialKey(m)] = @(ui);
  [[NSUserDefaults standardUserDefaults] setObject:all forKey:kUiKey];
  Screen *s = on[keyOf(m.rect)];
  if (s) {
    [s setUi:ui];
    [self arrangeSoon];  // its size in points changed
  }
  [self refresh];
}

- (void)turnOff:(NSString *)k tellPC:(BOOL)tell {
  Screen *s = on[k];
  if (!s) return;
  [on removeObjectForKey:k];
  if (tell) {
    CtlClose c = {(uint32_t)s.ident};
    [self send:CTL_CLOSE bytes:&c length:sizeof c];
  }
  [s stop];
  [self arrangeSoon];
  [self refresh];
}

- (void)screenGone:(Screen *)s {
  for (NSString *k in on.allKeys)
    if (on[k] == s) [self turnOff:k tellPC:YES];
}

// a new screen takes a moment to come online before it can be placed
- (void)arrangeSoon {
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    arrangeScreens(self->on.allValues, (Edge)[[NSUserDefaults standardUserDefaults] integerForKey:kEdgeKey]);
    [self applyDock];  // the monitor it is kept on may have come or gone
  });
}

// Holds the Dock to the chosen display; when that changes, moves it there.
// A chosen monitor that is off holds it on the laptop meanwhile.
- (void)applyDock {
  NSString *want = [[NSUserDefaults standardUserDefaults] stringForKey:kDockKey];
  CGDirectDisplayID d = 0;
  if (![want isEqual:@"any"]) {
    for (Monitor *m in monitors)
      if ([serialKey(m) isEqual:want]) d = on[keyOf(m.rect)].display;
    if (!d) d = laptopDisplay();
  }
  inputSetDock(d);
  if (d == dockOn) return;
  dockOn = d;
  if (!d) return;
  // a screen just turned on may still be settling into place
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
    if (self->dockOn != d || inputDockDisplay() == d) return;
    printf("dock: moving it to display %u\n", d);
    inputMoveDock(d);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
      CGDirectDisplayID now = inputDockDisplay();
      printf("dock: %s (on display %u)\n", now == d ? "moved" : "did not move", now);
    });
  });
}

- (void)sendOpen:(Screen *)s {
  CtlOpen o = {(uint32_t)s.ident, (int32_t)s.pcRect.origin.x, (int32_t)s.pcRect.origin.y, (int32_t)s.pcRect.size.width,
               (int32_t)s.pcRect.size.height};
  [self send:CTL_OPEN bytes:&o length:sizeof o];
}

#pragma mark control connection

- (void)send:(uint8_t)type bytes:(const void *)p length:(size_t)len {
  int fd = ctlFd;
  if (fd < 0) return;
  NSMutableData *d = [NSMutableData dataWithLength:sizeof(MsgHdr)];
  MsgHdr h = {type, {0, 0, 0}, (uint32_t)len};
  memcpy(d.mutableBytes, &h, sizeof h);
  if (len) [d appendBytes:p length:len];
  dispatch_async(ctlOut, ^{
    size_t off = 0;
    while (off < d.length) {
      ssize_t n = send(fd, (const uint8_t *)d.bytes + off, d.length - off, 0);
      if (n <= 0) return;  // the reader notices the dead connection
      off += (size_t)n;
    }
  });
}

- (bool)serveControl {
  int ls = socket(AF_INET, SOCK_STREAM, 0), one = 1;
  setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
  struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(PROTO_CTL_PORT)};
  inet_pton(AF_INET, macIp.UTF8String, &a.sin_addr);
  if (bind(ls, (struct sockaddr *)&a, sizeof a) || listen(ls, 2)) { close(ls); return false; }
  NSString *peer = pcIp;
  char *k = strdup(key.UTF8String);
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    for (;;) {
      struct sockaddr_in from;
      socklen_t fl = sizeof from;
      int c = accept(ls, (struct sockaddr *)&from, &fl);
      if (c < 0) { usleep(10000); continue; }
      char who[INET_ADDRSTRLEN] = "?";
      inet_ntop(AF_INET, &from.sin_addr, who, sizeof who);
      if (![peer isEqualToString:@(who)]) {
        if (refusalWorthLogging(2)) printf("control: refused %s\n", who);
        close(c);
        continue;
      }
      setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
      setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
      struct timeval tv = {2, 0}, stv = {5, 0};
      setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
      setsockopt(c, SOL_SOCKET, SO_SNDTIMEO, &stv, sizeof stv);
      if (!authAccept(c, k)) {
        if (refusalWorthLogging(3)) printf("control: %s failed the pairing check (a PC without this Mac's key?)\n", who);
        close(c);
        continue;
      }
      tv.tv_sec = 7;  // the PC pings every 2 s
      setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
      dispatch_sync(dispatch_get_main_queue(), ^{ [self pcConnected:c]; });
      [self readControl:c];
      dispatch_async(dispatch_get_main_queue(), ^{ [self pcLost:c]; });
    }
  });
  return true;
}

// control thread: until the connection ends
- (void)readControl:(int)c {
  NSMutableData *buf = [NSMutableData dataWithLength:64 << 10];
  size_t have = 0;
  for (;;) {
    ssize_t n = recv(c, (uint8_t *)buf.mutableBytes + have, buf.length - have, 0);
    if (n <= 0) return;
    have += (size_t)n;
    size_t off = 0;
    for (;;) {
      MsgHdr h;
      const uint8_t *p;
      int r = proto_next((const uint8_t *)buf.bytes + off, have - off, &h, &p);
      if (r < 0) { printf("control: the PC sent something unreadable; dropping it\n"); return; }
      if (r == 0) break;
      NSData *payload = [NSData dataWithBytes:p length:h.len];
      uint8_t type = h.type;
      dispatch_async(dispatch_get_main_queue(), ^{ [self controlMessage:type payload:payload from:c]; });
      off += sizeof h + h.len;
    }
    memmove(buf.mutableBytes, (uint8_t *)buf.bytes + off, have - off);
    have -= off;
  }
}

- (void)pcConnected:(int)c {
  if (ctlFd >= 0) { shutdown(ctlFd, SHUT_RDWR); close(ctlFd); }  // a newer agent replaces an older one
  ctlFd = c;
  reopen = true;  // the agent starts with nothing shown: reopen what is on once it lists its monitors
  if (grace) { dispatch_source_cancel(grace); grace = nil; }
  printf("control: the PC connected\n");
  [self refresh];
}

- (void)pcLost:(int)c {
  if (c != ctlFd) { close(c); return; }  // already replaced
  close(c);
  ctlFd = -1;
  printf("control: lost the PC\n");
  [self refresh];
  if (!on.count) return;
  grace = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
  dispatch_source_set_timer(grace, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kGraceSec * NSEC_PER_SEC)), DISPATCH_TIME_FOREVER, 0);
  dispatch_source_set_event_handler(grace, ^{
    printf("control: the PC stayed away; turning its screens off\n");
    dispatch_source_cancel(self->grace);
    self->grace = nil;
    for (NSString *k in self->on.allKeys) [self turnOff:k tellPC:NO];
  });
  dispatch_resume(grace);
}

- (void)controlMessage:(uint8_t)type payload:(NSData *)p from:(int)c {
  if (c != ctlFd) return;  // from a connection that has since been replaced
  if (type == CTL_MONITORS) {
    NSMutableArray<Monitor *> *list = [NSMutableArray array];
    for (size_t i = 0; i < p.length / sizeof(CtlMonitor); i++) {
      CtlMonitor cm;
      memcpy(&cm, (const uint8_t *)p.bytes + i * sizeof cm, sizeof cm);
      cm.name[sizeof cm.name - 1] = 0;
      if ((double)cm.w * cm.h < kMinPixels) continue;
      Monitor *m = [Monitor new];
      m.rect = CGRectMake(cm.x, cm.y, cm.w, cm.h);
      m.name = @(cm.name).length ? @(cm.name) : [NSString stringWithFormat:@"Monitor %zu", i + 1];
      [list addObject:m];
    }
    [list sortUsingComparator:^NSComparisonResult(Monitor *a, Monitor *b) {
      return a.rect.origin.x < b.rect.origin.x ? NSOrderedAscending : a.rect.origin.x > b.rect.origin.x ? NSOrderedDescending : NSOrderedSame;
    }];
    monitors = list;
    NSMutableSet *keys = [NSMutableSet set];
    for (Monitor *m in list) [keys addObject:keyOf(m.rect)];
    for (NSString *k in on.allKeys)
      if (![keys containsObject:k]) [self turnOff:k tellPC:YES];  // that monitor is gone or moved
    if (reopen) {
      reopen = false;
      for (Screen *s in on.allValues) [self sendOpen:s];
    }
    printf("control: the PC has %lu monitors to offer\n", (unsigned long)list.count);
    [self refresh];
  } else if (type == CTL_CLOSED) {
    CtlClosed cc;
    memcpy(&cc, p.bytes, sizeof cc);
    for (NSString *k in on.allKeys) {
      if (on[k].ident != (int)cc.id) continue;
      printf("control: the PC closed %s (%s)\n", on[k].label.UTF8String, cc.reason == CTL_USER ? "closed there" : "failed");
      [self turnOff:k tellPC:NO];
    }
  }
}
@end

int appMain(void) {
  // Launched from Finder or at login there is no terminal: keep a log instead.
  if (!isatty(STDOUT_FILENO)) {
    NSString *log = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/ScreenStream.log"];
    // one old log is kept, so it can't grow without end
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:log error:nil];
    if (attrs.fileSize > (5u << 20)) {
      NSString *old = [log stringByReplacingOccurrencesOfString:@".log" withString:@".old.log"];
      [[NSFileManager defaultManager] removeItemAtPath:old error:nil];
      [[NSFileManager defaultManager] moveItemAtPath:log toPath:old error:nil];
    }
    freopen(log.UTF8String, "a", stdout);
    dup2(fileno(stdout), STDERR_FILENO);
  }
  setvbuf(stdout, NULL, _IOLBF, 0);
  NSString *bid = [NSBundle mainBundle].bundleIdentifier;
  if (bid && [NSRunningApplication runningApplicationsWithBundleIdentifier:bid].count > 1) {
    printf("already running\n");
    return 0;
  }
  printf("Screen Stream starting\n");
  NSApplication *app = [NSApplication sharedApplication];
  App *d = [App new];
  app.delegate = d;
  [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
  [app run];
  return 0;
}
