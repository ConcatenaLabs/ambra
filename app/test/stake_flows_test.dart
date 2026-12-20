// The steps with a pool, the stake and its return, driven through their flows ([joinFlow],
// [moveFlow], [leaveFlow], [bondFlow], [stakeStepFlow]) with a port that answers as the network and
// the person would and records what each flow did, in order. Each test names what it would catch.
import 'dart:async';
import 'dart:convert';

import 'package:ambra/src/data/format.dart';
import 'package:ambra/src/data/pool_refusal.dart';
import 'package:ambra/src/data/pool_state.dart';
import 'package:ambra/src/data/speed_up_service.dart';
import 'package:ambra/src/data/stake_words.dart';
import 'package:ambra/src/data/stakes.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/screens/stake_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

String sig(String b) => '02${b * 32}';
final kKey = sig('99');
final kFee = core.FeeAsset(assetId: 'aa' * 32, rate: BigInt.from(100000000));

core.PoolThresholds thresholds() => core.PoolThresholds(
      createFee: BigInt.from(740),
      moveFee: BigInt.from(826),
      leaveFee: BigInt.from(470),
      floorLeaveFee: BigInt.from(24),
      leastRecord: BigInt.from(1826),
      joinRecord: BigInt.from(100000),
      joinPayment: BigInt.from(100740),
      joinCreateFee: BigInt.from(740),
      leastJoinCoin: BigInt.from(2566),
    );

core.JoinPlan plan() => core.JoinPlan(
      payment: BigInt.from(100740),
      paymentCoins: ['${'bb' * 32}:1'],
      paymentFee: BigInt.from(380),
      familyCoins: const [],
      record: BigInt.from(100000),
      createFee: BigInt.from(740),
      rate: BigInt.from(100000000),
      thresholds: thresholds(),
    );

core.DelegationRecord record(String signer, {String txid = 'r1'}) =>
    core.DelegationRecord(txid: txid * 32, vout: 0, value: BigInt.from(100000), signer: signer, confirmed: true);

final rowTen = const PoolState(PoolRow.notInPool, tip: 100);
final rowFour = PoolState(PoolRow.inPool, record: record(sig('aa')), pool: sig('aa'), tip: 100);
final found = core.FamilyJoin(pay: 'p9', recordCoin: 'p9:0', payIns: const ['c:0']);
final rowEight = PoolState(PoolRow.paymentWaiting, tip: 100, family: [found]);

/// A note store that records each write in the port's log.
class LoggedNotes implements NoteStore {
  LoggedNotes(this.log);
  final List<String> log;
  final MapNoteStore inner = MapNoteStore();
  @override
  String? get(String key) => inner.get(key);
  @override
  Future<void> set(String key, String? value) async {
    log.add('note');
    await inner.set(key, value);
  }
}

class FakePort implements PoolStepPort {
  FakePort({required this.readings, this.share, this.shareAtConfirm});
  final log = <String>[];
  late final notes_ = LoggedNotes(log);

  /// What each reading answers, in turn (the last one again once the list is used up).
  final List<PoolState> readings;
  int _reads = 0;

  /// The prompt for the PIN or fingerprint: open until the test completes it.
  Completer<bool> prompt = Completer<bool>()..complete(true);
  PoolShare? share;
  PoolShare? shareAtConfirm;
  bool confirmed = true;
  /// The record in force changed, or the fee shown no longer clears the rate, when signing.
  bool changedAtSign = false;

  /// What each signing was asked for: (the record, the fee).
  final signed = <(String, BigInt)>[];

  /// The rate each signing was asked to clear.
  final signedAt = <BigInt>[];
  BigInt? moveOutWanted;
  core.JoinSent? answer;
  Object? sendFails;
  core.FeeAsset? rate = kFee;

  /// When set, the rates each reading of them answers, in turn.
  List<core.FeeAsset>? rateSeq;
  int _rated = 0;
  final reviews = <PoolReview>[];
  final caps = <(String, BigInt)>[];
  List<core.FamilyJoin>? sentFamily;
  String? sentence;

  @override
  bool get plain => true;
  @override
  Future<core.FeeAsset?> rates() async {
    log.add('rates');
    final seq = rateSeq;
    if (seq == null) return rate;
    final i = _rated < seq.length ? _rated : seq.length - 1;
    _rated++;
    return seq[i];
  }

  @override
  Future<PoolState> readNow() async {
    log.add('read');
    final s = readings[_reads < readings.length ? _reads : readings.length - 1];
    _reads++;
    return s;
  }

  @override
  Future<bool> authenticate() {
    log.add('prompt');
    return prompt.future;
  }

  @override
  Future<bool> review(PoolReview r) async {
    log.add('review');
    reviews.add(r);
    return confirmed;
  }

