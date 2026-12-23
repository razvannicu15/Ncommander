import 'dart:async';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../core/format.dart';
import '../core/i18n.dart';
import '../models/entry.dart';
import 'fs.dart';
import 'vfs.dart';
import 'vfs_ftp.dart';
import 'vfs_zip.dart';

/// Copy / move / delete when at least one side is FTP or a cloud drive.
class RemoteOps {
  RemoteOps(this.job, this.ask);
  final Job job;
  final Future<ConflictAction> Function(ConflictInfo) ask;

  FutureOr<bool> _cancelled() => job.paused ? _held() : job.cancelled;
  Future<bool> _held() async {
    try {
      await job.gate();
    } on JobCancelled {
      return true;
    }
    return job.cancelled;
  }

  void _bytes(int d) {
    job.doneBytes += d;
    job.ping();
  }

  Future<void> run() async {
    final items = job.items.isNotEmpty ? job.items : job.sources.map(_localEntry).whereType<Entry>().toList();
    await _batch([job.target, for (final e in items) e.path], () async {
      switch (job.kind) {
        case JobKind.delete:
          await _delete(items);
        case JobKind.copy:
        case JobKind.move:
          await _transfer(items, move: job.kind == JobKind.move);
        default:
          break;
      }
    });
  }

  /// Archives touched by the job save their changes once, at the end
  /// (also when it is stopped halfway: what was done stays).
  Future<void> _batch(Iterable<String> paths, Future<void> Function() work) async {
    final zips = paths.map(vfsFor).whereType<ZipVfs>().toSet();
    for (final z in zips) {
      z.begin();
    }
    try {
      await work();
    } finally {
      for (final z in zips) {
        try {
          await z.end();
        } catch (e) {
          job.errors.add(remoteError(e));
        }
      }
    }
  }

  static Entry? _localEntry(String p) {
    final st = FileStat.statSync(p);
    if (st.type == FileSystemEntityType.notFound) return null;
    final dir = st.type == FileSystemEntityType.directory;
    return Entry(path: p, name: nameOf(p), isDir: dir, size: dir ? 0 : st.size, modified: st.modified);
  }

  Future<void> _delete(List<Entry> items) async {
    job.totalFiles = items.length;
    job.ping(force: true);
    for (final e in items) {
      await job.gate();
      job.current = e.name;
      job.ping();
      try {
        final v = vfsFor(e.path);
        if (v != null) {
          await v.delete(e);
        } else if (e.isDir) {
          await Directory(e.path).delete(recursive: true);
        } else {
          await File(e.path).delete();
        }
        job.touched.add(e.path);
      } catch (err) {
        job.errors.add('${e.name}: ${remoteError(err)}');
      }
      job.doneFiles++;
    }
  }

  Future<void> _transfer(List<Entry> items, {required bool move}) async {
    final target = job.target;
    final dstV = vfsFor(target);
    if (isRemote(target) && dstV == null) {
      job.errors.add(tr('Conexiunea nu mai există', 'The connection no longer exists'));
      return;
    }
    for (final e in items) {
      if (isInside(target, e.path)) {
        job.errors.add('${e.name}: ${tr('nu poate fi copiat în el însuși', 'can\'t be copied into itself')}');
        return;
      }
    }
    job.current = '…';
    job.ping(force: true);
    // Totals first, so the bar moves evenly.
    for (final e in items) {
      job.check();
      await _count(e);
    }
    final bothRemote = items.any((e) => isRemote(e.path)) && dstV != null;
    if (bothRemote) job.totalBytes *= 2; // download + upload
    job.ping(force: true);
    if (dstV == null) await Directory(target).create(recursive: true);

