#!/bin/sh
# Builds and runs the offline calibration analyzer test.
set -e
cd "$(dirname "$0")/.."
OUT="${TMPDIR:-/tmp}/speakersync-analyzer-test"
swiftc -O -parse-as-library Shared/Protocol.swift Shared/AudioSettings.swift Shared/Calibration.swift Shared/ToneMatch.swift Tests/AnalyzerTest.swift -o "$OUT"
"$OUT"
