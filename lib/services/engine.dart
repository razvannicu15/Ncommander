// Windows: the document engine shared with Viewix2 (ncview.dll, beside the
// program). It draws the pages of Office, OpenDocument, RTF, Visio and
// CorelDRAW files, and EPS, AI, PSD and camera pictures, without the programs
// that made them. Everything here falls back to null when the DLL is missing.
import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../core/format.dart';
import 'win.dart';

/// Types shown as pages.
const engineDocs = {
  'docx', 'docm', 'dotx', 'dotm', 'doc', 'dot', 'odt', 'rtf', //
  'xlsx', 'xlsm', 'xltx', 'xltm', 'xlsb', 'xls', 'xlt', 'ods',
  'pptx', 'pptm', 'ppsx', 'ppsm', 'potx', 'potm', 'ppt', 'pps', 'pot', 'odp',
  'vsd', 'vsdx', 'cdr', 'cdt',
};
const cameraRaw = {'dng', 'cr2', 'cr3', 'nef', 'arw', 'orf', 'rw2', 'raf'};

/// Where the DLL is; tests point it elsewhere.
String enginePath = '$programDir/ncview.dll';
final bool engineReady = Platform.isWindows && File(enginePath).existsSync();

bool engineReads(String name) => engineReady && engineDocs.contains(extOf(name));

class _Api {
  _Api(String path) : _l = DynamicLibrary.open(path);
  final DynamicLibrary _l;
  late final open = _l.lookupFunction<Pointer<Void> Function(Pointer<Utf16>, Int32, Int32, Int32), Pointer<Void> Function(Pointer<Utf16>, int, int, int)>('ncv_open');
  late final pages = _l.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('ncv_pages');
  late final finish = _l.lookupFunction<Int32 Function(Pointer<Void>, Int32), int Function(Pointer<Void>, int)>('ncv_finish');
  late final size =
      _l.lookupFunction<Int32 Function(Pointer<Void>, Int32, Pointer<Float>, Pointer<Float>), int Function(Pointer<Void>, int, Pointer<Float>, Pointer<Float>)>('ncv_size');
  late final chapter = _l.lookupFunction<Int32 Function(Pointer<Void>, Int32, Pointer<Utf16>, Int32, Pointer<Int32>),
      int Function(Pointer<Void>, int, Pointer<Utf16>, int, Pointer<Int32>)>('ncv_chapter');
  late final render = _l.lookupFunction<Pointer<Uint8> Function(Pointer<Void>, Int32, Int32, Int32, Pointer<Int32>, Pointer<Int32>, Pointer<Float>, Int32),
      Pointer<Uint8> Function(Pointer<Void>, int, int, int, Pointer<Int32>, Pointer<Int32>, Pointer<Float>, int)>('ncv_render');
  late final stop = _l.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('ncv_stop');
  late final close = _l.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('ncv_close');
  late final picture = _l.lookupFunction<Pointer<Uint8> Function(Pointer<Utf16>, Int32, Int32, Pointer<Int32>, Pointer<Int32>, Int32),
      Pointer<Uint8> Function(Pointer<Utf16>, int, int, Pointer<Int32>, Pointer<Int32>, int)>('ncv_picture');
  late final camera = _l.lookupFunction<
      Int32 Function(Pointer<Utf16>, Pointer<Int64>, Pointer<Int64>, Pointer<Int32>, Pointer<Int32>, Pointer<Int32>),
      int Function(Pointer<Utf16>, Pointer<Int64>, Pointer<Int64>, Pointer<Int32>, Pointer<Int32>, Pointer<Int32>)>('ncv_camera');
  late final free = _l.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('ncv_free');

  RawPicture? _take(Pointer<Uint8> p, int w, int h) {
    if (p == nullptr) return null;
    final bgra = Uint8List.fromList(p.asTypedList(w * h * 4));
    free(p.cast());
    return (w: w, h: h, bgra: bgra);
  }

  ({RawPicture px, double points})? draw(Pointer<Void> doc, int page, int w, int h, int budget) => using((a) {
        final ow = a<Int32>(), oh = a<Int32>(), pts = a<Float>();
        final r = _take(render(doc, page, w, h, ow, oh, pts, budget), ow.value, oh.value);
        return r == null ? null : (px: r, points: pts.value);
      });
}

/// The first page, at most [px] on a side. For thumbnails.
Future<RawPicture?> engineThumb(String path, int px) {
  final dll = enginePath;
  return Isolate.run(() => using((a) {
        final api = _Api(dll);
        // A small view keeps the text of worksheets large enough to recognise.
        final doc = api.open(winPath(path).toNativeUtf16(allocator: a), 390, 300, 6000);
        if (doc == nullptr) return null;
        try {
          return api.draw(doc, 0, px, px, 6000)?.px;
        } finally {
          api.close(doc);
        }
      }));
}

