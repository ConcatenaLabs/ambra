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
    core.StakingStateRead(live: live, waiting: null, tip: tip, steps: const []);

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

    test('a step is noted before it is sent, and a refusal changes no note', () {
      for (final head in ['Future<bool> _move(', 'Future<void> _leave() async {']) {
        final b = body(head);
        expect(b.indexOf('await noteSent(notes,'), lessThan(b.indexOf('core.sendStep(')), reason: head);
        for (final gone in ['restoreNote', 'forgetUnsent', 'priorSteps', 'notesSnapshot']) {
          expect(b.contains(gone), isFalse, reason: '$head: $gone');
        }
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
      final s = boardReadState(const PoolState(PoolRow.notInPool, tip: 5), boardRead: false);
      expect(s.row, PoolRow.couldNotRead);
      expect(s.canJoin, isFalse);
      expect(rowWords(s), [StakeWords.couldNotRead]);
    });
    test('a membership found all the same stands; with the board read, nothing changes', () {
      final inPool = PoolState(PoolRow.inPool, record: record(sig('aa')), tip: 5);
      expect(boardReadState(inPool, boardRead: false).row, PoolRow.inPool);
      expect(boardReadState(const PoolState(PoolRow.notInPool), boardRead: true).row, PoolRow.notInPool);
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

  group('a step not in a block and not shown, past its last block', () {
    Future<MapNoteStore> sent(String kind, {String txid = 's1', int? expiry = 500}) async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: txid, expiry: expiry, kind: kind, signer: sig('bb'), coin: 'cc:0', at: 356);
      return notes;
    }

    test('a join: Join again, where the rule binds or not; never a fresh Join', () async {
      for (final (bind, row) in [(null, PoolRow.joinUnseen), (1, PoolRow.notInTime)]) {
        final s = await readWith(st(tip: 500), notes: await sent('join'), bindHeight: bind);
        expect(s.row, row, reason: 'bind $bind');
        expect((s.canJoin, s.canJoinAgain), (false, true));
        expect(rowButtons(s), [StakeWords.joinAgain, StakeWords.chooseAnotherPool, StakeWords.sendAllToSelf]);
      }
    });

    test('shown by the explorer: joining, no step', () async {
      final s = await readWith(st(tip: 600), notes: await sent('join'), known: {'s1': false});
      expect(s.row, PoolRow.joining);
      expect(rowButtons(s), isEmpty);
    });

    test('a move: may be done again, or the pool left', () async {
      final s = await readWith(st(live: record(sig('aa')), tip: 500), notes: await sent('move'));
      expect((s.row, s.stepKind), (PoolRow.stepUnseen, 'move'));
      expect(rowButtons(s), [StakeWords.moveAgain, StakeWords.rowLeave]);
      expect(s.canMoveOrLeave, isTrue);
    });

    test('a leave, at once: may be done again', () async {
      final notes = await sent('leave', expiry: null);
      final s = await readWith(st(live: record(sig('aa')), tip: 357), notes: notes);
      expect((s.row, s.stepKind), (PoolRow.stepUnseen, 'leave'));
      expect(rowButtons(s), [StakeWords.leaveAgain, StakeWords.rowMove]);
    });
  });

  group('a step done again: whichever is in a block ends the note', () {
    final rec = record(sig('aa'));
    final coin = '${rec.txid}:0';
    Future<MapNoteStore> twice() async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: 'm1', expiry: 500, kind: 'move', signer: sig('bb'), coin: coin, at: 356);
      await noteSent(notes, key: kKey, txid: 'm2', expiry: 700, kind: 'move', signer: sig('bb'), coin: coin, at: 556);
      return notes;
    }

    test('the earlier one in a block: no step waits, nothing is said, Move and Leave offered', () async {
      final notes = await twice();
      final moved = record(sig('bb'), txid: 'm1');
      final s = await readWith(st(live: moved, tip: 560), notes: notes, spentBy: 'm1', known: {'m1': true});
      expect(s.row, PoolRow.inPool);
      expect(s.notice, isFalse);
      expect(rowButtons(s), [StakeWords.rowMove, StakeWords.rowLeave]);
      expect(activeNotes(notes), isEmpty);
    });

    test('the one done again in a block: the same', () async {
      final notes = await twice();
      final s = await readWith(st(live: record(sig('bb'), txid: 'm2'), tip: 560), notes: notes, spentBy: 'm2', known: {'m2': true});
      expect(s.row, PoolRow.inPool);
      expect(s.notice, isFalse);
      expect(activeNotes(notes), isEmpty);
    });

    test('the coin is read on every reading, also where the rule binds and before the expiry', () async {
      final notes = await twice();
      final s = await readWith(st(live: record(sig('bb'), txid: 'm1'), tip: 560),
          notes: notes, spentBy: 'm1', known: {'m1': true}, bindHeight: 1);
      expect(s.row, PoolRow.inPool, reason: 'tip 560 is before the expiry 700');
      expect(s.canMoveOrLeave, isTrue);
    });

    test('another transaction in a block: a move ends without a word; a join\'s family says so once', () async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: 'm2', expiry: 700, kind: 'move', signer: sig('bb'), coin: coin, at: 556);
      expect((await readWith(st(tip: 560), notes: notes, spentBy: 'x1', known: {'x1': true}, bindHeight: 1)).notice, isFalse);
      final joins = MapNoteStore();
      await noteSent(joins, key: kKey, txid: 'j2', expiry: 700, kind: 'join', signer: sig('bb'), coin: 'k:0', at: 556);
      expect((await readWith(st(tip: 560), notes: joins, spentBy: 'x1', known: {'x1': true}, bindHeight: 1)).notice, isTrue);
    });

    test('done again, both noted: one family by their coin', () async {
      final notes = await twice();
      expect(activeNotes(notes), hasLength(2));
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
        'The network is already holding an earlier step from this wallet that uses these coins. This screen shows where you stand once it reaches a block.');
  });
}
