// Renders the main screens to PNG for visual review (CI uploads them).
// Runs only when SCREEN_FONTS points to a folder with Roboto *.ttf files.
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ncommander/core/i18n.dart';
import 'package:ncommander/main.dart';
import 'package:ncommander/ui/multi_rename_page.dart';
import 'package:ncommander/models/panel.dart';
import 'package:ncommander/services/fs.dart';
import 'package:ncommander/services/native.dart';
import 'package:ncommander/services/store.dart';
import 'package:ncommander/ui/commander_page.dart';
import 'package:ncommander/core/platform.dart';
import 'package:ncommander/ui/sync_page.dart';
import 'package:ncommander/ui/connections.dart';
import 'package:ncommander/ui/dialogs.dart';
import 'package:ncommander/ui/panel_view.dart';
import 'package:ncommander/ui/editor_page.dart';
import 'package:ncommander/ui/lister_page.dart';
import 'package:ncommander/ui/search_page.dart';
import 'package:ncommander/ui/settings_page.dart';
import 'package:ncommander/ui/viewer.dart';
import 'package:ncommander/ui/zip_page.dart';

final fontsDir = Platform.environment['SCREEN_FONTS'];
late Directory root;
late String home;

Future<void> loadFonts() async {
  final roboto = FontLoader('Roboto');
  for (final f in Directory(fontsDir!).listSync(recursive: true)) {
    final n = f.path.toLowerCase();
    if (n.endsWith('.ttf') && n.contains('roboto') && !n.contains('condensed') && !n.contains('mono') && !n.contains('slab')) {
      roboto.addFont(Future.value(ByteData.view(File(f.path).readAsBytesSync().buffer)));
    }
  }
  await roboto.load();
  final mono = FontLoader('monospace');
  for (final f in Directory(fontsDir!).listSync(recursive: true)) {
    final n = f.path.toLowerCase();
    if (n.endsWith('.ttf') && n.contains('mono') && !n.contains('bold') && !n.contains('italic') && !n.contains('oblique')) {
      mono.addFont(Future.value(ByteData.view(File(f.path).readAsBytesSync().buffer)));
      break;
    }
  }
  await mono.load();
  final flutterRoot = Platform.environment['FLUTTER_ROOT'] ??
      File(Platform.resolvedExecutable).parent.parent.parent.parent.parent.parent.path;
  final icons = File('$flutterRoot/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf');
  if (icons.existsSync()) {
    final l = FontLoader('MaterialIcons')..addFont(Future.value(ByteData.view(icons.readAsBytesSync().buffer)));
    await l.load();
  }
}

/// A realistic phone storage tree with fixed dates.
void buildTree() {
  root = Directory.systemTemp.createTempSync('ncshots_');
  home = '${root.path}/storage/emulated/0';
  final t0 = DateTime(2026, 11, 22, 14, 5);
  void file(String rel, int size, DateTime t) {
    final f = File('$home/$rel');
    f.parent.createSync(recursive: true);
    // Sparse files: the size shows without writing hundreds of MB.
    f.openSync(mode: FileMode.write)
      ..truncateSync(size)
      ..closeSync();
    f.setLastModifiedSync(t);
  }

  for (final d in ['Alarms', 'Android', 'Audiobooks', 'DCIM/Camera', 'DCIM/Screenshots', 'Documents', 'Download/Telegram', 'Movies', 'Music', 'Pictures/WhatsApp', 'Podcasts', 'Recordings']) {
    Directory('$home/$d').createSync(recursive: true);
  }
  file('.nomedia', 0, t0);
  file('Download/Factura_noiembrie.pdf', 245760, DateTime(2026, 11, 20, 9, 41));
  file('Download/NetScan-android.apk', 23500000, DateTime(2026, 11, 21, 22, 10));
  file('Download/poze_vacanta.zip', 186000000, DateTime(2026, 8, 14, 18, 2));
  file('Download/Contract inchiriere.docx', 88000, DateTime(2026, 10, 2, 11, 15));
  file('Download/buget 2026.xlsx', 41000, DateTime(2026, 11, 3, 20, 30));
  file('Download/notite.txt', 1800, DateTime(2026, 11, 22, 8, 12));
  file('Download/concert.mp4', 412000000, DateTime(2026, 7, 5, 23, 48));
  file('Download/podcast_ep42.mp3', 54000000, DateTime(2026, 11, 18, 7, 30));
  file('Download/config.json', 2400, DateTime(2025, 12, 1, 10, 0));
  for (var i = 0; i < 14; i++) {
    file('DCIM/Camera/IMG_20261${i % 2 == 0 ? '122' : '121'}_${(140512 + i * 731).toString().padLeft(6, '0')}.jpg', 3200000 + i * 211000,
        DateTime(2026, 11, 22 - (i ~/ 5), 13 - i % 5, 40 - i));
  }
  file('DCIM/Camera/VID_20261120_183022.mp4', 145000000, DateTime(2026, 11, 20, 18, 30));
  file('Documents/notite.md', 4200, DateTime(2026, 11, 22, 9, 0));
  File('$home/Documents/notite.md').writeAsStringSync('''# Ncommander

- două panouri, ca în Total Commander
- copiere / mutare cu progres
- arhive ZIP: răsfoire și dezarhivare
- căutare după mască: *.jpg;*.png

## De făcut
1. FTP / SMB
2. Comparare foldere
''');
}

