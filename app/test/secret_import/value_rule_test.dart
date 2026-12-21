// The value rule (design §1.6, §5.7) on what the released app really leaves behind, judged against the
// released app's own next start with its stated departures (the oracle in properties.dart; ambra#300: a
// setting or a record list held twice takes its encrypted copy): named sequences taken from its code, then
// every sequence of up to five of each store's operations, every kill point included. Every store's
// sequences reach a value held twice.

import 'dart:convert';

import 'package:ambra/src/data/secret_import/phrase_check.dart';
import 'package:ambra/src/data/secret_import/secret_start.dart' show ImportNames, importValues;
import 'package:ambra/src/data/secret_import/value_rule.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/secret_import/properties.dart';
import '../support/secret_import/released_phone.dart';

const _subswaps = 'ambra.subswaps';

ImportResult _import(ReleasedPhone p) => applyValueRule(p.sources());

void _holds(ReleasedPhone p, ImportResult out) {
  final f = propertyFailures(p, out);
  expect(f, isEmpty, reason: '${p.log.join(' > ')}\n${f.join('\n')}');
}

/// One store's operations, as the generator runs them.
class _Store {
  const _Store(this.name, this.ops);
  final String name;
  final Map<String, void Function(ReleasedPhone)> ops;
}

/// Every store's operations as the released code performs them, a kill at every point between two of its
/// writes included (the list, with file and line, is in released_phone.dart). Every store also has the move
/// into E, whole and killed part-way.
Map<String, void Function(ReleasedPhone)> _moves() => {
      'encrypted call': (p) => p.encryptedCall(),
      'encrypted call killed during its move': (p) => p.encryptedCallKilled(),
      'master key lost': (p) => p.loseMasterKey(),
    };

/// One trade list's operations; the generator runs every one of the six lists.
_Store _list(String l) => _Store('a trade list ($l)', {
      'upsert a': (p) => p.upsert(l, 'a'),
      'upsert b': (p) => p.upsert(l, 'b'),
      'upsert a, killed between R and the plain file': (p) => p.upsert(l, 'a', kill: 'between'),
      'upsert a, R lost and the plain file written': (p) => p.upsert(l, 'a', kill: 'rLost'),
      'remove a': (p) => p.removeById(l, 'a'),
      'remove a, killed between the two writes or deletes': (p) => p.removeById(l, 'a', kill: 'between'),
      'remove a, R lost and the plain file done': (p) => p.removeById(l, 'a', kill: 'rLost'),
      'read all': (p) => p.readAll(l),
      'read all, killed after adopting into the list': (p) => p.readAll(l, killAfter: 'list'),
      'read all, killed inside the adoption\'s list write': (p) => p.readAll(l, killAfter: 'between'),
      'legacy record c': (p) => p.legacyWrite(l, 'c'),
      'the readable list stops decrypting': (p) => p.corruptR(l),
      ..._moves(),
    });

