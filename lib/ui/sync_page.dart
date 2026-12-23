import 'package:flutter/material.dart';

import '../core/format.dart';
import '../core/i18n.dart';
import '../services/store.dart';
import '../services/sync.dart';
import '../services/vfs.dart';
import 'dialogs.dart';
import 'panel_view.dart' show fmtDeskDate;
import 'desk.dart';
import '../core/platform.dart';

/// Synchronize the folders of the two panels: compare, look over what would
/// happen, change it row by row, start. Returns the steps to run.
class SyncPage extends StatefulWidget {
  const SyncPage({super.key, required this.left, required this.right, this.stacked = false, this.mode = SyncMode.toRight});
  final String left, right;

  /// The panels are above each other (phone): arrows point down / up.
  final bool stacked;
  final SyncMode mode;

  @override
  State<SyncPage> createState() => _SyncPageState();
}

class _SyncPageState extends State<SyncPage> {
  late SyncMode _mode = widget.mode;
  bool _mirror = false;
  bool _showSame = false;
  List<SyncRow>? _rows;
  String? _error;
  String _at = '';
  int _run = 0;
  late final _skip = TextEditingController(text: store.syncSkip);

  bool get _leftRo => widget.left.startsWith('zip://');
  bool get _rightRo => widget.right.startsWith('zip://');

  @override
  void initState() {
    super.initState();
    if (_rightRo) _mode = SyncMode.toLeft;
    if (_leftRo) _mode = SyncMode.toRight;
    _compare();
  }

  @override
  void dispose() {
    _run++;
    _skip.dispose();
    super.dispose();
  }

  Future<void> _compare() async {
    final id = ++_run;
    setState(() {
      _rows = null;
      _error = null;
      _at = '';
    });
    if (store.syncSkip != _skip.text) {
      store.syncSkip = _skip.text;
      store.save(notify: false);
    }
    var last = DateTime(0);
    try {
      final r = await compareFolders(widget.left, widget.right, skip: _skip.text, cancelled: () => id != _run, onProgress: (d, n) {
        final now = DateTime.now();
        if (id != _run || !mounted || now.difference(last).inMilliseconds < 120) return;
        last = now;
        setState(() => _at = d);
      });
      if (id != _run || !mounted) return;
      _rows = r;
      _defaults();
      setState(() {});
    } catch (e) {
      if (id != _run || !mounted) return;
      setState(() => _error = remoteError(e));
    }
  }

  void _defaults() {
    for (final r in _rows ?? const <SyncRow>[]) {
      r.act = syncDefault(r.state, _mode, mirror: _mirror && _mode != SyncMode.both);
    }
  }

  void _setMode(SyncMode m) => setState(() {
        _mode = m;
        _defaults();
      });

  /// Tap on the arrow: the other possibilities for that row.
  void _cycle(SyncRow r) {
    final o = <SyncDo>[
      if (r.state != SyncState.clash) ...[
        if (r.left != null && !_rightRo) SyncDo.toRight,
        if (r.right != null && !_leftRo) SyncDo.toLeft,
        if (r.state == SyncState.onlyRight && _mirror && _mode == SyncMode.toRight) SyncDo.delRight,
        if (r.state == SyncState.onlyLeft && _mirror && _mode == SyncMode.toLeft) SyncDo.delLeft,
      ],
      SyncDo.none,
    ];
    setState(() => r.act = o[(o.indexOf(r.act) + 1) % o.length]);
  }

  IconData get _toRight => widget.stacked ? Icons.south_rounded : Icons.east_rounded;
  IconData get _toLeft => widget.stacked ? Icons.north_rounded : Icons.west_rounded;
  String get _leftName => widget.stacked ? tr('sus', 'top') : tr('stânga', 'left');
  String get _rightName => widget.stacked ? tr('jos', 'bottom') : tr('dreapta', 'right');

  (IconData, Color) _icon(SyncRow r, ColorScheme cs) => switch (r.act) {
        SyncDo.toRight => (_toRight, cs.primary),
        SyncDo.toLeft => (_toLeft, cs.primary),
        SyncDo.delLeft || SyncDo.delRight => (Icons.delete_outline_rounded, cs.error),
        SyncDo.none => r.state == SyncState.same
            ? (Icons.drag_handle_rounded, cs.onSurfaceVariant.withValues(alpha: 0.5))
            : (Icons.remove_rounded, cs.onSurfaceVariant),
      };

  String _why(SyncRow r) => switch (r.state) {
        SyncState.same => tr('identic', 'identical'),
        SyncState.onlyLeft => tr('doar $_leftName', 'only $_leftName'),
        SyncState.onlyRight => tr('doar $_rightName', 'only $_rightName'),
        SyncState.newerLeft => tr('mai nou $_leftName', 'newer $_leftName'),
        SyncState.newerRight => tr('mai nou $_rightName', 'newer $_rightName'),
        SyncState.differ => tr('diferit, aceeași dată', 'different, same date'),
        SyncState.clash => tr('fișier într-o parte, folder în cealaltă', 'file on one side, folder on the other'),
      };

