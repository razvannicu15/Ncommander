// Windows side of the native bridge: drives, free space, opening files,
// the system accent colour. Only called when Platform.isWindows.
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'native.dart';

final _k32 = DynamicLibrary.open('kernel32.dll');

final _getLogicalDrives = _k32.lookupFunction<Uint32 Function(), int Function()>('GetLogicalDrives');
final _getDriveType = _k32.lookupFunction<Uint32 Function(Pointer<Utf16>), int Function(Pointer<Utf16>)>('GetDriveTypeW');
final _getVolumeInfo = _k32.lookupFunction<
    Int32 Function(Pointer<Utf16>, Pointer<Utf16>, Uint32, Pointer<Uint32>, Pointer<Uint32>, Pointer<Uint32>, Pointer<Utf16>, Uint32),
    int Function(Pointer<Utf16>, Pointer<Utf16>, int, Pointer<Uint32>, Pointer<Uint32>, Pointer<Uint32>, Pointer<Utf16>, int)>('GetVolumeInformationW');
final _getFreeSpace = _k32.lookupFunction<Int32 Function(Pointer<Utf16>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>),
    int Function(Pointer<Utf16>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>)>('GetDiskFreeSpaceExW');

final _getAttrs = _k32.lookupFunction<Uint32 Function(Pointer<Utf16>), int Function(Pointer<Utf16>)>('GetFileAttributesW');

/// Hidden or system file (AppData, desktop.ini, junctions like "Application Data").
bool winHidden(String path) {
  final p = winPath(path).toNativeUtf16();
  try {
    final a = _getAttrs(p);
    return a != 0xFFFFFFFF && a & 0x6 != 0;
  } finally {
    calloc.free(p);
  }
}

const _removable = 2, _fixed = 3, _remote = 4;

