/// The user-mode composer's BTC trades: an asset for BTC, or BTC for an asset, in one hash-lock.
/// The Dart twin of the web wallet's `user-trade-btc.js`: change them together.
///
/// The asset moves inside the operator's tree under a payment hash (the leaf library's
/// `lightning_pay` and `lightning_receive` under a hash, the operator settling it between its own
/// two wallets); the BTC moves over Bitcoin Lightning under the same hash, between the person's
/// Bitcoin Lightning wallet ([BtcLightning]: the Bitcoin ark in user mode, else the wallet's own
/// hosted node) and the maker's node. BTC is never a leaf and never pegged.
///
/// The hash is always the one whoever receives the BTC makes, and whoever gives the asset locks
/// first; the BTC is paid only once the leaf received under the hash is held for good:
///   selling an asset for BTC   the wallet makes a Bitcoin invoice (its own preimage); the maker
///                              asks to receive the asset under that hash; the wallet's leaf pays
///                              it; once the maker's leaf has come it pays the wallet's invoice,
///                              learns the preimage from it, and claims. The wallet then hands the
///                              preimage to the operator too, so its own payment is settled even if
///                              the maker never claims.
///   buying an asset with BTC   the maker makes a Bitcoin invoice; the wallet asks to receive the
///                              asset under its hash; the maker's leaf pays it; once the wallet's
///                              leaf has come and is final, with its home date far enough off, the
///                              wallet pays the maker's invoice, learns the preimage, and claims.
/// Neither side can take what it gets before paying: the leaf received under the hash opens only
/// with the preimage, and the preimage comes out only when the BTC is paid.
///
/// A payment of BTC is bounded by the whole lock of its route (its `delay`, the final delta and
/// every hop's on the way) when the wallet can say what it is; else by the invoice's final delta
/// alone, which only a payment to a direct peer meets.
library;

import 'dart:async';

import 'btc_lightning.dart';

BigInt _big(Object? v) => v is BigInt ? v : (BigInt.tryParse('${v ?? 0}') ?? BigInt.zero);
BigInt _ceilDiv(BigInt a, BigInt b) => (a + b - BigInt.one) ~/ b;

/// A Bitcoin block at half its pace (the clocks meet only in wall time), the blocks a payment's
/// lock may run past its route, and the hour the receiver keeps to claim after the latest moment
/// the preimage can come out.
const int kBitcoinBlockSeconds = 1200;
const int kExtraBlocks = 6;
const int kReactionSeconds = 3600;

/// A Bitcoin invoice the wallet pays must have at least this long to run (v1 unheld mode), or
/// [kHoldInvoiceLeftSeconds] when paying a hold invoice immediately on confirm.
const int kInvoiceLeftSeconds = 600;
const int kHoldInvoiceLeftSeconds = 60;

/// How long a call to pay whose answer the app lost (the app closed, the call threw) may still
/// start a payment at the wallet's Lightning: until then "no payment" is not taken for certain.
/// The web wallet's PAY_SETTLE_MS.
const int kPaySettleMs = 5 * 60 * 1000;

/// A step whose outcome is unknown is looked for this long before the trade is called failed.
const int kUncertainMs = 10 * 60 * 1000;

/// How long the maker has to lock its side of a purchase paid with BTC: a maker that has not paid
/// the asset in by then is not going to, so the trade comes back with nothing of the wallet's moved.
/// The web wallet's MAKER_LOCK_MS.
const int kMakerLockMs = 5 * 60 * 1000;

/// A stated wait passed by this long reads as taking longer than usual. The web wallet's
/// SETTLE_LATE_MS.
const int kSettleLateMs = 120000;

/// The operator's anchor depth as the library's `info` answers it, or null.
int? anchorDepthOf(Map? info) {
  final d = info?['anchor_depth'];
  return d is num ? d.toInt() : int.tryParse('${d ?? ''}');
}

/// The minutes a coin waits to be settled by the operator's next round, as the leaf library counts
/// it: the round; a round more when the operator holds its rounds for the other participations'
/// forfeits ([held]: its batches have no sweep); a block for the round and one for its certificate;
/// about ten minutes for each Bitcoin block of anchor depth; and the operator's release, three of its
/// passes when it publishes how long one takes ([passSeconds], one more pass then to build the
/// round), else a round and a block. 6 on the testnet. The web wallet's settleMinutes.
int settleMinutes(Object? roundSeconds, Object? blockSeconds, Object? anchorDepth, {bool held = false, Object? passSeconds}) {
  num? n(Object? v) => v is num ? v : num.tryParse('${v ?? ''}');
  final r = (n(roundSeconds) ?? 0) > 0 ? n(roundSeconds)! : 60;
  final b = (n(blockSeconds) ?? 0) > 0 ? n(blockSeconds)! : 60;
  final d = (n(anchorDepth) ?? 0) > 0 ? n(anchorDepth)! : 0;
  final p = (n(passSeconds) ?? 0) > 0 ? n(passSeconds)! : null;
  final release = p != null ? 3 * p : r + b;
  final m = ((r + (p ?? 0) + (held ? r : 0) + 2 * b + d * 600 + release) / 60).ceil();
  return m < 1 ? 1 : m;
}

/// [settleMinutes] for an operator as the library's `info` answers it (null: the defaults). The web
/// wallet's settleMinutesOf.
int settleMinutesOf(Map? info) {
  final si = info?['server_info'] is Map ? info!['server_info'] as Map : const {};
  final f = si['fills'] is Map ? si['fills'] as Map : const {};
  final batches = si['batches'];
  return settleMinutes(f['round_interval_seconds'], f['block_seconds'], anchorDepthOf(info),
      held: batches is Map && batches['no_sweep'] == true, passSeconds: f['round_pass_seconds']);
}

const List<String> _waitSteps = ['round', 'forfeits', 'block', 'certificate', 'anchor', 'release'];

