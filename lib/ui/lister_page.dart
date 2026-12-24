import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/format.dart';
import '../core/i18n.dart';
import '../core/text_encoding.dart';
import '../services/fs.dart';
import 'widgets.dart';
import 'desk.dart';

/// Total Commander's Lister (F3) for any file: text of any size (logs of
/// hundreds of MB open at once, lines are read from disk as they scroll into
/// view), hex for binary files, search, go to line, follow a growing log.
///
/// Keys: 1 text · 3 hex · W wrap · F follow · Ctrl+F / F7 search ·
/// F3 / N next · Shift+F3 / P previous · Ctrl+G go to line · F4 edit · Esc close.
class ListerPage extends StatefulWidget {
  const ListerPage({super.key, required this.path, this.title, this.onEdit});
  final String path;

  /// Shown instead of the file name (e.g. the remote name).
  final String? title;

  /// F4 from inside the viewer.
  final VoidCallback? onEdit;

  @override
  State<ListerPage> createState() => _ListerPageState();
}

class _ListerPageState extends State<ListerPage> {
  RandomAccessFile? _raf;
  int _size = 0;
  String? _error;

  // ---- text index: byte offset where each line starts
  final List<int> _starts = [];
  int _maxLine = 0; // longest line in bytes (for the horizontal extent)
  bool _indexing = true;
  int _indexedTo = 0;
  ReceivePort? _port;
  Isolate? _iso;

  TextEnc _enc = TextEnc.utf8;
  int _bom = 0;
  bool _hex = false;
  bool _wrap = false;
  bool _follow = false;
  bool _logColors = false;
  double _font = 13;

  final _cache = <int, String>{};
  final _hexCache = <int, Uint8List>{};

  final _v = ScrollController();
  final _h = ScrollController();
  final _wv = ScrollController();
  final _center = UniqueKey();
  int _anchor = 0; // wrap mode: first line shown
  Timer? _watch;

  // ---- search
  bool _searching = false;
  final _q = TextEditingController();
  final _qFocus = FocusNode();
  int _hit = -1; // byte offset of the current match
  int _hitLine = -1;
  bool _busySearch = false;
  final _focus = FocusNode();

  static const _maxShown = 20000; // characters of one line drawn at most

  int get _unit => encUnit(_enc);
  int get _lines => _starts.length;
  double get _extent => (MediaQuery.textScalerOf(context).scale(_font) * 1.45).ceilToDouble();

  @override
  void initState() {
    super.initState();
    _open();
    _v.addListener(() => setState(() {}));
  }

  @override
  void didUpdateWidget(ListerPage old) {
    super.didUpdateWidget(old);
    if (old.path != widget.path) {
      _watch?.cancel();
      _stopIndex();
      _raf?.closeSync();
      _raf = null;
      _error = null;
      _hexCache.clear();
      _open();
    }
  }

