// Android notification small icons render from the alpha channel alone: an
// opaque launcher icon turns into a plain circle in the status bar and shade.
// Every Android notification must use the monochrome vector silhouette of
// Ambra's S-mark (`res/drawable/ic_notification.xml`).

import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';

final _vectorFile = File('android/app/src/main/res/drawable/ic_notification.xml');

Iterable<File> _androidMainSources() => Directory('android/app/src/main')
    .listSync(recursive: true)
    .whereType<File>()
    .where((f) => f.path.endsWith('.kt') || f.path.endsWith('.java'));

/// Strips `//` line comments and `/* ... */` block comments while preserving
/// double-quoted string literals so commented-out calls cannot satisfy scans.
String _stripComments(String src) {
  final out = StringBuffer();
  var i = 0;
  while (i < src.length) {
    final c = src[i];
    final next = i + 1 < src.length ? src[i + 1] : '';
    if (c == '"') {
      out.write(c);
      i++;
      while (i < src.length) {
        final sc = src[i];
        out.write(sc);
        i++;
        if (sc == r'\' && i < src.length) {
          out.write(src[i]);
          i++;
        } else if (sc == '"') {
          break;
        }
      }
    } else if (c == '/' && next == '/') {
      i += 2;
      while (i < src.length && src[i] != '\n') {
        i++;
      }
    } else if (c == '/' && next == '*') {
      i += 2;
      while (i + 1 < src.length && !(src[i] == '*' && src[i + 1] == '/')) {
        i++;
      }
      i = i + 1 < src.length ? i + 2 : src.length;
    } else {
      out.write(c);
      i++;
    }
  }
  return out.toString();
}

Map<String, String> _parseAttributes(String tagBody) {
  final attrs = <String, String>{};
  final attrRe = RegExp(r'''([\w:.-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')''');
  for (final m in attrRe.allMatches(tagBody)) {
    final name = m.group(1)!;
    final value = m.group(2) ?? m.group(3)!;
    expect(attrs.containsKey(name), isFalse, reason: 'duplicate XML attribute $name');
    attrs[name] = value;
  }
  return attrs;
}

/// Parses an Android VectorDrawable `pathData` string using the supported
/// absolute subset (M, L, H, V, C, Z) into closed polygon loops, rejecting
/// unrecognized tokens, missing arguments, or unclosed subpaths.
List<List<math.Point<double>>> _flattenPathData(String d) {
  final tokenRe = RegExp(r'([MLHVCZ])|([-+]?(?:\d+\.?\d*|\.\d+))|([\s,]+)|(.)');
  final tokens = <String>[];
  for (final m in tokenRe.allMatches(d)) {
    if (m.group(1) != null) {
      tokens.add(m.group(1)!);
    } else if (m.group(2) != null) {
      tokens.add(m.group(2)!);
    } else if (m.group(4) != null) {
      fail('Unsupported token "${m.group(4)}" in ic_notification.xml pathData');
    }
  }

  final loops = <List<math.Point<double>>>[];
  var current = <math.Point<double>>[];
  var cx = 0.0;
  var cy = 0.0;
  var sx = 0.0;
  var sy = 0.0;
  var i = 0;

  double nextNum(String cmd) {
    if (i >= tokens.length) {
      fail('Missing numeric argument for command "$cmd" in ic_notification.xml');
    }
    final parsed = double.tryParse(tokens[i++]);
    if (parsed == null) {
      fail('Expected number for command "$cmd", got "${tokens[i - 1]}"');
    }
    return parsed;
  }

  while (i < tokens.length) {
    final cmd = tokens[i++];
    switch (cmd) {
      case 'M':
        expect(current, isEmpty, reason: 'previous subpath must be explicitly closed with Z');
        cx = nextNum(cmd);
        cy = nextNum(cmd);
        sx = cx;
        sy = cy;
        current = [math.Point(cx, cy)];
      case 'L':
        cx = nextNum(cmd);
        cy = nextNum(cmd);
        current.add(math.Point(cx, cy));
      case 'H':
        cx = nextNum(cmd);
        current.add(math.Point(cx, cy));
      case 'V':
        cy = nextNum(cmd);
        current.add(math.Point(cx, cy));
      case 'C':
        final x1 = nextNum(cmd);
        final y1 = nextNum(cmd);
        final x2 = nextNum(cmd);
        final y2 = nextNum(cmd);
        final x3 = nextNum(cmd);
        final y3 = nextNum(cmd);
        const steps = 32;
        for (var s = 1; s <= steps; s++) {
          final t = s / steps;
          final u = 1.0 - t;
          final px = u * u * u * cx +
              3 * u * u * t * x1 +
              3 * u * t * t * x2 +
              t * t * t * x3;
          final py = u * u * u * cy +
              3 * u * u * t * y1 +
              3 * u * t * t * y2 +
              t * t * t * y3;
          current.add(math.Point(px, py));
        }
        cx = x3;
        cy = y3;
      case 'Z':
        expect(current, isNotEmpty, reason: 'Z without active subpath');
        cx = sx;
        cy = sy;
        loops.add(current);
        current = [];
      default:
        fail('Unexpected token "$cmd" in ic_notification.xml pathData');
    }
  }
  expect(current, isEmpty, reason: 'every subpath in ic_notification.xml must end with Z');
  return loops;
}

