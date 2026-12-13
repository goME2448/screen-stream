// panel: what the menu bar icon opens (see panel.h). Native AppKit, system
// colors and fonts, so it follows light/dark mode and the Mac's accent color.
#import "panel.h"

// Tokens: every size, font and color the panel uses.
static const CGFloat kWidth = 420;       // panel content width; wide enough to label the portrait monitor
static const CGFloat kInset = 16;        // panel edge padding
static const CGFloat kDiagramMaxH = 170;
static const CGFloat kGap = 4;           // between neighboring monitors, so each reads as its own
static const CGFloat kRadius = 5;
static NSFont *titleFont(void) { return [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold]; }
static NSFont *smallFont(void) { return [NSFont systemFontOfSize:11]; }
static NSFont *nameFont(void) { return [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold]; }
static NSFont *sizeFont(void) { return [NSFont monospacedDigitSystemFontOfSize:10 weight:NSFontWeightRegular]; }
static NSColor *onFill(void) { return [NSColor controlAccentColor]; }
static NSColor *onText(void) { return [NSColor whiteColor]; }
static NSColor *offFill(void) { return [[NSColor labelColor] colorWithAlphaComponent:0.06]; }
static NSColor *offFillHover(void) { return [[NSColor labelColor] colorWithAlphaComponent:0.13]; }
static NSColor *offEdge(void) { return [[NSColor labelColor] colorWithAlphaComponent:0.28]; }
static NSColor *offText(void) { return [NSColor secondaryLabelColor]; }
static const CGFloat kDisabledAlpha = 0.4;

@implementation Monitor
@end

#pragma mark the drawing

@interface MonitorsView : NSView
@property(nonatomic) NSArray<Monitor *> *monitors;
@property(nonatomic) BOOL enabled;
@property(copy) void (^onClick)(Monitor *m);
@property(copy) void (^onUi)(Monitor *m, double ui);
@end

@implementation MonitorsView {
  NSInteger hover;
}

- (instancetype)initWithFrame:(NSRect)f {
  if ((self = [super initWithFrame:f])) hover = -1;
  return self;
}

- (BOOL)isFlipped { return YES; }  // y down, like Windows' layout

- (void)setMonitors:(NSArray<Monitor *> *)m {
  _monitors = m;
  [self invalidateIntrinsicContentSize];
  [self.window invalidateCursorRectsForView:self];
  self.needsDisplay = YES;
}

- (void)setEnabled:(BOOL)e {
  _enabled = e;
  [self.window invalidateCursorRectsForView:self];
  self.needsDisplay = YES;
}

- (NSRect)bounding {
  NSRect u = NSZeroRect;
  for (Monitor *m in _monitors) u = NSIsEmptyRect(u) ? m.rect : NSUnionRect(u, m.rect);
  return u;
}

- (CGFloat)scaleFor:(NSRect)u {
  if (NSIsEmptyRect(u)) return 0;
  return MIN((kWidth - 2 * kInset) / u.size.width, kDiagramMaxH / u.size.height);
}

- (NSSize)intrinsicContentSize {
  NSRect u = [self bounding];
  CGFloat k = [self scaleFor:u];
  return NSMakeSize(kWidth - 2 * kInset, k ? ceil(u.size.height * k) : 60);
}

// each monitor's rectangle in the view: to scale, centered, pulled in by half
// the gap on every side
- (NSRect)frameOf:(Monitor *)m {
  NSRect u = [self bounding];
  CGFloat k = [self scaleFor:u];
  CGFloat ox = (self.bounds.size.width - u.size.width * k) / 2;
  NSRect r = NSMakeRect(ox + (m.rect.origin.x - u.origin.x) * k, (m.rect.origin.y - u.origin.y) * k, m.rect.size.width * k,
                        m.rect.size.height * k);
  return NSInsetRect(r, kGap / 2, kGap / 2);
}