/// When a wait the library states ends, from each of its answers (`usual_in_seconds`, what it
/// usually takes, else `final_in_seconds`, the most; and `waiting_for`, the step): the first answer
/// sets it, and it stays while the step waited for stands or moves on (a step slower than usual makes
/// it late, not later); it is set again only when the step goes back (a new round, an anchor
/// rollback). [prev] is the last `{finalBy, step}` (ms, the step's name) or null. The web wallet's
/// nextFinalBy.
Map<String, dynamic>? nextFinalBy(Map? prev, Map? answer, int nowMs) {
  final secs = answer?['usual_in_seconds'] ?? answer?['final_in_seconds'];
  if (answer == null || answer['ready'] == true || secs is! num) return prev == null ? null : Map<String, dynamic>.from(prev);
  final at = nowMs + (secs * 1000).round();
  final step = answer['waiting_for'] as String?;
  if (prev == null || prev['finalBy'] == null) return {'finalBy': at, 'step': step};
  final ps = prev['step'] as String?;
  final back = step != null && ps != null && _waitSteps.indexOf(step) < _waitSteps.indexOf(ps);
  return back ? {'finalBy': at, 'step': step} : {'finalBy': prev['finalBy'], 'step': step ?? ps};
}

/// The kind of the library's refusal [e] (`refused`, `settle_first`, …), or null for an error that
/// carries none.
String? refusalKind(Object e) {
  try {
    final k = (e as dynamic).kind;
    return k is String ? k : null;
  } catch (_) {
    return null;
  }
}

/// The figures the library's refusal [e] carries beside its words (`settle_first`'s `coins`,
/// `final_in_seconds`, `usual_in_seconds`, `waiting_for`), or none.
Map<String, dynamic> refusalFields(Object e) {
  try {
    final f = (e as dynamic).fields;
    if (f is Map) return Map<String, dynamic>.from(f);
  } catch (_) {}
  return const {};
}

/// The code of the library's refusal [e] (`depth_limit`, `settle_gave_up`, …), or null.
String? refusalCode(Object e) {
  try {
    final c = (e as dynamic).code;
    return c is String ? c : null;
  } catch (_) {
    return null;
  }
}

/// Whether [e] is the library's refusal (a step it will not take), rather than a step that did not
/// answer: its kind `refused`, or words that start so.
bool isRefusal(Object e) {
  try {
    if ((e as dynamic).kind == 'refused') return true;
  } catch (_) {}
  return RegExp(r'^(Exception: )?refused\b', caseSensitive: false).hasMatch('$e');
}

/// The seconds of median time the leaf received under the hash must keep before its home date,
/// for a Bitcoin payment whose whole lock is `blocks`.
int needSeconds(int? blocks) => ((blocks ?? 18) + kExtraBlocks) * kBitcoinBlockSeconds + kReactionSeconds;

/// One BTC candidate's priced terms (what [BtcTrades.firm] answers).
class BtcTerms {
  BtcTerms({
    required this.dir,
    required this.receive,
    required this.give,
    required this.fees,
    required this.offer,
    this.invoice,
    this.quote,
    this.decoded,
    this.receiveQuote,
    this.settle,
    this.routeFee,
    this.routeDelay,
    this.rail,
    this.level,
  });
  final String dir; // 'sell' | 'buy'
  final BigInt receive, give;
  final List<Map<String, dynamic>> fees;
  final Map<String, dynamic> offer;
  final Map<String, dynamic>? invoice, quote, decoded, receiveQuote, settle;
  final BigInt? routeFee;
  final int? routeDelay;

  /// The wallet's BTC rail the terms were priced on (`ark`, `lightning`, or null when the app
  /// names none): the trade is finished on it, whatever the wallet uses for new trades by then.
  final String? rail;

  /// The level read again that the terms are held to (null: the one they were asked at).
  final BtcLevel? level;
}

/// One level of a maker's BTC desk, as its quotes state it now.
typedef BtcLevel = ({BigInt rateNum, BigInt rateDen, BigInt minReceive, BigInt maxReceive});

class BtcTrades {
  BtcTrades({
    required this.run,
    required this.btc,
    required this.fetchJson,
    required this.put,
    required this.log,
    required this.now,
    required this.settleStep,
    required this.maxFeePpm,
    required this.firmMarginMs,
    this.railNow,
    this.railOf,
  });

  final Future<dynamic> Function(String command, [Map<String, dynamic> args]) run;

  /// Read at each use: the app learns whether its Bitcoin Lightning is there after it starts.
  final BtcLightning? Function() btc;
  final Future<Map<String, dynamic>> Function(String url, {Map<String, dynamic>? post}) fetchJson;
  final Future<Map<String, dynamic>> Function(Map<String, dynamic> rec) put;
  final void Function(String) log;
  final int Function() now;
  final Future<bool> Function(Map<String, dynamic> rec) settleStep;
  final int maxFeePpm, firmMarginMs;

  /// The rail [btc] answers for now, and the wallet's Bitcoin Lightning on a named rail (null while
  /// that rail is not there): a trade records the rail it was priced on and is followed on it.
  final String? Function()? railNow;
  final BtcLightning? Function(String rail)? railOf;

  /// Calls to `pay` this engine has made that have not answered yet, by payment hash.
  final Map<String, int> _payCalls = {};

  /// The Bitcoin Lightning a trade's record is followed on: its own rail when it names one.
  BtcLightning? _forRec(Map<String, dynamic> rec) {
    final r = rec['btcRail'];
    if (r is String && railOf != null) return railOf!(r);
    return btc();
  }

  BtcLightning? _forTerms(BtcTerms t) => t.rail != null && railOf != null ? railOf!(t.rail!) : btc();

  void release(String? maker, String? swap) {
    if (maker == null || swap == null) return;
    unawaited(fetchJson('$maker/v1/btc/release', post: {'swap': swap}).then((_) {}, onError: (_) {}));
  }

  /// Before a smaller offer is asked for, the larger one is let go of and the maker has answered:
  /// it holds what an offer gives until the offer is released.
  Future<void> _releaseNow(String? maker, String? swap) async {
    if (maker == null || swap == null) return;
    try {
      await fetchJson('$maker/v1/btc/release', post: {'swap': swap});
    } catch (_) {}
  }

  void _cancel(BtcLightning? b, String? hash) {
    if (hash == null || b == null) return;
    b.cancelInvoice(hash).catchError((_) {});
  }

