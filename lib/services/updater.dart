import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'fs.dart';
import 'win.dart';
import 'zip.dart';

/// Keeps the program up to date from noraz.ro (GitHub when the site doesn't
/// answer): version.json says what is current, the package is checked against
/// the size and SHA-256 written there.
///
/// Windows: the new version is unpacked in "update\new" beside the program.
/// At the next start (or "Restart") the running program moves its own files
/// aside, moves the new ones in and opens the new version. It stays until the
/// new version says it is on screen; when that doesn't happen (blocked by an
/// antivirus, damaged…) the old files go back and it carries on. Settings are
/// never touched. What happened is written in update.log.

/// Build number of this program; null for local builds, which never update.
final int? myBuild = int.tryParse(const String.fromEnvironment('BUILD'));

const _sources = ['https://noraz.ro/ncommander/', 'https://github.com/razvannicu15/Ncommander/releases/download/latest/'];

/// The package's name in version.json. Versions up to 195 look for "windows"
/// and had a weaker way to update, so they no longer find anything by
/// themselves: from those, the installer is needed once.
const windowsKey = 'win';

/// The published version, for this system.
class Release {
  Release(this.build, this.version, this.url, this.size, this.sha256, this.page);
  final int build, size;
  final String version, sha256;
  final Uri url, page;

  /// Null when the file isn't a valid description. The package must come from
  /// the same place as the description.
  static Release? parse(String body, Uri base, String system) {
    try {
      final j = jsonDecode(body) as Map<String, dynamic>;
      final p = j[system] as Map<String, dynamic>;
      final url = base.resolve(p['file'] as String);
      final sha = (p['sha256'] as String).toLowerCase();
      if (url.host != base.host || url.scheme != base.scheme || !RegExp(r'^[0-9a-f]{64}$').hasMatch(sha)) return null;
      return Release(j['build'] as int, j['version'] as String, url, p['size'] as int, sha, base);
    } catch (_) {
      return null;
    }
  }
}

enum UpdateStep { idle, checking, current, available, downloading, ready, failed }

class Updater extends ChangeNotifier {
  UpdateStep step = UpdateStep.idle;
  Release? release;
  double progress = 0;
  String? _package; // Android: the downloaded APK

  void _set(UpdateStep s) {
    step = s;
    notifyListeners();
  }

  /// Looks for a new version; with [fetch] downloads it too. Never throws:
  /// without internet the program simply stays as it is.
  Future<void> check({required bool fetch}) async {
    if (step == UpdateStep.checking || step == UpdateStep.downloading || step == UpdateStep.ready) return;
    _set(UpdateStep.checking);
    Release? r;
    for (final s in _sources) {
      r = await lookup(Uri.parse(s), Platform.isAndroid ? 'android' : windowsKey);
      if (r != null) break;
    }
    release = r;
    if (r == null) return _set(UpdateStep.failed);
    if (myBuild == null || r.build <= myBuild!) return _set(UpdateStep.current);
    if (Platform.isWindows && (_failed() == r.build || !folderWritable(programDir))) return _set(UpdateStep.available);
    _set(UpdateStep.available);
    if (fetch && Platform.isWindows) await download();
  }

  Future<void> download() async {
    final r = release;
    if (r == null || step == UpdateStep.downloading) return;
    progress = 0;
    _set(UpdateStep.downloading);
    try {
      if (Platform.isWindows) {
        final up = '$programDir/update';
        final zip = '$up/package.zip';
        final fresh = Directory('$up/new');
        if (fresh.existsSync()) fresh.deleteSync(recursive: true);
        Directory(up).createSync(recursive: true);
        await fetchPackage(r, zip, _tick);
        await unpackUpdate(zip, fresh.path);
        File(zip).deleteSync();
        if (!File('${fresh.path}/Ncommander.exe').existsSync()) throw const FormatException('no program in the package');
        File('$up/ready.json').writeAsStringSync(jsonEncode({'build': r.build, 'version': r.version}));
      } else {
        final dir = await getTemporaryDirectory();
        _package = '${dir.path}/Ncommander-${r.version}.apk';
        await fetchPackage(r, _package!, _tick);
      }
      _set(UpdateStep.ready);
    } catch (_) {
      _set(UpdateStep.available);
    }
  }

