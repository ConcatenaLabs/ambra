import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../rust/api.dart' as core;
import 'api_client.dart';
import 'config.dart';
import 'dev_mode.dart';
import 'fee_asset_rule.dart' show feeAssetParam, feeRateFor;
import 'wallet_repository.dart';

/// Default mode speeds up, by itself, every Sequentia transaction of the wallet's that waits for a
/// block (child pays for parent): one that has waited [stuckBlocks] blocks gets a child that spends
/// its output to the wallet and pays for both, at twice the default rate for the pair, the rate
/// doubling at each further wait, at most [maxRaises] times. The child pays in the asset the
/// waiting transaction paid in when a producer prices it, and otherwise in a priced asset the
/// wallet holds; never a fallback to one asset. The rule is the web wallet's (`speed-up.js`), and
/// the words are the default-mode contract's (sequentia-web-wallet `docs/DEFAULT_MODE.md`).
/// Developer mode does nothing by itself: a transaction's details offer Speed up instead. The
/// leaf wallet's own steps on the chain (an exit, its claim) are sped up by the leaf library.
class SpeedUpService {
  SpeedUpService._();
  static final instance = SpeedUpService._();

  static const stuckBlocks = 2;
  static const maxRaises = 6;
  static const defaultKvb = 2000.0;
  static const spedUp = 'Taking longer than usual: the wallet paid a little more to speed it up.';

  static const _kBook = 'ambra.sped.book';
  static const _kChildren = 'ambra.sped.children';
  static const _kCaps = 'ambra.sped.caps';

  /// Set, before a transaction is sent, the most its speed-up may add ([most], in tSEQ atoms): the
  /// figure its review showed. The speed-up never pays more: a child whose fee would exceed what
  /// is left of it is not built, and the transaction simply waits. [at] is the tip it was sent at.
  Future<void> capFor(String txid, BigInt most, {int? at}) async {
    final p = await SharedPreferences.getInstance();
    final caps = _readCaps(p);
    caps[txid] = {'cap': most.toString(), 'spent': '0', 'at': at};
    await p.setString(_kCaps, jsonEncode(caps));
  }

  static Map<String, dynamic> _readCaps(SharedPreferences p) {
    try {
      return Map<String, dynamic>.from(jsonDecode(p.getString(_kCaps) ?? '{}') as Map);
    } catch (_) {
      return {};
    }
  }

  /// The fee a child pays in [asset] (the empty id: tSEQ), at the node's rate for that asset in
  /// [rates], tSEQ's included; null when the node prices it at nothing.
  static core.FeeAsset? childFee(String asset, Map<String, BigInt> rates) {
    final hex = asset.isEmpty ? SeqAssets.policy : asset;
    final rate = feeRateFor(rates, hex);
    return rate == null ? null : feeAssetParam(hex, rate);
  }

  /// Whether a child of [txid] paying in [feeAsset] may be built, and the most its fee may be:
  /// no cap set, any child; a cap (in tSEQ) set, only a tSEQ child, of at most the cap. Every child
  /// of one transaction spends the same output and replaces the last, so one fee is ever paid: each
  /// child is held to the cap on its own, never to what earlier ones left of it.
  static ({bool build, BigInt? maxFee}) allowance(Map<String, dynamic> caps, String txid, String feeAsset) {
    final c = caps[txid];
    if (c is! Map) return (build: true, maxFee: null);
    final cap = BigInt.tryParse('${c['cap']}') ?? BigInt.zero;
    if (feeAsset != SeqAssets.policy || cap <= BigInt.zero) return (build: false, maxFee: null);
    return (build: true, maxFee: cap);
  }

  /// Caps past the kit's ceiling from the tip their transaction was sent at go; every other cap
  /// stays, whether or not its transaction is in a block now.
  static void pruneCaps(Map<String, dynamic> caps, int tip) =>
      caps.removeWhere((id, c) => c is Map && c['at'] is int && tip > (c['at'] as int) + 10080);

  /// The caps after a pass at [tip], told which transactions are in a block now ([inBlock]): only
  /// age ends a cap ([pruneCaps]); one whose transaction is in a block is kept, since a replaced
  /// block puts it back in the mempool and the cap must hold again.
  static void capsAfterPass(Map<String, dynamic> caps, int tip, {required Set<String> inBlock}) => pruneCaps(caps, tip);

  /// The most a capped transaction's children have paid so far: the largest of them, as each
  /// replaces the last.
  static BigInt paidSoFar(BigInt before, BigInt child) => child > before ? child : before;

