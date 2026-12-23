import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../core/i18n.dart';

/// ZIP archives without loading them: only the central directory (the list at
/// the end of the file) is read, so a 10 GB archive opens at once. Files are
/// packed / unpacked with the system zlib, in blocks. ZIP64 is supported.

class ZipFail implements Exception {
  ZipFail(this.message);
  final String message;
  @override
  String toString() => message;
}

/// One file or folder inside the archive.
class ZipEntry {
  ZipEntry({
    required this.name,
    required this.rawName,
    required this.flags,
    required this.method,
    required this.time,
    required this.crc,
    required this.packed,
    required this.size,
    required this.offset,
    this.extAttr = 0,
    this.madeBy = 0x14,
    this.extra = const [],
    this.comment = const [],
  });

  /// "/" separated; folders end with "/".
  String name;
  List<int> rawName;
  int flags;
  final int method, time, crc, packed, size, extAttr, madeBy;
  int offset;

  /// Extra fields (without ZIP64, which is written when needed) and comment.
  final List<int> extra, comment;

  bool get isDir => name.endsWith('/');
  bool get encrypted => flags & 1 != 0;

  DateTime get modified {
    final d = time >> 16, t = time & 0xFFFF;
    return DateTime(1980 + (d >> 9), math.max(1, (d >> 5) & 15), math.max(1, d & 31), t >> 11, (t >> 5) & 63, (t & 31) * 2);
  }

  void rename(String to) {
    name = to;
    rawName = utf8.encode(to);
    flags |= 0x800;
  }
}

int dosTime(DateTime t) => t.year < 1980
    ? (1 << 21 | 1 << 16)
    : ((t.year - 1980) << 9 | t.month << 5 | t.day) << 16 | t.hour << 11 | t.minute << 5 | t.second >> 1;

// ------------------------------------------------------------------- crc

final List<Uint32List> _crcT = () {
  final t = List.generate(8, (_) => Uint32List(256));
  for (var i = 0; i < 256; i++) {
    var c = i;
    for (var k = 0; k < 8; k++) {
      c = c & 1 != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
    }
    t[0][i] = c;
  }
  for (var i = 0; i < 256; i++) {
    for (var k = 1; k < 8; k++) {
      t[k][i] = (t[k - 1][i] >> 8) ^ t[0][t[k - 1][i] & 0xFF];
    }
  }
  return t;
}();

/// CRC-32, eight bytes at a time.
int crc32(List<int> b, [int crc = 0]) {
  final t0 = _crcT[0], t1 = _crcT[1], t2 = _crcT[2], t3 = _crcT[3], t4 = _crcT[4], t5 = _crcT[5], t6 = _crcT[6], t7 = _crcT[7];
  var c = crc ^ 0xFFFFFFFF;
  var i = 0;
  final n = b.length;
  for (; i + 8 <= n; i += 8) {
    final x = c ^ (b[i] | b[i + 1] << 8 | b[i + 2] << 16 | b[i + 3] << 24);
    c = t7[x & 0xFF] ^ t6[(x >> 8) & 0xFF] ^ t5[(x >> 16) & 0xFF] ^ t4[(x >> 24) & 0xFF] ^ t3[b[i + 4]] ^ t2[b[i + 5]] ^ t1[b[i + 6]] ^ t0[b[i + 7]];
  }
  for (; i < n; i++) {
    c = t0[(c ^ b[i]) & 0xFF] ^ (c >> 8);
  }
  return c ^ 0xFFFFFFFF;
}

// --------------------------------------------------------------- reading

const _u32 = 0xFFFFFFFF;

String _decodeName(List<int> raw, int flags) {
  String s;
  try {
    s = utf8.decode(raw);
  } catch (_) {
    s = latin1.decode(raw);
  }
  return s.replaceAll('\\', '/');
}

/// The archive's list of files.
List<ZipEntry> readZipDir(String path) {
  final f = File(path).openSync();
  try {
    return readZipDirFrom(f);
  } finally {
    f.closeSync();
  }
}

