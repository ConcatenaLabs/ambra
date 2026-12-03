// No resume reads a found-again list. Behaviour, not text: every found-again list is seeded, every
// resume the app runs by itself is driven, and the test fails on any found-again read that reaches the
// secure store's channel, however its key was spelled.

import 'dart:convert';

import 'package:ambra/src/data/channel_move_service.dart';
import 'package:ambra/src/data/ln_take_service.dart';
import 'package:ambra/src/data/lsp_bridge_service.dart';
import 'package:ambra/src/data/placed_orders.dart';
import 'package:ambra/src/data/sbtc_peg_service.dart';
import 'package:ambra/src/data/secure_store.dart';
import 'package:ambra/src/data/subasset_buy_service.dart';
import 'package:ambra/src/data/subasset_sell_service.dart';
import 'package:ambra/src/data/subswap_service.dart';
import 'package:ambra/src/data/trade_slots.dart';
import 'package:ambra/src/data/wallet_repository.dart';
import 'package:ambra/src/data/xr_swap_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/android_fss_sim.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('driving every resume reads no found-again list', () async {
    SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true});
    final sim = AndroidFssSim()..install();
    TradeListStore.mirror = MemMirror();
    SecureSession.reset();
    sim.enc['ambra.mnemonic'] = 'test phrase';
    for (final k in FoundAgainStore.listKeys) {
      sim.enc[foundAgainKey(k).name] = jsonEncode([
        {'id': 'x-$k', 'state': 'claiming', 'buy': true},
      ]);
    }
    await WalletRepository.instance.load();
    expect(SecureSession.degraded, isFalse);
    sim.reads.clear();
    // Each drive may fail further on (no network, no core here); what it read before that is what counts.
    final drives = <Future<Object?> Function()>[
      SubswapService.resume,
      SubassetBuyService.resume,
      SubassetSellService.resume,
      XrSwapService.resume,
      LspBridgeService.resume,
      LnTakeService.resolveStaleAll,
      ChannelMoveService.resume,
      ChannelMoveService.recoverFromNodes,
      () => SbtcPegService.resumePegIns(mnemonic: 'test phrase', tipHeight: 1, nextMakerIndex: () => 1),
      PlacedOrders.resolveUnfunded,
    ];
    for (final d in drives) {
      try {
        await d();
      } catch (_) {}
    }
    expect(sim.reads, isNotEmpty, reason: 'the resumes read their own lists');
    expect(sim.reads.where((k) => k.toLowerCase().contains('foundagain')), isEmpty);
    // The seeded records are all still there, untouched.
    expect((await FoundAgainStore.all()).length, FoundAgainStore.listKeys.length);
  });
}
