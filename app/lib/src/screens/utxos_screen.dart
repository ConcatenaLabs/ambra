import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../data/config.dart';
import '../data/format.dart';
import '../data/pretty_error.dart';
import '../data/utxos.dart';
import '../rust/api/utxos.dart' as core;
import '../theme/theme.dart';
import '../widgets/widgets.dart';

/// What the wallet holds on the chain, UTXO by UTXO, and joining the Bitcoin ones into one.
class UtxosScreen extends StatefulWidget {
  const UtxosScreen({super.key, this.source = const UtxoSource()});
  final UtxoSource source;

  @override
  State<UtxosScreen> createState() => _UtxosScreenState();
}

class _UtxosScreenState extends State<UtxosScreen> {
  List<core.WalletUtxo>? _btc, _seq;
  core.Consolidation? _plan; // built when the button is pressed, from the UTXOs as they stand then
  bool _loading = true, _busy = false;
  String? _said, _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    Future<List<core.WalletUtxo>?> tried(Future<List<core.WalletUtxo>> Function() f) async {
      try {
        return await f();
      } catch (e) {
        debugPrint('[utxos] $e');
        return null;
      }
    }

    final got = await Future.wait([tried(widget.source.btc), tried(widget.source.sequentia)]);
    if (!mounted) return;
    setState(() {
      _btc = got[0];
      _seq = got[1];
      _loading = false;
    });
  }

  String? get _whyNot {
    final b = _btc;
    if (b == null) return UtxoWords.notRead;
    if (widget.source.swapPaying()) return UtxoWords.swap;
    if (b.isNotEmpty && b.where((u) => u.confirmed).length < 2) return UtxoWords.one;
    return null;
  }

  Future<void> _ask() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final p = await widget.source.plan();
      if (!mounted) return;
      setState(() {
        if (p.refused != null) {
          _error = p.refused == 'one' ? UtxoWords.one : UtxoWords.small;
        } else {
          _plan = p;
        }
      });
    } catch (e) {
      debugPrint('[utxos] $e');
      if (mounted) setState(() => _error = UtxoWords.notRead);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _send() async {
    final p = _plan;
    if (p == null || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    String? error;
    try {
      if (!await widget.source.authorize()) {
        error = UtxoWords.auth;
      } else if (widget.source.swapPaying()) {
        error = UtxoWords.swap;
      } else {
        await widget.source.send(p.hex);
      }
    } catch (e) {
      error = '${UtxoWords.failed}${prettyErr(e)}';
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = error;
      if (error == null) {
        _said = UtxoWords.sent(p.joined);
        _plan = null;
      }
    });
    if (error == null) await _load();
  }

  static String _short(String a) => a.length > 20 ? '${a.substring(0, 12)}…${a.substring(a.length - 6)}' : a;
  static String _b(String sats) => formatAtoms(sats, 8);

  Widget _row(String k, String v) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(child: Text(k, style: AmbraText.muted)),
          const SizedBox(width: 12),
          Expanded(child: Text(v, textAlign: TextAlign.right, style: AmbraText.body)),
        ]),
      );

  Widget _utxo(core.WalletUtxo u, int precision, String ticker) {
    final btc = u.asset.isEmpty;
    final where = btc ? (u.change ? UtxoWords.change(u.index) : UtxoWords.receiving(u.index)) : (u.blinded ? UtxoWords.blinded : UtxoWords.own);
    return InkWell(
      onTap: () => launchUrl(Uri.parse(btc ? Backend.testnet4Tx(u.txid) : Backend.explorerTx(u.txid)), mode: LaunchMode.externalApplication),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(_short(u.address), style: AmbraText.mono),
              Text(u.confirmed ? where : '$where · ${UtxoWords.waiting}', style: AmbraText.sub),
            ]),
          ),
          const SizedBox(width: 12),
          Text('${formatAtoms(u.value, precision)} $ticker', style: AmbraText.body),
        ]),
      ),
    );
  }

  Widget _group(String name, String ticker, int precision, List<core.WalletUtxo> list, {bool open = false}) {
    final total = list.fold(BigInt.zero, (s, u) => s + BigInt.parse(u.value));
    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: AmbraCard(
        child: Theme(
          data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
          child: Material(
            type: MaterialType.transparency,
            child: ExpansionTile(
              tilePadding: EdgeInsets.zero,
              initiallyExpanded: open,
              title: Text(name, style: AmbraText.title),
              subtitle: Text('${UtxoWords.count(list.length)} · ${formatAtoms('$total', precision)} $ticker', style: AmbraText.sub),
              children: [
                if (list.isEmpty) const Align(alignment: Alignment.centerLeft, child: Text(UtxoWords.none, style: AmbraText.muted)),
                for (final u in list) _utxo(u, precision, ticker),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _review(core.Consolidation p) {
    final all = BigInt.parse(p.out) + BigInt.parse(p.fee), left = UtxoWords.left(p.waiting, p.small, p.more);
    return AmbraCard(
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(UtxoWords.review(p.joined), style: AmbraText.title),
        const SizedBox(height: 8),
        _row(UtxoWords.joined, '${UtxoWords.count(p.joined)} · ${_b('$all')} BTC'),
        _row(UtxoWords.to, _short(p.address)),
        _row(UtxoWords.fee, '${_b(p.fee)} BTC'),
        _row(UtxoWords.after, UtxoWords.afterOne(_b(p.out))),
        if (left.isNotEmpty) _row(UtxoWords.leftOut, left),
        const SizedBox(height: 8),
        const Text(UtxoWords.stays, style: AmbraText.sub),
        const SizedBox(height: 8),
        const Text(UtxoWords.linked, style: AmbraText.sub),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = _plan, why = _loading ? null : _whyNot, ark = widget.source.arkSats();
    final assets = <String, List<core.WalletUtxo>>{};
    for (final u in _seq ?? const <core.WalletUtxo>[]) {
      (assets[u.asset] ??= []).add(u);
    }
    final note = _error ?? _said ?? (p == null ? why : null);
    return Scaffold(
      backgroundColor: AmbraColors.bg,
      appBar: AppBar(title: const Text(UtxoWords.title), backgroundColor: AmbraColors.bg),
      body: SafeArea(
        child: Column(children: [
          Expanded(
            child: ListView(padding: const EdgeInsets.all(16), children: [
              if (p != null)
                _review(p)
              else ...[
                const Text(UtxoWords.why, style: AmbraText.sub),
                if (_loading) const Padding(padding: EdgeInsets.all(32), child: Center(child: CircularProgressIndicator())),
                if (!_loading) ...[
                  if (_btc != null) _group('Bitcoin', 'BTC', 8, _btc!, open: true),
                  if (ark > BigInt.zero)
                    Padding(padding: const EdgeInsets.only(top: 14), child: Text(UtxoWords.inArk(_b('$ark')), style: AmbraText.sub)),
                  for (final a in assets.entries)
                    _group(SeqAssets.labelFor(a.key).ticker, SeqAssets.labelFor(a.key).ticker, SeqAssets.labelFor(a.key).precision, a.value),
                ],
              ],
            ]),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              if (note != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Text(note, key: const Key('utxos-note'), style: AmbraText.sub.copyWith(color: _error != null ? AmbraColors.red : (_said != null ? AmbraColors.green : AmbraColors.dim))),
                ),
              PrimaryButton(
                key: const Key('utxos-consolidate'),
                label: UtxoWords.button,
                onPressed: _busy || _loading || (p == null && (why != null || (_btc?.isEmpty ?? true))) ? null : (p == null ? _ask : _send),
              ),
              if (p != null)
                GhostButton(
                  label: 'Cancel',
                  onPressed: _busy
                      ? null
                      : () => setState(() {
                            _plan = null;
                            _error = null;
                          }),
                ),
            ]),
          ),
        ]),
      ),
    );
  }
}
