import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;

import '../core/i18n.dart';
import '../models/entry.dart';
import 'fs.dart';
import 'http.dart';
import 'native.dart';
import 'store.dart';
import 'vfs.dart';

const _graph = 'https://graph.microsoft.com/v1.0';
const _login = 'https://login.microsoftonline.com/common/oauth2/v2.0';
const redirectUri = 'ncommander://auth';
const _scope = 'Files.ReadWrite offline_access';

/// OneDrive (personal or work) through Microsoft Graph, addressed by path.
class OneDriveVfs extends Vfs {
  OneDriveVfs(super.conn);

  String? _token;
  DateTime _expires = DateTime(0);

  Future<String> _getToken({bool fresh = false}) async {
    if (!fresh && _token != null && DateTime.now().isBefore(_expires)) return _token!;
    final r = await Http.send('POST', Uri.parse('$_login/token'), form: {
      'client_id': store.onedriveClientId,
      'grant_type': 'refresh_token',
      'refresh_token': conn.token,
      'scope': _scope,
    });
    if (!r.ok) {
      throw RemoteException(r.status == 400
          ? tr('Sesiunea OneDrive a expirat — adaugă din nou contul', 'OneDrive session expired — add the account again')
          : r.error);
    }
    final j = r.json;
    _token = j['access_token'] as String;
    _expires = DateTime.now().add(Duration(seconds: ((j['expires_in'] as num?)?.toInt() ?? 3600) - 120));
    final rt = j['refresh_token'];
    if (rt is String && rt != conn.token) {
      conn.token = rt;
      store.save(notify: false);
    }
    return _token!;
  }

  Future<HttpResult> _req(String method, String url, {Object? json}) async {
    for (var i = 0; i < 2; i++) {
      final t = await _getToken(fresh: i > 0);
      final r = await Http.patiently(method, () => Http.send(method, Uri.parse(url), headers: {'Authorization': 'Bearer $t'}, json: json));
      if (r.status == 401 && i == 0) continue;
      if (!r.ok) throw RemoteException(r.error, status: r.status);
      return r;
    }
    throw RemoteException('OneDrive: 401');
  }

  /// "/me/drive/root" or "/me/drive/root:/a%20b/c:"
  String _item(String path) {
    final rel = relOf(path);
    if (rel.isEmpty) return '$_graph/me/drive/root';
    final enc = rel.split('/').where((s) => s.isNotEmpty).map(Uri.encodeComponent).join('/');
    return '$_graph/me/drive/root:/$enc:';
  }

  Entry _entry(String dir, Map f) {
    final name = f['name'] as String? ?? '?';
    final isDir = f['folder'] != null || f['package'] != null;
    return Entry(
      path: join(dir, name),
      name: name,
      isDir: isDir,
      size: isDir ? 0 : (f['size'] as num?)?.toInt() ?? 0,
      modified: DateTime.tryParse('${(f['fileSystemInfo'] as Map?)?['lastModifiedDateTime'] ?? f['lastModifiedDateTime']}')?.toLocal() ?? DateTime(1970),
      id: f['id'] as String?,
      mime: (f['file'] as Map?)?['mimeType'] as String?,
    );
  }

  static const _select = r'$select=id,name,size,folder,file,package,lastModifiedDateTime,fileSystemInfo';

  @override
  Future<List<Entry>> list(String path) async {
    final out = <Entry>[];
    final base = _item(path);
    String? url = '$base/children?\$top=999&$_select';
    while (url != null) {
      final r = await _req('GET', url);
      for (final f in (r.json['value'] as List?) ?? []) {
        out.add(_entry(path, f as Map));
      }
      url = r.json['@odata.nextLink'] as String?;
    }
    return out;
  }

  @override
  Future<Entry?> find(String dir, String name) async {
    try {
      final r = await _req('GET', '${_item(join(dir, name))}?$_select');
      return _entry(dir, r.json);
    } on RemoteException catch (e) {
      if (e.status == 404) return null;
      rethrow;
    }
  }

  Future<String> _idOf(Entry e) async {
    if (e.id != null) return e.id!;
    final r = await _req('GET', '${_item(e.path)}?\$select=id');
    return r.json['id'] as String;
  }

  @override
  Future<String> mkdir(String dir, String name) async {
    await _req('POST', '${_item(dir)}/children', json: {
      'name': name,
      'folder': <String, dynamic>{},
      '@microsoft.graph.conflictBehavior': 'fail',
    });
    return join(dir, name);
  }

  @override
  Future<void> delete(Entry e) async {
    // OneDrive keeps deleted items in its recycle bin.
    await _req('DELETE', '$_graph/me/drive/items/${await _idOf(e)}');
  }

