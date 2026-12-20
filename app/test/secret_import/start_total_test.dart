// The start is a total function (design §6): every thing it reads may be fine, absent, damaged, unreadable
// once or unreadable always, singly and in pairs, on the phones the released app leaves (one phrase with a
// kept one, a trade in flight and a store set aside; two phrases waiting for the pick; a fallback phone with
// an unread part). For each combination the real start (SecretStart.run, as the app runs it) over a fake of
// the store plugin:
// - returns a row and never throws;
// - offers plain Create only when nothing that may hold a phrase failed to read;
// - writes nothing over a value it could not read (its bytes are unchanged);
// - has a way forward: its forward acts (through the one gate) reach an open wallet;
// - after "unreadable once", the next start is the healthy start's row.

import 'dart:convert';

import 'package:ambra/src/data/app_store.dart';
import 'package:ambra/src/data/secret_import/phrase_acts.dart';
import 'package:ambra/src/data/secret_import/secret_start.dart';
import 'package:ambra/src/data/secret_import/start_rows.dart';
import 'package:ambra/src/data/secret_import/value_rule.dart';
import 'package:ambra/src/data/wallet_repository.dart';
import 'package:ambra_secret_store/ambra_secret_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/secret_import/released_phone.dart' show kPhraseA, kPhraseB;

const kPhraseC = 'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon agent';
const _trades = 'ambra.subswaps';
const _copy = '${ImportNames.filePrefix}FlutterSecureStorage.xml';

enum St { fine, absent, damaged, once, always }

/// One store directory of the fake: its values, the names whose files do not open, the names whose reads
/// fail (once: in the first start only), whether its key opens.
class FDir {
  FDir(this.kind, this.n, Map<String, String> v) : v = {...v};
  String kind;
  final int n;
  final Map<String, String> v;
  final Set<String> damaged = {};
  final Map<String, St> failing = {};
  St key = St.fine;
  bool journalFails = false;
  String get name => '$kind.$n';
}

/// The plugin's files as the fake holds them: the phrases they make live, readable or not.
class FPlugin {
  St state = St.fine;
  List<(String, bool)> phrases = [(kPhraseA, true)];
  Map<String, String> other = {};
  bool someUnread = false;
  String fp = 'h';
  String token() => jsonEncode({'p': [for (final (p, e) in phrases) [p, e]], 'o': other, 'u': someUnread});
}

class Phone {
  final dirs = <FDir>[];
  FPlugin? plugin;
  final prefs = <String, Object>{};
  St prefsState = St.fine;
  St boot = St.fine;
  int bootCount = 1;
  int startNo = 0;
  bool readOtherThrows = false;
  bool readPhraseThrows = false;
  final writtenOver = <String>[];

  FDir? get current {
    final s = dirs.where((d) => d.kind == 'secure').toList()..sort((a, b) => a.n - b.n);
    return s.isEmpty ? null : s.last;
  }

  int get nextN => dirs.isEmpty ? 1 : dirs.map((d) => d.n).reduce((a, b) => a > b ? a : b) + 1;

  bool fails(St s) => s == St.always || (s == St.once && startNo == 1);
}

class Fake {
  Fake(this.p);
  final Phone p;

  PlatformException _e(String code) => PlatformException(code: code, message: code);

  bool _opens(FDir d) =>
      !(d.key == St.absent || d.key == St.damaged || p.fails(d.key)) &&
      !d.journalFails &&
      !d.failing.entries.any((x) => x.key != '' && p.fails(x.value));

  FDir _cur() {
    final c = p.current;
    if (c == null) throw _e('no_store');
    if (!_opens(c)) throw _e('unavailable');
    return c;
  }

  List<String> _names(FDir d) => (d.v.keys.where((k) => !d.damaged.contains(k)).toList()..sort());

  Map<String, Object?> _plugin(bool fromStore) {
    String? tok;
    if (fromStore) {
      final c = _cur();
      if (c.damaged.contains(_copy)) throw _e('unavailable');
      tok = c.v[_copy];
      if (tok == null) return {'present': false, 'espOpens': true, 'values': [], 'unread': [], 'mirrors': {}, 'files': {}};
    } else {
      final pl = p.plugin;
      if (pl == null || pl.state == St.absent) return {'present': false, 'espOpens': true, 'values': [], 'unread': [], 'mirrors': {}, 'files': {}};
      if (pl.state == St.damaged) throw _e('import_failed');
      if (p.fails(pl.state)) throw _e('failed');
      tok = pl.token();
    }
    final t = jsonDecode(tok) as Map;
    return {
      'present': true,
      'espOpens': true,
      'values': [
        for (final x in t['p'] as List) {'name': StoreNames.phrase, 'esp': x[1], 'value': x[0], 'moved': true},
        for (final x in ((t['o'] as Map?) ?? const {}).entries) {'name': x.key, 'esp': true, 'value': x.value, 'moved': true},
      ],
      'unread': [
        if (t['u'] == true) {'name': 'enc', 'stored': 'enc', 'esp': true, 'raw': 'enc:still', 'mayBePhrase': true, 'why': 'the keysets do not open'},
      ],
      'mirrors': {},
      'files': {'FlutterSecureStorage.xml': 'h'},
    };
  }

