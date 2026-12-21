import 'package:flutter/foundation.dart';

import '../rust/api.dart' as core;

/// Shared Bitcoin parent-chain state.
///
/// Holds the last scan result and the cross-chain **unified** next-unused receive
/// index. The wallet's single `tb1` address serves both chains, so it cycles past
/// any index used on EITHER Bitcoin or Sequentia — discouraging (not preventing)
/// address reuse. The index is monotonic within a session: it never moves
/// backward, so a manual "New address" or a higher chain index always sticks.
class BtcState extends ChangeNotifier {
  BtcState._();
  static final BtcState instance = BtcState._();

  core.BtcBalance? last;
  int _unifiedNext = 0;
  int get unifiedNext => _unifiedNext;

  /// When the last scan of each chain finished: what a scan counts is current from then.
  DateTime? btcScanAt;
  DateTime? seqScanAt;

  int _generation = 0;

  /// Counts [reset]s: read before a chain scan and handed to [observe] with what it found.
  int get generation => _generation;

  /// The open wallet is going: its figures and its index are not the next one's, and a scan begun
  /// for it is dropped.
  void reset() {
    _generation++;
    last = null;
    _unifiedNext = 0;
    btcScanAt = null;
    seqScanAt = null;
    notifyListeners();
  }

  /// Reads the Bitcoin chain with [scan] and records it, unless the wallet was [reset] meanwhile.
  Future<void> rescan(Future<core.BtcBalance?> Function() scan) async {
    final generation = _generation;
    final btc = await scan();
    if (btc != null) observe(btc: btc, generation: generation);
  }

  /// Record a fresh scan and advance the unified index from both chains:
  /// [btc] (this scan's Bitcoin external next) and [seqNext] (the Sequentia
  /// wallet's next-unused index from `WalletSync.nextIndex`). [generation] is the
  /// [BtcState.generation] read before the scan began: a scan from before a [reset] is ignored.
  void observe({core.BtcBalance? btc, int? seqNext, required int generation}) {
    if (generation != _generation) return;
    if (btc != null) {
      last = btc;
      btcScanAt = DateTime.now();
    }
    if (seqNext != null) seqScanAt = DateTime.now();
    final btcNext = btc?.externalNext ?? last?.externalNext ?? 0;
    final candidate = [btcNext, seqNext ?? 0, _unifiedNext].reduce((a, b) => a > b ? a : b);
    final changed = candidate != _unifiedNext || btc != null;
    _unifiedNext = candidate;
    if (changed) notifyListeners();
  }

  /// Bump the unified index forward (e.g. the user requested a new address).
  void bumpTo(int index) {
    if (index > _unifiedNext) {
      _unifiedNext = index;
      notifyListeners();
    }
  }
}
