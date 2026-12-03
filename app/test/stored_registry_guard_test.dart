// The registry (`lib/src/data/stored_registry.dart`) names everything Ambra keeps in its secure store
// and every list of records it keeps in its preferences. This reads the source and fails on anything kept
// that the registry does not name, so nothing new is kept outside the lists the start check, the owner
// rule, the stamping and "Set up again" read. What it checks, and what a source check cannot see:
//  - every write to or delete from the secure store, through it, an alias of it, or a helper that
//    forwards its key, with `key:` anywhere among the arguments;
//  - in the files that write the secure store through a variable, every 'ambra.' literal;
//  - every list the list mechanism keeps, and every class named …Store;
//  - in the preferences: every JSON write whose key it can resolve, and every key built per wallet
//    ('ambra.x.$tag' or '$kSomething.$tag'). A list written through a function handed to another
//    class (a `write:` closure) is seen only by its key's template, which is why that check exists.
import 'dart:io';

import 'package:ambra/src/data/stored_registry.dart';
import 'package:ambra/src/screens/found_again_card.dart';
import 'package:flutter_test/flutter_test.dart';

/// The files that write the secure store through a variable: the variable comes from the registry or
/// from the callers the guard reads, and every 'ambra.' literal in the file is checked instead.
const _generic = {
  'lib/src/data/secure_store.dart', // SecureStore and guardedSecureWrite/Delete: their callers are read
  'lib/src/data/node_config.dart', // _writeOrDelete: its callers are read
  'lib/src/data/trade_slots.dart', // lists taken from the registry
};

/// Helpers that forward their key to the secure store: their callers' first argument is the key.
final _forwarders = RegExp(r'\b(?:guardedSecureWrite|guardedSecureDelete|guardedSecureRead|_writeOrDelete)\(\s*([^,)]+)');

/// Store classes that are the machinery, not a kind of record.
const _machinery = {'SecureStore', 'TradeListStore', 'FoundAgainStore', 'MapPendingStore', '_PrefsPendingStore'};

