import 'dart:convert';

/// Text encodings the viewer and editor understand. Windows-1250 is the old
/// Romanian / Central-European code page (many .txt and .ini files from
/// Windows still use it).
enum TextEnc { utf8, cp1250, latin1, utf16le, utf16be }

String encLabel(TextEnc e) => switch (e) {
      TextEnc.utf8 => 'UTF-8',
      TextEnc.cp1250 => 'Windows-1250',
      TextEnc.latin1 => 'ISO-8859-1',
      TextEnc.utf16le => 'UTF-16 LE',
      TextEnc.utf16be => 'UTF-16 BE',
    };

/// Bytes per character unit (where a line break byte can be found).
int encUnit(TextEnc e) => e == TextEnc.utf16le || e == TextEnc.utf16be ? 2 : 1;

const _cp1250 = <int>[
  0x20AC, 0xFFFD, 0x201A, 0xFFFD, 0x201E, 0x2026, 0x2020, 0x2021, 0xFFFD, 0x2030, 0x0160, 0x2039, 0x015A, 0x0164, 0x017D, 0x0179, //
  0xFFFD, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0xFFFD, 0x2122, 0x0161, 0x203A, 0x015B, 0x0165, 0x017E, 0x017A, //
  0x00A0, 0x02C7, 0x02D8, 0x0141, 0x00A4, 0x0104, 0x00A6, 0x00A7, 0x00A8, 0x00A9, 0x015E, 0x00AB, 0x00AC, 0x00AD, 0x00AE, 0x017B, //
  0x00B0, 0x00B1, 0x02DB, 0x0142, 0x00B4, 0x00B5, 0x00B6, 0x00B7, 0x00B8, 0x0105, 0x015F, 0x00BB, 0x013D, 0x02DD, 0x013E, 0x017C, //
  0x0154, 0x00C1, 0x00C2, 0x0102, 0x00C4, 0x0139, 0x0106, 0x00C7, 0x010C, 0x00C9, 0x0118, 0x00CB, 0x011A, 0x00CD, 0x00CE, 0x010E, //
  0x0110, 0x0143, 0x0147, 0x00D3, 0x00D4, 0x0150, 0x00D6, 0x00D7, 0x0158, 0x016E, 0x00DA, 0x0170, 0x00DC, 0x00DD, 0x0162, 0x00DF, //
  0x0155, 0x00E1, 0x00E2, 0x0103, 0x00E4, 0x013A, 0x0107, 0x00E7, 0x010D, 0x00E9, 0x0119, 0x00EB, 0x011B, 0x00ED, 0x00EE, 0x010F, //
  0x0111, 0x0144, 0x0148, 0x00F3, 0x00F4, 0x0151, 0x00F6, 0x00F7, 0x0159, 0x016F, 0x00FA, 0x0171, 0x00FC, 0x00FD, 0x0163, 0x02D9,
];

Map<int, int>? _cp1250Back;

String decodeBytes(List<int> b, TextEnc e) {
  switch (e) {
    case TextEnc.utf8:
      return utf8.decode(b, allowMalformed: true);
    case TextEnc.latin1:
      return latin1.decode(b);
    case TextEnc.cp1250:
      return String.fromCharCodes([for (final x in b) x < 0x80 ? x : _cp1250[x - 0x80]]);
    case TextEnc.utf16le:
    case TextEnc.utf16be:
      final be = e == TextEnc.utf16be;
      final units = <int>[];
      for (var i = 0; i + 1 < b.length; i += 2) {
        units.add(be ? (b[i] << 8) | b[i + 1] : b[i] | (b[i + 1] << 8));
      }
      return String.fromCharCodes(units);
  }
}

List<int> encodeText(String s, TextEnc e) {
  switch (e) {
    case TextEnc.utf8:
      return utf8.encode(s);
    case TextEnc.latin1:
      return [for (final c in s.runes) c < 256 ? c : 0x3F];
    case TextEnc.cp1250:
      final back = _cp1250Back ??= {for (var i = 0; i < 128; i++) _cp1250[i]: 0x80 + i};
      // ș ț (comma below) don't exist in 1250; its ş ţ look the same.
      return [
        for (var c in s.runes)
          c < 0x80 ? c : (back[c == 0x0219 ? 0x015F : c == 0x021B ? 0x0163 : c == 0x0218 ? 0x015E : c == 0x021A ? 0x0162 : c] ?? 0x3F)
      ];
    case TextEnc.utf16le:
    case TextEnc.utf16be:
      final out = <int>[];
      for (final u in s.codeUnits) {
        if (e == TextEnc.utf16be) {
          out..add(u >> 8)..add(u & 0xFF);
        } else {
          out..add(u & 0xFF)..add(u >> 8);
        }
      }
      return out;
  }
}

/// Guesses the encoding from the start of a file: (encoding, BOM length).
(TextEnc, int) sniffEncoding(List<int> head) {
  if (head.length >= 3 && head[0] == 0xEF && head[1] == 0xBB && head[2] == 0xBF) return (TextEnc.utf8, 3);
  if (head.length >= 2 && head[0] == 0xFF && head[1] == 0xFE) return (TextEnc.utf16le, 2);
  if (head.length >= 2 && head[0] == 0xFE && head[1] == 0xFF) return (TextEnc.utf16be, 2);
  // UTF-16 without BOM: every other byte zero in plain text.
  if (head.length >= 64) {
    var zEven = 0, zOdd = 0;
    final n = head.length > 4096 ? 4096 : head.length;
    for (var i = 0; i < n; i++) {
      if (head[i] == 0) i.isEven ? zEven++ : zOdd++;
    }
    if (zOdd > n * 0.4 && zEven < n * 0.05) return (TextEnc.utf16le, 0);
    if (zEven > n * 0.4 && zOdd < n * 0.05) return (TextEnc.utf16be, 0);
  }
  return (_validUtf8(head) ? TextEnc.utf8 : TextEnc.cp1250, 0);
}

bool _validUtf8(List<int> b) {
  var i = 0;
  while (i < b.length) {
    final c = b[i];
    if (c < 0x80) {
      i++;
      continue;
    }
    final n = c >= 0xF0 && c < 0xF8 ? 3 : c >= 0xE0 ? 2 : c >= 0xC2 && c < 0xE0 ? 1 : -1;
    if (n < 0) return false;
    if (i + n >= b.length) return true; // cut in the middle of the sample
    for (var k = 1; k <= n; k++) {
      if (b[i + k] & 0xC0 != 0x80) return false;
    }
    i += n + 1;
  }
  return true;
}

/// Binary content (executables, images, archives): shown in hex.
bool looksBinary(List<int> head) {
  if (head.isEmpty) return false;
  final (enc, _) = sniffEncoding(head);
  if (enc == TextEnc.utf16le || enc == TextEnc.utf16be) return false;
  var ctl = 0;
  final n = head.length > 8192 ? 8192 : head.length;
  for (var i = 0; i < n; i++) {
    final c = head[i];
    if (c == 0) return true;
    if (c < 9 || (c > 13 && c < 32 && c != 27)) ctl++;
  }
  return ctl > n * 0.1;
}
