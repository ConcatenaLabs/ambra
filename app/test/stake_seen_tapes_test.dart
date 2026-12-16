// Every reading recorded on regtest nodes by this repository's cases (`run_*`) and by independent
// runs (`seen_*`), replayed through the app's reading of its notes and drawn with its buttons, as the
// phone that made it and, for the forks, as a phone restored with no note of its joins. Each reading
// must hold the staking rule's promises for a row: it is drawn; row 3 only for a step on the record
// in force; Move and Leave only with a record; every row but the two that wait for a block offers a
// way forward; and the cases named below show what they must.
import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/pool_state.dart';
import 'package:ambra/src/data/stake_words.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/screens/stake_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const kKey = '0299999999999999999999999999999999999999999999999999999999999999ff';

int? bindOf(String rule) => rule == 'rule from block 1' ? 1 : (rule == 'rule from block 1,000' ? 1000 : null);

String short(String? s) => s == null ? '-' : (s.length > 8 ? s.substring(0, 8) : s);

Future<PoolState> replay(Map<String, dynamic> p, MapNoteStore notes, int? bind, {bool Function(Map<String, dynamic>)? keep}) async {
  for (final n in (p['add'] as List).cast<Map<String, dynamic>>()) {
    if (keep != null && !keep(n)) continue;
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
      tip: r['tip'] as int,
      records: ((r['records'] as List?) ?? const []).cast<String>(),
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
      // A transaction the tape never asked about is one the explorer holds nowhere.
      return v == null ? (false, false) : (v[0] as bool, v[1] as bool);
    },
    spender: (txid, vout) async => spender['$txid:$vout'] as String?,
    spentInBlock: (b, txid, vout) async {
      final v = inBlock['$b|$txid:$vout'];
      if (v is bool) return v;
      if (v == 'error') throw Exception('could not read');
      return false;
    },
    firstInput: (_) async => null,
    notes: notes,
    bindHeight: bind,
  );
}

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

/// What a case must show at a phase, beyond the promises every reading keeps: its row, and whether
/// the end of a join family is said.
const named = <String, Map<String, (PoolRow, bool?)>>{
  // A join's block taken back under a move (its record returned to the mempool, then gone): the
  // join's own rows, the move kept beneath them, never "you can do it again".
  'undone': {'undone_held': (PoolRow.joining, null), 'undone_gone': (PoolRow.joinUnseen, null)},
};

void main() {
  final tapes = Directory('test/tapes')
      .listSync()
      .whereType<File>()
      .where((f) => RegExp(r'/(run|seen)_[^/]*\.json$').hasMatch(f.path))
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  test('the tapes: this repository\'s and the independent runs\'', () {
    expect(tapes.where((f) => f.path.contains('/run_')), hasLength(27));
    expect(tapes.where((f) => f.path.contains('/seen_')), hasLength(57));
  });
  for (final f in tapes) {
    final name = f.path.split('/').last;
    final variants = <(String, bool Function(Map<String, dynamic>)?)>[
      ('as made', null),
      if (name.startsWith('run_fork') || name.contains('fork')) ('restored, no join notes', (n) => n['kind'] != 'join'),
    ];
    for (final (label, keep) in variants) {
      testWidgets('replay $name $label', (tester) async {
        final t = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
        final notes = MapNoteStore();
        final caseName = named.keys.where((k) => name.contains('_${k}_')).firstOrNull;
        for (final p in (t['phases'] as List).cast<Map<String, dynamic>>()) {
          final phase = p['phase'] as String;
          final s = await replay(p, notes, bindOf(t['rule'] as String), keep: keep);
          final screen = await drawn(tester, s);
          // ignore: avoid_print
          print('$name [$label] $phase: ${s.row.name} | ${screen.join(' | ')}${s.notice ? ' | notice' : ''}');
          final at = '$name [$label] $phase';
          if (s.row == PoolRow.stepUnseen) {
            expect(s.record, isNotNull, reason: '$at: row 3 only for a step on the record in force');
          } else {
            expect(screen, isNot(contains(StakeWords.doItAgain)), reason: at);
          }
          if (s.canMoveOrLeave) expect(s.record, isNotNull, reason: at);
          if (s.row != PoolRow.stepWaiting && s.row != PoolRow.joining) {
            expect(rowButtons(s), isNotEmpty, reason: '$at: a way forward');
          }
          final want = named[caseName]?[phase];
          if (want != null) {
            expect(s.row, want.$1, reason: at);
            if (want.$2 != null) expect(s.notice, want.$2, reason: '$at: the end said');
          }
          if (s.notice) await takeNotice(notes, key: kKey);
        }
      });
    }
  }
}
