import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:pdfrx/pdfrx.dart';

import '../core/file_types.dart';
import '../core/format.dart';
import '../core/i18n.dart';
import '../core/themes.dart';
import '../models/entry.dart';
import '../models/panel.dart';
import '../services/engine.dart';
import '../services/fs.dart';
import '../services/native.dart';
import '../services/picture.dart';
import '../services/render.dart';
import '../services/remote_ops.dart';
import '../services/store.dart';
import 'desk.dart';
import 'lister_page.dart';
import 'pages_view.dart';
import 'panel_view.dart' show fmtLongDate;
import 'quick_view_page.dart';
import 'viewers.dart';
import 'widgets.dart';

/// Desktop F3: one window for every kind of file. Arrows go through the
/// folder, pictures zoom, rotate and show their details; the neighbours are
/// loaded ahead, so the next one appears at once.
class ViewerPage extends StatefulWidget {
  const ViewerPage({super.key, required this.files, required this.start, this.onMove, this.onEdit});
  final List<Entry> files;
  final int start;

  /// The file now shown (the panel's cursor follows).
  final void Function(Entry)? onMove;
  final void Function(Entry e, String local)? onEdit;

  @override
  State<ViewerPage> createState() => _ViewerPageState();
}

class _ViewerPageState extends State<ViewerPage> {
  late int _i = widget.start.clamp(0, widget.files.length - 1);
  final _cache = PictureCache();
  final _stage = StageController();
  final _actions = ValueNotifier<List<Widget>>(const []);
  final _facts = ValueNotifier<Map<String, String>>(const {});
  final _local = <String, String>{};
  final _outer = FocusNode();
  FocusScopeNode _scope = FocusScopeNode();
  bool _focusMode = false;
  bool _asText = false;

  /// The document in the earlier view, whose text can be selected.
  bool _plain = false;