List<ZipEntry> readZipDirFrom(RandomAccessFile f) {
  final len = f.lengthSync();
  final bad = ZipFail(tr('Arhiva e deteriorată sau nu e ZIP', 'The archive is damaged or not a ZIP'));
  if (len < 22) throw bad;
  final tail = math.min(len, 22 + 65535);
  f.setPositionSync(len - tail);
  final b = f.readSync(tail);
  final d = ByteData.sublistView(b);
  var p = -1;
  for (var i = b.length - 22; i >= 0; i--) {
    if (d.getUint32(i, Endian.little) == 0x06054b50) {
      p = i;
      break;
    }
  }
  if (p < 0) throw bad;
  var count = d.getUint16(p + 10, Endian.little);
  var size = d.getUint32(p + 12, Endian.little);
  var at = d.getUint32(p + 16, Endian.little);
  final eocd = len - tail + p;
  var end = eocd;
  if ((count == 0xFFFF || size == _u32 || at == _u32) && eocd >= 20) {
    f.setPositionSync(eocd - 20);
    final l = ByteData.sublistView(f.readSync(20));
    if (l.getUint32(0, Endian.little) == 0x07064b50) {
      final z = l.getUint64(8, Endian.little);
      f.setPositionSync(z);
      final e = ByteData.sublistView(f.readSync(56));
      if (e.lengthInBytes == 56 && e.getUint32(0, Endian.little) == 0x06064b50) {
        count = e.getUint64(32, Endian.little);
        size = e.getUint64(40, Endian.little);
        at = e.getUint64(48, Endian.little);
        end = z;
      }
    }
  }
  // Something in front of the archive (self-extracting .exe): all offsets move.
  final shift = end - size - at;
  if (shift < 0 || size > len) throw bad;
  f.setPositionSync(at + shift);
  final c = f.readSync(size);
  final cd = ByteData.sublistView(c);
  final out = <ZipEntry>[];
  var i = 0;
  while (i + 46 <= c.length && cd.getUint32(i, Endian.little) == 0x02014b50) {
    final flags = cd.getUint16(i + 8, Endian.little);
    var packed = cd.getUint32(i + 20, Endian.little), full = cd.getUint32(i + 24, Endian.little);
    final nl = cd.getUint16(i + 28, Endian.little), xl = cd.getUint16(i + 30, Endian.little), cl = cd.getUint16(i + 32, Endian.little);
    var off = cd.getUint32(i + 42, Endian.little);
    if (i + 46 + nl + xl + cl > c.length) break;
    final raw = c.sublist(i + 46, i + 46 + nl);
    final keep = <int>[];
    var x = i + 46 + nl;
    final xe = x + xl;
    while (x + 4 <= xe) {
      final id = cd.getUint16(x, Endian.little), n = cd.getUint16(x + 2, Endian.little);
      if (x + 4 + n > xe) break;
      if (id == 1) {
        var q = x + 4;
        int next() {
          if (q + 8 > x + 4 + n) return 0;
          q += 8;
          return cd.getUint64(q - 8, Endian.little);
        }

        if (full == _u32) full = next();
        if (packed == _u32) packed = next();
        if (off == _u32) off = next();
      } else {
        keep.addAll(c.sublist(x, x + 4 + n));
      }
      x += 4 + n;
    }
    out.add(ZipEntry(
      name: _decodeName(raw, flags),
      rawName: raw,
      flags: flags,
      method: cd.getUint16(i + 10, Endian.little),
      time: cd.getUint32(i + 12, Endian.little),
      crc: cd.getUint32(i + 16, Endian.little),
      packed: packed,
      size: full,
      offset: off + shift,
      extAttr: cd.getUint32(i + 38, Endian.little),
      madeBy: cd.getUint16(i + 4, Endian.little),
      extra: keep,
      comment: c.sublist(xe, xe + cl),
    ));
    i = xe + cl;
  }
  if (out.length != count && out.length != count & 0xFFFF) throw bad;
  return out;
}

