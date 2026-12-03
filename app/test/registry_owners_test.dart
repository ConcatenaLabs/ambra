// What the registry brought under the owner rule: the cross-chain swap, peg-ins waiting for their SBTC,
// the tree's waiting payments, and every change or removal of a stored record, wherever in the app it
// is made (the stores themselves refuse another wallet's record).
import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/channel_move_service.dart';
import 'package:ambra/src/data/dev_mode.dart';
import 'package:ambra/src/data/hidden_assets.dart';
import 'package:ambra/src/data/leaf_service.dart';
import 'package:ambra/src/data/ln_take_service.dart';
import 'package:ambra/src/data/sbtc_peg_service.dart';
import 'package:ambra/src/data/secure_store.dart';
import 'package:ambra/src/data/subasset_buy_service.dart';
import 'package:ambra/src/data/subasset_sell_service.dart';
import 'package:ambra/src/data/trade_slots.dart';
import 'package:ambra/src/data/xchain_swap_service.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:ambra/src/data/stored_registry.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/android_fss_sim.dart';
import 'support/test_wallet.dart';

final _hostLib = Platform.environment['AMBRA_CORE_LIB'] ?? '../ambra_core/target/debug/libambra_core.so';

/// The wallet that was removed from the phone (a BIP39 test vector).
const _removed = 'legal winner thank year wave sausage worth useful legal winner thank yellow';

late AndroidFssSim sim;

