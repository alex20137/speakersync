<p align="center">
  <img src="docs/logo.png" width="96" alt="SpeakerSync logo" />
</p>

# SpeakerSync

**Turn the mismatched speakers you already own into one synced surround system on your Mac.**

Your MacBook speakers, a portable Bluetooth speaker in one corner, a powered speaker or USB DAC behind the couch: macOS can play to all of them at once (Multi-Output Device), but each one has a different latency, so the result is an echo. SpeakerSync measures every speaker's real delay from where you sit, holds the faster ones back so all of them land at the exact same moment, and places sound around you like an AV receiver would.

```
          MacBook Pro speakers (front, L/R)
                       🧑 you
   Rear-left speaker          Rear-right / Bass speaker
```

### Features

- **Automatic delay calibration** with your iPhone's (or the Mac's) microphone: chirps on each speaker, matched-filter timing, accurate to well under a millisecond in tests.
- **Quick Sync** (~15 s Mac-mic timing re-sync) when a Bluetooth speaker reconnects or shifts latency, keeping your existing EQ and speaker levels intact.
- **Any audio, system-wide** via a CoreAudio process tap: Music, Spotify, browsers, games, video — plus automatic system alert routing so macOS notifications don't blast through a raw subdevice.
- **3D surround upmixing** of stereo, receiver-style (zero-latency time-domain direct/ambience split + smooth pairwise panning), for any number of speakers at any angle — with **Music**, **Balanced**, and **Cinema** voicings.
- **Real 5.1 / 7.1 / 7.1.4 (Dolby Atmos) input** through the bundled `SpeakerSync.driver` virtual 16-channel HAL driver (or BlackHole 16ch).
- **Schroeder Parametric Room EQ & Tone Matching:** a sweep per speaker measures room modes and response so mismatched speakers sound cohesive, with Harman / Flat / Warm target curves.
- **Bass management & Pop Protection:** steep Linkwitz-Riley (LR8 48 dB/oct) crossover + front MaxxBass punch (`VirtualBass`), dedicated **Subwoofer only** mode, and adjustable **Pop Protection** (`Strong` for small portable/BT speakers, `Gentle`, or `Off` for powered subwoofers).
- **Video lip-sync & native volume keys:** decoupled virtual driver reports true end-to-end speaker latency to video players while preserving `F10`/`F11`/`F12` volume control.
- **Room Profiles & Bluetooth resilience:** save named room setups (with optional auto-switch on Bluetooth connect), automatic dropout/blip recovery, and LUFS song-to-song auto-leveling.
- **Guided first-run onboarding:** 4-step Setup Guide to pick speakers, install the optional HAL driver, place speakers on the live stage, and calibrate.
- **iPhone remote:** one-tap setup from your seat, automatic stereo-mic speaker position finding, surround check, and live controls over Wi-Fi.

### Why this exists