int _dataStart(RandomAccessFile f, ZipEntry e) {
  f.setPositionSync(e.offset);
  final h = ByteData.sublistView(f.readSync(30));
  if (h.lengthInBytes < 30 || h.getUint32(0, Endian.little) != 0x04034b50) {
    throw ZipFail(tr('Arhiva e deteriorată', 'The archive is damaged'));
  }
  return e.offset + 30 + h.getUint16(26, Endian.little) + h.getUint16(28, Endian.little);
}

class _Out implements Sink<List<int>> {
  _Out(this.put);
  final void Function(List<int>) put;
  @override
  void add(List<int> data) => put(data);
  @override
  void close() {}
}

const _block = 256 * 1024;

/// Unpacks [e], handing over its contents block by block; checks the CRC.
/// [pause] runs between blocks (progress, cancel).
Future<void> unzipTo(RandomAccessFile f, ZipEntry e, void Function(List<int>) put, {Future<void> Function()? pause}) async {
  if (e.encrypted) throw ZipFail(tr('Arhiva e protejată cu parolă', 'The archive is password-protected'));
  if (e.method != 0 && e.method != 8) throw ZipFail(tr('Metodă de compresie necunoscută (${e.method})', 'Unknown compression method (${e.method})'));
  var crc = 0, got = 0;
  void take(List<int> b) {
    crc = crc32(b, crc);
    got += b.length;
    put(b);
  }

  final sink = e.method == 8 ? ZLibDecoder(raw: true).startChunkedConversion(_Out(take)) : null;
  var at = _dataStart(f, e);
  var left = e.packed;
  while (left > 0) {
    f.setPositionSync(at);
    final b = f.readSync(math.min(left, _block));
    if (b.isEmpty) break;
    at += b.length;
    left -= b.length;
    sink == null ? take(b) : sink.add(b);
    if (pause != null) await pause();
  }
  sink?.close();
  if (got != e.size || crc != e.crc) throw ZipFail(tr('Fișier deteriorat în arhivă', 'Damaged file in the archive'));
}

/// A whole small file from the archive, in memory (previews).
Future<Uint8List> zipBytes(String path, ZipEntry e) async {
  final f = File(path).openSync();
  try {
    final b = BytesBuilder(copy: false);
    await unzipTo(f, e, b.add);
    return b.takeBytes();
  } finally {
    f.closeSync();
  }
}

// --------------------------------------------------------------- writing

/// Already compressed: packing them again only costs time.
const _stored = {
  'jpg', 'jpeg', 'png', 'gif', 'webp', 'heic', 'avif', 'mp4', 'mkv', 'mov', 'webm', 'm4v', 'mp3', 'm4a', 'aac', 'ogg', 'opus', 'flac', //
  'zip', '7z', 'rar', 'gz', 'xz', 'bz2', 'apk', 'docx', 'xlsx', 'pptx', 'jar', 'zst',
};

class _Bytes {
  final b = BytesBuilder();
  void u16(int v) => b.add([v & 0xFF, v >> 8 & 0xFF]);
  void u32(int v) {
    u16(v);
    u16(v >> 16);
  }

  void u64(int v) {
    u32(v);
    u32(v >> 32);
  }
}

/// Adds files to an archive. New data goes after the end of the file and the
/// new list is written last: until [finish] nothing that was there changes.
class ZipWriter {
  ZipWriter._(this._f, this.entries, this._start, this._end) {
    reindex();
  }
  final RandomAccessFile _f;

  /// The archive's contents as [finish] will write them.
  final List<ZipEntry> entries;
  final int _start;
  int _end;
  final _names = <String>{};
  bool _dirty = false;

  bool has(String name) => _names.contains(name);

  /// After [entries] was changed from outside.
  void reindex() => _names
    ..clear()
    ..addAll(entries.map((e) => e.name));

  /// A new archive (replaces the file), or an existing one to add to.
  static ZipWriter open(String path, {bool create = false}) {
    if (create) return ZipWriter._(File(path).openSync(mode: FileMode.write), [], 0, 0);
    final f = File(path).openSync(mode: FileMode.append);
    try {
      final list = readZipDirFrom(f);
      final n = f.lengthSync();
      return ZipWriter._(f, list, n, n);
    } catch (_) {
      f.closeSync();
      rethrow;
    }
  }

