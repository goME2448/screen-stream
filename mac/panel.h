// panel: what the menu bar icon opens. A to-scale drawing of the PC's
// monitors, laid out as they sit on the desk; click one to turn it on or off.
#import <AppKit/AppKit.h>

@interface Monitor : NSObject
@property CGRect rect;  // Windows' layout, physical pixels
@property NSString *name;
@property BOOL on;
@property double ui;  // interface size in percent, one of kUiChoices
@property NSString *serial;  // stable across sessions, for settings kept per monitor
@end

// the interface sizes the panel offers, as Windows does: 100% to 200%
static const int kUiChoices[] = {100, 125, 150, 175, 200};

@interface Panel : NSViewController
@property(copy) void (^onToggle)(Monitor *m);
@property(copy) void (^onUi)(Monitor *m, double ui);  // a monitor's right-click menu
@property(copy) void (^onAll)(BOOL turnOn);
@property(copy) void (^onLogin)(BOOL enable);
@property(copy) void (^onAllow)(NSString *settingsPane);
@property(copy) void (^onQuit)(void);
// the PC's Tailscale address as typed; return NO if it isn't one
@property(copy) BOOL (^onAddress)(NSString *address);
// which laptop edge leads onto the PC screens: 0 left, 1 top, 2 right, 3 bottom
@property(nonatomic) NSInteger edge;
@property(copy) void (^onEdge)(NSInteger edge);
// where the Dock stays: "laptop", a monitor's serial, or "any" (macOS's own way)
@property(nonatomic, copy) NSString *dock;
@property(copy) void (^onDock)(NSString *dock);
// the command that sets the PC up, shown while it isn't connected; nil hides it
@property(nonatomic, copy) NSString *pcCommand;
// status: one short line ("Connected", "Waiting for the PC…"); enabled: the
// monitors can be clicked; missing: settings panes still to allow, each
// @{@"title", @"pane"}; askAddress: no PC is set up yet, so ask for its
// address instead of drawing monitors
- (void)showMonitors:(NSArray<Monitor *> *)monitors status:(NSString *)status enabled:(BOOL)enabled
             loginOn:(BOOL)loginOn missing:(NSArray<NSDictionary *> *)missing askAddress:(BOOL)askAddress;
@end
