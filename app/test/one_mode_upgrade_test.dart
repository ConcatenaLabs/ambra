// The one-mode change (#295): what an earlier version left in the
// encrypted copy is set aside, not driven again; a node choice it may have reset is dropped; a
// session whose secure store cannot be opened changes nothing and never looks like a phone with no
// wallet. On the plugin model in support/android_fss_sim.dart.

import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/hidden_assets.dart';
import 'package:ambra/src/data/ln_take_service.dart';
import 'package:ambra/src/data/lsp_bridge_service.dart';
import 'package:ambra/src/data/node_config.dart';
import 'package:ambra/src/data/placed_orders.dart';
import 'package:ambra/src/data/secure_store.dart';
import 'package:ambra/src/data/subasset_buy_service.dart';
import 'package:ambra/src/data/subasset_sell_service.dart';
import 'package:ambra/src/data/subswap_service.dart';
import 'package:ambra/src/data/trade_slots.dart';
import 'package:ambra/src/data/wallet_repository.dart';
import 'package:ambra/src/data/xr_swap_service.dart';
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:ambra/src/data/stored_registry.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/android_fss_sim.dart';
import 'support/test_wallet.dart';

SubswapRecord buyRec(String id, SubState state) => SubswapRecord(
      id: id,
      buy: true,
      state: state,
      asset: 'aa11bb22',
      assetAtoms: BigInt.from(1000),
      btcSats: BigInt.from(50000),
      offerId: 'offer-$id',
      makerPubkey: '02deadbeef',
      hashHex: 'ab' * 32,
      preimageHex: 'cd' * 32,
      legTxid: 'ef' * 32,
      legVout: 0,
      seqLocktime: 999999,
      makerRefundPub: '02${'11' * 32}',
    );

PlacedCovenant order(String txid, {int createdMs = 1}) => PlacedCovenant(
      covTxid: txid,
      covVout: 0,
      pay: 'aa' * 32,
      receive: 'bb' * 32,
      sellAtoms: '1000',
      recvAtoms: '2000',
      makerIndex: 7,
      covenantSpkHex: '5120${txid.padRight(64, '0')}',
      preparedJson: '{"recipe":"$txid"}',
      expiryLocktime: 123456,
      posted: true,
      createdMs: createdMs,
    );

/// NodeConfig hands the node's credentials to the core, so its tests need the host library (CI builds it).
final _hostLib = Platform.environment['AMBRA_CORE_LIB'] ?? '../ambra_core/target/debug/libambra_core.so';

late AndroidFssSim sim;
late MemMirror mirror;