    // Same folder: a move does nothing, a copy gets a new name below.
    await _items([for (final e in items) if (!(parentOf(e.path) == target && move)) e], target, move);
  }

  /// Copies of a folder synchronization; missing target folders are created.
  Future<void> sync(List<SyncStep> steps) async {
    job.current = '…';
    job.ping(force: true);
    for (final s in steps) {
      await job.gate();
      await _count(s.src);
    }
    if (steps.any((s) => isRemote(s.src.path) && isRemote(s.dstDir!))) job.totalBytes *= 2;
    job.ping(force: true);
    final byDir = <String, List<Entry>>{};
    for (final s in steps) {
      (byDir[s.dstDir!] ??= []).add(s.src);
    }
    for (final MapEntry(key: dir, value: items) in byDir.entries) {
      await job.gate();
      if (!isRemote(dir)) await Directory(dir).create(recursive: true);
      await _items(items, dir, false);
    }
  }

  /// Files of one folder, several at once when an FTP server is involved
  /// (each FTP file costs round trips; in parallel the line stays busy).
  /// Folders go one after another.
  Future<bool> _items(List<Entry> list, String dstDir, bool move) async {
    var ok = true;
    final files = list.where((e) => !e.isDir).toList();
    final ftp = vfsFor(dstDir) is FtpVfs || (files.isNotEmpty && vfsFor(files.first.path) is FtpVfs);
    final par = ftp && files.length > 1 ? 3 : 1;
    final it = files.iterator;
    Future<void> worker() async {
      while (it.moveNext()) {
        final e = it.current;
        await job.gate();
        ok = await _item(e, dstDir, move) && ok;
      }
    }

    await Future.wait([for (var i = 0; i < par; i++) worker()]);
    for (final d in list.where((e) => e.isDir)) {
      job.check();
      ok = await _item(d, dstDir, move) && ok;
    }
    return ok;
  }

  /// What a remote folder holds, listed once per job (looking each file up
  /// with its own listing made copying many files slow).
  final _lists = <String, Future<Map<String, Entry>>>{};
  Future<Map<String, Entry>> _index(Vfs v, String dir) =>
      _lists[dir] ??= v.list(dir).then((l) => {for (final e in l) e.name: e}).catchError((Object e) {
        _lists.remove(dir);
        throw e;
      });

  Future<void> _count(Entry e) async {
    final v = vfsFor(e.path);
    if (v == null) {
      final st = await measure([e.path]);
      job.totalBytes += st.bytes;
      job.totalFiles += st.files;
      return;
    }
    if (!e.isDir) {
      job.totalBytes += e.size;
      job.totalFiles++;
      return;
    }
    for (final c in await v.list(e.path)) {
      job.check();
      await _count(c);
    }
  }

  Future<List<Entry>> _children(Entry dir) async {
    final v = vfsFor(dir.path);
    if (v != null) return v.list(dir.path);
    return listDirSync(dir.path).entries;
  }

  /// Copies one item into [dstDir]. Returns true when everything arrived
  /// (only then is a moved source removed).
  Future<bool> _item(Entry src, String dstDir, bool move) async {
    job.check();
    final srcV = vfsFor(src.path);
    final dstV = vfsFor(dstDir);

    if (src.isDir) {
      String newDir;
      try {
        if (dstV == null) {
          newDir = join(dstDir, src.name);
          if (parentOf(src.path) == dstDir) {
            newDir = join(dstDir, uniqueName(src.name, (n) => FileSystemEntity.typeSync(join(dstDir, n)) != FileSystemEntityType.notFound));
          }
          await Directory(newDir).create(recursive: true);
        } else {
          final existing = parentOf(src.path) == dstDir ? null : (await _index(dstV, dstDir))[src.name];
          if (existing != null && existing.isDir) {
            newDir = existing.path;
          } else {
            var name = src.name;
            if (existing != null || parentOf(src.path) == dstDir) {
              final names = (await dstV.list(dstDir)).map((e) => e.name).toSet();
              name = uniqueName(name, names.contains);
            }
            newDir = await dstV.mkdir(dstDir, name);
          }
        }
      } catch (err) {
        job.errors.add('${src.name}: ${remoteError(err)}');
        return false;
      }
      var ok = true;
      List<Entry> kids;
      try {
        kids = await _children(src);
      } catch (err) {
        job.errors.add('${src.name}: ${remoteError(err)}');
        return false;
      }
      ok = await _items(kids, newDir, move);
      if (move && ok) {
        try {
          if (srcV != null) {
            await srcV.delete(src);
          } else {
            await Directory(src.path).delete(recursive: true);
          }
          job.touched.add(src.path);
        } catch (err) {
          job.errors.add('${src.name}: ${remoteError(err)}');
        }
      }
      return ok;
    }

    // ---- a file
    var name = srcV?.localName(src) ?? src.name;
    job.current = name;
    job.ping(force: true);
    final factor = srcV != null && dstV != null ? 2 : 1;

    // Existing target?
    Entry? existing;
    bool existsLocal = false;
    try {
      if (dstV == null) {
        final t = FileSystemEntity.typeSync(join(dstDir, name), followLinks: false);
        existsLocal = t != FileSystemEntityType.notFound;
        if (existsLocal) existing = _localEntry(join(dstDir, name));
      } else {
        existing = (await _index(dstV, dstDir))[name];
      }
    } catch (err) {
      job.errors.add('$name: ${remoteError(err)}');
      return false;
    }
    final sameDir = parentOf(src.path) == dstDir;
    if (existing != null || existsLocal) {
      final action = sameDir
          ? ConflictAction.rename
          : await ask(ConflictInfo(name,
              // Google Docs have no size of their own: the date decides.
              srcSize: isGoogleDoc(src) ? existing?.size : src.size, srcTime: src.modified, dstSize: existing?.isDir == true ? null : existing?.size, dstTime: existing?.modified, dstIsDir: existing?.isDir ?? false,
              // Copies made here keep the original date: then size + date is reliable.
              strictTime: dstV == null || dstV.keepsTime,
              same: existing?.isDir == true ? null : () => sameFile(srcV, src, dstV, existing, join(dstDir, name))));
      switch (action) {
        case ConflictAction.cancel:
          job.cancelled = true;
          throw JobCancelled();
        case ConflictAction.skip:
          job.jump(src.size * factor);
          job.doneFiles++;
          job.ping();
          return false;
        case ConflictAction.rename:
          if (dstV == null) {
            name = uniqueName(name, (n) => FileSystemEntity.typeSync(join(dstDir, n), followLinks: false) != FileSystemEntityType.notFound);
          } else {
            final names = (await dstV.list(dstDir)).map((e) => e.name).toSet();
            name = uniqueName(name, names.contains);
          }
        case ConflictAction.skipSame:
          break; // already turned into overwrite / skip by the asker
        case ConflictAction.overwrite:
          if (existing?.isDir == true) {
            try {
              if (dstV == null) {
                await Directory(existing!.path).delete(recursive: true);
              } else {
                await dstV.delete(existing!);
              }
            } catch (_) {}
          }
      }
    }

    String? tmp;
    var attempt = 0;
    while (true) {
    final before = job.doneBytes;
    try {
      if (srcV == null && dstV != null) {
        await dstV.uploadTimed(src.path, dstDir, name, src.modified, _bytes, _cancelled);
      } else if (srcV != null && dstV == null) {
        final dst = join(dstDir, name);
        final part = '$dst.ncpart';
        await srcV.download(src, part, _bytes, _cancelled);
        job.check();
        if (FileSystemEntity.typeSync(dst) == FileSystemEntityType.file) await File(dst).delete();
        await File(part).rename(dst);
        try {
          await File(dst).setLastModified(src.modified);
        } catch (_) {}
        job.touched.add(dst);
      } else if (srcV != null && dstV != null) {
        tmp = await _tempFile(name);
        await srcV.download(src, tmp, _bytes, _cancelled);
        job.check();
        await dstV.uploadTimed(tmp, dstDir, name, src.modified, _bytes, _cancelled);
      }
      job.doneFiles++;
      if (move) {
        if (srcV != null) {
          await srcV.delete(src);
        } else {
          await File(src.path).delete();
        }
        job.touched.add(src.path);
      }
      job.ping();
      return true;
    } on JobCancelled {
      _cleanPart(dstV == null ? '${join(dstDir, name)}.ncpart' : null);
      rethrow;
    } catch (err) {
      if (job.cancelled) {
        _cleanPart(dstV == null ? '${join(dstDir, name)}.ncpart' : null);
        throw JobCancelled();
      }
      _cleanPart(dstV == null ? '${join(dstDir, name)}.ncpart' : null);
      // Network hiccup (Wi-Fi asleep, app was in the background, server
      // dropped us): wait and send this file again, a few times.
      if (transientError(err) && attempt < 4) {
        attempt++;
        job.doneBytes = before;
        job.current = '$name · ${tr('reconectez', 'reconnecting')} ($attempt)';
        job.ping(force: true);
        await Future<void>.delayed(Duration(seconds: 2 * attempt));
        job.check();
        job.current = name;
        continue;
      }
      job.errors.add('$name: ${remoteError(err)}');
      return false;
    } finally {
      if (tmp != null) {
        try {
          File(tmp).deleteSync();
        } catch (_) {}
        tmp = null;
      }
    }
    }
  }

  void _cleanPart(String? p) {
    if (p == null) return;
    try {
      final f = File(p);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }
}

