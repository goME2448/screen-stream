// agent: the PC half of the Mac's menu bar control center (mac/app.m).
//
// Starts with Windows (a shortcut in the Startup folder), has no window, and
// dials the Mac's control port over the tailnet, forever. Once connected it
// lists this PC's monitors and does what the Mac says: OPEN starts one player
// process (this same exe) full screen on that monitor, CLOSE ends it. A player
// that drops its stream is restarted; one closed by hand (Ctrl+Alt+Shift+Q)
// is reported back so the Mac unticks that monitor. If the Mac goes away,
// every player is closed, since their streams died with it, and the Mac
// reopens what is ticked when the agent reconnects.
//
// The agent only dials out: nothing on the PC listens for the Mac. Every
// connection opens with the pairing handshake (common/auth.h, pairing.h), so
// whatever answers at the Mac's address must prove it holds this PC's key
// before it can open anything here; OPEN is also held to this PC's real
// monitors, one player each.
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <algorithm>
#include <cstdio>
#include <map>
#include <string>
#include <vector>
#include "../common/proto.h"
#include "pairing.h"

static double nowMs() { return (double)GetTickCount64(); }

static std::string utf8(const wchar_t *w) {
  int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, nullptr, 0, nullptr, nullptr);
  std::string s(n > 0 ? n - 1 : 0, '\0');
  if (n > 1) WideCharToMultiByte(CP_UTF8, 0, w, -1, &s[0], n, nullptr, nullptr);
  return s;
}

struct Mon { RECT r; bool primary; std::string name; };

// The monitors' own names (the model, as Windows' display settings show it) come from the display configuration,
// matched to monitors through the GDI device name (\\.\DISPLAY1).
static std::vector<Mon> listMonitors() {
  std::map<std::wstring, std::string> names;
  UINT32 np = 0, nm = 0;
  if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &np, &nm) == ERROR_SUCCESS) {
    std::vector<DISPLAYCONFIG_PATH_INFO> paths(np);
    std::vector<DISPLAYCONFIG_MODE_INFO> modes(nm);
    if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &np, paths.data(), &nm, modes.data(), nullptr) == ERROR_SUCCESS) {
      for (UINT32 i = 0; i < np; i++) {
        DISPLAYCONFIG_SOURCE_DEVICE_NAME src = {};
        src.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
        src.header.size = sizeof src;
        src.header.adapterId = paths[i].sourceInfo.adapterId;
        src.header.id = paths[i].sourceInfo.id;
        DISPLAYCONFIG_TARGET_DEVICE_NAME tgt = {};
        tgt.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME;
        tgt.header.size = sizeof tgt;
        tgt.header.adapterId = paths[i].targetInfo.adapterId;
        tgt.header.id = paths[i].targetInfo.id;
        if (DisplayConfigGetDeviceInfo(&src.header) == ERROR_SUCCESS && DisplayConfigGetDeviceInfo(&tgt.header) == ERROR_SUCCESS)
          names[src.viewGdiDeviceName] = utf8(tgt.monitorFriendlyDeviceName);
      }
    }
  }
  std::vector<Mon> out;
  struct Ctx { std::vector<Mon> *out; std::map<std::wstring, std::string> *names; } ctx = {&out, &names};
  EnumDisplayMonitors(nullptr, nullptr, [](HMONITOR hm, HDC, LPRECT, LPARAM p) -> BOOL {
    auto *c = (Ctx *)p;
    MONITORINFOEXW mi = {};
    mi.cbSize = sizeof mi;
    GetMonitorInfoW(hm, &mi);
    auto it = c->names->find(mi.szDevice);
    c->out->push_back({mi.rcMonitor, (mi.dwFlags & MONITORINFOF_PRIMARY) != 0, it == c->names->end() ? "" : it->second});
    return TRUE;
  }, (LPARAM)&ctx);
  return out;
}

static std::vector<uint8_t> monitorsMessage(const std::vector<Mon> &mons) {
  std::vector<uint8_t> m;
  size_t n = std::min(mons.size(), (size_t)CTL_MAX_MONITORS);
  MsgHdr h = {CTL_MONITORS, {0, 0, 0}, (uint32_t)(n * sizeof(CtlMonitor))};
  m.insert(m.end(), (uint8_t *)&h, (uint8_t *)&h + sizeof h);
  for (size_t i = 0; i < n; i++) {
    CtlMonitor c = {};
    c.x = mons[i].r.left; c.y = mons[i].r.top;
    c.w = mons[i].r.right - mons[i].r.left; c.h = mons[i].r.bottom - mons[i].r.top;
    c.primary = mons[i].primary;
    strncpy(c.name, mons[i].name.c_str(), sizeof c.name - 1);
    m.insert(m.end(), (uint8_t *)&c, (uint8_t *)&c + sizeof c);
  }
  return m;
}

