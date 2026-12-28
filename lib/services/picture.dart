import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:pdfrx/pdfrx.dart';

import '../core/file_types.dart';
import '../core/format.dart';
import '../core/text_encoding.dart';
import '../models/entry.dart';
import 'engine.dart';
import 'fs.dart';
import 'office.dart';
import 'render.dart';
import 'vfs.dart';
import 'vfs_zip.dart';
import 'win.dart';
import 'zip.dart';

/// A decoded picture with the size of the original. The image belongs to the
/// cache: use [ui.Image.clone] to keep it on screen.
class Picture {
  Picture(this.image, this.width, this.height, {this.facts = const {}});
  final ui.Image image;
  final int width, height;
  final Map<String, String> facts;

  /// Decoded smaller than the original.
  bool get reduced => image.width < width;
}

const _models = {'stl', '3mf'};

/// Anything the picture viewer opens (with zoom, rotate, 1:1).
bool isPicture(String name) => kindOf(name) == Kind.image || _models.contains(extOf(name));

Future<ui.Image> _fromRaw(Uint8List px, int w, int h, ui.PixelFormat f) {
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, w, h, f, c.complete);
  return c.future;
}

/// Decodes an ordinary image, no larger than [box] pixels (0 = full size).
Future<Picture> decodeImage(Uint8List bytes, int box) async {
  final buf = await ui.ImmutableBuffer.fromUint8List(bytes);
  final d = await ui.ImageDescriptor.encoded(buf);
  final w = d.width, h = d.height;
  final k = box > 0 ? box / math.max(w, h) : 1.0;
  final codec = k < 1 ? await d.instantiateCodec(targetWidth: math.max(1, (w * k).round()), targetHeight: math.max(1, (h * k).round())) : await d.instantiateCodec();
  final frame = await codec.getNextFrame();
  codec.dispose();
  d.dispose();
  buf.dispose();
  return Picture(frame.image, w, h);
}

Future<Picture?> _fromWindows(Future<RawPicture?> f) async {
  final r = await f;
  if (r == null) return null;
  return Picture(await _fromRaw(r.bgra, r.w, r.h, ui.PixelFormat.bgra8888), r.w, r.h);
}

/// The full-size JPEG inside a RAW file: no codec needed, and at once.
Future<Picture?> _camera(String path, int box) async {
  try {
    final c = await cameraJpeg(path);
    if (c == null || math.max(c.w, c.h) < 1000) return null;
    final p = await decodeImage(c.jpeg, box);
    // A JPEG with its own EXIF was already turned by the decoder.
    final own = c.jpeg.length > 12 && c.jpeg[3] == 0xE1 && c.jpeg[6] == 0x45 && c.jpeg[7] == 0x78;
    final quarter = own ? 0 : const {6: 1, 3: 2, 8: 3}[c.turn] ?? 0;
    if (quarter == 0) return p;
    final side = quarter.isOdd, w = p.image.width, h = p.image.height;
    final img = await _paint(side ? h : w, side ? w : h, (g) => g
      ..translate(quarter == 3 ? 0 : (side ? h : w).toDouble(), quarter == 1 ? 0 : (side ? w : h).toDouble())
      ..rotate(quarter * math.pi / 2)
      ..drawImage(p.image, Offset.zero, Paint()));
    p.image.dispose();
    return Picture(img, side ? p.height : p.width, side ? p.width : p.height);
  } catch (_) {
    return null;
  }
}

Future<Picture?> _rendered(Rendered? r, [Map<String, String> facts = const {}]) async =>
    r == null ? null : Picture(await _fromRaw(r.rgba, r.w, r.h, ui.PixelFormat.rgba8888), r.fullW, r.fullH, facts: facts);

Future<Rendered?> _psd(String p, int box) => Isolate.run(() => renderPsd(p, box));
Future<({Rendered image, int triangles})?> _stl(String p, int box) => Isolate.run(() => renderStl(p, box));
Future<List<Float32List>> _dxf(String p) => Isolate.run(() => readDxf(p));
Future<Uint8List?> _embedded(String p) => Isolate.run(() => embeddedPreview(p));

