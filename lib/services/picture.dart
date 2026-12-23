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
import 'fs.dart';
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

  switch (ext) {
    case 'svg':
      return _drawSvg(path, px);
    case 'psd' || 'psb':
      return await _rendered(await _psd(path, px)) ?? await windows();
    case 'stl':
      final r = await _stl(path, math.min(px, 1400));
      return r == null ? null : _rendered(r.image, {'triangles': '${r.triangles}'});
    case 'dxf':
      return await _drawDxf(path, math.max(px, 2000)) ?? await windows();
    case 'wmf' || 'emf':
      return Platform.isWindows ? await _fromWindows(winMetafile(path, math.min(px, 2400))) ?? await windows() : null;
    case 'cdr' || '3mf':
      final a = await windows(), b = await inside().catchError((Object _) => null);
      // Whichever is sharper: CorelDRAW's handler or the picture in the file.
      return a == null || (b != null && b.width > a.width) ? b ?? a : a;
    case 'eps':
      final w = await windows();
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
    if (Platform.isWindows && ext != 'svg' && ext != 'stl' && ext != 'dxf') {
      final w = await _fromWindows(winPicture(e.path, px));
      if (w != null) return w.image;
    }
    if (ext == 'pdf' || (ext == 'ai' && isPdfInside(e.path))) return (await _drawPdf(e.path, px))?.image;
    if (isPicture(e.name)) return (await loadPicture(e.path, px))?.image;
    if (const {Kind.doc, Kind.sheet, Kind.slides}.contains(e.kind) || const {'epub', 'kra', 'sketch'}.contains(ext)) {
      final b = await _embedded(e.path);
      return b == null ? null : (await decodeImage(b, px)).image;
    }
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
