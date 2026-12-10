// The value rule (design §5.6) on what the released app really leaves behind: named sequences taken
// from its code, then every sequence of up to five of each store's operations.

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

/// Every store's operations as the released code performs them, a kill at every point between two of
/// its writes included (the list, with file and line, is in released_phone.dart). Every store also has
/// the move into E, whole and killed part-way.
Map<String, void Function(ReleasedPhone)> _moves() => {
      'encrypted call': (p) => p.encryptedCall(),
      'encrypted call killed during its move': (p) => p.encryptedCallKilled(),
    };

final _stores = <_Store>[
  _Store('a trade list (ambra.subswaps)', {
    'upsert a': (p) => p.upsert(_subswaps, 'a'),
    'upsert b': (p) => p.upsert(_subswaps, 'b'),
    'upsert a, killed between R and the plain file': (p) => p.upsert(_subswaps, 'a', kill: 'between'),
    'upsert a, R lost and the plain file written': (p) => p.upsert(_subswaps, 'a', kill: 'rLost'),
    'remove a': (p) => p.removeById(_subswaps, 'a'),
    'remove a, killed between the two writes or deletes': (p) => p.removeById(_subswaps, 'a', kill: 'between'),
    'remove a, R lost and the plain file done': (p) => p.removeById(_subswaps, 'a', kill: 'rLost'),
    'read all': (p) => p.readAll(_subswaps),
    'read all, killed after adopting into the list': (p) => p.readAll(_subswaps, killAfter: 'list'),
    'read all, killed inside the adoption\'s list write': (p) => p.readAll(_subswaps, killAfter: 'between'),
    'legacy record c': (p) => p.legacyWrite(_subswaps, 'c'),
    ..._moves(),
  }),
  _Store('placed orders', {
    'put a': (p) => p.put(StoreNames.placedOrders, 'a'),
    'put b': (p) => p.put(StoreNames.placedOrders, 'b'),
    'remove a': (p) => p.removePlain(StoreNames.placedOrders, 'a'),
    ..._moves(),
  }),
  _Store('channel moves', {
    'put a': (p) => p.put(StoreNames.channelMoves, 'a'),
    'put b': (p) => p.put(StoreNames.channelMoves, 'b'),
    'remove a': (p) => p.removePlain(StoreNames.channelMoves, 'a'),
    ..._moves(),
  }),
  _Store('trade receipts', {
    'log a': (p) => p.logReceipt('a'),
    'log b': (p) => p.logReceipt('b'),
    'clear': (p) => p.clearReceipts(),
    ..._moves(),
  }),
  _Store('the cross-chain record', {
    'save a': (p) => p.saveCrossChain('a'),
    'save b': (p) => p.saveCrossChain('b'),
    'clear': (p) => p.clearCrossChain(),
    ..._moves(),
  }),
  _Store('the older reverse records', {
    'earlier version writes a': (p) => p.reverseWrite('a'),
    'sweep': (p) => p.reverseSweep(),
    'sweep, killed after the orphan write': (p) => p.reverseSweep(killed: true),
    'discard': (p) => p.reverseDiscard(),
    ..._moves(),
  }),
  _Store('node settings', {
    'set node 1 with credentials': (p) => p.setOrigin('https://one.example', credentials: true),
    'set node 2 without': (p) => p.setOrigin('https://two.example'),
    'set node 2 with credentials, killed after the origin': (p) => p.setOrigin('https://two.example', credentials: true, killAfter: 1),
    'set node 2 with credentials, killed after the token': (p) => p.setOrigin('https://two.example', credentials: true, killAfter: 2),
    'reset': (p) => p.resetNode(),
    'reset, killed after the origin': (p) => p.resetNode(killAfter: 1),
    ..._moves(),
  }),
  _Store('reference currency', {
    'set USD': (p) => p.setRefCurrency('USD'),
    'set EUR': (p) => p.setRefCurrency('EUR'),
    ..._moves(),
  }),
  _Store('the wallet (phrase and app lock)', {
    'create': (p) => p.createWallet('phrase one'),
    'create in a fallback session': (p) => p.createWallet('phrase two', fallback: true),
    'lock on': (p) => p.setLock(true),
    'lock off': (p) => p.setLock(false),
    'lock on in a fallback session': (p) => p.setLock(true, fallback: true),
    'lock off in a fallback session': (p) => p.setLock(false, fallback: true),
    'remove': (p) => p.deleteWallet(),
    'remove, killed after the phrase': (p) => p.deleteWallet(killed: true),
    'remove in a fallback session': (p) => p.deleteWallet(fallback: true),
    ..._moves(),
  }),
  _Store('the leaf wallet', {
    'set up': (p) => p.leafSetup('one'),
    'set up again, killed after the operator': (p) => p.leafSetup('two', killed: true),
    'set up in a fallback session': (p) => p.leafSetup('three', fallback: true),
    ..._moves(),
  }),
  _Store('the sites', {
    'save': (p) => p.siteSave('w1', '[1]'),
    'save in a fallback session': (p) => p.siteSave('w1', '[2]', fallback: true),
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
        ..setOrigin('https://one.example', credentials: true)
        ..encryptedCall()
        ..resetNode();
      final out = _import(p);
      _holds(p, out);
      expect(StoreNames.nodeGroup.where(out.current.containsKey), isEmpty);
      expect(out.notices, contains(Notice.nodeSettingsKept));
    });

    test('the node changed after a move: the new origin never takes the old node password', () {
      final p = ReleasedPhone()
        ..setOrigin('https://one.example', credentials: true)
        ..encryptedCall()
        ..setOrigin('https://two.example');
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.nodeOrigin], 'https://two.example');
      expect(out.current[StoreNames.nodePass], isNull);
    });

    test('a trade list whose two copies agree: the trade is live and resumes', () {
      final p = ReleasedPhone()
        ..upsert(_subswaps, 'a')
        ..upsert(_subswaps, 'b');
      final out = _import(p);
      _holds(p, out);
      expect(out.liveIds(_subswaps), {'a', 'b'});
      expect(out.foundAgain, isEmpty);
    });

    test('a trade list killed between its two writes: the two copies of the trade are found again', () {
      final p = ReleasedPhone()
        ..upsert(_subswaps, 'a')
        ..upsert(_subswaps, 'a', kill: 'between');
      final out = _import(p);
      _holds(p, out);
      expect(out.liveIds(_subswaps), isEmpty, reason: 'nothing on the phone says which step is later');
      expect(out.foundAgain.map((f) => f.id), ['a', 'a']);
    });

    test('a trade list killed between its two deletes: the removed trade is found again, never resumed', () {
      final p = ReleasedPhone()
        ..upsert(_subswaps, 'a')
        ..encryptedCall()
        ..removeById(_subswaps, 'a', kill: 'between');
      final out = _import(p);
      _holds(p, out);
      expect(p.e[_subswaps], p.m[_subswaps], reason: 'E and the plain file agree, and the trade was removed');
      expect(out.liveIds(_subswaps), isEmpty);
      expect(out.foundAgain.single.id, 'a');
    });

    test('a trade list whose readable write was lost behind its plain file: found again', () {
      final p = ReleasedPhone()
        ..upsert(_subswaps, 'a')
        ..removeById(_subswaps, 'a', kill: 'rLost');
      final out = _import(p);
      _holds(p, out);
      expect(out.liveIds(_subswaps), isEmpty);
      expect(out.foundAgain.single.id, 'a');
    });

    test('a trade list after a move, no readable entry: nothing resumes, every record found again', () {
      final p = ReleasedPhone()
        ..upsert(_subswaps, 'a')
        ..upsert(_subswaps, 'b')
        ..encryptedCall();
      final out = _import(p);
      _holds(p, out);
      expect(out.liveIds(_subswaps), isEmpty);
      expect(out.foundAgain.map((f) => f.id).toSet(), {'a', 'b'});
      expect({for (final f in out.foundAgain) f.name}.length, out.foundAgain.length, reason: 'each under a name of its own');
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

    test('legacy single records are found again; adopted and then removed, never live', () {
      final p = ReleasedPhone()
        ..legacyWrite(_subswaps, 'c')
        ..encryptedCall()
        ..legacyWrite(_subswaps, 'd')
        ..readAll(_subswaps, killAfter: 'list') // adopted into the list; the legacy key not yet deleted
        ..removeById(_subswaps, 'd');
      final out = _import(p);
      _holds(p, out);
      expect(out.liveIds(_subswaps), isEmpty);
      expect(out.foundAgain.map((f) => f.id).toSet(), {'c', 'd'});
    });

    test('the node changed, killed after the origin: the old password never goes to the new origin', () {
      final p = ReleasedPhone()
        ..setOrigin('https://one.example', credentials: true)
        ..setOrigin('https://two.example', credentials: true, killAfter: 1);
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.nodePass], isNull);
      expect(out.current[StoreNames.nodeOrigin], isNull, reason: 'the default node, with the notice');
      expect(out.notices, contains(Notice.nodeSettingsKept));
    });

    test('a wallet removed in a fallback session comes back (stated limit), and says nothing false', () {
      final p = ReleasedPhone()
        ..createWallet('phrase one')
        ..deleteWallet(fallback: true);
      final out = _import(p);
      _holds(p, out);
      expect(out.current[StoreNames.phrase], 'phrase one');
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

  });

  var total = 0;
  tearDownAll(() {
    // ignore: avoid_print
    print('GENERATOR TOTAL: $total sequences');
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
          if (store.name.startsWith('a trade list') && olderMadeCurrent(p, out, _subswaps).isNotEmpty) {
            limit++;
            // Design §8.5: only where the released app itself went back to an older step. A kill inside
            // a two-copy write, then a move, then its own read adopting the plain file's older copy.
            final kill = seq.indexWhere((o) => o.contains('killed') || o.contains('lost'));
            final move = seq.lastIndexWhere((o) => o.startsWith('encrypted call'));
            expect(kill >= 0 && move > kill && move < seq.length - 1, isTrue, reason: 'an older version live: ${seq.join(' > ')}');
          }
          total++;
          count++;
        }
        // ignore: avoid_print
        print('GENERATOR ${store.name}: $count sequences, all properties hold'
            '${store.name.startsWith('a trade list') ? '; $limit with an older version live' : ''}');

      });
    }
  });
}
