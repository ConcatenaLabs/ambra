// ---------------------------------------------------------------------------
// paylock_service.dart: the payment lock (paylock.dart) over the open wallet: its phrase, its node,
// its records on this phone. Swaps under way go on while the app runs, whatever screen is shown, and
// from their records after a restart. Off unless this build, or its node, names a completion service
// (Backend.payLockServices), as the web wallet's window.SEQ_PAYLOCK.
// ---------------------------------------------------------------------------

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../rust/api.dart' as core;
import 'api_client.dart';
import 'app_store.dart';
import 'config.dart';
import 'cross_courier.dart';
import 'dev_mode.dart';
import 'fee_asset_rule.dart';
import 'format.dart';
import 'paylock.dart';
import 'paylock_host.dart';
import 'paylock_recover.dart';
import 'seqob_client.dart' show CrossOffer;
import 'trade_receipts.dart';
import 'wallet_repository.dart';

/// The records, in the app's own storage. A list that does not read is never written over.
class AppPayLockStore implements PayLockStore {
  static const key = 'ambra.paylock';

  @override
  Future<List<PayLockRecord>> load() async {
    final s = await AppStore.instance.read(key);
    if (s == null || s.isEmpty) return [];
    try {
      return (jsonDecode(s) as List).cast<PayLockRecord>();
    } catch (e) {
      throw StoreUnreadable(key, 'the swaps do not decode: $e');
    }
  }

  @override
  Future<void> save(List<PayLockRecord> records) => AppStore.instance.write(key, jsonEncode(records));

  /// The open wallet's swaps that are not at their end; every wallet's while none is known open.
  static Future<List<PayLockRecord>> underWay() async {
    final tag = DevMode.instance.tag;
    return [for (final r in await AppPayLockStore().load()) if (!payLockEnded(r) && (tag == null || r['wallet'] == tag)) r];
  }
}

/// How asking a maker for the payment lock ended.
enum PayLockTake {
  /// The swap is under way, and goes on by itself.
  started,

  /// The user said no; nothing was committed.
  declined,

  /// This maker trades the hash-locked way only.
  unsupported,
}

class PayLockService extends ChangeNotifier {
  PayLockService._();
  static final PayLockService instance = PayLockService._();

  static const _recoverEvery = Duration(minutes: 10);
  static const _checkedKey = 'ambra.paylock.checked.';

  PayLockEngine? _engine;
  String? _tag, _origin;
  Timer? _again;
  bool _looking = false;
  final Set<String> _told = {}; // ended swaps, said once each

  /// What just happened, for the shell to say (a swap ended, a sale was found again).
  final StreamController<String> _said = StreamController.broadcast();
  Stream<String> get said => _said.stream;

  /// The swaps' records could not be read: said on the Swap tab, and no new one starts.
  bool unreadable = false;

  /// A purchase is confirmed and its payment not sent yet: the BTC it pays with is spoken for.
  bool get aboutToPay => (_engine?.active() ?? const []).any((s) => s['role'] == 'buyer' && (s['status'] == PL.agreed || s['status'] == PL.paying));

  List<PayLockRecord> get shown => _engine?.shown() ?? const [];

  Future<String> _mnemonic() async {
    final m = await WalletRepository.instance.readMnemonic();
    if (m == null) throw PayLockException('wallet unavailable');
    return m;
  }

  /// Follows the open wallet's swaps. Safe to call again: one already followed is left alone.
  Future<void> start() async {
    final tag = DevMode.instance.tag;
    if (tag == null || Backend.payLockServices.isEmpty) return;
    if (_engine == null || _tag != tag || _origin != Backend.origin) {
      stop();
      _tag = tag;
      _origin = Backend.origin;
      _engine = _build(tag);
    }
    final engine = _engine!;
    try {
      await engine.open();
      unreadable = false;
      _told.addAll([for (final s in engine.list()) if (payLockEnded(s)) s['id'] as String]);
      await engine.resume();
    } catch (e) {
      unreadable = true;
      debugPrint('[paylock] the records: $e');
    }
    notifyListeners();
    _again ??= Timer.periodic(_recoverEvery, (_) => unawaited(start().then((_) => _recover())));
    unawaited(_recover());
  }

