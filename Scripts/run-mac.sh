#!/bin/sh
# Build the Mac app, sign it with your Apple Development certificate (so macOS keeps
# microphone / system-audio permissions across rebuilds), and launch it.
set -e
cd "$(dirname "$0")/.."
xcodebuild -project SpeakerSync.xcodeproj -target SpeakerSync -configuration Release SYMROOT="$PWD/build" build -quiet 2>/dev/null || \
  xcodebuild -project SpeakerSync.xcodeproj -target SpeakerSync -configuration Release SYMROOT="$PWD/build" build | tail -20
# Install outside iCloud-synced folders: iCloud adds Finder metadata that codesign rejects.
mkdir -p "$HOME/Applications"
APP="$HOME/Applications/SpeakerSync.app"
rm -rf "$APP"
LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
# Copy without extended attributes (codesign refuses files carrying them).
ditto --norsrc --noextattr --noqtn build/Release/SpeakerSync.app "$APP"
# Remove the staging build .app so Launchpad/Spotlight doesn't accumulate duplicates.
"$LSREG" -u "$PWD/build/Release/SpeakerSync.app" >/dev/null 2>&1 || true
rm -rf "$PWD/build/Release/SpeakerSync.app"
ID=$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development|Developer ID Application/ {print $2; exit}')
if [ -n "$ID" ]; then
  codesign --force --deep --sign "$ID" "$APP"
  echo "Signed with: $ID"
else
  codesign --force --deep --sign - "$APP"
  echo "No signing certificate found; ad-hoc signed (permissions may reset after rebuilds)."
fi
"$LSREG" -f "$APP" >/dev/null 2>&1 || true
osascript -e 'tell application id "com.speakersync.mac" to quit' >/dev/null 2>&1 || true
sleep 1
open "$APP"
