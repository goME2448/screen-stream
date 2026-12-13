// input: replays the PC's mouse and keyboard on the Mac (see input.m)
#import <CoreGraphics/CoreGraphics.h>
#import <stdbool.h>
// Sets up input once Accessibility is granted; call again until it returns true.
bool inputInit(void);
// Reads one client's input events until it disconnects. Its mouse positions
// are pixels of a w x h stream of the given display.
void inputServe(int fd, CGDirectDisplayID display, int w, int h);
// Keeps the Dock on one display (0 lets it follow the pointer, as macOS does).
void inputSetDock(CGDirectDisplayID d);
// The display the Dock is on now, 0 if it can't be found.
CGDirectDisplayID inputDockDisplay(void);
// Moves the Dock to a display by pushing the pointer against its bottom edge.
void inputMoveDock(CGDirectDisplayID d);
