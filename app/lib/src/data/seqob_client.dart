import 'dart:convert';

import 'package:http/http.dart' as http;

import '../rust/api.dart' as core;
import 'config.dart';
import 'seqdex_client.dart' show pick, Market;

/// A resting same-chain offer on the SeqOB order-book relay — either a funded
/// passive covenant SELL or an interactive online maker's `same_chain` offer.
/// For covenant offers, the raw JSON is kept so the covenant terms can be fed
/// verbatim into the covenant FILL FFI. Every offer carries a locally-checked
/// `verified` flag (the relay is untrusted; signatures are validated in Rust).
class SeqObOffer {
  SeqObOffer({
    required this.raw,
    required this.offerId,
    required this.baseAsset,
    required this.quoteAsset,
    required this.tradeDir,
    required this.baseAtoms,
    required this.wantAtoms,
    required this.minLot,
    required this.covenant,
    required this.makerPubkey,
    required this.verified,
    this.confidential = false,
    String? offerAsset,
    String? wantAsset,
    BigInt? signedOfferAtoms,
    BigInt? signedWantAtoms,
    BigInt? signedBaseAtoms,
    BigInt? activeBaseAtoms,
    this.sameChain,
    this.allowPartial = true,
    BigInt? minFill,
    this.expiresAtUnix = 0,
  })  : offerAsset = (offerAsset != null && offerAsset.isNotEmpty) ? offerAsset : baseAsset,
        wantAsset = (wantAsset != null && wantAsset.isNotEmpty) ? wantAsset : quoteAsset,
        signedOfferAtoms = signedOfferAtoms ?? baseAtoms,
        signedWantAtoms = signedWantAtoms ?? wantAtoms,
        signedBaseAtoms = signedBaseAtoms ?? baseAtoms,
        activeBaseAtoms = activeBaseAtoms ?? (signedBaseAtoms ?? baseAtoms),
        minFill = minFill ?? BigInt.zero;

  final Map<String, dynamic> raw;
  final String offerId;
  final String baseAsset; // pair.base_asset (the relay market's base asset)
  final String quoteAsset; // pair.quote_asset (the relay market's quote asset)
  final String offerAsset; // the asset the maker GIVES (what the taker RECEIVES)
  final String wantAsset; // the asset the maker WANTS (what the taker PAYS)
  final int tradeDir; // 1 = SELL, 2 = BUY
  final BigInt baseAtoms; // available RECEIVE atoms (scaled to activeBaseAtoms)
  final BigInt wantAtoms; // corresponding PAY atoms for the available receive size
  final BigInt signedOfferAtoms; // signed offer_amount (maker gives, full offer)
  final BigInt signedWantAtoms; // signed want_amount (maker wants, full offer)
  final BigInt signedBaseAtoms; // signed base_amount (in pair.base_asset units)
  final BigInt activeBaseAtoms; // remaining fillable amount in pair.base_asset units (from relay statuses)
  final BigInt minLot; // min fillable receive lot (covenant min_lot or interactive equivalent)
  final Map<String, dynamic>? covenant; // CovenantTerms sub-object (or null)
  final Map<String, dynamic>? sameChain; // SameChainTerms sub-object (or null)
  final bool allowPartial; // false => whole-offer-only (all-or-nothing)
  final BigInt minFill; // interactive min_fill in pair.base_asset units (0 = none)
  final int expiresAtUnix; // unix seconds (0 = no relay expiry)
  final String makerPubkey;
  final bool verified;

  /// Field-19 book-namespace tag: a blinded (confidential) resting offer whose
  /// both legs settle confidentially. A confidential offer rests as an interactive
  /// intent (NOT a covenant — a covenant FILL introspects EXPLICIT amounts, which
  /// CT cannot satisfy), so it carries no on-chain covenant to permissionlessly
  /// lift. See [SeqObClient.fetchBook] and the swap screen's Blinded book.
  final bool confidential;

  /// Whether the relay market's `pair.base_asset` is the asset the taker receives
  /// (`offer_asset`). False for a BUY offer on the reversed market orientation.
  bool get baseIsReceive => baseAsset.toLowerCase() == offerAsset.toLowerCase();

  /// Pay atoms per 1 receive atom (the exact signed rate a taker pays). Lower = cheaper.
  double get priceAtomsPerBase {
    if (signedOfferAtoms > BigInt.zero) {
      return signedWantAtoms.toDouble() / signedOfferAtoms.toDouble();
    }
    return baseAtoms > BigInt.zero ? wantAtoms.toDouble() / baseAtoms.toDouble() : 0;
  }

  /// A funded, on-chain covenant this wallet can permissionlessly fill.
  bool get isFillableCovenant =>
      covenant != null && (pick(covenant, ['covenant_txid', 'covenantTxid'])?.toString().isNotEmpty ?? false);

