import 'package:ambra/src/data/move_backoff.dart';
import 'package:ambra/src/data/ark_btc_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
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
      await service.holdTick(now: now, excess: BigInt.one, moveOut: refuse);
      final count = calls;
      expect(service.moveRetryDelay, Duration(minutes: minutes));
      await service.holdTick(force: true, now: now.add(Duration(minutes: minutes) - const Duration(milliseconds: 1)),
          excess: BigInt.one, moveOut: refuse);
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
    Future<void> fail() => service.holdTick(now: now, excess: BigInt.one, moveOut: refuse);
    await fail();
    expect(service.moveRetryDelay, const Duration(minutes: 2));
    now = now.add(const Duration(minutes: 2));
    await service.holdTick(now: now, excess: BigInt.one, moveOut: (_) async {});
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
