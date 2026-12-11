// Soft gradient fade at the scrollable edges of a list or scroll view.
//
// When the scrollable sits over a known opaque background (via [fadeColor] or
// an ancestor [ScrollFadeSurface]), paints thin edge-only gradient overlays in a
// foreground CustomPainter — zero saveLayer, zero offscreen texture allocation,
// and zero widget rebuilds while scrolling. When the background is non-solid
// (e.g. a cover wash gradient, blurred artwork, or custom skin shell template),
// falls back to ShaderMask(BlendMode.dstIn) so it blends without seams.

import 'dart:math' as math;

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// Declares the solid background color underneath descendant [ScrollEdgeFade]
/// widgets so they can paint cheap edge overlays instead of full-viewport
/// `ShaderMask` (`saveLayer`) passes.
///
/// Pass `color: null` when the background is non-solid (gradient, blurred
/// cover, or custom appearance shell template) to force the alpha-mask path.
class ScrollFadeSurface extends InheritedWidget {
  const ScrollFadeSurface({
    super.key,
    required this.color,
    required super.child,
  });

  final Color? color;

  static Color? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ScrollFadeSurface>()?.color;

  @override
  bool updateShouldNotify(ScrollFadeSurface oldWidget) =>
      oldWidget.color != color;
}

/// Wraps a scrollable widget and fades its start and/or end edges whenever
/// there is scrollable content overflowing past that edge.
///
/// Set [fadeStart] or [fadeEnd] to `false` on any edge that sits flush against
/// a divider or border so the divider remains the visual boundary.
class ScrollEdgeFade extends StatefulWidget {
  const ScrollEdgeFade({
    super.key,
    required this.child,
    this.axis = Axis.vertical,
    this.fadeStart = true,
    this.fadeEnd = true,
    this.fadeSize = 24,
    this.fadeColor,
  });

  final Widget child;
  final Axis axis;

  /// Whether the leading edge (top for vertical, left for horizontal) fades
  /// when scrolled past the start.
  final bool fadeStart;

  /// Whether the trailing edge (bottom for vertical, right for horizontal)
  /// fades when more content lies beyond the viewport.
  final bool fadeEnd;

  /// Maximum width/height of the fade gradient in logical pixels.
  final double fadeSize;

  /// Optional explicit solid background color to paint edge overlays with.
  /// When omitted, inherits from the nearest [ScrollFadeSurface] (falling back
  /// to `ShaderMask` when none is set or the color is not opaque).
  final Color? fadeColor;

  static const _opaque = Color(0xFFFFFFFF);

  /// Computes normalized edge fade strengths in `[0.0, 1.0]` from scroll metrics.
  static ({double start, double end}) computeEdges({
    required double extentBefore,
    required double extentAfter,
    required double fadeSize,
    required bool fadeStart,
    required bool fadeEnd,
  }) {
    if (fadeSize <= 0) return (start: 0.0, end: 0.0);
    final start = fadeStart ? (extentBefore / fadeSize).clamp(0.0, 1.0) : 0.0;
    final end = fadeEnd ? (extentAfter / fadeSize).clamp(0.0, 1.0) : 0.0;
    return (start: start, end: end);
  }

  /// Builds the `dstIn` alpha mask gradient for the given [bounds] and edge strengths.
  static LinearGradient buildGradient({
    required Axis axis,
    required Rect bounds,
    required double fadeSize,
    required double start,
    required double end,
  }) {
    final length = axis == Axis.vertical ? bounds.height : bounds.width;
    if (length <= 0 || fadeSize <= 0 || (start <= 0 && end <= 0)) {
      return const LinearGradient(colors: [_opaque, _opaque]);
    }
    final maxFade = math.min(fadeSize, length / 2);
    final startStop = (maxFade / length).clamp(0.0, 0.5);
    final endStop = (1.0 - maxFade / length).clamp(0.5, 1.0);
    final startAlpha = ((1.0 - start.clamp(0.0, 1.0)) * 255).round();
    final endAlpha = ((1.0 - end.clamp(0.0, 1.0)) * 255).round();
    return LinearGradient(
      begin: axis == Axis.vertical ? Alignment.topCenter : Alignment.centerLeft,
      end: axis == Axis.vertical
          ? Alignment.bottomCenter
          : Alignment.centerRight,
      colors: [
        Color.fromARGB(startAlpha, 255, 255, 255),
        _opaque,
        _opaque,
        Color.fromARGB(endAlpha, 255, 255, 255),
      ],
      stops: [0.0, startStop, endStop, 1.0],
    );
  }

