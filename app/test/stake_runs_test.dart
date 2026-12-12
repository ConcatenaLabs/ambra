// Readings recorded on a regtest node (`ambra_core/tests/stake_records.rs`, the `run_*` tapes): every
// answer the explorer gave at each phase of a case, replayed through the app's reading of its notes,
// each row drawn with its buttons, against the row the staking rule says that phase shows.
import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/pool_state.dart';
import 'package:ambra/src/data/stake_words.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/screens/stake_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// The staking key the notes belong to (any key: the tapes' notes are written under it here).
const kKey = '02aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

int? bindOf(String rule) => rule == 'rule from block 1' ? 1 : (rule == 'rule from block 1,000' ? 1000 : null);

/// Each case's phases, in order: the row it shows, and whether the family's end is said.
const expected = <String, List<(String, PoolRow, bool)>>{
  'run_payment_left': [
    ('payment_held', PoolRow.paymentWaiting, false),
    ('again_lost', PoolRow.paymentWaiting, false),
    ('payment_left', PoolRow.joinUnseen, false),
    ('joined_again', PoolRow.inPool, false),
  ],
  'run_payment_left_way_out': [
    ('payment_held', PoolRow.paymentWaiting, false),
    ('again_lost', PoolRow.paymentWaiting, false),
    ('payment_left', PoolRow.joinUnseen, false),
    ('way_out_mined', PoolRow.notInPool, true),
    ('later', PoolRow.notInPool, false),
  ],
  'run_fork': [
    ('left_on_a', PoolRow.notInPool, false),
    ('b_wins', PoolRow.inPool, false),
    ('left', PoolRow.notInPool, false),
    ('later', PoolRow.notInPool, false),
  ],
  'run_found': [
    ('found', PoolRow.paymentWaiting, false),
    ('record_mined', PoolRow.inPool, false),
  ],
  // Its record mined and then moved, or left, before this phone read again: this key's own record,
  // never "did not go through".
  'run_found_then_move': [
    ('found', PoolRow.paymentWaiting, false),
    ('record_mined_then_move', PoolRow.inPool, false),
  ],
  'run_found_then_leave': [
    ('found', PoolRow.paymentWaiting, false),
    ('record_mined_then_leave', PoolRow.notInPool, false),
  ],
  // One phone, every step its own: the order of the table, with nothing else waiting.
  'run_honest': [
    ('join_sent', PoolRow.joining, false),
    ('join_mined', PoolRow.inPool, false),
    ('move_sent', PoolRow.stepWaiting, false),
    ('move_mined', PoolRow.inPool, false),
    ('leave_sent', PoolRow.stepWaiting, false),
    ('leave_mined', PoolRow.notInPool, false),
    ('join_again_sent', PoolRow.joining, false),
  ],
  // Two records of one key, one mined: the record in a block is in force, whatever else waits.
  'run_two_records_after_the_check': kTwoRecords,
  'run_two_records_two_views': kTwoRecords,
};

const kTwoRecords = [
  ('both_sent', PoolRow.joining, false),
  ('one_mined', PoolRow.inPool, false),
  ('move_sent', PoolRow.stepWaiting, false),
  ('moved', PoolRow.inPool, false),
  ('leave_sent', PoolRow.stepWaiting, false),
  ('left', PoolRow.joining, false),
  ('waiting_join_mined', PoolRow.inPool, false),
  ('left_again', PoolRow.notInPool, false),
];

/// The phases whose Leave confirmation says a join of this key still waits and could go through.
const kJoinCanGoThrough = {'one_mined', 'moved'};

/// What a reading made of one phase, drawn: the words and buttons on the screen, in order.
Future<List<String>> drawn(WidgetTester tester, PoolState s) async {
  await tester.pumpWidget(MaterialApp(home: Scaffold(body: PoolRowView(state: s, onButton: (_) {}))));
  expect(tester.takeException(), isNull, reason: 'the row is drawn');
  return [
    for (final w in tester.widgetList(find.byWidgetPredicate((w) => w.key is ValueKey && '${(w.key as ValueKey).value}'.startsWith('row'))))
      switch ('${(w.key as ValueKey).value}') {
        final k when k.startsWith('rowButton-') => '[${k.substring(10)}]',
        _ => (w as Text).data!,
      }
  ];
}

