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

- **Automatic delay calibration** with your iPhone's (or the Mac's) microphone: chirps on each
  speaker, matched-filter timing, accurate to well under a millisecond in tests.
- **Any audio, system-wide** via a CoreAudio process tap: Music, Spotify, browsers, games, video.
- **3D surround upmixing** of stereo, receiver-style (direct/ambience split per frequency band),
  for any number of speakers at any angle.
- **Real 5.1 / 7.1 / 7.1.4 (Atmos) input** through the BlackHole virtual driver.
- **Tone matching:** a sweep per speaker measures how each one sounds, and a per-speaker EQ makes
  mismatched speakers sound alike (like Audyssey or Dirac on a receiver).
- **Bass management:** a Linkwitz-Riley crossover sends deep bass to the one speaker that can play it,
  with the crossover and level set from the measurement.
- **Surround check:** receiver-style test noise around you, with per-speaker level trims.
- **Video lip-sync:** players see the true total delay, so the picture waits for the sound.
- **10-band equalizer**, per-speaker level, bass and nudge, level matching.
- **Automatic speaker positions:** the iPhone's stereo microphones hear which way each speaker is, from
  two short recordings at your seat (like Sony's D.C.A.C. calibration mic). No pointing, no tape measure.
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
- Calibration plays chirps and sweeps for about 20–25 seconds, at 40% of SpeakerSync's volume. Test sounds only play when you press them.

### Privacy

Everything stays on your devices. The microphone is used only during calibration, and the Mac and
iPhone talk directly over your local network (Bonjour). No accounts, analytics or internet access.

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

Expect roughly **150–300 ms of total latency** (that's Bluetooth). Fine for music and video
(see lip-sync below). Not for gaming.

- **Nudge** goes ±400 ms per speaker. A negative nudge on the slowest speaker delays all the
  others instead, so "earlier" always works.
- **Watchdog.** If CoreAudio stops calling the engine (a speaker reconnecting, macOS holding up the
  system-audio tap), it restarts within ~2 s. If the tap is what blocks it, the speakers run without
  it, so calibration and test sounds still work, and the app tells you which permission to fix.
  The last Mac-mic calibration recording is saved to `~/Library/Caches/SpeakerSync/last-calibration.wav`.
  Logs: `/usr/bin/log show --last 5m --predicate 'subsystem == "com.speakersync.mac"'`.

## Video lip-sync

A single Bluetooth speaker stays in sync with video because it reports its latency to macOS, and
players (Safari, Chrome, TV, QuickTime, IINA…) hold the picture back by that much. Behind
SpeakerSync, players only see the MacBook speakers' ~25 ms, so the picture would run ahead.

With **Video lip-sync** on, SpeakerSync creates an output device called **SpeakerSync**. It wraps the
built-in speakers, with `kAudioSubDeviceExtraOutputLatencyKey` set to the real delay (built-in delay +
pipeline, updated live as you calibrate or nudge). It becomes the Mac's output while playing, so
players compensate. The tap mutes what's sent to it and the engine replays it in sync. **Adjust**
fine-tunes by ear (−200…+300 ms). Stop or quit switches the output back. While it's active, use
SpeakerSync's volume slider: the keyboard volume keys don't control an aggregate device.

## 3D surround (receiver-style upmixing)

Place each speaker around you (drag it on the circle, or pick a preset like *Front Left* or *Behind*).
In **3D Surround** mode the engine works like a modern AV receiver's upmixer:

1. **Short-time FFT** (1024-point, 75% overlap, ~21 ms) of the stereo input.
2. **Per frequency band**, a principal-component split of the L/R covariance separates the
   **direct** sound (something panned to one spot) from **ambience** (uncorrelated reverb / room).
3. The direct part goes to its direction: the stereo position maps onto the front arc (**Stage width**,
   past 90° it wraps around you like "Panorama"), and **out-of-phase** content (surround-encoded
   movies, very wide effects) swings **behind you** (**Rear steering**).
4. It's rendered with constant-power pairwise panning between whichever real speakers bracket that
   direction, so any layout works: 2 speakers, 5, or one stuck behind the couch.
5. **Ambience** goes to the sides/rear (**Surround level**), with a little extra **Rear delay** so
   voices stay anchored in front (precedence effect).
6. **Bass to all speakers** (below ~100–180 Hz) works like bass management: small speakers sum their bass.

Offline tests confirm the steering. With JBL −45°, MacBook L/R pair, Spark +45° and one speaker behind:
mono → MacBook 100%, hard-left → JBL 98%, hard-right → Spark 98%, out-of-phase → rear 100%,
uncorrelated ambience → ~20% to each speaker. Cost: ~1% of one CPU core.

**Stereo** mode simply spreads L and R across the speakers. **Circling test sound** sends noise once
around you every 5 s, so you can check by ear that the placement matches reality.

It's simulated 3D: your audio arrives as stereo, so there's no height or object data. The upmixer
infers direction from the stereo image, the way receivers do with "Dolby Surround" / "Neural:X" upmixing.

Defaults: built-in speakers → Center (used as an L/R pair), anything named JBL/Go 4 → Front Left,
Spark → Front Right.

## Bass speaker (bass management)

Like a receiver with a subwoofer: a Linkwitz-Riley 4th-order crossover (default **120 Hz**) takes the
deep bass out of every channel and sends it, summed to mono, to the one speaker that can play it.
Below ~100 Hz your ears can't tell where bass comes from, so nothing is lost. The small speakers stop
straining, so they sound cleaner and less boomy.

- **Plays the bass:** Automatic picks a Spark, then the built-in speakers, then anything that isn't a
  tiny "Go"/"Clip"/"Mini" speaker. Or choose one. Example: Spark Mini (down to ~45 Hz) plays the bass,
  JBL Go 4 (~100 Hz and up) doesn't.
- **Crossover:** set it above the smallest speaker's bass limit (LR4 is −6 dB at the crossover).
- The bass lane is aligned with the **front** speakers, like a subwoofer aligned to the mains, even when
  the bass speaker sits behind you.
- Per-speaker **Bass** is a low shelf at 250 Hz, which reaches the 150–350 Hz boxiness of small speakers.

Tests: 40 Hz drops ~38 dB in the other speakers, 2 kHz is unchanged, and the bass arrives within the
crossover's ~3 ms group delay of the front speakers in both clean-stereo and 3D modes.

## Tone matching and one-tap setup

One calibration run sets everything: after the timing chirps, each speaker plays a 1.5 s log sweep
(40 Hz–16 kHz). The response is measured in 1/3-octave bands (bands that don't clear the room noise
by 10 dB are ignored). Then:

- **Tone:** each speaker's response, normalised to its own midrange, is pulled towards the average of
  all the speakers with 9 octave peaking filters (fitted so their overlap doesn't overshoot). Cuts go
  to −9 dB and boosts to +4 dB. A speaker is never boosted near its limits (a small speaker's 80 Hz),
  and below the bass crossover only the bass speaker is touched, with cuts only (room boom).
- **Bass speaker:** the crossover goes just above where the smallest other speaker runs out of bass
  (its −6 dB point × 1.15, 60–200 Hz). The bass level makes the bass speaker's low end as loud as its
  midrange.
- **Loudness** (iPhone only) and **timing**, as before.

Each part has its own checkbox under *Calibrating also sets*. The tone curves show per speaker, with
a Reset button. This works best from your seat with the iPhone. With the Mac's mic it still matches
what that mic hears.

Some Bluetooth speakers run their own clock slightly off and let their buffer slide (a Spark Mini
here slid 2.2 ms per second, then jumped back). Calibration spots the straight-line drift, sets
that speaker to its average delay and shows a yellow warning instead of failing.

Chirps and sweeps play at 40% of SpeakerSync's volume (−34 to −6 dBFS), so they stay reasonable for
neighbours and don't overload a nearby mic.

## Automatic speaker positions

A receiver knows which speaker is where from the jack it's plugged into. SpeakerSync doesn't, so it
finds out the way Sony's two-capsule calibration mic does: by listening with two microphones.

1. Right after calibrating, the phone asks you to hold it sideways, screen facing you, like filming the
   front of the room. When it's held still it records the chirps in **stereo** by itself.
2. It asks you to turn about a quarter to your right (it shows the angle) and records again.

For each speaker the analyzer measures the **interaural time difference** (ITD): how much earlier the
chirp reaches one microphone than the other, from the matched-filter envelope peaks (I/Q chirps,
sub-sample), median over the repetitions. One recording gives `K·sin θ`, which can't tell front from
back; the turned one gives `K·sin(θ − α)` with α from the phone's motion sensors. Together:

```
θ = atan2(ITD₁, (ITD₁·cos α − ITD₂) / sin α)
```

The mic spacing K cancels out, so it works on any iPhone with stereo recording. The Mac's map is set
to the result (rounded to 5°) and the upmixer follows.

## Surround check

Like a receiver's test tones: noise plays on each speaker in turn, every 2 seconds, through that
speaker's level, bass and tone EQ, at your volume. Every speaker should sound equally loud and come from
where the map shows. Use − / + to trim, *Stay on this speaker* to hold one, or tap a speaker to jump to
it. It's on the Mac and in the iPhone app (step 3, from your seat).

## Equalizer

A 10-band graphic EQ (the Music app's bands: 32 Hz – 16 kHz) applied to everything SpeakerSync
plays, from any app. Calibration chirps and test sounds bypass it. Presets: **Warm & open**
(hi-fi style, the default), Bass boost, Vocal clarity, Late night, Flat. Each preset's preamp keeps
the combined curve at or below 0 dB, so boosts don't clip. Small speakers can't play 32 Hz, so the
presets put bass at 64–125 Hz instead. Double-click a band's number to reset it.

## Real surround input (5.1 / 7.1 / Dolby Atmos)

Apps never get the raw Dolby stream on a Mac. macOS decodes it and renders it for whatever speaker
layout the output device reports. SpeakerSync uses this:

1. Install the free virtual driver BlackHole 16ch: `brew install --cask blackhole-16ch`.
2. In SpeakerSync pick **Source › Surround input › BlackHole 16ch** and a format (5.1, 7.1, 7.1.4).
   SpeakerSync sets BlackHole's speaker layout for you (what Audio MIDI Setup › Configure Speakers
   does) and switches the Mac's output to it while playing. It switches back when you stop or quit.
3. Each discrete channel is placed at its standard angle (C 0°, L/R ±30°, side ±90°, rear ±145°)
   across your real speakers. LFE goes to every speaker. With 7.1.4, the height channels fold onto
   the matching ear-level direction.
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

**iPhone remote:** create `Config/Local.xcconfig` (git-ignored) with your signing team and a bundle
ID of your own, then run the `SpeakerSyncRemote` scheme on your iPhone. A free Apple ID works
(the app then expires after 7 days; just run it again).

```
DEVELOPMENT_TEAM = ABCDE12345
REMOTE_BUNDLE_ID = com.speakersync.remote.yourname
```

Allow Local Network and Microphone when it asks.

## Using it

1. Pair the JBL Go 4 and Spark Mini with the Mac (System Settings › Bluetooth).
2. Turn them on in SpeakerSync and press **Start**.
3. Sit in your listening spot with the iPhone app open → **Calibrate** (about 23 s with three speakers,
   keep quiet). It sets timing, loudness, tone and the bass speaker, then goes straight on to
   **Find speaker positions**: hold the phone sideways, then turn a quarter right; it records by itself.
   No iPhone? Use **Calibrate** under "Or use this Mac's microphone" and drag the speakers on the map.
4. Run **Surround check** and even out any speaker that sounds louder or quieter.
5. Fine-tune timing by ear with **Nudge** (ms), or run **Verify & fine-tune**.
   The ((·)) button plays noise on one speaker so you can tell them apart.

## Tests

```bash
./Tests/run-analyzer-test.sh   # calibration: offsets within 0.1 ms, drifting speakers, tone response within 0.3 dB, speaker directions
./Tests/run-render-test.sh     # renderer: delays, 3D steering, 7.1 routing, EQ, bass, tone EQ, test noise, sweeps
```

## Layout

```
Shared/   protocol, chirp + matched-filter analyzer, mic recorder (both apps)
Mac/      CoreAudio engine (aggregate + tap + IOProc), real-time mixer, SwiftUI UI, Bonjour server
iOS/      Remote: Bonjour discovery, calibration recording, automatic positions, surround check
Config/   Info.plists, signing (Signing.xcconfig + your git-ignored Local.xcconfig)
Tests/    offline analyzer and renderer tests (no sound)
```

## Contributing

Bug reports with your speaker models and macOS version are very welcome. See
[CONTRIBUTING.md](CONTRIBUTING.md).

## License

[MIT](LICENSE)