Future<void> setup(WidgetTester t, {Size size = const Size(1440, 3088), double dpr = 3.5}) async {
  t.view.physicalSize = size;
  t.view.devicePixelRatio = dpr;
  addTearDown(t.view.reset);
}

Widget app(Widget home, Brightness b) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: NcommanderApp.theme(b),
      home: home,
    );

Future<CommanderPageState> commander(WidgetTester t, Brightness b, {String left = '', String right = 'DCIM/Camera', List<String> select = const []}) async {
  store.left = PanelSaved([TabState(left.isEmpty ? home : '$home/$left')], 0);
  store.right = PanelSaved([TabState('$home/$right')], 0);
  store.activePanel = 0;
  await t.pumpWidget(const SizedBox());
  await t.pumpWidget(app(const CommanderPage(autoLoad: false), b));
  final s = t.state<CommanderPageState>(find.byType(CommanderPage));
  await t.runAsync(() => Future.wait(s.panels.map((p) => p.load())));
  s.panels[0].selectNames(select);
  await t.pump(const Duration(milliseconds: 400));
  return s;
}

Future<void> shot(WidgetTester t, String name) async {
  await t.pump(const Duration(milliseconds: 50));
  await expectLater(find.byType(MaterialApp), matchesGoldenFile('screens/$name.png'));
}