Future<PoolState> replay(Map<String, dynamic> p, MapNoteStore notes, int? bind, Set<String> missing) async {
  for (final n in (p['add'] as List).cast<Map<String, dynamic>>()) {
    await noteSent(notes,
        key: kKey,
        txid: n['txid'] as String,
        expiry: n['expiry'] as int?,
        kind: n['kind'] as String,
        signer: n['signer'] as String,
        coin: n['coin'] as String?,
        at: n['at'] as int?,
        pay: n['pay'] as String?,
        payIns: ((n['payIns'] as List?) ?? const []).cast<String>());
  }
  final r = p['read'] as Map<String, dynamic>;
  final live = r['live'] as Map<String, dynamic>?;
  final w = r['waiting'] as Map<String, dynamic>?;
  final status = p['status'] as Map<String, dynamic>;
  final spender = p['spender'] as Map<String, dynamic>;
  final inBlock = p['inBlock'] as Map<String, dynamic>;
  return readPoolState(
    key: kKey,
    read: () async => core.StakingStateRead(
      records: ((r['records'] as List?) ?? const []).cast<String>(),
      tip: r['tip'] as int,
      steps: [
        for (final s in (p['steps'] as List).cast<Map<String, dynamic>>())
          core.MempoolStep(
              kind: s['kind'] as String,
              txid: s['txid'] as String,
              signer: s['signer'] as String?,
              coin: s['coin'] as String?,
              payIns: ((s['payIns'] as List?) ?? const []).cast<String>()),
      ],
      live: live == null
          ? null
          : core.DelegationRecord(
              txid: live['txid'] as String,
              vout: live['vout'] as int,
              value: BigInt.from(live['value'] as int),
              signer: live['signer'] as String,
              confirmed: live['confirmed'] as bool),
      waiting: w == null
          ? null
          : core.WaitingRecordInfo(
              txid: w['txid'] as String,
              signer: w['signer'] as String,
              expiry: w['expiry'] as int?,
              moves: w['moves'] as bool,
              vout: w['vout'] as int,
              value: BigInt.from(w['value'] as int)),
      // Tapes made before the reading listed every join name the one waiting, when it joins.
      joins: [
        for (final j in ((r['joins'] as List?) ?? [if (w != null && w['moves'] == false) w]).cast<Map<String, dynamic>>())
          core.WaitingRecordInfo(
              txid: j['txid'] as String,
              signer: j['signer'] as String,
              expiry: j['expiry'] as int?,
              moves: j['moves'] as bool,
              vout: j['vout'] as int,
              value: BigInt.from(j['value'] as int)),
      ],
      leaving: r['leaving'] as String?,
      statementsFrom: (r['statementsFrom'] as int?) ?? 0,
    ),
    status: (txid) async {
      final v = status[txid] as List?;
      if (v == null) {
        missing.add('status $txid');
        throw Exception('not on the tape');
      }
      return (v[0] as bool, v[1] as bool);
    },
    spender: (txid, vout) async {
      final c = '$txid:$vout';
      if (!spender.containsKey(c)) {
        missing.add('spender $c');
        throw Exception('not on the tape');
      }
      return spender[c] as String?;
    },
    spentInBlock: (b, txid, vout) async {
      final v = inBlock['$b|$txid:$vout'];
      if (v is bool) return v;
      if (v == 'error') throw Exception('could not read');
      return false;
    },
    notes: notes,
    bindHeight: bind,
  );
}

void main() {
  final tapes = Directory('test/tapes').listSync().whereType<File>().where((f) => f.path.split('/').last.startsWith('run_')).toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  test('every case is on tape under each chain setting', () {
    for (final name in expected.keys) {
      for (final rule in ['rule_from_1', 'rule_from_1000', 'no_rule']) {
        expect(tapes.any((f) => f.path.endsWith('/${name}_$rule.json')), isTrue, reason: '${name}_$rule');
      }
    }
  });
  for (final f in tapes) {
    final file = f.path.split('/').last;
    final name = expected.keys.where((k) => RegExp('^${k}_(rule_from_1|rule_from_1000|no_rule)\\.json\$').hasMatch(file)).single;
    testWidgets('replay $file', (tester) async {
      final t = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
      final notes = MapNoteStore();
      final missing = <String>{};
      final phases = (t['phases'] as List).cast<Map<String, dynamic>>();
      expect(phases.map((p) => p['phase']), expected[name]!.map((e) => e.$1));
      for (final (i, p) in phases.indexed) {
        final s = await replay(p, notes, bindOf(t['rule'] as String), missing);
        final (phase, row, said) = expected[name]![i];
        final screen = await drawn(tester, s);
        // ignore: avoid_print
        print('$file $phase: ${s.row.name} | ${screen.join(' | ')}${s.notice ? ' | notice' : ''}');
        expect(missing, isEmpty, reason: '$phase: every lookup on the tape');
        expect(s.row, row, reason: phase);
        expect(s.notice, said, reason: '$phase: the family\'s end said');
        if (s.notice) await takeNotice(notes, key: kKey);
        // Every row offers a way forward but the ones that wait for a block (2 and 5).
        if (row != PoolRow.stepWaiting && row != PoolRow.joining) expect(rowButtons(s), isNotEmpty, reason: phase);
        if (row == PoolRow.inPool) expect(rowButtons(s), [StakeWords.rowMove, StakeWords.rowLeave], reason: phase);
        // The Leave confirmation's line about a join still waiting: only where one could still be mined.
        if (row == PoolRow.inPool) {
          expect(s.joinCanGoThrough, name.startsWith('run_two_records') && kJoinCanGoThrough.contains(phase), reason: '$phase: a join waiting');
        }
        if (s.canJoinAgain) {
          expect(rowButtons(s), [StakeWords.joinAgain, StakeWords.chooseAnotherPool, StakeWords.sendAllToSelf], reason: phase);
        }
      }
    });
  }
}
