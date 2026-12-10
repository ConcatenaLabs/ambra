// What the app writes to the phone, key by key: the start and one pass of each service that keeps
// something, against an in-memory secure store and in-memory preferences. The set of keys written is
// fixed below; a change of how keys are named in code must leave it as it is.
import 'dart:convert';

import 'package:ambra/src/data/channel_move_service.dart';
import 'package:ambra/src/data/close_destinations.dart';
import 'package:ambra/src/data/dev_mode.dart';
import 'package:ambra/src/data/hidden_assets.dart';
import 'package:ambra/src/data/leaf_service.dart';
import 'package:ambra/src/data/ln_payment_limit.dart';
import 'package:ambra/src/data/ln_take_service.dart';
import 'package:ambra/src/data/lsp_bridge_service.dart';
import 'package:ambra/src/data/node_config.dart';
import 'package:ambra/src/data/placed_orders.dart';
import 'package:ambra/src/data/price_service.dart';
import 'package:ambra/src/data/reward_convert.dart';
import 'package:ambra/src/data/sbtc_peg_service.dart';
import 'package:ambra/src/data/secure_store.dart';
import 'package:ambra/src/data/site_service.dart';
import 'package:ambra/src/data/subasset_buy_service.dart';
import 'package:ambra/src/data/subasset_sell_service.dart';
import 'package:ambra/src/data/subswap_service.dart';
import 'package:ambra/src/data/trade_receipts.dart';
import 'package:ambra/src/data/trade_slots.dart';
import 'package:ambra/src/data/wallet_cache.dart';
import 'package:ambra/src/data/wallet_repository.dart';
import 'package:ambra/src/data/xchain_swap_service.dart';
import 'package:ambra/src/data/xr_swap_service.dart';
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/android_fss_sim.dart';
import 'support/test_wallet.dart';

/// The core, for the calls the pass makes that only hand it a setting.
class _Core implements RustLibApi {
  @override
  dynamic noSuchMethod(Invocation i) => Future<void>.value();
}

