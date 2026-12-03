// Every preference the secure layer writes is one "Set up again" clears ([kSecureLayerPrefixes]), read
// from the source rather than from the flows a test happens to run: a flow added later is covered too.
// The secure layer is the modules that decide, sort and mark the secure store; a preference key of the
// registry they use is checked wherever in the app it is written. A write whose key cannot be resolved to text fails.
import 'dart:io';

import 'package:ambra/src/data/secure_store.dart';
import 'package:flutter_test/flutter_test.dart';

const _layer = [
  'lib/src/data/secure_store.dart',
  'lib/src/data/wallet_repository.dart',
  'lib/src/data/trade_slots.dart',
];

final _write = RegExp(r'\.(setBool|setString|setStringList|setInt|setDouble)\(\s*([^,]+),');

void main() {
  final lib = [
    for (final f in Directory('lib').listSync(recursive: true))
      if (f is File && f.path.endsWith('.dart')) f,
  ];
  // Every key of the registry (an exact key, or a family's start), and the key builders of the layer
  // (`_key`, `_name`), each of which gives a key of one family.
  final consts = <String, String>{
    for (final m in RegExp(r"const (k\w+) = (?:SecureKey|RecordsKey|PrefKey|SecureKeys|PrefKeys)\._\('([^']+)'\)")
        .allMatches(File('lib/src/data/stored_registry.dart').readAsStringSync()))
      m.group(1)!: m.group(2)!,
  };
  String? resolve(String expr, String src) {
    expr = expr.trim();
    final family = RegExp(r'^(k\w+)\.of\(').firstMatch(expr);
    if (family != null) return consts[family.group(1)];
    if (consts.containsKey(expr)) return consts[expr];
    final call = RegExp(r'^(_\w+)\(').firstMatch(expr);
    if (call != null) {
      final body = RegExp('${call.group(1)}\\([^)]*\\)\\s*=>\\s*(k\\w+)\\.of\\(').firstMatch(src);
      return body == null ? null : consts[body.group(1)];
    }
    return null;
  }

  bool cleared(String key) => kSecureLayerPrefixes.any(key.startsWith);

  test('the layer\'s every preference write is under a prefix that Set up again clears', () {
    var writes = 0;
    for (final path in _layer) {
      final src = File(path).readAsStringSync();
      for (final m in _write.allMatches(src)) {
        writes++;
        final key = resolve(m.group(2)!, src);
        expect(key, isNotNull, reason: '$path: cannot tell the key of ${m.group(0)}');
        expect(cleared(key!), isTrue, reason: '$path: "$key" is not cleared by Set up again');
      }
    }
    expect(writes, greaterThan(4), reason: 'the guard reads the writes it should');
  });

  test('a key the layer uses is cleared, wherever in the app it is written', () {
    final layer = [for (final path in _layer) File(path).readAsStringSync()].join('\n');
    // The preference keys of the registry the layer uses.
    final prefs = {
      for (final m in RegExp(r"const (k\w+) = PrefKeys?\._\(").allMatches(File('lib/src/data/stored_registry.dart').readAsStringSync()))
        m.group(1)!,
    };
    final declared = <String>{
      for (final name in prefs)
        if (RegExp('\\b$name\\b').hasMatch(layer)) name,
    };
    expect(declared, isNotEmpty, reason: 'the guard reads the layer\'s keys');
    for (final f in lib) {
      final src = f.readAsStringSync();
      for (final m in _write.allMatches(src)) {
        final name = m.group(2)!.trim();
        if (!declared.contains(name)) continue;
        expect(cleared(consts[name]!), isTrue, reason: '${f.path}: $name');
      }
    }
  });
}
