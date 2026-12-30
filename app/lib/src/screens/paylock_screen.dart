import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../data/config.dart';
import '../data/format.dart';
import '../data/paylock.dart';
import '../data/paylock_service.dart';
import '../data/pretty_error.dart';
import '../data/seqob_client.dart' show CrossOffer;
import '../data/trade_refusal.dart';
import '../data/wallet_repository.dart';
import '../data/xr_swap_service.dart' show XrSwapService, kXrDefaultSpendFeeSats;
import '../data/cross_terms.dart' show proportionalBtcForwardCeil;
import '../theme/theme.dart';
import '../widgets/widgets.dart';

/// How the payment-lock screen was left.
enum PayLockResult { started, declined, hashLocked }

/// The offers to try for [atoms], of [offers] in one direction: at most four, none more than 2% worse
/// than the best price, those that cover the amount first, then the best price, then the largest.
List<CrossOffer> payLockCandidates(List<CrossOffer> offers, BigInt? atoms) {
  final buying = offers.first.makerSellsAsset;
  int better(CrossOffer a, CrossOffer b) => buying ? a.btcPerAssetAtom.compareTo(b.btcPerAssetAtom) : b.btcPerAssetAtom.compareTo(a.btcPerAssetAtom);
  final all = [...offers]..sort(better);
  final best = all.first.btcPerAssetAtom;
  bool covers(CrossOffer o) => atoms == null || o.assetAtoms >= atoms;
  final near = all.where((o) => buying ? o.btcPerAssetAtom <= best * 1.02 : o.btcPerAssetAtom >= best * 0.98).toList()
    ..sort((a, b) {
      if (covers(a) != covers(b)) return covers(a) ? -1 : 1;
      final c = better(a, b), size = b.assetAtoms.compareTo(a.assetAtoms);
      return covers(a) ? (c != 0 ? c : size) : (size != 0 ? size : c);
    });
  return near.take(4).toList();
}

/// What the user confirms, and what happens after: the web wallet's review (paylock-view.js), in its
/// words. The confirmation is final: from it on the seller has the asset locked for this buyer.
({String title, String button, List<(String, String)> rows, List<String> notes}) payLockReview(bool buyer, Map terms) {
  final m = SeqAssets.labelFor(terms['asset'] as String), a = payLockAmounts(terms);
  return buyer
      ? (
          title: 'Buy ${m.ticker} with BTC',
          button: 'Confirm: pay ${a.btc}',
          rows: [('You pay', a.btc), ('Bitcoin network fee', 'on top'), ('You receive', a.asset), ('Sequentia network fee', 'deducted, very small')],
          notes: const [
            "Once you confirm, the seller locks the asset for you and the swap can't be cancelled.",
            'Keep Ambra open for a minute or two, until your payment is sent. If it closes before that, nothing was paid: open it again within half an hour and the swap goes on by itself.',
            'The asset arrives after one Bitcoin block, usually about 10 minutes.',
          ],
        )
      : (
          title: 'Sell ${m.ticker} for BTC',
          button: 'Confirm: sell ${a.asset}',
          rows: [('You sell', a.asset), ('Sequentia network fee', 'on top, very small'), ('You receive', a.btc), ('Bitcoin network fee', 'deducted')],
          notes: const [
            "Once you confirm, your asset is locked for the buyer and the swap can't be cancelled.",
            'You are paid after one Bitcoin block, usually about 10 minutes. The bitcoin moves to your balance while Ambra is open.',
            "If the buyer doesn't pay, your asset comes back in about two hours. Open Ambra then.",
          ],
        );
}

/// A trade of an asset for on-chain BTC with the payment lock: asks the makers of [offers], best
/// first, shows the one that answers for confirmation, and closes once the swap is under way (its
/// card on the Swap tab follows it). Nothing is committed before the confirmation.
class PayLockScreen extends StatefulWidget {
  const PayLockScreen({super.key, required this.offers, this.requestedAtoms, this.take});