  @override
  void dispose() {
    _watch?.cancel();
    _stopIndex();
    _raf?.closeSync();
    _v.dispose();
    _h.dispose();
    _wv.dispose();
    _q.dispose();
    _qFocus.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _open() async {
    try {
      final f = File(widget.path);
      _raf = await f.open();
      _size = await _raf!.length();
      final head = _read(0, math.min(_size, 65536));
      _hex = looksBinary(head);
      final sniff = sniffEncoding(head);
      _enc = sniff.$1;
      _bom = sniff.$2;
      final ext = extOf(nameOf(widget.path));
      _logColors = ext == 'log' || nameOf(widget.path).toLowerCase().contains('log');
      _reindex();
      _watch = Timer.periodic(const Duration(seconds: 1), (_) => _poll());
    } catch (e) {
      _error = e is FileSystemException ? (e.osError?.message ?? e.message) : '$e';
    }
    if (mounted) setState(() {});
  }

  Uint8List _read(int at, int n) {
    final r = _raf!;
    r.setPositionSync(at);
    return r.readSync(n);
  }

  // ------------------------------------------------------------ indexing

  void _stopIndex() {
    _iso?.kill(priority: Isolate.immediate);
    _port?.close();
    _iso = null;
    _port = null;
  }

  void _reindex() {
    _stopIndex();
    _starts
      ..clear()
      ..add(_bom);
    _maxLine = 0;
    _cache.clear();
    _indexing = true;
    _indexedTo = _bom;
    final port = _port = ReceivePort();
    port.listen((m) {
      if (!mounted || _port != port) return;
      if (m is Int64List) {
        _starts.addAll(m);
      } else if (m is List) {
        _maxLine = math.max(_maxLine, m[0] as int);
        _indexedTo = m[1] as int;
        if (m[2] == true) {
          _indexing = false;
          _stopIndex();
          if (_follow) _toEnd();
        }
        setState(() {});
      }
    });
    Isolate.spawn(_indexWorker, [port.sendPort, widget.path, _bom, _unit, _enc == TextEnc.utf16be, _size]).then((i) {
      if (_port == port) {
        _iso = i;
      } else {
        i.kill();
      }
    });
  }

  /// A growing log: index what was added; rotated / truncated: start over.
  void _poll() {
    final raf = _raf;
    if (raf == null || _indexing) return;
    int now;
    try {
      now = raf.lengthSync();
    } catch (_) {
      return;
    }
    if (now == _size) return;
    if (now < _size) {
      _size = now;
      _reindex();
      setState(() {});
      return;
    }
    final from = _indexedTo;
    _size = now;
    _cache.remove(_lines - 1); // the last line may have grown
    _hexCache.clear();
    var at = from;
    final unit = _unit, be = _enc == TextEnc.utf16be;
    var last = _starts.last;
    while (at < now) {
      final chunk = _read(at, math.min(1 << 20, now - at));
      if (chunk.isEmpty) break;
      for (var i = 0; i + unit - 1 < chunk.length; i += unit) {
        final isNl = unit == 1 ? chunk[i] == 10 : (be ? chunk[i] == 0 && chunk[i + 1] == 10 : chunk[i] == 10 && chunk[i + 1] == 0);
        if (isNl) {
          final s = at + i + unit;
          _maxLine = math.max(_maxLine, s - last);
          _starts.add(s);
          last = s;
        }
      }
      at += chunk.length - chunk.length % unit;
    }
    _indexedTo = at;
    setState(() {});
    if (_follow) _toEnd();
  }

  // ------------------------------------------------------------- reading

  String _line(int i) {
    final hit = _cache.remove(i);
    if (hit != null) return _cache[i] = hit;
    final start = _starts[i];
    var end = i + 1 < _lines ? _starts[i + 1] : _size;
    final unit = _unit;
    final max = _maxShown * (unit == 2 ? 2 : 4);
    final cut = end - start > max;
    if (cut) end = start + max;
    var b = _read(start, math.max(0, end - start));
    // Drop the line break (LF, CR LF) at the end.
    var n = b.length - b.length % unit;
    bool isUnit(int at, int ch) =>
        unit == 1 ? b[at] == ch : (_enc == TextEnc.utf16be ? b[at] == 0 && b[at + 1] == ch : b[at] == ch && b[at + 1] == 0);
    if (!cut && n >= unit && isUnit(n - unit, 10)) n -= unit;
    if (!cut && n >= unit && isUnit(n - unit, 13)) n -= unit;
    var s = decodeBytes(Uint8List.sublistView(b, 0, n), _enc).replaceAll('\t', '    ');
    if (cut) s = '$s …';
    _cache[i] = s;
    if (_cache.length > 3000) _cache.remove(_cache.keys.first);
    return s;
  }

  Uint8List _hexRow(int row) {
    final block = row >> 8; // 256 rows = 4 KB
    var b = _hexCache.remove(block);
    b ??= _read(block << 12, math.min(4096, math.max(0, _size - (block << 12))));
    _hexCache[block] = b;
    if (_hexCache.length > 64) _hexCache.remove(_hexCache.keys.first);
    final off = (row & 255) * 16;
    if (off >= b.length) return Uint8List(0);
    return Uint8List.sublistView(b, off, math.min(off + 16, b.length));
  }

  int _lineOf(int offset) {
    var lo = 0, hi = _lines - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) >> 1;
      if (_starts[mid] <= offset) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return lo;
  }

  // ------------------------------------------------------------ position

  int get _firstVisible {
    if (_hex) return _v.hasClients ? (_v.offset / _extent).floor() : 0;
    if (_wrap) return _anchor;
    return _v.hasClients ? (_v.offset / _extent).floor().clamp(0, math.max(0, _lines - 1)) : 0;
  }

