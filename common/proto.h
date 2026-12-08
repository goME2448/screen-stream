// proto: what the Mac and the PC say to each other, shared by both sides (and
// the Mac-side test client). Every message is an 8-byte header and a payload, little-endian
// (both machines are).
//
//   HELLO  first message on every connection: stream size and tile size
//   VIDEO  one HEVC access unit (Annex-B), after a 4-byte frame number
//   INVAL  tile numbers (u16 each) whose exact copy the PC must drop: the
//          screen changed there, so the video shows it until it settles again
//   TILE   tile x, tile y (u16 each), then the tile's pixels, lossless
//          (common/tilecodec.h)
//
// The order on the wire is the whole consistency story: an INVAL always comes
// before the video frame that changed those tiles, and a TILE only ever carries
// content that every video frame after it also shows.
//
// A stream connection (to PROTO_STREAM_PORT) opens with the PC naming the
// screen it wants: an 8-byte input message (mac/input.m) of type 0 with the
// screen id in its code field. After that the PC sends only input.
//
// The control connection: the PC's agent dials the Mac on PROTO_CTL_PORT and
// stays connected; the Mac decides what is shown where.
//   MONITORS  PC -> Mac, on connect and whenever they change: CtlMonitor each
//   OPEN      Mac -> PC: show screen id full screen on the monitor at x,y,w,h
//             (streamed on PROTO_STREAM_PORT)
//   CLOSE     Mac -> PC: close screen id; the monitor goes back to Windows
//   CLOSED    PC -> Mac: screen id closed on the PC's side (CTL_USER: someone
//             closed it there; CTL_FAILED: it could not be shown)
//   PING      both ways every 2 s; 7 s of silence means the other side is gone
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <string.h>

enum { MSG_HELLO = 1, MSG_VIDEO = 2, MSG_INVAL = 3, MSG_TILE = 4 };
enum { TILE = 64, PROTO_MAGIC = 0x52545353 /* "SSTR" */, PROTO_VERSION = 1 };
enum { CTL_MONITORS = 16, CTL_OPEN = 17, CTL_CLOSE = 18, CTL_CLOSED = 19, CTL_PING = 20 };
enum { CTL_USER = 1, CTL_FAILED = 2, CTL_MAX_MONITORS = 16 };
enum { PROTO_CTL_PORT = 47699, PROTO_STREAM_PORT = 47700 };

#pragma pack(push, 1)
typedef struct { uint8_t type, pad[3]; uint32_t len; } MsgHdr;
typedef struct { uint32_t magic; uint16_t version, w, h, tile; } MsgHello;
typedef struct { uint16_t tx, ty; } MsgTile;
// Windows' monitor rectangle in physical pixels (its main monitor's top-left
// is 0,0) and the monitor's own name, NUL-terminated
typedef struct { int32_t x, y, w, h; uint8_t primary; char name[63]; } CtlMonitor;
typedef struct { uint32_t id; int32_t x, y, w, h; } CtlOpen;
typedef struct { uint32_t id; } CtlClose;
typedef struct { uint32_t id; uint8_t reason; } CtlClosed;
#pragma pack(pop)

// The PC must not trust lengths off the wire: a 3440x1440 keyframe is ~1 MB.
#define PROTO_MAX_VIDEO (64u << 20)

static inline size_t proto_max_len(uint8_t type) {
  switch (type) {
    case MSG_HELLO: return sizeof(MsgHello);
    case MSG_VIDEO: return PROTO_MAX_VIDEO;
    case MSG_INVAL: return 65536u * 2;
    case MSG_TILE: return sizeof(MsgTile) + (size_t)TILE * TILE * 4;
    case CTL_MONITORS: return CTL_MAX_MONITORS * sizeof(CtlMonitor);
    case CTL_OPEN: return sizeof(CtlOpen);
    case CTL_CLOSE: return sizeof(CtlClose);
    case CTL_CLOSED: return sizeof(CtlClosed);
    case CTL_PING: return 1;  // nonzero means "known type"; a PING carries nothing
    default: return 0;
  }
}

