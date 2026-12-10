// The staking rule the three Sequentia wallets share ("join again from the same coins"), as the
// app reads it: a note is written whole before the send and ended only by a block; notes that
// share a coin are one family; the Stake screen shows the first row of the table that fits, with
// its words and its buttons in the table's order.
import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/pool_state.dart';
import 'package:ambra/src/data/stake_words.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/screens/send_screen.dart';
import 'package:ambra/src/screens/stake_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

String sig(String b) => '02${b * 32}';
final kKey = sig('99');
String pool(String b) => StakeWords.poolName(sig(b));

core.StakingStateRead st(
        {core.DelegationRecord? live, core.WaitingRecordInfo? waiting, int tip = 100, List<core.MempoolStep> steps = const []}) =>
    core.StakingStateRead(live: live, waiting: waiting, tip: tip, steps: steps);

core.DelegationRecord record(String signer, {String txid = 'r1'}) => core.DelegationRecord(
    txid: txid * 32, vout: 0, value: BigInt.from(100000), signer: signer, confirmed: true);

core.WaitingRecordInfo waitingRecord(String signer, {bool moves = false}) => core.WaitingRecordInfo(
    txid: 'w1' * 32, signer: signer, expiry: 500, moves: moves, vout: 0, value: BigInt.from(100000));

/// A reading: [mined] the transactions in a block, [known] those the explorer holds (mined or
/// not), [spentByCoin] who spends each coin, [inBlock] whether a spender, read and found to spend
/// the coin, names a block.
Future<PoolState> readWith(core.StakingStateRead? r,
        {required MapNoteStore notes,
        Set<String> mined = const {},
        Set<String> known = const {},
        Map<String, String?> spentByCoin = const {},
        Set<String> inBlock = const {},
        int? bindHeight}) =>
    readPoolState(
      key: kKey,
      read: () async => r ?? (throw Exception('the explorer answered 503')),
      status: (t) async => (known.contains(t) || mined.contains(t), mined.contains(t)),
      spender: (t, v) async => spentByCoin['$t:$v'],
      spentInBlock: (b, t, v) async => inBlock.contains(b),
      notes: notes,
      bindHeight: bindHeight,
    );

List<Map<String, dynamic>> stored(MapNoteStore notes) =>
    [for (final n in jsonDecode(notes.get(kPoolNotesKey) ?? '[]') as List) Map<String, dynamic>.from(n as Map)];

/// A join noted: record [txid] from coin [coin], its payment [pay] spending [payIns].
Future<void> join(MapNoteStore notes, String txid,
        {String coin = 'p1:0', String? pay = 'p1', List<String> payIns = const ['a:0'], int expiry = 500, String to = 'aa'}) =>
    noteSent(notes,
        key: kKey, txid: txid, expiry: expiry, kind: 'join', signer: sig(to), coin: coin, at: 90, pay: pay, payIns: payIns);

/// The row on the screen: every text and button label in the order shown.
Future<List<String>> shown(WidgetTester tester, PoolState s, {String? after}) async {
  await tester.pumpWidget(MaterialApp(home: Scaffold(body: PoolRowView(state: s, after: after, onButton: (_) {}))));
  final keyed = tester.widgetList(find.byWidgetPredicate((w) {
    final k = w.key;
    return k is ValueKey && '${k.value}'.startsWith('row');
  }));
  return [
    for (final w in keyed)
      switch ('${(w.key as ValueKey).value}') {
        final k when k.startsWith('rowButton-') => '[${k.substring(10)}]',
        _ => (w as Text).data!,
      }
  ];
}

