// The registry (`lib/src/data/stored_registry.dart`) names everything Ambra keeps in its secure store
// and every store of records. This reads the source: every write to or delete from the secure store,
// and every record store, must be one the registry names, so nothing new is kept outside the lists the
// start check, the stamping, the owner filter and "Set up again" read. And every record store the
// registry names is handled by the found-again card.
import 'dart:io';

import 'package:ambra/src/data/stored_registry.dart';
import 'package:ambra/src/screens/found_again_card.dart';
import 'package:flutter_test/flutter_test.dart';

/// Writes whose key is a parameter, forwarded from callers the guard reads instead (each helper's
/// callers are matched by [_forwarders]), or a key the code takes from the registry itself.
const _generic = {
  'lib/src/data/secure_store.dart': {'key'}, // SecureStore and guardedSecureWrite/Delete: their callers are read
  'lib/src/data/node_config.dart': {'key'}, // _writeOrDelete: its callers are read
  'lib/src/data/trade_slots.dart': {'k', 'listKey', 'legacyKey', 'f.listKey'}, // lists from the registry
};

/// Helpers that forward their key to the secure store: their callers' first argument is the key.
final _forwarders = RegExp(r'\b(?:guardedSecureWrite|guardedSecureDelete|guardedSecureRead|_writeOrDelete)\(\s*([^,)]+)');

/// Store classes that are the machinery, not a kind of record: the secure store itself, the list
/// mechanism every record list uses, the found-again lists beside them, the pending payments' backends.
const _machinery = {'SecureStore', 'TradeListStore', 'FoundAgainStore', 'MapPendingStore', '_PrefsPendingStore'};

void main() {
  final files = [
    for (final f in Directory('lib').listSync(recursive: true))
      if (f is File && f.path.endsWith('.dart') && !f.path.contains('/rust/')) f,
  ];
  final consts = <String, String>{};
  for (final f in files) {
    for (final m in RegExp(r"const\s+(\w+)\s*=\s*'([^'$]*)';").allMatches(f.readAsStringSync())) {
      consts[m.group(1)!] = m.group(2)!;
    }
  }

  /// The key (or the start of it) an expression names, or null when it cannot be told.
  String? keyOf(String expr, String src) {
    expr = expr.trim();
    final lit = RegExp(r"^'([^'$]*)").firstMatch(expr);
    if (lit != null) return lit.group(1);
    if (expr.startsWith('foundAgainKey(')) return '<found again>';
    if (!RegExp(r'^\w+$').hasMatch(expr)) return null;
    // A private name is the file's own: its constant or getter in that file.
    final local = RegExp('const\\s+$expr\\s*=\\s*\'([^\'\$]*)\';').firstMatch(src);
    if (local != null) return local.group(1);
    final getter = RegExp('String get $expr\\s*=>\\s*\'([^\'\$]*)').firstMatch(src);
    if (getter != null) return getter.group(1);
    if (!expr.startsWith('_') && consts.containsKey(expr)) return consts[expr];
    return null;
  }

  bool named(String key) =>
      key == '<found again>' ||
      kStored.any((e) => e.prefix ? key.startsWith(e.key) : key == e.key) ||
      kStored.any((e) => e.legacy == key) ||
      kStored.any((e) => key == foundAgainKeyOf(e.key));

  test('every write to or delete from the secure store is under a key the registry names', () {
    final write = RegExp(r'\b(?:kSecureStorage|_storage|_plugin)\.(?:write|delete|writePhrase)\(\s*key:\s*([^,)]+)');
    var seen = 0;
    for (final f in files) {
      final src = f.readAsStringSync();
      for (final m in [...write.allMatches(src), ..._forwarders.allMatches(src)]) {
        final expr = m.group(1)!.trim();
        if (m.group(0)!.contains('guardedSecure') && src.contains('Future<void> guardedSecureWrite(String key') && expr == 'String key') {
          continue; // the helpers' own definitions
        }
        if (RegExp(r'^String \w+$').hasMatch(expr)) continue; // a definition's parameter, not a call
        seen++;
        if (_generic[f.path]?.contains(expr) ?? false) continue;
        final key = keyOf(expr, src);
        expect(key, isNotNull, reason: '${f.path}: cannot tell which key "$expr" is');
        expect(named(key!), isTrue, reason: '${f.path}: "$key" is written to the secure store and the registry does not name it');
      }
    }
    expect(seen, greaterThan(30), reason: 'the guard reads the writes it should');
  });

  test('every list of records the list mechanism keeps is named by the registry', () {
    final list = RegExp(r'TradeListStore\(\s*listKey:\s*([^,)]+)');
    for (final f in files) {
      final src = f.readAsStringSync();
      for (final m in list.allMatches(src)) {
        final expr = m.group(1)!.trim();
        if (_generic[f.path]?.contains(expr) ?? false) continue;
        final key = keyOf(expr, src);
        expect(key, isNotNull, reason: '${f.path}: "$expr"');
        expect(kStored.any((e) => e.isRecords && e.key == key), isTrue, reason: '${f.path}: "$key" is a record list the registry does not name');
      }
    }
  });

  test('every record store in the code is named by the registry', () {
    final stores = {for (final e in kStored) if (e.store != null) e.store!};
    final decl = RegExp(r'^class (\w+Store)\b', multiLine: true);
    var found = 0;
    for (final f in files) {
      for (final m in decl.allMatches(f.readAsStringSync())) {
        final name = m.group(1)!;
        found++;
        if (_machinery.contains(name)) continue;
        expect(stores.contains(name), isTrue, reason: '${f.path}: $name keeps something the registry does not name');
      }
    }
    expect(found, greaterThan(10));
  });

  test('every record store in the secure store is listed and resumed by the found-again card', () {
    for (final e in kSecureRecords) {
      expect(FoundAgainWords.kind(e.key), isNot('A trade'), reason: '${e.key} has no words on the card');
      if (e.key != 'ambra.ln.takes') expect(resumeFor(e.key), isNotNull, reason: '${e.key} has no resume');
    }
  });
}