Future<Picture?> _drawDxf(String path, int box) async {
  final lines = await _dxf(path);
  if (lines.isEmpty) return null;
  var x0 = double.infinity, y0 = double.infinity, x1 = -x0, y1 = -y0;
  for (final l in lines) {
    for (var i = 0; i + 1 < l.length; i += 2) {
      x0 = math.min(x0, l[i]);
      x1 = math.max(x1, l[i]);
      y0 = math.min(y0, l[i + 1]);
      y1 = math.max(y1, l[i + 1]);
    }
  }
  final span = math.max(x1 - x0, y1 - y0);
  if (!(span > 0)) return null;
  final pad = box * 0.03, s = (box - 2 * pad) / span;
  final w = ((x1 - x0) * s + 2 * pad).ceil(), h = ((y1 - y0) * s + 2 * pad).ceil();
  final rec = ui.PictureRecorder();
  final c = ui.Canvas(rec)..drawRect(Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()), Paint()..color = const Color(0xFFFFFFFF));
  final pen = Paint()
    ..style = PaintingStyle.stroke
    ..color = const Color(0xFF1D2733)
    ..strokeWidth = math.max(1, box / 900)
    ..strokeCap = StrokeCap.round;
  for (final l in lines) {
    final p = Float32List(l.length);
    for (var i = 0; i + 1 < l.length; i += 2) {
      p[i] = (l[i] - x0) * s + pad;
      p[i + 1] = (l[i + 1] - y0) * s + pad;
    }
    c.drawRawPoints(ui.PointMode.polygon, p, pen);
  }
  final pic = rec.endRecording();
  final img = await pic.toImage(w, h);
  pic.dispose();
  return Picture(img, w, h);
}

Future<Picture?> _drawSvg(String path, int box) async {
  final info = await vg.loadPicture(SvgFileLoader(File(path)), null);
  try {
    final k = box / math.max(info.size.width, info.size.height);
    final w = math.max(1, (info.size.width * k).round()), h = math.max(1, (info.size.height * k).round());
    final rec = ui.PictureRecorder();
    ui.Canvas(rec)
      ..scale(k)
      ..drawPicture(info.picture);
    final p = rec.endRecording();
    final img = await p.toImage(w, h);
    p.dispose();
    return Picture(img, info.size.width.round(), info.size.height.round());
  } finally {
    info.picture.dispose();
  }
}

Future<Picture?> _drawPdf(String path, int box) async {
  await pdfrxFlutterInitialize();
  final doc = await PdfDocument.openFile(path);
  try {
    final p = doc.pages.first;
    final k = box / math.max(p.width, p.height);
    final r = await p.render(fullWidth: p.width * k, fullHeight: p.height * k, backgroundColor: 0xFFFFFFFF);
    if (r == null) return null;
    final img = await _fromRaw(Uint8List.fromList(r.pixels), r.width, r.height, ui.PixelFormat.bgra8888);
    r.dispose();
    return Picture(img, img.width, img.height);
  } finally {
    await doc.dispose();
  }
}

/// The first lines of a text, on a small white page.
Future<Picture?> _drawText(String path, int box) async {
  final f = await File(path).open();
  final Uint8List b;
  try {
    b = await f.read(1600);
  } finally {
    await f.close();
  }
  if (b.isEmpty || looksBinary(b)) return null;
  final w = (box * 0.76).round(), h = box;
  final rec = ui.PictureRecorder();
  final c = ui.Canvas(rec)..drawRect(Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()), Paint()..color = const Color(0xFFFFFFFF));
  final tp = TextPainter(
    text: TextSpan(
        text: utf8.decode(b, allowMalformed: true).replaceAll('\t', '  ').replaceAll('\r', ''),
        style: TextStyle(fontFamily: 'monospace', fontFamilyFallback: const ['Consolas', 'Courier New'], fontSize: box / 21, height: 1.35, color: const Color(0xFF4A5666))),
    textDirection: TextDirection.ltr,
    maxLines: 15,
  )..layout(maxWidth: w * 2.0);
  c.clipRect(Rect.fromLTWH(w * 0.08, h * 0.07, w * 0.88, h * 0.88));
  tp.paint(c, Offset(w * 0.08, h * 0.07));
  tp.dispose();
  final p = rec.endRecording();
  final img = await p.toImage(w, h);
  p.dispose();
  return Picture(img, w, h);
}

