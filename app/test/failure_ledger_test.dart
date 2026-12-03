// What earns the storage way out: failures in two different boots of this install, by Android's boot
// count. A history restored from another install, one from a later boot, a mark taken from the clock,
// and a phone that gives no boot count never earn it.
import 'package:ambra/src/data/secure_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _key = 'ambra.storage.failures.store';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  String? now;
  setUp(() => FailureLedger.bootMarker = () async => now);

  Future<bool> afterHistory(List<String> history, String? at) async {
    SharedPreferences.setMockInitialValues({_key: history});
    now = at;
    return FailureLedger.failed('store');
  }

  test('one boot: two starts do not earn it; the next boot does', () async {
    expect(await afterHistory([], 'i100:b7'), isFalse);
    expect(await FailureLedger.failed('store'), isFalse, reason: 'closing and reopening is not a restart');
    now = 'i100:b8';
    expect(await FailureLedger.failed('store'), isTrue);
    expect(await FailureLedger.earned('store'), isTrue);
  });

  test('a history restored from another install never earns it', () async {
    expect(await afterHistory(['i999:b3'], 'i100:b8'), isFalse);
  });

  test('a history from a later boot than this one never counts', () async {
    expect(await afterHistory(['i100:b9'], 'i100:b8'), isFalse);
  });

  test('marks taken from the clock, or a boot id, never earn it', () async {
    expect(await afterHistory(['boot@1700000000', 'boot@1700000500'], 'i100:b8'), isFalse);
    expect(await afterHistory(['2f7e…-boot-id', 'another-boot-id'], 'i100:b8'), isFalse);
  });

  test('no boot count from Android: the way out is never offered', () async {
    expect(await afterHistory(['i100:b6', 'i100:b7'], null), isFalse);
  });

  test('the mark comes from Android: boot count and install time, both required', () async {
    FailureLedger.bootMarker = FailureLedger.androidBootMarker;
    const channel = MethodChannel('ambra/boot');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final (reply, mark) in [
      ({'bootCount': 8, 'firstInstall': 100}, 'i100:b8'),
      ({'bootCount': 0, 'firstInstall': 100}, null),
      ({'bootCount': 8, 'firstInstall': 0}, null),
    ]) {
      messenger.setMockMethodCallHandler(channel, (c) async => c.method == 'mark' ? reply : null);
      expect(await FailureLedger.bootMarker(), mark, reason: '$reply');
    }
    messenger.setMockMethodCallHandler(channel, null);
    expect(await FailureLedger.bootMarker(), isNull, reason: 'no such channel (the background engine)');
  });
}