  @override
  Future<void> rename(Entry e, String newName) async {
    await _req('PATCH', '$_graph/me/drive/items/${await _idOf(e)}', json: {'name': newName});
  }

  @override
  Future<void> download(Entry e, String localPath, OnBytes onBytes, Cancelled cancelled) async {
    final id = await _idOf(e);
    for (var i = 0; i < 2; i++) {
      final t = await _getToken(fresh: i > 0);
      try {
        await Http.download(Uri.parse('$_graph/me/drive/items/$id/content'), {'Authorization': 'Bearer $t'}, localPath, onBytes, cancelled);
        return;
      } on RemoteException catch (err) {
        if (i == 0 && err.status == 401) continue;
        rethrow;
      }
    }
  }

  @override
  Future<void> upload(String localPath, String dir, String name, OnBytes onBytes, Cancelled cancelled) =>
      uploadTimed(localPath, dir, name, File(localPath).lastModifiedSync(), onBytes, cancelled);

  /// QuickXorHash is the one checksum every OneDrive (personal, work) keeps.
  @override
  List<String> get hashes => const ['quickxor'];
  @override
  bool get keepsTime => true;

  @override
  Future<String?> hash(Entry e, String algo) async {
    if (algo != 'quickxor') return null;
    final r = await _req('GET', '$_graph/me/drive/items/${await _idOf(e)}?\$select=id,file');
    final h = ((r.json['file'] as Map?)?['hashes'] as Map?)?['quickXorHash'];
    return h is String && h.isNotEmpty ? hexOf(base64Decode(h)) : null;
  }

  @override
  Future<void> uploadTimed(String localPath, String dir, String name, DateTime time, OnBytes onBytes, Cancelled cancelled) async {
    final f = File(localPath);
    final size = await f.length();
    final target = _item(join(dir, name));
    if (size == 0) {
      final t = await _getToken();
      final r = await Http.send('PUT', Uri.parse('$target/content'), headers: {'Authorization': 'Bearer $t'}, bytes: const []);
      if (!r.ok) throw RemoteException(r.error, status: r.status);
      return;
    }
    final s = await _req('POST', '$target/createUploadSession', json: {
      'item': {
        '@microsoft.graph.conflictBehavior': 'replace',
        'fileSystemInfo': {'lastModifiedDateTime': '${time.toUtc().toIso8601String().split('.').first}Z'},
      },
    });
    final url = s.json['uploadUrl'] as String?;
    if (url == null) throw RemoteException('OneDrive: upload session');
    // Chunks must be multiples of 320 KiB; 10 MiB = 32 × 320 KiB.
    const chunk = 10 * 1024 * 1024;
    final raf = await f.open();
    try {
      var start = 0;
      while (start < size) {
        final len = min(chunk, size - start);
        final r = await Http.putFileRange('PUT', Uri.parse(url), {'Content-Range': 'bytes $start-${start + len - 1}/$size'}, raf, start, len,
            onBytes, cancelled);
        if (!r.ok) {
          // Tell the service to drop the half-done upload.
          unawaited(Http.send('DELETE', Uri.parse(url)).then((_) {}, onError: (_) {}));
          throw RemoteException(r.error, status: r.status);
        }
        start += len;
      }
    } on JobCancelled {
      unawaited(Http.send('DELETE', Uri.parse(url)).then((_) {}, onError: (_) {}));
      rethrow;
    } finally {
      await raf.close();
    }
  }

  @override
  Future<(int, int)?> space() async {
    final r = await _req('GET', '$_graph/me/drive?\$select=quota');
    final q = r.json['quota'] as Map?;
    final total = (q?['total'] as num?)?.toInt();
    final free = (q?['remaining'] as num?)?.toInt();
    if (total == null || free == null) return null;
    return (total, free);
  }
}

String _rand(int n) {
  const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~';
  final r = Random.secure();
  return List.generate(n, (_) => chars[r.nextInt(chars.length)]).join();
}

/// Microsoft's codes in plain words (the code stays, for searching).
String _signInError(String e) {
  final code = RegExp(r'AADSTS\d+').firstMatch(e)?.group(0) ?? '';
  String? msg;
  if (const {'AADSTS65001', 'AADSTS90094', 'AADSTS90095', 'AADSTS900941', 'AADSTS900944'}.contains(code)) {
    msg = tr('Contul de firmă / școală cere aprobarea administratorului. Conturile Microsoft personale nu au nevoie de ea.',
        'This work / school account needs its administrator\'s approval. Personal Microsoft accounts don\'t.');
  } else if (code == 'AADSTS50011') {
    msg = tr('Adresa de întoarcere nu e trecută în înregistrarea Azure a aplicației.', 'The redirect address is missing from the app\'s Azure registration.');
  } else if (code == 'AADSTS50020' || code == 'AADSTS700016') {
    msg = tr('Înregistrarea Azure nu acceptă acest tip de cont.', 'The Azure registration doesn\'t accept this kind of account.');
  } else if (e.contains('access_denied')) {
    msg = tr('Accesul nu a fost acordat.', 'Access wasn\'t granted.');
  }
  return msg == null ? e : (code.isEmpty ? msg : '$msg ($code)');
}