  /// Firm terms of one entry for `pay` of the pay asset: the entry's maker, rate and minimum, and
  /// the first size to ask for (`first`, what the entry gives at its price). `refresh`, when given,
  /// reads the desk's levels again (null when it is not to be read): asked at most once, when a
  /// firm offer is over the level's price and nothing else is wrong with it, since the desk's price
  /// may have moved since its quotes were read.
  Future<BtcTerms?> firm({
    required String? maker,
    required BigInt rateNum,
    required BigInt rateDen,
    required BigInt minReceive,
    required String payAsset,
    required String receiveAsset,
    required BigInt pay,
    required BigInt have,
    required BigInt first,
    Future<List<BtcLevel>?> Function()? refresh,
  }) async {
    // The rail and its wallet read once: every step of these terms is on the same one.
    final rail = railNow?.call();
    final b = btc();
    if (b == null) return null;
    final limit = pay < have ? pay : have;
    var refreshed = false;
    BtcLevel? level;
    // Whether the desk's levels, read again, price `want` of the pay asset for `size` of the other:
    // then that level is the one held to from here on. A firm offer is never its own price.
    // Never throws: whatever goes wrong reads as not repriced, so the caller lets go of the offer
    // and its invoice.
    Future<bool> repriced(BigInt size, BigInt want) async {
      if (refresh == null || refreshed) return false;
      refreshed = true;
      try {
        for (final l in await refresh() ?? const <BtcLevel>[]) {
          if (l.rateNum <= BigInt.zero || l.rateDen <= BigInt.zero || l.minReceive < BigInt.zero || l.maxReceive < l.minReceive) continue;
          if (size >= l.minReceive && size <= l.maxReceive && want <= _ceilDiv(size * l.rateNum, l.rateDen)) {
            rateNum = l.rateNum;
            rateDen = l.rateDen;
            minReceive = l.minReceive > BigInt.zero ? l.minReceive : BigInt.one;
            level = l;
            return true;
          }
        }
      } catch (e) {
        log('[user trade] btc quotes refresh: $e');
      }
      return false;
    }

    if (receiveAsset == 'BTC') {
      // Selling an asset for BTC: the wallet's invoice first, so the maker's receive is under the
      // wallet's hash.
      var sats = first;
      for (var i = 0; i < 4; i++) {
        Map<String, dynamic> inv, o, q;
        try {
          inv = await b.invoice(sats: sats, description: 'trade');
        } catch (e) {
          log('[user trade] btc invoice: $e');
          return null;
        }
        try {
          o = await fetchJson('$maker/v1/btc/firm', post: {'give_asset': 'BTC', 'want_asset': payAsset, 'give': '$sats', 'invoice': inv['invoice']});
        } catch (e) {
          log('[user trade] maker btc firm: $e');
          _cancel(b, '${inv['payment_hash']}');
          return null;
        }
        void drop() {
          release(maker, '${o['swap']}');
          _cancel(b, '${inv['payment_hash']}');
        }

        try {
          q = Map<String, dynamic>.from((await run('lightning_pay_quote', {'invoice': o['invoice'], 'asset': payAsset, 'max_fee_ppm': maxFeePpm})) as Map);
        } catch (e) {
          log('[user trade] lightning_pay_quote: $e');
          drop();
          return null;
        }
        // The maker's invoice is under the wallet's own hash, for the asset paid, at the price quoted.
        final hashBad = q['payment_hash'] != inv['payment_hash'];
        final assetBad = q['asset'] != payAsset;
        final amountBad = _big(q['amount']) != _big(o['want']);
        if (hashBad) log('[user trade] btc invoice hash: not the wallet\'s');
        if (assetBad) log('[user trade] btc invoice asset: invoice=${q['asset']} paid=$payAsset');
        if (amountBad) log('[user trade] btc invoice amount: invoice=${q['amount']} want=${o['want']}');
        final fair = _ceilDiv(sats * rateNum, rateDen);
        var priceBad = _big(o['want']) > fair;
        if (priceBad) {
          log('[user trade] btc invoice price: want=${o['want']} book=$fair');
          if (!hashBad && !assetBad && !amountBad) priceBad = !await repriced(sats, _big(o['want']));
        }
        if (hashBad || assetBad || amountBad || priceBad) {
          drop();
          return null;
        }
        Map<String, dynamic>? sc;
        if (_big(q['change']) > BigInt.zero && q['gives'] is List) {
          try {
            final given = ((await run('coins')) as List).cast<Map>().where((c) => (q['gives'] as List).contains(c['leaf_id']));
            final dates = given.map((c) => int.tryParse('${c['expiry']}') ?? 0).where((n) => n > 0).toList()..sort();
            sc = Map<String, dynamic>.from(await run('settle_quote', {'asset': payAsset, 'value': '${q['change']}', if (dates.isNotEmpty) 'expiry': dates.first}) as Map);
          } catch (e) {
            log('[user trade] settle_quote: $e');
            drop();
            return null;
          }
        }
        final spends = _big(q['spends']) + _big(sc?['fee']);
        if (spends > limit) {
          _cancel(b, '${inv['payment_hash']}');
          await _releaseNow(maker, '${o['swap']}');
          sats = sats - ((spends - limit) * rateDen + rateNum - BigInt.one) ~/ rateNum - BigInt.one;
          if (sats < minReceive) return null;
          continue;
        }
        return BtcTerms(
          dir: 'sell',
          receive: sats,
          give: spends,
          fees: [
            {'asset': payAsset, 'atoms': spends - _big(q['amount'])},
          ],
          offer: o,
          invoice: inv,
          quote: q,
          settle: sc,
          rail: rail,
          level: level,
        );
      }
      return null;
    }
    // Buying an asset with BTC: the maker's invoice, and what the wallet's leaf would hold.
    var give = first;
    for (var i = 0; i < 4; i++) {
      Map<String, dynamic> o, d, rq, sq;
      try {
        o = await fetchJson('$maker/v1/btc/firm', post: {'give_asset': receiveAsset, 'want_asset': 'BTC', 'give': '$give', 'hold': true});
      } catch (e) {
        log('[user trade] maker btc firm: $e');
        return null;
      }
      try {
        d = await b.decode('${o['invoice']}');
      } catch (e) {
        log('[user trade] btc decode: $e');
        release(maker, '${o['swap']}');
        return null;
      }
      final needed = o['hold'] == true ? kHoldInvoiceLeftSeconds : kInvoiceLeftSeconds + 1800;
      bool expired() {
        final left = (d['expires_at'] as num) * 1000 - now();
        if (left >= needed * 1000) return false;
        log('[user trade] btc invoice expiry: left=${left ~/ 1000} required=$needed');
        return true;
      }
      final amountBad = _big(d['sats']) != _big(o['want']);
      if (amountBad) log('[user trade] btc invoice amount: invoice=${d['sats']} want=${o['want']}');
      var expiryBad = expired();
      final fair = _ceilDiv(give * rateNum, rateDen);
      var priceBad = _big(o['want']) > fair;
      if (priceBad) {
        log('[user trade] btc invoice price: want=${o['want']} book=$fair');
        if (!amountBad && !expiryBad) {
          priceBad = !await repriced(give, _big(o['want']));
          // The invoice ran on while the quotes were read again.
          if (!priceBad) expiryBad = expired();
        }
      }
      if (amountBad || expiryBad || priceBad) {
        release(maker, '${o['swap']}');
        return null;
      }
      // The route's fee and whole lock, which the payment is held to (a payment to the maker's
      // node through another takes the hops' deltas as well as the invoice's).
      ({BigInt fee, int delay})? rt;
      try {
        rt = await b.payRoute('${o['invoice']}');
      } catch (_) {
        rt = null;
      }
      final fee = rt?.fee ?? BigInt.zero;
      final routeDelay = rt != null && rt.delay > 0 ? rt.delay : (d['min_final_cltv'] as num? ?? 18).toInt();
      try {
        rq = Map<String, dynamic>.from((await run('lightning_receive_quote', {'asset': receiveAsset, 'amount': '$give', 'max_fee_ppm': maxFeePpm})) as Map);
        // The leaf is settled in the operator's next round, at the fee a fresh coin pays.
        sq = Map<String, dynamic>.from(
          (await run('settle_quote', {'asset': receiveAsset, 'value': rq['claimed'], 'expiry': now() ~/ 1000 + 400 * 86400})) as Map,
        );
      } catch (e) {
        log('[user trade] receive quote: $e');
        release(maker, '${o['swap']}');
        return null;
      }
      final spends = _big(d['sats']) + fee;
      if (spends > limit) {
        await _releaseNow(maker, '${o['swap']}');
        give = give - ((spends - limit) * rateDen + rateNum - BigInt.one) ~/ rateNum - BigInt.one;
        if (give < minReceive) return null;
        continue;
      }
      return BtcTerms(
        dir: 'buy',
        receive: _big(sq['after']),
        give: spends,
        fees: [
          if (fee > BigInt.zero) {'asset': 'BTC', 'atoms': fee},
          {'asset': receiveAsset, 'atoms': _big(rq['fee']) + _big(rq['claim_margins']) + _big(sq['fee'])},
        ],
        offer: o,
        decoded: d,
        receiveQuote: rq,
        settle: sq,
        routeFee: fee,
        routeDelay: routeDelay,
        rail: rail,
        level: level,
      );
    }
    return null;
  }