  void _goLine(int line) {
    final rows = _hex ? (_size + 15) ~/ 16 : _lines;
    line = line.clamp(0, math.max(0, rows - 1));
    if (_wrap && !_hex) {
      setState(() => _anchor = line);
      if (_wv.hasClients) _wv.jumpTo(0);
      return;
    }
    if (!_v.hasClients) return;
    // A few lines of context above a search hit.
    final target = (line * _extent - (_searching ? _extent * 3 : 0)).clamp(0.0, _v.position.maxScrollExtent);
    _v.jumpTo(target);
  }

  void _toEnd() {
    if (_wrap && !_hex) {
      setState(() => _anchor = math.max(0, _lines - 1));
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_wv.hasClients) _wv.jumpTo(_wv.position.maxScrollExtent);
      });
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_v.hasClients) _v.jumpTo(_v.position.maxScrollExtent);
    });
  }

  void _toTop() => _goLine(0);

  void _setHex(bool v) {
    if (v == _hex) return;
    final at = _hex ? _firstVisible * 16 : (_lines == 0 ? 0 : _starts[_firstVisible]);
    setState(() => _hex = v);
    WidgetsBinding.instance.addPostFrameCallback((_) => _goLine(_hex ? at ~/ 16 : _lineOf(at)));
  }

  void _setWrap(bool v) {
    final first = _firstVisible;
    setState(() {
      _wrap = v;
      _anchor = first;
    });
    if (!v) WidgetsBinding.instance.addPostFrameCallback((_) => _goLine(first));
  }

  void _setEnc(TextEnc e) {
    if (e == _enc) return;
    final first = _firstVisible;
    final unitChanged = encUnit(e) != _unit;
    setState(() {
      _enc = e;
      _cache.clear();
    });
    if (unitChanged) {
      _bom = 0;
      _reindex();
    } else {
      _goLine(first);
    }
  }

  // -------------------------------------------------------------- search

  void _openSearch() {
    setState(() => _searching = true);
    _q.selection = TextSelection(baseOffset: 0, extentOffset: _q.text.length);
    _qFocus.requestFocus();
  }

  void _closeSearch() {
    setState(() {
      _searching = false;
      _hit = -1;
      _hitLine = -1;
    });
    _focus.requestFocus();
  }

  Future<void> _find({bool back = false}) async {
    final text = _q.text;
    if (text.isEmpty || _busySearch) return;
    final needle = encodeText(text, _enc);
    final start = _hit >= 0
        ? (back ? _hit - 1 : _hit + 1)
        : (_hex ? _firstVisible * 16 : (_lines == 0 ? 0 : _starts[_firstVisible]));
    setState(() => _busySearch = true);
    var at = await Isolate.run(() => _search(widget.path, needle, start, back));
    var wrapped = false;
    if (at < 0) {
      at = await Isolate.run(() => _search(widget.path, needle, back ? _size - 1 : 0, back));
      wrapped = at >= 0;
    }
    if (!mounted) return;
    setState(() {
      _busySearch = false;
      _hit = at;
      _hitLine = at < 0 ? -1 : (_hex ? at ~/ 16 : _lineOf(at));
    });
    if (at < 0) {
      toast(context, tr('Nu am găsit „$text”', '"$text" not found'), icon: Icons.search_off);
      return;
    }
    if (wrapped) toast(context, back ? tr('Reluat de la sfârșit', 'Continued from the end') : tr('Reluat de la început', 'Continued from the top'));
    _goLine(_hitLine);
  }

  Future<void> _gotoLine() async {
    final ctl = TextEditingController();
    final n = await showDialog<int>(
      context: context,
      builder: (ctx) => AppDialog(
        title: Text(_hex ? tr('Mergi la offset', 'Go to offset') : tr('Mergi la linia', 'Go to line')),
        content: TextField(
          controller: ctl,
          autofocus: true,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(hintText: _hex ? '0x1F00 / 7936' : '1 – $_lines'),
          onSubmitted: (v) => Navigator.pop(ctx, _parseNum(v)),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Anulează', 'Cancel'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, _parseNum(ctl.text)), child: const Text('OK')),
        ],
      ),
    );
    if (n == null) return;
    _goLine(_hex ? n ~/ 16 : n - 1);
  }

  int? _parseNum(String v) {
    v = v.trim().toLowerCase();
    if (v.startsWith('0x')) return int.tryParse(v.substring(2), radix: 16);
    return int.tryParse(v.replaceAll(RegExp(r'[\s.,]'), ''));
  }

  // ---------------------------------------------------------------- keys

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (e is! KeyDownEvent && e is! KeyRepeatEvent) return KeyEventResult.ignored;
    if (_qFocus.hasFocus) {
      if (e.logicalKey == LogicalKeyboardKey.escape) {
        _closeSearch();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    final k = e.logicalKey;
    final hw = HardwareKeyboard.instance;
    final ctrl = hw.isControlPressed || hw.isMetaPressed;
    final shift = hw.isShiftPressed;
    // Alt+arrows: next / previous file, in the viewer.
    if (hw.isAltPressed) return KeyEventResult.ignored;
    final page = (_v.hasClients ? _v.position.viewportDimension : 400) - _extent;
    void by(double d) {
      final c = _wrap && !_hex ? _wv : _v;
      if (c.hasClients) c.jumpTo((c.offset + d).clamp(c.position.minScrollExtent, c.position.maxScrollExtent));
    }

    if ((ctrl && k == LogicalKeyboardKey.keyF) || k == LogicalKeyboardKey.f7) {
      _openSearch();
    } else if (k == LogicalKeyboardKey.f3 || (!ctrl && (k == LogicalKeyboardKey.keyN || k == LogicalKeyboardKey.keyP))) {
      if (_q.text.isEmpty) {
        _openSearch();
      } else {
        _find(back: shift || k == LogicalKeyboardKey.keyP);
      }
    } else if (ctrl && k == LogicalKeyboardKey.keyG) {
      _gotoLine();
    } else if (k == LogicalKeyboardKey.f4 && widget.onEdit != null) {
      widget.onEdit!();
    } else if (k == LogicalKeyboardKey.digit1 || k == LogicalKeyboardKey.numpad1) {
      _setHex(false);
    } else if (k == LogicalKeyboardKey.digit3 || k == LogicalKeyboardKey.numpad3) {
      _setHex(true);
    } else if (k == LogicalKeyboardKey.keyW && !ctrl) {
      _setWrap(!_wrap);
    } else if (k == LogicalKeyboardKey.keyF && !ctrl) {
      setState(() => _follow = !_follow);
      if (_follow) _toEnd();
    } else if (k == LogicalKeyboardKey.home && ctrl || (k == LogicalKeyboardKey.home && !_wrap)) {
      _toTop();
    } else if (k == LogicalKeyboardKey.end) {
      _toEnd();
    } else if (k == LogicalKeyboardKey.pageDown || k == LogicalKeyboardKey.space) {
      by(page);
    } else if (k == LogicalKeyboardKey.pageUp) {
      by(-page);
    } else if (k == LogicalKeyboardKey.arrowDown) {
      by(_extent);
    } else if (k == LogicalKeyboardKey.arrowUp) {
      by(-_extent);
    } else if (k == LogicalKeyboardKey.arrowRight && _h.hasClients) {
      _h.jumpTo((_h.offset + 80).clamp(0, _h.position.maxScrollExtent));
    } else if (k == LogicalKeyboardKey.arrowLeft && _h.hasClients) {
      _h.jumpTo((_h.offset - 80).clamp(0, _h.position.maxScrollExtent));
    } else if (ctrl && (k == LogicalKeyboardKey.equal || k == LogicalKeyboardKey.add || k == LogicalKeyboardKey.numpadAdd)) {
      setState(() => _font = math.min(24, _font + 1));
    } else if (ctrl && (k == LogicalKeyboardKey.minus || k == LogicalKeyboardKey.numpadSubtract)) {
      setState(() => _font = math.max(9, _font - 1));
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  // ------------------------------------------------------------- drawing

  TextStyle get _mono => TextStyle(fontFamily: 'monospace', fontFamilyFallback: const ['Consolas', 'Menlo', 'Roboto Mono'], fontSize: _font, height: 1.35);

  double _charW(BuildContext context) {
    final tp = TextPainter(text: TextSpan(text: 'MMMMMMMMMM', style: _mono), textDirection: TextDirection.ltr, textScaler: MediaQuery.textScalerOf(context))..layout();
    return tp.width / 10;
  }

  static final _err = RegExp(r'\b(ERROR|ERR|FATAL|CRIT|CRITICAL|SEVERE|EXCEPTION|FAIL|FAILED|PANIC)\b', caseSensitive: false);
  static final _warn = RegExp(r'\b(WARN|WARNING)\b', caseSensitive: false);
  static final _dbg = RegExp(r'\b(DEBUG|TRACE|VERBOSE)\b', caseSensitive: false);

  Color? _levelColor(String s, ColorScheme cs) {
    if (!_logColors) return null;
    final head = s.length > 160 ? s.substring(0, 160) : s;
    if (_err.hasMatch(head)) return cs.error;
    if (_warn.hasMatch(head)) return Colors.orange.shade700;
    if (_dbg.hasMatch(head)) return cs.onSurfaceVariant.withValues(alpha: 0.7);
    return null;
  }

  InlineSpan _spans(String s, Color? color, ColorScheme cs, bool current) {
    final q = _searching ? _q.text : '';
    final base = TextStyle(color: color);
    if (q.isEmpty) return TextSpan(text: s, style: base);
    final low = s.toLowerCase(), ql = q.toLowerCase();
    final out = <InlineSpan>[];
    var i = 0;
    while (true) {
      final j = low.indexOf(ql, i);
      if (j < 0) break;
      if (j > i) out.add(TextSpan(text: s.substring(i, j), style: base));
      out.add(TextSpan(
          text: s.substring(j, j + q.length),
          style: TextStyle(backgroundColor: current ? cs.primary : cs.primary.withValues(alpha: 0.25), color: current ? cs.onPrimary : color)));
      i = j + q.length;
    }
    out.add(TextSpan(text: s.substring(i), style: base));
    return TextSpan(children: out);
  }

  Widget _gutter(int i, double w, ColorScheme cs) => Container(
        width: w,
        padding: const EdgeInsets.only(right: 8),
        alignment: Alignment.topRight,
        color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
        child: Text('${i + 1}', style: _mono.copyWith(color: cs.onSurfaceVariant.withValues(alpha: 0.7))),
      );

  Widget _textRow(int i, double gw, ColorScheme cs, {required bool wrap}) {
    final s = _line(i);
    final current = i == _hitLine;
    final row = Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _gutter(i, gw, cs),
      const SizedBox(width: 8),
      Expanded(
        child: Text.rich(_spans(s, _levelColor(s, cs) ?? cs.onSurface, cs, current),
            style: _mono, softWrap: wrap, maxLines: wrap ? null : 1, overflow: TextOverflow.clip),
      ),
    ]);
    return GestureDetector(
      onLongPress: () {
        Clipboard.setData(ClipboardData(text: s));
        toast(context, tr('Linia ${i + 1} copiată', 'Line ${i + 1} copied'), icon: Icons.copy);
      },
      child: Container(color: current ? cs.primary.withValues(alpha: 0.08) : null, child: row),
    );
  }

  Widget _hexRowWidget(int row, ColorScheme cs) {
    final b = _hexRow(row);
    final hex = StringBuffer();
    final asc = StringBuffer();
    for (var k = 0; k < 16; k++) {
      if (k == 8) hex.write(' ');
      if (k < b.length) {
        hex.write(b[k].toRadixString(16).padLeft(2, '0').toUpperCase());
        hex.write(' ');
        final c = b[k];
        asc.writeCharCode(c >= 32 && c < 127 ? c : 0xB7);
      } else {
        hex.write('   ');
      }
    }
    final current = row == _hitLine;
    return Container(
      color: current ? cs.primary.withValues(alpha: 0.12) : null,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Text.rich(
        TextSpan(children: [
          TextSpan(text: (row * 16).toRadixString(16).padLeft(8, '0').toUpperCase(), style: TextStyle(color: cs.onSurfaceVariant.withValues(alpha: 0.7))),
          const TextSpan(text: '  '),
          TextSpan(text: hex.toString()),
          const TextSpan(text: ' '),
          TextSpan(text: asc.toString(), style: TextStyle(color: cs.primary)),
        ]),
        style: _mono,
        maxLines: 1,
        softWrap: false,
      ),
    );
  }

  Widget _body(ColorScheme cs) {
    if (_error != null) return Center(child: Padding(padding: const EdgeInsets.all(24), child: Text(_error!, textAlign: TextAlign.center)));
    if (_raf == null) return const Center(child: CircularProgressIndicator());
    if (_size == 0) return Center(child: Text(tr('Fișier gol', 'Empty file'), style: TextStyle(color: cs.onSurfaceVariant)));
    final cw = _charW(context);
    if (_hex) {
      final rows = (_size + 15) ~/ 16;
      return Scrollbar(
        controller: _v,
        interactive: true,
        thumbVisibility: true,
        child: SingleChildScrollView(
          controller: _h,
          scrollDirection: Axis.horizontal,
          child: SizedBox(
            width: math.max(MediaQuery.sizeOf(context).width, cw * 78 + 16),
            child: ListView.builder(controller: _v, itemExtent: _extent, itemCount: rows, itemBuilder: (_, i) => _hexRowWidget(i, cs)),
          ),
        ),
      );
    }
    final gw = cw * math.max(3, '$_lines'.length) + 14;
    if (_wrap) {
      return Scrollbar(
        controller: _wv,
        child: CustomScrollView(controller: _wv, center: _center, slivers: [
          SliverList(delegate: SliverChildBuilderDelegate((_, i) => _textRow(_anchor - 1 - i, gw, cs, wrap: true), childCount: _anchor)),
          SliverList(
              key: _center,
              delegate: SliverChildBuilderDelegate((_, i) => _textRow(_anchor + i, gw, cs, wrap: true), childCount: math.max(0, _lines - _anchor))),
        ]),
      );
    }
    final chars = math.min(_maxShown, _maxLine ~/ _unit + 2);
    return LayoutBuilder(builder: (context, box) {
      final w = math.max(box.maxWidth, gw + 16 + cw * chars);
      return Scrollbar(
        controller: _v,
        interactive: true,
        thumbVisibility: _lines > 200,
        child: Scrollbar(
          controller: _h,
          notificationPredicate: (n) => n.depth == 0 && n.metrics.axis == Axis.horizontal,
          child: SingleChildScrollView(
            controller: _h,
            scrollDirection: Axis.horizontal,
            child: SizedBox(
              width: w,
              height: box.maxHeight,
              child: ListView.builder(
                controller: _v,
                itemExtent: _extent,
                itemCount: _lines,
                itemBuilder: (_, i) => _textRow(i, gw, cs, wrap: false),
              ),
            ),
          ),
        ),
      );
    });
  }

  Widget _status(ColorScheme cs) {
    final first = _firstVisible;
    final pct = _hex
        ? (_size == 0 ? 0 : ((first * 16) * 100 ~/ _size).clamp(0, 100))
        : (_lines <= 1 ? 100 : (first * 100 ~/ math.max(1, _lines - 1)).clamp(0, 100));
    final where = _hex
        ? 'Offset 0x${(first * 16).toRadixString(16).toUpperCase()}'
        : '${tr('Linia', 'Line')} ${fmtBytesExact(first + 1)} / ${fmtBytesExact(_lines)}${_indexing ? '…' : ''}';
    final style = TextStyle(fontSize: 12, color: cs.onSurfaceVariant, fontFeatures: const [FontFeature.tabularFigures()]);
    return Container(
      height: 28,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(color: cs.surfaceContainer, border: Border(top: BorderSide(color: cs.outlineVariant, width: 0.6))),
      child: Row(children: [
        Text(where, style: style),
        const Spacer(),
        if (_follow) ...[Icon(Icons.fiber_manual_record, size: 9, color: cs.primary), const SizedBox(width: 4), Text(tr('urmăresc', 'following'), style: style), const SizedBox(width: 12)],
        Text('${fmtSize(_size)} · ${_hex ? 'HEX' : encLabel(_enc)} · $pct%', style: style),
      ]),
    );
  }

  PreferredSizeWidget? _searchBar(ColorScheme cs) {
    if (!_searching) return null;
    return PreferredSize(
      preferredSize: const Size.fromHeight(52),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 4, 8),
        child: Row(children: [
          Expanded(
            child: TextField(
              controller: _q,
              focusNode: _qFocus,
              textInputAction: TextInputAction.search,
              onSubmitted: (_) {
                _hit = -1;
                _find();
                _qFocus.requestFocus();
              },
              onChanged: (_) => setState(() => _hit = -1),
              decoration: InputDecoration(
                isDense: true,
                hintText: tr('Caută în fișier', 'Find in file'),
                prefixIcon: _busySearch
                    ? const Padding(padding: EdgeInsets.all(12), child: SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)))
                    : const Icon(Icons.search, size: 20),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
              ),
            ),
          ),
          IconButton(tooltip: tr('Anterior (Shift+F3)', 'Previous (Shift+F3)'), onPressed: () => _find(back: true), icon: const Icon(Icons.keyboard_arrow_up)),
          IconButton(tooltip: tr('Următor (F3)', 'Next (F3)'), onPressed: () => _find(), icon: const Icon(Icons.keyboard_arrow_down)),
          IconButton(tooltip: tr('Închide', 'Close'), onPressed: _closeSearch, icon: const Icon(Icons.close)),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final text = !_hex;
    final wide = MediaQuery.sizeOf(context).width >= 600;
    return Focus(
      focusNode: _focus,
      autofocus: true,
      onKeyEvent: _onKey,
      child: Scaffold(
        appBar: PageBar(
          titleSpacing: 0,
          title: Text(widget.title ?? nameOf(widget.path), maxLines: 1, overflow: TextOverflow.ellipsis, style: titleText),
          bottom: _searchBar(cs),
          actions: [
            IconButton(tooltip: tr('Caută (Ctrl+F)', 'Find (Ctrl+F)'), onPressed: _openSearch, icon: const Icon(Icons.search)),
            if (wide) Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: SegmentedButton<bool>(
                showSelectedIcon: false,
                style: const ButtonStyle(visualDensity: VisualDensity.compact, tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                segments: const [ButtonSegment(value: false, label: Text('Text')), ButtonSegment(value: true, label: Text('Hex'))],
                selected: {_hex},
                onSelectionChanged: (s) => _setHex(s.first),
              ),
            ),
            if (text && wide)
              IconButton(
                tooltip: tr('Încadrare rânduri (W)', 'Word wrap (W)'),
                isSelected: _wrap,
                onPressed: () => _setWrap(!_wrap),
                icon: const Icon(Icons.wrap_text),
              ),
            if (wide) IconButton(
              tooltip: tr('Urmărește sfârșitul (F) — ca tail -f', 'Follow the end (F) — like tail -f'),
              isSelected: _follow,
              onPressed: () {
                setState(() => _follow = !_follow);
                if (_follow) _toEnd();
              },
              icon: const Icon(Icons.vertical_align_bottom),
            ),
            PopupMenuButton<String>(
              onSelected: (v) {
                switch (v) {
                  case 'goto':
                    _gotoLine();
                  case 'top':
                    _toTop();
                  case 'end':
                    _toEnd();
                  case 'hex':
                    _setHex(!_hex);
                  case 'follow':
                    setState(() => _follow = !_follow);
                    if (_follow) _toEnd();
                  case 'log':
                    setState(() => _logColors = !_logColors);
                  case 'wrap':
                    _setWrap(!_wrap);
                  case 'big':
                    setState(() => _font = math.min(24, _font + 1));
                  case 'small':
                    setState(() => _font = math.max(9, _font - 1));
                  case 'edit':
                    widget.onEdit?.call();
                  default:
                    if (v.startsWith('enc:')) _setEnc(TextEnc.values.byName(v.substring(4)));
                }
              },
              itemBuilder: (_) => [
                PopupMenuItem(value: 'goto', child: Text(tr('Mergi la linia… (Ctrl+G)', 'Go to line… (Ctrl+G)'))),
                PopupMenuItem(value: 'top', child: Text(tr('Început (Ctrl+Home)', 'Top (Ctrl+Home)'))),
                PopupMenuItem(value: 'end', child: Text(tr('Sfârșit (End)', 'End (End)'))),
                if (widget.onEdit != null) PopupMenuItem(value: 'edit', child: Text(tr('Editează (F4)', 'Edit (F4)'))),
                const PopupMenuDivider(),
                if (!wide) ...[
                  CheckedPopupMenuItem(value: 'hex', checked: _hex, child: const Text('Hex')),
                  CheckedPopupMenuItem(value: 'follow', checked: _follow, child: Text(tr('Urmărește sfârșitul', 'Follow the end'))),
                ],
                if (text && !wide) CheckedPopupMenuItem(value: 'wrap', checked: _wrap, child: Text(tr('Încadrare rânduri (W)', 'Word wrap (W)'))),
                if (text)
                  CheckedPopupMenuItem(value: 'log', checked: _logColors, child: Text(tr('Culori pentru log (ERROR, WARN)', 'Log colours (ERROR, WARN)'))),
                PopupMenuItem(value: 'big', child: Text(tr('Text mai mare (Ctrl +)', 'Larger text (Ctrl +)'))),
                PopupMenuItem(value: 'small', child: Text(tr('Text mai mic (Ctrl −)', 'Smaller text (Ctrl −)'))),
                if (text) ...[
                  const PopupMenuDivider(),
                  for (final e in TextEnc.values) CheckedPopupMenuItem(value: 'enc:${e.name}', checked: e == _enc, child: Text(encLabel(e))),
                ],
              ],
            ),
          ],
        ),
        body: Column(children: [Expanded(child: ColoredBox(color: cs.surface, child: SelectionContainer.disabled(child: _body(cs)))), _status(cs)]),
      ),
    );
  }
}

