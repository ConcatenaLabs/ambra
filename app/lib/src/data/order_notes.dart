// order_notes.dart: the resting orders the wallet's own notes rebuild (ambra#254).
//
// A resting order's funding carries a note of its terms, sealed to a key only the phrase gives
// (ambra_core order_note.rs: the web wallet's order-note.js format, so either wallet restores the
// other's orders). A restore from the phrase, or a reinstall, leaves no record of an order in
// `ambra.dex.placed`; the core reads the wallet's own transactions, opens their notes, and keeps an
// order only when its terms derive the covenant's very script. Here each such order goes back in My
// orders at the coin it rests at now, so Reclaim takes it back. An order filled whole or taken back
// is not listed again.

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;

import '../rust/api.dart' as core;
import 'config.dart';
import 'placed_orders.dart';
import 'wallet_repository.dart';

/// Where an order's coin is now.
sealed class OrderCoin {
  const OrderCoin();
}

/// Unspent at the order's script: the funding's output, or the remainder a partial fill re-rested.
class RestsAt extends OrderCoin {
  const RestsAt(this.txid, this.vout, this.value);
  final String txid;
  final int vout;
  final BigInt value;

  /// The outpoint, as a record keys it.
  String get key => '$txid:$vout';
}

/// Nothing left at the script, and everything that touched it is in a block: filled whole or
/// taken back.
class Gone extends OrderCoin {
  const Gone();
}

/// The id the explorer indexes a script by, for `/scripthash/<id>/utxo` and `/txs`: the SHA-256 of
/// the script's bytes, in the order SHA-256 gives them. Electrum's protocol byte-reverses it; this
/// explorer does not, and answers the reversed id with an empty list, which reads exactly like
/// "nothing there" (the web wallet's explorer-script-hash.js, #704 and #708).
String explorerScriptHash(String spkHex) {
  if (!RegExp(r'^([0-9a-fA-F]{2})+$').hasMatch(spkHex)) throw FormatException('not a script', spkHex);
  final bytes = <int>[for (var i = 0; i < spkHex.length; i += 2) int.parse(spkHex.substring(i, i + 2), radix: 16)];
  return sha256.convert(bytes).toString();
}

typedef HttpGet = Future<http.Response> Function(Uri url);

Future<http.Response> _get(Uri u) => http.get(u, headers: {...Backend.authHeaders}).timeout(const Duration(seconds: 30));

Future<Object?> _json(HttpGet get, String path) async {
  final r = await get(Uri.parse('${Backend.esplora}$path'));
  if (r.statusCode != 200) throw Exception('esplora $path returned ${r.statusCode}');
  return jsonDecode(r.body);
}

/// Where the coin of the order at [spkHex] that locks [pay] (display hex) is now: the largest
/// unspent coin of [pay] at the script; [Gone] when there is none and the script's history is all
/// in blocks; null when it cannot be told yet (nothing indexed, a spend still in the mempool).
/// A coin whose outpoint is [prefer] ("txid:vout") is kept in front of a larger one, so an order
/// whose record already holds a live coin is never moved to another.
/// A read that fails throws: it decides nothing.
Future<OrderCoin?> restingCoin(String spkHex, String pay, {HttpGet? get, String? prefer}) async {
  final g = get ?? _get;
  final id = explorerScriptHash(spkHex.toLowerCase());
  final coins = await _json(g, '/scripthash/$id/utxo');
  RestsAt? best;
  for (final c in coins is List ? coins : const []) {
    if (c is! Map || '${c['asset'] ?? ''}'.toLowerCase() != pay.toLowerCase()) continue;
    final v = BigInt.tryParse('${c['value'] ?? ''}');
    final txid = c['txid'], vout = c['vout'];
    if (v == null || txid is! String || vout is! num) continue;
    final coin = RestsAt(txid, vout.toInt(), v);
    if (prefer != null && '$txid:${vout.toInt()}' == prefer) return coin;
    if (best == null || v > best.value) best = coin;
  }
  if (best != null) return best;
  final hist = await _json(g, '/scripthash/$id/txs');
  final txs = hist is List ? hist : const [];
  if (txs.isEmpty) return null;
  final settled = txs.every((t) => t is Map && t['status'] is Map && (t['status'] as Map)['confirmed'] == true);
  return settled ? const Gone() : null;
}

/// The median time past of the chain's tip (unix seconds), which a time-locked refund waits on.
Future<int> tipMedianTime({HttpGet? get}) async {
  final g = get ?? _get;
  final r = await g(Uri.parse('${Backend.esplora}/blocks/tip/hash'));
  if (r.statusCode != 200) throw Exception('esplora /blocks/tip/hash returned ${r.statusCode}');
  final block = await _json(g, '/block/${r.body.trim()}');
  final t = block is Map ? block['mediantime'] : null;
  if (t is! num || t <= 0) throw Exception('the tip has no median time');
  return t.toInt();
}

/// The core's scan: the orders the wallet's notes rebuild, but those at [knownSpks].
typedef NoteScan = Future<List<core.NoteOrder>> Function(List<String> knownSpks);

