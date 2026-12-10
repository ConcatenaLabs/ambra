// What each start offers, and when anything may be written. A value read back proves the encrypted
// store open exactly when the plugin's plain store holds no entry under its key: the plugin answers a
// read from its encrypted store or, where that did not open, from its plain store, and there only
// under a key with a plain entry. The plain entries' names are in the plugin's file. A value whose key
// has a plain entry proves nothing; once a read has proved the store open, every read before it was
// answered by the encrypted store too, as the plugin never goes back from its plain store.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ambra/src/data/price_service.dart';
import 'package:ambra/src/data/secure_store.dart';
import 'package:ambra/src/data/stored_registry.dart';
import 'package:ambra/src/data/subswap_service.dart';
import 'package:ambra/src/data/trade_slots.dart';
import 'package:ambra/src/data/wallet_repository.dart';
import 'package:ambra/src/rust/api/signer.dart' show LnNodeKeys;
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/android_fss_sim.dart';
import 'support/test_wallet.dart';

const _other = 'legal winner thank year wave sausage worth useful legal winner thank yellow';

String _key(String kind, String m) => '02${sha256.convert(utf8.encode('$kind:${m.trim()}'))}';

/// The core's derivations, with real shapes: each key is sha256 of its kind and the phrase.
class _Keys implements RustLibApi {
  @override
  dynamic noSuchMethod(Invocation i) {
    final n = i.memberName.toString();
    final m = '${i.namedArguments[#mnemonic]}';
    if (n.contains('XchainSeqClaimPubkey')) return Future.value(_key('seq', m));
    if (n.contains('XchainBtcRefundPubkey')) return Future.value(_key('btcRefund', m));
    if (n.contains('XchainBtcClaimPubkey')) return Future.value(_key('btcClaim', m));
    if (n.contains('SeqlnDeriveNode') || n.contains('SeqlnDeriveAsset')) {
      return LnNodeKeys(
          transportPrivkey: Uint8List.fromList(sha256.convert(utf8.encode('node:${i.namedArguments[#node]}:${m.trim()}')).bytes),
          signingSeed: 'x');
    }
    if (n.contains('DevicePubkey')) return '03${sha256.convert(i.namedArguments[#staticPrivkey] as List<int>)}';
    throw UnimplementedError(n);
  }
}

