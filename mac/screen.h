// screen: one Mac virtual screen streamed to one PC monitor (see screen.m).
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

@interface Screen : NSObject
// Makes the virtual display (none in test mode: testDir set), its encoder and
// its capture. name shows in System Settings; serial keeps one identity per PC
// monitor across runs, so macOS remembers each one's settings. ui is the
// interface scale in percent (0: plain 1x; otherwise at least 100). Returns
// nil if macOS refuses.
+ (instancetype)screenWithId:(int)ident width:(int)w height:(int)h name:(NSString *)name serial:(uint32_t)serial
                          hz:(double)hz ui:(double)ui testDir:(const char *)testDir;
- (int)ident;
- (int)width;
- (int)height;
- (CGDirectDisplayID)display;
- (NSString *)label;
// A new interface scale (100 or more), live: macOS lays the screen out again
// and capture keeps fitting it to the monitor. Main queue.
- (void)setUi:(double)ui;
// Tears everything down; the virtual display disappears once in-flight work
// drains. Safe to call twice. Runs on the main queue.
- (void)stop;
- (void)printStats;  // one line covering the time since the last call, if anything happened
// Where this screen's monitor sits in Windows' layout, in the PC's pixels.
@property CGRect pcRect;
// Called on the main queue if the screen dies on its own: macOS removed the
// display, or capture could not be restarted.
@property(copy) void (^onGone)(Screen *s);
@end

// One listening port for every screen. Each connection opens with the PC's
// 8-byte input message of type 0 naming its screen (common/proto.h); lookup
// (called on the main queue) maps that to a live screen. Only peer may
// connect. Returns false if the address can't be bound yet.
// key: the pairing key (common/auth.h), which every connection must prove first.
bool streamServe(const char *ip, int port, const char *peer, const char *key, bool input, Screen * (^lookup)(int ident));

// The Mac's side of the pairing handshake (common/auth.h) on a fresh
// connection whose receive timeout is already short. False: hang up.
bool authAccept(int fd, const char *key);

// At most one line a minute per kind of refusal: anything that can reach a
// port could otherwise grow the log without end. kind: 0 to 3.
bool refusalWorthLogging(int kind);

// Which of the laptop's edges leads onto the PC screens (the panel's choice).
typedef NS_ENUM(NSInteger, Edge) { EdgeLeft, EdgeTop, EdgeRight, EdgeBottom };

// Lays the screens out on the Mac the way their monitors sit on the PC: a row,
// left to right as on the desk, each at its monitor's height relative to the
// PC's main monitor, against the laptop's chosen edge. For this login session.
void arrangeScreens(NSArray<Screen *> *screens, Edge edge);
