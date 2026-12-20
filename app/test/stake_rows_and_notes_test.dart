// The staking rule's rows and notes, against what independent runs found: row 3 only for a step on
// the record in force, the history of this key's records for the notice, notes whose fields are of
// another type, and the one list of the network's words for a conflict.
import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/pool_refusal.dart';
import 'package:ambra/src/data/pool_state.dart';
import 'package:ambra/src/data/stake_words.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:ambra/src/screens/send_screen.dart';
import 'package:ambra/src/screens/stake_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated_io.dart';
import 'package:flutter_test/flutter_test.dart';

final _hostLib = Platform.environment['AMBRA_CORE_LIB'] ?? '../ambra_core/target/debug/libambra_core.so';

String sig(String b) => '02${b * 32}';
final kKey = sig('99');
String pool(String b) => StakeWords.poolName(sig(b));

core.StakingStateRead st(
        {core.DelegationRecord? live,
        core.WaitingRecordInfo? waiting,
        int tip = 100,
        List<core.MempoolStep> steps = const [],
        List<String> records = const []}) =>
    core.StakingStateRead(live: live, waiting: waiting, tip: tip, steps: steps, records: records, joins: [if (waiting != null && !waiting.moves) waiting], leaving: null, statementsFrom: 0);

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
  setUpAll(() async => RustLib.init(externalLibrary: ExternalLibrary.open(_hostLib)));

  group('row 3 only for a step on the record in force', () {
    test('a move noted on a record this phone never noted, while another record is in force: row 4, the move kept '
        'beneath (catches: row 3 for a step on another record)', () async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: 'm1', expiry: 600, kind: 'move', signer: sig('bb'), coin: 'r2:0', at: 90);
      final s = await readWith(st(live: record(sig('aa'))), notes: notes);
      expect(s.row, PoolRow.inPool);
      expect(rowWords(s), [StakeWords.inPoolNamed(pool('aa')), StakeWords.keptStep('move')]);
      expect(rowButtons(s), [StakeWords.rowMove, StakeWords.rowLeave]);
      expect(stored(notes).single['ended'], isNull, reason: 'kept: only a block ends a note');
    });

    test('a join\'s block taken back under a move: the join\'s own rows, the move kept beneath', () async {
      final notes = MapNoteStore();
      await join(notes, 'j1', coin: 'p1:0', pay: 'p1', payIns: ['a:0']);
      await noteSent(notes, key: kKey, txid: 'm1', expiry: 600, kind: 'move', signer: sig('bb'), coin: '${'j1' * 32}:0', at: 95);
      final held = await readWith(st(waiting: waitingRecord(sig('aa'))), notes: notes, known: {'j1', 'p1'});
      expect(held.row, PoolRow.joining);
      expect(rowWords(held).last, StakeWords.keptStep('move'));
      final gone = await readWith(st(), notes: notes);
      expect(gone.row, PoolRow.joinUnseen);
      expect(rowButtons(gone), [StakeWords.joinAgain, StakeWords.chooseAnotherPool, StakeWords.sendAllToSelf]);
      expect(rowWords(gone), isNot(contains(StakeWords.doItAgain)));
    });

    test('a record in a block and another join of this key waiting: row 4, in the pool of the record in a block; '
        'Leave says the waiting join could go through, unless it is past its last block where the rule binds', () async {
      for (final (bind, tip, could) in [(null, 100, true), (1, 100, true), (1, 500, false), (1000, 500, true)]) {
        final s = await readWith(st(live: record(sig('aa')), waiting: waitingRecord(sig('cc')), tip: tip),
            notes: MapNoteStore(), bindHeight: bind);
        expect(s.row, PoolRow.inPool, reason: 'bind $bind tip $tip');
        expect(s.pool, sig('aa'));
        expect(s.canMoveOrLeave, isTrue);
        expect(s.joinCanGoThrough, could, reason: 'bind $bind tip $tip');
      }
      // A move waiting is row 2, and no join waits.
      final m = await readWith(st(live: record(sig('aa')), waiting: waitingRecord(sig('cc'), moves: true)), notes: MapNoteStore());
      expect((m.row, m.joinCanGoThrough), (PoolRow.stepWaiting, false));
      // No record in a block: the waiting join is the row, and there is nothing to leave.
      final j = await readWith(st(waiting: waitingRecord(sig('cc'))), notes: MapNoteStore());
      expect((j.row, j.joinCanGoThrough), (PoolRow.joining, false));
    });

    test('a step on the record in force is still row 3', () async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: 'm1', expiry: 600, kind: 'move', signer: sig('bb'), coin: '${'r1' * 32}:0', at: 90);
      expect((await readWith(st(live: record(sig('aa'))), notes: notes)).row, PoolRow.stepUnseen);
    });

    test('a step on another output of the record\'s transaction is not on the record in force: row 4, the step '
        'kept beneath (catches: the record in force matched by its transaction alone)', () async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: 'm1', expiry: 600, kind: 'move', signer: sig('bb'), coin: '${'r1' * 32}:1', at: 90);
      final s = await readWith(st(live: record(sig('aa'))), notes: notes);
      expect((s.row, s.keptStep), (PoolRow.inPool, 'move'));
    });
  });

  test('a record of this key from the wallet\'s history never makes "did not go through" (catches: only the live and '
      'waiting records counted)', () async {
    final notes = MapNoteStore();
    final found = core.MempoolStep(kind: 'payment', txid: 'p9', coin: 'p9:0', payIns: const ['a:0']);
    await readWith(st(steps: [found]), notes: notes, known: {'p9'});
    // Its record (rr) mined, then moved (the record in force is the move's, m9) before this read.
    final s = await readWith(st(live: record(sig('cc'), txid: 'm9'), records: ['rr' * 32, 'm9' * 32]),
        notes: notes, mined: {'p9', 'rr' * 32}, spentByCoin: {'p9:0': 'rr' * 32}, inBlock: {'rr' * 32});
    expect(s.row, PoolRow.inPool);
    expect(s.notice, isFalse);
    expect(await takeNotice(notes, key: kKey), isNull);
  });

  group('the reading of this round', () {
    core.StakingStateRead read({core.DelegationRecord? live, List<core.WaitingRecordInfo> joins = const [], String? leaving, int tip = 100}) =>
        core.StakingStateRead(
            live: live,
            waiting: joins.isEmpty ? null : joins.first,
            tip: tip,
            steps: const [],
            records: const [],
            joins: joins,
            leaving: leaving,
            statementsFrom: 0);

    test('a reading that stopped at its cap: row 1 in its own words, Reload, never row 10', () async {
      final s = await readPoolState(
        key: kKey,
        read: () async => throw Exception('$kRefusalMark${StakeWords.historyTooLongCore}'),
        status: (t) async => (false, false),
        spender: (t, v) async => null,
        spentInBlock: (b, t, v) async => false,
        notes: MapNoteStore(),
        bindHeight: null,
      );
      expect((s.row, s.tooLong), (PoolRow.couldNotRead, true));
      expect(rowWords(s), [StakeWords.historyTooLong]);
      expect(rowButtons(s), [StakeWords.reload]);
    });

    test('another device\'s leave of the record in force waiting, with no note here: row 2, leaving', () async {
      final s = await readWith(read(live: record(sig('aa')), leaving: 'l1' * 32), notes: MapNoteStore());
      expect((s.row, s.stepKind, s.pool), (PoolRow.stepWaiting, 'leave', sig('aa')));
    });

    test('every waiting join that could still be mined is said, a join without a statement where the rule binds '
        'is not', () async {
      core.WaitingRecordInfo join(String b, int? expiry) =>
          core.WaitingRecordInfo(txid: b * 32, signer: sig(b), expiry: expiry, moves: false, vout: 0, value: BigInt.from(100000));
      final two = await readWith(read(live: record(sig('aa')), joins: [join('cc', 300), join('dd', null)]), notes: MapNoteStore(), bindHeight: null);
      expect(two.joinsCanGoThrough.map((j) => j.signer), [sig('cc'), sig('dd')]);
      final bound = await readWith(read(live: record(sig('aa')), joins: [join('cc', 300), join('dd', null)]), notes: MapNoteStore(), bindHeight: 1);
      expect(bound.joinsCanGoThrough.map((j) => j.signer), [sig('cc')]);
      final past = await readWith(read(live: record(sig('aa')), joins: [join('cc', 300)], tip: 300), notes: MapNoteStore(), bindHeight: 1);
      expect(past.joinsCanGoThrough, isEmpty);
    });

    test('rows 6 to 9 over every live family: an older family not included in time is row 6 though a newer one '
        'waits (catches: the newest family alone)', () async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: 'j1', expiry: 120, kind: 'join', signer: sig('aa'), coin: 'p1:0', at: 90, pay: 'p1', payIns: const ['a:0']);
      await noteSent(notes, key: kKey, txid: 'j2', expiry: 400, kind: 'join', signer: sig('bb'), coin: 'p2:0', at: 95, pay: 'p2', payIns: const ['b:0']);
      final s = await readWith(read(tip: 200), notes: notes, known: {'p2'}, bindHeight: 1);
      expect((s.row, s.pool), (PoolRow.notInTime, sig('aa')));
    });

    test('a join note without a statement where the rule binds is not included in time (row 6)', () async {
      final notes = MapNoteStore();
      await noteSent(notes, key: kKey, txid: 'j1', expiry: null, kind: 'join', signer: sig('aa'), coin: 'p1:0', at: 90, pay: 'p1', payIns: const ['a:0']);
      expect((await readWith(read(tip: 200), notes: notes, bindHeight: 1)).row, PoolRow.notInTime);
      expect((await readWith(read(tip: 200), notes: notes, bindHeight: null)).row, PoolRow.joinUnseen);
    });

    test('the record read in force is remembered for the next reading; one that cannot be kept costs nothing', () async {
      final notes = MapNoteStore();
      await readWith(read(live: record(sig('aa'))), notes: notes);
      expect(knownRecordOf(notes, kKey), '${'r1' * 32}:0');
      final full = MapNoteStore()..failWrites = true;
      expect((await readWith(read(live: record(sig('aa'))), notes: full)).row, PoolRow.inPool);
    });

    test('a reading whose notes cannot be written: row 1, never loading for ever', () async {
      final notes = MapNoteStore()..failWrites = true;
      final step = core.MempoolStep(kind: 'payment', txid: 'p9', coin: 'p9:0', payIns: const ['a:0']);
      final s = await readWith(
          core.StakingStateRead(live: null, waiting: null, tip: 100, steps: [step], records: const [], joins: const [], leaving: null, statementsFrom: 0),
          notes: notes);
      expect(s.row, PoolRow.couldNotRead);
    });
  });

  group('notes whose fields are of another type are unreadable, never half read', () {
    final bad = <String, Object?>{
      'payIns': 'a:0',
      'payIns ': [1],
      'expiry': '500',
      'at': 1.5,
      'coin': 7,
      'kind': false,
      'ended': 'p1',
      'ended.at': {'by': 'x', 'at': 'later'},
      'told': 'yes',
      'found': 1,
    };
    for (final MapEntry(key: field, value: value) in bad.entries) {
      test('$field: ${jsonEncode(value)}', () async {
        final note = <String, Object?>{
          'key': kKey, 'txid': 'j1', 'expiry': 500, 'kind': 'join', 'signer': sig('aa'), 'coin': 'p1:0', 'at': 90,
          'pay': 'p1', 'payIns': ['a:0'],
        };
        switch (field) {
          case 'ended.at':
            note['ended'] = value;
          case 'payIns ':
            note['payIns'] = value;
          default:
            note[field] = value;
        }
        final notes = MapNoteStore();
        final raw = jsonEncode([note]);
        notes.v[kPoolNotesKey] = raw;
        final s = await readWith(st(), notes: notes);
        expect((s.row, s.incomplete), (PoolRow.couldNotRead, false));
        expect(rowButtons(s), [StakeWords.reload]);
        await expectLater(join(notes, 'r2'), throwsA(isA<NotesUnreadable>()));
        expect(notes.v[kPoolNotesKey], raw, reason: 'nothing written over it');
        expect(stepStandsOn(notes, ['a:0']), isFalse);
        expect(await takeNotice(notes, key: kKey), isNull);
      });
    }
  });

  test('a plain fee refusal ("insufficient fee" alone) is no conflict, on the Stake screen and the Send tab alike '
      '(catches: the bare form back in the one list)', () {
    expect(core.isConflictRefusal(why: 'insufficient fee'), isFalse);
    expect(core.isConflictRefusal(why: 'insufficient fee, rejecting replacement ab; new feerate 1 <= old feerate 1'), isTrue);
    expect(core.isConflictRefusal(why: 'txn-mempool-conflict'), isTrue);
    final t = sendErrorText(Exception('insufficient fee'), heldStep: true);
    expect(t, isNot(StakeWords.sendHeldStep), reason: 'no conflict: the ordinary words');
  });
}