// ------------------------------------------------------------ isolates

/// Finds line starts; sends Int64List batches, then [longest, indexedTo, done].
void _indexWorker(List<Object?> a) {
  final send = a[0] as SendPort;
  final path = a[1] as String;
  final from = a[2] as int;
  final unit = a[3] as int;
  final be = a[4] as bool;
  final size = a[5] as int;
  final f = File(path).openSync();
  try {
    f.setPositionSync(from);
    var at = from;
    var last = from;
    var longest = 0;
    final batch = <int>[];
    var sinceSend = 0;
    while (at < size) {
      final chunk = f.readSync(math.min(4 << 20, size - at));
      if (chunk.isEmpty) break;
      final n = chunk.length - chunk.length % unit;
      if (unit == 1) {
        for (var i = 0; i < n; i++) {
          if (chunk[i] == 10) {
            final s = at + i + 1;
            if (s - last > longest) longest = s - last;
            batch.add(s);
            last = s;
          }
        }
      } else {
        for (var i = 0; i + 1 < n; i += 2) {
          if (be ? chunk[i] == 0 && chunk[i + 1] == 10 : chunk[i] == 10 && chunk[i + 1] == 0) {
            final s = at + i + 2;
            if (s - last > longest) longest = s - last;
            batch.add(s);
            last = s;
          }
        }
      }
      at += n;
      sinceSend += n;
      if (sinceSend >= 8 << 20 || at >= size) {
        if (batch.isNotEmpty) send.send(Int64List.fromList(batch));
        batch.clear();
        send.send([longest, at, false]);
        sinceSend = 0;
      }
    }
    if (size - last > longest) longest = size - last;
    // A final line break doesn't start a new (empty) line.
    if (batch.isNotEmpty && batch.last >= size) batch.removeLast();
    if (batch.isNotEmpty) send.send(Int64List.fromList(batch));
    send.send([longest, at, true]);
  } finally {
    f.closeSync();
  }
}