  /// Lets go of priced terms that are not taken: the maker's offer and the wallet's own invoice.
  void drop(String? maker, BtcTerms t) {
    release(maker, '${t.offer['swap']}');
    if (t.invoice != null) _cancel(_forTerms(t), '${t.invoice!['payment_hash']}');
  }

  /// Takes the one step of a confirmed BTC trade; the record is written before anything is signed.
  /// [BtcLapsed]: nothing was signed, the offer and the invoice are let go of, and the record is the
  /// caller's to take back.
  Future<Map<String, dynamic>> confirm(String maker, BtcTerms t, Map<String, dynamic> rec) async {
    final o = t.offer;
    final exp = int.tryParse('${o['expires_at'] ?? ''}');
    if (exp != null && exp * 1000 - now() < firmMarginMs) {
      release(maker, '${o['swap']}');
      if (t.invoice != null) _cancel(_forTerms(t), '${t.invoice!['payment_hash']}');
      throw const BtcLapsed();
    }
    rec['maker'] = maker;
    if (t.rail != null) rec['btcRail'] = t.rail;
    rec['swap'] = o['swap'];
    rec['dir'] = t.dir;
    rec['before'] = [for (final c in ((await run('coins')) as List? ?? const [])) '${(c as Map)['leaf_id']}'];
    if (t.dir == 'sell') {
      rec['hash'] = t.invoice!['payment_hash'];
      rec['invoiceX'] = o['invoice'];
      rec['sats'] = '${t.receive}';
      rec['spends'] = t.quote!['spends'];
      rec['amount'] = t.quote!['amount'];
      rec['settleTargets'] = [
        if (t.settle != null) {'asset': t.settle!['asset'], 'value': t.settle!['value'], 'fee': t.settle!['fee']},
      ];
      await put(rec);
      Map r;
      try {
        r = (await run('lightning_pay', {'invoice': o['invoice'], 'asset': t.quote!['asset'], 'max_fee_ppm': maxFeePpm, 'shown': t.quote})) as Map;
      } catch (e) {
        // What the payment would spend changed since the ticket was shown (the wallet's coins moved
        // meanwhile: a coin arrived or settled, and another one is chosen): nothing was signed, and
        // the price is asked again and shown, never paid on terms nobody saw.
        if (!'$e'.contains('changed since it was shown')) rethrow;
        release(maker, '${o['swap']}');
        if (t.invoice != null) _cancel(_forTerms(t), '${t.invoice!['payment_hash']}');
        throw const BtcLapsed();
      }
      rec['change'] = r['change'];
      final outputs = (r['transfer'] as Map?)?['outputs'];
      final targets = rec['settleTargets'] as List?;
      if (targets?.length == 1 &&
          _big(r['change']) > BigInt.zero &&
          outputs is List &&
          outputs.length > 1 &&
          outputs[1] is String &&
          (outputs[1] as String).isNotEmpty) {
        rec['settleTargets'] = [{...targets![0] as Map, 'leaf_id': outputs[1]}];
      }
      rec['state'] = 'sent';
      rec['sentAt'] = now();
      await put(rec);
      unawaited(fetchJson('$maker/v1/btc/paid', post: {'swap': rec['swap']}).then((_) {}, onError: (_) {}));
      return rec;
    }
    rec['hash'] = t.decoded!['payment_hash'];
    rec['invoiceBtc'] = o['invoice'];
    rec['sats'] = '${t.decoded!['sats']}';
    rec['minFinalCltv'] = t.decoded!['min_final_cltv'];
    rec['routeFee'] = '${t.routeFee}';
    rec['routeDelay'] = t.routeDelay;
    rec['receiveAsset'] = t.receiveQuote!['asset'];
    rec['claimed'] = t.receiveQuote!['claimed'];
    rec['settleTargets'] = [
      {'asset': t.settle!['asset'], 'value': t.settle!['value'], 'fee': t.settle!['fee']},
    ];
    if (o['hold'] == true) rec['hold'] = true;
    await put(rec);
    final r =
        (await run('lightning_receive', {'asset': rec['receiveAsset'], 'amount': t.receiveQuote!['amount'], 'hash': rec['hash'], 'max_fee_ppm': maxFeePpm}))
            as Map;
    // A receive on other terms than the ticket's: the maker is never asked to lock for it and no BTC
    // is paid, so the price is asked again and shown.
    if (r['fee'] != t.receiveQuote!['fee'] || r['value'] != t.receiveQuote!['value']) {
      log('[user trade] the receive changed since it was shown');
      release(maker, '${o['swap']}');
      if (t.invoice != null) _cancel(_forTerms(t), '${t.invoice!['payment_hash']}');
      throw const BtcLapsed();
    }
    rec['invoiceX'] = r['invoice'];
    if (rec['hold'] == true) {
      await put(rec);
      final b = _forRec(rec);
      if (b == null) {
        return _returned(rec, why: 'Bitcoin wallet is not available', releaseOffer: true);
      }
      // Hold-first buy: hand the desk the receive invoice first, validate the desk's
      // acknowledgement, then send the BTC hold payment without blocking (`wait: false`) and
      // nudge the desk so it locks and settles.
      try {
        final lockRes = await fetchJson('$maker/v1/btc/lock', post: {'swap': rec['swap'], 'invoice': r['invoice']});
        const acceptedLockStates = ['awaiting_hold', 'locking', 'locked', 'settled', 'done'];
        if (lockRes['swap'] != rec['swap'] || !acceptedLockStates.contains(lockRes['state'])) {
          log('[user trade] the maker did not accept the hold lock: swap=${lockRes['swap']} state=${lockRes['state']}');
          return _returned(rec, why: 'the other side did not accept the trade', releaseOffer: true);
        }
      } catch (e) {
        log('[user trade] the maker did not accept the hold lock: $e');
        return _returned(rec, why: '$e', releaseOffer: true);
      }
      rec['state'] = 'sent';
      rec['sentAt'] = now();
      rec['paying'] = true;
      await put(rec);
      final st = await _payOnce(rec, b, wait: false);
      if (st['state'] == 'failed') {
        return _returned(rec, why: '${st['reason'] ?? 'the payment failed'}', releaseOffer: true);
      }
      if (st['state'] == 'complete' && st['preimage'] is String && (st['preimage'] as String).isNotEmpty) {
        rec['preimage'] = st['preimage'];
        await put(rec);
        return rec;
      }
      unawaited(fetchJson('$maker/v1/btc/paid', post: {'swap': rec['swap']}).then((_) {}, onError: (_) {}));
      return rec;
    }
    // Nothing of the wallet's is locked until it pays the BTC, which waits for its leaf. From here
    // the trade is under way whatever the maker answers now: a lock it refused is asked for again
    // as the trade is followed, and a receive it never pays lapses and the trade comes back.
    rec['state'] = 'waiting';
    rec['waitingSince'] = now();
    // What the row says the wait is before the library's first answer: the library's own figure for a
    // leaf made by the operator's next round ([settleMinutesOf], its step "round").
    Map? info;
    try {
      info = (await run('info')) as Map?;
    } catch (_) {}
    rec['waitFirstBy'] = (rec['waitingSince'] as int) + settleMinutesOf(info) * 60000;
    await put(rec);
    try {
      await fetchJson('$maker/v1/btc/lock', post: {'swap': rec['swap'], 'invoice': r['invoice']});
    } catch (e) {
      log('[user trade] the maker did not lock yet: $e');
    }
    return rec;
  }