// Types whose payload has exactly one size (0: varies)
static inline size_t proto_fixed_len(uint8_t type) {
  switch (type) {
    case MSG_HELLO: return sizeof(MsgHello);
    case CTL_OPEN: return sizeof(CtlOpen);
    case CTL_CLOSE: return sizeof(CtlClose);
    case CTL_CLOSED: return sizeof(CtlClosed);
    default: return 0;
  }
}

// Looks for one whole message at the front of buf. Returns 1 and fills the
// header and payload when there is one, 0 when more bytes are needed, -1 when
// the stream is not ours or is corrupt (unknown type, impossible length).
static inline int proto_next(const uint8_t *buf, size_t avail, MsgHdr *h, const uint8_t **payload) {
  if (avail < sizeof(MsgHdr)) return 0;
  memcpy(h, buf, sizeof *h);
  size_t max = proto_max_len(h->type);
  size_t fixed = proto_fixed_len(h->type);
  if (!max || h->len > max || (fixed && h->len != fixed) || (h->type == CTL_PING && h->len) ||
      (h->type == CTL_MONITORS && h->len % sizeof(CtlMonitor)))
    return -1;
  if (avail - sizeof(MsgHdr) < h->len) return 0;
  *payload = buf + sizeof(MsgHdr);
  return 1;
}

// Tile pixel size: tiles on the right and bottom edges are cut short.
static inline int proto_tile_w(int w, int tx) { return w - tx * TILE < TILE ? w - tx * TILE : TILE; }
static inline int proto_tile_h(int h, int ty) { return h - ty * TILE < TILE ? h - ty * TILE : TILE; }

// Content hash of one tile, used by the Mac to notice change and by the test
// client to check what the PC would show. Four XXH64-style lanes per row.
// Alpha is masked out: the PC writes 255 whatever the capture carried.
static inline uint64_t ph_rotl(uint64_t x, int r) { return (x << r) | (x >> (64 - r)); }
static inline uint64_t ph_round(uint64_t acc, uint64_t in) {
  return ph_rotl(acc + in * 0xC2B2AE3D27D4EB4Full, 31) * 0x9E3779B185EBCA87ull;
}
static inline uint64_t proto_tile_hash(const uint8_t *p, size_t stride, int w, int h) {
  const uint64_t m = 0x00FFFFFF00FFFFFFull;
  uint64_t a = 0x60EA27EEADC0B5D6ull, b = 0xC2B2AE3D27D4EB4Full, c = 0, d = 0x61C8864E7A143579ull;
  size_t row = (size_t)w * 4;
  for (int y = 0; y < h; y++, p += stride) {
    size_t i = 0;
    for (; i + 32 <= row; i += 32) {
      uint64_t x0, x1, x2, x3;
      memcpy(&x0, p + i, 8); memcpy(&x1, p + i + 8, 8); memcpy(&x2, p + i + 16, 8); memcpy(&x3, p + i + 24, 8);
      a = ph_round(a, x0 & m); b = ph_round(b, x1 & m); c = ph_round(c, x2 & m); d = ph_round(d, x3 & m);
    }
    for (; i + 8 <= row; i += 8) { uint64_t x; memcpy(&x, p + i, 8); a = ph_round(a, x & m); }
    for (; i < row; i++) if ((i & 3) != 3) b = ph_round(b, p[i]);
  }
  uint64_t r = ph_rotl(a, 1) + ph_rotl(b, 7) + ph_rotl(c, 12) + ph_rotl(d, 18) + (uint64_t)w * 0x9E3779B97F4A7C15ull + (uint64_t)h;
  r ^= r >> 33; r *= 0xC2B2AE3D27D4EB4Full; r ^= r >> 29; r *= 0x165667B19E3779F9ull; r ^= r >> 32;
  return r | 1;  // 0 means "nothing" in the sender's bookkeeping
}
