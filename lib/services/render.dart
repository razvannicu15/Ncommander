import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'zip.dart';

/// Previews drawn by the app itself, no other program needed: Photoshop,
/// STL models, DXF drawings, and the picture saved inside CorelDRAW, 3MF,
/// OpenDocument and similar files. All of these run in an isolate.

/// Pixels as RGBA, with the size of the original.
typedef Rendered = ({int w, int h, int fullW, int fullH, Uint8List rgba});

// ------------------------------------------------------------- Photoshop

/// The flattened picture Photoshop keeps in every PSD / PSB, read at a
/// reduced size when the original is larger than [box].
Rendered? renderPsd(String path, int box) {
  final f = File(path).openSync();
  try {
    ByteData rd(int n) => ByteData.sublistView(f.readSync(n));
    final h = rd(26);
    if (h.lengthInBytes < 26 || h.getUint32(0) != 0x38425053) return null;
    final big = h.getUint16(4) == 2;
    final ch = h.getUint16(12), height = h.getUint32(14), width = h.getUint32(18), depth = h.getUint16(22), mode = h.getUint16(24);
    if ((depth != 8 && depth != 16) || !(mode == 1 || mode == 3 || mode == 4) || width == 0 || height == 0) return null;
    void skip(int n) => f.setPositionSync(f.positionSync() + n);
    skip(rd(4).getUint32(0)); // palette
    skip(rd(4).getUint32(0)); // resources
    skip(big ? rd(8).getUint64(0) : rd(4).getUint32(0)); // layers
    final comp = rd(2).getUint16(0);
    if (comp > 1) return null;
    final step = math.max(1, (math.max(width, height) / box).ceil());
    final ow = (width / step).ceil(), oh = (height / step).ceil();
    final need = mode == 1 ? 1 : mode == 3 ? 3 : 4;
    final useCh = math.min(ch, mode == 3 && ch > 3 ? 4 : need);
    final bpc = depth ~/ 8;
    final planes = List.generate(useCh, (_) => Uint8List(ow * oh));
    List<int>? offs;
    var data = f.positionSync();
    if (comp == 1) {
      final n = ch * height;
      final t = rd(n * (big ? 4 : 2));
      data = f.positionSync();
      offs = List.filled(n + 1, 0);
      var at = data;
      for (var i = 0; i < n; i++) {
        offs[i] = at;
        at += big ? t.getUint32(i * 4) : t.getUint16(i * 2);
      }
      offs[n] = at;
    }
    final row = Uint8List(width * bpc);
    for (var c = 0; c < useCh; c++) {
      for (var y = 0; y < oh; y++) {
        final sy = c * height + y * step;
        if (offs != null) {
          f.setPositionSync(offs[sy]);
          final s = f.readSync(offs[sy + 1] - offs[sy]);
          var i = 0, o = 0;
          while (i < s.length && o < row.length) {
            final k = s[i++];
            if (k < 128) {
              for (var j = 0; j <= k && i < s.length && o < row.length; j++) {
                row[o++] = s[i++];
              }
            } else if (k > 128 && i < s.length) {
              final v = s[i++];
              for (var j = 0; j < 257 - k && o < row.length; j++) {
                row[o++] = v;
              }
            }
          }
        } else {
          f.setPositionSync(data + sy * row.length);
          f.readIntoSync(row);
        }
        final p = planes[c];
        for (var x = 0; x < ow; x++) {
          p[y * ow + x] = row[x * step * bpc];
        }
      }
    }
    final out = Uint8List(ow * oh * 4);
    for (var i = 0; i < ow * oh; i++) {
      final o = i * 4;
      if (mode == 1) {
        out[o] = out[o + 1] = out[o + 2] = planes[0][i];
      } else if (mode == 3) {
        for (var c = 0; c < 3; c++) {
          out[o + c] = c < useCh ? planes[c][i] : 0;
        }
      } else {
        // CMYK is stored inverted.
        final k = useCh > 3 ? planes[3][i] : 255;
        for (var c = 0; c < 3; c++) {
          out[o + c] = planes[c][i] * k ~/ 255;
        }
      }
      out[o + 3] = 255;
    }
    return (w: ow, h: oh, fullW: width, fullH: height, rgba: out);
  } finally {
    f.closeSync();
  }
}

