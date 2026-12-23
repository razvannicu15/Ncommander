import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import 'package:archive/archive_io.dart';

import '../core/file_types.dart';
import '../core/format.dart';
import '../core/i18n.dart';
import '../models/entry.dart';
import 'remote_ops.dart';
import 'vfs.dart';
import 'win.dart';
import 'zip.dart';

/// Path helpers. Local paths are POSIX; remote ones look like
/// "ftp://<connId>/folder/file" (also gdrive:// and onedrive://).
bool isRemote(String path) => path.contains('://');

/// Paths use "/" everywhere; Windows listings come back with "\".
String np(String p) => Platform.isWindows ? p.replaceAll(r'\', '/') : p;

final _drive = RegExp(r'^[A-Za-z]:/?$');

/// "ftp://id" for "ftp://id/a/b"; "/" for local paths.
String rootOf(String path) {
  final i = path.indexOf('://');
  if (i < 0) return '/';
  final j = path.indexOf('/', i + 3);
  return j < 0 ? path : path.substring(0, j);
}

/// Path inside the remote location: "/a/b" (or "" at its root).
String relOf(String path) => isRemote(path) ? path.substring(rootOf(path).length) : path;

String parentOf(String path) {
  if (isRemote(path)) {
    final root = rootOf(path);
    if (path.length <= root.length + 1) return root;
    final i = path.lastIndexOf('/');
    return i <= root.length ? root : path.substring(0, i);
  }
  if (path == '/' || path.isEmpty) return '/';
  // Windows drive root ("C:/") is its own parent.
  if (_drive.hasMatch(path)) return '${path.substring(0, 2)}/';
  final p = path.endsWith('/') ? path.substring(0, path.length - 1) : path;
  final i = p.lastIndexOf('/');
  if (i == 2 && p[1] == ':') return p.substring(0, 3);
  return i <= 0 ? '/' : p.substring(0, i);
}

String nameOf(String path) {
  if (isRemote(path) && path == rootOf(path)) return '';
  final p = path.endsWith('/') && path.length > 1 ? path.substring(0, path.length - 1) : path;
  final i = p.lastIndexOf('/');
  return i < 0 ? p : p.substring(i + 1);
}

String join(String dir, String name) => dir.endsWith('/') ? '$dir$name' : '$dir/$name';

/// True when [path] is [dir] or lies inside it.
bool isInside(String path, String dir) => path == dir || path.startsWith(dir.endsWith('/') ? dir : '$dir/');

class ListResult {
  ListResult(this.entries, {this.error});
  final List<Entry> entries;
  final String? error;
}

/// Lists a folder off the UI thread (thousands of photos in DCIM stay smooth).
Future<ListResult> listDir(String dir) => Isolate.run(() => listDirSync(dir));

ListResult listDirSync(String dir) {
  final out = <Entry>[];
  try {
    for (final e in Directory(dir).listSync(followLinks: false)) {
      try {
        var st = e.statSync();
        final isLink = e is Link;
        if (isLink) {
          // Follow the link for type/size; a broken link stays a file of size 0.
          final t = FileStat.statSync(e.path);
          if (t.type != FileSystemEntityType.notFound) st = t;
        }
        final path = np(e.path);
        out.add(Entry(
          path: path,
          name: nameOf(path),
          isDir: st.type == FileSystemEntityType.directory,
          size: st.type == FileSystemEntityType.directory ? 0 : st.size,
          modified: st.modified,
          isLink: isLink,
          mode: st.mode,
          sysHidden: Platform.isWindows && winHidden(path),
        ));
      } catch (_) {}
    }
  } on FileSystemException catch (e) {
    return ListResult(out, error: e.osError?.message ?? e.message);
  }
  return ListResult(out);
}

/// Size of files and folders, counted recursively.
class TreeStats {
  int files = 0;
  int dirs = 0;
  int bytes = 0;
}

Future<TreeStats> measure(List<String> paths) => Isolate.run(() {
      final s = TreeStats();
      for (final p in paths) {
        _measure(p, s);
      }
      return s;
    });

void _measure(String path, TreeStats s) {
  final type = FileSystemEntity.typeSync(path, followLinks: false);
  if (type == FileSystemEntityType.directory) {
    s.dirs++;
    try {
      for (final e in Directory(path).listSync(recursive: true, followLinks: false)) {
        if (e is Directory) {
          s.dirs++;
        } else {
          s.files++;
          try {
            s.bytes += e.statSync().size;
          } catch (_) {}
        }
      }
    } catch (_) {}
  } else if (type != FileSystemEntityType.notFound) {
    s.files++;
    try {
      s.bytes += File(path).lengthSync();
    } catch (_) {}
  }
}

// ---------------------------------------------------------------- jobs

enum JobKind { copy, move, delete, zip, extract, sync }

/// One step of a folder synchronization: copy [src] into folder [dstDir],
/// or remove [src] (dstDir null) because the other side doesn't have it.
class SyncStep {
  const SyncStep(this.src, this.dstDir);
  final Entry src;
  final String? dstDir;
}

/// skipSame: identical files are skipped, different ones replaced, no questions.
enum ConflictAction { overwrite, skip, rename, cancel, skipSame }

/// Same moment, allowing for FAT/zip 2-second steps and FTP listings
/// that only give minutes.
bool sameTime(DateTime? a, DateTime? b) {
  if (a == null || b == null) return false;
  final d = a.difference(b).inSeconds.abs();
  if (d <= 2) return true;
  final coarse = (a.second == 0 && a.millisecond == 0) || (b.second == 0 && b.millisecond == 0);
  return coarse && d < 60 && a.minute == b.minute;
}

/// Is the existing file the same as the one being copied? Content when it can
/// be read cheaply (local disk, zip), otherwise size + date.
Future<bool> isIdentical(ConflictInfo i) async {
  if (i.dstIsDir || i.srcSize == null || i.srcSize != i.dstSize) return false;
  if (i.same != null) {
    try {
      final r = await i.same!();
      if (r != null) return r;
    } catch (_) {}
  }
  // No checksum available (cloud, FTP servers without HASH): size + date.
  if (sameTime(i.srcTime, i.dstTime)) return true;
  return !i.strictTime && i.srcTime != null && i.dstTime != null && !i.dstTime!.isBefore(i.srcTime!);
}

/// Byte-by-byte comparison of two local files (stops at the first difference).
Future<bool> sameContent(String a, String b) => Isolate.run(() {
      final fa = File(a).openSync(), fb = File(b).openSync();
      try {
        if (fa.lengthSync() != fb.lengthSync()) return false;
        while (true) {
          final x = fa.readSync(1 << 20), y = fb.readSync(1 << 20);
          if (x.length != y.length) return false;
          if (x.isEmpty) return true;
          for (var k = 0; k < x.length; k++) {
            if (x[k] != y[k]) return false;
          }
        }
      } finally {
        fa.closeSync();
        fb.closeSync();
      }
    });

/// Lowercase hex checksum of a local file: "crc32", "md5", "sha1", "sha256", "quickxor".
Future<String> localHash(String p, String algo) => Isolate.run(() {
      final f = File(p).openSync();
      try {
        if (algo == 'crc32') {
          var crc = 0;
          while (true) {
            final x = f.readSync(1 << 20);
            if (x.isEmpty) break;
            crc = getCrc32(x, crc);
          }
          return crc.toRadixString(16).padLeft(8, '0');
        }
        if (algo == 'quickxor') {
          final q = QuickXor();
          while (true) {
            final x = f.readSync(1 << 20);
            if (x.isEmpty) break;
            q.add(x);
          }
          return hexOf(q.finish());
        }
        final h = switch (algo) { 'md5' => crypto.md5, 'sha1' => crypto.sha1, _ => crypto.sha256 };
        final out = _DigestSink();
        final sink = h.startChunkedConversion(out);
        while (true) {
          final x = f.readSync(1 << 20);
          if (x.isEmpty) break;
          sink.add(x);
        }
        sink.close();
        return out.value.toString();
      } finally {
        f.closeSync();
      }
    });

String hexOf(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

/// Microsoft's QuickXorHash: a 160-bit value, each byte XORed in 11 bits
/// further than the previous one, then the length into the last 64 bits.
class QuickXor {
  final _h = Uint8List(20);
  int _pos = 0; // bit position of the next byte
  int _len = 0;

  void add(List<int> data) {
    var pos = _pos;
    final h = _h;
    for (final b in data) {
      final i = pos >> 3, s = pos & 7;
      final v = b << s;
      h[i] ^= v & 0xFF;
      if (s != 0) h[i == 19 ? 0 : i + 1] ^= v >> 8;
      pos += 11;
      if (pos >= 160) pos -= 160;
    }
    _pos = pos;
    _len += data.length;
  }

  Uint8List finish() {
    final out = Uint8List.fromList(_h);
    for (var i = 0; i < 8; i++) {
      out[12 + i] ^= (_len >> (8 * i)) & 0xFF;
    }
    return out;
  }
}

class _DigestSink implements Sink<crypto.Digest> {
  late crypto.Digest value;
  @override
  void add(crypto.Digest data) => value = data;
  @override
  void close() {}
}

/// CRC-32 of a local file, to compare with the one stored in a zip.
Future<int> fileCrc32(String p) => Isolate.run(() {
      final f = File(p).openSync();
      try {
        var crc = 0;
        while (true) {
          final x = f.readSync(1 << 20);
          if (x.isEmpty) return crc;
          crc = getCrc32(x, crc);
        }
      } finally {
        f.closeSync();
      }
    });

class ConflictInfo {
  ConflictInfo(this.name, {this.srcSize, this.srcTime, this.dstSize, this.dstTime, this.dstIsDir = false, this.same, this.strictTime = true});
  final String name;

  /// Compares contents (checksums); null from it means "can't tell".
  Future<bool?> Function()? same;

  /// The target keeps original dates (local disk, FTP with MFMT), so a
  /// different date means a different file. Otherwise the date there is
  /// the upload time and only "not older" can be checked.
  final bool strictTime;
  final int? srcSize, dstSize;
  final DateTime? srcTime, dstTime;
  final bool dstIsDir;

  static ConflictInfo local(String src, String dst) {
    FileStat? a, b;
    try {
      a = FileStat.statSync(src);
      b = FileStat.statSync(dst);
    } catch (_) {}
    final aFile = a != null && a.type != FileSystemEntityType.directory && a.type != FileSystemEntityType.notFound;
    final bFile = b != null && b.type != FileSystemEntityType.directory && b.type != FileSystemEntityType.notFound;
    return ConflictInfo(nameOf(dst),
        srcSize: aFile ? a.size : null,
        srcTime: a?.modified,
        dstSize: bFile ? b.size : null,
        dstTime: b?.modified,
        dstIsDir: b?.type == FileSystemEntityType.directory,
        same: aFile && bFile ? () => sameContent(src, dst) : null);
  }
}

class ConflictAnswer {
  const ConflictAnswer(this.action, {this.forAll = false});
  final ConflictAction action;
  final bool forAll;
}

typedef ConflictAsker = Future<ConflictAnswer> Function(ConflictInfo info);

class JobCancelled implements Exception {}

/// A running file operation; the UI listens to it for progress.
class Job {
  Job(this.kind, this.sources, {this.target = '', this.zipName = '', this.items = const []});

  final JobKind kind;
  final List<String> sources;

  /// Chosen before starting (copy dialog): what to do when a file exists.
  ConflictAnswer? policy;

  /// The selected entries (remote ones carry their cloud IDs).
  final List<Entry> items;
  final String target;
  final String zipName;

  int totalBytes = 0, doneBytes = 0;
  int totalFiles = 0, doneFiles = 0;
  String current = '';
  bool cancelled = false;
  bool finished = false;
  final List<String> errors = [];

  /// Files left alone because they already existed (skipped or identical).
  int skipped = 0;

  /// Windows: deleted items go to the Recycle Bin.
  bool toBin = false;

  /// What a [JobKind.sync] job has to do.
  List<SyncStep> steps = const [];

  // ---------------------------------------------------------- pause, speed

  Completer<void>? _pause;
  bool get paused => _pause != null;

  void pause() {
    if (finished || paused) return;
    _pause = Completer<void>();
    _samples.clear();
    ping(force: true);
  }

  void resume() {
    final p = _pause;
    _pause = null;
    _samples.clear();
    p?.complete();
    ping(force: true);
  }

  /// Waits here while the job is paused, then stops it if it was cancelled.
  Future<void> gate() async {
    while (_pause != null) {
      await _pause!.future;
    }
    check();
  }

  /// Bytes counted as done without being transferred (skipped files, moves
  /// on the same disk): they don't make the speed look higher.
  int _jumped = 0;
  void jump(int bytes) {
    doneBytes += bytes;
    _jumped += bytes;
  }

  final List<(DateTime, int)> _samples = [];
  void _sample(DateTime now) {
    if (paused) return;
    _samples.add((now, doneBytes - _jumped));
    while (_samples.length > 2 && now.difference(_samples.first.$1).inMilliseconds > 5000) {
      _samples.removeAt(0);
    }
  }

  /// Bytes per second over the last few seconds; null until it's known.
  double? get speed {
    if (_samples.length < 2) return null;
    final ms = DateTime.now().difference(_samples.first.$1).inMilliseconds;
    if (ms < 700) return null;
    final v = (doneBytes - _jumped - _samples.first.$2) * 1000 / ms;
    return v > 0 ? v : null;
  }

  Duration? get remaining {
    final v = speed;
    if (v == null || totalBytes <= 0) return null;
    final left = totalBytes - doneBytes;
    return left <= 0 ? null : Duration(seconds: (left / v).ceil());
  }

  /// Paths created or changed, for the media scanner.
  final List<String> touched = [];

  final _ctl = StreamController<void>.broadcast();
  Stream<void> get changes => _ctl.stream;
  DateTime _lastPing = DateTime(0);

  void ping({bool force = false}) {
    final now = DateTime.now();
    if (force || now.difference(_lastPing).inMilliseconds > 80) {
      _lastPing = now;
      _sample(now);
      if (!_ctl.isClosed) _ctl.add(null);
    }
  }

  double? get progress {
    if (totalBytes > 0) return (doneBytes / totalBytes).clamp(0, 1);
    if (totalFiles > 0) return (doneFiles / totalFiles).clamp(0, 1);
    return null;
  }

  void check() {
    if (cancelled) throw JobCancelled();
  }

  void close() {
    finished = true;
    ping(force: true);
    _ctl.close();
  }
}

/// Runs copy / move / delete with progress, conflict questions and cancel.
class FileOps {
  FileOps(this.ask);
  final ConflictAsker ask;
  ConflictAnswer? _all;
  int _skips = 0;

  static const _chunk = 1 << 20;

  Future<void> run(Job job) async {
    _all = job.policy;
    _skips = 0;
    try {
      final remote = isRemote(job.target) || job.sources.any(isRemote);
      if (job.kind == JobKind.sync) {
        await _sync(job);
        return;
      }
      if (remote && job.kind != JobKind.zip && job.kind != JobKind.extract) {
        await RemoteOps(job, _askRemote).run();
        return;
      }
      switch (job.kind) {
        case JobKind.copy:
        case JobKind.move:
          await _transfer(job);
        case JobKind.delete:
          await _delete(job);
        case JobKind.zip:
          await _zip(job);
        case JobKind.extract:
          await _extract(job);
        case JobKind.sync:
          break;
      }
    } on JobCancelled {
      job.cancelled = true;
    } finally {
      job.skipped = _skips;
      job.close();
    }
  }

  /// Conflict question for remote transfers (same "for all" memory).
  Future<ConflictAction> _askRemote(ConflictInfo info) => _decide(info);

  /// The job's policy, or the user's answer (kept when it's for all).
  Future<ConflictAction> _decide(ConflictInfo info) {
    // Parallel transfers ask one at a time (and the second sees "for all").
    final r = _askLock.then((_) => _decide0(info));
    _askLock = r.then((_) {}, onError: (_) {});
    return r;
  }

  Future<void> _askLock = Future.value();

  Future<ConflictAction> _decide0(ConflictInfo info) async {
    var a = _all;
    if (a == null) {
      final ans = await ask(info);
      if (ans.forAll || ans.action == ConflictAction.skipSame) _all = ans;
      a = ans;
    }
    var d = a.action;
    if (d == ConflictAction.skipSame) d = await isIdentical(info) ? ConflictAction.skip : ConflictAction.overwrite;
    if (d == ConflictAction.skip) _skips++;
    return d;
  }

  Future<void> _transfer(Job job) async {
    final move = job.kind == JobKind.move;
    // Moving a folder onto itself or inside itself would never end.
    for (final s in job.sources) {
      if (isInside(job.target, s)) {
        job.errors.add('${nameOf(s)}: ${tr('nu poate fi copiat în el însuși', 'can\'t be copied into itself')}');
        return;
      }
    }
    final st = await measure(job.sources);
    job.totalBytes = st.bytes;
    job.totalFiles = st.files;
    job.ping(force: true);
    await Directory(job.target).create(recursive: true);

    for (final src in job.sources) {
      await job.gate();
      final sameDir = parentOf(src) == job.target;
      var dst = join(job.target, nameOf(src));
      if (sameDir) {
        if (move) continue; // nothing to do
        dst = join(job.target, uniqueName(nameOf(src), (n) => FileSystemEntity.typeSync(join(job.target, n), followLinks: false) != FileSystemEntityType.notFound));
      }
      if (move) {
        final (done, next) = await _tryRename(job, src, dst);
        if (done) continue;
        dst = next;
      }
      // Across volumes: copy, removing each source file only once its copy is
      // complete, so skipped or failed files stay where they were.
      await _copyAny(job, src, dst, move: move);
    }
  }

  /// Same volume: a rename is instant. Returns (true, _) when handled
  /// (moved or skipped), otherwise (false, target) and a copy is needed.
  Future<(bool, String)> _tryRename(Job job, String src, String dst) async {
    final isDir = FileSystemEntity.isDirectorySync(src);
    final dstType = FileSystemEntity.typeSync(dst, followLinks: false);
    if (dstType != FileSystemEntityType.notFound) {
      // Folder onto existing folder: merge file by file.
      if (isDir && dstType == FileSystemEntityType.directory) return (false, dst);
      final r = await _resolve(src, dst, dstType == FileSystemEntityType.directory);
      if (r == null) {
        final st = await measure([src]);
        job.jump(st.bytes);
        job.doneFiles += st.files;
        job.ping();
        return (true, dst);
      }
      if (r == dst) {
        try {
          await _deleteAny(dst);
        } catch (e) {
          job.errors.add('${nameOf(dst)}: ${_msg(e)}');
          return (true, dst);
        }
      }
      dst = r;
    }
    try {
      final st = await measure([src]);
      if (isDir) {
        await Directory(src).rename(dst);
      } else {
        await File(src).rename(dst);
      }
      job.jump(st.bytes);
      job.doneFiles += st.files;
      job.touched..add(src)..add(dst);
      job.ping();
      return (true, dst);
    } on FileSystemException {
      return (false, dst);
    }
  }

  /// Asks what to do with an existing target. Returns the path to write
  /// (same or renamed) or null to skip.
  Future<String?> _resolve(String src, String dst, bool dstIsDir) async {
    switch (await _decide(ConflictInfo.local(src, dst))) {
      case ConflictAction.skip:
        return null;
      case ConflictAction.cancel:
        throw JobCancelled();
      case ConflictAction.overwrite:
        return dst;
      case ConflictAction.rename:
        final dir = parentOf(dst);
        return join(dir, uniqueName(nameOf(dst), (n) => FileSystemEntity.typeSync(join(dir, n), followLinks: false) != FileSystemEntityType.notFound));
      case ConflictAction.skipSame:
        return null; // _decide never returns it
    }
  }

  Future<void> _copyAny(Job job, String src, String dst, {bool move = false}) async {
    job.check();
    final type = FileSystemEntity.typeSync(src, followLinks: false);
    if (type == FileSystemEntityType.directory) {
      if (FileSystemEntity.typeSync(dst, followLinks: false) == FileSystemEntityType.file) {
        final r = await _resolve(src, dst, false);
        if (r == null) return;
        if (r == dst) await File(dst).delete();
        dst = r;
      }
      await Directory(dst).create(recursive: true);
      job.touched.add(dst);
      final children = Directory(src).listSync(followLinks: false);
      for (final c in children) {
        await _copyAny(job, c.path, join(dst, nameOf(np(c.path))), move: move);
      }
      if (move) {
        try {
          await Directory(src).delete(); // only succeeds when emptied
          job.touched.add(src);
        } catch (_) {}
      }
    } else if (type == FileSystemEntityType.link) {
      try {
        final target = Link(src).targetSync();
        if (FileSystemEntity.typeSync(dst, followLinks: false) != FileSystemEntityType.notFound) {
          final r = await _resolve(src, dst, false);
          if (r == null) return;
          if (r == dst) await _deleteAny(dst);
          dst = r;
        }
        await Link(dst).create(target);
        if (move) await Link(src).delete();
      } catch (e) {
        job.errors.add('$src: $e');
      }
    } else {
      await _copyFile(job, src, dst, move: move);
    }
  }

  Future<void> _copyFile(Job job, String src, String dst, {bool move = false}) async {
    final exists = FileSystemEntity.typeSync(dst, followLinks: false);
    if (exists != FileSystemEntityType.notFound) {
      final r = await _resolve(src, dst, exists == FileSystemEntityType.directory);
      if (r == null) {
        final len = File(src).lengthSync();
        job.jump(len);
        job.doneFiles++;
        job.ping();
        return;
      }
      if (r == dst) {
        if (exists == FileSystemEntityType.directory) {
          await Directory(dst).delete(recursive: true);
        }
      }
      dst = r;
    }
    job.current = nameOf(src);
    job.ping(force: true);
    final part = '$dst.ncpart';
    RandomAccessFile? in_, out;
    try {
      in_ = await File(src).open();
      out = await File(part).open(mode: FileMode.write);
      while (true) {
        await job.gate();
        final bytes = await in_.read(_chunk);
        if (bytes.isEmpty) break;
        await out.writeFrom(bytes);
        job.doneBytes += bytes.length;
        job.ping();
      }
      await out.close();
      out = null;
      await in_.close();
      in_ = null;
      final f = File(part);
      if (FileSystemEntity.typeSync(dst) == FileSystemEntityType.file) await File(dst).delete();
      await f.rename(dst);
      try {
        await File(dst).setLastModified(File(src).lastModifiedSync());
      } catch (_) {}
      job.doneFiles++;
      job.touched.add(dst);
      if (move) {
        await File(src).delete();
        job.touched.add(src);
      }
      job.ping();
    } on JobCancelled {
      await _cleanup(in_, out, part);
      rethrow;
    } catch (e) {
      await _cleanup(in_, out, part);
      job.errors.add('$src: ${_msg(e)}');
    }
  }

  Future<void> _cleanup(RandomAccessFile? a, RandomAccessFile? b, String part) async {
    try {
      await a?.close();
    } catch (_) {}
    try {
      await b?.close();
    } catch (_) {}
    try {
      final f = File(part);
      if (f.existsSync()) await f.delete();
    } catch (_) {}
  }

  Future<void> _delete(Job job) async {
    job.totalFiles = job.sources.length;
    job.ping(force: true);
    if (job.toBin) return _recycle(job, job.sources);
    for (final p in job.sources) {
      await job.gate();
      job.current = nameOf(p);
      job.ping();
      try {
        await _deleteAny(p);
        job.touched.add(p);
      } catch (e) {
        job.errors.add('${nameOf(p)}: ${_msg(e)}');
      }
      job.doneFiles++;
    }
  }

  /// To the Windows Recycle Bin, a few at a time so Stop and progress work.
  /// Never falls back to a permanent delete.
  Future<void> _recycle(Job job, List<String> paths) async {
    for (var i = 0; i < paths.length; i += 32) {
      await job.gate();
      final part = paths.sublist(i, i + 32 > paths.length ? paths.length : i + 32);
      job.current = nameOf(part.first);
      job.ping(force: true);
      await Isolate.run(() => winRecycle(part));
      for (final p in part) {
        if (FileSystemEntity.typeSync(p, followLinks: false) == FileSystemEntityType.notFound) {
          job.touched.add(p);
        } else {
          job.errors.add('${nameOf(p)}: ${tr('nu a ajuns în coș (în uz sau prea mare)', 'not moved to the bin (in use or too large)')}');
        }
        job.doneFiles++;
      }
    }
  }

  /// Folder synchronization: the steps were confirmed by the user, so copies
  /// replace what's there without asking.
  Future<void> _sync(Job job) async {
    _all = const ConflictAnswer(ConflictAction.overwrite, forAll: true);
    final copies = job.steps.where((s) => s.dstDir != null).toList();
    final gone = job.steps.where((s) => s.dstDir == null).toList();
    if (job.steps.any((s) => isRemote(s.src.path) || (s.dstDir != null && isRemote(s.dstDir!)))) {
      await RemoteOps(job, _askRemote).sync(copies);
    } else {
      final st = await measure([for (final s in copies) s.src.path]);
      job.totalBytes = st.bytes;
      job.totalFiles = st.files;
      job.ping(force: true);
      for (final s in copies) {
        await job.gate();
        await Directory(s.dstDir!).create(recursive: true);
        await _copyAny(job, s.src.path, join(s.dstDir!, s.src.name), move: false);
      }
    }
    // Deletions last, and only if every copy arrived.
    if (gone.isEmpty) return;
    if (job.errors.isNotEmpty) {
      job.errors.add(tr('Nu am șters nimic, pentru că unele copieri nu au reușit.', 'Nothing was deleted, because some copies failed.'));
      return;
    }
    job.totalFiles += gone.length;
    if (job.toBin) {
      await _recycle(job, [for (final s in gone) s.src.path]);
      return;
    }
    for (final s in gone) {
      await job.gate();
      job.current = s.src.name;
      job.ping();
      try {
        final v = vfsFor(s.src.path);
        if (v != null) {
          await v.delete(s.src);
        } else {
          await _deleteAny(s.src.path);
        }
        job.touched.add(s.src.path);
      } catch (e) {
        job.errors.add('${s.src.name}: ${v0(e)}');
      }
      job.doneFiles++;
    }
  }

  static String v0(Object e) => e is FileSystemException ? _msg(e) : remoteError(e);

  static Future<void> _deleteAny(String p) async {
    final type = FileSystemEntity.typeSync(p, followLinks: false);
    switch (type) {
      case FileSystemEntityType.directory:
        await Directory(p).delete(recursive: true);
      case FileSystemEntityType.link:
        await Link(p).delete();
      case FileSystemEntityType.notFound:
        break;
      default:
        await File(p).delete();
    }
  }

  // ----------------------------------------------------------- archives

  Future<void> _zip(Job job) async {
    final out = join(job.target, job.zipName);
    if (FileSystemEntity.typeSync(out) != FileSystemEntityType.notFound) {
      final r = await _resolve(job.sources.first, out, false);
      if (r == null) return;
      if (r != out) {
        await _runIsolate(job, _zipWorker, [job.sources, r]);
        job.touched.add(r);
        return;
      }
    }
    await _runIsolate(job, _zipWorker, [job.sources, out]);
    job.touched.add(out);
  }

  Future<void> _extract(Job job) async {
    // Files that already exist go through the same choices as a copy
    // (replace, skip, rename, skip identical) before unpacking.
    final skip = <String>[];
    final rename = <String, String>{};
    for (final it in await readZip(job.sources.first)) {
      if (it.isDir) continue;
      final dst = join(job.target, it.name);
      final t = FileSystemEntity.typeSync(dst, followLinks: false);
      if (t == FileSystemEntityType.notFound) continue;
      final st = FileStat.statSync(dst);
      final info = ConflictInfo(nameOf(it.name),
          srcSize: it.size, srcTime: it.modified, dstSize: t == FileSystemEntityType.directory ? null : st.size, dstTime: st.modified, dstIsDir: t == FileSystemEntityType.directory,
          same: it.crc == null ? null : () async => await fileCrc32(dst) == it.crc);
      switch (await _decide(info)) {
        case ConflictAction.cancel:
          throw JobCancelled();
        case ConflictAction.rename:
          final slash = it.name.lastIndexOf('/');
          final dir = slash < 0 ? '' : it.name.substring(0, slash + 1);
          rename[it.name] = dir + uniqueName(nameOf(it.name), (n) => FileSystemEntity.typeSync(join(job.target, '$dir$n'), followLinks: false) != FileSystemEntityType.notFound);
        case ConflictAction.overwrite:
          break;
        default:
          skip.add(it.name);
      }
    }
    await _runIsolate(job, _extractWorker, [job.sources.first, job.target, skip, rename]);
    job.touched.add(job.target);
  }

  /// Runs [worker] in an isolate; it reports [done, total, name] lists and
  /// finally an error list.
  Future<void> _runIsolate(Job job, FutureOr<void> Function(List<Object?>) worker, List<Object?> args) async {
    final port = ReceivePort();
    final iso = await Isolate.spawn(worker, [port.sendPort, ...args], onExit: port.sendPort);
    final c = Completer<void>();
    final sub = port.listen((m) {
      if (m == null) {
        if (!c.isCompleted) c.complete();
      } else if (m is List && m.length == 3) {
        job.doneFiles = m[0] as int;
        job.totalFiles = m[1] as int;
        job.current = m[2] as String;
        job.ping();
      } else if (m is List && m.length == 1) {
        job.errors.addAll((m[0] as List).cast<String>());
      }
    });
    Capability? held;
    final watcher = Timer.periodic(const Duration(milliseconds: 150), (_) {
      if (job.paused && !job.cancelled) {
        held ??= iso.pause();
      } else if (held != null) {
        iso.resume(held!);
        held = null;
      }
      if (job.cancelled) {
        iso.kill(priority: Isolate.immediate);
        if (!c.isCompleted) c.complete();
      }
    });
    await c.future;
    watcher.cancel();
    await sub.cancel();
    port.close();
    if (job.cancelled) {
      // A half-written zip is useless.
      if (job.kind == JobKind.zip) {
        try {
          final f = File(args[1] as String);
          if (f.existsSync()) f.deleteSync();
        } catch (_) {}
      }
      throw JobCancelled();
    }
  }
}


String _msg(Object e) {
  if (e is FileSystemException) return e.osError?.message ?? e.message;
  return e.toString();
}

Future<void> _zipWorker(List<Object?> a) async {
  final send = a[0] as SendPort;
  final sources = (a[1] as List).cast<String>();
  final out = a[2] as String;
  final errors = <String>[];
  // Flat list of every file with its name inside the archive.
  final items = <(String, String, bool)>[];
  for (final s in sources) {
    final base = parentOf(s);
    if (FileSystemEntity.isDirectorySync(s)) {
      final cut = base.length + (base.endsWith('/') ? 0 : 1);
      items.add((s, s.substring(cut), true));
      try {
        for (final e in Directory(s).listSync(recursive: true, followLinks: false)) {
          final p = np(e.path);
          items.add((p, p.substring(cut), e is Directory));
        }
      } catch (e) {
        errors.add('$s: $e');
      }
    } else {
      items.add((s, nameOf(s), false));
    }
  }
  final z = ZipWriter.open(out, create: true);
  var done = 0;
  for (final (path, rel, dir) in items) {
    try {
      if (dir) {
        z.addDir(rel, FileStat.statSync(path).modified);
      } else {
        await z.addFile(path, rel, FileStat.statSync(path).modified, pause: (_) => Future<void>.delayed(Duration.zero));
      }
    } catch (e) {
      errors.add('$rel: ${_msg(e)}');
    }
    done++;
    send.send([done, items.length, nameOf(path)]);
  }
  z.finish();
  send.send([errors]);
}

Future<void> _extractWorker(List<Object?> a) async {
  final send = a[0] as SendPort;
  final zip = a[1] as String;
  final outDir = a[2] as String;
  final skip = (a.length > 3 ? a[3] as List : const []).cast<String>().toSet();
  final rename = (a.length > 4 ? a[4] as Map : const {}).cast<String, String>();
  final errors = <String>[];
  RandomAccessFile? input;
  try {
    input = File(zip).openSync();
    final files = readZipDirFrom(input);
    var done = 0;
    final root = Directory(outDir).absolute.path;
    for (final f in files) {
      if (skip.contains(f.name)) {
        done++;
        send.send([done, files.length, nameOf(f.name)]);
        continue;
      }
      final rel = rename[f.name] ?? f.name;
      final dest = Directory('$root/$rel').absolute.path;
      final norm = Uri.file(dest).normalizePath().toFilePath();
      // Zip-slip guard: entries must stay inside the target folder.
      if (!isInside(norm, root)) {
        errors.add('$rel: path outside target');
        continue;
      }
      try {
        if (f.isDir) {
          Directory(norm).createSync(recursive: true);
        } else {
          Directory(parentOf(norm)).createSync(recursive: true);
          await unzipFile(input, f, norm, pause: () => Future<void>.delayed(Duration.zero));
        }
      } catch (e) {
        errors.add('$rel: ${_msg(e)}');
      }
      done++;
      send.send([done, files.length, nameOf(rel)]);
    }
  } catch (e) {
    errors.add('${nameOf(zip)}: ${_msg(e)}');
  } finally {
    input?.closeSync();
  }
  send.send([errors]);
}

/// Entries inside a zip, for browsing.
class ZipItem {
  ZipItem(this.name, this.size, this.isDir, this.modified, [this.crc]);
  final String name; // full path inside the archive, "/" separated
  final int? crc;
  final int size;
  final bool isDir;
  final DateTime modified;
}

Future<List<ZipItem>> readZip(String path) => Isolate.run(() => [
      for (final f in readZipDir(path)) ZipItem(f.isDir ? f.name.substring(0, f.name.length - 1) : f.name, f.size, f.isDir, f.modified, f.crc),
    ]);

/// Unpacks [e] into the local file [dest]; an unfinished file is removed.
Future<void> unzipFile(RandomAccessFile zip, ZipEntry e, String dest, {Future<void> Function()? pause}) async {
  final out = File(dest).openSync(mode: FileMode.write);
  try {
    await unzipTo(zip, e, out.writeFromSync, pause: pause);
    out.closeSync();
  } catch (_) {
    out.closeSync();
    try {
      File(dest).deleteSync();
    } catch (_) {}
    rethrow;
  }
  try {
    File(dest).setLastModifiedSync(e.modified);
  } catch (_) {}
}

/// Extracts one entry to [dest] (used to open a file from inside an archive).
Future<void> extractOne(String zip, String entryName, String dest) => Isolate.run(() async {
      final f = File(zip).openSync();
      try {
        final e = readZipDirFrom(f).firstWhere((e) => e.name == entryName);
        Directory(parentOf(dest)).createSync(recursive: true);
        await unzipFile(f, e, dest);
      } finally {
        f.closeSync();
      }
    });

/// What to look for. Plain data so it can go to the search isolate.
class SearchQuery {
  const SearchQuery({
    this.mask = '',
    this.kinds = const {},
    this.minSize,
    this.maxSize,
    this.after,
    this.content = '',
    this.recursive = true,
    this.hidden = false,
    this.foldersOnly = false,
  });
  final String mask;
  final Set<String> kinds; // Kind names
  final int? minSize, maxSize;
  final DateTime? after;
  final String content;
  final bool recursive, hidden, foldersOnly;

  bool get isEmpty => mask.trim().isEmpty && kinds.isEmpty && minSize == null && maxSize == null && after == null && content.trim().isEmpty && !foldersOnly;
}

bool _matches(Entry e, SearchQuery q, String needle) {
  if (q.foldersOnly && !e.isDir) return false;
  if (!e.isDir) {
    if (q.kinds.isNotEmpty && !q.kinds.contains(e.kind.name)) return false;
    if (q.minSize != null && e.size < q.minSize!) return false;
    if (q.maxSize != null && e.size > q.maxSize!) return false;
  } else if (q.kinds.isNotEmpty || q.minSize != null || q.maxSize != null || needle.isNotEmpty) {
    return false;
  }
  if (q.after != null && e.modified.isBefore(q.after!)) return false;
  if (q.mask.trim().isNotEmpty && !matchesMask(e.name, q.mask)) return false;
  if (needle.isNotEmpty) {
    if (e.size > 4 * 1024 * 1024 || e.size == 0) return false;
    final k = e.kind;
    if (k != Kind.text && k != Kind.code && k != Kind.other && !(k == Kind.sheet && e.ext == 'csv')) return false;
    try {
      final text = utf8.decode(File(e.path).readAsBytesSync(), allowMalformed: true).toLowerCase();
      if (!text.contains(needle)) return false;
    } catch (_) {
      return false;
    }
  }
  return true;
}

/// Recursive search in one background isolate; results stream in batches.
/// Cancel the subscription to stop.
Stream<List<Entry>> search(String root, SearchQuery query) {
  late StreamController<List<Entry>> ctl;
  Isolate? iso;
  final port = ReceivePort();
  ctl = StreamController<List<Entry>>(
    onListen: () async {
      port.listen((m) {
        if (m == null) {
          ctl.close();
          port.close();
        } else if (m is List<Entry>) {
          ctl.add(m);
        }
      });
      iso = await Isolate.spawn(_searchWorker, [port.sendPort, root, query], onExit: port.sendPort);
    },
    onCancel: () {
      iso?.kill(priority: Isolate.immediate);
      port.close();
    },
  );
  return ctl.stream;
}

void _searchWorker(List<Object?> a) {
  final send = a[0] as SendPort;
  final root = a[1] as String;
  final q = a[2] as SearchQuery;
  final needle = q.content.trim().toLowerCase();
  final queue = <String>[root];
  var batch = <Entry>[];
  var n = 0;
  var last = DateTime.now();
  while (queue.isNotEmpty && n < 5000) {
    final r = listDirSync(queue.removeAt(0));
    for (final e in r.entries) {
      if (!q.hidden && e.hidden) continue;
      if (q.recursive && e.isDir && !e.isLink) queue.add(e.path);
      if (_matches(e, q, needle)) {
        batch.add(e);
        n++;
      }
    }
    if (batch.isNotEmpty && DateTime.now().difference(last).inMilliseconds > 120) {
      send.send(batch);
      batch = <Entry>[];
      last = DateTime.now();
    }
  }
  if (batch.isNotEmpty) send.send(batch);
}