  Future<void> _start() async {
    final steps = [for (final r in _rows!) if (r.step != null) r.step!];
    final gone = _rows!.where((r) => r.act == SyncDo.delLeft || r.act == SyncDo.delRight).toList();
    if (gone.isNotEmpty) {
      final cs = Theme.of(context).colorScheme;
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AppDialog(
          title: Text(tr('Se șterg ${itemsText(gone.length)}', '${itemsText(gone.length)} will be deleted')),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            for (final r in gone.take(8)) Text(r.isDir ? '${r.rel}/' : r.rel, maxLines: 1, overflow: TextOverflow.ellipsis),
            if (gone.length > 8) Text('+ ${gone.length - 8}'),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Anulează', 'Cancel'))),
            FilledButton(
              style: desktop ? null : FilledButton.styleFrom(backgroundColor: cs.error, foregroundColor: cs.onError),
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(tr('Sincronizează și șterge', 'Synchronize and delete')),
            ),
          ],
        ),
      );
      if (ok != true) return;
    }
    if (mounted) Navigator.pop(context, steps);
  }

  Widget _side(ColorScheme cs, String path, String label) => Expanded(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(label, style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant)),
          Text(friendlyPath(path), maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600)),
        ]),
      );

  Widget _row(ColorScheme cs, SyncRow r, bool wide) {
    final (icon, color) = _icon(r, cs);
    final off = r.act == SyncDo.none;
    final num = TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant, fontFeatures: const [FontFeature.tabularFigures()]);
    String size(bool left) {
      final e = left ? r.left : r.right;
      return e == null ? '' : (e.isDir ? tr('folder', 'folder') : fmtSize(e.size));
    }

    String date(bool left) {
      final e = left ? r.left : r.right;
      return e == null ? '' : fmtDeskDate(e.modified);
    }

    final name = Text(r.isDir ? '${r.rel}/' : r.rel,
        maxLines: wide ? 1 : 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: wide ? 13 : 14.5, color: off ? cs.onSurfaceVariant : cs.onSurface, fontWeight: off ? FontWeight.w400 : FontWeight.w500));
    final arrow = Tooltip(message: _why(r), child: Icon(icon, size: 20, color: color));
    if (wide) {
      return InkWell(
        onTap: () => _cycle(r),
        child: SizedBox(
          height: 26,
          child: Row(children: [
            const SizedBox(width: 16),
            Expanded(child: name),
            SizedBox(width: 78, child: Text(size(true), textAlign: TextAlign.right, maxLines: 1, style: num)),
            SizedBox(width: 126, child: Text(date(true), textAlign: TextAlign.right, maxLines: 1, style: num)),
            SizedBox(width: 56, child: arrow),
            SizedBox(width: 126, child: Text(date(false), maxLines: 1, style: num)),
            SizedBox(width: 78, child: Text(size(false), textAlign: TextAlign.right, maxLines: 1, style: num)),
            const SizedBox(width: 16),
          ]),
        ),
      );
    }
    return InkWell(
      onTap: () => _cycle(r),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 9, 8, 9),
        child: Row(children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              name,
              const SizedBox(height: 2),
              Text(r.isDir ? _why(r) : '${_why(r)} · ${size(r.left != null && r.state != SyncState.newerRight)}', style: num),
            ]),
          ),
          SizedBox(width: 48, height: 36, child: Center(child: arrow)),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final wide = MediaQuery.sizeOf(context).width >= 720;
    final rows = _rows;
    final shown = rows?.where((r) => _showSame || r.state != SyncState.same).toList() ?? const <SyncRow>[];
    final copies = rows?.where((r) => r.act == SyncDo.toLeft || r.act == SyncDo.toRight).toList() ?? const <SyncRow>[];
    final gone = rows?.where((r) => r.act == SyncDo.delLeft || r.act == SyncDo.delRight).length ?? 0;
    final bytes = copies.fold<int>(0, (s, r) => s + ((r.act == SyncDo.toRight ? r.left : r.right)?.size ?? 0));
    final oneWay = _mode != SyncMode.both;

    final modes = SegmentedButton<SyncMode>(
      showSelectedIcon: false,
      segments: [
        ButtonSegment(value: SyncMode.toRight, enabled: !_rightRo, icon: Icon(_toRight, size: 18), label: Text(tr('Spre $_rightName', 'To $_rightName'))),
        ButtonSegment(value: SyncMode.both, enabled: !_leftRo && !_rightRo, icon: const Icon(Icons.sync_alt_rounded, size: 18), label: Text(tr('Ambele', 'Both'))),
        ButtonSegment(value: SyncMode.toLeft, enabled: !_leftRo, icon: Icon(_toLeft, size: 18), label: Text(tr('Spre $_leftName', 'To $_leftName'))),
      ],
      selected: {_mode},
      onSelectionChanged: (s) => _setMode(s.first),
    );
    final mirror = CheckboxListTile(
      dense: true,
      contentPadding: EdgeInsets.zero,
      controlAffinity: ListTileControlAffinity.leading,
      value: _mirror && oneWay,
      onChanged: oneWay
          ? (v) => setState(() {
                _mirror = v ?? false;
                _defaults();
              })
          : null,
      title: Text(tr('Copie exactă', 'Exact copy')),
      subtitle: Text(tr('Șterge din destinație ce nu există în sursă', 'Deletes from the target what the source doesn\'t have')),
    );
    final skip = TextField(
      controller: _skip,
      onSubmitted: (_) => _compare(),
      decoration: InputDecoration(
        isDense: true,
        labelText: tr('Ignoră', 'Ignore'),
        hintText: 'node_modules; .git; *.log',
        suffixIconConstraints: deskSuffix,
        suffixIcon: IconButton(tooltip: tr('Compară din nou', 'Compare again'), icon: const Icon(Icons.refresh_rounded), onPressed: _compare),
      ),
    );

    Widget body;
    if (_error != null) {
      body = Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.error_outline_rounded, size: 36, color: cs.error),
            const SizedBox(height: 10),
            Text(_error!, textAlign: TextAlign.center),
            const SizedBox(height: 12),
            FilledButton.tonal(onPressed: _compare, child: Text(tr('Încearcă din nou', 'Try again'))),
          ]),
        ),
      );
    } else if (rows == null) {
      body = Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const CircularProgressIndicator(strokeWidth: 3),
          const SizedBox(height: 14),
          Text(tr('Compar folderele…', 'Comparing the folders…')),
          Text(_at, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant)),
        ]),
      );
    } else if (shown.isEmpty) {
      body = Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.check_circle_outline_rounded, size: 40, color: cs.primary),
          const SizedBox(height: 10),
          Text(tr('Folderele sunt identice', 'The folders are identical')),
        ]),
      );
    } else {
      body = ListView.separated(
        itemCount: shown.length,
        separatorBuilder: (_, __) => Divider(height: 1, thickness: 0.5, color: cs.outlineVariant.withValues(alpha: wide ? 0.25 : 0.5)),
        itemBuilder: (_, i) => _row(cs, shown[i], wide),
      );
    }

    final sameN = rows?.where((r) => r.state == SyncState.same).length ?? 0;
    return Scaffold(
      appBar: PageBar(
        title: Text(tr('Sincronizare foldere', 'Synchronize folders'), style: TextStyle(fontSize: desktop ? 14.5 : 18)),
        actions: [
          if (sameN > 0)
            TextButton(
              onPressed: () => setState(() => _showSame = !_showSame),
              child: Text(_showSame ? tr('Ascunde identice', 'Hide identical') : tr('Arată identice ($sameN)', 'Show identical ($sameN)')),
            ),
          const SizedBox(width: 8),
        ],
      ),
      body: SafeArea(
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
            child: Column(children: [
              Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                _side(cs, widget.left, widget.stacked ? tr('Sus', 'Top') : tr('Stânga', 'Left')),
                const SizedBox(width: 16),
                _side(cs, widget.right, widget.stacked ? tr('Jos', 'Bottom') : tr('Dreapta', 'Right')),
              ]),
              const SizedBox(height: 12),
              if (wide)
                Row(children: [
                  modes,
                  const SizedBox(width: 20),
                  Expanded(child: mirror),
                  const SizedBox(width: 12),
                  SizedBox(width: 280, child: skip),
                ])
              else ...[
                SizedBox(width: double.infinity, child: modes),
                mirror,
                skip,
              ],
            ]),
          ),
          Divider(height: 1, color: cs.outlineVariant),
          Expanded(child: ColoredBox(color: cs.surface, child: body)),
          Container(
            decoration: BoxDecoration(color: cs.surfaceContainer, border: Border(top: BorderSide(color: cs.outlineVariant, width: 0.6))),
            padding: const EdgeInsets.fromLTRB(16, 8, 12, 8),
            child: Row(children: [
              Expanded(
                child: Text(
                  [
                    tr('${itemsText(copies.length)} de copiat${bytes > 0 ? ' (${fmtSize(bytes)})' : ''}',
                        '${itemsText(copies.length)} to copy${bytes > 0 ? ' (${fmtSize(bytes)})' : ''}'),
                    if (gone > 0) tr('$gone de șters', '$gone to delete'),
                  ].join(' · '),
                  style: TextStyle(color: cs.onSurfaceVariant),
                ),
              ),
              const SizedBox(width: 12),
              FilledButton.icon(
                onPressed: copies.isEmpty && gone == 0 ? null : _start,
                icon: const Icon(Icons.sync_rounded, size: 18),
                label: Text(tr('Sincronizează', 'Synchronize')),
              ),
            ]),
          ),
        ]),
      ),
    );
  }
}