  /// A live-maker interactive same-chain offer lifted through the relay courier
  /// (`seqdex_build_swap_request` / `seqdex_sign_accept`). Excludes covenants,
  /// cross-chain, Lightning, Simplicity, leaf-resting, restricted, and blinded offers.
  bool get isInteractiveSameChain {
    if (isFillableCovenant || confidential) return false;
    if (_hasIncompatibleSameChainSettlement(raw)) return false;
    final sc = sameChain;
    if (sc == null) return false;
    final recvAddr = '${pick(sc, ['maker_recv_address', 'makerRecvAddress']) ?? ''}';
    return recvAddr.isNotEmpty && makerPubkey.isNotEmpty && offerId.isNotEmpty;
  }

  /// The covenant terms JSON (bytes fields normalized to HEX) for the FILL FFI.
  String get covenantTermsJson => jsonEncode(_covenantHexNormalized(covenant ?? const {}));
}

bool _hasIncompatibleSameChainSettlement(Map<String, dynamic> raw) {
  for (final k in const [
    'cross_chain',
    'crossChain',
    'lightning',
    'Lightning',
    'covenant',
    'Covenant',
    'simplicity_covenant',
    'simplicityCovenant',
    'resting_leaf',
    'restingLeaf',
    'restricted',
    'Restricted',
    'gated_order',
    'gatedOrder',
  ]) {
    if (raw[k] != null) return true;
  }
  return false;
}

/// A book snapshot for one pair, sorted best-price-first (cheapest base to buy).
class OrderBook {
  OrderBook(this.baseAsset, this.quoteAsset, this.offers);
  final String baseAsset;
  final String quoteAsset;
  final List<SeqObOffer> offers; // fillable covenant SELLs, cheapest first

  bool get isEmpty => offers.isEmpty;

  /// The best (cheapest) resting offer, or null on an empty book.
  SeqObOffer? get best => offers.isEmpty ? null : offers.first;

  /// Total base atoms available to buy across the book.
  BigInt get depthBaseAtoms => offers.fold(BigInt.zero, (a, o) => a + o.baseAtoms);
}

/// A resting CROSS (BTC<->asset) offer on the relay order book. [makerSellsAsset] true = the maker gives
/// the asset for BTC (a taker BUYS the asset with Bitcoin); false = the maker gives BTC (a taker SELLS
/// the asset for Bitcoin). Lifted interactively via the courier; now rests durably on the relay.
class CrossOffer {
  CrossOffer({
    required this.offerId,
    required this.seqAsset,
    required this.makerSellsAsset,
    required this.assetAtoms,
    required this.btcSats,
    required this.makerPubkey,
    this.verified = false,
    this.interactive = false,
    this.btcLn = false,
    this.assetOnchain = true,
  });
  final String offerId;
  final String seqAsset;
  final bool makerSellsAsset;
  final BigInt assetAtoms;
  final BigInt btcSats;
  final String makerPubkey;
  final bool verified; // maker signature checked in Rust; crossBook only returns verified offers

  /// The maker's SIGNED settlement capabilities (unified-book meta.caps), read by [chooseSettlementPath]
  /// to route a rail crossing: [interactive] = the maker is online + speaks the courier — this defaults
  /// FALSE when the signed caps OMIT it, so a P2P submarine is routed ONLY when interactive is EXPLICITLY
  /// signed true (mirror the web, where caps.interactive undefined routes to the honest-disabled LSP
  /// leg-bridge, NEVER to a P2P submarine); [btcLn] = the maker can itself accept BTC over Lightning (the
  /// signal that promotes a submarine crossing to a DIRECT peer-to-peer path instead of the LSP leg-bridge
  /// fallback); [assetOnchain] = the asset leg is a single on-chain HTLC (false when the maker rests the
  /// asset over Lightning, which makes a submarine crossing unsupported).
  final bool interactive;
  final bool btcLn;
  final bool assetOnchain;

  /// BTC sats per 1 asset atom (the price). Lower = cheaper asset.
  double get btcPerAssetAtom => assetAtoms > BigInt.zero ? btcSats.toDouble() / assetAtoms.toDouble() : 0;
}

/// One executed trade from the relay's `/trades` feed (a completed same-chain
/// fill). `price` is quote-per-base atoms as the relay recorded it; `size` is in
/// base atoms; `ts` is unix seconds. The frame (which asset is base) is the pair
/// the caller queried — a pair has ONE canonical direction, so a feed is either
/// canonical or its inverse (the caller inverts prices when it queried the flip).
class SeqObTrade {
  SeqObTrade({required this.price, required this.size, required this.ts});
  final double price; // quote atoms per 1 base atom, as recorded
  final BigInt size; // base atoms traded
  final int ts; // unix seconds
}

/// One OHLCV candle from the relay's `/candles` feed. `o/h/l/c` are quote-per-base
/// prices; `v` is volume in the base (size) asset's atoms; `t` is the bucket start
/// (unix seconds). Same one-canonical-direction rule as [SeqObTrade].
class SeqObCandle {
  SeqObCandle({required this.t, required this.o, required this.h, required this.l, required this.c, required this.v});
  final int t;
  final double o, h, l, c;
  final BigInt v;
}