// ------------------------------------------------------------------- STL

/// A 3D model seen from a corner, with plain shading.
({Rendered image, int triangles})? renderStl(String path, int px) {
  final b = File(path).readAsBytesSync();
  Float32List v;
  final d = ByteData.sublistView(b);
  final n = b.length >= 84 ? d.getUint32(80, Endian.little) : -1;
  if (n > 0 && 84 + n * 50 <= b.length) {
    v = Float32List(n * 9);
    for (var i = 0; i < n; i++) {
      for (var k = 0; k < 9; k++) {
        v[i * 9 + k] = d.getFloat32(84 + i * 50 + 12 + k * 4, Endian.little);
      }
    }
  } else {
    final out = <double>[];
    for (final l in const LineSplitter().convert(latin1.decode(b))) {
      final t = l.trimLeft();
      if (!t.startsWith('vertex')) continue;
      final p = t.split(RegExp(r'\s+'));
      if (p.length < 4) continue;
      for (var k = 1; k < 4; k++) {
        out.add(double.tryParse(p[k]) ?? 0);
      }
    }
    v = Float32List.fromList(out.sublist(0, out.length - out.length % 9));
  }
  if (v.isEmpty) return null;
  // Isometric view, Z up.
  final a = math.pi / 4, e = math.asin(1 / math.sqrt(3));
  final ca = math.cos(a), sa = math.sin(a), ce = math.cos(e), se = math.sin(e);
  final m = v.length ~/ 3;
  final xs = Float64List(m), ys = Float64List(m), zs = Float64List(m);
  var x0 = double.infinity, x1 = -x0, y0 = double.infinity, y1 = -y0;
  for (var i = 0; i < m; i++) {
    final x = v[i * 3], y = v[i * 3 + 1], z = v[i * 3 + 2];
    final rx = x * ca - y * sa, ry = x * sa + y * ca;
    xs[i] = rx;
    ys[i] = -(z * ce + ry * se);
    zs[i] = ry * ce - z * se;
    if (rx < x0) x0 = rx;
    if (rx > x1) x1 = rx;
    if (ys[i] < y0) y0 = ys[i];
    if (ys[i] > y1) y1 = ys[i];
  }
  final span = math.max(x1 - x0, y1 - y0);
  if (!(span > 0) || !span.isFinite) return null;
  final s = px * 0.92 / span;
  final ox = (px - (x1 - x0) * s) / 2 - x0 * s, oy = (px - (y1 - y0) * s) / 2 - y0 * s;
  final depth = Float32List(px * px)..fillRange(0, px * px, double.infinity);
  final out = Uint8List(px * px * 4);
  for (var i = 0; i + 2 < m; i += 3) {
    final ax = xs[i] * s + ox, ay = ys[i] * s + oy, az = zs[i];
    final bx = xs[i + 1] * s + ox, by = ys[i + 1] * s + oy, bz = zs[i + 1];
    final cx = xs[i + 2] * s + ox, cy = ys[i + 2] * s + oy, cz = zs[i + 2];
    final area = (bx - ax) * (cy - ay) - (cx - ax) * (by - ay);
    if (area == 0 || !area.isFinite) continue;
    // Brightness from the face's direction in view space.
    final ux = bx - ax, uy = by - ay, uz = (bz - az) * s, wx = cx - ax, wy = cy - ay, wz = (cz - az) * s;
    var nx = uy * wz - uz * wy, ny = uz * wx - ux * wz, nz = ux * wy - uy * wx;
    final l = math.sqrt(nx * nx + ny * ny + nz * nz);
    if (l == 0) continue;
    if (nz > 0) {
      nx = -nx;
      ny = -ny;
      nz = -nz;
    }
    final lit = (0.32 + 0.68 * math.max(0, (nx * -0.35 + ny * -0.6 + nz * -0.72) / l)).clamp(0.0, 1.0);
    final r = (118 * lit + 60).round(), g = (150 * lit + 60).round(), bl = (190 * lit + 60).round();
    final lx = math.max(0, math.min(ax, math.min(bx, cx)).floor()), hx = math.min(px - 1, math.max(ax, math.max(bx, cx)).ceil());
    final ly = math.max(0, math.min(ay, math.min(by, cy)).floor()), hy = math.min(px - 1, math.max(ay, math.max(by, cy)).ceil());
    for (var y = ly; y <= hy; y++) {
      for (var x = lx; x <= hx; x++) {
        final qx = x + 0.5, qy = y + 0.5;
        final wb = ((qx - ax) * (cy - ay) - (cx - ax) * (qy - ay)) / area;
        final wc = ((bx - ax) * (qy - ay) - (qx - ax) * (by - ay)) / area;
        if (wb < 0 || wc < 0 || wb + wc > 1) continue;
        final z = az + wb * (bz - az) + wc * (cz - az);
        final o = y * px + x;
        if (z >= depth[o]) continue;
        depth[o] = z;
        out[o * 4] = r;
        out[o * 4 + 1] = g;
        out[o * 4 + 2] = bl;
        out[o * 4 + 3] = 255;
      }
    }
  }
  return (image: (w: px, h: px, fullW: px, fullH: px, rgba: out), triangles: m ~/ 3);
}