/// Every key the pass below writes (the wallet's fingerprint shown as `<fp>`).
const kKeysWritten = <String>{
  'prefs ambra.cache.balances',
  'prefs ambra.cache.btcsats',
  'prefs ambra.cache.receivecode',
  'prefs ambra.cache.txs',
  'prefs ambra.hidden.<fp>',
  'prefs ambra.leaves.care_at',
  'prefs ambra.ln.closeTo.v1',
  'prefs ambra.ln.daily_limit_ref',
  'prefs ambra.ln.history',
  'prefs ambra.mode.<fp>',
  'prefs ambra.oamp.transfers',
  'prefs ambra.rewardConvert.<fp>',
  'prefs ambra.sbtc.pegpending',
  'prefs ambra.secureHas.ambra.dex.placed',
  'prefs ambra.secureHas.ambra.dex.receipts',
  'prefs ambra.secureHas.ambra.ln.channelMoves',
  'prefs ambra.secureHas.ambra.xchain.active',
  'prefs ambra.storage.failures.store',
  'prefs ambra.storage.oneModeDone',
  'prefs ambra.storage.walletPresent',
  'secure ambra.bridges',
  'secure ambra.dex.placed',
  'secure ambra.dex.receipts',
  'secure ambra.ln.channelMoves',
  'secure ambra.ln.takes',
  'secure ambra.lock.enabled',
  'secure ambra.mnemonic',
  'secure ambra.node.origin',
  'secure ambra.node.pass',
  'secure ambra.node.token',
  'secure ambra.node.user',
  'secure ambra.refccy',
  'secure ambra.sites.<fp>',
  'secure ambra.storage.oneModeCheck',
  'secure ambra.subasset.buys',
  'secure ambra.subasset.sells',
  'secure ambra.subswaps',
  'secure ambra.subswaps.foundAgain',
  'secure ambra.xchain.active',
  'secure ambra.xrswaps',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.initMock(api: _Core()));

  test('the start and one pass of each service write exactly the keys they always wrote', () async {
    SharedPreferences.setMockInitialValues({});
    final sim = AndroidFssSim()..install();
    TradeListStore.mirror = MemMirror();
    TradeListStore.kept = MemMirror();
    SecureSession.reset();
    final written = <String>{};
    final failed = <String>[];
    Future<void> step(String name, Future<void> Function() run) async {
      try {
        await run();
      } catch (e) {
        failed.add('$name: ${'$e'.split('\n').first}');
      }
      final p = await SharedPreferences.getInstance();
      written
        ..addAll([for (final k in p.getKeys()) 'prefs $k'])
        ..addAll([
          for (final l in sim.log)
            if (l.startsWith('write ')) 'secure ${l.split(' ').last}',
        ]);
    }

    final repo = WalletRepository.instance;
    // What an earlier version left, there before this version's first start: a finished record in a
    // list, and an old single-record key.
    sim.enc['ambra.subswaps'] = jsonEncode([{'id': 'old', 'buy': true, 'state': 'settled'}]);
    sim.enc['ambra.subswap.active'] = jsonEncode({'buy': true, 'state': 'claiming'});
    await step('first start', repo.load);
    await step('new wallet', () => repo.persistNewWallet(kTestPhrase));
    await step('start with a wallet', repo.load);
    await step('the upgrade', oneModeUpgrade);
    await step('owners', () => stampOwners());
    await step('the next start, which finds the upgrade done', () async {
      await repo.load();
      await oneModeUpgrade();
    });
    await step('app lock', () => repo.setLockEnabled(true));
    await step('mode', () async {
      await DevMode.instance.loadFor(kTestPhrase);
      await DevMode.instance.set(true);
    });
    await step('hidden assets', () async {
      await HiddenAssets.instance.loadFor(kTestPhrase);
      await HiddenAssets.instance.setHidden('ab' * 32, true);
    });
    await step('close destinations', () => CloseDestinations.add('btc:x', '0014${'11' * 20}'));
    await step('payment limit', () => LnPaymentLimit.instance.set(1000));
    await step('reference currency', () => PriceService.instance.setRef('EUR'));
    await step('node', () => NodeConfig.instance.setOrigin('https://node.example', token: 't', user: 'u', pass: 'p'));
    await step('node reset', NodeConfig.instance.resetToDefault);
    await step('reward conversion', () async {
      await RewardConvert.instance.loadFor(kTestPhrase);
      await RewardConvert.instance.save();
    });
    await step('wallet cache', () async {
      await WalletCache.saveBtc('1000');
      await WalletCache.saveBalances(const []);
      await WalletCache.saveTxs(const []);
      await WalletCache.saveOampTransfers(const []);
      await WalletCache.saveLnHistory(const [{'id': 'x'}]);
      await WalletCache.saveReceiveCode({'a': 'b'});
    });
    await step('tree wallet clocks', () async {
      await LeafService.setCareClock(DateTime.utc(2030));
      await LeafService.scanNext();
    });
    await step('receipts', () => TradeReceipts.log(id: 'r1', title: 'A trade', status: 'done'));
    await step('site pairings', () => SecureSiteStore().save(const []));
    await step('a submarine swap', () => SubswapStore.save(SubswapRecord(
          id: 's1', buy: true, state: SubState.verified, asset: 'ab' * 32, assetAtoms: BigInt.one,
          btcSats: BigInt.one, offerId: 'o', makerPubkey: '02aa')));
    await step('a sub-asset buy', () => SubBuyStore.save(SubBuyRecord.fromJson({
          'id': 'b1', 'step': 'holding', 'asset': 'ab' * 32, 'ticker': 'EURX', 'preimage': 'cd' * 32,
          'hashHex': 'ef' * 32, 'nodeKey': 'seq:x', 'redeem': '', 'p2sh': '', 'p2shSpk': '', 'tBtc': 1,
          'btcSats': '1', 'assetAtoms': '1', 'makerClaimPub': '', 'refundPub': '', 'offerId': '', 'makerPubkey': ''})));
    await step('a sub-asset sale', () => SubSellStore.save(
        SubSellRecord.fromJson({'id': 'l1', 'step': 'claiming', 'asset': 'ab' * 32, 'ticker': 'EURX'})));
    await step('a bridge', () => LspBridgeStore.save(LspBridgeRecord(
          id: 'g1', state: BridgeState.confirming, asset: 'ab' * 32, assetAtoms: BigInt.one, btcSats: BigInt.one,
          offerId: 'o', makerPubkey: '02aa', hashHex: 'ef' * 32, preimageHex: 'cd' * 32, startedMs: 1)));
    await step('a cross-rail swap', () => XrSwapStore.save(XrSwapRecord.fromJson({
          'id': 'x1', 'step': 'seqFunded', 'offerId': 'o', 'makerPubkey': '02aa', 'seqAsset': 'ab' * 32,
          'seqAmount': '1', 'btcAmount': '1', 'feeBtc': '1', 'hashHex': 'ef' * 32, 'makerSeqClaimPub': '',
          'makerBtcRefundPub': '', 'takerBtcClaimPub': '', 'takerSeqRefundPub': '', 'btcLocktime': 1,
          'seqLocktime': 1, 'btcLegTxid': '', 'btcLegVout': 0, 'btcLegAmount': '1', 'btcLegRedeemScript': '',
          'btcP2shSpkHex': '', 'startedMs': 1})));
    await step('a Lightning take', () => LnTakeStore.save(LnTakeRecord.fromJson({'id': 't1', 'state': 'failed'})));
    await step('a placed order', () => PlacedOrders.put(PlacedCovenant.fromJson({
          'covTxid': '', 'covVout': -1, 'pay': 'aa', 'receive': 'bb', 'sellAtoms': '1', 'recvAtoms': '2',
          'makerIndex': 7, 'covenantSpkHex': '51', 'preparedJson': '{}', 'expiryLocktime': 5, 'posted': false,
          'createdMs': 1})));
    await step('a channel move', () => ChannelMoveStore.put(ChannelMove.fromJson({
          'id': 'move:1', 'chain': 'btc', 'ticker': 'BTC', 'amountAtoms': '5000', 'nodeKey': 'btc:x', 'startedMs': 1})));
    await step('a cross-chain swap', () => XchainStore.save(XchainSwapRecord.fromJson({
          'step': 'secretReady', 'seqAsset': 'ab' * 32, 'seqAmount': '1000', 'btcAmount': '5000', 'feeBtc': '300',
          'secretHex': 'cd' * 32, 'hashHex': 'bb' * 32, 'seqClaimPub': '02${'11' * 32}', 'btcRefundPub': '02aa',
          'makerBtcClaimPub': '02${'22' * 32}', 'makerSeqRefundPub': '02${'33' * 32}', 'btcLocktime': 200,
          'seqLocktime': 300, 'quoteId': 'q', 'btcRedeemScript': '', 'btcP2shAddress': '', 'btcP2shSpkHex': '',
          'btcFundingTxid': 'f0' * 32})));
    await step('a peg-in', () => PegPendingStore.upsert(PegPending.fromJson({'id': 'p1', 'seqAddr': 'tex1q',
          'depositAddr': 'tb1q', 'btcSats': 1, 'assetHex': 'ab' * 32, 'assetAtoms': 1, 'sbtcHex': 'cd' * 32})));
    await step('the store failing to open', () async => FailureLedger.failed('store'));
    await step('wallet removed', repo.removeWallet);

    final fp = HiddenAssets.fingerprintOf(kTestPhrase);
    final keys = {for (final k in written) k.replaceAll(fp, '<fp>')};
    // ignore: avoid_print
    print('KEYS ${keys.length}\n${(keys.toList()..sort()).join('\n')}\nSTEPS THAT FAILED\n${failed.join('\n')}');
    expect(keys, kKeysWritten);
  });
}