  @override
  PoolShare? shareOf(String target) => log.contains('read') ? (shareAtConfirm ?? share) : share;

  @override
  Future<void> refuse(String words) async => log.add('refuse: $words');
  @override
  Future<void> failed(Object e) async => log.add('failed: $e');
  @override
  Future<NoteStore> notes() async => notes_;
  @override
  Future<String> stakerKey() async => kKey;
  @override
  Future<void> rememberSigner(String signer) async {}
  @override
  Future<BigInt> quoteSpend(String? rotateTo, core.DelegationRecord d, core.FeeAsset fee) async {
    log.add('quote');
    return BigInt.from(470);
  }

  @override
  Future<String> signSpend(String? rotateTo, core.DelegationRecord d, core.FeeAsset fee, BigInt paid) async {
    log.add('sign');
    if (changedAtSign) throw PoolRefusal(StakeWords.stepChanged);
    signed.add(('${d.txid}:${d.vout}', paid));
    signedAt.add(fee.rate);
    return 'raw';
  }
  @override
  Future<String> txIdOf(String raw) async => 's1';
  @override
  Future<int?> expiryOf(String raw) async => 600;
  @override
  Future<core.StepSent> sendStep(String raw) async {
    log.add('send');
    if (sendFails != null) throw sendFails!;
    return const core.StepSent(txid: 's1', surely: true);
  }

  @override
  Future<void> capFor(String txid, BigInt most, int? at) async {
    log.add('cap');
    caps.add((txid, most));
  }

  @override
  Future<core.JoinPlan> joinPlan(core.FeeAsset fee, List<core.FamilyJoin> family) async {
    log.add('plan');
    return plan();
  }

  @override
  Future<BigInt?> moveOutNeed(core.JoinPlan plan) async => moveOutWanted;
  @override
  Future<bool> moveOut(BigInt need) async {
    log.add('moveOut');
    return true;
  }

  @override
  Future<core.JoinBuilt> buildJoin(String target, core.JoinPlan plan, core.FeeAsset fee, List<core.FamilyJoin> family) async {
    log.add('build');
    return core.JoinBuilt(
        record: const core.SentRecord(txid: 'r2', expiry: 600, spends: 'p2:0'),
        recordHex: '00',
        coinValue: BigInt.from(100740),
        paymentHex: '00',
        paymentTxid: 'p2',
        paymentCoins: const ['c:0']);
  }

  @override
  Future<core.JoinSent> sendJoin(core.JoinBuilt built, List<core.FamilyJoin> family) async {
    log.add('send');
    sentFamily = family;
    return answer ??
        core.JoinSent(
            record: const core.SentRecord(txid: 'r2', expiry: 600, spends: 'p2:0'),
            conflict: false,
            payment: core.StepOutcome.accepted,
            recordOutcome: core.StepOutcome.accepted,
            paymentCoins: const ['c:0']);
  }

  @override
  void answered(String s) {
    log.add('answered');
    sentence = s;
  }

  @override
  Future<void> sent(String words) async => log.add('sent');

  List<Map<String, dynamic>> get stored =>
      [for (final n in jsonDecode(notes_.get(kPoolNotesKey) ?? '[]') as List) Map<String, dynamic>.from(n as Map)];
}