  List<int> _local(ZipEntry e, {required bool big}) {
    final h = _Bytes()
      ..u32(0x04034b50)
      ..u16(big ? 45 : 20)
      ..u16(e.flags)
      ..u16(e.method)
      ..u32(e.time)
      ..u32(e.crc)
      ..u32(big ? _u32 : e.packed)
      ..u32(big ? _u32 : e.size)
      ..u16(e.rawName.length)
      ..u16(big ? 20 : 0)
      ..b.add(e.rawName);
    if (big) {
      h
        ..u16(1)
        ..u16(16)
        ..u64(e.size)
        ..u64(e.packed);
    }
    return h.b.takeBytes();
  }

  void addDir(String name, DateTime time) {
    if (!name.endsWith('/')) name = '$name/';
    if (!_names.add(name)) return;
    _dirty = true;
    final e = ZipEntry(name: name, rawName: utf8.encode(name), flags: 0x800, method: 0, time: dosTime(time), crc: 0, packed: 0, size: 0, offset: _end, extAttr: 0x10);
    final h = _local(e, big: false);
    _f
      ..setPositionSync(_end)
      ..writeFromSync(h);
    _end += h.length;
    entries.add(e);
  }

  /// Packs the local file [src] as [name]; an entry with that name is
  /// replaced. [pause] runs after every block with the bytes just read.
  Future<void> addFile(String src, String name, DateTime time, {Future<void> Function(int)? pause}) async {
    final r = File(src).openSync();
    final at = _end;
    try {
      final len = r.lengthSync();
      final dot = name.lastIndexOf('.');
      final store = len == 0 || (dot > 0 && _stored.contains(name.substring(dot + 1).toLowerCase()));
      final big = len >= 0xF0000000;
      var e = ZipEntry(name: name, rawName: utf8.encode(name), flags: 0x800, method: store ? 0 : 8, time: dosTime(time), crc: 0, packed: 0, size: 0, offset: at);
      final head = _local(e, big: big);
      _f
        ..setPositionSync(at)
        ..writeFromSync(head);
      var crc = 0, size = 0, packed = 0;
      void put(List<int> b) {
        packed += b.length;
        _f.writeFromSync(b);
      }

      final sink = store ? null : ZLibEncoder(raw: true, level: 6).startChunkedConversion(_Out(put));
      while (true) {
        final b = r.readSync(_block);
        if (b.isEmpty) break;
        crc = crc32(b, crc);
        size += b.length;
        sink == null ? put(b) : sink.add(b);
        if (pause != null) await pause(b.length);
      }
      sink?.close();
      e = ZipEntry(name: name, rawName: e.rawName, flags: e.flags, method: e.method, time: e.time, crc: crc, packed: packed, size: size, offset: at);
      _f
        ..setPositionSync(at)
        ..writeFromSync(_local(e, big: big));
      _end = at + head.length + packed;
      if (!_names.add(name)) entries.removeWhere((x) => x.name == name);
      entries.add(e);
      _dirty = true;
    } catch (_) {
      // The unfinished file is cut off; what was added before stays.
      _f.truncateSync(at);
      rethrow;
    } finally {
      r.closeSync();
    }
  }

  /// Writes the list; the archive is complete after this.
  void finish({bool force = false}) {
    if (!_dirty && !force && _start > 0) return abort();
    _f.setPositionSync(_end);
    _f.writeFromSync(_directory(entries, _end));
    _f.flushSync();
    _f.closeSync();
  }

  /// Leaves the archive exactly as it was.
  void abort() {
    try {
      _f.truncateSync(_start);
    } finally {
      _f.closeSync();
    }
  }
}