abstract final class OrderNotes {
  static bool _running = false;

  /// Scripts whose order is filled whole or taken back, read this session: not asked again.
  static final Set<String> _gone = {};

  /// Scripts whose order this phone reclaimed, and when: the explorer may not have seen the refund
  /// yet, so the coin is not taken for resting until [reclaimGrace] has passed.
  static final Map<String, int> _reclaimed = {};
  static const reclaimGrace = Duration(minutes: 10);

  @visibleForTesting
  static void reset() {
    _running = false;
    _gone.clear();
    _reclaimed.clear();
  }

  /// The order at [spkHex] was just reclaimed by this phone (its record removed).
  static void noteReclaimed(String spkHex, {int? nowMs}) =>
      _reclaimed[spkHex.toLowerCase()] = nowMs ?? DateTime.now().millisecondsSinceEpoch;

  /// Put back in My orders every resting order the wallet's notes rebuild that no record holds,
  /// at the coin it rests at now, and keep the records already held at the coin they rest at now:
  /// a restored order partly filled since moves to its live remainder (so Reclaim spends a coin
  /// that exists), and one filled whole or taken back is dropped. Returns how many were put back.
  /// A record that cannot be read throws [StoreUnreadable] and nothing is written; an order whose
  /// coin cannot be located now is left for the next look. One look at a time: a second call while
  /// one runs returns 0.
  ///
  /// [stillActive] says the wallet this look began for is still the active one; it is asked
  /// before each write, and a look whose wallet went away meanwhile writes nothing.
  static Future<int> restore({
    required NoteScan scan,
    HttpGet? get,
    int? nowMs,
    Future<bool> Function()? stillActive,
  }) async {
    if (_running) return 0;
    _running = true;
    try {
      final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
      Future<bool> mine() async => stillActive == null || await stillActive();
      _reclaimed.removeWhere((_, at) => now - at >= reclaimGrace.inMilliseconds);
      final held = await PlacedOrders.list();
      final known = {
        for (final p in held) p.covenantSpkHex.toLowerCase(),
        ..._gone,
        ..._reclaimed.keys,
      };
      var put = 0;
      final found = await scan(known.toList());
      // Another wallet is active now: what was read is not this wallet's to write.
      if (!await mine()) return 0;
      for (final o in found) {
        final spk = o.covenantSpkHex.toLowerCase();
        if (known.contains(spk)) continue;
        OrderCoin? at;
        try {
          at = await restingCoin(spk, o.pay, get: get);
        } catch (_) {
          continue; // asked again next time
        }
        if (at is Gone) _gone.add(spk);
        if (at is! RestsAt) continue;
        final rec = PlacedCovenant(
          covTxid: at.txid,
          covVout: at.vout,
          pay: o.pay,
          receive: o.receive,
          sellAtoms: at.value.toString(),
          recvAtoms: o.recvAtoms,
          makerIndex: o.makerIndex,
          covenantSpkHex: spk,
          preparedJson: o.preparedJson,
          expiryLocktime: o.expiryLocktime,
          posted: false,
          createdMs: now,
          fromNote: true,
        );
        if (!await mine()) return put;
        if (await PlacedOrders.putIfNew(rec)) {
          put++;
          known.add(spk);
        }
      }
      // The records held: each at the coin it rests at now.
      for (final rec in held) {
        final spk = rec.covenantSpkHex.toLowerCase();
        if (rec.covVout == kVoutUnknown || _reclaimed.containsKey(spk)) continue;
        // An order just placed may not be indexed yet: its record is left alone for a while.
        if (now - rec.createdMs < reclaimGrace.inMilliseconds) continue;
        OrderCoin? at;
        try {
          at = await restingCoin(spk, rec.pay, get: get, prefer: rec.key);
        } catch (_) {
          continue; // asked again next time
        }
        if (at is Gone) {
          if (!await mine()) return put;
          await PlacedOrders.remove(rec.key);
        } else if (at is RestsAt && (at.key != rec.key || at.value.toString() != rec.sellAtoms)) {
          if (!await mine()) return put;
          await PlacedOrders.replace(rec.key, rec.atCoin(txid: at.txid, vout: at.vout, sellAtoms: at.value.toString()));
        }
      }
      return put;
    } finally {
      _running = false;
    }
  }

  /// [restore] for the wallet of [mnemonic], on the app's node.
  ///
  /// What is read for [mnemonic] is written only while it is still the wallet's phrase
  /// ([WalletRepository.readMnemonic]): a wallet switched or removed meanwhile is not written to.
  static Future<int> restoreFor(String mnemonic, {Future<String?> Function()? activeMnemonic}) => restore(
        scan: (known) => core.covenantOrdersFromNotes(mnemonic: mnemonic, esploraUrl: Backend.esplora, knownSpks: known),
        stillActive: () async => (await (activeMnemonic ?? WalletRepository.instance.readMnemonic)()) == mnemonic,
      );
}