void main() {
  group('Confirm: read again, the prompt, read again (catches: no reading after the prompt; a reading that compares nothing)', () {
    test('a family that arrives while the prompt is open stops the join: nothing built, noted or sent', () async {
      final p = FakePort(readings: [rowTen, rowEight]);
      p.prompt = Completer<bool>();
      final done = joinFlow(p, st: rowTen, target: sig('bb'));
      // The person leaves the prompt open; another device's payment arrives meanwhile.
      await pumpEventQueue();
      expect(p.log.last, 'prompt', reason: 'held at the prompt');
      p.prompt.complete(true);
      expect(await done, StepEnd.again);
      expect(p.log.where((e) => e == 'read'), hasLength(2), reason: 'read again after the prompt');
      for (final e in ['build', 'note', 'send']) {
        expect(p.log, isNot(contains(e)));
      }
    });

    test('the same family with another row also stops it', () async {
      final p = FakePort(readings: [rowTen, PoolState(PoolRow.joinUnseen, tip: 101, family: [found])]);
      expect(await joinFlow(p, st: rowTen, target: sig('bb')), StepEnd.again);
      expect(p.log, isNot(contains('build')));
    });

    test('a note that cannot be written stops a join and a leave before anything is sent (catches: a failed '
        'note write passed over)', () async {
      final j = FakePort(readings: [rowEight]);
      j.notes_.inner.failWrites = true;
      expect(await joinFlow(j, st: rowEight, target: sig('bb')), StepEnd.stopped);
      expect(j.log, isNot(contains('send')));
      final l = FakePort(readings: [rowFour]);
      l.notes_.inner.failWrites = true;
      expect(await leaveFlow(l, st: rowFour, d: record(sig('aa'))), StepEnd.stopped);
      expect(l.log, isNot(contains('send')));
    });

    test('the same row with a family changed at the prompt stops it: compared in full after the prompt, '
        'not by its row (catches: the reading after the prompt held to the row alone)', () async {
      final other = core.FamilyJoin(pay: 'p7', recordCoin: 'p7:0', payIns: const ['c7:0']);
      final grown = PoolState(rowEight.row, tip: rowEight.tip, pool: rowEight.pool, family: [...rowEight.family, other]);
      final p = FakePort(readings: [rowEight, grown]);
      expect(await joinFlow(p, st: rowEight, target: sig('bb')), StepEnd.again);
      expect(p.log.where((e) => e == 'read'), hasLength(2), reason: 'read again after the prompt');
      expect(p.log, isNot(contains('build')));
    });

    test('confirmStep alone: changed after the prompt, again; unchanged, send; not passed, cancelled', () async {
      var n = 0;
      final states = [rowTen, rowEight];
      Future<PoolState> read() async => states[n++ < 1 ? 0 : 1];
      final (v, _) = await confirmStep(
          read: read, allowed: (s) => s.canJoin || s.canJoinAgain, holds: (s) => joinReviewHolds(rowTen, s), authenticate: () async => true);
      expect(v, ConfirmVerdict.again);
      final (same, _) = await confirmStep(
          read: () async => rowTen, allowed: (s) => s.canJoin, holds: (s) => joinReviewHolds(rowTen, s), authenticate: () async => true);
      expect(same, ConfirmVerdict.send);
      final (no, _) = await confirmStep(
          read: () async => rowTen, allowed: (s) => s.canJoin, holds: (s) => true, authenticate: () async => false);
      expect(no, ConfirmVerdict.cancelled);
    });
  });

  group('a join', () {
    test('rates, plan, review, rates, read, prompt, read, build, note, send, in that order, with its family '
        '(catches: a review before the rate; a send before the note; a build before the prompt)', () async {
      final p = FakePort(readings: [rowEight]);
      expect(await joinFlow(p, st: rowEight, target: sig('bb')), StepEnd.done);
      expect(p.log, ['rates', 'plan', 'review', 'rates', 'read', 'prompt', 'read', 'build', 'note', 'send', 'sent']);
      expect(p.sentFamily!.single.pay, 'p9', reason: 'the family it was planned from');
      expect(p.stored.single['pay'], 'p2', reason: 'the note names what was built');
    });

    test('an answer adds one sentence and never touches the note (catches: a refusal that rewrites or drops notes)', () async {
      for (final (conflict, words) in [(true, StakeWords.earlierWaits), (false, StakeWords.notTaken(StakeWords.reasonFee))]) {
        final p = FakePort(readings: [rowTen])
          ..answer = core.JoinSent(
              record: const core.SentRecord(txid: 'r2', expiry: 600, spends: 'p2:0'),
              reason: conflict ? 'insufficient fee, rejecting replacement x' : 'min relay fee not met, 10 < 37',
              conflict: conflict,
              payment: core.StepOutcome.refused,
              recordOutcome: core.StepOutcome.notAttempted,
              paymentCoins: const ['c:0']);
        expect(await joinFlow(p, st: rowTen, target: sig('bb')), StepEnd.done);
        expect(p.sentence, words);
        expect(p.log.where((e) => e == 'note'), hasLength(1), reason: 'written once, before the send, and left');
        expect(p.stored.single['txid'], 'r2');
      }
    });

    test('a payment moved out of the Ark first is reviewed again with its coins (catches: building without that review)', () async {
      final p = FakePort(readings: [rowTen])..moveOutWanted = BigInt.from(100740);
      expect(await joinFlow(p, st: rowTen, target: sig('bb')), StepEnd.fresh);
      expect(p.reviews.single.body, contains(StakeWords.joinMovesOut));
      expect(p.log, ['rates', 'plan', 'review', 'rates', 'moveOut']);
    });

    test('the pool\'s share read again at Confirm: a third or more now stops it (catches: the share not read again)', () async {
      final small = PoolShare(after: BigInt.from(20), all: BigInt.from(100), min: BigInt.one);
      final large = PoolShare(after: BigInt.from(40), all: BigInt.from(100), min: BigInt.one);
      final p = FakePort(readings: [rowTen], share: small, shareAtConfirm: large);
      expect(await joinFlow(p, st: rowTen, target: sig('bb')), StepEnd.again);
      expect(p.log, isNot(contains('build')));
    });

    test('no rate compared: the rate read at Confirm goes to the core, which takes a fee shown while it clears '
        'the minimum (catches: refusing because the rate moved)', () async {
      final moved = core.FeeAsset(assetId: kFee.assetId, rate: BigInt.from(90000000));
      final p = FakePort(readings: [rowTen])..rateSeq = [kFee, moved];
      expect(await joinFlow(p, st: rowTen, target: sig('bb')), StepEnd.done);
      expect(p.log, contains('send'));
    });
  });

  group('a move and a leave', () {
    test('a move: rates, quote, review, rates, read, then signed against the reviewed record paying the fee '
        'shown, note, send (catches: signed before Confirm; a send before its note)', () async {
      final p = FakePort(readings: [rowFour]);
      expect(await moveFlow(p, st: rowFour, d: record(sig('aa')), target: sig('bb')), StepEnd.done);
      expect(p.log, ['rates', 'quote', 'review', 'rates', 'read', 'sign', 'note', 'send', 'sent']);
      expect(p.signed.single, ('${'r1' * 32}:0', BigInt.from(470)));
      // Signed at today's rate, read after the review, never the review's.
      final moved = core.FeeAsset(assetId: kFee.assetId, rate: BigInt.from(90000000));
      final q = FakePort(readings: [rowFour])..rateSeq = [kFee, moved];
      await moveFlow(q, st: rowFour, d: record(sig('aa')), target: sig('bb'));
      expect(q.signedAt.single, moved.rate);
    });

    test('a move or a leave whose record changed, or whose fee no longer clears the rate, by the time it is '
        'signed: shown again, nothing noted or sent', () async {
      for (final leave in [false, true]) {
        final p = FakePort(readings: [rowFour])..changedAtSign = true;
        final end = leave
            ? await leaveFlow(p, st: rowFour, d: record(sig('aa')))
            : await moveFlow(p, st: rowFour, d: record(sig('aa')), target: sig('bb'));
        expect(end, StepEnd.again);
        expect(p.log, isNot(anyOf(contains('note'), contains('send'), contains('cap'))));
      }
    });

    test('a record that changed between the review and Confirm: nothing is signed, the row is read and said '
        '(catches: a step signed before Confirm or against another record)', () async {
      final other = PoolState(PoolRow.inPool, record: record(sig('aa'), txid: 'r2'), pool: sig('aa'), tip: 101);
      for (final leave in [false, true]) {
        final p = FakePort(readings: [other]);
        final end = leave
            ? await leaveFlow(p, st: rowFour, d: record(sig('aa')))
            : await moveFlow(p, st: rowFour, d: record(sig('aa')), target: sig('bb'));
        expect(end, isNot(StepEnd.done));
        expect(p.log, contains('read'));
        expect(p.log, isNot(anyOf(contains('sign'), contains('note'), contains('send'))));
      }
    });

    test('a move whose pool now holds a third or more: reviewed again', () async {
      final small = PoolShare(after: BigInt.from(20), all: BigInt.from(100), min: BigInt.one);
      final large = PoolShare(after: BigInt.from(40), all: BigInt.from(100), min: BigInt.one);
      final p = FakePort(readings: [rowFour], share: small, shareAtConfirm: large);
      expect(await moveFlow(p, st: rowFour, d: record(sig('aa')), target: sig('bb')), StepEnd.again);
      expect(p.log, isNot(contains('note')));
    });

    test('a refused send changes no note', () async {
      final p = FakePort(readings: [rowFour])..sendFails = Exception('the network refused it: bad-txns-inputs-missingorspent');
      expect(await moveFlow(p, st: rowFour, d: record(sig('aa')), target: sig('bb')), StepEnd.stopped);
      expect(p.stored.single['txid'], 's1', reason: 'kept as written');
      expect(p.log.where((e) => e == 'note'), hasLength(1));
    });

    test('a leave: rates first, its review says the most the speed-up may add, the cap set and the note written '
        'before the send (catches: no cap, or a cap after the send; the line missing)', () async {
      final p = FakePort(readings: [rowFour]);
      expect(await leaveFlow(p, st: rowFour, d: record(sig('aa'))), StepEnd.done);
      expect(p.log, ['rates', 'quote', 'review', 'rates', 'read', 'sign', 'cap', 'note', 'send', 'sent']);
      final most = leaveSpeedUpMost(rate: kFee.rate, paid: BigInt.from(470));
      expect(p.caps.single, ('s1', most));
      expect(p.reviews.single.after, StakeWords.leaveSpeedUp(formatAtoms(most.toString(), 8)));
    });

    test('a join of this key that could still be mined waits: the Leave confirmation says, after its line, that '
        'leaving lets it through; the Move confirmation says nothing of it', () async {
      final waiting = WaitingStep(txid: 'j2', signer: sig('cc'), expiry: 300, moves: false);
      final st = PoolState(PoolRow.inPool, record: record(sig('aa')), pool: sig('aa'), tip: 100, waiting: waiting, joinsCanGoThrough: [waiting]);
      final p = FakePort(readings: [st]);
      expect(await leaveFlow(p, st: st, d: record(sig('aa'))), StepEnd.done);
      final most = leaveSpeedUpMost(rate: kFee.rate, paid: BigInt.from(470));
      expect(p.reviews.single.after,
          '${StakeWords.leaveSpeedUp(formatAtoms(most.toString(), 8))}\n\n${StakeWords.joinStillWaiting(StakeWords.poolName(sig('cc')))}');
      final m = FakePort(readings: [st]);
      await moveFlow(m, st: st, d: record(sig('aa')), target: sig('bb'));
      expect(m.reviews.single.after ?? '', isNot(contains(StakeWords.joinStillWaiting(StakeWords.poolName(sig('cc'))))));
      // One that could not be mined any more (where the statements rule binds, past its last block): nothing said.
      final past = PoolState(PoolRow.inPool, record: record(sig('aa')), pool: sig('aa'), tip: 100, waiting: waiting);
      final q = FakePort(readings: [past]);
      await leaveFlow(q, st: past, d: record(sig('aa')));
      expect(q.reviews.single.after, StakeWords.leaveSpeedUp(formatAtoms(most.toString(), 8)));
      // Two joins that could each go through: each is said.
      final other = WaitingStep(txid: 'j3', signer: sig('dd'), expiry: 300, moves: false);
      final two = PoolState(PoolRow.inPool, record: record(sig('aa')), pool: sig('aa'), tip: 100, waiting: waiting, joinsCanGoThrough: [waiting, other]);
      final t = FakePort(readings: [two]);
      await leaveFlow(t, st: two, d: record(sig('aa')));
      for (final pool in [sig('cc'), sig('dd')]) {
        expect(t.reviews.single.after, contains(StakeWords.joinStillWaiting(StakeWords.poolName(pool))));
      }
    });

    test('a join of this key that arrives while the Leave confirmation is open: shown again, nothing signed '
        '(catches: the review held without its waiting joins)', () async {
      final join = WaitingStep(txid: 'j4', signer: sig('ee'), expiry: 300, moves: false);
      final arrived = PoolState(PoolRow.inPool, record: record(sig('aa')), pool: sig('aa'), tip: 100, waiting: join, joinsCanGoThrough: [join]);
      final p = FakePort(readings: [arrived]);
      expect(await leaveFlow(p, st: rowFour, d: record(sig('aa'))), StepEnd.again);
      expect(p.log, isNot(contains('sign')));
    });

    test('no review before today\'s rate: a rate that cannot be read stops each step before its review', () async {
      for (final run in [
        (FakePort p) => joinFlow(p, st: rowTen, target: sig('bb')),
        (FakePort p) => moveFlow(p, st: rowFour, d: record(sig('aa')), target: sig('bb')),
        (FakePort p) => leaveFlow(p, st: rowFour, d: record(sig('aa'))),
      ]) {
        final p = FakePort(readings: [rowFour])..rate = null;
        expect(await run(p), StepEnd.stopped);
        expect(p.log, ['rates']);
      }
    });
  });

  group('a stake and its return read the rates before their review (catches: a review before the rates)', () {
    test('the stake', () async {
      for (final ok in [true, false]) {
        final p = _Bond(ratesOk: ok);
        await bondFlow(p, BigInt.from(4000000000000), margin: BigInt.from(1000));
        expect(p.log, ok ? ['rates', 'moveOut', 'review', 'send'] : ['rates']);
      }
    });

    test('taking back and returning', () async {
      for (final unbond in [true, false]) {
        for (final ok in [true, false]) {
          final p = _Step(ratesOk: ok);
          expect(await stakeStepFlow(p, unbond: unbond), ok);
          expect(p.log, ok ? ['busy', 'rates', 'review', 'prompt', 'build', 'broadcast', 'after', 'idle'] : ['busy', 'rates', 'idle']);
        }
      }
    });

    test('a build that fails ends the step: its button and every other is pressed again '
        '(catches: the busy mark cleared only by a send)', () async {
      for (final unbond in [true, false]) {
        final p = _Step(ratesOk: true, failBuild: true);
        expect(await stakeStepFlow(p, unbond: unbond), isFalse);
        expect(p.log, ['busy', 'rates', 'review', 'prompt', 'build', 'say', 'idle']);
      }
    });
  });

  test('a speed-up cap is kept while its transaction is in a block, until the kit\'s ceiling '
      '(catches: a cap dropped for being in a block)', () {
    final caps = <String, dynamic>{'l1': {'cap': '4881', 'spent': '0', 'at': 100}};
    SpeedUpService.capsAfterPass(caps, 100 + 10080, inBlock: {'l1'});
    expect(caps.containsKey('l1'), isTrue);
    SpeedUpService.capsAfterPass(caps, 101 + 10080, inBlock: {'l1'});
    expect(caps.containsKey('l1'), isFalse);
  });

  test('the speed-up\'s own pass keeps the cap of a transaction in a block, until the kit\'s ceiling '
      '(catches: a cap dropped in the pass itself)', () async {
    SharedPreferences.setMockInitialValues({});
    await SpeedUpService.instance.capFor('l1', BigInt.from(4881), at: 100);
    Future<void> pass(int tip) => SpeedUpService.instance.tick(
          mnemonic: () async => 'words',
          sync: (_) async => core.WalletSync(
              tipHeight: tip, tipHash: '00' * 32, balances: const [], largestCoins: const [], nextIndex: 0),
          transactions: (_) async => [
            core.TxRow(txid: 'l1', height: 101, kind: 'outgoing', fee: BigInt.from(500), feeAsset: 'aa' * 32, deltas: const []),
          ],
        );
    Future<bool> kept() async => (await SharedPreferences.getInstance()).getString('ambra.sped.caps')!.contains('"l1"');
    await pass(102);
    expect(await kept(), isTrue, reason: 'in a block, the cap is kept: a replaced block puts it back in the mempool');
    await pass(100 + 10080);
    expect(await kept(), isTrue);
    await pass(101 + 10080);
    expect(await kept(), isFalse, reason: 'past the kit\'s ceiling');
  });

  group('PoolSection: StepEnd.again re-reads and stops on a changed row, and pool actions mark busy from the first tap', () {
    const mnemonic = 'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about';
    final bondedStake = core.StakeEntry(
      txid: '11' * 32,
      vout: 0,
      value: BigInt.from(4000000000000),
      state: 'bonded',
      lock: 'time',
      height: 10,
      maturesAtHeight: null,
      maturesAtTime: BigInt.from(2000000000),
      tipTime: BigInt.from(1900000000),
      claimableAtAnchor: null,
      tipAnchor: null,
    );

    testWidgets('Leave and Move on StepEnd.again call readNow() and stop instead of looping when the row changed',
        (tester) async {
      FlutterSecureStorage.setMockInitialValues({'ambra.mnemonic': mnemonic});
      SharedPreferences.setMockInitialValues({});
      StakeHoldings.instance.debugSet([bondedStake], delegation: record(sig('aa')));
      addTearDown(() {
        debugPoolStepPort = null;
        StakeHoldings.instance.clear();
      });

      // 1. Leave: quoteSpend throws STEP_CHANGED because another device's leave entered the mempool
      // (row is now stepWaiting, !canMoveOrLeave). Must re-read and stop after one notice dialog.
      final leavingNow = PoolState(
        PoolRow.stepWaiting,
        record: record(sig('aa')),
        pool: sig('aa'),
        stepKind: 'leave',
        tip: 101,
      );
      final leavePort = _ScreenDelegatingPort(readings: [leavingNow], failQuotes: 4);
      debugPoolStepPort = (screen) => leavePort..attach(screen);

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: PoolSection(
              plain: true,
              autoLoad: false,
              initialState: rowFour,
              initialPoolSigners: [sig('aa'), sig('bb')],
            ),
          ),
        ),
      ));

      await tester.tap(find.byKey(ValueKey('rowButton-${StakeWords.rowLeave}')));
      await tester.pumpAndSettle();
      expect(find.text(StakeWords.stepChanged), findsOneWidget);

      await tester.tap(find.text(StakeWords.ok));
      await tester.pumpAndSettle();

      expect(find.text(StakeWords.stepChanged), findsNothing, reason: 'must not loop on StepEnd.again');
      expect(leavePort.quotes, 1, reason: 'stopped once readNow() showed stepWaiting');
      expect(leavePort.log, contains('read'), reason: 'readNow() called before recursing');
      expect(find.text(StakeWords.leavingPool(StakeWords.poolName(sig('aa')))), findsOneWidget);

      // 2. Move: start from rowFour, choose pool bb, tap Move; quoteSpend throws STEP_CHANGED while
      // readNow() reveals the membership already ended (notInPool, !canMoveOrLeave). Stops cleanly.
      final movePort = _ScreenDelegatingPort(readings: [rowTen], failQuotes: 4);
      debugPoolStepPort = (screen) => movePort..attach(screen);

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: PoolSection(
              key: const ValueKey('moveCase'),
              plain: true,
              autoLoad: false,
              initialState: rowFour,
              initialPoolSigners: [sig('aa'), sig('bb')],
            ),
          ),
        ),
      ));

      await tester.tap(find.byKey(ValueKey('pool-${sig('bb').substring(0, 8)}')));
      await tester.pump();
      await tester.tap(find.byKey(ValueKey('rowButton-${StakeWords.rowMove}')));
      await tester.pumpAndSettle();
      expect(find.text(StakeWords.stepChanged), findsOneWidget);

      await tester.tap(find.text(StakeWords.ok));
      await tester.pumpAndSettle();

      expect(find.text(StakeWords.stepChanged), findsNothing, reason: 'Move must not loop when row changed to notInPool');
      expect(movePort.quotes, 1);
      expect(movePort.log, contains('read'));
      expect(find.text(StakeWords.notInPool), findsOneWidget);

      // 3. When readNow() returns a new record r2 still in PoolRow.inPool (canMoveOrLeave), Leave
      // re-quotes against r2 once and shows its confirmation.
      final r2State = PoolState(PoolRow.inPool, record: record(sig('aa'), txid: 'r2'), pool: sig('aa'), tip: 102);
      final retryPort = _ScreenDelegatingPort(readings: [r2State], failQuotes: 1);
      debugPoolStepPort = (screen) => retryPort..attach(screen);

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: PoolSection(
              key: const ValueKey('retryCase'),
              plain: true,
              autoLoad: false,
              initialState: rowFour,
              initialPoolSigners: [sig('aa'), sig('bb')],
            ),
          ),
        ),
      ));

      await tester.tap(find.byKey(ValueKey('rowButton-${StakeWords.rowLeave}')));
      await tester.pumpAndSettle();
      expect(find.text(StakeWords.stepChanged), findsOneWidget);
      await tester.tap(find.text(StakeWords.ok));
      await tester.pumpAndSettle();

      expect(retryPort.quotes, 2);
      expect(retryPort.quotedRecords, ['${'r1' * 32}:0', '${'r2' * 32}:0']);
      expect(retryPort.reviews, hasLength(1));
    });

    testWidgets('a rapid double-tap on a pool action button while rates() loads opens one review, never two',
        (tester) async {
      FlutterSecureStorage.setMockInitialValues({'ambra.mnemonic': mnemonic});
      SharedPreferences.setMockInitialValues({});
      StakeHoldings.instance.debugSet([bondedStake], delegation: record(sig('aa')));
      addTearDown(() {
        debugPoolStepPort = null;
        StakeHoldings.instance.clear();
      });

      final heldRates = Completer<core.FeeAsset?>();
      var portsMade = 0;
      final port = _ScreenDelegatingPort(readings: [rowFour], heldRates: heldRates);
      debugPoolStepPort = (screen) {
        portsMade++;
        return port..attach(screen);
      };

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: PoolSection(
              plain: true,
              autoLoad: false,
              initialState: rowFour,
              initialPoolSigners: [sig('aa'), sig('bb')],
            ),
          ),
        ),
      ));

      final leaveBtn = find.byKey(ValueKey('rowButton-${StakeWords.rowLeave}'));
      await tester.tap(leaveBtn);
      await tester.pump();
      // Second tap while rates() is still in flight must be ignored because _busy is already true.
      await tester.tap(leaveBtn, warnIfMissed: false);
      await tester.pump();

      heldRates.complete(kFee);
      await tester.pumpAndSettle();

      expect(portsMade, 1, reason: 'second tap while rates() loads must not start a second flow');
      expect(port.reviews, hasLength(1));
    });

    testWidgets('Leave and Move stop cleanly at _maxAgainRetries (3) when canMoveOrLeave stays true and every quote throws STEP_CHANGED',
        (tester) async {
      FlutterSecureStorage.setMockInitialValues({'ambra.mnemonic': mnemonic});
      SharedPreferences.setMockInitialValues({});
      StakeHoldings.instance.debugSet([bondedStake], delegation: record(sig('aa')));
      addTearDown(() {
        debugPoolStepPort = null;
        StakeHoldings.instance.clear();
      });

      // 1. Leave: readNow() keeps returning rowFour (canMoveOrLeave == true) while every quote
      // throws STEP_CHANGED. Runs 1 initial attempt + 3 retries (_maxAgainRetries = 3) and stops.
      final leavePort = _ScreenDelegatingPort(readings: [rowFour], failQuotes: 10);
      debugPoolStepPort = (screen) => leavePort..attach(screen);

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: PoolSection(
              key: const ValueKey('leaveRetryCap'),
              plain: true,
              autoLoad: false,
              initialState: rowFour,
              initialPoolSigners: [sig('aa'), sig('bb')],
            ),
          ),
        ),
      ));

      await tester.tap(find.byKey(ValueKey('rowButton-${StakeWords.rowLeave}')));
      await tester.pumpAndSettle();
      for (var i = 0; i < 4; i++) {
        expect(find.text(StakeWords.stepChanged), findsOneWidget, reason: 'Leave notice dialog #${i + 1}');
        await tester.tap(find.text(StakeWords.ok));
        await tester.pumpAndSettle();
      }
      expect(find.text(StakeWords.stepChanged), findsNothing, reason: 'Leave stops cleanly at 3 retries');
      expect(leavePort.quotes, 4, reason: '1 initial quote + 3 retries');
      expect(leavePort.log.where((e) => e == 'read'), hasLength(4));
      expect(leavePort.reviews, isEmpty);

      // 2. Move: same steady canMoveOrLeave with every quote throwing STEP_CHANGED stops at 3 retries.
      final movePort = _ScreenDelegatingPort(readings: [rowFour], failQuotes: 10);
      debugPoolStepPort = (screen) => movePort..attach(screen);

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: PoolSection(
              key: const ValueKey('moveRetryCap'),
              plain: true,
              autoLoad: false,
              initialState: rowFour,
              initialPoolSigners: [sig('aa'), sig('bb')],
            ),
          ),
        ),
      ));

      await tester.tap(find.byKey(ValueKey('pool-${sig('bb').substring(0, 8)}')));
      await tester.pump();
      await tester.tap(find.byKey(ValueKey('rowButton-${StakeWords.rowMove}')));
      await tester.pumpAndSettle();
      for (var i = 0; i < 4; i++) {
        expect(find.text(StakeWords.stepChanged), findsOneWidget, reason: 'Move notice dialog #${i + 1}');
        await tester.tap(find.text(StakeWords.ok));
        await tester.pumpAndSettle();
      }
      expect(find.text(StakeWords.stepChanged), findsNothing, reason: 'Move stops cleanly at 3 retries');
      expect(movePort.quotes, 4, reason: '1 initial quote + 3 retries');
      expect(movePort.log.where((e) => e == 'read'), hasLength(4));
      expect(movePort.reviews, isEmpty);
    });
  });
}

