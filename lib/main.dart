import 'dart:async';
import 'dart:math' as math;

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

/// Palette — borrowed from bu66le so the two apps feel like siblings.
const _bg = Color(0xFF0E1116);
const _pulse = Color(0xFFFF4D6D); // heart / waveform accent
const _good = Color(0xFF35D07F); // strong signal
const _blue = Color(0xFF4DA3FF); // acquiring
const _ink = Color(0xFFE0E4EA); // off-white text

List<CameraDescription> _cameras = const [];

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  try {
    _cameras = await availableCameras();
  } on CameraException catch (_) {
    _cameras = const [];
  }
  runApp(const HeartRateApp());
}

class HeartRateApp extends StatelessWidget {
  const HeartRateApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'he4rtr4te',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: _bg,
        colorScheme: const ColorScheme.dark(primary: _pulse),
        fontFamily: 'monospace',
      ),
      home: const MonitorPage(),
    );
  }
}

// ---------------------------------------------------------------------------
// PPG signal processor
// ---------------------------------------------------------------------------

/// Turns a stream of per-frame red-channel averages into a heart rate.
///
/// Pipeline: remove the slow DC baseline (blood-independent light level) and
/// low-pass the remaining AC component, then take the FFT of a rolling window
/// and read the heart rate off the dominant frequency in the 40–200 BPM band.
/// A spectral peak is robust to the occasional missed or weak beat. A separate
/// lightweight peak detector drives the beat animation only.
class HeartRateProcessor {
  HeartRateProcessor({this.onBeat});

  /// Called once per accepted beat — used to drive the pulse animation.
  final VoidCallback? onBeat;

  static const int _waveLen = 160; // samples kept for the on-screen trace
  static const double _baselineAlpha = 0.012; // slow DC tracker (~high-pass)
  static const double _smoothAlpha = 0.45; // mild low-pass on the AC signal
  static const double _minBeatGapMs = 280; // refractory for the beat animation
  static const int _bufLen = 320; // analysis window (~10s at 30fps)
  static const double _minBpm = 40;
  static const double _maxBpm = 200;
  static const int _estimateEvery = 6; // re-estimate every N frames (~5x/s)
  static const int _nfft = 1024; // FFT size (zero-padded for fine resolution)
  static const int _specBins = 96; // points in the displayed spectrum

  // Filter state.
  double _baseline = 0;
  bool _seeded = false;
  double _smoothed = 0;

  // Peak-finding state (drives the heart animation only, not the BPM).
  double _prev = 0;
  double _prevSlope = 0;
  double _lastPeakMs = -1;
  double _envMax = 0;
  double _envMin = 0;

  // Analysis buffer for the autocorrelation BPM estimate.
  final List<double> _buf = []; // AC samples
  final List<double> _bufT = []; // matching timestamps (ms)
  int _sinceEstimate = 0;
  double _bpmSmoothed = 0;
  final List<double> _bpmHist = []; // recent raw estimates, for stability

  final List<double> _wave = []; // recent AC samples for display

  // Normalised power spectrum over the [_minBpm, _maxBpm] band, for plotting.
  final List<double> _spectrum = List<double>.filled(_specBins, 0);

  double bpm = 0;
  double confidence = 0; // 0..1
  bool unsteady = false; // periodic-ish but too weak/variable to trust yet

  List<double> get wave => _wave;
  List<double> get spectrum => _spectrum;
  double get minBpm => _minBpm;
  double get maxBpm => _maxBpm;

  void reset() {
    _seeded = false;
    _baseline = _smoothed = _prev = _prevSlope = 0;
    _lastPeakMs = -1;
    _envMax = _envMin = 0;
    _buf.clear();
    _bufT.clear();
    _bpmHist.clear();
    _sinceEstimate = 0;
    _bpmSmoothed = 0;
    _wave.clear();
    _spectrum.fillRange(0, _specBins, 0);
    bpm = 0;
    confidence = 0;
    unsteady = false;
  }

