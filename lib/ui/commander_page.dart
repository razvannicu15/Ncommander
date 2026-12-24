import 'dart:math' as math;
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/file_types.dart';
import '../core/format.dart';
import '../core/i18n.dart';
import '../core/platform.dart';
import '../core/text_encoding.dart';
import '../core/themes.dart';
import '../models/entry.dart';
import '../models/panel.dart';
import '../services/fs.dart';
import '../services/remote_ops.dart';
import '../services/vfs.dart';
import '../services/native.dart';
import '../services/store.dart';
import '../services/sync.dart';
import '../services/win.dart';
import 'connections.dart';
import 'dialogs.dart';
import 'drawer.dart';
import 'editor_page.dart';
import 'multi_rename_page.dart';
import 'quick_view_page.dart';
import 'viewers.dart' show isCodeOrText;
import 'image_page.dart';
import 'jobs.dart';
import 'lister_page.dart';
import 'panel_view.dart';
import 'search_page.dart';
import 'settings_page.dart';
import 'sync_page.dart';
import 'widgets.dart';
import 'zip_page.dart';
import 'desk.dart';
import '../services/picture.dart';
import 'viewer.dart';
import '../services/updater.dart';
import 'update_ui.dart';

class CommanderPage extends StatefulWidget {
  const CommanderPage({super.key, this.autoLoad = true});

  /// Tests pre-load the panels themselves.
  final bool autoLoad;

  @override
  State<CommanderPage> createState() => CommanderPageState();
}

class CommanderPageState extends State<CommanderPage> with WidgetsBindingObserver {
  late final List<Panel> panels;
  late final JobRunner runner;
  final _scaffold = GlobalKey<ScaffoldState>();
  int active = store.activePanel;
  double split = 0.5;
  DateTime _lastBack = DateTime(0);