  Entry get _e => widget.files[_i];
  String? get _path => isRemote(_e.path) ? _local[_e.path] : _e.path;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _ready());
  }

  @override
  void dispose() {
    _cache.clear();
    _stage.dispose();
    _actions.dispose();
    _facts.dispose();
    _outer.dispose();
    _scope.dispose();
    super.dispose();
  }

  void _ready() {
    if (!mounted) return;
    _scope.requestFocus();
    final size = MediaQuery.sizeOf(context) * MediaQuery.devicePixelRatioOf(context);
    _box = previewBox(size);
    _ahead();
  }

  int _box = 0;

  /// Next and previous pictures, decoded while you look at this one.
  void _ahead() {
    for (final k in [_i + 1, _i - 1]) {
      if (k < 0 || k >= widget.files.length) continue;
      final e = widget.files[k];
      if (!isRemote(e.path) && isPicture(e.name) && e.size < 80 << 20) _cache.get(e.path, _box);
    }
  }

  void _go(int d) {
    final n = _i + d;
    if (n < 0 || n >= widget.files.length) return;
    final old = _scope;
    setState(() {
      _i = n;
      _asText = _plain = false;
      _scope = FocusScopeNode();
    });
    _stage.reset();
    _actions.value = const [];
    _facts.value = const {};
    widget.onMove?.call(_e);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      old.dispose();
      if (!mounted) return;
      _scope.requestFocus();
      _ahead();
    });
  }

  bool get _pages => !_asText && !_plain && engineReads(_e.name);
  bool get _picture => !_asText && !_pages && isPicture(_e.name);

  KeyEventResult _onKey(FocusNode _, KeyEvent ev) {
    if (ev is KeyUpEvent) return KeyEventResult.ignored;
    final f = FocusManager.instance.primaryFocus?.context;
    if (f != null && (f.widget is EditableText || f.findAncestorWidgetOfExactType<EditableText>() != null)) return KeyEventResult.ignored;
    final k = ev.logicalKey;
    final hw = HardwareKeyboard.instance;
    if (k == LogicalKeyboardKey.arrowRight || (_picture && (k == LogicalKeyboardKey.pageDown || k == LogicalKeyboardKey.space || k == LogicalKeyboardKey.arrowDown))) {
      _go(1);
    } else if (k == LogicalKeyboardKey.arrowLeft || (_picture && (k == LogicalKeyboardKey.pageUp || k == LogicalKeyboardKey.arrowUp))) {
      _go(-1);
    } else if (k == LogicalKeyboardKey.f11) {
      setState(() => _focusMode = !_focusMode);
    } else if (k == LogicalKeyboardKey.f4) {
      _edit();
    } else if (hw.isControlPressed || hw.isAltPressed) {
      return KeyEventResult.ignored;
    } else if (k == LogicalKeyboardKey.f3) {
      Navigator.of(context).maybePop();
    } else if (k == LogicalKeyboardKey.keyI) {
      _toggleInfo();
    } else if ((_picture || _pages) && (k == LogicalKeyboardKey.add || k == LogicalKeyboardKey.numpadAdd || k == LogicalKeyboardKey.equal)) {
      _stage.zoomBy(1.25);
    } else if ((_picture || _pages) && (k == LogicalKeyboardKey.minus || k == LogicalKeyboardKey.numpadSubtract)) {
      _stage.zoomBy(0.8);
    } else if ((_picture || _pages) && (k == LogicalKeyboardKey.digit1 || k == LogicalKeyboardKey.numpad1)) {
      _stage.setZoom(1);
    } else if ((_picture || _pages) && (k == LogicalKeyboardKey.digit0 || k == LogicalKeyboardKey.numpad0 || k == LogicalKeyboardKey.keyF)) {
      _stage.setZoom(null);
    } else if (_picture && k == LogicalKeyboardKey.keyR) {
      _stage.rotate(hw.isShiftPressed ? -1 : 1);
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  void _toggleInfo() {
    setState(() => store.viewerInfo = !store.viewerInfo);
    store.save();
  }

  void _edit() {
    final p = _path;
    if (p == null || widget.onEdit == null || (isPicture(_e.name) && _e.ext != 'svg')) return;
    Navigator.of(context).pop();
    widget.onEdit!(_e, p);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final path = _path;
    final n = widget.files.length;
    final body = FocusScope(
      key: ValueKey('${_e.path}$_asText$_plain'),
      node: _scope,
      child: path == null
          ? _Fetching(entry: _e, onDone: (p) => setState(() => _local[_e.path] = p))
          : ViewerBody(
              entry: _e,
              path: path,
              asText: _asText,
              plain: _plain,
              onPlain: () => setState(() => _plain = true),
              cache: _cache,
              stage: _stage,
              onText: () => setState(() => _asText = true),
              onEdit: widget.onEdit == null ? null : _edit,
            ),
    );
    return Focus(
      focusNode: _outer,
      onKeyEvent: _onKey,
      child: Scaffold(
        backgroundColor: cs.surface,
        body: Column(children: [
          if (!_focusMode) _toolbar(cs, n),
          Expanded(
            child: Row(children: [
              Expanded(child: ViewerHost(actions: _actions, facts: _facts, onEdit: widget.onEdit == null ? null : _edit, child: body)),
              if (store.viewerInfo && !_focusMode) _InfoPanel(entry: _e, path: path, facts: _facts),
            ]),
          ),
        ]),
      ),
    );
  }

  Widget _toolbar(ColorScheme cs, int n) {
    final d = DeskColors.of(cs, store.base);
    Widget sep() => Container(width: 1, height: 18, margin: const EdgeInsets.symmetric(horizontal: 7), color: cs.outlineVariant);
    return Container(
      height: 46,
      decoration: BoxDecoration(color: d.bar, border: Border(bottom: BorderSide(color: cs.outlineVariant, width: 0.8))),
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Row(children: [
        IconButton(
            tooltip: tr('Fișierul anterior (←)', 'Previous file (←)'), onPressed: _i > 0 ? () => _go(-1) : null, icon: const Icon(Icons.chevron_left_rounded, size: 22)),
        IconButton(
            tooltip: tr('Fișierul următor (→)', 'Next file (→)'), onPressed: _i < n - 1 ? () => _go(1) : null, icon: const Icon(Icons.chevron_right_rounded, size: 22)),
        const SizedBox(width: 8),
        EntryIcon(_e, size: 18, plain: true),
        const SizedBox(width: 8),
        Expanded(
          child: Row(children: [
            Flexible(child: Text(_e.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600))),
            const SizedBox(width: 10),
            Text('${_i + 1} / $n', style: TextStyle(fontSize: 12.2, color: cs.onSurfaceVariant, fontFeatures: const [FontFeature.tabularFigures()])),
          ]),
        ),
        if (_picture || _pages) ...[
          ListenableBuilder(
            listenable: _stage,
            builder: (_, __) => Row(mainAxisSize: MainAxisSize.min, children: [
              IconButton(tooltip: tr('Micșorează (−)', 'Zoom out (−)'), onPressed: () => _stage.zoomBy(0.8), icon: const Icon(Icons.remove_rounded)),
              SizedBox(
                width: 48,
                child: Text('${_stage.percent}%',
                    textAlign: TextAlign.center, style: const TextStyle(fontSize: 12.4, fontWeight: FontWeight.w600, fontFeatures: [FontFeature.tabularFigures()])),
              ),
              IconButton(tooltip: tr('Mărește (+)', 'Zoom in (+)'), onPressed: () => _stage.zoomBy(1.25), icon: const Icon(Icons.add_rounded)),
              IconButton(
                  tooltip: tr('Încadrează în fereastră (0)', 'Fit to window (0)'), isSelected: _stage.zoom == null, onPressed: () => _stage.setZoom(null), icon: const Icon(Icons.fit_screen_outlined)),
              IconButton(tooltip: tr('Mărime reală (1)', 'Actual size (1)'), isSelected: _stage.zoom == 1, onPressed: () => _stage.setZoom(1), icon: const Icon(Icons.crop_free_rounded)),
              if (_picture) IconButton(tooltip: tr('Rotește (R)', 'Rotate (R)'), onPressed: () => _stage.rotate(1), icon: const Icon(Icons.rotate_90_degrees_cw_outlined)),
              if (_picture) IconButton(
                  tooltip: tr('Fundal deschis / închis', 'Light / dark background'), isSelected: _stage.flip, onPressed: _stage.flipBackground, icon: const Icon(Icons.contrast_rounded)),
            ]),
          ),
          sep(),
        ],
        if (engineReads(_e.name) && !_asText && canQuickView(_e.name)) ...[
          IconButton(
            tooltip: _plain ? tr('Înapoi la pagini', 'Back to pages') : tr('Vizualizare cu text de copiat', 'View with text you can copy'),
            isSelected: _plain,
            onPressed: () => setState(() => _plain = !_plain),
            icon: const Icon(Icons.text_fields_rounded),
          ),
          sep(),
        ],
        ValueListenableBuilder(
          valueListenable: _actions,
          builder: (_, list, __) => list.isEmpty ? const SizedBox() : Row(mainAxisSize: MainAxisSize.min, children: [...list, sep()]),
        ),
        IconButton(tooltip: tr('Informații (I)', 'Details (I)'), isSelected: store.viewerInfo, onPressed: _toggleInfo, icon: const Icon(Icons.info_outline_rounded)),
        IconButton(
          tooltip: tr('Deschide în aplicația lui', 'Open in its own app'),
          onPressed: _path == null ? null : () => Native.open(_path!, _e.kind.mimeFor(_e.name)),
          icon: const Icon(Icons.open_in_new_rounded),
        ),
        IconButton(tooltip: tr('Doar conținutul (F11)', 'Content only (F11)'), onPressed: () => setState(() => _focusMode = true), icon: const Icon(Icons.fullscreen_rounded)),
        IconButton(tooltip: tr('Închide (Esc)', 'Close (Esc)'), onPressed: () => Navigator.of(context).maybePop(), icon: const Icon(Icons.close_rounded)),
      ]),
    );
  }
}