  void _tick(double p) {
    if (p - progress < 0.01 && p < 1) return;
    progress = p;
    notifyListeners();
  }

  String? get apk => _package;

  /// "Restart": the new version takes over now.
  Future<bool> restart() async {
    final busy = _wait;
    if (busy) return false;
    _wait = true;
    try {
      // Another window of the program keeps the files in use.
      try {
        _alive?.unlockSync();
        _alive?.lockSync(FileLock.exclusive);
        _alive?.unlockSync();
        _alive?.lockSync(FileLock.shared);
      } catch (_) {
        _alive?.lockSync(FileLock.shared);
        return false;
      }
      final gate = File(_lockName('swap')).openSync(mode: FileMode.write);
      try {
        gate.lockSync(FileLock.exclusive);
        if (await _handOver()) exit(0);
      } finally {
        gate.closeSync();
      }
      _set(UpdateStep.available);
      return true;
    } finally {
      _wait = false;
    }
  }

  bool _wait = false;
}

final updater = Updater();

/// Reads version.json at [base].
Future<Release?> lookup(Uri base, String system) async {
  final c = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  try {
    // The number only keeps old copies in caches out of the way.
    final q = await c.getUrl(base.resolve('version.json?t=${DateTime.now().millisecondsSinceEpoch ~/ 60000}'));
    q.headers.set(HttpHeaders.userAgentHeader, 'Ncommander');
    final a = await q.close().timeout(const Duration(seconds: 12));
    final body = await a.transform(utf8.decoder).join().timeout(const Duration(seconds: 12));
    return a.statusCode == 200 ? Release.parse(body, base, system) : null;
  } catch (_) {
    return null;
  } finally {
    c.close(force: true);
  }
}

/// Downloads the package to [dest] and checks its size and SHA-256.
Future<void> fetchPackage(Release r, String dest, void Function(double) onProgress) async {
  final c = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  final part = File('$dest.part');
  final out = part.openWrite();
  crypto.Digest? digest;
  final sum = crypto.sha256.startChunkedConversion(ChunkedConversionSink.withCallback((l) => digest = l.single));
  var got = 0;
  try {
    final q = await c.getUrl(r.url);
    q.headers.set(HttpHeaders.userAgentHeader, 'Ncommander');
    final a = await q.close().timeout(const Duration(seconds: 30));
    if (a.statusCode != 200) throw HttpException('HTTP ${a.statusCode}');
    await for (final b in a.timeout(const Duration(seconds: 60))) {
      got += b.length;
      if (got > r.size) throw const FormatException('wrong size');
      sum.add(b);
      out.add(b);
      onProgress(got / r.size);
    }
    sum.close();
    await out.close();
    if (got != r.size || '$digest' != r.sha256) throw const FormatException('the package does not match');
    final f = File(dest);
    if (f.existsSync()) f.deleteSync();
    part.renameSync(dest);
  } catch (_) {
    await out.close();
    if (part.existsSync()) part.deleteSync();
    rethrow;
  } finally {
    c.close(force: true);
  }
}

Future<void> unpackUpdate(String zip, String dir) => Isolate.run(() async {
      final f = File(zip).openSync();
      try {
        for (final e in readZipDirFrom(f)) {
          final parts = e.name.split('/').where((p) => p.isNotEmpty && p != '.').toList();
          if (parts.isEmpty) continue;
          if (parts.any((p) => p == '..' || p.contains(':'))) throw const FormatException('bad path');
          final to = '$dir/${parts.join('/')}';
          if (e.isDir) {
            Directory(to).createSync(recursive: true);
          } else {
            File(to).parent.createSync(recursive: true);
            await unzipFile(f, e, to);
          }
        }
      } finally {
        f.closeSync();
      }
    });

// ----------------------------------------------------------- Windows swap

int? _number(String file) {
  try {
    return (jsonDecode(File(file).readAsStringSync()) as Map)['build'] as int;
  } catch (_) {
    return null;
  }
}

