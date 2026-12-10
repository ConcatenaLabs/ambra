// The notes of pool steps: an ending by a block is kept and read again; a join's error forgets its
// note only with the evidence; a leave's speed-up never pays more than its review showed.
import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/config.dart';
import 'package:ambra/src/data/pool_state.dart';
import 'package:ambra/src/data/speed_up_service.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/screens/stake_screen.dart';
import 'package:flutter_test/flutter_test.dart';

String sig(String b) => '02${b * 32}';
final kKey = sig('99');

core.StakingStateRead st({core.DelegationRecord? live, core.WaitingRecordInfo? waiting, int tip = 100}) =>
    core.StakingStateRead(live: live, waiting: waiting, tip: tip);

core.DelegationRecord record(String signer, {String txid = 'r1'}) => core.DelegationRecord(
    txid: txid * 32, vout: 0, value: BigInt.from(100000), signer: signer, confirmed: true);

core.WaitingRecordInfo waitingJoin(String txid) => core.WaitingRecordInfo(
    txid: txid, signer: sig('aa'), expiry: 500, moves: false, vout: 0, value: BigInt.from(100000));

/// A reading: [mined] the transactions in a block, [known] those the explorer holds (mined or
/// not), [spentBy] who spends the note's coin, [inBlock] what corroborating that spender answers
/// (null: could not read).
Future<PoolState> readWith(core.StakingStateRead r,
        {required MapNoteStore notes,
        Set<String> mined = const {},
        Set<String> known = const {},
        String? spentBy,
        Map<String, String?>? spentByCoin,
        Map<String, bool>? inBlockFor,
        bool? inBlock = true,
        Map<String, String?> firstInputs = const {},
        int? bindHeight}) =>
    readPoolState(
      key: kKey,
      read: () async => r,
      status: (t) async => (known.contains(t) || mined.contains(t), mined.contains(t)),
      spender: (t, v) async {
        final by = spentByCoin != null ? spentByCoin['$t:$v'] : spentBy;
        if (by == 'unreadable') throw Exception('503');
        return by;
      },
      spentInBlock: (b, t, v) async =>
          (inBlockFor != null ? inBlockFor['$b|$t:$v'] : inBlock) ?? (throw Exception('could not read')),
      firstInput: (t) async => firstInputs.containsKey(t) ? firstInputs[t] : throw Exception('503'),
      notes: notes,
      bindHeight: bindHeight,
    );

List<Map<String, dynamic>> stored(MapNoteStore notes) =>
    [for (final n in jsonDecode(notes.get(kPoolNotesKey) ?? '[]') as List) Map<String, dynamic>.from(n as Map)];

Future<MapNoteStore> joinNoted({String txid = 'j1', String? coin = 'cc:0'}) async {
  final notes = MapNoteStore();
  await noteSent(notes, key: kKey, txid: txid, expiry: 500, kind: 'join', signer: sig('aa'), coin: coin, at: 356);
  return notes;
}