static bool sendAll(SOCKET s, const void *p, size_t n) {
  const char *c = (const char *)p;
  while (n) {
    int k = send(s, c, (int)n, 0);
    if (k <= 0) return false;
    c += k; n -= (size_t)k;
  }
  return true;
}

static bool sendCtl(SOCKET s, uint8_t type, const void *p, uint32_t len) {
  MsgHdr h = {type, {0, 0, 0}, len};
  return sendAll(s, &h, sizeof h) && (!len || sendAll(s, p, len));
}

struct Player {
  RECT r;
  HANDLE proc = nullptr;
  double startedAt = 0, restartAt = 0;
  int fails = 0;  // stream losses in a row, each within 10 s of starting
};

static wchar_t gExe[MAX_PATH], gDir[MAX_PATH];
static std::wstring gHost;
static char gKey[AUTH_KEY_LEN + 1];

static void start(uint32_t id, Player &p) {
  int w = p.r.right - p.r.left, h = p.r.bottom - p.r.top;
  wchar_t cmd[1024];
  swprintf(cmd, 1024, L"\"%ls\" %ls %d --screen %u --rect %ld,%ld,%d,%d --log player-%dx%d.log", gExe, gHost.c_str(),
           PROTO_STREAM_PORT, id, p.r.left, p.r.top, w, h, w, h);
  STARTUPINFOW si = {};
  si.cb = sizeof si;
  PROCESS_INFORMATION pi = {};
  if (!CreateProcessW(gExe, cmd, nullptr, nullptr, FALSE, 0, nullptr, gDir, &si, &pi)) {
    printf("couldn't start a player: error %lu\n", GetLastError());
    p.restartAt = nowMs() + 2000;
    return;
  }
  CloseHandle(pi.hThread);
  p.proc = pi.hProcess;
  p.startedAt = nowMs();
  printf("screen %u: player started on the %dx%d monitor at %ld,%ld\n", id, w, h, p.r.left, p.r.top);
}

static void stop(Player &p) {
  if (!p.proc) return;
  TerminateProcess(p.proc, 0);
  WaitForSingleObject(p.proc, 2000);
  CloseHandle(p.proc);
  p.proc = nullptr;
}

// one connection to the Mac, until it ends
static void session(SOCKET s) {
  std::map<uint32_t, Player> players;
  std::vector<Mon> mons = listMonitors();
  std::vector<uint8_t> sent = monitorsMessage(mons);
  if (!sendAll(s, sent.data(), sent.size())) return;
  printf("connected; told the Mac about %zu monitors\n", mons.size());
  std::vector<uint8_t> buf(64 << 10);
  size_t have = 0;
  double lastRecv = nowMs(), lastPing = 0, lastList = nowMs();
  for (;;) {
    fd_set rd;
    FD_ZERO(&rd);
    FD_SET(s, &rd);
    timeval tv = {0, 250000};
    if (select(0, &rd, nullptr, nullptr, &tv) == SOCKET_ERROR) break;
    double now = nowMs();
    if (FD_ISSET(s, &rd)) {
      int n = recv(s, (char *)buf.data() + have, (int)(buf.size() - have), 0);
      if (n <= 0) { printf("the Mac closed the connection\n"); break; }
      have += (size_t)n;
      lastRecv = now;
      size_t off = 0;
      bool bad = false;
      for (;;) {
        MsgHdr h;
        const uint8_t *pl;
        int r = proto_next(buf.data() + off, have - off, &h, &pl);
        if (r < 0) { bad = true; break; }
        if (r == 0) break;
        if (h.type == CTL_OPEN) {
          CtlOpen o;
          memcpy(&o, pl, sizeof o);
          RECT r = {o.x, o.y, (LONG)((int64_t)o.x + o.w), (LONG)((int64_t)o.y + o.h)};
          bool real = false, taken = false;
          for (auto &m : mons) real |= EqualRect(&m.r, &r) != 0;
          for (auto &kv : players) taken |= EqualRect(&kv.second.r, &r) != 0;
          if (!players.count(o.id) && real && !taken && players.size() < CTL_MAX_MONITORS) {
            Player &p = players[o.id];
            p.r = r;
            start(o.id, p);
          } else if (!players.count(o.id)) {
            printf("screen %u: ignored an OPEN for no free monitor at %d,%d %dx%d\n", o.id, o.x, o.y, o.w, o.h);
          }
        } else if (h.type == CTL_CLOSE) {
          CtlClose c;
          memcpy(&c, pl, sizeof c);
          auto it = players.find(c.id);
          if (it != players.end()) {
            stop(it->second);
            players.erase(it);
            printf("screen %u: closed by the Mac\n", c.id);
          }
        }
        off += sizeof h + h.len;
      }
      if (bad) { printf("the Mac sent something unreadable\n"); break; }
      memmove(buf.data(), buf.data() + off, have - off);
      have -= off;
    }
    if (now - lastRecv > 7000) { printf("the Mac went quiet\n"); break; }
    if (now - lastPing >= 2000) {
      if (!sendCtl(s, CTL_PING, nullptr, 0)) break;
      lastPing = now;
    }
    if (now - lastList >= 3000) {  // a monitor plugged in, unplugged or rearranged
      lastList = now;
      std::vector<Mon> cur = listMonitors();
      std::vector<uint8_t> m = monitorsMessage(cur);
      if (m != sent) {
        mons = cur;
        if (!sendAll(s, m.data(), m.size())) break;
        sent = m;
        printf("monitors changed; told the Mac\n");
      }
    }
    for (auto it = players.begin(); it != players.end();) {
      Player &p = it->second;
      uint32_t id = it->first;
      if (p.proc && WaitForSingleObject(p.proc, 0) == WAIT_OBJECT_0) {
        DWORD code = 0;
        GetExitCodeProcess(p.proc, &code);
        CloseHandle(p.proc);
        p.proc = nullptr;
        if (code == 7) {  // kExitUser in player.cpp
          CtlClosed c = {id, CTL_USER};
          sendCtl(s, CTL_CLOSED, &c, sizeof c);
          printf("screen %u: closed here; told the Mac\n", id);
          it = players.erase(it);
          continue;
        }
        p.fails = now - p.startedAt < 10000 ? p.fails + 1 : 1;
        if (p.fails > 5) {
          CtlClosed c = {id, CTL_FAILED};
          sendCtl(s, CTL_CLOSED, &c, sizeof c);
          printf("screen %u: the player keeps failing (exit %lu); gave up\n", id, code);
          it = players.erase(it);
          continue;
        }
        p.restartAt = now + 1000;  // long enough for a CLOSE already on its way to land first
        printf("screen %u: player ended (exit %lu); restarting\n", id, code);
      }
      if (!p.proc && now >= p.restartAt) start(id, p);
      ++it;
    }
  }
  for (auto &kv : players) stop(kv.second);
}