  /// A trade whose step did not answer: the lock under its hash, if the library made one.
  Future<Map<String, dynamic>> found(Map<String, dynamic> rec) async {
    final locks = (await run(rec['dir'] == 'sell' ? 'lightning_payments' : 'lightning_receives')) as Map?;
    final mine = locks == null ? null : locks[rec['hash']];
    if (mine != null) {
      rec['state'] = rec['dir'] == 'sell' || rec['hold'] == true ? 'sent' : 'waiting';
      rec['sentAt'] = now();
    } else if (!(rec['uncertain'] == true && now() - ((rec['uncertainAt'] as num?)?.toInt() ?? 0) < kUncertainMs)) {
      rec['state'] = 'failed';
      rec['error'] = 'not made';
    }
    return put(rec);
  }

  Future<Map<String, dynamic>> advance(Map<String, dynamic> rec) async {
    try {
      _logSync(await run('sync'));
    } catch (e) {
      log('[user trade] sync: $e');
    }
    // A trade's rail that is not there yet (the ark still opening) is followed on the next pass.
    final b = _forRec(rec);
    if (b == null) return put(rec);
    return rec['dir'] == 'sell' ? _advanceSell(rec, b) : _advanceBuy(rec, b);
  }

  /// Selling: the BTC comes to the wallet's invoice; its payment of the asset is settled with the
  /// preimage, which the wallet hands the operator too.
  Future<Map<String, dynamic>> _advanceSell(Map<String, dynamic> rec, BtcLightning b) async {
    final hash = '${rec['hash']}';
    final p = (((await run('lightning_payments')) as Map?)?[hash] as Map?) ?? const {};
    rec['payState'] = p['state'];
    Map<String, dynamic> inv;
    try {
      inv = await b.invoiceStatus(hash);
    } catch (_) {
      inv = {'status': 'unknown'};
    }
    if (inv['status'] == 'paid') {
      rec['btcPaid'] = true;
      if (p['state'] != 'paid' && inv['preimage'] != null && rec['posted'] != true) {
        try {
          await run('lightning_post_preimage', {'hash': hash, 'preimage': inv['preimage']});
          rec['posted'] = true;
        } catch (e) {
          log('[user trade] post preimage: $e');
        }
      }
      if (p['state'] == 'paid' && await settleStep(rec)) {
        rec['state'] = 'settled';
        rec['settledAt'] = now();
      }
      return put(rec);
    }
    if (p['state'] == 'returned') {
      // The maker never paid: the payment failed back and its leaf came back, less its margins.
      rec['state'] = 'returned';
      rec['returnedAt'] = now();
      _cancel(b, hash);
      final before = {...((rec['before'] as List?) ?? const []).map((e) => '$e')};
      final pay = (rec['ticket'] as Map)['payAsset'];
      final back =
          ((await run('coins')) as List? ?? const [])
              .cast<Map>()
              .where((c) => c['state'] == 'live' && !before.contains('${c['leaf_id']}') && c['asset'] == pay)
              .fold<BigInt>(BigInt.zero, (n, c) => n + _big(c['value'])) -
          _big(rec['change']);
      final lost = _big(rec['spends']) - back;
      if (lost > BigInt.zero) {
        rec['feesPaid'] = [
          {'asset': pay, 'atoms': '$lost'},
        ];
      }
      return put(rec);
    }
    return put(rec);
  }