  /// Feed one frame. [red] is the mean red value (0..255), [tMs] a timestamp.
  void addSample(double red, double tMs) {
    if (!_seeded) {
      _baseline = red;
      _seeded = true;
    }
    _baseline += _baselineAlpha * (red - _baseline);
    final ac = red - _baseline;
    _smoothed += _smoothAlpha * (ac - _smoothed);

    _wave.add(_smoothed);
    if (_wave.length > _waveLen) _wave.removeAt(0);

    _buf.add(_smoothed);
    _bufT.add(tMs);
    if (_buf.length > _bufLen) {
      _buf.removeAt(0);
      _bufT.removeAt(0);
    }

    _detectBeat(tMs);

    if (++_sinceEstimate >= _estimateEvery) {
      _sinceEstimate = 0;
      _estimate();
    }

    _prevSlope = _smoothed - _prev;
    _prev = _smoothed;
  }

  /// Fires [onBeat] on each pulse upstroke peak — purely for the animation.
  void _detectBeat(double tMs) {
    _envMax = math.max(_smoothed, _envMax - (_envMax - _smoothed).abs() * 0.01);
    _envMin = math.min(_smoothed, _envMin + (_smoothed - _envMin).abs() * 0.01);
    final amplitude = _envMax - _envMin;
    final threshold = _envMin + amplitude * 0.5;

    final slope = _smoothed - _prev;
    final isLocalMax = _prevSlope > 0 && slope <= 0;
    if (!isLocalMax || amplitude < 1.2 || _prev < threshold) return;
    if (_lastPeakMs >= 0 && tMs - _lastPeakMs < _minBeatGapMs) return;
    _lastPeakMs = tMs;
    onBeat?.call();
  }

