// Write first, then move coins, for the Move to Lightning: the move is recorded, and read back, before
// its deposit is sent; it is refused in a degraded session; a record whose deposit was never sent
// clears itself once the node shows none of it.

import 'dart:io';

import 'package:ambra/src/data/channel_move_service.dart';
import 'package:ambra/src/data/lsp_client.dart';
import 'package:ambra/src/data/secure_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/android_fss_sim.dart';

ChannelMove move({bool sent = false, int startedMs = 0}) => ChannelMove(
      id: 'move:n1',
      chain: 'btc',
      asset: null,
      ticker: 'BTC',
      amountAtoms: '5000',
      nodeKey: 'n1',
      pollPath: null,
      startedMs: startedMs,
      sent: sent,
    );

NodeOnchain node(int atoms) => NodeOnchain(nodeUp: true, onchainAtoms: BigInt.from(atoms), channels: 0, channelStates: const []);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    AndroidFssSim().install();
    SecureSession.reset();
  });

  test('the record says whether its deposit was sent; earlier records count as sent', () {
    expect(ChannelMove.fromJson(move().toJson()).sent, isFalse);
    expect(ChannelMove.fromJson(move(sent: true).toJson()).sent, isTrue);
    expect(ChannelMove.fromJson({'id': 'move:old', 'nodeKey': 'n0', 'amountAtoms': '1'}).sent, isTrue);
  });

  test('the node holds the deposit: the record is marked sent and driven', () async {
    await ChannelMoveStore.put(move());
    final r = await ChannelMoveService.settleUnsent(move(), onchain: (_) async => node(5000));
    expect(r!.sent, isTrue);
    expect((await ChannelMoveStore.list()).single.sent, isTrue);
  });

  test('with its deposit\'s id: sent once the network knows it; cleared only when it is known gone', () async {
    final signed = move().withDeposit('d1' * 32);
    await ChannelMoveStore.put(signed);
    expect((await ChannelMoveService.settleUnsent(signed, txKnown: (_) async => true))!.sent, isTrue);
    await ChannelMoveStore.put(signed);
    final later = ChannelMoveService.goneAfter.inMilliseconds + 1;
    expect(await ChannelMoveService.settleUnsent(signed, nowMs: 1000, txKnown: (_) async => false), isNull);
    expect(await ChannelMoveService.settleUnsent(signed, nowMs: later, txKnown: (_) async => null), isNull);
    expect(await ChannelMoveStore.list(), hasLength(1), reason: 'young, or no answer: kept');
    expect(await ChannelMoveService.settleUnsent(signed, nowMs: later, txKnown: (_) async => false), isNull);
    expect(await ChannelMoveStore.list(), isEmpty, reason: 'unknown to the network a day on: gone');
  });

  test('without an id (killed between a Sequentia broadcast and its record): never cleared by age', () async {
    await ChannelMoveStore.put(move());
    final later = ChannelMoveService.goneAfter.inMilliseconds * 10;
    expect(await ChannelMoveService.settleUnsent(move(), nowMs: later, onchain: (_) async => node(0)), isNull);
    expect(await ChannelMoveStore.list(), hasLength(1));
    expect((await ChannelMoveService.settleUnsent(move(), onchain: (_) async => node(5000)))!.sent, isTrue);
  });

  test('the move sheet refuses in a degraded session, and records before it sends', () {
    final src = File('lib/src/screens/shell.dart').readAsStringSync();
    final fn = src.substring(src.indexOf('Future<void> _move() async {'));
    final refuse = fn.indexOf('if (SecureSession.degraded) {');
    final record = fn.indexOf('await ChannelMoveStore.put(rec);');
    final readBack = fn.indexOf('(await ChannelMoveStore.list()).any((r) => r.id == rec.id && !r.sent)');
    final build = fn.indexOf('deposit = await _prepareChannelDeposit(');
    final keepTxid = fn.indexOf('withTx = rec.withDeposit(deposit.txid);');
    final send = fn.indexOf('await deposit.broadcast();');
    expect(keepTxid > build && keepTxid < send, isTrue, reason: 'the signed id is kept before the send');
    expect([refuse, record, readBack, build, send].every((i) => i > 0), isTrue);
    expect(refuse < record && record < readBack && readBack < build && build < send, isTrue);
  });
}
