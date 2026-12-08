// auth: the pairing key. Before anything else is said on a connection (control
// or stream, common/proto.h), the Mac and the PC each prove they hold it.
//
// Why: without it the Mac trusts "whoever connects from the PC's address" and
// the PC trusts "whoever answers at the Mac's address". Inside Tailscale an
// address is tied to a device key, but outside it an address proves nothing:
// a PC whose Tailscale is switched off keeps dialing the Mac's 100.x address
// over the plain network, where a rogue router could answer as the Mac, cover
// the PC's monitors and read what is typed into them.
//
// The key is a 25-character code (5 bits a character, 125 bits) the Mac makes
// once and the user hands to the PC's installer. On every connection:
//   Mac -> PC   "SSA1", nonce A (16 bytes)
//   PC -> Mac   nonce B (16), HMAC-SHA256(key, "pc" A B)
//   Mac -> PC   HMAC-SHA256(key, "mac" A B)
// Each side checks the other's answer and hangs up on a mismatch. Fresh nonces
// from both sides mean a recorded exchange can't be replayed, and the two
// labels mean one side's answer can't be reflected back as the other's.
//
// This decides who gets a session, nothing more: what follows is neither
// encrypted nor signed here (Tailscale does both when it carries it). That is
// enough because a session that does not ride Tailscale never reaches the real
// other machine, so an attacker off Tailscale has no real session to take over
// and can't start one of their own.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <string.h>

enum { AUTH_KEY_LEN = 25, AUTH_NONCE = 16, AUTH_TAG = 32, AUTH_HELLO = 4 + AUTH_NONCE, AUTH_REPLY = AUTH_NONCE + AUTH_TAG };
static const char AUTH_MAGIC[4] = {'S', 'S', 'A', '1'};
// the key --test mode and tests/client.c share; never a real one
#define AUTH_TEST_KEY "TEST0TEST0TEST0TEST0TEST0"
// Crockford's base32: no I, L, O or U, so a code read aloud or typed can't be misread
static const char AUTH_ALPHABET[] = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";

// "ab12c-..." as typed: case and dashes or spaces don't matter. Writes the 25
// canonical characters and a NUL to out; returns 0 if it isn't a key.
static inline int auth_key_normalize(const char *in, char out[AUTH_KEY_LEN + 1]) {
  size_t n = 0;
  for (; *in; in++) {
    char c = *in;
    if (c == '-' || c == ' ') continue;
    if (c >= 'a' && c <= 'z') c = (char)(c - 32);
    if (!c || !strchr(AUTH_ALPHABET, c) || n == AUTH_KEY_LEN) return 0;
    out[n++] = c;
  }
  out[n] = 0;
  return n == AUTH_KEY_LEN;
}

// SHA-256 (FIPS 180-4), just enough for HMAC
typedef struct { uint32_t h[8]; uint64_t bytes; uint8_t buf[64]; size_t n; } AuthSha;

static inline uint32_t auth_ror(uint32_t x, int r) { return (x >> r) | (x << (32 - r)); }

static inline void auth_sha_block(AuthSha *s, const uint8_t *p) {
  static const uint32_t k[64] = {
      0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01,
      0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc,
      0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
      0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
      0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116, 0x1e376c08,
      0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
      0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2};
  uint32_t w[64], a, b, c, d, e, f, g, h;
  for (int i = 0; i < 16; i++) w[i] = (uint32_t)p[i * 4] << 24 | (uint32_t)p[i * 4 + 1] << 16 | (uint32_t)p[i * 4 + 2] << 8 | p[i * 4 + 3];
  for (int i = 16; i < 64; i++) {
    uint32_t s0 = auth_ror(w[i - 15], 7) ^ auth_ror(w[i - 15], 18) ^ (w[i - 15] >> 3);
    uint32_t s1 = auth_ror(w[i - 2], 17) ^ auth_ror(w[i - 2], 19) ^ (w[i - 2] >> 10);
    w[i] = w[i - 16] + s0 + w[i - 7] + s1;
  }
  a = s->h[0]; b = s->h[1]; c = s->h[2]; d = s->h[3]; e = s->h[4]; f = s->h[5]; g = s->h[6]; h = s->h[7];
  for (int i = 0; i < 64; i++) {
    uint32_t t1 = h + (auth_ror(e, 6) ^ auth_ror(e, 11) ^ auth_ror(e, 25)) + ((e & f) ^ (~e & g)) + k[i] + w[i];
    uint32_t t2 = (auth_ror(a, 2) ^ auth_ror(a, 13) ^ auth_ror(a, 22)) + ((a & b) ^ (a & c) ^ (b & c));
    h = g; g = f; f = e; e = d + t1; d = c; c = b; b = a; a = t1 + t2;
  }
  s->h[0] += a; s->h[1] += b; s->h[2] += c; s->h[3] += d; s->h[4] += e; s->h[5] += f; s->h[6] += g; s->h[7] += h;
}

