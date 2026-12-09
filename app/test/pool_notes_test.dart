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
        bool? inBlock = true,
        Map<String, String?> firstInputs = const {},
        int? bindHeight}) =>
    readPoolState(
      key: kKey,
      read: () async => r,
      status: (t) async => (known.contains(t) || mined.contains(t), mined.contains(t)),
      spender: (_, _) async => spentBy,
      spentInBlock: (_, _, _) async => inBlock ?? (throw Exception('could not read')),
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

  group('a join\'s error forgets its note only with the evidence', () {
    Future<String?> unspent(String _, int _) async => null;
    test('nothing handed to the network, its coins read unspent: forgotten', () async {
      final notes = await joinNoted(txid: '');
      expect(await forgetIfNeverSent(notes, key: kKey, tried: false, coins: ['cc:0'], spender: unspent), isTrue);
      expect(notes.get(kPoolNotesKey), isNull);
    });
    test('handed to the network (a refused record): kept', () async {
      final notes = await joinNoted(txid: '');
      expect(await forgetIfNeverSent(notes, key: kKey, tried: true, coins: ['cc:0'], spender: unspent), isFalse);
      expect(stored(notes), hasLength(1));
    });
    test('a coin spent, a coin that cannot be read, or no coin named: kept', () async {
      final notes = await joinNoted(txid: '');
      expect(await forgetIfNeverSent(notes, key: kKey, tried: false, coins: ['cc:0'], spender: (_, _) async => 'p1'), isFalse);
      expect(await forgetIfNeverSent(notes, key: kKey, tried: false, coins: ['cc:0'], spender: (_, _) async => throw Exception('503')),
          isFalse);
      expect(await forgetIfNeverSent(notes, key: kKey, tried: false, coins: const [], spender: unspent), isFalse);
      expect(stored(notes), hasLength(1));
    });
    test('the Stake screen\'s join: only through that rule, and a refused record keeps its note', () {
      final src = File('lib/src/screens/stake_screen.dart').readAsStringSync();
      final a = src.indexOf('Future<bool> _delegate() async {');
      final body = src.substring(a, src.indexOf('\n  }\n', a));
      expect(body.contains('forgetUnsent('), isFalse);
      expect(body.contains('forgetIfNeverSent('), isTrue);
      final refused = body.indexOf('if (refused != null)');
      final noted = body.indexOf('txid: sent.txid');
      expect(noted, greaterThanOrEqualTo(0), reason: 'the note names the record handed to the network');
      expect(noted, lessThan(refused), reason: 'noted before the refusal is said');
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
    test('the figure is a rule: what is left of it, only in tSEQ; nothing left, no child', () {
      final caps = <String, dynamic>{
        'l1': {'cap': '4881', 'spent': '0'},
        'l2': {'cap': '4881', 'spent': '4881'},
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