/// Loads any picture for the viewer. [box] limits the pixels decoded (0 =
/// everything). Null when nothing on this computer can show the format.
Future<Picture?> loadPicture(String path, int box) async {
  final ext = extOf(nameOf(path));
  final px = box == 0 ? 4096 : box;
  Future<Picture?> windows() => Platform.isWindows ? _fromWindows(winPicture(path, math.min(px, 2560))) : Future.value();
  Future<Picture?> inside() async {
    final b = await _embedded(path);
    return b == null ? null : decodeImage(b, 0);
  }

  Future<Picture?> engine() => engineReady ? _fromWindows(enginePicture(path, math.min(px, 3000)).catchError((Object _) => null)) : Future.value();
  if (engineReady && cameraRaw.contains(ext)) {
    final p = await _camera(path, box);
    if (p != null) return p;
  }

  switch (ext) {
    case 'svg':
      return _drawSvg(path, px);
    case 'psd' || 'psb':
      return await _rendered(await _psd(path, px).catchError((Object _) => null)) ?? await engine() ?? await windows();
    case 'stl':
      final r = await _stl(path, math.min(px, 1400));
      return r == null ? null : _rendered(r.image, {'triangles': '${r.triangles}'});
    case 'dxf':
      return await _drawDxf(path, math.max(px, 2000)) ?? await windows();
    case 'wmf' || 'emf':
      return Platform.isWindows ? await _fromWindows(winMetafile(path, math.min(px, 2400))) ?? await windows() : null;
    case 'ai' when !isPdfInside(path):
      return await engine() ?? await windows();
    case 'cdr' || 'cdt' || '3mf':
      if (engineReads(path)) {
        final page = await _fromWindows(engineThumb(path, px).catchError((Object _) => null));
        if (page != null) return page;
      }
      final a = await windows(), b = await inside().catchError((Object _) => null);
      // Whichever is sharper: CorelDRAW's handler or the picture in the file.
      return a == null || (b != null && b.width > a.width) ? b ?? a : a;
    case 'eps':
      final w = await engine() ?? await windows();
      if (w != null || !Platform.isWindows) return w;
      final t = epsTiff(path);
      if (t == null) return null;
      final tmp = File('${Directory.systemTemp.path}/nc_eps_${path.hashCode.toUnsigned(32)}.tif')..writeAsBytesSync(t);
      try {
        return await _fromWindows(winPicture(np(tmp.path), math.min(px, 2560)));
      } finally {
        try {
          tmp.deleteSync();
        } catch (_) {}
      }
  }
  if (plainImages.contains(ext)) {
    try {
      return await decodeImage(await File(path).readAsBytes(), box);
    } catch (_) {
      // HEIC, AVIF… : Windows may have the codec.
    }
  }
  return windows();
}

// ---------------------------------- drawn when Windows has no thumbnail

Future<ui.Image> _paint(int w, int h, void Function(ui.Canvas c) draw) async {
  final rec = ui.PictureRecorder();
  draw(ui.Canvas(rec));
  final p = rec.endRecording();
  final img = await p.toImage(w, h);
  p.dispose();
  return img;
}

void _text(ui.Canvas c, String s, Offset at, TextStyle style, {double width = double.infinity, int lines = 1, bool centre = false}) {
  final tp = TextPainter(text: TextSpan(text: s, style: style), textDirection: TextDirection.ltr, maxLines: lines, ellipsis: lines == 1 ? '' : null, textAlign: centre ? TextAlign.center : TextAlign.start)
    ..layout(minWidth: centre && width.isFinite ? width : 0, maxWidth: width);
  tp.paint(c, at);
  tp.dispose();
}

/// One colour all over (a stored preview of nothing).
Future<bool> _blank(ui.Image i) async {
  final d = await i.toByteData();
  if (d == null) return false;
  final b = d.buffer.asUint8List();
  // The edge may carry a border, so only the inside counts.
  final mx = i.width ~/ 12, my = i.height ~/ 12, at = (my * i.width + mx) * 4;
  for (var y = my; y < i.height - my; y++) {
    for (var x = mx; x < i.width - mx; x++) {
      final o = (y * i.width + x) * 4;
      if ((b[o] - b[at]).abs() + (b[o + 1] - b[at + 1]).abs() + (b[o + 2] - b[at + 2]).abs() > 24) return false;
    }
  }
  return true;
}