/// Thin HTTP client for the SeqOB relay (grpc-gateway REST under [Backend.seqob]).
/// All signing/verification is delegated to the ambra_core FFIs so the bytes match
/// the Go relay; this client is pure transport + parsing.
class SeqObClient {
  SeqObClient._();

  static Future<Map<String, dynamic>> _get(String path) async {
    final r = await http
        .get(Uri.parse('${Backend.seqob}$path'), headers: {...Backend.authHeaders})
        .timeout(const Duration(seconds: 30));
    return _decode(r);
  }

  static Future<Map<String, dynamic>> _post(String path, Map<String, dynamic> body) async {
    final r = await http
        .post(Uri.parse('${Backend.seqob}$path'),
            headers: {'Content-Type': 'application/json', ...Backend.authHeaders}, body: jsonEncode(body))
        .timeout(const Duration(seconds: 30));
    return _decode(r);
  }

  static Map<String, dynamic> _decode(http.Response r) {
    Map<String, dynamic> j;
    try {
      j = r.body.isNotEmpty ? jsonDecode(r.body) as Map<String, dynamic> : <String, dynamic>{};
    } catch (_) {
      j = {'_raw': r.body};
    }
    if (r.statusCode != 200) {
      throw Exception('${pick(j, ['message', 'error']) ?? j['_raw'] ?? 'HTTP ${r.statusCode}'}');
    }
    return j;
  }

  /// Fetch the order book for buying [baseAsset] (what the taker receives) by
  /// paying [quoteAsset] (what the taker pays), verified locally and sorted
  /// cheapest-first.
  ///
  /// Queries both relay market orientations (`base/quote` and `quote/base`) because
  /// interactive makers can rest SELL offers on `base/quote` OR BUY offers on
  /// `quote/base` that both sell [baseAsset] for [quoteAsset]. Remaining sizes are
  /// taken from the relay's `statuses` (`active_amount`), so partially filled offers
  /// are never over-requested.
  ///
  /// Default (Unblinded book): keeps both funded fillable covenant offers and
  /// signature-verified interactive same-chain (`same_chain`) offers; drops expired,
  /// zero-amount, unverified interactive, cross-chain, Lightning, leaf-resting,
  /// Simplicity, restricted, and confidential offers.
  ///
  /// `confidential: true` (Blinded book): requests the relay's segregated
  /// confidential namespace (`?confidential=1`) and keeps confidential offers.
  static Future<OrderBook> fetchBook(
    String baseAsset,
    String quoteAsset, {
    bool confidential = false,
    Future<http.Response> Function(Uri url)? get,
    Future<bool> Function(Map<String, dynamic> offer)? verifyOffer,
    int? nowUnix,
  }) async {
    final q = confidential ? '?confidential=1' : '';
    final paths = <String>[
      '/v1/market/$baseAsset/$quoteAsset/orderbook$q',
      if (baseAsset.toLowerCase() != quoteAsset.toLowerCase()) '/v1/market/$quoteAsset/$baseAsset/orderbook$q',
    ];
    final fetch = get ??
        (Uri u) => http.get(u, headers: {...Backend.authHeaders}).timeout(const Duration(seconds: 30));
    final verifier = verifyOffer ?? (Map<String, dynamic> o) => core.seqobVerifyOffer(offerJson: jsonEncode(o));

    final rawOffers = <Map<String, dynamic>>[];
    final activeByKey = <String, BigInt>{};
    Object? reachErr;
    var okCount = 0;

    for (final path in paths) {
      try {
        final r = await fetch(Uri.parse('${Backend.seqob}$path'));
        if (r.statusCode >= 400 && r.statusCode < 500) {
          // 4xx on one orientation means that direction is unknown/empty, not unreachable.
          okCount++;
          continue;
        }
        final j = _decode(r);
        okCount++;
        final statuses = (j['statuses'] as List?) ?? (j['Statuses'] as List?) ?? const [];
        for (final s in statuses) {
          if (s is! Map) continue;
          final oid = '${pick(s, ['offer_id', 'offerId']) ?? ''}';
          final mk = '${pick(s, ['maker_pubkey', 'makerPubkey']) ?? ''}'.toLowerCase();
          final act = pick(s, ['active_amount', 'activeAmount']);
          if (oid.isNotEmpty && act != null) {
            final parsed = _big(act);
            final key = '$mk:$oid';
            final prev = activeByKey[key];
            if (prev == null || parsed < prev) activeByKey[key] = parsed;
          }
        }
        final list = (j['offers'] as List?) ?? (j['Offers'] as List?) ?? const [];
        for (final e in list) {
          if (e is Map) rawOffers.add(Map<String, dynamic>.from(e));
        }
      } catch (e) {
        reachErr ??= e;
      }
    }
    if (okCount == 0 && reachErr != null) throw reachErr;

    final offers = <SeqObOffer>[];
    final seen = <String>{};
    final now = nowUnix ?? (DateTime.now().millisecondsSinceEpoch ~/ 1000);
    final wantRecv = baseAsset.toLowerCase();
    final wantPay = quoteAsset.toLowerCase();

    for (final o in rawOffers) {
      final oid = '${pick(o, ['offer_id', 'offerId']) ?? ''}';
      final mk = '${pick(o, ['maker_pubkey', 'makerPubkey']) ?? ''}'.toLowerCase();
      final dedupKey = '$mk:$oid';
      if (oid.isNotEmpty && !seen.add(dedupKey)) continue;

      // Drop offers past their relay TTL (mirrors the web's applyOffersToBook expiry filter) — an
      // expired offer can't be settled, so it must never appear in the book or be takeable.
      final exp = _big(pick(o, ['expires_at_unix', 'expiresAtUnix'])).toInt();
      if (exp > 0 && exp <= now) continue;

      final offer = await _parseOffer(
        o,
        verifyOffer: verifier,
        activeAmount: oid.isNotEmpty ? activeByKey[dedupKey] : null,
      );
      if (offer == null) continue;
      if (offer.baseAtoms <= BigInt.zero || offer.wantAtoms <= BigInt.zero) continue;
      if (offer.activeBaseAtoms <= BigInt.zero || offer.signedBaseAtoms <= BigInt.zero) continue;
      // Same-chain book excludes BTC sentinel and offers for the opposite direction or another pair.
      final oa = offer.offerAsset.toLowerCase();
      final wa = offer.wantAsset.toLowerCase();
      if (oa == 'btc' || wa == 'btc') continue;
      if (oa != wantRecv || wa != wantPay) continue;

      if (confidential) {
        // Confidential offers carry no covenant; keep verified offers tagged confidential.
        if (offer.confidential && offer.verified && !_hasIncompatibleSameChainSettlement(o)) {
          offers.add(offer);
        }
      } else if (offer.isFillableCovenant && !offer.confidential) {
        offers.add(offer);
      } else if (offer.isInteractiveSameChain && offer.verified) {
        offers.add(offer);
      }
    }
    offers.sort((a, b) => a.priceAtomsPerBase.compareTo(b.priceAtomsPerBase));
    return OrderBook(baseAsset, quoteAsset, offers);
  }

