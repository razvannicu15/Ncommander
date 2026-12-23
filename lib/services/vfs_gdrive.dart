import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../core/i18n.dart';
import '../models/entry.dart';
import 'fs.dart';
import 'http.dart';
import 'native.dart';
import 'oauth_desktop.dart';
import 'vfs.dart';

const _folder = 'application/vnd.google-apps.folder';
const _api = 'https://www.googleapis.com/drive/v3';
const _upload = 'https://www.googleapis.com/upload/drive/v3';

/// Google Docs/Sheets/Slides have no bytes of their own: exported on download.
const _exports = {
  'application/vnd.google-apps.document': ('application/vnd.openxmlformats-officedocument.wordprocessingml.document', 'docx'),
  'application/vnd.google-apps.spreadsheet': ('application/vnd.openxmlformats-officedocument.spreadsheetml.sheet', 'xlsx'),
  'application/vnd.google-apps.presentation': ('application/vnd.openxmlformats-officedocument.presentationml.presentation', 'pptx'),
  'application/vnd.google-apps.drawing': ('image/png', 'png'),
};

/// Google Drive ("My Drive") as a remote location. Drive works with IDs, so
/// paths seen while browsing are mapped to IDs here.
class GDriveVfs extends Vfs {
  GDriveVfs(super.conn);

  String? _token;
  final _ids = <String, String>{};

  /// Names may contain "/", which would break paths.
  static String seg(String name) => name.replaceAll('/', '∕');
  static String unseg(String s) => s.replaceAll('∕', '/');

  Future<String> _getToken({bool fresh = false}) async {
    if (Platform.isWindows) return _desktopToken(fresh);
    if (fresh && _token != null) {
      await Native.googleClearToken(_token!);
      _token = null;
    }
    _token ??= await Native.googleToken(conn.account, interactive: false) ??
        await Native.googleToken(conn.account, interactive: true);
    if (_token == null) throw RemoteException(tr('Autentificare Google anulată', 'Google sign-in cancelled'));
    return _token!;
  }

  DateTime _expires = DateTime(0);

  /// Windows: access token from the refresh token saved at sign-in.
  Future<String> _desktopToken(bool fresh) async {
    if (!fresh && _token != null && DateTime.now().isBefore(_expires)) return _token!;
    final r = await Http.send('POST', Uri.parse('https://oauth2.googleapis.com/token'), form: {
      'client_id': googleDesktopId,
      'client_secret': googleDesktopSecret,
      'grant_type': 'refresh_token',
      'refresh_token': conn.token,
    });
    if (!r.ok) {
      throw RemoteException(r.status == 400
          ? tr('Sesiunea Google a expirat: adaugă din nou contul', 'Google session expired: add the account again')
          : r.error);
    }
    _token = r.json['access_token'] as String;
    _expires = DateTime.now().add(Duration(seconds: ((r.json['expires_in'] as num?)?.toInt() ?? 3600) - 120));
    return _token!;
  }

  /// Runs a request with the token, refreshing it once on 401.
  Future<HttpResult> _req(String method, String url, {Object? json, Map<String, String> headers = const {}}) async {
    for (var i = 0; i < 2; i++) {
      final t = await _getToken(fresh: i > 0);
      final r = await Http.patiently(method, () => Http.send(method, Uri.parse(url), headers: {'Authorization': 'Bearer $t', ...headers}, json: json));
      if (r.status == 401 && i == 0) continue;
      if (!r.ok) throw RemoteException(r.error, status: r.status);
      return r;
    }
    throw RemoteException('Google: 401');
  }

  static String _q(String s) => s.replaceAll('\\', '\\\\').replaceAll("'", "\\'");