final _face = Platform.isWindows ? 'Segoe UI' : 'Roboto';

const _ink = Color(0xFF2A3340), _soft = Color(0xFF6B7686), _rule = Color(0xFFD5DBE3), _white = Color(0xFFFFFFFF);

final _fonts = <String>{};

/// A font shows itself: "Aa" and a few letters.
Future<ui.Image> _drawFont(String path, int px) async {
  final fam = 'thumb_${path.hashCode.toUnsigned(32)}_${File(path).lastModifiedSync().millisecondsSinceEpoch}';
  if (_fonts.add(fam)) await ui.loadFontFromList(await File(path).readAsBytes(), fontFamily: fam);
  final s = px.toDouble();
  return _paint(px, px, (c) {
    c.drawRect(Rect.fromLTWH(0, 0, s, s), Paint()..color = _white);
    _text(c, 'Aa', Offset(s * 0.05, s * 0.13), TextStyle(fontFamily: fam, fontSize: s * 0.42, height: 1.15, color: _ink), width: s * 0.9, centre: true);
    _text(c, 'abcdefg 123', Offset(s * 0.05, s * 0.72), TextStyle(fontFamily: fam, fontSize: s * 0.115, height: 1.2, color: _soft), width: s * 0.9, centre: true);
  });
}

Future<({Uint8List? cover, List<double> peaks})> _audio(String p) => Isolate.run(() => readAudio(p, 26));

/// The cover when the file has one, otherwise the shape of the sound.
Future<ui.Image?> _drawAudio(String path, int px) async {
  final a = await _audio(path);
  if (a.cover != null) {
    try {
      return (await decodeImage(a.cover!, px)).image;
    } catch (_) {}
  }
  if (a.peaks.isEmpty) return null;
  final s = px.toDouble();
  return _paint(px, px, (c) {
    c.drawRect(Rect.fromLTWH(0, 0, s, s), Paint()..color = const Color(0xFFF1EBFA));
    final step = s * 0.84 / a.peaks.length;
    final pen = Paint()
      ..color = const Color(0xFF8E5BD8)
      ..strokeCap = StrokeCap.round
      ..strokeWidth = step * 0.58;
    for (final (i, v) in a.peaks.indexed) {
      final x = s * 0.08 + step * (i + 0.5), h = math.max(0.01, v) * s * 0.29;
      c.drawLine(Offset(x, s / 2 - h), Offset(x, s / 2 + h), pen);
    }
  });
}

