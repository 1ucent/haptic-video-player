# Haptic Video Player (iOS)

An iOS app that plays a video's **audio through the iPhone's Taptic Engine**
(haptics) instead of the speaker. Pick a video from your photo library, press
play, and feel the sound as vibration synced to the video.

## How it works

1. **Video** is shown with `AVPlayer`, muted.
2. The video's **audio track** is opened with `AVAudioFile` and played silently
   through `AVAudioEngine` (the mixer's output volume is set to 0, so nothing is
   audible).
3. A tap on the audio node computes a real-time **amplitude envelope**
   (RMS + a high-frequency estimate).
4. `CHHapticEngine` + `CHHapticAdvancedPatternPlayer` stream dynamic
   **intensity** and **sharpness** parameters to a continuous haptic event at
   ~60 Hz, so the Taptic Engine vibrates in time with the audio.

- **Intensity** follows loudness (bass/drum hits give strong vibrations).
- **Sharpness** follows high-frequency content (a crude spectral estimate).

## Requirements

- macOS with **Xcode 16+** (any recent Xcode works).
- A **physical iPhone** (iPhone 7 or later has a Taptic Engine; iPhone 8 and
  later recommended). **Haptics do not work in the Simulator** — the simulator
  cannot vibrate.
- iOS 17.0+.

## Run it

1. Open `HapticVideoPlayer.xcodeproj` in Xcode.
2. In the target's **Signing & Capabilities**, choose your team (automatic
   signing).
3. Select your iPhone as the run destination.
4. Build & Run, pick a video from your library, and press play.

> If the bundled `.xcodeproj` does not open (e.g. a very old Xcode), regenerate
> it with [XcodeGen](https://github.com/yonaskolb/XcodeGen) using the included
> `project.yml`:
>
> ```bash
> brew install xcodegen
> xcodegen generate
> ```

## Project structure

- `HapticVideoPlayerApp.swift` — app entry point.
- `ContentView.swift` — SwiftUI UI (picker, preview, controls).
- `HapticVideoController.swift` — video/audio playback, amplitude analysis, and
  the haptic update loop.
- `HapticEngine.swift` — Core Haptics wrapper (continuous haptic + real-time
  parameter updates).
- `Movie.swift` — `Transferable` wrapper to load picked videos.

## Limitations / notes

- **A/V sync:** the video (`AVPlayer`) and the silent audio (`AVAudioEngine`)
  are started together but use independent clocks, so over very long videos a
  small drift (~tens of ms) is possible. Haptics are amplitude-based, so this is
  not noticeable for music/rhythm. For frame-perfect sync, the production-grade
  approach is an `AVAudioMix` + `MTAudioProcessingTap` on the `AVPlayer` item.
- **Long videos:** a single continuous haptic event is limited by Core Haptics,
  so the app restarts the event every 28 s. The hand-off is imperceptible.
- **Audio level:** use the Sensitivity slider to tune how hard the phone
  vibrates for a given volume.
