// Where the wallet stands with pools, read and never remembered.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/idle_stake.dart';
import 'package:ambra/src/data/pool_state.dart';
import 'package:ambra/src/data/stake_words.dart';
import 'package:ambra/src/data/stakes.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/screens/rescue_screen.dart';
import 'package:ambra/src/screens/stake_screen.dart';
import 'package:flutter_test/flutter_test.dart';

String sig(String b) => '02${b * 32}';

/// This wallet's staking key, to which the note belongs.
final kKey = sig('99');

core.StakingStateRead st({core.DelegationRecord? live, core.WaitingRecordInfo? waiting, required int tip}) =>
    core.StakingStateRead(live: live, waiting: waiting, tip: tip, steps: const []);

core.DelegationRecord record(String signer, {String txid = 'r1'}) => core.DelegationRecord(
    txid: txid * 32, vout: 0, value: BigInt.from(100000), signer: signer, confirmed: true);

core.WaitingRecordInfo waiting(String signer, {int? expiry = 500, bool moves = false}) => core.WaitingRecordInfo(
    txid: 'w1' * 32, signer: signer, expiry: expiry, moves: moves, vout: 0, value: BigInt.from(100000));

/// A reading. By default the statements rule binds (from block 1), so a record ends at its
/// expiry; [bindHeight] null is a network where it does not bind yet. [spentBy]: who spends the
/// note's coin (null: unspent); [spenderFails]: that lookup fails.
Future<PoolState> readWith(
  core.StakingStateRead? r, {
  MapNoteStore? notes,
  (bool, bool) status = (false, false),
  bool statusFails = false,
  int? bindHeight = 1,
  String? spentBy,
  bool spenderFails = false,
  (bool, bool) spenderStatus = (false, false),
}) =>
    readPoolState(
      key: kKey,
      read: () async => r ?? (throw Exception('the explorer answered 503')),
      status: (t) async => statusFails ? throw Exception('503') : (t == spentBy ? spenderStatus : status),
      spender: (_, _) async => spenderFails ? throw Exception('503') : spentBy,
      spentInBlock: (t, _, _) async => statusFails ? throw Exception('503') : (t == spentBy ? spenderStatus : status).$2,
      notes: notes ?? MapNoteStore(),
      bindHeight: bindHeight,
    );

PoolChoice choice(String b, int weight, {double rel = 0.95, String mode = 'split'}) => PoolChoice(
      signer: sig(b),
      weight: BigInt.from(weight),
      reliability: rel,
      eligible: true,
      declared: true,
      delegators: 1,
      policyInForce: {'mode': mode, 'commission_bp': 500},
    );