/// Byte offset of [needle] from [start] (ASCII letters ignore case), or -1.
int _search(String path, List<int> needle, int start, bool back) {
  if (needle.isEmpty) return -1;
  int fold(int c) => c >= 65 && c <= 90 ? c + 32 : c;
  final n = needle.map(fold).toList();
  final f = File(path).openSync();
  try {
    final size = f.lengthSync();
    const block = 4 << 20;
    final over = n.length - 1;
    if (!back) {
      var at = math.max(0, start);
      while (at < size) {
        f.setPositionSync(at);
        final b = f.readSync(math.min(block + over, size - at));
        for (var i = 0; i + n.length <= b.length; i++) {
          if (fold(b[i]) != n[0]) continue;
          var k = 1;
          while (k < n.length && fold(b[i + k]) == n[k]) {
            k++;
          }
          if (k == n.length) return at + i;
        }
        if (b.length < block + over) break;
        at += block;
      }
    } else {
      var end = math.min(size, start + n.length);
      while (end > 0) {
        final from = math.max(0, end - block - over);
        f.setPositionSync(from);
        final b = f.readSync(end - from);
        for (var i = b.length - n.length; i >= 0; i--) {
          if (fold(b[i]) != n[0]) continue;
          var k = 1;
          while (k < n.length && fold(b[i + k]) == n[k]) {
            k++;
          }
          if (k == n.length && from + i <= start) return from + i;
        }
        if (from == 0) break;
        end = from + over;
      }
    }
    return -1;
  } finally {
    f.closeSync();
  }
}
