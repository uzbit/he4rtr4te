# he4rtr4te

A Flutter app that measures your heart rate using the phone's **camera and
flash** — no extra hardware. Rest a fingertip over the rear camera + torch and
it reads your pulse in a few seconds.

> ⚠️ **Not a medical device.** This is a hobby/curiosity app. Don't use it for
> any clinical or diagnostic purpose.

## How it works

It uses **photoplethysmography (PPG)**, the same principle as the sensor on a
fitness watch:

1. The torch shines through your fingertip.
2. Each heartbeat pushes a pulse of blood through the capillaries, which changes
   how much light gets back to the camera.
3. The app averages the **red channel** of every camera frame, producing a
   waveform that rises and falls with your pulse.
4. Peaks in that waveform are beats; the spacing between them gives BPM.

### Signal pipeline (`HeartRateProcessor` in `lib/main.dart`)

- **DC removal** — a slow EMA tracks the ambient light level and is subtracted,
  leaving just the AC pulse component (a high-pass).
- **Smoothing** — a mild low-pass EMA cleans high-frequency noise.
- **Adaptive peak detection** — local maxima that clear a threshold derived from
  a decaying amplitude envelope, gated by a refractory window (≈280 ms, so up to
  ~214 BPM).
- **Robust BPM** — the median of recent inter-beat intervals, with **outlier
  rejection**: any interval more than ±22% off the median (a missed beat ≈2×, a
  doubled one ≈0.5×) is excluded so it can't drag the estimate or the lock.
- **Confidence / lock** — `agreement × coverage`; locks on after ~4 consistent
  beats and shows "signal unsteady — hold still" when beats disagree.

The UI states map to colors: off-white = no finger, blue = acquiring, green =
**pulse locked**.

## Running it

Requires a **physical device** — the camera and torch do not work on
simulators/emulators.

```sh
flutter pub get
flutter run        # with an Android/iOS device connected
```

Camera permission is requested on first launch. On Android the screen is kept
awake while measuring.

## Tuning

A few constants in `HeartRateProcessor` control the feel:

| Constant         | Effect                                                     |
| ---------------- | ---------------------------------------------------------- |
| `_lockBeats`     | Consistent beats needed to lock (raise for steadier lock) |
| `_inlierBand`    | How far an interval can stray from the median (±fraction)  |
| `_minBeatGapMs`  | Refractory gap → maximum detectable BPM                    |
| `_smoothAlpha`   | Low-pass strength on the pulse signal                      |
| `_baselineAlpha` | How fast the DC baseline adapts                            |

Finger detection thresholds live in `_onFrame` (`red > 90 && redness > 18`).

## App icon

The launcher icon (a glowing blue heart on a radar dial) is authored as SVG in
`assets/icon.svg` / `assets/icon_fg.svg`, rasterized to PNG, and expanded to all
platforms with `flutter_launcher_icons`:

```sh
# render SVG -> PNG (headless Chrome handles the gradients/glow)
dart run flutter_launcher_icons
```

## Stack

- Flutter / Dart
- [`camera`](https://pub.dev/packages/camera) — frame stream + torch control
- [`wakelock_plus`](https://pub.dev/packages/wakelock_plus) — keep screen on
- [`flutter_launcher_icons`](https://pub.dev/packages/flutter_launcher_icons)