  /// Buying: wait for the leaf, then pay the BTC, then claim and settle the leaf.
  Future<Map<String, dynamic>> _advanceBuy(Map<String, dynamic> rec, BtcLightning b) async {
    final hash = '${rec['hash']}';
    final lock = (rec['routeDelay'] as num?)?.toInt() ?? (rec['minFinalCltv'] as num?)?.toInt() ?? 18;
    final rcv = (((await run('lightning_receives')) as Map?)?[hash] as Map?) ?? const {};
    rec['receiveState'] = rcv['state'];
    if (rec['hold'] == true) return _advanceBuyHold(rec, b, rcv);
    if (rec['state'] == 'waiting') {
      if (rcv['state'] == 'failed') {
        rec['state'] = 'returned';
        rec['returnedAt'] = now();
        return put(rec);
      }
      // A maker that has not paid the asset in by now is not going to: nothing of the wallet's has
      // moved, so the trade comes back and the maker lets its offer go. The wallet never pays BTC for
      // a trade it has called returned.
      final since = ((rec['waitingSince'] ?? rec['at']) as num?)?.toInt() ?? now();
      if ((rcv['state'] == 'waiting' || rcv['state'] == null) && now() - since >= kMakerLockMs) {
        release('${rec['maker']}', '${rec['swap']}');
        rec['state'] = 'returned';
        rec['returnedAt'] = now();
        rec['why'] = 'the maker did not lock its side in time';
        return put(rec);
      }
      // The maker's lock, asked for again in case it missed it.
      if (rcv['state'] == 'waiting') {
        fetchJson('${rec['maker']}/v1/btc/lock', post: {'swap': rec['swap'], 'invoice': rec['invoiceX']}).catchError((_) => <String, dynamic>{});
      }
      Map r;
      try {
        r = (await run('lightning_receive_ready', {'hash': hash, 'need_seconds': needSeconds(lock)})) as Map;
      } catch (e) {
        // Only the library's refusal says the leaf will never do (nothing of the wallet's has left);
        // an operator that does not answer now is asked again.
        if (!isRefusal(e)) {
          log('[user trade] not ready yet: $e');
          return put(rec);
        }
        log('[user trade] the leaf will not do: $e');
        rec['state'] = 'returned';
        rec['returnedAt'] = now();
        rec['why'] = '$e';
        return put(rec);
      }
      if (r['ready'] != true) {
        if (r['why'] != rec['readyWhy']) log('[user trade] not yet: ${r['why']}');
        rec['readyWhy'] = r['why'];
        // The wait the row states: the library's own (`usual_in_seconds`, else `final_in_seconds`, and
        // its step), kept while the step stands or moves on. While the maker has not paid in
        // (`payment`, which no round bounds) it is the time the maker has to lock its side.
        final prev = rec['waitBy'] is Map && (rec['waitBy'] as Map)['step'] != 'payment' ? rec['waitBy'] as Map : null;
        rec['waitBy'] = r['waiting_for'] == 'payment'
            ? {'finalBy': (((rec['waitingSince'] ?? rec['at']) as num?)?.toInt() ?? now()) + kMakerLockMs, 'step': 'payment'}
            : nextFinalBy(prev, r, now());
        return put(rec);
      }
      rec['state'] = 'sent';
      rec['sentAt'] = now();
      rec['paying'] = true;
      await put(rec);
    }
    if (rec['state'] == 'sent' && rec['preimage'] == null) {
      Map<String, dynamic> st;
      try {
        st = await b.payStatus(hash);
      } catch (_) {
        st = {'state': 'none'};
      }
      // The asset is final only after Bitcoin blocks, which can outlast the maker's invoice: one
      // that runs out soon is renewed by the maker under the same hash, for the same amount, on no
      // longer a lock or a higher fee, or the trade comes back with nothing paid. An invoice that
      // ran out is never paid.
      if (st['state'] == 'none' && !await _freshInvoice(rec, b, lock)) {
        release('${rec['maker']}', '${rec['swap']}');
        rec['state'] = 'returned';
        rec['returnedAt'] = now();
        rec['why'] = 'the maker\'s invoice ran out while the trade waited';
        rec['whyKind'] = 'lapsed';
        return put(rec);
      }
      if (st['state'] == 'none') {
        st = await b.pay(invoice: '${rec['invoiceBtc']}', maxFeeSats: _big(rec['routeFee']), maxDelay: lock + kExtraBlocks);
      }
      if (st['state'] == 'failed') {
        // Nothing was paid: the leaf stays unclaimed and goes back to the maker.
        rec['state'] = 'returned';
        rec['returnedAt'] = now();
        rec['why'] = st['reason'] ?? 'the payment failed';
        return put(rec);
      }
      if (st['state'] != 'complete') return put(rec);
      rec['preimage'] = st['preimage'];
      await put(rec);
      // The operator is handed the preimage before anything else, so what was bought never rests on
      // the app staying open: the operator serves it, and the wallet on any device claims the asset at
      // its next sync. Safe to hand on: it opens the wallet's leaf only with the wallet's own key, and
      // the maker, paid, knows it already.
      await _postPreimage(rec);
      await run('lightning_receive_preimage', {'hash': hash, 'preimage': st['preimage']});
      try {
        await run('sync');
      } catch (e) {
        log('[user trade] sync: $e');
      }
    }
    // Handed on once more while the claim has not run, should the first try have failed.
    if (rec['preimage'] != null && rec['posted'] != true && rec['receiveState'] != 'received') await _postPreimage(rec);
    if (rec['preimage'] != null) {
      final r2 = (((await run('lightning_receives')) as Map?)?[hash] as Map?) ?? const {};
      rec['receiveState'] = r2['state'];
      if (r2['state'] != 'received') return put(rec);
      // The coin the claim made is the one settled, named by its id: its value is the quote's only
      // while the operator's fee rates hold, and a coin looked for by a value it no longer has is
      // never found.
      final targets = (rec['settleTargets'] as List?) ?? const [];
      if (r2['leaf'] != null && targets.length == 1 && (targets[0] as Map)['leaf_id'] == null) {
        rec['settleTargets'] = [
          {...(targets[0] as Map), 'leaf_id': r2['leaf']},
        ];
        await put(rec);
      }
      // The claimed coin is settled in the next round, at no more than the ticket's fee.
      if (await settleStep(rec)) {
        rec['state'] = 'settled';
        rec['settledAt'] = now();
      }
    }
    return put(rec);
  }