/// What the app before this change (95b1855) leaves on a phone: a
/// submarine buy it saved, moved to the encrypted copy, then finished and removed (only the plain
/// copy and the mirror were deleted); an old single-record buy from before the list store; a custom
/// node the person then reset (only the plain keys were deleted).
void releasedAppState() {
  final finished = buyRec('r1', SubState.claiming).toJson();
  sim.enc['ambra.subswaps'] = jsonEncode([finished]);
  final legacy = buyRec('legacy', SubState.claiming).toJson()..remove('id');
  sim.enc['ambra.subswap.active'] = jsonEncode(legacy);
  sim.enc['ambra.node.origin'] = 'https://old-private-node.example';
  sim.enc['ambra.node.user'] = 'u';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(SecureSession.reset);
  setUp(() {
    SecureSession.reset();
    SharedPreferences.setMockInitialValues({});
    sim = AndroidFssSim()..install();
    mirror = MemMirror();
    TradeListStore.mirror = mirror;
  });

  group('the upgrade sets aside what the earlier version had finished', () {
    test('finished and old records are found again, not resumed', () async {
      releasedAppState();
      await oneModeUpgrade();
      expect(await SubswapStore.loadAll(), isEmpty, reason: 'nothing the earlier version finished is live again');
      final found = await FoundAgainStore.all();
      expect(found.map((f) => (f.listKey.name, f.id)).toSet(), {('ambra.subswaps', 'r1'), ('ambra.subswaps', 'legacy-ambra.subswap.active')});
      expect(sim.enc.containsKey('ambra.subswap.active'), isFalse, reason: 'the old single-record key is gone');
      // The resume reads the live list only: it finds nothing to drive.
      expect((await SubswapStore.loadAll()).where((r) => !r.terminal), isEmpty);
    });

    test('records in the mirror stay live and are written back to the secure copy', () async {
      final live = buyRec('live', SubState.claiming).toJson();
      final old = buyRec('old', SubState.claiming).toJson();
      sim.enc['ambra.subswaps'] = jsonEncode([old, live]);
      mirror.files['ambra.subswaps'] = jsonEncode([live]);
      await oneModeUpgrade();
      expect((await SubswapStore.loadAll()).map((r) => r.id), ['live']);
      final found = await FoundAgainStore.all();
      expect(found.where((f) => !f.live).map((f) => f.id), ['old']);
      // The live one carries no owner and no key, so no screen shows it as this wallet's: it is listed too.
      expect(found.where((f) => f.live).map((f) => (f.id, f.ownerUnknown)), [('live', true)]);
      expect(jsonDecode(sim.enc['ambra.subswaps']!), [live]);
    });

    test('runs once, and running it again after a crash mid-way adds nothing twice', () async {
      releasedAppState();
      await oneModeUpgrade();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(kOneModeUpgradedKey.name), isNull, reason: 'done only once the check reads back');
      // A crash before the check value: the steps run again over what they already did.
      sim.enc.remove(kOneModeCheckKey.name);
      await oneModeUpgrade();
      expect((await FoundAgainStore.all()).length, 2);
      await oneModeUpgrade(); // the next start reads the check back
      expect(prefs.getBool(kOneModeUpgradedKey.name), isTrue);
      // Done: a record set aside later is left alone.
      sim.enc['ambra.subswaps'] = jsonEncode([buyRec('new', SubState.claiming).toJson()]);
      await oneModeUpgrade();
      expect((await SubswapStore.loadAll()).map((r) => r.id), ['new']);
    });

    test('no resume reads a found-again record', () async {
      for (final l in kTradeLists) {
        sim.enc[foundAgainKey(l.list).name] = jsonEncode([
          {'id': 'x-${l.list}', 'state': 'claiming'},
        ]);
      }
      expect(await SubswapStore.loadAll(), isEmpty);
      expect(await SubBuyStore.loadAll(), isEmpty);
      expect(await SubSellStore.loadAll(), isEmpty);
      expect(await XrSwapStore.loadAll(), isEmpty);
      expect(await LspBridgeStore.loadAll(), isEmpty);
      expect(await LnTakeStore.loadAll(), isEmpty);
      // And no code but the upgrade and the card that lists them reads the found-again lists.
      final named = <String>[];
      for (final f in Directory('lib').listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart'))) {
        final p = f.path.replaceAll('\\', '/');
        if (p.endsWith('data/trade_slots.dart') || p.endsWith('screens/found_again_card.dart')) continue;
        // The registry names the found-again keys for the start's check of whether the store opened,
        // which reads whether they hold anything and resumes nothing.
        if (p.endsWith('data/stored_registry.dart')) continue;
        final src = f.readAsStringSync();
        if (src.contains('FoundAgainStore') || src.contains('foundAgainKey') || src.contains('.foundAgain')) named.add(p);
      }
      expect(named, isEmpty);
    });

    test('Resume puts one record back in its live list; Dismiss forgets it', () async {
      releasedAppState();
      // The records belong to this wallet (on a phone, a key in each derives from its phrase).
      final fp = HiddenAssets.fingerprintOf(kTestPhrase);
      sim.enc['ambra.subswaps'] = jsonEncode([for (final r in jsonDecode(sim.enc['ambra.subswaps']!) as List) {...r as Map, 'wfp': fp}]);
      await oneModeUpgrade();
      final found = await FoundAgainStore.all(phrase: kTestPhrase);
      final r1 = found.firstWhere((f) => f.id == 'r1');
      await FoundAgainStore.restore(r1, phrase: kTestPhrase);
      expect((await SubswapStore.loadAll()).map((r) => r.id), ['r1']);
      final rest = await FoundAgainStore.all();
      expect(rest.map((f) => f.id), ['legacy-ambra.subswap.active']);
      await FoundAgainStore.dismiss(rest.single);
      expect(await FoundAgainStore.all(), isEmpty);
      expect((await SubswapStore.loadAll()).map((r) => r.id), ['r1'], reason: 'dismissing touches nothing live');
    });
  });

  group('a node choice from the earlier version', () {
    final have = File(_hostLib).existsSync();
    setUpAll(() async {
      if (have) await RustLib.init(externalLibrary: ExternalLibrary.open(_hostLib));
    });
    final skip = have ? false : 'needs the host cdylib at $_hostLib';

    test('the upgrade drops it from the store and flags the notice', () async {
      releasedAppState();
      await oneModeUpgrade();
      for (final k in kNodeKeys) {
        expect(sim.enc.containsKey(k.name), isFalse, reason: k.name);
      }
      expect((await SharedPreferences.getInstance()).getBool(kNodeResetByUpdateKey.name), isTrue);
    });

    test('no notice when there was no node choice', () async {
      await oneModeUpgrade();
      expect((await SharedPreferences.getInstance()).getBool(kNodeResetByUpdateKey.name), isNull);
    });

    test('is dropped with its credentials, and the node row is told once', () async {
      releasedAppState();
      await oneModeUpgrade();
      for (final k in kNodeKeys) {
        expect(sim.enc.containsKey(k.name), isFalse, reason: k.name);
      }
      await NodeConfig.instance.load();
      expect(NodeConfig.instance.isDefault, isTrue);
      expect(NodeConfig.instance.resetByUpdate, isTrue);
      await NodeConfig.instance.resetNoticeShown();
      await NodeConfig.instance.load();
      expect(NodeConfig.instance.resetByUpdate, isFalse, reason: 'said once');
    }, skip: skip);

    test('a node set after the upgrade is kept across a restart', () async {
      releasedAppState();
      await oneModeUpgrade();
      await NodeConfig.instance.setOrigin('http://10.0.2.2:19500');
      sim.restartEngine();
      await oneModeUpgrade(); // done: does nothing
      await NodeConfig.instance.load();
      expect(NodeConfig.instance.origin, 'http://10.0.2.2:19500');
      await NodeConfig.instance.resetToDefault();
    }, skip: skip);
  });

  group('a session whose secure store cannot be opened', () {
    test('order A, a fallback session that cannot place B, a healthy start: both orders', () async {
      sim.enc['ambra.mnemonic'] = 'test phrase';
      await WalletRepository.instance.load();
      await PlacedOrders.put(order('a1'));
      sim.restartEngine(fail: true);
      await WalletRepository.instance.load(); // this start: the phrase does not read
      expect(SecureSession.degraded, isTrue);
      await expectLater(PlacedOrders.put(order('b2', createdMs: 2)), throwsA(isA<SecureStoreUnavailable>()));
      // Even with no file copy, a marked list that reads empty is refused, never written over.
      mirror.files.clear();
      SecureSession.reset();
      await expectLater(PlacedOrders.list(), throwsA(isA<SecureStoreUnavailable>()));
      sim.restartEngine();
      await WalletRepository.instance.load();
      await PlacedOrders.put(order('b2', createdMs: 2));
      expect((await PlacedOrders.list()).map((o) => o.covTxid), ['b2', 'a1']);
    });

    test('a wallet the phone holds is never read as no wallet, and the upgrade waits', () async {
      sim.enc['ambra.mnemonic'] = 'test phrase';
      await WalletRepository.instance.load();
      expect(WalletRepository.instance.hasWallet, isTrue);
      expect(WalletRepository.instance.storageUnavailable, isFalse);
      releasedAppState();
      sim.restartEngine(fail: true);
      await WalletRepository.instance.load();
      expect(WalletRepository.instance.hasWallet, isFalse);
      expect(WalletRepository.instance.storageUnavailable, isTrue);
      await oneModeUpgrade();
      expect((await SharedPreferences.getInstance()).getBool(kOneModeUpgradedKey.name), isNull, reason: 'deferred');
      sim.restartEngine();
      await WalletRepository.instance.load();
      expect(WalletRepository.instance.storageUnavailable, isFalse);
      await oneModeUpgrade();
      expect((await FoundAgainStore.all()).length, 2);
    });

    test('an install from before the marker is known by its balances cache', () async {
      SharedPreferences.setMockInitialValues({'ambra.cache.balances': '[]'});
      // With no verdict from the plugin's file, which cannot be read here.
      StoreFile.path = () async => '${Directory.systemTemp.path}/no-such-dir/${StoreFile.fileName}.xml';
      sim.restartEngine(fail: true);
      await WalletRepository.instance.load();
      expect(WalletRepository.instance.storageUnavailable, isTrue);
    });
  });
}
