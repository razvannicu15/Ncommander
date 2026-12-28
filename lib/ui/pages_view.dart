// Documents drawn by the engine: pages one under another, sharp at any zoom.
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/format.dart';
import '../core/i18n.dart';
import '../services/engine.dart';
import 'desk.dart';
import 'viewer.dart' show StageController;

class PagesView extends StatefulWidget {
  const PagesView({super.key, required this.path, required this.stage, required this.onFail});
  final String path;
  final StageController stage;

  /// The engine can't read this file (password, damage): show it another way.
  final VoidCallback onFail;

  @override
  State<PagesView> createState() => _PagesViewState();
}

class _Page {
  ui.Image? image;
  double width = 0; // px it was drawn at
  bool failed = false, old = false;
}

class _PagesViewState extends State<PagesView> {
  static const _gap = 14.0;
  EngineDoc? _doc;
  final _pages = <int, _Page>{};
  final _down = ScrollController(), _across = ScrollController();
  final _focus = FocusNode();
  bool _opening = false, _drawing = false;
  int _sheet = 0;
  Size _view = Size.zero;
  double _scale = 1, _dpr = 1;
  Timer? _soon;

  String get _ext => extOf(widget.path);
  bool get _sheets => _doc!.sheets.isNotEmpty || const {'xlsx', 'xlsm', 'xltx', 'xltm', 'xlsb', 'xls', 'xlt', 'ods'}.contains(_ext);
  bool get _slides => const {'pptx', 'pptm', 'ppsx', 'ppsm', 'potx', 'potm', 'ppt', 'pps', 'pot', 'odp', 'vsd', 'vsdx', 'cdr', 'cdt'}.contains(_ext);

  @override
  void initState() {
    super.initState();
    widget.stage.addListener(_zoomed);
    _down.addListener(_draw);
  }