  /// The same-chain markets the covenant book quotes. This is the SOURCE OF TRUTH
  /// for the composer's asset pickers: the relay quotes resolvable registry ids
  /// (the pickers must match what the book actually trades). GET /v1/markets ->
  /// `{markets:[{pair:{base_asset,quote_asset}, ...}]}`. Never throws (returns []).
  static Future<List<Market>> markets() async {
    try {
      final j = await _get('/v1/markets');
      final list = (j['markets'] as List?) ?? (j['Markets'] as List?) ?? const [];
      final out = <Market>[];
      for (final e in list) {
        if (e is! Map) continue;
        final pr = e['pair'] ?? e['Pair'];
        final pair = pr is Map ? pr : e;
        final base = '${pick(pair, ['base_asset', 'baseAsset']) ?? ''}';
        final quote = '${pick(pair, ['quote_asset', 'quoteAsset']) ?? ''}';
        if (base.isNotEmpty && quote.isNotEmpty) out.add(Market(base, quote));
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// The Sequentia assets that have a cross-chain (BTC) market on the RELAY order book — the source of
  /// truth for BTC pairs now that the /dex RFQ daemon is retired. An asset is BTC-tradeable when the
  /// relay quotes it against BTC in either orientation. Never throws (returns []).
  static Future<List<String>> crossMarketAssets() async {
    final set = <String>{};
    for (final m in await markets()) {
      if (m.quoteAsset == 'BTC' && m.baseAsset.isNotEmpty && m.baseAsset != 'BTC') set.add(m.baseAsset);
      if (m.baseAsset == 'BTC' && m.quoteAsset.isNotEmpty && m.quoteAsset != 'BTC') set.add(m.quoteAsset);
    }
    return set.toList();
  }

  /// The resting CROSS (BTC<->asset) offers for [seqAsset] on the relay order book — both orientations
  /// (asset/BTC and BTC/asset). These carry CrossChainTerms and are lifted via the interactive courier,
  /// but they now REST DURABLY (survive the maker's WS blips), so the book shows real cross depth.
  /// Sorted cheapest-BTC-per-asset first. Never throws (returns []).
  static Future<List<CrossOffer>> crossBook(String seqAsset) async {
    final out = <CrossOffer>[];
    final nowUnix = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    for (final path in ['/v1/market/$seqAsset/BTC/orderbook', '/v1/market/BTC/$seqAsset/orderbook']) {
      try {
        final j = await _get(path);
        final list = (j['offers'] as List?) ?? (j['Offers'] as List?) ?? const [];
        for (final e in list) {
          if (e is! Map) continue;
          final o = Map<String, dynamic>.from(e);
          if (o['cross_chain'] == null && o['crossChain'] == null) continue; // cross offers only
          final exp = _big(pick(o, ['expires_at_unix', 'expiresAtUnix'])).toInt();
          if (exp > 0 && exp <= nowUnix) continue; // drop expired
          final offerAsset = '${pick(o, ['offer_asset', 'offerAsset']) ?? ''}';
          final makerSells = offerAsset != 'BTC'; // maker gives the asset -> taker BUYS it with BTC
          final assetAtoms =
              makerSells ? _big(pick(o, ['offer_amount', 'offerAmount'])) : _big(pick(o, ['want_amount', 'wantAmount']));
          final btcSats =
              makerSells ? _big(pick(o, ['want_amount', 'wantAmount'])) : _big(pick(o, ['offer_amount', 'offerAmount']));
          if (assetAtoms <= BigInt.zero || btcSats <= BigInt.zero) continue;
          // Verify the maker signature (the relay is untrusted). An unverified cross offer could let a
          // malicious relay MITM the courier by substituting its own maker_pubkey, so DROP it — mirroring
          // same-chain _parseOffer. The courier session keys off maker_pubkey, so a verified sig binds it.
          bool verified;
          try {
            verified = await core.seqobVerifyOffer(offerJson: jsonEncode(o));
          } catch (_) {
            verified = false;
          }
          if (!verified) continue;
          // The maker's SIGNED settlement caps (unified-book meta.caps), read by chooseSettlementPath to
          // route a rail crossing. CONSERVATIVE defaults when a cap is ABSENT: interactive=FALSE and
          // btc_ln=FALSE, so a P2P submarine is routed ONLY when BOTH are EXPLICITLY signed true — an offer
          // with {btc_ln:true} but no interactive (or vice-versa) honest-disables to the LSP leg-bridge
          // instead of navigating to a P2P submarine (mirror the web's caps.interactive-undefined -> lsp-
          // bridge). asset_onchain defaults TRUE (a plain HTLC cross leg is on-chain unless signed otherwise).
          final caps = (o['caps'] ?? (o['meta'] is Map ? (o['meta'] as Map)['caps'] : null)) as Map?;
          bool capBool(String snake, String camel, bool dflt) {
            if (caps == null) return dflt;
            final v = caps[snake] ?? caps[camel];
            return v == null ? dflt : v == true;
          }
          out.add(CrossOffer(
            offerId: '${pick(o, ['offer_id', 'offerId']) ?? ''}',
            seqAsset: seqAsset,
            makerSellsAsset: makerSells,
            assetAtoms: assetAtoms,
            btcSats: btcSats,
            makerPubkey: '${pick(o, ['maker_pubkey', 'makerPubkey']) ?? ''}',
            verified: true,
            interactive: capBool('interactive', 'interactive', false),
            btcLn: capBool('btc_ln', 'btcLn', false),
            assetOnchain: capBool('asset_onchain', 'assetOnchain', true),
          ));
        }
      } catch (_) {/* best-effort per orientation */}
    }
    out.sort((a, b) => a.btcPerAssetAtom.compareTo(b.btcPerAssetAtom));
    return out;
  }

  /// The resting SBTC silent-peg covenants for [seqAsset] — funded, fillable covenants that LOCK SBTC
  /// but ADVERTISE as a BTC offer (base_asset = BTC) so they rest in the asset/BTC market. A taker
  /// SELLING the asset for BTC lifts one with the covenant FILL primitive (paying the asset, receiving
  /// SBTC), then pegs the SBTC OUT to real BTC.
  ///
  /// Distinct from [crossBook], which returns interactive HTLC cross offers (they carry a `cross_chain`
  /// field) and DROPS covenants: this returns ONLY fillable covenants on the `BTC/<asset>` shelf. Every
  /// offer's maker signature is checked locally (the relay is untrusted) and the FILL re-derives + checks
  /// the covenant against its on-chain scriptPubKey, so a lying relay cannot forge one. Cheapest
  /// asset-per-BTC first (best for the seller). Never throws (returns []).
  ///
  /// FUND-SAFETY (spec §5, web P1-W5): a covenant advertised as BTC is treated as PEGGED BTC only when
  /// it genuinely LOCKS the known SBTC asset ([sbtcAssetId], `covenant.asset_a`). A BTC-advertised
  /// covenant that locks any OTHER asset would let a lying/hostile maker collect the taker's asset while
  /// the taker is promised real BTC on redeem but receives something else — a mis-sell. Such offers are
  /// REFUSED here (dropped), so the pegged-covenant shelf can never carry a non-SBTC lock. When SBTC is
  /// not registered on this network ([sbtcAssetId] == null) there is nothing to trust, so this returns [].
  static Future<List<SeqObOffer>> peggedBtcCovenants(String seqAsset, {required String? sbtcAssetId}) async {
    final sbtc = (sbtcAssetId ?? '').toLowerCase();
    if (sbtc.isEmpty) return const []; // SBTC unavailable on this network -> no pegged covenants to trust
    final out = <SeqObOffer>[];
    final nowUnix = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    try {
      final j = await _get('/v1/market/BTC/$seqAsset/orderbook');
      final list = (j['offers'] as List?) ?? (j['Offers'] as List?) ?? const [];
      for (final e in list) {
        if (e is! Map) continue;
        final o = Map<String, dynamic>.from(e);
        final exp = _big(pick(o, ['expires_at_unix', 'expiresAtUnix'])).toInt();
        if (exp > 0 && exp <= nowUnix) continue; // drop expired
        final offer = await _parseOffer(o);
        if (offer == null || !offer.verified) continue; // the relay is untrusted
        if (!offer.isFillableCovenant) continue; // covenants only (advertised BTC, locks SBTC)
        if (offer.baseAtoms <= BigInt.zero) continue;
        // MIS-SELL BINDING: require the covenant to actually lock SBTC (asset_a == the known SBTC id).
        // Refuse a BTC-advertised covenant that locks anything else — we must never fill it as "pegged BTC".
        if (!covenantLocks(offer.covenant, sbtc)) continue;
        out.add(offer);
      }
    } catch (_) {/* best-effort */}
    out.sort((a, b) => a.priceAtomsPerBase.compareTo(b.priceAtomsPerBase));
    return out;
  }

  /// Recent executed trades for (base, quote), newest first. Empty (never throws)
  /// on a missing/one-directional market — the caller queries the canonical
  /// direction, then the inverse, and inverts prices for whichever has data.
  static Future<List<SeqObTrade>> fetchTrades(String baseAsset, String quoteAsset, {int limit = 30}) async {
    try {
      final j = await _get('/v1/market/$baseAsset/$quoteAsset/trades?limit=$limit');
      final list = (j['trades'] as List?) ?? (j['Trades'] as List?) ?? const [];
      final out = <SeqObTrade>[];
      for (final e in list) {
        if (e is! Map) continue;
        final m = Map<String, dynamic>.from(e);
        out.add(SeqObTrade(
          price: _num(pick(m, ['price', 'Price'])),
          size: _big(pick(m, ['size', 'Size'])),
          ts: _num(pick(m, ['ts', 'Ts', 'time'])).toInt(),
        ));
      }
      out.sort((a, b) => b.ts.compareTo(a.ts));
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// OHLCV candles for (base, quote), oldest first. Same tolerant, never-throws
  /// contract as [fetchTrades]; `interval` is seconds per bucket (3600 = 1h).
  static Future<List<SeqObCandle>> fetchCandles(String baseAsset, String quoteAsset,
      {int interval = 3600, int limit = 48}) async {
    try {
      final j = await _get('/v1/market/$baseAsset/$quoteAsset/candles?interval=$interval&limit=$limit');
      final list = (j['candles'] as List?) ?? (j['Candles'] as List?) ?? const [];
      final out = <SeqObCandle>[];
      for (final e in list) {
        if (e is! Map) continue;
        final m = Map<String, dynamic>.from(e);
        out.add(SeqObCandle(
          t: _num(pick(m, ['t', 'T', 'time', 'ts'])).toInt(),
          o: _num(pick(m, ['o', 'O', 'open'])),
          h: _num(pick(m, ['h', 'H', 'high'])),
          l: _num(pick(m, ['l', 'L', 'low'])),
          c: _num(pick(m, ['c', 'C', 'close'])),
          v: _big(pick(m, ['v', 'V', 'volume'])),
        ));
      }
      out.sort((a, b) => a.t.compareTo(b.t));
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// A maker's own resting orders (for a My-Orders list + cancel).
  static Future<List<SeqObOffer>> myOffers(String makerPubkey) async {
    final j = await _get('/v1/offers?maker_pubkey=${Uri.encodeComponent(makerPubkey)}');
    final list = (j['offers'] as List?) ?? (j['Offers'] as List?) ?? const [];
    final out = <SeqObOffer>[];
    for (final e in list) {
      if (e is! Map) continue;
      final offer = await _parseOffer(Map<String, dynamic>.from(e));
      if (offer != null) out.add(offer);
    }
    return out;
  }

  /// POST a signed covenant offer. The covenant `bytes` fields are HEX in the
  /// signed object (so the canonical bytes hashed in Rust match the Go relay); the
  /// grpc-gateway JSON wants base64 for proto `bytes`, so convert on the way out.
  static Future<void> postOffer(Map<String, dynamic> signedOffer) async {
    await _post('/v1/offers', _covenantOfferForPost(signedOffer));
  }

  /// POST a signed CONFIDENTIAL (blinded) offer. A confidential offer carries no
  /// covenant (only `same_chain{maker_recv_address, maker_blinding_pub}` + the
  /// signed `confidential:true` field-19 tag), so there is nothing to hex/base64
  /// normalize — the signed object is posted verbatim into the relay's
  /// confidential namespace.
  static Future<void> postConfidentialOffer(Map<String, dynamic> signedOffer) async {
    await _post('/v1/offers', signedOffer);
  }

  /// POST a signed OfferCancel (already assembled + signed by the core FFI).
  static Future<void> cancelOffer(Map<String, dynamic> signedCancel) async {
    await _post('/v1/offers/cancel', signedCancel);
  }

  // --- parsing helpers -------------------------------------------------------

  static Future<SeqObOffer?> _parseOffer(
    Map<String, dynamic> o, {
    Future<bool> Function(Map<String, dynamic> offer)? verifyOffer,
    BigInt? activeAmount,
  }) async {
    final covRaw = o['covenant'] ?? o['Covenant'];
    final cov = covRaw is Map ? Map<String, dynamic>.from(covRaw) : null;
    final scRaw = o['same_chain'] ?? o['sameChain'];
    final sameChain = scRaw is Map ? Map<String, dynamic>.from(scRaw) : null;
    final pairRaw = o['pair'] ?? o['Pair'];
    final pair = pairRaw is Map ? Map<String, dynamic>.from(pairRaw) : const {};
    final pairBase = '${pick(pair, ['base_asset', 'baseAsset']) ?? ''}';
    final pairQuote = '${pick(pair, ['quote_asset', 'quoteAsset']) ?? ''}';
    final tradeDir = _dir(pick(o, ['trade_dir', 'tradeDir']));
    var offerAsset = '${pick(o, ['offer_asset', 'offerAsset']) ?? ''}';
    var wantAsset = '${pick(o, ['want_asset', 'wantAsset']) ?? ''}';
    if (offerAsset.isEmpty) offerAsset = tradeDir == 2 ? pairQuote : pairBase;
    if (wantAsset.isEmpty) wantAsset = tradeDir == 2 ? pairBase : pairQuote;

    final rawBase = _big(pick(o, ['base_amount', 'baseAmount']));
    final rawOffer = _big(pick(o, ['offer_amount', 'offerAmount']));
    final signedWant = _big(pick(o, ['want_amount', 'wantAmount']));
    final signedOffer = rawOffer > BigInt.zero ? rawOffer : rawBase;
    final signedBase = rawBase > BigInt.zero ? rawBase : signedOffer;

    var activeBase = activeAmount ?? signedBase;
    if (activeBase < BigInt.zero) activeBase = BigInt.zero;
    if (activeBase > signedBase) activeBase = signedBase;

    // Available receive/pay atoms scaled to activeBase (for partial fills).
    final availRecv = signedBase <= BigInt.zero
        ? BigInt.zero
        : (activeBase >= signedBase ? signedOffer : (signedOffer * activeBase) ~/ signedBase);
    final availWant = signedBase <= BigInt.zero
        ? BigInt.zero
        : (activeBase >= signedBase
            ? signedWant
            : (signedWant * activeBase + signedBase - BigInt.one) ~/ signedBase);

    final allowPartialRaw = pick(o, ['allow_partial', 'allowPartial']);
    // Proto3 omits false booleans when EmitUnpopulated is off: default interactive
    // offers to whole-only (false) when absent; covenants always allow partial fills
    // down to covenant.min_lot unless explicitly marked false.
    final allowPartial = allowPartialRaw == null ? cov != null : _bool(allowPartialRaw);
    final minFill = _big(pick(o, ['min_fill', 'minFill']));
    final exp = _big(pick(o, ['expires_at_unix', 'expiresAtUnix'])).toInt();

    BigInt minLot;
    if (cov != null) {
      final ml = _big(pick(cov, ['min_lot', 'minLot']));
      minLot = ml > BigInt.zero ? ml : BigInt.one;
    } else if (!allowPartial) {
      minLot = signedOffer > BigInt.zero ? signedOffer : BigInt.one;
    } else if (minFill > BigInt.zero && signedBase > BigInt.zero) {
      final baseIsRecv = pairBase.toLowerCase() == offerAsset.toLowerCase();
      minLot = baseIsRecv ? minFill : (signedOffer * minFill + signedBase - BigInt.one) ~/ signedBase;
      if (minLot <= BigInt.zero) minLot = BigInt.one;
    } else {
      minLot = BigInt.one;
    }

    bool verified;
    try {
      verified = await (verifyOffer != null ? verifyOffer(o) : core.seqobVerifyOffer(offerJson: jsonEncode(o)));
    } catch (_) {
      verified = false;
    }
    return SeqObOffer(
      raw: o,
      offerId: '${pick(o, ['offer_id', 'offerId']) ?? ''}',
      baseAsset: pairBase,
      quoteAsset: pairQuote,
      offerAsset: offerAsset,
      wantAsset: wantAsset,
      tradeDir: tradeDir,
      baseAtoms: availRecv,
      wantAtoms: availWant,
      signedOfferAtoms: signedOffer,
      signedWantAtoms: signedWant,
      signedBaseAtoms: signedBase,
      activeBaseAtoms: activeBase,
      minLot: minLot,
      covenant: cov,
      sameChain: sameChain,
      allowPartial: allowPartial,
      minFill: minFill,
      expiresAtUnix: exp,
      makerPubkey: '${pick(o, ['maker_pubkey', 'makerPubkey']) ?? ''}',
      verified: verified,
      confidential: _bool(pick(o, ['confidential'])),
    );
  }

  static bool _bool(dynamic v) => v == true || v == 1 || v == '1' || v == 'true';

  static int _dir(dynamic v) {
    if (v is int) return v;
    final s = '$v';
    if (s == 'TRADE_DIR_SELL' || s == '1') return 1;
    if (s == 'TRADE_DIR_BUY' || s == '2') return 2;
    return int.tryParse(s) ?? 0;
  }

  static BigInt _big(dynamic v) => BigInt.tryParse('${v ?? 0}') ?? BigInt.zero;

  static double _num(dynamic v) => v is num ? v.toDouble() : (double.tryParse('${v ?? 0}') ?? 0);
}

// --- byte-field normalization (hex <-> base64) -------------------------------

const _covBytesFields = ['maker_prog', 'makerProg', 'maker_x', 'makerX', 'internal_key', 'internalKey'];

/// Return a copy of a CovenantTerms object with its `bytes` fields as HEX (the
/// relay may serve them as base64 via grpc-gateway; the covenant derivation +
/// FILL builder need hex). Idempotent for already-hex values.
Map<String, dynamic> _covenantHexNormalized(Map<String, dynamic> cov) {
  final out = Map<String, dynamic>.from(cov);
  for (final k in _covBytesFields) {
    final v = out[k];
    if (v is String && v.isNotEmpty) out[k] = _toHex(v);
  }
  final mp = out['merkle_path'] ?? out['merklePath'];
  if (mp is List) {
    out['merkle_path'] = mp.map((e) => _toHex('$e')).toList();
    out.remove('merklePath');
  }
  return out;
}

/// Build the POST body: a shallow copy of the signed offer whose covenant `bytes`
/// fields (HEX in the signed object) are converted to base64 for the proto JSON.
Map<String, dynamic> _covenantOfferForPost(Map<String, dynamic> offer) {
  final covRaw = offer['covenant'];
  if (covRaw is! Map) return offer;
  final cov = Map<String, dynamic>.from(covRaw);
  String b64(String hex) => base64.encode(_hexBytes(hex));
  for (final k in ['maker_prog', 'maker_x', 'internal_key']) {
    final v = cov[k];
    if (v is String && v.isNotEmpty) cov[k] = b64(v);
  }
  final mp = cov['merkle_path'];
  if (mp is List) cov['merkle_path'] = mp.map((e) => b64('$e')).toList();
  return {...offer, 'covenant': cov};
}

bool _isHex(String s) => s.length.isEven && RegExp(r'^[0-9a-fA-F]+$').hasMatch(s);

/// Coerce a hex-or-base64 string to lowercase hex.
String _toHex(String s) {
  if (_isHex(s)) return s.toLowerCase();
  try {
    final bytes = base64.decode(base64.normalize(s));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  } catch (_) {
    return s.toLowerCase();
  }
}

List<int> _hexBytes(String hex) {
  final out = <int>[];
  for (var i = 0; i + 1 < hex.length; i += 2) {
    out.add(int.parse(hex.substring(i, i + 2), radix: 16));
  }
  return out;
}

/// A 32-byte id between display and internal byte order (its own inverse).
String revHex(String h) {
  final pairs = <String>[];
  for (var i = 0; i + 1 < h.length; i += 2) {
    pairs.add(h.substring(i, i + 2));
  }
  return pairs.reversed.join();
}

/// True when a covenant's terms lock the asset [displayHex]. Terms name asset A in
/// the byte order its leaf baked: internal (reversed) for current covenants,
/// display for ones derived before wallets reversed it. Either is the same asset;
/// the fill itself checks the funded coin's asset on-chain.
bool covenantLocks(Map<String, dynamic>? covenant, String displayHex) {
  final a = (pick(covenant ?? const {}, ['asset_a', 'assetA'])?.toString() ?? '').toLowerCase();
  final d = displayHex.toLowerCase();
  return d.isNotEmpty && (a == d || a == revHex(d));
}

/// The output of [txid] that pays [spkHex], read from the wallet's esplora. A
/// transaction just broadcast may not be indexed yet, so a 404 is retried for
/// about a minute ([tries] x [wait]) before giving up; any other answer is final.
/// [get] is the HTTP GET, replaceable in tests.
Future<int> resolveCovenantVout(
  String txid,
  String spkHex, {
  int tries = 20,
  Duration wait = const Duration(seconds: 3),
  Future<http.Response> Function(Uri url)? get,
}) async {
  final fetch = get ?? (Uri u) => http.get(u, headers: {...Backend.authHeaders}).timeout(const Duration(seconds: 30));
  for (var attempt = 1;; attempt++) {
    final r = await fetch(Uri.parse('${Backend.esplora}/tx/$txid'));
    if (r.statusCode == 404 && attempt < tries) {
      await Future<void>.delayed(wait);
      continue;
    }
    if (r.statusCode != 200) throw Exception('esplora /tx/$txid returned ${r.statusCode}');
    final tx = jsonDecode(r.body) as Map<String, dynamic>;
    final vout = (tx['vout'] as List?) ?? const [];
    for (var i = 0; i < vout.length; i++) {
      final o = vout[i] as Map;
      if ('${o['scriptpubkey'] ?? ''}'.toLowerCase() == spkHex.toLowerCase()) return i;
    }
    throw Exception('funded covenant output not found in $txid');
  }
}
