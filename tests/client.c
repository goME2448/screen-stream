// client: stands in for the PC player on the Mac and checks what it would show.
//
//   client <port> <screen id> <truth dir> <seconds>
//     Connects to `screenstream --test`, names its screen, applies every message the way
//     the player does, and checks two things against the sender's truth:
//       1. at every video frame, each tile held exactly equals that frame's
//          real content (an exact copy that outlived a change would freeze a
//          stale patch over moving video);
//       2. once the screen is still, every tile is exact and the picture
//          equals the screen bit for bit.
//     Writes the HEVC to <dir>/video.hevc for a color check with ffmpeg.
//
//   client compare <a.bgra> <b.bgra> <w> <h>
//     Per-channel mean and worst error and PSNR between two raw BGRA frames.
#include <arpa/inet.h>
#include <math.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>
#include "../common/auth.h"
#include "../common/proto.h"
#include "../common/tilecodec.h"

static uint8_t *load(const char *path, size_t n) {
  FILE *f = fopen(path, "rb");
  if (!f) { printf("can't open %s\n", path); exit(1); }
  uint8_t *b = malloc(n);
  if (fread(b, 1, n, f) != n) { printf("%s is short\n", path); exit(1); }
  fclose(f);
  return b;
}

static int compare(const char *pa, const char *pb, int w, int h) {
  size_t n = (size_t)w * h;
  uint8_t *a = load(pa, n * 4), *b = load(pb, n * 4);
  double sum[3] = {0}, sq = 0;
  int worst[3] = {0};
  size_t differ = 0;
  for (size_t i = 0; i < n; i++) {
    int any = 0;
    for (int c = 0; c < 3; c++) {
      int d = (int)b[i * 4 + c] - a[i * 4 + c];
      sum[c] += d; sq += (double)d * d;
      if (abs(d) > worst[c]) worst[c] = abs(d);
      any |= d != 0;
    }
    differ += any;
  }
  double mse = sq / (n * 3.0);
  printf("mean error R %+.3f G %+.3f B %+.3f, worst R %d G %d B %d, PSNR %.2f dB, %.2f%% of pixels differ\n", sum[2] / n,
         sum[1] / n, sum[0] / n, worst[2], worst[1], worst[0], mse ? 10 * log10(255.0 * 255.0 / mse) : INFINITY,
         100.0 * differ / n);
  return 0;
}

typedef struct { uint32_t seq; int n; uint16_t *tile; uint64_t *hash; } Check;

