#!/bin/sh
# Package universal (arm64 + x86_64), ad-hoc signed SpeakerSync.app + prebuilt SpeakerSync.driver
# into a compressed .dmg disk image ready for free distribution (e.g. GitHub Releases).
#
# Usage:
#   ./Scripts/package-dmg.sh [version]   # e.g. ./Scripts/package-dmg.sh v1.0.0
set -eu
cd "$(dirname "$0")/.."

VERSION="${1:-v1.0.0}"
DIST="$PWD/build/dist"
# Stage outside ~/Documents so iCloud Drive doesn't attach Finder/fileprovider xattrs that codesign rejects.
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
DMG="$DIST/SpeakerSync-$VERSION.dmg"
SUMS="$DIST/SHA256SUMS.txt"

rm -rf "$DMG"
mkdir -p "$DIST"

echo "1/4 Building universal SpeakerSync.app (arm64 + x86_64)..."
xcodebuild -project SpeakerSync.xcodeproj \
  -target SpeakerSync \
  -configuration Release \
  ARCHS="arm64 x86_64" \
  ONLY_ACTIVE_ARCH=NO \
  SYMROOT="$PWD/build" \
  CODE_SIGNING_ALLOWED=NO \
  build -quiet

APP="$STAGE/SpeakerSync.app"
ditto --norsrc --noextattr --noqtn "build/Release/SpeakerSync.app" "$APP"
LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
"$LSREG" -u "$PWD/build/Release/SpeakerSync.app" >/dev/null 2>&1 || true
rm -rf "$PWD/build/Release/SpeakerSync.app"
xattr -cr "$APP"
# Ad-hoc sign public releases so no personal developer certificate identity is embedded.
codesign --force --deep --sign - "$APP"

echo "2/4 Building universal SpeakerSync.driver (arm64 + x86_64)..."
DRV="$STAGE/SpeakerSync.driver"
mkdir -p "$DRV/Contents/MacOS"
clang -O2 -Wall -Wextra -Werror -bundle -fvisibility=hidden \
  -arch arm64 -arch x86_64 \
  -mmacosx-version-min=14.0 \
  -framework CoreAudio -framework CoreFoundation \
  -o "$DRV/Contents/MacOS/SpeakerSync" \
  Driver/SpeakerSyncDriver.c
cp Driver/Info.plist "$DRV/Contents/Info.plist"
xattr -cr "$DRV"
codesign --force --sign - "$DRV"

echo "3/4 Populating DMG staging folder..."
ln -s /Applications "$STAGE/Applications"

cat > "$STAGE/Install Driver.command" <<'EOF'
#!/bin/sh
# Optional: installs SpeakerSync.driver into CoreAudio HAL for 7.1.4 Dolby Atmos input,
# dynamic video lip-sync, and native Mac keyboard volume keys (F10/F11/F12).
set -e
DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$DIR/SpeakerSync.driver"
DEST="/Library/Audio/Plug-Ins/HAL/SpeakerSync.driver"

if [ ! -d "$SRC" ]; then
  echo "Error: SpeakerSync.driver not found next to this script ($SRC)."
  exit 1
fi

echo "Installing SpeakerSync.driver to $DEST (requires administrator password)..."
sudo rm -rf "$DEST"
sudo ditto --norsrc --noextattr --noqtn "$SRC" "$DEST"
sudo xattr -cr "$DEST" 2>/dev/null || true
sudo chown -R root:wheel "$DEST"

if ! sudo launchctl kickstart -kp system/com.apple.audio.coreaudiod 2>/dev/null; then
  sudo killall coreaudiod || true
fi

echo ""
echo "Done! SpeakerSync.driver is installed and active."
echo "You can close this Terminal window and launch SpeakerSync."
EOF
chmod +x "$STAGE/Install Driver.command"

cat > "$STAGE/README-Install.txt" <<EOF
SpeakerSync $VERSION (macOS 14.4+, Apple Silicon & Intel)
=======================================================

1. Install SpeakerSync
   Drag SpeakerSync.app onto the Applications link in this window.

2. First launch (free ad-hoc build)
   This free open-source build is not signed with a paid Apple Developer ID
   notarization certificate, so macOS Gatekeeper will warn on first launch.
   Either:
     - Try opening SpeakerSync once, then go to System Settings > Privacy & Security
       and click "Open Anyway", OR
     - Run in Terminal:
         xattr -cr /Applications/SpeakerSync.app

3. Optional: Install SpeakerSync.driver (Atmos, Lip-Sync & Volume Keys)
   Double-click "Install Driver.command" (or right-click -> Open) to install the
   included universal 16-channel virtual audio driver into /Library/Audio/Plug-Ins/HAL/.
   (You can also use SpeakerSync right away without it via macOS System Audio capture.)
EOF

echo "4/4 Verifying universal binaries, signatures, and creating $DMG..."
for BIN in "$APP/Contents/MacOS/SpeakerSync" "$DRV/Contents/MacOS/SpeakerSync"; do
  INFO="$(lipo -info "$BIN")"
  echo "  lipo: $INFO"
  echo "$INFO" | grep -q "x86_64"
  echo "$INFO" | grep -q "arm64"
done

codesign --verify --deep --strict "$APP"
codesign --verify --deep --strict "$DRV"

hdiutil create \
  -volname "SpeakerSync $VERSION" \
  -srcfolder "$STAGE" \
  -ov -format UDZO \
  "$DMG"

hdiutil verify "$DMG"
(cd "$DIST" && shasum -a 256 "SpeakerSync-$VERSION.dmg" > SHA256SUMS.txt)
cat "$SUMS"
echo "Created $DMG"