/// "C:/Users/x" -> "C:\Users\x" for Windows tools.
String winPath(String p) => p.replaceAll('/', r'\');

String driveOf(String path) => path.length >= 2 && path[1] == ':' ? '${path.substring(0, 2).toUpperCase()}/' : 'C:/';

List<Volume> winVolumes() {
  final out = <Volume>[];
  final mask = _getLogicalDrives();
  for (var i = 0; i < 26; i++) {
    if (mask & (1 << i) == 0) continue;
    final letter = String.fromCharCode(65 + i);
    final root = '$letter:\\'.toNativeUtf16();
    final name = calloc<Uint16>(261).cast<Utf16>();
    try {
      final type = _getDriveType(root);
      if (type != _removable && type != _fixed && type != _remote) continue;
      // Not ready (empty card reader): skip.
      if (_getVolumeInfo(root, name, 261, nullptr, nullptr, nullptr, nullptr, 0) == 0) continue;
      final (total, free) = winSpace('$letter:/');
      out.add(Volume(
        path: '$letter:/',
        label: name.toDartString(),
        removable: type == _removable,
        network: type == _remote,
        primary: letter == 'C',
        total: total,
        free: free,
      ));
    } finally {
      calloc.free(root);
      calloc.free(name);
    }
  }
  return out;
}

(int, int) winSpace(String path) {
  final root = winPath(driveOf(path)).toNativeUtf16();
  final avail = calloc<Uint64>(), total = calloc<Uint64>(), free = calloc<Uint64>();
  try {
    if (_getFreeSpace(root, avail, total, free) == 0) return (0, 0);
    return (total.value, avail.value);
  } finally {
    calloc.free(root);
    calloc.free(avail);
    calloc.free(total);
    calloc.free(free);
  }
}

/// Default app, or Windows' "Open with" chooser.
Future<bool> winOpen(String path, {bool chooser = false}) async {
  try {
    if (chooser) {
      await Process.start('rundll32.exe', ['shell32.dll,OpenAs_RunDLL', winPath(path)]);
    } else {
      await Process.start('explorer.exe', [winPath(path)]);
    }
    return true;
  } catch (_) {
    return false;
  }
}

Future<void> winOpenUrl(String url) async {
  try {
    await Process.start('rundll32.exe', ['url.dll,FileProtocolHandler', url]);
  } catch (_) {}
}

/// Windows accent colour (DWM, stored as ABGR).
Future<int?> winAccent() async {
  try {
    final r = await Process.run('reg', ['query', r'HKCU\Software\Microsoft\Windows\DWM', '/v', 'AccentColor']);
    final m = RegExp(r'0x([0-9a-fA-F]+)').firstMatch('${r.stdout}');
    if (m == null) return null;
    final abgr = int.parse(m.group(1)!, radix: 16);
    final b = (abgr >> 16) & 0xFF, g = (abgr >> 8) & 0xFF, r0 = abgr & 0xFF;
    return 0xFF000000 | (r0 << 16) | (g << 8) | b;
  } catch (_) {
    return null;
  }
}

/// The user's folders, for the Locations drawer.
String get winHome => (Platform.environment['USERPROFILE'] ?? 'C:/Users').replaceAll(r'\', '/');

/// Exact preview of Office files on Windows: Word / Excel / PowerPoint (or
/// LibreOffice) print them to a PDF once; the copy is reused until the file
/// changes. Null when neither is installed or the export fails.
Future<String?> officeToPdf(String path) async {
  try {
    final st = File(path).statSync();
    final dir = Directory('${Directory.systemTemp.path}\\ncommander_preview')..createSync(recursive: true);
    final key = '${path.hashCode.toUnsigned(32).toRadixString(36)}_${st.modified.millisecondsSinceEpoch}_${st.size}';
    final out = '${dir.path}\\$key.pdf';
    if (File(out).existsSync() && File(out).lengthSync() > 0) return out;
    final src = winPath(path);
    String q(String s) => s.replaceAll("'", "''");
    final ext = path.substring(path.lastIndexOf('.') + 1).toLowerCase();
    final script = switch (ext) {
      'doc' || 'docx' || 'docm' || 'rtf' || 'odt' || 'dot' || 'dotx' =>
        "\$a=New-Object -ComObject Word.Application;\$a.Visible=\$false;\$a.DisplayAlerts=0;\$d=\$a.Documents.Open('${q(src)}',\$false,\$true,\$false);\$d.ExportAsFixedFormat('${q(out)}',17);\$d.Close(0);\$a.Quit()",
      'xls' || 'xlsx' || 'xlsm' || 'ods' || 'csv' =>
        "\$a=New-Object -ComObject Excel.Application;\$a.Visible=\$false;\$a.DisplayAlerts=\$false;\$w=\$a.Workbooks.Open('${q(src)}',0,\$true);\$w.ExportAsFixedFormat(0,'${q(out)}');\$w.Close(\$false);\$a.Quit()",
      _ =>
        "\$a=New-Object -ComObject PowerPoint.Application;\$p=\$a.Presentations.Open('${q(src)}',\$true,\$false,\$false);\$p.SaveAs('${q(out)}',32);\$p.Close();\$a.Quit()",
    };
    final r = await Process.run('powershell', ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-Command', script])
        .timeout(const Duration(seconds: 90));
    if (r.exitCode == 0 && File(out).existsSync()) return out;
    // LibreOffice, if installed.
    for (final soffice in [r'C:\Program Files\LibreOffice\program\soffice.exe', r'C:\Program Files (x86)\LibreOffice\program\soffice.exe']) {
      if (!File(soffice).existsSync()) continue;
      final tmp = Directory('${dir.path}\\lo_$key')..createSync(recursive: true);
      await Process.run(soffice, ['--headless', '--convert-to', 'pdf', '--outdir', tmp.path, src]).timeout(const Duration(seconds: 90));
      final made = tmp.listSync().whereType<File>().where((f) => f.path.toLowerCase().endsWith('.pdf')).firstOrNull;
      if (made != null) {
        made.renameSync(out);
        return out;
      }
    }
  } catch (_) {}
  return null;
}

// ------------------------------------------------------------------ DPAPI

final class _Blob extends Struct {
  @Uint32()
  external int cbData;
  external Pointer<Uint8> pbData;
}

final _crypt32 = DynamicLibrary.open('crypt32.dll');
typedef _DpapiN = Int32 Function(Pointer<_Blob>, Pointer<Utf16>, Pointer<_Blob>, Pointer<Void>, Pointer<Void>, Uint32, Pointer<_Blob>);
typedef _DpapiD = int Function(Pointer<_Blob>, Pointer<Utf16>, Pointer<_Blob>, Pointer<Void>, Pointer<Void>, int, Pointer<_Blob>);
typedef _UnprotN = Int32 Function(Pointer<_Blob>, Pointer<Pointer<Utf16>>, Pointer<_Blob>, Pointer<Void>, Pointer<Void>, Uint32, Pointer<_Blob>);
typedef _UnprotD = int Function(Pointer<_Blob>, Pointer<Pointer<Utf16>>, Pointer<_Blob>, Pointer<Void>, Pointer<Void>, int, Pointer<_Blob>);
final _protect = _crypt32.lookupFunction<_DpapiN, _DpapiD>('CryptProtectData');
final _unprotect = _crypt32.lookupFunction<_UnprotN, _UnprotD>('CryptUnprotectData');
final _localFree = _k32.lookupFunction<Pointer<Void> Function(Pointer<Void>), Pointer<Void> Function(Pointer<Void>)>('LocalFree');

/// Windows DPAPI: data only this Windows user, on this PC, can decrypt.
Uint8List? dpapi(Uint8List data, {required bool protect}) {
  final input = calloc<_Blob>(), output = calloc<_Blob>();
  final buf = calloc<Uint8>(data.isEmpty ? 1 : data.length);
  try {
    buf.asTypedList(data.length).setAll(0, data);
    input.ref
      ..cbData = data.length
      ..pbData = buf;
    const uiForbidden = 0x1;
    final ok = protect
        ? _protect(input, nullptr, nullptr, nullptr, nullptr, uiForbidden, output)
        : _unprotect(input, nullptr, nullptr, nullptr, nullptr, uiForbidden, output);
    if (ok == 0) return null;
    final out = Uint8List.fromList(output.ref.pbData.asTypedList(output.ref.cbData));
    _localFree(output.ref.pbData.cast());
    return out;
  } finally {
    calloc.free(buf);
    calloc.free(input);
    calloc.free(output);
  }
}

/// SHFILEOPSTRUCTW (64-bit layout).
final class _FileOp extends Struct {
  external Pointer<Void> hwnd;
  @Uint32()
  external int wFunc;
  external Pointer<Utf16> pFrom;
  external Pointer<Utf16> pTo;
  @Uint16()
  external int fFlags;
  @Int32()
  external int fAnyOperationsAborted;
  external Pointer<Void> hNameMappings;
  external Pointer<Utf16> lpszProgressTitle;
}

final _shell32 = DynamicLibrary.open('shell32.dll');
final _fileOp = _shell32.lookupFunction<Int32 Function(Pointer<_FileOp>), int Function(Pointer<_FileOp>)>('SHFileOperationW');

/// Moves files and folders to the Recycle Bin. Windows itself asks when an
/// item doesn't fit there and would be lost. Returns 0 when it went well;
/// callers check what is still on disk.
int winRecycle(List<String> paths) {
  if (paths.isEmpty) return 0;
  // Double-zero-terminated list of full paths.
  final units = <int>[
    for (final p in paths) ...[...winPath(p).codeUnits, 0],
    0,
  ];
  final from = calloc<Uint16>(units.length);
  final op = calloc<_FileOp>();
  try {
    from.asTypedList(units.length).setAll(0, units);
    const foDelete = 3;
    const allowUndo = 0x40, noConfirm = 0x10, silent = 0x4, noErrorUi = 0x400, wantNukeWarning = 0x4000;
    op.ref
      ..wFunc = foDelete
      ..pFrom = from.cast()
      ..fFlags = allowUndo | noConfirm | silent | noErrorUi | wantNukeWarning;
    return _fileOp(op);
  } finally {
    calloc.free(from);
    calloc.free(op);
  }
}

/// Only fixed disks have a Recycle Bin (USB sticks and network drives delete for good).
bool winHasBin(String path) {
  if (!Platform.isWindows || path.length < 2 || path[1] != ':') return false;
  final root = '${path.substring(0, 2)}\\'.toNativeUtf16();
  try {
    return _getDriveType(root) == 3; // DRIVE_FIXED
  } finally {
    calloc.free(root);
  }
}

final _user32 = DynamicLibrary.open('user32.dll');
final _findWindowEx = _user32.lookupFunction<IntPtr Function(IntPtr, IntPtr, Pointer<Utf16>, Pointer<Utf16>),
    int Function(int, int, Pointer<Utf16>, Pointer<Utf16>)>('FindWindowExW');
final _windowPid = _user32.lookupFunction<Uint32 Function(IntPtr, Pointer<Uint32>), int Function(int, Pointer<Uint32>)>('GetWindowThreadProcessId');
final _dwmSet = DynamicLibrary.open('dwmapi.dll')
    .lookupFunction<Int32 Function(IntPtr, Uint32, Pointer<Uint32>, Uint32), int Function(int, int, Pointer<Uint32>, int)>('DwmSetWindowAttribute');

int? _caption;

/// Paints the window's title bar in the app's colour ([rgb]), so the menu
/// continues it. Windows 10 ignores the colour and keeps light / dark.
void winCaption(int rgb, {required bool dark}) {
  if (!Platform.isWindows || _caption == rgb) return;
  _caption = rgb;
  final cls = 'FLUTTER_RUNNER_WIN32_WINDOW'.toNativeUtf16();
  final v = calloc<Uint32>();
  try {
    var h = 0;
    while ((h = _findWindowEx(0, h, cls, nullptr)) != 0) {
      _windowPid(h, v);
      if (v.value != pid) continue;
      v.value = dark ? 1 : 0;
      _dwmSet(h, 20, v, 4);
      v.value = (rgb & 0xFF) << 16 | (rgb & 0xFF00) | (rgb >> 16 & 0xFF);
      _dwmSet(h, 35, v, 4);
    }
  } finally {
    calloc.free(v);
    calloc.free(cls);
  }
}

// ------------------------------------------------- pictures from Windows

/// Raw picture: 32-bit BGRA, premultiplied.
typedef RawPicture = ({int w, int h, Uint8List bgra});

final _ole32 = DynamicLibrary.open('ole32.dll');
final _gdi32 = DynamicLibrary.open('gdi32.dll');
final _coInit = _ole32.lookupFunction<Int32 Function(Pointer<Void>, Uint32), int Function(Pointer<Void>, int)>('CoInitializeEx');
final _coUninit = _ole32.lookupFunction<Void Function(), void Function()>('CoUninitialize');
final _createItem = _shell32.lookupFunction<Int32 Function(Pointer<Utf16>, Pointer<Void>, Pointer<Uint8>, Pointer<Pointer<Void>>),
    int Function(Pointer<Utf16>, Pointer<Void>, Pointer<Uint8>, Pointer<Pointer<Void>>)>('SHCreateItemFromParsingName');
final _getObject = _gdi32.lookupFunction<Int32 Function(IntPtr, Int32, Pointer<Uint8>), int Function(int, int, Pointer<Uint8>)>('GetObjectW');
final _getDIBits = _gdi32.lookupFunction<Int32 Function(IntPtr, IntPtr, Uint32, Uint32, Pointer<Uint8>, Pointer<Int32>, Uint32),
    int Function(int, int, int, int, Pointer<Uint8>, Pointer<Int32>, int)>('GetDIBits');
final _deleteObject = _gdi32.lookupFunction<Int32 Function(IntPtr), int Function(int)>('DeleteObject');
final _getDC = _user32.lookupFunction<IntPtr Function(IntPtr), int Function(int)>('GetDC');
final _releaseDC = _user32.lookupFunction<Int32 Function(IntPtr, IntPtr), int Function(int, int)>('ReleaseDC');

/// IShellItemImageFactory {bcc18b79-ba16-442f-80c4-8a59c30c463b}
const _iidFactory = [0x79, 0x8b, 0xc1, 0xbc, 0x16, 0xba, 0x2f, 0x44, 0x80, 0xc4, 0x8a, 0x59, 0xc3, 0x0c, 0x46, 0x3b];

/// The picture Explorer shows for a file, at most [px] wide / tall: from
/// Windows' own thumbnail cache when it has it, otherwise made by whatever is
/// installed for that type (photos, RAW, HEIC, video, Office, CorelDRAW…).
/// Null when Windows has no preview for it.
Future<RawPicture?> winPicture(String path, int px) => Isolate.run(() => winPictureSync(path, px));

RawPicture? winPictureSync(String path, int px) {
  // Everything in one go: an isolate may change threads between events.
  final hr = _coInit(nullptr, 2);
  final name = winPath(path).toNativeUtf16();
  final iid = calloc<Uint8>(16), out = calloc<Pointer<Void>>(), bmp = calloc<IntPtr>();
  try {
    for (var i = 0; i < 16; i++) {
      iid[i] = _iidFactory[i];
    }
    if (_createItem(name, nullptr, iid, out) != 0) return null;
    final obj = out.value;
    final vt = obj.cast<Pointer<Pointer<NativeFunction<Void Function()>>>>().value;
    final getImage = vt[3].cast<NativeFunction<Int32 Function(Pointer<Void>, Int64, Int32, Pointer<IntPtr>)>>().asFunction<int Function(Pointer<Void>, int, int, Pointer<IntPtr>)>();
    final release = vt[2].cast<NativeFunction<Uint32 Function(Pointer<Void>)>>().asFunction<int Function(Pointer<Void>)>();
    // 8 = only real previews, never the type's icon. SIZE travels in one register.
    final r = getImage(obj, px << 32 | px, 8, bmp);
    release(obj);
    if (r != 0 || bmp.value == 0) return null;
    return _pixels(bmp.value);
  } finally {
    calloc
      ..free(iid)
      ..free(out)
      ..free(bmp)
      ..free(name);
    if (hr >= 0) _coUninit();
  }
}

RawPicture? _pixels(int bitmap) {
  final info = calloc<Uint8>(32);
  final head = calloc<Int32>(16);
  Pointer<Uint8> bits = nullptr;
  final dc = _getDC(0);
  try {
    if (_getObject(bitmap, 32, info) == 0) return null;
    final w = info.cast<Int32>()[1], h = info.cast<Int32>()[2].abs();
    if (w <= 0 || h <= 0) return null;
    head[0] = 40;
    head[1] = w;
    head[2] = -h; // first row on top
    head[3] = 32 << 16 | 1;
    bits = malloc<Uint8>(w * h * 4);
    if (_getDIBits(dc, bitmap, 0, h, bits, head, 0) == 0) return null;
    final px = Uint8List.fromList(bits.asTypedList(w * h * 4));
    // Pictures without transparency come with an empty alpha channel.
    var clear = true;
    for (var i = 3; i < px.length; i += 4) {
      if (px[i] != 0) {
        clear = false;
        break;
      }
    }
    if (clear) {
      for (var i = 3; i < px.length; i += 4) {
        px[i] = 255;
      }
    }
    return (w: w, h: h, bgra: px);
  } finally {
    _releaseDC(0, dc);
    _deleteObject(bitmap);
    if (bits != nullptr) malloc.free(bits);
    calloc
      ..free(info)
      ..free(head);
  }
}

/// WMF / EMF drawings, drawn by Windows' GDI+ on white.
Future<RawPicture?> winMetafile(String path, int px) => Isolate.run(() => winMetafileSync(path, px));

RawPicture? winMetafileSync(String path, int px) {
  final g = DynamicLibrary.open('gdiplus.dll');
  final start = g.lookupFunction<Int32 Function(Pointer<IntPtr>, Pointer<Uint32>, Pointer<Void>), int Function(Pointer<IntPtr>, Pointer<Uint32>, Pointer<Void>)>('GdiplusStartup');
  final stop = g.lookupFunction<Void Function(IntPtr), void Function(int)>('GdiplusShutdown');
  final load = g.lookupFunction<Int32 Function(Pointer<Utf16>, Pointer<IntPtr>), int Function(Pointer<Utf16>, Pointer<IntPtr>)>('GdipLoadImageFromFile');
  final dim = g.lookupFunction<Int32 Function(IntPtr, Pointer<Float>, Pointer<Float>), int Function(int, Pointer<Float>, Pointer<Float>)>('GdipGetImageDimension');
  final scan = g.lookupFunction<Int32 Function(Int32, Int32, Int32, Int32, Pointer<Uint8>, Pointer<IntPtr>), int Function(int, int, int, int, Pointer<Uint8>, Pointer<IntPtr>)>('GdipCreateBitmapFromScan0');
  final ctx = g.lookupFunction<Int32 Function(IntPtr, Pointer<IntPtr>), int Function(int, Pointer<IntPtr>)>('GdipGetImageGraphicsContext');
  final clear = g.lookupFunction<Int32 Function(IntPtr, Uint32), int Function(int, int)>('GdipGraphicsClear');
  final smooth = g.lookupFunction<Int32 Function(IntPtr, Int32), int Function(int, int)>('GdipSetSmoothingMode');
  final draw = g.lookupFunction<Int32 Function(IntPtr, IntPtr, Int32, Int32, Int32, Int32), int Function(int, int, int, int, int, int)>('GdipDrawImageRectI');
  final drop = g.lookupFunction<Int32 Function(IntPtr), int Function(int)>('GdipDisposeImage');
  final dropG = g.lookupFunction<Int32 Function(IntPtr), int Function(int)>('GdipDeleteGraphics');
  final token = calloc<IntPtr>(), input = calloc<Uint32>(8), p = calloc<IntPtr>(), size = calloc<Float>(2);
  final name = winPath(path).toNativeUtf16();
  Pointer<Uint8> bits = nullptr;
  input[0] = 1;
  if (start(token, input, nullptr) != 0) return null;
  try {
    if (load(name, p) != 0) return null;
    final img = p.value;
    dim(img, size, size + 1);
    final iw = size[0], ih = size[1];
    if (!(iw > 0 && ih > 0)) return null;
    final k = px / (iw > ih ? iw : ih);
    final w = (iw * k).round().clamp(1, px), h = (ih * k).round().clamp(1, px);
    bits = calloc<Uint8>(w * h * 4);
    if (scan(w, h, w * 4, 0xE200B, bits, p) != 0) return null;
    final bmp = p.value;
    ctx(bmp, p);
    final gr = p.value;
    clear(gr, 0xFFFFFFFF);
    smooth(gr, 4);
    final ok = draw(gr, img, 0, 0, w, h) == 0;
    dropG(gr);
    drop(img);
    final out = ok ? Uint8List.fromList(bits.asTypedList(w * h * 4)) : null;
    drop(bmp);
    return out == null ? null : (w: w, h: h, bgra: out);
  } finally {
    stop(token.value);
    if (bits != nullptr) calloc.free(bits);
    calloc
      ..free(token)
      ..free(input)
      ..free(p)
      ..free(size)
      ..free(name);
  }
}

// ------------------------------------------------------- program folder

/// The folder Ncommander.exe is in ("/" separated).
final String programDir = File(Platform.resolvedExecutable).parent.path.replaceAll(r'\', '/');

bool folderWritable(String dir) {
  final f = File('$dir/.nc_${DateTime.now().microsecondsSinceEpoch}');
  try {
    f.writeAsBytesSync(const []);
    f.deleteSync();
    return true;
  } catch (_) {
    return false;
  }
}

/// Waits until the process [id] has ended, at most [ms].
void winWaitExit(int id, int ms) {
  if (id == 0) return;
  final open = _k32.lookupFunction<IntPtr Function(Uint32, Int32, Uint32), int Function(int, int, int)>('OpenProcess');
  final wait = _k32.lookupFunction<Uint32 Function(IntPtr, Uint32), int Function(int, int)>('WaitForSingleObject');
  final close = _k32.lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');
  final h = open(0x00100000, 0, id); // SYNCHRONIZE
  if (h == 0) return;
  wait(h, ms);
  close(h);
}

/// Whether the process [id] is still running.
bool winRunning(int id) {
  final open = _k32.lookupFunction<IntPtr Function(Uint32, Int32, Uint32), int Function(int, int, int)>('OpenProcess');
  final wait = _k32.lookupFunction<Uint32 Function(IntPtr, Uint32), int Function(int, int)>('WaitForSingleObject');
  final close = _k32.lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');
  final h = open(0x00100000, 0, id);
  if (h == 0) return false;
  final r = wait(h, 0);
  close(h);
  return r == 0x102; // WAIT_TIMEOUT
}