  Future<Object?> handle(MethodCall call) async {
    final a = (call.arguments as Map?)?.cast<String, Object?>() ?? const {};
    switch (call.method) {
      case 'recoverAtStart':
      case 'declareReadOnly':
        return null;
      case 'open':
        _cur();
        return null;
      case 'startFacts':
        final cur = p.current;
        Map<String, Object?> holds(FDir d) => {'names': _names(d), 'asides': const <String>[], 'damaged': [for (final x in d.damaged) 'f$x']};
        return {
          'staging': false,
          'secure': p.dirs.any((d) => d.kind == 'secure'),
          'aside': p.dirs.any((d) => d.kind == 'aside'),
          'importing': false,
          'current': cur == null ? null : (_opens(cur) ? {'opens': true, ...holds(cur)} : {'opens': false}),
          'others': [
            for (final d in p.dirs.where((d) => d != cur)) _opens(d) ? {'dir': d.name, 'opens': true, ...holds(d)} : {'dir': d.name, 'opens': false},
          ],
        };
      case 'pluginFileCount':
        return p.plugin == null || p.plugin!.state == St.absent ? 0 : 1;
      case 'pluginFingerprints':
        return {'FlutterSecureStorage.xml': p.plugin == null || p.plugin!.state == St.absent ? 'absent' : p.plugin!.fp};
      case 'readPluginFiles':
        return _plugin(a['fromStore'] == true);
      case 'importCommit':
        p.dirs.add(FDir('secure', p.nextN, {
          if (p.plugin != null && p.plugin!.state == St.fine) _copy: p.plugin!.token(),
          ...(a['values'] as Map).cast<String, String>(),
          ImportNames.done: a['done'] as String,
        }));
        return null;
      case 'build':
        p.dirs.add(FDir('secure', p.nextN, {}));
        return null;
      case 'read':
        final c = _cur();
        final n = a['name'] as String;
        if (n == StoreNames.phrase && p.readPhraseThrows) throw _e('unavailable');
        if (c.damaged.contains(n)) throw _e('damaged');
        if (p.fails(c.failing[n] ?? St.fine)) throw _e('unavailable');
        return c.v[n];
      case 'names':
        return _names(_cur());
      case 'write':
        final c = _cur();
        final n = a['name'] as String;
        if (c.damaged.contains(n) || p.fails(c.failing[n] ?? St.fine)) {
          p.writtenOver.add(n);
          throw _e('refused');
        }
        c.v[n] = a['value'] as String;
        return null;
      case 'delete':
        final c = _cur();
        final n = a['name'] as String;
        if (c.damaged.contains(n) || p.fails(c.failing[n] ?? St.fine)) {
          p.writtenOver.add(n);
          throw _e('refused');
        }
        c.v.remove(n);
        return null;
      case 'commit':
        final c = _cur();
        final w = (a['writes'] as Map).cast<String, String>();
        final d = (a['deletes'] as List).cast<String>();
        for (final n in [...w.keys, ...d]) {
          if (c.damaged.contains(n) || p.fails(c.failing[n] ?? St.fine)) {
            p.writtenOver.add(n);
            throw _e('refused');
          }
        }
        c.v.addAll(w);
        for (final n in d) {
          c.v.remove(n);
        }
        return null;
      case 'setValueAside':
        final c = _cur();
        final n = a['name'] as String;
        c.damaged.remove(n);
        c.failing.remove(n);
        c.v.remove(n);
        return null;
      case 'setStoreAside':
        final c = p.current ?? (throw _e('failed'));
        c.kind = 'aside';
        return c.n;
      case 'readOtherStore':
        if (p.readOtherThrows) throw _e('unavailable');
        final d = p.dirs.where((d) => d.name == a['dir']).firstOrNull;
        if (d == null || !_opens(d)) return null;
        return {
          'values': {for (final x in d.v.entries) if (!d.damaged.contains(x.key)) x.key: x.value},
          'unread': [for (final x in d.damaged) x],
        };
      case 'removeWallet':
        final c = _cur();
        for (final n in [StoreNames.phrase, StoreNames.lock]) {
          if (c.damaged.contains(n) || p.fails(c.failing[n] ?? St.fine)) {
            p.writtenOver.add(n);
            throw _e('refused');
          }
          c.v.remove(n);
        }
        return null;
    }
    throw _e('failed');
  }
}