/// Pixels worth decoding for a view of this size.
int previewBox(Size px) => math.max(px.width, px.height).ceil().clamp(600, 3000);

/// Archive / FTP / cloud file on its way to the cache.
class _Fetching extends StatefulWidget {
  const _Fetching({super.key, required this.entry, required this.onDone});
  final Entry entry;
  final void Function(String) onDone;
  @override
  State<_Fetching> createState() => _FetchingState();
}

class _FetchingState extends State<_Fetching> {
  int _got = 0;
  String? _err;

  @override
  void initState() {
    super.initState();
    fetchToCache(widget.entry, onBytes: (d) {
      _got += d;
      if (mounted) setState(() {});
    }, cancelled: () => !mounted)
        .then((p) => mounted ? widget.onDone(p) : null, onError: (Object e) => mounted ? setState(() => _err = '$e') : null);
  }

  @override
  Widget build(BuildContext context) => Center(
        child: _err != null
            ? Text(_err!)
            : SizedBox(width: 220, child: LinearProgressIndicator(value: widget.entry.size > 0 ? (_got / widget.entry.size).clamp(0.0, 1.0) : null)),
      );
}

/// The right view for a file, without any bars: used by the viewer window and
/// by the preview in the other panel.
class ViewerBody extends StatelessWidget {
  const ViewerBody({super.key, required this.entry, required this.path, required this.cache, required this.stage, this.asText = false, this.plain = false, this.onPlain, this.onText, this.onEdit});
  final Entry entry;
  final String path;
  final PictureCache cache;
  final StageController stage;
  final bool asText;