  Future<String> _idOf(String path) async {
    if (path == root) return 'root';
    final hit = _ids[path];
    if (hit != null) return hit;
    final pid = await _idOf(parentOf(path));
    final name = unseg(nameOf(path));
    final q = "name='${_q(name)}' and '$pid' in parents and trashed=false";
    final r = await _req('GET', '$_api/files?q=${Uri.encodeQueryComponent(q)}&fields=files(id,mimeType)&pageSize=10');
    final files = (r.json['files'] as List?) ?? [];
    if (files.isEmpty) throw RemoteException(tr('Nu există: $name', 'Not found: $name'));
    return _ids[path] = (files.first as Map)['id'] as String;
  }

  Entry _entry(String dir, Map f) {
    final mime = f['mimeType'] as String? ?? '';
    final name = f['name'] as String? ?? '?';
    final p = join(dir, seg(name));
    final id = f['id'] as String;
    _ids[p] = id;
    final isDir = mime == _folder;
    return Entry(
      path: p,
      name: seg(name),
      isDir: isDir,
      size: int.tryParse('${f['size'] ?? 0}') ?? 0,
      modified: DateTime.tryParse('${f['modifiedTime']}')?.toLocal() ?? DateTime(1970),
      id: id,
      mime: mime,
    );
  }

  @override
  Future<List<Entry>> list(String path) async {
    final id = await _idOf(path);
    final q = "'$id' in parents and trashed=false";
    final out = <Entry>[];
    String? page;
    do {
      final r = await _req('GET',
          '$_api/files?q=${Uri.encodeQueryComponent(q)}&pageSize=1000&fields=nextPageToken,files(id,name,mimeType,size,modifiedTime)${page == null ? '' : '&pageToken=$page'}');
      for (final f in (r.json['files'] as List?) ?? []) {
        final m = f as Map;
        if (m['mimeType'] == 'application/vnd.google-apps.shortcut') continue;
        out.add(_entry(path, m));
      }
      page = r.json['nextPageToken'] as String?;
    } while (page != null);
    return out;
  }

  @override
  Future<Entry?> find(String dir, String name) async {
    final pid = await _idOf(dir);
    final q = "name='${_q(unseg(name))}' and '$pid' in parents and trashed=false";
    final r = await _req('GET', '$_api/files?q=${Uri.encodeQueryComponent(q)}&fields=files(id,name,mimeType,size,modifiedTime)&pageSize=10');
    final files = (r.json['files'] as List?) ?? [];
    if (files.isEmpty) return null;
    return _entry(dir, files.first as Map);
  }

  @override
  Future<String> mkdir(String dir, String name) async {
    final pid = await _idOf(dir);
    final r = await _req('POST', '$_api/files?fields=id', json: {
      'name': unseg(name),
      'mimeType': _folder,
      'parents': [pid],
    });
    final p = join(dir, seg(name));
    _ids[p] = r.json['id'] as String;
    return p;
  }

  @override
  Future<void> delete(Entry e) async {
    final id = e.id ?? await _idOf(e.path);
    // To the Drive bin, recoverable for 30 days.
    await _req('PATCH', '$_api/files/$id', json: {'trashed': true});
    _ids.removeWhere((k, _) => isInside(k, e.path));
  }

  @override
  Future<void> rename(Entry e, String newName) async {
    final id = e.id ?? await _idOf(e.path);
    await _req('PATCH', '$_api/files/$id', json: {'name': unseg(newName)});
    _ids.removeWhere((k, _) => isInside(k, e.path));
  }

  @override
  String localName(Entry e) {
    final ex = _exports[e.mime];
    if (ex != null) return '${unseg(e.name)}.${ex.$2}';
    if ((e.mime ?? '').startsWith('application/vnd.google-apps.')) return '${unseg(e.name)}.pdf';
    return unseg(e.name);
  }

