// Pure, unit-testable planner for a SAME-CHAIN MARKET order that WALKS the order book — both
// passive covenant orders and interactive live-maker offers (the mobile twin of the web wallet's
// `takeMarketWalk` in swap.js). A market order crosses resting offers that meet its price, best
// price first, partial-filling each, and NEVER rests a remainder (that is the maker's LIMIT path).
//
// This file is PLANNING ONLY — no IO, no Flutter — so the sweep math is deterministic and testable.
// The composer's review sheet executes each planned level via the covenant FILL primitive
// (`covenantBuildFillTx` -> broadcast) or the interactive courier (`SwapService.liftInteractive`),
// depending on the offer kind; each level is atomic (settles in full or not at all).

import 'seqob_client.dart' show SeqObOffer;

/// The default slippage bound: walk down to 15% worse than the inside price, then stop (a partial fill,
/// never a rested remainder). Mirrors the web wallet's `MARKET_SLIP`.
const double kMarketSlip = 0.15;

/// One planned fill against a single resting offer (covenant or interactive): take [take] receive
/// atoms from [offer], paying [pay] quote atoms for it. For interactive offers, [liftTakeBase] is
/// the `take_amount` in the offer's own `pair.base_asset` frame sent to `start_lift` (equal to
/// [take] when `pair.base_asset == offer_asset`, and in pay-asset units for a reversed-market BUY).
class MarketFill {
  const MarketFill({
    required this.offer,
    required this.take,
    required this.pay,
    BigInt? liftTakeBase,
  }) : liftTakeBase = liftTakeBase ?? take;

  final SeqObOffer offer;
  final BigInt take; // receive atoms taken from this offer
  final BigInt pay; // pay atoms owed for [take], ceil price

  /// The `take_amount` sent to the relay courier for an interactive lift (in `pair.base_asset` units).
  final BigInt liftTakeBase;

  /// Pay-per-receive (quote per base) for this fill, in the OFFER's own frame.
  double get pricePayPerRecv => take > BigInt.zero ? pay.toDouble() / take.toDouble() : 0;
}

/// The result of planning a market sweep: the ordered per-level fills plus the aggregate the review shows
/// (so Review == execution, spec §6). Prices are pay-per-receive (quote per base) in the OFFER frame; the
/// composer re-expresses them in the pair's canonical display frame for the user.
class MarketWalkPlan {
  const MarketWalkPlan({
    required this.fills,
    required this.requested,
    required this.totalRecv,
    required this.totalPay,
    required this.bestPrice,
    required this.worstPrice,
  });

  final List<MarketFill> fills;
  final BigInt requested; // base atoms the taker asked for
  final BigInt totalRecv; // base atoms this plan actually fills
  final BigInt totalPay; // quote atoms this plan pays
  final double bestPrice; // pay-per-receive of the inside (cheapest) offer touched
  final double worstPrice; // pay-per-receive of the worst level touched

  bool get isEmpty => fills.isEmpty;

  /// True if any planned level settles via an interactive live-maker lift.
  bool get hasInteractive => fills.any((f) => f.offer.isInteractiveSameChain);

  /// True if any planned level settles via a permissionless covenant fill.
  bool get hasCovenant => fills.any((f) => f.offer.isFillableCovenant);

  /// The plan fills less than the taker asked for (thin book / slippage-bounded): the remainder is
  /// CANCELLED, never rested (spec §4). True whenever the walk could not source the full size.
  bool get partial => totalRecv < requested;

  /// Size-weighted average pay-per-receive (quote per base) across the swept levels, in the OFFER frame.
  double get vwap => totalRecv > BigInt.zero ? totalPay.toDouble() / totalRecv.toDouble() : bestPrice;

  /// Slippage of the realised sweep vs the inside price, as a fraction (0.02 = 2%). Frame-independent
  /// (a magnitude), so the composer can show it whichever way it displays prices.
  double get slippageFraction => bestPrice > 0 ? (vwap - bestPrice).abs() / bestPrice : 0;
}

/// The exact pay for taking [take] receive atoms from a covenant offer [o]:
/// uses the covenant's baked `rate_num / rate_den` when present (consensus-exact),
/// else `ceil(take · signedWantAtoms / signedBaseAtoms)`.
BigInt quotePayForOffer(SeqObOffer o, BigInt take) {
  if (o.isFillableCovenant && o.covenant != null) {
    final rn = BigInt.tryParse('${o.covenant!['rate_num'] ?? o.covenant!['rateNum'] ?? 0}') ?? BigInt.zero;
    final rd = BigInt.tryParse('${o.covenant!['rate_den'] ?? o.covenant!['rateDen'] ?? 0}') ?? BigInt.zero;
    if (rn > BigInt.zero && rd > BigInt.zero) {
      return (take * rn + rd - BigInt.one) ~/ rd;
    }
  }
  final denom = o.signedBaseAtoms > BigInt.zero ? o.signedBaseAtoms : o.baseAtoms;
  if (denom <= BigInt.zero) return BigInt.zero;
  final want = o.signedBaseAtoms > BigInt.zero ? o.signedWantAtoms : o.wantAtoms;
  final num = take * want;
  return (num + denom - BigInt.one) ~/ denom;
}