void main() {
  group('an ending by a block is kept, and undone when the block is replaced', () {
    test('mined, then its block replaced: waiting again, no Join; mined again: ended', () async {
      final notes = await joinNoted();
      final mined = await readWith(st(live: record(sig('aa')), tip: 400), notes: notes, mined: {'j1'});
      expect(mined.phase, PoolPhase.inPool);
      expect(stored(notes).single['ended'], {'by': 'j1'});
      final replaced = await readWith(st(waiting: waitingJoin('j1'), tip: 399), notes: notes, known: {'j1'});
      expect(replaced.canJoin, isFalse);
      expect(replaced.phase, PoolPhase.waiting);
      expect(stored(notes).single['ended'], isNull, reason: 'active again exactly as it was');
      expect(stored(notes).single['txid'], 'j1');
      final again = await readWith(st(live: record(sig('aa')), tip: 401), notes: notes, mined: {'j1'});
      expect(again.waiting, isNull);
      expect(stored(notes).single['ended'], {'by': 'j1'});
    });

    test('mined and gone from the explorer altogether: waiting again, never "no pool"', () async {
      final notes = await joinNoted();
      await readWith(st(live: record(sig('aa')), tip: 400), notes: notes, mined: {'j1'});
      final gone = await readWith(st(tip: 399), notes: notes);
      expect(gone.canJoin, isFalse);
    });

    test('its coin spent in a block: said once; that block replaced: the notice withdrawn, waiting again', () async {
      final notes = await joinNoted();
      final spent = await readWith(st(tip: 400), notes: notes, spentBy: 'x1', inBlock: true);
      expect(spent.notice, isTrue);
      expect(spent.canJoin, isTrue);
      expect(await takeNotice(notes, key: kKey), PoolNotice.spent);
      expect(spentNoticeStands(notes, key: kKey), isTrue, reason: 'said, and still standing');
      final replaced = await readWith(st(tip: 399), notes: notes, spentBy: 'x1', inBlock: false);
      expect(replaced.canJoin, isFalse);
      expect(replaced.notice, isFalse);
      expect(spentNoticeStands(notes, key: kKey), isFalse, reason: 'withdrawn, said or not');
      // Spent again by a block: said again, once.
      final again = await readWith(st(tip: 401), notes: notes, spentBy: 'x1', inBlock: true);
      expect(again.notice, isTrue);
      expect(await takeNotice(notes, key: kKey), PoolNotice.spent);
      expect(await takeNotice(notes, key: kKey), isNull);
    });

    test('an ending by its own record leaves no notice behind', () async {
      final notes = await joinNoted();
      await readWith(st(tip: 400), notes: notes, spentBy: 'x1', inBlock: true);
      await readWith(st(tip: 399), notes: notes, spentBy: 'x1', inBlock: false);
      final mined = await readWith(st(live: record(sig('aa')), tip: 401), notes: notes, mined: {'j1'}, spentBy: 'j1');
      expect(mined.notice, isFalse);
      expect(await takeNotice(notes, key: kKey), isNull);
    });

    test('a spender that cannot be corroborated is could not read, never an ending', () async {
      final notes = await joinNoted();
      final s = await readWith(st(tip: 400), notes: notes, spentBy: 'x1', inBlock: null);
      expect(s.phase, PoolPhase.unknown);
      expect(stored(notes).single['ended'], isNull);
      final kept = await readWith(st(tip: 400), notes: notes, spentBy: 'x1', inBlock: true);
      expect(kept.canJoin, isTrue);
      final unreadable = await readWith(st(tip: 400), notes: notes, spentBy: 'x1', inBlock: null);
      expect(unreadable.phase, PoolPhase.unknown, reason: 'an ending read again that cannot be read');
    });

    test('an ending is kept until the kit\'s ceiling, then goes', () async {
      final notes = await joinNoted();
      await readWith(st(live: record(sig('aa')), tip: 400), notes: notes, mined: {'j1'});
      await readWith(st(live: record(sig('aa')), tip: 356 + kMaxExpiryBlocks), notes: notes, mined: {'j1'});
      expect(stored(notes), hasLength(1));
      await readWith(st(live: record(sig('aa')), tip: 357 + kMaxExpiryBlocks), notes: notes, mined: {'j1'});
      expect(notes.get(kPoolNotesKey), isNull);
    });

    test('a newer step beside an older note made active again: both kept, the newer one shown', () async {
      final notes = await joinNoted();
      await readWith(st(live: record(sig('aa'), txid: 'j1'), tip: 400), notes: notes, mined: {'j1'});
      // A move from that membership, then the join's block replaced: both are waiting.
      await noteSent(notes,
          key: kKey, txid: 'm1', expiry: 544, kind: 'move', signer: sig('bb'), coin: '${'j1' * 32}:0', at: 400);
      final s = await readWith(st(waiting: waitingJoin('j1'), tip: 399), notes: notes, known: {'j1', 'm1'});
      expect(stored(notes), hasLength(2));
      expect(stored(notes).every((n) => n['ended'] == null), isTrue);
      expect(s.canJoin || s.canMoveOrLeave, isFalse);
      expect(s.waiting!.txid, 'm1', reason: 'the newer step\'s state');
      expect(s.waiting!.moves, isTrue);
      // What the screen shows there (said in the hand-back).
      // ignore: avoid_print
      print('two notes waiting, the screen shows: ${poolStateLine(s)}');
    });

    test('a note that did not name its coin: taken from its transaction; unreadable: no way out', () async {
      final notes = await joinNoted(coin: null);
      final found = await readWith(st(tip: 600), notes: notes, firstInputs: {'j1': 'cc:0'});
      expect(stored(notes).single['coin'], 'cc:0');
      expect(found.unsureJoin, isTrue, reason: 'past its last block, unknown: the way out, its coin known');
      final blind = await joinNoted(coin: null);
      final s = await readWith(st(tip: 600), notes: blind);
      expect(s.unsure, isTrue);
      expect(s.unsureJoin, isFalse, reason: 'no way-out sentence or button');
      expect(unsureLine(s), isNull);
      expect(poolStateLine(s), contains('at the latest'), reason: 'it says the date pool steps wait until');
    });
  });

  group('a join\'s note guards its record', () {
    for (final record in core.StepOutcome.values) {
      for (final payment in core.StepOutcome.values) {
        final kept = record == core.StepOutcome.accepted || record == core.StepOutcome.unknown;
        test('payment ${payment.name}, record ${record.name}: the note ${kept ? 'kept' : 'forgotten'}', () {
          expect(joinNoteKept(record), kept);
        });
      }
    }

    test('the Stake screen\'s join follows that table', () {
      final src = File('lib/src/screens/stake_screen.dart').readAsStringSync();
      final a = src.indexOf('Future<bool> _delegate() async {');
      final body = src.substring(a, src.indexOf('\n  }\n', a));
      final error = body.indexOf('} catch (_) {', body.indexOf('out = await core.sendJoin('));
      final errorPath = body.substring(error, body.indexOf('rethrow;', error));
      expect(errorPath.contains('await forgetUnsent(notes, key: key);'), isTrue, reason: 'an error: nothing was built');
      final rule = body.indexOf('if (!joinNoteKept(out.recordOutcome)) {');
      expect(rule, greaterThan(error));
      final notKept = body.substring(rule, body.indexOf('return false;', rule));
      expect(notKept.contains('await forgetUnsent(notes, key: key);'), isTrue, reason: 'a record in no node: forgotten');
    });

    test('authenticated, built and signed, noted whole, and only then sent: exactly what was built', () {
      final src = File('lib/src/screens/stake_screen.dart').readAsStringSync();
      final a = src.indexOf('Future<bool> _delegate() async {');
      final body = src.substring(a, src.indexOf('\n  }\n', a));
      final build = body.indexOf('final built = await _buildJoin(m, target, plan, now);');
      final note = body.indexOf('await noteBuiltJoin(notes, key: key, signer: target, at: _state?.tip, built: built);');
      final send = body.indexOf('out = await core.sendJoin(mnemonic: m, esploraUrl: Backend.esplora, built: built);');
      expect([build, note, send].every((i) => i >= 0), isTrue);
      expect(build < note && note < send, isTrue);
      expect(body.contains("txid: ''"), isFalse, reason: 'no note without its transaction');
      final b = src.indexOf('Future<core.JoinBuilt> _buildJoin(');
      final buildBody = src.substring(b, src.indexOf('\n  }\n', b));
      final auth = buildBody.indexOf('requirePaymentAuth()');
      expect(auth, greaterThanOrEqualTo(0));
      expect(auth, lessThan(buildBody.indexOf('core.buildJoinWithCoin(')));
      expect(auth, lessThan(buildBody.indexOf('core.buildDelegateTx(')));
    });

    test('the note written before the send names every coin', () async {
      final notes = MapNoteStore();
      final built = core.JoinBuilt(
          record: core.SentRecord(txid: 'r1', expiry: 500, spends: 'p1:0'),
          recordHex: '00',
          coinValue: BigInt.from(100740),
          paymentHex: '00',
          paymentTxid: 'p1',
          paymentCoins: ['pa:0', 'pb:1']);
      await noteBuiltJoin(notes, key: kKey, signer: sig('aa'), at: 356, built: built);
      final n = stored(notes).single;
      expect([n['txid'], n['coin'], n['pay'], n['payIns'], n['expiry'], n['at']], ['r1', 'p1:0', 'p1', ['pa:0', 'pb:1'], 500, 356]);
      final fromCoin = core.JoinBuilt(
          record: core.SentRecord(txid: 'r2', expiry: 600, spends: 'k1:0'),
          recordHex: '00',
          coinValue: BigInt.from(100740),
          paymentCoins: const []);
      final other = MapNoteStore();
      await noteBuiltJoin(other, key: kKey, signer: sig('aa'), at: 400, built: fromCoin);
      expect([stored(other).single['txid'], stored(other).single['coin']], ['r2', 'k1:0']);
    });

    Future<MapNoteStore> paid() async {
      final notes = MapNoteStore();
      await noteSent(notes,
          key: kKey, txid: 'r1', expiry: 500, kind: 'join', signer: sig('aa'), coin: 'p1:0', at: 356, pay: 'p1', payIns: ['pi:0']);
      return notes;
    }

    test('a coin the payment spends, spent by another transaction in a block while the payment is in none: ended', () async {
      final notes = await paid();
      final s = await readWith(st(tip: 400), notes: notes, spentBy: 'w1', inBlock: true);
      expect(s.canJoin, isTrue);
      expect(stored(notes).single['ended'], {'by': 'w1', 'coin': 'pi:0'});
      expect(s.notice, isTrue, reason: 'this wallet spent the coin it needed');
    });

    test('an ending by a payment coin is read again on that coin', () async {
      final notes = await paid();
      await readWith(st(tip: 400), notes: notes, spentByCoin: {'pi:0': 'w1', 'p1:0': null}, inBlockFor: {'w1|pi:0': true});
      expect(await takeNotice(notes, key: kKey), PoolNotice.spent);
      final s = await readWith(st(tip: 401),
          notes: notes, spentByCoin: {'pi:0': 'w1', 'p1:0': null}, inBlockFor: {'w1|pi:0': true, 'w1|p1:0': false});
      expect(s.canJoin, isTrue, reason: 'still in a block');
      expect(s.notice, isFalse, reason: 'the ending stands: its notice was said, and is not said again');
      expect(stored(notes).single['ended'], {'by': 'w1', 'coin': 'pi:0'});
    });

    test('that block replaced: the note waits again', () async {
      final notes = await paid();
      await readWith(st(tip: 400), notes: notes, spentBy: 'w1', inBlock: true);
      final s = await readWith(st(tip: 399), notes: notes, spentBy: 'w1', inBlock: false);
      expect(s.canJoin, isFalse);
      expect(stored(notes).single['ended'], isNull);
    });

    test('the payment in a block: its own spending of its coins ends nothing', () async {
      final notes = await paid();
      final s = await readWith(st(tip: 400),
          notes: notes, mined: {'p1'}, spentByCoin: {'pi:0': 'p1', 'p1:0': null}, inBlock: true);
      expect(s.canJoin, isFalse);
      expect(stored(notes).single['ended'], isNull);
    });

    test('a payment the explorer does not hold: the record\'s coin is not read, the payment\'s coins are', () async {
      final notes = await paid();
      // The record's coin is the payment's output: with the payment nowhere, an answer for it would
      // be meaningless; the way out spends the payment's coins instead.
      // An explorer that cannot answer for a coin of a transaction it does not hold.
      final s = await readWith(st(tip: 600), notes: notes, spentByCoin: {'p1:0': 'unreadable', 'pi:0': null});
      expect(s.unsureJoin, isTrue, reason: 'past its last block: the way out, its coins known');
    });
  });

  group('the lows', () {
    test('a leave and the join before it both undone, neither held anywhere: never "makes blocks as before"', () async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: 'j1', expiry: 500, kind: 'join', signer: sig('aa'), coin: 'cc:0', at: 356);
      await readWith(st(live: record(sig('aa'), txid: 'j1'), tip: 400), notes: notes, mined: {'j1'});
      await noteSent(notes, key: kKey, txid: 'l1', kind: 'leave', signer: sig('aa'), coin: '${'j1' * 32}:0', at: 401);
      final s = await readWith(st(tip: 399), notes: notes);
      expect(s.phase, isNot(PoolPhase.leaving));
      expect(s.canJoin, isFalse, reason: 'the join may still be mined');
      expect(poolStateLine(s), isNot(contains('makes blocks through this pool')));
    });

    test('a refused step restores notes kept the earlier way too', () async {
      final notes = MapNoteStore();
      await notes.set(kLastRecordKey,
          jsonEncode({'key': kKey, 'txid': 'm1', 'expiry': 500, 'kind': 'move', 'signer': sig('bb'), 'coin': 'cc:0', 'at': 356}));
      final before = notesSnapshot(notes);
      await noteSent(notes, key: kKey, txid: 'm2', kind: 'move', signer: sig('bb'), coin: 'cc:0', at: 400);
      await restoreNote(notes, before);
      expect(stored(notes).single['txid'], 'm1');
      final src = File('lib/src/screens/stake_screen.dart').readAsStringSync();
      expect('final before = notesSnapshot(notes);'.allMatches(src).length, 2, reason: 'move and leave');
    });

    test('a cap outlives a block that may be replaced, until the ceiling', () {
      final caps = <String, dynamic>{'l1': {'cap': '4881', 'spent': '0', 'at': 100}};
      SpeedUpService.pruneCaps(caps, 100 + 10080);
      expect(caps.containsKey('l1'), isTrue);
      SpeedUpService.pruneCaps(caps, 101 + 10080);
      expect(caps.containsKey('l1'), isFalse);
      expect(File('lib/src/data/speed_up_service.dart').readAsStringSync().contains('t.height != null'), isFalse,
          reason: 'never dropped for being in a block');
    });

    test('each child is held to the cap, and the largest is what was paid', () {
      final caps = <String, dynamic>{'l1': {'cap': '4881', 'spent': '4021'}};
      expect(SpeedUpService.allowance(caps, 'l1', SeqAssets.policy), (build: true, maxFee: BigInt.from(4881)));
      expect(SpeedUpService.paidSoFar(BigInt.from(4021), BigInt.from(2000)), BigInt.from(4021));
      expect(SpeedUpService.paidSoFar(BigInt.from(2000), BigInt.from(4021)), BigInt.from(4021));
    });
  });

  group('a leave\'s speed-up never pays more than its review showed', () {
    final rates = {'bitcoin': BigInt.from(1000000000)};
    test('a tSEQ child is priced at tSEQ\'s own rate, as the review is', () {
      final fa = SpeedUpService.childFee(SeqAssets.policy, rates)!;
      expect(fa.assetId, SeqAssets.policy);
      expect(fa.rate, BigInt.from(1000000000));
      expect(SpeedUpService.childFee('', rates)!.assetId, SeqAssets.policy, reason: 'no asset named: tSEQ');
      expect(SpeedUpService.childFee('ab' * 32, rates), isNull, reason: 'an asset the node does not price');
    });
    test('the figure is a rule: only in tSEQ; a figure of nothing, no child', () {
      final caps = <String, dynamic>{
        'l1': {'cap': '4881', 'spent': '0'},
        'l2': {'cap': '0', 'spent': '0'},
      };
      expect(SpeedUpService.allowance(caps, 'l1', SeqAssets.policy), (build: true, maxFee: BigInt.from(4881)));
      expect(SpeedUpService.allowance(caps, 'l1', 'ab' * 32).build, isFalse);
      expect(SpeedUpService.allowance(caps, 'l2', SeqAssets.policy).build, isFalse);
      expect(SpeedUpService.allowance(caps, 'other', 'ab' * 32), (build: true, maxFee: null), reason: 'no figure: as before');
    });
    test('the leave hands its review\'s figure to the speed-up before it is sent', () {
      final src = File('lib/src/screens/stake_screen.dart').readAsStringSync();
      final a = src.indexOf('Future<void> _leave() async {');
      final body = src.substring(a, src.indexOf('\n  }\n', a));
      final cap = body.indexOf('SpeedUpService.instance.capFor(leaveId, leaveSpeedUpMost(rate: fee.rate, paid: paid)');
      expect(cap, greaterThanOrEqualTo(0));
      expect(cap, lessThan(body.indexOf('core.sendStep(')));
    });
  });
}