bool _pointInPolygon(double x, double y, List<math.Point<double>> poly) {
  var inside = false;
  for (var i = 0, j = poly.length - 1; i < poly.length; j = i++) {
    final xi = poly[i].x;
    final yi = poly[i].y;
    final xj = poly[j].x;
    final yj = poly[j].y;
    final crosses = ((yi > y) != (yj > y)) &&
        (x < (xj - xi) * (y - yi) / (yj - yi) + xi);
    if (crosses) inside = !inside;
  }
  return inside;
}

bool _isOpaque(double x, double y, List<List<math.Point<double>>> polygons) =>
    polygons.any((p) => _pointInPolygon(x, y, p));

void main() {
  test('every Android notification uses R.drawable.ic_notification, never ic_launcher', () {
    final builderRe = RegExp(r'\b(?:NotificationCompat|Notification)\.Builder\s*\(');
    final smallIconRe = RegExp(r'\bsetSmallIcon\s*\(([^)]+)\)');
    var totalBuilders = 0;
    var totalSmallIcons = 0;

    for (final file in _androidMainSources()) {
      final code = _stripComments(file.readAsStringSync());
      final builders = builderRe.allMatches(code).length;
      final icons = smallIconRe.allMatches(code).toList();
      totalBuilders += builders;
      totalSmallIcons += icons.length;

      expect(
        icons.length,
        builders,
        reason: '${file.path} has $builders notification builder(s) but ${icons.length} setSmallIcon call(s)',
      );
      for (final m in icons) {
        final arg = m.group(1)!.trim();
        expect(
          arg,
          'R.drawable.ic_notification',
          reason: '${file.path} must pass monochrome R.drawable.ic_notification, not $arg',
        );
      }
    }

    expect(
      totalBuilders,
      greaterThanOrEqualTo(2),
      reason: 'expected both arrival and foreground-service notification builders',
    );
    expect(totalSmallIcons, totalBuilders);
  });

  test('ic_notification.xml is a valid 24dp opaque monochrome white VectorDrawable', () {
    expect(_vectorFile.existsSync(), isTrue, reason: 'missing ${_vectorFile.path}');
    final rawXml = _vectorFile.readAsStringSync();
    final xml = rawXml.replaceAll(RegExp(r'<!--[\s\S]*?-->'), '');

    final vectorOpen = RegExp(r'<vector\b([^>]*)>').firstMatch(xml);
    expect(vectorOpen, isNotNull, reason: 'missing <vector> root element');
    expect(xml, contains('</vector>'));
    expect(RegExp(r'<(?:group|clip-path)\b').hasMatch(xml), isFalse,
        reason: 'unexpected transform/clip element in ic_notification.xml');

    final vAttrs = _parseAttributes(vectorOpen!.group(1)!);
    expect(vAttrs['xmlns:android'], 'http://schemas.android.com/apk/res/android');
    expect(vAttrs['android:width'], '24dp');
    expect(vAttrs['android:height'], '24dp');
    expect(double.tryParse(vAttrs['android:viewportWidth'] ?? ''), 24.0);
    expect(double.tryParse(vAttrs['android:viewportHeight'] ?? ''), 24.0);
    expect(vAttrs['android:autoMirrored'], isNot('true'));
    expect(vAttrs.containsKey('android:tint'), isFalse);
    if (vAttrs.containsKey('android:alpha')) {
      expect(double.tryParse(vAttrs['android:alpha']!), 1.0);
    }

    final pathMatches = RegExp(r'<path\b([^>]*?)(?:/>|>\s*</path>)').allMatches(xml).toList();
    expect(pathMatches.length, 2, reason: 'Ambra S-mark consists of two opposing arcs');

    const allowedPathAttrs = {'android:fillColor', 'android:pathData', 'android:fillAlpha'};
    for (final m in pathMatches) {
      final pAttrs = _parseAttributes(m.group(1)!);
      for (final key in pAttrs.keys) {
        expect(allowedPathAttrs, contains(key), reason: 'unexpected path attribute $key');
      }
      final fill = pAttrs['android:fillColor']?.toUpperCase();
      expect(
        fill,
        anyOf('#FFF', '#FFFF', '#FFFFFF', '#FFFFFFFF'),
        reason: 'notification small icon paths must be opaque white (#FFFFFF), got $fill',
      );
      if (pAttrs.containsKey('android:fillAlpha')) {
        expect(double.tryParse(pAttrs['android:fillAlpha']!), 1.0);
      }
    }
  });

  test('ic_notification.xml renders the curved transparent-background S-mark silhouette', () {
    expect(_vectorFile.existsSync(), isTrue, reason: 'missing ${_vectorFile.path}');
    final xml = _vectorFile.readAsStringSync().replaceAll(RegExp(r'<!--[\s\S]*?-->'), '');
    final pathMatches = RegExp(r'<path\b([^>]*?)(?:/>|>\s*</path>)').allMatches(xml);
    final polygons = <List<math.Point<double>>>[];
    for (final m in pathMatches) {
      final d = _parseAttributes(m.group(1)!)['android:pathData'];
      expect(d, isNotNull);
      polygons.addAll(_flattenPathData(d!));
    }
    expect(polygons.length, 2);

    // Every vertex stays inside the 2dp optical safe margin [2, 22].
    for (final poly in polygons) {
      for (final pt in poly) {
        expect(pt.x, inInclusiveRange(2.0, 22.0));
        expect(pt.y, inInclusiveRange(2.0, 22.0));
      }
    }

    // Background, corners, outer curved-arc corners, center gap, and inter-arc
    // gaps must all be transparent (rules out both a solid disc and blocky L-bars).
    for (final pt in const [
      math.Point(0.5, 0.5),
      math.Point(23.5, 0.5),
      math.Point(0.5, 23.5),
      math.Point(23.5, 23.5),
      math.Point(7.2, 3.2), // outside top-left outer quarter-circle curve
      math.Point(16.8, 20.8), // outside bottom-right outer quarter-circle curve
      math.Point(12.0, 12.0), // center negative space between the two arcs
      math.Point(7.5, 16.5), // gap below top-left arm
      math.Point(16.5, 7.5), // gap above bottom-right arm
    ]) {
      expect(
        _isOpaque(pt.x, pt.y, polygons),
        isFalse,
        reason: 'expected transparent background/gap at (${pt.x}, ${pt.y})',
      );
    }

    // Terminals and mid-curve bodies of both opposing arcs must be opaque.
    for (final pt in const [
      math.Point(17.0, 4.0), // top-right bar
      math.Point(10.2, 6.4), // top-left curved arc body
      math.Point(7.8, 13.0), // top-left vertical stem
      math.Point(7.0, 20.0), // bottom-left bar
      math.Point(13.8, 17.6), // bottom-right curved arc body
      math.Point(16.2, 11.0), // bottom-right vertical stem
    ]) {
      expect(
        _isOpaque(pt.x, pt.y, polygons),
        isTrue,
        reason: 'expected opaque S-mark fill at (${pt.x}, ${pt.y})',
      );
    }

    // Sample a 48x48 grid: check fill ratio (~23% for the S-mark vs ~78.5% for a disc)
    // and exact 180-degree rotational symmetry around (12, 12).
    var filled = 0;
    var asymmetric = 0;
    const n = 48;
    for (var yi = 0; yi < n; yi++) {
      final y = (yi + 0.5) * 24.0 / n;
      for (var xi = 0; xi < n; xi++) {
        final x = (xi + 0.5) * 24.0 / n;
        final a = _isOpaque(x, y, polygons);
        final b = _isOpaque(24.0 - x, 24.0 - y, polygons);
        if (a) filled++;
        if (a != b) asymmetric++;
      }
    }
    final coverage = filled / (n * n);
    expect(coverage, inInclusiveRange(0.18, 0.30), reason: 'coverage=$coverage');
    expect(asymmetric, 0, reason: 'Ambra S-mark must have exact 180-degree rotational symmetry');
  });
}
