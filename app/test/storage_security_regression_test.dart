import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:ambra/src/data/app_store.dart';
import 'package:ambra/src/data/leaf_service.dart';
import 'package:ambra/src/data/restricted_transfer_check.dart';
import 'package:ambra/src/data/secret_import/secret_start.dart';
import 'package:ambra/src/rust/api.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    AppStore.instance = PluginAppStore();
  });
  test('only unified configured constructor exists', () {
    final files = Directory('lib')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'));
    final calls = [
      for (final f in files)
        for (final _ in RegExp(
          r'FlutterSecureStorage\s*\(',
        ).allMatches(f.readAsStringSync()))
          f.path,
    ];
    expect(calls, ['lib/src/data/app_store.dart']);
    expect(
      PluginAppStore.storage.aOptions.toMap()['encryptedSharedPreferences'],
      'true',
    );
  });
  test('settings and swap records persist across store reopening', () async {
    final values = {
      'ambra.node.origin': 'node',
      'ambra.xchain.active': '[{"state":"pending"}]',
      'ambra.mnemonic': 'phrase',
    };
    for (final e in values.entries) {
      await AppStore.instance.write(e.key, e.value);
    }
    AppStore.instance = PluginAppStore();
    for (final e in values.entries) {
      expect(await AppStore.instance.read(e.key), e.value);
    }
  });
  test('no wallet stops scheduling', () async {
    expect(await leafBackgroundPass(const MethodChannel('test')), {
      'ok': true,
      'wake_in': null,
      'summary': 'no wallet',
    });
  });
  test('wallet marker keeps retries alive', () async {
    await WalletMarker.set();
    expect(
      (await leafBackgroundPass(const MethodChannel('test')))['ok'],
      false,
    );
  });
  EnclaveSpendEffects effects({bool hidden = false, int amount = 10}) =>
      EnclaveSpendEffects(
        txid: 'tx',
        inputs: [
          EnclaveDecodedInput(
            index: 0,
            txid: 'prev',
            vout: 0,
            asset: 'a',
            value: BigInt.from(10),
            mine: true,
          ),
        ],
        outputs: [
          EnclaveDecodedOutput(
            index: 0,
            asset: hidden ? null : 'a',
            value: BigInt.from(amount),
            script: 'script',
            isFee: false,
            mine: false,
          ),
        ],
        myInputsSpent: Uint32List.fromList([0]),
        anyConfidential: false,
      );
  test('confidential refused', () {
    expect(
      () => verifyRestrictedEffects(effects(hidden: true)),
      throwsStateError,
    );
  });
  test('explicit allowed', () {
    verifyRestrictedEffects(effects());
  });
  test('imbalance refused', () {
    expect(() => verifyRestrictedEffects(effects(amount: 9)), throwsStateError);
  });
}