  /// Buying with a hold invoice: follow the non-blocking BTC payment via `payStatus` until the
  /// desk locks and settles (revealing the preimage) or cancels the hold (returning the BTC
  /// cleanly), then claim the receive and settle into a round.
  Future<Map<String, dynamic>> _advanceBuyHold(Map<String, dynamic> rec, BtcLightning b, Map rcv) async {
    final hash = '${rec['hash']}';
    if (rec['state'] == 'waiting') {
      rec['state'] = 'sent';
      rec['sentAt'] ??= now();
      await put(rec);
    }
    if (rec['state'] == 'sent' && rec['preimage'] == null) {
      // If the leaf library already learned the preimage (e.g. desk settled and posted it to the
      // operator while the local BTC wallet store was reset), adopt it rather than abandoning.
      final libPreimage = _knownHoldPreimage(rcv);
      if (libPreimage != null) {
        rec['preimage'] = libPreimage;
        await put(rec);
      }
    }
    if (rec['state'] == 'sent' && rec['preimage'] == null) {
      final st = await _payState(rec, b);
      if (st['state'] == 'pending') {
        unawaited(fetchJson('${rec['maker']}/v1/btc/paid', post: {'swap': rec['swap']}).then((_) {}, onError: (_) {}));
        return put(rec);
      }
      if (st['state'] == 'unknown') return put(rec);
      if (st['state'] == 'failed' || st['state'] == 'none') {
        // Before treating a missing/failed local payment as terminal after pay was called, check
        // whether the desk already locked or settled the swap (protects against a reset BTC store
        // abandoning a live or settled hold trade). A transient error reaching the desk is
        // inconclusive, so keep retrying rather than abandoning.
        if (rec['payCalledAt'] != null) {
          Map<String, dynamic>? desk;
          try {
            desk = await fetchJson('${rec['maker']}/v1/btc/paid', post: {'swap': rec['swap']});
          } catch (_) {
            return put(rec);
          }
          if (const ['locking', 'locked', 'settled', 'done'].contains(desk['state'])) {
            return put(rec);
          }
        }
        final why = rec['payCalledAt'] == null
            ? 'the trade did not finish starting'
            : '${st['reason'] ?? 'the payment did not go through'}';
        return _returned(rec, why: why, releaseOffer: true);
      }
      if (st['state'] != 'complete') return put(rec);
      rec['preimage'] = st['preimage'];
      await put(rec);
    }
    if (rec['preimage'] != null && rec['receiveState'] != 'received') {
      await _claimHold(rec, rcv);
      try {
        _logSync(await run('sync'));
      } catch (e) {
        log('[user trade] sync: $e');
      }
    }
    if (rec['preimage'] != null) {
      final r2 = (((await run('lightning_receives')) as Map?)?[hash] as Map?) ?? const {};
      rec['receiveState'] = r2['state'];
      if (r2['state'] != 'received') return put(rec);
      final targets = (rec['settleTargets'] as List?) ?? const [];
      if (r2['leaf'] != null && targets.length == 1 && (targets[0] as Map)['leaf_id'] == null) {
        rec['settleTargets'] = [
          {...(targets[0] as Map), 'leaf_id': r2['leaf']},
        ];
        await put(rec);
      }
      if (await settleStep(rec)) {
        rec['state'] = 'settled';
        rec['settledAt'] = now();
      }
    }
    return put(rec);
  }
}

extension on BtcTrades {
  String? _knownHoldPreimage(Map rcv) {
    final p = rcv['preimage'];
    return p is String && p.isNotEmpty ? p : null;
  }

  Future<void> _claimHold(Map<String, dynamic> rec, Map rcv) async {
    final hash = '${rec['hash']}';
    Map rNow = rcv;
    try {
      final all = (await run('lightning_receives')) as Map?;
      if (all != null && all[hash] is Map) rNow = all[hash] as Map;
    } catch (_) {}
    if (rec['posted'] != true && rNow['state'] != 'received') await _postPreimage(rec);
    if (rNow['state'] != 'received') {
      try {
        await run('lightning_receive_preimage', {'hash': hash, 'preimage': rec['preimage']});
      } catch (e) {
        log('[user trade] receive preimage: $e');
      }
    }
  }

  int? _payMaxDelay(Map<String, dynamic> rec) {
    final base = (rec['routeDelay'] as num?)?.toInt() ?? (rec['minFinalCltv'] as num?)?.toInt() ?? 18;
    if (base <= 0) return null;
    return base + kExtraBlocks;
  }

