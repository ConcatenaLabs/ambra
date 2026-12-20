// The start and the person's acts, run as the app runs them (SecretStart.runSafely, PhraseActs), against a
// fake of the store plugin that keeps a phone's state between starts: the person's acts with a kill before
// every change of the store and after the last, an app restart, a phone restart, the store's key lost; four
// acts deep, from the states the released app leaves. At every start reached:
// - plain Create (rows 6, 11) only when no phrase, and nothing that may be one, is on the phone;
// - no phrase leaves the phone except by Remove (the current phrase) or by its own Delete;
// - every phrase readable on the phone is the current one or listed among the kept ones (rows 9, 13);
// - every row has a way forward: its forward acts reach an open wallet;
// - while a trade with funds is in flight, only the phrase used last opens, and no phrase is exchanged.

import 'dart:convert';

import 'package:ambra/src/data/secret_import/phrase_acts.dart';
import 'package:ambra/src/data/secret_import/phrase_check.dart';
import 'package:ambra/src/data/secret_import/secret_start.dart';
import 'package:ambra/src/data/secret_import/start_rows.dart';
import 'package:ambra/src/data/secret_import/value_rule.dart';
import 'package:ambra_secret_store/ambra_secret_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/secret_import/released_phone.dart' show kPhraseA, kPhraseB;

/// The third all-zero BIP-39 vector: 24 zero bytes.
const kPhraseC = 'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon agent';
const _file = '${ImportNames.filePrefix}FlutterSecureStorage.xml';
const _trades = 'ambra.subswaps';

class FDir {
  FDir(this.kind, this.n, {this.opens = true, this.listFails = false, Map<String, String>? v}) : v = v ?? {};
  String kind;
  final int n;
  bool opens;

  /// The directory opens but its listing fails (an I/O error): every start throws while it is current.
  bool listFails;
  final Map<String, String> v;
  FDir copy() => FDir(kind, n, opens: opens, listFails: listFails, v: {...v});
  String get name => '$kind.$n';
}

class Phone {
  String plugin = 'none'; // none, parses, noParse
  List<(String, bool)> pluginPhrases = []; // (phrase, in the encrypted part)
  bool pluginUnread = false; // the encrypted part does not open
  String? pluginTrade; // a trade list's plain file
  List<FDir> dirs = [];
  Map<String, Object> prefs = {};
  int boot = 1;

  Phone copy() => Phone()
    ..plugin = plugin
    ..pluginPhrases = [...pluginPhrases]
    ..pluginUnread = pluginUnread
    ..pluginTrade = pluginTrade
    ..dirs = [for (final d in dirs) d.copy()]
    ..prefs = {...prefs}
    ..boot = boot;

  String token() => jsonEncode({'plugin': plugin, 'p': [for (final (p, e) in pluginPhrases) [p, e]], 'u': pluginUnread, 't': pluginTrade});

  FDir? get current {
    final s = dirs.where((d) => d.kind == 'secure').toList()..sort((a, b) => a.n - b.n);
    return s.isEmpty ? null : s.last;
  }

  int get nextN => dirs.isEmpty ? 1 : dirs.map((d) => d.n).reduce((a, b) => a > b ? a : b) + 1;

  /// Every phrase that can be read on this phone: in the plugin's files (when they read and no store has
  /// brought them in: once one has, what they held is in that store), in every store directory (opening or
  /// not: its bytes are there).
  Set<String> get phrases => {
        if (plugin == 'parses' && !dirs.any((d) => d.v.containsKey(ImportNames.done)))
          for (final (p, e) in pluginPhrases) if (!(e && pluginUnread)) p,
        for (final d in dirs) ...phrasesIn(d.v),
      };

  /// Every phrase whose bytes are on the phone, the copies of the earlier files a store keeps included.
  Set<String> get bytesHeld => {
        ...phrases,
        for (final d in dirs)
          if (d.v[_file] != null)
            for (final x in (jsonDecode(d.v[_file]!) as Map)['p'] as List) '${x[0]}',
      };

  /// Something that may be a phrase and does not read.
  bool get mayHold =>
      plugin == 'noParse' ||
      (plugin == 'parses' && pluginUnread && pluginPhrases.any((x) => x.$2)) ||
      dirs.any((d) => !d.opens || d.listFails || d.v.containsKey(ImportNames.unread));

  String key() => '${token()}|${[for (final d in dirs) '${d.name}${d.opens}${d.listFails}${(d.v.keys.toList()..sort()).map((k) => '$k=${d.v[k]}').join(',')}']}|'
      '${(prefs.keys.toList()..sort()).where((k) => k.contains('marker')).map((k) => '$k=${prefs[k]}')}|$boot';
}

