#!/bin/zsh
# Builds the Mac side as "Screen Stream.app" in mac/out, signed with an Apple
# Development identity: macOS ties the Screen Recording and Accessibility
# permissions to the signature, and a stable identity keeps them across
# rebuilds (an ad-hoc signature changes every build, so permission would be
# asked again each time). --install also copies it to ~/Applications (outside
# ~/Documents, which macOS guards from apps started at login) and restarts it.
set -e
cd "${0:A:h}"
app="out/Screen Stream.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
clang -O2 -Wall -fobjc-arc -framework AppKit -framework Foundation -framework CoreGraphics -framework CoreMedia \
  -framework CoreVideo -framework CoreText -framework ImageIO -framework QuartzCore -framework ScreenCaptureKit \
  -framework VideoToolbox -framework ApplicationServices -framework ServiceManagement \
  main.m app.m panel.m screen.m input.m testsrc.m -o "$app/Contents/MacOS/screenstream"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>io.thornlabs.screenstream</string>
    <key>CFBundleName</key><string>Screen Stream</string>
    <key>CFBundleExecutable</key><string>screenstream</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST
identity="${SCREENSTREAM_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/ { print $2; exit }')}"
if [[ -z "$identity" ]]; then
  # Without one (a free Apple ID in Xcode gives you one), sign ad hoc: it runs
  # the same, but macOS asks for both permissions again after every rebuild.
  echo "no Apple Development identity: signing ad hoc"
  identity="-"
fi
codesign --force --sign "$identity" "$app"
echo "built $app"
if [[ "$1" == "--install" ]]; then
  pkill -x screenstream && sleep 1 || true
  mkdir -p ~/Applications
  rm -rf ~/Applications/"Screen Stream.app"
  cp -R "$app" ~/Applications/
  open ~/Applications/"Screen Stream.app"
  echo "installed and started ~/Applications/Screen Stream.app"
fi