// ------------------------------------------------------------------- DXF

/// The 2D lines of a drawing, as x,y,x,y… lists (Y grows downwards).
List<Float32List> readDxf(String path) {
  final lines = const LineSplitter().convert(latin1.decode(File(path).readAsBytesSync()));
  final out = <Float32List>[];
  var inEntities = false;
  var type = '';
  final num = <int, List<double>>{};
  final poly = <double>[], bulge = <double>[];
  var polyClosed = false, inPoly = false;

  double g(int code, [double or = 0]) => num[code]?.first ?? or;
  void add(List<double> p) {
    if (p.length >= 4 && p.every((x) => x.isFinite)) out.add(Float32List.fromList(p));
  }

  void arc(double cx, double cy, double r, double a0, double a1) {
    if (a1 <= a0) a1 += 2 * math.pi;
    final n = math.max(8, ((a1 - a0) / (math.pi / 36)).ceil());
    add([
      for (var i = 0; i <= n; i++) ...[cx + r * math.cos(a0 + (a1 - a0) * i / n), -(cy + r * math.sin(a0 + (a1 - a0) * i / n))],
    ]);
  }

  /// Vertices with "bulge" (arc segments).
  void polyline(List<double> xs, List<double> ys, List<double> b, bool closed) {
    final p = <double>[];
    final n = xs.length;
    for (var i = 0; i < n; i++) {
      p.addAll([xs[i], -ys[i]]);
      if (i == n - 1 && !closed) break;
      final bu = i < b.length ? b[i] : 0.0;
      final j = (i + 1) % n;
      if (bu != 0) {
        final dx = xs[j] - xs[i], dy = ys[j] - ys[i];
        final k = (1 - bu * bu) / (4 * bu);
        final cx = (xs[i] + xs[j]) / 2 - dy * k, cy = (ys[i] + ys[j]) / 2 + dx * k;
        final r = math.sqrt(math.pow(xs[i] - cx, 2) + math.pow(ys[i] - cy, 2));
        final a0 = math.atan2(ys[i] - cy, xs[i] - cx), sweep = 4 * math.atan(bu);
        for (var s = 1; s < 16; s++) {
          final a = a0 + sweep * s / 16;
          p.addAll([cx + r * math.cos(a), -(cy + r * math.sin(a))]);
        }
      }
      if (i == n - 1) p.addAll([xs[0], -ys[0]]);
    }
    add(p);
  }

  void spline() {
    final xs = num[10] ?? const [], ys = num[20] ?? const [], k = num[40] ?? const [];
    final deg = g(71, 3).round();
    if (xs.length != ys.length || xs.length <= deg || k.length < xs.length + deg + 1) {
      final fx = num[11] ?? const [], fy = num[21] ?? const [];
      polyline(fx.isEmpty ? xs : fx, fx.isEmpty ? ys : fy, const [], false);
      return;
    }
    // De Boor.
    final p = <double>[];
    final lo = k[deg], hi = k[xs.length];
    final n = math.min(400, xs.length * 12);
    for (var i = 0; i <= n; i++) {
      final t = lo + (hi - lo) * i / n;
      var s = deg;
      while (s < xs.length - 1 && t >= k[s + 1]) {
        s++;
      }
      final dx = [for (var j = 0; j <= deg; j++) xs[s - deg + j]], dy = [for (var j = 0; j <= deg; j++) ys[s - deg + j]];
      for (var r = 1; r <= deg; r++) {
        for (var j = deg; j >= r; j--) {
          final l = k[j + s - deg], u = k[j + 1 + s - r];
          final a = u == l ? 0.0 : (t - l) / (u - l);
          dx[j] = (1 - a) * dx[j - 1] + a * dx[j];
          dy[j] = (1 - a) * dy[j - 1] + a * dy[j];
        }
      }
      p.addAll([dx[deg], -dy[deg]]);
    }
    add(p);
  }

  void done() {
    const rad = math.pi / 180;
    switch (type) {
      case 'LINE':
        add([g(10), -g(20), g(11), -g(21)]);
      case 'CIRCLE':
        arc(g(10), g(20), g(40), 0, 2 * math.pi);
      case 'ARC':
        arc(g(10), g(20), g(40), g(50) * rad, g(51) * rad);
      case 'ELLIPSE':
        final mx = g(11), my = g(21), k = g(40, 1), a0 = g(41), a1 = g(42, 2 * math.pi);
        add([
          for (var i = 0; i <= 72; i++)
            ...() {
              final t = a0 + (a1 - a0) * i / 72;
              return [g(10) + mx * math.cos(t) - my * k * math.sin(t), -(g(20) + my * math.cos(t) + mx * k * math.sin(t))];
            }(),
        ]);
      case 'LWPOLYLINE':
        polyline(num[10] ?? const [], num[20] ?? const [], bulge, g(70).round() & 1 != 0);
      case 'SPLINE':
        spline();
      case 'SOLID' || '3DFACE' || 'TRACE':
        add([g(10), -g(20), g(11), -g(21), g(13, g(12)), -g(23, g(22)), g(12), -g(22), g(10), -g(20)]);
      case 'POLYLINE':
        inPoly = true;
        polyClosed = g(70).round() & 1 != 0;
        poly.clear();
        bulge.clear();
      case 'VERTEX' when inPoly:
        poly.addAll([g(10), g(20)]);
        bulge.add(g(42));
      case 'SEQEND' when inPoly:
        polyline([for (var i = 0; i < poly.length; i += 2) poly[i]], [for (var i = 1; i < poly.length; i += 2) poly[i]], bulge, polyClosed);
        inPoly = false;
    }
    num.clear();
    if (!inPoly) bulge.clear();
  }

  for (var i = 0; i + 1 < lines.length; i += 2) {
    final code = int.tryParse(lines[i].trim());
    if (code == null) break;
    final val = lines[i + 1].trim();
    if (code == 0) {
      if (inEntities) done();
      type = val;
      if (val == 'ENDSEC') inEntities = false;
      if (val == 'EOF') break;
    } else if (code == 2 && type == 'SECTION') {
      inEntities = val == 'ENTITIES';
      type = '';
    } else if (inEntities && code >= 10 && code < 80) {
      final v = double.tryParse(val);
      if (v == null) continue;
      if (type == 'LWPOLYLINE') {
        if (code == 10) bulge.add(0);
        if (code == 42 && bulge.isNotEmpty) bulge[bulge.length - 1] = v;
      }
      (num[code] ??= []).add(v);
    }
  }
  return out;
}

