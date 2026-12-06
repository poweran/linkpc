import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import '../../core/constants/app_colors.dart';
import '../../core/math/hyper_geometry.dart';
import '../../core/models/vpn_state.dart';

/// Refined Quantum Telemetry Field Backdrop:
/// 1. Zero-rebuild 60/120 FPS Canvas rendering via [ChangeNotifier] + [RepaintBoundary].
/// 2. Soft volumetric ambient nebula aligned to the central gateway core.
/// 3. Subtle radial-masked coordinate micro-matrix reacting to pointer & network activity.
/// 4. Smooth edge-faded harmonic flow ribbons (no hard horizon cutoffs).
/// 5. 3-layer parallax curl-drift quantum dust responding seamlessly to throughput & ping.
class MultidimensionalSpace extends StatefulWidget {
  final Widget child;
  final VpnStatus status;
  final bool enableParallax;
  final int trafficBytesPerSec;
  final int? pingMs;

  const MultidimensionalSpace({
    super.key,
    required this.child,
    required this.status,
    this.enableParallax = true,
    this.trafficBytesPerSec = 0,
    this.pingMs,
  });

  @override
  State<MultidimensionalSpace> createState() => _MultidimensionalSpaceState();
}

class _MultidimensionalSpaceState extends State<MultidimensionalSpace>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  final _SpaceAnimNotifier _notifier = _SpaceAnimNotifier();
  final List<_SpaceParticle> _particles = [];
  Duration _lastElapsed = Duration.zero;
  bool _tickerEnabled = true;

  // Continuous C¹ Phase Integrators
  final PhaseIntegrator _wavePhase = PhaseIntegrator();
  final PhaseIntegrator _driftPhase = PhaseIntegrator();
  final PhaseIntegrator _pulsePhase = PhaseIntegrator();

  // Critically Damped Smoothers
  final SmoothDamp _gravityXDamp = SmoothDamp(current: 0.5);
  final SmoothDamp _gravityYDamp = SmoothDamp(current: 0.28);
  final SmoothDamp _connectedDamp = SmoothDamp();
  final SmoothDamp _busyDamp = SmoothDamp();
  final SmoothDamp _errorDamp = SmoothDamp();
  final SmoothDamp _trafficDamp = SmoothDamp();

  double _targetGravityX = 0.5;
  double _targetGravityY = 0.28;

  @override
  void initState() {
    super.initState();
    _connectedDamp.current = widget.status.isConnected ? 1.0 : 0.0;
    _busyDamp.current = widget.status.isBusy ? 1.0 : 0.0;
    _errorDamp.current = widget.status.isError ? 1.0 : 0.0;
    _initParticles();
    _ticker = createTicker(_onTick)..start();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final enabled = TickerMode.of(context);
    if (_tickerEnabled != enabled) {
      _tickerEnabled = enabled;
      if (enabled) {
        _lastElapsed = Duration.zero;
        if (!_ticker.isActive) _ticker.start();
      } else {
        if (_ticker.isActive) _ticker.stop();
      }
    }
  }

  void _initParticles() {
    _particles.clear();
    const count = 44;
    for (int i = 0; i < count; i++) {
      // Deterministic low-discrepancy distribution (Halton-like via golden ratio)
      final u = (i * MathConstants.invPhi) % 1.0;
      final v = ((i * 0.38196601125) + 0.17) % 1.0;
      final depth = 0.22 + ((i % 7) / 6.0) * 0.78;
      final seed = (i * 1.7320508) % MathConstants.tau;
      _particles.add(_SpaceParticle(
        baseX: u,
        baseY: v,
        depth: depth,
        seed: seed,
        isAccent: i % 5 == 0,
      ));
    }
  }

  void _onTick(Duration elapsed) {
    if (!mounted) return;
    final dt = _lastElapsed == Duration.zero
        ? 0.016
        : (elapsed - _lastElapsed).inMicroseconds / 1000000.0;
    _lastElapsed = elapsed;
    final clampedDt = dt.clamp(0.001, 0.05);

    final isConnected = widget.status.isConnected;
    final isBusy = widget.status.isBusy;
    final isError = widget.status.isError;

    _connectedDamp.update(isConnected ? 1.0 : 0.0, 0.30, clampedDt);
    _busyDamp.update(isBusy ? 1.0 : 0.0, 0.22, clampedDt);
    _errorDamp.update(isError ? 1.0 : 0.0, 0.24, clampedDt);

    final double trafficNorm = (isConnected && widget.trafficBytesPerSec > 0)
        ? (log(widget.trafficBytesPerSec + 10) / log(100000000)).clamp(0.0, 1.0)
        : 0.0;
    _trafficDamp.update(trafficNorm, 0.26, clampedDt);

    final smoothConnected = _connectedDamp.current;
    final smoothBusy = _busyDamp.current;
    final smoothTraffic = _trafficDamp.current;

    // 1. Harmonic ribbon phase velocity
    final waveTargetSpeed = 0.42 +
        smoothBusy * 1.45 +
        smoothConnected * (0.35 + smoothTraffic * 1.85);
    _wavePhase.update(waveTargetSpeed, clampedDt, responsiveness: 3.0);

    // 2. Quantum dust upward drift speed
    final driftTargetSpeed = 0.028 +
        smoothBusy * 0.075 +
        smoothConnected * (0.022 + smoothTraffic * 0.11);
    _driftPhase.update(driftTargetSpeed, clampedDt, responsiveness: 2.5);

    // 3. Ambient pulse frequency correlated with ping
    double pulseFreq = 1.35;
    if (isConnected && widget.pingMs != null && widget.pingMs! > 0) {
      pulseFreq = (900.0 / (widget.pingMs!.clamp(20, 600) + 250.0)).clamp(1.0, 3.2);
    } else if (isBusy) {
      pulseFreq = 2.9;
    }
    _pulsePhase.update(pulseFreq, clampedDt, responsiveness: 2.0);

    // 4. Pointer gravity smoothing
    _gravityXDamp.update(_targetGravityX, 0.18, clampedDt);
    _gravityYDamp.update(_targetGravityY, 0.18, clampedDt);

    _notifier.update(
      wavePhase: _wavePhase.phase,
      driftPhase: _driftPhase.phase,
      pulsePhase: _pulsePhase.phase,
      connected: smoothConnected,
      busy: smoothBusy,
      error: _errorDamp.current,
      traffic: smoothTraffic,
      gravityX: _gravityXDamp.current,
      gravityY: _gravityYDamp.current,
    );
  }

  @override
  void dispose() {
    _ticker.dispose();
    _notifier.dispose();
    super.dispose();
  }

  void _onPointerHover(PointerHoverEvent event, Size size) {
    if (!widget.enableParallax || size.width <= 0 || size.height <= 0) return;
    _targetGravityX = (event.localPosition.dx / size.width).clamp(0.05, 0.95);
    _targetGravityY = (event.localPosition.dy / size.height).clamp(0.05, 0.95);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = Size(constraints.maxWidth, constraints.maxHeight);

        return MouseRegion(
          onHover: (e) => _onPointerHover(e, size),
          child: Stack(
            fit: StackFit.expand,
            children: [
              RepaintBoundary(
                child: CustomPaint(
                  size: size,
                  painter: _QuantumSpacePainter(
                    notifier: _notifier,
                    particles: _particles,
                  ),
                ),
              ),
              widget.child,
            ],
          ),
        );
      },
    );
  }
}