  Panel get cur => panels[active];
  Panel get other => panels[1 - active];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    store.askMaster = ({bool wrong = false}) => askPassword(
          context,
          title: tr('Parola principală', 'Master password'),
          message: tr('Parolele FTP și conturile cloud sunt protejate.', 'FTP passwords and cloud accounts are protected.'),
          wrong: wrong,
        );
    if (Platform.isWindows) _drives = Timer.periodic(const Duration(seconds: 4), (_) => volumes.refresh());
    final home = volumes.home;
    panels = [Panel(0, _valid(store.left), home), Panel(1, _valid(store.right), home)];
    for (final p in panels) {
      p.addListener(_onPanel);
    }
    runner = JobRunner(() => context, _jobDone)..addListener(() => setState(() {}));
    updateBlocked = () => runner.current != null;
    if (myBuild != null) Timer(const Duration(seconds: 3), () => mounted ? autoUpdate(context) : null);
    if (widget.autoLoad) {
      for (final p in panels) {
        // A panel left on a server asks for the master password only when you unlock it.
        p.load(prompt: false);
      }
    }
  }

  PanelSaved? _valid(PanelSaved? s) {
    if (s == null) return null;
    for (final t in s.tabs) {
      final ok = isRemote(t.path) ? connOf(t.path) != null : Directory(t.path).existsSync();
      if (!ok) t.path = volumes.home;
    }
    return s;
  }

  void _onPanel() => setState(() {});

  /// Windows: notice USB sticks and network drives coming and going.
  Timer? _drives;

  @override
  void dispose() {
    _drives?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    for (final p in panels) {
      p.dispose();
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      volumes.refresh();
      for (final p in panels) {
        p.load(keepSelection: true, quiet: true);
      }
    }
  }

  void activatePanel(int i) {
    if (active == i) return;
    setState(() => active = i);
    store.activePanel = i;
    store.save(notify: false);
  }

  void _jobDone(Job j) {
    for (final p in panels) {
      p.load(keepSelection: j.kind != JobKind.delete && j.kind != JobKind.move, quiet: true);
    }
    if (!mounted) return;
    if (j.errors.isNotEmpty) {
      showErrors(context, tr('Unele elemente nu au reușit', 'Some items failed'), j.errors);
    } else if (j.cancelled) {
      toast(context, tr('Oprit', 'Stopped'), icon: Icons.block);
    } else {
      final n = j.kind == JobKind.delete || j.totalFiles == 0 ? j.sources.length : j.totalFiles;
      final done = j.kind == JobKind.delete ? n : (n - j.skipped).clamp(0, n);
      final skipped = j.skipped > 0 ? tr(' · ${j.skipped} omise', ' · ${j.skipped} skipped') : '';
      toast(context, '${jobVerb(j.kind, past: true)} · ${j.kind == JobKind.delete ? itemsText(done) : filesText(done)}$skipped', icon: Icons.check_circle_outline);
    }
  }

  // --------------------------------------------------------------- open

  Future<void> open(Entry e) async {
    final plus = e.path.indexOf(netNew);
    if (e.path.startsWith('net://') && plus > 0 && isNetList(e.path.substring(0, plus))) {
      return _netNew(ConnType.values.byName(e.path.substring(plus + netNew.length)));
    }
    if (e.isDir) {
      await cur.go(e.path);
      return;
    }
    if (desktop && (isPicture(e.name) || isTextKind(e.kind))) return _viewer(e);
    if (isRemote(e.path)) {
      await _openRemote(e);
      return;
    }
    final k = e.kind;
    if (k == Kind.archive && e.ext == 'zip') {
      // Total Commander: Enter goes into the archive.
      if (desktop) {
        await cur.go(store.zipRoot(e.path));
      } else {
        await _zipSheet(e);
      }
    } else if (k == Kind.image && plainImages.contains(e.ext)) {
      final imgs = cur.entries.where((x) => !x.isDir && plainImages.contains(x.ext)).toList();
      await Navigator.of(context).push(pageRoute(builder: (_) => EscCloses(child: ImagePage(images: imgs, start: imgs.indexOf(e)))));
    } else if (isTextKind(k)) {
      await _viewFile(e.path, e);
    } else {
      final ok = await Native.open(e.path, k.mimeFor(e.name));
      if (!ok && mounted) await _noApp(e);
    }
  }

  /// Downloads to the cache with a progress dialog; returns the local copy.
  Future<String?> _fetch(Entry e) async {
    var cancelled = false;
    var done = 0;
    late StateSetter setD;
    final nav = Navigator.of(context);
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(builder: (ctx, set) {
        setD = set;
        return AppDialog(
          closable: false,
          title: Text(e.name, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: desktop ? 14.5 : 18)),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            LinearProgressIndicator(value: e.size > 0 ? (done / e.size).clamp(0.0, 1.0) : null),
            const SizedBox(height: 8),
            Text(e.size > 0 ? '${fmtSize(done)} / ${fmtSize(e.size)}' : fmtSize(done),
                style: const TextStyle(fontSize: 12.5, fontFeatures: [FontFeature.tabularFigures()])),
          ]),
          actions: [
            TextButton(
              onPressed: () {
                cancelled = true;
                Navigator.pop(ctx);
              },
              child: Text(tr('Anulează', 'Cancel')),
            ),
          ],
        );
      }),
    );
    try {
      var last = DateTime(0);
      final path = await fetchToCache(e, onBytes: (d) {
        done += d;
        final now = DateTime.now();
        if (now.difference(last).inMilliseconds > 100) {
          last = now;
          try {
            setD(() {});
          } catch (_) {}
        }
      }, cancelled: () => cancelled);
      if (!cancelled) nav.pop();
      return cancelled ? null : path;
    } catch (err) {
      if (!cancelled) nav.pop();
      if (!cancelled && mounted) toast(context, remoteError(err), icon: Icons.error_outline);
      return null;
    }
  }

  Future<void> _openRemote(Entry e, {bool chooser = false}) async {
    final path = await _fetch(e);
    if (path == null || !mounted) return;
    final name = nameOf(path);
    final k = kindOf(name);
    final local = Entry(path: path, name: name, isDir: false, size: e.size, modified: e.modified);
    if (chooser) {
      await Native.open(path, k.mimeFor(name), chooser: true);
    } else if (k == Kind.archive && extOf(name) == 'zip') {
      await Navigator.of(context).push(pageRoute(
          window: const Size(760, 560),
          builder: (_) => EscCloses(child: ZipPage(path: path, extractTo: other.remote ? volumes.primary : other.path, onExtract: runner.add))));
    } else if (k == Kind.image && plainImages.contains(extOf(name))) {
      await Navigator.of(context).push(pageRoute(builder: (_) => EscCloses(child: ImagePage(images: [local], start: 0))));
    } else if (isTextKind(k)) {
      await _viewFile(path, e);
    } else {
      final ok = await Native.open(path, k.mimeFor(name));
      if (!ok && mounted) await _noApp(local);
    }
  }

  Future<void> _noApp(Entry e) async {
    final r = await showSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          SheetTitle(e.name, subtitle: tr('Nicio aplicație nu deschide acest tip', 'No app opens this type')),
          ListTile(leading: const Icon(Icons.article_outlined), title: Text(tr('Deschide ca text', 'Open as text')), onTap: () => Navigator.pop(ctx, 'text')),
          ListTile(leading: const Icon(Icons.apps_rounded), title: Text(tr('Alege aplicația', 'Choose app')), onTap: () => Navigator.pop(ctx, 'any')),
          const SizedBox(height: 8),
        ]),
      ),
    );
    if (!mounted) return;
    if (r == 'text') {
      await Navigator.of(context).push(pageRoute(builder: (_) => EscCloses(child: ListerPage(path: e.path))));
    } else if (r == 'any') {
      await Native.open(e.path, '*/*', chooser: true);
    }
  }

  /// Alt+F9: where to unpack the selected archives (or the one under the
  /// cursor), as simple as a copy.
  Future<void> unpack() async {
    if (cur.remote) {
      toast(context, tr('Copiază întâi arhiva pe disc (F5)', 'Copy the archive to a disk first (F5)'), icon: Icons.info_outline);
      return;
    }
    final under = cur.cursorEntry;
    final zips = (cur.hasSelection ? _sel : [if (under != null) under]).where((e) => !e.isDir && e.ext == 'zip').toList();
    if (zips.isEmpty) {
      toast(context, tr('Pune cursorul pe o arhivă ZIP', 'Put the cursor on a ZIP archive'), icon: Icons.info_outline);
      return;
    }
    if (!desktop) return _zipSheet(zips.first);
    // One folder at the top already: no need for another around it.
    var own = zips.length > 1;
    if (!own) {
      try {
        final top = (await readZip(zips.first.path)).map((e) => e.name.split('/').first).toSet();
        own = top.length > 1;
      } catch (err) {
        if (mounted) toast(context, remoteError(err), icon: Icons.error_outline);
        return;
      }
    }
    if (!mounted) return;
    final r = await askUnpack(context, zips, other.remote ? cur.path : other.path, own);
    if (r == null) return;
    for (final z in zips) {
      runner.add(Job(JobKind.extract, [z.path], target: r.$2 ? join(r.$1, stemOf(z.name)) : r.$1)
        ..policy = const ConflictAnswer(ConflictAction.skipSame, forAll: true));
    }
    cur.clearSelection();
  }

  Future<void> _zipSheet(Entry e) async {
    final here = parentOf(e.path);
    final named = join(here, stemOf(e.name));
    final r = await showSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          SheetTitle(e.name, subtitle: fmtSize(e.size)),
          ListTile(leading: const Icon(Icons.folder_open_outlined), title: Text(tr('Răsfoiește', 'Browse')), onTap: () => Navigator.pop(ctx, 'browse')),
          ListTile(
            leading: const Icon(Icons.unarchive_outlined),
            title: Text(tr('Dezarhivează în „${stemOf(e.name)}”', 'Extract to "${stemOf(e.name)}"')),
            onTap: () => Navigator.pop(ctx, 'named'),
          ),
          ListTile(leading: const Icon(Icons.move_down_rounded), title: Text(tr('Dezarhivează aici', 'Extract here')), onTap: () => Navigator.pop(ctx, 'here')),
          if (!other.remote)
          ListTile(
            leading: const Icon(Icons.call_split_rounded),
            title: Text(tr('Dezarhivează în celălalt panou', 'Extract to other panel')),
            subtitle: Text(shortPath(other.path), maxLines: 1, overflow: TextOverflow.ellipsis),
            onTap: () => Navigator.pop(ctx, 'other'),
          ),
          ListTile(leading: const Icon(Icons.open_in_new_rounded), title: Text(tr('Deschide cu…', 'Open with…')), onTap: () => Navigator.pop(ctx, 'with')),
          const SizedBox(height: 8),
        ]),
      ),
    );
    if (!mounted || r == null) return;
    switch (r) {
      case 'browse':
        // Inside the panel, like a folder (copy out with Copy / F5).
        await cur.go(store.zipRoot(e.path));
      case 'named':
        runner.add(Job(JobKind.extract, [e.path], target: named));
      case 'here':
        runner.add(Job(JobKind.extract, [e.path], target: here));
      case 'other':
        runner.add(Job(JobKind.extract, [e.path], target: other.path));
      case 'with':
        await Native.open(e.path, Kind.archive.mimeFor(e.name), chooser: true);
    }
  }

  // ------------------------------------------------------------ actions

  List<Entry> get _sel => cur.selectedEntries;

  Future<void> copyMove(bool move) async {
    if (isNetList(cur.path)) return;
    final items = _sel;
    if (items.isEmpty) return;
    final r = await askTarget(context, move: move, items: items, target: other.path);
    if (r == null || r.$1.isEmpty) return;
    final (t, same) = r;
    runner.add(Job(move ? JobKind.move : JobKind.copy, items.map((e) => e.path).toList(), target: t, items: items)
      ..policy = same ? const ConflictAnswer(ConflictAction.skipSame, forAll: true) : null);
    cur.clearSelection();
  }

  /// Ctrl+M: Total Commander's multi-rename tool.
  Future<void> multiRename() async {
    if (isNetList(cur.path)) return;
    final items = _sel;
    if (items.isEmpty) return;
    final p = cur;
    final done = await Navigator.of(context).push<bool>(pageRoute(
        window: const Size(1040, 640),
        builder: (_) => MultiRenamePage(items: items, siblings: p.entries.map((e) => e.name).toSet())));
    if (done == true) {
      p.clearSelection();
      await p.load();
    }
  }

  Future<void> rename() async {
    final items = _sel;
    if (isNetList(cur.path)) {
      final c = items.length == 1 ? store.conn(items.first.id ?? '') : null;
      return c == null ? null : connAction(c, 'rename');
    }
    if (items.length > 1) return multiRename();
    if (items.length != 1) return;
    final e = items.first;
    final dir = parentOf(e.path);
    final n = await askName(context,
        title: tr('Redenumește', 'Rename'),
        initial: e.name,
        icon: Icons.drive_file_rename_outline,
        action: tr('Redenumește', 'Rename'),
        exists: (v) => FileSystemEntity.typeSync(join(dir, v), followLinks: false) != FileSystemEntityType.notFound &&
            v.toLowerCase() != e.name.toLowerCase());
    if (n == null || n == e.name) return;
    final v = vfsFor(e.path);
    if (v != null) {
      try {
        await v.rename(e, n);
        await cur.load();
        cur.focus(n);
      } catch (err) {
        if (mounted) toast(context, remoteError(err), icon: Icons.error_outline);
      }
      return;
    }
    try {
      final to = join(dir, n);
      if (e.isDir) {
        await Directory(e.path).rename(to);
      } else {
        await File(e.path).rename(to);
      }
      Native.scan([e.path, to]);
      await cur.load();
      cur.focus(n);
    } catch (err) {
      if (mounted) toast(context, '${tr('Nu am putut redenumi', 'Couldn\'t rename')}: ${err is FileSystemException ? err.osError?.message ?? err.message : err}');
    }
  }

  Future<void> createNew() async {
    final r = await askNew(context, cur.path);
    if (r == null) return;
    final (name, folder) = r;
    final path = join(cur.path, name);
    final v = vfsFor(cur.path);
    if (v != null) {
      try {
        if (folder) {
          await v.mkdir(cur.path, name);
        } else {
          final tmp = File('${Directory.systemTemp.path}/nc_empty_${DateTime.now().microsecondsSinceEpoch}');
          await tmp.writeAsBytes(const []);
          await v.upload(tmp.path, cur.path, name, (_) {}, () => false);
          await tmp.delete();
        }
        await cur.load();
        cur.focus(name);
      } catch (err) {
        if (mounted) toast(context, remoteError(err), icon: Icons.error_outline);
      }
      return;
    }
    try {
      if (folder) {
        await Directory(path).create();
      } else {
        await File(path).create();
      }
      await cur.load();
      cur.focus(name);
      if (!folder && isTextKind(kindOf(name)) && mounted) {
        await Navigator.of(context).push(pageRoute(builder: (_) => EscCloses(child: EditorPage(path: path))));
      }
    } catch (err) {
      if (mounted) toast(context, '${tr('Nu am putut crea', 'Couldn\'t create')}: $err');
    }
  }

  /// F8 / Del. Windows: to the Recycle Bin, with Shift for good ([forever]).
  Future<void> delete({bool forever = false}) async {
    if (isNetList(cur.path)) return;
    final items = _sel;
    if (items.isEmpty) return;
    final cloud = cur.conn != null && !cur.inZip && cur.conn!.type != ConnType.ftp;
    final toBin = !forever && !cur.remote && winHasBin(cur.path);
    final where = cloud
        ? tr('Merge în coșul din cloud.', 'Goes to the cloud bin.')
        : toBin
            ? tr('Merge în Coșul de reciclare.', 'Goes to the Recycle Bin.')
            : null;
    if (store.confirmDelete && !await confirmDelete(context, items, bin: where)) return;
    runner.add(Job(JobKind.delete, items.map((e) => e.path).toList(), items: items)..toBin = toBin);
    cur.clearSelection();
  }

  /// Compares the two panels' folders and copies only what differs.
  Future<void> syncFolders() async {
    final l = panels[0].path, r = panels[1].path;
    if (isNetList(l) || isNetList(r)) return;
    if (l == r || isInside(l, r) || isInside(r, l)) {
      toast(context, tr('Deschide câte un folder diferit în fiecare panou', 'Open a different folder in each panel'), icon: Icons.info_outline);
      return;
    }
    final steps = await Navigator.of(context).push<List<SyncStep>>(pageRoute(
        window: const Size(1040, 640),
        builder: (_) => EscCloses(
            child: SyncPage(left: l, right: r, stacked: !_sideBySide(MediaQuery.sizeOf(context)), mode: active == 0 ? SyncMode.toRight : SyncMode.toLeft))));
    if (steps == null || steps.isEmpty) return;
    final gone = steps.where((s) => s.dstDir == null);
    runner.add(Job(JobKind.sync, [for (final s in steps) s.src.path])
      ..steps = steps
      ..toBin = gone.isNotEmpty && gone.every((s) => winHasBin(s.src.path)));
  }

  Future<void> zip() async {
    if (isNetList(cur.path)) return;
    final items = _sel;
    if (items.isEmpty || cur.remote) return;
    final base = items.length == 1 ? stemOf(items.first.name) : nameOf(cur.path);
    final n = await askName(context,
        title: desktop && !other.remote ? tr('Arhivează în ${shortPath(other.path)}', 'Pack into ${shortPath(other.path)}') : tr('Arhivează ZIP', 'Create ZIP'),
        initial: '${base.isEmpty ? 'arhiva' : base}.zip',
        icon: Icons.folder_zip_outlined,
        action: tr('Arhivează', 'Zip'));
    if (n == null) return;
    // TC packs into the other panel; on the phone it stays in this folder.
    final to = desktop && !other.remote ? other.path : cur.path;
    runner.add(Job(JobKind.zip, items.map((e) => e.path).toList(), target: to, zipName: n.toLowerCase().endsWith('.zip') ? n : '$n.zip'));
    cur.clearSelection();
  }

  Future<void> share() async {
    var files = _sel.where((e) => !e.isDir).toList();
    if (cur.remote && files.isNotEmpty) {
      final local = <Entry>[];
      for (final e in files) {
        final p = await _fetch(e);
        if (p == null) return;
        local.add(Entry(path: p, name: nameOf(p), isDir: false, size: e.size, modified: e.modified));
      }
      files = local;
    }
    if (!mounted) return;
    if (files.isEmpty) {
      toast(context, tr('Selectează fișiere, nu foldere', 'Select files, not folders'));
      return;
    }
    final mimes = files.map((e) => e.kind.mimeFor(e.name)).toSet();
    String mime = '*/*';
    if (mimes.length == 1) {
      mime = mimes.first;
    } else {
      final tops = mimes.map((m) => m.split('/').first).toSet();
      if (tops.length == 1) mime = '${tops.first}/*';
    }
    Native.share(files.map((e) => e.path).toList(), mime);
  }

  Future<void> swap() async {
    final a = panels[0].saved, b = panels[1].saved;
    final at = a.tabs.map((t) => TabState(t.path, sort: t.sort)).toList();
    final bt = b.tabs.map((t) => TabState(t.path, sort: t.sort)).toList();
    await Future.wait([panels[0].replaceTabs(bt, b.active), panels[1].replaceTabs(at, a.active)]);
  }

  Future<void> panelAction(Panel p, PanelAction a) async {
    switch (a) {
      case PanelAction.newTab:
        await p.newTab();
      case PanelAction.closeTab:
        await p.closeTab(p.activeTab);
      case PanelAction.filter:
        p.toggleFiltering();
      case PanelAction.sort:
        final s = await askSort(context, p.sort);
        if (s != null) p.setSort(s);
      case PanelAction.hidden:
        store.showHidden = !store.showHidden;
        store.save();
        for (final x in panels) {
          x.refreshView();
        }
      case PanelAction.selectMask:
        final r = await askMask(context);
        if (r != null) p.selectMask(r.$1, add: r.$2);
      case PanelAction.selectAll:
        p.selectAll();
      case PanelAction.invert:
        p.invert();
      case PanelAction.search:
        if (!p.remote) await _search(p);
      case PanelAction.bookmark:
        store.toggleBookmark(p.path, p.title);
        if (mounted) {
          toast(context, store.isBookmarked(p.path) ? tr('Adăugat la favorite', 'Bookmarked') : tr('Scos din favorite', 'Bookmark removed'),
              icon: Icons.star_rounded);
        }
        setState(() {});
      case PanelAction.copyPath:
        await Clipboard.setData(ClipboardData(text: p.path));
        if (mounted) toast(context, tr('Cale copiată', 'Path copied'), icon: Icons.content_copy_rounded);
      case PanelAction.refresh:
        await p.load(keepSelection: true);
      case PanelAction.dirSizes:
        await p.measureAll();
      case PanelAction.sameAsOther:
        await panels[1 - panels.indexOf(p)].go(p.path);
    }
  }

  Future<void> _search(Panel p) async {
    final r = await Navigator.of(context).push<Entry>(pageRoute(window: const Size(860, 600), builder: (_) => EscCloses(child: SearchPage(root: p.path))));
    if (r == null) return;
    await p.go(parentOf(r.path), focus: r.name);
  }

  Future<void> more() async {
    final items = _sel;
    final has = items.isNotEmpty;
    final single = items.length == 1 ? items.first : null;
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final bytes = items.fold<int>(0, (s, e) => s + (e.isDir ? 0 : e.size));

    // Four across: the phone's text size, as far as the longest word allows.
    final tileW = (math.min(MediaQuery.sizeOf(context).width, 640) - 24) / 4;
    var tileFont = MediaQuery.textScalerOf(context).scale(12);
    TextStyle tileStyle() =>
        t.bodySmall!.copyWith(fontSize: tileFont, height: 1.15, letterSpacing: 0, color: cs.onSurface, fontWeight: MediaQuery.boldTextOf(context) ? FontWeight.w700 : FontWeight.w500);
    double wordW(String w) {
      final tp = TextPainter(text: TextSpan(text: w, style: tileStyle()), textDirection: TextDirection.ltr)..layout();
      final r = tp.width;
      tp.dispose();
      return r;
    }

    for (final w in tr('Sincronizare Vizualizare Proprietăți Arhivează panourile', 'Synchronize Properties Bookmark').split(' ')) {
      while (tileFont > 11 && wordW(w) > tileW - 2) {
        tileFont -= 0.5;
      }
    }

    Widget tile(String id, IconData icon, String label) => InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: () => Navigator.pop(context, id),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Container(
                width: 52,
                height: 52,
                decoration: BoxDecoration(color: cs.secondaryContainer, borderRadius: BorderRadius.circular(18)),
                child: Icon(icon, color: cs.onSecondaryContainer),
              ),
              const SizedBox(height: 6),
              Text(label, textAlign: TextAlign.center, maxLines: 2, textScaler: TextScaler.noScaling, style: tileStyle()),
            ]),
          ),
        );

    Widget grid(List<Widget> tiles) => GridView(
          shrinkWrap: true,
          padding: EdgeInsets.zero,
          physics: const NeverScrollableScrollPhysics(),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 4, mainAxisExtent: 76 + tileFont * 1.15 * 2),
          children: tiles,
        );

    Widget chip(String id, IconData icon, String label) => Padding(
          padding: const EdgeInsets.only(right: 8),
          child: ActionChip(
            avatar: Icon(icon, size: 18),
            label: Text(label),
            onPressed: () => Navigator.pop(context, id),
          ),
        );

    Widget label(String s) => Padding(
          padding: const EdgeInsets.fromLTRB(8, 10, 8, 2),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(s, style: t.labelMedium?.copyWith(color: cs.primary, fontWeight: FontWeight.w700, letterSpacing: 0.3)),
          ),
        );

    // Header: what the actions apply to.
    final header = has
        ? Container(
            margin: const EdgeInsets.fromLTRB(4, 0, 4, 4),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(color: cs.surfaceContainerHigh, borderRadius: BorderRadius.circular(18)),
            child: Row(children: [
              single != null
                  ? EntryIcon(single, size: 42)
                  : Container(
                      width: 42,
                      height: 42,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(color: cs.primary, borderRadius: BorderRadius.circular(12)),
                      child: Text('${items.length}', style: TextStyle(color: cs.onPrimary, fontWeight: FontWeight.w800, fontSize: 16)),
                    ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(single?.name ?? itemsText(items.length),
                      maxLines: 1, overflow: TextOverflow.ellipsis, style: t.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
                  const SizedBox(height: 2),
                  Text(
                    [
                      if (bytes > 0) fmtSize(bytes),
                      if (single != null) fmtListDate(single.modified),
                      if (single == null && items.any((e) => e.isDir)) foldersText(items.where((e) => e.isDir).length),
                    ].join(' · '),
                    style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant, fontFeatures: const [FontFeature.tabularFigures()]),
                  ),
                ]),
              ),
            ]),
          )
        : null;

    final actions = <Widget>[
      if (has && !Platform.isWindows) tile('share', Icons.share_outlined, tr('Distribuie', 'Share')),
      if (single != null && !single.isDir) tile('quick', Icons.preview_outlined, tr('Vizualizare', 'View')),
      if (single != null && !single.isDir) tile('editf', Icons.edit_note_rounded, tr('Editare', 'Edit')),
      if (single != null && !single.isDir) tile('with', Icons.open_in_new_rounded, tr('Deschide cu', 'Open with')),
      if (has && !cur.remote) tile('zip', Icons.folder_zip_outlined, tr('Arhivează (ZIP)', 'Pack (ZIP)')),
      if (has) tile('props', Icons.info_outline_rounded, tr('Proprietăți', 'Properties')),
      if (single != null && single.isDir) tile('otherOpen', Icons.call_split_rounded, tr('În celălalt panou', 'In other panel')),
      if (single != null && single.isDir) tile('tab', Icons.tab_rounded, tr('În tab nou', 'In new tab')),
      if (single != null && single.isDir)
        tile('mark', store.isBookmarked(single.path) ? Icons.star_rounded : Icons.star_outline_rounded, tr('Favorite', 'Bookmark')),
      if (single != null) tile('path', Icons.content_copy_rounded, tr('Copiază calea', 'Copy path')),
    ];
    final panelTiles = <Widget>[
      if (!cur.remote) tile('search', Icons.manage_search_rounded, tr('Caută', 'Search')),
      tile('swap', Icons.swap_horiz_rounded, tr('Schimbă panourile', 'Swap panels')),
      tile('same', Icons.drag_handle_rounded, tr('Același folder', 'Same folder')),
      tile('newtab', Icons.tab_rounded, tr('Tab nou', 'New tab')),
      tile('sync', Icons.sync_rounded, tr('Sincronizare', 'Synchronize')),
    ];

    final r = await showSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            if (header != null) header,
            if (actions.isNotEmpty) grid(actions),
            label(tr('Selectare', 'Select')),
            SizedBox(
              height: 48,
              child: ListView(scrollDirection: Axis.horizontal, padding: const EdgeInsets.symmetric(horizontal: 4), children: [
                chip('all', Icons.select_all_rounded, tr('Tot', 'All')),
                chip('mask', Icons.rule_rounded, tr('După mască', 'By mask')),
                if (has) chip('invert', Icons.flip_rounded, tr('Inversează', 'Invert')),
                if (has) chip('none', Icons.deselect_rounded, tr('Nimic', 'None')),
              ]),
            ),
            if (!has) ...[label(tr('Panouri', 'Panels')), grid(panelTiles)],
          ]),
        ),
      ),
    );
    if (!mounted || r == null) return;
    switch (r) {
      case 'zip':
        await zip();
      case 'share':
        await share();
      case 'with':
        if (single!.path.contains('://')) {
          await _openRemote(single, chooser: true);
        } else {
          await Native.open(single.path, single.kind.mimeFor(single.name), chooser: true);
        }
      case 'quick':
        await quickView(single!);
      case 'editf':
        await _editEntry(single);
      case 'props':
        await showProperties(context, items);
      case 'path':
        await Clipboard.setData(ClipboardData(text: single!.path));
        if (mounted) toast(context, tr('Cale copiată', 'Path copied'), icon: Icons.content_copy_rounded);
      case 'tab':
        cur.clearSelection();
        await cur.newTab(single!.path);
      case 'mark':
        store.toggleBookmark(single!.path, single.name);
        cur.clearSelection();
      case 'otherOpen':
        cur.clearSelection();
        await other.go(single!.path);
      case 'all':
        cur.selectAll();
      case 'mask':
        final m = await askMask(context);
        if (m != null) cur.selectMask(m.$1, add: m.$2);
      case 'invert':
        cur.invert();
      case 'none':
        cur.clearSelection();
      case 'search':
        await _search(cur);
      case 'sync':
        await syncFolders();
      case 'swap':
        await swap();
      case 'same':
        await other.go(cur.path);
      case 'newtab':
        await cur.newTab();
    }
  }

  Future<void> openSettings() async {
    final before = (store.table, store.grid);
    await Navigator.of(context).push(pageRoute(window: const Size(760, 580), builder: (_) => const EscCloses(child: SettingsPage())));
    for (final p in panels) {
      // A new default view in Settings applies to both panels.
      if (before != (store.table, store.grid)) p.setView(table: store.table, grid: store.grid);
      p.refreshView();
    }
  }

  // ---------------------------------------------------------------- back

  late final Map<ShortcutActivator, VoidCallback> _keymap = _keys();

  void _setView({bool table = false, bool grid = false}) {
    // Only the panel you're in, like TC.
    cur.setView(table: table, grid: grid);
  }

  /// Desktop right-click menu for the selection (the row under the mouse).
  Future<void> _contextMenu(Offset at) async {
    final items = _sel;
    if (items.isEmpty) return;
    if (isNetList(cur.path)) return _connContext(at, items.first);
    final single = items.length == 1 ? items.first : null;
    final cs = Theme.of(context).colorScheme;
    PopupMenuEntry<String> item(String id, IconData icon, String label, [String keys = '', bool danger = false]) => PopupMenuItem(
          value: id,
          height: 32,
          child: Row(children: [
            Icon(icon, size: 16, color: danger ? cs.error : cs.onSurfaceVariant),
            const SizedBox(width: 12),
            Expanded(child: Text(label, style: TextStyle(fontSize: 12.8, color: danger ? cs.error : null))),
            if (keys.isNotEmpty) ...[
              const SizedBox(width: 24),
              Text(keys, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
            ],
          ]),
        );
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final r = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(at & const Size(1, 1), Offset.zero & overlay.size),
      items: [
        if (single != null) item('open', Icons.open_in_new_rounded, tr('Deschide', 'Open'), 'Enter'),
        if (single != null && !single.isDir) item('view', Icons.preview_outlined, tr('Vizualizare', 'View'), 'F3'),
        if (single != null && !single.isDir) item('edit', Icons.edit_note_rounded, tr('Editare', 'Edit'), 'F4'),
        if (single != null && !single.isDir) item('with', Icons.apps_rounded, tr('Deschide cu…', 'Open with…')),
        const PopupMenuDivider(),
        item('copy', Icons.file_copy_outlined, tr('Copiere', 'Copy'), 'F5'),
        item('move', Icons.drive_file_move_outline, tr('Mutare', 'Move'), 'F6'),
        item('rename', Icons.drive_file_rename_outline, single != null ? tr('Redenumire', 'Rename') : tr('Redenumire multiplă', 'Multi-rename'), single != null ? 'F2' : 'Ctrl+M'),
        if (!cur.remote) item('zip', Icons.folder_zip_outlined, tr('Arhivează (ZIP)', 'Pack (ZIP)'), 'Alt+F5'),
        if (items.any((e) => e.ext == 'zip') && !cur.remote) item('unzip', Icons.unarchive_outlined, tr('Dezarhivează…', 'Unpack…'), 'Alt+F9'),
        const PopupMenuDivider(),
        item('path', Icons.content_copy_rounded, tr('Copiază calea', 'Copy path')),
        item('props', Icons.info_outline_rounded, tr('Proprietăți', 'Properties'), 'Alt+Enter'),
        item('delete', Icons.delete_outline, tr('Ștergere', 'Delete'), 'F8', true),
      ],
    );
    if (r == null || !mounted) return;
    switch (r) {
      case 'open':
        await open(single!);
      case 'view':
        await quickView(single!);
      case 'edit':
        await _editEntry(single);
      case 'with':
        await (isRemote(single!.path) ? _openRemote(single, chooser: true) : Native.open(single.path, single.kind.mimeFor(single.name), chooser: true));
      case 'copy':
        await copyMove(false);
      case 'move':
        await copyMove(true);
      case 'rename':
        await rename();
      case 'zip':
        await zip();
      case 'unzip':
        await unpack();
      case 'path':
        await Clipboard.setData(ClipboardData(text: items.map((e) => isRemote(e.path) ? e.path : e.path.replaceAll('/', Platform.isWindows ? r'\' : '/')).join('\n')));
      case 'props':
        await showProperties(context, items);
      case 'delete':
        await delete();
    }
  }

  Future<void> _connContext(Offset at, Entry e) async {
    cur.clearSelection();
    final c = store.conn(e.id ?? '');
    if (c == null) return;
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final r = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(at & const Size(1, 1), Offset.zero & overlay.size),
      items: [
        PopupMenuItem(value: 'open', height: 32, child: Text(tr('Conectare', 'Connect'))),
        const PopupMenuDivider(),
        PopupMenuItem(value: 'rename', height: 32, child: Text(tr('Redenumește', 'Rename'))),
        if (c.type == ConnType.ftp) PopupMenuItem(value: 'edit', height: 32, child: Text(tr('Editează', 'Edit'))),
        PopupMenuItem(value: 'remove', height: 32, child: Text(tr('Elimină', 'Remove'))),
      ],
    );
    if (r == null || !mounted) return;
    if (r == 'open') return cur.go(c.root);
    await connAction(c, r);
  }

  /// Rename / edit / remove a saved connection (drawer, FTP list).
  Future<void> connAction(Conn c, String action) async {
    if (action == 'rename') {
      final n = await askName(context, title: tr('Redenumește', 'Rename'), initial: c.name, icon: connIcon(c.type), action: tr('Salvează', 'Save'));
      if (n != null && n.trim().isNotEmpty) {
        c.name = n.trim();
        await store.save();
      }
    } else if (action == 'edit') {
      final e = await editFtp(context, c);
      if (e != null) {
        for (final p in panels) {
          if (rootOf(p.path) == c.root) p.load();
        }
      }
    } else if (action == 'remove' && await confirmRemoveConn(context, c)) {
      for (final p in panels) {
        if (rootOf(p.path) == c.root) await p.go(volumes.home);
      }
    }
    for (final p in panels) {
      if (isNetList(p.path)) await p.load(quiet: true);
    }
    if (mounted) setState(() {});
  }

  /// Adds a server from the FTP / cloud list in a panel, then opens it.
  Future<void> _netNew(ConnType type) async {
    final c = type == ConnType.ftp ? await editFtp(context) : await addConnection(context, type: type);
    await cur.load(quiet: true);
    if (c != null) await cur.go(c.root);
  }

  Future<void> _ftp() async {
    final c = await ftpConnectDialog(context);
    // Panels showing a server that was just removed go home.
    for (final p in panels) {
      if (p.remote && !p.inZip && p.conn == null) await p.go(volumes.home);
    }
    if (c != null) await cur.go(c.root);
    if (mounted) setState(() {});
  }

  /// Selection, or the cursor row when nothing is selected (TC).
  bool _target() {
    if (isNetList(cur.path)) return false; // servers aren't files
    if (cur.selected.isNotEmpty) return true;
    final e = cur.cursorEntry;
    if (e == null) return false;
    cur.toggle(e);
    return true;
  }

  /// F3: PDFs and Office documents in the quick view, the rest as on Enter.
  Future<void> _view() async {
    if (cur.cursorOnParent) return cur.up();
    final e = cur.cursorEntry;
    if (e == null) return;
    if (!e.isDir) return quickView(e);
    await open(e);
  }

  /// F3, Total Commander style: every file opens. Documents, media, fonts
  /// and code get their own viewer; everything else (txt, log, ini, csv,
  /// files without extension, binaries) goes to the Lister.
  Future<void> quickView(Entry e) async {
    if (e.isDir || isNetList(e.path)) return;
    if (desktop) return _viewer(e);
    final k = e.kind;
    if ((k == Kind.image && plainImages.contains(e.ext)) || (k == Kind.archive && e.ext == 'zip') || k == Kind.apk) return open(e);
    final path = isRemote(e.path) ? await _fetch(e) : e.path;
    if (path == null || !mounted) return;
    await _viewFile(path, e);
  }

  /// Desktop: the viewer window, over all the files of the folder.
  Future<void> _viewer(Entry e) async {
    final p = cur;
    final files = p.entries.where((x) => !x.isDir).toList();
    var i = files.indexWhere((x) => x.path == e.path);
    if (i < 0) {
      files.insert(0, e);
      i = 0;
    }
    await Navigator.of(context).push(pageRoute(
        builder: (_) => EscCloses(
            child: ViewerPage(
                files: files,
                start: i,
                onMove: (x) => p.setCursor(x.name),
                onEdit: (x, local) => _editEntry(x, local: local)))));
  }

  /// Ctrl+Q: the other panel shows the file under the cursor.
  void togglePreview() {
    setState(() => store.preview = !store.preview);
    store.save(notify: false);
  }

  Future<void> _viewFile(String path, Entry e) async {
    // Highlighted code view for normal-size code; big files and plain text
    // in the Lister (it reads only what's on screen, any size).
    final rich = canQuickView(e.name) && !(isCodeOrText(e.name) && (e.kind == Kind.text || e.size > 1 << 20));
    final nav = Navigator.of(context);
    await nav.push(pageRoute(
        builder: (_) => EscCloses(
            child: rich
                ? quickViewFor(path)
                : ListerPage(
                    path: path,
                    title: e.name,
                    onEdit: () {
                      nav.pop();
                      _editEntry(e, local: path);
                    },
                  ))));
  }

  void _edit() => _editEntry(cur.cursorEntry);

  /// F4: the built-in editor for any text file, also on FTP / cloud (edited
  /// as a copy and uploaded back on every save). Binary files show in hex.
  Future<void> _editEntry(Entry? e, {String? local}) async {
    if (e == null || e.isDir || isNetList(e.path)) return;
    const max = 8 << 20;
    if (e.size > max) {
      toast(context, tr('Prea mare pentru editor (${fmtSize(e.size)}) — F3 îl arată oricât de mare', 'Too large for the editor (${fmtSize(e.size)}) — F3 shows any size'),
          icon: Icons.info_outline);
      return;
    }
    final remote = isRemote(e.path);
    final path = local ?? (remote ? await _fetch(e) : e.path);
    if (path == null || !mounted) return;
    var head = <int>[];
    try {
      final r = await File(path).open();
      head = await r.read(8192);
      await r.close();
    } catch (_) {}
    if (!mounted) return;
    if (looksBinary(head)) {
      toast(context, tr('Fișier binar — îl arăt în hex', 'Binary file — shown in hex'), icon: Icons.memory);
      await Navigator.of(context).push(pageRoute(builder: (_) => EscCloses(child: ListerPage(path: path, title: e.name))));
      return;
    }
    final v = remote ? vfsFor(e.path) : null;
    final p = cur;
    await Navigator.of(context).push(pageRoute(
        builder: (_) => EscCloses(
            child: EditorPage(
                path: path,
                edit: true,
                title: e.name,
                onSaved: v == null
                    ? null
                    : () async {
                        await v.uploadTimed(path, parentOf(e.path), e.name, DateTime.now(), (_) {}, () => false);
                        p.load(quiet: true);
                      }))));
    if (!remote) p.load(keepSelection: true, quiet: true);
  }

  /// Total Commander's menu line. Everything the app can do, with its keys.
  Widget _menuBar(ColorScheme cs) {
    final bar = DeskColors.of(cs, store.base).bar;
    Widget item(String label, String keys, VoidCallback? run, {bool? on}) => MenuItemButton(
          onPressed: run,
          style: const ButtonStyle(
            minimumSize: WidgetStatePropertyAll(Size(250, 31)),
            padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 10)),
          ),
          leadingIcon: SizedBox(width: 16, child: on == true ? const Icon(Icons.check_rounded, size: 16) : null),
          trailingIcon: Padding(
            padding: const EdgeInsets.only(left: 24),
            child: Text(keys, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
          ),
          child: Text(label),
        );
    const line = Divider(height: 11, thickness: 0.8, indent: 8, endIndent: 8);
    Widget menu(String label, List<Widget> children) => SubmenuButton(
          style: ButtonStyle(
            minimumSize: const WidgetStatePropertyAll(Size(0, 28)),
            padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 11)),
            foregroundColor: WidgetStatePropertyAll(cs.onSurface),
          ),
          alignmentOffset: const Offset(0, 4),
          menuChildren: children,
          child: Text(label),
        );
    VoidCallback sel(void Function() f) => () {
          if (_target()) f();
        };
    return Container(
      height: 36,
      color: bar,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: Row(children: [
        Expanded(
          child: Align(
            alignment: Alignment.centerLeft,
            child: MenuBar(
              style: const MenuStyle(
                backgroundColor: WidgetStatePropertyAll(Colors.transparent),
                elevation: WidgetStatePropertyAll(0),
                side: WidgetStatePropertyAll(BorderSide.none),
                padding: WidgetStatePropertyAll(EdgeInsets.zero),
              ),
              children: [
        menu(tr('Fișiere', 'Files'), [
          item(tr('Vizualizare', 'View'), 'F3', _view),
          item(tr('Editare', 'Edit'), 'F4', _edit),
          line,
          item(tr('Copiere…', 'Copy…'), 'F5', sel(() => copyMove(false))),
          item(tr('Mutare…', 'Move…'), 'F6', sel(() => copyMove(true))),
          item(tr('Redenumire', 'Rename'), 'F2', sel(rename)),
          item(tr('Redenumire multiplă…', 'Multi-rename…'), 'Ctrl+M', sel(multiRename)),
          item(tr('Nou…', 'New…'), 'F7', createNew),
          line,
          item(tr('Arhivare…', 'Pack…'), 'Alt+F5', cur.remote ? null : sel(zip)),
          item(tr('Dezarhivare…', 'Unpack…'), 'Alt+F9', cur.remote ? null : unpack),
          line,
          item(tr('Proprietăți', 'Properties'), 'Alt+Enter', sel(() => showProperties(context, _sel))),
          item(tr('Ștergere', 'Delete'), 'F8', sel(delete)),
          item(tr('Ștergere definitivă', 'Delete for good'), 'Shift+F8', sel(() => delete(forever: true))),
          line,
          item(tr('Ieșire', 'Exit'), 'Alt+F4', _exit),
        ]),
        menu(tr('Selectare', 'Mark'), [
          item(tr('Selectează după mască…', 'Select by mask…'), 'Num +', () => panelAction(cur, PanelAction.selectMask)),
          item(tr('Selectează tot', 'Select all'), 'Ctrl+A', cur.selectAll),
          item(tr('Inversează selecția', 'Invert selection'), 'Num *', cur.invert),
          item(tr('Deselectează', 'Clear selection'), 'Num −', cur.clearSelection),
        ]),
        menu(tr('Comenzi', 'Commands'), [
          item(tr('Căutare…', 'Search…'), 'Alt+F7', cur.remote ? null : () => _search(cur)),
          item(tr('Sincronizare foldere…', 'Synchronize folders…'), 'Ctrl+Shift+F2', syncFolders),
          item(tr('Mărimea folderelor', 'Folder sizes'), 'Alt+Shift+Enter', () => panelAction(cur, PanelAction.dirSizes)),
          line,
          item(tr('Inversează panourile', 'Swap panels'), 'Ctrl+U', swap),
          item(tr('Același folder în celălalt panou', 'Same folder in the other panel'), '', () => other.go(cur.path)),
          item(tr('Tab nou', 'New tab'), 'Ctrl+T', () => cur.newTab()),
          line,
          item(tr('Locații și favorite', 'Locations and bookmarks'), 'Ctrl+D', () => _scaffold.currentState?.openDrawer()),
        ]),
        menu(tr('Rețea', 'Net'), [
          item(tr('Conectare FTP…', 'FTP connect…'), 'Ctrl+F', _ftp),
          item(tr('Servere FTP', 'FTP servers'), '', () => cur.go(netFtp)),
          item(tr('Google Drive și OneDrive', 'Google Drive and OneDrive'), '', () => cur.go(netCloud)),
        ]),
        menu(tr('Afișare', 'Show'), [
          item(tr('Compact', 'Compact'), 'Ctrl+F1', () => _setView(table: true), on: cur.table && !cur.grid),
          item(tr('Detaliat', 'Detailed'), 'Ctrl+F2', () => _setView(), on: !cur.table && !cur.grid),
          item(tr('Miniaturi', 'Thumbnails'), 'Ctrl+Shift+F1', () => _setView(grid: true), on: cur.grid),
          line,
          item(tr('Previzualizare în celălalt panou', 'Preview in the other panel'), 'Ctrl+Q', togglePreview, on: store.preview),
          item(tr('Filtru rapid', 'Quick filter'), 'Ctrl+S', () => panelAction(cur, PanelAction.filter), on: cur.filtering),
          item(tr('Fișiere ascunse', 'Hidden files'), 'Ctrl+H', () => panelAction(cur, PanelAction.hidden), on: store.showHidden),
          item(tr('Reîmprospătează', 'Refresh'), 'Ctrl+R', () => panelAction(cur, PanelAction.refresh)),
        ]),
        menu(tr('Setări', 'Configuration'), [
          item(tr('Setări…', 'Settings…'), '', openSettings),
        ]),
              ],
            ),
          ),
        ),
        IconButton(tooltip: tr('Setări', 'Settings'), onPressed: openSettings, icon: Icon(Icons.settings_outlined, size: 18, color: cs.onSurfaceVariant)),
      ]),
    );
  }

  void _exit() {
    final busy = runner.current;
    if (busy != null) {
      toast(context, tr('Mai rulează o operație: așteaptă sau oprește-o', 'An operation is still running: wait or stop it'), icon: Icons.info_outline);
      return;
    }
    SystemNavigator.pop();
  }

  /// The function keys, for the mouse and as a reminder (desktop).
  Widget _fnBar(ColorScheme cs) {
    final d = DeskColors.of(cs, store.base);
    Widget key(String k, String label, VoidCallback onTap) => Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 3),
            child: Material(
              color: d.raised,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8), side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.7))),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: onTap,
                hoverColor: d.hot,
                child: Center(
                  child: Text.rich(
                    TextSpan(children: [
                      TextSpan(text: '$k  ', style: TextStyle(fontWeight: FontWeight.w700, color: cs.primary)),
                      TextSpan(text: label),
                    ]),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12.6, fontWeight: FontWeight.w500, color: cs.onSurface),
                  ),
                ),
              ),
            ),
          ),
        );
    return Container(
      height: 46,
      color: d.bar,
      padding: const EdgeInsets.fromLTRB(5, 8, 5, 8),
      child: Row(children: [
        key('F3', tr('Vizualizare', 'View'), _view),
        key('F4', tr('Editare', 'Edit'), _edit),
        key('F5', tr('Copiere', 'Copy'), () => _target() ? copyMove(false) : null),
        key('F6', tr('Mutare', 'Move'), () => _target() ? copyMove(true) : null),
        key('F7', tr('Nou', 'New'), createNew),
        key('F8', tr('Ștergere', 'Delete'), () => _target() ? delete() : null),
      ]),
    );
  }

  /// Keys that a text field (filter, dialogs) doesn't use reach here.
  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final f = FocusManager.instance.primaryFocus?.context;
    if (f != null && (f.widget is EditableText || f.findAncestorWidgetOfExactType<EditableText>() != null)) {
      return KeyEventResult.ignored;
    }
    for (final MapEntry(:key, :value) in _keymap.entries) {
      if (key.accepts(event, HardwareKeyboard.instance)) {
        value();
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  /// Total Commander keys for keyboards and Windows. Like TC, a command works
  /// on the selection, or on the row under the cursor when nothing is selected.
  Map<ShortcutActivator, VoidCallback> _keys() {
    VoidCallback k(void Function() f) => () {
          if (!keyboardUsed.value) {
            keyboardUsed.value = true;
            cur.setCursor(cur.cursorEntry?.name);
          }
          f();
        };
    bool target() => _target();
    Entry? at() => cur.cursorEntry;
    void openAt() {
      if (cur.cursorOnParent) {
        cur.up(); // Enter on "..": one level up (out of an archive too)
        return;
      }
      final e = at();
      if (e != null) open(e);
    }

    const sa = SingleActivator.new;
    return {
      // Moving around
      // In the thumbnail grid Up/Down jump a whole row.
      sa(LogicalKeyboardKey.arrowDown): k(() => cur.moveCursor(cur.grid ? cur.gridCols : 1)),
      sa(LogicalKeyboardKey.arrowUp): k(() => cur.moveCursor(cur.grid ? -cur.gridCols : -1)),
      sa(LogicalKeyboardKey.arrowRight): k(() => cur.grid ? cur.moveCursor(1) : null),
      sa(LogicalKeyboardKey.arrowLeft): k(() => cur.grid ? cur.moveCursor(-1) : null),
      sa(LogicalKeyboardKey.arrowDown, shift: true): k(() => cur.moveCursor(1, select: true)),
      sa(LogicalKeyboardKey.arrowUp, shift: true): k(() => cur.moveCursor(-1, select: true)),
      // Views, as in TC: Ctrl+F1 brief (compact table), Ctrl+F2 full (detailed), Ctrl+Shift+F1 thumbnails.
      sa(LogicalKeyboardKey.f1, control: true): k(() => _setView(table: true)),
      sa(LogicalKeyboardKey.f2, control: true): k(() => _setView(table: false)),
      sa(LogicalKeyboardKey.f1, control: true, shift: true): k(() => _setView(grid: true)),
      sa(LogicalKeyboardKey.pageDown): k(() => cur.moveCursor(12)),
      sa(LogicalKeyboardKey.pageUp): k(() => cur.moveCursor(-12)),
      sa(LogicalKeyboardKey.home): k(() => cur.moveCursor(-1 << 20)),
      sa(LogicalKeyboardKey.end): k(() => cur.moveCursor(1 << 20)),
      sa(LogicalKeyboardKey.enter): k(openAt),
      sa(LogicalKeyboardKey.numpadEnter): k(openAt),
      sa(LogicalKeyboardKey.backspace): k(() => !cur.atRoot && !cur.atVolumeRoot ? cur.up() : null),
      sa(LogicalKeyboardKey.pageUp, control: true): k(() => !cur.atRoot && !cur.atVolumeRoot ? cur.up() : null),
      sa(LogicalKeyboardKey.pageDown, control: true): k(() => at()?.isDir == true || at()?.ext == 'zip' ? openAt() : null),
      sa(LogicalKeyboardKey.tab): k(() => activatePanel(1 - active)),
      sa(LogicalKeyboardKey.f1, alt: true): k(() {
        activatePanel(0);
        _scaffold.currentState?.openDrawer();
      }),
      sa(LogicalKeyboardKey.f2, alt: true): k(() {
        activatePanel(1);
        _scaffold.currentState?.openDrawer();
      }),
      _Ctrl(PhysicalKeyboardKey.keyD): k(() => _scaffold.currentState?.openDrawer()),
      // Selecting
      sa(LogicalKeyboardKey.insert): k(() {
        final e = at();
        if (e == null) return;
        cur.toggle(e);
        cur.moveCursor(1);
      }),
      sa(LogicalKeyboardKey.space): k(() {
        final e = at();
        if (e == null) return;
        cur.toggle(e);
        // As in TC: Space on a folder also works out its size.
        if (e.isDir && !isNetList(cur.path) && cur.selected.contains(e.path)) cur.measureDir(e);
      }),
      sa(LogicalKeyboardKey.numpadAdd): k(() async {
        final m = await askMask(context);
        if (m != null) cur.selectMask(m.$1, add: m.$2);
      }),
      sa(LogicalKeyboardKey.numpadSubtract): k(() => cur.clearSelection()),
      sa(LogicalKeyboardKey.numpadMultiply): k(() => cur.invert()),
      _Ctrl(PhysicalKeyboardKey.keyA): k(() => cur.selectAll()),
      sa(LogicalKeyboardKey.escape): k(() {
        if (cur.hasSelection) {
          cur.clearSelection();
        } else if (cur.filtering) {
          cur.toggleFiltering();
        }
      }),
      // Function keys
      sa(LogicalKeyboardKey.f3): k(_view),
      _Ctrl(PhysicalKeyboardKey.keyQ): k(desktop ? togglePreview : _view),
      sa(LogicalKeyboardKey.f4): k(_edit),
      sa(LogicalKeyboardKey.f5): k(() => target() ? copyMove(false) : null),
      sa(LogicalKeyboardKey.f6): k(() => target() ? copyMove(true) : null),
      sa(LogicalKeyboardKey.f6, shift: true): k(() => target() ? rename() : null),
      sa(LogicalKeyboardKey.f2): k(() => target() ? rename() : null),
      _Ctrl(PhysicalKeyboardKey.keyM): k(() => target() ? multiRename() : null),
      sa(LogicalKeyboardKey.f7): k(createNew),
      sa(LogicalKeyboardKey.f7, alt: true): k(() => cur.remote ? null : _search(cur)),
      sa(LogicalKeyboardKey.f8): k(() => target() ? delete() : null),
      sa(LogicalKeyboardKey.delete): k(() => target() ? delete() : null),
      sa(LogicalKeyboardKey.delete, shift: true): k(() => target() ? delete(forever: true) : null),
      sa(LogicalKeyboardKey.f8, shift: true): k(() => target() ? delete(forever: true) : null),
      sa(LogicalKeyboardKey.f2, control: true, shift: true): k(syncFolders),
      sa(LogicalKeyboardKey.enter, alt: true, shift: true): k(() => panelAction(cur, PanelAction.dirSizes)),
      sa(LogicalKeyboardKey.f5, alt: true): k(() => target() ? zip() : null),
      sa(LogicalKeyboardKey.f9, alt: true): k(unpack),
      sa(LogicalKeyboardKey.enter, alt: true): k(() => target() ? showProperties(context, cur.selectedEntries) : null),
      // Panels and tabs
      _Ctrl(PhysicalKeyboardKey.keyU): k(swap),
      _Ctrl(PhysicalKeyboardKey.keyR): k(() => panelAction(cur, PanelAction.refresh)),
      _Ctrl(PhysicalKeyboardKey.keyS): k(() => panelAction(cur, PanelAction.filter)),
      // FTP, as in TC: Ctrl+F connect, Ctrl+Shift+F disconnect, Ctrl+N new server.
      _Ctrl(PhysicalKeyboardKey.keyF): k(_ftp),
      _Ctrl(PhysicalKeyboardKey.keyN): k(() async {
        final c = await editFtp(context);
        if (c != null) await cur.go(c.root);
      }),
      _Ctrl(PhysicalKeyboardKey.keyF, shift: true): k(() {
        if (!cur.remote) return;
        final z = cur.zipFile;
        if (z != null) {
          cur.go(parentOf(z), focus: nameOf(z));
          return;
        }
        final c = cur.conn;
        if (c != null) forgetVfs(c.id);
        cur.go(volumes.home);
      }),
      _Ctrl(PhysicalKeyboardKey.keyH): k(() => panelAction(cur, PanelAction.hidden)),
      _Ctrl(PhysicalKeyboardKey.keyT): k(() => panelAction(cur, PanelAction.newTab)),
      _Ctrl(PhysicalKeyboardKey.keyW): k(() => cur.tabs.length > 1 ? panelAction(cur, PanelAction.closeTab) : null),
      sa(LogicalKeyboardKey.tab, control: true): k(() => cur.tabs.length > 1 ? cur.switchTab((cur.activeTab + 1) % cur.tabs.length) : null),
      sa(LogicalKeyboardKey.arrowLeft, control: true): k(() {
        final e = at();
        if (e != null && e.isDir) panels[0].go(e.path);
      }),
      sa(LogicalKeyboardKey.arrowRight, control: true): k(() {
        final e = at();
        if (e != null && e.isDir) panels[1].go(e.path);
      }),
    };
  }

  void _back() {
    if (_scaffold.currentState?.isDrawerOpen ?? false) {
      Navigator.of(context).pop();
      return;
    }
    if (cur.hasSelection) {
      cur.clearSelection();
      return;
    }
    if (cur.filtering) {
      cur.toggleFiltering();
      return;
    }
    if (!cur.atRoot && !cur.atVolumeRoot) {
      cur.up();
      return;
    }
    final now = DateTime.now();
    if (now.difference(_lastBack) < const Duration(seconds: 2)) {
      SystemNavigator.pop();
      return;
    }
    _lastBack = now;
    toast(context, tr('Apasă încă o dată pentru ieșire', 'Press back again to exit'));
  }

  // --------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: Scaffold(
        key: _scaffold,
        drawer: LocationsDrawer(
          panel: cur,
          onGo: (p) {
            Navigator.of(context).pop();
            cur.go(p);
          },
          onSettings: () {
            Navigator.of(context).pop();
            openSettings();
          },
          onAddConn: () async {
            Navigator.of(context).pop();
            final c = await addConnection(context);
            if (c != null) await cur.go(c.root);
          },
          onConnMenu: (c, action) async {
            Navigator.of(context).pop();
            await connAction(c, action);
          },
        ),
        body: Focus(
            autofocus: true,
            onKeyEvent: _onKey,
            child: SafeArea(
          bottom: false,
          child: Column(children: [
            if (desktop) _menuBar(cs),
            Expanded(
              child: desktop
                  ? Container(color: DeskColors.of(cs, store.base).bar, padding: const EdgeInsets.symmetric(horizontal: 8), child: _panels(cs))
                  : _panels(cs),
            ),
            desktop ? ColoredBox(color: DeskColors.of(cs, store.base).bar, child: JobBar(runner: runner)) : JobBar(runner: runner),
            desktop ? _fnBar(cs) : _bottomBar(cs),
          ]),
        ),
        ),
      ),
    );
  }

  bool _sideBySide(Size s) => switch (store.layout) {
        PanelLayout.sideBySide => true,
        PanelLayout.stacked => false,
        PanelLayout.auto => s.width >= 600 || s.width > s.height,
      };

  Widget _panels(ColorScheme cs) => LayoutBuilder(builder: (context, c) {
        final row = _sideBySide(MediaQuery.sizeOf(context));
        final total = row ? c.maxWidth : c.maxHeight;
        final div = desktop ? 8.0 : 1.0;
        final a = ((total - div) * split).floorToDouble();
        Widget view(int i) => desktop && store.preview && row && i != active
            ? PreviewPane(panel: panels[active], onClose: togglePreview, onOpen: _viewer)
            : PanelView(
              key: ValueKey('panel$i'),
              panel: panels[i],
              active: active == i,
              onActivate: () => activatePanel(i),
              onOpen: (e) {
                activatePanel(i);
                open(e);
              },
              onDrawer: () => _scaffold.currentState?.openDrawer(),
              onAction: (a) => panelAction(panels[i], a),
              onContext: _contextMenu,
            );
        // A hairline between panels; the drag zone around it is invisible.
        final line = Container(
          width: row ? div : double.infinity,
          height: row ? double.infinity : div,
          color: desktop ? DeskColors.of(cs, store.base).bar : cs.outlineVariant.withValues(alpha: 0.7),
        );
        final zone = desktop ? 10.0 : 22.0;
        final handle = Positioned(
          // Stacked: only around the grip, so it doesn't fight list scrolling.
          left: row ? a + div / 2 - zone / 2 : c.maxWidth / 2 - 60,
          top: row ? 0 : a + div / 2 - zone / 2,
          bottom: row ? 0 : null,
          width: row ? zone : 120,
          height: row ? null : zone,
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onHorizontalDragUpdate: row ? (d) => setState(() => split = (split + d.delta.dx / total).clamp(0.2, 0.8)) : null,
            onVerticalDragUpdate: row ? null : (d) => setState(() => split = (split + d.delta.dy / total).clamp(0.2, 0.8)),
            // Desktop: a plain splitter bar, no grip.
            child: desktop ? MouseRegion(cursor: row ? SystemMouseCursors.resizeColumn : SystemMouseCursors.resizeRow) : Center(
              child: Container(
                width: row ? 4 : 30,
                height: row ? 30 : 4,
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(2),
                  border: Border.all(color: cs.outlineVariant, width: 0.6),
                ),
              ),
            ),
          ),
        );
        final children = [
          SizedBox(width: row ? a : null, height: row ? null : a, child: view(0)),
          line,
          Expanded(child: view(1)),
        ];
        return Stack(children: [
          Positioned.fill(child: row ? Row(children: children) : Column(children: children)),
          handle,
        ]);
      });

  Widget _bottomBar(ColorScheme cs) {
    final has = cur.hasSelection;
    final row = _sideBySide(MediaQuery.sizeOf(context));
    // Arrow shows where Copy/Move go, like TC's F5 dialog.
    final dir = row
        ? (active == 0 ? Icons.east_rounded : Icons.west_rounded)
        : (active == 0 ? Icons.south_rounded : Icons.north_rounded);
    // Short screens (phone in landscape): icons only.
    final labels = MediaQuery.sizeOf(context).height >= 500;
    final p = cur;
    final marked = store.isBookmarked(p.path);
    // With a selection: file actions. Without: folder actions, instead of a
    // row of greyed out buttons. New and More keep their places.
    final files = <_BarButton>[
      _BarButton(icon: Icons.file_copy_outlined, label: tr('Copiază', 'Copy'), arrow: dir, enabled: true, onTap: () => copyMove(false)),
      _BarButton(icon: Icons.drive_file_move_outline, label: tr('Mută', 'Move'), arrow: dir, enabled: true, onTap: () => copyMove(true)),
      _BarButton(icon: Icons.drive_file_rename_outline, label: tr('Redenumește', 'Rename'), enabled: true, onTap: rename),
      _BarButton(icon: Icons.create_new_folder_outlined, label: tr('Nou', 'New'), enabled: true, onTap: createNew),
      _BarButton(icon: Icons.delete_outline, label: tr('Șterge', 'Delete'), enabled: true, onTap: delete, danger: true),
      _BarButton(icon: Icons.more_horiz_rounded, label: tr('Mai mult', 'More'), enabled: true, onTap: more),
    ];
    final folder = <_BarButton>[
      // Searching inside FTP / cloud isn't possible; bookmark that folder instead.
      if (p.remote)
        _BarButton(
            icon: marked ? Icons.star_rounded : Icons.star_outline_rounded,
            label: tr('Favorit', 'Favorite'),
            enabled: !isNetList(p.path),
            onTap: () => panelAction(p, PanelAction.bookmark))
      else
        _BarButton(icon: Icons.search_rounded, label: tr('Caută', 'Search'), enabled: true, onTap: () => panelAction(p, PanelAction.search)),
      _BarButton(
          icon: Icons.select_all_rounded,
          label: tr('Alege tot', 'All'),
          tip: tr('Selectează tot', 'Select all'),
          enabled: p.entries.isNotEmpty && !isNetList(p.path),
          onTap: () => panelAction(p, PanelAction.selectAll)),
      _BarButton(icon: Icons.refresh_rounded, label: tr('Reîncarcă', 'Refresh'), enabled: true, onTap: () => panelAction(p, PanelAction.refresh)),
      files[3],
      _BarButton(
          icon: p.filtering ? Icons.filter_alt_off_outlined : Icons.filter_alt_outlined,
          label: tr('Filtru', 'Filter'),
          enabled: true,
          onTap: () => panelAction(p, PanelAction.filter)),
      files[5],
    ];
    final items = has ? files : folder;
    return Container(
      decoration: BoxDecoration(
        color: cs.surfaceContainer,
        border: Border(top: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6), width: 0.6)),
      ),
      child: SafeArea(
        top: false,
        child: LayoutBuilder(builder: (context, box) {
          // Same text size in both states, so nothing jumps when selecting.
          final other = barLayout(context, [for (final i in has ? folder : files) i.label], box.maxWidth).$1;
          final (size, widths) = barLayout(context, [for (final i in items) i.label], box.maxWidth, max: other);
          return SizedBox(
            height: labels ? 42 + size * 1.5 : 48,
            child: Row(children: [
              for (var i = 0; i < items.length; i++) SizedBox(width: widths[i], child: items[i].build(context, labels ? size : null)),
            ]),
          );
        }),
      ),
    );
  }
}

