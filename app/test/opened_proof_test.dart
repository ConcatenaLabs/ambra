// What each start offers, and when a restore may be written. Only the encrypted store proves it opened
// (its check value reads back): a value that reads, or a read that is refused, proves nothing, because
// a store that did not open falls back to the plugin's plain mode, whose stale values can read with
// their own key or fail to.
import 'package:ambra/src/data/secure_store.dart';
import 'package:ambra/src/data/stored_registry.dart';
import 'package:ambra/src/data/trade_slots.dart';
import 'package:ambra/src/data/wallet_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/android_fss_sim.dart';
import 'support/test_wallet.dart';

const _other = 'legal winner thank year wave sausage worth useful legal winner thank yellow';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AndroidFssSim sim;
  var boot = 'i1:b1';
  final repo = WalletRepository.instance;

  setUp(() {
    sim = AndroidFssSim()..install();
    TradeListStore.mirror = MemMirror();
    TradeListStore.kept = MemMirror();
    boot = 'i1:b1';
    FailureLedger.bootMarker = () async => boot;
    StoreFile.path = () async => null; // no file to read: the check value is the proof
    SecureSession.reset();
  });

  /// One start, as `main` runs it.
  Future<void> start({bool fail = false}) async {
    SecureSession.reset();
    sim.restartEngine(fail: fail);
    await repo.load();
  }

  /// What the start offers: the wallet, Create, Restore, or Set up again (after a second boot), and
  /// whether anything may be written.
  String offers() => repo.hasWallet
      ? 'the wallet'
      : !repo.storageUnavailable
          ? 'Create'
          : repo.phraseUnreadable
              ? 'Restore'
              : repo.canSetUpAgain
                  ? 'Set up again'
                  : 'restart';

  test('the store does not open: restart, then Set up again at another boot; nothing is written', () async {
    SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true, kOneModeUpgradedKey.name: true});
    sim.enc[kMnemonicKey.name] = kTestPhrase;
    sim.enc[kOneModeCheckKey.name] = kOneModeCheckValue;
    await start(fail: true);
    expect(offers(), 'restart');
    expect(SecureSession.canWrite, isFalse);
    boot = 'i1:b2';
    await start(fail: true);
    expect(offers(), 'Set up again');
    await expectLater(repo.persistNewWallet(_other), throwsA(isA<SecureStoreUnavailable>()));
    expect(sim.plain, isEmpty);
  });

  test('the store opens and only the phrase cannot be read: Restore, written over the phrase', () async {
    SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true, kOneModeUpgradedKey.name: true});
    sim.enc[kMnemonicKey.name] = kTestPhrase;
    sim.enc[kOneModeCheckKey.name] = kOneModeCheckValue;
    sim.refuse.add(kMnemonicKey.name);
    await start();
    expect(offers(), 'Restore');
    expect(SecureSession.openedProven, isTrue);
    expect(SecureSession.canWrite, isTrue);
    await repo.persistNewWallet(_other);
    expect(sim.enc[kMnemonicKey.name], _other);
    expect(sim.plain, isEmpty);
  });

  test('the store opens and holds nothing: Create', () async {
    SharedPreferences.setMockInitialValues({});
    await start();
    expect(offers(), 'Create');
    expect(SecureSession.canWrite, isTrue);
  });

  test('a stale plain value reads beside a closed encrypted store: no Restore, nothing written', () async {
    // The encrypted store does not open; the plugin falls back to its plain mode, where an earlier
    // version's phrase cannot be read and its reference currency reads with the legacy key.
    SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true});
    sim.enc[kMnemonicKey.name] = kTestPhrase;
    sim.plain[kMnemonicKey.name] = 'a stale plain phrase';
    sim.plain[kRefCurrencyKey.name] = 'EUR';
    sim.refuse.add(kMnemonicKey.name);
    await start(fail: true);
    expect(SecureSession.state, SecureState.refused);
    expect(await kSecureStorage.read(key: kRefCurrencyKey), 'EUR', reason: 'the stale value does read');
    expect(repo.phraseUnreadable, isFalse);
    expect(SecureSession.openedProven, isFalse);
    expect(SecureSession.canWrite, isFalse);
    expect(offers(), 'restart');
    boot = 'i1:b2';
    await start(fail: true);
    expect(offers(), 'Set up again');
    await expectLater(repo.persistNewWallet(_other), throwsA(isA<SecureStoreUnavailable>()));
    expect(sim.plain[kMnemonicKey.name], 'a stale plain phrase', reason: 'no phrase written into the plain store');
    expect(sim.log.where((l) => l.startsWith('write plain')), isEmpty);
    expect(sim.enc[kMnemonicKey.name], kTestPhrase);
  });

  test('a stale plain value beside an open encrypted store: the wallet opens; this session writes nothing plain',
      () async {
    SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true, kOneModeUpgradedKey.name: true});
    sim.enc[kMnemonicKey.name] = kTestPhrase;
    sim.enc[kOneModeCheckKey.name] = kOneModeCheckValue;
    sim.enc[kRefCurrencyKey.name] = 'USD';
    sim.plain[kRefCurrencyKey.name] = 'EUR';
    await start();
    expect(offers(), 'the wallet');
    expect(SecureSession.openedProven, isTrue);
    await repo.setLockEnabled(true);
    expect(sim.log.where((l) => l.startsWith('write plain')), isEmpty);
  });
}