int main(int argc, char **argv) {
  if (argc == 6 && !strcmp(argv[1], "compare")) return compare(argv[2], argv[3], atoi(argv[4]), atoi(argv[5]));
  if (argc != 5) { printf("usage: client <port> <screen id> <truth dir> <seconds> | client compare a b w h\n"); return 2; }
  int ident = atoi(argv[2]);
  const char *dir = argv[3];
  double seconds = atof(argv[4]);
  int s = socket(AF_INET, SOCK_STREAM, 0);
  struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(atoi(argv[1]))};
  inet_pton(AF_INET, "127.0.0.1", &a.sin_addr);
  if (connect(s, (struct sockaddr *)&a, sizeof a)) { perror("connect"); return 1; }
  // the PC's half of the pairing handshake (common/auth.h), with the test key
  uint8_t hello[AUTH_HELLO], reply[AUTH_REPLY], mac[AUTH_TAG], want[AUTH_TAG];
  if (recv(s, hello, sizeof hello, MSG_WAITALL) != sizeof hello || memcmp(hello, AUTH_MAGIC, 4)) { printf("no pairing hello\n"); return 1; }
  arc4random_buf(reply, AUTH_NONCE);
  auth_tag(AUTH_TEST_KEY, "pc", hello + 4, reply, reply + AUTH_NONCE);
  send(s, reply, sizeof reply, 0);
  auth_tag(AUTH_TEST_KEY, "mac", hello + 4, reply, want);
  if (recv(s, mac, sizeof mac, MSG_WAITALL) != sizeof mac || !auth_same(mac, want, AUTH_TAG)) { printf("the sender failed the pairing check\n"); return 1; }
  uint8_t pick[8] = {0, 0, (uint8_t)ident, (uint8_t)(ident >> 8), 0, 0, 0, 0};  // type 0: which screen (common/proto.h)
  send(s, pick, sizeof pick, 0);
  char path[1024];
  snprintf(path, sizeof path, "%s/video.hevc", dir);
  FILE *vid = fopen(path, "wb");

  size_t cap = 1 << 24, have = 0;
  uint8_t *buf = malloc(cap);
  int W = 0, H = 0, cols = 0, rows = 0, tiles = 0;
  uint8_t *canvas = NULL, *valid = NULL;
  static uint8_t tilebuf[TILE * TILE * 4];
  Check *checks = NULL;
  int nchecks = 0, bad = 0, msgs = 0, ninval = 0, ntiles = 0, nvideo = 0, first = 1;
  size_t tileBytes = 0, videoBytes = 0;
  struct timespec t0, t;
  clock_gettime(CLOCK_MONOTONIC, &t0);
  for (;;) {
    clock_gettime(CLOCK_MONOTONIC, &t);
    double el = t.tv_sec - t0.tv_sec + (t.tv_nsec - t0.tv_nsec) / 1e9;
    if (el >= seconds) break;
    struct pollfd p = {s, POLLIN, 0};
    if (poll(&p, 1, 50) <= 0) continue;
    if (have == cap) { cap *= 2; buf = realloc(buf, cap); }
    ssize_t n = recv(s, buf + have, cap - have, 0);
    if (n <= 0) { printf("sender closed the connection\n"); break; }
    have += (size_t)n;
    size_t off = 0;
    for (;;) {
      MsgHdr h;
      const uint8_t *pl;
      int r = proto_next(buf + off, have - off, &h, &pl);
      if (r == 0) break;
      if (r < 0) { printf("FAIL: corrupt stream after %d messages\n", msgs); return 1; }
      msgs++;
      if (first && h.type != MSG_HELLO) { printf("FAIL: first message was type %d, not HELLO\n", h.type); return 1; }
      first = 0;
      if (h.type == MSG_HELLO) {
        MsgHello hello;
        memcpy(&hello, pl, sizeof hello);
        if (hello.magic != PROTO_MAGIC || hello.version != PROTO_VERSION || hello.tile != TILE) { printf("FAIL: bad HELLO\n"); return 1; }
        W = hello.w; H = hello.h; cols = (W + TILE - 1) / TILE; rows = (H + TILE - 1) / TILE; tiles = cols * rows;
        canvas = calloc((size_t)W * H, 4); valid = calloc(tiles, 1);
        printf("hello: %dx%d, %d tiles\n", W, H, tiles);
      } else if (h.type == MSG_INVAL) {
        for (uint32_t i = 0; i < h.len / 2; i++) {
          uint16_t k; memcpy(&k, pl + i * 2, 2);
          if (k >= tiles) { printf("FAIL: INVAL of tile %d\n", k); return 1; }
          valid[k] = 0; ninval++;
        }
      } else if (h.type == MSG_TILE) {
        MsgTile th; memcpy(&th, pl, sizeof th);
        if (th.tx >= cols || th.ty >= rows) { printf("FAIL: tile (%d,%d) off the grid\n", th.tx, th.ty); return 1; }
        int tw = proto_tile_w(W, th.tx), tt = proto_tile_h(H, th.ty);
        if (!tc_decode(pl + sizeof th, h.len - sizeof th, tilebuf, (size_t)tw * 4, tw, tt)) { printf("FAIL: tile didn't decode\n"); return 1; }
        for (int y = 0; y < tt; y++)
          memcpy(canvas + ((size_t)(th.ty * TILE + y) * W + th.tx * TILE) * 4, tilebuf + (size_t)y * tw * 4, (size_t)tw * 4);
        valid[th.ty * cols + th.tx] = 1;
        ntiles++; tileBytes += h.len;
      } else if (h.type == MSG_VIDEO) {
        uint32_t seq; memcpy(&seq, pl, 4);
        fwrite(pl + 4, 1, h.len - 4, vid);
        nvideo++; videoBytes += h.len;
        Check *c;
        checks = realloc(checks, sizeof *checks * (nchecks + 1));
        c = &checks[nchecks++];
        c->seq = seq; c->n = 0; c->tile = malloc(tiles * 2); c->hash = malloc(tiles * 8);
        for (int i = 0; i < tiles; i++) {
          if (!valid[i]) continue;
          int tx = i % cols, ty = i / cols;
          c->tile[c->n] = (uint16_t)i;
          c->hash[c->n++] = proto_tile_hash(canvas + ((size_t)ty * TILE * W + tx * TILE) * 4, (size_t)W * 4, proto_tile_w(W, tx), proto_tile_h(H, ty));
        }
      }
      off += sizeof h + h.len;
    }
    memmove(buf, buf + off, have - off);
    have -= off;
  }
  close(s); fclose(vid);
  if (!tiles) { printf("FAIL: never got HELLO\n"); return 1; }
  printf("received %d messages: %d video frames (%.1f MB), %d tiles (%.1f MB), %d tile drops\n", msgs, nvideo, videoBytes / 1e6,
         ntiles, tileBytes / 1e6, ninval);

  // 1. no stale exact tile at any video frame
  snprintf(path, sizeof path, "%s/hashes.bin", dir);
  FILE *hf = fopen(path, "rb");
  fseek(hf, 0, SEEK_END);
  long rec = 4 + 8L * tiles, nrec = ftell(hf) / rec;
  fseek(hf, 0, SEEK_SET);
  uint8_t *truth = malloc((size_t)rec * nrec);
  if (fread(truth, rec, nrec, hf) != (size_t)nrec) { printf("FAIL: short hashes file\n"); return 1; }
  fclose(hf);
  long checked = 0;
  for (int k = 0; k < nchecks; k++) {
    Check *c = &checks[k];
    uint8_t *r = NULL;
    for (long j = 0; j < nrec; j++) { uint32_t sq; memcpy(&sq, truth + j * rec, 4); if (sq == c->seq) { r = truth + j * rec + 4; break; } }
    if (!r) { printf("FAIL: video frame %u has no truth record\n", c->seq); bad++; continue; }
    for (int i = 0; i < c->n; i++) {
      uint64_t want; memcpy(&want, r + 8 * c->tile[i], 8);
      checked++;
      if (want != c->hash[i]) {
        if (bad < 5) printf("FAIL: at video frame %u, tile %d was held exactly but stale\n", c->seq, c->tile[i]);
        bad++;
      }
    }
  }
  printf("check 1: %ld exact tiles checked across %d video frames, %d stale\n", checked, nchecks, bad);

  // 2. a still screen is exact everywhere
  snprintf(path, sizeof path, "%s/final.bgra", dir);
  uint8_t *fin = load(path, (size_t)W * H * 4);
  int notValid = 0, wrong = 0;
  for (int i = 0; i < tiles; i++) {
    if (!valid[i]) { notValid++; continue; }
    int tx = i % cols, ty = i / cols, tw = proto_tile_w(W, tx), tt = proto_tile_h(H, ty);
    for (int y = 0; y < tt; y++) {
      const uint8_t *pa = canvas + ((size_t)(ty * TILE + y) * W + tx * TILE) * 4, *pb = fin + ((size_t)(ty * TILE + y) * W + tx * TILE) * 4;
      int diff = 0;
      for (int x = 0; x < tw; x++) diff |= pa[x * 4] != pb[x * 4] || pa[x * 4 + 1] != pb[x * 4 + 1] || pa[x * 4 + 2] != pb[x * 4 + 2];
      if (diff) { wrong++; break; }
    }
  }
  printf("check 2: %d of %d tiles exact at the end, %d never sent, %d wrong\n", tiles - notValid - wrong, tiles, notValid, wrong);
  snprintf(path, sizeof path, "%s/canvas.bgra", dir);
  FILE *cf = fopen(path, "wb"); fwrite(canvas, 4, (size_t)W * H, cf); fclose(cf);
  int ok = !bad && !notValid && !wrong;
  printf("%s\n", ok ? "PASS" : "FAIL");
  return !ok;
}