int agentMain(const char *host) {
  CreateMutexW(nullptr, TRUE, L"Local\\ScreenStreamAgent");
  if (GetLastError() == ERROR_ALREADY_EXISTS) { printf("an agent is already running\n"); return 0; }
  // monitor rectangles in physical pixels, the same numbers the players match
  typedef BOOL(WINAPI * SetCtx)(HANDLE);
  if (auto f = (SetCtx)GetProcAddress(GetModuleHandleW(L"user32.dll"), "SetProcessDpiAwarenessContext"))
    f((HANDLE)-4 /* DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 */);
  GetModuleFileNameW(nullptr, gExe, MAX_PATH);
  wcscpy(gDir, gExe);
  if (wchar_t *slash = wcsrchr(gDir, L'\\')) *slash = 0;
  for (const char *c = host; *c; c++) gHost += (wchar_t)*c;  // an IP address: ASCII
  // install-agent.ps1 writes the key; until then there is nothing to prove
  for (bool said = false; !loadPairingKey(gKey); said = true) {
    if (!said) printf("no pairing key: run install-agent.ps1 with -Key (the Mac's panel shows the command)\n");
    Sleep(10000);
  }
  WSADATA wsa;
  WSAStartup(MAKEWORD(2, 2), &wsa);
  printf("agent: dialing %s:%d\n", host, PROTO_CTL_PORT);
  char port[8];
  snprintf(port, sizeof port, "%d", PROTO_CTL_PORT);
  bool said = false, saidAuth = false;
  for (;;) {
    addrinfo hints = {}, *res = nullptr;
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    SOCKET s = INVALID_SOCKET;
    if (!getaddrinfo(host, port, &hints, &res)) {
      s = socket(res->ai_family, res->ai_socktype, res->ai_protocol);
      if (connect(s, res->ai_addr, (int)res->ai_addrlen)) { closesocket(s); s = INVALID_SOCKET; }
      freeaddrinfo(res);
    }
    if (s == INVALID_SOCKET) {
      if (!said) printf("the Mac isn't answering; trying every 2 s\n");
      said = true;
      Sleep(2000);
      continue;
    }
    said = false;
    int one = 1;
    setsockopt(s, IPPROTO_TCP, TCP_NODELAY, (const char *)&one, sizeof one);
    if (!authDial(s, gKey)) {
      if (!saidAuth) printf("whatever answers at %s failed the pairing check (not the Mac, or a Mac with another key); retrying\n", host);
      saidAuth = true;
      closesocket(s);
      Sleep(2000);
      continue;
    }
    saidAuth = false;
    session(s);
    closesocket(s);
    Sleep(1000);
  }
}