// ------------------------------------------------- pictures inside files

final _inside = RegExp(r'(^|/)(thumbnail|preview|page1|mergedimage)[^/]*\.(png|jpe?g|bmp)$');

/// The preview a program saved inside its own file (CorelDRAW X4+, Office,
/// OpenDocument, 3MF, Krita, Sketch… are ZIP archives): the largest one.
Future<Uint8List?> embeddedPreview(String path) async {
  final List<ZipEntry> all;
  try {
    all = readZipDir(path);
  } catch (_) {
    return null;
  }
  ZipEntry? best;
  for (final e in all) {
    if (_inside.hasMatch(e.name.toLowerCase()) && (best == null || e.size > best.size)) best = e;
  }
  return best == null || best.size == 0 ? null : zipBytes(path, best);
}

/// EPS files for screens carry a TIFF copy: its bytes, or null.
Uint8List? epsTiff(String path) {
  final f = File(path).openSync();
  try {
    final h = ByteData.sublistView(f.readSync(32));
    if (h.lengthInBytes < 32 || h.getUint32(0) != 0xC5D0D3C6) return null;
    final at = h.getUint32(20, Endian.little), n = h.getUint32(24, Endian.little);
    if (at == 0 || n == 0) return null;
    f.setPositionSync(at);
    return f.readSync(n);
  } finally {
    f.closeSync();
  }
}

