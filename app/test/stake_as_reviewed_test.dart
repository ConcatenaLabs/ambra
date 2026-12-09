// A pool step goes out as its review showed it, or not at all; a step whose fate this wallet cannot
// tell has a way out; a step done again ends on whichever of them is in a block.
import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/pool_state.dart';
import 'package:ambra/src/data/send_request.dart';
import 'package:ambra/src/data/stake_words.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/screens/stake_screen.dart';
import 'package:flutter_test/flutter_test.dart';

import 'pool_question_test.dart' show plan;

String sig(String b) => '02${b * 32}';
final kKey = sig('99');

core.StakingStateRead st({core.DelegationRecord? live, int tip = 100}) =>
    core.StakingStateRead(live: live, waiting: null, tip: tip);

core.DelegationRecord record(String signer, {String txid = 'r1'}) => core.DelegationRecord(
    txid: txid * 32, vout: 0, value: BigInt.from(100000), signer: signer, confirmed: true);

/// A reading with the note in [notes]: [known] the transactions the explorer shows (txid → mined),
/// [spentBy] who spends the note's coin.
Future<PoolState> readWith(core.StakingStateRead r,
        {required MapNoteStore notes, Map<String, bool> known = const {}, String? spentBy, int? bindHeight}) =>
    readPoolState(
      key: kKey,
      read: () async => r,
      status: (t) async => known.containsKey(t) ? (true, known[t]!) : (false, false),
      spender: (_, _) async => spentBy,
      spentInBlock: (t, _, _) async => known[t] == true,
      notes: notes,
      bindHeight: bindHeight,
    );

/// The notes the chain has not ended.
List<dynamic> activeNotes(MapNoteStore notes) =>
    [for (final n in (jsonDecode(notes.get(kPoolNotesKey) ?? '[]') as List)) if ((n as Map)['ended'] == null) n];

