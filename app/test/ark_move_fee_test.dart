// #212 and the web wallet's #530: the move down to the resting level carries what is over it less
// the move's own fee (`moveOutSats`), so the ark rests at its level rather than that fee below it;
// no more than the ark can pay with that fee out of what it can spend; and nothing (with no refusal
// counted) when the fee is as much as what is over, or would take all that is spendable.
import 'dart:convert';

import 'package:ambra/src/data/app_store.dart';
import 'package:ambra/src/data/ark_btc_service.dart';
import 'package:ambra/src/data/ark_limits.dart';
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

/// The ark as the move down uses it: what it can spend, the fee of a move of each amount to the
/// wallet's address (flat unless the test says otherwise), and the moves it made. Like the
/// testnet's, it refuses a move whose fee does not fit on top of it out of what is spendable.
class _Ark implements RustLibApi {
  int spendable = 0;
  int fee = 0;
  int Function(int amount)? feeOf;
  bool refuse = false;
  final List<BigInt> sent = [];
  final List<String> calls = [];

  /// The amounts the move's fee was asked for.
  final List<BigInt> priced = [];

  int _fee(int amount) => feeOf?.call(amount) ?? fee;

  @override
  dynamic noSuchMethod(Invocation i) {
    final name = RegExp(r'"(.*)"').firstMatch(i.memberName.toString())!.group(1)!;
    calls.add(name);
    switch (name) {
      case 'crateApiReceiveAddressAt':
        return Future.value(const core.AddressInfo(address: 'tb1qown', index: 3));
      // The core's `offboard_fee`: Bark's fee for the amount, whether or not the ark covers it now.
      case 'crateApiArkBtcArkOffboardFee':
        expect(i.namedArguments[#destination], 'tb1qown');
        final sats = i.namedArguments[#sats] as BigInt;
        priced.add(sats);
        final f = _fee(sats.toInt());
        return Future.value(jsonEncode({'fee': '$f', 'gross': '${sats.toInt() + f}', 'vtxos': sats.toInt() + f <= spendable ? 1 : 0}));
      // The core's `offboard_max`: the largest amount that fits with its own fee in what is spendable
      // (its sizing is ark_btc.rs's `largest_payable`).
      case 'crateApiArkBtcArkOffboardMax':
        expect(i.namedArguments[#destination], 'tb1qown');
        var max = 0;
        for (var a = spendable; a > 0; a--) {
          if (a + _fee(a) <= spendable) {
            max = a;
            break;
          }
        }
        return Future.value(jsonEncode(
            {'max': '$max', 'fee': '${_fee(max)}', 'spendable': '$spendable', 'reach': '$spendable', 'min': '294'}));
      case 'crateApiArkBtcArkSend':
        final sats = i.namedArguments[#sats] as BigInt;
        if (refuse) return Future<String>.error(StateError('the server refused the offboard'));
        final f = _fee(sats.toInt());
        if (sats.toInt() + f > spendable) {
          return Future<String>.error(StateError('Could not find enough suitable VTXOs to cover payment + fees: '
              'Insufficient money available. Needed ${sats.toInt() + f} sat but $spendable sat is available'));
        }
        sent.add(sats);
        spendable -= sats.toInt() + f;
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
      ..feeOf = null
      ..refuse = false
      ..sent.clear()
      ..calls.clear()
      ..priced.clear();
    service.open = true;
    addTearDown(() {
      service.open = false; // no native handle was opened
      service.stop();
      AppStore.instance = store;
    });
  });

  /// The ark holds [spendable], all of it spendable.
  void holds(int spendable) {
    ark.spendable = spendable;
    ArkBtcService.instance.balance = {'spendable': '$spendable'};
  }

  test('what is over moves less its fee, so the ark rests at its level, not that fee below', () async {
    final service = ArkBtcService.instance;
    // The web wallet's live case (#530): 46 371 held, the resting level 18 650, the move's fee 7 601.
    // Moved whole, 27 721 left with 7 601 on top and the ark rested at 11 049.
    holds(46371);
    ark.fee = 7601;
    final over = BigInt.from(46371 - 18650);
    await service.holdTick(now: DateTime(2026), excess: over);
    expect(ark.priced, [over], reason: 'the fee of moving all that is over, as btcArk.quote(to, over)');
    expect(ark.sent, [BigInt.from(27721 - 7601)]);
    expect(ark.spendable, 18650, reason: 'the ark rests at its level');
    expect(service.moveRetryDelay, Duration.zero);
  });

  test('a fee of what is over or more moves nothing, prices no more, and is no refusal', () async {
    final service = ArkBtcService.instance;
    var now = DateTime(2026);
    holds(50000);
    ark
      ..fee = 7584
      ..refuse = true;
    // A refusal first: the retry waits two minutes (#218).
    await service.holdTick(now: now, excess: BigInt.from(19000));
    expect(service.moveRetryDelay, const Duration(minutes: 2));
    ark.refuse = false;
    // Then 3 000 over the level with a fee of 7 584: sent at min(over, max) it burned 7 584 to move
    // 3 000. Nothing moves, what the ark can pay is not even asked, and the wait is neither doubled
    // nor cleared.
    for (final over in [3000, 7584]) {
      now = now.add(const Duration(minutes: 2));
      ark.calls.clear();
      await service.holdTick(now: now, excess: BigInt.from(over));
      expect(ark.sent, isEmpty, reason: '$over over');
      expect(ark.calls, isNot(contains('crateApiArkBtcArkOffboardMax')), reason: '$over over');
      expect(ark.calls, isNot(contains('crateApiArkBtcArkSend')), reason: '$over over');
      expect(service.moveRetryDelay, const Duration(minutes: 2), reason: '$over over');
    }
    // One sat over the fee is still under the least the address takes: nothing, no refusal.
    now = now.add(const Duration(minutes: 2));
    await service.holdTick(now: now, excess: BigInt.from(7584 + 1));
    expect(ark.sent, isEmpty);
    expect(service.moveRetryDelay, const Duration(minutes: 2));
    // Worth its fee: it moves, less the fee, and the wait is cleared.
    now = now.add(const Duration(minutes: 2));
    await service.holdTick(now: now, excess: BigInt.from(19000));
    expect(ark.sent, [BigInt.from(19000 - 7584)]);
    expect(ark.spendable, 50000 - 19000);
    expect(service.moveRetryDelay, Duration.zero);
  });

  test('with most of the ark still arriving, the move is what is spendable less its fee', () async {
    final service = ArkBtcService.instance;
    // As the testnet met it: 11 649 sat spendable while a board arrived, the move's fee 7 584, and
    // 19 000 over the resting level. Over less the fee is 11 416, more than the ark can pay with the
    // fee on top: it moves the most it can, 4 065.
    ark
      ..spendable = 11649
      ..fee = 7584;
    service.balance = {'spendable': '11649', 'pending_board': '60000'};
    await service.holdTick(now: DateTime(2026), excess: BigInt.from(19000));
    expect(ark.sent, [BigInt.from(11649 - 7584)]);
    expect(ark.spendable, 0);
    expect(service.moveRetryDelay, Duration.zero);
    expect(ark.calls, containsAllInOrder(['crateApiArkBtcArkOffboardFee', 'crateApiArkBtcArkOffboardMax']));
  });

  test('spendable no more than the fee, or leaving under the address\'s least, moves nothing', () async {
    final service = ArkBtcService.instance;
    var now = DateTime(2026);
    ark.fee = 7584;
    // max = spendable - fee: 0, 0, then 293, under the 294 the address takes. No refusal.
    for (final spendable in [5000, 7584, 7584 + 293]) {
      holds(spendable);
      await service.holdTick(now: now, excess: BigInt.from(19000));
      expect(ark.sent, isEmpty, reason: '$spendable spendable');
      expect(service.moveRetryDelay, Duration.zero, reason: '$spendable spendable');
      now = now.add(const Duration(minutes: 2));
    }
    // 294 left once the fee is paid: the least the address takes, it moves.
    holds(7584 + 294);
    await service.holdTick(now: now, excess: BigInt.from(19000));
    expect(ark.sent, [BigInt.from(294)]);
    expect(service.moveRetryDelay, Duration.zero);
  });

  test('a fee that grows with the amount is that of what is over, so the ark never rests below its level', () async {
    final service = ArkBtcService.instance;
    // 300 sat and 1% of the amount: moving 20 000 costs 500, what then moves (19 500) costs 495.
    holds(100000);
    ark.feeOf = (a) => 300 + a ~/ 100;
    await service.holdTick(now: DateTime(2026), excess: BigInt.from(20000));
    expect(ark.priced, [BigInt.from(20000)]);
    expect(ark.sent, [BigInt.from(19500)]);
    // 80 000 is the resting level: the ark is at it, the 5 sat the smaller move saved above it.
    expect(ark.spendable, 80000 + 5);
  });

  test('with nothing spendable yet, nothing is priced or moved', () async {
    final service = ArkBtcService.instance;
    ark.fee = 7584;
    service.balance = {'spendable': '0', 'pending_board': '60000'};
    await service.holdTick(now: DateTime(2026), excess: BigInt.from(19000));
    expect(ark.calls, isEmpty);
    expect(service.moveRetryDelay, Duration.zero);
  });

  test('a move the ark refuses still waits 2, then 4 minutes', () async {
    final service = ArkBtcService.instance;
    var now = DateTime(2026);
    holds(50000);
    ark
      ..fee = 500
      ..refuse = true;
    await service.holdTick(now: now, excess: BigInt.from(19000));
    expect(service.moveRetryDelay, const Duration(minutes: 2));
    now = now.add(const Duration(minutes: 2));
    await service.holdTick(now: now, excess: BigInt.from(19000));
    expect(service.moveRetryDelay, const Duration(minutes: 4));
    expect(ark.sent, isEmpty);
  });

  test('a fee the core answers without a figure is a refusal, never a free move', () async {
    expect(() => ArkBtcService.moveFeeOf({'gross': '100'}), throwsFormatException);
    expect(ArkBtcService.moveFeeOf({'fee': '7584', 'gross': '26584', 'vtxos': 0}), BigInt.from(7584));
  });

  test('moveDownSats: over less its fee, at most what fits with the fee, nothing under the least', () {
    MoveRoom room(int max, {int min = 294}) =>
        (max: BigInt.from(max), fee: BigInt.from(7584), spendable: BigInt.from(max + 7584), min: BigInt.from(min));
    BigInt sats(int over, int fee, MoveRoom r) => ArkBtcService.moveDownSats(BigInt.from(over), BigInt.from(fee), r);
    // Over less the fee, when the ark can pay that.
    expect(sats(27721, 7601, room(1000000)), BigInt.from(20120));
    // At most what it can pay.
    expect(sats(19000, 7584, room(4065)), BigInt.from(4065));
    // The audit's case: 3 000 over, a fee of 7 584: nothing, never 3 000 for 7 584.
    expect(sats(3000, 7584, room(4065)), BigInt.zero);
    expect(sats(7584, 7584, room(4065)), BigInt.zero);
    // Under the least the address takes, whichever bound left it there.
    expect(sats(7584 + 293, 7584, room(100000)), BigInt.zero);
    expect(sats(7584 + 294, 7584, room(100000)), BigInt.from(294));
    expect(sats(19000, 7584, room(0)), BigInt.zero);
    expect(sats(19000, 7584, room(293)), BigInt.zero);
    expect(sats(19000, 7584, room(294)), BigInt.from(294));
    expect(sats(0, 0, room(4065)), BigInt.zero);
    // The same as the web wallet's moveOutSats, the dust floor besides.
    expect(sats(19000, 7584, room(4065)), moveOutSats(BigInt.from(19000), BigInt.from(7584), BigInt.from(4065)));
    final read = ArkBtcService.moveRoomOf({'max': '4065', 'fee': '7584', 'spendable': '11649', 'reach': '11649', 'min': '294'});
    expect(read, (max: BigInt.from(4065), fee: BigInt.from(7584), spendable: BigInt.from(11649), min: BigInt.from(294)));
    expect(ArkBtcService.moveRoomOf({}).max, BigInt.zero);
  });
}
