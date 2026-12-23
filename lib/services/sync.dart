import 'dart:io';

import '../core/format.dart';
import '../models/entry.dart';
import 'fs.dart';
import 'remote_ops.dart';
import 'vfs.dart';

/// How an item compares between the two folders.
enum SyncState { same, onlyLeft, onlyRight, newerLeft, newerRight, differ, clash }

/// What happens to it.
enum SyncDo { none, toRight, toLeft, delLeft, delRight }

enum SyncMode { toRight, both, toLeft }

/// One file (or a whole folder that exists on one side only).
class SyncRow {
  SyncRow(this.rel, this.leftDir, this.rightDir, this.left, this.right, this.state);

  /// Path inside the compared folders.
  final String rel;

  /// The folders it belongs to (both exist).
  final String leftDir, rightDir;
  final Entry? left, right;
  final SyncState state;
  SyncDo act = SyncDo.none;

  Entry get any => left ?? right!;
  bool get isDir => any.isDir;

  SyncStep? get step => switch (act) {
        SyncDo.none => null,
        SyncDo.toRight => SyncStep(left!, rightDir),
        SyncDo.toLeft => SyncStep(right!, leftDir),
        SyncDo.delLeft => SyncStep(left!, null),
        SyncDo.delRight => SyncStep(right!, null),
      };
}

/// Default action. [mirror] makes the target an exact copy of the source:
/// newer files there are replaced and extra ones deleted.
SyncDo syncDefault(SyncState s, SyncMode m, {bool mirror = false}) {
  if (s == SyncState.same || s == SyncState.clash) return SyncDo.none;
  switch (m) {
    case SyncMode.toRight:
      return switch (s) {
        SyncState.onlyRight => mirror ? SyncDo.delRight : SyncDo.none,
        SyncState.newerRight => mirror ? SyncDo.toRight : SyncDo.none,
        _ => SyncDo.toRight,
      };
    case SyncMode.toLeft:
      return switch (s) {
        SyncState.onlyLeft => mirror ? SyncDo.delLeft : SyncDo.none,
        SyncState.newerLeft => mirror ? SyncDo.toLeft : SyncDo.none,
        _ => SyncDo.toLeft,
      };
    case SyncMode.both:
      return switch (s) {
        SyncState.onlyLeft || SyncState.newerLeft => SyncDo.toRight,
        SyncState.onlyRight || SyncState.newerRight => SyncDo.toLeft,
        _ => SyncDo.none, // changed on both sides: you decide
      };
  }
}

/// Names to leave out: "node_modules; .git; *.log". Without wildcards the
/// name has to match exactly.
bool syncSkipped(String name, String skip) {
  for (final p in skip.split(RegExp(r'[;,]')).map((s) => s.trim()).where((s) => s.isNotEmpty)) {
    if (p.contains('*') || p.contains('?')) {
      if (matchesMask(name, p)) return true;
    } else if (p.toLowerCase() == name.toLowerCase()) {
      return true;
    }
  }
  return false;
}

Future<List<Entry>> _ls(String dir) async {
  final v = vfsFor(dir);
  if (v != null) return v.list(dir);
  if (isRemote(dir)) throw RemoteException('?');
  final r = await listDir(dir);
  if (r.error != null) throw RemoteException('$dir: ${r.error}');
  return r.entries;
}

/// Compares two folders with everything below them. Files with the same size
/// but another date are compared by checksum where that's possible.
Future<List<SyncRow>> compareFolders(
  String left,
  String right, {
  String skip = '',
  bool Function()? cancelled,
  void Function(String dir, int found)? onProgress,
}) async {
  final out = <SyncRow>[];
  final fold = Platform.isWindows && !isRemote(left) && !isRemote(right);

  Map<String, Entry> index(List<Entry> l, String dir) {
    final v = vfsFor(dir);
    final m = <String, Entry>{};
    for (final e in l) {
      if (e.isLink || e.name.endsWith('.ncpart') || syncSkipped(e.name, skip)) continue;
      final n = isGoogleDoc(e) && v != null ? v.localName(e) : e.name;
      m.putIfAbsent(fold ? n.toLowerCase() : n, () => e);
    }
    return m;
  }

  Future<void> walk(String l, String r, String rel) async {
    if (cancelled?.call() ?? false) return;
    onProgress?.call(rel, out.length);
    final both = await Future.wait([_ls(l), _ls(r)]);
    final a = index(both[0], l), b = index(both[1], r);
    final names = {...a.keys, ...b.keys}.toList()..sort(naturalCompare);
    final deeper = <(String, String, String)>[];
    for (final n in names) {
      if (cancelled?.call() ?? false) return;
      final x = a[n], y = b[n];
      final path = rel.isEmpty ? (x ?? y)!.name : '$rel/${(x ?? y)!.name}';
      if (x == null) {
        out.add(SyncRow(path, l, r, null, y, SyncState.onlyRight));
      } else if (y == null) {
        out.add(SyncRow(path, l, r, x, null, SyncState.onlyLeft));
      } else if (x.isDir != y.isDir) {
        out.add(SyncRow(path, l, r, x, y, SyncState.clash));
      } else if (x.isDir) {
        deeper.add((x.path, y.path, path));
      } else {
        out.add(SyncRow(path, l, r, x, y, await _compare(x, y)));
      }
    }
    for (final (dl, dr, p) in deeper) {
      await walk(dl, dr, p);
    }
  }

  await walk(left, right, '');
  return out;
}

Future<SyncState> _compare(Entry l, Entry r) async {
  final same = sameTime(l.modified, r.modified);
  final doc = isGoogleDoc(l) || isGoogleDoc(r);
  if (same && (doc || l.size == r.size)) return SyncState.same;
  final lv = vfsFor(l.path), rv = vfsFor(r.path);
  if (!doc && l.size == r.size) {
    bool? eq;
    try {
      eq = await sameFile(lv, l, rv, r, r.path);
    } catch (_) {}
    if (eq == true) return SyncState.same;
    if (eq == null) {
      // The server can't tell and doesn't keep dates: its date is the upload
      // time, so a copy that isn't older is the same file.
      if (rv != null && !rv.keepsTime && r.modified.isAfter(l.modified)) return SyncState.same;
      if (lv != null && !lv.keepsTime && l.modified.isAfter(r.modified)) return SyncState.same;
    }
  }
  if (same) return SyncState.differ;
  return l.modified.isAfter(r.modified) ? SyncState.newerLeft : SyncState.newerRight;
}