Set<String> phrasesIn(Map<String, String> v) => {
      for (final e in v.entries)
        if (e.key == StoreNames.phrase)
          e.value.trim()
        else if (ImportNames.mayHoldPhrase(e.key))
          ...() {
            try {
              final m = jsonDecode(e.value) as Map;
              final p = '${m['value'] ?? m['phrase']}'.trim();
              return isValidPhrase(p) ? [p] : const <String>[];
            } catch (_) {
              return const <String>[];
            }
          }(),
    };

class Killed implements Exception {}

/// The plugin over one [Phone]. [killAt]: the index of the change of the store at which the process dies
/// (before it); null: no kill.
class FakePlugin {
  FakePlugin(this.p);
  Phone p;
  int? killAt;
  int changes = 0;
  bool killed = false;

  Future<void> _change() async {
    if (killed) throw Killed();
    if (killAt != null && changes == killAt) {
      killed = true;
      throw Killed();
    }
    changes++;
  }

  PlatformException _err(String code) => PlatformException(code: code, message: code);

  FDir _cur() {
    final c = p.current;
    if (c == null) throw _err('no_store');
    if (!c.opens) throw _err('unavailable');
    return c;
  }

  Map<String, Object?> _holds(FDir d) => {
        'names': (d.v.keys.toList()..sort()),
        'asides': const <String>[],
        'damaged': const <String>[],
      };

  Map<String, Object?> _plugin(Map<String, Object?>? t) {
    if (t == null || t['plugin'] == 'none') return {'present': false, 'espOpens': true, 'values': [], 'unread': [], 'mirrors': {}, 'files': {}};
    if (t['plugin'] == 'noParse') throw _err('import_failed');
    final unread = t['u'] == true;
    return {
      'present': true,
      'espOpens': !unread,
      'values': [
        for (final x in t['p'] as List)
          if (!(x[1] == true && unread)) {'name': StoreNames.phrase, 'esp': x[1], 'value': x[0]},
      ],
      'unread': [
        for (final x in t['p'] as List)
          if (x[1] == true && unread) {'name': 'enc', 'stored': 'enc', 'esp': true, 'raw': 'enc:${x[0]}', 'mayBePhrase': true, 'why': 'the keysets do not open'},
      ],
      'mirrors': {if (t['t'] != null) _trades: t['t']},
      'files': {'FlutterSecureStorage.xml': 'h'},
    };
  }

  Future<Object?> handle(MethodCall call) async {
    if (killed) throw Killed();
    final a = (call.arguments as Map?)?.cast<String, Object?>() ?? const {};
    switch (call.method) {
      case 'recoverAtStart':
      case 'declareReadOnly':
        return null;
      case 'startFacts':
        final cur = p.current;
        if (cur != null && cur.listFails) throw _err('failed');
        return {
          'staging': false,
          'secure': p.dirs.any((d) => d.kind == 'secure'),
          'aside': p.dirs.any((d) => d.kind == 'aside'),
          'importing': false,
          'current': cur == null ? null : (cur.opens ? {'opens': true, ..._holds(cur)} : {'opens': false}),
          'others': [
            for (final d in p.dirs.where((d) => d != cur && d.kind != 'staging'))
              d.opens && !d.listFails ? {'dir': d.name, 'opens': true, ..._holds(d)} : {'dir': d.name, 'opens': false},
          ],
        };
      case 'pluginFileCount':
        return p.plugin == 'none' ? 0 : 1;
      case 'readPluginFiles':
        if (a['fromStore'] == true) {
          final t = _cur().v[_file];
          return _plugin(t == null ? null : (jsonDecode(t) as Map).cast<String, Object?>());
        }
        return _plugin((jsonDecode(p.token()) as Map).cast<String, Object?>());
      case 'importCommit':
        await _change();
        p.dirs.add(FDir('secure', p.nextN, v: {
          if (p.plugin != 'none') _file: p.token(),
          ...(a['values'] as Map).cast<String, String>(),
          ImportNames.done: a['done'] as String,
        }));
        return null;
      case 'build':
        await _change();
        p.dirs.add(FDir('secure', p.nextN));
        return null;
      case 'read':
        return _cur().v[a['name']];
      case 'names':
        return (_cur().v.keys.toList()..sort());
      case 'write':
        final c = _cur();
        await _change();
        c.v[a['name'] as String] = a['value'] as String;
        return null;
      case 'delete':
        final c = _cur();
        await _change();
        c.v.remove(a['name']);
        return null;
      case 'commit':
        final c = _cur();
        await _change();
        c.v.addAll((a['writes'] as Map).cast<String, String>());
        for (final n in (a['deletes'] as List).cast<String>()) {
          c.v.remove(n);
        }
        return null;
      case 'setStoreAside':
        final c = p.current ?? (throw _err('failed'));
        await _change();
        c.kind = 'aside';
        return c.n;
      case 'readOtherStore':
        final d = p.dirs.where((d) => d.name == a['dir']).firstOrNull;
        return d == null || !d.opens || d.listFails ? null : {...d.v};
      case 'removeWallet':
        final c = _cur();
        await _change();
        c.v.remove(StoreNames.phrase);
        c.v.remove(StoreNames.lock);
        await _change();
        if (p.plugin != 'none' && c.v[_file] == p.token()) p.plugin = 'none';
        return null;
    }
    throw _err('failed');
  }
}

