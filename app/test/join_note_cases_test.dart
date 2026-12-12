// Two joins the network did not take, as an independent read wrote them, with what the app does:
// a payment the network refused, and a record refused after its payment went out. The answer never
// changes a note's life: the family stays live until a block ends it, and Join again is offered at
// once, from the family's coins.
import 'package:ambra/src/data/pool_state.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:flutter_test/flutter_test.dart';

String sig(String b) => '02${b * 32}';
final kKey = sig('99');

core.StakingStateRead st({int tip = 100}) => core.StakingStateRead(live: null, waiting: null, tip: tip, steps: const [], records: const [], joins: const [], leaving: null, statementsFrom: 0);

Future<PoolState> readAt(MapNoteStore notes, int tip, {Set<String> mined = const {}, Map<String, String> spent = const {}}) =>
    readPoolState(
      key: kKey,
      read: () async => st(tip: tip),
      status: (t) async => (mined.contains(t), mined.contains(t)),
      spender: (t, v) async => spent['$t:$v'],
      spentInBlock: (s, _, _) async => mined.contains(s),
      firstInput: (_) async => null,
      notes: notes,
    );

Future<void> noted(MapNoteStore notes) => noteSent(notes,
    key: kKey, txid: 'r1', expiry: 500, kind: 'join', signer: sig('aa'), coin: 'p1:0', at: 356, pay: 'p1', payIns: ['a:0']);

void main() {
  test('(a) a payment the network refused: the note stays live, Join again offered from its coins', () async {
    final notes = MapNoteStore();
    await noted(notes);
    final s = await readAt(notes, 357);
    expect((s.row, s.canJoinAgain), (PoolRow.joinUnseen, true));
    expect(s.family.single.payIns, ['a:0']);
    // The coin that made the node refuse it, spent by another transaction in a block: ended.
    final ended = await readAt(notes, 358, mined: {'x1'}, spent: {'a:0': 'x1'});
    expect((ended.row, ended.canJoin), (PoolRow.notInPool, true));
  });

  test('(b) a record refused after its payment went out: the payment in a block, Join again from its coin', () async {
    final notes = MapNoteStore();
    await noted(notes);
    for (final tip in [357, 500, 20000]) {
      final s = await readAt(notes, tip, mined: {'p1'});
      expect(s.row, PoolRow.paymentInBlock);
      expect(s.family.single.recordCoin, 'p1:0');
    }
  });
}
