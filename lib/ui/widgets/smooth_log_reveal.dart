import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// A [ScrollController] whose [ScrollPosition] smoothly animates discrete
/// mouse-wheel / pointer scroll steps instead of jumping instantaneously in a
/// single frame, so the user's eye can track where items move.
class SmoothLogScrollController extends ScrollController {
  SmoothLogScrollController({
    super.initialScrollOffset,
    super.keepScrollOffset,
    super.debugLabel,
  });

  bool get isPointerScrolling {
    for (final pos in positions) {
      if (pos is _SmoothLogScrollPosition && pos.isPointerScrolling) {
        return true;
      }
    }
    return false;
  }

  bool get isPointerScrollingToTop {
    for (final pos in positions) {
      if (pos is _SmoothLogScrollPosition && pos.isPointerScrollingToTop) {
        return true;
      }
    }
    return false;
  }

  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) {
    return _SmoothLogScrollPosition(
      physics: physics,
      context: context,
      initialPixels: initialScrollOffset,
      keepScrollOffset: keepScrollOffset,
      oldPosition: oldPosition,
      debugLabel: debugLabel,
    );
  }
}

class _PointerDrivenScrollActivity extends DrivenScrollActivity {
  _PointerDrivenScrollActivity(
    super.delegate, {
    required super.from,
    required super.to,
    required super.duration,
    required super.curve,
    required super.vsync,
  });

  @override
  bool get shouldIgnorePointer => false;
}

class _SmoothLogScrollPosition extends ScrollPositionWithSingleContext {
  _SmoothLogScrollPosition({
    required super.physics,
    required super.context,
    super.initialPixels,
    super.keepScrollOffset,
    super.oldPosition,
    super.debugLabel,
  });

  double? _pointerScrollTarget;
  bool _settingPointerActivity = false;

  bool get isPointerScrolling => _pointerScrollTarget != null;

  bool get isPointerScrollingToTop =>
      _pointerScrollTarget != null && _pointerScrollTarget! <= 0.5;

  @override
  void beginActivity(ScrollActivity? newActivity) {
    if (!_settingPointerActivity) {
      _pointerScrollTarget = null;
    }
    super.beginActivity(newActivity);
  }

  @override
  void pointerScroll(double delta) {
    if (delta == 0.0) {
      goBallistic(0.0);
      return;
    }

    final double basePixels = _pointerScrollTarget ?? pixels;
    final double targetPixels = (basePixels + delta).clamp(
      minScrollExtent,
      maxScrollExtent,
    );

    if ((targetPixels - pixels).abs() < 0.5) {
      _pointerScrollTarget = null;
      goBallistic(0.0);
      return;
    }

    // Tiny high-frequency precision trackpad events can apply directly.
    if (_pointerScrollTarget == null && delta.abs() <= 4.0) {
      super.pointerScroll(delta);
      return;
    }

    _pointerScrollTarget = targetPixels;
    updateUserScrollDirection(
      -delta > 0.0 ? ScrollDirection.forward : ScrollDirection.reverse,
    );

    final distance = (targetPixels - pixels).abs();
    final durationMs = (210 + (distance * 0.35)).round().clamp(220, 380);

    final pointerActivity = _PointerDrivenScrollActivity(
      this,
      from: pixels,
      to: targetPixels,
      duration: Duration(milliseconds: durationMs),
      curve: Curves.easeOutCubic,
      vsync: context.vsync,
    );

    _settingPointerActivity = true;
    try {
      beginActivity(pointerActivity);
    } finally {
      _settingPointerActivity = false;
    }
  }
}

/// Controls auto-scroll-to-top behavior for reverse-chronological log views
/// (newest entries at offset 0, older entries below).
///
/// Automatically pauses auto-scroll when the user scrolls down past
/// [topThreshold], and resumes it when the user scrolls back to the top.
class LogAutoScrollController {
  LogAutoScrollController({
    this.topThreshold = 12.0,
    this.scrollDuration = const Duration(milliseconds: 360),
    this.scrollCurve = Curves.easeInOut,
    this.onStateChanged,
    this.onResumedAtTop,
  }) {
    scrollController.addListener(_handleScroll);
  }