/// Illustrator files are normally PDFs too.
bool isPdfInside(String path) {
  try {
    final f = File(path).openSync();
    try {
      return latin1.decode(f.readSync(1024)).contains('%PDF-');
    } finally {
      f.closeSync();
    }
  } catch (_) {
    return false;
  }
}

// ------------------------------------------------------------------ EXIF

/// What the camera wrote in a photo: make, model, date, exposure…
/// Keys: camera, lens, taken, exposure, aperture, iso, focal, gps.
Map<String, String> readExif(String path) {
  final out = <String, String>{};
  final Uint8List b;
  final f = File(path).openSync();
  try {
    b = f.readSync(256 * 1024);
  } finally {
    f.closeSync();
  }
  var t = -1; // start of the TIFF block
  if (b.length > 8 && b[0] == 0xFF && b[1] == 0xD8) {
    var i = 2;
    while (i + 10 < b.length && b[i] == 0xFF) {
      final n = b[i + 2] << 8 | b[i + 3];
      if (b[i + 1] == 0xE1 && b[i + 4] == 0x45 && b[i + 5] == 0x78) {
        t = i + 10;
        break;
      }
      if (b[i + 1] == 0xDA) break;
      i += 2 + n;
    }
  } else if (b.length > 8 && ((b[0] == 0x49 && b[1] == 0x49) || (b[0] == 0x4D && b[1] == 0x4D))) {
    t = 0;
  }
  if (t < 0) return out;
  try {
    final d = ByteData.sublistView(b, t);
    final en = d.getUint8(0) == 0x49 ? Endian.little : Endian.big;
    double rat(int o) {
      final q = d.getUint32(o + 4, en);
      return q == 0 ? 0 : d.getUint32(o, en) / q;
    }

    Map<int, Object> ifd(int at) {
      final r = <int, Object>{};
      final n = d.getUint16(at, en);
      for (var i = 0; i < n; i++) {
        final e = at + 2 + i * 12;
        final tag = d.getUint16(e, en), type = d.getUint16(e + 2, en), cnt = d.getUint32(e + 4, en);
        const w = [0, 1, 1, 2, 4, 8, 1, 1, 2, 4, 8, 4, 8];
        if (type == 0 || type > 12) continue;
        final o = w[type] * cnt <= 4 ? e + 8 : d.getUint32(e + 8, en);
        if (o + w[type] * cnt > d.lengthInBytes) continue;
        if (type == 2) {
          r[tag] = latin1.decode(Uint8List.sublistView(b, t + o, t + o + cnt)).split('\x00').first.trim();
        } else if (type == 3) {
          r[tag] = d.getUint16(o, en).toDouble();
        } else if (type == 4) {
          r[tag] = d.getUint32(o, en).toDouble();
        } else if (type == 5) {
          r[tag] = cnt == 1 ? rat(o) : [for (var k = 0; k < cnt && k < 4; k++) rat(o + k * 8)];
        }
      }
      return r;
    }

    String tidy(double v) => v == v.roundToDouble() ? '${v.round()}' : v.toStringAsFixed(1);
    final a = ifd(d.getUint32(4, en));
    final make = '${a[0x10F] ?? ''}', model = '${a[0x110] ?? ''}';
    final cam = model.toLowerCase().startsWith(make.toLowerCase().split(' ').first) ? model : '$make $model'.trim();
    if (cam.isNotEmpty) out['camera'] = cam;
    if (a[0x8769] is double) {
      final x = ifd((a[0x8769]! as double).toInt());
      if (x[0xA434] is String) out['lens'] = x[0xA434]! as String;
      final when = x[0x9003] as String?;
      if (when != null && when.length >= 16) out['taken'] = '${when.substring(8, 10)}.${when.substring(5, 7)}.${when.substring(0, 4)} ${when.substring(11, 16)}';
      final s = x[0x829A];
      if (s is double && s > 0) out['exposure'] = s >= 0.4 ? '${tidy(s)} s' : '1/${(1 / s).round()} s';
      if (x[0x829D] is double) out['aperture'] = 'f/${tidy(x[0x829D]! as double)}';
      if (x[0x8827] is double) out['iso'] = 'ISO ${tidy(x[0x8827]! as double)}';
      if (x[0x920A] is double) out['focal'] = '${tidy(x[0x920A]! as double)} mm';
    }
    if (a[0x8825] is double) {
      final x = ifd((a[0x8825]! as double).toInt());
      double? deg(Object? v, Object? ref) {
        if (v is! List || v.length < 3) return null;
        final r = (v[0] as double) + (v[1] as double) / 60 + (v[2] as double) / 3600;
        return ref == 'S' || ref == 'W' ? -r : r;
      }

      final la = deg(x[2], x[1]), lo = deg(x[4], x[3]);
      if (la != null && lo != null && (la != 0 || lo != 0)) out['gps'] = '${la.toStringAsFixed(5)}, ${lo.toStringAsFixed(5)}';
    }
  } catch (_) {
    // A damaged block: what was read so far is still good.
  }
  return out;
}

