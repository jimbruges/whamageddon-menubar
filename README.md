# Whamageddon Detector (menu bar)

A tiny macOS menu bar app that listens for Wham!'s *Last Christmas*. When it hears the song, ASCII snow
falls across every screen with a "WHAMAGEDDON DETECTED!" banner, and a siren plays.

- One Swift file ([Whamageddon.swift](Whamageddon.swift), about 390 lines). No dependencies, no Xcode project.
- Detection runs on this Mac with `model.eim`, a TinyML audio classifier trained in
  [Edge Impulse](https://edgeimpulse.com) and built for macOS (Apple Silicon). Audio is never stored
  or sent anywhere.
- **Permissions:** microphone only. The overlay is an ordinary window, so no Accessibility or Screen
  Recording access is needed. Pausing detection stops the microphone completely.

## Build and run

```bash
./build.sh            # or: ./build.sh path/to/other-model.eim
open build/Whamageddon.app
```

The first launch asks for microphone access. To check the overlay and siren without playing the song:

```bash
build/Whamageddon.app/Contents/MacOS/Whamageddon --test
```

Click the overlay to dismiss it early. Otherwise it goes away after 15 s.

## Menu

- **Live confidence** (top line). For example, `Wham! [###-------] 32%   votes 1/8 (4 = alert)`
  shows the latest 1 s window's score and how many of the last 8 windows reached 0.6. It updates
  every 0.5 s while the menu is open.
- **Pause detections:** stops listening and releases the microphone. The snowflake icon greys out.
- **Mute siren:** shows the snow without the sound.
- **Quit**

Both settings are remembered between launches.

## How it decides

The model classifies 1 s of 16 kHz audio every 0.5 s. A detection is confirmed when **at least 4 of the
last 8 windows** score `wham` ≥ 0.6. That is roughly 2 s of the song, which keeps one-off windows on
covers from triggering it. An alert fires whenever a detection is confirmed and no alert is showing.
After an alert ends, the next one waits 30 s, so a song that keeps playing re-alerts about every 45 s.

The app is ad-hoc signed, so macOS asks for microphone access again after each rebuild.

## Limitations

The model was trained on 30 s store previews, with simulated rooms and speakers. It catches 17 of 20
held-out test clips with no false alarms, but in a real room through a laptop microphone it misses the
song much more often. Covers that closely copy the original can occasionally score high.
