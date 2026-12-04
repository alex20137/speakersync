#!/bin/sh
# Compile, sign, and optionally install the SpeakerSync CoreAudio HAL driver
# (16ch 7.1.4 Dolby Atmos loopback + dynamic lip-sync latency + native volume keys).
#
# Usage:
#   ./Scripts/install-driver.sh --build-only   # Build & sign into build/SpeakerSync.driver
#   ./Scripts/install-driver.sh                # Build, sign, install to /Library/Audio/Plug-Ins/HAL/ & restart coreaudiod
set -e
cd "$(dirname "$0")/.."

BUILD_ONLY=0
if [ "${1:-}" = "--build-only" ]; then
  BUILD_ONLY=1
fi

BUNDLE="build/SpeakerSync.driver"
rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS"

ARCH="$(uname -m)"
echo "Building SpeakerSync.driver ($ARCH)..."
clang -O2 -Wall -Wextra -Werror -bundle -fvisibility=hidden \
  -arch "$ARCH" \
  -mmacosx-version-min=14.0 \
  -framework CoreAudio -framework CoreFoundation \
  -o "$BUNDLE/Contents/MacOS/SpeakerSync" \
  Driver/SpeakerSyncDriver.c

cp Driver/Info.plist "$BUNDLE/Contents/Info.plist"

ID=$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application|Apple Development/ {print $2; exit}')
if [ -n "$ID" ]; then
  codesign --force --sign "$ID" "$BUNDLE"
  echo "Signed $BUNDLE with: $ID"
else
  codesign --force --sign - "$BUNDLE"
  echo "Signed $BUNDLE ad-hoc (no Developer ID / Apple Development identity found)."
fi

if [ "$BUILD_ONLY" -eq 1 ]; then
  echo "Built cleanly at $BUNDLE"
  echo "To install system-wide:"
  echo "  sudo cp -R $BUNDLE /Library/Audio/Plug-Ins/HAL/"
  echo "  sudo chown -R root:wheel /Library/Audio/Plug-Ins/HAL/SpeakerSync.driver"
  echo "  sudo killall coreaudiod   # launchd restarts it; works with SIP on"
  exit 0
fi

echo "Installing to /Library/Audio/Plug-Ins/HAL/SpeakerSync.driver (requires admin password)..."
sudo rm -rf /Library/Audio/Plug-Ins/HAL/SpeakerSync.driver
sudo ditto --norsrc --noextattr --noqtn "$BUNDLE" /Library/Audio/Plug-Ins/HAL/SpeakerSync.driver
sudo chown -R root:wheel /Library/Audio/Plug-Ins/HAL/SpeakerSync.driver
# Restart Core Audio so it loads the new driver. `launchctl kickstart` on coreaudiod is refused
# while System Integrity Protection is on (error 150), so stop it with killall instead: launchd
# restarts it straight away. This works with SIP fully enabled - nothing here touches SIP.
if ! sudo launchctl kickstart -kp system/com.apple.audio.coreaudiod 2>/dev/null; then
  sudo killall coreaudiod
fi
echo "Installed! Select \"SpeakerSync\" in SpeakerSync or System Settings > Sound."
