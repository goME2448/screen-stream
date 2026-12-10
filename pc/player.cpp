// player: the PC half. Receives the Mac sender's stream over TCP
// (common/proto.h), full screen on one monitor:
//   - HEVC video, decoded on the GPU (FFmpeg's d3d11va) and shown the moment
//     it is decoded. Never queued for display: if several frames arrive at
//     once, all are decoded (later frames reference earlier ones) but only the
//     newest is shown;
//   - exact tiles (common/tilecodec.h), kept in a texture of their own and
//     drawn over the video wherever the Mac says the screen has held still,
//     until an INVAL says that patch changed.
//
// Every connection opens with the pairing handshake (common/auth.h, key in
// pairing.key beside the exe): a stream from anything but the paired Mac is
// never shown, and nothing typed here reaches it.
//
// Built on the Mac with mingw-w64 (pc/build.sh); runs on Windows.
// usage: macscreen.exe <host> <port> [monitor-index | --rect x,y,w,h] [--screen <id>] [--vsync] [--log <file>]
//        macscreen.exe --agent <host> [--log <file>]
//   --rect    the monitor at this Windows rectangle (physical pixels); the
//             agent uses it, since Windows can renumber monitors
//   --screen  which of the Mac's screens to show (the agent passes it)
//   --agent   no window: the PC half of the Mac's menu bar control center
//             (agent.cpp), which starts and stops the players
//   --log     write the log to this file (a GUI program has no console)
//
// Input: while this window is the active one, the PC's mouse and keyboard
// drive the Mac (sent back over the same connection, see mac/input.m). Every
// key goes to the Mac, Windows key and Alt+Tab included; click another
// monitor to give the keyboard back to Windows. Ctrl+Alt+Shift+Q closes it.
// The Windows cursor is hidden over the picture: the Mac draws its own.
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <windowsx.h>
#include <d3d11.h>
#include <d3d10.h>
#include <dxgi1_5.h>
#include <algorithm>
#include <atomic>
#include <cstdio>
#include <deque>
#include <map>
#include <mutex>
#include <vector>
extern "C" {
#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
#include <libavutil/hwcontext_d3d11va.h>
}
#include "../common/proto.h"
#include "../common/tilecodec.h"
#include "nvprofile.h"
#include "pairing.h"

static const char *gHost;
static const char *gPort;
static int gScreen = 0;  // the Mac screen to ask for; 0 for an older sender that serves one
int agentMain(const char *host);
static HANDLE gEv;  // set when frames are queued or the connection ends
// One message off the wire, checked and (for tiles) already decompressed
struct Item {
  uint8_t type;
  int tx = 0, ty = 0, tw = 0, th = 0;  // TILE: position and size; HELLO: tw x th is the stream size
  std::vector<uint8_t> data;           // VIDEO: the access unit; INVAL: u16 tile numbers; TILE: BGRA pixels
};
static std::mutex gQm;
static std::deque<Item> gQ;
static std::atomic<bool> gDone{false};
static std::atomic<uint64_t> gRecv{0}, gRecvBytes{0}, gTilesIn{0};
static size_t gQBytes = 0;  // guarded by gQm
// The sender is our own process on the tailnet, but a bad stream must still not
// eat the PC's memory: proto.h caps each message (one video frame at 64 MB; a
// 3440x1440 keyframe is ~1 MB), and 256 MB queued means the player has stalled.
static const size_t kMaxQueued = 256u << 20;

static double nowMs() {
  static LARGE_INTEGER f = [] { LARGE_INTEGER x; QueryPerformanceFrequency(&x); return x; }();
  LARGE_INTEGER c; QueryPerformanceCounter(&c);
  return c.QuadPart * 1000.0 / f.QuadPart;
}

// Input events back to the Mac: 8 bytes each, layout shared with mac/input.m
#pragma pack(push, 1)
struct InMsg { uint8_t type, a; uint16_t code; int16_t x, y; };
#pragma pack(pop)
static_assert(sizeof(InMsg) == 8, "wire format");
static std::atomic<SOCKET> gSock{INVALID_SOCKET};
static std::mutex gSendM;  // the window (mouse) and the hook thread (keys) both send
static void sendIn(uint8_t type, uint8_t a, uint16_t code, int16_t x, int16_t y) {
  SOCKET s = gSock;
  if (s == INVALID_SOCKET) return;
  InMsg m = {type, a, code, x, y};
  std::lock_guard<std::mutex> g(gSendM);
  send(s, (const char *)&m, sizeof m, 0);
}
static char gKey[AUTH_KEY_LEN + 1];
static HWND gHwnd;
static RECT gDst;            // where the picture sits in the window
static double gScale = 0;    // window pixels per stream pixel; 0 until the first frame
static int gBtnMask = 0;