/// First cells of a workbook, first lines of a document or first slide.
Future<ui.Image?> _drawOffice(OfficeContent o, int px) {
  final s = px.toDouble();
  if (o.sheets.isNotEmpty) {
    final rows = o.sheets.first.rows.where((r) => r.any((c) => c.trim().isNotEmpty)).take(11).toList();
    if (rows.isEmpty) return Future.value();
    // Columns that hold something, as wide as their text.
    final n = rows.fold(0, (m, r) => math.max(m, r.length));
    final cols = [for (var i = 0; i < n; i++) if (rows.any((r) => i < r.length && r[i].trim().isNotEmpty)) i].take(5).toList();
    final wide = [for (final i in cols) rows.fold(4, (m, r) => math.max(m, i < r.length ? r[i].length : 0)).clamp(4, 16)];
    final total = wide.fold(0, (a, b) => a + b);
    final unit = math.max(s / total, s * 0.042);
    final h = s / 11, fs = s * 0.058;
    return _paint(px, px, (c) {
      c
        ..clipRect(Rect.fromLTWH(0, 0, s, s))
        ..drawRect(Rect.fromLTWH(0, 0, s, s), Paint()..color = _white)
        ..drawRect(Rect.fromLTWH(0, 0, s, h), Paint()..color = const Color(0xFFDDF0E5));
      final line = Paint()
        ..color = _rule
        ..strokeWidth = math.max(1, s / 256);
      for (var y = 1; y <= 11; y++) {
        c.drawLine(Offset(0, y * h), Offset(s, y * h), line);
      }
      var x = 0.0;
      for (final (k, i) in cols.indexed) {
        final w = wide[k] * unit;
        for (final (y, r) in rows.indexed) {
          final t = i < r.length ? r[i].trim() : '';
          if (t.isEmpty) continue;
          final num = y > 0 && double.tryParse(t.replaceAll(RegExp(r'[\s.,%]'), '')) != null;
          c
            ..save()
            ..clipRect(Rect.fromLTWH(x, y * h, w - s * 0.012, h));
          final tp = TextPainter(
              text: TextSpan(text: t, style: TextStyle(fontFamily: _face, fontSize: fs, color: _ink, fontWeight: y == 0 ? FontWeight.w700 : FontWeight.w400)), textDirection: TextDirection.ltr, maxLines: 1)
            ..layout();
          tp
            ..paint(c, Offset(num ? math.max(x, x + w - tp.width - s * 0.025) : x + s * 0.02, y * h + (h - tp.height) / 2))
            ..dispose();
          c.restore();
        }
        x += w;
        c.drawLine(Offset(x, 0), Offset(x, s), line);
      }
    });
  }
  if (o.slides.isNotEmpty) {
    final t = o.slides.first.paragraphs.where((p) => p.trim().isNotEmpty).toList();
    if (t.isEmpty) return Future.value();
    final h = (s * 0.62).round();
    return _paint(px, h, (c) {
      c
        ..drawRect(Rect.fromLTWH(0, 0, s, h.toDouble()), Paint()..color = _white)
        ..drawRect(Rect.fromLTWH(0, 0, s * 0.03, h.toDouble()), Paint()..color = const Color(0xFFD9622B));
      _text(c, t.first, Offset(s * 0.09, h * 0.18), TextStyle(fontFamily: _face, fontSize: s * 0.1, height: 1.15, fontWeight: FontWeight.w700, color: _ink), width: s * 0.84, lines: 2);
      _text(c, t.skip(1).take(3).join('\n'), Offset(s * 0.09, h * 0.62), TextStyle(fontFamily: _face, fontSize: s * 0.055, height: 1.3, color: _soft), width: s * 0.84, lines: 3);
    });
  }
  final p = o.paras.where((p) => p.text.trim().isNotEmpty).take(16).toList();
  if (p.isEmpty) return Future.value();
  final w = px * 0.72;
  return _paint(w.round(), px, (c) {
    c
      ..drawRect(Rect.fromLTWH(0, 0, w, s), Paint()..color = _white)
      ..clipRect(Rect.fromLTWH(0, 0, w, s * 0.95));
    final tp = TextPainter(
        text: TextSpan(children: [
          for (final x in p)
            TextSpan(text: '${x.bullet ? '• ' : ''}${x.text}\n', style: TextStyle(fontFamily: _face, fontSize: s * (x.heading > 0 ? 0.058 : 0.04), height: 1.45, fontWeight: x.heading > 0 ? FontWeight.w700 : FontWeight.w400, color: _ink)),
        ]),
        textDirection: TextDirection.ltr)
      ..layout(maxWidth: w * 0.82);
    tp
      ..paint(c, Offset(w * 0.09, s * 0.06))
      ..dispose();
  });
}

// ------------------------------------------------------ viewer's cache

/// The last pictures seen and the ones next to them, so going from one to
/// the next is instant.
class PictureCache {
  final _m = <String, Future<Picture?>>{};
  static const _keep = 7;

  Future<Picture?> get(String path, int box) {
    final key = '$path|$box';
    final hit = _m.remove(key);
    if (hit != null) return _m[key] = hit; // most recent last
    final f = loadPicture(path, box);
    _m[key] = f;
    f.ignore();
    while (_m.length > _keep) {
      _m.remove(_m.keys.first)!.then((p) => p?.image.dispose(), onError: (_) {});
    }
    return f;
  }

  void clear() {
    for (final f in _m.values) {
      f.then((p) => p?.image.dispose(), onError: (_) {});
    }
    _m.clear();
  }
}

// ---------------------------------------------------------- thumbnails

