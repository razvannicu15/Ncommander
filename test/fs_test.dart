import 'dart:typed_data';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ncommander/core/format.dart';
import 'package:ncommander/core/i18n.dart';
import 'package:ncommander/models/entry.dart';
import 'package:ncommander/services/fs.dart';
import 'package:ncommander/services/sync.dart';
import 'package:ncommander/core/text_encoding.dart';
import 'package:archive/archive.dart';
import 'package:ncommander/services/render.dart';
import 'package:ncommander/services/store.dart';
import 'package:ncommander/services/vfs.dart';
import 'package:ncommander/services/zip.dart';

late Directory tmp;

String p(String rel) => '${tmp.path}/$rel';

void write(String rel, [String text = 'x']) {
  final f = File(p(rel));
  f.parent.createSync(recursive: true);
  f.writeAsStringSync(text);
}

FileOps ops([ConflictAction a = ConflictAction.overwrite, bool all = true]) =>
    FileOps((_) async => ConflictAnswer(a, forAll: all));

void main() {
  test('Windows drive paths', () {
    expect(parentOf('C:/Users'), 'C:/');
    expect(parentOf('C:/Users/ana/Downloads'), 'C:/Users/ana');
    expect(parentOf('C:/'), 'C:/');
    expect(parentOf('D:'), 'D:/');
    expect(join('C:/', 'Users'), 'C:/Users');
    expect(nameOf('C:/Users/ana'), 'ana');
    expect(isInside('C:/Users/ana', 'C:/'), isTrue);
    expect(isInside('D:/x', 'C:/'), isFalse);
  });

  setUp(() {
    setLanguage('ro');
    tmp = Directory.systemTemp.createTempSync('nc_');
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  group('format', () {
    test('sizes', () {
      expect(fmtSize(512), '512 B');
      expect(fmtSize(1536), '1,5 KB');
      setLanguage('en');
      expect(fmtSize(1536), '1.5 KB');
      expect(fmtSize(5 * 1024 * 1024 * 1024), '5.0 GB');
    });
    test('romanian plurals', () {
      expect(filesText(1), '1 fișier');
      expect(filesText(3), '3 fișiere');
      expect(filesText(20), '20 de fișiere');
      expect(filesText(105), '105 fișiere');
      expect(filesText(120), '120 de fișiere');
    });
    test('masks', () {
      expect(matchesMask('IMG_001.JPG', '*.jpg'), isTrue);
      expect(matchesMask('a.png', '*.jpg;*.png'), isTrue);
      expect(matchesMask('a.pdf', '*.jpg;*.png'), isFalse);
      expect(matchesMask('raport final.docx', 'final'), isTrue);
      expect(matchesMask('img_12.jpg', 'img_??.*'), isTrue);
      expect(matchesMask('img_123.jpg', 'img_??.*'), isFalse);
    });
    test('names', () {
      expect(extOf('a.tar.gz'), 'gz');
      expect(extOf('.bashrc'), '');
      expect(stemOf('photo.jpg'), 'photo');
      expect(uniqueName('a.txt', (n) => n == 'a.txt' || n == 'a (1).txt'), 'a (2).txt');
      expect(validateName('a/b'), isNotNull);
      expect(validateName('ok name.txt'), isNull);
    });
    test('paths', () {
      expect(parentOf('/storage/emulated/0/DCIM'), '/storage/emulated/0');
      expect(parentOf('/a'), '/');
      expect(nameOf('/a/b/c.txt'), 'c.txt');
      expect(isInside('/a/b/c', '/a/b'), isTrue);
      expect(isInside('/a/bc', '/a/b'), isFalse);
    });
  });

  test('natural sort, folders first', () {
    final now = DateTime(2026);
    Entry f(String n, {bool d = false, int s = 0}) => Entry(path: '/x/$n', name: n, isDir: d, size: s, modified: now);
    final list = [f('img10.jpg', s: 5), f('img2.jpg', s: 9), f('Zeta', d: true), f('alpha', d: true), f('b.txt', s: 1)];
    expect(sortEntries(list, const SortOrder(SortBy.name, true)).map((e) => e.name).toList(),
        ['alpha', 'Zeta', 'b.txt', 'img2.jpg', 'img10.jpg']);
    expect(sortEntries(list, const SortOrder(SortBy.size, false)).map((e) => e.name).toList(),
        ['alpha', 'Zeta', 'img2.jpg', 'img10.jpg', 'b.txt']);
  });

  test('list folder', () {
    write('d/a.txt', 'hello');
    Directory(p('d/sub')).createSync();
    final r = listDirSync(p('d'));
    expect(r.entries.map((e) => e.name).toSet(), {'a.txt', 'sub'});
    expect(r.entries.firstWhere((e) => e.name == 'a.txt').size, 5);
    expect(r.entries.firstWhere((e) => e.name == 'sub').isDir, isTrue);
  });

  test('copy tree with progress', () async {
    write('src/one.txt', 'abc');
    write('src/deep/two.txt', 'defgh');
    final j = Job(JobKind.copy, [p('src')], target: p('dst'));
    await ops().run(j);
    expect(File(p('dst/src/one.txt')).readAsStringSync(), 'abc');
    expect(File(p('dst/src/deep/two.txt')).readAsStringSync(), 'defgh');
    expect(j.totalBytes, 8);
    expect(j.doneBytes, 8);
    expect(j.errors, isEmpty);
    expect(Directory(p('src')).existsSync(), isTrue);
  });

  test('copy into same folder makes a copy name', () async {
    write('a/x.txt');
    await ops().run(Job(JobKind.copy, [p('a/x.txt')], target: p('a')));
    expect(File(p('a/x (1).txt')).existsSync(), isTrue);
  });

  test('copy folder into itself is refused', () async {
    write('a/x.txt');
    final j = Job(JobKind.copy, [p('a')], target: p('a/inner'));
    await ops().run(j);
    expect(j.errors, isNotEmpty);
    expect(Directory(p('a/inner')).existsSync(), isFalse);
  });

  test('conflicts: skip keeps old, overwrite replaces, rename adds number', () async {
    write('s/f.txt', 'new');
    write('t/f.txt', 'old');
    await ops(ConflictAction.skip).run(Job(JobKind.copy, [p('s/f.txt')], target: p('t')));
    expect(File(p('t/f.txt')).readAsStringSync(), 'old');
    await ops(ConflictAction.rename).run(Job(JobKind.copy, [p('s/f.txt')], target: p('t')));
    expect(File(p('t/f (1).txt')).readAsStringSync(), 'new');
    await ops(ConflictAction.overwrite).run(Job(JobKind.copy, [p('s/f.txt')], target: p('t')));
    expect(File(p('t/f.txt')).readAsStringSync(), 'new');
  });

  test('move renames on same volume and merges folders', () async {
    write('s/dir/a.txt', 'a');
    write('s/dir/b.txt', 'b');
    write('t/dir/c.txt', 'c');
    final j = Job(JobKind.move, [p('s/dir')], target: p('t'));
    await ops().run(j);
    expect(File(p('t/dir/a.txt')).existsSync(), isTrue);
    expect(File(p('t/dir/c.txt')).existsSync(), isTrue);
    expect(Directory(p('s/dir')).existsSync(), isFalse);
  });

  test('move merge keeps skipped source files', () async {
    write('s/dir/a.txt', 'new');
    write('s/dir/b.txt', 'b');
    write('t/dir/a.txt', 'old');
    await ops(ConflictAction.skip).run(Job(JobKind.move, [p('s/dir')], target: p('t')));
    expect(File(p('t/dir/a.txt')).readAsStringSync(), 'old');
    expect(File(p('t/dir/b.txt')).existsSync(), isTrue);
    expect(File(p('s/dir/a.txt')).readAsStringSync(), 'new');
  });

  test('delete', () async {
    write('d/x/y.txt');
    write('d/z.txt');
    await ops().run(Job(JobKind.delete, [p('d/x'), p('d/z.txt')]));
    expect(Directory(p('d')).listSync(), isEmpty);
  });

  test('cancel stops and cleans partial file', () async {
    write('big.bin', 'x' * (3 << 20));
    final j = Job(JobKind.copy, [p('big.bin')], target: p('out'));
    j.changes.listen((_) => j.cancelled = true);
    await ops().run(j);
    expect(j.cancelled, isTrue);
    expect(File(p('out/big.bin')).existsSync(), isFalse);
    expect(File(p('out/big.bin.ncpart')).existsSync(), isFalse);
  });

  test('zip, browse and extract', () async {
    write('z/a.txt', 'alpha');
    write('z/sub/b.txt', 'beta');
    final zj = Job(JobKind.zip, [p('z')], target: tmp.path, zipName: 'z.zip');
    await ops().run(zj);
    expect(zj.errors, isEmpty);
    final items = await readZip(p('z.zip'));
    expect(items.where((i) => !i.isDir).map((i) => i.name).toSet(), {'z/a.txt', 'z/sub/b.txt'});
    final ej = Job(JobKind.extract, [p('z.zip')], target: p('out'));
    await ops().run(ej);
    expect(ej.errors, isEmpty);
    expect(File(p('out/z/sub/b.txt')).readAsStringSync(), 'beta');
    await extractOne(p('z.zip'), 'z/a.txt', p('one/a.txt'));
    expect(File(p('one/a.txt')).readAsStringSync(), 'alpha');
  });

  test('zip as a folder: add, replace, delete, rename, move out', () async {
    write('z/a.txt', 'alpha');
    write('z/sub/b.txt', 'beta' * 1000);
    await ops().run(Job(JobKind.zip, [p('z/a.txt'), p('z/sub')], target: tmp.path, zipName: 'f.zip'));
    final zip = p('f.zip');
    final root = store.zipRoot(zip);
    final v = vfsFor(root)!;

    // Copy files and a folder in; one replaces an existing file.
    write('new/a.txt', 'ALPHA 2');
    write('new/poză.jpg', 'x' * 5000);
    write('new/dir/deep/c.txt', 'gamma');
    final j = Job(JobKind.copy, [p('new/a.txt'), p('new/poză.jpg'), p('new/dir')], target: root)..policy = const ConflictAnswer(ConflictAction.overwrite, forAll: true);
    await ops().run(j);
    expect(j.errors, isEmpty);
    Future<Set<String>> names() async => (await readZip(zip)).where((e) => !e.isDir).map((e) => e.name).toSet();
    expect(await names(), {'a.txt', 'poză.jpg', 'sub/b.txt', 'dir/deep/c.txt'});
    // Another reader agrees with every byte.
    Map<String, String> other() => {
          for (final f in ZipDecoder().decodeBytes(File(zip).readAsBytesSync(), verify: true).files)
            if (f.isFile) f.name: utf8.decode(f.readBytes()!),
        };
    expect(other()['a.txt'], 'ALPHA 2');
    expect(other()['sub/b.txt'], 'beta' * 1000);
    expect(other()['dir/deep/c.txt'], 'gamma');

    await v.mkdir(root, 'gol');
    expect((await v.list(root)).map((e) => e.name).toSet(), {'a.txt', 'poză.jpg', 'sub', 'dir', 'gol'});
    await v.rename((await v.find(root, 'sub'))!, 'redenumit');
    expect(await names(), contains('redenumit/b.txt'));

    final before = File(zip).lengthSync();
    final dj = Job(JobKind.delete, ['$root/poză.jpg'], items: [(await v.find(root, 'poză.jpg'))!]);
    await ops().run(dj);
    expect(dj.errors, isEmpty);
    expect(File(zip).lengthSync(), lessThan(before - 4000), reason: 'space is given back');

    final mj = Job(JobKind.move, ['$root/redenumit'], items: [(await v.find(root, 'redenumit'))!], target: p('afara'));
    await ops().run(mj);
    expect(mj.errors, isEmpty);
    expect(File(p('afara/redenumit/b.txt')).readAsStringSync(), 'beta' * 1000);
    expect(await names(), {'a.txt', 'dir/deep/c.txt'});
    expect(other().length, 2);
    expect(File('$zip.nctmp').existsSync(), isFalse);
  });

  test('zip made by another program; damaged data is reported', () async {
    final a = Archive()
      ..addFile(ArchiveFile.string('x/unu.txt', 'unu ' * 500))
      ..addFile(ArchiveFile.string('doi.txt', 'doi'));
    final bytes = ZipEncoder().encodeBytes(a);
    // Something in front (self-extracting archive).
    File(p('s.zip')).writeAsBytesSync([...List.filled(100, 7), ...bytes]);
    final j = Job(JobKind.extract, [p('s.zip')], target: p('s'));
    await ops().run(j);
    expect(j.errors, isEmpty);
    expect(File(p('s/x/unu.txt')).readAsStringSync(), 'unu ' * 500);
    final broken = [...bytes];
    broken[50] ^= 0xFF;
    File(p('b.zip')).writeAsBytesSync(broken);
    final b = Job(JobKind.extract, [p('b.zip')], target: p('b'));
    await ops().run(b);
    expect(b.errors, isNotEmpty);
    expect(File(p('b/x/unu.txt')).existsSync(), isFalse, reason: 'no damaged file is left behind');
    expect(crc32(utf8.encode('123456789')), 0xCBF43926);
  });

  test('built-in renderers: PSD, STL, DXF', () async {
    // 4 × 2 RGB, RLE rows: red, then blue.
    final b = BytesBuilder()
      ..add('8BPS'.codeUnits)
      ..add([0, 1, 0, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0, 2, 0, 0, 0, 4, 0, 8, 0, 3])
      ..add(List.filled(12, 0))
      ..add([0, 1])
      ..add([for (var i = 0; i < 6; i++) ...[0, 2]]);
    for (final v in [255, 0, 0, 0, 0, 255]) {
      b.add([253, v]); // four times v
    }
    File(p('t.psd')).writeAsBytesSync(b.takeBytes());
    final r = renderPsd(p('t.psd'), 1000)!;
    expect((r.w, r.h), (4, 2));
    expect(r.rgba.sublist(0, 4), [255, 0, 0, 255]);
    expect(r.rgba.sublist(16, 20), [0, 0, 255, 255]);

    write('t.stl', 'solid t\nfacet normal 0 0 1\nouter loop\nvertex 0 0 0\nvertex 10 0 0\nvertex 0 10 5\nendloop\nendfacet\nendsolid');
    final s = renderStl(p('t.stl'), 64)!;
    expect(s.triangles, 1);
    expect(s.image.rgba.where((x) => x != 0), isNotEmpty);

    write('t.dxf', ['0', 'SECTION', '2', 'ENTITIES', '0', 'LINE', '10', '0', '20', '0', '11', '10', '21', '5', '0', 'CIRCLE', '10', '1', '20', '1', '40', '3', '0', 'LWPOLYLINE', '70', '1', '10', '0', '20', '0', '10', '5', '20', '0', '10', '5', '20', '5', '0', 'ENDSEC', '0', 'EOF'].join('\n'));
    final d = readDxf(p('t.dxf'));
    expect(d.length, 3);
    expect(d.first, [0, 0, 10, -5]);
    expect(d.last.length, 8, reason: 'closed');
  });

  test('MP3 loudness and cover without decoding', () async {
    // 400 frames, 128 kbps 44.1 kHz stereo; the second half is louder.
    final b = BytesBuilder();
    const jpg = [0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 4];
    List<int> frames() => [
          for (var i = 0; i < 400; i++)
            ...() {
              final f = List.filled(417, 0);
              f.setAll(0, [0xFF, 0xFB, 0x90, 0x00]);
              // global_gain: 8 bits from bit 41 of the side information.
              final g = i < 200 ? 170 : 200;
              f[4 + 5] = g >> 1;
              f[4 + 6] = (g & 1) << 7;
              return f;
            }(),
        ];
    b.add(frames());
    File(p('a.mp3')).writeAsBytesSync(b.takeBytes());
    final a = readAudio(p('a.mp3'), 10);
    expect(a.cover, isNull);
    expect(a.peaks.length, 10);
    expect(a.peaks.first, lessThan(0.2));
    expect(a.peaks.last, 1);
    final body = [0, ...'image/jpeg'.codeUnits, 0, 3, 0, ...jpg];
    File(p('c.mp3')).writeAsBytesSync([...'ID3'.codeUnits, 3, 0, 0, 0, 0, 0, body.length + 10, ...'APIC'.codeUnits, 0, 0, 0, body.length, 0, 0, ...body, ...frames()]);
    expect(readAudio(p('c.mp3'), 10).cover, jpg);
  });

  test('measure', () async {
    write('m/a.txt', '12345');
    write('m/s/b.txt', '123');
    final s = await measure([p('m')]);
    expect(s.bytes, 8);
    expect(s.files, 2);
    expect(s.dirs, 2);
  });

  test('search streams matches', () async {
    write('r/a/photo1.jpg');
    write('r/b/c/photo2.JPG');
    write('r/b/doc.pdf');
    final found = <String>[];
    await for (final batch in search(p('r'), const SearchQuery(mask: '*.jpg'))) {
      found.addAll(batch.map((e) => e.name));
    }
    expect(found.toSet(), {'photo1.jpg', 'photo2.JPG'});
  });

  test('advanced search: type, size, content', () async {
    write('r/a.jpg', 'x' * 2000);
    write('r/b.jpg', 'x');
    write('r/notes/todo.txt', 'cumpără lapte și PÂINE');
    write('r/notes/other.txt', 'nimic');
    Future<Set<String>> run(SearchQuery q) async {
      final out = <String>{};
      await for (final b in search(p('r'), q)) {
        out.addAll(b.map((e) => e.name));
      }
      return out;
    }

    expect(await run(const SearchQuery(kinds: {'image'}, minSize: 1000)), {'a.jpg'});
    expect(await run(const SearchQuery(content: 'pâine')), {'todo.txt'});
    expect(await run(const SearchQuery(foldersOnly: true)), {'notes'});
    expect(await run(const SearchQuery(mask: '*.txt', recursive: false)), isEmpty);
  });

  group('identical files', () {
    final t0 = DateTime(2026, 1, 1, 10, 0, 0);
    test('local: same bytes skipped, different bytes replaced', () async {
      final d = Directory.systemTemp.createTempSync('nc');
      File('${d.path}/a').writeAsStringSync('hello');
      File('${d.path}/b').writeAsStringSync('hello');
      File('${d.path}/c').writeAsStringSync('hellO');
      expect(await isIdentical(ConflictInfo.local('${d.path}/a', '${d.path}/b')), isTrue);
      expect(await isIdentical(ConflictInfo.local('${d.path}/a', '${d.path}/c')), isFalse);
      d.deleteSync(recursive: true);
    });
    test('remote: size + date', () async {
      expect(await isIdentical(ConflictInfo('a', srcSize: 5, srcTime: t0, dstSize: 5, dstTime: t0)), isTrue);
      expect(await isIdentical(ConflictInfo('a', srcSize: 5, srcTime: t0, dstSize: 6, dstTime: t0)), isFalse);
      expect(await isIdentical(ConflictInfo('a', srcSize: 5, srcTime: t0.add(const Duration(hours: 1)), dstSize: 5, dstTime: t0)), isFalse);
    });
  });

  group('text encodings', () {
    test('Windows-1250 round trip with Romanian letters', () {
      const t = 'Țară, ștrudel, ăîâ ĂÎÂ';
      final b = encodeText(t, TextEnc.cp1250);
      expect(b.every((x) => x < 256), isTrue);
      expect(decodeBytes(b, TextEnc.cp1250), 'Ţară, ştrudel, ăîâ ĂÎÂ');
      expect(sniffEncoding(b).$1, TextEnc.cp1250);
      expect(sniffEncoding(encodeText(t, TextEnc.utf8)).$1, TextEnc.utf8);
    });
    test('binary vs text', () {
      expect(looksBinary([0x50, 0x4B, 3, 4, 0, 0, 1]), isTrue);
      expect(looksBinary('salut\nlume\r\n'.codeUnits), isFalse);
    });
  });

  test('checksums of local files', () async {
    final d = Directory.systemTemp.createTempSync('nch');
    final f = File('${d.path}/a')..writeAsStringSync('abc');
    expect(await localHash(f.path, 'md5'), '900150983cd24fb0d6963f7d28e17f72');
    expect(await localHash(f.path, 'sha1'), 'a9993e364706816aba3e25717850c26c9cd0d89d');
    expect(await localHash(f.path, 'crc32'), '352441c2');
    d.deleteSync(recursive: true);
  });

  group('folder sync', () {
    late Directory d;
    late String l, r;
    final t0 = DateTime(2026, 5, 1, 12), t1 = DateTime(2026, 5, 2, 12);
    void put(String p, String text, DateTime t) => File(p)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(text)
      ..setLastModifiedSync(t);
    setUp(() {
      d = Directory.systemTemp.createTempSync('ncsync');
      l = '${d.path}/l';
      r = '${d.path}/r';
      put('$l/same.txt', 'x', t0);
      put('$r/same.txt', 'x', t0);
      put('$l/touched.txt', 'same bytes', t1); // other date, same content
      put('$r/touched.txt', 'same bytes', t0);
      put('$l/sub/new.txt', 'new!', t1);
      put('$r/sub/new.txt', 'old', t0);
      put('$l/sub/back.txt', 'old', t0);
      put('$r/sub/back.txt', 'newer', t1);
      put('$l/only/a.txt', 'a', t0);
      put('$r/gone.txt', 'g', t0);
      put('$l/node_modules/big.js', 'b', t0);
    });
    tearDown(() => d.deleteSync(recursive: true));

    test('compares by content, not only by date', () async {
      final rows = {for (final x in await compareFolders(l, r, skip: 'node_modules')) x.rel: x.state};
      expect(rows, {
        'same.txt': SyncState.same,
        'touched.txt': SyncState.same,
        'sub/new.txt': SyncState.newerLeft,
        'sub/back.txt': SyncState.newerRight,
        'only': SyncState.onlyLeft,
        'gone.txt': SyncState.onlyRight,
      });
    });

    Future<Job> run(SyncMode m, bool mirror) async {
      final rows = await compareFolders(l, r, skip: 'node_modules');
      for (final x in rows) {
        x.act = syncDefault(x.state, m, mirror: mirror);
      }
      final j = Job(JobKind.sync, const [])..steps = [for (final x in rows) if (x.step != null) x.step!];
      await FileOps((_) async => fail('sync must not ask')).run(j);
      expect(j.errors, isEmpty);
      return j;
    }

    test('update never deletes or goes back to an older file', () async {
      await run(SyncMode.toRight, false);
      expect(File('$r/sub/new.txt').readAsStringSync(), 'new!');
      expect(File('$r/sub/back.txt').readAsStringSync(), 'newer');
      expect(File('$r/only/a.txt').existsSync(), isTrue);
      expect(File('$r/gone.txt').existsSync(), isTrue);
    });

    test('both ways', () async {
      await run(SyncMode.both, false);
      expect(File('$l/sub/back.txt').readAsStringSync(), 'newer');
      expect(File('$l/gone.txt').existsSync(), isTrue);
      expect((await compareFolders(l, r, skip: 'node_modules')).every((x) => x.state == SyncState.same || x.isDir), isTrue);
    });

    test('exact copy', () async {
      await run(SyncMode.toRight, true);
      expect(File('$r/gone.txt').existsSync(), isFalse);
      expect(File('$r/sub/back.txt').readAsStringSync(), 'old');
    });
  });

  test('OneDrive QuickXorHash', () async {
    String h(List<int> b) => base64Encode((QuickXor()..add(b)).finish());
    expect(h([0x4a]), 'SgAAAAAAAAAAAAAAAQAAAAAAAAA=');
    expect(h('hello world'.codeUnits), 'aCgDG9jwBhDc4Q1yawMZAAAAAAA=');
    final q = QuickXor()
      ..add('hello'.codeUnits)
      ..add(' world'.codeUnits);
    expect(base64Encode(q.finish()), h('hello world'.codeUnits));
  });

  test('a paused copy waits, then finishes', () async {
    final d = Directory.systemTemp.createTempSync('ncp');
    File('${d.path}/a').writeAsBytesSync(List.filled(3 << 20, 7));
    Directory('${d.path}/to').createSync();
    final j = Job(JobKind.copy, ['${d.path}/a'], target: '${d.path}/to')..pause();
    final run = FileOps((_) async => fail('no question')).run(j);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(File('${d.path}/to/a').existsSync(), isFalse);
    j.resume();
    await run;
    expect(File('${d.path}/to/a').lengthSync(), 3 << 20);
    d.deleteSync(recursive: true);
  });
}
