// Checks common/auth.h against published answers: SHA-256 of "abc" (FIPS
// 180-4) and HMAC-SHA256 test cases 1, 2, 4 and 6 of RFC 4231 (case 6 has a
// key longer than a block), plus a round trip of the handshake and the
// key-code rules.
#include <stdio.h>
#include "../common/auth.h"

static int fails = 0;
static void hex(const char *want, const uint8_t *got, const char *what) {
  char s[65];
  for (int i = 0; i < 32; i++) snprintf(s + i * 2, 3, "%02x", got[i]);
  if (strcmp(s, want)) { printf("FAIL %s\n  want %s\n  got  %s\n", what, want, s); fails++; }
}

int main(void) {
  uint8_t out[32], key[131], data[152];
  AuthSha s;
  auth_sha_init(&s); auth_sha_update(&s, "abc", 3); auth_sha_final(&s, out);
  hex("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", out, "sha256 abc");

  memset(key, 0x0b, 20);
  auth_hmac(key, 20, "Hi There", 8, "", 0, "", 0, out);
  hex("b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7", out, "rfc4231 case 1");
  auth_hmac("Jefe", 4, "what do ya want ", 16, "for nothing?", 12, "", 0, out);  // split across parts on purpose
  hex("5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843", out, "rfc4231 case 2");
  for (int i = 0; i < 25; i++) key[i] = (uint8_t)(i + 1);
  memset(data, 0xcd, 50);
  auth_hmac(key, 25, data, 50, "", 0, "", 0, out);
  hex("82558a389a443c0ea4cc819899f2083a85f0faa3e578f8077a2e3ff46729665b", out, "rfc4231 case 4");
  memset(key, 0xaa, 131);
  const char *m6 = "Test Using Larger Than Block-Size Key - Hash Key First";
  auth_hmac(key, 131, m6, strlen(m6), "", 0, "", 0, out);
  hex("60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54", out, "rfc4231 case 6");

  char k[AUTH_KEY_LEN + 1], k2[AUTH_KEY_LEN + 1];
  if (!auth_key_normalize("ab12c-DE34F-gh56j-KM78N-pq90r", k) || strcmp(k, "AB12CDE34FGH56JKM78NPQ90R")) { printf("FAIL normalize\n"); fails++; }
  if (auth_key_normalize("AB12C-DE34F-GH56J-KM78N-PQ90", k2)) { printf("FAIL short key accepted\n"); fails++; }
  if (auth_key_normalize("AB12C-DE34F-GH56J-KM78N-PQ90RX", k2)) { printf("FAIL long key accepted\n"); fails++; }
  if (auth_key_normalize("AB12C-DE34F-GH56J-KM78N-PQ90I", k2)) { printf("FAIL I accepted\n"); fails++; }

  uint8_t a[16] = {1}, b[16] = {2}, pc[32], mac[32], other[32];
  auth_tag(k, "pc", a, b, pc);
  auth_tag(k, "mac", a, b, mac);
  if (auth_same(pc, mac, 32)) { printf("FAIL the two directions gave the same answer\n"); fails++; }
  k2[0] = 0;
  auth_key_normalize("AB12CDE34FGH56JKM78NPQ90S", k2);  // one character off
  auth_tag(k2, "pc", a, b, other);
  if (auth_same(pc, other, 32)) { printf("FAIL a wrong key gave the right answer\n"); fails++; }
  b[15] = 1;
  auth_tag(k, "pc", a, b, other);
  if (auth_same(pc, other, 32)) { printf("FAIL a different nonce gave the same answer\n"); fails++; }
  printf(fails ? "%d failures\n" : "all pass\n", fails);
  return fails != 0;
}