void main() {
  final skip = fontsDir == null;

  setUpAll(() async {
    if (skip) return;
    TestWidgetsFlutterBinding.ensureInitialized();
    await loadFonts();
    buildTree();
    Panel.watchEnabled = false;
    store.thumbnails = false;
    volumes.value = [Volume(path: home, label: '', removable: false, primary: true, total: 256000000000, free: 61400000000)];
  });

  tearDownAll(() {
    if (!skip) root.deleteSync(recursive: true);
  });

  testWidgets('screens', (t) async {
    debugDisableShadows = false;
    addTearDown(() => debugDisableShadows = true);
    store.language = 'ro';
    setLanguage('ro');

    // Phone portrait: panels stacked.
    await setup(t);
    await commander(t, Brightness.light, left: 'Download', select: ['poze_vacanta.zip', 'concert.mp4']);
    await shot(t, '01_portrait');
    await commander(t, Brightness.dark, left: 'Download');
    await shot(t, '02_portrait_dark');

    // Large bold phone text and long folder names: same label size on every
    // button, whole titles in the headers.
    Directory('$home/Download/dynamictkd-update-325-v1.6.99').createSync();
    Directory('$home/Download/dynamictaekwondo.ro/dynamictkd').createSync(recursive: true);
    File('$home/Download/dynamictaekwondo.ro/php.ini').writeAsStringSync('memory_limit = 256M');
    t.platformDispatcher.textScaleFactorTestValue = 1.3;
    t.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(boldText: true);
    await setup(t, size: const Size(1080, 2263), dpr: 3);
    await commander(t, Brightness.light, left: 'Download/dynamictkd-update-325-v1.6.99', right: 'Download/dynamictaekwondo.ro');
    await shot(t, '02b_big_text');
    // The bar follows the selection: folder actions <-> file actions.
    expect(find.text('Copiază'), findsNothing);
    await commander(t, Brightness.light, left: 'Download', right: 'Download/dynamictaekwondo.ro');
    await t.tap(find.text('Alege tot'));
    await t.pump(const Duration(milliseconds: 400));
    expect(find.text('Copiază'), findsOneWidget);
    expect(find.text('Alege tot'), findsNothing);
    await commander(t, Brightness.light, left: 'Download', right: 'Download/dynamictaekwondo.ro', select: ['concert.mp4']);
    await shot(t, '02c_big_text_selected');
    t.platformDispatcher.clearTextScaleFactorTestValue();
    t.platformDispatcher.clearAccessibilityFeaturesTestValue();
    Directory('$home/Download/dynamictkd-update-325-v1.6.99').deleteSync();
    Directory('$home/Download/dynamictaekwondo.ro').deleteSync(recursive: true);

    // Landscape: side by side.
    await setup(t, size: const Size(3088, 1440));
    await commander(t, Brightness.light, left: 'Download', select: ['NetScan-android.apk']);
    await shot(t, '03_landscape');

    // Fold open: side by side.
    await setup(t, size: const Size(2176, 1812), dpr: 2.6);
    final s = await commander(t, Brightness.dark, left: '', right: 'Download');
    s.panels[0].newTab('$home/DCIM/Camera');
    await t.runAsync(() => s.panels[0].load());
    await t.pump(const Duration(milliseconds: 300));
    await shot(t, '04_fold_tabs_dark');

    // Sheets and dialogs on the phone.
    await setup(t);
    await commander(t, Brightness.light, left: 'Download', select: ['Factura_noiembrie.pdf']);
    await t.tap(find.byIcon(Icons.more_horiz_rounded));
    await t.pumpAndSettle();
    await shot(t, '05_more_sheet');

    await commander(t, Brightness.light, left: 'Download', select: ['poze_vacanta.zip', 'concert.mp4']);
    await t.tap(find.byIcon(Icons.file_copy_outlined).first);
    await t.pumpAndSettle();
    await shot(t, '06_copy_dialog');

    await commander(t, Brightness.light, left: 'Download');
    await t.tap(find.byTooltip('Locații').first);
    await t.pumpAndSettle();
    await shot(t, '07_drawer');

    await commander(t, Brightness.dark, left: 'Download');
    await t.tap(find.byIcon(Icons.more_vert_rounded).first);
    await t.pumpAndSettle();
    await shot(t, '08_panel_menu_dark');

    await t.pumpWidget(const SizedBox());
    await t.pumpWidget(app(const SettingsPage(), Brightness.light));
    await t.pump(const Duration(milliseconds: 300));
    await shot(t, '09_settings');
    await t.pumpWidget(const SizedBox());
    await t.pumpWidget(app(const SettingsPage(), Brightness.dark));
    await t.pump(const Duration(milliseconds: 300));
    await shot(t, '10_settings_dark');

    await t.pumpWidget(const SizedBox());
    await t.runAsync(() async {
      await t.pumpWidget(app(EditorPage(path: '$home/Documents/notite.md'), Brightness.light));
      await Future.delayed(const Duration(milliseconds: 400));
    });
    await t.pump(const Duration(milliseconds: 300));
    await shot(t, '11_editor');

    // F3 Lister on a log: colours for ERROR / WARN, line numbers, status bar.
    final log = File('$home/Download/server.log');
    log.writeAsStringSync([
      for (var i = 0; i < 400; i++)
        '2026-12-20 21:${(i ~/ 60 % 60).toString().padLeft(2, '0')}:${(i % 60).toString().padLeft(2, '0')} '
            '${i % 17 == 5 ? 'ERROR' : i % 9 == 2 ? 'WARN ' : i % 4 == 0 ? 'DEBUG' : 'INFO '} '
            '${i % 17 == 5 ? 'ftp: connection reset by peer (retry ${i % 3 + 1}/4)' : i % 9 == 2 ? 'slow transfer: 1.2 MB/s on /backup/foto_$i.jpg' : 'copied /backup/foto_$i.jpg (${i * 13 % 900 + 100} KB)'}'
    ].join('\n'));
    await t.pumpWidget(const SizedBox());
    await t.runAsync(() async {
      await t.pumpWidget(app(ListerPage(key: const ValueKey('log'), path: log.path), Brightness.dark));
      await Future.delayed(const Duration(milliseconds: 800));
    });
    await t.pump(const Duration(milliseconds: 300));
    await shot(t, '11b_lister_log_dark');
    await t.runAsync(() async {
      await t.pumpWidget(app(ListerPage(key: const ValueKey('apk'), path: '$home/Download/NetScan-android.apk'), Brightness.light));
      await Future.delayed(const Duration(milliseconds: 800));
    });
    await t.pumpAndSettle();
    await shot(t, '11c_lister_hex');

    // Properties of a selection (folder size measured in the background).
    await commander(t, Brightness.light, left: '', select: ['Download']);
    await t.tap(find.byIcon(Icons.more_horiz_rounded));
    await t.pumpAndSettle();
    await t.tap(find.text('Proprietăți'));
    await t.pump();
    await t.runAsync(() => Future.delayed(const Duration(milliseconds: 500)));
    await t.pumpAndSettle();
    await shot(t, '13_properties');

    // Browsing inside a ZIP.
    await t.runAsync(() => FileOps((_) async => const ConflictAnswer(ConflictAction.overwrite))
        .run(Job(JobKind.zip, ['$home/Documents', '$home/Download/notite.txt', '$home/Download/config.json'], target: '$home/Download', zipName: 'proiect.zip')));
    await t.pumpWidget(const SizedBox());
    await t.runAsync(() async {
      await t.pumpWidget(app(ZipPage(path: '$home/Download/proiect.zip', extractTo: home, onExtract: (_) {}), Brightness.dark));
      await Future.delayed(const Duration(milliseconds: 500));
    });
    await t.pump(const Duration(milliseconds: 300));
    await shot(t, '14_zip_dark');

    // Advanced search panel.
    await t.pumpWidget(const SizedBox());
    await t.pumpWidget(app(SearchPage(root: home), Brightness.light));
    await t.pump(const Duration(milliseconds: 300));
    await shot(t, '15_search');

    // Compact single-line view with a large phone font.
    store.table = true;
    await setup(t);
    t.platformDispatcher.textScaleFactorTestValue = 1.3;
    await commander(t, Brightness.light, left: 'Download', select: ['concert.mp4']);
    await shot(t, '16_compact_bigfont');
    await commander(t, Brightness.dark, left: 'Download');
    await shot(t, '17_compact_bigfont_dark');
    store.table = false;
    await commander(t, Brightness.light, left: 'Download');
    await shot(t, '18_detailed_bigfont');
    t.platformDispatcher.clearTextScaleFactorTestValue();

    // Background × accent combinations on the main screen.
    for (final (base, acc, b) in [
      ('graphite', 'blue', Brightness.light),
      ('nord', 'teal', Brightness.dark),
      ('oled', 'coral', Brightness.dark),
      ('slate', 'violet', Brightness.light),
      ('ink', 'amber', Brightness.dark),
      ('sage', 'green', Brightness.light),
      ('paper', 'red', Brightness.dark),
    ]) {
      store.base = base;
      store.accent = acc;
      await commander(t, b, left: 'Download', select: ['concert.mp4']);
      await shot(t, '19_theme_${base}_${acc}_${b.name}');
    }
    store.base = 'paper';
    store.accent = 'amber';

    store.grid = true;
    await commander(t, Brightness.light, left: 'DCIM/Camera', right: 'Download', select: ['IMG_20261121_142705.jpg']);
    await shot(t, '25_thumbnails');
    store.grid = false;

    store.language = 'en';
    setLanguage('en');
    await commander(t, Brightness.light, left: 'Download', select: ['poze_vacanta.zip', 'concert.mp4']);
    await shot(t, '12_portrait_en');
    store.language = 'ro';
    setLanguage('ro');
  }, skip: skip);

  testWidgets('desktop look', (t) async {
    await setup(t, size: const Size(1360, 860), dpr: 1);
    desktopOverride = true;
    keyboardUsed.value = true;
    final vols = volumes.value;
    volumes.value = [
      Volume(path: 'C:/', label: 'Windows', removable: false, primary: true, total: 512000000000, free: 141000000000),
      Volume(path: 'D:/', label: 'Date', removable: false, primary: false, total: 1000000000000, free: 620000000000),
    ];
    addTearDown(() {
      desktopOverride = null;
      keyboardUsed.value = false;
      volumes.value = vols;
      store.base = 'paper';
      store.accent = 'amber';
      store.table = false;
    });
    store
      ..base = 'classic'
      ..accent = 'blue'
      ..table = true;
    for (final b in Brightness.values) {
      final s = await commander(t, b, left: '', right: 'Download', select: ['Documents', 'Music']);
      for (final p in s.panels) {
        p.setView(table: true);
      }
      await t.runAsync(() => s.panels[0].measureDir(s.panels[0].entries.firstWhere((e) => e.name == 'DCIM')));
      s.panels[0].setCursor('DCIM');
      await t.pump(const Duration(milliseconds: 400));
      await shot(t, '30_desktop_${b.name}');
      await t.tap(find.text('Comenzi'));
      await t.pumpAndSettle();
      expect(find.text('Sincronizare foldere…'), findsOneWidget);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
    }

    store.base = 'silver';
    for (final b in Brightness.values) {
      final g = await commander(t, b, left: '', right: 'Download', select: ['Documents', 'Music']);
      for (final p in g.panels) {
        p.setView(table: true);
      }
      g.panels[0].setCursor('DCIM');
      await t.pumpAndSettle();
      await shot(t, '44_silver_${b.name}');
      if (b == Brightness.light) {
        g.openSettings();
        await t.pumpAndSettle();
        await shot(t, '45_silver_settings');
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle();
      }
    }
    store.base = 'classic';

    // Windows over the panels: settings, search, copy, delete, rename, FTP.
    final s = await commander(t, Brightness.light, left: '', right: 'Download', select: ['Documents', 'Music']);
    Future<void> window(String name, Future<void> Function() open) async {
      open();
      await t.pumpAndSettle();
      await shot(t, name);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
    }

    await window('33_win_settings', s.openSettings);
    expect(find.byType(SettingsPage), findsNothing, reason: 'Esc closes it');
    await window('34_win_copy', () => s.copyMove(false));
    await window('35_win_delete', () => s.delete());
    await window('36_win_rename', s.multiRename);
    await window('37_win_search', () => s.panelAction(s.panels[0], PanelAction.search));
    await window('38_win_ftp', () => editFtp(s.context));
    // The viewer on a photo, and the preview in the other panel.
    await t.runAsync(() async {
      for (final (i, c) in const [Color(0xFF3F7CC4), Color(0xFFDE8A3C), Color(0xFF3E9A78)].indexed) {
        final rec = ui.PictureRecorder();
        ui.Canvas(rec)
          ..drawRect(const Rect.fromLTWH(0, 0, 1600, 1000), Paint()..shader = ui.Gradient.linear(Offset.zero, const Offset(0, 1000), [c, const Color(0xFFF4E7D2)]))
          ..drawCircle(const Offset(1180, 300), 120, Paint()..color = const Color(0xFFFFF6DC))
          ..drawPath(Path()..addPolygon(const [Offset(0, 1000), Offset(420, 430), Offset(800, 860), Offset(1080, 560), Offset(1600, 1000)], true), Paint()..color = const Color(0xCC24384F));
        final img = await rec.endRecording().toImage(1600, 1000);
        File('$home/DCIM/Camera/A${i + 1}_munte.png').writeAsBytesSync((await img.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List());
      }
    });
    final pics = await commander(t, Brightness.light, left: 'DCIM/Camera', right: 'Download');
    pics.panels[0].setCursor(pics.panels[0].entries.firstWhere((e) => !e.isDir).name);
    await t.runAsync(() async {
      pics.quickView(pics.panels[0].cursorEntry!);
      for (var i = 0; i < 12; i++) {
        await t.pump(const Duration(milliseconds: 60));
        await Future<void>.delayed(const Duration(milliseconds: 90));
      }
    });
    await shot(t, '40_viewer');
    final first = pics.panels[0].cursor;
    await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await t.pump(const Duration(milliseconds: 100));
    expect(pics.panels[0].cursor, isNot(first), reason: 'the arrow goes to the next file');
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(find.byType(ViewerPage), findsNothing);
    await t.runAsync(() async {
      pics.togglePreview();
      pics.panels[0].setView(grid: true);
      for (var i = 0; i < 14; i++) {
        await t.pump(const Duration(milliseconds: 60));
        await Future<void>.delayed(const Duration(milliseconds: 90));
      }
    });
    await shot(t, '41_preview');
    pics.togglePreview();
    await t.runAsync(() async {
      for (var i = 0; i < 25; i++) {
        await t.pump(const Duration(milliseconds: 60));
        await Future<void>.delayed(const Duration(milliseconds: 90));
      }
    });
    await shot(t, '42_grid');
    // Types Windows has no thumbnail for: drawn by the app.
    Directory('$home/Miniaturi').createSync();
    final roboto = _anyFont();
    if (roboto != null) roboto.copySync('$home/Miniaturi/font.ttf');
    File('$home/Miniaturi/sunet.wav').writeAsBytesSync(_wav());
    File('$home/Miniaturi/buget.xlsx').writeAsBytesSync(_xlsx());
    final th = await commander(t, Brightness.light, left: 'Miniaturi', right: 'Download');
    await t.runAsync(() async {
      th.panels[0].setView(grid: true);
      for (var i = 0; i < 25; i++) {
        await t.pump(const Duration(milliseconds: 60));
        await Future<void>.delayed(const Duration(milliseconds: 90));
      }
    });
    await shot(t, '46_thumbs');
    final zipped = await commander(t, Brightness.light, left: 'Download', right: 'Documents');
    zipped.panels[0].setCursor('proiect.zip');
    zipped.panels[0].setView(table: true);
    await t.pump();
    await t.runAsync(() async {
      zipped.unpack();
      await Future<void>.delayed(const Duration(milliseconds: 700));
    });
    await t.pumpAndSettle();
    await shot(t, '43_unpack');
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();


    final dark = await commander(t, Brightness.dark, left: '', right: 'Download', select: ['Documents', 'Music']);
    dark.openSettings();
    await t.pumpAndSettle();
    await t.tap(find.text('Panouri'));
    await t.pumpAndSettle();
    await shot(t, '39_win_settings_dark');
    await t.tap(find.text('Despre').first);
    await t.pumpAndSettle();
    await shot(t, '39c_win_about_dark');
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    await t.tap(find.text('Fișiere').first);
    await t.pumpAndSettle();
    await shot(t, '39b_win_menu_dark');
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();

    // Folder sync, wide and on the phone.
    final a = Directory('$home/sync_a')..createSync();
    final c = Directory('$home/sync_b')..createSync();
    void put(Directory d, String n, String x, DateTime at) => File('${d.path}/$n')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(x)
      ..setLastModifiedSync(at);
    final old = DateTime(2026, 12, 1, 10), now = DateTime(2026, 12, 22, 9, 30);
    put(a, 'index.php', '<?php // v2 nou', now);
    put(c, 'index.php', '<?php // v1', old);
    put(a, 'css/site.css', 'body{}', now);
    put(c, 'css/site.css', 'body{margin:0}', now.add(const Duration(days: 1)));
    put(a, 'img/logo.png', 'png', old);
    put(c, 'img/logo.png', 'png', old);
    put(a, 'pagini/contact.php', 'c', now);
    put(c, 'vechi.php', 'v', old);
    Widget page(bool st) => SyncPage(key: ValueKey(st), left: a.path, right: c.path, stacked: st);
    await t.runAsync(() async {
      await t.pumpWidget(app(page(false), Brightness.light));
      await Future<void>.delayed(const Duration(seconds: 1));
    });
    await t.pump(const Duration(milliseconds: 300));
    expect(find.text('css/site.css'), findsOneWidget);
    await t.pump(const Duration(seconds: 1));
    await shot(t, '31_sync_desktop');
    desktopOverride = null;
    store
      ..base = 'paper'
      ..accent = 'amber';
    await setup(t, size: const Size(1080, 2263), dpr: 3);
    await t.runAsync(() async {
      await t.pumpWidget(app(page(true), Brightness.light));
      await Future<void>.delayed(const Duration(seconds: 1));
    });
    await t.pump(const Duration(milliseconds: 300));
    await t.pump(const Duration(seconds: 1));
    await shot(t, '32_sync_phone');
    a.deleteSync(recursive: true);
    c.deleteSync(recursive: true);
    await t.pumpWidget(const SizedBox());
  }, skip: skip);

  // Every screen on a phone with large bold text: nothing may overflow, and no
  // word may be cut in two.
  testWidgets('large text everywhere', (t) async {
    debugDisableShadows = false;
    addTearDown(() => debugDisableShadows = true);
    store.language = 'ro';
    setLanguage('ro');
    store
      ..base = 'paper'
      ..accent = 'teal'
      ..table = false
      ..grid = false;
    t.platformDispatcher.textScaleFactorTestValue = 1.3;
    t.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(boldText: true);
    addTearDown(() {
      t.platformDispatcher.clearTextScaleFactorTestValue();
      t.platformDispatcher.clearAccessibilityFeaturesTestValue();
      store.accent = 'amber';
    });
    await setup(t, size: const Size(1080, 2263), dpr: 3);
    final broken = <String>[];
    Future<void> look(String name) async {
      for (var i = 0; i < 8; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      for (Object? e = t.takeException(); e != null; e = t.takeException()) {
        broken.add('$name: ${'$e'.split('\n').first}');
      }
      for (final r in t.allRenderObjects.whereType<RenderParagraph>()) {
        if (!r.hasSize || !r.attached) continue;
        final text = r.text.toPlainText();
        if (text.length < 2 || text.codeUnitAt(0) > 0xE000) continue;
        if (r.getMinIntrinsicWidth(double.infinity) > r.size.width + 1) broken.add('$name: "$text" broken or cut');
        if (r.didExceedMaxLines) broken.add('$name: "$text" ends in …');
      }
      await shot(t, name);
    }

    Future<CommanderPageState> main({List<String> select = const [], String left = 'Download', String right = 'Documents'}) => commander(t, Brightness.light, left: left, right: right, select: select);
    Future<void> over(String name, void Function(CommanderPageState s) open, {List<String> select = const []}) async {
      final s = await main(select: select);
      await t.runAsync(() async {
        open(s);
        await Future<void>.delayed(const Duration(milliseconds: 250));
      });
      await look(name);
    }

    var s = await main();
    final j = Job(JobKind.copy, ['a'], target: 'b')
      ..totalFiles = 262
      ..doneFiles = 81
      ..totalBytes = 11300000
      ..doneBytes = 7000000
      ..current = 'uploads/galerie/2026/tabara-de-vara-0081.jpg';
    s.runner.showOnly(j);
    j.ping(force: true);
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1300)));
    j.doneBytes = 7720000;
    j.ping(force: true);
    s.runner.showOnly(j);
    await look('50_job');
    j.pause();
    s.runner.showOnly(j);
    await look('51_job_paused');
    s.runner.showOnly(null);

    // Deep in an archive and at the top of a server.
    s = await main();
    await t.runAsync(() => s.panels[0].go(store.zipRoot('$home/Download/proiect.zip')));
    await look('52_in_zip');

    await over('53_more_file', (s) => s.more(), select: ['Factura_noiembrie.pdf']);
    await over('54_more_none', (s) => s.more());
    await over('55_copy', (s) => s.copyMove(false), select: ['poze_vacanta.zip', 'concert.mp4']);
    await over('56_delete', (s) => s.delete(), select: ['poze_vacanta.zip', 'concert.mp4', 'Contract inchiriere.docx']);
    await over(
        '57_conflict',
        (s) => askConflict(s.context,
            ConflictInfo('Factura_noiembrie.pdf', srcSize: 245760, srcTime: DateTime(2026, 11, 20, 9, 41), dstSize: 1245760, dstTime: DateTime(2025, 9, 2, 19, 11))));
    await over('58_errors', (s) => showErrors(s.context, '2 erori', ['uploads/galerie/tabara.jpg: Permission denied', 'index.php: 550 Not allowed']));
    await over('59_new', (s) => s.createNew());
    await over('60_rename', (s) => s.rename(), select: ['Contract inchiriere.docx']);
    await over('61_sort', (s) => s.panelAction(s.panels[0], PanelAction.sort));
    await over('62_mask', (s) => s.panelAction(s.panels[0], PanelAction.selectMask));
    await over('63_props', (s) => showProperties(s.context, s.panels[0].entries.where((e) => e.name == 'concert.mp4').toList()));
    await over('64_filter', (s) => s.panelAction(s.panels[0], PanelAction.filter));
    await over('65_password', (s) => askPassword(s.context, title: 'Parolă principală nouă', message: 'Dacă o uiți, parolele salvate nu se mai pot recupera.', confirm: true));
    await over('66_ftp_edit', (s) => editFtp(s.context));
    await over('67_ftp_list', (s) => ftpConnectDialog(s.context));
    await over('68_multi_rename', (s) => s.multiRename(), select: ['poze_vacanta.zip', 'concert.mp4', 'config.json']);
    await over('69_search', (s) => s.panelAction(s.panels[0], PanelAction.search));

    await main();
    await t.tap(find.byTooltip('Locații').first);
    await look('70_drawer');
    await main();
    await t.tap(find.byIcon(Icons.more_vert_rounded).first);
    await look('71_panel_menu');

    await t.pumpWidget(const SizedBox());
    await t.pumpWidget(app(const SettingsPage(), Brightness.light));
    await look('72_settings_1');
    for (final n in ['73_settings_2', '74_settings_3']) {
      await t.drag(find.byType(ListView).first, const Offset(0, -620));
      await look(n);
    }

    Future<void> page(String name, Widget w) async {
      await t.pumpWidget(const SizedBox());
      await t.runAsync(() async {
        await t.pumpWidget(app(w, Brightness.light));
        await Future<void>.delayed(const Duration(milliseconds: 900));
      });
      await look(name);
    }

    await page('75_lister', ListerPage(path: '$home/Documents/notite.md'));
    await page('76_editor', EditorPage(path: '$home/Documents/notite.md'));
    await page('77_zip', ZipPage(path: '$home/Download/proiect.zip', extractTo: home, onExtract: (_) {}));
    await page('78_sync', SyncPage(left: '$home/Download', right: '$home/Documents', stacked: true));

    store.table = true;
    await main(select: ['concert.mp4']);
    await look('79_compact');
    store
      ..table = false
      ..grid = true;
    s = await main(left: 'DCIM/Camera');
    s.panels[0].setView(grid: true);
    await look('80_grid');
    store.grid = false;
    s = await main(select: ['concert.mp4', 'poze_vacanta.zip', 'podcast_ep42.mp3']);
    s.panels[0].newTab('$home/DCIM/Camera');
    await t.runAsync(() => s.panels[0].load());
    await look('81_tabs');
    await t.pumpWidget(const SizedBox());
    final seen = {for (final b in broken) if (!RegExp(r'\.(jpg|pdf|docx|mp3|apk|xlsx|mp4|zip)"').hasMatch(b)) b};
    // ignore: avoid_print
    print('LOOK ${seen.length}\nLOOK ${seen.join('\nLOOK ')}');
  }, skip: skip);

  testWidgets('keyboard shortcuts', (t) async {
    await setup(t, size: const Size(1360, 860), dpr: 1);
    final s = await commander(t, Brightness.light, left: 'Download', select: ['concert.mp4', 'config.json']);
    Future<void> combo(List<LogicalKeyboardKey> keys) async {
      for (final k in keys) {
        await t.sendKeyDownEvent(k);
      }
      for (final k in keys.reversed) {
        await t.sendKeyUpEvent(k);
      }
      await t.pumpAndSettle();
    }

    await combo([LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyM]);
    expect(find.byType(MultiRenamePage), findsOneWidget, reason: 'Ctrl+M opens multi-rename');
    await combo([LogicalKeyboardKey.escape]);
    expect(find.byType(MultiRenamePage), findsNothing, reason: 'Esc closes it');

    await combo([LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyF]);
    expect(find.byType(AlertDialog), findsOneWidget, reason: 'Ctrl+F opens the FTP dialog');
    await combo([LogicalKeyboardKey.escape]);

    await combo([LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.shiftLeft, LogicalKeyboardKey.f1]);
    expect(s.panels[0].grid, isTrue, reason: 'Ctrl+Shift+F1 thumbnails');
    await combo([LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.f1]);
    expect(s.panels[0].grid, isFalse);
    expect(s.panels[0].table, isTrue, reason: 'Ctrl+F1 compact');
    expect(s.panels[1].grid, isFalse, reason: 'other panel keeps its view');
    await combo([LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.f2]);
    expect(s.panels[0].table, isFalse, reason: 'Ctrl+F2 detailed');
    expect(s.panels[0].selected.length, 2);

    // Into an archive and back out through the ".." row.
    final p = s.panels[0];
    final zip = '$home/Download/proiect.zip';
    await t.runAsync(() => p.go(store.zipRoot(zip)));
    await t.pumpAndSettle();
    expect(p.inZip, isTrue);
    expect(p.entries, isNotEmpty, reason: 'archive lists its files');
    await t.tap(find.text('..').first);
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300)));
    await t.pumpAndSettle();
    expect(p.path, '$home/Download', reason: '".." leaves the archive');
    await t.pump(const Duration(seconds: 2));
  }, skip: skip);
}