  /// Without the engine's pages; [onPlain] asks for that.
  final bool plain;
  final VoidCallback? onPlain, onText, onEdit;

  @override
  Widget build(BuildContext context) {
    final name = entry.name, ext = entry.ext;
    if (asText) return ext == 'svg' ? CodeViewPage(path: path) : ListerPage(path: path, title: name, onEdit: onEdit);
    if (!plain && onPlain != null && engineReads(name)) return PagesView(path: path, stage: stage, onFail: onPlain!);
    if (ext == 'ai' && isPdfInside(path)) return PdfViewer.file(path);
    if (isPicture(name)) return PictureView(entry: entry, path: path, cache: cache, stage: stage, onText: onText);
    if (ext == 'zip' || ext == 'jar' || ext == 'apk') return _ZipList(path: path);
    final rich = canQuickView(name) && !(isCodeOrText(name) && (entry.kind == Kind.text || entry.size > 1 << 20));
    return rich ? quickViewFor(path) : ListerPage(path: path, title: name, onEdit: onEdit);
  }
}

// ------------------------------------------------------------- pictures

/// Zoom, position, rotation and background of the picture on screen.
class StageController extends ChangeNotifier {
  /// 1 = one picture pixel per screen pixel; null = fitted to the window.
  double? zoom;
  Offset pan = Offset.zero;
  int turns = 0;
  bool flip = false;

  /// What "fitted" means now, set by the view.
  double fit = 1;
  double get now => zoom ?? fit;
  int get percent => (now * 100).round();

  void reset() {
    zoom = null;
    pan = Offset.zero;
    turns = 0;
    notifyListeners();
  }

  void setZoom(double? z) {
    zoom = z;
    pan = Offset.zero;
    notifyListeners();
  }

  /// Keeps the point [at] (from the centre) in place.
  void zoomBy(double k, [Offset at = Offset.zero]) {
    final from = now;
    final to = (from * k).clamp(0.01, 64.0);
    pan = at - (at - pan) * (to / from);
    zoom = to;
    notifyListeners();
  }

  void moveBy(Offset d) {
    pan += d;
    notifyListeners();
  }

  void rotate(int d) {
    turns = (turns + d) % 4;
    pan = Offset.zero;
    notifyListeners();
  }

  void flipBackground() {
    flip = !flip;
    notifyListeners();
  }

  void fitted(double f) {
    if ((fit - f).abs() < 1e-6) return;
    fit = f;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (hasListeners) notifyListeners();
    });
  }
}

class PictureView extends StatefulWidget {
  const PictureView({super.key, required this.entry, required this.path, required this.cache, required this.stage, this.onText});
  final Entry entry;
  final String path;
  final PictureCache cache;
  final StageController stage;
  final VoidCallback? onText;
  @override
  State<PictureView> createState() => _PictureViewState();
}

class _PictureViewState extends State<PictureView> {
  ui.Image? _img;
  int _w = 0, _h = 0;
  bool _reduced = false, _loading = true, _full = false;
  bool _wheel = false;

