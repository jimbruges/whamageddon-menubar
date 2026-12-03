# Whamageddon Detector (menu bar)

A tiny macOS menu bar app that listens for Wham!'s *Last Christmas*. When it hears the song, ASCII snow
falls across every screen with a "WHAMAGEDDON DETECTED!" banner, and a siren plays.

![The alert: ASCII snow over the whole screen, a "WHAMAGEDDON DETECTED!" banner, and a "False positive! (I promise)" button](docs/alert.png)

- One Swift file ([Whamageddon.swift](Whamageddon.swift), about 460 lines). No dependencies, no Xcode project.
- Detection runs on this Mac with `model.eim`, a TinyML audio classifier trained in
  [Edge Impulse](https://edgeimpulse.com) and built for macOS (Apple Silicon). Audio is never sent
  anywhere. It is only saved to disk when you press **False positive!**, and then only locally (see below).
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

## False positives

If it goes off and it isn't Wham!, press **False positive! (I promise)** on the alert, or in the menu
up to the next alert. That:

1. dismisses the alert (the next one can come 30 s later, as after any alert);
2. lowers the sensitivity one step (see below);
3. saves the 30 s of audio before the alert to
   `~/Library/Application Support/Whamageddon Detector/false-positives/`.
   Nothing else is ever recorded. Delete the folder any time.

The saved clips are real examples of what fools the model, which makes them the most useful data for
retraining it. In the training project, `scripts/add_false_positives.py --upload` turns them into
`not_wham` training data.

| sensitivity | an alert needs |
|---|---|
| normal | 5 of the last 8 windows ≥ 60 % |
| lower | 6 of 8 ≥ 70 % |
| low | 6 of 8 ≥ 80 % |
| lowest | 7 of 8 ≥ 90 % |

**Reset sensitivity** in the menu goes back to normal. Lower settings react later and miss more real
plays in noisy rooms. On a clean recording, *lowest* still alerts, about 3 s into the song.

## Menu

- **Live confidence** (top line). For example, `Wham! [###-------] 32%   votes 1/8 (4 = alert)`
  shows the latest 1 s window's score and how many of the last 8 windows reached the threshold.
  It updates every 0.5 s while the menu is open. During the 30 s after an alert it also shows
  `quiet 12s`, the time until the next alert is allowed.
- **Sensitivity:** the current level.
- **False positive! (I promise)** (enabled after an alert).
- **Pause detections:** stops listening and releases the microphone. The snowflake icon greys out.
- **Mute siren:** shows the snow without the sound.
- **Reset sensitivity**
- **Quit**

Settings are remembered between launches.

## How it decides

The model classifies 1 s of 16 kHz audio every 0.5 s. A detection is confirmed when enough of the last
8 windows score above the threshold for the current sensitivity: at *normal*, 5 windows ≥ 0.6, which is
roughly 2.5 s of the song. An alert fires whenever a detection is confirmed and no alert is showing.
After an alert ends, the next one waits 30 s.

The app is ad-hoc signed, so macOS asks for microphone access again after each rebuild.

## Limitations

The model was trained on 30 s store previews with simulated rooms and speakers, plus augmented
recordings of the song playing in a room, captured on a laptop microphone. Its `not_wham` examples
include 143 covers of the song, Christmas songs, speech, noise, about 1,250 other tracks across genres
and decades, 170 other Wham! and George Michael songs (so the singer alone isn't enough), and
false-positive clips saved with this app. Some of those tracks were EQ'd to sound like a laptop mic
recording.

On held-out test clips, at the app's *normal* setting, it catches 17 of 20 Wham! clips. It raises no
false alarms on 49 covers, Christmas songs and noise clips, on 237 music clips from tracks it never
trained on, or on 35 other Wham! and George Michael songs. In real-room tests it catches a held-out
laptop-mic recording of the song 3 s in. Of the seven false-positive clips saved with this
app so far, four are in its training data and three were held out. It alerts on none of them, at any
sensitivity.

All the real recordings so far come from one room and one laptop, so other rooms and microphones may
still be harder. Covers that closely copy the original can occasionally score high. Saved false-positive
clips are the best way to fix the false alarms that remain.