void main() {
  group('the join\'s review shows its payment\'s fee as an amount', () {
    test('a payment: the membership\'s fee and the payment\'s own, each an amount', () {
      final rows = joinReviewRows(plan(paymentFee: 382));
      expect(rows[1], (StakeWords.rowFees, StakeWords.joinFees('0.0000074', '0.00000382')));
    });

    test('a payment whose tSEQ is still to be moved out of the Ark: shown before it is sent', () {
      final rows = joinReviewRows(plan(paymentCoins: const []));
      expect(rows[1], (StakeWords.rowFees, StakeWords.joinFeesAfterMove('0.0000074')));
    });

    test('a coin at the staking address: one fee', () {
      expect(joinReviewRows(plan(coin: 3000))[1], (StakeWords.rowFee, StakeWords.joinFee('0.0000074')));
    });
  });

  group('at Confirm: the review, or nothing', () {
    final src = File('lib/src/screens/stake_screen.dart').readAsStringSync();
    String body(String head) {
      final a = src.indexOf(head);
      expect(a, greaterThanOrEqualTo(0), reason: head);
      return src.substring(a, src.indexOf('\n  }\n', a));
    }

    test('no step compares rates: the core takes a fee shown while it clears the minimum', () {
      expect(src.contains('.rate != plan.rate'), isFalse);
      expect(src.contains('now.rate != fee.rate'), isFalse);
    });

    test('a move and a leave check their fee at today\'s rate before they are sent', () {
      for (final head in ['Future<bool> _move(', 'Future<void> _leave() async {']) {
        final b = body(head);
        final check = b.indexOf('_feeStillHolds(raw)');
        expect(check, greaterThanOrEqualTo(0), reason: head);
        expect(check, lessThan(b.indexOf('core.sendStep(')), reason: head);
      }
    });

    test('a join and a move read the pool\'s share again, after the board', () {
      final join = body('Future<bool> _delegate() async {');
      expect(join.indexOf('_shareHolds(target'), greaterThan(join.indexOf('_stillAllowed(join: true)')));
      final move = body('Future<bool> _move(');
      expect(move.indexOf('_shareHolds(target'), greaterThan(move.indexOf('_stillAllowed(join: false')));
    });

    test('a payment moved out of the Ark is reviewed again with its coins and its fee', () {
      final join = body('Future<bool> _delegate() async {');
      final moved = join.indexOf('ensureOnChain(');
      expect(join.indexOf('return _delegate();', moved), greaterThan(moved));
    });

    test('a step the network refused leaves the earlier step\'s note as it was', () {
      for (final head in ['Future<bool> _move(', 'Future<void> _leave() async {']) {
        final b = body(head);
        expect(b.contains('restoreNote(notes, before)'), isTrue, reason: head);
        expect(b.contains('forgetUnsent('), isFalse, reason: head);
        expect(b.contains('prior: priorSteps(notes, key: key, coin: coin)'), isTrue, reason: head);
      }
    });

    test('the leave\'s review says the most the speed-up may add', () {
      expect(body('Future<void> _leave() async {').contains('StakeWords.leaveSpeedUp('), isTrue);
    });
  });

  group('the pool\'s share read again at Confirm stops a step, never changes it', () {
    final large = PoolShare(after: BigInt.from(40), all: BigInt.from(100), min: BigInt.one);
    final small = PoolShare(after: BigInt.from(20), all: BigInt.from(100), min: BigInt.one);
    test('now a third or more, and the review did not say so: stopped', () {
      expect(shareStillAsShown(large, shownLarge: false), isFalse);
    });
    test('as the review said, or now smaller: goes on', () {
      expect(shareStillAsShown(large, shownLarge: true), isTrue);
      expect(shareStillAsShown(small, shownLarge: true), isTrue);
      expect(shareStillAsShown(small, shownLarge: false), isTrue);
    });
  });

  group('a pool board that does not answer', () {
    test('"in no pool" is then could not read, with no Join', () {
      final s = boardReadState(const PoolState(PoolPhase.none, tip: 5), boardRead: false);
      expect(s.phase, PoolPhase.unknown);
      expect(poolStepsOffered(s).join, isFalse);
      expect(poolStateLine(s), StakeWords.couldNotRead);
    });
    test('a membership found all the same stands; with the board read, nothing changes', () {
      final inPool = PoolState(PoolPhase.inPool, record: record(sig('aa')), tip: 5);
      expect(boardReadState(inPool, boardRead: false).phase, PoolPhase.inPool);
      expect(boardReadState(const PoolState(PoolPhase.none), boardRead: true).phase, PoolPhase.none);
    });
  });

  group('the most the speed-up may add to a leave', () {
    test('the pair at the speed-up\'s last rate, less what the leave paid', () {
      // (235 + 150) vB at 2,000 doubled six times = 128,000 per 1000 vB: 49,280 reference atoms.
      expect(leaveSpeedUpMost(rate: BigInt.from(100000000), paid: BigInt.from(470)), BigInt.from(49280 - 470));
      // tSEQ worth twice the reference: half the atoms.
      expect(leaveSpeedUpMost(rate: BigInt.from(200000000), paid: BigInt.zero), BigInt.from(24640));
      expect(leaveSpeedUpMost(rate: BigInt.from(100000000), paid: BigInt.from(60000)), BigInt.zero);
    });
  });

  group('a step this wallet cannot tell the fate of (the rule does not bind)', () {
    Future<MapNoteStore> sent(String kind, {String txid = 's1', int? expiry = 500, List<String> prior = const []}) async {
      final notes = MapNoteStore();
      await noteSent(notes,
          key: kKey, txid: txid, expiry: expiry, kind: kind, signer: sig('bb'), coin: 'cc:0', at: 356, prior: prior);
      return notes;
    }

    test('a join past its last block, not shown: the date pool steps wait until, and the way out', () async {
      final now = DateTime(2026, 12, 3, 12);
      final s = await readWith(st(tip: 500), notes: await sent('join'));
      expect(s.phase, PoolPhase.waiting);
      expect(s.unsureUntil, 356 + kMaxExpiryBlocks);
      expect(s.unsureJoin, isTrue);
      expect(poolStepsOffered(s), (join: false, move: false, leave: false));
      expect(poolStateLine(s, now: now),
          StakeWords.unsureStep('join', StakeWords.poolName(sig('bb')), unsureDate(356 + kMaxExpiryBlocks, 500, now: now)));
      expect(unsureLine(s), StakeWords.unsureWayOut);
    });

    test('before its last block, or shown by the explorer: waiting as before', () async {
      expect((await readWith(st(tip: 499), notes: await sent('join'))).unsure, isFalse);
      expect((await readWith(st(tip: 600), notes: await sent('join'), known: {'s1': false})).unsure, isFalse);
    });

    test('where the rule binds, nothing is unsure: the expiry ends it', () async {
      final s = await readWith(st(tip: 500), notes: await sent('join'), bindHeight: 1);
      expect(s.unsure, isFalse);
      expect(s.canJoin, isTrue);
    });

    test('a move: may be done again, or the pool left', () async {
      final s = await readWith(st(live: record(sig('aa')), tip: 500), notes: await sent('move'));
      expect(s.phase, PoolPhase.inPool);
      expect(poolStepsOffered(s), (join: false, move: true, leave: true));
      expect(poolStateLine(s), startsWith('Your move to ${StakeWords.poolName(sig('bb'))} is not in a block'));
      expect(unsureLine(s), StakeWords.unsureRedo);
    });

    test('a leave (no expiry: a day past the tip it was sent at): may be done again', () async {
      final notes = await sent('leave', expiry: null);
      final before = await readWith(st(live: record(sig('aa')), tip: 356 + 143), notes: notes);
      expect(before.phase, PoolPhase.leaving);
      expect(before.canMoveOrLeave, isFalse);
      final s = await readWith(st(live: record(sig('aa')), tip: 356 + 144), notes: notes);
      expect(s.phase, PoolPhase.leaving);
      expect(poolStepsOffered(s), (join: false, move: true, leave: true));
      expect(poolStateLine(s), startsWith('Your leave from ${StakeWords.poolName(sig('aa'))}'));
      expect(unsureLine(s), StakeWords.unsureRedo);
    });

    test('the date, as the line says it', () {
      final now = DateTime(2026, 12, 3, 12);
      expect(unsureDate(160, 100, now: now), 'Thursday 3 December, 13:00');
    });
  });

  group('a step done again: whichever is in a block ends the note', () {
    final rec = record(sig('aa'));
    final coin = '${rec.txid}:0';
    Future<MapNoteStore> twice() async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: 'm1', expiry: 500, kind: 'move', signer: sig('bb'), coin: coin, at: 356);
      final prior = priorSteps(notes, key: kKey, coin: coin);
      expect(prior, ['m1']);
      await noteSent(notes,
          key: kKey, txid: 'm2', expiry: 700, kind: 'move', signer: sig('bb'), coin: coin, at: 556, prior: prior);
      return notes;
    }

    test('the earlier one in a block: no step waits, nothing is said, Move and Leave offered', () async {
      final notes = await twice();
      final moved = record(sig('bb'), txid: 'm1');
      final s = await readWith(st(live: moved, tip: 560), notes: notes, spentBy: 'm1', known: {'m1': true});
      expect(s.phase, PoolPhase.inPool);
      expect(s.waiting, isNull);
      expect(s.notice, isFalse);
      expect(poolStepsOffered(s), (join: false, move: true, leave: true));
      expect(activeNotes(notes), isEmpty);
    });

    test('the one done again in a block: the same', () async {
      final notes = await twice();
      final s = await readWith(st(live: record(sig('bb'), txid: 'm2'), tip: 560), notes: notes, known: {'m2': true});
      expect(s.waiting, isNull);
      expect(s.notice, isFalse);
      expect(activeNotes(notes), isEmpty);
    });

    test('the coin is read on every reading, also where the rule binds and before the expiry', () async {
      final notes = await twice();
      final s = await readWith(st(live: record(sig('bb'), txid: 'm1'), tip: 560),
          notes: notes, spentBy: 'm1', known: {'m1': true}, bindHeight: 1);
      expect(s.waiting, isNull, reason: 'tip 560 is before the expiry 700');
      expect(s.canMoveOrLeave, isTrue);
    });

    test('someone else\'s transaction in a block: dropped, said once', () async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: 'm2', expiry: 700, kind: 'move', signer: sig('bb'), coin: coin, at: 556);
      final s = await readWith(st(tip: 560), notes: notes, spentBy: 'x1', known: {'x1': true}, bindHeight: 1);
      expect(s.notice, isTrue);
    });

    test('refused by the network: the earlier note is put back as it was', () async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: 'm1', expiry: 500, kind: 'move', signer: sig('bb'), coin: coin, at: 356);
      final before = notes.get(kPoolNotesKey);
      await noteSent(notes, key: kKey, txid: 'm2', kind: 'move', signer: sig('bb'), coin: coin, at: 556);
      await restoreNote(notes, before);
      expect(notes.get(kPoolNotesKey), before);
    });

    test('another coin\'s note is not an earlier step of this one', () async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: 'm1', kind: 'move', signer: sig('bb'), coin: 'other:0', at: 356);
      expect(priorSteps(notes, key: kKey, coin: coin), isEmpty);
    });
  });

  test('a request to send all tSEQ to the wallet\'s own address is taken once', () {
    var told = 0;
    void listen() => told++;
    SendRequest.instance.addListener(listen);
    SendRequest.instance.sendAllToSelf('tb1qown');
    expect(told, 1);
    expect(SendRequest.instance.pending, isTrue);
    expect(SendRequest.instance.take(), 'tb1qown');
    expect(SendRequest.instance.take(), isNull);
    SendRequest.instance.removeListener(listen);
  });

  test('the words, as the web wallet has them', () {
    expect(StakeWords.sendAllToSelf, 'Send all my tSEQ to myself');
    expect(StakeWords.earlierWaits,
        'The earlier step with this pool is still waiting for the network, so this one was not taken. Nothing more was sent.');
  });
}