  /// The open wallet goes, or its node changes: its swaps go on from their records the next time.
  void stop() {
    _engine?.stop();
    _engine = null;
    _tag = null;
    _again?.cancel();
    _again = null;
    _told.clear();
    notifyListeners();
  }

  PayLockEngine _build(String tag) {
    Map<String, String> headers() => Backend.authHeaders;
    final btc = PayLockEsplora(Backend.testnet4, headers: headers);
    Future<double> feeRate() async {
      try {
        final e = (await btc.json('/fee-estimates')) as Map;
        final r = ((e['1'] ?? e['2'] ?? 0) as num).toDouble();
        return r > 2 ? r : 2;
      } catch (_) {
        return 2;
      }
    }

    Future<BigInt> rateOf(String asset) async =>
        feeRateFor(await ApiClient.feeRates(), asset) ?? (throw PayLockException('no fee rate for ${SeqAssets.labelFor(asset).ticker}'));

    /// The asset sold, so a seller needs no other; else what the wallet's own rule picks.
    Future<List<core.FeeAsset>> feeAssets(String asset) async {
      final rates = await ApiClient.feeRates();
      final s = await core.syncWallet(mnemonic: await _mnemonic(), esploraUrl: Backend.esplora);
      final other = walletFeeAsset(moved: null, rates: rates, largestCoin: largestCoinsOf(s), exclude: {asset});
      return [
        for (final a in [asset, ?other])
          if (feeRateFor(rates, a) != null) feeAssetParam(a, feeRateFor(rates, a)!),
      ];
    }

    return PayLockEngine(
      btc: PayLockBtcLive(Backend.testnet4, _mnemonic, headers: headers, feeRate: feeRate),
      seq: PayLockSeqLive(Backend.esplora, _mnemonic, headers: headers, feeRateOf: rateOf, feeAssets: feeAssets),
      kit: PayLockKitLive(_mnemonic),
      store: AppPayLockStore(),
      services: [for (final u in Backend.payLockServices) PayLockServiceAt(u)],
      ask: askPayLockService,
      walletId: () => DevMode.instance.tag ?? '',
      onChange: _changed,
      log: (l) => debugPrint('[paylock] $l'),
    );
  }

  void _changed(PayLockRecord s) {
    if (payLockEnded(s) && _told.add(s['id'] as String)) _ended(s);
    notifyListeners();
  }

  void _ended(PayLockRecord s) {
    final t = s['terms'] as Map, m = SeqAssets.labelFor(t['asset'] as String), buyer = s['role'] == 'buyer';
    final title = switch (s['status']) {
      PL.done => buyer ? 'Bought ${m.ticker} with BTC' : 'Sold ${m.ticker} for BTC',
      PL.refunded => 'Sale of ${m.ticker} not paid: asset returned',
      PL.lost => 'Purchase of ${m.ticker}: paid after the deadline',
      _ => 'Purchase of ${m.ticker} not made: nothing paid',
    };
    TradeReceipts.log(
      id: 'paylock:${s['id']}',
      title: title,
      status: s['status'] == PL.done ? 'Settled' : '${s['status']}',
      txid: (s['claim_txid'] ?? s['refund_txid'] ?? (s['lock'] as Map?)?['txid']) as String?,
      pair: '${m.ticker}/BTC',
      side: buyer ? 'buy' : 'sell',
    ).ignore();
    _said.add('${describePayLock(s).text}.');
  }