  final SmoothLogScrollController scrollController = SmoothLogScrollController();
  final double topThreshold;
  final Duration scrollDuration;
  final Curve scrollCurve;
  final VoidCallback? onStateChanged;
  final VoidCallback? onResumedAtTop;

  final ValueNotifier<bool> autoScrollNotifier = ValueNotifier<bool>(true);
  bool get autoScroll => autoScrollNotifier.value;
  set autoScroll(bool value) {
    if (autoScrollNotifier.value != value) {
      autoScrollNotifier.value = value;
    }
  }

  bool _isProgrammaticScroll = false;
  bool _isUserDragging = false;
  bool _disposed = false;

  void _handleScroll() {
    if (_disposed || !scrollController.hasClients || _isProgrammaticScroll) {
      return;
    }

    final offset = scrollController.offset;
    final atTop = offset <= topThreshold;

    if (atTop && !autoScroll) {
      autoScroll = true;
      onResumedAtTop?.call();
      onStateChanged?.call();
      if (!_isUserDragging &&
          offset > 0.5 &&
          !scrollController.isPointerScrollingToTop) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!_disposed &&
              !_isUserDragging &&
              autoScroll &&
              !scrollController.isPointerScrolling) {
            scrollToTopSmoothly();
          }
        });
      }
    } else if (!atTop && autoScroll) {
      autoScroll = false;
      onStateChanged?.call();
    }
  }

  /// Clears the programmatic scroll guard when the user manually touches or
  /// drags the scrollable so an in-flight auto-scroll can be interrupted cleanly.
  void onUserDragStart() {
    _isProgrammaticScroll = false;
    _isUserDragging = true;
  }

  /// Clears the programmatic scroll guard when a mouse wheel / pointer scroll
  /// interrupts an in-flight auto-scroll, and pauses auto-scroll immediately
  /// when wheeling down past [topThreshold].
  void onUserPointerScroll({double deltaDy = 0.0}) {
    _isProgrammaticScroll = false;
    if (deltaDy > 0 &&
        autoScroll &&
        scrollController.hasClients &&
        scrollController.offset + deltaDy > topThreshold) {
      pause();
    }
  }

  /// Marks the end of an active finger/pointer drag and snaps cleanly to top
  /// if auto-scroll resumed near offset 0.
  void onUserDragEnd() {
    if (!_isUserDragging) return;
    _isUserDragging = false;
    if (_disposed || !scrollController.hasClients) return;
    if (autoScroll &&
        scrollController.offset > 0.5 &&
        scrollController.offset <= topThreshold) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_disposed && !_isUserDragging && autoScroll) {
          scrollToTopSmoothly();
        }
      });
    }
  }

  /// Smoothly animates the scroll position to the newest entries at offset 0.
  Future<void> scrollToTopSmoothly() async {
    if (_disposed ||
        !scrollController.hasClients ||
        _isUserDragging ||
        scrollController.isPointerScrolling) {
      return;
    }
    final offset = scrollController.offset;
    if (offset <= 0.5) return;

    final Duration duration;
    final Curve curve;
    if (offset <= topThreshold) {
      duration = const Duration(milliseconds: 220);
      curve = Curves.easeOutCubic;
    } else {
      final baseMs = scrollDuration.inMilliseconds;
      final scaledMs = (baseMs + (offset * 0.28)).round().clamp(baseMs, 750);
      duration = Duration(milliseconds: scaledMs);
      curve = scrollCurve;
    }

    _isProgrammaticScroll = true;
    try {
      await scrollController.animateTo(
        0.0,
        duration: duration,
        curve: curve,
      );
    } catch (_) {
      // Ignore cancellation if interrupted by user scroll or widget disposal.
    } finally {
      _isProgrammaticScroll = false;
    }
  }

  /// Resumes auto-scroll, flushes pending entries, and smoothly scrolls to top.
  void resumeAndScrollToTop() {
    _isUserDragging = false;
    autoScroll = true;
    onResumedAtTop?.call();
    onStateChanged?.call();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      scrollToTopSmoothly();
    });
  }

  /// Pauses auto-scroll without altering the current scroll offset.
  void pause() {
    if (!autoScroll) return;
    autoScroll = false;
    onStateChanged?.call();
  }

  /// Jumps directly to [offset] without firing user-scroll side effects,
  /// optionally syncing [autoScroll] to whether the landed offset is at top.
  void jumpToProgrammatic(double offset, {bool syncAutoScroll = false}) {
    if (_disposed || !scrollController.hasClients) return;
    _isProgrammaticScroll = true;
    try {
      scrollController.jumpTo(offset);
      if (syncAutoScroll) {
        final atTop = scrollController.offset <= topThreshold;
        if (atTop != autoScroll) {
          autoScroll = atTop;
          if (atTop) {
            onResumedAtTop?.call();
          }
          onStateChanged?.call();
        }
      }
    } finally {
      _isProgrammaticScroll = false;
    }
  }

  void dispose() {
    _disposed = true;
    scrollController.removeListener(_handleScroll);
    scrollController.dispose();
    autoScrollNotifier.dispose();
  }
}

