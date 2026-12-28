@TestOn('windows')
library;

import 'dart:io';
import 'dart:math' as math;

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ncommander/services/engine.dart';
import 'package:ncommander/services/win.dart';

/// The document engine as the program uses it (the CI's Windows job).
void main() {
  setUpAll(() => enginePath = '${Directory.current.path.replaceAll(r'\', '/')}/engine/ncview.dll');

  bool ink(RawPicture p) {
    var n = 0;
    for (var i = 0; i < p.bgra.length; i += 4) {
      if (p.bgra[i] < 200) n++;
    }
    return n > 100;
  }

  List<int> docx(int paragraphs) {
    final body = [for (var i = 0; i < paragraphs; i++) '<w:p><w:r><w:t>Paragraful $i: ăîșțâ și destul text ca să ocupe un rând întreg din pagină.</w:t></w:r></w:p>'].join();
    final a = Archive()
      ..addFile(ArchiveFile.string('[Content_Types].xml',
          '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/></Types>'))
      ..addFile(ArchiveFile.string('_rels/.rels',
          '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>'))
      ..addFile(ArchiveFile.string('word/document.xml',
          '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>$body<w:sectPr><w:pgSz w:w="11906" w:h="16838"/></w:sectPr></w:body></w:document>'));
    return ZipEncoder().encodeBytes(a);
  }

  test('documents open, page through, close and survive damage', () async {
    expect(File(enginePath).existsSync(), isTrue);
    final d = Directory.systemTemp.createTempSync('nc_engine');
    final dir = d.path.replaceAll(r'\', '/');
    final whole = docx(400);
    // A name with letters outside the system code page.
    final f = '$dir/ofertă țară 日本.docx';
    File(f).writeAsBytesSync(whole);

    final w = Stopwatch()..start();
    final t = await engineThumb(f, 256);
    expect(t, isNotNull);
    expect(math.max(t!.w, t.h), 256);
    expect(ink(t), isTrue);
    // ignore: avoid_print
    print('thumbnail ${w.elapsedMilliseconds} ms');

    final e = (await EngineDoc.open(f, viewW: 700, viewH: 500))!;
    final first = (await e.render(0, 800, 2000))!;
    expect(first.px.w, 800);
    expect(first.points, closeTo(595, 2));
    await e.finish();
    expect(e.pages, greaterThan(5));
    expect(e.sizes.length, e.pages);
    expect(ink((await e.render(e.pages - 1, 800, 2000))!.px), isTrue);
    // Closing while pages are being drawn.
    final late = [for (var i = 0; i < 4; i++) e.render(i, 2000, 4000)];
    e.close();
    await Future.wait(late).timeout(const Duration(seconds: 20));
    expect(await e.render(0, 100, 100), isNull);

    // The file is free again.
    File(f).renameSync('$dir/b.docx');
    // Not a document, cut short, or damaged: no answer, no crash.
    File('$dir/x.docx').writeAsStringSync('nu e un document');
    expect(await EngineDoc.open('$dir/x.docx', viewW: 700, viewH: 500), isNull);
    final r = math.Random(3);
    for (var i = 0; i < 30; i++) {
      final b = [...whole];
      for (var k = 0; k < 8; k++) {
        b[r.nextInt(b.length)] = r.nextInt(256);
      }
      File('$dir/d$i.docx').writeAsBytesSync(i.isEven ? b : b.sublist(0, b.length ~/ 2));
    }
    await Future.wait([for (var i = 0; i < 30; i++) engineThumb('$dir/d$i.docx', 200)]);
    File('$dir/a.eps').writeAsStringSync('%!PS-Adobe-3.0 EPSF-3.0\n%%BoundingBox: 0 0 200 100\n0 0 1 setrgbcolor 20 20 100 50 rectfill showpage\n');
    final eps = await enginePicture('$dir/a.eps', 400);
    expect(eps?.w, 400);
    d.deleteSync(recursive: true);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
