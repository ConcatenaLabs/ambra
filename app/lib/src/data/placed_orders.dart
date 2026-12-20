import 'dart:convert';

import 'app_store.dart';

/// A same-chain COVENANT order this wallet placed (funded on-chain).
///
/// Fund-safety: a covenant is funded ON-CHAIN before its offer is posted to the relay, so if the post
/// fails (a relay reject, a dropped connection) the funds would otherwise sit in a covenant with no
/// local record to reclaim them. We persist this record — with the material needed to rebuild the
/// covenant for a REFUND reclaim (preparedJson, makerIndex, covenant spk, expiry) — BEFORE the post,
/// keyed by the funding outpoint (covTxid:covVout), and flip [posted] true once the relay accepts it.
class PlacedCovenant {
  final String covTxid;
  final int covVout;
  final String? offerId; // set once the offer is finalized (needed to cancel a live order)
  final String pay; // asset A (sold) id hex
  final String receive; // asset B (wanted) id hex
  final String sellAtoms;
  final String recvAtoms;
  final int makerIndex; // re-derives the maker payout for a reclaim
  final String covenantSpkHex;
  final String preparedJson; // the covenant recipe — enough to rebuild for a REFUND reclaim
  final int expiryLocktime; // the covenant becomes reclaimable at this block height
  final bool posted; // true once the relay accepted the offer
  final int createdMs;

  /// SBTC silent peg: this covenant LOCKS SBTC (`pay`) but was ADVERTISED as
  /// [advertiseAs] (the BTC sentinel) so it rests in the asset/BTC market (the ONE
  /// place SBTC touches the DEX). Tagged so the cancel/reclaim path knows to peg the
  /// reclaimed SBTC back OUT to real BTC — the user paid BTC and expects BTC back.
  /// Absent (false / null) for ordinary same-chain covenant orders. Mirrors the web
  /// wallet's PLACED `pegged`/`advertiseAs` tag (swap.js placeCovenant).
  final bool pegged;
  final String? advertiseAs;

  /// Rebuilt from the note its funding carries (order_notes.dart), after a restore from the phrase
  /// or a reinstall left no record of it: [covTxid]:[covVout] is where its coin rested when it was
  /// found, and it was never posted from this phone.
  final bool fromNote;

  PlacedCovenant({
    required this.covTxid,
    required this.covVout,
    this.offerId,
    required this.pay,
    required this.receive,
    required this.sellAtoms,
    required this.recvAtoms,
    required this.makerIndex,
    required this.covenantSpkHex,
    required this.preparedJson,
    required this.expiryLocktime,
    required this.posted,
    required this.createdMs,
    this.pegged = false,
    this.advertiseAs,
    this.fromNote = false,
  });

  /// Stable identity: the funding outpoint (known the instant the covenant is funded).
  String get key => '$covTxid:$covVout';

  Map<String, dynamic> toJson() => {
        'covTxid': covTxid,
        'covVout': covVout,
        'offerId': offerId,
        'pay': pay,
        'receive': receive,
        'sellAtoms': sellAtoms,
        'recvAtoms': recvAtoms,
        'makerIndex': makerIndex,
        'covenantSpkHex': covenantSpkHex,
        'preparedJson': preparedJson,
        'expiryLocktime': expiryLocktime,
        'posted': posted,
        'createdMs': createdMs,
        'pegged': pegged,
        'advertiseAs': advertiseAs,
        if (fromNote) 'fromNote': true,
      };

  factory PlacedCovenant.fromJson(Map<String, dynamic> j) => PlacedCovenant(
        covTxid: j['covTxid'] as String,
        covVout: (j['covVout'] as num).toInt(),
        offerId: j['offerId'] as String?,
        pay: j['pay'] as String,
        receive: j['receive'] as String,
        sellAtoms: j['sellAtoms'].toString(),
        recvAtoms: j['recvAtoms'].toString(),
        makerIndex: (j['makerIndex'] as num).toInt(),
        covenantSpkHex: j['covenantSpkHex'] as String,
        preparedJson: j['preparedJson'] as String,
        expiryLocktime: (j['expiryLocktime'] as num?)?.toInt() ?? 0,
        posted: j['posted'] as bool? ?? false,
        createdMs: (j['createdMs'] as num?)?.toInt() ?? 0,
        pegged: j['pegged'] as bool? ?? false,
        advertiseAs: j['advertiseAs'] as String?,
        fromNote: j['fromNote'] as bool? ?? false,
      );

  /// This order at the coin it rests at now (a partial fill re-rested the remainder at the same
  /// script): the outpoint a reclaim spends, and the amount still locked.
  PlacedCovenant atCoin({required String txid, required int vout, required String sellAtoms}) => PlacedCovenant(
        covTxid: txid,
        covVout: vout,
        offerId: offerId,
        pay: pay,
        receive: receive,
        sellAtoms: sellAtoms,
        recvAtoms: recvAtoms,
        makerIndex: makerIndex,
        covenantSpkHex: covenantSpkHex,
        preparedJson: preparedJson,
        expiryLocktime: expiryLocktime,
        posted: posted,
        createdMs: createdMs,
        pegged: pegged,
        advertiseAs: advertiseAs,
        fromNote: fromNote,
      );

