import 'dart:io';

import 'package:flutter/material.dart';

import '../core/i18n.dart';
import '../services/native.dart';
import '../services/store.dart';
import '../services/updater.dart';
import '../services/win.dart';
import 'widgets.dart';

/// True while a copy or another operation runs: no restart then.
bool Function() updateBlocked = () => false;

/// The button of the update line: download, then restart / install.
Future<void> installUpdate(BuildContext context) async {
  final u = updater;
  if (u.step == UpdateStep.available) {
    if (Platform.isWindows && !folderWritable(programDir)) {
      // Nothing can be changed here: the installer from the site can.
      await Native.openUrl('${u.release!.page}');
      return;
    }
    await u.download();
    if (u.step != UpdateStep.ready) {
      if (context.mounted) toast(context, tr('Descărcarea nu a reușit', 'The download failed'), icon: Icons.error_outline);
      return;
    }
    if (Platform.isWindows) return; // the button now says "Restart"
  }
  if (u.step != UpdateStep.ready) return;
  if (Platform.isAndroid) {
    await Native.open(u.apk!, 'application/vnd.android.package-archive');
    return;
  }
  if (updateBlocked()) {
    if (context.mounted) toast(context, tr('Mai rulează o operație', 'An operation is still running'), icon: Icons.info_outline);
    return;
  }
  await store.save(notify: false);
  await u.restart();
}

/// At start: looks for a new version, fetches it quietly and says so once.
Future<void> autoUpdate(BuildContext context) async {
  if (myBuild == null || !store.autoUpdate) return;
  await updater.check(fetch: true);
  final r = updater.release;
  if (!context.mounted || r == null) return;
  final ready = updater.step == UpdateStep.ready;
  if (!ready && !(Platform.isAndroid && updater.step == UpdateStep.available)) return;
  ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
    duration: const Duration(seconds: 10),
    content: Text(ready ? tr('Versiunea ${r.version} e pregătită', 'Version ${r.version} is ready') : tr('Versiune nouă: ${r.version}', 'New version: ${r.version}')),
    action: SnackBarAction(label: ready ? tr('Repornește', 'Restart') : tr('Actualizează', 'Update'), onPressed: () => installUpdate(context)),
  ));
}
