import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'app_store.dart';

import 'api_client.dart';
import 'format.dart';

/// Wallet-wide reference-currency valuation. Prices are USD-base from /prices;
/// the user picks a reference (USD, BTC, or any priced ticker) and every amount
/// is shown ≈ in it. Display-only — never a fee rate.
class PriceService extends ChangeNotifier {
  PriceService({Future<PriceFeed> Function()? fetchPrices}) : _fetchPrices = fetchPrices ?? ApiClient.prices;
  static final PriceService instance = PriceService();

  final Future<PriceFeed> Function() _fetchPrices;
  Set<String> _aliases = {};

  static const _kRef = 'ambra.refccy';
  Map<String, double> _prices = {}; // TICKER(upper) -> USD price
  String _ref = 'USD';

  String get ref => _ref;
  bool get hasPrices => _prices.isNotEmpty;

  /// The saved reference currency could not be read: 'USD' is shown meanwhile, and nothing is written
  /// over the saved one until the person chooses again.
  bool refUnreadable = false;

  Future<void> load() async {
    try {
      _ref = (await AppStore.instance.read(_kRef)) ?? 'USD';
      refUnreadable = false;
    } on StoreUnreadable {
      _ref = 'USD';
      refUnreadable = true;
    }
    await refreshPrices();
  }

  Future<void> refreshPrices() async {
    try {
      final feed = await _fetchPrices();
      _prices = feed.prices;
      _aliases = feed.aliases;
    } catch (_) {/* keep last-good */}
    notifyListeners();
  }

  Future<void> setRef(String r) async {
    // The person's new choice over a saved one that did not read: that one is kept aside, never deleted.
    if (refUnreadable) await AppStore.instance.setAside(_kRef);
    _ref = r;
    await AppStore.instance.write(_kRef, r);
    notifyListeners();
  }

  List<String> refOptions() {
    // 'BTC' is offered explicitly below; drop the feed's own tBTC key so Bitcoin
    // isn't listed twice. Feed aliases remain priced, including saved references,
    // but aren't offered as additional reference currencies.
    final tickers = _prices.keys
        .where((t) => t != 'USD' && t != 'BTC' && t != 'TBTC' && t != 'WBTC' && !_aliases.contains(t))
        .toList()..sort();
    return ['USD', 'BTC', ...tickers];
  }

  double? _priceUsd(String ticker) {
    final t = ticker.toUpperCase();
    if (_prices.containsKey(t)) return _prices[t];
    if (t == 'TSEQ' || t == 'SEQ') return _prices['SEQ'];
    // Parent-chain Bitcoin is priced under tBTC (testnet Bitcoin) on /prices
    // (the key is uppercased to TBTC on load). Accept every Bitcoin alias.
    if (t == 'BTC' || t == 'WBTC' || t == 'TBTC') return _prices['TBTC'];
    return _prices[t];
  }

  /// The price of [ticker] in US dollars, the reference unit of the node's fee exchange rates on
  /// the testnet; null when the feed has none.
  double? usdPrice(String ticker) => _priceUsd(ticker);

  double? _refPriceUsd() {
    if (_ref == 'USD') return 1.0;
    if (_ref == 'BTC') return _priceUsd('BTC');
    return _priceUsd(_ref);
  }

  /// Numeric value of an asset amount in the reference currency, or null if it
  /// can't be priced. Used to total a multi-asset portfolio without privileging
  /// any single asset.
  double? refValue(String ticker, String atoms, int precision) {
    final p = _priceUsd(ticker);
    final rp = _refPriceUsd();
    if (p == null || rp == null || rp == 0) return null;
    final amt = (BigInt.tryParse(atoms) ?? BigInt.zero).toDouble() / math.pow(10, precision);
    return amt * p / rp;
  }

  /// The atom amount of [ticker] worth [refAmount] units of the reference currency — the INVERSE of
  /// [refValue]. Lets a user enter size in their chosen reference currency (USD / BTC / chosen) and have it
  /// converted to the asset amount (spec §6.2, priority A). Rounds to the nearest atom; returns null when
  /// the asset can't be priced or the input is non-positive / non-finite.
  BigInt? atomsForRef(String ticker, double refAmount, int precision) {
    if (!refAmount.isFinite || refAmount <= 0) return null;
    final p = _priceUsd(ticker);
    final rp = _refPriceUsd();
    if (p == null || rp == null || p == 0) return null;
    final amt = refAmount * rp / p; // whole units of the asset
    final atoms = (amt * math.pow(10, precision)).round();
    return atoms > 0 ? BigInt.from(atoms) : null;
  }

  /// "≈ 1.23 USD" for an asset amount, or null if it can't be priced.
  String? approx(String ticker, String atoms, int precision) {
    final v = refValue(ticker, atoms, precision);
    return v == null ? null : '≈ ${_fmt(v)} $_ref';
  }

  /// Format a reference-currency value (digits only; caller appends [ref]).
  String fmtRef(double v) => _fmt(v);

  String _fmt(double v) {
    final abs = v.abs();
    final digits = abs >= 1000
        ? 0
        : abs >= 1
            ? 2
            : abs >= 0.01
                ? 4
                : 6;
    // Thousands-separate the whole part (e.g. 64,793.75) so large values read
    // clearly; keep the fractional part as-is. Sign handled separately since the
    // grouper takes unsigned digit strings.
    final s = abs.toStringAsFixed(digits);
    final dot = s.indexOf('.');
    final grouped = dot < 0
        ? groupThousands(s)
        : '${groupThousands(s.substring(0, dot))}${s.substring(dot)}';
    return v < 0 ? '-$grouped' : grouped;
  }
}
