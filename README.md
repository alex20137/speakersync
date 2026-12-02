# SpeakerSync

Turn a pile of mismatched speakers into one synced "surround" setup on macOS — e.g.

```
   JBL Go 4            MacBook Pro speakers            Spark Mini
    (Left)              (Center, L/R stereo)             (Right)
                              🧑 you
```

A Mac app captures your system audio (or one app, a file, or test noise), upmixes the stereo
signal per speaker role, and **delays the faster speakers so everything arrives in time with the
slowest Bluetooth speaker**. An iPhone companion app measures each speaker's real delay from your seat.

## How the sync works

- **One clock.** All speakers go into a private CoreAudio *aggregate device*; the non-clock
  speakers get CoreAudio drift compensation so they never wander apart over a long session.
- **System audio capture** uses a CoreAudio process tap (macOS 14.2+) with the original output
  muted, so you only hear the re-routed, aligned copy. The app excludes itself, so there's no feedback.
- **Alignment.** Each speaker reads from a shared ring buffer `delay` samples in the past, where
  `delay = slowest latency − its latency`. Changing a delay crossfades, so nudging doesn't click.
- **Calibration** plays a short chirp on each speaker in turn, scheduled at exact sample positions
  on the single output clock. The microphone (iPhone or Mac) records them and a matched filter finds
  each arrival time. Only *differences* matter, so the phone and the Mac never need synced clocks.
  It repeats 3× and takes the median. It also measures loudness, so it can match levels.

Expect roughly **150–300 ms of total latency** (that's Bluetooth). Fine for music and YouTube.
Video players usually don't know about the extra delay, so lip-sync can drift. Not for gaming.

## Roles

| Role | Plays |
|---|---|
| Left / Right | L / R. The **width** slider (>100%) pushes them wider |
| Center (L/R stereo) | Full stereo image on a 2-channel device (e.g. MacBook speakers) |
| Center (mono) | (L+R)/2 |
| Surround L / R | Low-passed L−R "ambience", Haas-delayed 15 ms |
| Mono | Full mix on every channel |

Defaults: built-in speakers → Center, anything named JBL/Go 4 → Left, Spark → Right.

## Build & run

Requirements: Xcode 16+ (built with Xcode 27), macOS 14.4+, iOS 17+.

```bash
open SpeakerSync.xcodeproj
```

- **Mac:** choose the `SpeakerSync` scheme → Run. The first time you press **Start**, macOS asks to
  allow *System Audio Recording*: allow it under System Settings › Privacy & Security ›
  Screen & System Audio Recording.
- **iPhone:** choose `SpeakerSyncRemote`, pick your iPhone, and under Signing & Capabilities set your
  Team (a free Apple ID works). Change the bundle ID if Xcode says it's taken. Allow Local Network
  + Microphone when it asks.

From the command line (Mac app only):

```bash
xcodebuild -project SpeakerSync.xcodeproj -target SpeakerSync -configuration Release SYMROOT="$PWD/build" build
open build/Release/SpeakerSync.app
```

## Using it

1. Pair the JBL Go 4 and Spark Mini with the Mac (System Settings › Bluetooth).
2. Turn them on in SpeakerSync, check their roles, and press **Start**.
3. Sit in your listening spot with the iPhone app open → **Calibrate** (≈12 s, keep quiet).
   No iPhone? Use **Calibrate** under "Or use this Mac's microphone".
4. Fine-tune by ear with **Nudge** (ms), or run **Verify & fine-tune**.
   The ((·)) button plays noise on one speaker so you can tell them apart.

## Tests

```bash
./Tests/run-analyzer-test.sh   # calibration math: recovers offsets within 0.1 ms, even with strong reflections
./Tests/run-render-test.sh     # mixer: role routing + sample-exact delays
```

## Layout

```
Shared/   protocol, chirp + matched-filter analyzer, mic recorder (both apps)
Mac/      CoreAudio engine (aggregate + tap + IOProc), real-time mixer, SwiftUI UI, Bonjour server
iOS/      Remote: Bonjour discovery, calibration recording, per-speaker trim
Config/   Info.plists
```