  PlacedCovenant copyWith({String? offerId, bool? posted}) => PlacedCovenant(
        covTxid: covTxid,
        covVout: covVout,
        offerId: offerId ?? this.offerId,
        pay: pay,
        receive: receive,
        sellAtoms: sellAtoms,
        recvAtoms: recvAtoms,
        makerIndex: makerIndex,
        covenantSpkHex: covenantSpkHex,
        preparedJson: preparedJson,
        expiryLocktime: expiryLocktime,
        posted: posted ?? this.posted,
        createdMs: createdMs,
        pegged: pegged,
        advertiseAs: advertiseAs,
        fromNote: fromNote,
      );
}

/// The output index of a covenant funding whose output was not located yet: the record is written
/// as soon as the funding is broadcast, and the reclaim locates the output itself.
const int kVoutUnknown = -1;

/// Persistent store of placed covenant orders (recorded before the post — see [PlacedCovenant]).
class PlacedOrders {
  static const _key = 'ambra.dex.placed';

  /// The placed orders; a list that cannot be read or decoded throws [StoreUnreadable], never an empty
  /// one, so [put] and [remove] never write a shorter list over it.
  static Future<List<PlacedCovenant>> list() async {
    final s = await AppStore.instance.read(_key);
    if (s == null || s.isEmpty) return [];
    try {
      final arr = jsonDecode(s) as List<dynamic>;
      return arr.map((e) => PlacedCovenant.fromJson(e as Map<String, dynamic>)).toList();
    } catch (e) {
      throw StoreUnreadable(_key, 'the placed orders do not decode: $e');
    }
  }

  static Future<void> _save(List<PlacedCovenant> items) =>
      AppStore.instance.write(_key, jsonEncode(items.map((e) => e.toJson()).toList()));

  /// Add or replace a record by its funding-outpoint key (newest first).
  static Future<void> put(PlacedCovenant rec) async {
    final items = await list();
    items.removeWhere((e) => e.key == rec.key);
    items.insert(0, rec);
    await _save(items);
  }

  /// Add [rec] unless a record already holds its covenant script or its funding outpoint: an order
  /// rebuilt from its note never replaces the record this phone wrote. True when it was added.
  static Future<bool> putIfNew(PlacedCovenant rec) async {
    final items = await list();
    final spk = rec.covenantSpkHex.toLowerCase();
    if (items.any((e) => e.key == rec.key || e.covenantSpkHex.toLowerCase() == spk)) return false;
    items.insert(0, rec);
    await _save(items);
    return true;
  }

  /// Replace the record at [oldKey] by [rec] (same place in the list), only if it is still there:
  /// a record written or removed meanwhile is left as it is. True when it was replaced.
  static Future<bool> replace(String oldKey, PlacedCovenant rec) async {
    final items = await list();
    final i = items.indexWhere((e) => e.key == oldKey);
    if (i < 0) return false;
    items[i] = rec;
    await _save(items);
    return true;
  }

  static Future<void> remove(String key) async {
    final items = await list();
    items.removeWhere((e) => e.key == key);
    await _save(items);
  }
}

/// An nLockTime at or above this is a median time (unix seconds); below it, a block height.
const int kLocktimeThreshold = 500000000;

/// Where an order's refund lock stands at the tip (the web wallet's covenant-flow.js `lockState`).
/// An order placed on this phone locks to a height; one placed by the web wallet (and found again
/// from its note) usually to a median time.
class OrderLock {
  const OrderLock({required this.time, required this.known, required this.open, required this.until, this.blocksLeft});

  /// A median-time lock (else a height).
  final bool time;

  /// The tip value the lock needs (its height, or its median time) is known.
  final bool known;

  /// A refund spent now is final: the tip has reached the height, or its median time has passed
  /// the time (BIP 113).
  final bool open;

  /// When it opens: `block N`, or a UTC date and time.
  final String until;

  /// Blocks left until a height lock opens, when the tip is known.
  final int? blocksLeft;
}

OrderLock orderLock(int expiry, {required int tipHeight, int? tipMedianTime}) {
  String two(int n) => n.toString().padLeft(2, '0');
  if (expiry >= kLocktimeThreshold) {
    final d = DateTime.fromMillisecondsSinceEpoch(expiry * 1000, isUtc: true);
    final until = '${d.year}-${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)} UTC';
    final t = tipMedianTime ?? 0;
    return OrderLock(time: true, known: t > 0, open: t > 0 && t > expiry, until: until);
  }
  final known = tipHeight > 0;
  return OrderLock(
    time: false,
    known: known,
    open: known && tipHeight >= expiry,
    until: 'block $expiry',
    blocksLeft: known ? (expiry - tipHeight).clamp(0, expiry) : null,
  );
}