/// Smoothly reveals newly prepended log rows at the top of a list once,
/// without allocating an [AnimationController] for existing rows.
class SmoothLogReveal extends StatefulWidget {
  const SmoothLogReveal({
    super.key,
    required this.animate,
    this.animateOnUpdate = false,
    this.duration = const Duration(milliseconds: 360),
    this.curve = Curves.easeInOut,
    this.onRevealStarted,
    required this.child,
  });

  final bool animate;
  final bool animateOnUpdate;
  final Duration duration;
  final Curve curve;
  final VoidCallback? onRevealStarted;
  final Widget child;

  @override
  State<SmoothLogReveal> createState() => _SmoothLogRevealState();
}

class _SmoothLogRevealState extends State<SmoothLogReveal>
    with SingleTickerProviderStateMixin {
  AnimationController? _controller;
  CurvedAnimation? _sizeAnimation;
  CurvedAnimation? _opacityAnimation;
  bool _animating = false;

  @override
  void initState() {
    super.initState();
    if (widget.animate) {
      _startReveal();
    }
  }

  @override
  void didUpdateWidget(covariant SmoothLogReveal oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.animate) {
      if (widget.animateOnUpdate && !_animating) {
        _startReveal(restart: true);
      } else {
        widget.onRevealStarted?.call();
      }
    }
  }

  void _startReveal({bool restart = false}) {
    final controller = _controller ??= AnimationController(
      vsync: this,
      duration: widget.duration,
    )..addStatusListener(_handleStatusChanged);

    _sizeAnimation ??= CurvedAnimation(
      parent: controller,
      curve: widget.curve,
    );
    _opacityAnimation ??= CurvedAnimation(
      parent: controller,
      curve: const Interval(0.10, 0.92, curve: Curves.easeOut),
    );

    _animating = true;
    // Mark as started immediately so recycling/rebuilding never replays it.
    widget.onRevealStarted?.call();
    if (restart) {
      controller.forward(from: 0.0);
    } else {
      controller.forward();
    }
  }

  void _handleStatusChanged(AnimationStatus status) {
    if (status == AnimationStatus.completed && mounted && _animating) {
      setState(() {
        _animating = false;
      });
    }
  }

  @override
  void dispose() {
    _sizeAnimation?.dispose();
    _opacityAnimation?.dispose();
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_animating || _sizeAnimation == null || _opacityAnimation == null) {
      return widget.child;
    }

    return SizeTransition(
      sizeFactor: _sizeAnimation!,
      axisAlignment: 1.0,
      child: FadeTransition(
        opacity: _opacityAnimation!,
        child: widget.child,
      ),
    );
  }
}
