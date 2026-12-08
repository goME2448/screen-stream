// screenstream: with no arguments, the menu bar app (app.m). With --test, the
// pipeline on synthetic screens, for tests/client.c; nothing touches the real
// displays or input.
//
//   screenstream --test <dir> [--port <n>] --screen <id>:<w>x<h> [--screen ...]
//     serves on 127.0.0.1 (default port 47800) to 127.0.0.1 only, paired
//     with AUTH_TEST_KEY (common/auth.h); each
//     screen's truth goes to <dir>/<id>
//
//   screenstream --preview <dir>
//     the menu bar panel drawn offscreen as PNGs (panel.m)
#import <Foundation/Foundation.h>
#import "../common/auth.h"
#import "screen.h"

int appMain(void);
int panelPreview(const char *dir);

static int testMain(int argc, const char **argv) {
  setvbuf(stdout, NULL, _IOLBF, 0);
  const char *dir = argc > 2 ? argv[2] : NULL;
  int port = 47800;
  NSMutableArray<Screen *> *screens = [NSMutableArray array];
  for (int i = 3; i + 1 < argc; i += 2) {
    const char *k = argv[i], *v = argv[i + 1];
    if (!strcmp(k, "--port")) port = atoi(v);
    else if (!strcmp(k, "--screen")) {
      int ident, w, h;
      if (sscanf(v, "%d:%dx%d", &ident, &w, &h) != 3 || ident < 1 || ident > 65535 || w < 64 || h < 64 || w > 8192 ||
          h > 8192 || (w & 1) || (h & 1)) {
        fprintf(stderr, "bad --screen %s\n", v);
        return 2;
      }
      Screen *s = [Screen screenWithId:ident width:w height:h name:@"test" serial:(uint32_t)ident hz:60 ui:0 testDir:dir];
      if (!s) return 1;
      [screens addObject:s];
    } else {
      fprintf(stderr, "unknown option %s\n", k);
      return 2;
    }
  }
  if (!dir || !screens.count) {
    fprintf(stderr, "usage: screenstream --test <dir> [--port <n>] --screen <id>:<w>x<h> [--screen ...]\n");
    return 2;
  }
  if (!streamServe("127.0.0.1", port, "127.0.0.1", AUTH_TEST_KEY, false, ^Screen *(int ident) {
        for (Screen *s in screens) if (s.ident == ident) return s;
        return nil;
      })) {
    perror("bind");
    return 1;
  }
  for (Screen *s in screens) printf("%s: screen %d on 127.0.0.1:%d\n", s.label.UTF8String, s.ident, port);
  printf("listening\n");
  [NSTimer scheduledTimerWithTimeInterval:5 repeats:YES block:^(NSTimer *t) {
    for (Screen *s in screens) [s printStats];
  }];
  CFRunLoopRun();
  return 0;
}

int main(int argc, const char **argv) {
  @autoreleasepool {
    if (argc > 1 && !strcmp(argv[1], "--test")) return testMain(argc, argv);
    if (argc > 2 && !strcmp(argv[1], "--preview")) return panelPreview(argv[2]);
    return appMain();
  }
}