final _stores = <_Store>[
  for (final l in Released.lists.keys) _list(l),
  _Store('placed orders', {
    'put a': (p) => p.put(StoreNames.placedOrders, 'a'),
    'put b': (p) => p.put(StoreNames.placedOrders, 'b'),
    'remove a': (p) => p.removePlain(StoreNames.placedOrders, 'a'),
    'the readable list stops decrypting': (p) => p.corruptR(StoreNames.placedOrders),
    ..._moves(),
  }),
  _Store('channel moves', {
    'put a': (p) => p.put(StoreNames.channelMoves, 'a'),
    'put b': (p) => p.put(StoreNames.channelMoves, 'b'),
    'remove a': (p) => p.removePlain(StoreNames.channelMoves, 'a'),
    'the readable list stops decrypting': (p) => p.corruptR(StoreNames.channelMoves),
    ..._moves(),
  }),
  _Store('trade receipts', {
    'log a': (p) => p.logReceipt('a'),
    'log b': (p) => p.logReceipt('b'),
    'clear': (p) => p.clearReceipts(),
    'the readable list stops decrypting': (p) => p.corruptR(StoreNames.receipts),
    ..._moves(),
  }),
  _Store('the cross-chain record', {
    'save a': (p) => p.saveCrossChain('a'),
    'save b': (p) => p.saveCrossChain('b'),
    'clear': (p) => p.clearCrossChain(),
    'the readable record stops decrypting': (p) => p.corruptR(StoreNames.crossChain),
    ..._moves(),
  }),
  _Store('the older reverse records', {
    'earlier version writes a': (p) => p.reverseWrite('a'),
    'sweep': (p) => p.reverseSweep(),
    'sweep, killed after the orphan write': (p) => p.reverseSweep(killed: true),
    'discard': (p) => p.reverseDiscard(),
    'the readable record stops decrypting': (p) => p.corruptR(StoreNames.reverseActive),
    ..._moves(),
  }),
  _Store('node settings', {
    'set node 1 with credentials': (p) => p.setOrigin('https://one.example', credentials: true),
    'set node 2 without': (p) => p.setOrigin('https://two.example'),
    'set node 2 with credentials, killed after the origin': (p) => p.setOrigin('https://two.example', credentials: true, killAfter: 1),
    'set node 2 with credentials, killed after the token': (p) => p.setOrigin('https://two.example', credentials: true, killAfter: 2),
    'reset': (p) => p.resetNode(),
    'reset, killed after the origin': (p) => p.resetNode(killAfter: 1),
    'the readable token stops decrypting': (p) => p.corruptR(StoreNames.nodeToken),
    ..._moves(),
  }),
  _Store('reference currency', {
    'set USD': (p) => p.setRefCurrency('USD'),
    'set EUR': (p) => p.setRefCurrency('EUR'),
    'the readable currency stops decrypting': (p) => p.corruptR(StoreNames.refCurrency),
    ..._moves(),
  }),
  _Store('the wallet (phrase and app lock)', {
    'create A': (p) => p.createWallet(kPhraseA),
    'create B in a fallback session': (p) => p.createWallet(kPhraseB, fallback: true),
    'lock on': (p) => p.setLock(true),
    'lock off': (p) => p.setLock(false),
    'lock on in a fallback session': (p) => p.setLock(true, fallback: true),
    'lock off in a fallback session': (p) => p.setLock(false, fallback: true),
    'remove': (p) => p.deleteWallet(),
    'remove, killed after the phrase': (p) => p.deleteWallet(killed: true),
    'remove in a fallback session': (p) => p.deleteWallet(fallback: true),
    'the readable phrase stops decrypting': (p) => p.corruptR(StoreNames.phrase),
    'the readable lock stops decrypting': (p) => p.corruptR(StoreNames.lock),
    ..._moves(),
  }),
  _Store('the leaf wallet', {
    'set up': (p) => p.leafSetup('one'),
    'set up two': (p) => p.leafSetup('two'),
    'set up again, killed after the operator': (p) => p.leafSetup('two', killed: true),
    'set up in a fallback session': (p) => p.leafSetup('three', fallback: true),
    'the readable password stops decrypting': (p) => p.corruptR(StoreNames.leafPassword),
    ..._moves(),
  }),
  _Store('the sites', {
    'save': (p) => p.siteSave('w1', '[1]'),
    'save in a fallback session': (p) => p.siteSave('w1', '[2]', fallback: true),
    'the readable site key stops decrypting': (p) => p.corruptR('${StoreNames.sitesPrefix}w1'),
    ..._moves(),
  }),
];

/// Every sequence of up to [maxLen] of [ops], each run from an empty phone.
Iterable<List<String>> _sequences(List<String> ops, int maxLen) sync* {
  yield const [];
  var level = <List<String>>[const []];
  for (var n = 1; n <= maxLen; n++) {
    final next = <List<String>>[];
    for (final s in level) {
      for (final o in ops) {
        next.add([...s, o]);
      }
    }
    yield* next;
    level = next;
  }
}