/// Authoritative pro-rata legs for taking [takeBase] (in `offer.pair.base_asset` units) from an
/// interactive same-chain offer, matching the relay & maker daemon byte-for-byte:
/// `recv = floor(signedOfferAtoms * takeBase / signedBaseAtoms)`,
/// `pay  = ceil(signedWantAtoms  * takeBase / signedBaseAtoms)`.
/// Returns null if the slice violates active size, `allowPartial`, `minFill`, or rounds to zero.
({BigInt takeBase, BigInt recv, BigInt pay})? interactiveProRata(SeqObOffer o, BigInt takeBase) {
  if (o.signedBaseAtoms <= BigInt.zero || o.signedOfferAtoms <= BigInt.zero || o.signedWantAtoms <= BigInt.zero) {
    return null;
  }
  if (o.activeBaseAtoms <= BigInt.zero || takeBase <= BigInt.zero) return null;
  final clamped = takeBase > o.activeBaseAtoms ? o.activeBaseAtoms : takeBase;
  if (!o.allowPartial && clamped != o.signedBaseAtoms) return null;
  if (o.allowPartial && o.minFill > BigInt.zero && clamped < o.minFill && clamped < o.activeBaseAtoms) return null;
  final recv = (o.signedOfferAtoms * clamped) ~/ o.signedBaseAtoms;
  final pay = (o.signedWantAtoms * clamped + o.signedBaseAtoms - BigInt.one) ~/ o.signedBaseAtoms;
  if (recv <= BigInt.zero || pay <= BigInt.zero) return null;
  return (takeBase: clamped, recv: recv, pay: pay);
}

/// Convert a desired receive amount [wantRecv] into the exact interactive slice (in `pair.base_asset`
/// units) for [o], clamped to [o.activeBaseAtoms]. Returns null when the offer cannot serve it.
({BigInt takeBase, BigInt recv, BigInt pay})? interactiveSliceForReceive(SeqObOffer o, BigInt wantRecv) {
  if (wantRecv <= BigInt.zero || o.signedOfferAtoms <= BigInt.zero || o.signedBaseAtoms <= BigInt.zero) return null;
  if (o.activeBaseAtoms <= BigInt.zero) return null;
  BigInt takeBase;
  if (o.baseIsReceive) {
    takeBase = wantRecv;
  } else {
    // Least takeBase in pair.base_asset units whose floor(offer * takeBase / base) >= wantRecv.
    takeBase = (wantRecv * o.signedBaseAtoms + o.signedOfferAtoms - BigInt.one) ~/ o.signedOfferAtoms;
  }
  if (takeBase > o.activeBaseAtoms) takeBase = o.activeBaseAtoms;
  return interactiveProRata(o, takeBase);
}

/// Convert a pay budget [payBudget] into the largest interactive slice whose ceil pay does not
/// exceed [payBudget], clamped to [o.activeBaseAtoms]. Matches [interactiveProRata] exactly so
/// pay->receive previews agree with execution even on partially filled or reversed-market offers.
({BigInt takeBase, BigInt recv, BigInt pay})? interactiveSliceForPayBudget(SeqObOffer o, BigInt payBudget) {
  if (payBudget <= BigInt.zero || o.signedWantAtoms <= BigInt.zero || o.signedBaseAtoms <= BigInt.zero) return null;
  if (o.activeBaseAtoms <= BigInt.zero) return null;
  // Largest takeBase where ceil(signedWantAtoms * takeBase / signedBaseAtoms) <= payBudget:
  // floor(payBudget * signedBaseAtoms / signedWantAtoms).
  var takeBase = (payBudget * o.signedBaseAtoms) ~/ o.signedWantAtoms;
  if (takeBase > o.activeBaseAtoms) takeBase = o.activeBaseAtoms;
  if (takeBase <= BigInt.zero) return null;
  // Adjust down by 1 if ceil rounding pushed pay above payBudget.
  final slice = interactiveProRata(o, takeBase);
  if (slice != null && slice.pay <= payBudget) return slice;
  if (takeBase > BigInt.one) {
    final prev = interactiveProRata(o, takeBase - BigInt.one);
    if (prev != null && prev.pay <= payBudget) return prev;
  }
  return null;
}