  /// Sales this wallet made that this phone has no record of: a wallet restored from its phrase, or
  /// open on two devices.
  Future<void> _recover() async {
    final engine = _engine, tag = _tag;
    if (engine == null || tag == null || unreadable || _looking) return;
    _looking = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final checked = {...?prefs.getStringList(_checkedKey + tag)};
      final found = await PayLockRecovery(engine: engine, finder: PayLockFinderLive(Backend.esplora, _mnemonic)).find(checked);
      if (_engine != engine) return;
      var n = 0;
      for (final r in found) {
        if (await engine.adopt(r)) n++;
      }
      await prefs.setStringList(_checkedKey + tag, checked.length > 5000 ? checked.skip(checked.length - 5000).toList() : checked.toList());
      if (n > 0) _said.add(n > 1 ? 'Found $n sales under way. They go on by themselves.' : 'Found a sale under way. It goes on by itself.');
    } catch (e) {
      debugPrint('[paylock] looking for sales: $e');
    } finally {
      _looking = false;
    }
  }

  /// Whether a trade can be offered this way now: every completion service answers.
  Future<bool> ready() async {
    if (_tag != DevMode.instance.tag || _origin != Backend.origin) await start(); // another node, or wallet
    final engine = _engine;
    if (engine == null) return false;
    if (unreadable) throw PayLockException('Your trades in progress could not all be read just now, so no new trade starts until they can. Try again in a moment.');
    return engine.ready();
  }

  /// Asks the maker of [offer] for the payment lock on [atoms] of the asset at [sats]. [confirm]
  /// shows the user the maker's terms. Throws when this maker cannot trade: nothing was committed,
  /// so the next can be tried.
  Future<PayLockTake> take(
    CrossOffer offer, {
    required BigInt atoms,
    required BigInt sats,
    required bool patient,
    required Future<PayLockAnswer> Function(Map<String, dynamic> terms, Duration within) confirm,
    void Function()? onWait,
  }) async {
    final engine = _engine!;
    final session = PayLockCourier(await _open(offer, atoms, patient ? 9 : 1, onWait));
    final answer = Completer<PayLockTake>();
    final run = offer.makerSellsAsset ? engine.buy : engine.sell;
    unawaited(run(
      session: session,
      asset: offer.seqAsset,
      atoms: atoms.toInt(),
      sats: sats.toInt(),
      confirm: confirm,
      onStart: (_) => answer.complete(PayLockTake.started),
    ).then((s) {
      if (!answer.isCompleted) answer.complete(s == null ? PayLockTake.declined : PayLockTake.started);
    }, onError: (Object e) async {
      if (answer.isCompleted) {
        if (e is! PayLockHalted) _said.add(payLockWords(e));
      } else if (e is PayLockUnsupported) {
        await session.fail('cancelled', 'trading the hash-locked way');
        answer.complete(PayLockTake.unsupported);
      } else {
        answer.completeError(e);
      }
    }).whenComplete(() {
      session.close().ignore();
      notifyListeners();
    }));
    return answer.future;
  }

  /// Opens the session. An older maker serves one trade at a time: when no other offer is left to
  /// try, one that is busy is waited for.
  Future<CrossCourier> _open(CrossOffer offer, BigInt atoms, int tries, void Function()? onWait) async {
    for (var i = 1;; i++) {
      try {
        return await CrossCourier.open(offerId: offer.offerId, makerPubHex: offer.makerPubkey, takeAmount: atoms);
      } catch (e) {
        if (i >= tries || !'$e'.contains('lift in progress')) rethrow;
        if (i == 1) onWait?.call();
        await Future<void>.delayed(const Duration(seconds: 3));
      }
    }
  }

  Future<void> dismiss(String id) async {
    await _engine?.dismiss(id);
    notifyListeners();
  }
}

/// A swap's two amounts, in the units people read.
({String asset, String btc}) payLockAmounts(Map terms) {
  final m = SeqAssets.labelFor(terms['asset'] as String);
  return (asset: '${formatAtoms('${terms['atoms']}', m.precision)} ${m.ticker}', btc: '${formatAtoms('${terms['price_sat']}', 8)} BTC');
}