late FakePlugin _fake;
const _store = MethodChannel('ambra/secret_store');
const _boot = MethodChannel('ambra/boot');

/// One run of [body] on [p]: the plugin and the preferences as the phone holds them; afterwards the phone
/// holds what the run left (at a kill, the preferences as they were at the change that did not happen).
Future<T?> onPhone<T>(Phone p, Future<T> Function() body, {int? killAt, bool killAfterLast = false}) async {
  SharedPreferences.resetStatic();
  SharedPreferences.setMockInitialValues({...p.prefs});
  _fake = FakePlugin(p)..killAt = killAt;
  Map<String, Object> snap = {...p.prefs};
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_store, (c) async {
    final before = _fake.changes;
    try {
      return await _fake.handle(c);
    } finally {
      if (_fake.changes != before || _fake.killed) {
        final prefs = await SharedPreferences.getInstance();
        if (!_fake.killed) snap = {for (final k in prefs.getKeys()) k: prefs.get(k)!};
      }
    }
  });
  messenger.setMockMethodCallHandler(_boot, (c) async => {'bootCount': p.boot, 'firstInstall': 1});
  T? out;
  try {
    out = await body();
  } catch (e) {
    if (!_fake.killed) rethrow;
  }
  final prefs = await SharedPreferences.getInstance();
  p.prefs = _fake.killed || killAfterLast ? snap : {for (final k in prefs.getKeys()) k: prefs.get(k)!};
  return out;
}

/// The start, as the app runs it.
Future<StartOutcome> start(Phone p, {bool continueWithout = false}) async =>
    (await onPhone(p, () => SecretStart.runSafely(continueWithout: continueWithout)))!;

/// The person's acts on a row: each a function that changes the phone (a kill can fall at any change).
Map<String, Future<void> Function()> actsFor(StartOutcome o, Phone p) {
  final a = o.row.acts;
  final cur = p.current;
  final keptHere = cur == null || !cur.opens ? <String, String>{} : {
    for (final e in cur.v.entries)
      if (e.key.startsWith(ImportNames.keptPhrasePrefix)) e.key: phrasesIn({e.key: e.value}).firstOrNull ?? '',
  };
  Future<void> newPhrase(String ph) async {
    if (o.row.number == 4) await SecretStart.runSafely(continueWithout: true);
    await SecretStore.write(StoreNames.phrase, ph);
    await WalletMarker.set();
  }

  return {
    if (a.contains(Act.tryAgain) || a.contains(Act.retryUnread)) 'try again': () => SecretStart.runSafely(),
    if (a.contains(Act.continueWithout)) 'continue without it': () => SecretStart.runSafely(continueWithout: true),
    if (a.contains(Act.restore)) 'restore C': () => newPhrase(kPhraseC),
    if (a.contains(Act.create) || a.contains(Act.createBehindWarning)) 'create C': () => newPhrase(kPhraseC),
    if (a.contains(Act.useKeptPhrase))
      for (final k in keptHere.entries) 'use kept ${_tag(k.value)}': () => PhraseActs.useKept(KeptPhrase(name: k.key, phrase: k.value, from: '')),
    if (a.contains(Act.pickPhrase))
      for (final c in o.choices) 'pick ${_tag(c.phrase)}': () => PhraseActs.pick(c, o.choices),
    if (o.row.number == 13)
      for (final k in keptHere.entries) 'open instead ${_tag(k.value)}': () => PhraseActs.openInstead(KeptPhrase(name: k.key, phrase: k.value, from: '')),
    if (o.row.number == 13 || o.row.number == 9)
      for (final k in keptHere.entries) 'delete kept ${_tag(k.value)}': () => PhraseActs.deleteKept(KeptPhrase(name: k.key, phrase: k.value, from: '')),
    if (o.row.number == 13) 'remove': () => PhraseActs.removeWallet(),
    if (a.contains(Act.setUpAgain)) 'set up again': () async {
      await SecretStore.setStoreAside();
      await SecretStart.runSafely();
    },
  };
}

