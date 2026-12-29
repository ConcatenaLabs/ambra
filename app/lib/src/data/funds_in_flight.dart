// funds_in_flight.dart: the records with funds in flight, read from each store by its own rule. While any
// exists, the wallet that drives them is not exchanged for another (design: "Ambra for Android: where the
// recovery phrase and the records are kept", §5.9): records carry no owner, so a resumed record is driven by
// the wallet that is open, as in the released app.

import 'app_store.dart';
import 'channel_move_service.dart';
import 'ln_take_service.dart';
import 'lsp_bridge_service.dart';
import 'paylock_service.dart';
import 'placed_orders.dart';
import 'subasset_buy_service.dart';
import 'subasset_sell_service.dart';
import 'subswap_service.dart';
import 'xchain_swap_service.dart';
import 'xr_swap_service.dart';

String _short(String id) => id.length <= 10 ? id : id.substring(0, 10);

/// Wall-clock milliseconds used to judge whether a persisted pure-LN take can still be racing a live
/// LSP POST (within [kLnLspTimeoutMs]). Tests may override this or pass `nowMs` directly.
int Function() fundsInFlightNowMs = () => DateTime.now().millisecondsSinceEpoch;

/// One line per record with funds in flight. A store that cannot be read is a line too: what it holds is
/// not known, so it is never taken as nothing.
Future<List<String>> fundsInFlight({int Function()? nowMs}) async {
  final clockMs = (nowMs ?? fundsInFlightNowMs)();
  final out = <String>[];
  Future<void> each(String what, Future<Iterable<String>> Function() read) async {
    try {
      out.addAll(await read());
    } catch (_) {
      out.add('$what: could not be read');
    }
  }

  await each('Asset purchases', () async => [for (final r in await SubBuyStore.loadAll()) if (r.inFlight) 'An asset purchase (${_short(r.id)})']);
  await each('Asset sales', () async => [for (final r in await SubSellStore.loadAll()) if (r.inFlight) 'An asset sale (${_short(r.id)})']);
  await each('Swaps', () async => [for (final r in await SubswapStore.loadAll()) if (!r.terminal) 'A swap (${_short(r.id)})']);
  await each('Bitcoin swaps', () async => [for (final r in await XrSwapStore.inFlightWithFunds()) 'A bitcoin swap (${_short(r.id)})']);
  await each('Bitcoin swaps', () async => [for (final r in await AppPayLockStore.underWay()) 'A bitcoin swap (${_short('${r['id']}')})']);
  await each('Lightning transfers', () async => [for (final r in await LspBridgeStore.inFlightWithFunds()) 'A Lightning transfer (${_short(r.id)})']);
  await each(
    'Lightning swaps',
    () async => [
      for (final r in await LnTakeStore.loadAll())
        if (!r.failed && (r.startedMs <= 0 || (clockMs - r.startedMs) < kLnLspTimeoutMs))
          'A Lightning swap (${_short(r.id)})',
    ],
  );
  await each('Channel moves', () async => [for (final r in await ChannelMoveStore.list()) 'A channel move (${_short(r.id)})']);
  await each('Resting orders', () async => [for (final r in await PlacedOrders.list()) 'A resting order (${_short(r.covTxid)})']);
  await each('The cross-chain swap', () async {
    final r = await XchainStore.inFlightWithFunds();
    return [if (r != null) 'A cross-chain swap (${_short(r.hashHex)})'];
  });
  await each('An earlier reverse swap', () async {
    final active = await AppStore.instance.read('ambra.xchain.reverse.active');
    final orphan = await AppStore.instance.read('ambra.xchain.reverse.orphaned');
    return [
      if (active != null && active.isNotEmpty) 'An earlier reverse swap in progress',
      if (orphan != null && orphan.isNotEmpty) 'An earlier reverse swap waiting for recovery',
    ];
  });
  return out;
}