static DWORD WINAPI netThread(LPVOID) {
  addrinfo hints = {}, *res = nullptr;
  hints.ai_family = AF_UNSPEC; hints.ai_socktype = SOCK_STREAM;
  if (getaddrinfo(gHost, gPort, &hints, &res)) { printf("can't resolve %s\n", gHost); gDone = true; SetEvent(gEv); return 0; }
  SOCKET s = socket(res->ai_family, res->ai_socktype, res->ai_protocol);
  int rcv = 8 << 20, one = 1;
  setsockopt(s, SOL_SOCKET, SO_RCVBUF, (const char *)&rcv, sizeof rcv);
  setsockopt(s, IPPROTO_TCP, TCP_NODELAY, (const char *)&one, sizeof one);
  if (connect(s, res->ai_addr, (int)res->ai_addrlen)) { printf("can't connect to %s:%s\n", gHost, gPort); gDone = true; SetEvent(gEv); return 0; }
  freeaddrinfo(res);
  if (!authDial(s, gKey)) {
    printf("%s:%s isn't the paired Mac (the pairing check failed)\n", gHost, gPort);
    closesocket(s); gDone = true; SetEvent(gEv); return 0;
  }
  printf("connected to %s:%s\n", gHost, gPort); fflush(stdout);
  if (gScreen) {
    // name the screen before anything else goes out (common/proto.h); input
    // can't race ahead of it, since sendIn only sees the socket below
    InMsg pick = {0, 0, (uint16_t)gScreen, 0, 0};
    send(s, (const char *)&pick, sizeof pick, 0);
  }
  gSock = s;
  std::vector<uint8_t> buf(4u << 20);
  size_t have = 0;
  bool hello = false;
  int cols = 0, rows = 0, sw = 0, sh = 0;
  const char *why = nullptr;
  while (!why) {
    if (buf.size() - have < (1u << 20)) buf.resize(buf.size() * 2);  // only an unfinished big message grows it
    int n = recv(s, (char *)buf.data() + have, (int)std::min<size_t>(buf.size() - have, 1u << 30), 0);
    if (n <= 0) break;
    gRecvBytes += n;
    have += (size_t)n;
    size_t off = 0;
    while (!why) {
      MsgHdr h;
      const uint8_t *pl;
      int r = proto_next(buf.data() + off, have - off, &h, &pl);
      if (r == 0) break;
      if (r < 0) { why = "the stream is corrupt"; break; }
      if (!hello && h.type != MSG_HELLO) { why = "the stream didn't start with HELLO"; break; }
      Item it;
      it.type = h.type;
      if (h.type == MSG_HELLO) {
        MsgHello m;
        memcpy(&m, pl, sizeof m);
        if (hello || m.magic != PROTO_MAGIC || m.version != PROTO_VERSION || m.tile != TILE || m.w < 64 || m.h < 64 ||
            m.w > 8192 || m.h > 8192) { why = "unexpected HELLO (sender and player built from different versions?)"; break; }
        hello = true;
        sw = it.tw = m.w; sh = it.th = m.h;
        cols = (sw + TILE - 1) / TILE; rows = (sh + TILE - 1) / TILE;
      } else if (h.type == MSG_VIDEO) {
        if (h.len < 4) { why = "a video message too short to hold a frame number"; break; }
        it.data.assign(pl + 4, pl + h.len);
        gRecv++;
      } else if (h.type == MSG_INVAL) {
        if (h.len & 1) { why = "an odd-length INVAL"; break; }
        for (uint32_t i = 0; i < h.len / 2; i++) {
          uint16_t k; memcpy(&k, pl + i * 2, 2);
          if (k >= cols * rows) { why = "an INVAL for a tile off the screen"; break; }
        }
        if (why) break;  // the inner break only left the loop over tiles
        it.data.assign(pl, pl + h.len);
      } else if (h.type == MSG_TILE) {
        MsgTile t;
        if (h.len < sizeof t) { why = "a tile message too short"; break; }
        memcpy(&t, pl, sizeof t);
        if (t.tx >= cols || t.ty >= rows) { why = "a tile off the screen"; break; }
        it.tx = t.tx; it.ty = t.ty; it.tw = proto_tile_w(sw, t.tx); it.th = proto_tile_h(sh, t.ty);
        it.data.resize((size_t)it.tw * it.th * 4);
        if (!tc_decode(pl + sizeof t, h.len - sizeof t, it.data.data(), (size_t)it.tw * 4, it.tw, it.th)) {
          why = "a tile didn't decode"; break;
        }
        gTilesIn++;
      } else {
        why = "a message that doesn't belong on a stream"; break;
      }
      off += sizeof h + h.len;
      bool over;
      {
        std::lock_guard<std::mutex> g(gQm);
        gQBytes += it.data.size() + 64;
        over = gQBytes > kMaxQueued;
        gQ.push_back(std::move(it));
      }
      SetEvent(gEv);
      // dropping messages would break the frames that reference them, so disconnect
      if (over) why = "the player fell 256 MB behind";
    }
    memmove(buf.data(), buf.data() + off, have - off);
    have -= off;
  }
  if (why) printf("dropping the connection: %s\n", why);
  closesocket(s);
  printf("connection closed\n"); fflush(stdout);
  gSock = INVALID_SOCKET;
  gDone = true; SetEvent(gEv);
  return 0;
}

