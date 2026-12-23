import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import '../core/i18n.dart';
import '../models/entry.dart';
import 'fs.dart';
import 'vfs.dart';
import 'zip.dart';

// Outside the class, so nothing but the arguments travels to the isolate.
Future<List<ZipEntry>> _readDir(String zip) => Isolate.run(() => readZipDir(zip));
Future<void> _rewriteZip(String zip, List<ZipEntry> keep) => Isolate.run(() => rewriteZip(zip, keep));

/// A ZIP archive used in a panel like any folder: open, copy out, copy in,
/// delete, rename, new folder, edit. Changes made by one job are saved
/// together, at its end.
class ZipVfs extends Vfs {
  ZipVfs(super.conn);

  String get _zip => conn.host;

  List<ZipEntry>? _items;
  String _stamp = '';

  // ---- pending changes
  int _depth = 0;
  ZipWriter? _w;
  bool _rewrite = false;

  /// "dir/sub" for "zip://id/dir/sub" ("" at the root).
  String _inner(String path) => relOf(path).replaceFirst(RegExp('^/+'), '');

  String _stat() {
    final s = File(_zip).statSync();
    return '${s.size}:${s.modified.microsecondsSinceEpoch}';
  }

  Future<List<ZipEntry>> _all() async {
    if (_w != null) return _w!.entries;
    if (_rewrite) return _items!;
    // Read again when another program changed the archive.
    final now = _stat();
    if (_items == null || now != _stamp) {
      _items = await _readDir(_zip);
      _stamp = now;
    }
    return _items!;
  }

  @override
  Future<List<Entry>> list(String path) async {
    final dir = _inner(path);
    final prefix = dir.isEmpty ? '' : '$dir/';
    final out = <String, Entry>{};
    for (final it in await _all()) {
      if (!it.name.startsWith(prefix) || it.name.length == prefix.length) continue;
      final rest = it.name.substring(prefix.length);
      final slash = rest.indexOf('/');
      final child = slash < 0 ? rest : rest.substring(0, slash);
      if (child.isEmpty) continue;
      // Folders may exist only as part of a file's path.
      final isDir = slash >= 0;
      final had = out[child];
      if (had == null || (isDir && !had.isDir)) {
        out[child] = Entry(
          path: join(path, child),
          name: child,
          isDir: isDir,
          size: isDir ? 0 : it.size,
          modified: it.modified,
          id: isDir ? null : it.name,
        );
      }
    }
    return out.values.toList();
  }

  Future<ZipEntry?> entryOf(Entry e) async {
    final id = e.id ?? _inner(e.path);
    for (final it in await _all()) {
      if (it.name == id) return it;
    }
    return null;
  }

  /// A small file's contents without unpacking it to disk (thumbnails).
  Future<(String, ZipEntry)?> source(Entry e) async {
    if (_depth > 0) return null;
    final it = await entryOf(e);
    return it == null ? null : (_zip, it);
  }

  @override
  List<String> get hashes => const ['crc32'];

  @override
  bool get keepsTime => true;

  @override
  Future<String?> hash(Entry e, String algo) async =>
      algo == 'crc32' ? (await entryOf(e))?.crc.toRadixString(16).padLeft(8, '0') : null;

  Future<void> _pause(Cancelled cancelled) async {
    // Lets the interface breathe between blocks.
    await Future<void>.delayed(Duration.zero);
    if (await cancelled()) throw JobCancelled();
  }

  @override
  Future<void> download(Entry e, String localPath, OnBytes onBytes, Cancelled cancelled) async {
    final it = await entryOf(e);
    if (it == null) throw RemoteException(tr('Fișierul nu mai e în arhivă', 'The file is no longer in the archive'));
    Directory(parentOf(localPath)).createSync(recursive: true);
    final f = File(_zip).openSync();
    var told = 0;
    try {
      final out = File(localPath).openSync(mode: FileMode.write);
      try {
        await unzipTo(f, it, (b) {
          out.writeFromSync(b);
          told += b.length;
          onBytes(b.length);
        }, pause: () => _pause(cancelled));
      } finally {
        out.closeSync();
      }
    } catch (_) {
      if (told > 0) onBytes(-told);
      rethrow;
    } finally {
      f.closeSync();
    }
  }

  // ------------------------------------------------------------- changes

  @override
  void begin() => _depth++;

  @override
  Future<void> end() async {
    if (--_depth > 0) return;
    await _save();
  }

  Future<void> _save() async {
    final w = _w;
    _w = null;
    try {
      if (w != null) w.finish();
      if (_rewrite) {
        // Without what was deleted or replaced, so the file really shrinks.
        final keep = w?.entries ?? _items!;
        await _rewriteZip(_zip, keep);
      }
    } finally {
      _rewrite = false;
      _items = null;
    }
  }

  Future<T> _change<T>(Future<T> Function() f) async {
    begin();
    try {
      return await f();
    } finally {
      await end();
    }
  }

  Future<ZipWriter> _writer() async {
    if (_w != null) return _w!;
    if (_rewrite) await _save(); // deleted things go first, then the new ones
    return _w = ZipWriter.open(_zip);
  }

  @override
  Future<String> mkdir(String dir, String name) => _change(() async {
        final path = join(dir, name);
        (await _writer()).addDir(_inner(path), DateTime.now());
        return path;
      });

  @override
  Future<void> upload(String localPath, String dir, String name, OnBytes onBytes, Cancelled cancelled) =>
      uploadTimed(localPath, dir, name, File(localPath).lastModifiedSync(), onBytes, cancelled);

  @override
  Future<void> uploadTimed(String localPath, String dir, String name, DateTime time, OnBytes onBytes, Cancelled cancelled) => _change(() async {
        if (localPath == _zip) throw RemoteException(tr('Arhiva nu poate fi pusă în ea însăși', 'The archive can\'t go into itself'));
        final id = _inner(join(dir, name));
        final w = await _writer();
        if (w.has(id)) _rewrite = true;
        await w.addFile(localPath, id, time, pause: (n) async {
          onBytes(n);
          await _pause(cancelled);
        });
      });

  @override
  Future<void> delete(Entry e) => _change(() async {
        final id = _inner(e.path);
        (await _all()).removeWhere((x) => x.name == id || x.name.startsWith('$id/'));
        _w?.reindex();
        _rewrite = true;
      });

  @override
  Future<void> rename(Entry e, String newName) => _change(() async {
        final id = _inner(e.path);
        final slash = id.lastIndexOf('/');
        final to = '${slash < 0 ? '' : id.substring(0, slash + 1)}$newName';
        final all = await _all();
        if (to != id && all.any((x) => x.name == to || x.name.startsWith('$to/'))) {
          throw RemoteException(tr('Numele există deja', 'The name already exists'));
        }
        for (final x in all) {
          if (x.name == id || x.name.startsWith('$id/')) x.rename(to + x.name.substring(id.length));
        }
        _w?.reindex();
        _rewrite = true;
      });
}
