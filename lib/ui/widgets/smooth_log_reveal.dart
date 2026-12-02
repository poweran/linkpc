import 'package:flutter/material.dart';

/// Controls auto-scroll-to-top behavior for reverse-chronological log views
/// (newest entries at offset 0, older entries below).
///
/// Automatically pauses auto-scroll when the user scrolls down past
/// [topThreshold], and resumes it when the user scrolls back to the top.
class LogAutoScrollController {
  LogAutoScrollController({
    this.topThreshold = 12.0,
    this.scrollDuration = const Duration(milliseconds: 280),
    this.scrollCurve = Curves.easeOutCubic,
    this.onStateChanged,
    this.onResumedAtTop,
  }) {
    scrollController.addListener(_handleScroll);
  }

  final ScrollController scrollController = ScrollController();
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
      if (!_isUserDragging && offset > 0.5) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          scrollToTopSmoothly();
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
  /// interrupts an in-flight auto-scroll.
  void onUserPointerScroll() {
    _isProgrammaticScroll = false;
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
    if (_disposed || !scrollController.hasClients || _isUserDragging) return;
    if (scrollController.offset <= 0.5) return;

    _isProgrammaticScroll = true;
    try {
      await scrollController.animateTo(
        0.0,
        duration: scrollDuration,
        curve: scrollCurve,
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
    this.onRevealStarted,
    required this.child,
  });

  final bool animate;
  final VoidCallback? onRevealStarted;
  final Widget child;

  @override
  State<SmoothLogReveal> createState() => _SmoothLogRevealState();
}

class _SmoothLogRevealState extends State<SmoothLogReveal>
    with SingleTickerProviderStateMixin {
  AnimationController? _controller;
  Animation<double>? _animation;

  @override
  void initState() {
    super.initState();
    if (widget.animate) {
      final controller = AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 240),
      );
      _controller = controller;
      _animation = CurvedAnimation(
        parent: controller,
        curve: Curves.easeOutCubic,
      );
      // Mark as started immediately so recycling/rebuilding never replays it.
      widget.onRevealStarted?.call();
      controller.forward();
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final animation = _animation;
    if (animation == null) {
      return widget.child;
    }

    return SizeTransition(
      sizeFactor: animation,
      axisAlignment: 1.0,
      child: FadeTransition(
        opacity: animation,
        child: widget.child,
      ),
    );
  }
}