- (void)drawRect:(NSRect)dirty {
  if (!_monitors.count) {
    NSDictionary *a = @{NSFontAttributeName : smallFont(), NSForegroundColorAttributeName : [NSColor tertiaryLabelColor]};
    NSString *s = @"No monitors yet";
    NSSize sz = [s sizeWithAttributes:a];
    [s drawAtPoint:NSMakePoint((self.bounds.size.width - sz.width) / 2, (self.bounds.size.height - sz.height) / 2) withAttributes:a];
    return;
  }
  CGContextRef cg = NSGraphicsContext.currentContext.CGContext;
  CGContextSaveGState(cg);
  if (!_enabled) CGContextSetAlpha(cg, kDisabledAlpha);
  CGContextBeginTransparencyLayer(cg, NULL);
  for (NSUInteger i = 0; i < _monitors.count; i++) {
    Monitor *m = _monitors[i];
    NSRect r = [self frameOf:m];
    bool hot = _enabled && (NSInteger)i == hover;
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:r xRadius:kRadius yRadius:kRadius];
    if (m.on) {
      [(hot ? [onFill() blendedColorWithFraction:0.15 ofColor:[NSColor blackColor]] : onFill()) setFill];
      [p fill];
    } else {
      [(hot ? offFillHover() : offFill()) setFill];
      [p fill];
      NSBezierPath *edge = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(r, 0.5, 0.5) xRadius:kRadius - 0.5 yRadius:kRadius - 0.5];
      edge.lineWidth = 1;
      [offEdge() setStroke];
      [edge stroke];
    }
    [self drawLabelFor:m in:r];
  }
  CGContextEndTransparencyLayer(cg);
  CGContextRestoreGState(cg);
}

// the monitor's name, pixels and interface size, centered. Short of room the
// interface size joins the pixels' line, and short of more that line goes.
- (void)drawLabelFor:(Monitor *)m in:(NSRect)r {
  NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
  ps.alignment = NSTextAlignmentCenter;
  ps.lineBreakMode = NSLineBreakByTruncatingTail;
  NSColor *c = m.on ? onText() : offText();
  NSDictionary *na = @{NSFontAttributeName : nameFont(), NSForegroundColorAttributeName : c, NSParagraphStyleAttributeName : ps};
  NSDictionary *sa = @{
    NSFontAttributeName : sizeFont(),
    NSForegroundColorAttributeName : [c colorWithAlphaComponent:m.on ? 0.8 : 0.85],
    NSParagraphStyleAttributeName : ps
  };
  NSString *size = [NSString stringWithFormat:@"%d × %d", (int)m.rect.size.width, (int)m.rect.size.height];
  NSString *ui = [NSString stringWithFormat:@"%g%%", m.ui];
  CGFloat nh = ceil(nameFont().ascender - nameFont().descender + nameFont().leading);
  CGFloat sh = ceil(sizeFont().ascender - sizeFont().descender + sizeFont().leading);
  CGFloat w = r.size.width - 8;
  int lines = r.size.height >= nh + 2 * sh + 12 ? 3 : r.size.height >= nh + sh + 10 ? 2 : 1;
  if (lines == 2) size = [NSString stringWithFormat:@"%@ · %@", size, ui];
  CGFloat top = r.origin.y + (r.size.height - (nh + (lines - 1) * (sh + 1))) / 2;
  [m.name drawInRect:NSMakeRect(r.origin.x + 4, top, w, nh) withAttributes:na];
  if (lines > 1) [size drawInRect:NSMakeRect(r.origin.x + 4, top + nh + 1, w, sh) withAttributes:sa];
  if (lines > 2) [ui drawInRect:NSMakeRect(r.origin.x + 4, top + nh + sh + 2, w, sh) withAttributes:sa];
}

- (NSInteger)indexAt:(NSPoint)p {
  for (NSUInteger i = 0; i < _monitors.count; i++)
    if (NSPointInRect(p, [self frameOf:_monitors[i]])) return (NSInteger)i;
  return -1;
}

- (void)mouseDown:(NSEvent *)e {
  if (!_enabled) return;
  if (e.modifierFlags & NSEventModifierFlagControl) {
    NSMenu *menu = [self menuForEvent:e];
    if (menu) [NSMenu popUpContextMenu:menu withEvent:e forView:self];
    return;
  }
  NSInteger i = [self indexAt:[self convertPoint:e.locationInWindow fromView:nil]];
  if (i >= 0 && _onClick) _onClick(_monitors[i]);
}