class _SpaceParticle {
  final double baseX;
  final double baseY;
  final double depth;
  final double seed;
  final bool isAccent;

  const _SpaceParticle({
    required this.baseX,
    required this.baseY,
    required this.depth,
    required this.seed,
    required this.isAccent,
  });
}

class _SpaceAnimNotifier extends ChangeNotifier {
  double wavePhase = 0.0;
  double driftPhase = 0.0;
  double pulsePhase = 0.0;
  double connected = 0.0;
  double busy = 0.0;
  double error = 0.0;
  double traffic = 0.0;
  double gravityX = 0.5;
  double gravityY = 0.28;

  void update({
    required double wavePhase,
    required double driftPhase,
    required double pulsePhase,
    required double connected,
    required double busy,
    required double error,
    required double traffic,
    required double gravityX,
    required double gravityY,
  }) {
    this.wavePhase = wavePhase;
    this.driftPhase = driftPhase;
    this.pulsePhase = pulsePhase;
    this.connected = connected;
    this.busy = busy;
    this.error = error;
    this.traffic = traffic;
    this.gravityX = gravityX;
    this.gravityY = gravityY;
    notifyListeners();
  }
}

class _QuantumSpacePainter extends CustomPainter {
  final _SpaceAnimNotifier notifier;
  final List<_SpaceParticle> particles;

  final Paint _bgPaint = Paint();
  final Paint _nebulaPaint = Paint();
  final Paint _dotPaint = Paint()..style = PaintingStyle.fill;
  final Paint _ribbonPaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round;

  double _cachedW = 0.0;
  double _cachedH = 0.0;
  Shader? _bgShader;
  Shader? _vignetteShader;

  _QuantumSpacePainter({
    required this.notifier,
    required this.particles,
  }) : super(repaint: notifier);

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    if (w <= 0 || h <= 0) return;