  String get _ext => widget.entry.ext;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_loading && _img == null && _w == 0) _load(previewBox(MediaQuery.sizeOf(context) * MediaQuery.devicePixelRatioOf(context)));
  }

  Future<void> _load(int box) async {
    Picture? p;
    try {
      p = await widget.cache.get(widget.path, box);
    } catch (_) {}
    if (!mounted) return;
    final ui.Image? img;
    try {
      img = p?.image.clone();
    } catch (_) {
      // Dropped from the cache meanwhile.
      return _load(box);
    }
    setState(() {
      _loading = false;
      if (p == null || img == null) return;
      _img?.dispose();
      _img = img;
      _w = p.width;
      _h = p.height;
      _reduced = p.reduced;
    });
    if (p != null) {
      ViewerHost.maybeOf(context)?.addFacts({
        tr('Dimensiuni', 'Dimensions'): '${p.width} × ${p.height}',
        if (p.facts['triangles'] != null) tr('Triunghiuri', 'Triangles'): p.facts['triangles']!,
      });
    }
  }

  @override
  void dispose() {
    _img?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final dark = cs.brightness == Brightness.dark;
    return ListenableBuilder(
      listenable: widget.stage,
      builder: (context, _) {
        final bg = dark != widget.stage.flip ? const Color(0xFF15181D) : const Color(0xFFEBEFF5);
        if (_loading) return ColoredBox(color: bg, child: const SizedBox.expand());
        if (_img == null) return _none(cs);
        return ColoredBox(color: bg, child: LayoutBuilder(builder: (context, box) => _stage(context, box.biggest)));
      },
    );
  }

  Widget _stage(BuildContext context, Size box) {
    final st = widget.stage;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final side = st.turns.isOdd;
    final w = (side ? _h : _w) / dpr, h = (side ? _w : _h) / dpr;
    // Fitted, but never blown up (small vectors are).
    var fit = math.min((box.width - 24) / w, (box.height - 24) / h);
    if (_ext != 'svg') fit = math.min(fit, 1);
    if (fit <= 0) fit = 1;
    st.fitted(fit);
    final z = st.zoom ?? fit;
    // Closer than the preview is sharp: read the whole picture.
    if (_reduced && !_full && _img!.width < _w * z * 0.95) {
      _full = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => mounted ? _load(0) : null);
    }
    final sw = w * z, sh = h * z;
    // It can't be dragged out of the window.
    final mx = math.max(0, (sw - box.width) / 2 + 12), my = math.max(0, (sh - box.height) / 2 + 12);
    final pan = Offset(st.pan.dx.clamp(-mx, mx).toDouble(), st.pan.dy.clamp(-my, my).toDouble());
    st.pan = pan;
    final centre = box.center(Offset.zero);
    final iw = side ? sh : sw, ih = side ? sw : sh;
    final Widget pic = switch (_ext) {
      'svg' => SvgPicture.file(File(widget.path), width: iw, height: ih, fit: BoxFit.fill),
      'gif' => Image.file(File(widget.path), width: iw, height: ih, fit: BoxFit.fill, gaplessPlayback: true),
      _ => RawImage(image: _img, width: iw, height: ih, fit: BoxFit.fill, filterQuality: z > 3 ? FilterQuality.none : FilterQuality.medium),
    };
    return Listener(
      onPointerSignal: (s) {
        if (s is PointerScrollEvent) {
          GestureBinding.instance.pointerSignalResolver.register(s, (_) => st.zoomBy(s.scrollDelta.dy > 0 ? 1 / 1.18 : 1.18, s.localPosition - centre));
        } else if (s is PointerScaleEvent) {
          st.zoomBy(s.scale, s.localPosition - centre);
        }
      },
      child: MouseRegion(
        cursor: sw > box.width || sh > box.height ? (_wheel ? SystemMouseCursors.grabbing : SystemMouseCursors.grab) : MouseCursor.defer,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onPanStart: (_) => setState(() => _wheel = true),
          onPanUpdate: (d) => st.moveBy(d.delta),
          onPanEnd: (_) => setState(() => _wheel = false),
          onDoubleTapDown: (d) => st.zoom == null ? st.zoomBy(1 / st.now, d.localPosition - centre) : st.setZoom(null),
          onDoubleTap: () {},
          child: ClipRect(
            child: Stack(children: [
              Positioned(
                left: centre.dx - sw / 2 + pan.dx,
                top: centre.dy - sh / 2 + pan.dy,
                width: sw,
                height: sh,
                child: CustomPaint(
                  painter: const {'png', 'webp', 'gif', 'svg', 'ico', 'stl'}.contains(_ext) ? _Checker() : null,
                  child: RotatedBox(quarterTurns: st.turns, child: pic),
                ),
              ),
            ]),
          ),
        ),
      ),
    );
  }

  Widget _none(ColorScheme cs) => Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.image_not_supported_outlined, size: 44, color: cs.onSurfaceVariant.withValues(alpha: 0.6)),
          const SizedBox(height: 12),
          Text(plainImages.contains(_ext) ? tr('Imaginea e deteriorată sau goală', 'The picture is damaged or empty') : tr('Windows nu are o previzualizare pentru .$_ext', 'Windows has no preview for .$_ext')),
          const SizedBox(height: 4),
          if (!plainImages.contains(_ext)) Text(tr('Apare dacă instalezi programul care creează acest tip de fișier', 'It shows up once the program that makes this type is installed'),
              style: TextStyle(fontSize: 12.2, color: cs.onSurfaceVariant)),
          const SizedBox(height: 16),
          Wrap(spacing: 8, children: [
            FilledButton(onPressed: () => Native.open(widget.path, widget.entry.kind.mimeFor(widget.entry.name)), child: Text(tr('Deschide', 'Open'))),
            if (widget.onText != null) OutlinedButton(onPressed: widget.onText, child: Text(tr('Arată ca text / hex', 'Show as text / hex'))),
          ]),
        ]),
      );
}

