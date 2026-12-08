# Screen Stream

Use a Windows PC's monitors as extra Mac displays. Click a monitor in the Mac's menu bar and it becomes a Mac screen; click it again and Windows has it back. The PC's own mouse and keyboard drive the Mac while the pointer is on one of those screens.

<img src="docs/panel.png" width="420" alt="The menu bar panel: the PC's three monitors drawn to scale, two of them on">

Built for a desk with a Mac laptop beside a PC and its monitors, with both machines on the same [Tailscale](https://tailscale.com) network. No cables, no capture card, no third-party remote desktop.

## What it does

- **One click per monitor.** The panel draws the PC's monitors to scale, as they sit on the desk. Click one to turn it on or off, or turn them all on at once. Right-click one to set its interface size, 100% to 200% as in Windows' display settings; a screen that's on resizes in place.
- **They behave like real Mac displays.** Each is a macOS virtual display at the monitor's full resolution, at the interface size you picked for it (125% to start). They sit in a row against whichever edge of the laptop's screen you pick in the panel (the top, to start), so a window dragged off that edge lands on the PC.
- **Sharp, not just fast.** Moving content arrives as hardware HEVC video. Once a 64×64 region has held still for 100 ms, its exact pixels follow and are laid over the video, so text and small colored marks end up bit-for-bit identical to the Mac's.
- **Input goes both ways.** On a Mac screen, the PC's mouse and keyboard control the Mac. Touching the Mac's own trackpad or keyboard takes the pointer back.
- **Windows stays in charge of its monitors otherwise.** Nothing turns on by itself. If the PC sleeps or drops off the network, its screens are held for 15 seconds, then turned off so no Mac window is stranded where nobody can see it.

## How it works

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/how-it-works-dark.svg">
  <img src="docs/how-it-works-light.svg" alt="Diagram: how it works">
</picture>

- **Mac** (`mac/`, Objective-C): the menu bar app. Each screen is a virtual display made with `CGVirtualDisplay`, captured with ScreenCaptureKit and encoded on the Mac's hardware HEVC encoder in low-latency mode. The lossless tile codec is in `common/tilecodec.h`.
- **PC** (`pc/`, C++): `macscreen.exe` is both the agent and the player. The agent runs at sign-in, dials the Mac and reports its monitors. When the Mac turns one on, the agent starts a player for it: a borderless window over that monitor that decodes on the GPU (FFmpeg with D3D11VA), draws the newest frame and sends input back.
- **Wire protocol**: `common/proto.h`, carried over Tailscale.

## Requirements

- A Mac on macOS 14 or later. Developed on an M4 Pro MacBook Pro.
- A Windows 10 or 11 PC with a GPU that decodes HEVC in hardware (any recent NVIDIA, AMD or Intel).
- Tailscale on both machines. On the PC, use the Windows Tailscale app, not one running inside WSL.
- To build: Xcode's command line tools and [Homebrew](https://brew.sh) on the Mac. Both halves build on the Mac.

## Install

**1. The Mac app.**

```sh
xcode-select --install   # if clang is missing
mac/build.sh --install
```

This builds `Screen Stream.app`, copies it to `~/Applications` and starts it. macOS asks for two permissions: Screen Recording (to capture the virtual screens) and Accessibility (so the PC's input can move the pointer and type). The app signs itself with your Apple Development certificate if you have one (a free Apple ID in Xcode gives you one); without it, it signs ad hoc and macOS asks for both permissions again after every rebuild.

Click the new menu bar icon and enter the PC's Tailscale address (Tailscale's menu on the PC shows it, `100.x.y.z`). Only that address can connect. The panel then shows the command that sets up the PC, with this Mac's address and its pairing key filled in, and a button that copies it.

**2. The PC agent.** Build it on the Mac:

```sh
brew install mingw-w64
```

Download FFmpeg's Windows LGPL shared build, `ffmpeg-n9.1-latest-win64-lgpl-shared`, from [BtbN/FFmpeg-Builds](https://github.com/BtbN/FFmpeg-Builds/releases), and unpack it so that `pc/third_party/ffmpeg/include` exists. Then:

```sh
pc/build.sh
```

Copy the contents of `pc/out` to a folder on the PC and, in that folder, run the command from the Mac's panel. It looks like this:

```powershell
powershell -ExecutionPolicy Bypass -File install-agent.ps1 -Mac 100.x.y.z -Key XXXXX-XXXXX-XXXXX-XXXXX-XXXXX
```

The agent starts now and at every sign-in. `install-agent.ps1 -Remove` takes it out again and deletes the key.

## Use

Click the menu bar icon, then click a monitor. On the PC, Ctrl+Alt+Shift+Q closes the Mac screen you're working in and hands that monitor back to Windows.

To point the Mac at a different PC, or to replace the pairing key (both PCs and keys can be swapped this way):

```sh
defaults delete io.thornlabs.screenstream pcAddress    # a different PC
defaults delete io.thornlabs.screenstream pairingKey   # a new key
```

Then quit Screen Stream from its panel, open it again, and run the command its panel shows on the PC.

## Things to know

- **`CGVirtualDisplay` is a private macOS API**, the one display tools such as BetterDisplay use. Apple could change or remove it in any macOS update.
- **The Mac has one hardware video encoder, and every screen shares it.** One busy screen runs at 60 fps. Three busy screens at once (all of them scrolling or playing video) drop to roughly 22 fps each. Still screens cost almost nothing.
- **NVIDIA PCs:** the player opts itself out of NVIDIA Image Scaling with a per-program driver profile, so the Mac's pixels aren't sharpened. NVIDIA's overlay may still take a player for a game and show its "Press Alt+Z" popup. To silence it, press Alt+Z, open Settings, then Notifications, and turn off "Open/close in-game overlay".
- **Fixed for now:** 60 Hz on every screen (`kHz` in `mac/app.m`).

## Security

A connection to the Mac can move its pointer and type on its keyboard, and a connection to the PC decides what its monitors show and receives what is typed into them. So neither side trusts the other for its address alone.

- **A pairing key.** The Mac makes a random 125-bit key once and keeps it in its preferences; the PC keeps it in `pairing.key` beside `macscreen.exe`. Every connection, in both directions, opens with a challenge and response (HMAC-SHA256 over fresh random numbers from both sides, in `common/auth.h`), and neither side sends anything else until the other has proved it holds the key. A device answering at the Mac's address, such as a rogue router while the PC's Tailscale is switched off, or another device on the tailnet, gets nothing.
- **Tailscale only.** The Mac listens only on its Tailscale interface and accepts only the PC address it was given. The PC opens no ports: its agent dials out, and only to a Tailscale address.
- **What the key doesn't do:** it decides who gets a session. Encrypting the traffic is Tailscale's job, and a session that doesn't ride Tailscale never reaches the real other machine.
- On the PC, keys go to the Mac only while a Mac screen's window is in front. Nothing on either machine logs keystrokes or screen content.

## Tests

`tests/codec_test.c` round-trips the tile codec over many kinds of content and requires exact output, and feeds it truncated and corrupted data, which it must refuse without crashing:

```sh
cc -O2 -o codec_test tests/codec_test.c && ./codec_test
```

`tests/auth_test.c` checks the pairing handshake's hashing against published test vectors (FIPS 180-4, RFC 4231):

```sh
cc -O2 -o auth_test tests/auth_test.c && ./auth_test
```

`tests/client.c` stands in for the PC player against `screenstream --test` (synthetic screens on 127.0.0.1) and checks that what it would show matches the Mac's screen exactly. Usage is at the top of the file.

## License

MIT, see [LICENSE](LICENSE). The PC build links FFmpeg's LGPL shared libraries; their DLLs are copied next to `macscreen.exe` and remain under the LGPL.
