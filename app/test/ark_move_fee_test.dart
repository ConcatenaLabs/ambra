// #212: the move down to the resting level is sized so its own fee is paid out of what the ark can
// spend, and nothing moves (with no refusal counted) while the fee would take all of it.
import 'dart:convert';

import 'package:ambra/src/data/app_store.dart';
import 'package:ambra/src/data/ark_btc_service.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

/// The phrase, in memory.
class _MemStore implements AppStore {
  final Map<String, String> data = {'ambra.mnemonic': '${'abandon ' * 11}about'};
  @override
  Future<String?> read(String name) async => data[name];
  @override
  Future<void> write(String name, String value) async => data[name] = value;
  @override
  Future<void> delete(String name) async => data.remove(name);
  @override
  Future<void> setAside(String name) async {}
}

/// The ark as the move down uses it: what it can spend, the flat fee of a move to the wallet's
/// address, and the moves it made. Like the testnet's, it refuses a move whose fee does not fit on
/// top of it out of what is spendable.
class _Ark implements RustLibApi {
  int spendable = 0;
  int fee = 0;
  bool refuse = false;
  final List<BigInt> sent = [];
  final List<String> calls = [];

  @override
  dynamic noSuchMethod(Invocation i) {
    final name = RegExp(r'"(.*)"').firstMatch(i.memberName.toString())!.group(1)!;
    calls.add(name);
    switch (name) {
      case 'crateApiReceiveAddressAt':
        return Future.value(const core.AddressInfo(address: 'tb1qown', index: 3));
      // The core's answer for a flat fee: what is spendable less the fee (its sizing is ark_btc.rs's).
      case 'crateApiArkBtcArkOffboardMax':
        expect(i.namedArguments[#destination], 'tb1qown');
        final max = spendable > fee ? spendable - fee : 0;
        return Future.value(jsonEncode({'max': '$max', 'fee': '$fee', 'spendable': '$spendable', 'min': '294'}));
      case 'crateApiArkBtcArkSend':
        final sats = i.namedArguments[#sats] as BigInt;
        if (refuse) return Future<String>.error(StateError('the server refused the offboard'));
        if (sats.toInt() + fee > spendable) {
          return Future<String>.error(StateError('Could not find enough suitable VTXOs to cover payment + fees: '
              'Insufficient money available. Needed ${sats.toInt() + fee} sat but $spendable sat is available'));
        }
        sent.add(sats);
        spendable -= sats.toInt() + fee;
        return Future.value(jsonEncode({'kind': 'onchain', 'txid': 'tx${sent.length}'}));
      case 'crateApiArkBtcArkBalance':
        return Future.value(jsonEncode({'spendable': '$spendable'}));
    }
    return super.noSuchMethod(i);
  }
}

void main() {
  final ark = _Ark();
  setUpAll(() => RustLib.initMock(api: ark));

  setUp(() {
    final service = ArkBtcService.instance;
    final store = AppStore.instance;
    AppStore.instance = _MemStore();
    ark
      ..spendable = 0
      ..fee = 0
      ..refuse = false
      ..sent.clear()
      ..calls.clear();
    service.open = true;
    addTearDown(() {
      service.open = false; // no native handle was opened
      service.stop();
      AppStore.instance = store;
    });
  });

  test('with most of the ark still arriving, the move is what is spendable less its fee', () async {
    final service = ArkBtcService.instance;
    // As the testnet met it: 11 649 sat spendable while a board arrived, the move's fee 7 584, and
    // 19 000 over the resting level. Sent at min(over, spendable) it needed 19 233 and was refused.
    ark
      ..spendable = 11649
      ..fee = 7584;
    service.balance = {'spendable': '11649', 'pending_board': '60000'};
    await service.holdTick(now: DateTime(2026), excess: BigInt.from(19000));
    expect(ark.sent, [BigInt.from(11649 - 7584)]);
    expect(service.moveRetryDelay, Duration.zero);
    expect(ark.calls, contains('crateApiArkBtcArkOffboardMax'));
  });

  test('what is over the resting level moves whole when its fee fits besides', () async {
    final service = ArkBtcService.instance;
    ark
      ..spendable = 100000
      ..fee = 500;
    service.balance = {'spendable': '100000'};
    await service.holdTick(now: DateTime(2026), excess: BigInt.from(20000));
    expect(ark.sent, [BigInt.from(20000)]);
    expect(service.moveRetryDelay, Duration.zero);
  });

  test('a fee that takes all that is spendable moves nothing, and is no refusal', () async {
    final service = ArkBtcService.instance;
    var now = DateTime(2026);
    service.balance = {'spendable': '20000'};
    ark
      ..spendable = 20000
      ..fee = 7584
      ..refuse = true;
    // A refusal first: the retry waits two minutes (#218).
    await service.holdTick(now: now, excess: BigInt.from(19000));
    expect(service.moveRetryDelay, const Duration(minutes: 2));
    // Then most of the ark is arriving: 5 000 spendable, the fee 7 584. Nothing is sent, and the
    // retry wait is neither doubled nor cleared.
    now = now.add(const Duration(minutes: 2));
    ark
      ..refuse = false
      ..spendable = 5000;
    await service.holdTick(now: now, excess: BigInt.from(19000));
    expect(ark.sent, isEmpty);
    expect(service.moveRetryDelay, const Duration(minutes: 2));
    // Exactly the fee spendable: still nothing.
    now = now.add(const Duration(minutes: 2));
    ark.spendable = 7584;
    await service.holdTick(now: now, excess: BigInt.from(19000));
    expect(ark.sent, isEmpty);
    expect(service.moveRetryDelay, const Duration(minutes: 2));
    // Spendable again: the move goes, and the wait is cleared.
    now = now.add(const Duration(minutes: 2));
    ark.spendable = 20000;
    await service.holdTick(now: now, excess: BigInt.from(19000));
    expect(ark.sent, [BigInt.from(20000 - 7584)]);
    expect(service.moveRetryDelay, Duration.zero);
  });

  test('with nothing spendable yet, nothing is priced or moved', () async {
    final service = ArkBtcService.instance;
    ark.fee = 7584;
    service.balance = {'spendable': '0', 'pending_board': '60000'};
    await service.holdTick(now: DateTime(2026), excess: BigInt.from(19000));
    expect(ark.calls, isEmpty);
    expect(service.moveRetryDelay, Duration.zero);
  });

  test('less than the address takes, once the fee is paid, moves nothing', () async {
    final service = ArkBtcService.instance;
    ark
      ..spendable = 7584 + 200
      ..fee = 7584;
    service.balance = {'spendable': '${7584 + 200}'};
    await service.holdTick(now: DateTime(2026), excess: BigInt.from(19000));
    expect(ark.sent, isEmpty);
    expect(service.moveRetryDelay, Duration.zero);
  });

  test('a move the ark refuses still waits 2, then 4 minutes', () async {
    final service = ArkBtcService.instance;
    var now = DateTime(2026);
    ark
      ..spendable = 50000
      ..fee = 500
      ..refuse = true;
    service.balance = {'spendable': '50000'};
    await service.holdTick(now: now, excess: BigInt.from(19000));
    expect(service.moveRetryDelay, const Duration(minutes: 2));
    now = now.add(const Duration(minutes: 2));
    await service.holdTick(now: now, excess: BigInt.from(19000));
    expect(service.moveRetryDelay, const Duration(minutes: 4));
    expect(ark.sent, isEmpty);
  });

  test('moveDownSats: the least of what is over and what fits with the fee, nothing under the least', () {
    MoveRoom room(int max, {int min = 294}) =>
        (max: BigInt.from(max), fee: BigInt.from(7584), spendable: BigInt.from(max + 7584), min: BigInt.from(min));
    BigInt sats(int over, MoveRoom r) => ArkBtcService.moveDownSats(BigInt.from(over), r);
    expect(sats(19000, room(4065)), BigInt.from(4065));
    expect(sats(3000, room(4065)), BigInt.from(3000));
    expect(sats(19000, room(0)), BigInt.zero);
    expect(sats(19000, room(293)), BigInt.zero);
    expect(sats(19000, room(294)), BigInt.from(294));
    expect(sats(0, room(4065)), BigInt.zero);
    final read = ArkBtcService.moveRoomOf({'max': '4065', 'fee': '7584', 'spendable': '11649', 'min': '294'});
    expect(read, (max: BigInt.from(4065), fee: BigInt.from(7584), spendable: BigInt.from(11649), min: BigInt.from(294)));
    expect(ArkBtcService.moveRoomOf({}).max, BigInt.zero);
  });
}