  /// Estimate BPM from the power spectrum of the waveform via an FFT, and build
  /// the normalised band spectrum for display. Locking onto the dominant
  /// frequency is robust to missed or weak individual beats.
  void _estimate() {
    final n = _buf.length;
    if (n < 96) return; // need a few seconds of signal first

    final span = _bufT[n - 1] - _bufT[0];
    if (span <= 0) return;
    final fs = (n - 1) / span * 1000; // effective sample rate (Hz)

    double mean = 0;
    for (final v in _buf) {
      mean += v;
    }
    mean /= n;

    // Load a Hann-windowed, mean-removed, zero-padded copy into the FFT buffers.
    final re = List<double>.filled(_nfft, 0);
    final im = List<double>.filled(_nfft, 0);
    double energy = 0;
    for (int i = 0; i < n; i++) {
      final w = 0.5 - 0.5 * math.cos(2 * math.pi * i / (n - 1)); // Hann
      final x = (_buf[i] - mean) * w;
      re[i] = x;
      energy += x * x;
    }
    if (energy < 1e-6) {
      confidence = 0;
      unsteady = false;
      _spectrum.fillRange(0, _specBins, 0);
      return;
    }

    _fft(re, im);

    // Power spectrum up to Nyquist.
    final half = _nfft ~/ 2;
    final power = List<double>.filled(half + 1, 0);
    for (int k = 0; k <= half; k++) {
      power[k] = re[k] * re[k] + im[k] * im[k];
    }

    final binHz = fs / _nfft; // frequency step per bin
    final kMin = math.max(1, (_minBpm / 60 / binHz).floor());
    final kMax = math.min(half - 1, (_maxBpm / 60 / binHz).ceil());
    if (kMax <= kMin) return;

    // Dominant bin within the heart-rate band.
    double peakP = -1;
    int peakK = -1;
    double bandSum = 0;
    for (int k = kMin; k <= kMax; k++) {
      bandSum += power[k];
      if (power[k] > peakP) {
        peakP = power[k];
        peakK = k;
      }
    }
    if (peakK < 1 || peakP <= 0) {
      confidence = 0;
      unsteady = false;
      return;
    }

    // Parabolic interpolation around the peak bin for sub-bin frequency.
    double kPeak = peakK.toDouble();
    if (peakK > kMin && peakK < kMax) {
      final a = power[peakK - 1], b = peakP, c = power[peakK + 1];
      final denom = a - 2 * b + c;
      if (denom.abs() > 1e-12) {
        final delta = 0.5 * (a - c) / denom;
        if (delta.abs() < 1) kPeak += delta;
      }
    }
    final rawBpm = kPeak * binHz * 60;

    // Build the displayed spectrum: resample the band onto a fixed BPM grid
    // (so the x-axis is stable) and normalise to the peak.
    for (int i = 0; i < _specBins; i++) {
      final b = _minBpm + (_maxBpm - _minBpm) * i / (_specBins - 1);
      final kf = b / 60 / binHz; // fractional bin for this BPM
      final k0 = kf.floor();
      double p;
      if (k0 >= 0 && k0 + 1 <= half) {
        p = power[k0] + (power[k0 + 1] - power[k0]) * (kf - k0);
      } else {
        p = 0;
      }
      _spectrum[i] = (p / peakP).clamp(0.0, 1.0);
    }

    // Track recent raw estimates to gauge stability.
    _bpmHist.add(rawBpm);
    if (_bpmHist.length > 5) _bpmHist.removeAt(0);

    // Smooth the displayed value, but snap if it jumps a lot (real change).
    if (_bpmSmoothed <= 0 || (rawBpm - _bpmSmoothed).abs() > 25) {
      _bpmSmoothed = rawBpm;
    } else {
      _bpmSmoothed += 0.35 * (rawBpm - _bpmSmoothed);
    }
    bpm = _bpmSmoothed;

    // Confidence: how sharply the band energy concentrates at the peak, scaled
    // by how steady the recent estimates have been.
    final peakBand = peakP +
        (peakK > kMin ? power[peakK - 1] : 0) +
        (peakK < kMax ? power[peakK + 1] : 0);
    final sharp = bandSum > 0 ? peakBand / bandSum : 0.0;
    final strength = (sharp / 0.35).clamp(0.0, 1.0);
    double steady = 1;
    if (_bpmHist.length >= 3) {
      final sorted = [..._bpmHist]..sort();
      final med = sorted[sorted.length ~/ 2];
      final agree =
          _bpmHist.where((b) => (b - med).abs() <= med * 0.12).length /
              _bpmHist.length;
      steady = agree;
    }
    confidence = (strength * (0.4 + 0.6 * steady)).clamp(0.0, 1.0);
    unsteady = sharp > 0.08 && confidence < 0.4;
  }

  /// In-place iterative radix-2 Cooley–Tukey FFT; [re]/[im] length must be a
  /// power of two.
  static void _fft(List<double> re, List<double> im) {
    final n = re.length;
    // Bit-reversal permutation.
    for (int i = 1, j = 0; i < n; i++) {
      int bit = n >> 1;
      for (; (j & bit) != 0; bit >>= 1) {
        j ^= bit;
      }
      j ^= bit;
      if (i < j) {
        var t = re[i];
        re[i] = re[j];
        re[j] = t;
        t = im[i];
        im[i] = im[j];
        im[j] = t;
      }
    }
    // Butterfly stages.
    for (int len = 2; len <= n; len <<= 1) {
      final ang = -2 * math.pi / len;
      final wlenR = math.cos(ang), wlenI = math.sin(ang);
      final half = len >> 1;
      for (int i = 0; i < n; i += len) {
        double wr = 1, wi = 0;
        for (int k = 0; k < half; k++) {
          final a = i + k, b = a + half;
          final vR = re[b] * wr - im[b] * wi;
          final vI = re[b] * wi + im[b] * wr;
          re[b] = re[a] - vR;
          im[b] = im[a] - vI;
          re[a] += vR;
          im[a] += vI;
          final nwr = wr * wlenR - wi * wlenI;
          wi = wr * wlenI + wi * wlenR;
          wr = nwr;
        }
      }
    }
  }
}

