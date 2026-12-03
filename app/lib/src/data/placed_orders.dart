import 'dart:convert';

import 'package:http/http.dart' as http;

import 'config.dart';
import 'secure_store.dart';
import 'store_log.dart';
import 'trade_slots.dart';
import 'stored_registry.dart';
export 'stored_registry.dart' show kPlacedOrdersKey;

/// The secure-store key (and file-copy name) of the placed orders.

/// How long a record of an order whose funding was never seen is kept before it clears itself.
const kUnfundedOrderTtl = Duration(hours: 1);

/// A same-chain COVENANT order this wallet placed.
///
/// Fund-safety: the record holds the only copy of what rebuilds the covenant for a REFUND reclaim
/// (preparedJson, makerIndex, covenant spk, expiry). So it is written, and read back from both of its
/// copies, BEFORE the covenant is funded, with no funding transaction yet ([funded] false); the funding
/// is refused when that fails. Once the funding is broadcast its txid is filled in, and [posted] flips
/// true once the relay accepts the offer. A record whose funding is never seen clears itself
/// ([PlacedOrders.resolveUnfunded]).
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

  /// The covenant's address, where the resolver looks for a funding the record did not learn.
  final String covenantAddress;

  /// The order's id in its list: the covenant's script, unique per order and known before funding.
  String get id => covenantSpkHex;

  /// Kept by an earlier version and found again at the update: the row says so.
  final bool cameBack;

  /// Whether the funding transaction is known.
  bool get funded => covTxid.isNotEmpty;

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
    this.covenantAddress = '',
    this.cameBack = false,
  });

  /// Stable identity: the funding outpoint (known the instant the covenant is funded).
  String get key => '$covTxid:$covVout';

  Map<String, dynamic> toJson() => {
        'id': id,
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
        'covenantAddress': covenantAddress,
        if (cameBack) 'cameBack': true,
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
        covenantAddress: j['covenantAddress'] as String? ?? '',
        cameBack: j['cameBack'] == true,
      );

  PlacedCovenant copyWith({String? offerId, bool? posted, String? covTxid, int? covVout}) => PlacedCovenant(
        covTxid: covTxid ?? this.covTxid,
        covVout: covVout ?? this.covVout,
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
        covenantAddress: covenantAddress,
        cameBack: cameBack,
      );
}

/// The output index of a covenant funding whose output was not located yet: the record is written
/// as soon as the funding is broadcast, and the reclaim locates the output itself.
const int kVoutUnknown = -1;

/// Persistent store of placed covenant orders: a list with a file copy and a marker
/// ([TradeListStore], `marked`), so neither a session that cannot open the secure store nor a lost
/// copy can replace the list with one that lacks an order.
class PlacedOrders {
  static final TradeListStore _list =
      TradeListStore(listKey: kPlacedOrdersKey, legacyKey: kPlacedOrderOldKey, marked: true);

  /// The placed orders. Throws [SecureStoreUnavailable] when neither copy can be read but the marker
  /// says there are orders.
  static Future<List<PlacedCovenant>> list() async {
    final out = <PlacedCovenant>[];
    for (final e in (await _list.readAll()).entries) {
      try {
        out.add(PlacedCovenant.fromJson(e));
      } catch (_) {}
    }
    out.sort((a, b) => b.createdMs.compareTo(a.createdMs));
    return out;
  }

  /// Add or replace a record by its id (the covenant script).
  static Future<void> put(PlacedCovenant rec) => _list.upsert(rec.toJson());

  /// Write [rec] and read it back from both copies. Called before the covenant is funded: when it
  /// throws, the funding must not happen.
  static Future<void> putBeforeFunding(PlacedCovenant rec) => _list.upsertVerified(rec.toJson());

  /// Remove the record whose funding outpoint is [key] ([PlacedCovenant.key]).
  static Future<void> remove(String key) =>
      _list.removeWhere((e) => '${e['covTxid'] ?? ''}:${e['covVout'] ?? ''}' == key, reason: 'placed order removed');

  /// Remove a record that was never funded (its funding failed before the broadcast).
  static Future<void> removeUnfunded(PlacedCovenant rec) async {
    await requireThisWallets(kPlacedOrdersKey, rec.id);
    await _list.removeWhere((e) => '${e['id'] ?? ''}' == rec.id && '${e['covTxid'] ?? ''}'.isEmpty,
        reason: 'order never funded');
  }

  /// For every record whose funding is not known: look for it at the covenant's address. Found, the
  /// record gets its funding transaction; not found after [kUnfundedOrderTtl], the record clears itself.
  /// A lookup that fails changes nothing.
  static Future<void> resolveUnfunded({Future<http.Response> Function(Uri url)? get, int? nowMs, bool byPerson = false}) async {
    final fetch = get ?? (Uri u) => http.get(u, headers: {...Backend.authHeaders}).timeout(const Duration(seconds: 20));
    if (!SecureSession.mayResume(byPerson: byPerson)) return;
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    for (final rec in await onlyThisWallets(kPlacedOrdersKey, await list(), (r) => r.id)) {
      if (rec.funded) continue;
      try {
        final found = rec.covenantAddress.isEmpty ? null : await _fundingAt(fetch, rec);
        if (found != null) {
          await put(rec.copyWith(covTxid: found.$1, covVout: found.$2));
          storeLog('placed order ${rec.id.substring(0, 12)}: funding found (${found.$1})');
        } else if (now - rec.createdMs > kUnfundedOrderTtl.inMilliseconds) {
          await removeUnfunded(rec);
          storeLog('placed order ${rec.id.substring(0, 12)}: never funded - cleared');
        }
      } catch (e) {
        storeLog('placed order ${rec.id.substring(0, 12)}: funding lookup failed ($e) - left as it is');
      }
    }
  }

  static Future<(String, int)?> _fundingAt(Future<http.Response> Function(Uri) fetch, PlacedCovenant rec) async {
    final r = await fetch(Uri.parse('${Backend.esplora}/address/${rec.covenantAddress}/txs'));
    if (r.statusCode != 200) throw Exception('esplora /address returned ${r.statusCode}');
    for (final tx in (jsonDecode(r.body) as List)) {
      final vout = (tx as Map)['vout'] as List? ?? const [];
      for (var i = 0; i < vout.length; i++) {
        if ('${(vout[i] as Map)['scriptpubkey'] ?? ''}'.toLowerCase() == rec.covenantSpkHex.toLowerCase()) {
          return ('${tx['txid']}', i);
        }
      }
    }
    return null;
  }
}