// right-click (or Control-click) a monitor: its interface size
- (NSMenu *)menuForEvent:(NSEvent *)e {
  if (!_enabled) return nil;
  NSInteger i = [self indexAt:[self convertPoint:e.locationInWindow fromView:nil]];
  if (i < 0) return nil;
  Monitor *m = _monitors[i];
  NSMenu *menu = [NSMenu new];
  [menu addItem:[NSMenuItem sectionHeaderWithTitle:[NSString stringWithFormat:@"%@: interface size", m.name]]];
  for (size_t k = 0; k < sizeof kUiChoices / sizeof *kUiChoices; k++) {
    NSMenuItem *it = [menu addItemWithTitle:[NSString stringWithFormat:@"%d%%", kUiChoices[k]] action:@selector(uiChosen:)
                              keyEquivalent:@""];
    it.target = self;
    it.tag = kUiChoices[k];
    it.representedObject = m;
    it.state = (int)m.ui == kUiChoices[k] ? NSControlStateValueOn : NSControlStateValueOff;
  }
  return menu;
}

- (void)uiChosen:(NSMenuItem *)it {
  if (_onUi) _onUi(it.representedObject, it.tag);
}

- (void)updateTrackingAreas {
  for (NSTrackingArea *t in self.trackingAreas) [self removeTrackingArea:t];
  [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:self.bounds
                                                     options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways
                                                       owner:self
                                                    userInfo:nil]];
  [super updateTrackingAreas];
}

- (void)mouseMoved:(NSEvent *)e {
  NSInteger i = [self indexAt:[self convertPoint:e.locationInWindow fromView:nil]];
  if (i != hover) { hover = i; self.needsDisplay = YES; }
}

- (void)mouseExited:(NSEvent *)e {
  hover = -1;
  self.needsDisplay = YES;
}

- (void)resetCursorRects {
  [self removeAllToolTips];
  if (!_enabled) return;
  for (Monitor *m in _monitors) {
    [self addCursorRect:[self frameOf:m] cursor:[NSCursor pointingHandCursor]];
    [self addToolTipRect:[self frameOf:m] owner:@"Click to turn on or off. Right-click to change its interface size." userData:NULL];
  }
}
@end

#pragma mark the panel

static NSTextField *label(NSString *s, NSFont *f, NSColor *c) {
  NSTextField *t = [NSTextField labelWithString:s];
  t.font = f;
  t.textColor = c;
  return t;
}

static NSStackView *row(NSArray<NSView *> *views) {
  NSStackView *r = [NSStackView stackViewWithViews:views];
  r.orientation = NSUserInterfaceLayoutOrientationHorizontal;
  r.alignment = NSLayoutAttributeCenterY;
  r.distribution = NSStackViewDistributionFill;  // the first view stretches, the last sits at the right edge
  r.spacing = 8;
  return r;
}

@implementation Panel {
  NSStackView *stack, *missingRows, *setup, *actions, *edgeRow, *dockRow, *pcSetup;
  NSTextField *command;
  NSSegmentedControl *edgeControl;
  NSPopUpButton *dockMenu;
  NSTextField *status, *count, *address, *addressHint;
  MonitorsView *diagram;
  NSButton *all, *login;
  NSArray<Monitor *> *monitors;
}