  /// Pays the purchase's BTC once: the call is recorded before it goes out, and marked answered
  /// once the wallet's Lightning answers definitively.
  Future<Map<String, dynamic>> _payOnce(Map<String, dynamic> rec, BtcLightning b, {bool wait = true}) async {
    final maxDelay = _payMaxDelay(rec);
    if (maxDelay == null) {
      return {'state': 'failed', 'reason': 'refused: the payment\'s lock bound is not a positive whole number of blocks'};
    }
    final hash = '${rec['hash']}';
    rec['payCalledAt'] = now();
    rec['payAnswered'] = false;
    await put(rec);
    _payCalls[hash] = (_payCalls[hash] ?? 0) + 1;
    try {
      final st = await b.pay(
        invoice: '${rec['invoiceBtc']}',
        maxFeeSats: _big(rec['routeFee']),
        maxDelay: maxDelay,
        wait: wait,
      );
      final s = st['state'];
      // Only definitive wallet answers mark `payAnswered`; `none`/`unknown` can come from a caught
      // transport error falling back to `payStatus`, so `kPaySettleMs` must still guard those.
      if (s == 'complete' || s == 'pending' || s == 'failed') {
        rec['payAnswered'] = true;
        await put(rec);
      }
      return st;
    } catch (e) {
      log('[user trade] the payment did not answer: $e');
      return {'state': 'unknown', 'reason': '$e'};
    } finally {
      final n = (_payCalls[hash] ?? 1) - 1;
      if (n > 0) {
        _payCalls[hash] = n;
      } else {
        _payCalls.remove(hash);
      }
    }
  }

  /// How the purchase's BTC payment stands: `complete` (with preimage), `pending`, `unknown`, or
  /// for certain not made: `failed` or `none` (no in-flight call and past [kPaySettleMs] for an
  /// unanswered call).
  Future<Map<String, dynamic>> _payState(Map<String, dynamic> rec, BtcLightning b) async {
    final hash = '${rec['hash']}';
    Map<String, dynamic> st;
    try {
      st = await b.payStatus(hash);
    } catch (e) {
      return {'state': 'unknown', 'reason': '$e'};
    }
    final s = st['state'];
    if (s == 'complete' && st['preimage'] is String && (st['preimage'] as String).isNotEmpty) return st;
    if (s == 'pending') return {'state': 'pending'};
    if (s == 'failed' || s == 'none') {
      if (_payCalls.containsKey(hash)) return {'state': 'pending'};
      final calledAt = (rec['payCalledAt'] as num?)?.toInt();
      if (s == 'none' && calledAt != null && rec['payAnswered'] != true && now() - calledAt < kPaySettleMs) {
        return {'state': 'pending'};
      }
      return {'state': s, if (st['reason'] != null) 'reason': st['reason']};
    }
    return {'state': 'unknown'};
  }

  Future<Map<String, dynamic>> _returned(
    Map<String, dynamic> rec, {
    String? why,
    String? whyKind,
    bool releaseOffer = false,
  }) {
    if (releaseOffer) release(rec['maker'] as String?, rec['swap'] as String?);
    rec['state'] = 'returned';
    rec['returnedAt'] = now();
    if (why != null && why.isNotEmpty) rec['why'] = why;
    if (whyKind != null && whyKind.isNotEmpty) rec['whyKind'] = whyKind;
    return put(rec);
  }
  /// Hands the operator the preimage of a purchase whose BTC is paid; `posted` once it took it.
  Future<void> _postPreimage(Map<String, dynamic> rec) async {
    try {
      await run('lightning_post_preimage', {'hash': rec['hash'], 'preimage': rec['preimage']});
      rec['posted'] = true;
      await put(rec);
    } catch (e) {
      log('[user trade] post preimage: $e');
    }
  }

  /// What a sync said of the trade's steps that did not go: a participation or Lightning step's
  /// error or refusal, or a witness that did not succeed (then the wallet moves nothing on).
  void _logSync(Object? v) {
    if (v is! Map) return;
    for (final k in ['participations', 'lightning']) {
      final x = v[k];
      if (x is Map && x['error'] != null) log('[user trade] sync $k: ${x['error']}');
      if (x is Map && x['note'] != null) log('[user trade] sync $k: ${x['note']}');
      if (x is List) {
        for (final s in x) {
          if (s is Map && (s['error'] != null || s['refused'] != null)) log('[user trade] sync $k: $s');
        }
      }
    }
  }

  /// The maker's invoice for a purchase, renewed when it runs out within [kInvoiceLeftSeconds]:
  /// the same hash and amount, a final delta, fee and lock no greater than the trade allowed.
  /// True when it can be paid now; false when it cannot (the maker gives no new one, or not one
  /// like it). The web wallet's freshInvoice().
  Future<bool> _freshInvoice(Map<String, dynamic> rec, BtcLightning b, int lock) async {
    double left(Map d) => (d['expires_at'] as num).toDouble() - now() / 1000;
    Map<String, dynamic> cur;
    try {
      cur = await b.decode('${rec['invoiceBtc']}');
    } catch (_) {
      return false;
    }
    if (left(cur) >= kInvoiceLeftSeconds) return true;
    Map<String, dynamic> o;
    try {
      o = await fetchJson('${rec['maker']}/v1/btc/invoice', post: {'swap': rec['swap']});
    } catch (e) {
      log('[user trade] the maker gave no new invoice: $e');
      return false;
    }
    Map<String, dynamic> n;
    try {
      n = await b.decode('${o['invoice']}');
    } catch (_) {
      return false;
    }
    final cltv = (rec['minFinalCltv'] as num?)?.toInt() ?? 18;
    if (n['payment_hash'] != rec['hash'] ||
        _big(n['sats']) != _big(rec['sats']) ||
        left(n) < kInvoiceLeftSeconds ||
        ((n['min_final_cltv'] as num?)?.toInt() ?? 18) > cltv) {
      log('[user trade] the maker\'s new invoice is not the trade\'s');
      return false;
    }
    ({BigInt fee, int delay})? rt;
    try {
      rt = await b.payRoute('${o['invoice']}');
    } catch (_) {
      rt = null;
    }
    if (rt != null && (rt.fee > _big(rec['routeFee']) || rt.delay > lock)) {
      log('[user trade] the new invoice\'s route costs more than the trade allowed');
      return false;
    }
    rec['invoiceBtc'] = o['invoice'];
    await put(rec);
    log('[user trade] the maker renewed its invoice for ${rec['swap']}');
    return true;
  }
}

class BtcLapsed implements Exception {
  const BtcLapsed();
  @override
  String toString() => 'the price is no longer held';
}