  @override
  State<ScrollEdgeFade> createState() => ScrollEdgeFadeState();
}

/// State for [ScrollEdgeFade], exposed for widget tests to inspect active edge strengths.
class ScrollEdgeFadeState extends State<ScrollEdgeFade> {
  final _edges = ValueNotifier<({double start, double end})>((
    start: 0.0,
    end: 0.0,
  ));
  final _childKey = GlobalKey();
  double _lastBefore = 0.0;
  double _lastAfter = 0.0;
  ({double start, double end}) _pending = (start: 0.0, end: 0.0);
  bool _scheduled = false;

  /// Current effective fade strengths after applying [ScrollEdgeFade.fadeStart]
  /// and [ScrollEdgeFade.fadeEnd].
  ({double start, double end}) get effectiveEdges => (
    start: widget.fadeStart ? _edges.value.start : 0.0,
    end: widget.fadeEnd ? _edges.value.end : 0.0,
  );

  @override
  void didUpdateWidget(ScrollEdgeFade oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.fadeStart != widget.fadeStart ||
        oldWidget.fadeEnd != widget.fadeEnd ||
        oldWidget.fadeSize != widget.fadeSize ||
        oldWidget.axis != widget.axis) {
      _recompute();
    }
  }

  @override
  void dispose() {
    _edges.dispose();
    super.dispose();
  }

  static bool _same(
    ({double start, double end}) a,
    ({double start, double end}) b,
  ) {
    bool eq(double x, double y) =>
        x == y || (x > 0 && x < 1 && y > 0 && y < 1 && (x - y).abs() < 0.005);
    return eq(a.start, b.start) && eq(a.end, b.end);
  }

  void _applyMetrics(ScrollMetrics metrics) {
    if (!metrics.hasContentDimensions) return;
    _lastBefore = metrics.extentBefore;
    _lastAfter = metrics.extentAfter;
    _recompute();
  }

  void _recompute() {
    final next = ScrollEdgeFade.computeEdges(
      extentBefore: _lastBefore,
      extentAfter: _lastAfter,
      fadeSize: widget.fadeSize,
      fadeStart: widget.fadeStart,
      fadeEnd: widget.fadeEnd,
    );
    if (_same(_scheduled ? _pending : _edges.value, next)) return;
    _pending = next;
    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase == SchedulerPhase.persistentCallbacks) {
      if (!_scheduled) {
        _scheduled = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _scheduled = false;
          if (mounted && !_same(_edges.value, _pending)) {
            _edges.value = _pending;
          }
        });
      }
    } else {
      _edges.value = next;
    }
  }

  @override
  Widget build(BuildContext context) {
    final resolvedColor =
        widget.fadeColor ?? ScrollFadeSurface.maybeOf(context);
    final useOverlay = resolvedColor != null && resolvedColor.a == 1.0;

    final Widget body;
    if (useOverlay) {
      // Fast path: paint thin start/end gradient strips in a foreground
      // painter driven directly by `_edges` — no saveLayer and no widget
      // rebuilds during scrolling.
      body = CustomPaint(
        foregroundPainter: _ScrollEdgeOverlayPainter(
          edges: _edges,
          axis: widget.axis,
          fadeSize: widget.fadeSize,
          fadeStart: widget.fadeStart,
          fadeEnd: widget.fadeEnd,
          color: resolvedColor,
        ),
        child: KeyedSubtree(key: _childKey, child: widget.child),
      );
    } else {
      body = ValueListenableBuilder<({double start, double end})>(
        valueListenable: _edges,
        child: widget.child,
        builder: (_, edges, child) {
          final start = widget.fadeStart ? edges.start : 0.0;
          final end = widget.fadeEnd ? edges.end : 0.0;
          final keyedChild = KeyedSubtree(key: _childKey, child: child!);
          if (start <= 0 && end <= 0) return keyedChild;
          return ShaderMask(
            blendMode: BlendMode.dstIn,
            shaderCallback: (bounds) => ScrollEdgeFade.buildGradient(
              axis: widget.axis,
              bounds: bounds,
              fadeSize: widget.fadeSize,
              start: start,
              end: end,
            ).createShader(bounds),
            child: keyedChild,
          );
        },
      );
    }

    return NotificationListener<ScrollNotification>(
      onNotification: (n) {
        if (n.depth == 0 && n.metrics.axis == widget.axis) {
          _applyMetrics(n.metrics);
        }
        return false;
      },
      child: NotificationListener<ScrollMetricsNotification>(
        onNotification: (n) {
          if (n.depth == 0 && n.metrics.axis == widget.axis) {
            _applyMetrics(n.metrics);
          }
          return false;
        },
        child: body,
      ),
    );
  }
}