- (void)loadView {
  NSTextField *title = label(@"PC screens", titleFont(), [NSColor labelColor]);
  [title setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
  status = label(@"", smallFont(), [NSColor secondaryLabelColor]);
  NSStackView *head = row(@[ title, status ]);

  missingRows = [NSStackView new];
  missingRows.orientation = NSUserInterfaceLayoutOrientationVertical;
  missingRows.alignment = NSLayoutAttributeLeading;
  missingRows.spacing = 6;

  // first run: the PC's address, which is also the only machine let in
  NSTextField *ask = label(@"The PC's Tailscale address", smallFont(), [NSColor labelColor]);
  address = [NSTextField textFieldWithString:@""];
  address.placeholderString = @"100.x.y.z";
  address.target = self;
  address.action = @selector(addressEntered:);
  [address setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
  NSButton *connect = [NSButton buttonWithTitle:@"Connect" target:self action:@selector(addressEntered:)];
  addressHint = label(@"", smallFont(), [NSColor secondaryLabelColor]);
  setup = [NSStackView stackViewWithViews:@[ ask, row(@[ address, connect ]), addressHint ]];
  setup.orientation = NSUserInterfaceLayoutOrientationVertical;
  setup.alignment = NSLayoutAttributeLeading;
  setup.spacing = 6;
  for (NSView *v in setup.arrangedSubviews) [v.widthAnchor constraintEqualToConstant:kWidth - 2 * kInset].active = YES;

  // the PC's half: the installer, with this Mac's address and pairing key
  NSTextField *pcAsk = label(@"On the PC, in the folder with macscreen.exe, run:", smallFont(), [NSColor secondaryLabelColor]);
  command = [NSTextField wrappingLabelWithString:@""];
  command.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
  command.selectable = YES;
  NSButton *copy = [NSButton buttonWithTitle:@"Copy" target:self action:@selector(copyCommand:)];
  copy.controlSize = NSControlSizeSmall;
  copy.font = smallFont();
  pcSetup = [NSStackView stackViewWithViews:@[ pcAsk, command, copy ]];
  pcSetup.orientation = NSUserInterfaceLayoutOrientationVertical;
  pcSetup.alignment = NSLayoutAttributeLeading;
  pcSetup.spacing = 6;
  for (NSView *v in @[ pcAsk, command ]) [v.widthAnchor constraintEqualToConstant:kWidth - 2 * kInset].active = YES;

  diagram = [MonitorsView new];
  __weak Panel *ws = self;
  diagram.onClick = ^(Monitor *m) { if (ws.onToggle) ws.onToggle(m); };
  diagram.onUi = ^(Monitor *m, double ui) { if (ws.onUi) ws.onUi(m, ui); };

  count = label(@"", smallFont(), [NSColor secondaryLabelColor]);
  [count setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
  all = [NSButton buttonWithTitle:@"Turn all on" target:self action:@selector(allClicked:)];
  all.controlSize = NSControlSizeRegular;
  actions = row(@[ count, all ]);

  // the laptop edge a window is dragged across to reach the PC
  NSTextField *edgeLabel = label(@"Laptop edge to drag across", smallFont(), [NSColor secondaryLabelColor]);
  [edgeLabel setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
  edgeControl = [NSSegmentedControl segmentedControlWithLabels:@[ @"Left", @"Top", @"Right", @"Bottom" ]
                                                  trackingMode:NSSegmentSwitchTrackingSelectOne
                                                        target:self
                                                        action:@selector(edgeClicked:)];
  edgeControl.controlSize = NSControlSizeSmall;
  edgeControl.font = smallFont();
  edgeControl.selectedSegment = _edge;
  edgeRow = row(@[ edgeLabel, edgeControl ]);

  NSTextField *dockLabel = label(@"Dock stays on", smallFont(), [NSColor secondaryLabelColor]);
  [dockLabel setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
  dockMenu = [NSPopUpButton new];
  dockMenu.controlSize = NSControlSizeSmall;
  dockMenu.font = smallFont();
  dockMenu.target = self;
  dockMenu.action = @selector(dockPicked:);
  dockRow = row(@[ dockLabel, dockMenu ]);

  NSBox *rule = [NSBox new];
  rule.boxType = NSBoxSeparator;

  login = [NSButton checkboxWithTitle:@"Open at login" target:self action:@selector(loginClicked:)];
  login.font = smallFont();
  login.controlSize = NSControlSizeSmall;
  [login setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
  NSButton *quit = [NSButton buttonWithTitle:@"Quit" target:self action:@selector(quitClicked:)];
  quit.controlSize = NSControlSizeSmall;
  quit.font = smallFont();
  quit.bezelStyle = NSBezelStyleInline;
  NSStackView *foot = row(@[ login, quit ]);

  stack = [NSStackView stackViewWithViews:@[ head, missingRows, setup, pcSetup, diagram, actions, edgeRow, dockRow, rule, foot ]];
  stack.orientation = NSUserInterfaceLayoutOrientationVertical;
  stack.alignment = NSLayoutAttributeLeading;
  stack.spacing = 12;
  stack.edgeInsets = NSEdgeInsetsMake(14, kInset, 12, kInset);
  [stack setCustomSpacing:8 afterView:rule];
  for (NSView *v in @[ head, missingRows, setup, pcSetup, diagram, actions, edgeRow, dockRow, rule, foot ])
    [v.widthAnchor constraintEqualToConstant:kWidth - 2 * kInset].active = YES;
  self.view = stack;
}

- (void)showMonitors:(NSArray<Monitor *> *)m status:(NSString *)s enabled:(BOOL)enabled loginOn:(BOOL)loginOn
             missing:(NSArray<NSDictionary *> *)missing askAddress:(BOOL)askAddress {
  [self view];
  setup.hidden = !askAddress;
  pcSetup.hidden = !_pcCommand;
  command.stringValue = _pcCommand ?: @"";
  // nothing to draw yet: the setup steps are the whole panel
  diagram.hidden = actions.hidden = edgeRow.hidden = dockRow.hidden = askAddress || (_pcCommand && !m.count);
  if (askAddress && !addressHint.stringValue.length) [self hint:NO];
  monitors = m;
  [self fillDockMenu];
  status.stringValue = s;
  diagram.monitors = m;
  diagram.enabled = enabled;
  NSUInteger n = 0;
  for (Monitor *x in m) n += x.on;
  bool allOn = m.count && n == m.count;
  count.stringValue = !m.count ? @"" : [NSString stringWithFormat:@"%lu of %lu on", (unsigned long)n, (unsigned long)m.count];
  all.title = allOn ? @"Turn all off" : @"Turn all on";
  all.enabled = enabled && m.count;
  login.state = loginOn ? NSControlStateValueOn : NSControlStateValueOff;
  for (NSView *v in missingRows.arrangedSubviews) [v removeFromSuperview];
  for (NSDictionary *d in missing) {
    NSButton *b = [NSButton buttonWithTitle:d[@"title"] target:self action:@selector(allowClicked:)];
    b.identifier = d[@"pane"];
    [missingRows addArrangedSubview:b];
  }
  missingRows.hidden = !missing.count;
  [stack layoutSubtreeIfNeeded];
  self.preferredContentSize = stack.fittingSize;
}

- (void)allClicked:(id)sender {
  NSUInteger n = 0;
  for (Monitor *x in monitors) n += x.on;
  if (_onAll) _onAll(n < monitors.count);
}
- (void)hint:(BOOL)wrong {
  addressHint.stringValue = wrong ? @"That isn't a Tailscale address: four numbers, starting with 100."
                                  : @"Tailscale's menu on the PC shows it. Only this address can connect.";
  addressHint.textColor = wrong ? [NSColor systemRedColor] : [NSColor secondaryLabelColor];
}

- (void)addressEntered:(id)sender {
  NSString *a = [address.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
  [self hint:!(_onAddress && _onAddress(a))];
}

- (void)setEdge:(NSInteger)e {
  _edge = e;
  edgeControl.selectedSegment = e;  // nil before the view loads; loadView reads _edge
}

- (void)edgeClicked:(NSSegmentedControl *)c {
  _edge = c.selectedSegment;
  if (_onEdge) _onEdge(_edge);
}

// The laptop, each PC monitor (one that is off holds the Dock on the laptop
// until it is turned on), and macOS's own follow-the-pointer.
- (void)fillDockMenu {
  [dockMenu removeAllItems];
  NSMutableArray *items = [NSMutableArray arrayWithObject:@[ @"Laptop", @"laptop" ]];
  for (Monitor *x in monitors) if (x.serial) [items addObject:@[ x.name ?: @"Monitor", x.serial ]];
  [items addObject:@[ @"Any screen", @"any" ]];
  for (NSArray *it in items) {
    [dockMenu addItemWithTitle:it[0]];
    dockMenu.lastItem.representedObject = it[1];
    if ([it[1] isEqual:_dock]) [dockMenu selectItem:dockMenu.lastItem];
  }
  if (!dockMenu.selectedItem.representedObject || ![dockMenu.selectedItem.representedObject isEqual:_dock]) [dockMenu selectItemAtIndex:0];
}

- (void)setDock:(NSString *)d {
  _dock = [d copy];
  [self fillDockMenu];  // nil before the view loads; showMonitors fills it
}

- (void)dockPicked:(NSPopUpButton *)b {
  _dock = b.selectedItem.representedObject;
  if (_onDock) _onDock(_dock);
}

- (void)copyCommand:(id)sender {
  [NSPasteboard.generalPasteboard clearContents];
  [NSPasteboard.generalPasteboard setString:_pcCommand ?: @"" forType:NSPasteboardTypeString];
}

- (void)loginClicked:(NSButton *)b { if (_onLogin) _onLogin(b.state == NSControlStateValueOn); }
- (void)allowClicked:(NSButton *)b { if (_onAllow) _onAllow(b.identifier); }
- (void)quitClicked:(id)sender { if (_onQuit) _onQuit(); }
@end

#pragma mark preview

// screenstream --preview <dir>: the panel drawn offscreen in light and dark,
// in a few states, as PNGs, so a change can be checked without the menu bar.
@interface PreviewBackdrop : NSView
@end
@implementation PreviewBackdrop
- (void)drawRect:(NSRect)r {
  [[NSColor windowBackgroundColor] setFill];
  NSRectFill(r);
}
@end

static Monitor *mon(int x, int y, int w, int h, NSString *name, BOOL on) {
  Monitor *m = [Monitor new];
  m.rect = CGRectMake(x, y, w, h);
  m.name = name;
  m.on = on;
  m.ui = 125;
  m.serial = name;
  return m;
}

int panelPreview(const char *dir) {
  [NSApplication sharedApplication];
  // a three-monitor desk: portrait, ultrawide, a small 1080p
  NSArray *desk = @[
    mon(-1440, -621, 1440, 2560, @"Monitor 1", YES), mon(0, 0, 3440, 1440, @"Monitor 2", YES),
    mon(3440, -225, 1920, 1080, @"Monitor 3", NO)
  ];
  struct { const char *name; NSString *status; BOOL enabled; NSArray *missing; } states[] = {
    {"connected", @"Connected", YES, @[]},
    {"waiting", @"Waiting for the PC…", NO, @[]},
    {"permissions", @"Connected", YES, @[ @{@"title" : @"Allow Screen Recording, then reopen…", @"pane" : @"x"} ]},
    {"setup", @"Set up", NO, @[]},
    {"pairing", @"Waiting for the PC at 100.101.102.103…", NO, @[]},
  };
  for (NSString *look in @[ NSAppearanceNameAqua, NSAppearanceNameDarkAqua ]) {
    for (size_t i = 0; i < sizeof states / sizeof *states; i++) {
      Panel *p = [Panel new];
      p.edge = 1;  // top
      NSView *back = [PreviewBackdrop new];
      back.appearance = [NSAppearance appearanceNamed:look];
      bool setupState = !strcmp(states[i].name, "setup"), pairing = !strcmp(states[i].name, "pairing");
      if (pairing)
        p.pcCommand = @"powershell -ExecutionPolicy Bypass -File install-agent.ps1 -Mac 100.104.105.106 -Key 7KQ2M-XR4TD-9HWBN-C3PZF-0VJ8A";
      [p showMonitors:setupState || pairing ? @[] : desk status:states[i].status enabled:states[i].enabled loginOn:YES
              missing:states[i].missing askAddress:setupState];
      NSSize sz = p.preferredContentSize;
      back.frame = NSMakeRect(0, 0, sz.width, sz.height);
      p.view.frame = back.bounds;
      [back addSubview:p.view];
      [back layoutSubtreeIfNeeded];
      NSBitmapImageRep *rep = [back bitmapImageRepForCachingDisplayInRect:back.bounds];
      [back cacheDisplayInRect:back.bounds toBitmapImageRep:rep];
      NSString *path = [NSString stringWithFormat:@"%s/%s-%@.png", dir, states[i].name,
                                                  [look isEqual:NSAppearanceNameAqua] ? @"light" : @"dark"];
      [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:path atomically:YES];
      printf("%s\n", path.UTF8String);
    }
  }
  return 0;
}
