// nvprofile: opts this program out of NVIDIA Image Scaling.
//
// Image Scaling is a global driver setting gamers turn on: it sharpens (and
// can upscale) every program that fills a monitor through the GPU the way a
// game does, and the player does exactly that. On the PC this was built on it
// was on, and the Mac's pixels arrived visibly over-sharpened. The fix is what NVIDIA
// Control Panel's per-program settings do: a driver profile for this exe with
// the setting off, so games keep it.
//
// Talks to nvapi64.dll (installed with every NVIDIA driver) through its one
// export, nvapi_QueryInterface; function IDs and struct layouts are copied
// from NVIDIA's public SDK (github.com/NVIDIA/nvapi: nvapi.h,
// nvapi_interface.h, NvApiDriverSettings.h). Not an NVIDIA machine: a no-op.
#pragma once
#include <windows.h>
#include <cstdio>
#include <cstring>
#include <cwchar>

namespace nvp {
typedef int Status;  // NVAPI_OK is 0
typedef wchar_t UStr[2048];
#pragma pack(push, 4)
struct Profile { unsigned version; UStr name; unsigned gpuSupport, isPredefined, numOfApps, numOfSettings; };
struct App { unsigned version, isPredefined; UStr appName, friendlyName, launcher; };  // NVDRS_APPLICATION_V1
struct Binary { unsigned len; unsigned char data[4096]; };
union Value { unsigned u32; Binary bin; UStr wsz; unsigned long long u64; float f32; };
struct Setting {  // NVDRS_SETTING_V1
  unsigned version; UStr name; unsigned id, type, location, isCurrentPredefined, isPredefinedValid;
  Value predefined, current;
};
#pragma pack(pop)
static_assert(sizeof(Setting) == 12320, "NVDRS_SETTING_V1 layout");
inline unsigned ver(size_t size, unsigned v) { return (unsigned)size | (v << 16); }  // MAKE_NVAPI_VERSION

const unsigned kQualityUpscaling = 0x10444444;  // NV_QUALITY_UPSCALING_ID: the "Image Scaling" checkbox; 0 = off
const unsigned kCurrentProfileLocation = 0;
}  // namespace nvp

// Returns a line for the log. Settings are read when the driver loads into a
// process, so a change made here applies from the next launch.
static const char *nvidiaImageScalingOff() {
  using namespace nvp;
  HMODULE m = LoadLibraryW(L"nvapi64.dll");
  if (!m) return "no NVIDIA driver, nothing to opt out of";
  typedef void *(__cdecl * QI)(unsigned);
  QI qi = (QI)(void *)GetProcAddress(m, "nvapi_QueryInterface");
  if (!qi) return "nvapi has no QueryInterface";
  auto init = (Status(__cdecl *)())qi(0x0150e828);
  auto create = (Status(__cdecl *)(void **))qi(0x0694d52e);
  auto destroy = (Status(__cdecl *)(void *))qi(0xdad9cff8);
  auto load = (Status(__cdecl *)(void *))qi(0x375dbd6b);
  auto save = (Status(__cdecl *)(void *))qi(0xfcbc7e14);
  auto createProfile = (Status(__cdecl *)(void *, Profile *, void **))qi(0xcc176068);
  auto findProfile = (Status(__cdecl *)(void *, wchar_t *, void **))qi(0x7e4a9a0b);
  auto createApp = (Status(__cdecl *)(void *, void *, App *))qi(0x4347a9de);
  auto findApp = (Status(__cdecl *)(void *, wchar_t *, void **, App *))qi(0xeee566b2);
  auto setSetting = (Status(__cdecl *)(void *, void *, Setting *))qi(0x577dd202);
  auto getSetting = (Status(__cdecl *)(void *, void *, unsigned, Setting *))qi(0x73bf8338);
  if (!init || !create || !destroy || !load || !save || !createProfile || !findProfile || !createApp || !findApp ||
      !setSetting || !getSetting)
    return "nvapi is missing a profile function";
  if (init()) return "nvapi didn't initialize";

  wchar_t path[MAX_PATH];
  GetModuleFileNameW(nullptr, path, MAX_PATH);
  const wchar_t *exe = wcsrchr(path, L'\\') ? wcsrchr(path, L'\\') + 1 : path;
  void *s = nullptr, *prof = nullptr;
  if (create(&s)) return "nvapi wouldn't open a settings session";
  const char *result = nullptr;
  static App app;  // ~12 KB each: kept off the stack
  static Profile p;
  static Setting set;
  static UStr exeName, profName;
  if (load(s)) { destroy(s); return "nvapi couldn't load the driver settings"; }
  wcsncpy(exeName, exe, 2047);
  wcsncpy(profName, L"Mac screen (screen-stream)", 2047);
  memset(&app, 0, sizeof app);
  app.version = ver(sizeof app, 1);
  if (findApp(s, exeName, &prof, &app) || !prof) {
    prof = nullptr;
    if (findProfile(s, profName, &prof) || !prof) {
      memset(&p, 0, sizeof p);
      p.version = ver(sizeof p, 1);
      wcsncpy(p.name, profName, 2047);
      if (createProfile(s, &p, &prof)) { destroy(s); return "nvapi wouldn't create a profile"; }
    }
    memset(&app, 0, sizeof app);
    app.version = ver(sizeof app, 1);
    wcsncpy(app.appName, exeName, 2047);
    if (createApp(s, prof, &app)) { destroy(s); return "nvapi wouldn't add this program to the profile"; }
  }
  memset(&set, 0, sizeof set);
  set.version = ver(sizeof set, 1);
  if (!getSetting(s, prof, kQualityUpscaling, &set) && set.location == kCurrentProfileLocation && set.current.u32 == 0) {
    result = "NVIDIA Image Scaling: already off for this program";
  } else {
    memset(&set, 0, sizeof set);
    set.version = ver(sizeof set, 1);
    set.id = kQualityUpscaling;
    set.type = 0;  // DWORD
    set.current.u32 = 0;
    if (setSetting(s, prof, &set)) result = "nvapi wouldn't change Image Scaling";
    else if (save(s)) result = "nvapi wouldn't save the profile";
    else result = "NVIDIA Image Scaling: turned off for this program, from its next launch";
  }
  destroy(s);
  return result;
}
