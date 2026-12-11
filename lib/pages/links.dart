import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

import '../data.dart';
import '../state.dart';
import '../theme.dart';

/// A piece of text that may be tappable; when [route] is empty it's plain text (e.g. a separator).
typedef LinkPart = ({String text, String? route});

/// Each artist of a song, each with its artist page (null when it can't be opened).
List<LinkPart> artistLinks(AppState app, Track t) {
  final r = t.ref;
  if (r == null || r.artists.isEmpty) return [(text: t.artist, route: null)];
  return [
    for (final a in r.artists)
      (text: a.name, route: app.artistRouteFor(r.source, a.id)),
  ];
}

/// A song's album name, with the album page.
List<LinkPart> albumLinks(AppState app, Track t) =>
    t.album.isEmpty ? const [] : [(text: t.album, route: app.albumRouteOf(t))];

/// Joins several groups of links with [sep], separating items within a group with [inner]. Empty groups are skipped.
List<LinkPart> joinLinks(
  List<List<LinkPart>> groups, {
  String sep = '，',
  String inner = ', ',
}) {
  final out = <LinkPart>[];
  for (final g in groups.where((g) => g.isNotEmpty)) {
    if (out.isNotEmpty) out.add((text: sep, route: null));
    for (final (i, p) in g.indexed) {
      if (i > 0) out.add((text: inner, route: null));
      out.add(p);
    }
  }
  return out;
}

/// A line of text whose tappable parts each have their own hover ([hover] color + underline) and open the matching page
/// (collapsing Now Playing first if open). The whole line is one Text and ellipsizes as usual when it doesn't fit.
class LinkText extends StatefulWidget {
  const LinkText(
    this.parts, {
    super.key,
    required this.style,
    this.hover,
    this.lines = 1,
  });
  final List<LinkPart> parts;
  final TextStyle style;

  /// Hover color; [P.ink] by default.
  final Color? hover;
  final int lines;

  @override
  State<LinkText> createState() => _LinkTextState();
}

class _LinkTextState extends State<LinkText> {
  int? _hover;
  int? _pendingHover;
  ScrollPosition? _scrollPos;
  bool _listeningScroll = false;
  final _taps = <TapGestureRecognizer>[];

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextPos = Scrollable.maybeOf(context)?.position;
    if (!identical(nextPos, _scrollPos)) {
      _detachScroll();
      _scrollPos = nextPos;
      _syncScrollListener();
    }
  }

  @override
  void dispose() {
    _detachScroll();
    for (final r in _taps) {
      r.dispose();
    }
    super.dispose();
  }

  void _syncScrollListener() {
    final want =
        (_hover != null || _pendingHover != null) && _scrollPos != null;
    if (want && !_listeningScroll) {
      _listeningScroll = true;
      _scrollPos!.isScrollingNotifier.addListener(_onScrollingChanged);
    } else if (!want && _listeningScroll) {
      _detachScroll();
    }
  }

  void _detachScroll() {
    if (!_listeningScroll) return;
    _listeningScroll = false;
    _scrollPos?.isScrollingNotifier.removeListener(_onScrollingChanged);
  }

  void _onScrollingChanged() {
    if (!mounted) return;
    final scrolling = _scrollPos?.isScrollingNotifier.value ?? false;
    if (scrolling) {
      if (_hover != null) {
        _pendingHover = _hover;
        setState(() => _hover = null);
      }
    } else if (_pendingHover != null) {
      final next = _pendingHover;
      _pendingHover = null;
      if (next != _hover) setState(() => _hover = next);
    }
    _syncScrollListener();
  }

  void _onEnter(int i) {
    if (_scrollPos?.isScrollingNotifier.value ?? false) {
      _pendingHover = i;
      _syncScrollListener();
      return;
    }
    _pendingHover = null;
    if (_hover != i) setState(() => _hover = i);
    _syncScrollListener();
  }

  void _onExit(int i) {
    if (_pendingHover == i) _pendingHover = null;
    if (mounted && _hover == i) setState(() => _hover = null);
    _syncScrollListener();
  }

  TapGestureRecognizer _tap(int i, String route) {
    while (_taps.length <= i) {
      _taps.add(TapGestureRecognizer());
    }
    return _taps[i]..onTap = () => context.appRead.open(route);
  }

  @override
  Widget build(BuildContext context) {
    final hc = widget.hover ?? P.ink;
    int? hoverStart;
    int? hoverEnd;
    var cursor = 0;
    for (final (i, p) in widget.parts.indexed) {
      final len = p.text.length;
      if (_hover == i && p.route != null) {
        hoverStart = cursor;
        hoverEnd = cursor + len;
      }
      cursor += len;
    }

    return UniformUnderline(
      start: hoverStart,
      end: hoverEnd,
      color: hc,
      fontSize: widget.style.fontSize ?? 14,
      child: CjkText.rich(
        TextSpan(
          children: [
            for (final (i, p) in widget.parts.indexed)
              p.route == null
                  ? TextSpan(text: p.text)
                  : TextSpan(
                      text: p.text,
                      mouseCursor: SystemMouseCursors.click,
                      onEnter: (_) => _onEnter(i),
                      onExit: (_) => _onExit(i),
                      recognizer: _tap(i, p.route!),
                      style: _hover == i ? TextStyle(color: hc) : null,
                    ),
          ],
        ),
        style: widget.style,
        maxLines: widget.lines,
        overflow: TextOverflow.ellipsis,
        softWrap: widget.lines != 1,
      ),
    );
  }
}