// ---------------------------------------------------------------------------
// Monitor page
// ---------------------------------------------------------------------------

enum _Phase { permission, ready, placeFinger, acquiring, measuring }

class MonitorPage extends StatefulWidget {
  const MonitorPage({super.key});

  @override
  State<MonitorPage> createState() => _MonitorPageState();
}

class _MonitorPageState extends State<MonitorPage>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  CameraController? _controller;
  late final HeartRateProcessor _proc;
  late final AnimationController _beat;

  bool _streaming = false;
  bool _starting = false; // guards against overlapping _start() calls
  bool _busy = false; // drops frames if we're still processing the last one
  String? _error;
  _Phase _phase = _Phase.permission;

  // Finger presence with a little hysteresis so it doesn't flicker.
  bool _fingerOn = false;
  int _fingerStableFrames = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _beat = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 480),
    );
    _proc = HeartRateProcessor(onBeat: _onBeat);
    _start();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _beat.dispose();
    _teardown();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      _teardown();
    } else if (state == AppLifecycleState.resumed) {
      _start();
    }
  }

  void _onBeat() {
    _beat.forward(from: 0);
  }

  Future<void> _start() async {
    if (_starting) return; // ignore overlapping starts (retry + lifecycle)
    _starting = true;
    try {
      await _startInner();
    } finally {
      _starting = false;
    }
  }

  Future<void> _startInner() async {
    // Always release any previous controller first. A controller left over
    // from a failed init keeps holding the camera, which would stop the new
    // one from ever getting the sensor or the torch.
    await _teardown();

    // The list may have come back empty in main() because the permission
    // prompt hadn't been answered yet — try again now (e.g. after Retry).
    if (_cameras.isEmpty) {
      try {
        _cameras = await availableCameras();
      } on CameraException catch (_) {/* handled below */}
    }
    if (_cameras.isEmpty) {
      setState(() {
        _error = 'No camera found on this device.';
        _phase = _Phase.permission;
      });
      return;
    }
    final back = _cameras.firstWhere(
      (c) => c.lensDirection == CameraLensDirection.back,
      orElse: () => _cameras.first,
    );
    final controller = CameraController(
      back,
      ResolutionPreset.low, // 240p is plenty and keeps frame processing cheap
      enableAudio: false,
      imageFormatGroup: ImageFormatGroup.yuv420,
    );
    _controller = controller;
    try {
      await controller.initialize();
      await controller.startImageStream(_onFrame);
      _streaming = true;
      // Torch must be (re)asserted after the capture session is streaming —
      // several devices drop it if it is set before the stream is live.
      await _enableTorch(controller);
      // Re-assert shortly after, once the session has fully settled.
      Future.delayed(const Duration(milliseconds: 700), () {
        if (_controller == controller) _enableTorch(controller);
      });
      // Hold a wakelock so the screen never dims mid-measurement.
      await WakelockPlus.enable();
      if (mounted) {
        setState(() {
          _error = null;
          _phase = _Phase.placeFinger;
        });
      }
    } on CameraException catch (e) {
      // Dispose the half-open controller so it doesn't keep the camera locked
      // and block the next attempt.
      _controller = null;
      try {
        await controller.dispose();
      } catch (_) {}
      if (mounted) {
        setState(() {
          _error = e.code == 'CameraAccessDenied'
              ? 'Camera permission denied. Enable it in Settings to measure.'
              : 'Camera error: ${e.description ?? e.code}';
          _phase = _Phase.permission;
        });
      }
    }
  }

  Future<void> _enableTorch(CameraController c) async {
    try {
      await c.setFlashMode(FlashMode.torch);
      debugPrint('PPG torch: enabled');
    } catch (e) {
      debugPrint('PPG torch: FAILED $e');
    }
  }

  Future<void> _teardown() async {
    await WakelockPlus.disable();
    final c = _controller;
    _controller = null;
    if (c == null) return;
    try {
      if (_streaming) await c.stopImageStream();
      await c.setFlashMode(FlashMode.off);
    } catch (_) {}
    _streaming = false;
    await c.dispose();
  }

  // -- Frame handling -------------------------------------------------------

  void _onFrame(CameraImage image) {
    if (_busy) return;
    _busy = true;
    try {
      final (red, luma) = _meanRedLuma(image);
      final tMs = DateTime.now().millisecondsSinceEpoch.toDouble();

      // Fingertip over lens+torch reads as a bright, strongly-red frame.
      final redness = red - luma;
      final present = red > 90 && redness > 18;

      if (present) {
        _fingerStableFrames = math.min(_fingerStableFrames + 1, 30);
      } else {
        _fingerStableFrames = math.max(_fingerStableFrames - 2, 0);
      }
      final stable = _fingerStableFrames >= 6;

      if (stable) {
        if (!_fingerOn) {
          _fingerOn = true;
          _proc.reset();
        }
        _proc.addSample(red, tMs);
      } else if (_fingerOn && _fingerStableFrames == 0) {
        _fingerOn = false;
        _proc.reset();
      }

      _refreshPhase();
    } finally {
      _busy = false;
    }
  }

  void _refreshPhase() {
    if (!mounted) return;
    _Phase next;
    if (!_fingerOn) {
      next = _Phase.placeFinger;
    } else if (_proc.bpm <= 0 || _proc.confidence < 0.35) {
      next = _Phase.acquiring;
    } else {
      next = _Phase.measuring;
    }
    setState(() => _phase = next);
  }

  /// Mean red and mean luma over a centre crop, sampled on a coarse grid.
  ///
  /// For YUV420 (Android): luma is the Y plane; red is reconstructed as
  /// R = Y + 1.402*(V-128). For BGRA8888 (iOS) we read pixels directly.
  (double, double) _meanRedLuma(CameraImage image) {
    final w = image.width, h = image.height;
    final x0 = (w * 0.3).floor(), x1 = (w * 0.7).floor();
    final y0 = (h * 0.3).floor(), y1 = (h * 0.7).floor();
    final stepX = math.max(1, (x1 - x0) ~/ 24);
    final stepY = math.max(1, (y1 - y0) ~/ 24);

    double sumR = 0, sumY = 0;
    int n = 0;

    if (image.format.group == ImageFormatGroup.yuv420) {
      final yP = image.planes[0];
      final vP = image.planes[2];
      final vStride = vP.bytesPerRow;
      final vPix = vP.bytesPerPixel ?? 2;
      for (int y = y0; y < y1; y += stepY) {
        final yRow = y * yP.bytesPerRow;
        final vRow = (y >> 1) * vStride;
        for (int x = x0; x < x1; x += stepX) {
          final yVal = yP.bytes[yRow + x].toDouble();
          final v = vP.bytes[vRow + (x >> 1) * vPix].toDouble();
          final r = (yVal + 1.402 * (v - 128)).clamp(0.0, 255.0);
          sumY += yVal;
          sumR += r;
          n++;
        }
      }
    } else {
      // BGRA8888: bytes laid out B,G,R,A.
      final p = image.planes[0];
      final stride = p.bytesPerRow;
      for (int y = y0; y < y1; y += stepY) {
        final row = y * stride;
        for (int x = x0; x < x1; x += stepX) {
          final i = row + x * 4;
          final b = p.bytes[i].toDouble();
          final g = p.bytes[i + 1].toDouble();
          final r = p.bytes[i + 2].toDouble();
          sumR += r;
          sumY += 0.299 * r + 0.587 * g + 0.114 * b;
          n++;
        }
      }
    }
    if (n == 0) return (0, 0);
    return (sumR / n, sumY / n);
  }

  // -- UI -------------------------------------------------------------------

  Color get _phaseColor => switch (_phase) {
        _Phase.measuring => _good,
        _Phase.acquiring => _blue,
        _ => _ink,
      };

  String get _statusText => switch (_phase) {
        _Phase.permission => 'camera unavailable',
        _Phase.ready => 'starting camera…',
        _Phase.placeFinger => 'cover the camera + flash with your fingertip',
        _Phase.acquiring => _proc.unsteady
            ? 'signal unsteady — hold still'
            : 'hold still — reading your pulse…',
        _Phase.measuring => 'pulse locked',
      };

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Column(
            children: [
              const SizedBox(height: 16),
              Text(
                'he4rtr4te',
                style: TextStyle(
                  fontSize: 26,
                  fontWeight: FontWeight.bold,
                  letterSpacing: 4,
                  color: Colors.white.withValues(alpha: 0.85),
                ),
              ),
              const SizedBox(height: 4),
              Text(
                'camera pulse monitor',
                style: TextStyle(
                  fontSize: 12,
                  letterSpacing: 2,
                  color: Colors.white.withValues(alpha: 0.35),
                ),
              ),
              const SizedBox(height: 8),
              Expanded(child: _body()),
              const SizedBox(height: 16),
              _disclaimer(),
              const SizedBox(height: 16),
            ],
          ),
        ),
      ),
    );
  }

  Widget _body() {
    if (_phase == _Phase.permission) {
      return _ErrorPanel(
        message: _error ?? 'Camera unavailable',
        onRetry: () {
          setState(() => _phase = _Phase.ready);
          _start();
        },
      );
    }

    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        const Spacer(),
        _HeartReadout(
          bpm: _proc.bpm,
          beat: _beat,
          color: _phaseColor,
        ),
        const SizedBox(height: 28),
        _ConfidenceBar(
          confidence: _proc.confidence,
          color: _phaseColor,
          active: _fingerOn,
        ),
        const SizedBox(height: 12),
        SizedBox(
          height: 22,
          child: Text(
            _statusText,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 13,
              letterSpacing: 1,
              color: Colors.white.withValues(alpha: 0.55),
            ),
          ),
        ),
        const Spacer(),
        _WavePanel(
          wave: _proc.wave,
          color: _phaseColor,
          active: _fingerOn,
        ),
        const SizedBox(height: 10),
        _SpectrumPanel(
          spectrum: _proc.spectrum,
          minBpm: _proc.minBpm,
          maxBpm: _proc.maxBpm,
          bpm: _proc.bpm,
          color: _phaseColor,
          active: _fingerOn,
        ),
      ],
    );
  }

  Widget _disclaimer() {
    return Text(
      'not a medical device — for curiosity only',
      textAlign: TextAlign.center,
      style: TextStyle(
        fontSize: 10,
        letterSpacing: 1,
        color: Colors.white.withValues(alpha: 0.25),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Widgets
// ---------------------------------------------------------------------------

/// The big BPM number with a heart that swells on every beat.
class _HeartReadout extends StatelessWidget {
  const _HeartReadout({
    required this.bpm,
    required this.beat,
    required this.color,
  });

  final double bpm;
  final Animation<double> beat;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final value = bpm > 0 ? bpm.round().toString() : '--';
    return Column(
      children: [
        AnimatedBuilder(
          animation: beat,
          builder: (context, child) {
            // Quick swell then ease back — a heartbeat, not a sine wave.
            final t = beat.value;
            final scale = 1 + 0.28 * math.sin(t * math.pi) * (1 - t * 0.2);
            final glow = (0.35 + 0.5 * math.sin(t * math.pi)).clamp(0.0, 1.0);
            return Transform.scale(
              scale: scale,
              child: Icon(
                Icons.favorite,
                size: 64,
                color: _pulse,
                shadows: [
                  Shadow(
                    color: _pulse.withValues(alpha: glow),
                    blurRadius: 28,
                  ),
                ],
              ),
            );
          },
        ),
        const SizedBox(height: 12),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Text(
              value,
              style: TextStyle(
                fontSize: 88,
                height: 1,
                fontWeight: FontWeight.bold,
                color: color,
                fontFeatures: const [FontFeature.tabularFigures()],
                shadows: [
                  Shadow(color: color.withValues(alpha: 0.4), blurRadius: 24),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Padding(
              padding: const EdgeInsets.only(bottom: 14),
              child: Text(
                'BPM',
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                  letterSpacing: 2,
                  color: Colors.white.withValues(alpha: 0.4),
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// Thin signal-quality bar.
class _ConfidenceBar extends StatelessWidget {
  const _ConfidenceBar({
    required this.confidence,
    required this.color,
    required this.active,
  });

  final double confidence;
  final Color color;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Text(
          'signal',
          style: TextStyle(
            fontSize: 10,
            letterSpacing: 2,
            color: Colors.white.withValues(alpha: 0.35),
          ),
        ),
        const SizedBox(height: 6),
        ClipRRect(
          borderRadius: BorderRadius.circular(30),
          child: Stack(
            children: [
              Container(
                height: 8,
                width: 220,
                color: Colors.white.withValues(alpha: 0.06),
              ),
              AnimatedContainer(
                duration: const Duration(milliseconds: 250),
                height: 8,
                width: 220 * (active ? confidence.clamp(0.0, 1.0) : 0.0),
                decoration: BoxDecoration(
                  color: color,
                  boxShadow: [
                    BoxShadow(
                        color: color.withValues(alpha: 0.6), blurRadius: 8),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Rounded translucent panel holding the live heartbeat trace.
class _WavePanel extends StatelessWidget {
  const _WavePanel({
    required this.wave,
    required this.color,
    required this.active,
  });

  final List<double> wave;
  final Color color;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 104,
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.04),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
      ),
      child: active
          ? CustomPaint(
              painter: _WavePainter(wave: wave, color: color),
              size: Size.infinite,
            )
          : Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    Icons.fingerprint,
                    size: 34,
                    color: Colors.white.withValues(alpha: 0.25),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'waiting for fingertip',
                    style: TextStyle(
                      fontSize: 12,
                      color: Colors.white.withValues(alpha: 0.3),
                    ),
                  ),
                ],
              ),
            ),
    );
  }
}

class _WavePainter extends CustomPainter {
  _WavePainter({required this.wave, required this.color});

  final List<double> wave;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (wave.length < 2) return;

    double lo = wave[0], hi = wave[0];
    for (final v in wave) {
      lo = math.min(lo, v);
      hi = math.max(hi, v);
    }
    final range = (hi - lo).abs() < 1e-3 ? 1.0 : (hi - lo);

    final path = Path();
    final dx = size.width / (wave.length - 1);
    for (int i = 0; i < wave.length; i++) {
      final norm = (wave[i] - lo) / range; // 0..1
      final x = i * dx;
      final y = size.height * (0.85 - norm * 0.7); // invert: peaks point up
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }

    // Glow underlay then crisp line on top.
    final glow = Paint()
      ..color = color.withValues(alpha: 0.35)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 6
      ..strokeCap = StrokeCap.round
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6);
    canvas.drawPath(path, glow);

    final line = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.2
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round;
    canvas.drawPath(path, line);

    // A bright dot leading the trace.
    final last = wave.length - 1;
    final lx = last * dx;
    final ly = size.height * (0.85 - ((wave[last] - lo) / range) * 0.7);
    canvas.drawCircle(Offset(lx, ly), 3.2, Paint()..color = color);
    canvas.drawCircle(
      Offset(lx, ly),
      7,
      Paint()
        ..color = color.withValues(alpha: 0.4)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6),
    );
  }

  @override
  bool shouldRepaint(covariant _WavePainter old) => true;
}

/// Rounded translucent panel showing the live FFT power spectrum, with a marker
/// at the detected BPM and a BPM axis.
class _SpectrumPanel extends StatelessWidget {
  const _SpectrumPanel({
    required this.spectrum,
    required this.minBpm,
    required this.maxBpm,
    required this.bpm,
    required this.color,
    required this.active,
  });

  final List<double> spectrum;
  final double minBpm;
  final double maxBpm;
  final double bpm;
  final Color color;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 96,
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(14, 8, 14, 6),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.04),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'frequency spectrum',
            style: TextStyle(
              fontSize: 9,
              letterSpacing: 2,
              color: Colors.white.withValues(alpha: 0.3),
            ),
          ),
          const SizedBox(height: 4),
          Expanded(
            child: CustomPaint(
              painter: _SpectrumPainter(
                spectrum: active ? spectrum : const [],
                minBpm: minBpm,
                maxBpm: maxBpm,
                bpm: active ? bpm : 0,
                color: color,
              ),
              size: Size.infinite,
            ),
          ),
          const SizedBox(height: 2),
          // BPM axis ticks.
          DefaultTextStyle(
            style: TextStyle(
              fontSize: 8,
              color: Colors.white.withValues(alpha: 0.3),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text('${minBpm.round()}'),
                const Text('100'),
                const Text('140'),
                Text('${maxBpm.round()} bpm'),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SpectrumPainter extends CustomPainter {
  _SpectrumPainter({
    required this.spectrum,
    required this.minBpm,
    required this.maxBpm,
    required this.bpm,
    required this.color,
  });

  final List<double> spectrum;
  final double minBpm;
  final double maxBpm;
  final double bpm;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (spectrum.length < 2) return;

    final dx = size.width / (spectrum.length - 1);
    double xFor(int i) => i * dx;
    double yFor(double v) => size.height * (1 - v.clamp(0.0, 1.0) * 0.92);

    // Filled area under the curve.
    final area = Path()..moveTo(0, size.height);
    for (int i = 0; i < spectrum.length; i++) {
      area.lineTo(xFor(i), yFor(spectrum[i]));
    }
    area
      ..lineTo(size.width, size.height)
      ..close();
    canvas.drawPath(
      area,
      Paint()..color = color.withValues(alpha: 0.16),
    );

    // The spectrum curve with a soft glow.
    final line = Path();
    for (int i = 0; i < spectrum.length; i++) {
      final x = xFor(i), y = yFor(spectrum[i]);
      i == 0 ? line.moveTo(x, y) : line.lineTo(x, y);
    }
    canvas.drawPath(
      line,
      Paint()
        ..color = color.withValues(alpha: 0.35)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 5
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 5),
    );
    canvas.drawPath(
      line,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.8
        ..strokeJoin = StrokeJoin.round,
    );

    // Vertical marker at the detected BPM.
    if (bpm > 0 && maxBpm > minBpm) {
      final t = ((bpm - minBpm) / (maxBpm - minBpm)).clamp(0.0, 1.0);
      final mx = t * size.width;
      canvas.drawLine(
        Offset(mx, 0),
        Offset(mx, size.height),
        Paint()
          ..color = color.withValues(alpha: 0.5)
          ..strokeWidth = 1,
      );
      // Glowing dot at the peak top.
      canvas.drawCircle(Offset(mx, yFor(1)), 3, Paint()..color = color);
      canvas.drawCircle(
        Offset(mx, yFor(1)),
        7,
        Paint()
          ..color = color.withValues(alpha: 0.4)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _SpectrumPainter old) => true;
}

class _ErrorPanel extends StatelessWidget {
  const _ErrorPanel({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            Icons.no_photography_outlined,
            size: 48,
            color: Colors.white.withValues(alpha: 0.4),
          ),
          const SizedBox(height: 16),
          Text(
            message,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 14,
              color: Colors.white.withValues(alpha: 0.7),
            ),
          ),
          const SizedBox(height: 20),
          FilledButton(
            onPressed: onRetry,
            style: FilledButton.styleFrom(
              backgroundColor: _pulse,
              foregroundColor: _bg,
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
            ),
            child: const Text('Retry'),
          ),
        ],
      ),
    );
  }
}