class _ScreenDelegatingPort extends FakePort {
  _ScreenDelegatingPort({required super.readings, this.failQuotes = 0, this.heldRates}) {
    confirmed = false;
  }
  final int failQuotes;
  final Completer<core.FeeAsset?>? heldRates;
  PoolStepPort? _screen;
  int quotes = 0;
  final quotedRecords = <String>[];

  void attach(PoolStepPort screen) => _screen = screen;

  @override
  Future<core.FeeAsset?> rates() {
    log.add('rates');
    return heldRates != null ? heldRates!.future : super.rates();
  }

  @override
  Future<void> refuse(String words) async {
    log.add('refuse: $words');
    await _screen!.refuse(words);
  }

  @override
  Future<BigInt> quoteSpend(String? rotateTo, core.DelegationRecord d, core.FeeAsset fee) async {
    quotes++;
    quotedRecords.add('${d.txid}:${d.vout}');
    if (quotes <= failQuotes) {
      throw PoolRefusal(StakeWords.stepChanged);
    }
    return super.quoteSpend(rotateTo, d, fee);
  }
}

class _Bond implements BondPort {
  _Bond({required this.ratesOk});
  final bool ratesOk;
  final log = <String>[];
  @override
  bool get plain => true;
  @override
  Future<bool> readRates() async {
    log.add('rates');
    return ratesOk;
  }

