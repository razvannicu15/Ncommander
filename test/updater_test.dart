import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:ncommander/services/fs.dart';
import 'package:ncommander/services/secrets.dart';
import 'package:ncommander/services/updater.dart';

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('nc_upd'));
  tearDown(() => tmp.deleteSync(recursive: true));
  String p(String r) => '${tmp.path}/$r';
  void write(String r, String t) => File(p(r))
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(t);

  test('version.json, download, check and unpack', () async {
    write('v2/Ncommander.exe', 'program nou');
    write('v2/data/app.so', 'cod nou');
    final j = Job(JobKind.zip, [p('v2/Ncommander.exe'), p('v2/data')], target: tmp.path, zipName: 'pkg.zip');
    await FileOps((_) async => fail('no question')).run(j);
    final bytes = File(p('pkg.zip')).readAsBytesSync();
    List<int> served = bytes;
    var file = 'files/n.zip';
    final server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((q) async {
      if (q.uri.path == '/nc/version.json') {
        q.response.write(jsonEncode({
          'version': '0.1.300',
          'build': 300,
          'windows': {'file': file, 'size': bytes.length, 'sha256': '${crypto.sha256.convert(bytes)}'},
        }));
      } else if (q.uri.path == '/nc/files/n.zip') {
        q.response.add(served);
      } else {
        q.response.statusCode = 404;
      }
      await q.response.close();
    });
    final base = Uri.parse('http://127.0.0.1:${server.port}/nc/');
    final r = (await lookup(base, 'windows'))!;
    expect((r.build, r.version), (300, '0.1.300'));
    expect(await lookup(base, 'android'), isNull);
    expect(await lookup(base.resolve('nimic/'), 'windows'), isNull);
    var last = 0.0;
    await fetchPackage(r, p('got.zip'), (x) => last = x);
    expect(last, 1.0);
    await unpackUpdate(p('got.zip'), p('new'));
    expect(File(p('new/data/app.so')).readAsStringSync(), 'cod nou');

    // A changed package is refused and leaves nothing behind.
    served = [...bytes]..[10] ^= 1;
    await expectLater(fetchPackage(r, p('bad.zip'), (_) {}), throwsFormatException);
    expect(File(p('bad.zip')).existsSync() || File(p('bad.zip.part')).existsSync(), isFalse);

    // The package can't be sent to another server.
    file = 'https://altundeva.example/n.zip';
    expect(await lookup(base, 'windows'), isNull);
    await server.close(force: true);
    expect(await lookup(base, 'windows'), isNull, reason: 'no server: quiet');
  });

  test('update goes in, settings stay; a failed one goes back', () async {
    write('app/Ncommander.exe', 'vechi');
    write('app/data/app.so', 'vechi');
    write('app/Ncommander.json', 'setări');
    write('app/update/ready.json', '{"build": 300}');
    write('app/update/new/Ncommander.exe', 'nou');
    write('app/update/new/data/app.so', 'nou');
    write('app/update/new/data/x/y.txt', 'nou');
    expect(await swapWithRetry(p('app/update/new'), p('app')), isTrue);
    expect(File(p('app/Ncommander.exe')).readAsStringSync(), 'nou');
    expect(File(p('app/data/x/y.txt')).readAsStringSync(), 'nou');
    expect(File(p('app/Ncommander.json')).readAsStringSync(), 'setări');
    expect(File(p('app/update/ready.json')).existsSync(), isFalse);

    // The new version doesn't open: the old files come back.
    expect(await swapBack(p('app/update/new'), p('app')), isTrue);
    expect(File(p('app/Ncommander.exe')).readAsStringSync(), 'vechi');
    expect(File(p('app/data/app.so')).readAsStringSync(), 'vechi');

    // "b" is a folder where a file has to go: every try fails.
    write('app2/a', 'vechi');
    write('app2/z', 'vechi');
    Directory(p('app2/b')).createSync();
    write('app2/update/ready.json', '{"build": 301}');
    write('app2/update/new/a', 'nou');
    write('app2/update/new/b', 'nou');
    write('app2/update/new/z', 'nou');
    expect(await swapWithRetry(p('app2/update/new'), p('app2')), isFalse);
    expect(File(p('app2/a')).readAsStringSync(), 'vechi');
    expect(File(p('app2/z')).readAsStringSync(), 'vechi');
    expect(File(p('app2/update/new/a')).readAsStringSync(), 'nou', reason: 'the package is whole again');
    expect((jsonDecode(File(p('app2/update/failed.json')).readAsStringSync()) as Map)['build'], 301);
  });

  test('with a master password the secrets are portable', () async {
    portableSecrets = true;
    addTearDown(() => portableSecrets = Platform.isWindows);
    final key = await deriveKey('parola', randomBytes(16));
    final s = await sealSecret('ftp-secret', master: key);
    expect(s, startsWith('v2:'));
    final o = await openSecret(s);
    expect(o.plain, isNull);
    expect(await openLocked(key, o.locked!), 'ftp-secret');
    expect(await sealSecret('x'), startsWith('v1:'), reason: 'without one: only this PC');
  });
}