List<int> _directory(List<ZipEntry> entries, int at) {
  final w = _Bytes();
  for (final e in entries) {
    final x = _Bytes();
    if (e.size >= _u32) x.u64(e.size);
    if (e.packed >= _u32) x.u64(e.packed);
    if (e.offset >= _u32) x.u64(e.offset);
    final z = x.b.takeBytes();
    w
      ..u32(0x02014b50)
      ..u16(e.madeBy)
      ..u16(z.isEmpty ? 20 : 45)
      ..u16(e.flags)
      ..u16(e.method)
      ..u32(e.time)
      ..u32(e.crc)
      ..u32(math.min(e.packed, _u32))
      ..u32(math.min(e.size, _u32))
      ..u16(e.rawName.length)
      ..u16(e.extra.length + (z.isEmpty ? 0 : z.length + 4))
      ..u16(e.comment.length)
      ..u16(0)
      ..u16(0)
      ..u32(e.extAttr)
      ..u32(math.min(e.offset, _u32))
      ..b.add(e.rawName);
    if (z.isNotEmpty) {
      w
        ..u16(1)
        ..u16(z.length)
        ..b.add(z);
    }
    w.b
      ..add(e.extra)
      ..add(e.comment);
  }
  final size = w.b.length, n = entries.length;
  if (n >= 0xFFFF || at >= _u32 || size >= _u32) {
    w
      ..u32(0x06064b50)
      ..u64(44)
      ..u16(45)
      ..u16(45)
      ..u32(0)
      ..u32(0)
      ..u64(n)
      ..u64(n)
      ..u64(size)
      ..u64(at)
      ..u32(0x07064b50)
      ..u32(0)
      ..u64(at + size)
      ..u32(1);
  }
  w
    ..u32(0x06054b50)
    ..u16(0)
    ..u16(0)
    ..u16(math.min(n, 0xFFFF))
    ..u16(math.min(n, 0xFFFF))
    ..u32(math.min(size, _u32))
    ..u32(math.min(at, _u32))
    ..u16(0);
  return w.b.takeBytes();
}

/// Rewrites the archive with only [keep] (names may have changed), copying
/// the packed data as it is. The original is replaced only at the end.
void rewriteZip(String path, List<ZipEntry> keep) {
  final tmp = '$path.nctmp';
  final src = File(path).openSync();
  RandomAccessFile? dst;
  try {
    dst = File(tmp).openSync(mode: FileMode.write);
    var at = 0;
    final out = <ZipEntry>[];
    for (final e in keep) {
      var from = _dataStart(src, e);
      final n = ZipEntry(
          name: e.name, rawName: e.rawName, flags: e.flags & ~8, method: e.method, time: e.time, crc: e.crc, packed: e.packed, size: e.size, //
          offset: at, extAttr: e.extAttr, madeBy: e.madeBy, extra: e.extra, comment: e.comment);
      final big = e.size >= _u32 || e.packed >= _u32;
      final h = _Bytes()
        ..u32(0x04034b50)
        ..u16(big ? 45 : 20)
        ..u16(n.flags)
        ..u16(n.method)
        ..u32(n.time)
        ..u32(n.crc)
        ..u32(big ? _u32 : n.packed)
        ..u32(big ? _u32 : n.size)
        ..u16(n.rawName.length)
        ..u16(big ? 20 : 0)
        ..b.add(n.rawName);
      if (big) {
        h
          ..u16(1)
          ..u16(16)
          ..u64(n.size)
          ..u64(n.packed);
      }
      final head = h.b.takeBytes();
      dst.writeFromSync(head);
      at += head.length;
      var left = e.packed;
      while (left > 0) {
        src.setPositionSync(from);
        final b = src.readSync(math.min(left, 1 << 20));
        if (b.isEmpty) throw ZipFail(tr('Arhiva e deteriorată', 'The archive is damaged'));
        dst.writeFromSync(b);
        from += b.length;
        left -= b.length;
        at += b.length;
      }
      out.add(n);
    }
    dst
      ..writeFromSync(_directory(out, at))
      ..flushSync()
      ..closeSync();
    dst = null;
    src.closeSync();
    // Windows replaces an existing file on rename too.
    File(tmp).renameSync(path);
  } catch (_) {
    dst?.closeSync();
    try {
      src.closeSync();
    } catch (_) {}
    try {
      File(tmp).deleteSync();
    } catch (_) {}
    rethrow;
  }
}