// ----------------------------------------------------------------- audio

/// The cover inside an MP3 (ID3v2 "APIC"), and how loud the song is along its
/// length (0..1, [bars] values). Loudness is read from the frame headers, so
/// nothing has to be decoded; WAV samples are read directly.
({Uint8List? cover, List<double> peaks}) readAudio(String path, int bars) {
  final f = File(path).openSync();
  final Uint8List b;
  try {
    b = f.readSync(math.min(f.lengthSync(), 40 << 20));
  } finally {
    f.closeSync();
  }
  final d = ByteData.sublistView(b);
  int syncsafe(int o) => b[o] << 21 | b[o + 1] << 14 | b[o + 2] << 7 | b[o + 3];
  Uint8List? cover;
  final loud = <double>[];
  var at = 0;
  try {
    if (b.length > 10 && b[0] == 0x49 && b[1] == 0x44 && b[2] == 0x33) {
      final v = b[3], end = 10 + syncsafe(6);
      var o = 10;
      while (v >= 3 && o + 10 < end && b[o] != 0) {
        final n = v == 4 ? syncsafe(o + 4) : d.getUint32(o + 4);
        if (n <= 0 || o + 10 + n > b.length) break;
        if (latin1.decode(b.sublist(o, o + 4)) == 'APIC' && cover == null) {
          // The picture starts at its own signature.
          for (var i = o + 10; i + 4 < math.min(o + 600, o + 10 + n); i++) {
            if ((b[i] == 0xFF && b[i + 1] == 0xD8 && b[i + 2] == 0xFF) || (b[i] == 0x89 && b[i + 1] == 0x50 && b[i + 2] == 0x4E)) {
              cover = Uint8List.fromList(b.sublist(i, o + 10 + n));
              break;
            }
          }
        }
        o += 10 + n;
      }
      at = end;
    }
    if (cover == null && b.length > 44 && latin1.decode(b.sublist(0, 4)) == 'RIFF') {
      var o = 12, bits = 16;
      while (o + 8 < b.length) {
        final id = latin1.decode(b.sublist(o, o + 4)), n = d.getUint32(o + 4, Endian.little);
        if (id == 'fmt ') bits = d.getUint16(o + 22, Endian.little);
        if (id == 'data' && bits == 16) {
          final end = math.min(b.length, o + 8 + n) - 1;
          final step = math.max(2, ((end - o - 8) ~/ (bars * 200)) & ~1);
          for (var i = o + 8; i < end; i += step) {
            loud.add(d.getInt16(i, Endian.little).abs() / 32768);
          }
          break;
        }
        o += 8 + n + (n & 1);
      }
    } else if (cover == null) {
      const r1 = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0];
      const r2 = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0];
      const hz = [44100, 48000, 32000, 0];
      while (at + 40 < b.length) {
        final h = d.getUint32(at);
        final ver = h >> 19 & 3, br = h >> 12 & 15, sr = hz[h >> 10 & 3];
        if (h >> 21 != 0x7FF || ver == 1 || (h >> 17 & 3) != 1 || br == 0 || br == 15 || sr == 0) {
          at++;
          continue;
        }
        final one = ver == 3, mono = (h >> 6 & 3) == 3;
        final rate = one ? sr : (ver == 2 ? sr ~/ 2 : sr ~/ 4);
        final len = (one ? 144000 * r1[br] : 72000 * r2[br]) ~/ rate + (h >> 9 & 1);
        // Bit position of the first "global_gain" in the side information.
        final side = at + 4 + (h >> 16 & 1 == 0 ? 2 : 0);
        final bit = one ? (mono ? 9 + 5 + 4 : 9 + 3 + 8) + 21 : (mono ? 8 + 1 : 8 + 2) + 21;
        final p = side + bit ~/ 8;
        final gain = (b[p] << 8 | b[p + 1]) >> (8 - bit % 8) & 0xFF;
        loud.add(gain == 0 ? 0 : math.pow(2, (gain - 210) / 4).toDouble());
        at += math.max(len, 24);
      }
    }
  } catch (_) {
    // A damaged file: what was read is enough.
  }
  if (loud.length < bars) return (cover: cover, peaks: const []);
  final out = <double>[
    for (var i = 0; i < bars; i++)
      () {
        final a = i * loud.length ~/ bars, z = (i + 1) * loud.length ~/ bars;
        final part = loud.sublist(a, math.max(a + 1, z))..sort();
        return part[part.length * 9 ~/ 10]; // one click doesn't make a peak
      }(),
  ];
  final top = ([...out]..sort())[bars * 19 ~/ 20];
  return (cover: cover, peaks: top <= 0 ? const [] : [for (final v in out) math.sqrt((v / top).clamp(0.0, 1.0))]);
}