/// Label style of the bottom bar; the size is final (phone text size included).
TextStyle _barStyle(BuildContext context, double size) => DefaultTextStyle.of(context)
    .style
    .copyWith(fontSize: size, height: 1.2, letterSpacing: 0, fontWeight: MediaQuery.boldTextOf(context) ? FontWeight.w700 : FontWeight.w500);

/// One text size for all the buttons and a width for each: longer words get
/// more room, so none has to be smaller than the others.
(double, List<double>) barLayout(BuildContext context, List<String> labels, double width, {double max = 16}) {
  const pad = 8.0, minW = 48.0;
  List<double> measure(double size) => [
        for (final l in labels)
          (TextPainter(text: TextSpan(text: l, style: _barStyle(context, size)), textDirection: TextDirection.ltr, maxLines: 1)..layout()).width.ceilToDouble() + pad,
      ];
  var size = MediaQuery.textScalerOf(context).scale(12).clamp(11.0, 16.0);
  if (size > max) size = max;
  late List<double> w;
  while (true) {
    w = [for (final x in measure(size)) x < minW ? minW : x];
    if (w.fold<double>(0, (a, b) => a + b) <= width || size <= 8) break;
    size -= 0.25;
  }
  final extra = (width - w.fold<double>(0, (a, b) => a + b)) / labels.length;
  return (size, [for (final x in w) x + extra]);
}