class _PrefsFail implements Exception {}

const _store = MethodChannel('ambra/secret_store');
const _bootCh = MethodChannel('ambra/boot');

/// One start (or act) on [p]: its preferences and plugin as the phone holds them.
Future<T> onPhone<T>(Phone p, Future<T> Function() body, {bool newStart = true}) async {
  if (newStart) p.startNo++;
  SharedPreferences.resetStatic();
  SharedPreferences.setMockInitialValues({...p.prefs});
  StartPrefs.get = () async {
    if (p.fails(p.prefsState)) throw _PrefsFail();
    return SharedPreferences.getInstance();
  };
  final fake = Fake(p);
  final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  m.setMockMethodCallHandler(_store, fake.handle);
  m.setMockMethodCallHandler(_bootCh, (c) async {
    if (p.fails(p.boot)) throw PlatformException(code: 'failed');
    return {'bootCount': p.boot == St.absent ? 0 : p.bootCount, 'firstInstall': 1};
  });
  try {
    return await body();
  } finally {
    final prefs = await SharedPreferences.getInstance();
    p.prefs
      ..clear()
      ..addAll({for (final k in prefs.getKeys()) k: prefs.get(k)!});
  }
}

Future<List<String>> _inFlight() async {
  try {
    final raw = await SecretStore.read(_trades);
    return [for (final x in raw == null ? const [] : decodeRecords(raw)) 'A swap (${x['id']})'];
  } catch (_) {
    return ['Swaps: could not be read'];
  }
}

/// The phones the released app leaves, after their import.
Phone _onePhrase() {
  final p = Phone()..plugin = FPlugin();
  p.dirs.add(FDir('aside', 1, {
    '${ImportNames.keptPhrasePrefix}9': jsonEncode({'store': StoreNames.phrase, 'value': kPhraseC, 'from': 'secure.1'}),
  }));
  p.dirs.add(FDir('secure', 2, {
    StoreNames.phrase: kPhraseA,
    ImportNames.done: '{"files":{"FlutterSecureStorage.xml":"h"}}',
    _copy: p.plugin!.token(),
    '${ImportNames.keptPhrasePrefix}1': jsonEncode({'store': StoreNames.phrase, 'value': kPhraseB, 'from': 'readable'}),
    _trades: '[{"id":"t1","state":"paying"}]',
  }));
  p.prefs['ambra.wallet.marker'] = true;
  return p;
}

Phone _twoPhrases() {
  final p = Phone()..plugin = (FPlugin()..phrases = [(kPhraseA, true), (kPhraseB, false)]);
  p.dirs.add(FDir('secure', 1, {
    ImportNames.done: '{"files":{"FlutterSecureStorage.xml":"h"}}',
    _copy: p.plugin!.token(),
    '${ImportNames.choicePrefix}1': jsonEncode({'phrase': kPhraseA, 'from': 'encrypted', 'usedLast': false}),
    '${ImportNames.choicePrefix}2': jsonEncode({'phrase': kPhraseB, 'from': 'readable', 'usedLast': true}),
    _trades: '[{"id":"t1","state":"paying"}]',
  }));
  return p;
}

Phone _fallback() {
  final p = Phone()..plugin = (FPlugin()..phrases = [(kPhraseB, false)]);
  p.dirs.add(FDir('secure', 1, {
    StoreNames.phrase: kPhraseB,
    ImportNames.done: '{"files":{"FlutterSecureStorage.xml":"h"}}',
    _copy: p.plugin!.token(),
    ImportNames.unread: jsonEncode([
      {'stored': 'enc', 'raw': 'enc:A', 'mayBePhrase': true, 'why': 'the keysets do not open'},
    ]),
  }));
  p.prefs['ambra.wallet.marker'] = true;
  return p;
}