/// Thumbnails for the desktop panels: any format, four at a time, newest
/// request first, kept in memory.
class Thumbs {
  final _done = LinkedHashMap<String, ui.Image?>();
  final _wait = <(String, Entry, int, Completer<ui.Image?>, bool Function())>[];
  int _busy = 0;
  static const _max = 700;

  static String key(Entry e, int px) => '${e.path}|${e.modified.millisecondsSinceEpoch}|${e.size}|$px';

  bool has(String k) => _done.containsKey(k);
  ui.Image? peek(String k) {
    if (!_done.containsKey(k)) return null;
    final v = _done.remove(k);
    _done[k] = v;
    return v;
  }

  Future<ui.Image?> get(Entry e, int px, bool Function() alive) {
    final c = Completer<ui.Image?>();
    _wait.add((key(e, px), e, px, c, alive));
    _pump();
    return c.future;
  }

  void _pump() {
    while (_busy < 4 && _wait.isNotEmpty) {
      final (k, e, px, c, alive) = _wait.removeLast();
      if (!alive()) {
        c.complete(null);
        continue;
      }
      if (_done.containsKey(k)) {
        c.complete(_done[k]);
        continue;
      }
      _busy++;
      _make(e, px).timeout(const Duration(seconds: 20)).catchError((Object _) => null).then((img) {
        _done[k] = img;
        while (_done.length > _max) {
          _done.remove(_done.keys.first)?.dispose();
        }
        c.complete(img);
        _busy--;
        _pump();
      });
    }
  }

  Future<ui.Image?> _make(Entry e, int px) async {
    final ext = e.ext;
    if (isRemote(e.path)) {
      // Inside an archive: unpacked in memory. Nothing is downloaded.
      final v = vfsFor(e.path);
      if (v is! ZipVfs || !plainImages.contains(ext) || e.size > 24 << 20) return null;
      final s = await v.source(e);
      if (s == null) return null;
      return (await decodeImage(await _zipBytes(s.$1, s.$2), px)).image;
    }
    if (isTextKind(e.kind)) return (await _drawText(e.path, px))?.image;
    if (engineReads(e.path) && e.size < 200 << 20) {
      final p = await _fromWindows(engineThumb(e.path, px).catchError((Object _) => null));
      if (p != null) return p.image;
    }
    if (engineReady && (cameraRaw.contains(ext) || ext == 'eps' || (ext == 'ai' && !isPdfInside(e.path)))) {
      final p = await loadPicture(e.path, px);
      if (p != null) return p.image;
    }
    if (Platform.isWindows && ext != 'svg' && ext != 'stl' && ext != 'dxf') {
      final w = await _fromWindows(winPicture(e.path, px));
      if (w != null) return w.image;
    }
    if (ext == 'pdf' || (ext == 'ai' && isPdfInside(e.path))) return (await _drawPdf(e.path, px))?.image;
    if (isPicture(e.name)) return (await loadPicture(e.path, px))?.image;
    if (const {Kind.doc, Kind.sheet, Kind.slides}.contains(e.kind) || const {'epub', 'kra', 'sketch'}.contains(ext)) {
      final b = await _embedded(e.path);
      if (b != null) {
        final img = (await decodeImage(b, px)).image;
        // Some programs store an empty page as the preview.
        if (!officeExts.contains(ext) || !await _blank(img)) return img;
        img.dispose();
      }
      return officeExts.contains(ext) && e.size < 20 << 20 ? _drawOffice(await readOffice(e.path), px) : null;
    }
    if (const {'ttf', 'otf', 'ttc'}.contains(ext)) return _drawFont(e.path, px);
    if (e.kind == Kind.audio) return _drawAudio(e.path, px);
    return null;
  }
}

Future<Uint8List> _zipBytes(String zip, ZipEntry e) => Isolate.run(() => zipBytes(zip, e));

final thumbs = Thumbs();

/// Types worth asking a thumbnail for.
bool canThumb(Entry e) =>
    !e.isDir &&
    e.size > 0 &&
    (isPicture(e.name) ||
        isTextKind(e.kind) ||
        const {Kind.video, Kind.audio, Kind.pdf, Kind.doc, Kind.sheet, Kind.slides}.contains(e.kind) ||
        const {'ttf', 'otf', 'ttc', 'epub', 'kra', 'sketch', 'lnk', 'url'}.contains(e.ext));