/// True when [o] is an offer the same-chain taker can fill (either a funded covenant or a
/// signature-verified interactive same-chain offer).
bool isSameChainTakeable(SeqObOffer o) => o.isFillableCovenant || (o.isInteractiveSameChain && o.verified);

/// Plan a same-chain MARKET sweep to BUY [wantBase] receive atoms by walking the resting offers
/// cheapest-first (both passive covenants and verified interactive live-maker offers). [offers] are
/// sorted cheapest pay-per-receive first defensively. Each fill is capped to the offer's remaining
/// active size, so one fill NEVER over-takes an offer. The walk stops once a level is worse than
/// [slipFraction] above the inside price (slippage bound); the unfilled remainder is simply not
/// planned — a market order rests nothing. The taker's OWN offers ([ownMakerPubkey]) are skipped so
/// a sweep never self-fills.
///
/// [maxPriceAtomsPerBase] is the LIMIT bound: the worst pay-per-receive (offer frame, pay atoms per
/// receive atom) the taker will accept. When provided, the walk crosses only offers at that price
/// OR BETTER and [slipFraction] is ignored.
MarketWalkPlan planMarketWalk({
  required List<SeqObOffer> offers,
  required BigInt wantBase,
  String? ownMakerPubkey,
  double slipFraction = kMarketSlip,
  double? maxPriceAtomsPerBase,
}) {
  final mine = (ownMakerPubkey ?? '').toLowerCase();
  // Fillable, non-self offers with a real price, cheapest-first. [offers] is already sorted, but re-sort
  // defensively so the walk is correct even if a caller passes an unsorted list.
  final asks = <SeqObOffer>[
    for (final o in offers)
      if (isSameChainTakeable(o) &&
          o.baseAtoms > BigInt.zero &&
          o.wantAtoms > BigInt.zero &&
          o.activeBaseAtoms > BigInt.zero &&
          (mine.isEmpty || o.makerPubkey.toLowerCase() != mine))
        o,
  ]..sort((a, b) => a.priceAtomsPerBase.compareTo(b.priceAtomsPerBase));

  if (asks.isEmpty || wantBase <= BigInt.zero) {
    return MarketWalkPlan(
        fills: const [], requested: wantBase, totalRecv: BigInt.zero, totalPay: BigInt.zero, bestPrice: 0, worstPrice: 0);
  }

  final best = asks.first.priceAtomsPerBase; // pay-per-receive of the inside offer
  // A LIMIT order's bound is its OWN price (cross at the limit or better); a Market order's bound is the
  // slippage floor below the inside. When a limit is given, ignore the slip bound — the user's price rules.
  final maxPrice = maxPriceAtomsPerBase ?? (best * (1 + slipFraction)); // refuse to pay worse than this
  var remaining = wantBase;
  var totRecv = BigInt.zero, totPay = BigInt.zero;
  var worst = best;
  final fills = <MarketFill>[];
  for (final o in asks) {
    if (remaining <= BigInt.zero) break;
    // asks are best-first, so once a level is past the slippage floor every later level is too — stop.
    if (o.priceAtomsPerBase > maxPrice + 1e-12) break;
    if (o.isInteractiveSameChain) {
      final slice = interactiveSliceForReceive(o, remaining);
      if (slice == null) continue;
      fills.add(MarketFill(offer: o, take: slice.recv, pay: slice.pay, liftTakeBase: slice.takeBase));
      totRecv += slice.recv;
      totPay += slice.pay;
      worst = o.priceAtomsPerBase;
      remaining = slice.recv >= remaining ? BigInt.zero : remaining - slice.recv;
    } else {
      final take = remaining < o.baseAtoms ? remaining : o.baseAtoms; // never over-take this offer
      if (take <= BigInt.zero) continue;
      // A PARTIAL slice below this covenant's minimum lot is not fillable on-chain — SKIP this offer (a
      // smaller later offer may still fit the remainder), never over-take to reach the min. When the take is
      // the offer's WHOLE size (take == baseAtoms) it always clears minLot (minLot <= baseAtoms), so an
      // all-or-nothing offer that fits the remainder still fills.
      if (take < o.minLot && take < o.baseAtoms) continue;
      final pay = quotePayForOffer(o, take);
      if (pay <= BigInt.zero) continue;
      fills.add(MarketFill(offer: o, take: take, pay: pay));
      totRecv += take;
      totPay += pay;
      worst = o.priceAtomsPerBase;
      remaining -= take;
    }
  }
  return MarketWalkPlan(
    fills: fills,
    requested: wantBase,
    totalRecv: totRecv,
    totalPay: totPay,
    bestPrice: best,
    worstPrice: worst,
  );
}