void main() {
  test('the test phrases are valid recovery phrases, and garbage is not', () {
    expect(isValidPhrase(kPhraseA), isTrue);
    expect(isValidPhrase(kPhraseB), isTrue);
    expect(isValidPhrase('abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon'), isFalse,
        reason: 'a bad checksum');
    expect(isValidPhrase('\u0007ÿ garbage text'), isFalse);
  });

  group('sequences from the released code', () {
    test('an ordinary phone, never killed: trades in flight, the phrase read at every start, a leaf pass: every trade resumes', () {
      final p = ReleasedPhone()
        ..createWallet(kPhraseA)
        ..upsert(_subswaps, 'a')
        ..upsert(_subswaps, 'b')
        ..encryptedCall() // the next start reads the phrase (R/src/data/wallet_repository.dart:29)
        ..readAll(_subswaps) // the shell resumes: the plain file adopted, written back
        ..encryptedCall(); // a signature, or the leaf job's pass (R/src/data/leaf_service.dart:160)
      final out = _import(p);
      _holds(p, out);
      expect(p.r[_subswaps], isNull, reason: 'the readable entry is gone, as on most phones');
      expect(out.liveIds(_subswaps), {'a', 'b'}, reason: 'live, and they resume by themselves');
      expect(out.foundAgain, isEmpty);
      expect(out.current[StoreNames.phrase], kPhraseA);
    });

    test('a trade killed between its two writes, then a start: the plain file\'s step is live, as that start takes it', () {
      final p = ReleasedPhone()
        ..upsert(_subswaps, 'a')
        ..upsert(_subswaps, 'a', kill: 'between')
        ..encryptedCall();
      final out = _import(p);
      _holds(p, out);
      expect(out.liveRecords(_subswaps).single['v'], 1);
      expect(out.keptBeside.where((k) => k.store == _subswaps && k.id == 'a').length, 1, reason: 'the newer step kept beside');
    });

    test('a trade removed and killed between the two deletes: revived, as the released start revives it (stated limit)', () {
      final p = ReleasedPhone()
        ..upsert(_subswaps, 'a')
        ..encryptedCall()
        ..removeById(_subswaps, 'a', kill: 'between');
      final out = _import(p);
      _holds(p, out);
      expect(out.liveIds(_subswaps), {'a'});
    });

    test('two phrases, the second made in a fallback session: nothing opens, the person picks', () {
      final p = ReleasedPhone()
        ..createWallet(kPhraseA)
        ..createWallet(kPhraseB, fallback: true);
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.phrase], isNull);
      expect(out.phraseChoices.map((c) => (c.phrase, c.usedLast)).toSet(), {(kPhraseA, false), (kPhraseB, true)});
      expect(out.notices, contains(Notice.pickAPhrase));
    });

    test('wallet A removed, then B created, both in fallback sessions: B is the one marked used last', () {
      final p = ReleasedPhone()
        ..createWallet(kPhraseA)
        ..deleteWallet(fallback: true)
        ..createWallet(kPhraseB, fallback: true);
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.phrase], isNull);
      expect(out.phraseChoices.singleWhere((c) => c.usedLast).phrase, kPhraseB);
    });

    test('a value under the phrase\'s name that is not a valid phrase is unread, never a phrase; the older one is kept, not opened', () {
      // The released start would move the readable value over the encrypted one and open it: nothing older is
      // opened over a newer value that is not a phrase. Phrase A is kept (Use a phrase kept on this phone).
      final s = ImportSources(r: {StoreNames.phrase: 'qé\u0001 not words'}, e: {StoreNames.phrase: kPhraseA});
      final out = applyValueRule(s);
      expect(out.current[StoreNames.phrase], isNull);
      expect(out.phrases, [kPhraseA]);
      expect(out.keptBeside.single.name, startsWith('kept.phrase.'));
      expect(out.unread.single.mayBePhrase, isTrue);
    });

    // ---- an entry of the newest place that is there and does not decrypt --------------------------
    test('the readable phrase does not decrypt: no phrase opens, the older one is kept', () {
      final p = ReleasedPhone()
        ..createWallet(kPhraseA)
        ..createWallet(kPhraseB, fallback: true)
        ..corruptR('ambra.mnemonic');
      final out = _import(p);
      _holds(p, out);
      expect(out.current['ambra.mnemonic'], isNull);
      expect(out.phraseChoices, isEmpty);
      expect(out.phrases, [kPhraseA]);
    });

    test('the readable lock does not decrypt: the lock stays on', () {
      final p = ReleasedPhone()
        ..createWallet(kPhraseA)
        ..setLock(true)
        ..setLock(false, fallback: true)
        ..corruptR('ambra.lock.enabled');
      final out = _import(p);
      _holds(p, out);
      expect(out.current['ambra.lock.enabled'], '1');
    });

    test('the readable node token does not decrypt: no node is live, the marker says so', () {
      final p = ReleasedPhone()
        ..setOrigin('https://one.example', credentials: true)
        ..corruptR('ambra.node.token');
      final out = _import(p);
      _holds(p, out);
      expect(out.current.keys.where((k) => k.startsWith('ambra.node.') && k != 'ambra.node.unread'), isEmpty);
      expect(out.current['ambra.node.unread'], '1');
    });

    test('the move stops at an entry that does not decrypt: what it did not reach is read where it stays', () {
      // Every order of three readable entries, one of them not decrypting: the entries the released move
      // does not reach stay readable, and the released start's plain reads make them live.
      final p = ReleasedPhone()
        ..createWallet(kPhraseA)
        ..setRefCurrency('EUR')
        ..put('ambra.ln.channelMoves', 'm1')
        ..saveCrossChain('h1')
        ..corruptR('ambra.xchain.active');
      final out = _import(p);
      _holds(p, out);
      final start = p.nextStart();
      expect(out.current['ambra.refccy'], 'EUR');
      expect(out.current['ambra.refccy'], start.refCurrency);
      expect(out.liveIds('ambra.ln.channelMoves'), {'m1'});
      expect(out.liveIds('ambra.ln.channelMoves').isNotEmpty, start.records['ambra.ln.channelMoves']?.isNotEmpty ?? false);
    });

    test('a readable trade list that does not decrypt without a plain-file rescue does not adopt an older single record', () {
      final p = ReleasedPhone()
        ..legacyWrite(_subswaps, 'c')
        ..upsert(_subswaps, 'a', kill: 'between')
        ..corruptR(_subswaps)
        ..loseMasterKey();
      final out = _import(p);
      _holds(p, out);
      expect(out.liveIds(_subswaps), isEmpty);
      expect(out.foundAgain.map((k) => k.id), contains('c'));
    });

    test('placed orders, channel moves, the cross-chain record, each in one store: the released start shows none; all found again', () {
      final p = ReleasedPhone()
        ..put(StoreNames.placedOrders, 'a')
        ..encryptedCall()
        ..put(StoreNames.channelMoves, 'm')
        ..saveCrossChain('h1');
      final out = _import(p);
      _holds(p, out);
      expect(out.liveIds(StoreNames.placedOrders), isEmpty);
      expect(out.current[StoreNames.crossChain], isNull, reason: 'nothing sits in the slot');
      expect(out.cards().keys.map((k) => k.$2).toSet(), {'a:0', 'm', 'h1'});
      expect(out.notices, isNot(contains(Notice.earlierEntryKept)));
    });

    test('two versions of one record are one card', () {
      // A healthy start reads neither the list nor its earlier single record (both moved): one record, two
      // versions, found again on one card.
      final out = applyValueRule(ImportSources(e: {
        _subswaps: '[{"id":"c","v":1}]',
        StoreNames.tradeLists[_subswaps]!: '{"id":"c","v":2}',
      }));
      expect(out.liveIds(_subswaps), isEmpty);
      expect(out.cards().length, 1);
      expect(out.cards().values.single.length, 2);
    });

    test('node settings in one store each: as their readable entries hold them, the encrypted group kept beside', () {
      final p = ReleasedPhone()
        ..setOrigin('https://one.example', credentials: true)
        ..encryptedCall()
        ..setOrigin('https://one.example');
      // E: origin one with its credentials; R: origin one, its credentials removed. Nothing differs under a
      // name both hold, so nothing is held twice: the released start's read stands.
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.nodeOrigin], 'https://one.example');
      expect(out.current[StoreNames.nodePass], isNull);
      expect(out.keptBeside.where((k) => k.store == StoreNames.nodePass).single.from, Source.encrypted);
      expect(out.notices, contains(Notice.nodeSettingsKept));
      expect(out.notices, isNot(contains(Notice.earlierEntryKept)));
    });

    test('the reference currency in the encrypted part alone: the released start shows the default; it is kept', () {
      final p = ReleasedPhone()
        ..setRefCurrency('EUR')
        ..encryptedCall();
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.refCurrency], isNull);
      expect(out.keptBeside.where((k) => k.store == StoreNames.refCurrency).map((k) => (k.value, k.earlier)), [('EUR', false)]);
      expect(out.notices, isNot(contains(Notice.earlierEntryKept)));
    });

    // ---- ambra#300: an earlier entry in the fallback store never replaces the encrypted value -----------
    test('the app lock turned off in a fallback start: it stays on, the earlier entry kept beside, the person told', () {
      final p = ReleasedPhone()
        ..createWallet(kPhraseA)
        ..setLock(true)
        ..setLock(false, fallback: true);
      expect(p.nextStart().espValues[StoreNames.lock], '0', reason: 'the released start moves the readable entry over the encrypted one');
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.lock], '1');
      expect(out.keptBeside.where((k) => k.store == StoreNames.lock).map((k) => (k.value, k.from)), [('0', Source.readable)]);
      expect(out.notices, contains(Notice.earlierEntryKept));
      expect(out.earlierEntries, {StoreNames.lock});
    });

    test('the app lock turned on in a fallback start: on, the encrypted copy that says off kept beside', () {
      final p = ReleasedPhone()
        ..createWallet(kPhraseA)
        ..setLock(false)
        ..setLock(true, fallback: true);
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.lock], '1');
      expect(out.keptBeside.where((k) => k.store == StoreNames.lock).map((k) => (k.value, k.from)), [('0', Source.encrypted)]);
      expect(out.notices, contains(Notice.earlierEntryKept));
    });

    test('the leaf wallet set up again in a fallback start: the encrypted operator and password stay live', () {
      final p = ReleasedPhone()
        ..createWallet(kPhraseA)
        ..leafSetup('one')
        ..leafSetup('three', fallback: true);
      expect(p.nextStart().espValues[StoreNames.leafPassword], 'pw-three', reason: 'the released start would replace it');
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.leafPassword], 'pw-one');
      expect(jsonDecode(out.current[StoreNames.leafOperator]!), {'op': 'one'});
      final kept = {for (final k in out.keptBeside) if (k.from == Source.readable) k.store: k.value};
      expect(kept[StoreNames.leafPassword], 'pw-three');
      expect(jsonDecode(kept[StoreNames.leafOperator]!), {'op': 'three'});
      expect({for (final k in out.keptBeside) k.name}.every((n) => n.startsWith('kept.')), isTrue, reason: 'each under a name of its own');
      expect(out.earlierEntries, {StoreNames.leafOperator, StoreNames.leafPassword});
      expect(out.notices, contains(Notice.earlierEntryKept));
    });

    test('a site pairing saved in a fallback start: the encrypted pairings stay live', () {
      final p = ReleasedPhone()
        ..createWallet(kPhraseA)
        ..siteSave('w1', '[1]')
        ..siteSave('w1', '[2]', fallback: true);
      final out = _import(p);
      _holds(p, out);
      expect(out.current['${StoreNames.sitesPrefix}w1'], '[1]');
      expect(out.keptBeside.single.value, '[2]');
      expect(out.keptBeside.single.from, Source.readable);
      expect(out.notices, contains(Notice.earlierEntryKept));
    });

    test('nothing encrypted under the name: the readable entry is live, as the move makes it, and nothing is said', () {
      final p = ReleasedPhone()
        ..createWallet(kPhraseA)
        ..leafSetup('three', fallback: true)
        ..siteSave('w1', '[2]', fallback: true);
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.leafPassword], 'pw-three');
      expect(out.current['${StoreNames.sitesPrefix}w1'], '[2]');
      expect(out.keptBeside, isEmpty);
      expect(out.notices, isNot(contains(Notice.earlierEntryKept)));
      expect(out.earlierEntries, isEmpty);
    });

    test('the same value in both: live once, nothing kept, nothing said', () {
      final out = applyValueRule(ImportSources(
        e: {StoreNames.lock: '1', StoreNames.leafPassword: 'pw'},
        r: {StoreNames.lock: '1', StoreNames.leafPassword: 'pw'},
      ));
      expect(out.current[StoreNames.lock], '1');
      expect(out.current[StoreNames.leafPassword], 'pw');
      expect(out.keptBeside, isEmpty);
      expect(out.notices, isNot(contains(Notice.earlierEntryKept)));
    });

    test('a readable entry the move would not reach (it stops first): the encrypted value is live, the copy kept, said', () {
      final out = applyValueRule(ImportSources(
        e: {StoreNames.leafPassword: 'pw-one'},
        r: {StoreNames.leafPassword: 'pw-three'},
        rNotMoved: {StoreNames.leafPassword},
      ));
      expect(out.current[StoreNames.leafPassword], 'pw-one');
      expect(out.keptBeside.single.value, 'pw-three');
      expect(out.notices, contains(Notice.earlierEntryKept));
    });

    test('a phone whose encrypted part does not open: the readable entries are live, as every released start reads them', () {
      final p = ReleasedPhone()
        ..createWallet(kPhraseA)
        ..leafSetup('one')
        ..loseMasterKey()
        ..leafSetup('three');
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.leafPassword], 'pw-three');
      expect(out.notices, isNot(contains(Notice.earlierEntryKept)));
      expect(out.unread.where((u) => u.raw == 'pw-one'), isNotEmpty, reason: 'the encrypted copy stays, unread');
    });

    test('two phrases: the encrypted one is never replaced; both wait for the pick and both stay on the phone', () {
      final p = ReleasedPhone()
        ..createWallet(kPhraseA)
        ..createWallet(kPhraseB, fallback: true);
      expect(p.nextStart().espValues[StoreNames.phrase], kPhraseB, reason: 'the released start would open the readable one');
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.phrase], isNull);
      expect(out.phrases.toSet(), {kPhraseA, kPhraseB});
      expect(out.phraseChoices.singleWhere((c) => c.from == Source.encrypted).phrase, kPhraseA);
    });

    test('the import writes each earlier entry under its own kept name, with where it came from, and the notice', () {
      final p = ReleasedPhone()
        ..createWallet(kPhraseA)
        ..setLock(true)
        ..leafSetup('one')
        ..setLock(false, fallback: true)
        ..leafSetup('three', fallback: true);
      final values = importValues(_import(p));
      expect(values[StoreNames.phrase], kPhraseA);
      expect(values[StoreNames.lock], '1');
      expect(values[StoreNames.leafPassword], 'pw-one');
      final kept = {
        for (final e in values.entries)
          if (e.key.startsWith(ImportNames.keptPrefix)) (jsonDecode(e.value) as Map)['store']: jsonDecode(e.value) as Map,
      };
      expect(kept[StoreNames.lock], {'store': StoreNames.lock, 'id': null, 'from': 'readable', 'value': '0', 'earlier': true});
      expect(kept[StoreNames.leafPassword]!['value'], 'pw-three');
      expect(jsonDecode(values[ImportNames.notices]!), contains(Notice.earlierEntryKept.name));
    });

    test('node settings held twice: the encrypted group is live whole, the fallback copy kept beside, the person told', () {
      final p = ReleasedPhone()
        ..setOrigin('https://one.example', credentials: true)
        ..encryptedCall()
        ..setOrigin('https://two.example');
      expect(p.nextStart().node[StoreNames.nodeOrigin], 'https://two.example', reason: 'the released start reads the fallback copy');
      final out = _import(p);
      _holds(p, out);
      expect({for (final n in StoreNames.nodeGroup) n: out.current[n]}, {
        StoreNames.nodeOrigin: 'https://one.example',
        for (final n in StoreNames.nodeGroup.skip(1)) n: '$n-for-https://one.example',
      });
      final earlier = out.keptBeside.where((k) => k.earlier).toList();
      expect(earlier.map((k) => (k.store, k.value, k.from, k.id)), [(StoreNames.nodeOrigin, 'https://two.example', Source.readable, null)]);
      expect(earlier.single.name, matches(RegExp('^kept\\.\\d+\\.${RegExp.escape(StoreNames.nodeOrigin)}\$')));
      expect(out.earlierEntries, {StoreNames.nodeOrigin});
      expect(out.notices, containsAll([Notice.earlierEntryKept, Notice.nodeSettingsKept]));
    });

    test('node settings held twice: a credential never goes to an origin it was not written with', () {
      final p = ReleasedPhone()
        ..setOrigin('https://one.example')
        ..encryptedCall()
        ..setOrigin('https://two.example', credentials: true);
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.nodeOrigin], 'https://one.example');
      for (final n in StoreNames.nodeGroup.skip(1)) {
        expect(out.current[n], isNull, reason: 'written for two, it never goes to one');
        expect(out.keptBeside.where((k) => k.store == n).map((k) => (k.value, k.earlier)), [('$n-for-https://two.example', false)]);
      }
      expect(out.earlierEntries, {StoreNames.nodeOrigin});
    });

    test('the reference currency held twice: the encrypted one is live, the fallback one kept beside, the person told', () {
      final p = ReleasedPhone()
        ..setRefCurrency('EUR')
        ..encryptedCall()
        ..setRefCurrency('CHF');
      expect(p.nextStart().refCurrency, isNull, reason: 'the released start moves CHF over EUR, then reads nothing');
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.refCurrency], 'EUR');
      expect(out.keptBeside.where((k) => k.store == StoreNames.refCurrency).map((k) => (k.value, k.from, k.earlier)), [('CHF', Source.readable, true)]);
      expect(out.notices, contains(Notice.earlierEntryKept));
    });

    test('a record list held twice: the encrypted list is live, the fallback copy kept whole beside it, its other records found again', () {
      final p = ReleasedPhone()
        ..put(StoreNames.placedOrders, 'a')
        ..encryptedCall()
        ..put(StoreNames.placedOrders, 'b');
      expect(p.nextStart().records[StoreNames.placedOrders], isNull, reason: 'the released start reads nothing there');
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.placedOrders], p.e[StoreNames.placedOrders]);
      expect(out.liveIds(StoreNames.placedOrders), {'a:0'});
      final earlier = out.keptBeside.singleWhere((k) => k.earlier);
      expect((earlier.store, earlier.id, earlier.from, earlier.value), (StoreNames.placedOrders, null, Source.readable, p.r[StoreNames.placedOrders]));
      expect(earlier.name, endsWith('.${StoreNames.placedOrders}'));
      expect(earlier.name, startsWith('kept.'));
      expect(out.cards().keys, [(StoreNames.placedOrders, 'b:0')], reason: 'b can still be resumed');
      expect(out.earlierEntries, {StoreNames.placedOrders});
      expect(out.notices, contains(Notice.earlierEntryKept));
    });

    test('a record list whose fallback copy the move would not reach: the encrypted list is still the live one', () {
      final out = applyValueRule(ImportSources(
        e: {StoreNames.channelMoves: '[{"id":"m1","v":1}]'},
        r: {StoreNames.channelMoves: '[{"id":"m1","v":2}]'},
        rNotMoved: {StoreNames.channelMoves},
      ));
      expect(out.liveRecords(StoreNames.channelMoves), [
        {'id': 'm1', 'v': 1},
      ]);
      expect(out.keptBeside.where((k) => k.earlier).single.value, '[{"id":"m1","v":2}]');
      expect(out.keptBeside.where((k) => k.id == 'm1').single.value, '{"id":"m1","v":2}', reason: 'its record, beside the live one');
      expect(out.notices, contains(Notice.earlierEntryKept));
    });

    test('a trade list held twice: the encrypted list is live and the plain file is not taken over it; the newer steps are kept, not live', () {
      final p = ReleasedPhone()
        ..upsert(_subswaps, 'a')
        ..encryptedCall()
        ..upsert(_subswaps, 'a') // a newer step of a, in the fallback copy and the plain file
        ..upsert(_subswaps, 'b'); // a trade started since, there only
      expect(p.nextStart().lists[_subswaps], hasLength(2), reason: 'the released start takes the plain file');
      final out = _import(p);
      _holds(p, out);
      expect(out.current[_subswaps], p.e[_subswaps]);
      expect(out.liveRecords(_subswaps).map((x) => (x['id'], x['v'])), [('a', 1)]);
      final earlier = out.keptBeside.singleWhere((k) => k.earlier);
      expect((earlier.store, earlier.id, earlier.value), (_subswaps, null, p.r[_subswaps]));
      expect(out.keptBeside.where((k) => k.store == _subswaps && k.id == 'a').single.value, contains('"v":2'));
      expect(out.cards().keys, [(_subswaps, 'b')], reason: 'found again: the person can resume it');
      expect(out.notices, contains(Notice.earlierEntryKept));
    });

    test('a trade list\'s earlier single record held twice: the encrypted one is adopted, the fallback one kept beside', () {
      final legacy = StoreNames.tradeLists[_subswaps]!;
      final p = ReleasedPhone()
        ..legacyWrite(_subswaps, 'c')
        ..encryptedCall()
        ..legacyWrite(_subswaps, 'c');
      expect(p.nextStart().lists[_subswaps], isNull, reason: 'the released start moves it and adopts nothing');
      final out = _import(p);
      _holds(p, out);
      expect(out.liveRecords(_subswaps).map((x) => (x['id'], x['v'])), [('c', 1)]);
      final earlier = out.keptBeside.singleWhere((k) => k.earlier);
      expect((earlier.store, earlier.value, earlier.from), (_subswaps, p.r[legacy], Source.readable));
      expect(earlier.name, endsWith('.$legacy'));
      expect(out.earlierEntries, {_subswaps});
      expect(out.notices, contains(Notice.earlierEntryKept));
    });

    test('every setting and every record list held twice: each encrypted copy live, each fallback copy an earlier entry', () {
      final settings = [...StoreNames.nodeGroup, StoreNames.leafOperator, StoreNames.leafPassword, '${StoreNames.sitesPrefix}w1', StoreNames.refCurrency];
      String records(int v) => jsonEncode([
            {'id': 'x', 'hashHex': 'x', 'covTxid': 'x', 'covVout': 0, 'v': v},
          ]);
      final e = <String, String>{StoreNames.phrase: kPhraseA, StoreNames.lock: '1'};
      final r = <String, String>{StoreNames.lock: '0'};
      for (final n in settings) {
        e[n] = '$n-encrypted';
        r[n] = '$n-fallback';
      }
      for (final n in StoreNames.recordStoreKeys) {
        e[n] = records(1);
        r[n] = records(2);
      }
      for (final legacy in StoreNames.tradeLists.values) {
        e[legacy] = jsonEncode({'id': 'x', 'v': 1}); // listed in the encrypted list: not adopted again
        r[legacy] = jsonEncode({'id': 'x', 'v': 3});
      }
      expect(r.keys.every(StoreNames.encryptedFirst), isTrue);
      final out = applyValueRule(ImportSources(e: e, r: r));
      for (final n in [...settings, ...StoreNames.recordStoreKeys]) {
        expect(out.current[n], e[n], reason: n);
      }
      expect(out.current[StoreNames.lock], '1');
      expect(out.current[StoreNames.phrase], kPhraseA);
      expect(out.foundAgain, isEmpty);
      final earlier = out.keptBeside.where((k) => k.earlier).toList();
      expect(earlier, hasLength(r.length), reason: 'one earlier entry for each fallback copy');
      expect(earlier.every((k) => k.from == Source.readable && k.id == null && k.name.startsWith('kept.')), isTrue);
      expect({for (final k in earlier) k.name}, hasLength(r.length), reason: 'each under a name of its own');
      for (final x in r.entries) {
        final store = StoreNames.recordStoreForKey(x.key) ?? x.key;
        expect(earlier.where((k) => k.store == store && k.value == x.value && k.name.endsWith('.${x.key}')), hasLength(1), reason: x.key);
      }
      expect(out.earlierEntries, {...settings, StoreNames.lock, ...StoreNames.recordStoreKeys});
      expect(out.notices, contains(Notice.earlierEntryKept));
      final written = importValues(out);
      expect(written.values.where((v) => v.contains('"earlier":true')), hasLength(r.length));
    });

    test('a legacy single record is never adopted by the released start: found again', () {
      final p = ReleasedPhone()..legacyWrite(_subswaps, 'c');
      final out = _import(p);
      _holds(p, out);
      expect(out.liveIds(_subswaps), isEmpty);
      expect(out.foundAgain.single.id, 'c');
    });

    test('a phone in fallback since its master key was lost: the readable part makes a working wallet', () {
      final p = ReleasedPhone()..createWallet(kPhraseB, fallback: true);
      final s = p.sources()..unread.add(const UnreadEntry('AQE...', 'ciphertext', mayBePhrase: true, reason: 'master key missing'));
      final out = applyValueRule(s);
      expect(out.current[StoreNames.phrase], kPhraseB);
      expect(out.unreadMayBePhrase, isTrue);
      expect(out.notices, contains(Notice.partNotRead));
    });

    // ---- a phone whose encrypted part does not open: every released start is a fallback ---------------
    test('master key lost: the channel move, the placed order, the cross-chain record and the currency are live', () {
      final p = ReleasedPhone()
        ..createWallet(kPhraseA)
        ..loseMasterKey()
        ..createWallet(kPhraseB) // the person, in the fallback, creates again: R
        ..put('ambra.ln.channelMoves', 'm1')
        ..put('ambra.dex.placed', 'o1')
        ..saveCrossChain('h1')
        ..setRefCurrency('EUR');
      final out = _import(p);
      _holds(p, out);
      expect(out.current['ambra.mnemonic'], kPhraseB);
      expect(out.liveIds('ambra.ln.channelMoves'), {'m1'});
      expect(out.liveIds('ambra.dex.placed'), {'o1:0'});
      expect(out.liveIds('ambra.xchain.active'), {'h1'});
      expect(out.current['ambra.refccy'], 'EUR');
      expect(out.foundAgain, isEmpty);
      expect(out.unread.where((u) => u.mayBePhrase), isNotEmpty, reason: 'phrase A stays, unread');
    });

    test('master key lost: a trade whose readable list is newer than its plain file goes live at the newer step', () {
      final p = ReleasedPhone()
        ..createWallet(kPhraseA)
        ..loseMasterKey()
        ..upsert(_subswaps, 'a')
        ..upsert(_subswaps, 'a', kill: 'between'); // R holds v=2, the plain file v=1
      final out = _import(p);
      _holds(p, out);
      expect(out.liveRecords(_subswaps).single['v'], 2);
      expect(out.keptBeside.where((k) => k.store == _subswaps).single.value, contains('"v":1'));
    });

    test('master key lost: a legacy single record is adopted, as the fallback start adopts it', () {
      final p = ReleasedPhone()
        ..createWallet(kPhraseA)
        ..loseMasterKey()
        ..legacyWrite('ambra.ln.takes', 'c')
        ..upsert('ambra.ln.takes', 'a');
      final out = _import(p);
      _holds(p, out);
      expect(out.liveIds('ambra.ln.takes'), {'c', 'a'});
    });

    test('a wallet created and removed in fallback sessions is gone: no phrase opens', () {
      final p = ReleasedPhone()
        ..createWallet(kPhraseB, fallback: true)
        ..leafSetup('one', fallback: true)
        ..deleteWallet(fallback: true);
      final out = _import(p);
      _holds(p, out);
      expect(out.current['ambra.mnemonic'], isNull);
      expect(out.phrases, isEmpty);
      expect(out.current['ambra.leaves.node_password'], 'pw-one');
    });

    test('a master key lost before the encrypted part was ever made changes nothing', () {
      final p = ReleasedPhone()
        ..setRefCurrency('EUR')
        ..loseMasterKey()
        ..createWallet(kPhraseA);
      expect(p.broken, isFalse);
      final out = _import(p);
      _holds(p, out);
      expect(out.current['ambra.mnemonic'], kPhraseA);
      expect(out.current['ambra.refccy'], isNull, reason: 'a healthy start shows the default');
    });

    test('a name the rule does not know, and a plain file that does not decode, are kept beside as they are', () {
      final out = applyValueRule(ImportSources(e: {'ambra.something.else': 'x'}, m: {_subswaps: '[{"id":"a"'}));
      expect(out.keptBeside.map((k) => k.value).toSet(), {'x', '[{"id":"a"'});
      expect(out.liveIds(_subswaps), isEmpty);
    });

    test('healthy phone leaf and site keys keep ESP value live when readable entry fails decryption', () {
      const prefix = 'VGhpcyBpcyB0aGUgcHJlZml4IGZvciBhIHNlY3VyZSBzdG9yYWdlCg_';
      final p = ReleasedPhone()
        ..leafSetup('one')
        ..siteSave('w1', '[1]')
        ..leafSetup('two', fallback: true)
        ..siteSave('w1', '[2]', fallback: true)
        ..corruptR(StoreNames.leafPassword)
        ..corruptR('${StoreNames.sitesPrefix}w1');
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.leafPassword], 'pw-one');
      expect(out.current['${StoreNames.sitesPrefix}w1'], '[1]');
      expect(out.unread.map((u) => u.storedName), containsAll([
        '$prefix${StoreNames.leafPassword}',
        '$prefix${StoreNames.sitesPrefix}w1',
      ]));
    });

    test('decodeRecords rejects malformed or primitive JSON instead of returning an empty list', () {
      expect(() => decodeRecords('{not json'), throwsFormatException);
      expect(() => decodeRecords('123'), throwsFormatException);
      expect(() => decodeRecords('"text"'), throwsFormatException);
      expect(decodeRecords('[{"id":"a"}, 7]'), [
        {'id': 'a'},
      ]);
    });
  });

  var total = 0, totalHeldTwice = 0;
  final kinds = <String, int>{};
  tearDownAll(() {
    // ignore: avoid_print
    print('GENERATOR TOTAL: $total sequences ($totalHeldTwice with a value held twice); by the kind of the next start: '
        '${kinds.entries.map((e) => '${e.key} ${e.value}').join(', ')}');
  });
  group('every sequence of up to five operations, one store at a time', () {
    for (final store in _stores) {
      test(store.name, () {
        var count = 0, heldTwice = 0;
        for (final seq in _sequences(store.ops.keys.toList(), 5)) {
          final p = ReleasedPhone();
          for (final op in seq) {
            try {
              store.ops[op]!(p);
            } on ReadFails {
              p.log.add('$op: the released read throws; nothing written');
            }
          }
          final out = _import(p);
          final f = propertyFailures(p, out);
          expect(f, isEmpty, reason: '${seq.join(' > ')}\n${f.join('\n')}');
          count++;
          total++;
          if (out.notices.contains(Notice.earlierEntryKept)) {
            heldTwice++;
            totalHeldTwice++;
          }
          final kind = (p.r.bad.isNotEmpty ? 'an entry not decrypting, ' : '') + (p.broken
              ? 'fallback at every start (master key lost)'
              : (seq.any((o) => o.contains('fallback')) ? 'healthy, after a fallback session' : 'healthy'));
          kinds[kind] = (kinds[kind] ?? 0) + 1;
        }
        expect(heldTwice, greaterThan(0), reason: 'a value of ${store.name} is held twice in some sequence: the departure is proved there');
        // ignore: avoid_print
        print('GENERATOR ${store.name}: $count sequences ($heldTwice with a value held twice), the oracle and every property hold');
      });
    }
  });
}