int? _failed() => _number('$programDir/update/failed.json');

/// A short history beside the program, to see what an update did.
void _log(String t) {
  try {
    final f = File('$programDir/update.log');
    if (f.existsSync() && f.lengthSync() > 40000) f.deleteSync();
    f.writeAsStringSync('${DateTime.now().toIso8601String().substring(0, 19)} [$pid ${myBuild ?? '-'}] $t\n', mode: FileMode.append);
  } catch (_) {}
}

RandomAccessFile? _alive;

String _lockName(String what) => '${Directory.systemTemp.path}/ncommander_${programDir.toLowerCase().hashCode.toUnsigned(32)}.$what';

/// First thing in main(). True when this process must end, because the new
/// version is already on screen.
Future<bool> updateOnStart(List<String> args) async {
  if (!Platform.isWindows) return false;
  // How versions up to 195 hand over: only reached if one of them finds this
  // package. The program is opened again whatever happens.
  if (args.length >= 3 && args[0] == '--apply') {
    winWaitExit(int.tryParse(args[2]) ?? 0, 20000);
    final ok = await swapWithRetry('$programDir/', args[1], copy: true);
    await Process.start('${args[1]}/Ncommander.exe', ok ? [] : ['--skip-update'], mode: ProcessStartMode.detached, workingDirectory: args[1]);
    return true;
  }
  try {
    // Someone else is putting an update in place right now: wait for it.
    final gate = File(_lockName('swap')).openSync(mode: FileMode.write);
    for (var i = 0; i < 60 && !args.contains('--updated'); i++) {
      try {
        gate.lockSync(FileLock.exclusive);
        break;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    }
    // Every open window holds a shared lock; files are replaced only when
    // this is the only one.
    final f = File(_lockName('lock')).openSync(mode: FileMode.write);
    var alone = true;
    try {
      f.lockSync(FileLock.exclusive);
      f.unlockSync();
    } catch (_) {
      alone = false;
    }
    f.lockSync(FileLock.shared);
    _alive = f;
    final next = _number('$programDir/update/ready.json');
    if (alone && !args.contains('--updated') && myBuild != null && next != null && next > myBuild!) {
      if (await _handOver()) return true;
    }
    gate.closeSync();
  } catch (e) {
    _log('start: $e');
  }
  Timer(const Duration(seconds: 6), _tidy);
  return false;
}

/// The new version is on screen: the old one may go.
void updateConfirmed(List<String> args) {
  if (!Platform.isWindows || !args.contains('--updated')) return;
  try {
    File('$programDir/update/ok').writeAsStringSync('$pid');
    _log('new version is on screen');
  } catch (_) {}
}

/// What a finished update left behind.
void _tidy() {
  if (updater.step == UpdateStep.downloading || updater.step == UpdateStep.ready) return;
  final next = _number('$programDir/update/ready.json');
  if (next != null && myBuild != null && next > myBuild!) return;
  for (final n in ['new', 'old', 'ok', 'ready.json', 'package.zip', 'package.zip.part']) {
    try {
      final p = '$programDir/update/$n';
      if (FileSystemEntity.isDirectorySync(p)) Directory(p).deleteSync(recursive: true);
      if (File(p).existsSync()) File(p).deleteSync();
    } catch (_) {}
  }
  try {
    Directory('$programDir/update').deleteSync(); // only when empty
  } catch (_) {}
}

/// Changes the files, opens the new version and waits for its sign of life.
/// False: everything is as before and this process goes on.
Future<bool> _handOver() async {
  final up = '$programDir/update', from = '$up/new';
  if (!File('$from/Ncommander.exe').existsSync()) return false;
  final build = _number('$up/ready.json');
  final ok = File('$up/ok');
  _log('update to $build');
  try {
    if (ok.existsSync()) ok.deleteSync();
  } catch (_) {}
  if (!await swapWithRetry(from, programDir)) {
    _log('files could not be replaced, old version kept');
    return false;
  }
  int? child;
  try {
    child = (await Process.start('$programDir/Ncommander.exe', ['--updated'], mode: ProcessStartMode.detached, workingDirectory: programDir)).pid;
    _log('started $child');
    // As long as it runs it gets time (a virus scanner may hold it up).
    for (var i = 0; i < 300; i++) {
      if (ok.existsSync()) return true;
      if (!winRunning(child)) break;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    if (ok.existsSync()) return true;
    _log('the new version did not open');
  } catch (e) {
    _log('the new version could not be started: $e');
  }
  if (child != null && winRunning(child)) {
    Process.killPid(child);
    winWaitExit(child, 5000);
  }
  final back = await swapBack(from, programDir);
  _log(back ? 'old version put back' : 'old version could NOT be put back');
  _remember(up, build);
  return false;
}

/// This build failed here: not tried again by itself.
void _remember(String up, int? build) {
  try {
    File('$up/failed.json').writeAsStringSync(jsonEncode({'build': build}));
    final r = File('$up/ready.json');
    if (r.existsSync()) r.deleteSync();
  } catch (_) {}
}

List<String> _filesIn(String dir) {
  final l = [
    for (final e in Directory(dir).listSync(recursive: true))
      if (e is File) np(e.path).substring(dir.length + 1),
  ];
  // The program itself last: until then the old one can still be opened.
  return l..sort((a, b) => (a.endsWith('.exe') ? 1 : 0) - (b.endsWith('.exe') ? 1 : 0));
}

/// Puts the files of [from] in [target]; the previous ones wait in
/// target/update/old. Either all are changed or none.
Future<bool> swapWithRetry(String from, String target, {bool copy = false}) async {
  while (from.endsWith('/')) {
    from = from.substring(0, from.length - 1);
  }
  final up = '$target/update', old = '$up/old';
  final build = _number('$up/ready.json');
  for (var attempt = 0; attempt < 8; attempt++) {
    final done = <(String, bool)>[]; // file, had an old one
    String? now;
    try {
      if (Directory(old).existsSync()) Directory(old).deleteSync(recursive: true);
      for (final f in _filesIn(from)) {
        now = f;
        final to = File('$target/$f');
        final had = to.existsSync();
        if (had) {
          File('$old/$f').parent.createSync(recursive: true);
          to.renameSync('$old/$f');
        }
        done.add((f, had));
        to.parent.createSync(recursive: true);
        copy ? File('$from/$f').copySync(to.path) : File('$from/$f').renameSync(to.path);
      }
      final r = File('$up/ready.json');
      if (r.existsSync()) r.deleteSync();
      final x = File('$up/failed.json');
      if (x.existsSync()) x.deleteSync();
      return true;
    } catch (e) {
      _log('attempt ${attempt + 1}, $now: $e');
      // Never try again over a half-restored folder: its old files are the
      // only copy.
      if (!await _undo(done, from, target, copy)) return false;
      await Future<void>.delayed(const Duration(milliseconds: 600));
    }
  }
  _remember(up, build);
  return false;
}

/// Undoes a finished swap (the new version didn't open).
Future<bool> swapBack(String from, String target) {
  final old = '$target/update/old';
  final had = Directory(old).existsSync() ? _filesIn(old).toSet() : <String>{};
  // Files only the new version has are harmless; those it replaced matter.
  return _undo([for (final f in had) (f, true)], from, target, false);
}

Future<bool> _undo(List<(String, bool)> done, String from, String target, bool copy) async {
  var all = true;
  for (final (f, had) in done.reversed) {
    final to = File('$target/$f'), back = File('$target/update/old/$f'), src = File('$from/$f');
    var ok = false;
    for (var i = 0; i < 20 && !ok; i++) {
      try {
        if (had && !back.existsSync()) {
          ok = to.existsSync(); // already back
          break;
        }
        if (to.existsSync()) {
          if (copy || src.existsSync()) {
            to.deleteSync();
          } else {
            src.parent.createSync(recursive: true);
            to.renameSync(src.path);
          }
        }
        if (had) back.renameSync(to.path);
        ok = true;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }
    }
    if (!ok) {
      all = false;
      _log('could not restore $f');
    }
  }
  return all;
}