/// Preference keys that are not lists of records, each with what it is.
const _notRecords = {
  'ambra.secureHas.': 'markers that a secure value holds something (the secure layer)',
  'ambra.storage.': 'the secure layer\'s own state (the failure ledger, the upgrade flags)',
  'ambra.lnaddr.': 'the wallet\'s Lightning address name, its pins and its stock: settings',
  'ambra.usercomposer.draft.': 'an unsent draft of the trade form',
  'ambra.ln.closeTo.v1': 'addresses the wallet approved to close channels to: a setting',
  'ambra.hidden.': 'assets the person hid: a setting',
  'ambra.leaves.catchUp': 'the tree wallet\'s schedule',
  'ambra.leaves.claims': 'the tree wallet\'s last claim check',
  'ambra.leaves.home': 'the tree wallet\'s home coins, read back from the library',
  'ambra.leaves.job': 'the scheduled job\'s timing',
  'ambra.lnToArk.closed': 'channels already closed into the tree wallet',
  'ambra.cache.': 'caches of what the node and the library report',
  'ambra.oamp.transfers': 'a cache of transfers shown in History',
  'ambra.ln.history': 'a cache of Lightning history',
  'ambra.sped.': 'transactions sped up: shown in History',
  'ambra.reward.': 'the reward ledger shown on the staking page',
};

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

  /// Source without comment lines.
  String code(String src) => src.split('\n').where((l) => !l.trimLeft().startsWith('//')).join('\n');

  /// The key (or the start of it) an expression names, or null when it cannot be told.
  String? keyOf(String expr, String src) {
    expr = expr.trim();
    final lit = RegExp(r"^'([^'$]*)").firstMatch(expr);
    if (lit != null) return lit.group(1);
    if (expr.startsWith('foundAgainKey(')) return '<found again>';
    if (!RegExp(r'^\w+$').hasMatch(expr)) return null;
    // A private name is the file's own: its constant, getter or local in that file.
    final local = RegExp('(?:const|final|var|String)\\s+$expr\\s*=\\s*\'([^\'\$]*)').firstMatch(src);
    if (local != null) return local.group(1);
    final getter = RegExp('String get $expr\\s*=>\\s*\'([^\'\$]*)').firstMatch(src);
    if (getter != null) return getter.group(1);
    if (!expr.startsWith('_') && consts.containsKey(expr)) return consts[expr];
    return null;
  }

  bool named(String key) =>
      key == '<found again>' ||
      kStored.any((e) => e.prefix ? key.startsWith(e.key) || '$key.' == e.key : key == e.key) ||
      kStored.any((e) => e.legacy == key) ||
      kStored.any((e) => key == foundAgainKeyOf(e.key));

  bool notRecords(String key) => _notRecords.keys.any(key.startsWith);

  /// The calls `name(` in [src], each with its whole argument list.
  Iterable<String> callArgs(String src, RegExp name) sync* {
    for (final m in name.allMatches(src)) {
      var depth = 1, i = m.end;
      while (i < src.length && depth > 0) {
        if (src[i] == '(') depth++;
        if (src[i] == ')') depth--;
        i++;
      }
      yield src.substring(m.end, i - 1);
    }
  }

  test('every write to or delete from the secure store is under a key the registry names', () {
    var seen = 0;
    for (final f in files) {
      final src = code(f.readAsStringSync());
      // The secure store, and every name it is given in this file.
      final receivers = {'kSecureStorage', '_storage', '_plugin',
        for (final m in RegExp(r'(\w+)\s*=\s*(?:kSecureStorage|FlutterSecureStorage\()').allMatches(src)) m.group(1)!};
      final call = RegExp('\\b(?:${receivers.join('|')})\\.(?:write|delete|writePhrase)\\(');
      final exprs = [
        for (final args in callArgs(src, call))
          if (RegExp(r'\bkey:\s*([^,)]+)').firstMatch(args) case final m?) m.group(1)!.trim(),
        for (final m in _forwarders.allMatches(src)) m.group(1)!.trim(),
      ];
      for (final expr in exprs) {
        if (RegExp(r'^String \w+$').hasMatch(expr)) continue; // a definition's parameter, not a call
        seen++;
        if (_generic.contains(f.path) && RegExp(r'^[\w.]+$').hasMatch(expr) && keyOf(expr, src) == null) continue;
        final key = keyOf(expr, src);
        expect(key, isNotNull, reason: '${f.path}: cannot tell which key "$expr" is');
        expect(named(key!), isTrue, reason: '${f.path}: "$key" is written to the secure store and the registry does not name it');
      }
    }
    expect(seen, greaterThan(30), reason: 'the guard reads the writes it should');
  });

  test('in a file that writes the secure store through a variable, every key it spells is named', () {
    for (final path in _generic) {
      for (final m in RegExp(r"'(ambra\.[^'$]*)").allMatches(code(File(path).readAsStringSync()))) {
        final key = m.group(1)!;
        expect(named(key) || notRecords(key), isTrue, reason: '$path: "$key" is not named by the registry');
      }
    }
  });

  test('every list of records the list mechanism keeps is named by the registry', () {
    final list = RegExp(r'TradeListStore\(\s*listKey:\s*([^,)]+)');
    for (final f in files) {
      final src = code(f.readAsStringSync());
      for (final m in list.allMatches(src)) {
        final expr = m.group(1)!.trim();
        if (_generic.contains(f.path) && keyOf(expr, src) == null) continue;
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

  test('every JSON the preferences keep under a key the guard can tell is a list the registry names, or not a list', () {
    final write = RegExp(r'\bsetString\(');
    for (final f in files) {
      final src = code(f.readAsStringSync());
      for (final args in callArgs(src, write)) {
        if (!args.contains('jsonEncode(')) continue;
        final expr = args.substring(0, args.indexOf(',')).trim();
        final key = keyOf(expr, src) ?? RegExp(r"^'([^'$]*)").firstMatch(expr)?.group(1);
        if (key == null || !key.startsWith('ambra.')) continue; // a key built at run time: seen by its template below
        expect(named(key) || notRecords(key), isTrue, reason: '${f.path}: "$key" keeps JSON and is neither named nor listed as not records');
      }
    }
  });

  test('every key the code builds per wallet is a list the registry names, or not a list', () {
    final template = RegExp(r"'(ambra\.[a-zA-Z0-9_.]*)\$|'\$\{?(k[A-Z]\w*)\}?\.\$");
    var found = 0;
    for (final f in files) {
      for (final m in template.allMatches(code(f.readAsStringSync()))) {
        final key = m.group(1) ?? '${consts[m.group(2)]}.';
        found++;
        expect(named(key) || notRecords(key), isTrue, reason: '${f.path}: "$key<tag>" is neither named nor listed as not records');
      }
    }
    expect(found, greaterThan(8));
  });

  test('every record store in the secure store is listed and resumed by the found-again card', () {
    for (final e in kSecureRecords) {
      expect(FoundAgainWords.kind(e.key), isNot('A trade'), reason: '${e.key} has no words on the card');
      if (e.key != 'ambra.ln.takes') expect(resumeFor(e.key), isNotNull, reason: '${e.key} has no resume');
    }
  });
}
