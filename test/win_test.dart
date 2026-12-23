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

  test('Windows makes thumbnails, also for formats the app has no decoder for', () async {
    final d = Directory.systemTemp.createTempSync('nc_thumb');
    final dir = d.path.replaceAll(r'\', '/');
    final r = await Process.run('powershell', [
      '-NoProfile',
      '-Command',
      'Add-Type -AssemblyName System.Drawing; \$b=New-Object Drawing.Bitmap 800,400; \$g=[Drawing.Graphics]::FromImage(\$b); \$g.Clear([Drawing.Color]::Red); '
          "\$b.Save('${d.path}\\a.png'); \$b.Save('${d.path}\\a.tif',[Drawing.Imaging.ImageFormat]::Tiff); "
          "\$dc=\$g.GetHdc(); \$m=New-Object Drawing.Imaging.Metafile('${d.path}\\a.emf',\$dc); \$h=[Drawing.Graphics]::FromImage(\$m); \$h.FillRectangle([Drawing.Brushes]::Blue,0,0,200,100); \$h.Dispose(); \$m.Dispose()",
    ]);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    for (final n in ['a.png', 'a.tif']) {
      final w = Stopwatch()..start();
      final t = await winPicture('$dir/$n', 256);
      // ignore: avoid_print
      print('$n: ${t?.w}x${t?.h} in ${w.elapsedMilliseconds} ms');
      expect(t, isNotNull, reason: n);
      expect((t!.w, t.h), (256, 128), reason: n);
      final c = (64 * 256 + 128) * 4;
      expect(t.bgra[c + 2], greaterThan(200), reason: '$n is red');
      expect(t.bgra[c], lessThan(60));
    }
    final e = await winMetafile('$dir/a.emf', 300);
    expect(e, isNotNull);
    expect(e!.w, 300);
    File('$dir/x.nimic').writeAsStringSync('x');
    expect(await winPicture('$dir/x.nimic', 256), isNull, reason: 'no plain icons');
    d.deleteSync(recursive: true);
  });
}
