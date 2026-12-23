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
/// At the next start (or "Restart") the new Ncommander.exe itself puts its
/// files in place and opens the program. If anything fails, the old files go
/// back. Settings are never touched.

/// Build number of this program; null for local builds, which never update.
final int? myBuild = int.tryParse(const String.fromEnvironment('BUILD'));

const _sources = ['https://noraz.ro/ncommander/', 'https://github.com/razvannicu15/Ncommander/releases/download/latest/'];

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
      r = await lookup(Uri.parse(s), Platform.isAndroid ? 'android' : 'windows');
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
  Future<void> restart() async {
    if (await _handOver()) exit(0);
  }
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

RandomAccessFile? _alive;

/// First thing in main(). True when this process must end: it either put an
/// update in place or handed over to the new version.
Future<bool> updateOnStart(List<String> args) async {
  if (!Platform.isWindows) return false;
  if (args.length >= 3 && args[0] == '--apply') {
    winWaitExit(int.tryParse(args[2]) ?? 0, 20000);
    final ok = await applyUpdate('$programDir/', args[1]);
    await Process.start('${args[1]}/Ncommander.exe', ok ? [] : ['--skip-update'], mode: ProcessStartMode.detached, workingDirectory: args[1]);
    return true;
  }
  // Every open window holds a shared lock; the files are replaced only when
  // this is the only one.
  try {
    final f = File('${Directory.systemTemp.path}/ncommander_${programDir.toLowerCase().hashCode.toUnsigned(32)}.lock').openSync(mode: FileMode.write);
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
    if (alone && !args.contains('--skip-update') && myBuild != null && next != null && next > myBuild!) {
      if (await _handOver()) return true;
    }
  } catch (_) {}
  // What a finished update left behind (its process may still be closing).
  Timer(const Duration(seconds: 6), () {
    final next = _number('$programDir/update/ready.json');
    if (next != null && myBuild != null && next > myBuild!) return;
    for (final n in ['new', 'old', 'ready.json', 'package.zip', 'package.zip.part']) {
      if (updater.step == UpdateStep.downloading || updater.step == UpdateStep.ready) return;
      try {
        final p = '$programDir/update/$n';
        if (FileSystemEntity.isDirectorySync(p)) Directory(p).deleteSync(recursive: true);
        if (File(p).existsSync()) File(p).deleteSync();
      } catch (_) {}
    }
    try {
      Directory('$programDir/update').deleteSync(); // only when empty
    } catch (_) {}
  });
  return false;
}

Future<bool> _handOver() async {
  final exe = '$programDir/update/new/Ncommander.exe';
  if (!File(exe).existsSync()) return false;
  try {
    await Process.start(exe, ['--apply', programDir, '$pid'], mode: ProcessStartMode.detached, workingDirectory: '$programDir/update/new');
    try {
      _alive?.closeSync();
    } catch (_) {}
    return true;
  } catch (_) {
    return false;
  }
}

/// Puts the files of [from] over [target], keeping the old ones until all are
/// in place. On failure everything goes back and the build is remembered, so
/// it isn't tried again at every start.
Future<bool> applyUpdate(String from, String target) async {
  while (from.endsWith('/')) {
    from = from.substring(0, from.length - 1);
  }
  final up = '$target/update';
  final build = _number('$up/ready.json');
  final files = [
    for (final e in Directory(from).listSync(recursive: true))
      if (e is File) np(e.path).substring(from.length + 1),
  ];
  for (var attempt = 0; attempt < 12; attempt++) {
    final old = Directory('$up/old');
    final moved = <String>[], placed = <String>[];
    try {
      if (old.existsSync()) old.deleteSync(recursive: true);
      for (final f in files) {
        final to = File('$target/$f');
        if (to.existsSync()) {
          File('${old.path}/$f').parent.createSync(recursive: true);
          to.renameSync('${old.path}/$f');
          moved.add(f);
        }
        to.parent.createSync(recursive: true);
        placed.add(f);
        File('$from/$f').copySync(to.path);
      }
      File('$up/ready.json').deleteSync();
      if (File('$up/failed.json').existsSync()) File('$up/failed.json').deleteSync();
      return true;
    } catch (_) {
      for (final f in placed) {
        try {
          final x = File('$target/$f');
          if (x.existsSync()) x.deleteSync();
        } catch (_) {}
      }
      for (final f in moved) {
        try {
          File('${old.path}/$f').renameSync('$target/$f');
        } catch (_) {}
      }
      await Future<void>.delayed(const Duration(milliseconds: 700));
    }
  }
  try {
    File('$up/failed.json').writeAsStringSync(jsonEncode({'build': build}));
    File('$up/ready.json').deleteSync();
  } catch (_) {}
  return false;
}