/// Sign-in in the browser (OAuth code + PKCE); returns (account name, refresh token).
Future<(String, String)> connectOneDrive(String clientId) async {
  if (Platform.isWindows) return _connectWithCode(clientId);
  final verifier = _rand(64);
  final challenge = base64Url.encode(sha256.convert(ascii.encode(verifier)).bytes).replaceAll('=', '');
  final state = _rand(24);
  final url = Uri.parse('$_login/authorize').replace(queryParameters: {
    'client_id': clientId,
    'response_type': 'code',
    'redirect_uri': redirectUri,
    'response_mode': 'query',
    'scope': _scope,
    'code_challenge': challenge,
    'code_challenge_method': 'S256',
    'state': state,
    'prompt': 'select_account',
  });
  // The browser comes back through the app's own scheme.
  final back = Native.redirects.first.timeout(const Duration(minutes: 5));
  await Native.openUrl(url.toString());
  final q = Uri.parse(await back).queryParameters;
  if (q['error'] != null) throw RemoteException(_signInError(q['error_description'] ?? q['error']!));
  if (q['state'] != state || q['code'] == null) throw RemoteException(tr('Autentificare anulată', 'Sign-in cancelled'));
  final r = await Http.send('POST', Uri.parse('$_login/token'), form: {
    'client_id': clientId,
    'grant_type': 'authorization_code',
    'code': q['code']!,
    'redirect_uri': redirectUri,
    'code_verifier': verifier,
    'scope': _scope,
  });
  if (!r.ok) throw RemoteException(_signInError(r.error));
  return _signedIn(r.json);
}

/// The code to type on Microsoft's page while a Windows sign-in runs.
final deviceCode = ValueNotifier<(String code, String url)?>(null);

/// Windows: Microsoft's sign-in with a short code. Needs no redirect address
/// in the Azure registration, only "Allow public client flows".
Future<(String, String)> _connectWithCode(String clientId) async {
  final d = await Http.send('POST', Uri.parse('$_login/devicecode'), form: {'client_id': clientId, 'scope': _scope});
  if (!d.ok) throw RemoteException(_signInError(d.error));
  final url = d.json['verification_uri'] as String;
  var wait = (d.json['interval'] as num?)?.toInt() ?? 5;
  final end = DateTime.now().add(Duration(seconds: (d.json['expires_in'] as num?)?.toInt() ?? 900));
  final mine = deviceCode.value = (d.json['user_code'] as String, url);
  try {
    await Native.openUrl(url);
    while (DateTime.now().isBefore(end)) {
      await Future<void>.delayed(Duration(seconds: wait));
      if (deviceCode.value != mine) throw RemoteException(tr('Autentificare anulată', 'Sign-in cancelled'));
      final HttpResult r;
      try {
        r = await Http.send('POST', Uri.parse('$_login/token'), form: {
        'client_id': clientId,
        'grant_type': 'urn:ietf:params:oauth:grant-type:device_code',
        'device_code': d.json['device_code'] as String,
        });
      } on IOException {
        continue; // the network blinked: ask again
      } on TimeoutException {
        continue;
      }
      if (r.ok) return await _signedIn(r.json);
      switch (r.json['error']) {
        case 'authorization_pending':
          break;
        case 'slow_down':
          wait += 5;
        case 'authorization_declined':
          throw RemoteException(tr('Accesul nu a fost acordat.', 'Access wasn\'t granted.'));
        default:
          throw RemoteException(_signInError(r.error));
      }
    }
    throw RemoteException(tr('Codul a expirat; încearcă din nou', 'The code expired; try again'));
  } finally {
    if (deviceCode.value == mine) deviceCode.value = null;
  }
}

Future<(String, String)> _signedIn(Map<String, dynamic> j) async {
  final access = j['access_token'] as String;
  final refresh = j['refresh_token'] as String? ?? '';
  final me = await Http.send('GET', Uri.parse('$_graph/me/drive?\$select=owner,driveType'), headers: {'Authorization': 'Bearer $access'});
  if (!me.ok) throw RemoteException(_signInError(me.error));
  final owner = ((me.json['owner'] as Map?)?['user'] as Map?)?['displayName'] as String?;
  return (owner ?? 'OneDrive', refresh);
}