/// EPS, older AI, PSD and PSB as one picture, at most [px] on a side.
Future<RawPicture?> enginePicture(String path, int px) {
  final dll = enginePath;
  return Isolate.run(() => using((a) {
        final api = _Api(dll);
        final w = a<Int32>(), h = a<Int32>();
        final p = api.picture(winPath(path).toNativeUtf16(allocator: a), px, px, w, h, 15000);
        return api._take(p, w.value, h.value);
      }));
}

/// The JPEG the camera saved inside its RAW file, and its EXIF rotation.
Future<({Uint8List jpeg, int w, int h, int turn})?> cameraJpeg(String path) {
  final dll = enginePath;
  return Isolate.run(() => using((a) {
        final api = _Api(dll);
        final at = a<Int64>(), n = a<Int64>(), w = a<Int32>(), h = a<Int32>(), turn = a<Int32>();
        if (api.camera(winPath(path).toNativeUtf16(allocator: a), at, n, w, h, turn) == 0) return null;
        final f = File(path).openSync();
        try {
          f.setPositionSync(at.value);
          return (jpeg: f.readSync(n.value), w: w.value, h: h.value, turn: turn.value);
        } finally {
          f.closeSync();
        }
      }));
}

/// A document kept open while it is on screen, on its own isolate.
class EngineDoc {
  EngineDoc._(this._to, this._address, this.pages, this.sheets, this.sizes);
  final SendPort _to;
  final int _address;

  /// Pages found so far; [finish] reads the rest.
  int pages;

  /// Worksheet names and the page each starts at.
  List<(String, int)> sheets;

  /// Known page sizes, in points.
  List<(double, double)?> sizes;

  static Future<EngineDoc?> open(String path, {required double viewW, required double viewH}) async {
    final from = ReceivePort();
    await Isolate.spawn(_serve, (from.sendPort, enginePath, path, viewW.round(), viewH.round()));
    final r = await from.first;
    if (r is! List) return null;
    return EngineDoc._(r[0] as SendPort, r[1] as int, r[2] as int, r[3] as List<(String, int)>, r[4] as List<(double, double)?>);
  }

  Future<Object?> _ask(List<Object?> what) async {
    final back = ReceivePort();
    _to.send([back.sendPort, ...what]);
    return back.first;
  }

  /// [page] drawn to fit [w] x [h] pixels.
  Future<({RawPicture px, double points})?> render(int page, int w, int h) async {
    if (_closed) return null;
    final r = await _ask(['render', page, w, h]);
    if (r is! List) return null;
    return (px: (w: r[0] as int, h: r[1] as int, bgra: (r[2] as TransferableTypedData).materialize().asUint8List()), points: r[3] as double);
  }

  Future<void> finish() async {
    if (_closed) return;
    final r = await _ask(['finish']);
    if (r is! List) return;
    pages = r[0] as int;
    sheets = r[1] as List<(String, int)>;
    sizes = r[2] as List<(double, double)?>;
  }

  bool _closed = false;
  void close() {
    if (_closed) return;
    _closed = true;
    // Interrupts a page being drawn; the isolate then closes the file.
    _Api(enginePath).stop(Pointer.fromAddress(_address));
    _to.send(null);
  }

  static Future<void> _serve((SendPort, String, String, int, int) start) async {
    final (to, dll, path, w, h) = start;
    final _Api api;
    final Pointer<Void> doc;
    try {
      api = _Api(dll);
      doc = using((a) => api.open(winPath(path).toNativeUtf16(allocator: a), w, h, 30000));
    } catch (_) {
      to.send(null);
      return;
    }
    if (doc == nullptr) {
      to.send(null);
      return;
    }
    List<(String, int)> sheets() => using((a) {
          final name = a<Uint16>(260).cast<Utf16>(), page = a<Int32>();
          return [for (var i = 0; api.chapter(doc, i, name, 260, page) != 0; i++) (name.toDartString(), page.value)];
        });
    List<(double, double)?> sizes(int n) => using((a) {
          final w = a<Float>(), h = a<Float>();
          return [for (var i = 0; i < n; i++) api.size(doc, i, w, h) != 0 ? (w.value, h.value) : null];
        });
    final inbox = ReceivePort();
    final n = api.pages(doc).abs();
    to.send([inbox.sendPort, doc.address, n, sheets(), sizes(n)]);
    await for (final m in inbox) {
      if (m == null) break;
      final q = m as List;
      final back = q[0] as SendPort;
      try {
        if (q[1] == 'finish') {
          final n = api.finish(doc, 30000).abs();
          back.send(n == 0 ? null : [n, sheets(), sizes(n)]);
        } else {
          final r = api.draw(doc, q[2] as int, q[3] as int, q[4] as int, 20000);
          back.send(r == null ? null : [r.px.w, r.px.h, TransferableTypedData.fromList([r.px.bgra]), r.points]);
        }
      } catch (_) {
        back.send(null);
      }
    }
    inbox.close();
    api.close(doc);
  }
}