Map<String, dynamic> lift(String refundKey, {String step = 'btcLocked', String hash = 'aa'}) => {
      'step': step, 'seqAsset': 'ab' * 32, 'seqAmount': '1000', 'btcAmount': '5000', 'feeBtc': '300',
      'secretHex': 'cd' * 32, 'hashHex': hash * 32, 'seqClaimPub': '02${'11' * 32}', 'btcRefundPub': refundKey,
      'makerBtcClaimPub': '02${'22' * 32}', 'makerSeqRefundPub': '02${'33' * 32}', 'btcLocktime': 200,
      'seqLocktime': 300, 'quoteId': 'q', 'btcRedeemScript': '', 'btcP2shAddress': '', 'btcP2shSpkHex': '',
      'btcFundingTxid': 'f0' * 32,
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late String ourRefund, theirRefund;
  setUpAll(() async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(_hostLib));
    ourRefund = (await core.xchainBtcRefundPubkey(mnemonic: kTestPhrase)).toLowerCase();
    theirRefund = (await core.xchainBtcRefundPubkey(mnemonic: _removed)).toLowerCase();
  });
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    sim = AndroidFssSim()..install();
    TradeListStore.mirror = MemMirror();
    TradeListStore.kept = MemMirror();
    SecureSession.reset();
    sim.enc['ambra.mnemonic'] = kTestPhrase;
  });

  group('the cross-chain swap', () {
    test('another wallet\'s does not block a new one, cannot be cleared from this wallet, and is never written over', () async {
      sim.enc[kCrossChainKey.name] = jsonEncode(lift(theirRefund));
      expect(await XchainStore.inFlightWithFunds(), isNull, reason: 'it does not block a new swap');
      expect(await XchainStore.load(), isNull, reason: 'not shown as this wallet\'s');
      await expectLater(XchainStore.clear(), throwsA(isA<StateError>()));
      expect(jsonDecode(sim.enc[kCrossChainKey.name]!)['btcRefundPub'], theirRefund, reason: 'not cleared');
      // A new swap of this wallet: the other one is set aside first, as that wallet's.
      await XchainStore.save(XchainSwapRecord.fromJson(lift(ourRefund, step: 'secretReady', hash: 'bb')));
      expect(jsonDecode(sim.enc[kCrossChainKey.name]!)['wfp'], kTestWalletFp);
      final found = await FoundAgainStore.all(phrase: kTestPhrase);
      expect(found.single.listKey, kCrossChainKey);
      expect(found.single.owned, isFalse);
      expect((await FoundAgainStore.all(phrase: _removed)).single.owned, isTrue);
    });

    test('at a start, another wallet\'s is set aside and this wallet\'s older one is stamped', () async {
      sim.enc[kCrossChainKey.name] = jsonEncode(lift(theirRefund));
      await stampOwners(phrase: kTestPhrase);
      expect(sim.enc.containsKey(kCrossChainKey.name), isFalse);
      expect((await FoundAgainStore.all(phrase: _removed)).single.owned, isTrue);
      sim.enc[kCrossChainKey.name] = jsonEncode(lift(ourRefund, hash: 'bb'));
      await stampOwners(phrase: kTestPhrase);
      expect(jsonDecode(sim.enc[kCrossChainKey.name]!)['wfp'], kTestWalletFp);
      expect((await XchainStore.inFlightWithFunds())?.hashHex, 'bb' * 32);
    });

    test('resumed into an empty slot only, by the wallet it belongs to', () async {
      sim.enc[kCrossChainKey.name] = jsonEncode(lift(theirRefund));
      await stampOwners(phrase: kTestPhrase);
      final f = (await FoundAgainStore.all(phrase: _removed)).single;
      sim.enc[kCrossChainKey.name] = jsonEncode({...lift(ourRefund, hash: 'bb'), 'wfp': kTestWalletFp});
      SecureSession.walletFp = HiddenAssets.fingerprintOf(_removed);
      await expectLater(FoundAgainStore.restore(f, phrase: _removed), throwsA(predicate((e) => '$e'.contains(kCrossChainBusy))));
      sim.enc.remove(kCrossChainKey.name);
      await FoundAgainStore.restore(f, phrase: _removed);
      expect(jsonDecode(sim.enc[kCrossChainKey.name]!)['btcRefundPub'], theirRefund);
    });
  });

  test('another wallet\'s peg-in is never resumed with the open wallet\'s phrase', () async {
    final ours = await core.receiveAddress(mnemonic: kTestPhrase);
    final theirs = await core.receiveAddress(mnemonic: _removed);
    PegPending peg(String id, String addr) => PegPending(
          id: id, seqAddr: addr, depositAddr: 'tb1q', btcSats: '1000', assetHex: 'ab' * 32, assetAtoms: '1',
          sbtcHex: 'cd' * 32, btcTxid: null, beforeSbtc: '0', phase: 'depositing', createdMs: 1);
    await PegPendingStore.upsert(peg('ours', ours));
    await PegPendingStore.upsert(peg('theirs', theirs));
    // Neither was ever broadcast: the resume drops the one it takes. It takes only this wallet's.
    await SbtcPegService.resumePegIns(mnemonic: kTestPhrase, tipHeight: 1, nextMakerIndex: () => 0);
    expect((await PegPendingStore.list()).map((p) => p.id), ['theirs']);
  });

  test('a tree payment saved the way the default branch saves it is still read, and only by its wallet', () async {
    final a = HiddenAssets.fingerprintOf(kTestPhrase), b = HiddenAssets.fingerprintOf(_removed);
    // The default branch keys a waiting payment by the open wallet's tag, its fingerprint.
    SharedPreferences.setMockInitialValues({
      'ambra.leaves.pendingSends.$a': jsonEncode([{'id': 'ours', 'state': 'waiting', 'at': 1}]),
      'ambra.leaves.pendingSends.$b': jsonEncode([{'id': 'theirs', 'state': 'waiting', 'at': 1}]),
    });
    await DevMode.instance.loadFor(kTestPhrase);
    expect(DevMode.instance.tag, a);
    expect((await LeafService.instance.pendingNow()).map((r) => r['id']), ['ours']);
    await DevMode.instance.loadFor(_removed);
    expect((await LeafService.instance.pendingNow()).map((r) => r['id']), ['theirs']);
  });

  group('the stores refuse to change or remove another wallet\'s record', () {
    Map<String, dynamic> theirs(String list, Map<String, dynamic> fields) {
      final r = {'id': 'theirs', ...fields, 'wfp': HiddenAssets.fingerprintOf(_removed)};
      sim.enc[list] = jsonEncode([r]);
      return r;
    }

    final refused = throwsA(predicate((e) => e is StateError && e.message == kNotThisWalletsRecord));

    test('the buy and sale cards\' resets', () async {
      theirs('ambra.subasset.buys', {'step': 'holding'});
      await expectLater(SubBuyStore.remove('theirs', reason: 'card reset'), refused);
      theirs('ambra.subasset.sells', {'step': 'claiming'});
      await expectLater(SubSellStore.remove('theirs', reason: 'card reset'), refused);
      expect(jsonDecode(sim.enc['ambra.subasset.sells']!), hasLength(1));
    });

    test('a write over another wallet\'s record, and the sweeps', () async {
      final r = theirs('ambra.subasset.buys', {'step': 'secretReady'});
      final store = TradeListStore(listKey: kSubBuysKey, legacyKey: kSubBuyOldKey);
      await expectLater(store.upsert({...r, 'step': 'failed', 'wfp': null}), refused);
      await store.removeWhere((_) => true, reason: 'a sweep');
      expect(jsonDecode(sim.enc['ambra.subasset.buys']!), hasLength(1), reason: 'a sweep removes only this wallet\'s');
      await SubBuyStore.pruneSettled();
      expect(jsonDecode(sim.enc['ambra.subasset.buys']!), hasLength(1));
    });

    test('the stale Lightning trades\' sweep', () async {
      theirs('ambra.ln.takes', {'state': 'paying', 'side': 'buy', 'asset': 'ab' * 32, 'assetAtoms': '1', 'quoteAtoms': '1', 'startedMs': 1});
      final verdicts = await LnTakeService.resolveStaleAll(nowMs: 1 << 40);
      expect(verdicts, isEmpty, reason: 'another wallet\'s take is not this wallet\'s to resolve');
      expect(jsonDecode(sim.enc['ambra.ln.takes']!), hasLength(1));
    });

    test('a channel move', () async {
      sim.enc[kChannelMovesKey.name] = jsonEncode([
        {'id': 'move:x', 'chain': 'btc', 'ticker': 'BTC', 'amountAtoms': '1', 'nodeKey': 'btc:x', 'startedMs': 1,
          'wfp': HiddenAssets.fingerprintOf(_removed)},
      ]);
      await expectLater(ChannelMoveStore.remove('move:x', reason: 'test'), refused);
      expect(await ChannelMoveStore.list(), hasLength(1));
    });
  });
}