/// Grey squares behind transparent pictures.
class _Checker extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    const s = 10.0;
    canvas.clipRect(Offset.zero & size);
    final area = canvas.getLocalClipBounds();
    canvas.drawRect(area, Paint()..color = const Color(0xFFFFFFFF));
    final p = Paint()..color = const Color(0xFFDDE2E9);
    for (var y = (area.top / s).floor(); y * s < area.bottom; y++) {
      for (var x = (area.left / s).floor(); x * s < area.right; x++) {
        if ((x + y).isOdd) canvas.drawRect(Rect.fromLTWH(x * s, y * s, s, s), p);
      }
    }
  }

  @override
  bool shouldRepaint(_) => false;
}

// ------------------------------------------------------------- archives

/// What's inside an archive, as one list.
class _ZipList extends StatefulWidget {
  const _ZipList({required this.path});
  final String path;
  @override
  State<_ZipList> createState() => _ZipListState();
}

class _ZipListState extends State<_ZipList> {
  List<ZipItem>? _items;
  String? _err;

  @override
  void initState() {
    super.initState();
    readZip(widget.path).then((l) {
      if (!mounted) return;
      setState(() => _items = l.where((e) => !e.isDir).toList()..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase())));
      ViewerHost.maybeOf(context)?.addFacts({
        tr('Fișiere', 'Files'): '${_items!.length}',
        tr('Dezarhivat', 'Unpacked'): fmtSize(_items!.fold(0, (s, e) => s + e.size)),
      });
    }, onError: (Object e) => mounted ? setState(() => _err = '$e') : null);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (_err != null) return Center(child: Text(_err!));
    final l = _items;
    if (l == null) return const SizedBox();
    final dim = TextStyle(fontSize: 12.4, color: cs.onSurfaceVariant, fontFeatures: const [FontFeature.tabularFigures()]);
    return ListView.builder(
      padding: const EdgeInsets.symmetric(vertical: 8),
      itemExtent: 26,
      itemCount: l.length,
      itemBuilder: (_, i) {
        final e = l[i];
        final k = kindOf(nameOf(e.name));
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(children: [
            Icon(k.icon, size: 16, color: k.color(cs)),
            const SizedBox(width: 10),
            Expanded(child: Text(e.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13))),
            const SizedBox(width: 12),
            Text(fmtSize(e.size), style: dim),
          ]),
        );
      },
    );
  }
}

// --------------------------------------------------------------- details

class _InfoPanel extends StatefulWidget {
  const _InfoPanel({required this.entry, required this.path, required this.facts});
  final Entry entry;
  final String? path;
  final ValueNotifier<Map<String, String>> facts;
  @override
  State<_InfoPanel> createState() => _InfoPanelState();
}

Future<Map<String, String>> _exif(String p) => Isolate.run(() => readExif(p));

class _InfoPanelState extends State<_InfoPanel> {
  Map<String, String> _photo = const {};
  String? _for;

  void _read() {
    final p = widget.path;
    if (p == _for) return;
    _for = p;
    _photo = const {};
    if (p == null || !const {'jpg', 'jpeg', 'jpe', 'jfif', 'tif', 'tiff', 'dng', 'nef', 'cr2', 'arw', 'orf'}.contains(widget.entry.ext)) return;
    _exif(p).then((m) {
      if (mounted && _for == p) setState(() => _photo = m);
    }, onError: (_) {});
  }

  @override
  Widget build(BuildContext context) {
    _read();
    final cs = Theme.of(context).colorScheme;
    final e = widget.entry;
    Widget row(String k, String v) => Padding(
          padding: const EdgeInsets.only(bottom: 11),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(k, style: TextStyle(fontSize: 11.6, color: cs.onSurfaceVariant)),
            const SizedBox(height: 1),
            SelectableText(v, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500)),
          ]),
        );
    Widget? photo(String key, String label) => _photo[key] == null ? null : row(label, _photo[key]!);
    final shot = ['exposure', 'aperture', 'iso', 'focal'].map((k) => _photo[k]).nonNulls.join('  ·  ');
    return Container(
      width: 262,
      decoration: BoxDecoration(color: DeskColors.of(cs, store.base).bar, border: Border(left: BorderSide(color: cs.outlineVariant, width: 0.8))),
      child: ValueListenableBuilder(
        valueListenable: widget.facts,
        builder: (_, facts, __) => ListView(padding: const EdgeInsets.fromLTRB(16, 14, 14, 16), children: [
          row(tr('Nume', 'Name'), e.name),
          row(tr('Tip', 'Type'), e.ext.isEmpty ? tr('Fișier', 'File') : e.ext.toUpperCase()),
          row(tr('Mărime', 'Size'), fmtSize(e.size)),
          for (final f in facts.entries) row(f.key, f.value),
          row(tr('Modificat', 'Modified'), fmtLongDate(e.modified)),
          ...[
            photo('taken', tr('Fotografiat', 'Taken')),
            photo('camera', tr('Aparat', 'Camera')),
            photo('lens', tr('Obiectiv', 'Lens')),
            if (shot.isNotEmpty) row(tr('Expunere', 'Exposure'), shot),
            photo('gps', tr('Locație', 'Location')),
          ].nonNulls,
          if (!isRemote(e.path)) row(tr('Folder', 'Folder'), Platform.isWindows ? parentOf(e.path).replaceAll('/', r'\') : parentOf(e.path)),
        ]),
      ),
    );
  }
}