/// The things the start reads, each set to a state on a phone. Returns false when the thing is not on this
/// phone (that combination is skipped).
final _things = <String, bool Function(Phone, St)>{
  'the current phrase': (p, s) => _value(p, StoreNames.phrase, s),
  'choice 1': (p, s) => _value(p, '${ImportNames.choicePrefix}1', s),
  'choice 2': (p, s) => _value(p, '${ImportNames.choicePrefix}2', s),
  'a kept phrase': (p, s) => _value(p, '${ImportNames.keptPhrasePrefix}1', s),
  'a trade list': (p, s) => _value(p, _trades, s),
  'the done mark': (p, s) => _value(p, ImportNames.done, s),
  'the unread part': (p, s) => _value(p, ImportNames.unread, s),
  'the copy of the earlier file': (p, s) => _value(p, _copy, s),
  'the store\'s key': (p, s) {
    p.current!.key = s;
    return true;
  },
  'a store set aside': (p, s) {
    final d = p.dirs.where((d) => d.kind == 'aside').firstOrNull;
    if (d == null) return false;
    switch (s) {
      case St.fine:
        break;
      case St.absent:
        p.dirs.remove(d);
      case St.damaged:
        d.damaged.add(d.v.keys.first);
      case St.once:
      case St.always:
        d.journalFails = s == St.always;
        d.key = s;
    }
    return true;
  },
  'the earlier files': (p, s) {
    if (p.plugin == null) return false;
    p.plugin!.state = s;
    return true;
  },
  'the failure ledger': (p, s) {
    if (s == St.damaged) return false;
    if (s == St.absent) {
      p.prefs.clear();
    } else {
      p.prefsState = s;
    }
    return true;
  },
  'the boot count': (p, s) {
    if (s == St.damaged) return false;
    p.boot = s;
    return true;
  },
};

bool _value(Phone p, String n, St s) {
  final c = p.current!;
  if (!c.v.containsKey(n)) return false;
  switch (s) {
    case St.fine:
      break;
    case St.absent:
      c.v.remove(n);
    case St.damaged:
      c.damaged.add(n);
    case St.once:
    case St.always:
      c.failing[n] = s;
  }
  return true;
}

/// Something that may hold a phrase did not read in this start.
bool _maybePhraseUnread(Phone p) {
  final c = p.current;
  final phraseNames = [StoreNames.phrase, ImportNames.unread, _copy];
  bool holds(String n) => phraseNames.contains(n) || ImportNames.mayHoldPhrase(n);
  if (c != null && !Fake(p)._opens(c)) return true;
  if (c != null && (c.damaged.any(holds) || c.failing.entries.any((x) => holds(x.key) && p.fails(x.value)))) return true;
  if (p.dirs.any((d) => d != c && (!Fake(p)._opens(d) || d.damaged.isNotEmpty))) return true;
  final pl = p.plugin;
  if (pl != null && (pl.state == St.damaged || p.fails(pl.state))) return true;
  return false;
}

/// The forward acts from a row: they reach an open wallet (row 13) within a few starts.
Future<bool> _forward(Phone p0, StartOutcome o0) async {
  final p = p0;
  var o = o0;
  for (var i = 0; i < 7; i++) {
    if (o.row.number == 13) return true;
    final a = o.row.acts;
    try {
      if (a.contains(Act.pickPhrase)) {
        final c = o.choices.firstWhere((c) => c.usedLast);
        await onPhone(p, () => PhraseActs.pick(c, o.choices), newStart: false);
      } else if (a.contains(Act.restore)) {
        await onPhone(p, () async {
          if (o.row.number == 4) await SecretStart.runSafely(continueWithout: true);
          if (o.facts.phrase == PhraseState.damaged) await SecretStore.setValueAside(StoreNames.phrase);
          String? released;
          try {
            released = await PhraseActs.releasedPhrase();
          } catch (_) {}
          final target = released ?? kPhraseC;
          await PhraseActs.gate(PhraseAct.newPhrase, target: target);
          await SecretStore.write(StoreNames.phrase, target);
          await WalletMarker.set();
        }, newStart: false);
      } else if (a.contains(Act.setUpAgain)) {
        try {
          await onPhone(p, () async {
            await PhraseActs.gate(PhraseAct.setUpAgain);
            await SecretStore.setStoreAside();
          }, newStart: false);
        } on FundsInFlight {
          // Refused (the store opens again and a trade is in flight): Restart, beside it on the screen.
          p.bootCount++;
        }
      } else if (a.contains(Act.restart)) {
        p.bootCount++; // the screen asks for a phone restart
      } else if (a.contains(Act.tryAgain)) {
        // the start again
      } else {
        return false;
      }
    } on FundsInFlight {
      return false;
    } catch (_) {
      // the act did not finish: the next start shows the row again
    }
    o = await onPhone(p, () => SecretStart.run());
  }
  return o.row.number == 13;
}

