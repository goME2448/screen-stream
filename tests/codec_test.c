// Round-trips the tile codec over every kind of content it will see and
// requires the decoded pixels to equal the source exactly. Also feeds the
// decoder truncated and corrupted data, which must be refused, never crash.
// usage: codec_test [raw BGRA file] [width] [height]   (a real screen, optional)
#include <stdio.h>
#include <stdlib.h>
#include "../common/tilecodec.h"

static uint64_t rng = 88172645463325252ull;
static uint32_t rnd(void) { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return (uint32_t)rng; }

static int fails = 0, cases = 0;
static size_t rawBytes = 0, packedBytes = 0;

static void check(const uint8_t *img, size_t stride, int w, int h, const char *what) {
  static uint8_t packed[64 * 64 * 4 * 2], out[64 * 64 * 4];
  size_t n = tc_encode(img, stride, w, h, packed);
  cases++;
  rawBytes += (size_t)w * h * 3; packedBytes += n;
  if (n > tc_max_size(w, h)) { printf("FAIL %s: %zu bytes, over the bound\n", what, n); fails++; return; }
  memset(out, 0x5a, sizeof out);
  if (!tc_decode(packed, n, out, (size_t)w * 4, w, h)) { printf("FAIL %s: decoder refused its own output\n", what); fails++; return; }
  for (int y = 0; y < h; y++)
    for (int x = 0; x < w; x++) {
      const uint8_t *a = img + y * stride + x * 4, *b = out + (y * w + x) * 4;
      if (a[0] != b[0] || a[1] != b[1] || a[2] != b[2] || b[3] != 255) {
        printf("FAIL %s: pixel (%d,%d) %02x%02x%02x became %02x%02x%02x\n", what, x, y, a[2], a[1], a[0], b[2], b[1], b[0]);
        fails++; return;
      }
    }
  // every strict prefix must be refused (a tile cut short on the wire)
  for (size_t k = 0; k < n; k += 1 + n / 50)
    if (tc_decode(packed, k, out, (size_t)w * 4, w, h)) { printf("FAIL %s: accepted a %zu/%zu-byte prefix\n", what, k, n); fails++; return; }
  // trailing garbage must be refused too
  packed[n] = 0x00;
  if (tc_decode(packed, n + 1, out, (size_t)w * 4, w, h)) { printf("FAIL %s: accepted trailing bytes\n", what); fails++; return; }
  // random corruption may decode to wrong pixels but must stay in bounds (ASan run)
  for (int t = 0; t < 20 && n; t++) {
    packed[rnd() % n] ^= (uint8_t)(1 + rnd() % 255);
    tc_decode(packed, n, out, (size_t)w * 4, w, h);
  }
}

int main(int argc, char **argv) {
  static uint8_t img[64 * 64 * 4 * 4];
  int sizes[][2] = {{64, 64}, {48, 64}, {64, 32}, {48, 32}, {1, 1}, {1, 64}, {64, 1}, {7, 3}};
  for (unsigned s = 0; s < sizeof sizes / sizeof *sizes; s++) {
    int w = sizes[s][0], h = sizes[s][1];
    size_t stride = 128 * 4;  // tiles sit inside wider images
    char what[64];
    for (int kind = 0; kind < 9; kind++) {
      for (int rep = 0; rep < 200; rep++) {
        for (int y = 0; y < h; y++)
          for (int x = 0; x < w; x++) {
            uint8_t *p = img + y * stride + x * 4;
            uint32_t v = rnd();
            switch (kind) {
              case 0: p[0] = v; p[1] = v >> 8; p[2] = v >> 16; break;                        // noise
              case 1: p[0] = p[1] = p[2] = 0; break;                                         // black (the start state)
              case 2: p[0] = x * 4 + rep; p[1] = y * 4; p[2] = x + y; break;                 // gradients
              case 3: { uint8_t c = (v & 7) ? 255 : 0; p[0] = p[1] = p[2] = c; } break;      // sparse marks
              case 4: p[0] = 30 + (v & 3); p[1] = 30 + (v >> 2 & 3); p[2] = 31; break;       // near-flat
              case 5: p[0] = 0; p[1] = 0; p[2] = 255; break;                                 // one solid color
              case 6: { static const uint32_t pal[5] = {0xff5f57, 0xfebc2e, 0x28c840, 0x1e1e1e, 0xffffff};
                        uint32_t c = pal[(v >> 3) % 5]; if (v & 1) c = pal[(x / 5 + y / 7) % 5];
                        p[0] = c; p[1] = c >> 8; p[2] = c >> 16; } break;                   // UI palette (index hits)
              case 7: p[0] = (uint8_t)(x * 37); p[1] = (uint8_t)(x * 37 + (v & 1)); p[2] = (uint8_t)(x * 37 - 1); break;
              default: p[0] = p[1] = p[2] = (uint8_t)((x + y) & 1 ? 255 : (v & 0x3f)); break;  // wrap-around diffs
            }
            p[3] = (uint8_t)v;  // alpha must not matter
          }
        snprintf(what, sizeof what, "%dx%d kind %d rep %d", w, h, kind, rep);
        check(img, stride, w, h, what);
        if (fails > 5) return 1;
      }
    }
  }
  printf("synthetic: %d tiles, %d failures\n", cases, fails);

  if (argc == 4) {  // a real screen, cut into tiles exactly as the sender cuts it
    int W = atoi(argv[2]), H = atoi(argv[3]);
    FILE *f = fopen(argv[1], "rb");
    if (!f) { printf("can't open %s\n", argv[1]); return 1; }
    uint8_t *screen = malloc((size_t)W * H * 4);
    if (fread(screen, 4, (size_t)W * H, f) != (size_t)W * H) { printf("short read\n"); return 1; }
    fclose(f);
    int before = cases; size_t raw0 = rawBytes, packed0 = packedBytes;
    for (int ty = 0; ty < H; ty += 64)
      for (int tx = 0; tx < W; tx += 64) {
        char what[64];
        snprintf(what, sizeof what, "screen tile at (%d,%d)", tx, ty);
        check(screen + (size_t)ty * W * 4 + tx * 4, (size_t)W * 4, W - tx < 64 ? W - tx : 64, H - ty < 64 ? H - ty : 64, what);
      }
    printf("screen: %d tiles, %.1f MB of pixels packed to %.2f MB (%.0f%%)\n", cases - before, (rawBytes - raw0) / 1e6,
           (packedBytes - packed0) / 1e6, 100.0 * (packedBytes - packed0) / (rawBytes - raw0));
  }
  printf("%s\n", fails ? "FAILED" : "all exact");
  return fails != 0;
}