// ------------------------------------------------- preview in the panel

/// Ctrl+Q: the other panel shows the file under the cursor.
class PreviewPane extends StatefulWidget {
  const PreviewPane({super.key, required this.panel, required this.onClose, required this.onOpen});

  /// The active panel, whose cursor it follows.
  final Panel panel;
  final VoidCallback onClose;
  final void Function(Entry) onOpen;
  @override
  State<PreviewPane> createState() => _PreviewPaneState();
}

class _PreviewPaneState extends State<PreviewPane> {
  final _cache = PictureCache();
  final _stage = StageController();
  final _actions = ValueNotifier<List<Widget>>(const []);
  final _facts = ValueNotifier<Map<String, String>>(const {});
  Entry? _e;
  Timer? _wait;
  final _local = <String, String>{};
  String? _plain;

  @override
  void initState() {
    super.initState();
    widget.panel.addListener(_moved);
    _e = widget.panel.cursorEntry;
  }

  @override
  void didUpdateWidget(PreviewPane old) {
    super.didUpdateWidget(old);
    if (old.panel != widget.panel) {
      old.panel.removeListener(_moved);
      widget.panel.addListener(_moved);
      _moved();
    }
  }

  @override
  void dispose() {
    _wait?.cancel();
    widget.panel.removeListener(_moved);
    _cache.clear();
    _stage.dispose();
    _actions.dispose();
    _facts.dispose();
    super.dispose();
  }

  void _moved() {
    final e = widget.panel.cursorEntry;
    if (e?.path == _e?.path && e?.modified == _e?.modified) return;
    _wait?.cancel();
    // Holding an arrow key: only the file you stop on is loaded.
    _wait = Timer(const Duration(milliseconds: 110), () {
      if (!mounted) return;
      _stage.reset();
      _facts.value = const {};
      setState(() => _e = widget.panel.cursorEntry);
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final d = DeskColors.of(cs, store.base);
    final e = _e;
    final far = e != null && isRemote(e.path);
    final path = e == null ? null : (far ? _local[e.path] : e.path);
    Widget hint(IconData icon, String text) => Center(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(icon, size: 42, color: cs.onSurfaceVariant.withValues(alpha: 0.45)),
            const SizedBox(height: 10),
            Text(text, style: TextStyle(color: cs.onSurfaceVariant)),
          ]),
        );
    final Widget body;
    if (e == null) {
      body = hint(Icons.visibility_outlined, tr('Alege un fișier', 'Pick a file'));
    } else if (e.isDir) {
      body = hint(Icons.folder_outlined, e.name);
    } else if (path != null) {
      body = ViewerBody(
          key: ValueKey('${e.path}${e.modified}'),
          entry: e,
          path: path,
          cache: _cache,
          stage: _stage,
          plain: _plain == e.path,
          onPlain: () => setState(() => _plain = e.path));
    } else if (e.path.startsWith('zip://') || e.size < 3 << 20) {
      body = _Fetching(key: ValueKey(e.path), entry: e, onDone: (p) => setState(() => _local[e.path] = p));
    } else {
      body = hint(Icons.cloud_download_outlined, tr('F3 îl descarcă și îl arată (${fmtSize(e.size)})', 'F3 downloads and shows it (${fmtSize(e.size)})'));
    }
    return Container(
      margin: EdgeInsets.only(top: store.driveBar ? 38 : 2),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(color: d.list, borderRadius: BorderRadius.circular(12)),
      foregroundDecoration: BoxDecoration(borderRadius: BorderRadius.circular(12), border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.5))),
      child: Column(children: [
        Container(
          height: 34,
          color: d.pathOff,
          padding: const EdgeInsets.only(left: 12, right: 4),
          child: Row(children: [
            Icon(Icons.visibility_outlined, size: 16, color: cs.primary),
            const SizedBox(width: 9),
            Expanded(
              child: Row(children: [
            Flexible(child: Text(e?.name ?? tr('Previzualizare', 'Preview'), maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600))),
            const SizedBox(width: 10),
            Flexible(
              child: ValueListenableBuilder(
                valueListenable: _facts,
                builder: (_, f, __) => Text([if (e != null && !e.isDir) fmtSize(e.size), ...f.values].join('  ·  '),
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12.2, color: cs.onSurfaceVariant)),
              ),
            ),
              ]),
            ),
            IconButton(
                tooltip: tr('Deschide mare (F3)', 'Open large (F3)'),
                onPressed: e == null || e.isDir ? null : () => widget.onOpen(e),
                icon: const Icon(Icons.open_in_full_rounded, size: 15)),
            IconButton(tooltip: tr('Închide (Ctrl+Q)', 'Close (Ctrl+Q)'), onPressed: widget.onClose, icon: const Icon(Icons.close_rounded, size: 16)),
          ]),
        ),
        // The keyboard stays in the panel with the files.
        Expanded(child: ExcludeFocus(child: ViewerHost(actions: _actions, facts: _facts, quiet: true, child: body))),
      ]),
    );
  }
}