File? _anyFont() {
  for (final d in ['/usr/share/fonts', '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts']) {
    if (!Directory(d).existsSync()) continue;
    for (final f in Directory(d).listSync(recursive: true)) {
      if (f is File && f.path.toLowerCase().endsWith('.ttf') && RegExp('Roboto-|DejaVu|Lato|Liberation').hasMatch(f.path)) return f;
    }
  }
  return null;
}

List<int> _wav() {
  const n = 60000;
  final d = ByteData(44 + n * 2);
  void s(int o, String x) => [for (final (i, c) in x.codeUnits.indexed) d.setUint8(o + i, c)];
  s(0, 'RIFF');
  s(8, 'WAVEfmt ');
  d
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 1, Endian.little)
    ..setUint16(22, 1, Endian.little)
    ..setUint32(24, 8000, Endian.little)
    ..setUint16(34, 16, Endian.little);
  s(36, 'data');
  d.setUint32(40, n * 2, Endian.little);
  for (var i = 0; i < n; i++) {
    final env = (math.sin(i / 5200).abs() * 0.8 + 0.15) * (0.6 + 0.4 * math.sin(i / 900).abs());
    d.setInt16(44 + i * 2, (math.sin(i * 0.35) * env * 30000).round(), Endian.little);
  }
  return d.buffer.asUint8List();
}

