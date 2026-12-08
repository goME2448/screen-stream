// tilecodec: lossless compression for one screen tile, shared by the Mac
// sender and the PC player so both sides run the same code.
//
// The format is QOI (qoiformat.org, "Quite OK Image"), RGB only: each pixel is
// a run of the previous one, a reference into a 64-entry table of recent
// colors, a small difference from the previous pixel, or the raw color. It
// encodes and decodes at hundreds of megapixels a second on one core with no
// dependencies, and flat UI and text shrink well. Photos shrink less, which is
// fine: a still region is sent once.
//
// Pixels are BGRA in memory (what ScreenCaptureKit hands the Mac and what the
// PC's swap chain takes). Alpha is ignored on the way in and written as 255.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#define TC_OP_INDEX 0x00
#define TC_OP_DIFF 0x40
#define TC_OP_LUMA 0x80
#define TC_OP_RUN 0xc0
#define TC_OP_RGB 0xfe

// Worst case is one 4-byte RGB op per pixel.
static inline size_t tc_max_size(int w, int h) { return (size_t)w * (size_t)h * 4; }

static inline unsigned tc_hash(uint8_t r, uint8_t g, uint8_t b) { return (r * 3 + g * 5 + b * 7 + 255 * 11) & 63; }

// src points at the tile's top-left pixel inside a larger BGRA image.
// Returns the number of bytes written to out (at least tc_max_size(w, h) long).
static inline size_t tc_encode(const uint8_t *src, size_t stride, int w, int h, uint8_t *out) {
  uint32_t index[64];
  memset(index, 0, sizeof index);  // never matches: real entries carry alpha 255
  uint8_t pr = 0, pg = 0, pb = 0;
  size_t o = 0;
  int run = 0;
  long last = (long)w * h - 1, i = 0;
  for (int y = 0; y < h; y++) {
    const uint8_t *p = src + (size_t)y * stride;
    for (int x = 0; x < w; x++, p += 4, i++) {
      uint8_t b = p[0], g = p[1], r = p[2];
      if (r == pr && g == pg && b == pb) {
        if (++run == 62 || i == last) { out[o++] = (uint8_t)(TC_OP_RUN | (run - 1)); run = 0; }
        continue;
      }
      if (run) { out[o++] = (uint8_t)(TC_OP_RUN | (run - 1)); run = 0; }
      unsigned hi = tc_hash(r, g, b);
      uint32_t v = 0xff000000u | ((uint32_t)r << 16) | ((uint32_t)g << 8) | b;
      if (index[hi] == v) {
        out[o++] = (uint8_t)(TC_OP_INDEX | hi);
      } else {
        index[hi] = v;
        int8_t vr = (int8_t)(r - pr), vg = (int8_t)(g - pg), vb = (int8_t)(b - pb);
        int8_t vgr = (int8_t)(vr - vg), vgb = (int8_t)(vb - vg);
        if (vr > -3 && vr < 2 && vg > -3 && vg < 2 && vb > -3 && vb < 2) {
          out[o++] = (uint8_t)(TC_OP_DIFF | (vr + 2) << 4 | (vg + 2) << 2 | (vb + 2));
        } else if (vgr > -9 && vgr < 8 && vg > -33 && vg < 32 && vgb > -9 && vgb < 8) {
          out[o++] = (uint8_t)(TC_OP_LUMA | (vg + 32));
          out[o++] = (uint8_t)((vgr + 8) << 4 | (vgb + 8));
        } else {
          out[o++] = TC_OP_RGB; out[o++] = r; out[o++] = g; out[o++] = b;
        }
      }
      pr = r; pg = g; pb = b;
    }
  }
  return o;
}

// The input comes off the network, so every read and write is bounds-checked.
// Returns 1 when the data decodes to exactly w*h pixels using all of it, else 0.
static inline int tc_decode(const uint8_t *in, size_t len, uint8_t *dst, size_t stride, int w, int h) {
  uint32_t index[64];
  memset(index, 0, sizeof index);
  uint8_t r = 0, g = 0, b = 0;
  size_t o = 0;
  int run = 0;
  for (int y = 0; y < h; y++) {
    uint8_t *p = dst + (size_t)y * stride;
    for (int x = 0; x < w; x++, p += 4) {
      if (run) {
        run--;
      } else {
        if (o >= len) return 0;
        uint8_t b1 = in[o++];
        if (b1 == TC_OP_RGB) {
          if (len - o < 3) return 0;
          r = in[o]; g = in[o + 1]; b = in[o + 2]; o += 3;
        } else if (b1 == 0xff) {
          return 0;  // RGBA op: never written by tc_encode
        } else if ((b1 & 0xc0) == TC_OP_INDEX) {
          uint32_t v = index[b1];
          if (!v) return 0;  // reference to a slot nothing filled
          r = (uint8_t)(v >> 16); g = (uint8_t)(v >> 8); b = (uint8_t)v;
        } else if ((b1 & 0xc0) == TC_OP_DIFF) {
          r += ((b1 >> 4) & 3) - 2; g += ((b1 >> 2) & 3) - 2; b += (b1 & 3) - 2;
        } else if ((b1 & 0xc0) == TC_OP_LUMA) {
          if (o >= len) return 0;
          uint8_t b2 = in[o++];
          int vg = (b1 & 0x3f) - 32;
          r += vg - 8 + ((b2 >> 4) & 0x0f); g += vg; b += vg - 8 + (b2 & 0x0f);
        } else {
          run = b1 & 0x3f;
        }
        index[tc_hash(r, g, b)] = 0xff000000u | ((uint32_t)r << 16) | ((uint32_t)g << 8) | b;
      }
      p[0] = b; p[1] = g; p[2] = r; p[3] = 255;
    }
  }
  return run == 0 && o == len;
}