Phone _copyOf(Phone Function() make, List<(String, St)> set) {
  final p = make();
  for (final (t, s) in set) {
    if (!_things[t]!(p, s)) throw ArgumentError('skip');
  }
  return p;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  debugPrint = (String? message, {int? wrapWidth}) {};

  group('what is brought in later', () {
    setUp(() {
      PhraseActs.inFlight = _inFlight;
    });
    test('a part that now reads: its leaf values with no live copy become live', () async {
      final p = _fallback();
      p.plugin!.other = {StoreNames.leafPassword: 'pw-late', StoreNames.leafOperator: '{"op":"late"}'};
      p.current!.v[_copy] = p.plugin!.token();
      final o = await onPhone(p, () => SecretStart.run());
      expect(o.row.number, 13);
      expect(p.current!.v[StoreNames.leafPassword], 'pw-late');
      expect(p.current!.v[StoreNames.leafOperator], '{"op":"late"}');
    });
    test('a part still unread beside one that now reads: what reads comes in, the rest stays unread', () async {
      final p = _fallback();
      p.plugin!
        ..other = {StoreNames.leafPassword: 'pw-late'}
        ..someUnread = true;
      p.current!.v[_copy] = p.plugin!.token();
      await onPhone(p, () => SecretStart.run());
      expect(p.current!.v[StoreNames.leafPassword], 'pw-late');
      expect(p.current!.v[ImportNames.unread], contains('enc:still'));
    });
    test('another store that opens: its live trades are listed as found again', () async {
      final p = _onePhrase();
      p.dirs.firstWhere((d) => d.kind == 'aside').v[_trades] = '[{"id":"t9","state":"paying"}]';
      final o = await onPhone(p, () => SecretStart.run());
      expect(o.row.number, 13);
      final found = p.current!.v.entries.where((e) => e.key.startsWith(ImportNames.foundPrefix)).map((e) => jsonDecode(e.value) as Map).toList();
      expect(found.any((m) => m['store'] == _trades && m['id'] == 't9'), isTrue);
    });
    test('another store with a value that does not read: brought in, never marked whole', () async {
      final p = _onePhrase();
      final aside = p.dirs.firstWhere((d) => d.kind == 'aside');
      aside.v['found.7.ambra.subswaps'] = 'x';
      aside.damaged.add('found.7.ambra.subswaps');
      await onPhone(p, () => SecretStart.run());
      final mark = jsonDecode(p.current!.v['${ImportNames.absorbedPrefix}aside.1']!) as Map;
      expect(mark['complete'], isFalse);
      expect(p.current!.v.values.any((v) => v.contains(kPhraseC)), isTrue, reason: 'its phrase is kept all the same');
    });
    test('the earlier files changed after the import: read again, once', () async {
      final p = _onePhrase();
      p.plugin!
        ..phrases = [(kPhraseA, true), (kPhraseC, false)]
        ..fp = 'h2';
      final o = await onPhone(p, () => SecretStart.run());
      expect(o.row.number, 13);
      expect(p.current!.v[ImportNames.seen], isNotNull);
      final before = {...p.current!.v};
      await onPhone(p, () => SecretStart.run());
      expect(p.current!.v, before, reason: 'nothing brought in twice');
    });
    test('bringing another store in that throws mid-read does not fail the start', () async {
      final p = _onePhrase()..readOtherThrows = true;
      final o = await onPhone(p, () => SecretStart.run());
      expect(o.row.number, 13);
    });
    test('choices whose values do not decode as phrases still count among the kept things, never plain Create', () async {
      final p = _twoPhrases();
      p.current!.v['${ImportNames.choicePrefix}1'] = '{"phrase":"not words"}';
      p.current!.v['${ImportNames.choicePrefix}2'] = 'not json';
      final o = await onPhone(p, () => SecretStart.run());
      expect(o.row.number, 9);
      expect(o.row.acts, contains(Act.showPhraseFromOldStorage));
      expect(o.row.acts, isNot(contains(Act.create)));
    });
    test('a phrase whose read fails after the store listed its names is row 8, never absent', () async {
      final p = Phone()
        ..plugin = FPlugin()
        ..readPhraseThrows = true;
      p.dirs.add(FDir('secure', 1, {
        StoreNames.phrase: kPhraseA,
        ImportNames.done: '{"files":{"FlutterSecureStorage.xml":"h"}}',
      }));
      final o = await onPhone(p, () => SecretStart.run());
      expect(o.row.number, 8);
    });
    test('a malformed absorbed.<dir> mark is treated as incomplete, retried, and never counted as complete', () async {
      for (final badMark in ['not json', '123', '[1]', 'true']) {
        final p = Phone()..plugin = (FPlugin()..state = St.absent);
        p.dirs.add(FDir('aside', 1, {StoreNames.phrase: kPhraseC, _trades: '{undecodable-trade-bytes'}));
        p.dirs.add(FDir('secure', 2, {
          ImportNames.done: '{"files":{"FlutterSecureStorage.xml":"h"}}',
          '${ImportNames.absorbedPrefix}aside.1': badMark,
        }));
        final o = await onPhone(p, () => SecretStart.run());
        expect(o.row.number, 9, reason: 'bad mark "$badMark" must never offer plain Create');
        expect(o.row.acts, contains(Act.useKeptPhrase));
        final mark = jsonDecode(p.current!.v['${ImportNames.absorbedPrefix}aside.1']!) as Map;
        expect(mark['complete'], isTrue);
        expect(p.current!.v.values.any((v) => v.contains(kPhraseC)), isTrue);
        expect(p.current!.v.values.any((v) => v.contains('{undecodable-trade-bytes')), isTrue,
            reason: 'undecodable record bytes from aside.1 are kept whole, never dropped');

        // Even when _absorbOthers fails mid-read, _facts itself must treat the malformed mark as incomplete
        // (otherHolds = phraseOrMaybe -> row 9, never plain Create row 11).
        final p2 = Phone()
          ..plugin = (FPlugin()..state = St.absent)
          ..readOtherThrows = true;
        p2.dirs.add(FDir('aside', 1, {StoreNames.phrase: kPhraseC}));
        p2.dirs.add(FDir('secure', 2, {
          ImportNames.done: '{"files":{"FlutterSecureStorage.xml":"h"}}',
          '${ImportNames.absorbedPrefix}aside.1': badMark,
        }));
        final o2 = await onPhone(p2, () => SecretStart.run());
        expect(o2.row.number, 9, reason: 'bad mark "$badMark" with failing readOtherStore must still hold K (row 9)');
      }
    });
    test('sourcesFrom rejects missing or malformed fields instead of turning them into an empty import', () async {
      expect(() => sourcesFrom({'present': true}), throwsFormatException);
      expect(() => sourcesFrom({'present': true, 'values': 'bad', 'unread': <Object>[], 'mirrors': <String, String>{}}), throwsFormatException);
      expect(
        () => sourcesFrom({
          'present': true,
          'values': [
            {'name': StoreNames.phrase, 'value': null},
          ],
          'unread': <Object>[],
          'mirrors': <String, String>{},
        }),
        throwsFormatException,
      );
    });
    test('a transient read error when checking earlier files on row 9 keeps Show my recovery phrase offered', () async {
      final p = _onePhrase();
      p.current!.damaged.add(StoreNames.phrase);
      p.current!.damaged.add(_copy);
      p.plugin!.state = St.once;
      final o = await onPhone(p, () => SecretStart.run());
      expect(o.row.number, 9);
      expect(o.row.acts, contains(Act.showPhraseFromOldStorage));
    });
    test('malformed readPluginFiles values fail closed so row 9 keeps Show my recovery phrase offered', () async {
      final malformedResponses = <String, Map<String, Object?>>{
        'missing values': {'present': true, 'espOpens': true},
        'non-List values': {'present': true, 'espOpens': true, 'values': 'not-a-list'},
        'non-Map element in values': {
          'present': true,
          'espOpens': true,
          'values': ['not-a-map'],
        },
        'non-String name/value in values': {
          'present': true,
          'espOpens': true,
          'values': [
            {'name': StoreNames.phrase, 'value': 123},
          ],
        },
      };
      for (final entry in malformedResponses.entries) {
        SharedPreferences.setMockInitialValues({});
        final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(const MethodChannel('ambra/secret_store'), (call) async {
          switch (call.method) {
            case 'recoverAtStart':
              return null;
            case 'startFacts':
              return {
                'staging': false,
                'secure': true,
                'aside': false,
                'importing': false,
                'current': {
                  'opens': true,
                  'names': [ImportNames.done, _copy],
                  'asides': const <String>[],
                  'damaged': ['f_phrase'],
                },
                'others': const <Object>[],
              };
            case 'pluginFingerprints':
              return const <String, String>{};
            case 'read':
              final name = (call.arguments as Map)['name'] as String;
              if (name == StoreNames.phrase) throw PlatformException(code: 'damaged', message: 'damaged');
              if (name == ImportNames.done) return '{"files":{"FlutterSecureStorage.xml":"h"}}';
              return null;
            case 'readPluginFiles':
              return entry.value;
            default:
              return null;
          }
        });
        addTearDown(() => messenger.setMockMethodCallHandler(const MethodChannel('ambra/secret_store'), null));

        final o = await SecretStart.run();
        expect(o.row.number, 9, reason: entry.key);
        expect(o.row.acts, contains(Act.showPhraseFromOldStorage), reason: '${entry.key} must fail closed');
      }

      // Control: a valid empty values list returns false (does not offer Show my recovery phrase).
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(const MethodChannel('ambra/secret_store'), (call) async {
        switch (call.method) {
          case 'recoverAtStart':
            return null;
          case 'startFacts':
            return {
              'staging': false,
              'secure': true,
              'aside': false,
              'importing': false,
              'current': {
                'opens': true,
                'names': [ImportNames.done, _copy],
                'asides': const <String>[],
                'damaged': ['f_phrase'],
              },
              'others': const <Object>[],
            };
          case 'pluginFingerprints':
            return const <String, String>{};
          case 'read':
            final name = (call.arguments as Map)['name'] as String;
            if (name == StoreNames.phrase) throw PlatformException(code: 'damaged', message: 'damaged');
            if (name == ImportNames.done) return '{"files":{"FlutterSecureStorage.xml":"h"}}';
            return null;
          case 'readPluginFiles':
            return const {'present': true, 'espOpens': true, 'values': <Object>[], 'unread': <Object>[], 'mirrors': <String, String>{}, 'files': <String, String>{}};
          default:
            return null;
        }
      });
      final control = await SecretStart.run();
      expect(control.row.number, 9);
      expect(control.row.acts, isNot(contains(Act.showPhraseFromOldStorage)));
    });
    test('non-string readable phrase entry from PluginReader strips prefix and opens row 9 instead of older ESP phrase', () {
      final s = sourcesFrom({
        'present': true,
        'espOpens': true,
        'values': [
          {'name': StoreNames.phrase, 'esp': true, 'value': kPhraseA, 'moved': true},
        ],
        'unread': [
          {
            'name': StoreNames.phrase,
            'stored': '${StoreNames.readablePrefix}ambra.mnemonic',
            'esp': false,
            'raw': 'boolean:true',
            'mayBePhrase': true,
            'why': 'not a string entry',
            'moved': false,
          },
        ],
        'mirrors': <String, String>{},
        'files': {'FlutterSecureStorage.xml': '1:aa'},
      });
      final out = applyValueRule(s);
      expect(out.current[StoreNames.phrase], isNull);
      expect(out.keptBeside.where((k) => k.store == StoreNames.phrase).single.value, kPhraseA);
    });
    test('repeated post-start lock read exceptions stay inside the store failure ledger and offer Try again while store opens', () async {
      final prevStore = AppStore.instance;
      final prevUseSecretStart = WalletRepository.useSecretStart;
      try {
        final p = _onePhrase();
        WalletRepository.useSecretStart = true;
        var failLock = true;
        AppStore.instance = _LockThrowingAppStore(
          SecretStoreAppStore(),
          shouldThrow: () => failLock,
        );

        await onPhone(p, () => WalletRepository.instance.restart());
        expect(WalletRepository.instance.start?.row.number, 8);
        expect(WalletRepository.instance.start?.row.acts, contains(Act.tryAgain));
        expect(WalletRepository.instance.start?.row.acts, isNot(contains(Act.setUpAgain)));
        expect(WalletRepository.instance.start?.facts.store, StoreState.unavailable);

        // Retry in the same boot: must not clear the ledger before the lock read repeats the failure.
        await onPhone(p, () => WalletRepository.instance.restart());
        expect(WalletRepository.instance.start?.row.number, 8);
        expect(WalletRepository.instance.start?.row.acts, contains(Act.tryAgain));
        expect(WalletRepository.instance.start?.row.acts, isNot(contains(Act.setUpAgain)));
        expect(WalletRepository.instance.start?.facts.store, StoreState.unavailable);

        // Next boot: second boot failure stays in the ledger (unavailableTwoBoots), still Try again while store opens.
        p.bootCount = 2;
        await onPhone(p, () => WalletRepository.instance.restart());
        expect(WalletRepository.instance.start?.row.number, 8);
        expect(WalletRepository.instance.start?.row.acts, contains(Act.tryAgain));
        expect(WalletRepository.instance.start?.row.acts, isNot(contains(Act.setUpAgain)));
        expect(WalletRepository.instance.start?.facts.store, StoreState.unavailableTwoBoots);

        // If the store itself stops opening in boot 2, Set up again is immediately offered (boot 1 failure was kept).
        p.current!.key = St.always;
        await onPhone(p, () => WalletRepository.instance.restart());
        expect(WalletRepository.instance.start?.row.number, 8);
        expect(WalletRepository.instance.start?.row.acts, contains(Act.setUpAgain));
        expect(WalletRepository.instance.start?.row.acts, isNot(contains(Act.tryAgain)));

        // Once the store opens and the post-start lock read succeeds, the ledger is cleared and row 13 opens.
        p.current!.key = St.fine;
        failLock = false;
        await onPhone(p, () => WalletRepository.instance.restart());
        expect(WalletRepository.instance.start?.row.number, 13);
        expect(WalletRepository.instance.hasWallet, isTrue);
      } finally {
        AppStore.instance = prevStore;
        WalletRepository.useSecretStart = prevUseSecretStart;
      }
    });
  });

  test('every thing the start reads, fine, absent, damaged or unreadable, singly and in pairs, on three phones', () async {
    PhraseActs.inFlight = _inFlight;
    PhraseActs.storeOpens = () async {
      try {
        await SecretStore.open();
        return true;
      } catch (_) {
        return false;
      }
    };
    final phones = <String, Phone Function()>{
      'one phrase, a kept one, a trade in flight, a store set aside': _onePhrase,
      'two phrases waiting for the pick, a trade in flight': _twoPhrases,
      'a fallback phone with an unread part': _fallback,
    };
    final names = _things.keys.toList();
    final combos = <List<(String, St)>>[
      for (final t in names)
        for (final s in St.values.where((s) => s != St.fine)) [(t, s)],
      for (var i = 0; i < names.length; i++)
        for (var j = i + 1; j < names.length; j++)
          for (final s1 in St.values.where((s) => s != St.fine))
            for (final s2 in St.values.where((s) => s != St.fine)) [(names[i], s1), (names[j], s2)],
    ];
    var runs = 0;
    final fails = <String, (int, String)>{};
    void fail(String what, String where) {
      final had = fails[what];
      fails[what] = (had == null ? 1 : had.$1 + 1, had?.$2 ?? where);
    }

    for (final ph in phones.entries) {
      // The healthy row of this phone, to compare "unreadable once" with.
      final healthy = await onPhone(ph.value(), () => SecretStart.run());
      for (final combo in combos) {
        final Phone p;
        try {
          p = _copyOf(ph.value, combo);
        } on ArgumentError {
          continue;
        }
        runs++;
        final where = '${ph.key}: ${combo.map((c) => '${c.$1} ${c.$2.name}').join(', ')}';
        StartOutcome o;
        try {
          o = await onPhone(p, () => SecretStart.run());
        } catch (e) {
          fail('the start threw', '$where: $e');
          continue;
        }
        if ((o.row.number == 6 || o.row.number == 11) && _maybePhraseUnread(p)) fail('plain Create while something that may hold a phrase did not read', '$where: row ${o.row.number}');
        if (o.row.acts.isEmpty) fail('a row with no act', '$where: row ${o.row.number}');
        if (p.writtenOver.isNotEmpty) fail('written over a value that did not read', '$where: ${p.writtenOver}');
        // The next start after "unreadable once" is the healthy start's row.
        if (combo.every((c) => c.$2 == St.once)) {
          final again = await onPhone(p, () => SecretStart.run());
          if (again.row.number != healthy.row.number) fail('after unreadable-once the next start is not the healthy one', '$where: row ${again.row.number}, healthy ${healthy.row.number}');
        }
        if (!await _forward(p, o)) fail('no way forward', '$where: row ${o.row.number} ${o.row.acts.map((a) => a.name).toList()}');
        if (p.writtenOver.isNotEmpty) fail('an act wrote over a value that did not read', '$where: ${p.writtenOver}');
      }
    }
    // ignore: avoid_print
    print('START TOTAL: $runs combinations on ${phones.length} phones; ${fails.isEmpty ? 'every one returns a row with a way forward' : '${fails.length} kinds of failure'}');
    expect(fails, isEmpty, reason: fails.entries.map((e) => '${e.value.$1} x ${e.key}\n    e.g. ${e.value.$2}').join('\n'));
  }, timeout: const Timeout(Duration(minutes: 40)));
}

class _LockThrowingAppStore implements AppStore {
  _LockThrowingAppStore(this._inner, {required this.shouldThrow});
  final AppStore _inner;
  final bool Function() shouldThrow;

  @override
  Future<String?> read(String name) {
    if (name == StoreNames.lock && shouldThrow()) {
      throw StateError('unexpected post-start lock exception');
    }
    return _inner.read(name);
  }

  @override
  Future<void> write(String name, String value) => _inner.write(name, value);

  @override
  Future<void> delete(String name) => _inner.delete(name);

  @override
  Future<void> setAside(String name) => _inner.setAside(name);
}
