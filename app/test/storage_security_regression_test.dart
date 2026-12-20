import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:ambra/src/data/app_store.dart';
import 'package:ambra/src/data/leaf_service.dart';
import 'package:ambra/src/data/restricted_transfer_check.dart';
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
        for (final _ in RegExp(r'\bFlutterSecureStorage\s*\(').allMatches(
          f.readAsStringSync().replaceAll(
            RegExp(r'/\*.*?\*/|//[^\n]*', dotAll: true),
            '',
          ),
        ))
          f.path,
    ];
    expect(calls, ['lib/src/data/app_store.dart']);
    expect(
      PluginAppStore.storage.aOptions.toMap()['encryptedSharedPreferences'],
      'true',
    );
  });
  test(
    'PluginAppStore passes unified encrypted options when reading/writing settings and swap records',
    () async {
      final plugin = RecordingStore();
      final store = PluginAppStore(plugin: plugin);
      for (final key in ['ambra.node.origin', 'ambra.xchain.active']) {
        await store.write(key, 'value');
        expect(await store.read(key), 'value');
      }
      expect(plugin.calls, greaterThanOrEqualTo(4));
    },
  );
  for (final scenario in [
    'present',
    'phrase throws',
    'marker throws',
    'absent',
  ]) {
    test('Android background pass: $scenario', () async {
      var phraseReads = 0;
      final result = await leafBackgroundPass(
        const MethodChannel('test'),
        isAndroid: true,
        readPhrase: () async {
          phraseReads++;
          if (scenario == 'phrase throws') {
            throw StateError('storage unavailable');
          }
          return null;
        },
        readNames: () async => [],
        hasWalletMarker: () async {
          if (scenario == 'marker throws') {
            throw StateError('marker unavailable');
          }
          return scenario != 'absent';
        },
      );
      expect(phraseReads, 1);
      expect(result['ok'], scenario == 'absent');
      expect(result['wake_in'], scenario == 'absent' ? null : 3600);
      if (scenario == 'absent') expect(result['summary'], 'no wallet');
    });
  }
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
  for (final mismatch in [false, true]) {
    test('two explicit assets with separate fee: mismatch=$mismatch', () {
      final base = effects();
      final multi = EnclaveSpendEffects(
        txid: base.txid,
        inputs: [
          ...base.inputs,
          EnclaveDecodedInput(
            index: 1,
            txid: 'fee',
            vout: 0,
            asset: 'fee',
            value: BigInt.from(5),
            mine: true,
          ),
        ],
        outputs: [
          ...base.outputs,
          EnclaveDecodedOutput(
            index: 1,
            asset: 'fee',
            value: BigInt.from(mismatch ? 3 : 4),
            script: 'change',
            isFee: false,
            mine: true,
          ),
          EnclaveDecodedOutput(
            index: 2,
            asset: 'fee',
            value: BigInt.one,
            script: '',
            isFee: true,
            mine: false,
          ),
        ],
        myInputsSpent: Uint32List.fromList([0, 1]),
        anyConfidential: false,
      );
      if (mismatch) {
        expect(() => verifyRestrictedEffects(multi), throwsStateError);
      } else {
        verifyRestrictedEffects(multi);
      }
    });
  }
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

class RecordingStore extends FlutterSecureStorage {
  final values = <String, String>{};
  int calls = 0;
  void check(AndroidOptions? android, IOSOptions? ios) {
    calls++;
    expect(
      android?.toMap(),
      const AndroidOptions(encryptedSharedPreferences: true).toMap(),
    );
    expect(
      ios?.toMap(),
      const IOSOptions(
        accessibility: KeychainAccessibility.first_unlock_this_device,
      ).toMap(),
    );
  }

  @override
  Future<String?> read({
    required String key,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    check(aOptions, iOptions);
    return values[key];
  }

  @override
  Future<void> write({
    required String key,
    required String? value,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    check(aOptions, iOptions);
    if (value != null) values[key] = value;
  }
}