| | Per-speaker delay | Measures delay for you | Surround placement & Room EQ | Open source |
|---|---|---|---|---|
| macOS Multi-Output Device | – | – | – | – |
| [Airfoil](https://rogueamoeba.com/airfoil/mac/) | manual | tries to match | – | – |
| [Tutti](https://www.producthunt.com/products/tutti-2) | manual, by ear | – | – | – |
| [PairPods](https://mac.softpedia.com/get/Audio/PairPods.shtml) | – | – | – | ✓ (2 devices) |
| **SpeakerSync** | ✓ | ✓ (microphone) | ✓ | ✓ |

### Requirements and limits

- macOS 14.4+ (CoreAudio process tap), Xcode 16+ to build. The iPhone remote needs iOS 17+ and is optional.
- Total latency is that of your slowest speaker, typically **150–300 ms** with Bluetooth. Great for music and video (lip-sync handles the picture), not for low-latency gaming.
- Stereo sources are upmixed, so the 3D effect is synthesized from stereo cues unless you feed discrete 5.1 / 7.1 / 7.1.4 Atmos via the virtual driver.
- Calibration plays chirps and sweeps at 40% of SpeakerSync's volume. Test sounds only play when you trigger them.

### Privacy

Everything stays on your devices. The microphone is used only during calibration, and the Mac and iPhone talk directly over your local network (Bonjour or direct IP). No accounts, analytics, or internet access.

## How the sync works

- **One clock.** All real speakers go into a private CoreAudio *aggregate device*; the non-clock speakers get CoreAudio drift compensation so they never wander apart over a long session.
- **System audio capture** uses a CoreAudio process tap (macOS 14.4+) with the original output muted, so you only hear the re-routed, aligned copy. The app excludes itself, so there's no feedback.
- **Alignment.** Each speaker reads from a shared ring buffer `delay` samples in the past, where `delay = slowest latency − its latency`. Changing a delay crossfades smoothly without clicks.
- **Calibration** plays chirps on each speaker in turn, scheduled at exact sample positions on the single output clock. The microphone (iPhone or Mac) records them and a matched filter finds each arrival time. Only *differences* matter, so the phone and Mac never need synced clocks.
- **Nudge** goes ±400 ms per speaker. A negative nudge on the slowest speaker delays all the others instead, so "earlier" always works.
- **Bluetooth resilience & Watchdog.** If a speaker briefly drops or replaces its CoreAudio ID, SpeakerSync keeps playing on the remaining speakers and automatically rejoins it when it returns, offering a one-click **Quick Sync** if its Bluetooth latency shifted. Calibration logs live under `Subsystem == "com.speakersync.mac"`: `/usr/bin/log show --last 5m --predicate 'subsystem == "com.speakersync.mac"'`.

## Video lip-sync & Native Driver

A single Bluetooth speaker stays in sync with video because it reports its latency to macOS, and players (Safari, Chrome, TV, QuickTime, IINA…) hold the picture back by that much. Behind a raw aggregate, players only see the MacBook's ~25 ms, so the picture runs ahead.

When the included **SpeakerSync.driver** HAL plugin is installed (`./Scripts/install-driver.sh`):

1. **SpeakerSync** appears as a 16-channel macOS output device supporting Stereo, 5.1, 7.1, and 7.1.4 Atmos, native Mac keyboard volume keys (`F10`/`F11`/`F12`), and live dynamic `kAudioDevicePropertyLatency`.
2. SpeakerSync bridges the virtual driver cleanly into the DSP engine over a lock-free ring buffer (completely decoupled from the real output aggregate so there are zero latency feedback loops).
3. Mac system alerts are automatically routed into SpeakerSync while playing (and restored on Stop/Quit) so loud macOS pings never bypass calibration or blast at full volume on a single speaker.
4. **Adjust** fine-tunes video timing by ear (−200…+300 ms). Without the HAL driver installed, SpeakerSync can still create an aggregate lip-sync wrapper or run purely via System Audio tap.

## 3D surround & Real Atmos input

Place each speaker around you on the interactive stage (or pick a preset like *Front Left*, *Center*, or *Behind*).

- **3D Surround (from Stereo):** A zero-latency time-domain upmixer splits direct panned sound from uncorrelated room ambience, anchors stereo dialogue at front center, steers out-of-phase surround cues behind you, and renders smoothly across whichever real speakers bracket each direction.
- **Discrete 5.1 / 7.1 / 7.1.4 (Dolby Atmos):** Select **Source › Surround input › SpeakerSync** (or BlackHole 16ch) and choose `5.1`, `7.1`, or `7.1.4`. SpeakerSync configures the virtual driver's channel layout and maps each discrete bed + height channel onto your physical speaker layout. If an app (like some browser streams) sends only 2.0 stereo, SpeakerSync holds discrete mode across brief stereo scenes and seamlessly falls back to 3D upmix when sustained stereo music arrives.

## Bass management & Pop Protection

Like an AV receiver with a dedicated subwoofer:

- **Crossover & Sub Assist:** Linkwitz-Riley 8th-order (`48 dB/oct`) or 4th-order (`24 dB/oct`) crossover routes deep sub-bass (`< 60–140 Hz`) to the chosen bass speaker while keeping front speakers clean. **Keep front bass (Sub assist)** lets capable front speakers stay full-range while augmenting deep sub-bass.
- **Subwoofer only (isolated bass):** Strips mids and highs from the bass speaker so you can push sub power (`−24…+24 dB`) without pulling vocals behind you.
- **Pop protection (`Off | Gentle | Strong`):** **Strong** (default) caps sudden sub-bass transients and limits excursion so compact Bluetooth/portable speakers don't pop on heavy drops; **Gentle** adds dynamic headroom for medium speakers; **Off** bypasses bass compression completely for powered subwoofers.
- **Plays the bass (`Automatic`):** Prefers dedicated subs/soundbars, then full-size wired/external speakers, then built-in speakers, ahead of tiny pocket Bluetooth speakers.

## Download (macOS 14.4+)

Grab the latest universal (Apple Silicon + Intel) `.dmg` from [**GitHub Releases**](https://github.com/alex20137/speakersync/releases/latest):

1. Open the `.dmg` and drag **SpeakerSync.app** to **Applications**.
2. **First launch:** Because this free open-source release is ad-hoc signed (not notarized with a paid Apple Developer ID certificate), macOS Gatekeeper blocks it on first launch. Open **System Settings › Privacy & Security** and click **Open Anyway**, or run:
   ```bash
   xattr -cr /Applications/SpeakerSync.app
   ```
3. **Optional (recommended):** Double-click **Install Driver.command** inside the `.dmg` to install `SpeakerSync.driver` for 7.1.4 Dolby Atmos input, automatic video lip-sync, and keyboard volume keys.

## Build from source

Requirements: Xcode 16+, macOS 14.4+, iOS 17+.

**1. Build & launch the Mac app** (builds, signs with your Apple Development certificate if available so macOS keeps permissions across rebuilds, installs to `~/Applications`, and launches):

```bash
./Scripts/run-mac.sh
```

**2. Optional: Install the 16-channel HAL driver** (recommended for Video Lip-Sync, keyboard volume keys, and 7.1.4 Atmos):

```bash
./Scripts/install-driver.sh
```

The first time you press **Start**, macOS asks to allow **Screen & System Audio Recording** and **Microphone**. Signing with a real certificate keeps those permissions across rebuilds.

**3. Optional: Build the iPhone remote:** Create `Config/Local.xcconfig` (git-ignored) with your Apple Team ID and a unique bundle ID, then run the `SpeakerSyncRemote` scheme on your iPhone (free Apple ID works; expires every 7 days):

```
DEVELOPMENT_TEAM = ABCDE12345
REMOTE_BUNDLE_ID = com.speakersync.remote.yourname
```

## Quick Start

1. Pair or plug in your speakers, then launch SpeakerSync.
2. Follow the built-in **Setup Guide** (or open it anytime from the toolbar **Setup** button):
   - Enable 2+ speakers and pick your bass speaker size (`Compact / BT`, `Medium`, or `Sub / Large`).
   - Optionally install `SpeakerSync.driver`.
   - Drag speakers on the stage map (use the chime icon to identify each one).
   - Run **Calibrate** with the iPhone Remote from your listening seat (best: adds Room EQ + level matching + auto speaker positions) or right from your Mac microphone.
3. Run **Surround check** to trim per-speaker balance, and save setups into **Profiles**.

## Tests

```bash
./Tests/run-analyzer-test.sh   # calibration: sub-ms offsets, drifting speakers, tone matching, stereo-mic directions
./Tests/run-render-test.sh     # DSP engine: delays, 3D steering, 7.1.4 routing, EQ, bass pop protection, lip-sync bridge
./Scripts/install-driver.sh --build-only
```

## Layout

```
Shared/   protocol, chirp + matched-filter analyzer, Room EQ fitter, mic recorder
Mac/      CoreAudio engine (aggregate + process tap + driver bridge), DSP renderer, SwiftUI UI, onboarding, Bonjour server
iOS/      iPhone Remote: Bonjour/IP discovery, calibration recording, stereo-mic positions, surround check
Driver/   16-channel CoreAudio HAL AudioServerPlugIn (SpeakerSync.driver)
Scripts/  Mac build/sign/launch script and HAL driver builder/installer
Config/   Info.plists, signing (Signing.xcconfig + git-ignored Local.xcconfig)
Tests/    offline analyzer and renderer tests (silent, zero audio output)
```

## Contributing

Bug reports with your speaker models, layout, and macOS version are very welcome. See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

[MIT](LICENSE)