/// The plugin's file at a start: as the plugin left it, the same with a plain entry the plugin has
/// already moved still on disk, missing, or cut off mid-write with no copy kept aside; or an empty
/// main file beside its backup copy, which holds the store as the plugin left it, or is cut off too.
enum _File { asLeft, lagging, missing, cut, emptyBesideBackup, emptyBesideCutBackup }

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.initMock(api: _Keys()));
  late AndroidFssSim sim;
  late Directory dir;
  var boot = 'i1:b1';
  var file = _File.asLeft;
  final repo = WalletRepository.instance;

  setUp(() {
    sim = AndroidFssSim()..install();
    TradeListStore.mirror = MemMirror();
    TradeListStore.kept = MemMirror();
    boot = 'i1:b1';
    file = _File.asLeft;
    FailureLedger.bootMarker = () async => boot;
    WalletRepository.exitApp = () {};
    dir = Directory.systemTemp.createTempSync('opened-proof-');
    final made = dir;
    addTearDown(() => made.deleteSync(recursive: true));
    WalletRepository.supportDir = () async => made.path;
    StoreFile.settle = Duration.zero;
    StoreFile.landingWait = const Duration(milliseconds: 300);
    StoreFile.landingPoll = const Duration(milliseconds: 10);
    StoreFile.path = () async {
      final f = File('${made.path}/FlutterSecureStorage.xml');
      switch (file) {
        case _File.asLeft:
          f.writeAsStringSync(sim.toXml());
        case _File.lagging:
          f.writeAsStringSync(sim.toXml().replaceFirst('</map>',
              '    <string name="${StoreFile.keyPrefix}_${kMnemonicKey.name}">v</string>\n</map>'));
        case _File.missing:
          if (f.existsSync()) f.deleteSync();
        case _File.cut:
          f.writeAsStringSync('<map><string name="half');
        case _File.emptyBesideBackup:
          f.writeAsStringSync('<map/>');
          File('${f.path}.bak').writeAsStringSync(sim.toXml());
        case _File.emptyBesideCutBackup:
          f.writeAsStringSync('<map/>');
          File('${f.path}.bak').writeAsStringSync('<map><string name="half');
      }
      return f.path;
    };
    SecureSession.reset();
  });

  /// One start, as `main` runs it.
  Future<void> start({bool fail = false}) async {
    SecureSession.reset();
    sim.restartEngine(fail: fail);
    await repo.load();
    try {
      await UnreadableLists.checkAtStart();
      await oneModeUpgrade();
      await stampOwners();
    } catch (_) {
      SecureSession.upgradeFailed = true;
    }
  }

  /// What the start offers: the wallet, Create, Restore, Set up again (after a second boot), or restart.
  String offers() => repo.hasWallet
      ? 'the wallet'
      : !repo.storageUnavailable
          ? (repo.walletWasHere ? 'Restore, then Create' : 'Create')
          : repo.phraseUnreadable
              ? 'Restore'
              : repo.canSetUpAgain
                  ? 'Set up again'
                  : 'restart';

  Iterable<String> plainWrites() => sim.log.where((l) => l.startsWith('write plain'));

  Future<String> newTrade() async {
    try {
      await SubswapStore.save(SubswapRecord.fromJson({'id': 'new1', 'buy': true, 'state': 'starting'}));
      return 'saved';
    } catch (_) {
      return 'refused';
    }
  }

  /// An earlier version's swap in progress: in its list and the list's file copy, not yet stamped.
  void earlierSwap() {
    final r = jsonEncode([
      {'id': 'sub1', 'buy': true, 'state': 'claiming', 'hashHex': 'ab' * 32,
        'legRedeem': '21${_key('seq', kTestPhrase)}ac', 'seqLocktime': 999999},
    ]);
    sim.enc[kSubswapsKey.name] = r;
    (TradeListStore.mirror as MemMirror).files[kSubswapsKey.name] = r;
  }

  test('1. store closed, nothing readable: restart, then Set up again at another boot; nothing written', () async {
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

  test('2. store closed, a stale plain value reads: restart, then Set up again; no Restore, nothing written',
      () async {
    // The plugin falls back to its plain store, where an earlier version's phrase cannot be read and its
    // reference currency reads with the legacy key: a value under a key with a plain entry.
    SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true});
    sim.enc[kMnemonicKey.name] = kTestPhrase;
    sim.plain[kMnemonicKey.name] = 'a stale plain phrase';
    sim.plain[kRefCurrencyKey.name] = 'EUR';
    sim.refuse.add(kMnemonicKey.name);
    await start(fail: true);
    expect(await kSecureStorage.read(key: kRefCurrencyKey), 'EUR', reason: 'the stale value does read');
    expect(SecureSession.openedProven, isFalse);
    expect(SecureSession.canWrite, isFalse);
    expect(offers(), 'restart');
    boot = 'i1:b2';
    await start(fail: true);
    expect(offers(), 'Set up again');
    await expectLater(repo.persistNewWallet(_other), throwsA(isA<SecureStoreUnavailable>()));
    expect(sim.plain[kMnemonicKey.name], 'a stale plain phrase', reason: 'no phrase written into the plain store');
    expect(plainWrites(), isEmpty);
    expect(sim.enc[kMnemonicKey.name], kTestPhrase);
  });

  test('3. store closed, a stale plain PHRASE reads: not a wallet, not healthy; nothing written in plain', () async {
    SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true});
    sim.enc[kMnemonicKey.name] = kTestPhrase;
    earlierSwap();
    sim.plain[kMnemonicKey.name] = kTestPhrase; // written by an earlier version's session in the plain store
    await start(fail: true);
    expect(SecureSession.state, isNot(SecureState.healthy));
    expect(repo.hasWallet, isFalse);
    expect(SecureSession.walletFp, isNull);
    expect(offers(), 'restart');
    expect(SecureSession.canWrite, isFalse);
    expect(await newTrade(), 'refused');
    await expectLater(repo.persistNewWallet(_other), throwsA(isA<SecureStoreUnavailable>()));
    expect(plainWrites(), isEmpty);
    expect(sim.plain.keys, [kMnemonicKey.name]);
  });

  test('4. store open, the phrase reads, the lock value refused, no check value: the upgrade runs, writes work, '
      'the earlier swap is driven', () async {
    SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true});
    sim.enc[kMnemonicKey.name] = kTestPhrase;
    sim.enc[kLockEnabledKey.name] = '0';
    sim.refuse.add(kLockEnabledKey.name);
    earlierSwap();
    sim.enc[kSitesKeys.of(kTestWalletFp).name] = '[{"pairing":1}]';
    await start();
    expect(offers(), 'the wallet');
    // The plugin cannot list its keys while the lock value is refused: the open wallet's pairings are
    // still marked as holding something.
    expect(await SecureMarkers.says(kSitesKeys.of(kTestWalletFp).name), isTrue);
    expect(SecureSession.openedProven, isTrue);
    expect(SecureSession.state, SecureState.refused);
    expect(SecureSession.canWrite, isTrue);
    expect(sim.enc[kOneModeCheckKey.name], kOneModeCheckValue, reason: 'the upgrade ran to its last write');
    expect([for (final r in await SubswapStore.loadAll()) r.id], ['sub1']);
    expect(SecureSession.mayResume(byPerson: true), isTrue, reason: 'the person can resume it');
    final sub = (await SubswapStore.loadAll()).single;
    await SubswapStore.save(sub);
    expect(await newTrade(), 'saved');
    expect(sim.enc[kSubswapsKey.name], contains('new1'));
    expect(plainWrites(), isEmpty);
    // The next start finds its check value: the upgrade is done.
    await start();
    expect((await SharedPreferences.getInstance()).getBool(kOneModeUpgradedKey.name), isTrue);
  });

  test('5. store open, the phrase refused, a record reads: Restore, records kept where they are, never Set up '
      'again', () async {
    SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true});
    sim.enc[kMnemonicKey.name] = kTestPhrase;
    sim.refuse.add(kMnemonicKey.name);
    earlierSwap();
    final kept = sim.enc[kSubswapsKey.name];
    for (var n = 1; n <= 3; n++) {
      if (n == 3) boot = 'i1:b2';
      await start();
      expect(offers(), 'Restore', reason: 'start $n');
      expect(repo.canSetUpAgain, isFalse, reason: 'start $n');
      expect(SecureSession.canWrite, isTrue, reason: 'start $n');
      expect(sim.enc[kSubswapsKey.name], kept, reason: 'start $n: where it is');
    }
    expect(sim.log.where((l) => l.startsWith('write') || l.startsWith('delete')), isEmpty,
        reason: 'the screen says Ambra changes nothing');
    await repo.persistNewWallet(kTestPhrase);
    expect(sim.enc[kMnemonicKey.name], kTestPhrase, reason: 'written over the refused phrase');
    expect(sim.plain, isEmpty);
    await start();
    expect(offers(), 'the wallet');
    expect([for (final r in await SubswapStore.loadAll()) r.id], ['sub1']);
  });

  test('6. store open, the phrase refused, nothing else reads: restart, then Set up again; nothing to prove '
      'the store open, so nothing written', () async {
    SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true});
    sim.enc[kMnemonicKey.name] = kTestPhrase;
    sim.refuse.add(kMnemonicKey.name);
    await start();
    expect(SecureSession.openedProven, isFalse);
    expect(offers(), 'restart');
    boot = 'i1:b2';
    await start();
    expect(offers(), 'Set up again');
    await expectLater(repo.persistNewWallet(_other), throwsA(isA<SecureStoreUnavailable>()));
    expect(sim.enc[kMnemonicKey.name], kTestPhrase);
  });

  test('7. store open, nothing kept: Create, and it can be written', () async {
    SharedPreferences.setMockInitialValues({});
    await start();
    expect(offers(), 'Create');
    expect(SecureSession.canWrite, isTrue);
    await repo.persistNewWallet(kTestPhrase);
    expect(sim.enc[kMnemonicKey.name], kTestPhrase);
    expect(sim.plain, isEmpty);
  });

  test('8. store open, a stale plain value beside encrypted ones: the wallet; nothing written in plain', () async {
    SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true, kOneModeUpgradedKey.name: true});
    sim.enc[kMnemonicKey.name] = kTestPhrase;
    sim.enc[kOneModeCheckKey.name] = kOneModeCheckValue;
    sim.enc[kRefCurrencyKey.name] = 'USD';
    sim.plain[kRefCurrencyKey.name] = 'EUR';
    await start();
    expect(offers(), 'the wallet');
    expect(SecureSession.openedProven, isTrue);
    await repo.setLockEnabled(true);
    expect(await newTrade(), 'saved');
    expect(plainWrites(), isEmpty);
  });

  test('9. store open, the phrase\'s plain entry still on disk and the check value reads: the wallet', () async {
    // The plugin moved the plain phrase into the encrypted store, and the file has not caught up. The
    // check value, with no plain entry, proves every read before it came from the encrypted store.
    SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true, kOneModeUpgradedKey.name: true});
    sim.enc[kMnemonicKey.name] = kTestPhrase;
    sim.enc[kOneModeCheckKey.name] = kOneModeCheckValue;
    file = _File.lagging;
    await start();
    expect(offers(), 'the wallet');
    expect(SecureSession.canWrite, isTrue);
    // Without the check value, the phrase's plain entry leaves nothing to prove the store open.
    sim.enc.remove(kOneModeCheckKey.name);
    SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true});
    await start();
    expect(offers(), 'restart');
    expect(SecureSession.canWrite, isFalse);
  });

  test('10. the plugin\'s file cannot be read: no value proves the store open; nothing written', () async {
    SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true, kOneModeUpgradedKey.name: true});
    sim.enc[kMnemonicKey.name] = kTestPhrase;
    sim.enc[kOneModeCheckKey.name] = kOneModeCheckValue;
    file = _File.missing;
    await start();
    expect(offers(), 'restart');
    expect(SecureSession.canWrite, isFalse);
    expect(await newTrade(), 'refused');
    // And with nothing outside the store to say a wallet is here: still nothing written.
    SharedPreferences.setMockInitialValues({});
    await start();
    expect(offers(), 'restart');
    expect(SecureSession.canWrite, isFalse);
    expect(sim.log.where((l) => l.startsWith('write')), isEmpty);
  });

  test('11. the phrase\'s plain entry still on disk, the check value reads, an unrelated value refused: the '
      'wallet; the price service\'s refused read then pauses automatic resumes', () async {
    // The check value is the first value with no plain entry: it proves the store open, so the plugin is
    // not asked to list its keys, and the refused value stays unread at this start.
    SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true, kOneModeUpgradedKey.name: true});
    sim.enc[kMnemonicKey.name] = kTestPhrase;
    sim.enc[kOneModeCheckKey.name] = kOneModeCheckValue;
    sim.enc[kRefCurrencyKey.name] = 'USD';
    sim.refuse.add(kRefCurrencyKey.name);
    file = _File.lagging;
    await start();
    expect(offers(), 'the wallet');
    expect(SecureSession.state, SecureState.healthy, reason: 'the start alone');
    // The start goes on to load the reference currency, which is the refused value.
    await PriceService.instance.load();
    expect(SecureSession.state, SecureState.refused);
    expect(SecureSession.degraded, isTrue, reason: 'automatic resumes are off in this session');
    expect(SecureSession.canWrite, isTrue, reason: 'the person\'s own actions still write');
  });

  // A start with no file there never counts toward Set up again, which would have nothing to move.
  for (final f in [_File.missing]) {
    for (final values in [true, false]) {
    test('12. the plugin\'s file missing, '
        '${values ? 'values read' : 'nothing reads (the store closed)'}: restart at every start, never Set up '
        'again; nothing written', () async {
      SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true});
      sim.enc[kMnemonicKey.name] = kTestPhrase;
      sim.enc[kOneModeCheckKey.name] = kOneModeCheckValue;
      file = f;
      for (var n = 1; n <= 3; n++) {
        boot = 'i1:b$n'; // a phone restart before every start
        await start(fail: !values);
        expect(offers(), 'restart', reason: 'start $n');
        expect(repo.canSetUpAgain, isFalse, reason: 'start $n');
        expect(repo.storageUnchecked, isTrue, reason: 'start $n');
        expect(SecureSession.canWrite, isFalse, reason: 'start $n');
      }
      expect(sim.log.where((l) => l.startsWith('write') || l.startsWith('delete')), isEmpty);
      expect(sim.plain, isEmpty);
    });
    }
  }

  for (final f in [_File.emptyBesideBackup, _File.emptyBesideCutBackup]) {
    test('13. the store closed, an empty main file beside its backup ${f == _File.emptyBesideBackup ? 'holding the '
        'encrypted phrase and a setting' : 'cut off'}: not Create; nothing written', () async {
      // Android restores from the backup at its next load: it holds the wallet, so the empty main file
      // says nothing about whether the store opened.
      SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true});
      sim.enc[kMnemonicKey.name] = kTestPhrase;
      sim.enc[kRefCurrencyKey.name] = 'USD';
      file = f;
      await start(fail: true);
      expect(offers(), isNot('Create'));
      expect(repo.storageUnavailable, isTrue);
      expect(SecureSession.canWrite, isFalse);
      await expectLater(kSecureStorage.write(key: kRefCurrencyKey, value: 'EUR'), throwsA(isA<SecureStoreUnavailable>()));
      await expectLater(repo.persistNewWallet(_other), throwsA(isA<SecureStoreUnavailable>()));
      expect(sim.plain, isEmpty);
      expect(sim.log.where((l) => l.startsWith('write') || l.startsWith('delete')), isEmpty);
    });
  }

  // A file that is there but is not a whole preferences file: Android loads an empty store from it, so
  // nothing reads. It is an ordinary failed start, and Set up again can rename it aside.
  for (final which in ['main file', 'backup alone']) {
    test('14. the plugin\'s $which there but not whole, the marker present: restart, then Set up again from '
        'boot 2, which renames it; the next start offers Create and Restore; nothing written before', () async {
      SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true});
      final f = File('${dir.path}/FlutterSecureStorage.xml');
      final bad = File(which == 'main file' ? f.path : '${f.path}.bak')..writeAsStringSync('<map><string name="half');
      StoreFile.path = () async => f.path;
      await start();
      expect(offers(), 'restart');
      expect(repo.storageUnchecked, isFalse, reason: 'a file is there to move');
      expect(SecureSession.canWrite, isFalse);
      boot = 'i1:b2';
      await start();
      expect(offers(), 'Set up again');
      expect(SecureSession.canWrite, isFalse);
      expect(sim.log.where((l) => l.startsWith('write') || l.startsWith('delete')), isEmpty);
      await repo.setUpAgain();
      expect(bad.existsSync(), isFalse);
      expect(dir.listSync().whereType<File>().where((x) => x.path.contains('.set-aside-')), hasLength(1));
      boot = 'i1:b3';
      await start();
      expect(offers(), 'Create', reason: 'the welcome screen: Create and Restore');
      expect(SecureSession.canWrite, isTrue);
    });
  }

  test('15. a file not whole at boots 1 and 2, whole at boot 3, then not whole again: the count starts over',
      () async {
    SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true});
    final f = File('${dir.path}/FlutterSecureStorage.xml');
    StoreFile.path = () async => f.path;
    final seen = <String>[];
    for (final (n, whole) in [(1, false), (2, false), (3, true), (4, false), (5, false)]) {
      boot = 'i1:b$n';
      f.writeAsStringSync(whole ? '<map/>' : '<map><string name="half');
      await start();
      seen.add('b$n ${whole ? 'whole' : 'not whole'}: ${offers()}');
    }
    // The whole file holds nothing encrypted that could be missed: the start is healthy and offers the
    // welcome screen (Restore first: the marker says a wallet was here), which clears the failure ledger;
    // the next failures count from one again.
    expect(seen, [
      'b1 not whole: restart',
      'b2 not whole: Set up again',
      'b3 whole: Restore, then Create',
      'b4 not whole: restart',
      'b5 not whole: Set up again',
    ]);
  });

  test('16. setting one unreadable value aside keeps a copy of the main file and of its backup, byte for byte',
      () async {
    final f = File('${dir.path}/FlutterSecureStorage.xml')..writeAsStringSync('<map><string name="m">1</string></map>');
    final b = File('${f.path}.bak')..writeAsStringSync('<map><string name="b">2</string></map>');
    StoreFile.path = () async => f.path;
    sim.enc[kRefCurrencyKey.name] = 'USD';
    await kSecureStorage.setAsideUnreadable(kRefCurrencyKey);
    final kept = dir.listSync().whereType<File>().where((x) => x.path.contains('.kept-')).toList();
    expect(kept, hasLength(2));
    expect(kept.singleWhere((x) => x.path.startsWith('${f.path}.kept-')).readAsBytesSync(), f.readAsBytesSync());
    expect(kept.singleWhere((x) => x.path.startsWith('${b.path}.kept-')).readAsBytesSync(), b.readAsBytesSync());
    expect(sim.enc.containsKey(kRefCurrencyKey.name), isFalse, reason: 'the one entry removed');
  });

  test('16b. a copy that cannot be made: the backup is copied first, and nothing is removed', () async {
    final f = File('${dir.path}/FlutterSecureStorage.xml')..writeAsStringSync('<map><string name="m">1</string></map>');
    final b = File('${f.path}.bak')..writeAsStringSync('<map><string name="b">2</string></map>');
    StoreFile.path = () async => f.path;
    sim.enc[kRefCurrencyKey.name] = 'USD';
    expect(Process.runSync('chmod', ['000', b.path]).exitCode, 0);
    addTearDown(() => Process.runSync('chmod', ['644', b.path]));
    await expectLater(kSecureStorage.setAsideUnreadable(kRefCurrencyKey), throwsA(isA<SecureStoreUnavailable>()));
    expect(dir.listSync().whereType<File>().where((x) => x.path.contains('.kept-')), isEmpty,
        reason: 'the backup came first, so the main file was not copied either');
    expect(sim.enc[kRefCurrencyKey.name], 'USD', reason: 'nothing removed');
  });

  // Saving a phrase on a store that keeps nothing: the check value first, proven as at a start.
  for (final restore in [false, true]) {
    final label = restore ? 'Restore' : 'Create';
    test('17. nothing kept, the encrypted store failing, $label: no phrase on disk, the plain store left empty, '
        'the storage screen', () async {
      SharedPreferences.setMockInitialValues({});
      file = _File.asLeft;
      await start(fail: true);
      expect(offers(), 'Create');
      expect(SecureSession.openedProven, isFalse);
      await expectLater(repo.persistNewWallet(restore ? kTestPhrase : _other), throwsA(isA<StoreNotProven>()));
      expect(sim.enc.containsKey(kMnemonicKey.name), isFalse);
      expect(sim.plain, isEmpty, reason: 'the check value written to the plain store is removed again');
      expect(sim.log.where((l) => l.contains(kMnemonicKey.name) && l.startsWith('write')), isEmpty);
      expect(offers(), 'restart');
      expect(repo.phraseNotSaved, isTrue);
      expect((await SharedPreferences.getInstance()).getBool(kWalletPresentKey.name), isNot(isTrue));
    });

    test('18. nothing kept, the store healthy, $label: the wallet, the phrase encrypted, the check value present',
        () async {
      SharedPreferences.setMockInitialValues({});
      await start();
      expect(offers(), 'Create');
      await repo.persistNewWallet(restore ? kTestPhrase : _other);
      expect(offers(), 'the wallet');
      expect(sim.enc[kMnemonicKey.name], restore ? kTestPhrase : _other);
      expect(sim.enc[kOneModeCheckKey.name], kOneModeCheckValue);
      expect(sim.plain, isEmpty);
      expect((await SharedPreferences.getInstance()).getBool(kWalletPresentKey.name), isTrue);
      final first = sim.log.indexWhere((l) => l.startsWith('write'));
      expect(sim.log[first], contains(kOneModeCheckKey.name), reason: 'the first write is the check value');
    });
  }

  test('19. a wallet is reported saved only once its phrase is durable: a backup still beside the main file, '
      'not reported and no marker; the backup gone, reported', () async {
    // A store proved open at the start by its check value, holding no phrase.
    SharedPreferences.setMockInitialValues({kOneModeUpgradedKey.name: true});
    sim.enc[kOneModeCheckKey.name] = kOneModeCheckValue;
    await start();
    expect(SecureSession.openedProven, isTrue);
    expect(offers(), 'Create');
    var backup = true;
    StoreFile.path = () async {
      final f = File('${dir.path}/FlutterSecureStorage.xml')..writeAsStringSync(sim.toXml());
      final b = File('${f.path}.bak');
      if (backup) {
        b.writeAsStringSync(sim.toXml());
      } else if (b.existsSync()) {
        b.deleteSync();
      }
      return f.path;
    };
    await expectLater(repo.persistNewWallet(kTestPhrase), throwsA(isA<WalletNotSavedYet>()));
    expect((await SharedPreferences.getInstance()).getBool(kWalletPresentKey.name), isNull);
    expect(repo.hasWallet, isFalse);
    backup = false;
    await repo.persistNewWallet(kTestPhrase);
    expect((await SharedPreferences.getInstance()).getBool(kWalletPresentKey.name), isTrue);
    expect(repo.hasWallet, isTrue);
  });

  for (final healthy in [true, false]) {
    test('20. Set up again with a balances cache and a scan store left: a fresh phone; the store '
        '${healthy ? 'healthy: Create saves the wallet' : 'still failing: Create refuses, nothing written'}',
        () async {
      SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true, 'ambra.cache.balances': '[]'});
      Directory('${dir.path}/liquid-testnet/enc_cache/w1').createSync(recursive: true);
      sim.enc[kMnemonicKey.name] = kTestPhrase;
      await start(fail: true);
      boot = 'i1:b2';
      await start(fail: true);
      expect(offers(), 'Set up again');
      await repo.setUpAgain();
      sim.enc.clear(); // the renamed file is no longer the plugin's
      expect((await SharedPreferences.getInstance()).getBool(kWalletPresentKey.name), isFalse);
      boot = 'i1:b3';
      await start(fail: !healthy);
      expect(offers(), 'Create', reason: 'a fresh phone: Create and Restore');
      if (healthy) {
        await repo.persistNewWallet(_other);
        expect(offers(), 'the wallet');
        expect(sim.enc[kMnemonicKey.name], _other);
      } else {
        await expectLater(repo.persistNewWallet(_other), throwsA(isA<StoreNotProven>()));
        expect(sim.plain, isEmpty);
        expect(sim.enc.containsKey(kMnemonicKey.name), isFalse);
      }
    });
  }

  test('21. the marker set, the store open, no phrase in it: Restore first, then Create', () async {
    SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true, kOneModeUpgradedKey.name: true});
    sim.enc[kOneModeCheckKey.name] = kOneModeCheckValue;
    await start();
    expect(offers(), 'Restore, then Create');
    expect(repo.walletWasHere, isTrue);
    expect(SecureSession.canWrite, isTrue);
  });

  test('22. the file changing between the two reads of a settle: no verdict; the plain names of the second read',
      () async {
    final f = File('${dir.path}/FlutterSecureStorage.xml');
    StoreFile.path = () async => f.path;
    StoreFile.settle = const Duration(milliseconds: 60);
    const p = StoreFile.keyPrefix;
    const enc = '<string name="QUJDREVGR0hJSktMTU5PUFFSU1RVVg">v</string>';
    f.writeAsStringSync('<map>$enc<string name="${p}_ambra.refccy">v</string></map>');
    final verdict = StoreFile.check({});
    await Future<void>.delayed(const Duration(milliseconds: 20));
    f.writeAsStringSync('<map>$enc</map>');
    expect(await verdict, StoreFileVerdict.unknown);
    f.writeAsStringSync('<map>$enc<string name="${p}_ambra.refccy">v</string></map>');
    final names = StoreFile.plainNames();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    f.writeAsStringSync('<map>$enc</map>');
    expect(await names, isEmpty, reason: 'the second read');
  });

  group('the plugin\'s file and its backup, read in one place', () {
    const p = StoreFile.keyPrefix;
    const enc = '<string name="QUJDREVGR0hJSktMTU5PUFFSU1RVVg">v</string>';
    String map(List<String> plain, {bool encrypted = false}) =>
        '<map>${encrypted ? enc : ''}${[for (final k in plain) '<string name="${p}_$k">v</string>'].join()}</map>';
    late File f;
    setUp(() {
      f = File('${dir.path}/FlutterSecureStorage.xml');
      StoreFile.path = () async => f.path;
    });

    test('the backup counts where the main file says otherwise, as Android loads it', () async {
      f.writeAsStringSync(map([]));
      File('${f.path}.bak').writeAsStringSync(map(['ambra.refccy'], encrypted: true));
      final r = StoreFile.read(f.path)!;
      expect([r.encrypted, r.plain, r.known], [1, {'ambra.refccy'}, true]);
      expect(await StoreFile.check({}), StoreFileVerdict.didNotOpen, reason: 'not "nothing encrypted"');
      expect(await StoreFile.plainNames(), {'ambra.refccy'});
    });

    test('a backup that cannot be read leaves the file unread, whatever the main file holds', () async {
      f.writeAsStringSync(map(['ambra.refccy'], encrypted: true));
      File('${f.path}.bak').writeAsStringSync('<map><string name="half');
      expect(StoreFile.read(f.path), isNull);
      expect(await StoreFile.check({}), StoreFileVerdict.unknown);
      expect(await StoreFile.plainNames(), isNull);
    });

    test('a main file cut beside a whole backup is the write Android drops: the backup alone', () async {
      f.writeAsStringSync('<map><string name="half');
      File('${f.path}.bak').writeAsStringSync(map(['ambra.mnemonic'], encrypted: true));
      final r = StoreFile.read(f.path)!;
      expect([r.encrypted, r.plain, r.known], [1, {'ambra.mnemonic'}, true]);
    });

    test('"nothing encrypted could be missed" only where neither file holds an entry', () async {
      f.writeAsStringSync(map([]));
      expect(await StoreFile.check({}), StoreFileVerdict.opened);
      File('${f.path}.bak').writeAsStringSync(map([]));
      expect(await StoreFile.check({}), StoreFileVerdict.opened);
      f.writeAsStringSync(map([], encrypted: true));
      expect(await StoreFile.check({}), StoreFileVerdict.didNotOpen);
    });
  });

  group('the plain store\'s names, from the plugin\'s file', () {
    const p = StoreFile.keyPrefix;
    String map(List<String> plain) =>
        '<map><string name="QUJDREVGR0hJSktMTU5PUFFSU1RVVg">v</string>'
        '${[for (final k in plain) '<string name="${p}_$k">v</string>'].join()}</map>';
    late File f;
    setUp(() {
      f = File('${dir.path}/FlutterSecureStorage.xml');
      StoreFile.path = () async => f.path;
    });

    test('the names under the prefix, whatever else the file holds', () async {
      f.writeAsStringSync(map(['ambra.refccy']).replaceFirst('<map>', '<map><string name="??odd">v</string>'));
      expect(await StoreFile.plainNames(), {'ambra.refccy'});
    });

    test('a file being written: the copy kept aside is read too, and the names joined', () async {
      f.writeAsStringSync(map(['ambra.refccy']));
      File('${f.path}.bak').writeAsStringSync(map(['ambra.mnemonic']));
      expect(await StoreFile.plainNames(), {'ambra.refccy', 'ambra.mnemonic'});
      f.writeAsStringSync('<map><string name="half');
      expect(await StoreFile.plainNames(), {'ambra.mnemonic'});
    });

    test('missing or not a preferences file: unknown; no plain store on the platform: none', () async {
      expect(await StoreFile.plainNames(), isNull);
      f.writeAsStringSync('<map><string name="half');
      expect(await StoreFile.plainNames(), isNull);
      StoreFile.path = () async => null;
      expect(await StoreFile.plainNames(), isEmpty);
    });

    test('a move still reaching the disk: the file is read again after the settle', () async {
      f.writeAsStringSync(map(['ambra.mnemonic']));
      StoreFile.settle = const Duration(milliseconds: 50);
      final names = StoreFile.plainNames();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      f.writeAsStringSync(map([]));
      expect(await names, isEmpty);
    });
  });
}
