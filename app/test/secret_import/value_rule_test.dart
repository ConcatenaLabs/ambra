// The value rule (design §1.6, §5.7) on what the released app really leaves behind, judged against the
// released app's own next start (the oracle in properties.dart): named sequences taken from its code, then
// every sequence of up to five of each store's operations, every kill point included.

import 'package:ambra/src/data/secret_import/phrase_check.dart';
import 'package:ambra/src/data/secret_import/value_rule.dart';
import 'package:flutter_test/flutter_test.dart';

import 'properties.dart';
import 'released_phone.dart';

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

    test('placed orders, channel moves, the cross-chain record: the released start shows none; all found again', () {
      final p = ReleasedPhone()
        ..put(StoreNames.placedOrders, 'a')
        ..encryptedCall()
        ..put(StoreNames.placedOrders, 'b')
        ..put(StoreNames.channelMoves, 'm')
        ..saveCrossChain('h1');
      final out = _import(p);
      _holds(p, out);
      expect(out.liveIds(StoreNames.placedOrders), isEmpty);
      expect(out.current[StoreNames.crossChain], isNull, reason: 'nothing sits in the slot');
      expect(out.cards().keys.map((k) => k.$2).toSet(), {'a:0', 'b:0', 'm', 'h1'});
    });

    test('two versions of one record are one card', () {
      final p = ReleasedPhone()
        ..saveCrossChain('h1')
        ..encryptedCall()
        ..saveCrossChain('h1');
      final out = _import(p);
      _holds(p, out);
      expect(out.cards().length, 1);
      expect(out.cards().values.single.length, 2);
    });

    test('node settings as their readable entries hold them; the encrypted group kept beside, with the notice', () {
      final p = ReleasedPhone()
        ..setOrigin('https://one.example', credentials: true)
        ..encryptedCall()
        ..setOrigin('https://two.example');
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.nodeOrigin], 'https://two.example');
      expect(out.current[StoreNames.nodePass], isNull);
      expect(out.notices, contains(Notice.nodeSettingsKept));
    });

    test('the reference currency: the released start shows the default, so none is live; both copies kept', () {
      final p = ReleasedPhone()
        ..setRefCurrency('EUR')
        ..encryptedCall()
        ..setRefCurrency('CHF');
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.refCurrency], isNull);
      expect(out.keptBeside.where((k) => k.store == StoreNames.refCurrency).map((k) => k.value).toSet(), {'EUR', 'CHF'});
    });

    test('the app lock changed in a fallback session: the readable entry, as the released start moves it', () {
      final p = ReleasedPhone()
        ..createWallet(kPhraseA)
        ..setLock(true)
        ..setLock(false, fallback: true);
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.lock], '0');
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
        '${StoreNames.readablePrefix}${StoreNames.leafPassword}',
        '${StoreNames.readablePrefix}${StoreNames.sitesPrefix}w1',
      ]));
    });

    test('unread readable trade or order store on fallback phone marks unreadStores unless rescued by plain file', () {
      final unrescued = ReleasedPhone()
        ..createWallet(kPhraseB, fallback: true)
        ..upsert(_subswaps, 'a', kill: 'between')
        ..put(StoreNames.placedOrders, 'o1')
        ..corruptR(_subswaps)
        ..corruptR(StoreNames.placedOrders)
        ..loseMasterKey();
      final out1 = _import(unrescued);
      _holds(unrescued, out1);
      expect(out1.unreadStores, containsAll([_subswaps, StoreNames.placedOrders]));

      final rescued = ReleasedPhone()
        ..createWallet(kPhraseB, fallback: true)
        ..upsert(_subswaps, 'a')
        ..corruptR(_subswaps)
        ..loseMasterKey();
      final out2 = _import(rescued);
      _holds(rescued, out2);
      expect(out2.unreadStores, isNot(contains(_subswaps)));
      expect(out2.liveIds(_subswaps), {'a'});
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

  var total = 0;
  final kinds = <String, int>{};
  tearDownAll(() {
    // ignore: avoid_print
    print('GENERATOR TOTAL: $total sequences; by the kind of the next start: '
        '${kinds.entries.map((e) => '${e.key} ${e.value}').join(', ')}');
  });
  group('every sequence of up to five operations, one store at a time', () {
    for (final store in _stores) {
      test(store.name, () {
        var count = 0;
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
          final kind = (p.r.bad.isNotEmpty ? 'an entry not decrypting, ' : '') + (p.broken
              ? 'fallback at every start (master key lost)'
              : (seq.any((o) => o.contains('fallback')) ? 'healthy, after a fallback session' : 'healthy'));
          kinds[kind] = (kinds[kind] ?? 0) + 1;
        }
        // ignore: avoid_print
        print('GENERATOR ${store.name}: $count sequences, the oracle and every property hold');
      });
    }
  });
}