/// A fresh temporary file path in the app cache.
Future<String> _tempFile(String name) async {
  Directory base;
  try {
    base = await getTemporaryDirectory();
  } catch (_) {
    base = Directory.systemTemp;
  }
  final d = Directory('${base.path}/xfer/${DateTime.now().microsecondsSinceEpoch}');
  await d.create(recursive: true);
  return '${d.path}/$name';
}

/// Downloads a remote file to the cache so it can be opened or shared.
Future<String> fetchToCache(Entry e, {OnBytes? onBytes, bool Function()? cancelled}) async {
  final v = vfsFor(e.path)!;
  final path = await _tempFile(v.localName(e));
  await v.download(e, path, onBytes ?? (_) {}, cancelled ?? () => false);
  return path;
}

/// Name check used by the rename dialog on remote folders.
Future<bool> remoteExists(String dir, String name) async {
  final v = vfsFor(dir);
  if (v == null) return false;
  return (await v.find(dir, name)) != null;
}

/// A Google Docs / Sheets / Slides document: exported when downloaded.
bool isGoogleDoc(Entry e) => !e.isDir && (e.mime ?? '').startsWith('application/vnd.google-apps.');

/// Errors worth retrying: the connection, not the file or the permissions.
bool transientError(Object e) {
  if (e is RemoteException && e.status != null) return e.status == 429 || e.status! >= 500;
  if (e is SocketException || e is TimeoutException || e is HandshakeException || e is HttpException) return true;
  final t = e.toString().toLowerCase();
  return t.contains('connection') || t.contains('socket') || t.contains('timed out') || t.contains('broken pipe') ||
      t.contains('network') || t.contains('închis conexiunea') || t.contains('closed the connection') || t.contains('421') || t.contains('425') || t.contains('426');
}

