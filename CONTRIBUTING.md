# Contributing

Thanks for helping. SpeakerSync is a small project, so the process is light.

## Setup

1. Xcode 16 or newer, macOS 14.4+.
2. Mac app: `./Scripts/run-mac.sh` builds, signs with your Apple Development certificate and launches it.
   Signing with a real certificate keeps macOS's microphone and system-audio permissions across rebuilds.
3. iPhone remote: create `Config/Local.xcconfig` (git-ignored) with your team, then run the
   `SpeakerSyncRemote` scheme in Xcode:

   ```
   DEVELOPMENT_TEAM = ABCDE12345
   REMOTE_BUNDLE_ID = com.speakersync.remote.yourname
   ```

## Tests

Both test suites run offline and make no sound:

```bash
./Tests/run-analyzer-test.sh   # calibration: chirp detection, offsets, levels
./Tests/run-render-test.sh     # real-time mixer: delays, 3D steering, surround, EQ, bass management
```

CI runs them plus both app builds on every pull request.

When you change the audio path, add a render test that measures it (levels in dB per speaker,
arrival times in samples) rather than checking by ear. Please don't commit tests that play audio.

## Code notes

- `Mac/RenderState.swift` runs on the real-time audio thread: no allocation, locks, logging or
  Swift collections in `render()`. Hand settings over through the existing pending/dirty pattern.
- `Mac/SyncEngine.swift` owns CoreAudio objects (aggregate device, process tap, IOProc).
- `Shared/` is compiled into both apps; `Shared/Protocol.swift` is the Mac ↔ iPhone wire format.
  Add new messages rather than changing existing ones, so an older iPhone app still works.

## Pull requests

- One topic per PR, with a short description of what you heard or measured before and after.
- Mention your speakers and macOS version for anything hardware-specific.
- Keep the build free of warnings.