void main() {
  group('the states, read from the chain and the mempool', () {
    test('in a pool', () async {
      final s = await readWith(st(live: record(sig('aa')), tip: 100));
      expect((s.row, s.phase), (PoolRow.inPool, PoolPhase.inPool));
      expect(s.canMoveOrLeave, isTrue);
      expect(s.canJoin, isFalse);
    });

    test('in no pool', () async {
      final s = await readWith(st(tip: 100));
      expect((s.row, s.phase), (PoolRow.notInPool, PoolPhase.none));
      expect(s.canJoin, isTrue);
      expect(s.canMoveOrLeave, isFalse);
    });

    test('a join waiting: no pool step at all', () async {
      final s = await readWith(st(waiting: waiting(sig('aa')), tip: 100));
      expect((s.row, s.phase), (PoolRow.joining, PoolPhase.waiting));
      expect(s.canJoin || s.canJoinAgain || s.canMoveOrLeave, isFalse);
      expect(s.waiting!.expiry, 500);
    });

    test('in a pool with a move of this key waiting: moving, no step until it settles', () async {
      final s = await readWith(st(live: record(sig('aa')), waiting: waiting(sig('bb'), moves: true), tip: 100));
      expect((s.row, s.pool), (PoolRow.stepWaiting, sig('bb')));
      expect(s.canMoveOrLeave, isFalse);
    });

    test('could not read: never "in no pool"', () async {
      final s = await readWith(null);
      expect((s.row, s.phase), (PoolRow.couldNotRead, PoolPhase.unknown));
      expect(s.canJoin || s.canMoveOrLeave, isFalse);
    });

    test('the note cannot be checked: could not read', () async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: 'j1', expiry: 500, kind: 'join', signer: sig('aa'));
      final s = await readWith(st(tip: 100), notes: notes, statusFails: true);
      expect(s.row, PoolRow.couldNotRead);
    });
  });

  test('Rescue shows the refusal to replace a step with a pool as written', () {
    final words = rescueErrorText(Exception('[refusal] This transaction is a step with a pool, so it cannot be replaced here. '
        'The network takes it or drops it by itself, and the Stake screen shows which.'));
    expect(words, startsWith('This transaction is a step with a pool'));
    expect(words, isNot(contains('fee must exceed')));
  });

  test('a membership kept while readings fail counts for ten minutes at most', () {
    final t0 = DateTime(2026, 12, 3, 12, 0);
    final h = StakeHoldings.instance;
    addTearDown(() {
      StakeHoldings.clock = DateTime.now;
      h.clear();
    });
    StakeHoldings.clock = () => t0.add(const Duration(minutes: 9));
    h.debugSet(const [], delegation: record(sig('aa')), delegationAt: t0);
    expect(h.stakedAtoms, BigInt.from(100000), reason: 'nine minutes old: kept');
    StakeHoldings.clock = () => t0.add(const Duration(minutes: 11));
    expect(h.stakedAtoms, BigInt.zero, reason: 'eleven minutes old: no longer counted');
    expect(h.delegationAt, t0, reason: 'its time is kept with it');
  });

  group('what counts in the balance while a record waits', () {
    test('a join waiting: its record\'s value; a move waiting: the record in force, once', () async {
      final join = await readWith(st(waiting: waiting(sig('aa')), tip: 100));
      expect(countedRecord(join)?.value, BigInt.from(100000));
      final move = await readWith(st(live: record(sig('aa')), waiting: waiting(sig('bb'), moves: true), tip: 100));
      expect(countedRecord(move)?.txid, 'r1' * 32);
      expect(countedRecord(await readWith(st(tip: 100))), isNull);
    });
  });

  group('the notes: every step sent, kept until a block ends it', () {
    test('a join sent but not shown by the explorer: its family is live, Join again from its coins', () async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: 'j1', expiry: 500, kind: 'join', signer: sig('aa'), coin: 'p1:0');
      final s = await readWith(st(tip: 100), notes: notes);
      expect(s.row, PoolRow.joinUnseen);
      expect((s.canJoin, s.canJoinAgain), (false, true));
      expect(s.family.single.record, 'j1');
    });

    test('mined: the note ends, kept with what ended it, nothing said', () async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: 'j1', expiry: 500, kind: 'join', signer: sig('aa'));
      final s = await readWith(st(live: record(sig('aa')), tip: 101), notes: notes, status: (true, true));
      expect(s.row, PoolRow.inPool);
      expect(s.notice, isFalse);
      expect((jsonDecode(notes.get(kPoolNotesKey)!) as List).single['ended'], {'by': 'j1', 'at': 101});
    });

    test('past its expiry where the rule binds: not included in time, never dropped', () async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: 'j1', expiry: 500, kind: 'join', signer: sig('aa'), coin: 'p1:0');
      expect((await readWith(st(tip: 499), notes: notes)).row, PoolRow.joinUnseen);
      for (final tip in [500, 502, 500 + 20000]) {
        final s = await readWith(st(tip: tip), notes: notes);
        expect(s.row, PoolRow.notInTime);
        expect(s.notice, isFalse);
        expect(s.canJoin, isFalse, reason: 'a join again, from the family\'s coins, never a fresh one');
      }
      expect(notes.get(kPoolNotesKey), isNotNull);
    });

    test('a leave in the mempool hides the membership from the lookups: leaving, not "none"', () async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: 'l1', kind: 'leave', signer: sig('aa'), at: 90);
      final s = await readWith(st(tip: 100), notes: notes, status: (true, false));
      expect((s.row, s.phase), (PoolRow.stepWaiting, PoolPhase.leaving));
      expect(s.canJoin || s.canMoveOrLeave, isFalse);
    });

    test('a leave whose record another transaction spent in a block: ended, nothing said', () async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: 'l1', kind: 'leave', signer: sig('aa'), at: 90, coin: '${'r1' * 32}:0');
      final s = await readWith(st(live: record(sig('bb')), tip: 100),
          notes: notes, spentBy: 'm2', spenderStatus: (true, true));
      expect(s.row, PoolRow.inPool);
      expect(s.notice, isFalse);
      expect((jsonDecode(notes.get(kPoolNotesKey)!) as List).single['ended'], {'by': 'm2', 'at': 100});
    });

    test('a record the explorer holds but the other lookups missed: joining (a partial read)', () async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: 'j1', expiry: 500, kind: 'join', signer: sig('aa'));
      final s = await readWith(st(tip: 100), notes: notes, status: (true, false));
      expect(s.row, PoolRow.joining);
      expect(s.canJoin || s.canJoinAgain, isFalse, reason: 'nothing more while the network holds it');
    });

    test('another wallet\'s notes are ignored, and kept for it', () async {
      final notes = MapNoteStore();
      await noteSent(notes, key: sig('77'), txid: 'j1', expiry: 500, kind: 'join', signer: sig('aa'));
      final s = await readWith(st(tip: 100), notes: notes);
      expect(s.row, PoolRow.notInPool);
      expect(s.notice, isFalse);
      expect(await takeNotice(notes, key: kKey), isNull);
      expect(notes.get(kPoolNotesKey), isNotNull, reason: 'the other wallet\'s');
    });

    test('a reading that began before another ended a note writes nothing over it', () async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: 'j1', expiry: 500, kind: 'join', signer: sig('aa'), coin: 'cc:0');
      final late = Completer<(bool, bool)>();
      // The second reading has the notes in hand while it waits for the explorer.
      final second = readPoolState(
          key: kKey,
          read: () async => st(tip: 501),
          status: (_) => late.future,
          spender: (_, _) async => null,
          spentInBlock: (_, _, _) async => false,
          notes: notes,
          bindHeight: 1);
      final first = await readWith(st(tip: 501), notes: notes, spentBy: 'other', spenderStatus: (true, true));
      expect(first.notice, isTrue);
      expect(await takeNotice(notes, key: kKey), isNotNull, reason: 'the screen says it');
      late.complete((false, false));
      await second;
      expect(await takeNotice(notes, key: kKey), isNull, reason: 'said once');
      expect((jsonDecode(notes.get(kPoolNotesKey)!) as List).single['ended'], isNotNull, reason: 'the ending stays');
    });

    test('a removed wallet leaves no note or notice', () async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: 'j1', expiry: 500, kind: 'join', signer: sig('aa'));
      await notes.set(kPoolNoticeKey, kKey);
      await clearNotes(notes);
      expect(notes.v, isEmpty);
    });

    test('a leave held while the lookups still show the membership: leaving, no step', () async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: 'l1', kind: 'leave', signer: sig('aa'), at: 90);
      final s = await readWith(st(live: record(sig('aa')), tip: 100), notes: notes, status: (true, false));
      expect((s.row, s.phase), (PoolRow.stepWaiting, PoolPhase.leaving));
      expect(countedRecord(s), isNull, reason: 'the coin it returns is counted in the balance: not twice');
    });

    test('each step\'s note: what kind, where to, its own expiry, kept beside the others', () async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: 'm1', expiry: 812, kind: 'move', signer: sig('bb'));
      await noteSent(notes, key: kKey, txid: 'm2', expiry: 813, kind: 'move', signer: sig('cc'));
      expect((jsonDecode(notes.get(kPoolNotesKey)!) as List).first,
          {'key': kKey, 'txid': 'm1', 'expiry': 812, 'kind': 'move', 'signer': sig('bb'), 'coin': null, 'at': null});
      expect(jsonDecode(notes.get(kPoolNotesKey)!) as List, hasLength(2));
      expect(notes.v.keys, [kPoolNotesKey]);
    });
  });

  group('where records do not expire: a note ends only on a block', () {
    Future<MapNoteStore> sent({String? coin = 'cc:0', String kind = 'join', String txid = 'j1'}) async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: txid, expiry: 500, kind: kind, signer: sig('aa'), coin: coin, at: 356);
      return notes;
    }

    test('past its expiry, at any age: live, Join again', () async {
      final notes = await sent();
      for (final tip in [900, 356 + 10080 * 4]) {
        final s = await readWith(st(tip: tip), notes: notes, bindHeight: null, spentBy: 'j1');
        expect(s.row, PoolRow.joinUnseen);
      }
    });

    test('a partial reading that hides the record: a membership found shows, the family stays noted', () async {
      final notes = await sent();
      final s = await readWith(st(live: record(sig('aa')), tip: 900), notes: notes, bindHeight: null, spentBy: 'j1');
      expect(s.row, PoolRow.inPool);
      expect(notes.get(kPoolNotesKey), isNotNull);
    });

    test('the coin spent by another transaction not yet in a block: still live', () async {
      final notes = await sent();
      final s = await readWith(st(tip: 900), notes: notes, bindHeight: null, spentBy: 'other', spenderStatus: (true, false));
      expect(s.row, PoolRow.joinUnseen);
    });

    test('the coin spent by another transaction in a block: ended, said once', () async {
      final notes = await sent();
      final s = await readWith(st(tip: 900), notes: notes, bindHeight: null, spentBy: 'other', spenderStatus: (true, true));
      expect(s.canJoin, isTrue);
      expect(s.notice, isTrue);
      expect(await takeNotice(notes, key: kKey), PoolNotice.spent);
      expect(await takeNotice(notes, key: kKey), isNull, reason: 'once');
      expect((jsonDecode(notes.get(kPoolNotesKey)!) as List).single['ended'], {'by': 'other', 'at': 900, 'other': true});
    });

    test('the coin cannot be read: could not read', () async {
      final notes = await sent();
      final s = await readWith(st(tip: 900), notes: notes, bindHeight: null, spenderFails: true);
      expect(s.row, PoolRow.couldNotRead);
      expect(notes.get(kPoolNotesKey), isNotNull);
    });

    test('a leave not yet shown, its record still unspent: may be done again', () async {
      final notes = await sent(kind: 'leave', txid: 'l1');
      final s = await readWith(st(live: record(sig('aa')), tip: 400), notes: notes, bindHeight: null, spentBy: null);
      expect((s.row, s.stepKind), (PoolRow.stepUnseen, 'leave'));
      expect(s.notice, isFalse);
    });
  });

  group('what the Stake screen says and offers in each state', () {
    test('in no pool: the line, and Join', () {
      const s = PoolState(PoolRow.notInPool, tip: 100);
      expect(rowWords(s), [StakeWords.notInPool]);
      expect(rowButtons(s), [StakeWords.rowJoin]);
    });
    test('in a pool: the pool named, Move and Leave', () {
      final s = PoolState(PoolRow.inPool, record: record(sig('aa')), pool: sig('aa'), tip: 100);
      expect(rowWords(s), [StakeWords.inPoolNamed(StakeWords.poolName(sig('aa')))]);
      expect(rowButtons(s), [StakeWords.rowMove, StakeWords.rowLeave]);
    });
    test('waiting: no step', () {
      const s = PoolState(PoolRow.joining, pool: 's', tip: 100);
      expect(rowButtons(s), isEmpty);
    });
    test('could not read: Reload only; nothing before the first reading', () {
      const s = PoolState(PoolRow.couldNotRead);
      expect(rowWords(s), [StakeWords.couldNotRead]);
      expect(rowButtons(s), [StakeWords.reload]);
      expect(rowWords(null), isEmpty);
      expect(rowButtons(null), isEmpty);
    });
  });

  group('every staking review reads the network\'s rates first (item 6)', () {
    // Each step's function reads the rates before its first confirmation opens.
    final src = File('lib/src/screens/stake_screen.dart').readAsStringSync();
    String body(String head) {
      final a = src.indexOf(head);
      expect(a, greaterThanOrEqualTo(0), reason: head);
      return src.substring(a, src.indexOf('\n  }\n', a));
    }

    for (final (name, head, read) in [
      ('the bond', 'Future<void> _stake() async {', 'ApiClient.feeRates()'),
      ('taking back and returning', 'Future<bool> _step(core.StakeEntry s, {required bool unbond}) async {', 'poolFeeParam()'),
      ('a join or a move', 'Future<bool> _delegate() async {', 'await _rates()'),
      ('a leave', 'Future<void> _leave() async {', 'await _rates()'),
    ]) {
      test(name, () {
        final b = body(head);
        final r = b.indexOf(read);
        final c = [b.indexOf('confirmWithRows('), b.indexOf('_confirm('), b.indexOf('_move(m, target')]
            .where((i) => i >= 0)
            .fold<int?>(null, (m, i) => m == null || i < m ? i : m);
        expect(r, greaterThanOrEqualTo(0), reason: 'reads the rates');
        if (c != null) expect(r, lessThan(c), reason: 'before its review');
      });
    }
  });

  group('a pool under a third with this stake', () {
    test('a move of 20,000 from a 50,000 pool to a 40,000 pool, 200,000 in all, minimum 40,000: 35.3%', () {
      final s = shareWith(
          poolWeight: BigInt.from(40000),
          total0: BigInt.from(200000),
          minStake: BigInt.from(40000),
          stake: BigInt.from(20000),
          fromWeight: BigInt.from(50000));
      expect(s.after, BigInt.from(60000));
      expect(s.all, BigInt.from(170000), reason: 'the pool left falls below the minimum and stops counting');
      expect(s.pct, '35.3%');
      expect(s.overThird, isTrue);
    });

    test('a join: the joiner stops counting alone and counts in the pool', () {
      // 200,000 in all, joiner 50,000 (counted), pool 30,000 (under a minimum of 40,000).
      final s = shareWith(
          poolWeight: BigInt.from(30000), total0: BigInt.from(200000), minStake: BigInt.from(40000), stake: BigInt.from(50000));
      expect(s.all, BigInt.from(200000 - 50000 - 0 + 80000));
      expect(s.after, BigInt.from(80000));
      expect(s.overThird, isTrue, reason: '80,000 of 230,000 is 34.8%');
      final under = shareWith(
          poolWeight: BigInt.from(10000), total0: BigInt.from(400000), minStake: BigInt.from(40000), stake: BigInt.from(40000));
      expect(under.overThird, isFalse);
    });

    test('the list order: under a third first, producing first within, smallest first; large pools last', () {
      final pools = [choice('aa', 300000), choice('bb', 50000, rel: 0.5), choice('cc', 80000), choice('dd', 60000)];
      final ranked = rankPools(pools, networkWeight: BigInt.from(500000), minStake: BigInt.one, stake: BigInt.from(40000));
      expect(ranked.map((r) => r.$1.signer.substring(2, 4)), ['dd', 'cc', 'bb', 'aa']);
      expect(ranked.last.$2.overThird, isTrue);
      expect(poolLargeLine(ranked.last.$2, current: false), StakeWords.poolLarge(ranked.last.$2.pct));
      expect(poolLargeLine(ranked.first.$2, current: false), isNull);
    });

    test('offered only if it stays under a third with this stake', () {
      final pools = [choice('aa', 140000), choice('bb', 100000)];
      // Under a third before this stake, over it with: aa 140,000 + 40,000 of 540,000 is 33.3%.
      final offered =
          offeredPools(pools, networkWeight: BigInt.from(540000), minStake: BigInt.one, stake: BigInt.from(40000));
      expect(offered.map((p) => p.signer.substring(2, 4)), ['bb']);
      expect(offeredPools(pools, networkWeight: BigInt.from(540000), minStake: BigInt.one, stake: BigInt.zero).length, 2);
    });

    test('the one no-pool sentence is true whatever left each pool out', () {
      expect(StakeWords.idleNoPoolOffered, isNot(contains('too large')));
      expect(noPoolOffered([choice('aa', 100)]), StakeWords.idleNoPoolOffered);
      expect(noPoolOffered([choice('aa', 100, rel: 0)]), StakeWords.idleNoPool);
    });
  });
}
