// The seven findings of an independent run of the staking rule, each as the app reads it: a row
// that must be drawn, notes that must end, a notice that must not show, a store that must not be
// read as empty, and words the Send tab must not borrow.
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
  group('a payment found by R7 (another device, a reinstall) is drawn, with every button', () {
    testWidgets('its family\'s row and buttons are drawn; Join again names no pool', (tester) async {
      final notes = MapNoteStore();
      final found = core.MempoolStep(kind: 'payment', txid: 'p9', coin: 'p9:0', payIns: const ['a:0']);
      final s = await readWith(st(steps: [found]), notes: notes, known: {'p9'});
      expect(s.row, PoolRow.paymentWaiting);
      expect(await shown(tester, s), [
        StakeWords.paymentWaiting,
        '[${StakeWords.joinAgain}]',
        '[${StakeWords.chooseAnotherPool}]',
        '[${StakeWords.sendAllToSelf}]',
      ]);
    });

    testWidgets('no row throws for a pool that is empty, absent or malformed', (tester) async {
      for (final row in PoolRow.values) {
        for (final pool in [null, '', 'zz', '02']) {
          for (final kind in [null, 'move', 'leave']) {
            final s = PoolState(row, pool: pool, stepKind: kind, tip: 5);
            final w = await shown(tester, s);
            expect(w, isNotEmpty, reason: '$row $pool $kind');
            expect(w.join(' '), isNot(contains('null')), reason: '$row $pool $kind');
          }
        }
      }
    });
  });

  group('a join again from the family\'s coin stands on the payment that made that coin', () {
    Future<MapNoteStore> twoNotes() async {
      final notes = MapNoteStore();
      // The first join: its record lost while its payment p1 was held.
      await join(notes, 'r1', coin: 'p1:0', pay: 'p1', payIns: ['a:0']);
      // The join again from p1's coin, no payment of its own, as a build before the fix wrote it.
      await noteSent(notes, key: kKey, txid: 'r2', expiry: 600, kind: 'join', signer: sig('bb'), coin: 'p1:0', at: 95);
      return notes;
    }

    test('p1 gone from every mempool: Join again, from the coins p1 spent', () async {
      final notes = await twoNotes();
      final s = await readWith(st(), notes: notes);
      expect(s.row, PoolRow.joinUnseen);
      expect(s.canJoinAgain, isTrue);
      expect(s.family.last.record, 'r2');
      expect(s.family.last.pay, 'p1', reason: 'the newest note stands on p1');
      expect(s.family.last.payIns, ['a:0']);
    });

    test('the way out in a block ends both notes: the family ends, row 10', () async {
      final notes = await twoNotes();
      final s = await readWith(st(), notes: notes, spentByCoin: {'a:0': 'w1'}, inBlock: {'w1'});
      expect(s.row, PoolRow.notInPool);
      expect(stored(notes).every((n) => n['ended'] != null), isTrue);
    });
  });

  group('a move or a leave on a record that was undone ends with it', () {
    test('the earlier join won: the leave of the later join\'s record ends, row 4 with Leave', () async {
      final notes = MapNoteStore();
      await join(notes, 'r1', coin: 'p1:0', pay: 'p1', payIns: ['a:0'], to: 'aa');
      await join(notes, 'r2', coin: 'p2:0', pay: 'p2', payIns: ['a:0', 'c:0'], to: 'bb');
      await noteSent(notes, key: kKey, txid: 'l1', kind: 'leave', signer: sig('bb'), coin: 'r2:0', at: 110);
      final s = await readWith(st(live: record(sig('aa'), txid: 'r1'), tip: 120),
          notes: notes, mined: {'r1', 'p1'}, spentByCoin: {'a:0': 'p1', 'p1:0': 'r1'}, inBlock: {'p1', 'r1'});
      expect(s.row, PoolRow.inPool);
      expect(rowButtons(s), [StakeWords.rowMove, StakeWords.rowLeave]);
      expect(stored(notes).firstWhere((n) => n['txid'] == 'l1')['ended'], isNotNull);
    });
  });

  group('a found payment whose record is mined is no "did not go through"', () {
    test('the record of this key that spent the payment\'s coin says nothing', () async {
      final notes = MapNoteStore();
      final found = core.MempoolStep(kind: 'payment', txid: 'p9', coin: 'p9:0', payIns: const ['a:0']);
      await readWith(st(steps: [found]), notes: notes, known: {'p9'});
      final s = await readWith(st(live: record(sig('aa'), txid: 'rr')), notes: notes,
          mined: {'p9', 'rr' * 32}, spentByCoin: {'p9:0': 'rr' * 32}, inBlock: {'rr' * 32});
      expect(s.row, PoolRow.inPool);
      expect(s.notice, isFalse);
      expect(await takeNotice(notes, key: kKey), isNull);
    });
  });

  group('notes that cannot be read are never read as none, nor written over', () {
    test('row 1; a note write is refused; the stored text stays', () async {
      final notes = MapNoteStore();
      notes.v[kPoolNotesKey] = '[{"key": "bro';
      final s = await readWith(st(), notes: notes);
      expect(s.row, PoolRow.couldNotRead);
      await expectLater(join(notes, 'r1'), throwsA(anything));
      expect(notes.v[kPoolNotesKey], '[{"key": "bro');
    });
  });

  group('the Send tab says R5\'s sentence for no plain payment', () {
    test('a conflict of a payment that is no staking step keeps the ordinary refusal', () {
      final t = sendErrorText(Exception('sendrawtransaction RPC error: {"code":-26,"message":"txn-mempool-conflict"}'));
      expect(t, isNot(StakeWords.earlierWaits));
      expect(t, isNot(contains('This screen')));
      expect(t, isNot(startsWith('Not enough funds')));
    });
  });

  group('the note a join again writes names the payment it stands on', () {
    test('built from the family\'s record coin: the family payment and its coins', () async {
      final notes = MapNoteStore();
      final built = core.JoinBuilt(
          record: core.SentRecord(txid: 'r2', expiry: 600, spends: 'p1:0'),
          recordHex: '00',
          coinValue: BigInt.from(100740),
          paymentCoins: const []);
      final family = [core.FamilyJoin(record: 'r1', recordCoin: 'p1:0', pay: 'p1', payIns: const ['a:0'])];
      await noteBuiltJoin(notes, key: kKey, signer: sig('bb'), at: 95, built: built, family: family);
      final n = stored(notes).single;
      expect([n['coin'], n['pay'], n['payIns']], ['p1:0', 'p1', ['a:0']]);
    });
  });

  group('Confirm sends only what was reviewed', () {
    test('a changed row or family shows the review again; the same state goes on', () {
      final fresh = PoolState(PoolRow.notInPool, tip: 5);
      final found = PoolState(PoolRow.paymentWaiting,
          tip: 5, family: [core.FamilyJoin(pay: 'p9', recordCoin: 'p9:0', payIns: const ['a:0'])]);
      expect(joinReviewHolds(fresh, fresh), isTrue);
      expect(joinReviewHolds(fresh, found), isFalse, reason: 'another device\'s payment found since the review');
      final other = PoolState(PoolRow.paymentWaiting,
          tip: 5, family: [core.FamilyJoin(pay: 'p8', recordCoin: 'p8:0', payIns: const ['a:0'])]);
      expect(joinReviewHolds(found, other), isFalse, reason: 'the same row, another family');
    });

    test('the join\'s Confirm reads again and compares before anything is built', () {
      final src = File('lib/src/screens/stake_screen.dart').readAsStringSync();
      final a = src.indexOf('Future<bool> _delegate() async {');
      final body = src.substring(a, src.indexOf('\n  }\n', a));
      final check = body.indexOf('final holds = await _stillAllowed(join: true, reviewed: st);');
      expect(check, greaterThan(0));
      expect(body.indexOf('if (!holds) return _again();'), greaterThan(check));
      expect(body.indexOf('final built = await _buildJoin('), greaterThan(check));
    });
  });

  group('the Send tab\'s own sentence, for a held step with a pool only', () {
    test('a coin a live note stands on: the sentence naming the Stake screen', () async {
      final notes = MapNoteStore();
      await join(notes, 'r1', coin: 'p1:0', pay: 'p1', payIns: ['a:0']);
      expect(stepStandsOn(notes, ['a:0', 'z:1']), isTrue);
      expect(stepStandsOn(notes, ['z:1']), isFalse);
      final why = Exception('insufficient fee, rejecting replacement ab; new feerate 0.00002005 RFU/kvB <= old feerate 0.00002005 RFU/kvB');
      expect(sendErrorText(why, heldStep: true), StakeWords.sendHeldStep);
      expect(StakeWords.sendHeldStep, contains('Stake screen'));
      expect(StakeWords.sendHeldStep, isNot(contains('This screen')));
    });
  });
}