class _ScrollEdgeOverlayPainter extends CustomPainter {
  _ScrollEdgeOverlayPainter({
    required this.edges,
    required this.axis,
    required this.fadeSize,
    required this.fadeStart,
    required this.fadeEnd,
    required this.color,
  }) : super(repaint: edges);

  final ValueNotifier<({double start, double end})> edges;
  final Axis axis;
  final double fadeSize;
  final bool fadeStart;
  final bool fadeEnd;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final v = edges.value;
    final start = fadeStart ? v.start.clamp(0.0, 1.0) : 0.0;
    final end = fadeEnd ? v.end.clamp(0.0, 1.0) : 0.0;
    if (start <= 0 && end <= 0) return;
    final vertical = axis == Axis.vertical;
    final length = vertical ? size.height : size.width;
    if (length <= 0 || fadeSize <= 0) return;
    final maxFade = math.min(fadeSize, length / 2);
    final transparent = color.withValues(alpha: 0.0);

    if (start > 0) {
      final rect = vertical
          ? Rect.fromLTWH(0, 0, size.width, maxFade)
          : Rect.fromLTWH(0, 0, maxFade, size.height);
      final gradient = LinearGradient(
        begin: vertical ? Alignment.topCenter : Alignment.centerLeft,
        end: vertical ? Alignment.bottomCenter : Alignment.centerRight,
        colors: [
          color.withValues(alpha: start),
          transparent,
        ],
      );
      canvas.drawRect(rect, Paint()..shader = gradient.createShader(rect));
    }

    if (end > 0) {
      final rect = vertical
          ? Rect.fromLTWH(0, size.height - maxFade, size.width, maxFade)
          : Rect.fromLTWH(size.width - maxFade, 0, maxFade, size.height);
      final gradient = LinearGradient(
        begin: vertical ? Alignment.topCenter : Alignment.centerLeft,
        end: vertical ? Alignment.bottomCenter : Alignment.centerRight,
        colors: [
          transparent,
          color.withValues(alpha: end),
        ],
      );
      canvas.drawRect(rect, Paint()..shader = gradient.createShader(rect));
    }
  }

  @override
  bool shouldRepaint(_ScrollEdgeOverlayPainter old) =>
      old.axis != axis ||
      old.fadeSize != fadeSize ||
      old.fadeStart != fadeStart ||
      old.fadeEnd != fadeEnd ||
      old.color != color ||
      !identical(old.edges, edges);
}
