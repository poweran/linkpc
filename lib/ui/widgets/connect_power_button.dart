import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import '../../core/constants/app_colors.dart';
import '../../core/math/hyper_geometry.dart';
import '../../core/models/vpn_state.dart';

/// Precision Quantum Gateway Power Button:
/// - Zero-rebuild 60/120 FPS rendering driven by [ChangeNotifier] + [RepaintBoundary]
/// - 3-axis tilted orbital gyroscopes with per-segment 3D depth shading & data comets
/// - Precision aerospace stator ticks & corner reticle brackets
/// - Tactile anodized obsidian core with custom vector power glyph & rim lighting
class ConnectPowerButton extends StatefulWidget {
  final VpnStatus status;
  final VoidCallback onTap;
  final double size;
  final int trafficBytesPerSec;
  final int? pingMs;

  const ConnectPowerButton({
    super.key,
    required this.status,
    required this.onTap,
    this.size = 220.0,
    this.trafficBytesPerSec = 0,
    this.pingMs,
  });

  @override
  State<ConnectPowerButton> createState() => _ConnectPowerButtonState();
}

class _ConnectPowerButtonState extends State<ConnectPowerButton>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  final _ButtonAnimNotifier _notifier = _ButtonAnimNotifier();
  Duration _lastElapsed = Duration.zero;
  bool _tickerEnabled = true;

  // Continuous C¹ Phase Integrators
  final PhaseIntegrator _orbitPhase = PhaseIntegrator();
  final PhaseIntegrator _statorPhase = PhaseIntegrator();
  final PhaseIntegrator _syncPhase = PhaseIntegrator();
  final PhaseIntegrator _pulsePhase = PhaseIntegrator();
  final PhaseIntegrator _ripplePhase = PhaseIntegrator();

  // Critically Damped Smoothers
  final SmoothDamp _tiltXDamp = SmoothDamp();
  final SmoothDamp _tiltYDamp = SmoothDamp();
  final SmoothDamp _pressDamp = SmoothDamp();
  final SmoothDamp _hoverDamp = SmoothDamp();
  final SmoothDamp _connectedDamp = SmoothDamp();
  final SmoothDamp _busyDamp = SmoothDamp();
  final SmoothDamp _errorDamp = SmoothDamp();
  final SmoothDamp _trafficDamp = SmoothDamp();

  double _targetTiltX = 0.0;
  double _targetTiltY = 0.0;
  bool _isPressed = false;
  bool _isHovered = false;

  @override
  void initState() {
    super.initState();
    _connectedDamp.current = widget.status.isConnected ? 1.0 : 0.0;
    _busyDamp.current = widget.status.isBusy ? 1.0 : 0.0;
    _errorDamp.current = widget.status.isError ? 1.0 : 0.0;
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

    // Smooth status blends
    _connectedDamp.update(isConnected ? 1.0 : 0.0, 0.24, clampedDt);
    _busyDamp.update(isBusy ? 1.0 : 0.0, 0.18, clampedDt);
    _errorDamp.update(isError ? 1.0 : 0.0, 0.20, clampedDt);

    final trafficNorm = (isConnected && widget.trafficBytesPerSec > 0)
        ? (log(widget.trafficBytesPerSec + 10) / log(100000000)).clamp(0.0, 1.0)
        : 0.0;
    _trafficDamp.update(trafficNorm, 0.25, clampedDt);

    // Orbital & packet speeds
    final orbitTargetSpeed = 0.35 +
        _busyDamp.current * 1.9 +
        _connectedDamp.current * (0.45 + _trafficDamp.current * 1.85);
    _orbitPhase.update(orbitTargetSpeed, clampedDt, responsiveness: 3.5);

    final statorTargetSpeed = 0.06 +
        _busyDamp.current * 0.65 +
        _connectedDamp.current * (0.08 + _trafficDamp.current * 0.25);
    _statorPhase.update(statorTargetSpeed, clampedDt, responsiveness: 3.0);

    _syncPhase.update(isBusy ? 3.2 : 0.8, clampedDt, responsiveness: 4.0);

    double pulseFreq = 1.6;
    if (isConnected && widget.pingMs != null && widget.pingMs! > 0) {
      pulseFreq = (900.0 / (widget.pingMs!.clamp(20, 600) + 220.0)).clamp(1.2, 3.6);
    } else if (isBusy) {
      pulseFreq = 3.4;
    }
    _pulsePhase.update(pulseFreq, clampedDt, responsiveness: 2.5);

    final rippleSpeed = isConnected ? (0.42 + _trafficDamp.current * 0.35) : 0.0;
    _ripplePhase.update(rippleSpeed, clampedDt, responsiveness: 2.0);

    // Interactive springs
    _tiltXDamp.update(_targetTiltX, 0.12, clampedDt);
    _tiltYDamp.update(_targetTiltY, 0.12, clampedDt);
    _pressDamp.update(_isPressed ? 1.0 : 0.0, 0.065, clampedDt);
    _hoverDamp.update(_isHovered ? 1.0 : 0.0, 0.14, clampedDt);

    _notifier.update(
      orbitPhase: _orbitPhase.phase,
      statorPhase: _statorPhase.phase,
      syncPhase: _syncPhase.phase,
      pulsePhase: _pulsePhase.phase,
      ripplePhase: _ripplePhase.phase,
      tiltX: _tiltXDamp.current,
      tiltY: _tiltYDamp.current,
      press: _pressDamp.current,
      hover: _hoverDamp.current,
      connected: _connectedDamp.current,
      busy: _busyDamp.current,
      error: _errorDamp.current,
      traffic: _trafficDamp.current,
    );
  }

  @override
  void dispose() {
    _ticker.dispose();
    _notifier.dispose();
    super.dispose();
  }

  void _onPointerHover(PointerHoverEvent event, double totalSize) {
    _targetTiltX = ((event.localPosition.dx / totalSize) - 0.5) * 2.0;
    _targetTiltY = ((event.localPosition.dy / totalSize) - 0.5) * 2.0;
  }

  void _onPointerExit() {
    _isHovered = false;
    _targetTiltX = 0.0;
    _targetTiltY = 0.0;
  }

  String _coreLabel() {
    switch (widget.status) {
      case VpnStatus.connected:
        return 'АКТИВЕН';
      case VpnStatus.connecting:
        return 'ЗАПУСК';
      case VpnStatus.disconnecting:
        return 'СТОП';
      case VpnStatus.error:
        return 'ПОВТОР';
      case VpnStatus.disconnected:
        return 'СТАРТ';
    }
  }

  @override
  Widget build(BuildContext context) {
    final totalSize = widget.size + 44.0;
    final coreDiameter = widget.size * 0.56;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => _isHovered = true,
      onExit: (_) => _onPointerExit(),
      onHover: (e) => _onPointerHover(e, totalSize),
      child: GestureDetector(
        onTapDown: (_) => _isPressed = true,
        onTapUp: (_) {
          _isPressed = false;
          HapticFeedback.lightImpact();
          widget.onTap();
        },
        onTapCancel: () => _isPressed = false,
        behavior: HitTestBehavior.opaque,
        child: SizedBox(
          width: totalSize,
          height: totalSize,
          child: Stack(
            alignment: Alignment.center,
            children: [
              // Layer 0 & 1: Precision Aura, Stator Scale & 3D Depth-Shaded Orbital Rings
              RepaintBoundary(
                child: CustomPaint(
                  size: Size(totalSize, totalSize),
                  painter: _GatewayOrbitalPainter(
                    notifier: _notifier,
                    coreRadius: coreDiameter * 0.5,
                  ),
                ),
              ),

              // Layer 2: Anodized Obsidian Tactile Core (lightweight animated transform + custom paint)
              AnimatedBuilder(
                animation: _notifier,
                builder: (context, child) {
                  final scale = 1.0 - (_notifier.press * 0.048) + (_notifier.hover * 0.015);
                  final matrix = Matrix4.identity()
                    ..setEntry(3, 2, 0.0014)
                    ..rotateX(-_notifier.tiltY * 0.09)
                    ..rotateY(_notifier.tiltX * 0.09);

                  return Transform(
                    alignment: Alignment.center,
                    transform: matrix..scale(scale, scale, 1.0),
                    child: child,
                  );
                },
                child: SizedBox(
                  width: coreDiameter,
                  height: coreDiameter,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      // Bezel, Sapphirine Glass Rim, Subtle Reticle & Custom Power Glyph
                      RepaintBoundary(
                        child: CustomPaint(
                          size: Size(coreDiameter, coreDiameter),
                          painter: _CoreModulePainter(notifier: _notifier),
                        ),
                      ),

                      // Crisp Status Label positioned cleanly in lower core quadrant
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: coreDiameter * 0.165,
                        child: AnimatedBuilder(
                          animation: _notifier,
                          builder: (context, _) {
                            final accent = _resolveAccentColor(
                              _notifier.connected,
                              _notifier.busy,
                              _notifier.error,
                            );
                            final textColor = Color.lerp(
                              AppColors.textSecondary,
                              accent,
                              (_notifier.connected * 0.9 +
                                      _notifier.busy * 0.9 +
                                      _notifier.error * 0.9 +
                                      _notifier.hover * 0.35)
                                  .clamp(0.0, 1.0),
                            )!;

                            return Text(
                              _coreLabel(),
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: textColor,
                                fontSize: 9.5,
                                fontWeight: FontWeight.w800,
                                fontFamily: 'monospace',
                                letterSpacing: 2.0,
                              ),
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

Color _resolveAccentColor(double connected, double busy, double error) {
  var c = AppColors.deepCyan;
  c = Color.lerp(c, AppColors.cyberCyan, busy.clamp(0.0, 1.0))!;
  c = Color.lerp(c, AppColors.neonEmerald, connected.clamp(0.0, 1.0))!;
  c = Color.lerp(c, AppColors.error, error.clamp(0.0, 1.0))!;
  return c;
}

class _ButtonAnimNotifier extends ChangeNotifier {
  double orbitPhase = 0.0;
  double statorPhase = 0.0;
  double syncPhase = 0.0;
  double pulsePhase = 0.0;
  double ripplePhase = 0.0;
  double tiltX = 0.0;
  double tiltY = 0.0;
  double press = 0.0;
  double hover = 0.0;
  double connected = 0.0;
  double busy = 0.0;
  double error = 0.0;
  double traffic = 0.0;

  void update({
    required double orbitPhase,
    required double statorPhase,
    required double syncPhase,
    required double pulsePhase,
    required double ripplePhase,
    required double tiltX,
    required double tiltY,
    required double press,
    required double hover,
    required double connected,
    required double busy,
    required double error,
    required double traffic,
  }) {
    this.orbitPhase = orbitPhase;
    this.statorPhase = statorPhase;
    this.syncPhase = syncPhase;
    this.pulsePhase = pulsePhase;
    this.ripplePhase = ripplePhase;
    this.tiltX = tiltX;
    this.tiltY = tiltY;
    this.press = press;
    this.hover = hover;
    this.connected = connected;
    this.busy = busy;
    this.error = error;
    this.traffic = traffic;
    notifyListeners();
  }
}

/// Paints the volumetric aura, precision stator scale, sync arcs, and 3D depth-shaded orbits.
class _GatewayOrbitalPainter extends CustomPainter {
  final _ButtonAnimNotifier notifier;
  final double coreRadius;

  final Paint _auraPaint = Paint();
  final Paint _linePaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round;
  final Paint _dotPaint = Paint()..style = PaintingStyle.fill;

  _GatewayOrbitalPainter({
    required this.notifier,
    required this.coreRadius,
  }) : super(repaint: notifier);

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width * 0.5;
    final cy = size.height * 0.5;
    final center = Offset(cx, cy);
    final maxR = min(cx, cy);

    final connected = notifier.connected;
    final busy = notifier.busy;
    final error = notifier.error;
    final hover = notifier.hover;
    final press = notifier.press;
    final traffic = notifier.traffic;

    final accent = _resolveAccentColor(connected, busy, error);
    final secondaryAccent = connected > 0.5
        ? AppColors.cyberCyan
        : (error > 0.5 ? AppColors.warning : AppColors.skyBlue);

    final pulse = sin(notifier.pulsePhase) * 0.5 + 0.5;
    final energy = (0.16 + connected * 0.65 + busy * 0.55 + hover * 0.22 + error * 0.4).clamp(0.0, 1.0);

    // 1. Soft Volumetric Ambient Aura (strictly bounded within maxR so no edge clipping)
    final auraR = maxR * 0.98;
    _auraPaint.shader = RadialGradient(
      colors: [
        accent.withOpacity((0.12 + energy * 0.20 + pulse * 0.06).clamp(0.04, 0.42)),
        secondaryAccent.withOpacity((0.04 + connected * 0.08).clamp(0.0, 0.16)),
        Colors.transparent,
      ],
      stops: const [0.22, 0.62, 1.0],
    ).createShader(Rect.fromCircle(center: center, radius: auraR));
    canvas.drawCircle(center, auraR, _auraPaint);
    _auraPaint.shader = null;

    // 2. Outward Connection Pulse Ripples (when connected)
    if (connected > 0.05) {
      for (int rIdx = 0; rIdx < 2; rIdx++) {
        final t = (notifier.ripplePhase + rIdx * 0.5) % 1.0;
        final rippleR = coreRadius + t * (maxR * 0.94 - coreRadius);
        final fade = pow(1.0 - t, 1.8).toDouble() * connected;
        _linePaint
          ..color = accent.withOpacity((fade * 0.34).clamp(0.0, 0.4))
          ..strokeWidth = 1.2 * (1.0 - t * 0.5);
        canvas.drawCircle(center, rippleR, _linePaint);
      }
    }

    // 3. Outer Aerospace Stator Ring & Micro-Graduations
    final statorR = maxR * 0.90 - press * 2.0;
    _linePaint
      ..color = accent.withOpacity(0.14 + energy * 0.18)
      ..strokeWidth = 0.8;
    canvas.drawCircle(center, statorR, _linePaint);

    const int tickCount = 72;
    final statorRot = notifier.statorPhase;
    for (int i = 0; i < tickCount; i++) {
      final isMajor = i % 18 == 0;
      final isMedium = i % 6 == 0;
      final angle = statorRot + (i / tickCount) * MathConstants.tau;
      final cosA = cos(angle);
      final sinA = sin(angle);

      final innerOffset = isMajor ? 7.5 : (isMedium ? 4.5 : 2.2);
      final p1 = Offset(cx + cosA * (statorR - innerOffset), cy + sinA * (statorR - innerOffset));
      final p2 = Offset(cx + cosA * statorR, cy + sinA * statorR);

      _linePaint
        ..color = accent.withOpacity(
          isMajor
              ? (0.45 + energy * 0.45)
              : (isMedium ? (0.22 + energy * 0.25) : (0.08 + energy * 0.12)),
        )
        ..strokeWidth = isMajor ? 1.5 : (isMedium ? 1.0 : 0.7);
      canvas.drawLine(p1, p2, _linePaint);
    }

    // 4. Four Static Diagonal Corner Reticle Brackets (anchoring composition)
    final bracketR = maxR * 0.945;
    const sweep = 0.28;
    _linePaint
      ..color = accent.withOpacity(0.26 + energy * 0.38)
      ..strokeWidth = 1.4;
    for (int q = 0; q < 4; q++) {
      final baseAngle = (pi * 0.25) + q * (pi * 0.5);
      canvas.drawArc(
        Rect.fromCircle(center: center, radius: bracketR),
        baseAngle - sweep * 0.5,
        sweep,
        false,
        _linePaint,
      );
    }

    // 5. Synchronization Sweeping Arcs (during connecting / disconnecting)
    if (busy > 0.02) {
      final syncR = coreRadius + (statorR - coreRadius) * 0.34;
      final syncAngle = notifier.syncPhase;
      for (int a = 0; a < 2; a++) {
        final start = syncAngle + a * pi;
        final sweepPaint = Paint()
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeWidth = 2.2
          ..shader = SweepGradient(
            center: Alignment.center,
            startAngle: 0.0,
            endAngle: pi * 0.68,
            colors: [
              Colors.transparent,
              AppColors.cyberCyan.withOpacity(0.85 * busy),
            ],
            transform: GradientRotation(start),
          ).createShader(Rect.fromCircle(center: center, radius: syncR));

        canvas.drawArc(
          Rect.fromCircle(center: center, radius: syncR),
          start,
          pi * 0.68,
          false,
          sweepPaint,
        );
      }
    }

    // 6. Three 3D Tilted Orbital Gyroscopes with Per-Segment Depth Shading & Data Comets
    final orbitRadiusBase = coreRadius + (statorR - coreRadius) * 0.64;
    final tiltInfluenceX = notifier.tiltX * 0.28;
    final tiltInfluenceY = notifier.tiltY * 0.28;

    _draw3DOrbit(
      canvas: canvas,
      center: center,
      radius: orbitRadiusBase * 0.94,
      tiltX: 0.96 + tiltInfluenceY,
      tiltY: 0.32 + tiltInfluenceX,
      spin: notifier.orbitPhase * 0.65,
      cometPhase: notifier.orbitPhase * 1.15,
      primaryColor: accent,
      secondaryColor: secondaryAccent,
      energy: energy,
      showComet: connected > 0.1 || busy > 0.1,
      cometIntensity: max(connected, busy),
      trafficBoost: traffic,
    );

    _draw3DOrbit(
      canvas: canvas,
      center: center,
      radius: orbitRadiusBase * 1.0,
      tiltX: -0.88 + tiltInfluenceY,
      tiltY: 0.55 - tiltInfluenceX,
      spin: -notifier.orbitPhase * 0.48 + 1.05,
      cometPhase: -notifier.orbitPhase * 1.35 + 0.4,
      primaryColor: secondaryAccent,
      secondaryColor: accent,
      energy: energy * 0.9,
      showComet: connected > 0.1 || busy > 0.1,
      cometIntensity: max(connected, busy),
      trafficBoost: traffic,
    );

    _draw3DOrbit(
      canvas: canvas,
      center: center,
      radius: orbitRadiusBase * 0.88,
      tiltX: 0.35 - tiltInfluenceY * 0.7,
      tiltY: -1.04 + tiltInfluenceX * 0.7,
      spin: notifier.orbitPhase * 0.36 + 2.1,
      cometPhase: notifier.orbitPhase * 0.95 + 0.72,
      primaryColor: accent,
      secondaryColor: AppColors.neonViolet,
      energy: energy * 0.75,
      showComet: connected > 0.2,
      cometIntensity: connected,
      trafficBoost: traffic,
    );
  }

  void _draw3DOrbit({
    required Canvas canvas,
    required Offset center,
    required double radius,
    required double tiltX,
    required double tiltY,
    required double spin,
    required double cometPhase,
    required Color primaryColor,
    required Color secondaryColor,
    required double energy,
    required bool showComet,
    required double cometIntensity,
    required double trafficBoost,
  }) {
    const int segments = 64;
    final cosTx = cos(tiltX);
    final sinTx = sin(tiltX);
    final cosTy = cos(tiltY);
    final sinTy = sin(tiltY);

    Offset? prevPt;
    double prevZ = 0.0;

    // Precompute comet angle in [0, tau)
    final cometAngle = (cometPhase % MathConstants.tau + MathConstants.tau) % MathConstants.tau;

    for (int i = 0; i <= segments; i++) {
      final u = (i / segments) * MathConstants.tau;
      final a = u + spin;

      // Circle point on XY plane
      final x0 = cos(a);
      final y0 = sin(a);

      // Rotate around X
      final y1 = y0 * cosTx;
      final z1 = y0 * sinTx;

      // Rotate around Y
      final x2 = x0 * cosTy + z1 * sinTy;
      final z2 = -x0 * sinTy + z1 * cosTy;
      final y2 = y1;

      // Mild perspective projection
      final persp = 2.6 / (2.6 + z2 * 0.65);
      final pt = Offset(
        center.dx + x2 * radius * persp,
        center.dy + y2 * radius * persp,
      );

      if (prevPt != null) {
        final avgZ = (prevZ + z2) * 0.5;
        // z < 0 is closer to viewer (brighter), z > 0 is behind the core (dimmer)
        final depthNorm = ((1.0 - avgZ) * 0.5).clamp(0.0, 1.0);

        // Skip drawing faintest segments directly underneath the opaque center core
        final distFromCenter = (pt - center).distance;
        final behindCore = avgZ > 0.05 && distFromCenter < coreRadius * 0.92;
        if (!behindCore) {
          final alpha = (0.08 + pow(depthNorm, 1.6) * (0.28 + energy * 0.48)).clamp(0.03, 0.85);
          final width = 0.65 + depthNorm * (0.75 + energy * 0.4);
          final segColor = Color.lerp(secondaryColor, primaryColor, depthNorm)!;

          _linePaint
            ..color = segColor.withOpacity(alpha)
            ..strokeWidth = width;
          canvas.drawLine(prevPt, pt, _linePaint);

          // Comet packet tail along the geodesic
          if (showComet) {
            final angDiff = ((cometAngle - u) % MathConstants.tau + MathConstants.tau) % MathConstants.tau;
            const tailLen = 0.72;
            if (angDiff < tailLen) {
              final tailT = 1.0 - (angDiff / tailLen);
              final tailAlpha = pow(tailT, 2.0).toDouble() * cometIntensity * (0.35 + depthNorm * 0.65);
              _linePaint
                ..color = Colors.white.withOpacity((tailAlpha * 0.45).clamp(0.0, 0.7))
                ..strokeWidth = width + tailT * (1.2 + trafficBoost * 0.8);
              canvas.drawLine(prevPt, pt, _linePaint);
            }
          }
        }
      }

      prevPt = pt;
      prevZ = z2;
    }

    // Comet Head Photon Node
    if (showComet) {
      final a = cometAngle + spin;
      final x0 = cos(a);
      final y0 = sin(a);
      final y1 = y0 * cosTx;
      final z1 = y0 * sinTx;
      final x2 = x0 * cosTy + z1 * sinTy;
      final z2 = -x0 * sinTy + z1 * cosTy;
      final y2 = y1;
      final persp = 2.6 / (2.6 + z2 * 0.65);
      final headPt = Offset(center.dx + x2 * radius * persp, center.dy + y2 * radius * persp);

      final behindCore = z2 > 0.05 && (headPt - center).distance < coreRadius * 0.94;
      if (!behindCore) {
        final depthNorm = ((1.0 - z2) * 0.5).clamp(0.15, 1.0);
        final nodeAlpha = (depthNorm * cometIntensity).clamp(0.0, 1.0);
        final headRadius = 2.0 + depthNorm * 1.3 + trafficBoost * 0.7;

        _dotPaint.color = primaryColor.withOpacity(nodeAlpha * 0.4);
        canvas.drawCircle(headPt, headRadius * 2.2, _dotPaint);

        _dotPaint.color = Colors.white.withOpacity(nodeAlpha * 0.92);
        canvas.drawCircle(headPt, headRadius * 0.65, _dotPaint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _GatewayOrbitalPainter oldDelegate) => false;
}

/// Paints the anodized obsidian core, bevel rim lighting, subtle dial reticle, and vector power glyph.
class _CoreModulePainter extends CustomPainter {
  final _ButtonAnimNotifier notifier;

  final Paint _fillPaint = Paint()..style = PaintingStyle.fill;
  final Paint _strokePaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round;

  _CoreModulePainter({required this.notifier}) : super(repaint: notifier);

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width * 0.5;
    final cy = size.height * 0.5;
    final center = Offset(cx, cy);
    final radius = min(cx, cy) - 1.5;

    final connected = notifier.connected;
    final busy = notifier.busy;
    final error = notifier.error;
    final hover = notifier.hover;
    final accent = _resolveAccentColor(connected, busy, error);
    final energy = (connected * 0.9 + busy * 0.8 + error * 0.8 + hover * 0.35).clamp(0.0, 1.0);
    final pulse = sin(notifier.pulsePhase) * 0.5 + 0.5;

    // 1. Deep Drop Shadow behind physical button module
    final shadowPaint = Paint()
      ..color = const Color(0xCC000000)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 12);
    canvas.drawCircle(Offset(cx, cy + 5), radius, shadowPaint);

    // 2. Anodized Obsidian Core Surface (subtle directional shading, zero cheap plastic gloss)
    final surfaceRect = Rect.fromCircle(center: center, radius: radius);
    _fillPaint.shader = RadialGradient(
      center: Alignment(-0.22 + notifier.tiltX * 0.15, -0.28 + notifier.tiltY * 0.15),
      radius: 1.05,
      colors: [
        Color.lerp(const Color(0xFF152033), accent, 0.06 + energy * 0.16)!,
        const Color(0xFF0A101D),
        const Color(0xFF04070E),
      ],
      stops: const [0.0, 0.62, 1.0],
    ).createShader(surfaceRect);
    canvas.drawCircle(center, radius, _fillPaint);
    _fillPaint.shader = null;

    // 3. Precision Inner Concentric Hairline Dial (HUD feel)
    final dialR = radius * 0.84;
    _strokePaint
      ..color = accent.withOpacity(0.10 + energy * 0.18)
      ..strokeWidth = 0.75;
    canvas.drawCircle(center, dialR, _strokePaint);

    // 4 Cardinal Micro-Ticks inside the dial
    for (int i = 0; i < 4; i++) {
      final a = i * (pi * 0.5);
      final p1 = Offset(cx + cos(a) * (dialR - 3.5), cy + sin(a) * (dialR - 3.5));
      final p2 = Offset(cx + cos(a) * dialR, cy + sin(a) * dialR);
      _strokePaint
        ..color = accent.withOpacity(0.22 + energy * 0.35)
        ..strokeWidth = 1.0;
      canvas.drawLine(p1, p2, _strokePaint);
    }

    // 4. Machined Metallic Bevel Rim (directional specular gradient around circumference)
    _strokePaint
      ..strokeWidth = 1.6 + connected * 0.4
      ..shader = LinearGradient(
        begin: Alignment(-0.8 - notifier.tiltX * 0.3, -0.8 - notifier.tiltY * 0.3),
        end: const Alignment(0.85, 0.85),
        colors: [
          Color.lerp(Colors.white.withOpacity(0.32), accent, 0.55 + energy * 0.35)!,
          accent.withOpacity(0.25 + energy * 0.45),
          const Color(0xFF0A101D),
        ],
        stops: const [0.0, 0.45, 1.0],
      ).createShader(surfaceRect);
    canvas.drawCircle(center, radius, _strokePaint);
    _strokePaint.shader = null;

    // 5. Custom Precision Vector Power Glyph (positioned slightly above center for balanced text)
    final glyphCenter = Offset(cx, cy - radius * 0.14);
    final glyphR = radius * 0.30;
    final glyphColor = Color.lerp(
      AppColors.textSecondary,
      accent,
      (connected * 0.95 + busy * 0.95 + error * 0.95 + hover * 0.5).clamp(0.0, 1.0),
    )!;

    // Subtle glow behind power glyph when active or hovered
    if (energy > 0.15) {
      final glowAlpha = (0.18 + energy * 0.35 + pulse * 0.12).clamp(0.0, 0.65);
      final glyphGlowPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeWidth = 5.5
        ..color = accent.withOpacity(glowAlpha)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6);
      _drawPowerSymbol(canvas, glyphCenter, glyphR, glyphGlowPaint);
    }

    _strokePaint
      ..color = glyphColor
      ..strokeWidth = 2.6;
    _drawPowerSymbol(canvas, glyphCenter, glyphR, _strokePaint);
  }

  void _drawPowerSymbol(Canvas canvas, Offset c, double r, Paint paint) {
    // Open top arc (~284 degrees, gap centered at -pi/2)
    const gapHalfAngle = 0.54; // ~31 degrees each side
    const startAngle = -pi * 0.5 + gapHalfAngle;
    const sweepAngle = MathConstants.tau - (gapHalfAngle * 2.0);
    canvas.drawArc(
      Rect.fromCircle(center: c, radius: r),
      startAngle,
      sweepAngle,
      false,
      paint,
    );

    // Crisp vertical power stem
    canvas.drawLine(
      Offset(c.dx, c.dy - r * 1.08),
      Offset(c.dx, c.dy - r * 0.08),
      paint,
    );
  }

  @override
  bool shouldRepaint(covariant _CoreModulePainter oldDelegate) => false;
}