    if (w != _cachedW || h != _cachedH || _bgShader == null) {
      _cachedW = w;
      _cachedH = h;
      final rect = Rect.fromLTWH(0, 0, w, h);
      _bgShader = const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          Color(0xFF020408),
          AppColors.background,
          Color(0xFF03060D),
        ],
      ).createShader(rect);

      _vignetteShader = const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        stops: [0.0, 0.12, 0.85, 1.0],
        colors: [
          Color(0xE8020408),
          Colors.transparent,
          Colors.transparent,
          Color(0xF5020408),
        ],
      ).createShader(rect);
    }

    // 1. Deep Vacuum Canvas
    _bgPaint.shader = _bgShader;
    canvas.drawRect(Rect.fromLTWH(0, 0, w, h), _bgPaint);

    // Compute smooth primary & secondary palette across states
    var primaryColor = AppColors.deepCyan;
    primaryColor = Color.lerp(primaryColor, AppColors.cyberCyan, notifier.busy.clamp(0.0, 1.0))!;
    primaryColor = Color.lerp(primaryColor, AppColors.neonEmerald, notifier.connected.clamp(0.0, 1.0))!;
    primaryColor = Color.lerp(primaryColor, AppColors.error, notifier.error.clamp(0.0, 1.0))!;

    final secondaryColor = notifier.connected > 0.5
        ? AppColors.cyberCyan
        : (notifier.error > 0.5 ? AppColors.warning : AppColors.neonViolet);

    final activity = (0.12 +
            notifier.connected * 0.68 +
            notifier.busy * 0.55 +
            notifier.traffic * 0.20)
        .clamp(0.0, 1.0);

    // 2. Volumetric Ambient Nebula centered behind the Gateway Core
    _drawAmbientNebula(canvas, size, primaryColor, secondaryColor, activity);

    // 3. Subtle Radial Coordinate Micro-Matrix
    _drawCoordinateMatrix(canvas, size, primaryColor, activity);

    // 4. Smooth Edge-Faded Harmonic Flow Ribbons
    _drawFlowRibbons(canvas, size, primaryColor, secondaryColor, activity);

    // 5. Parallax Curl-Drift Quantum Dust
    _drawQuantumDust(canvas, size, primaryColor, secondaryColor, activity);

    // 6. Optical Top/Bottom Vignette
    _bgPaint.shader = _vignetteShader;
    canvas.drawRect(Rect.fromLTWH(0, 0, w, h), _bgPaint);
    _bgPaint.shader = null;
  }

  void _drawAmbientNebula(
    Canvas canvas,
    Size size,
    Color primary,
    Color secondary,
    double activity,
  ) {
    final w = size.width;
    final h = size.height;
    final gx = (notifier.gravityX - 0.5) * 32.0;
    final gy = (notifier.gravityY - 0.28) * 24.0;
    final focal = Offset(w * 0.5 + gx * 0.5, min(230.0, h * 0.28) + gy * 0.4);
    final pulse = sin(notifier.pulsePhase) * 0.12 + 0.88;
    final radius = max(w, h) * 0.58;

    _nebulaPaint.shader = RadialGradient(
      colors: [
        primary.withOpacity((0.06 + activity * 0.14) * pulse),
        secondary.withOpacity((0.025 + activity * 0.04) * pulse),
        Colors.transparent,
      ],
      stops: const [0.0, 0.45, 1.0],
    ).createShader(Rect.fromCircle(center: focal, radius: radius));
    canvas.drawCircle(focal, radius, _nebulaPaint);
    _nebulaPaint.shader = null;
  }

  void _drawCoordinateMatrix(
    Canvas canvas,
    Size size,
    Color primary,
    double activity,
  ) {
    final w = size.width;
    final h = size.height;
    const double spacing = 30.0;
    final focalX = w * 0.5;
    final focalY = min(230.0, h * 0.28);
    final maxFadeDist = max(w * 0.65, 340.0);

    final pointerX = notifier.gravityX * w;
    final pointerY = notifier.gravityY * h;
    final waveT = notifier.wavePhase;

    final startX = (w % spacing) * 0.5;
    final startY = 14.0;

    for (double y = startY; y < h * 0.82; y += spacing) {
      for (double x = startX; x < w; x += spacing) {
        final dx = x - focalX;
        final dy = y - focalY;
        final dist = sqrt(dx * dx + dy * dy);
        final radialMask = (1.0 - (dist / maxFadeDist)).clamp(0.0, 1.0);
        if (radialMask <= 0.02) continue;

        final pdx = x - pointerX;
        final pdy = y - pointerY;
        final pDist = sqrt(pdx * pdx + pdy * pdy);
        final pointerBoost = exp(-(pDist * pDist) / 14000.0) * 0.14;

        // Subtle traveling wave shimmer
        final shimmer = sin(dist * 0.022 - waveT * 1.4) * 0.5 + 0.5;
        final alpha = (radialMask * radialMask * (0.025 + activity * 0.045 * shimmer) +
                pointerBoost * radialMask)
            .clamp(0.0, 0.22);

        _dotPaint.color = primary.withOpacity(alpha);
        canvas.drawCircle(Offset(x, y), 0.9, _dotPaint);
      }
    }
  }

  void _drawFlowRibbons(
    Canvas canvas,
    Size size,
    Color primary,
    Color secondary,
    double activity,
  ) {
    final w = size.width;
    final h = size.height;
    final centerY = min(228.0, h * 0.28);
    final bandSpread = min(195.0, h * 0.24);
    final pointerX = notifier.gravityX * w;
    final pointerY = notifier.gravityY * h;
    final phase = notifier.wavePhase;

    const int ribbonCount = 7;
    const int steps = 44;

    for (int r = 0; r < ribbonCount; r++) {
      final normR = (r / (ribbonCount - 1)) * 2.0 - 1.0; // [-1, 1]
      final baseY = centerY + normR * bandSpread * 0.72;
      final freq = 1.6 + (r % 3) * 0.45;
      final amp = (8.0 + (1.0 - normR.abs()) * 14.0) * (0.65 + activity * 0.75);
      final speedScale = 0.85 + (r % 2 == 0 ? 0.25 : -0.18);

      final path = Path();
      for (int s = 0; s <= steps; s++) {
        final t = s / steps;
        final x = t * w;

        // Envelope tapers wave smoothly near horizontal edges
        final edgeEnv = sin(t * pi);
        final wave1 = sin(t * MathConstants.tau * freq - phase * speedScale + r * 0.75);
        final wave2 = cos(t * MathConstants.tau * (freq * 0.5) + phase * 0.6 + r * 1.3) * 0.45;

        // Smooth gravitational bend near pointer
        final dx = x - pointerX;
        final dy = baseY - pointerY;
        final distSq = dx * dx + dy * dy;
        final wellOffset = exp(-distSq / 26000.0) * (dy >= 0 ? 12.0 : -12.0);

        final y = baseY + (wave1 + wave2) * amp * edgeEnv + wellOffset;
        if (s == 0) {
          path.moveTo(x, y);
        } else {
          path.lineTo(x, y);
        }
      }

      final lineColor = Color.lerp(primary, secondary, (r / (ribbonCount - 1)) * 0.55)!;
      final baseAlpha = (1.0 - normR.abs() * 0.55) * (0.06 + activity * 0.14);

      _ribbonPaint
        ..strokeWidth = 0.75 + (1.0 - normR.abs()) * 0.55
        ..shader = LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          colors: [
            Colors.transparent,
            lineColor.withOpacity(baseAlpha.clamp(0.02, 0.28)),
            lineColor.withOpacity((baseAlpha * 1.2).clamp(0.02, 0.34)),
            Colors.transparent,
          ],
          stops: const [0.0, 0.24, 0.76, 1.0],
        ).createShader(Rect.fromLTWH(0, baseY - 40, w, 80));

      canvas.drawPath(path, _ribbonPaint);
    }
    _ribbonPaint.shader = null;
  }

  void _drawQuantumDust(
    Canvas canvas,
    Size size,
    Color primary,
    Color secondary,
    double activity,
  ) {
    final w = size.width;
    final h = size.height;
    final drift = notifier.driftPhase;
    final wave = notifier.wavePhase;

    for (final p in particles) {
      // Seamless vertical upward wrap-around in [0, 1]
      final yNorm = (p.baseY - drift * (0.45 + p.depth * 0.9)) % 1.0;
      final wrappedY = yNorm < 0 ? yNorm + 1.0 : yNorm;

      // Gentle curl horizontal sway
      final sway = sin(wrappedY * MathConstants.tau * 1.5 + wave * 0.45 + p.seed) *
          (14.0 * p.depth);
      final px = (p.baseX * w + sway).clamp(4.0, w - 4.0);
      final py = wrappedY * h;

      // Smooth fade at top & bottom boundaries (no popping)
      final verticalFade = sin(wrappedY * pi).clamp(0.0, 1.0);
      final twinkle = 0.65 + 0.35 * sin(wave * 1.2 + p.seed * 2.0);
      final alpha = verticalFade * twinkle * (0.14 + p.depth * (0.22 + activity * 0.34));

      final color = p.isAccent ? secondary : primary;
      final radius = 0.75 + p.depth * 1.15;

      if (p.depth > 0.72 && activity > 0.35) {
        _dotPaint.color = color.withOpacity((alpha * 0.25).clamp(0.0, 0.25));
        canvas.drawCircle(Offset(px, py), radius * 2.6, _dotPaint);
      }

      _dotPaint.color = color.withOpacity(alpha.clamp(0.02, 0.72));
      canvas.drawCircle(Offset(px, py), radius, _dotPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _QuantumSpacePainter oldDelegate) => false;
}