  @override
  void dispose() {
    widget.stage.removeListener(_zoomed);
    _soon?.cancel();
    _doc?.close();
    for (final p in _pages.values) {
      p.image?.dispose();
    }
    _down.dispose();
    _across.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _open(Size view) async {
    _opening = true;
    EngineDoc? d;
    try {
      d = await EngineDoc.open(widget.path, viewW: math.max(480, view.width - 40) * 0.75, viewH: math.max(320, view.height - 80) * 0.75);
    } catch (_) {}
    if (!mounted) {
      d?.close();
      return;
    }
    if (d == null) {
      widget.onFail();
      return;
    }
    setState(() => _doc = d);
    _facts();
    _draw();
  }

  void _facts() {
    final d = _doc!;
    ViewerHost.maybeOf(context)?.addFacts({
      if (d.sheets.isNotEmpty) tr('Foi', 'Sheets'): '${d.sheets.length}' else if (!_sheets) (_slides && !const {'vsd', 'vsdx', 'cdr', 'cdt'}.contains(_ext) ? tr('Slide-uri', 'Slides') : tr('Pagini', 'Pages')): '${d.pages}',
    });
  }

  // ------------------------------------------------------------- layout

  /// Pages of the open worksheet, or all of them.
  int get _from => _doc!.sheets.isEmpty ? 0 : _doc!.sheets[_sheet].$2;
  int get _to => _doc!.sheets.isEmpty || _sheet + 1 >= _doc!.sheets.length ? _doc!.pages : _doc!.sheets[_sheet + 1].$2;

  /// Size in points; pages not measured yet are taken to be like the first.
  (double, double) _size(int page) {
    final z = _doc!.sizes;
    if (page < z.length && z[page] != null) return z[page]!;
    for (var i = _from; i < math.min(_to, z.length); i++) {
      if (z[i] != null) return z[i]!;
    }
    return _sheets ? (_view.width * 0.75, _view.height * 0.75) : (595, 842);
  }

  /// Screen size at the current zoom (100% = the size on paper).
  Size _on(int page) {
    final (w, h) = _size(page);
    return Size(w * 4 / 3 * _scale, h * 4 / 3 * _scale);
  }

  double _fit() {
    final (w, h) = _size(_from);
    final across = (_view.width - 32) / (w * 4 / 3);
    if (_slides) return math.min(across, (_view.height - 2 * _gap) / (h * 4 / 3)).clamp(0.05, 4.0);
    return across.clamp(0.05, _sheets ? 1.0 : 1.35);
  }

  void _zoomed() {
    if (_doc == null || !mounted) return;
    final before = _scale, now = widget.stage.zoom ?? _fit();
    if ((before - now).abs() < 1e-6) return;
    final at = _down.hasClients ? _down.offset + _view.height / 2 : 0.0;
    final wide = _across.hasClients ? _across.position.maxScrollExtent + _view.width : 0.0;
    final side = wide > 0 ? (_across.offset + _view.width / 2) / wide : 0.5;
    setState(() => _scale = now);
    // The middle of the window stays where it was.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_down.hasClients) return;
      _down.jumpTo((at * now / before - _view.height / 2).clamp(0.0, _down.position.maxScrollExtent));
      if (_across.hasClients) {
        final most = _across.position.maxScrollExtent;
        _across.jumpTo((side * (most + _view.width) - _view.width / 2).clamp(0.0, most));
      }
      _later();
    });
  }

  void _later() {
    _soon?.cancel();
    _soon = Timer(const Duration(milliseconds: 90), _draw);
  }

  // ------------------------------------------------------------ drawing

  (int, int) _visible() {
    var y = _gap;
    final top = _down.hasClients ? _down.offset : 0.0, bottom = top + _view.height;
    int? first;
    var last = _from;
    for (var i = _from; i < _to; i++) {
      final h = _on(i).height;
      if (y + h >= top) {
        first ??= i;
        last = i;
      }
      y += h + _gap;
      if (y > bottom) break;
    }
    return (first ?? _from, last);
  }

  /// One page at a time: those on screen first, then the next and the previous.
  Future<void> _draw() async {
    if (_drawing || _doc == null || !mounted || _view.isEmpty) return;
    _drawing = true;
    var finished = _finished;
    try {
      while (mounted) {
        final (a, b) = _visible();
        final near = [for (var i = a; i <= b; i++) i, if (b + 1 < _to) b + 1, if (a > _from) a - 1];
        int? next;
        for (final i in near) {
          final p = _pages[i];
          if (p == null || p.old || (!p.failed && (p.width - _pixels(i)).abs() > 1)) {
            next = i;
            break;
          }
        }
        if (next == null) {
          if (finished) break;
          finished = _finished = true;
          await _finish();
          continue;
        }
        final want = _pixels(next), page = next, d = _doc!;
        final (w, h) = _size(page);
        // Sheets only learn their height by being drawn.
        final r = await d.render(page, want.round(), math.max(1, _sheets ? 8000 : (want * h / w).ceil() + 2));
        ui.Image? img;
        if (r != null) {
          final c = Completer<ui.Image>();
          ui.decodeImageFromPixels(r.px.bgra, r.px.w, r.px.h, ui.PixelFormat.bgra8888, c.complete);
          img = await c.future;
        }
        if (!mounted) {
          img?.dispose();
          return;
        }
        setState(() {
          final p = _pages.putIfAbsent(page, _Page.new);
          if (img != null) {
            p.image?.dispose();
            p.image = img;
            while (d.sizes.length <= page) {
              d.sizes.add(null);
            }
            d.sizes[page] ??= (r!.points, r.points * r.px.h / r.px.w);
          }
          p
            ..width = want
            ..failed = img == null
            ..old = false;
          _pages.removeWhere((i, p) {
            if ((i - page).abs() <= 5) return false;
            p.image?.dispose();
            return true;
          });
        });
        // Lets the new sizes reach the layout.
        await WidgetsBinding.instance.endOfFrame;
      }
    } finally {
      _drawing = false;
    }
  }

  bool _finished = false;

  /// Reads the rest of a long document once its beginning is on screen.
  Future<void> _finish() async {
    final d = _doc!;
    final had = d.pages, sizes = d.sizes;
    await d.finish();
    if (!mounted) return;
    setState(() {
      for (var i = 0; i < math.min(sizes.length, d.sizes.length); i++) {
        d.sizes[i] ??= sizes[i];
      }
      if (d.pages != had) {
        // "Page 1 of 12" is only right now.
        for (final p in _pages.values) {
          p.old = true;
        }
      }
    });
    _facts();
  }

  /// Pixels across for page [i]: as many as the screen shows, within reason.
  double _pixels(int i) {
    final s = _on(i);
    final most = math.min(6000.0, 7000 * s.width / math.max(1, s.height));
    return (s.width * _dpr).clamp(16.0, math.max(16.0, most)).roundToDouble();
  }

  // ------------------------------------------------------------ control

  void _pick(int sheet) {
    if (sheet < 0 || sheet >= _doc!.sheets.length) return;
    setState(() => _sheet = sheet);
    if (_down.hasClients) _down.jumpTo(0);
    if (_across.hasClients) _across.jumpTo(0);
    WidgetsBinding.instance.addPostFrameCallback((_) => _draw());
  }

  void _by(double d) {
    if (!_down.hasClients) return;
    _down.animateTo((_down.offset + d).clamp(0.0, _down.position.maxScrollExtent), duration: const Duration(milliseconds: 110), curve: Curves.easeOut);
  }

  KeyEventResult _key(FocusNode _, KeyEvent e) {
    if (e is KeyUpEvent) return KeyEventResult.ignored;
    final k = e.logicalKey;
    final ctrl = HardwareKeyboard.instance.isControlPressed;
    if (ctrl && (k == LogicalKeyboardKey.pageDown || k == LogicalKeyboardKey.pageUp)) {
      _pick(_sheet + (k == LogicalKeyboardKey.pageDown ? 1 : -1));
    } else if (k == LogicalKeyboardKey.arrowDown) {
      _by(70);
    } else if (k == LogicalKeyboardKey.arrowUp) {
      _by(-70);
    } else if (k == LogicalKeyboardKey.pageDown || k == LogicalKeyboardKey.space) {
      _by(_slides ? _on(_visible().$1).height + _gap : _view.height * 0.9);
    } else if (k == LogicalKeyboardKey.pageUp) {
      _by(-(_slides ? _on(_visible().$1).height + _gap : _view.height * 0.9));
    } else if (k == LogicalKeyboardKey.home) {
      if (_down.hasClients) _down.jumpTo(0);
    } else if (k == LogicalKeyboardKey.end) {
      if (_down.hasClients) _down.jumpTo(_down.position.maxScrollExtent);
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  // -------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    _dpr = MediaQuery.devicePixelRatioOf(context);
    return Focus(
      focusNode: _focus,
      autofocus: ViewerHost.maybeOf(context)?.quiet == false,
      onKeyEvent: _key,
      child: ColoredBox(
        color: cs.surfaceContainerHigh,
        child: Column(children: [
          Expanded(
            child: LayoutBuilder(builder: (context, box) {
              final resized = _view != box.biggest;
              _view = box.biggest;
              if (_doc == null) {
                if (!_opening && !_view.isEmpty) _open(_view);
                return const _Slow();
              }
              final fit = _fit();
              widget.stage.fitted(fit);
              _scale = widget.stage.zoom ?? fit;
              if (resized) _later();
              return _list(cs);
            }),
          ),
          if ((_doc?.sheets.length ?? 0) > 1) _tabs(cs),
        ]),
      ),
    );
  }

  Widget _list(ColorScheme cs) {
    var widest = 0.0;
    for (var i = _from; i < _to; i++) {
      widest = math.max(widest, _on(i).width);
      if (i - _from > 400) break; // long documents keep one width
    }
    final width = math.max(_view.width, widest + 32);
    return Listener(
      onPointerDown: (_) => _focus.requestFocus(),
      onPointerSignal: (s) {
        if (s is PointerScrollEvent && HardwareKeyboard.instance.isControlPressed) {
          GestureBinding.instance.pointerSignalResolver.register(s, (_) => widget.stage.zoomBy(s.scrollDelta.dy > 0 ? 1 / 1.15 : 1.15));
        }
      },
      child: Stack(children: [
        GestureDetector(
          supportedDevices: const {PointerDeviceKind.mouse},
          onPanUpdate: (d) {
            for (final (c, by) in [(_down, d.delta.dy), (_across, d.delta.dx)]) {
              if (c.hasClients) c.jumpTo((c.offset - by).clamp(0.0, c.position.maxScrollExtent));
            }
          },
          child: Scrollbar(
          controller: _across,
          child: SingleChildScrollView(
            controller: _across,
            scrollDirection: Axis.horizontal,
            physics: const ClampingScrollPhysics(),
            child: SizedBox(
              width: width,
              child: ScrollConfiguration(
                behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
                child: ListView.builder(
                  controller: _down,
                  padding: const EdgeInsets.symmetric(vertical: _gap / 2),
                  itemCount: _to - _from,
                  itemExtentBuilder: (i, _) => i < 0 || i >= _to - _from ? null : _on(_from + i).height + _gap,
                  itemBuilder: (_, i) => _page(_from + i),
                ),
              ),
            ),
          ),
        )),
        if (!_sheets && _to > 1)
          Positioned(
            right: 16,
            bottom: 14,
            child: ListenableBuilder(
              listenable: _down,
              builder: (_, __) => IgnorePointer(
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
                  decoration: BoxDecoration(color: cs.inverseSurface.withValues(alpha: 0.82), borderRadius: BorderRadius.circular(20)),
                  child: Text('${_middle() + 1} / ${_doc!.pages}',
                      style: TextStyle(fontSize: 12.2, fontWeight: FontWeight.w600, color: cs.onInverseSurface, fontFeatures: const [FontFeature.tabularFigures()])),
                ),
              ),
            ),
          ),
        Positioned(
          right: 0,
          top: 0,
          bottom: 0,
          width: 12,
          child: _Bar(controller: _down, color: cs.onSurfaceVariant),
        ),
      ]),
    );
  }

  /// The page in the middle of the window.
  int _middle() {
    final at = (_down.hasClients ? _down.offset : 0) + _view.height / 2;
    var y = _gap / 2;
    for (var i = _from; i < _to; i++) {
      y += _on(i).height + _gap;
      if (y > at) return i;
    }
    return math.max(_from, _to - 1);
  }

  Widget _page(int i) {
    final s = _on(i), p = _pages[i];
    return Center(
      child: Container(
        width: s.width,
        height: s.height,
        decoration: const BoxDecoration(color: Colors.white, boxShadow: [BoxShadow(color: Color(0x26000000), blurRadius: 8, offset: Offset(0, 2))]),
        child: p?.image != null
            ? RawImage(image: p!.image, fit: BoxFit.fill, filterQuality: FilterQuality.medium)
            : p?.failed == true
                ? Center(child: Text(tr('Pagina nu a putut fi desenată', 'This page couldn\'t be drawn'), style: const TextStyle(color: Color(0xFF6B7686))))
                : null,
      ),
    );
  }

  Widget _tabs(ColorScheme cs) => Container(
        height: 38,
        decoration: BoxDecoration(color: cs.surface, border: Border(top: BorderSide(color: cs.outlineVariant, width: 0.8))),
        child: ListView.builder(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          itemCount: _doc!.sheets.length,
          itemBuilder: (_, i) => Padding(
            padding: const EdgeInsets.only(right: 4),
            child: Material(
              color: i == _sheet ? cs.primaryContainer : Colors.transparent,
              borderRadius: BorderRadius.circular(8),
              child: InkWell(
                canRequestFocus: false,
                borderRadius: BorderRadius.circular(8),
                onTap: () => _pick(i),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 13),
                  child: Center(
                    child: Text(_doc!.sheets[i].$1,
                        style: TextStyle(
                            fontSize: 12.8,
                            fontWeight: i == _sheet ? FontWeight.w700 : FontWeight.w500,
                            color: i == _sheet ? cs.onPrimaryContainer : cs.onSurfaceVariant)),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
}

/// Vertical scrollbar at the window's edge, not at the (wider) page's edge.
class _Bar extends StatelessWidget {
  const _Bar({required this.controller, required this.color});
  final ScrollController controller;
  final Color color;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: controller,
        builder: (context, _) {
          if (!controller.hasClients || !controller.position.hasContentDimensions) return const SizedBox();
          final p = controller.position;
          if (p.maxScrollExtent <= 0) return const SizedBox();
          return LayoutBuilder(builder: (context, box) {
            final tall = box.maxHeight;
            final h = math.max(36.0, tall * p.viewportDimension / (p.maxScrollExtent + p.viewportDimension));
            final k = p.maxScrollExtent / (tall - h);
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onVerticalDragUpdate: (d) => controller.jumpTo((controller.offset + d.delta.dy * k).clamp(0.0, p.maxScrollExtent)),
              onTapDown: (d) => controller.jumpTo(((d.localPosition.dy - h / 2) * k).clamp(0.0, p.maxScrollExtent)),
              child: Stack(children: [
                Positioned(
                  top: controller.offset.clamp(0.0, p.maxScrollExtent) / k,
                  right: 3,
                  width: 6,
                  height: h,
                  child: DecoratedBox(decoration: BoxDecoration(color: color.withValues(alpha: 0.45), borderRadius: BorderRadius.circular(3))),
                ),
              ]),
            );
          });
        },
      );
}

/// Nothing for a moment, then a spinner: most files open before it shows.
class _Slow extends StatefulWidget {
  const _Slow();
  @override
  State<_Slow> createState() => _SlowState();
}

class _SlowState extends State<_Slow> {
  bool _show = false;
  late final Timer _t = Timer(const Duration(milliseconds: 350), () => setState(() => _show = true));

  @override
  void initState() {
    super.initState();
    _t;
  }

  @override
  void dispose() {
    _t.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _show ? const Center(child: CircularProgressIndicator(strokeWidth: 2.5)) : const SizedBox.expand();
}