  @override
  Future<bool> moveOut(BigInt need) async {
    log.add('moveOut');
    return true;
  }

  @override
  bool holdsMoreThan(BigInt atoms) => true;
  @override
  Future<bool> review(BigInt atoms) async {
    log.add('review');
    return true;
  }

  @override
  Future<void> send(BigInt atoms) async => log.add('send');
  @override
  void say(String words) => log.add('say');
}

class _Step implements StakeStepPort {
  _Step({required this.ratesOk, this.failBuild = false});
  final bool ratesOk;
  final bool failBuild;
  final log = <String>[];
  @override
  Future<core.FeeAsset?> rates() async {
    log.add('rates');
    return ratesOk ? kFee : null;
  }

  @override
  Future<bool> review({required bool unbond}) async {
    log.add('review');
    return true;
  }

  @override
  Future<bool> authenticate() async {
    log.add('prompt');
    return true;
  }

  @override
  Future<String> build(core.FeeAsset fee, {required bool unbond}) async {
    log.add('build');
    if (failBuild) throw StateError('the explorer did not answer');
    return 'raw';
  }

  @override
  Future<String> broadcast(String raw) async {
    log.add('broadcast');
    return 'tx';
  }

  @override
  Future<void> after(String txid, {required bool unbond}) async => log.add('after');
  @override
  void say(String words) => log.add('say');
  @override
  void busy(bool on) => log.add(on ? 'busy' : 'idle');
}
