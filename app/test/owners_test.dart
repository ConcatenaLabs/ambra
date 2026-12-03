// A wallet's records are never given to another wallet. At the first start that stamps owners, a
// record written before owners were recorded is this wallet's only when a key in it derives from the
// phrase; every other one is set aside, for the person to resume into the wallet it belongs to. And no
// resume, automatic or the person's, drives a live record another wallet wrote.
import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/hidden_assets.dart';
import 'package:ambra/src/data/channel_move_service.dart';
import 'package:ambra/src/data/wallet_repository.dart';
import 'package:ambra/src/data/placed_orders.dart';
import 'package:ambra/src/data/secure_store.dart';
import 'package:ambra/src/data/seqln_keys.dart' show ownNodeKeyForBtc;
import 'package:ambra/src/data/trade_slots.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:ambra/src/data/stored_registry.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'support/android_fss_sim.dart';
import 'support/test_wallet.dart';

final _hostLib = Platform.environment['AMBRA_CORE_LIB'] ?? '../ambra_core/target/debug/libambra_core.so';

/// A second wallet (a BIP39 test vector), standing for the one that was removed from the phone.
const _removed = 'legal winner thank year wave sausage worth useful legal winner thank yellow';

late AndroidFssSim sim;
late MemMirror mirror;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final have = File(_hostLib).existsSync();
  setUpAll(() async {
    if (have) await RustLib.init(externalLibrary: ExternalLibrary.open(_hostLib));
  });
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    sim = AndroidFssSim()..install();
    mirror = MemMirror();
    TradeListStore.mirror = mirror;
    TradeListStore.kept = MemMirror();
    SecureSession.reset();
  });

  test('stamping: the open wallet\'s record is stamped; the removed wallet\'s is set aside, not given away', () async {
    final mine = (await core.xchainSeqClaimPubkey(mnemonic: kTestPhrase)).toLowerCase();
    final theirs = (await core.xchainSeqClaimPubkey(mnemonic: _removed)).toLowerCase();
    final recs = [
      {'id': 'mine', 'legRedeem': 'a914${mine}87'},
      {'id': 'theirs', 'legRedeem': 'a914${theirs}87'},
    ];
    sim.enc['ambra.subswaps'] = jsonEncode(recs);
    mirror.files['ambra.subswaps'] = jsonEncode(recs);
    await stampOwners(phrase: kTestPhrase);
    for (final raw in [sim.enc['ambra.subswaps'], mirror.files['ambra.subswaps']]) {
      final live = (jsonDecode(raw!) as List).cast<Map>();
      expect(live.map((r) => r['id']), ['mine']);
      expect(live.single['wfp'], kTestWalletFp);
    }
    final aside = (jsonDecode(sim.enc[foundAgainKey(kSubswapsKey).name]!) as List).cast<Map>();
    expect(aside.map((r) => r['id']), ['theirs']);
    expect(aside.single['wfp'], isNull, reason: 'no owner is invented for it');
    // Listed for the person: not this wallet's, and the removed wallet's once its phrase is restored.
    final found = await FoundAgainStore.all(phrase: kTestPhrase);
    expect(found.single.owned, isFalse);
    expect((await FoundAgainStore.all(phrase: _removed)).single.owned, isTrue);
    expect(HiddenAssets.fingerprintOf(_removed), isNot(kTestWalletFp));
  }, skip: have ? false : 'needs the host cdylib at $_hostLib');

  test('a sale saved before its claim key was recorded: whose it is cannot be told, and is not guessed', () async {
    final theirs = (await core.xchainBtcClaimPubkey(mnemonic: _removed)).toLowerCase();
    sim.enc[foundAgainKey(kSubSellsKey).name] = jsonEncode([
      {'id': 'old-sale', 'step': 'paying', 'asset': 'aa' * 32},
      {'id': 'their-sale', 'step': 'paying', 'asset': 'aa' * 32, 'btcClaimPub': theirs},
    ]);
    final found = {for (final f in await FoundAgainStore.all(phrase: kTestPhrase)) f.id: f};
    expect(found['old-sale']!.owned, isFalse);
    expect(found['old-sale']!.ownerUnknown, isTrue);
    expect(found['their-sale']!.owned, isFalse);
    expect(found['their-sale']!.ownerUnknown, isFalse, reason: 'its key shows it is another wallet\'s');
    await expectLater(FoundAgainStore.restore(found['old-sale']!, phrase: kTestPhrase),
        throwsA(predicate((e) => '$e'.contains(kOwnerUnknownRecord))));
  }, skip: have ? false : 'needs the host cdylib at $_hostLib');

  test('the placed orders\' funding check passes over another wallet\'s order', () async {
    PlacedCovenant order(int index) => PlacedCovenant(
          covTxid: '',
          covVout: kVoutUnknown,
          pay: 'aa' * 32,
          receive: 'bb' * 32,
          sellAtoms: '1000',
          recvAtoms: '2000',
          makerIndex: index,
          covenantSpkHex: '5120${'$index$index' * 32}',
          preparedJson: '{"recipe":$index}',
          expiryLocktime: 5,
          posted: false,
          createdMs: 0,
          covenantAddress: 'tex1q$index',
        );
    await PlacedOrders.put(order(1));
    await TradeListStore(listKey: kPlacedOrdersKey, legacyKey: kPlacedOrderOldKey, marked: true)
        .upsert({...order(2).toJson(), 'wfp': HiddenAssets.fingerprintOf(_removed)});
    // Neither was ever funded, and both are older than the hour: only this wallet's is cleared.
    await PlacedOrders.resolveUnfunded(
        get: (_) async => http.Response('[]', 200), nowMs: kUnfundedOrderTtl.inMilliseconds + 1);
    expect((await PlacedOrders.list()).map((o) => o.makerIndex), [2]);
  });

  test('a removed wallet\'s records that carry its owner: listed as that wallet\'s once another is set', () async {
    final other = HiddenAssets.fingerprintOf(_removed);
    final sub = jsonEncode([{'id': 'their-swap', 'buy': true, 'state': 'claiming', 'wfp': other}]);
    sim.enc['ambra.subswaps'] = sub;
    mirror.files['ambra.subswaps'] = sub;
    sim.enc[kChannelMovesKey.name] = jsonEncode([
      {'id': 'move:theirs', 'chain': 'btc', 'ticker': 'BTC', 'amountAtoms': '5000', 'nodeKey': ownNodeKeyForBtc(_removed), 'startedMs': 1, 'wfp': other},
    ]);
    await WalletRepository.instance.persistNewWallet(kTestPhrase);
    expect(sim.enc.containsKey('ambra.subswaps'), isFalse, reason: 'no longer shown as a trade in progress');
    expect(mirror.files.containsKey('ambra.subswaps'), isFalse);
    expect(await ChannelMoveStore.list(), isEmpty);
    final found = await FoundAgainStore.all(phrase: kTestPhrase);
    expect(found.map((f) => f.id).toSet(), {'their-swap', 'move:theirs'});
    expect(found.every((f) => !f.owned && !f.ownerUnknown), isTrue, reason: 'listed as another wallet\'s');
    // Restoring that wallet makes them resumable again.
    expect((await FoundAgainStore.all(phrase: _removed)).every((f) => f.owned), isTrue);
  });

  test('a stamp and a key that disagree, or a proof that fails: Ambra cannot tell, and drives nothing', () async {
    final mine = (await core.xchainSeqClaimPubkey(mnemonic: kTestPhrase)).toLowerCase();
    final theirs = (await core.xchainSeqClaimPubkey(mnemonic: _removed)).toLowerCase();
    final other = HiddenAssets.fingerprintOf(_removed);
    sim.enc['ambra.mnemonic'] = kTestPhrase; // the open wallet's phrase, which the key proof reads
    // Stamped as this wallet's, but its key is another wallet's: not driven.
    final a = {'id': 'a', 'legRedeem': 'a914${theirs}87', 'wfp': kTestWalletFp};
    // Stamped as another wallet's, but its key is this wallet's: not called another wallet's.
    final b = {'id': 'b', 'legRedeem': 'a914${mine}87', 'wfp': other};
    expect(await ownerOf(kSubswapsKey, a), Owner.unknown);
    expect(await ownerOf(kSubswapsKey, b), Owner.unknown);
    sim.enc['ambra.subswaps'] = jsonEncode([a, b]);
    expect(await idsNotThisWallets(kSubswapsKey), {'a', 'b'});
    // A derivation that throws (a phrase the core cannot use) is "cannot tell", never another wallet's.
    expect(await ownerOf(kSubswapsKey, {'id': 'c', 'legRedeem': 'a914${theirs}87'}, phrase: 'not a phrase'),
        Owner.unknown);
    // Where they agree, the stamp stands.
    expect(await ownerOf(kSubswapsKey, {'id': 'd', 'legRedeem': 'a914${mine}87', 'wfp': kTestWalletFp}), Owner.mine);
    expect(await ownerOf(kSubswapsKey, {'id': 'e', 'legRedeem': 'a914${theirs}87', 'wfp': other}), Owner.other);
  }, skip: have ? false : 'needs the host cdylib at $_hostLib');

  test('a live record the open wallet does not own is on the found-again list, and the person can remove it', () async {
    // Nothing in it tells whose it is (no stamp, no key), and the start that sets such records aside
    // did not run: no screen shows it as this wallet's, so the card lists it.
    sim.enc['ambra.subasset.sells'] = jsonEncode([{'id': 'old', 'step': 'claiming', 'asset': 'ab' * 32}]);
    final f = (await FoundAgainStore.all()).single;
    expect(f.live, isTrue);
    expect(f.owned, isFalse);
    expect(f.ownerUnknown, isTrue);
    await FoundAgainStore.dismiss(f);
    expect(sim.enc.containsKey('ambra.subasset.sells'), isFalse);
  });

  test('every resume skips the records of another wallet', () {
    // Each resume, automatic or the person's, takes its records through [onlyThisWallets].
    const resumes = {
      'lib/src/data/subswap_service.dart': 1,
      'lib/src/data/subasset_buy_service.dart': 1,
      'lib/src/data/subasset_sell_service.dart': 1,
      'lib/src/data/xr_swap_service.dart': 2, // the list, and the record a screen hands over
      'lib/src/data/lsp_bridge_service.dart': 2,
      'lib/src/data/channel_move_service.dart': 1,
      'lib/src/data/placed_orders.dart': 1,
    };
    for (final e in resumes.entries) {
      final src = File(e.key).readAsStringSync();
      expect('onlyThisWallets('.allMatches(src).length, e.value, reason: e.key);
    }
  });
}
