# SpeakerSync

**Turn the mismatched speakers you already own into one synced surround system on your Mac.**

Your MacBook speakers, a JBL in one corner, a Bluetooth speaker from a different brand behind the
couch: macOS can play to all of them at once (Multi-Output Device), but each one has a different
delay, so the result is an echo. SpeakerSync measures every speaker's real delay from where you sit,
holds the faster ones back so all of them land at the same moment, and places sound around you like
an AV receiver would.

```
          MacBook Pro speakers (front, L/R)
                       🧑 you
   JBL Go 4 (rear left)          Spark Mini (rear right, plays the bass)
```

### Features

- **Automatic delay calibration** with your iPhone's (or the Mac's) microphone: warm log-sweep chirps
  on each speaker, matched-filter timing with a robust fit that copes with Bluetooth clock drift.
- **Any audio, system-wide** via a CoreAudio process tap: Music, Spotify, browsers, games, video.
- **3D surround upmixing** of stereo with three voicings (Music, Balanced, Cinema), for any number of
  speakers at any angle.
- **Real 5.1 / 7.1 / 7.1.4 (Atmos) input** through the SpeakerSync virtual driver or BlackHole.
- **Room EQ and tone matching:** a sweep per speaker measures how each one sounds, and parametric EQ
  pulls mismatched speakers toward one target curve (like Audyssey or Dirac on a receiver).
- **Bass management:** a steep crossover sends deep bass to the one speaker that can play it, with
  crossover and bass level set from the measurement, plus subsonic and excursion protection.
- **Loudness:** level matching, an auto-leveler that evens out loud and quiet songs, and a lookahead
  limiter so nothing clips.
- **Video lip-sync:** players see the true total delay, so the picture waits for the sound.
- **Speaker positions** by turning around once in your seat with the iPhone, or by pointing at each speaker.
- **10-band equalizer**, per-speaker level, bass and nudge, room profiles, menu bar control and
  keyboard volume keys.
- **iPhone remote:** one-tap setup from your seat, surround check, adjust anything.

### Why this exists

