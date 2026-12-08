// pairing: the PC's half of the handshake in common/auth.h. The key lives in
// pairing.key beside macscreen.exe, written there by install-agent.ps1; the
// agent and every player read it.
#pragma once
#include <winsock2.h>
#include <windows.h>
#include <bcrypt.h>
#include <cstdio>
#include "../common/auth.h"

// false if the file is missing or doesn't hold a key
static bool loadPairingKey(char key[AUTH_KEY_LEN + 1]) {
  wchar_t path[MAX_PATH];
  GetModuleFileNameW(nullptr, path, MAX_PATH);
  wchar_t *slash = wcsrchr(path, L'\\');
  if (!slash || slash - path + 13 >= MAX_PATH) return false;
  wcscpy(slash + 1, L"pairing.key");
  FILE *f = _wfopen(path, L"rb");
  if (!f) return false;
  char text[128] = {0};
  size_t n = fread(text, 1, sizeof text - 1, f);
  fclose(f);
  while (n && (text[n - 1] == '\r' || text[n - 1] == '\n' || text[n - 1] == ' ')) text[--n] = 0;
  const char *start = text;
  if ((uint8_t)start[0] == 0xEF && (uint8_t)start[1] == 0xBB && (uint8_t)start[2] == 0xBF) start += 3;  // a UTF-8 mark
  return auth_key_normalize(start, key);
}

static bool recvExactly(SOCKET s, void *p, int len) {
  for (int got = 0; got < len;) {
    int n = recv(s, (char *)p + got, len - got, 0);
    if (n <= 0) return false;
    got += n;
  }
  return true;
}

// Right after connecting, before anything else is sent. False: the other end
// is not the Mac this PC was paired with (or isn't answering); hang up.
static bool authDial(SOCKET s, const char *key) {
  DWORD wait = 5000;
  setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, (const char *)&wait, sizeof wait);
  uint8_t hello[AUTH_HELLO], reply[AUTH_REPLY], mac[AUTH_TAG], want[AUTH_TAG];
  bool ok = recvExactly(s, hello, sizeof hello) && !memcmp(hello, AUTH_MAGIC, 4) &&
            BCryptGenRandom(nullptr, reply, AUTH_NONCE, BCRYPT_USE_SYSTEM_PREFERRED_RNG) == 0;
  if (ok) {
    auth_tag(key, "pc", hello + 4, reply, reply + AUTH_NONCE);
    ok = send(s, (const char *)reply, sizeof reply, 0) == (int)sizeof reply && recvExactly(s, mac, sizeof mac);
  }
  if (ok) {
    auth_tag(key, "mac", hello + 4, reply, want);
    ok = auth_same(mac, want, AUTH_TAG);
  }
  wait = 0;  // back to waiting as long as it takes
  setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, (const char *)&wait, sizeof wait);
  return ok;
}
