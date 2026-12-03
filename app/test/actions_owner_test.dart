// Every action that takes a stored record and acts on it refuses another wallet's record, as every
// resume skips it: nothing is driven, settled, claimed, refunded, removed or abandoned for a wallet that
// is not the open one.
import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/channel_move_service.dart';
import 'package:ambra/src/data/hidden_assets.dart';
import 'package:ambra/src/data/ln_take_service.dart';
import 'package:ambra/src/data/lsp_bridge_service.dart';
import 'package:ambra/src/data/placed_orders.dart';
import 'package:ambra/src/data/secure_store.dart';
import 'package:ambra/src/data/subasset_buy_service.dart';
import 'package:ambra/src/data/subasset_sell_service.dart';
import 'package:ambra/src/data/subswap_service.dart';
import 'package:ambra/src/data/trade_slots.dart';
import 'package:ambra/src/data/xr_swap_service.dart';
import 'package:ambra/src/data/stored_registry.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/android_fss_sim.dart';

late AndroidFssSim sim;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    sim = AndroidFssSim()..install();
    TradeListStore.mirror = MemMirror();
    SecureSession.reset();
  });

  /// Stores one record of another wallet in [list] and returns it as stored.
  Map<String, dynamic> theirs(String list, Map<String, dynamic> fields) {
    final r = {'id': 'theirs', ...fields, 'wfp': HiddenAssets.fingerprintOf('legal winner thank year wave sausage worth useful legal winner thank yellow')};
    sim.enc[list] = jsonEncode([r]);
    return r;
  }

  final refused = throwsA(predicate((e) => e is StateError && e.message == kNotThisWalletsRecord));

  Future<void> check(String list, Map<String, dynamic> fields, Future<Object?> Function(Map<String, dynamic>) act) async {
    final r = theirs(list, fields);
    final before = sim.enc[list];
    await expectLater(act(r), refused, reason: list);
    expect(sim.enc[list], before, reason: '$list: nothing written');
  }

  test('a sub-asset buy: fund, the swap, the drive that settles a held payment, and the refund', () async {
    final f = {'step': 'holding', 'asset': 'ab' * 32, 'ticker': 'EURX', 'preimage': 'cd' * 32, 'hashHex': 'ef' * 32,
      'nodeKey': 'seq:x', 'redeem': '', 'p2sh': '', 'p2shSpk': '', 'tBtc': 1, 'btcSats': '1', 'assetAtoms': '1',
      'makerClaimPub': '', 'refundPub': '', 'offerId': '', 'makerPubkey': ''};
    SubBuyRecord rec(Map<String, dynamic> r) => SubBuyRecord.fromJson(r);
    await check('ambra.subasset.buys', f, (r) => SubassetBuyService.fund(rec(r)));
    await check('ambra.subasset.buys', f, (r) => SubassetBuyService.pollFundAndSwap(rec(r)));
    await check('ambra.subasset.buys', f, (r) => SubassetBuyService.drive(rec(r)));
    await check('ambra.subasset.buys', f, (r) => SubassetBuyService.refund(rec(r)));
  });

  test('a sub-asset sale: the claim', () async {
    await check('ambra.subasset.sells', {'step': 'claiming', 'asset': 'ab' * 32, 'ticker': 'EURX'},
        (r) => SubassetSellService.claim(SubSellRecord.fromJson(r)));
  });

  test('a submarine swap: both runs', () async {
    final f = SubswapRecord(
      id: 'theirs', buy: true, state: SubState.verified, asset: 'ab' * 32, assetAtoms: BigInt.one,
      btcSats: BigInt.one, offerId: 'o', makerPubkey: '02aa',
    ).toJson();
    await check('ambra.subswaps', f, (r) => SubswapService.runReverseBuy(SubswapRecord.fromJson(r)));
    await check('ambra.subswaps', f, (r) => SubswapService.runSubmarineSell(SubswapRecord.fromJson(r)));
  });

  test('a bridge: the sheet\'s abandon', () async {
    final f = LspBridgeRecord(
      id: 'theirs', state: BridgeState.confirming, asset: 'ab' * 32, assetAtoms: BigInt.one, btcSats: BigInt.one,
      offerId: 'o', makerPubkey: '02aa', hashHex: 'ef' * 32, preimageHex: 'cd' * 32, startedMs: 1,
    ).toJson();
    await check('ambra.bridges', f, (r) => LspBridgeService.abandon(LspBridgeRecord.fromJson(r)));
  });

  test('a cross-rail swap: the abandon and the refund', () async {
    final f = <String, dynamic>{
      'step': 'seqFunded', 'offerId': 'o', 'makerPubkey': '02aa', 'seqAsset': 'ab' * 32, 'seqAmount': '1',
      'btcAmount': '1', 'feeBtc': '1', 'hashHex': 'ef' * 32, 'makerSeqClaimPub': '', 'makerBtcRefundPub': '',
      'takerBtcClaimPub': '', 'takerSeqRefundPub': '', 'btcLocktime': 1, 'seqLocktime': 1, 'btcLegTxid': '',
      'btcLegVout': 0, 'btcLegAmount': '1', 'btcLegRedeemScript': '', 'btcP2shSpkHex': '', 'startedMs': 1,
    };
    await check('ambra.xrswaps', f, (r) => XrSwapService.abandon(XrSwapRecord.fromJson(r)));
    await check('ambra.xrswaps', f, (r) => XrSwapService.refundSeq(XrSwapRecord.fromJson(r)));
  });

  test('a channel move: the drive', () async {
    await check(kChannelMovesKey.name, {'chain': 'btc', 'ticker': 'BTC', 'amountAtoms': '5000', 'nodeKey': 'btc:x', 'startedMs': 1},
        (r) => ChannelMoveService.drive(ChannelMove.fromJson(r)));
  });

  test('a placed order: its removal after a failed funding; a Lightning take: its dismissal', () async {
    // An order's id comes from its own fields: stored as the app stores it.
    final order = PlacedCovenant.fromJson({
      'covTxid': '', 'covVout': -1, 'pay': 'aa', 'receive': 'bb', 'sellAtoms': '1', 'recvAtoms': '2', 'makerIndex': 7,
      'covenantSpkHex': '51', 'preparedJson': '{}', 'expiryLocktime': 5, 'posted': false, 'createdMs': 1,
    });
    await check(kPlacedOrdersKey.name, order.toJson(), (r) => PlacedOrders.removeUnfunded(PlacedCovenant.fromJson(r)));
    await check('ambra.ln.takes', {'state': 'failed'}, (r) => LnTakeService.dismiss(LnTakeRecord.fromJson(r)));
  });

  test('with no wallet open, neither writer saves a record, even one already stamped', () async {
    SecureSession.walletFp = null;
    final stamped = {'id': 'pre', 'wfp': HiddenAssets.fingerprintOf('legal winner thank year wave sausage worth useful legal winner thank yellow')};
    await expectLater(TradeListStore(listKey: kSubswapsKey, legacyKey: kSubswapOldKey).upsert(stamped),
        throwsA(predicate((e) => e is StateError && e.message == kNoWalletOpen)));
    await expectLater(
        ChannelMoveStore.put(ChannelMove.fromJson({...stamped, 'chain': 'btc', 'nodeKey': 'btc:x', 'startedMs': 1})),
        throwsA(predicate((e) => e is StateError && e.message == kNoWalletOpen)));
    expect(sim.enc.containsKey(kSubswapsKey.name), isFalse);
    expect(sim.enc.containsKey(kChannelMovesKey.name), isFalse);
  });

  test('a record whose wallet cannot be told is refused with the words that say so, never "another wallet"', () async {
    // No owner field, and no key of its kind: Ambra cannot tell whose it is.
    sim.enc['ambra.subasset.sells'] = jsonEncode([{'id': 'old', 'step': 'claiming', 'asset': 'ab' * 32}]);
    await expectLater(SubSellStore.remove('old', reason: 'a card reset'),
        throwsA(predicate((e) => e is StateError && e.message == kOwnerUnknownRecord)));
    await expectLater(requireThisWallets(kSubSellsKey, 'old'),
        throwsA(predicate((e) => e is StateError && e.message == kOwnerUnknownRecord)));
  });

  test('a screen adopts as its own only what the owner rule gives the open wallet', () {
    for (final (f, key) in [
      ('lib/src/screens/subasset_sell_screen.dart', 'kSubSellsKey'),
      ('lib/src/screens/subasset_buy_screen.dart', 'kSubBuysKey'),
      ('lib/src/screens/submarine_swap_screen.dart', 'kSubswapsKey'),
    ]) {
      final src = File(f).readAsStringSync();
      expect('onlyThisWallets($key'.allMatches(src).length, 2, reason: '$f: the record opened, and the one adopted');
    }
    final swap = File('lib/src/screens/swap_screen.dart').readAsStringSync();
    for (final key in ['kSubswapsKey', 'kSubBuysKey', 'kSubSellsKey']) {
      expect(swap, contains('onlyThisWallets($key'), reason: 'the Swap tab\'s cards of $key');
    }
  });

  test('a reset that is refused says why: no button does nothing', () {
    for (final f in ['lib/src/screens/subasset_sell_screen.dart', 'lib/src/screens/subasset_buy_screen.dart',
        'lib/src/screens/xchain_swap_screen.dart']) {
      final src = File(f).readAsStringSync();
      final at = src.indexOf('Future<void> _reset() async {');
      final body = src.substring(at, src.indexOf('\n  }', at));
      expect(body, contains('catch (e)'), reason: f);
      expect(body, contains('_error = prettyErr(e)'), reason: f);
    }
  });

  test('every action on a stored record checks its owner first', () {
    // Each named action's body begins with the owner check.
    const actions = {
      'lib/src/data/subasset_buy_service.dart': ['fund(SubBuyRecord r)', 'pollFundAndSwap(SubBuyRecord r)', 'drive(SubBuyRecord r)', 'refund(SubBuyRecord r)'],
      'lib/src/data/subasset_sell_service.dart': ['claim(SubSellRecord rec)'],
      'lib/src/data/subswap_service.dart': ['abandonUnfundedSell(SubswapRecord rec, HtlcScanResult scan)', 'runReverseBuy(SubswapRecord rec,', 'runSubmarineSell(SubswapRecord rec,'],
      'lib/src/data/xr_swap_service.dart': ['refundSeq(XrSwapRecord rec)', 'abandon(XrSwapRecord record)'],
      'lib/src/data/lsp_bridge_service.dart': ['abandon(LspBridgeRecord record)'],
      'lib/src/data/channel_move_service.dart': ['drive(ChannelMove rec,'],
      'lib/src/data/placed_orders.dart': ['removeUnfunded(PlacedCovenant rec)'],
      'lib/src/data/ln_take_service.dart': ['dismiss(LnTakeRecord rec)'],
      'lib/src/screens/my_orders_screen.dart': ['_reclaim(PlacedCovenant rec)'],
    };
    for (final e in actions.entries) {
      final src = File(e.key).readAsStringSync();
      for (final sig in e.value) {
        final at = src.indexOf(sig);
        expect(at, greaterThan(0), reason: '${e.key}: $sig');
        final body = src.substring(at, src.indexOf('\n  }', at));
        final firstAct = body.indexOf('requireThisWallets(');
        expect(firstAct, greaterThan(0), reason: '${e.key}: $sig checks the owner');
        for (final effect in ['Store.save(', 'Store.put(', '.remove', 'core.', 'LspClient.', 'connectNode(']) {
          final i = body.indexOf(effect);
          if (i > 0) expect(i, greaterThan(firstAct), reason: '${e.key}: $sig acts before the check ($effect)');
        }
      }
    }
  });
}