static bool toStream(LPARAM l, int16_t *x, int16_t *y) {
  if (gScale <= 0) return false;
  *x = (int16_t)((GET_X_LPARAM(l) - gDst.left) / gScale);
  *y = (int16_t)((GET_Y_LPARAM(l) - gDst.top) / gScale);
  return true;
}

static void mouseButton(HWND h, int b, bool down, LPARAM l) {
  int16_t x, y;
  if (!toStream(l, &x, &y)) return;
  // keep getting the mouse while a button is held, so drags can leave the window
  if (down) { if (!gBtnMask) SetCapture(h); gBtnMask |= 1 << b; }
  else { gBtnMask &= ~(1 << b); if (!gBtnMask) ReleaseCapture(); }
  sendIn(2, (uint8_t)b, down ? 1 : 0, x, y);
}

static LRESULT CALLBACK wndProc(HWND h, UINT m, WPARAM w, LPARAM l) {
  int16_t x, y;
  switch (m) {
    case WM_MOUSEMOVE: {
      // Windows also sends WM_MOUSEMOVE when nothing moved, e.g. when the
      // z-order changes under a resting cursor, which the once-a-second
      // re-raise below does on the monitor with the taskbar. Each one would
      // pull the Mac's pointer back to the PC while someone uses the Mac's
      // own trackpad (once a second, logged 12/09), so only real moves go.
      static LPARAM last = -1;
      if (l == last) return 0;
      last = l;
      if (toStream(l, &x, &y)) sendIn(1, 0, 0, x, y);
      return 0;
    }
    case WM_LBUTTONDOWN: case WM_LBUTTONDBLCLK: mouseButton(h, 0, true, l); return 0;
    case WM_LBUTTONUP: mouseButton(h, 0, false, l); return 0;
    case WM_RBUTTONDOWN: case WM_RBUTTONDBLCLK: mouseButton(h, 1, true, l); return 0;
    case WM_RBUTTONUP: mouseButton(h, 1, false, l); return 0;
    case WM_MBUTTONDOWN: case WM_MBUTTONDBLCLK: mouseButton(h, 2, true, l); return 0;
    case WM_MBUTTONUP: mouseButton(h, 2, false, l); return 0;
    case WM_MOUSEWHEEL: sendIn(3, 0, 0, 0, GET_WHEEL_DELTA_WPARAM(w)); return 0;
    case WM_MOUSEHWHEEL: sendIn(3, 0, 0, GET_WHEEL_DELTA_WPARAM(w), 0); return 0;
    case WM_SETCURSOR:
      if (LOWORD(l) == HTCLIENT) { SetCursor(nullptr); return TRUE; }
      break;
    case WM_ACTIVATE:
      // losing focus mid-press would leave keys held down on the Mac
      if (LOWORD(w) == WA_INACTIVE) { gBtnMask = 0; sendIn(5, 0, 0, 0, 0); }
      break;
    case WM_TIMER:
      // Stay above everything on this monitor, the taskbar and windows other
      // programs open included. Topmost alone isn't enough: Windows raises
      // its taskbar over a full-screen window that isn't the active one (the
      // case whenever another monitor's player has the keyboard), so this
      // re-asserts once a second, without taking focus.
      SetWindowPos(h, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOOWNERZORDER);
      return 0;
    case WM_DESTROY: PostQuitMessage(0); return 0;
  }
  return DefWindowProcW(h, m, w, l);
}

