@TestOn('windows')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ncommander/services/fs.dart';
import 'package:ncommander/services/win.dart';

/// Real Windows calls (the CI's Windows job).
void main() {
  test('deleting sends files and folders to the Recycle Bin', () async {
    final d = Directory('${Platform.environment['USERPROFILE']!.replaceAll(r'\', '/')}/nc_bin_test')..createSync();
    final name = 'nc_${DateTime.now().millisecondsSinceEpoch}';
    final f = '${d.path}/${name}_ăș.txt', sub = '${d.path}/${name}_dir';
    File(f).writeAsStringSync('x');
    File('$sub/in.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync('y');
    expect(winHasBin(f), isTrue);
    final j = Job(JobKind.delete, [f, sub])..toBin = true;
    await FileOps((_) async => fail('no question')).run(j);
    expect(j.errors, isEmpty);
    expect(File(f).existsSync(), isFalse);
    expect(Directory(sub).existsSync(), isFalse);
    final r = await Process.run('powershell', ['-NoProfile', '-Command', r'(New-Object -ComObject Shell.Application).NameSpace(10).Items() | ForEach-Object { $_.Name }']);
    expect('${r.stdout}', contains('${name}_dir'), reason: 'must be in the bin, not gone');
    d.deleteSync(recursive: true);
  });
}