/// A file's thumbnail in the desktop panels; [fallback] until it's ready.
class DeskThumb extends StatefulWidget {
  const DeskThumb(this.e, {super.key, required this.px, required this.fallback, this.badge = false});
  final Entry e;
  final int px;
  final Widget fallback;

  /// The type, in a small label on the corner.
  final bool badge;
  @override
  State<DeskThumb> createState() => _DeskThumbState();
}

class _DeskThumbState extends State<DeskThumb> {
  ui.Image? _img;
  Timer? _t;
  String get _key => Thumbs.key(widget.e, widget.px);

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void didUpdateWidget(DeskThumb old) {
    super.didUpdateWidget(old);
    if (Thumbs.key(old.e, old.px) != _key) {
      _img?.dispose();
      _img = null;
      _start();
    }
  }

  void _start() {
    _t?.cancel();
    final k = _key;
    if (thumbs.has(k)) {
      _img = thumbs.peek(k)?.clone();
      return;
    }
    // Rows that fly past during a fast scroll aren't worth it.
    _t = Timer(const Duration(milliseconds: 45), () {
      thumbs.get(widget.e, widget.px, () => mounted && k == _key).then((i) {
        if (mounted && k == _key && i != null) setState(() => _img = i.clone());
      });
    });
  }

  @override
  void dispose() {
    _t?.cancel();
    _img?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final img = _img;
    if (img == null) return widget.fallback;
    final pic = Center(
      child: AspectRatio(
        aspectRatio: (img.width / img.height).clamp(0.2, 5),
        child: DecoratedBox(
          decoration: widget.badge
              ? BoxDecoration(borderRadius: BorderRadius.circular(6), boxShadow: const [BoxShadow(color: Color(0x26000000), blurRadius: 5, offset: Offset(0, 1))])
              : const BoxDecoration(),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(widget.badge ? 6 : 2),
            child: RawImage(image: img, fit: BoxFit.contain, filterQuality: FilterQuality.medium),
          ),
        ),
      ),
    );
    if (!widget.badge || widget.e.ext.isEmpty || widget.e.ext.length > 5) return pic;
    return Stack(children: [
      Positioned.fill(child: pic),
      Positioned(
        right: 0,
        top: 0,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
          decoration: BoxDecoration(color: _tone(widget.e), borderRadius: BorderRadius.circular(5)),
          child: Text(widget.e.ext.toUpperCase(), style: const TextStyle(fontSize: 9, height: 1.25, fontWeight: FontWeight.w700, color: Colors.white)),
        ),
      ),
    ]);
  }

  /// Quiet colours by category: media, documents, design, CAD.
  static Color _tone(Entry e) => switch (e.ext) {
        'psd' || 'psb' || 'ai' || 'eps' || 'cdr' || 'cmx' || 'svg' || 'wmf' || 'emf' || 'ttf' || 'otf' || 'ttc' => const Color(0xE66B6185),
        'stl' || '3mf' || 'dxf' || 'dwg' => const Color(0xE67B6B58),
        _ => switch (e.kind) {
            Kind.image || Kind.video || Kind.audio => const Color(0xE6566B80),
            _ => const Color(0xE62F6B66),
          },
      };
}
