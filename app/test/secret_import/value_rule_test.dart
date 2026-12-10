// The value rule (design §5.6) on what the released app really leaves behind: named sequences taken
// from its code, then every sequence of up to five of each store's operations.

import 'dart:convert';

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

final _stores = <_Store>[
  _Store('a trade list (ambra.subswaps)', {
    'upsert a': (p) => p.upsert(_subswaps, 'a'),
    'upsert b': (p) => p.upsert(_subswaps, 'b'),
    'upsert a, killed before the plain file': (p) => p.upsert(_subswaps, 'a', killedBetween: true),
    'remove a': (p) => p.removeById(_subswaps, 'a'),
    'read all': (p) => p.readAll(_subswaps),
    'legacy record c': (p) => p.legacyWrite(_subswaps, 'c'),
    'encrypted call': (p) => p.encryptedCall(),
  }),
  _Store('placed orders', {
    'put a': (p) => p.put(StoreNames.placedOrders, 'a'),
    'put b': (p) => p.put(StoreNames.placedOrders, 'b'),
    'remove a': (p) => p.removePlain(StoreNames.placedOrders, 'a'),
    'encrypted call': (p) => p.encryptedCall(),
  }),
  _Store('channel moves', {
    'put a': (p) => p.put(StoreNames.channelMoves, 'a'),
    'put b': (p) => p.put(StoreNames.channelMoves, 'b'),
    'remove a': (p) => p.removePlain(StoreNames.channelMoves, 'a'),
    'encrypted call': (p) => p.encryptedCall(),
  }),
  _Store('trade receipts', {
    'log a': (p) => p.logReceipt('a'),
    'log b': (p) => p.logReceipt('b'),
    'clear': (p) => p.clearReceipts(),
    'encrypted call': (p) => p.encryptedCall(),
  }),
  _Store('the cross-chain record', {
    'save a': (p) => p.saveCrossChain('a'),
    'save b': (p) => p.saveCrossChain('b'),
    'clear': (p) => p.clearCrossChain(),
    'encrypted call': (p) => p.encryptedCall(),
  }),
  _Store('the older reverse records', {
    'earlier version writes a': (p) => p.reverseWrite('a'),
    'sweep': (p) => p.reverseSweep(),
    'discard': (p) => p.reverseDiscard(),
    'encrypted call': (p) => p.encryptedCall(),
  }),
  _Store('node settings', {
    'set node 1 with a password': (p) => p.setOrigin('https://one.example', pass: 'p1'),
    'set node 2 without one': (p) => p.setOrigin('https://two.example'),
    'reset': (p) => p.resetNode(),
    'encrypted call': (p) => p.encryptedCall(),
  }),
  _Store('reference currency', {
    'set USD': (p) => p.setRefCurrency('USD'),
    'set EUR': (p) => p.setRefCurrency('EUR'),
    'encrypted call': (p) => p.encryptedCall(),
  }),
  _Store('the wallet (phrase and app lock)', {
    'create': (p) => p.createWallet('phrase one'),
    'create in a fallback session': (p) => p.createWallet('phrase two', fallback: true),
    'lock on': (p) => p.setLock(true),
    'lock off': (p) => p.setLock(false),
    'lock on in a fallback session': (p) => p.setLock(true, fallback: true),
    'lock off in a fallback session': (p) => p.setLock(false, fallback: true),
    'remove': (p) => p.deleteWallet(),
    'remove in a fallback session': (p) => p.deleteWallet(fallback: true),
    'encrypted call': (p) => p.encryptedCall(),
  }),
  _Store('the leaf wallet', {
    'set up': (p) => p.leafSetup('one'),
    'set up in a fallback session': (p) => p.leafSetup('two', fallback: true),
    'encrypted call': (p) => p.encryptedCall(),
  }),
  _Store('the sites', {
    'save': (p) => p.siteSave('w1', '[1]'),
    'save in a fallback session': (p) => p.siteSave('w1', '[2]', fallback: true),
    'encrypted call': (p) => p.encryptedCall(),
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
  group('sequences from the released code', () {
    test('a finished cross-chain swap: save, claim reads the phrase, save, Done clears', () {
      final p = ReleasedPhone()
        ..saveCrossChain('h1')
        ..encryptedCall() // claimSeq reads the phrase (R/xchain_swap_service.dart:472)
        ..saveCrossChain('h1')
        ..encryptedCall() // the next start
        ..clearCrossChain(); // Done (R/screens/xchain_swap_screen.dart:195-196)
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.crossChain], isNull, reason: 'nothing sits in the slot');
      expect(out.foundAgain.where((f) => f.store == StoreNames.crossChain).map((f) => f.id), ['h1']);
    });

    test('a finished cross-chain swap cleared before any later move: the claim step is found again', () {
      final p = ReleasedPhone()
        ..saveCrossChain('h1')
        ..encryptedCall()
        ..saveCrossChain('h1')
        ..clearCrossChain();
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.crossChain], isNull);
      expect(out.foundAgain.single.id, 'h1');
    });

    test('a swap in progress after a move: the readable step is live, the older step kept beside', () {
      final p = ReleasedPhone()
        ..saveCrossChain('h1')
        ..encryptedCall()
        ..saveCrossChain('h1');
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.crossChain], p.r[StoreNames.crossChain]);
      expect(out.keptBeside.where((k) => k.store == StoreNames.crossChain).length, 1);
      expect(out.foundAgain, isEmpty);
    });

    test('the node reset after a move: the default node, the earlier group kept beside, the notice', () {
      final p = ReleasedPhone()
        ..setOrigin('https://one.example', pass: 'p1')
        ..encryptedCall()
        ..resetNode();
      final out = _import(p);
      _holds(p, out);
      expect(StoreNames.nodeGroup.where(out.current.containsKey), isEmpty);
      expect(out.notices, contains(Notice.nodeSettingsKept));
    });

    test('the node changed after a move: the new origin never takes the old node password', () {
      final p = ReleasedPhone()
        ..setOrigin('https://one.example', pass: 'p1')
        ..encryptedCall()
        ..setOrigin('https://two.example');
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.nodeOrigin], 'https://two.example');
      expect(out.current[StoreNames.nodePass], isNull);
    });

    test('a trade list: the readable copy written, the process killed before the plain file', () {
      final p = ReleasedPhone()
        ..upsert(_subswaps, 'a')
        ..upsert(_subswaps, 'a', killedBetween: true);
      final out = _import(p);
      _holds(p, out);
      expect(out.liveRecords(_subswaps).single['v'], 2, reason: 'the readable entry decides');
      expect(out.keptBeside.where((k) => k.store == _subswaps).length, 1);
    });

    test('a trade list: removed after a move, its old copy only in the encrypted entries', () {
      final p = ReleasedPhone()
        ..upsert(_subswaps, 'a')
        ..encryptedCall()
        ..removeById(_subswaps, 'a');
      final out = _import(p);
      _holds(p, out);
      expect(out.liveIds(_subswaps), isEmpty);
      expect(out.foundAgain.single.id, 'a');
    });

    test('a trade list after a move: the plain file decides, as the released app reads it', () {
      final p = ReleasedPhone()
        ..upsert(_subswaps, 'a')
        ..upsert(_subswaps, 'b')
        ..encryptedCall();
      final out = _import(p);
      _holds(p, out);
      expect(out.liveIds(_subswaps), {'a', 'b'});
      expect(out.foundAgain, isEmpty);
    });

    test('placed orders: a move, then a short list written over the readable name', () {
      final p = ReleasedPhone()
        ..put(StoreNames.placedOrders, 'a')
        ..encryptedCall()
        ..put(StoreNames.placedOrders, 'b');
      final out = _import(p);
      _holds(p, out);
      expect(out.liveIds(StoreNames.placedOrders), {'b:0'});
      expect(out.foundAgain.single.id, 'a:0', reason: 'found again, never live by inference');
    });

    test('placed orders only in the encrypted entries: every one found again', () {
      final p = ReleasedPhone()
        ..put(StoreNames.placedOrders, 'a')
        ..put(StoreNames.placedOrders, 'b')
        ..encryptedCall();
      final out = _import(p);
      _holds(p, out);
      expect(out.liveIds(StoreNames.placedOrders), isEmpty);
      expect(out.foundAgain.map((f) => f.id).toSet(), {'a:0', 'b:0'});
    });

    test('channel moves: a move, a new one, then it is removed', () {
      final p = ReleasedPhone()
        ..put(StoreNames.channelMoves, 'a')
        ..encryptedCall()
        ..put(StoreNames.channelMoves, 'b')
        ..removePlain(StoreNames.channelMoves, 'b');
      final out = _import(p);
      _holds(p, out);
      expect(out.liveIds(StoreNames.channelMoves), isEmpty);
      expect(out.foundAgain.single.id, 'a');
    });

    test('a cleared receipt history does not come back as history', () {
      final p = ReleasedPhone()
        ..logReceipt('a')
        ..encryptedCall()
        ..clearReceipts()
        ..logReceipt('b');
      final out = _import(p);
      _holds(p, out);
      expect(out.liveIds(StoreNames.receipts), {'b'});
      expect(out.foundAgain.single.id, 'a');
      expect(out.notices, contains(Notice.earlierReceipts));
    });

    test('the app lock turned on in a fallback session stays on', () {
      final p = ReleasedPhone()
        ..createWallet('phrase one')
        ..setLock(false)
        ..setLock(true, fallback: true);
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.lock], '1');
    });

    test('the app lock turned off in a fallback session: on, the stricter of the two', () {
      final p = ReleasedPhone()
        ..createWallet('phrase one')
        ..setLock(true)
        ..setLock(false, fallback: true);
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.lock], '1');
    });

    test('a wallet created in a fallback session beside the original: both phrases kept, never chosen', () {
      final p = ReleasedPhone()
        ..createWallet('phrase one')
        ..createWallet('phrase two', fallback: true);
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.phrase], 'phrase one');
      expect(out.keptBeside.single.name, StoreNames.phraseReadable);
      expect(out.notices, contains(Notice.secondPhrase));
    });

    test('a phone in fallback since its master key was lost: the readable part makes a working wallet', () {
      final p = ReleasedPhone()
        ..createWallet('phrase two', fallback: true)
        ..saveCrossChain('h1');
      final s = p.sources()
        ..unread.add(const UnreadEntry('AQE...', 'ciphertext', mayBePhrase: true, reason: 'master key missing'));
      final out = applyValueRule(s);
      _holds(p, out);
      expect(out.current[StoreNames.phrase], 'phrase two');
      expect(out.unreadMayBePhrase, isTrue, reason: 'kept, and tried again at each start');
      expect(out.notices, contains(Notice.partNotRead));
      expect(out.current[StoreNames.crossChain], isNotNull);
    });

    test('a leaf wallet set up again in a fallback session: the encrypted group, the other kept beside', () {
      final p = ReleasedPhone()
        ..leafSetup('one')
        ..leafSetup('two', fallback: true);
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.leafPassword], 'pw-one');
      expect(out.keptBeside.where((k) => k.store == 'leaf').length, 2);
    });

    test('a legacy single record not yet adopted is live; one only in the encrypted entries is found again', () {
      final p = ReleasedPhone()
        ..legacyWrite(_subswaps, 'c')
        ..encryptedCall()
        ..legacyWrite(_subswaps, 'd');
      final out = _import(p);
      _holds(p, out);
      expect(out.liveIds(_subswaps), {'d'});
      expect(out.foundAgain.single.id, 'c');
    });

    test('a name the rule does not know is kept beside as it is', () {
      final s = ImportSources(e: {'ambra.something.else': 'x'}, r: {'ambra.other': 'y'});
      final out = applyValueRule(s);
      expect(out.keptBeside.map((k) => k.value).toSet(), {'x', 'y'});
      expect(out.current, isEmpty);
    });

    test('an undecodable list is kept beside whole', () {
      final s = ImportSources(e: {StoreNames.placedOrders: 'not json'}, r: {StoreNames.placedOrders: '[]'});
      final out = applyValueRule(s);
      expect(out.keptBeside.single.value, 'not json');
    });

    test('the stated limit: no readable entry, the plain file older than the encrypted copy', () {
      final p = ReleasedPhone()
        ..upsert(_subswaps, 'a')
        ..upsert(_subswaps, 'a', killedBetween: true)
        ..encryptedCall();
      final out = _import(p);
      _holds(p, out); // the four properties hold
      expect(olderMadeCurrent(p, out, _subswaps), ['a'], reason: 'design §8.3: the plain file is taken');
      expect(out.keptBeside.single.value, jsonEncode(decodeRecords(p.e[_subswaps]!).single));
    });
  });

  group('every sequence of up to five operations, one store at a time', () {
    for (final store in _stores) {
      test(store.name, () {
        var count = 0, limit = 0;
        for (final seq in _sequences(store.ops.keys.toList(), 5)) {
          final p = ReleasedPhone();
          for (final op in seq) {
            store.ops[op]!(p);
          }
          final out = _import(p);
          final f = propertyFailures(p, out);
          expect(f, isEmpty, reason: '${seq.join(' > ')}\n${f.join('\n')}');
          if (store.name.startsWith('a trade list') && olderMadeCurrent(p, out, _subswaps).isNotEmpty) limit++;
          count++;
        }
        // ignore: avoid_print
        print('GENERATOR ${store.name}: $count sequences, all properties hold'
            '${store.name.startsWith('a trade list') ? '; $limit with an older version current (design §8.3)' : ''}');
      });
    }
  });
}
