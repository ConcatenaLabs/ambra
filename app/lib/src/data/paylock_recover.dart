// ---------------------------------------------------------------------------
// paylock_recover.dart: a payment-lock sale under way, found again from the recovery phrase alone.
// The twin of the web wallet's paylock-recover.js: a sale made in one is found by the other.
//
// The record of a sale (paylock.dart) lives on this phone. Without it a wallet cannot rebuild the
// lock's refund, which needs the buyer's key. So before the lock is sent the engine hands the
// services the refund, already signed: they send it when it is due and nobody paid, and the asset is
// back in the wallet whatever became of the phone. Nothing is written on the chain for it.
//
// A wallet opened from its phrase then looks at its own history (find). Each output it paid to a
// taproot script may be such a lock, and says by itself which one it is:
//
//   spent by the buyer's claim   the claim shows the whole of the terms but the seller's keys, and
//                                those come from the phrase: the bitcoin is found with no help
//   not spent yet                the services keep a note this wallet sealed to itself, with the
//                                terms and the keys' index: the sale goes on as if never lost
//   spent by a refund            the asset is home already: nothing to do
// ---------------------------------------------------------------------------

import 'dart:convert';

import '../rust/api/paylock.dart' as core;
import 'paylock.dart';

/// The core's half of finding a sale (ambra_core's paylock.rs).
abstract class PayLockFinder {
  /// The wallet's own payments in the clear to a taproot script, but for the transactions [checked].
  Future<List<core.PayLockCandidate>> candidates(Set<String> checked);
  Future<core.PayLockSale?> saleOfClaim(String claimTx, core.PayLockCandidate lock, int blockTime);
  Future<String?> openNote(String lock, String sealed);
}

class PayLockFinderLive implements PayLockFinder {
  PayLockFinderLive(this._esplora, this._mnemonic);
  final String _esplora;
  final Future<String> Function() _mnemonic;
  @override
  Future<List<core.PayLockCandidate>> candidates(Set<String> checked) async =>
      core.paylockCandidates(mnemonic: await _mnemonic(), esploraUrl: _esplora, checked: checked.toList());
  @override
  Future<core.PayLockSale?> saleOfClaim(String claimTx, core.PayLockCandidate l, int blockTime) async =>
      core.paylockSaleOfClaim(mnemonic: await _mnemonic(), claimTx: claimTx, lockScript: l.script, asset: l.asset, atoms: l.atoms, blockTime: blockTime);
  @override
  Future<String?> openNote(String lock, String sealed) async => core.paylockOpenNote(mnemonic: await _mnemonic(), lock: lock, sealed: sealed);
}

class PayLockRecovery {
  PayLockRecovery({required this.engine, required this.finder, DateTime Function()? now}) : now = now ?? DateTime.now;
  final PayLockEngine engine;
  final PayLockFinder finder;
  final DateTime Function() now;

  /// The record of a sale at [index] on [terms], if they make this very lock with this wallet's keys.
  Future<PayLockRecord?> _record(core.PayLockCandidate l, int index, Map<String, dynamic> terms) async {
    final k = await engine.kit.keys(index);
    if (terms['seller'] != k.seller || terms['receive_key'] != k.receiveKey) return null;
    if ((await engine.kit.scripts(jsonEncode(terms))).spk != l.script) return null;
    return {
      'id': k.buyer.substring(0, 16),
      'role': 'seller',
      'index': index,
      'terms': terms,
      'lock': {'txid': l.txid, 'vout': l.vout, 'hex': l.txHex},
      'created': index * 1000,
      'status': PL.locking,
      'found': true,
    };
  }

  /// Whether the payment of a claimed sale was moved to the wallet already.
  Future<bool> _collected(Map<String, dynamic> terms) async {
    final paid = (await engine.btc.paymentsTo(await engine.kit.scripts(jsonEncode(terms)))).where((p) => p.confirmed).toList();
    for (final p in paid) {
      final o = await engine.btc.outspend(p.txid, p.vout);
      if (!(o.known && o.spent && o.confirmed)) return false;
    }
    return paid.isNotEmpty;
  }

  Future<PayLockRecord?> _fromClaim(core.PayLockCandidate l, String spender) async {
    final s = await finder.saleOfClaim(await engine.seq.txHex(spender), l, await engine.seq.blockTime(l.txid));
    return s == null ? null : _record(l, s.index, (jsonDecode(s.terms) as Map).cast<String, dynamic>());
  }

  /// The sale the services keep a note of; `none` when every one answered and none has it.
  Future<({PayLockRecord? rec, bool none})> _fromServices(core.PayLockCandidate l) async {
    final name = '${l.txid}:${l.vout}';
    var missing = 0;
    for (final v in engine.services) {
      final Map<String, dynamic> j;
      try {
        j = await engine.ask(v, 'GET', '/refunds/$name');
      } catch (e) {
        if ('$e'.contains('no such sale')) missing++;
        continue;
      }
      final plain = j['note'] is String ? await finder.openNote(name, j['note'] as String) : null;
      try {
        final n = plain == null ? null : jsonDecode(plain) as Map;
        final rec = n == null ? null : await _record(l, n['index'] as int, (n['terms'] as Map).cast<String, dynamic>());
        if (rec != null) return (rec: {...rec, 'refund_ids': j['refund_txids'] ?? const []}, none: false);
      } catch (_) {/* not a sale's note */}
      missing++; // not this wallet's note
    }
    return (rec: null, none: missing == engine.services.length);
  }

  /// The sales this wallet made and holds no record of, that are not at their end. [checked] are
  /// transactions that need no other look: it grows.
  Future<List<PayLockRecord>> find(Set<String> checked) async {
    await engine.open();
    final known = {
      for (final r in engine.list())
        if (r['lock'] != null) '${(r['lock'] as Map)['txid']}:${(r['lock'] as Map)['vout']}',
    };
    final byTx = <String, List<core.PayLockCandidate>>{};
    for (final c in await finder.candidates(checked)) {
      (byTx[c.txid] ??= []).add(c);
    }
    final out = <PayLockRecord>[];
    for (final MapEntry(key: txid, value: outputs) in byTx.entries) {
      try {
        var open = !(await engine.seq.txStatus(txid)).confirmed;
        for (final l in outputs) {
          if (known.contains('$txid:${l.vout}')) continue;
          final sp = await engine.seq.outspend(txid, l.vout);
          if (sp.spent && sp.confirmed) {
            final rec = await _fromClaim(l, sp.txid!);
            if (rec != null && !await _collected((rec['terms'] as Map).cast<String, dynamic>())) {
              out.add(rec);
              open = true;
            }
            continue;
          }
          final r = await _fromServices(l);
          if (r.rec != null) {
            out.add(r.rec!);
            open = true;
          } else if (!r.none || now().millisecondsSinceEpoch ~/ 1000 - await engine.seq.blockTime(txid) < 7 * 86400) {
            // Another kind of taproot payment, or a sale no service took. It can still be claimed, and
            // the claim then tells what it was: looked at again until a week has passed.
            open = true;
          }
        }
        if (!open) checked.add(txid);
      } catch (e) {
        engine.log('looking for sales in $txid: $e'); // read again next time
      }
    }
    return out;
  }
}
