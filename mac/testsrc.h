#import <CoreVideo/CoreVideo.h>
#import <dispatch/dispatch.h>

// A synthetic screen standing in for the virtual display and ScreenCaptureKit,
// so the whole pipeline can be checked without putting anything on a real
// screen. Frames are delivered on q, only when something changed. The exact
// final frame is written to <dir>/final.bgra once the script goes still.
void testSourceStart(int w, int h, double hz, const char *dir, dispatch_queue_t q, void (^deliver)(CVPixelBufferRef pb));