  @override
  Future<void> download(Entry e, String localPath, OnBytes onBytes, Cancelled cancelled) async {
    final id = e.id ?? await _idOf(e.path);
    final mime = e.mime ?? '';
    String url;
    if (mime.startsWith('application/vnd.google-apps.')) {
      final to = _exports[mime]?.$1 ?? 'application/pdf';
      url = '$_api/files/$id/export?mimeType=${Uri.encodeQueryComponent(to)}';
    } else {
      url = '$_api/files/$id?alt=media';
    }
    for (var i = 0; i < 2; i++) {
      final t = await _getToken(fresh: i > 0);
      try {
        await Http.download(Uri.parse(url), {'Authorization': 'Bearer $t'}, localPath, onBytes, cancelled);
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

  /// Drive stores checksums for every uploaded file, and the original date.
  @override
  List<String> get hashes => const ['sha256', 'sha1', 'md5'];
  @override
  bool get keepsTime => true;

  @override
  Future<String?> hash(Entry e, String algo) async {
    final field = switch (algo) { 'sha256' => 'sha256Checksum', 'sha1' => 'sha1Checksum', _ => 'md5Checksum' };
    final id = e.id ?? await _idOf(e.path);
    final r = await _req('GET', '$_api/files/$id?fields=$field');
    return (r.json[field] as String?)?.toLowerCase();
  }

  @override
  Future<void> uploadTimed(String localPath, String dir, String name, DateTime time, OnBytes onBytes, Cancelled cancelled) async {
    final pid = await _idOf(dir);
    final existing = await find(dir, name);
    final f = File(localPath);
    final size = await f.length();
    // Resumable session: one PUT with the whole file, streamed from disk.
    final HttpResult start;
    if (existing != null && !existing.isDir) {
      start = await _req('PATCH', '$_upload/files/${existing.id}?uploadType=resumable&fields=id,size,md5Checksum',
          json: {'modifiedTime': time.toUtc().toIso8601String()}, headers: {'X-Upload-Content-Length': '$size'});
    } else {
      start = await _req('POST', '$_upload/files?uploadType=resumable&fields=id,size,md5Checksum', json: {
        'name': unseg(name),
        'modifiedTime': time.toUtc().toIso8601String(),
        'parents': [pid],
      }, headers: {
        'X-Upload-Content-Length': '$size'
      });
    }
    final session = start.headers.value(HttpHeaders.locationHeader);
    if (session == null) throw RemoteException('Google: upload session');
    final raf = await f.open();
    try {
      final r = await Http.putFileRange('PUT', Uri.parse(session), {'Content-Type': 'application/octet-stream'}, raf, 0, size, onBytes, cancelled);
      if (!r.ok) throw RemoteException(r.error, status: r.status);
      final id = r.json['id'];
      if (id is String) _ids[join(dir, seg(name))] = id;
      // What Drive stored must be what was sent.
      final md5 = r.json['md5Checksum'];
      if (md5 is String && md5.toLowerCase() != await localHash(localPath, 'md5')) {
        throw RemoteException(tr('Fișierul a ajuns diferit pe Google Drive; încearcă din nou', 'The file arrived different on Google Drive; try again'), status: 503);
      }
    } finally {
      await raf.close();
    }
  }

  @override
  Future<(int, int)?> space() async {
    final r = await _req('GET', '$_api/about?fields=storageQuota(limit,usage)');
    final q = r.json['storageQuota'] as Map?;
    final limit = int.tryParse('${q?['limit'] ?? ''}');
    final usage = int.tryParse('${q?['usage'] ?? ''}') ?? 0;
    if (limit == null) return null;
    return (limit, limit - usage);
  }
}

/// Google OAuth client of type "Desktop app" (Windows build). Google treats
/// the secret of installed apps as public; it can't be kept secret anyway.
/// Both come from the repository secrets at build time (--dart-define).
const googleDesktopId = String.fromEnvironment('GOOGLE_DESKTOP_ID');
const googleDesktopSecret = String.fromEnvironment('GOOGLE_DESKTOP_SECRET');

/// Signs in to Google Drive; returns (e-mail, refresh token). On the phone the
/// account comes from Android (no token kept); on Windows from the browser.
Future<(String, String)> connectGoogle({Set<String> existing = const {}}) async {
  if (Platform.isWindows) return _connectDesktop(existing);
  final picked = await Native.googlePickAccount();
  if (picked == null) throw RemoteException(tr('Autentificare Google anulată', 'Google sign-in cancelled'));
  if (existing.contains(picked.toLowerCase())) {
    throw RemoteException(tr('Contul $picked e deja adăugat', '$picked is already added'));
  }
  final token = await Native.googleToken(picked, interactive: true);
  if (token == null) throw RemoteException(tr('Autentificare Google anulată', 'Google sign-in cancelled'));
  final r = await Http.send('GET', Uri.parse('$_api/about?fields=user(emailAddress,displayName)'), headers: {'Authorization': 'Bearer $token'});
  if (!r.ok) throw RemoteException(r.error);
  final u = r.json['user'] as Map?;
  return ((u?['emailAddress'] as String?) ?? (u?['displayName'] as String?) ?? 'Google', '');
}

String get _noDrive => tr('Bifează accesul la Google Drive în pagina Google, apoi încearcă din nou.', 'Tick Google Drive access on the Google page, then try again.');

String _rand(int n) {
  const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~';
  final r = Random.secure();
  return List.generate(n, (_) => chars[r.nextInt(chars.length)]).join();
}

Future<(String, String)> _connectDesktop(Set<String> existing) async {
  if (googleDesktopId.isEmpty) {
    throw RemoteException(tr('Google Drive pe Windows nu e configurat încă', 'Google Drive on Windows isn\'t set up yet'));
  }
  final verifier = _rand(64);
  final challenge = base64Url.encode(sha256.convert(ascii.encode(verifier)).bytes).replaceAll('=', '');
  final state = _rand(24);
  final q = await loopbackSignIn((redirect) => Uri.parse('https://accounts.google.com/o/oauth2/v2/auth').replace(queryParameters: {
        'client_id': googleDesktopId,
        'redirect_uri': redirect,
        'response_type': 'code',
        'scope': 'https://www.googleapis.com/auth/drive email',
        'code_challenge': challenge,
        'code_challenge_method': 'S256',
        'state': state,
        'access_type': 'offline',
        'prompt': 'select_account consent',
      }));
  if (q['error'] == 'access_denied') {
    throw RemoteException(tr('Google nu a permis accesul. Dacă aplicația e încă în modul Testing, contul trebuie adăugat la Test users.',
        'Google refused access. While the app is in Testing mode, the account must be listed under Test users.'));
  }
  if (q['error'] != null) throw RemoteException(q['error']!);
  if (q['state'] != state || q['code'] == null) throw RemoteException(tr('Autentificare Google anulată', 'Google sign-in cancelled'));
  final r = await Http.send('POST', Uri.parse('https://oauth2.googleapis.com/token'), form: {
    'client_id': googleDesktopId,
    'client_secret': googleDesktopSecret,
    'code': q['code']!,
    'code_verifier': verifier,
    'grant_type': 'authorization_code',
    'redirect_uri': q['redirect']!,
  });
  if (!r.ok) throw RemoteException(r.error);
  // Google shows a tick box for Drive access; without it nothing would work.
  if (!'${r.json['scope']}'.contains('auth/drive')) throw RemoteException(_noDrive);
  final access = r.json['access_token'] as String;
  final refresh = r.json['refresh_token'] as String? ?? '';
  final me = await Http.send('GET', Uri.parse('$_api/about?fields=user(emailAddress,displayName)'), headers: {'Authorization': 'Bearer $access'});
  if (!me.ok) throw RemoteException(me.error);
  if (refresh.isEmpty) throw RemoteException(tr('Google nu a trimis o sesiune de durată; încearcă din nou', 'Google sent no lasting session; try again'));
  final u = me.json['user'] as Map?;
  final email = (u?['emailAddress'] as String?) ?? (u?['displayName'] as String?) ?? 'Google';
  if (existing.contains(email.toLowerCase())) throw RemoteException(tr('Contul $email e deja adăugat', '$email is already added'));
  return (email, refresh);
}