List<int> _xlsx() {
  const rows = [
    ['Luna', 'Venit', 'Cheltuieli'],
    ['Ianuarie', '5200', '4100'],
    ['Februarie', '5200', '3875'],
    ['Martie', '5450', '4630'],
    ['Aprilie', '5450', '3990'],
  ];
  var x = '';
  for (final (r, row) in rows.indexed) {
    x += '<row r="${r + 1}">${[for (final (c, v) in row.indexed) '<c r="${'ABC'[c]}${r + 1}" ${int.tryParse(v) == null ? 't="inlineStr"><is><t>$v</t></is>' : '><v>$v</v>'}</c>'].join()}</row>';
  }
  final a = Archive()
    ..addFile(ArchiveFile.string('xl/workbook.xml', '<workbook><sheets><sheet name="Foaie1" sheetId="1" r:id="rId1"/></sheets></workbook>'))
    ..addFile(ArchiveFile.string('xl/_rels/workbook.xml.rels', '<Relationships><Relationship Id="rId1" Target="worksheets/sheet1.xml"/></Relationships>'))
    ..addFile(ArchiveFile.string('xl/worksheets/sheet1.xml', '<worksheet><sheetData>$x</sheetData></worksheet>'));
  return ZipEncoder().encodeBytes(a);
}
