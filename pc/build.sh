#!/bin/zsh
# Builds the Windows player on the Mac with mingw-w64 (brew install mingw-w64)
# against FFmpeg's Windows shared build in third_party/ffmpeg (BtbN's
# ffmpeg-n9.1-latest-win64-lgpl-shared). Output: out/ holds macscreen.exe and the
# DLLs it needs, ready to copy to the PC.
set -e
cd "${0:A:h}"
FF=third_party/ffmpeg
mkdir -p out
# -mwindows: no console window when Windows starts the agent at login; logs go to files (--log)
x86_64-w64-mingw32-g++ -O2 -std=c++17 -static -mwindows -I$FF/include player.cpp agent.cpp -o out/macscreen.exe \
  -L$FF/lib -lavcodec -lavutil -ld3d11 -ldxgi -lws2_32 -luser32 -lole32 -luuid -lbcrypt
cp $FF/bin/avcodec-63.dll $FF/bin/avutil-61.dll $FF/bin/swresample-7.dll install-agent.ps1 out/
ls -la out