  /// Offers of one asset, all in one direction, best first.
  final List<CrossOffer> offers;

  /// What the user typed, or null for the whole of the best offer.
  final BigInt? requestedAtoms;

  /// The service's take, or a test's.
  final Future<PayLockTake> Function(CrossOffer offer,
      {required BigInt atoms,
      required BigInt sats,
      required bool patient,
      required Future<PayLockAnswer> Function(Map<String, dynamic> terms, Duration within) confirm,
      void Function()? onWait})? take;

  @override
  State<PayLockScreen> createState() => _PayLockScreenState();
}

class _PayLockScreenState extends State<PayLockScreen> {
  String _status = '';
  Map<String, dynamic>? _terms;
  Completer<PayLockAnswer>? _answer;
  Timer? _tick;
  DateTime? _until;
  bool _confirmed = false;
  String? _error, _detail;
  bool _stale = false;

  bool get _buyer => widget.offers.first.makerSellsAsset;
  String get _tk => SeqAssets.labelFor(widget.offers.first.seqAsset).ticker;
  String get _nothing => _buyer ? 'Nothing was spent.' : 'Nothing was sold.';

  @override
  void initState() {
    super.initState();
    unawaited(_run());
  }

  @override
  void dispose() {
    _tick?.cancel();
    _say(PayLockAnswer.no); // the screen was left: that is a no
    super.dispose();
  }

  void _say(PayLockAnswer a) {
    final c = _answer;
    if (c != null && !c.isCompleted) c.complete(a);
  }

  void _leave(PayLockResult r) {
    if (mounted) Navigator.of(context).pop(r);
  }

  Future<void> _run() async {
    setState(() {
      _status = _buyer ? 'Contacting the seller…' : 'Contacting the buyer…';
      _error = _detail = null;
      _terms = null;
      _confirmed = false;
    });
    Object? last;
    for (final (i, o) in widget.offers.indexed) {
      if (!mounted) return;
      final want = widget.requestedAtoms;
      final atoms = want == null || want <= BigInt.zero || want >= o.assetAtoms ? o.assetAtoms : want;
      final sats = _buyer ? proportionalBtcForwardCeil(o.btcSats, o.assetAtoms, atoms) : XrSwapService.proportionalBtcFloor(o.btcSats, atoms, o.assetAtoms);
      if (XrSwapService.minSafeBtcReason(atoms, o.assetAtoms, sats, kXrDefaultSpendFeeSats) != null || sats <= BigInt.zero) {
        last ??= PayLockException('amount_too_small');
        continue;
      }
      try {
        final done = await (widget.take ?? PayLockService.instance.take)(o,
            atoms: atoms, sats: sats, patient: i == widget.offers.length - 1, confirm: _confirm, onWait: () {
          if (mounted) setState(() => _status = 'This offer is finishing another trade. Trying again…');
        });
        switch (done) {
          case PayLockTake.started:
            return _leave(PayLockResult.started);
          case PayLockTake.declined:
            return _leave(PayLockResult.declined);
          case PayLockTake.unsupported:
            // Only an offer that says it knows no other way is traded the hash-locked one, never one
            // that failed: it is another trade, with other risks.
            if (last == null) return _leave(PayLockResult.hashLocked);
        }
      } catch (e) {
        last = e;
        // No other offer changes what this wallet holds, and a price that ran out is asked for again.
        if (_ownWords(e) != null || tradeRefusal(e)?.kind == 'late') break;
        if (mounted) setState(() => _status = 'That offer did not answer. Trying the next one…');
      }
    }
    if (!mounted) return;
    setState(() {
      final known = tradeRefusal(last), text = _ownWords(last) ?? known?.text ?? prettyErr(last);
      _stale = const {'size', 'gone', 'changed', 'small'}.contains(known?.kind);
      _terms = null;
      _error = '$text $_nothing';
      _detail = payLockWords(last);
    });
  }