static inline void auth_sha_init(AuthSha *s) {
  static const uint32_t iv[8] = {0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19};
  memcpy(s->h, iv, sizeof iv);
  s->bytes = 0;
  s->n = 0;
}

static inline void auth_sha_update(AuthSha *s, const void *data, size_t len) {
  const uint8_t *p = (const uint8_t *)data;
  s->bytes += len;
  while (len) {
    size_t take = 64 - s->n < len ? 64 - s->n : len;
    memcpy(s->buf + s->n, p, take);
    s->n += take; p += take; len -= take;
    if (s->n == 64) { auth_sha_block(s, s->buf); s->n = 0; }
  }
}

static inline void auth_sha_final(AuthSha *s, uint8_t out[32]) {
  uint64_t bits = s->bytes * 8;
  uint8_t pad = 0x80, zero = 0, len[8];
  auth_sha_update(s, &pad, 1);
  while (s->n != 56) auth_sha_update(s, &zero, 1);
  for (int i = 0; i < 8; i++) len[i] = (uint8_t)(bits >> (56 - 8 * i));
  auth_sha_update(s, len, 8);
  for (int i = 0; i < 8; i++)
    for (int j = 0; j < 4; j++) out[i * 4 + j] = (uint8_t)(s->h[i] >> (24 - 8 * j));
}

// HMAC-SHA256 (RFC 2104) of the concatenation of up to three parts
static inline void auth_hmac(const void *key, size_t klen, const void *m1, size_t l1, const void *m2, size_t l2, const void *m3,
                             size_t l3, uint8_t out[32]) {
  uint8_t k[64] = {0}, pad[64], inner[32];
  AuthSha s;
  if (klen > 64) { auth_sha_init(&s); auth_sha_update(&s, key, klen); auth_sha_final(&s, k); }
  else memcpy(k, key, klen);
  for (int i = 0; i < 64; i++) pad[i] = k[i] ^ 0x36;
  auth_sha_init(&s);
  auth_sha_update(&s, pad, 64);
  auth_sha_update(&s, m1, l1);
  auth_sha_update(&s, m2, l2);
  auth_sha_update(&s, m3, l3);
  auth_sha_final(&s, inner);
  for (int i = 0; i < 64; i++) pad[i] = k[i] ^ 0x5c;
  auth_sha_init(&s);
  auth_sha_update(&s, pad, 64);
  auth_sha_update(&s, inner, 32);
  auth_sha_final(&s, out);
}

// who: "pc" or "mac"; key: canonical (auth_key_normalize)
static inline void auth_tag(const char *key, const char *who, const uint8_t a[AUTH_NONCE], const uint8_t b[AUTH_NONCE],
                            uint8_t out[AUTH_TAG]) {
  auth_hmac(key, AUTH_KEY_LEN, who, strlen(who), a, AUTH_NONCE, b, AUTH_NONCE, out);
}

// compares in the same time whatever the contents, so timing gives nothing away
static inline int auth_same(const uint8_t *x, const uint8_t *y, size_t n) {
  uint8_t d = 0;
  for (size_t i = 0; i < n; i++) d |= (uint8_t)(x[i] ^ y[i]);
  return d == 0;
}