// A low-level keyboard hook sees keys before Windows acts on them, so the
// Windows key, Alt+Tab and Alt+F4 reach the Mac instead of the PC. It runs on
// its own thread: a hook that answers slowly stalls every keyboard on the PC.
static bool gKeyFwd[512];  // keys sent down to the Mac, by scan code + 256 if extended
static LRESULT CALLBACK keyHook(int code, WPARAM w, LPARAM l) {
  if (code == HC_ACTION) {
    auto *k = (KBDLLHOOKSTRUCT *)l;
    if (!(k->flags & LLKHF_INJECTED)) {
      bool up = (k->flags & LLKHF_UP) != 0, ext = (k->flags & LLKHF_EXTENDED) != 0;
      int idx = (k->scanCode & 0xFF) + (ext ? 256 : 0);
      bool fg = GetForegroundWindow() == gHwnd;
      if (fg && !up && k->vkCode == 'Q' && (GetAsyncKeyState(VK_CONTROL) & 0x8000) &&
          (GetAsyncKeyState(VK_MENU) & 0x8000) && (GetAsyncKeyState(VK_SHIFT) & 0x8000)) {
        sendIn(5, 0, 0, 0, 0);
        PostMessageW(gHwnd, WM_CLOSE, 0, 0);
        return 1;
      }
      if (fg || (up && gKeyFwd[idx])) {
        uint8_t a = (ext ? 1 : 0) | (up ? 2 : 0) | (!up && gKeyFwd[idx] ? 4 : 0);
        sendIn(4, a, (uint16_t)(k->scanCode & 0xFF), 0, 0);
        gKeyFwd[idx] = !up;
        if (fg) return 1;
      }
    }
  }
  return CallNextHookEx(nullptr, code, w, l);
}
static DWORD WINAPI hookThread(LPVOID) {
  SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_HIGHEST);
  SetWindowsHookExW(WH_KEYBOARD_LL, keyHook, GetModuleHandleW(nullptr), 0);
  MSG msg;
  while (GetMessageW(&msg, nullptr, 0, 0) > 0) {}
  return 0;
}

struct Mon { RECT r; bool primary; };
static BOOL CALLBACK monProc(HMONITOR hm, HDC, LPRECT, LPARAM p) {
  MONITORINFO mi = {sizeof mi};
  GetMonitorInfoW(hm, &mi);
  ((std::vector<Mon> *)p)->push_back({mi.rcMonitor, (mi.dwFlags & MONITORINFOF_PRIMARY) != 0});
  return TRUE;
}

static AVPixelFormat pickD3D11(AVCodecContext *, const AVPixelFormat *f) {
  for (; *f != AV_PIX_FMT_NONE; f++) if (*f == AV_PIX_FMT_D3D11) return *f;
  printf("decoder offered no D3D11 output\n");
  return AV_PIX_FMT_NONE;
}

// Exit codes the agent reads: kExitUser when someone closed the window here
// (the Mac then unticks that monitor), anything else is a lost or failed
// stream, which the agent retries.
static const int kExitUser = 7;

