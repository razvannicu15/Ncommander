import 'dart:async';

import 'package:flutter/material.dart';

import '../core/format.dart';
import '../core/i18n.dart';
import '../services/fs.dart';
import '../services/native.dart';
import 'dialogs.dart';
import '../core/platform.dart';
import '../core/themes.dart';
import '../services/store.dart';

/// Runs file operations one after another and shows their progress.
class JobRunner extends ChangeNotifier {
  JobRunner(this.context, this.onDone);

  final BuildContext Function() context;
  final void Function(Job job) onDone;

  final List<Job> queue = [];
  Job? current;
  StreamSubscription<void>? _sub;

  void add(Job j) {
    queue.add(j);
    notifyListeners();
    if (current == null) _next();
  }

  Future<void> _next() async {
    if (queue.isEmpty) {
      current = null;
      Native.busy(null);
      notifyListeners();
      return;
    }
    final j = current = queue.removeAt(0);
    Native.busy('${jobVerb(j.kind)} · ${j.sources.length == 1 ? nameOf(j.sources.first) : itemsText(j.sources.length)}');
    notifyListeners();
    _sub = j.changes.listen((_) => notifyListeners());
    // Speed and remaining time keep moving while nothing else reports.
    final tick = Timer.periodic(const Duration(seconds: 1), (_) => notifyListeners());
    // Unzipping follows the copy dialog's "skip identical files" choice.
    if (j.kind == JobKind.extract && j.policy == null && skipIdentical) j.policy = const ConflictAnswer(ConflictAction.skipSame, forAll: true);
    final ops = FileOps((info) => askConflict(context(), info));
    try {
      await ops.run(j);
    } finally {
      tick.cancel();
    }
    await _sub?.cancel();
    final local = j.touched.where((p) => !p.contains('://')).toSet().toList();
    if (local.isNotEmpty) Native.scan(local);
    onDone(j);
    await _next();
  }

  void togglePause() {
    final j = current;
    if (j == null) return;
    j.paused ? j.resume() : j.pause();
  }

  void cancel() {
    current?.cancelled = true;
    current?.resume();
    for (final j in queue) {
      j.cancelled = true;
    }
    queue.clear();
    notifyListeners();
  }
}

String jobVerb(JobKind k, {bool past = false}) => switch (k) {
      JobKind.copy => past ? tr('Copiat', 'Copied') : tr('Copiez', 'Copying'),
      JobKind.move => past ? tr('Mutat', 'Moved') : tr('Mut', 'Moving'),
      JobKind.delete => past ? tr('Șters', 'Deleted') : tr('Șterg', 'Deleting'),
      JobKind.zip => past ? tr('Arhivat', 'Zipped') : tr('Arhivez', 'Zipping'),
      JobKind.extract => past ? tr('Dezarhivat', 'Extracted') : tr('Dezarhivez', 'Extracting'),
      JobKind.sync => past ? tr('Sincronizat', 'Synchronized') : tr('Sincronizez', 'Synchronizing'),
    };

IconData jobIcon(JobKind k) => switch (k) {
      JobKind.copy => Icons.file_copy_outlined,
      JobKind.move => Icons.drive_file_move_outline,
      JobKind.delete => Icons.delete_outline,
      JobKind.zip => Icons.folder_zip_outlined,
      JobKind.extract => Icons.unarchive_outlined,
      JobKind.sync => Icons.sync_rounded,
    };

/// "12,4 MB/s · 1 min 20 s", or that it's paused.
String _pace(Job j) {
  if (j.paused) return tr('Pauză', 'Paused');
  final v = j.speed, left = j.remaining;
  return [
    if (v != null) '${fmtSize(v.round())}/s',
    if (left != null) fmtDuration(left),
  ].join(' · ');
}

/// Progress card above the bottom bar.
class JobBar extends StatelessWidget {
  const JobBar({super.key, required this.runner});
  final JobRunner runner;

  @override
  Widget build(BuildContext context) {
    final j = runner.current;
    final cs = Theme.of(context).colorScheme;
    // Desktop: a flat strip in the colours of the bars around it.
    final fg = desktop ? cs.onSurface : cs.onSecondaryContainer;
    return AnimatedSize(
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
      child: j == null
          ? const SizedBox(width: double.infinity)
          : Container(
              margin: desktop ? EdgeInsets.zero : const EdgeInsets.fromLTRB(8, 6, 8, 2),
              padding: desktop ? const EdgeInsets.fromLTRB(10, 6, 6, 7) : const EdgeInsets.fromLTRB(14, 10, 6, 10),
              decoration: BoxDecoration(
                color: desktop ? DeskColors.of(cs, store.base).bar : cs.secondaryContainer,
                borderRadius: desktop ? null : BorderRadius.circular(16),
                border: desktop ? Border(top: BorderSide(color: cs.outlineVariant)) : null,
              ),
              child: Row(children: [
                Icon(jobIcon(j.kind), color: fg),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                    Row(children: [
                      Expanded(
                        child: Text(
                          '${jobVerb(j.kind)}${j.totalFiles > 0 ? ' ${j.doneFiles}/${j.totalFiles}' : ''}${runner.queue.isNotEmpty ? '  +${runner.queue.length}' : ''}',
                          style: TextStyle(fontWeight: FontWeight.w700, color: fg, fontFeatures: const [FontFeature.tabularFigures()]),
                        ),
                      ),
                      Text(_pace(j), style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: fg, fontFeatures: const [FontFeature.tabularFigures()])),
                    ]),
                    const SizedBox(height: 2),
                    Row(children: [
                      Expanded(
                        child: Text(j.current.isEmpty ? '…' : j.current,
                            maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: fg.withValues(alpha: 0.8))),
                      ),
                      if (j.totalBytes > 0) ...[
                        const SizedBox(width: 10),
                        Text('${fmtSize(j.doneBytes)} / ${fmtSize(j.totalBytes)}',
                            style: TextStyle(fontSize: 12, color: fg.withValues(alpha: 0.8), fontFeatures: const [FontFeature.tabularFigures()])),
                      ],
                    ]),
                    const SizedBox(height: 6),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(desktop ? 0 : 3),
                      child: LinearProgressIndicator(value: j.progress, minHeight: desktop ? 9 : 5, color: desktop ? const Color(0xFF06B025) : null, backgroundColor: fg.withValues(alpha: 0.12)),
                    ),
                  ]),
                ),
                if (j.kind != JobKind.delete)
                  IconButton(
                    tooltip: j.paused ? tr('Continuă', 'Resume') : tr('Pauză', 'Pause'),
                    icon: Icon(j.paused ? Icons.play_arrow_rounded : Icons.pause_rounded, color: fg),
                    onPressed: runner.togglePause,
                  ),
                IconButton(
                  tooltip: tr('Oprește', 'Stop'),
                  icon: Icon(Icons.close_rounded, color: fg),
                  onPressed: runner.cancel,
                ),
              ]),
            ),
    );
  }
}