  /// Each speed-up the wallet made, child -> the transaction it sped up.
  Map<String, String> children = {};
  bool _running = false;

  Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    try {
      children = Map<String, String>.from(jsonDecode(p.getString(_kChildren) ?? '{}') as Map);
    } catch (_) {
      children = {};
    }
  }

  /// Whether `txid` is waiting and the wallet has sped it up.
  bool isSpedUp(String txid) => children.containsValue(txid);

  /// The transactions due a speed-up now, from `book` ({txid: {seen, raises, raisedAt}}): each first
  /// seen waiting at `tip`, due once it has waited [stuckBlocks] blocks, and as long after each raise.
  static List<String> dueNow(Map<String, dynamic> book, List<String> waiting, int tip) {
    book.removeWhere((k, _) => !waiting.contains(k));
    final due = <String>[];
    for (final id in waiting) {
      final e = (book[id] ??= {'seen': tip, 'raises': 0, 'raisedAt': null}) as Map;
      if (tip < (e['seen'] as int) + stuckBlocks) continue;
      if (e['raisedAt'] != null && tip < (e['raisedAt'] as int) + stuckBlocks) continue;
      if ((e['raises'] as int) >= maxRaises) continue;
      due.add(id);
    }
    return due;
  }

  /// One pass. What it reads can be given ([mnemonic], [sync], [transactions]: a test's own),
  /// else the wallet, its scan and its transactions as the core gives them.
  Future<void> tick({
    Future<String?> Function()? mnemonic,
    Future<core.WalletSync> Function(String m)? sync,
    Future<List<core.TxRow>> Function(String m)? transactions,
  }) async {
    if (DevMode.instance.on || _running) return;
    _running = true;
    try {
      final m = await (mnemonic ?? WalletRepository.instance.readMnemonic)();
      if (m == null) return;
      await load();
      final p = await SharedPreferences.getInstance();
      Map<String, dynamic> book;
      try {
        book = Map<String, dynamic>.from(jsonDecode(p.getString(_kBook) ?? '{}') as Map);
      } catch (_) {
        book = {};
      }
      final s = await (sync ?? (m) => core.syncWallet(mnemonic: m, esploraUrl: Backend.esplora))(m);
      final txs = await (transactions ?? (m) => core.walletTransactions(mnemonic: m, esploraUrl: Backend.esplora))(m);
      final waiting = txs
          .where((t) => t.height == null && !children.containsKey(t.txid) && (t.kind == 'outgoing' || t.kind == 'incoming'))
          .map((t) => t.txid)
          .toList();
      final due = dueNow(book, waiting, s.tipHeight);
      if (due.isNotEmpty) {
        Map<String, BigInt> rates = {};
        try {
          rates = await ApiClient.feeRates();
        } catch (_) {}
        bool priced(String a) => childFee(a, rates) != null;
        final caps = _readCaps(p);
        for (final id in due) {
          final e = book[id] as Map;
          try {
            final tx = txs.firstWhere((t) => t.txid == id);
            String? asset = priced(tx.feeAsset) ? tx.feeAsset : null;
            asset ??= s.balances.map((b) => b.assetId).firstWhere(priced, orElse: () => '');
            // Priced at the node's rate for the asset the child pays in, tSEQ's included, so the
            // child's fee is in the same unit as the figure a review showed.
            final fa = childFee(asset, rates);
            if (fa == null) throw StateError('no asset the node prices to pay the child in');
            final allowed = allowance(caps, id, fa.assetId);
            if (!allowed.build) throw StateError('nothing left of the most its review showed');
            final target = defaultKvb * math.pow(2, (e['raises'] as int) + 1);
            final rate = await core.cpfpSuggestedFeerate(mnemonic: m, esploraUrl: Backend.esplora, parentTxid: id, targetFeerate: target);
            final pset = await core.buildCpfpTx(
                mnemonic: m, esploraUrl: Backend.esplora, parentTxid: id, feeRateSatKvb: rate, feeAsset: fa, maxFee: allowed.maxFee);
            final paid = BigInt.parse((await core.psetFee(pset: pset)).atoms);
            final signed = await core.signPset(mnemonic: m, pset: pset);
            final child = await core.finalizeAndBroadcast(mnemonic: m, esploraUrl: Backend.esplora, pset: signed);
            children[child] = id;
            if (allowed.maxFee != null) {
              final c = caps[id] as Map;
              c['spent'] = paidSoFar(BigInt.tryParse('${c['spent']}') ?? BigInt.zero, paid).toString();
              await p.setString(_kCaps, jsonEncode(caps));
            }
            debugPrint('[speed up] $id by $child at $target a kvB for the pair');
          } catch (err) {
            debugPrint('[speed up] $id: $err');
          }
          e['raises'] = (e['raises'] as int) + 1;
          e['raisedAt'] = s.tipHeight;
        }
        await p.setString(_kChildren, jsonEncode(children));
      }
      // A cap is kept until the kit's ceiling past the tip its transaction was sent at, even once it
      // is in a block: a replaced block puts it back in the mempool, and the cap must hold again.
      final caps = _readCaps(p);
      capsAfterPass(caps, s.tipHeight, inBlock: {for (final t in txs) if (t.height != null) t.txid});
      await p.setString(_kCaps, jsonEncode(caps));
      await p.setString(_kBook, jsonEncode(book));
    } catch (err) {
      debugPrint('[speed up] the pass failed: $err');
    } finally {
      _running = false;
    }
  }
}
