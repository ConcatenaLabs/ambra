import 'dart:async';
import 'package:ambra/src/data/move_backoff.dart';
import 'package:ambra/src/data/ark_btc_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // What the ark can pay: everything spendable, for no fee (the move's sizing is ark_move_fee_test.dart's).
  // Each move below is priced with no fee too (`overFee`).
  final room = (max: BigInt.from(100), fee: BigInt.zero, spendable: BigInt.from(100), min: BigInt.one);

  setUp(() {
    final service = ArkBtcService.instance;
    final boards = service.boardsMade;
    addTearDown(() {
      service.open = false;
      service.stop();
      service.boardsMade = boards;
    });
  });

  test('busy skip leaves retry untouched and stop isolates an in-flight refusal', () async {
    final service = ArkBtcService.instance;
    service.open = true;
    service.balance = {'spendable': '100'};
    final pending = Completer<void>();
    final moving = service.holdTick(excess: BigInt.one, overFee: BigInt.zero, room: room, moveOut: (_) => pending.future);
    await service.holdTick(excess: BigInt.zero, moveOut: (_) async => fail('busy move ran'));
    expect(service.moveRetryDelay, Duration.zero);
    service.open = false;
    service.stop();
    pending.completeError(StateError('refused after stop'));
    await moving;
    expect(service.moveRetryDelay, Duration.zero);
  });

  test('busy skip preserves an existing backoff', () async {
    final service = ArkBtcService.instance;
    service.open = true;
    service.balance = {'spendable': '100'};
    final now = DateTime(2026);
    await service.holdTick(now: now, excess: BigInt.one, overFee: BigInt.zero, room: room,
        moveOut: (_) async => throw StateError('refused'));
    final pending = Completer<void>();
    final moving = service.holdTick(now: now.add(const Duration(minutes: 2)),
        excess: BigInt.one, overFee: BigInt.zero, room: room, moveOut: (_) => pending.future);
    await service.holdTick(now: now.add(const Duration(minutes: 2)),
        excess: BigInt.zero, moveOut: (_) async => fail('busy move ran'));
    expect(service.moveRetryDelay, const Duration(minutes: 2));
    pending.completeError(StateError('refused again'));
    await moving;
    expect(service.moveRetryDelay, const Duration(minutes: 4));
  });

  test('holdTick enforces every retry delay even when forced', () async {
    final service = ArkBtcService.instance;
    service.open = true;
    service.balance = {'spendable': '100'};
    var now = DateTime(2026);
    var calls = 0;
    Future<void> refuse(BigInt _) async {
      calls++;
      throw StateError('refused');
    }
    for (final minutes in [2, 4, 8, 16, 32, 60, 60]) {
      await service.holdTick(now: now, excess: BigInt.one, overFee: BigInt.zero, room: room, moveOut: refuse);
      final count = calls;
      expect(service.moveRetryDelay, Duration(minutes: minutes));
      await service.holdTick(force: true, now: now.add(Duration(minutes: minutes) - const Duration(milliseconds: 1)),
          excess: BigInt.one, overFee: BigInt.zero, room: room, moveOut: refuse);
      expect(calls, count);
      now = now.add(Duration(minutes: minutes));
    }
    expect(calls, 7);
    service.open = false;
    service.stop();
  });

  test('holdTick resets on success, back in band, and stop', () async {
    final service = ArkBtcService.instance;
    service.open = true;
    service.balance = {'spendable': '100'};
    var now = DateTime(2026);
    Future<void> refuse(BigInt _) async => throw StateError('refused');
    Future<void> fail() => service.holdTick(now: now, excess: BigInt.one, overFee: BigInt.zero, room: room, moveOut: refuse);
    await fail();
    expect(service.moveRetryDelay, const Duration(minutes: 2));
    now = now.add(const Duration(minutes: 2));
    await service.holdTick(now: now, excess: BigInt.one, overFee: BigInt.zero, room: room, moveOut: (_) async {});
    expect(service.moveRetryDelay, Duration.zero);
    now = now.add(const Duration(minutes: 2));
    await fail();
    await service.holdTick(now: now, excess: BigInt.zero);
    expect(service.moveRetryDelay, Duration.zero);
    await fail();
    service.open = false; // no native handle was opened
    service.stop();
    expect(service.moveRetryDelay, Duration.zero);
  });

  test('refusals wait 2, 4, 8, 16, 32, then at most 60 minutes', () {
    final retry = MoveBackoff();
    var now = DateTime(2026);
    for (final minutes in [2, 4, 8, 16, 32, 60, 60, 60]) {
      retry.failed(now);
      expect(retry.delay, Duration(minutes: minutes));
      expect(retry.ready(now.add(Duration(minutes: minutes) - const Duration(milliseconds: 1))), isFalse);
      now = now.add(Duration(minutes: minutes));
      expect(retry.ready(now), isTrue);
    }
    retry.reset();
    expect(retry.delay, Duration.zero);
    expect(retry.ready(now), isTrue);
    retry.failed(now);
    expect(retry.delay, const Duration(minutes: 2));
    expect(retry.ready(now.subtract(const Duration(seconds: 1))), isTrue);
  });
}
