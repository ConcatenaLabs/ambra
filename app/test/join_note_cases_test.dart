// Two joins that once left a note nothing could end, as an independent read wrote them, with what
// the app does now: a payment the network refused, and an error after a planned coin was spent
// elsewhere. Neither leaves a note, so Join is offered again at once.
import 'package:ambra/src/data/pool_state.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:flutter_test/flutter_test.dart';

String sig(String b) => '02${b * 32}';
final kKey = sig('99');

core.StakingStateRead st({int tip = 100}) => core.StakingStateRead(live: null, waiting: null, tip: tip);

Future<PoolState> readAt(MapNoteStore notes, int tip) => readPoolState(
      key: kKey,
      read: () async => st(tip: tip),
      status: (_) async => (false, false),
      spender: (_, _) async => null,
      spentInBlock: (s, _, _) async => throw Exception('esplora /tx/$s returned 503'),
      firstInput: (_) async => null,
      notes: notes,
    );

void main() {
  test('(a) a payment the network refused: its record never sent, the note goes, Join offered', () async {
    final notes = MapNoteStore();
    // As the Stake screen writes it before the send.
    await noteSent(notes, key: kKey, txid: '', kind: 'join', signer: sig('aa'), at: 356);
    // The core's answer: payment refused, record not attempted.
    const record = core.StepOutcome.notAttempted;
    expect(joinNoteKept(record), isFalse);
    await forgetUnsent(notes, key: kKey);
    expect((await readAt(notes, 357)).canJoin, isTrue);
  });

  test('(b) an error after a planned coin was spent elsewhere: nothing built, the note goes, Join offered', () async {
    final notes = MapNoteStore();
    await noteSent(notes, key: kKey, txid: '', kind: 'join', signer: sig('aa'), at: 356);
    // The core refused before building anything (the reviewed coins are not the ones it would
    // spend now): the screen forgets the note in its error path.
    await forgetUnsent(notes, key: kKey);
    for (final tip in [357, 500]) {
      expect((await readAt(notes, tip)).canJoin, isTrue);
    }
  });
}
