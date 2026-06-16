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
/// Pipeline: remove the slow DC baseline (blood-independent light level),
/// low-pass the remaining AC component, then detect beats as local maxima
/// that clear an adaptive threshold with a refractory gap. BPM is the median
/// of the most recent inter-beat intervals, which is robust to the occasional
/// missed or doubled beat.
class HeartRateProcessor {
  HeartRateProcessor({this.onBeat});

  /// Called once per accepted beat — used to drive the pulse animation.
  final VoidCallback? onBeat;

  static const int _waveLen = 160; // samples kept for the on-screen trace
  static const double _baselineAlpha = 0.012; // slow DC tracker (~high-pass)
  static const double _smoothAlpha = 0.45; // mild low-pass on the AC signal
  static const double _minBeatGapMs = 280; // 280ms => max ~214 BPM
  static const double _maxBeatGapMs = 1600; // 1.6s  => min ~37 BPM
  static const double _inlierBand = 0.22; // ±22% of median counts as the same beat
  static const int _lockBeats = 4; // consistent beats needed to lock on

  // Filter state.
  double _baseline = 0;
  bool _seeded = false;
  double _smoothed = 0;

  // Peak-finding state.
  double _prev = 0;
  double _prevSlope = 0;
  double _lastPeakMs = -1;

  // Adaptive amplitude envelope (decaying min/max of the AC signal).
  double _envMax = 0;
  double _envMin = 0;

  final List<double> _wave = []; // recent AC samples for display
  final List<double> _ibis = []; // recent inter-beat intervals (ms)

  double bpm = 0;
  double confidence = 0; // 0..1
  bool unsteady = false; // beats seen, but too erratic to trust yet

  List<double> get wave => _wave;

  void reset() {
    _seeded = false;
    _baseline = _smoothed = _prev = _prevSlope = 0;
    _lastPeakMs = -1;
    _envMax = _envMin = 0;
    _wave.clear();
    _ibis.clear();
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

    // Decaying envelope so the threshold tracks the current pulse amplitude.
    _envMax = math.max(_smoothed, _envMax - (_envMax - _smoothed).abs() * 0.01);
    _envMin = math.min(_smoothed, _envMin + (_smoothed - _envMin).abs() * 0.01);
    final amplitude = _envMax - _envMin;
    final threshold = _envMin + amplitude * 0.55;

    _wave.add(_smoothed);
    if (_wave.length > _waveLen) _wave.removeAt(0);

    _detectPeak(tMs, threshold, amplitude);

    _prevSlope = _smoothed - _prev;
    _prev = _smoothed;
  }

  void _detectPeak(double tMs, double threshold, double amplitude) {
    final slope = _smoothed - _prev;
    // A local maximum is where the slope flips from rising to falling.
    final isLocalMax = _prevSlope > 0 && slope <= 0;
    if (!isLocalMax) return;
    if (amplitude < 1.2) return; // signal too flat to be a real pulse
    if (_prev < threshold) return; // peak must clear the adaptive threshold

    if (_lastPeakMs < 0) {
      _lastPeakMs = tMs;
      return;
    }
    final gap = tMs - _lastPeakMs;
    if (gap < _minBeatGapMs) return; // inside refractory window
    _lastPeakMs = tMs;

    if (gap <= _maxBeatGapMs) {
      _ibis.add(gap);
      if (_ibis.length > 8) _ibis.removeAt(0);
      _recompute();
      onBeat?.call();
    }
  }

  void _recompute() {
    if (_ibis.length < 2) {
      confidence = 0.1 * _ibis.length;
      unsteady = false;
      return;
    }

    // Median is robust to the occasional missed/doubled beat.
    final sorted = [..._ibis]..sort();
    final median = sorted[sorted.length ~/ 2];

    // Keep only intervals close to the median; a missed beat (~2x) or a
    // doubled one (~0.5x) is an outlier and must not drag the estimate or
    // the confidence around. This is what lets a high, slightly variable
    // pulse still lock quickly.
    final inliers =
        _ibis.where((e) => (e - median).abs() <= median * _inlierBand).toList();
    final base = inliers.isEmpty
        ? median
        : inliers.reduce((a, b) => a + b) / inliers.length;
    bpm = 60000 / base;

    // Agreement: of the few most recent beats, how many were inliers.
    final recent = _ibis.length <= 5
        ? _ibis
        : _ibis.sublist(_ibis.length - 5);
    final recentInliers =
        recent.where((e) => (e - median).abs() <= median * _inlierBand).length;
    final agreement = recentInliers / recent.length;

    // Lock after a handful of consistent beats rather than filling a long
    // window — far quicker, especially when the heart is beating fast.
    final coverage = (inliers.length / _lockBeats).clamp(0.0, 1.0);
    confidence = agreement * coverage;

    // Enough beats to judge, but they disagree → tell the user to hold still.
    unsteady = _ibis.length >= 4 && agreement < 0.6;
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
      height: 130,
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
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
