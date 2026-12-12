// The note read against what a regtest explorer answered, phase by phase, while blocks were
// replaced (`ambra_core/tests/stake_records.rs`, `an_ending_is_undone_by_a_replaced_block`, on a
// node with the rule from block 1 and from block 1,000, and on one without it).
import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/pool_state.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:flutter_test/flutter_test.dart';

const kKey = '0299999999999999999999999999999999999999999999999999999999999999ff';

/// A tape: the note as the app writes it when the step is sent, and each phase's answers.
Map<String, dynamic> tape(String name) => jsonDecode(File('test/tapes/$name.json').readAsStringSync()) as Map<String, dynamic>;

/// Where the statements rule binds on the tape's chain.
int? bindOf(String name) => name.endsWith('rule_from_1') ? 1 : (name.endsWith('rule_from_1000') ? 1000 : null);

Future<MapNoteStore> noted(Map<String, dynamic> t) async {
  final n = t['note'] as Map<String, dynamic>;
  final notes = MapNoteStore();
  await noteSent(notes,
      key: kKey,
      txid: n['txid'] as String,
      expiry: n['expiry'] as int?,
      kind: n['kind'] as String,
      signer: n['signer'] as String,
      coin: n['coin'] as String,
      at: n['at'] as int,
      pay: n['pay'] as String?,
      payIns: ((n['payIns'] as List?) ?? const []).cast<String>());
  return notes;
}

Future<PoolState> readPhase(Map<String, dynamic> p, MapNoteStore notes, int? bind) {
  final r = p['read'] as Map<String, dynamic>;
  final live = r['live'] as Map<String, dynamic>?;
  final w = r['waiting'] as Map<String, dynamic>?;
  final status = (p['status'] as Map<String, dynamic>);
  return readPoolState(
    key: kKey,
    read: () async => core.StakingStateRead(
      records: const [],
      steps: const [],
      tip: r['tip'] as int,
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
      final s = status[txid] as List?;
      return s == null ? (false, false) : (s[0] as bool, s[1] as bool);
    },
    spender: (_, _) async => p['spender'] as String?,
    spentInBlock: (_, _, _) async {
      final v = p['inBlock'];
      if (v is bool) return v;
      throw Exception('could not read');
    },
    notes: notes,
    bindHeight: bind,
  );
}

Map<String, dynamic> phase(Map<String, dynamic> t, String name) =>
    (t['phases'] as List).cast<Map<String, dynamic>>().firstWhere((p) => p['phase'] == name);

void main() {
  for (final chain in ['rule_from_1', 'rule_from_1000', 'no_rule']) {
    group('on a chain with ${chain.replaceAll('_', ' ')}', () {
      test('a record mined, its block replaced, mined again: no Join while it waits again', () async {
        final t = tape('record_$chain');
        final notes = await noted(t);
        final mined = await readPhase(phase(t, 'mined'), notes, bindOf(chain));
        expect(mined.phase, PoolPhase.inPool);
        expect(mined.notice, isFalse);
        final replaced = await readPhase(phase(t, 'replaced'), notes, bindOf(chain));
        expect(replaced.canJoin, isFalse, reason: 'the record may still be mined');
        expect(replaced.phase, PoolPhase.waiting);
        expect(replaced.notice, isFalse);
        final again = await readPhase(phase(t, 'mined_again'), notes, bindOf(chain));
        expect(again.phase, PoolPhase.inPool);
        expect(again.waiting, isNull);
        expect(again.notice, isFalse);
      });

      test('a coin spent in a block, that block replaced, the record mined: the notice comes and goes', () async {
        final t = tape('spender_$chain');
        final notes = await noted(t);
        final spent = await readPhase(phase(t, 'spent'), notes, bindOf(chain));
        expect(spent.notice, isTrue, reason: 'this wallet spent the coin it needed');
        expect(spent.canJoin, isTrue);
        final replaced = await readPhase(phase(t, 'replaced'), notes, bindOf(chain));
        expect(replaced.notice, isFalse, reason: 'its ending undone: the notice withdrawn');
        expect(spentNoticeStands(notes, key: kKey), isFalse);
        expect(replaced.canJoin, isFalse, reason: 'the note waits again');
        expect(replaced.phase, PoolPhase.waiting);
        final mined = await readPhase(phase(t, 'record_mined'), notes, bindOf(chain));
        expect(mined.phase, PoolPhase.inPool);
        expect(mined.notice, isFalse, reason: 'mined: no notice left behind');
        expect(await takeNotice(notes, key: kKey), isNull);
      });

      test('both answers lost, the payment never out: the note waits, then the way out ends it', () async {
        final t = tape('lost_$chain');
        final notes = await noted(t);
        final lost = await readPhase(phase(t, 'lost'), notes, bindOf(chain));
        expect(lost.canJoin, isFalse, reason: 'the record\'s answer was lost: it may be out');
        final past = await readPhase(phase(t, 'past'), notes, bindOf(chain));
        expect(past.canJoin, isFalse, reason: 'past its last block the note stays: no fresh join');
        expect(past.canJoinAgain, isTrue, reason: 'Join again, from the same coins, and the way out');
        expect(past.row, chain == 'rule_from_1' ? PoolRow.notInTime : PoolRow.joinUnseen);
        final drained = await readPhase(phase(t, 'drained'), notes, bindOf(chain));
        expect(drained.canJoin, isTrue, reason: 'the payment can never exist, so neither can the record');
        expect(drained.waiting, isNull);
      });

      test('the app died after the note, before anything was sent: the way out ends it', () async {
        final t = tape('die_noted_$chain');
        final notes = await noted(t);
        expect((await readPhase(phase(t, 'noted'), notes, bindOf(chain))).canJoin, isFalse);
        final drained = await readPhase(phase(t, 'drained'), notes, bindOf(chain));
        expect(drained.canJoin, isTrue, reason: 'the payment\'s coins spent in a block: neither can be mined');
      });

      test('the app died after the payment: waiting; the payment\'s output drained ends it', () async {
        final t = tape('die_paid_$chain');
        final notes = await noted(t);
        expect((await readPhase(phase(t, 'paid'), notes, bindOf(chain))).canJoin, isFalse);
        expect((await readPhase(phase(t, 'drained'), notes, bindOf(chain))).canJoin, isTrue);
      });

      test('the app died after the payment, the record sent later and mined: in the pool', () async {
        final t = tape('die_paid_then_record_$chain');
        final notes = await noted(t);
        expect((await readPhase(phase(t, 'paid'), notes, bindOf(chain))).canJoin, isFalse);
        final s = await readPhase(phase(t, 'record_mined'), notes, bindOf(chain));
        expect(s.phase, PoolPhase.inPool);
        expect(s.canMoveOrLeave, isTrue);
        expect(s.notice, isFalse);
      });

      for (final kind in ['mined', 'coin_mined']) {
        test('both sent and mined while the app was gone ($kind): in the pool, Move and Leave, nothing said', () async {
          final t = tape('die_${kind}_$chain');
          final notes = await noted(t);
          final s = await readPhase(phase(t, 'mined'), notes, bindOf(chain));
          expect(s.phase, PoolPhase.inPool);
          expect(s.canMoveOrLeave, isTrue);
          expect(s.waiting, isNull);
          expect(s.notice, isFalse);
          expect(await takeNotice(notes, key: kKey), isNull);
        });
      }
    });
  }
}