int main(int argc, char **argv) {
  for (int i = 1; i + 1 < argc; i++)
    if (!strcmp(argv[i], "--log")) { freopen(argv[i + 1], "a", stdout); freopen(argv[i + 1], "a", stderr); }
  setvbuf(stdout, nullptr, _IONBF, 0);
  if (argc >= 3 && !strcmp(argv[1], "--agent")) return agentMain(argv[2]);
  if (argc < 3) { printf("usage: macscreen <host> <port> [monitor-index | --rect x,y,w,h] [--screen id] [--vsync] [--log file]\n"); return 2; }
  gHost = argv[1]; gPort = argv[2];
  if (!loadPairingKey(gKey)) { printf("no pairing key: run install-agent.ps1 with -Key (the Mac's panel shows the command)\n"); return 3; }
  int monIdx = -1; bool vsync = false, byRect = false;
  long rx = 0, ry = 0, rw = 0, rh = 0;
  for (int i = 3; i < argc; i++) {
    if (!strcmp(argv[i], "--vsync")) vsync = true;
    else if (!strcmp(argv[i], "--log") && i + 1 < argc) i++;
    else if (!strcmp(argv[i], "--screen") && i + 1 < argc) gScreen = atoi(argv[++i]);
    else if (!strcmp(argv[i], "--rect") && i + 1 < argc) byRect = sscanf(argv[++i], "%ld,%ld,%ld,%ld", &rx, &ry, &rw, &rh) == 4;
    else monIdx = atoi(argv[i]);
  }

  // Windows scales these monitors to 150%; without per-monitor awareness the
  // window would be rendered small and stretched (blurry).
  typedef BOOL(WINAPI * SetCtx)(HANDLE);
  if (auto f = (SetCtx)GetProcAddress(GetModuleHandleW(L"user32.dll"), "SetProcessDpiAwarenessContext"))
    f((HANDLE)-4 /* DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 */);

  std::vector<Mon> mons;
  EnumDisplayMonitors(nullptr, nullptr, monProc, (LPARAM)&mons);
  for (size_t i = 0; i < mons.size(); i++)
    printf("monitor %zu: %ldx%ld at (%ld,%ld)%s\n", i, mons[i].r.right - mons[i].r.left, mons[i].r.bottom - mons[i].r.top,
           mons[i].r.left, mons[i].r.top, mons[i].primary ? " primary" : "");
  if (byRect) {
    monIdx = -1;
    for (size_t i = 0; i < mons.size(); i++) {
      const RECT &r = mons[i].r;
      if (r.left == rx && r.top == ry && r.right - r.left == rw && r.bottom - r.top == rh) monIdx = (int)i;
    }
    if (monIdx < 0) { printf("no monitor at %ld,%ld %ldx%ld\n", rx, ry, rw, rh); return 1; }
  }
  if (monIdx < 0) for (size_t i = 0; i < mons.size(); i++) if (mons[i].primary) monIdx = (int)i;
  if (monIdx < 0 || monIdx >= (int)mons.size()) { printf("no monitor %d\n", monIdx); return 1; }
  RECT mr = mons[monIdx].r;
  int W = mr.right - mr.left, H = mr.bottom - mr.top;

  WNDCLASSW wc = {};
  wc.lpfnWndProc = wndProc; wc.hInstance = GetModuleHandleW(nullptr);
  wc.lpszClassName = L"MacScreen"; wc.hCursor = LoadCursor(nullptr, IDC_ARROW);
  RegisterClassW(&wc);
  HWND hwnd = CreateWindowExW(WS_EX_TOPMOST, wc.lpszClassName, L"Mac screen", WS_POPUP, mr.left, mr.top, W, H, nullptr, nullptr,
                              wc.hInstance, nullptr);
  ShowWindow(hwnd, SW_SHOW);
  SetTimer(hwnd, 1, 1000, nullptr);
  gHwnd = hwnd;
  CreateThread(nullptr, 0, hookThread, nullptr, 0, nullptr);

  printf("%s\n", nvidiaImageScalingOff());  // before the driver loads into this process
  ID3D11Device *dev = nullptr; ID3D11DeviceContext *ctx = nullptr;
  if (FAILED(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr,
                               D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT, nullptr, 0,
                               D3D11_SDK_VERSION, &dev, nullptr, &ctx))) { printf("no D3D11 device\n"); return 1; }
  ID3D10Multithread *mt = nullptr;  // FFmpeg and the renderer share the immediate context
  if (SUCCEEDED(ctx->QueryInterface(__uuidof(ID3D10Multithread), (void **)&mt))) { mt->SetMultithreadProtected(TRUE); mt->Release(); }

  IDXGIDevice1 *dxdev = nullptr; IDXGIAdapter *adp = nullptr; IDXGIFactory2 *fac = nullptr;
  dev->QueryInterface(__uuidof(IDXGIDevice1), (void **)&dxdev);
  dxdev->SetMaximumFrameLatency(1);
  dxdev->GetAdapter(&adp);
  adp->GetParent(__uuidof(IDXGIFactory2), (void **)&fac);
  DXGI_ADAPTER_DESC ad; adp->GetDesc(&ad);
  printf("GPU: %ls\n", ad.Description);
  BOOL tearing = FALSE;
  IDXGIFactory5 *f5 = nullptr;
  if (SUCCEEDED(fac->QueryInterface(__uuidof(IDXGIFactory5), (void **)&f5))) {
    f5->CheckFeatureSupport(DXGI_FEATURE_PRESENT_ALLOW_TEARING, &tearing, sizeof tearing); f5->Release();
  }
  DXGI_SWAP_CHAIN_DESC1 sd = {};
  sd.Width = W; sd.Height = H; sd.Format = DXGI_FORMAT_B8G8R8A8_UNORM; sd.SampleDesc.Count = 1;
  sd.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT; sd.BufferCount = 2;
  sd.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
  sd.Flags = tearing ? DXGI_SWAP_CHAIN_FLAG_ALLOW_TEARING : 0;
  IDXGISwapChain1 *sc = nullptr;
  if (FAILED(fac->CreateSwapChainForHwnd(dev, hwnd, &sd, nullptr, nullptr, &sc))) { printf("no swap chain\n"); return 1; }
  printf("window %dx%d on monitor %d, present: %s\n", W, H, monIdx,
         vsync ? "vsync" : tearing ? "immediate (tearing allowed)" : "immediate");

  // GPU decoder, handed our device so its output textures live where we render
  AVBufferRef *hw = av_hwdevice_ctx_alloc(AV_HWDEVICE_TYPE_D3D11VA);
  auto *dctx = (AVD3D11VADeviceContext *)((AVHWDeviceContext *)hw->data)->hwctx;
  dev->AddRef(); dctx->device = dev;
  if (av_hwdevice_ctx_init(hw) < 0) { printf("d3d11va init failed\n"); return 1; }
  const AVCodec *codec = avcodec_find_decoder(AV_CODEC_ID_HEVC);
  AVCodecContext *cc = avcodec_alloc_context3(codec);
  cc->hw_device_ctx = av_buffer_ref(hw);
  cc->get_format = pickD3D11;
  cc->flags |= AV_CODEC_FLAG_LOW_DELAY;
  cc->thread_count = 1;
  cc->extra_hw_frames = 2;
  if (avcodec_open2(cc, codec, nullptr) < 0) { printf("can't open HEVC decoder\n"); return 1; }

  ID3D11VideoDevice *vdev = nullptr; ID3D11VideoContext *vctx = nullptr;
  dev->QueryInterface(__uuidof(ID3D11VideoDevice), (void **)&vdev);
  ctx->QueryInterface(__uuidof(ID3D11VideoContext), (void **)&vctx);
  ID3D11VideoProcessorEnumerator *ven = nullptr; ID3D11VideoProcessor *vp = nullptr;
  ID3D11VideoProcessorOutputView *outView = nullptr;
  std::map<std::pair<ID3D11Texture2D *, UINT>, ID3D11VideoProcessorInputView *> inViews;
  int vw = 0, vh = 0;
  ID3D11Texture2D *bbTex = nullptr;  // the swap chain's back buffer (D3D11 flip model: buffer 0 is always current)
  // exact tiles: a stream-sized texture, and which tiles in it are current
  ID3D11Texture2D *exactTex = nullptr;
  std::vector<uint8_t> valid;
  int sw = 0, sh = 0, cols = 0, rows = 0;
  bool overlayOk = false;  // tiles draw 1:1; a stream scaled to fit gets video only

  WSADATA wsa; WSAStartup(MAKEWORD(2, 2), &wsa);
  gEv = CreateEventW(nullptr, FALSE, FALSE, nullptr);
  CreateThread(nullptr, 0, netThread, nullptr, 0, nullptr);

  AVPacket *pkt = av_packet_alloc();
  AVFrame *fr = av_frame_alloc(), *show = av_frame_alloc();
  uint64_t decoded = 0, shown = 0, skipped = 0, drops = 0;
  bool haveFrame = false;
  double decMs = 0, decMax = 0, presMs = 0, lastStat = nowMs();
  size_t maxBatch = 0;
  bool quit = false;
  while (!quit) {
    MsgWaitForMultipleObjects(1, &gEv, FALSE, 1000, QS_ALLINPUT);
    MSG msg;
    while (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
      if (msg.message == WM_QUIT) quit = true;
      TranslateMessage(&msg); DispatchMessageW(&msg);
    }
    if (quit || gDone) break;
    std::deque<Item> batch;
    { std::lock_guard<std::mutex> g(gQm); batch.swap(gQ); gQBytes = 0; }
    // Apply everything in wire order before drawing once: an INVAL lands
    // before the video frame that changed its tiles, so the picture drawn
    // after the batch is consistent (common/proto.h).
    bool have = false, tilesChanged = false;
    size_t frames = 0;
    for (auto &it : batch) {
      if (it.type == MSG_HELLO) {
        sw = it.tw; sh = it.th; cols = (sw + TILE - 1) / TILE; rows = (sh + TILE - 1) / TILE;
        D3D11_TEXTURE2D_DESC td = {};
        td.Width = sw; td.Height = sh; td.MipLevels = 1; td.ArraySize = 1; td.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
        td.SampleDesc.Count = 1; td.Usage = D3D11_USAGE_DEFAULT;
        if (FAILED(dev->CreateTexture2D(&td, nullptr, &exactTex))) { printf("no texture for exact tiles\n"); return 1; }
        valid.assign((size_t)cols * rows, 0);
        printf("stream %dx%d, %d exact tiles of %d px\n", sw, sh, cols * rows, TILE);
      } else if (it.type == MSG_INVAL) {
        for (size_t i = 0; i + 1 < it.data.size(); i += 2) {
          uint16_t k; memcpy(&k, it.data.data() + i, 2);
          if (k < valid.size()) { valid[k] = 0; drops++; }  // checked on receipt too; never trust one check with memory
        }
        tilesChanged = true;
      } else if (it.type == MSG_TILE) {
        D3D11_BOX box = {(UINT)(it.tx * TILE), (UINT)(it.ty * TILE), 0, (UINT)(it.tx * TILE + it.tw), (UINT)(it.ty * TILE + it.th), 1};
        ctx->UpdateSubresource(exactTex, 0, &box, it.data.data(), (UINT)it.tw * 4, 0);
        valid[it.ty * cols + it.tx] = 1;
        tilesChanged = true;
      } else {  // MSG_VIDEO
        frames++;
        double t0 = nowMs();
        if (av_new_packet(pkt, (int)it.data.size()) < 0) { printf("no memory for a frame\n"); return 1; }
        memcpy(pkt->data, it.data.data(), it.data.size());
        if (avcodec_send_packet(cc, pkt) < 0) printf("decoder rejected a frame\n");
        av_packet_unref(pkt);
        while (avcodec_receive_frame(cc, fr) == 0) {
          if (have) skipped++;
          av_frame_unref(show); av_frame_move_ref(show, fr);
          have = true; decoded++;
        }
        double dt = nowMs() - t0; decMs += dt; decMax = std::max(decMax, dt);
      }
    }
    maxBatch = std::max(maxBatch, frames);
    haveFrame |= have;
    // redraw for new video, or for tiles alone (the last frame stays referenced in `show`)
    if (have || (tilesChanged && haveFrame)) {
      auto *tex = (ID3D11Texture2D *)show->data[0];
      UINT slice = (UINT)(intptr_t)show->data[1];
      if (!vp || show->width != vw || show->height != vh) {
        vw = show->width; vh = show->height;
        // a size change rebuilds the processor; the old one and its views go
        for (auto &kv : inViews) kv.second->Release();
        inViews.clear();
        if (outView) { outView->Release(); outView = nullptr; }
        if (vp) { vp->Release(); vp = nullptr; }
        if (ven) { ven->Release(); ven = nullptr; }
        D3D11_VIDEO_PROCESSOR_CONTENT_DESC cd = {};
        cd.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
        cd.InputWidth = vw; cd.InputHeight = vh; cd.OutputWidth = W; cd.OutputHeight = H;
        cd.Usage = D3D11_VIDEO_USAGE_OPTIMAL_SPEED;
        if (FAILED(vdev->CreateVideoProcessorEnumerator(&cd, &ven)) || FAILED(vdev->CreateVideoProcessor(ven, 0, &vp))) {
          printf("no video processor\n"); return 1;
        }
        if (!bbTex) sc->GetBuffer(0, __uuidof(ID3D11Texture2D), (void **)&bbTex);
        D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC od = {}; od.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
        if (FAILED(vdev->CreateVideoProcessorOutputView(bbTex, ven, &od, &outView))) { printf("no output view\n"); return 1; }
        // the Mac sends BT.709 studio-range YCbCr; the screen wants full-range RGB
        D3D11_VIDEO_PROCESSOR_COLOR_SPACE in = {}, out = {};
        in.YCbCr_Matrix = 1; in.Nominal_Range = D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_16_235;
        out.RGB_Range = 0;
        vctx->VideoProcessorSetStreamColorSpace(vp, 0, &in);
        vctx->VideoProcessorSetOutputColorSpace(vp, &out);
        vctx->VideoProcessorSetStreamAutoProcessingMode(vp, 0, FALSE);
        // drivers may sharpen or denoise video by default (NVIDIA's control
        // panel can force it); a desktop must arrive exactly as encoded
        vctx->VideoProcessorSetStreamFilter(vp, 0, D3D11_VIDEO_PROCESSOR_FILTER_EDGE_ENHANCEMENT, FALSE, 0);
        vctx->VideoProcessorSetStreamFilter(vp, 0, D3D11_VIDEO_PROCESSOR_FILTER_NOISE_REDUCTION, FALSE, 0);
        // keep the picture's shape: centered, scaled to fit if sizes differ
        double s = std::min((double)W / vw, (double)H / vh);
        if (vw <= W && vh <= H) s = 1.0;
        RECT dst = {(LONG)((W - vw * s) / 2), (LONG)((H - vh * s) / 2), 0, 0};
        dst.right = dst.left + (LONG)(vw * s); dst.bottom = dst.top + (LONG)(vh * s);
        vctx->VideoProcessorSetStreamDestRect(vp, 0, TRUE, &dst);
        // The decoder's textures are padded to its block size (3440x1440 is
        // stored in 3456x1536). Without a source rect the processor draws the
        // padding too: the picture squashed, a green bar right, a dark band below.
        RECT src = {0, 0, vw, vh};
        vctx->VideoProcessorSetStreamSourceRect(vp, 0, TRUE, &src);
        gDst = dst; gScale = s;
        overlayOk = exactTex && s == 1.0 && vw == sw && vh == sh;
        printf("video %dx%d, drawn at %ldx%ld, exact tiles %s\n", vw, vh, dst.right - dst.left, dst.bottom - dst.top,
               overlayOk ? "on" : "off (picture is scaled)");
      }
      auto key = std::make_pair(tex, slice);
      ID3D11VideoProcessorInputView *iv = inViews[key];
      if (!iv) {
        D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC id = {};
        id.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D; id.Texture2D.ArraySlice = slice;
        if (FAILED(vdev->CreateVideoProcessorInputView(tex, ven, &id, &iv))) { printf("no input view\n"); return 1; }
        inViews[key] = iv;
      }
      D3D11_VIDEO_PROCESSOR_STREAM st = {};
      st.Enable = TRUE; st.pInputSurface = iv;
      double t0 = nowMs();
      vctx->VideoProcessorBlt(vp, outView, 0, 1, &st);
      // exact tiles over the video, one copy per horizontal run of them
      if (overlayOk)
        for (int ty = 0; ty < rows; ty++)
          for (int tx = 0; tx < cols;) {
            if (!valid[ty * cols + tx]) { tx++; continue; }
            int x0 = tx;
            while (tx < cols && valid[ty * cols + tx]) tx++;
            D3D11_BOX b = {(UINT)(x0 * TILE), (UINT)(ty * TILE), 0, (UINT)std::min(tx * TILE, sw), (UINT)std::min((ty + 1) * TILE, sh), 1};
            ctx->CopySubresourceRegion(bbTex, 0, gDst.left + x0 * TILE, gDst.top + ty * TILE, 0, exactTex, 0, &b);
          }
      sc->Present(vsync ? 1 : 0, (!vsync && tearing) ? DXGI_PRESENT_ALLOW_TEARING : 0);
      presMs += nowMs() - t0;
      shown++;
    }
    double t = nowMs();
    if (t - lastStat >= 5000) {
      double sec = (t - lastStat) / 1000;
      uint64_t r = gRecv.exchange(0), b = gRecvBytes.exchange(0), ti = gTilesIn.exchange(0);
      size_t exact = 0;
      for (uint8_t v : valid) exact += v;
      printf("5s: received %.1f frames/s and %llu tiles (%.1f Mbps), decoded %.1f/s, shown %.1f/s, decode avg %.2f ms max %.2f ms, "
             "present avg %.2f ms, most frames waiting at once %zu, skipped %llu, tiles dropped %llu, exact %zu%%\n",
             r / sec, (unsigned long long)ti, b * 8 / sec / 1e6, decoded / sec, shown / sec, decoded ? decMs / decoded : 0, decMax,
             shown ? presMs / shown : 0, maxBatch, (unsigned long long)skipped, (unsigned long long)drops,
             valid.empty() ? 0 : exact * 100 / valid.size());
      decoded = shown = skipped = drops = 0; decMs = decMax = presMs = 0; maxBatch = 0; lastStat = t;
    }
  }
  printf("bye\n");
  return quit ? kExitUser : 0;
}