| | Per-speaker delay | Measures delay for you | Surround placement | Open source |
|---|---|---|---|---|
| macOS Multi-Output Device | – | – | – | – |
| [Airfoil](https://rogueamoeba.com/airfoil/mac/) | manual | tries to match | – | – |
| [Tutti](https://www.producthunt.com/products/tutti-2) | manual, by ear | – | – | – |
| [PairPods](https://mac.softpedia.com/get/Audio/PairPods.shtml) | – | – | – | ✓ (2 devices) |
| **SpeakerSync** | ✓ | ✓ (microphone) | ✓ | ✓ |

### Requirements and limits

- macOS 14.4+ (process tap), Xcode 16+ to build. The iPhone remote needs iOS 17+ and is optional.
- Total latency is that of your slowest speaker, typically **150–300 ms** with Bluetooth. Great for
  music and video (lip-sync handles the picture), not for games.
- Stereo sources are upmixed, so the 3D effect is simulated: there's no height or object data.
- A full calibration plays chirps and sweeps for about 20–25 seconds, at 40% of SpeakerSync's volume.
  Test sounds only play when you press them.
- The optional virtual driver installs into `/Library/Audio/Plug-Ins/HAL` and needs an admin password.

### Privacy

Everything stays on your devices. The microphone is used only during calibration, and the Mac and
iPhone talk directly over your local network (Bonjour). No accounts, analytics or internet access.

## How the sync works

- **One clock.** All speakers go into a private CoreAudio *aggregate device*; the non-clock
  speakers get CoreAudio drift compensation so they never wander apart over a long session.
- **System audio capture** uses a CoreAudio process tap with the original output muted, so you only
  hear the re-routed, aligned copy. The app excludes itself, so there's no feedback.
- **Alignment.** Each speaker reads from a shared ring buffer `delay` samples in the past, where
  `delay = slowest latency − its latency`. Changing a delay crossfades, so nudging doesn't click.
- **Calibration** plays a short chirp (a 150 Hz–12 kHz log sweep with soft fades) on each speaker in
  turn, scheduled at exact sample positions on the single output clock. The microphone (iPhone or
  Mac) records them and a matched filter finds each arrival time. Only *differences* matter, so the
  phone and the Mac never need synced clocks. Each speaker chirps several times and a robust fit
  rejects outliers.

Expect roughly **150–300 ms of total latency** (that's Bluetooth). Fine for music and video
(see lip-sync below). Not for gaming.

- **Nudge** goes ±400 ms per speaker. A negative nudge on the slowest speaker delays all the
  others instead, so "earlier" always works.
- **Quick Sync** (about 2.5 s) re-measures timing only with the Mac's microphone, for when a Bluetooth
  speaker reconnects with a different delay. It uses the seat-to-Mac offsets saved by your last
  iPhone calibration, and never touches levels or EQ.
- **Dropouts.** If a Bluetooth speaker disconnects, the others keep playing and it rejoins when it's back.
- **Watchdog.** If CoreAudio stops calling the engine (a speaker reconnecting, macOS holding up the
  system-audio tap), it restarts within ~2 s. If the tap is what blocks it, the speakers run without
  it, so calibration and test sounds still work, and the app tells you which permission to fix.
  The last Mac-mic calibration recording is saved to `~/Library/Caches/SpeakerSync/last-calibration.wav`.
  Logs: `/usr/bin/log show --last 5m --predicate 'subsystem == "com.speakersync.mac"'`.
- **Stop or Quit** first pauses whatever is playing (like the pause button in Control Center), then
  hands the Mac's output back, so audio doesn't suddenly burst out of the MacBook speakers.

## The SpeakerSync driver (optional)

`Driver/SpeakerSyncDriver.c` is a small CoreAudio virtual device called **SpeakerSync**: 16 channels,
switchable between 2.0, 5.1, 7.1 and 7.1.4 layouts. Apps play into it, SpeakerSync records from it.
It does three things in one place: real surround input, lip-sync latency, and a volume control so the
Mac's keyboard volume keys and the normal volume display work.

```bash
./Scripts/install-driver.sh --build-only   # just build and sign into build/SpeakerSync.driver
./Scripts/install-driver.sh                # build, install to /Library/Audio/Plug-Ins/HAL, restart CoreAudio
```

The install step uses `sudo`, so run it yourself in Terminal (it asks for your password). It restarts
`coreaudiod`, which briefly interrupts all audio. Without the driver everything still works, using
BlackHole for surround and an aggregate device for lip-sync.

## Video lip-sync

A single Bluetooth speaker stays in sync with video because it reports its latency to macOS, and
players (Safari, Chrome, TV, QuickTime, IINA…) hold the picture back by that much. Behind
SpeakerSync, players only see the MacBook speakers' ~25 ms, so the picture would run ahead.

With **Video lip-sync** on, the Mac's output while playing becomes a device that reports the real
delay (speaker delay + pipeline, updated live as you calibrate or nudge), so players compensate:

- **With the driver:** the SpeakerSync driver itself reports the delay, in stereo and in 5.1/7.1/7.1.4.
  The keyboard volume keys control SpeakerSync's volume directly.
- **Without it:** SpeakerSync creates an aggregate device called **SpeakerSync** that wraps the built-in
  speakers (or BlackHole, for surround input) with `kAudioSubDeviceExtraOutputLatencyKey`. macOS
  can't change an aggregate's volume, so SpeakerSync can catch the F10/F11/F12 keys itself (needs
  Accessibility permission) and shows its own volume display.

The tap mutes what's sent to it and the engine replays it in sync. **Adjust** fine-tunes by ear
(−200…+300 ms). Stop or quit switches the output back.

## 3D surround (upmixing)

Place each speaker around you (drag it on the circle, or let the iPhone find it). In **3D Surround**
mode the engine works sample by sample in the time domain, so it adds no extra latency:

1. **Front speakers** play the stereo untouched and never get turned down. With more than one front
   pair, sounds are steered across them by where they sit in the stereo image (**Stage width**; past
   90° it wraps around you like "Panorama").
2. **Side and rear speakers** (65° or more from the front) get a surround feed: each side's signal with
   the centre partly removed, so voices stay in front, high-passed at 90 Hz. Very wide or out-of-phase
   content also goes behind you.
3. **Voicing** picks how much centre is removed: **Music** keeps a fuller wrap, **Balanced** (the
   default) sits in between, **Cinema** removes almost all dialogue from the rears and softens their treble.
4. **Rear surround** sets how loud the rears play (up to 200%), and **Rear delay** holds speakers
   behind you back a little so voices stay anchored in front (precedence effect). A closer and a
   farther rear speaker are evened out in level and timing.

**Stereo (clean)** simply plays L and R on the left and right speakers. **Compare** switches instantly
between 3D, Stereo and **Original** (plain stereo on the built-in speakers only). **Circling test
sound** sends noise once around you every 5 s, so you can check by ear that the placement matches reality.

Defaults: built-in speakers → Center (used as an L/R pair), anything named JBL/Go 4 → 45° left,
Spark → 45° right.

## Bass speaker (bass management)

Like a receiver with a subwoofer: a crossover (default **85 Hz**, Linkwitz-Riley 48 dB/octave, or
24 dB/octave if you turn off *LR8 steep crossover*) takes the deep bass out of every channel and
sends it, summed to mono, to the one speaker that can play it. Below ~80–100 Hz your ears can't tell
where bass comes from, so nothing is lost.

- **Plays the bass:** Automatic picks a Spark, then the built-in speakers, then anything that isn't a
  tiny "Go"/"Clip"/"Mini" speaker. Or choose one.
- **Sub power** is the bass lane's own level, separate from that speaker's level matching, so the bass
  speaker can be turned down overall and still play full bass.
- **Keep front bass (Sub assist)**, on by default, leaves the front speakers' bass in place and adds the
  deep bass on the bass speaker. **Subwoofer only** makes the bass speaker play nothing but bass.
- **Protection:** a 42 Hz subsonic filter and a bass compressor keep small drivers from bottoming out.
- **Virtual bass** adds harmonics of the deepest notes to the front speakers, so you still hear them there.
- **Dynamic loudness** (off by default) adds bass and treble at low volume, like ISO 226 equal-loudness.
- The bass lane is aligned with the **front** speakers, even when the bass speaker sits behind you.
- Per-speaker **Bass** is a low shelf at 250 Hz, for the boxiness of small speakers.

## Room EQ and one-tap setup

One calibration run sets everything: after the timing chirps, each speaker plays a 1.5 s log sweep
(40 Hz–16 kHz). SpeakerSync turns it into an impulse response and a frequency response (windowed, so
reverb doesn't count), and measures bass distortion. Then:

- **Room EQ:** up to 9 parametric filters per speaker pull it toward the target curve (Harman, Match
  front or Flat). Below 300 Hz (room modes) it mostly cuts, and never boosts deep nulls or distorting
  bands; above that, gentle broad filters. Boosts are capped at about +4 dB.
- **Bass speaker:** the crossover goes just above where the smallest other speaker runs out of bass,
  kept within 60–100 Hz. The bass level is set so the bass speaker's low end sits 4 dB above the
  system's midrange level.
- **Bass headroom:** a Bluetooth speaker can only play as loud as its own volume, so before a full
  calibration SpeakerSync turns the bass speaker's own volume all the way up. Level matching then
  brings its full range down. If calibration fails, its volume is put back.
- **Loudness** (iPhone only): K-weighted levels (500 Hz–2 kHz), matched to the quietest speaker after EQ.
- **Timing**, as above.

Each part has its own checkbox under *Advanced*. The Room EQ curves show per speaker, with a Reset
button. This works best from your seat with the iPhone. With the Mac's mic it still matches what that mic hears.

Some Bluetooth speakers run their own clock slightly off and let their buffer slide, then jump back.
The timing fit handles a straight-line drift with one such jump, sets that speaker to its average
delay and shows a warning instead of failing.

Chirps and sweeps play at 40% of SpeakerSync's volume (−34 to −6 dBFS), so they stay reasonable for
neighbours and don't overload a nearby mic.

## Speaker positions

A receiver knows which speaker is where from the jack it's plugged into. SpeakerSync doesn't, so the
iPhone finds out right after a full calibration:

1. Hold the phone in front of your chest, screen facing you, facing the front.
2. Slowly turn once all the way around in your seat (about 22 s) while the speakers take turns chirping.
   The screen shows how far you've turned and whether to slow down.

When you face a speaker, the phone is a little closer to it (its chirp arrives up to ~1 ms earlier)
and your body doesn't block it (it's louder, especially 2–8 kHz). Matching each speaker's arrival time
and level against the phone's compass heading (CoreMotion) gives its direction. Bluetooth clock drift
is fitted out along the way. If you turned less than about 270°, the speaker is left unplaced rather than guessed.

So far this is verified in synthetic tests (simulated rooms and turns, within 20°).

**Place by pointing instead** is the silent manual fallback: point the top of the iPhone at the
front, then at each speaker. The Mac's map is updated either way and the upmixer follows.

## Surround check

Like a receiver's test tones: noise plays on each speaker in turn, every 2 seconds, through that
speaker's level, bass and EQ, at your volume. Every speaker should sound equally loud and come from
where the map shows. Use − / + to trim, *Stay on this speaker* to hold one, or tap a speaker to jump to
it. It's on the Mac and in the iPhone app. **Channel walk** does the same through the real 5.1/7.1/7.1.4
channels.

## Equalizer, levels and limiter

- **10-band EQ** (the Music app's bands: 32 Hz – 16 kHz) on everything SpeakerSync plays. Calibration
  chirps and test sounds bypass it. Presets: **Warm & open** (the default), Bass boost, Vocal
  clarity, Late night, Flat. Each preset's preamp keeps the curve at or below 0 dB. Double-click a
  band to reset it.
- **Auto-level songs** (on by default) evens out loudness from song to song, like Apple Music's Sound
  Check, with a target of −18, −16 or −14 LUFS. It measures each song's overall loudness in its first
  20–45 s, then holds that one gain for the rest of the song, so choruses, breakdowns and quiet passages
  keep their dynamics. A track gap, or a clearly louder or quieter song, starts a new measurement. This
  matters even with Sound Check on, since Atmos versions are mixed much quieter than stereo masters.
- **Limiter:** a 5 ms lookahead limiter linked across all speakers catches peaks (−0.5 dBFS on wired
  speakers, −1 dBFS on Bluetooth). An orange badge shows when it's working hard.

## Real surround input (5.1 / 7.1 / Dolby Atmos)

Apps never get the raw Dolby stream on a Mac. macOS decodes it and renders it for whatever speaker
layout the output device reports. SpeakerSync uses this:

1. Install the SpeakerSync driver (above) or the free BlackHole 16ch: `brew install --cask blackhole-16ch`.
2. In SpeakerSync pick it under **Source › Surround input** and a format (5.1, 7.1, 7.1.4).
   SpeakerSync sets the speaker layout for you (what Audio MIDI Setup › Configure Speakers
   does) and switches the Mac's output to it while playing. It switches back when you stop or quit.
   If a BlackHole or other surround device is present, SpeakerSync picks it as the source by default
   and remembers what you choose.
3. Each discrete channel is placed at its standard angle (C 0°, L/R ±30°, side ±90°, rear ±145°)
   across your real speakers. LFE joins the bass management (or plays on every speaker if that's off).
   With 7.1.4, the height channels fold onto the matching ear-level direction.
4. Per-channel meters show what's really arriving. If only L/R carry sound, it automatically falls
   back to the 3D upmixer.

Netflix in a browser often sends only stereo on macOS. The Apple TV and Music apps are the reliable
sources for Atmos.

## Build & run

Requirements: Xcode 16+, macOS 14.4+, iOS 17+.

**Mac app** (builds, signs with your Apple Development certificate, installs to `~/Applications`
and launches):

```bash
./Scripts/run-mac.sh
```

Or open `SpeakerSync.xcodeproj` and run the `SpeakerSync` scheme. The first time you press
**Start**, macOS asks to allow *System Audio Recording*: allow it under System Settings ›
Privacy & Security › Screen & System Audio Recording.

Signing with a real certificate matters: macOS ties Microphone and System Audio Recording permission
to the app's signature. Ad-hoc builds get a new signature every rebuild, and the app then silently
receives no audio. The script installs outside `~/Documents` because iCloud Drive adds Finder
metadata that `codesign` rejects.

**Driver** (optional): see [The SpeakerSync driver](#the-speakersync-driver-optional).

**iPhone remote:** create `Config/Local.xcconfig` (git-ignored) with your signing team and a bundle
ID of your own, then run the `SpeakerSyncRemote` scheme on your iPhone. A free Apple ID works
(the app then expires after 7 days; just run it again).

```
DEVELOPMENT_TEAM = ABCDE12345
REMOTE_BUNDLE_ID = com.speakersync.remote.yourname
```

Allow Local Network and Microphone when it asks.

## Using it

1. Pair the Bluetooth speakers with the Mac (System Settings › Bluetooth). Optionally install the driver.
2. Turn them on in SpeakerSync and press **Start** (also in the menu bar).
3. Sit in your listening spot with the iPhone app open → **Full Calibrate** (about 23 s with three
   speakers, keep quiet). It sets timing, loudness, Room EQ and the bass speaker, then goes straight on
   to **Find speaker positions**: turn around once in your seat. No iPhone? Use **Calibrate** on the
   Mac and drag the speakers on the map.
4. Run **Surround check** and even out any speaker that sounds louder or quieter.
5. Fine-tune timing by ear with **Nudge** (ms), or run **Verify sync**. After a speaker reconnects,
   **Quick Sync** re-aligns it. The ((·)) button plays noise on one speaker so you can tell them apart.
6. Save the setup as a **room profile**; it can switch on automatically when those speakers connect.

## Tests

```bash
./Tests/run-analyzer-test.sh   # calibration: offsets within 1 ms, drift + sawtooth fits, quick sync, tone response, level matching, turn-around directions
./Tests/run-render-test.sh     # renderer: delays, 3D steering and voicings, 7.1/7.1.4 routing, EQ, bass management, limiter, auto-level, test sounds
```

Both run offline and play no sound.

## Layout

```
Shared/   protocol, settings, chirps + calibration analyzer, Room EQ / level matching, charts, mic recorder
Mac/      CoreAudio engine (aggregate + tap + IOProc), real-time renderer, lip-sync, SwiftUI UI + menu bar,
          media pause, volume keys + HUD, room profiles, Bonjour server
iOS/      Remote: Bonjour discovery, calibration recording, turn-around / pointing positions, surround check
Driver/   SpeakerSync virtual audio driver (CoreAudio HAL plug-in, C)
Scripts/  run-mac.sh (build, sign, launch), install-driver.sh
Config/   Info.plists, signing (Signing.xcconfig + your git-ignored Local.xcconfig)
Tests/    offline analyzer and renderer tests (no sound)
```

## Contributing

Bug reports with your speaker models and macOS version are very welcome. See
[CONTRIBUTING.md](CONTRIBUTING.md).

## License

[MIT](LICENSE)