void main() {
  group('R4: the first row that fits, its words and buttons read from the screen in the table\'s order', () {
    const again = ['[Join again]', '[Choose another pool]', '[Send all my tSEQ to myself]'];

    testWidgets('1. the reading failed', (tester) async {
      final s = await readWith(null, notes: MapNoteStore());
      expect(s.row, PoolRow.couldNotRead);
      expect(await shown(tester, s), ['Could not read where this wallet stands.', '[Reload]']);
    });

    testWidgets('2. a move or a leave in the mempool', (tester) async {
      final move = await readWith(st(live: record(sig('aa')), waiting: waitingRecord(sig('bb'), moves: true)), notes: MapNoteStore());
      expect(move.row, PoolRow.stepWaiting);
      expect(await shown(tester, move), ['Moving to ${pool('bb')}: waiting for a block.']);
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: 'l1', kind: 'leave', signer: sig('aa'), coin: 'r1:0', at: 90);
      final leave = await readWith(st(live: record(sig('aa'))), notes: notes, known: {'l1'});
      expect((leave.row, leave.phase), (PoolRow.stepWaiting, PoolPhase.leaving));
      expect(await shown(tester, leave), ['Leaving ${pool('aa')}: waiting for a block.']);
    });

    testWidgets('3. a move or a leave noted, its note live, read nowhere', (tester) async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: 'm1', expiry: 500, kind: 'move', signer: sig('bb'), coin: 'r1:0', at: 90);
      final move = await readWith(st(live: record(sig('aa'))), notes: notes);
      expect(move.row, PoolRow.stepUnseen);
      expect(await shown(tester, move), [
        'The network has not shown this move.',
        'You can do it again: only one can go through.',
        '[Move again]',
        '[Leave]',
      ]);
      final leaves = MapNoteStore();
      await noteSent(leaves, key: kKey, txid: 'l1', kind: 'leave', signer: sig('aa'), coin: 'r1:0', at: 90);
      final leave = await readWith(st(live: record(sig('aa'))), notes: leaves);
      expect(await shown(tester, leave), [
        'The network has not shown this leave.',
        'You can do it again: only one can go through.',
        '[Leave again]',
        '[Move]',
      ]);
    });

    testWidgets('4. a record in a block; it wins over an ended family', (tester) async {
      final s = await readWith(st(live: record(sig('aa'))), notes: MapNoteStore());
      expect(s.row, PoolRow.inPool);
      expect(await shown(tester, s), ['In ${pool('aa')}.', '[Move]', '[Leave]']);
      final notes = MapNoteStore();
      await join(notes, 'j1');
      final ended = await readWith(st(live: record(sig('aa'), txid: 'j1')), notes: notes, mined: {'j1'});
      expect(ended.row, PoolRow.inPool);
    });

    testWidgets('5. a join\'s record in the mempool', (tester) async {
      final s = await readWith(st(waiting: waitingRecord(sig('bb'))), notes: MapNoteStore());
      expect(s.row, PoolRow.joining);
      expect(await shown(tester, s), ['Joining ${pool('bb')}: waiting for a block.']);
    });

    testWidgets('6. a live family past its last block where the rule binds', (tester) async {
      final notes = MapNoteStore();
      await join(notes, 'j1', expiry: 500);
      expect((await readWith(st(tip: 499), notes: notes, bindHeight: 1)).row, PoolRow.joinUnseen, reason: 'not yet');
      final s = await readWith(st(tip: 500), notes: notes, bindHeight: 1);
      expect(s.row, PoolRow.notInTime);
      expect(await shown(tester, s), ['This join was not included in time. You can join again.', ...again]);
      // Where the rule does not bind, the same family is row 9, and stays live.
      expect((await readWith(st(tip: 500 + 20000), notes: notes)).row, PoolRow.joinUnseen);
    });

    testWidgets('7. the payment in a block, the record nowhere', (tester) async {
      final notes = MapNoteStore();
      await join(notes, 'j1');
      final s = await readWith(st(), notes: notes, mined: {'p1'});
      expect(s.row, PoolRow.paymentInBlock);
      expect(await shown(tester, s), [
        'The payment for this join is in a block, the join itself is not. You can join again: only one of the two can go through.',
        ...again,
      ]);
    });

    testWidgets('8. the payment in the mempool, the record nowhere', (tester) async {
      final notes = MapNoteStore();
      await join(notes, 'j1');
      final s = await readWith(st(), notes: notes, known: {'p1'});
      expect(s.row, PoolRow.paymentWaiting);
      expect(await shown(tester, s), [
        'The payment for this join is waiting for a block, and the network has not shown the join itself. You can join again: only one of the two can go through.',
        ...again,
      ]);
    });

    testWidgets('9. nothing of the family shown', (tester) async {
      final notes = MapNoteStore();
      await join(notes, 'j1');
      final s = await readWith(st(), notes: notes);
      expect(s.row, PoolRow.joinUnseen);
      expect(await shown(tester, s),
          ['The network has not shown this join. You can join again: only one of the two can go through.', ...again]);
    });

    testWidgets('10. not in a pool', (tester) async {
      final s = await readWith(st(), notes: MapNoteStore());
      expect(s.row, PoolRow.notInPool);
      expect(await shown(tester, s), ['You are not in a pool.', '[Join]']);
    });

    testWidgets('right after a send: one sentence under the row, R5\'s for a conflict', (tester) async {
      final notes = MapNoteStore();
      await join(notes, 'j1');
      final s = await readWith(st(), notes: notes);
      expect((await shown(tester, s, after: StakeWords.notTaken(StakeWords.reasonWords('min relay fee not met, 10 < 37'))))[1],
          'The network did not take this join: its fee is less than the network asks for today.');
      expect((await shown(tester, s, after: StakeWords.earlierWaits))[1],
          'The network is already holding an earlier step from this wallet that uses these coins. This screen shows where you stand once it reaches a block.');
    });
  });

  group('R2: a note is ended only by a block, read again at every reading', () {
    test('past its last block, at any age, a note that nothing ended stays', () async {
      final notes = MapNoteStore();
      await join(notes, 'j1');
      for (final tip in [100, 600, 100 + 10080 * 3]) {
        expect((await readWith(st(tip: tip), notes: notes)).row, PoolRow.joinUnseen);
        expect((await readWith(st(tip: tip), notes: notes, bindHeight: 1)).canJoinAgain, isTrue);
      }
      expect(stored(notes).single['ended'], isNull);
    });

    test('the record coin spent by another transaction in a block: ended, said once; that block replaced: live again', () async {
      final notes = MapNoteStore();
      await join(notes, 'j1');
      final ended = await readWith(st(), notes: notes, known: {'p1'}, spentByCoin: {'p1:0': 'x1'}, inBlock: {'x1'});
      expect(ended.row, PoolRow.notInPool);
      expect(ended.notice, isTrue);
      expect(await takeNotice(notes, key: kKey), PoolNotice.spent);
      expect(await takeNotice(notes, key: kKey), isNull, reason: 'once');
      final back = await readWith(st(), notes: notes, known: {'p1'}, spentByCoin: {'p1:0': 'x1'});
      expect(back.row, PoolRow.paymentWaiting);
      expect(spentNoticeStands(notes, key: kKey), isFalse, reason: 'its notice withdrawn');
    });

    test('a payment coin spent by another transaction in a block while the payment is in none: ended', () async {
      final notes = MapNoteStore();
      await join(notes, 'j1');
      final s = await readWith(st(), notes: notes, spentByCoin: {'a:0': 'x1'}, inBlock: {'x1'});
      expect(s.row, PoolRow.notInPool);
    });

    test('a spender in no block ends nothing', () async {
      final notes = MapNoteStore();
      await join(notes, 'j1');
      expect((await readWith(st(), notes: notes, spentByCoin: {'a:0': 'x1'})).row, PoolRow.joinUnseen);
    });

    test('an ended family is pruned 10,080 blocks after the reading that saw its last ending, not before', () async {
      final notes = MapNoteStore();
      await join(notes, 'j1');
      await readWith(st(tip: 200, live: record(sig('aa'), txid: 'j1')), notes: notes, mined: {'j1'});
      await readWith(st(tip: 200 + kEndedKeptBlocks, live: record(sig('aa'), txid: 'j1')), notes: notes, mined: {'j1'});
      expect(stored(notes), hasLength(1));
      await readWith(st(tip: 201 + kEndedKeptBlocks, live: record(sig('aa'), txid: 'j1')), notes: notes, mined: {'j1'});
      expect(stored(notes), isEmpty);
    });

    test('nothing in the screen removes or rewrites a note on a refusal', () {
      final src = File('lib/src/screens/stake_screen.dart').readAsStringSync();
      for (final gone in ['forgetUnsent', 'joinNoteKept', 'restoreNote', 'notesSnapshot', 'priorSteps', 'unsureUntil']) {
        expect(src.contains(gone), isFalse, reason: gone);
      }
      expect(File('lib/src/data/pool_state.dart').readAsStringSync().contains('unsureUntil'), isFalse);
    });
  });

  group('families: notes that share any coin', () {
    test('a join again that added a coin, ended by that coin: the family stays live by the first, both passed on', () async {
      final notes = MapNoteStore();
      await join(notes, 'j1', coin: 'p1:0', pay: 'p1', payIns: ['a:0']);
      await join(notes, 'j2', coin: 'p2:0', pay: 'p2', payIns: ['a:0', 'c:0']);
      final s = await readWith(st(), notes: notes, spentByCoin: {'c:0': 'x1'}, inBlock: {'x1'});
      expect(s.row, PoolRow.joinUnseen, reason: 'the first is live');
      expect([for (final f in s.family) f.pay], ['p2', 'p1'], reason: 'every join of the family, the newest live last');
      expect(s.family.last.payIns, ['a:0']);
      expect(s.notice, isFalse, reason: 'the family did not end');
    });

    test('notes that share no coin are separate families; the newest live one is shown', () async {
      final notes = MapNoteStore();
      await join(notes, 'j1', coin: 'p1:0', pay: 'p1', payIns: ['a:0'], to: 'aa');
      await join(notes, 'j2', coin: 'p2:0', pay: 'p2', payIns: ['b:0'], to: 'bb');
      final s = await readWith(st(), notes: notes, known: {'p1'});
      expect((s.row, s.pool), (PoolRow.joinUnseen, sig('bb')));
      expect(s.family.map((f) => f.record), ['j1', 'j2'], reason: 'every live family, so a join again spends a coin of each');
    });

    test('a join again from the family\'s record coin joins the family by that coin', () async {
      final notes = MapNoteStore();
      await join(notes, 'j1', coin: 'p1:0', pay: 'p1', payIns: ['a:0']);
      await join(notes, 'j2', coin: 'p1:0', pay: null, payIns: const []);
      final s = await readWith(st(), notes: notes, mined: {'p1'});
      expect(s.row, PoolRow.paymentInBlock);
      expect(s.family, hasLength(2));
    });

    test('R7: a step of this key found in the mempool and named by no note is noted', () async {
      final notes = MapNoteStore();
      final found = core.MempoolStep(kind: 'payment', txid: 'p9', coin: 'p9:0', payIns: const ['a:0', 'b:0']);
      final s = await readWith(st(steps: [found]), notes: notes, known: {'p9'});
      expect(s.row, PoolRow.paymentWaiting);
      expect(s.family.single.pay, 'p9');
      expect(s.family.single.recordCoin, 'p9:0');
      expect(stored(notes).single['found'], isTrue);
      final move = core.MempoolStep(kind: 'move', txid: 'm9', signer: sig('cc'), coin: 'r1:0', payIns: const []);
      final m = await readWith(st(live: record(sig('aa')), steps: [move]), notes: MapNoteStore(), known: {'m9'});
      expect((m.row, m.pool), (PoolRow.stepWaiting, sig('cc')));
    });
  });

  test('the node\'s reason in plain words, as the explorer passes it on', () {
    expect(StakeWords.reasonWords('bad-txns-inputs-missingorspent'), StakeWords.reasonSpent);
    expect(StakeWords.reasonWords('min relay fee not met, 10 < 37'), StakeWords.reasonFee);
    expect(StakeWords.reasonWords('bad-delegation-exists'), StakeWords.reasonMember);
    expect(StakeWords.reasonWords('TX decode failed. Make sure the tx has at least one input.'), StakeWords.reasonUnread);
    expect(StakeWords.reasonWords('bad-record-recreated'), StakeWords.reasonRule);
  });

  test('a coin reached through one and the same payment is no conflict: two families', () async {
    final notes = MapNoteStore();
    // Two records from two outputs of one payment: they share its coin "a", spent by the same
    // payment, and nothing else.
    await join(notes, 'j1', coin: 'p1:0', pay: 'p1', payIns: ['a:0'], to: 'aa');
    await join(notes, 'j2', coin: 'p1:1', pay: 'p1', payIns: ['a:0'], to: 'bb');
    // The second record's coin spent by another transaction in a block ends its family alone, said
    // once; one family by "any shared coin" would still be live by the first.
    final s = await readWith(st(), notes: notes, mined: {'p1', 'x1'}, spentByCoin: {'p1:1': 'x1'}, inBlock: {'x1'});
    expect(s.row, PoolRow.paymentInBlock);
    expect(s.notice, isTrue, reason: 'its own family ended');
    expect(s.family.map((f) => f.record), ['j1']);
    // Two different payments of the same coin conflict.
    final other = MapNoteStore();
    await join(other, 'j1', coin: 'p1:0', pay: 'p1', payIns: ['a:0']);
    await join(other, 'j2', coin: 'p2:0', pay: 'p2', payIns: ['a:0']);
    expect((await readWith(st(), notes: other)).family.map((f) => f.record), ['j1', 'j2']);
  });

  group('R1: the note written whole before the send, a failed write sends nothing', () {
    test('a store that cannot write throws', () async {
      final notes = MapNoteStore()..failWrites = true;
      expect(() => join(notes, 'j1'), throwsStateError);
    });

    test('SharedPreferences refusing a write throws; taking it does not', () async {
      expect(() => PrefsNoteStore.written(Future.value(false)), throwsStateError);
      await PrefsNoteStore.written(Future.value(true));
    });

    test('R5 on the Send tab: the way out refused for a step the network holds says so, never "not enough funds"', () {
      for (final why in [
        'sendrawtransaction RPC error: {"code":-26,"message":"insufficient fee, rejecting replacement ab; new feerate 0.00002005 RFU/kvB <= old feerate 0.00002005 RFU/kvB"}',
        'sendrawtransaction RPC error: {"code":-26,"message":"txn-mempool-conflict"}',
      ]) {
        expect(sendErrorText(Exception(why), heldStep: true), StakeWords.sendHeldStep);
        expect(sendErrorText(Exception(why)), isNot(anyOf(StakeWords.earlierWaits, StakeWords.sendHeldStep)));
        expect(sendErrorText(Exception(why)), isNot(startsWith('Not enough funds')));
      }
      expect(sendErrorText(Exception('InsufficientFunds { missing_sats: 5 }')), startsWith('Not enough funds'));
    });

    test('the join is noted, then sent, with its family; an answer never touches the note', () {
      final src = File('lib/src/screens/stake_screen.dart').readAsStringSync();
      final noted = src.indexOf('await noteBuiltJoin(notes,');
      final sent = src.indexOf('await core.sendJoin(');
      expect(noted > 0 && sent > noted, isTrue);
      expect(src.substring(noted, sent).contains('catch'), isFalse, reason: 'a failed write stops the step');
      expect(src.contains('core.sendJoin(mnemonic: m, esploraUrl: Backend.esplora, built: built, family: family)'), isTrue);
      expect(src.contains('out.conflict ? StakeWords.earlierWaits : StakeWords.notTaken(StakeWords.reasonWords(reason))'), isTrue);
      expect(src.contains('noteBuiltJoin(notes, key: key, signer: target, at: _state?.tip, built: built, family: family)'), isTrue);
    });
  });
}