class _BarButton {
  const _BarButton({required this.icon, required this.label, required this.enabled, required this.onTap, this.danger = false, this.arrow, this.tip});
  final IconData icon;

  /// Longer text for the tooltip and screen readers.
  final String? tip;

  /// Copy / Move: which panel they go to, next to the icon.
  final IconData? arrow;
  final String label;
  final bool enabled;
  final VoidCallback onTap;
  final bool danger;

  /// [size]: label size, null = icon only.
  Widget build(BuildContext context, double? size) {
    final cs = Theme.of(context).colorScheme;
    final c = !enabled ? cs.onSurface.withValues(alpha: 0.38) : (danger ? cs.error : cs.onSurface);
    return Tooltip(
      message: tip ?? label,
      child: InkWell(
        onTap: enabled ? onTap : null,
        borderRadius: BorderRadius.circular(14),
        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          Stack(clipBehavior: Clip.none, children: [
            Icon(icon, color: c, size: 23),
            if (arrow != null) Positioned(right: -13, top: 5, child: Icon(arrow, size: 13, color: c)),
          ]),
          if (size != null) ...[
            const SizedBox(height: 4),
            Text(label, maxLines: 1, softWrap: false, overflow: TextOverflow.visible, textScaler: TextScaler.noScaling, style: _barStyle(context, size)
                .copyWith(color: c)),
          ],
        ]),
      ),
    );
  }
}

/// Ctrl+letter by key position: on Windows some Ctrl combinations (Ctrl+M is
/// also Enter) don't arrive with the letter as their logical key.
class _Ctrl extends ShortcutActivator {
  const _Ctrl(this.key, {this.shift = false});
  final PhysicalKeyboardKey key;
  final bool shift;

  @override
  bool accepts(KeyEvent event, HardwareKeyboard state) =>
      event is! KeyUpEvent && event.physicalKey == key && state.isControlPressed && !state.isAltPressed && state.isShiftPressed == shift;

  @override
  Iterable<LogicalKeyboardKey>? get triggers => null;

  @override
  String debugDescribeKeys() => 'Ctrl+${shift ? 'Shift+' : ''}${key.debugName}';
}