/// Same contents? Uses checksums: the one stored in a zip, the one an FTP
/// server computes (HASH / XCRC / XMD5 / XSHA), or one computed here for
/// files on this device. Null when there's no way without downloading.
Future<bool?> sameFile(Vfs? srcV, Entry src, Vfs? dstV, Entry? dst, String dstLocal) async {
  if (src.isDir || (dst?.isDir ?? false)) return null;
  if (srcV == null && dstV == null) return sameContent(src.path, dstLocal);
  final remotes = [if (srcV != null && srcV is! ZipVfs) srcV, if (dstV != null && dstV is! ZipVfs) dstV];
  if (isGoogleDoc(src) || (dst != null && isGoogleDoc(dst))) return null;
  var algos = const ['crc32', 'sha256', 'sha1', 'md5', 'quickxor'];
  for (final r in remotes) {
    final h = r.hashes;
    algos = [for (final a in algos) if (h.contains(a)) a];
  }
  if (algos.isEmpty) return null;
  // Zip: CRC-32 is stored for every file, free. Otherwise the strongest one.
  final zip = srcV is ZipVfs || dstV is ZipVfs;
  final algo = zip && algos.contains('crc32')
      ? 'crc32'
      : [for (final a in const ['sha256', 'sha1', 'md5', 'quickxor', 'crc32']) if (algos.contains(a)) a].first;
  final a = await _fingerprint(srcV, src, src.path, algo);
  if (a == null) return null;
  final b = await _fingerprint(dstV, dst, dstLocal, algo);
  if (b == null) return null;
  return a == b;
}

Future<String?> _fingerprint(Vfs? v, Entry? e, String local, String algo) async {
  if (v == null) return localHash(local, algo);
  if (e == null) return null;
  if (v.hashes.contains(algo)) return v.hash(e, algo);
  if (v is ZipVfs) {
    // Unpacking one file from a local zip is quick.
    final tmp = await _tempFile(e.name);
    try {
      await v.download(e, tmp, (_) {}, () => false);
      return await localHash(tmp, algo);
    } finally {
      try {
        File(tmp).deleteSync();
      } catch (_) {}
    }
  }
  return null;
}