  /// A shortage said by this wallet about its own coins: shown as it is.
  static String? _ownWords(Object? e) {
    final m = payLockWords(e);
    return RegExp(r'^(Your (confirmed )?BTC|You did not pay|What you received|Authentication)').hasMatch(m) ? m : null;
  }

  Future<PayLockAnswer> _confirm(Map<String, dynamic> terms, Duration within) {
    if (!mounted) return Future.value(PayLockAnswer.no);
    final c = _answer = Completer<PayLockAnswer>();
    _until = DateTime.now().add(within);
    setState(() => _terms = terms);
    _tick?.cancel();
    _tick = Timer.periodic(const Duration(seconds: 1), (t) {
      if (_left <= 0 && !_confirmed) _say(PayLockAnswer.late);
      if (c.isCompleted) return t.cancel();
      if (mounted) setState(() {});
    });
    return c.future;
  }

  int get _left {
    final ms = _until!.difference(DateTime.now()).inMilliseconds;
    return ms <= 0 ? 0 : (ms / 1000).ceil();
  }

  Future<void> _yes() async {
    if (_confirmed) return; // a second tap is not a second answer
    setState(() => _confirmed = true);
    final ok = await WalletRepository.instance.requirePaymentAuth();
    if (!ok) {
      if (mounted) setState(() => _confirmed = false);
      return;
    }
    _say(_left <= 0 ? PayLockAnswer.late : PayLockAnswer.yes);
    if (mounted) setState(() => _status = _buyer ? 'Starting the swap…' : 'Locking your asset…');
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(backgroundColor: Colors.transparent, title: Text(_buyer ? 'Buy $_tk with BTC' : 'Sell $_tk for BTC', style: AmbraText.title)),
        body: AmbraBackground(child: SafeArea(child: ListView(padding: const EdgeInsets.fromLTRB(20, 12, 20, 24), children: _body()))),
      );

  List<Widget> _body() {
    final terms = _terms;
    if (_error != null) {
      return [
        AmbraCard(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(_error!, style: AmbraText.body),
            Material(
              type: MaterialType.transparency,
              child: ExpansionTile(
                tilePadding: EdgeInsets.zero,
                shape: const Border(),
                title: const Text('Technical details', style: AmbraText.sub),
                children: [Align(alignment: Alignment.centerLeft, child: SelectableText(_detail ?? '', style: AmbraText.sub))],
              ),
            ),
          ]),
        ),
        const SizedBox(height: 16),
        // An offer that is gone, or smaller now, is looked for again in the book, not here.
        if (_stale)
          PrimaryButton(label: 'Back to the offers', icon: Icons.arrow_back, onPressed: () => _leave(PayLockResult.declined))
        else ...[
          PrimaryButton(label: 'Try again', icon: Icons.refresh, onPressed: _run),
          const SizedBox(height: 6),
          GhostButton(label: 'Back', onPressed: () => _leave(PayLockResult.declined)),
        ],
      ];
    }
    if (terms == null || _confirmed) return [_waiting(_status)];
    final r = payLockReview(_buyer, terms), want = widget.requestedAtoms, got = BigInt.from(terms['atoms'] as int);
    final prec = SeqAssets.labelFor(terms['asset'] as String).precision;
    return [
      AmbraCard(child: Column(children: [for (final (k, v) in r.rows) _Row(k, v)])),
      const SizedBox(height: 14),
      if (want != null && want > got)
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Text('This offer has less than the ${formatAtoms('$want', prec)} $_tk you entered.', style: AmbraText.sub.copyWith(color: AmbraColors.amber)),
        ),
      for (final n in r.notes) Padding(padding: const EdgeInsets.only(bottom: 8), child: Text(n, style: AmbraText.sub)),
      Text('This price is held for you for ${_left ~/ 60}:${'${_left % 60}'.padLeft(2, '0')}.', style: AmbraText.sub),
      const SizedBox(height: 16),
      PrimaryButton(label: r.button, icon: Icons.check, onPressed: _yes),
      const SizedBox(height: 6),
      GhostButton(label: 'Cancel', onPressed: () => _say(PayLockAnswer.no)),
    ];
  }

  Widget _waiting(String text) => AmbraCard(
        child: Row(children: [
          const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: AmbraColors.amber)),
          const SizedBox(width: 12),
          Expanded(child: Text(text, style: AmbraText.sub)),
        ]),
      );
}

