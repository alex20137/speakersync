#!/bin/sh
# Builds and runs the offline mixer test.
set -e
cd "$(dirname "$0")/.."
OUT="${TMPDIR:-/tmp}/speakersync-render-test"
swiftc -O -parse-as-library Shared/Protocol.swift Shared/AudioSettings.swift Shared/Calibration.swift Shared/ToneMatch.swift Mac/RenderState.swift Mac/CoreAudioHelpers.swift Mac/SyncEngine.swift Tests/RenderTest.swift -o "$OUT"
"$OUT"