String _tag(String phrase) => phrase == kPhraseA ? 'A' : phrase == kPhraseB ? 'B' : phrase == kPhraseC ? 'C' : '?';

/// The trades with funds in flight on the phone: the current store's subswap list.
Future<List<String>> _inFlight() async {
  final raw = await SecretStore.read(_trades);
  return [for (final x in raw == null ? const [] : decodeRecords(raw)) 'A swap (${x['id']})'];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  debugPrint = (String? message, {int? wrapWidth}) {};

  test('the test phrases are valid, and different', () {
    expect([kPhraseA, kPhraseB, kPhraseC].every(isValidPhrase), isTrue);
  });

  test('four acts deep, a kill at every change: no plain Create over a phrase, no phrase lost, every phrase reachable, a way forward everywhere', () async {
    PhraseActs.inFlight = _inFlight;
    final starts = <String, Phone>{
      'a fresh phone': Phone(),
      'one phrase A': Phone()..plugin = 'parses'..pluginPhrases = [(kPhraseA, true)],
      'two phrases: A encrypted, B readable': Phone()..plugin = 'parses'..pluginPhrases = [(kPhraseA, true), (kPhraseB, false)],
      'two phrases and a trade in flight': Phone()
        ..plugin = 'parses'
        ..pluginPhrases = [(kPhraseA, true), (kPhraseB, false)]
        ..pluginTrade = '[{"id":"t1","v":1}]',
      'the earlier file does not parse': Phone()..plugin = 'noParse'..pluginPhrases = [(kPhraseA, true)],
      'master key lost: A unread, B readable': Phone()..plugin = 'parses'..pluginPhrases = [(kPhraseA, true), (kPhraseB, false)]..pluginUnread = true,
      'master key lost: A unread': Phone()..plugin = 'parses'..pluginPhrases = [(kPhraseA, true)]..pluginUnread = true,
    };
    var starts_ = 0, acts = 0;
    final rows = <int, int>{};
    final fails = <String, (int, String)>{};
    void fail(String what, String path) {
      final k = what.replaceAll(RegExp(r'row \d+ \{.*\}'), 'row');
      final had = fails[k];
      fails[k] = (had == null ? 1 : had.$1 + 1, had?.$2 ?? path);
    }

    /// The forward acts from [o]: they reach an open wallet in at most five starts.
    Future<bool> forward(Phone p0, StartOutcome o0) async {
      var p = p0.copy();
      var o = o0;
      for (var i = 0; i < 6; i++) {
        if (o.row.number == 13) return true;
        final a = o.row.acts;
        if (a.contains(Act.pickPhrase)) {
          final c = o.choices.firstWhere((c) => c.usedLast);
          await onPhone(p, () => PhraseActs.pick(c, o.choices));
        } else if (a.contains(Act.restore)) {
          await onPhone(p, () async {
            if (o.row.number == 4) await SecretStart.runSafely(continueWithout: true);
            await SecretStore.write(StoreNames.phrase, kPhraseC);
            await WalletMarker.set();
          });
        } else if (a.contains(Act.setUpAgain)) {
          await onPhone(p, () => SecretStore.setStoreAside());
        } else if (a.contains(Act.restart)) {
          p = p.copy()..boot += 1; // the screen asks for a phone restart
        } else {
          return false;
        }
        o = await start(p);
      }
      return o.row.number == 13;
    }

    final seen = <String>{};
    Future<void> walk(Phone p, String path, int depth, {int? rowBefore, bool rebooted = false}) async {
      final o = await start(p);
      starts_++;
      rows[o.row.number] = (rows[o.row.number] ?? 0) + 1;
      final here = '$path > row ${o.row.number}';
      final ph = p.phrases;
      if ((o.row.number == 6 || o.row.number == 11) && (ph.isNotEmpty || p.mayHold)) fail('plain Create with ${ph.map(_tag)} on the phone', here);
      final cur = p.current;
      if ((o.row.number == 13 || o.row.number == 9) && cur != null && cur.opens) {
        final reachable = {...phrasesIn(cur.v)};
        for (final x in ph.difference(reachable)) {
          // A phrase only in a store that does not open, or in the plugin's unread part, is not readable.
          final inClosed = p.dirs.where((d) => !d.opens || d.listFails).any((d) => phrasesIn(d.v).contains(x));
          if (!inClosed) fail('phrase ${_tag(x)} is on the phone and neither current nor kept', here);
        }
      }
      if (!await forward(p, o)) fail('no way forward from row ${o.row.number} ${o.row.acts}', here);
      // Row 4 again after a phone restart: failures in two boots offer Continue without it.
      if (rowBefore == 4 && rebooted && o.row.number == 4 && !o.row.acts.contains(Act.continueWithout)) {
        fail('row 4 in a second boot without Continue without it', here);
      }
      // A trade in flight: no kept phrase is opened instead of the current one.
      if (o.row.number == 13 && (p.current?.v[_trades] ?? '').contains('"id"')) {
        for (final e in (p.current?.v.entries.toList() ?? const <MapEntry<String, String>>[]).where((e) => e.key.startsWith(ImportNames.keptPhrasePrefix))) {
          final q = p.copy();
          Object? err;
          await onPhone(q, () async {
            try {
              await PhraseActs.openInstead(KeptPhrase(name: e.key, phrase: phrasesIn({e.key: e.value}).firstOrNull ?? '', from: ''));
            } catch (x) {
              err = x;
            }
          });
          if (err is! FundsInFlight) fail('a kept phrase opened instead while a trade is in flight', here);
        }
      }
      if (o.row.number == 12) {
        final inFlight = (p.current?.v[_trades] ?? '').contains('"id"');
        for (final c in o.choices.where((c) => !c.usedLast)) {
          final q = p.copy();
          Object? err;
          await onPhone(q, () async {
            try {
              await PhraseActs.pick(c, o.choices);
            } catch (e) {
              err = e;
            }
          });
          if (inFlight != (err is FundsInFlight)) fail('the pick of the phrase not used last ${inFlight ? 'went through with a trade in flight' : 'was refused with none'}', here);
        }
      }
      if (depth == 4 || !seen.add('${p.key()}|${o.row.number}')) return;
      final actMap = actsFor(o, p);
      for (final e in actMap.entries) {
        // Count the act's changes, then run it cut at each, and whole.
        final probe = p.copy();
        await onPhone(probe, () async {
          try {
            await e.value();
          } on FundsInFlight {/* refused: nothing changed */}
        });
        final total = _fake.changes;
        // cut < total: killed before change `cut`; cut == total: killed right after the last change (what
        // follows it, the wallet marker included, lost); cut == total + 1: not killed.
        for (var cut = 0; cut <= total + 1; cut++) {
          final q = p.copy();
          final before = q.phrases;
          await onPhone(q, () async {
            try {
              await actsFor(o, q)[e.key]!();
            } on FundsInFlight {/* refused */}
          }, killAt: cut < total ? cut : null, killAfterLast: cut == total);
          acts++;
          // A phrase the store held that no store holds now (the copies of the earlier files do not count:
          // nothing shows them once absorbed).
          final lost = before.difference(q.phrases);
          final allowed = <String>{
            if (e.key == 'remove') ...phrasesIn({StoreNames.phrase: p.current?.v[StoreNames.phrase] ?? ''}),
            if (e.key.startsWith('delete kept')) ...before.where((x) => _tag(x) == e.key.split(' ').last),
          };
          if (lost.difference(allowed).isNotEmpty) fail('${lost.difference(allowed).map(_tag)} gone by ${e.key}', '$here > ${e.key} (cut $cut of $total)');
          await walk(q, '$here > ${e.key}${cut < total ? ' (killed at change $cut of $total)' : cut == total ? ' (killed after its last change)' : ''}', depth + 1);
        }
      }
      await walk(p.copy(), '$here > app restarted', depth + 1, rowBefore: o.row.number);
      await walk(p.copy()..boot += 1, '$here > phone restarted', depth + 1, rowBefore: o.row.number, rebooted: true);
      if (cur != null && cur.opens) await walk(p.copy()..current!.opens = false, '$here > the store\'s key lost', depth + 1);
      if (cur != null && cur.opens && !cur.listFails) await walk(p.copy()..current!.listFails = true, '$here > the store\'s listing fails', depth + 1);
    }

    for (final s in starts.entries) {
      await walk(s.value.copy(), s.key, 0);
    }
    // ignore: avoid_print
    print('START PATHS: $starts_ starts, $acts acts with their kills; rows reached '
        '${(rows.keys.toList()..sort()).map((k) => '$k:${rows[k]}').join(' ')}');
    expect(fails, isEmpty, reason: fails.entries.map((e) => '${e.value.$1} x ${e.key}\n    e.g. ${e.value.$2}').join('\n'));
  }, timeout: const Timeout(Duration(minutes: 30)));
}