class _Row extends StatelessWidget {
  const _Row(this.k, this.v);
  final String k, v;
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 7),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(k, style: AmbraText.sub),
          const SizedBox(width: 12),
          Expanded(child: Text(v, textAlign: TextAlign.right, style: AmbraText.body)),
        ]),
      );
}

/// The swaps under way, one card each, on the Swap tab in either mode; an ended one stays until it is
/// dismissed. Empty when there is none.
class PayLockCards extends StatelessWidget {
  const PayLockCards({super.key, this.padding = EdgeInsets.zero});
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: PayLockService.instance,
        builder: (_, _) {
          final service = PayLockService.instance, list = service.shown;
          if (list.isEmpty && !service.unreadable) return const SizedBox.shrink();
          return Padding(
            padding: padding,
            child: Column(children: [
              if (service.unreadable)
                const Padding(
                  padding: EdgeInsets.only(bottom: 14),
                  child: AmbraCard(
                      child: Text('Your bitcoin swaps could not be read just now. Their records stay on this phone, and no new trade starts until they read.',
                          style: TextStyle(color: AmbraColors.red))),
                ),
              for (final s in list) Padding(padding: const EdgeInsets.only(bottom: 14), child: PayLockCard(s, onDismiss: () => service.dismiss(s['id'] as String))),
            ]),
          );
        },
      );
}

class PayLockCard extends StatelessWidget {
  const PayLockCard(this.s, {super.key, required this.onDismiss});
  final PayLockRecord s;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final d = describePayLock(s), buyer = s['role'] == 'buyer', a = payLockAmounts(s['terms'] as Map), status = s['status'];
    final lock = s['lock'] as Map?, payment = s['payment'] as Map?;
    final links = <(String, String?, bool)>[
      ('Asset lock', lock?['txid'] as String?, false),
      ('Bitcoin payment', (buyer ? (status == PL.agreed || status == PL.cancelled ? null : payment?['txid']) : s['paid_by']) as String?, true),
      ('Bitcoin returned', s['returned'] as String?, true),
      ('Asset received', status == PL.done ? s['claim_txid'] as String? : null, false),
      ('Asset returned', status == PL.refunded ? s['refund_txid'] as String? : null, false),
    ];
    return AmbraCard(
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(buyer ? 'Buying ${a.asset} for ${a.btc}' : 'Selling ${a.asset} for ${a.btc}', style: AmbraText.title),
        const SizedBox(height: 8),
        Text(d.text, style: AmbraText.body),
        if (s['found'] == true && !d.end) const Text('Found again from your recovery phrase.', style: AmbraText.sub),
        if (!d.end) ...[
          const SizedBox(height: 6),
          Text(
              d.keepOpen
                  ? 'Keep Ambra open until your payment is sent.'
                  : buyer
                      ? (s['claim_txid'] != null ? 'You can close Ambra.' : 'You can close Ambra. For extra safety, open it again within an hour to check that the asset arrived.')
                      : (s['collected'] != null ? 'You can close Ambra.' : 'You can close Ambra. Open it again later to bring in the bitcoin, or your asset if nobody pays.'),
              style: AmbraText.sub),
        ],
        Wrap(children: [
          for (final (label, txid, bitcoin) in links)
            if (txid != null)
              TextButton(
                onPressed: () => launchUrl(Uri.parse(bitcoin ? Backend.testnet4Tx(txid) : Backend.explorerTx(txid)), mode: LaunchMode.externalApplication),
                child: Text(label),
              ),
        ]),
        if (d.end) Align(alignment: Alignment.centerRight, child: TextButton(onPressed: onDismiss, child: const Text('Dismiss'))),
      ]),
    );
  }
}
