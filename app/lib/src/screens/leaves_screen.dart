import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../data/config.dart';
import '../data/format.dart';
import '../data/leaf_service.dart';
import '../theme/theme.dart';
import '../widgets/widgets.dart';

/// Developer mode: the leaf rail by name. Join an operator, the leaf balance per
/// asset and state, receive (a request shown and shared), send to a request,
/// settle now, what the wallet keeps by itself (claims, plans), every coin with its
/// dates, and the exit drill. Every refusal is
/// shown as the wallet library says it.
class LeavesScreen extends StatefulWidget {
  const LeavesScreen({super.key});
  @override
  State<LeavesScreen> createState() => _LeavesScreenState();
}

class _LeavesScreenState extends State<LeavesScreen> {
  final svc = LeafService.instance;

  @override
  void initState() {
    super.initState();
    svc.addListener(_changed);
    if (svc.open) svc.refresh();
  }

  @override
  void dispose() {
    svc.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AmbraColors.bg,
      appBar: AppBar(
        backgroundColor: AmbraColors.bg,
        foregroundColor: AmbraColors.txt,
        title: const Text('Leaves', style: AmbraText.title),
      ),
      body: SafeArea(
        child: ListView(
          key: const Key('leaves-list'),
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
          children: [
            if (!svc.joined) const _JoinCard() else ...[
              // One slot whether or not a payment waits: a card that comes and goes ahead of
              // the others would move them, and the Send card would lose the answer it waits for.
              _ReleasingSlot(wait: svc.releasing),
              _StatusCard(svc: svc),
              const SizedBox(height: 14),
              _BalanceCard(svc: svc),
              const SizedBox(height: 14),
              const _ReceiveCard(),
              const SizedBox(height: 14),
              const _SendCard(),
              const SizedBox(height: 14),
              const _SettleCard(),
              const SizedBox(height: 14),
              _CareCard(svc: svc),
              const SizedBox(height: 14),
              _BondCard(svc: svc),
              const SizedBox(height: 14),
              // Always one slot, for the same reason as the releasing card's.
              issuerAssetsOf(svc.info).isEmpty
                  ? const SizedBox.shrink()
                  : Padding(padding: const EdgeInsets.only(bottom: 14), child: _SupplyCard(svc: svc)),
              _CoinsCard(svc: svc),
              const SizedBox(height: 14),
              _ChannelsCard(svc: svc),
              const SizedBox(height: 14),
              const _BoardCard(),
              const SizedBox(height: 14),
              const _RefusalsCard(),
            ],
          ],
        ),
      ),
    );
  }
}

/// A refusal as the library says it.
class RefusalText extends StatelessWidget {
  const RefusalText(this.refusal, {super.key});
  final LeafRefusal refusal;
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 10),
        child: SelectableText(
          refusal.message,
          key: const Key('leaf-refusal'),
          style: const TextStyle(color: AmbraColors.red, fontSize: 13),
        ),
      );
}

String _short(String s, [int n = 10]) => s.length <= n * 2 ? s : '${s.substring(0, n)}…${s.substring(s.length - 6)}';

String _amount(String asset, Object? atoms) {
  final l = SeqAssets.labelFor(asset);
  return '${formatAtoms('${atoms ?? '0'}', l.precision)} ${l.ticker}';
}

/// [_amount] under a name the board card's own `_amount` field does not hide.
String _leafAmount(String asset, Object? atoms) => _amount(asset, atoms);

/// Fees by asset as the library quotes them (`{asset: atoms}`, or a list of `{asset, amount}`), in words.
String _fees(Object? fees) {
  final parts = <String>[];
  if (fees is Map) {
    fees.forEach((a, v) => parts.add(_amount('$a', v)));
  } else if (fees is List) {
    for (final f in fees.whereType<Map>()) {
      parts.add(_amount('${f['asset']}', f['amount']));
    }
  }
  return parts.isEmpty ? 'none' : parts.join(' + ');
}

/// A median time as a date and how far it is from the chain's now.
String _when(Object? t, Object? now) {
  if (t is! num) return 'not yet known';
  final d = DateTime.fromMillisecondsSinceEpoch(t.toInt() * 1000, isUtc: true);
  final date = '${d.year}-${_two(d.month)}-${_two(d.day)} ${_two(d.hour)}:${_two(d.minute)} UTC';
  if (now is! num) return date;
  final s = (t - now).toInt();
  final rel = s >= 0 ? 'in ${_span(s)}' : '${_span(-s)} ago';
  return '$date ($rel)';
}

String _two(int v) => v.toString().padLeft(2, '0');

String _span(int s) {
  if (s < 3600) return '${s ~/ 60} min';
  if (s < 86400) return '${s ~/ 3600} h ${(s % 3600) ~/ 60} min';
  return '${s ~/ 86400} d ${(s % 86400) ~/ 3600} h';
}

// ---------------------------------------------------------------------------
// Join
// ---------------------------------------------------------------------------

class _JoinCard extends StatefulWidget {
  const _JoinCard();
  @override
  State<_JoinCard> createState() => _JoinCardState();
}

class _JoinCardState extends State<_JoinCard> {
  // The node this wallet uses serves an operator and a read-only node RPC beside it, and needs no
  // credentials for them: the form starts there, and any other operator can be typed instead.
  final _server = TextEditingController(text: Backend.arcaOperator);
  final _node = TextEditingController(text: Backend.nodeRpc);
  final _user = TextEditingController();
  final _password = TextEditingController();
  LeafRefusal? _err;
  bool _busy = false;

  Future<void> _join() async {
    setState(() {
      _busy = true;
      _err = null;
    });
    try {
      await LeafService.instance.join(
        LeafOperator(
          server: _server.text.trim(),
          nodeUrl: _node.text.trim(),
          nodeUser: _user.text.trim().isEmpty ? null : _user.text.trim(),
        ),
        _password.text,
      );
    } catch (e) {
      _err = LeafRefusal.of(e);
    }
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) => AmbraCard(
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const SectionLabel('Join an operator'),
          const SizedBox(height: 8),
          const Text(
              'An operator holds coins of many people in one output on Sequentia, as leaves of a tree. '
              'Each leaf is yours: it pays and receives off the chain with the operator\'s co-signature, '
              'and you can always take it on-chain yourself. Joining pins the operator\'s key and your node\'s chain, '
              'and restores the leaves of this wallet\'s recovery phrase.',
              style: AmbraText.sub),
          const SizedBox(height: 12),
          AmbraField(key: const Key('join-server'), label: 'Operator URL', controller: _server, hint: 'https://host/operator', mono: true),
          const SizedBox(height: 10),
          AmbraField(key: const Key('join-node'), label: 'Node RPC URL', controller: _node, hint: 'https://host/node', mono: true),
          const SizedBox(height: 10),
          AmbraField(key: const Key('join-user'), label: 'Node user (optional)', controller: _user, mono: true),
          const SizedBox(height: 10),
          AmbraField(key: const Key('join-password'), label: 'Node password (optional)', controller: _password, obscure: true),
          const SizedBox(height: 14),
          PrimaryButton(key: const Key('join-go'), label: 'Join', icon: Icons.login, busy: _busy, onPressed: _busy ? null : _join),
          if (_err != null) RefusalText(_err!),
        ]),
      );
}

// ---------------------------------------------------------------------------
// A payment waiting for the next round
// ---------------------------------------------------------------------------

/// The place of [_ReleasingCard]: empty unless a payment waits for its round.
class _ReleasingSlot extends StatelessWidget {
  const _ReleasingSlot({required this.wait});
  final ReleaseWait? wait;
  @override
  Widget build(BuildContext context) => wait == null
      ? const SizedBox.shrink()
      : Padding(padding: const EdgeInsets.only(bottom: 14), child: _ReleasingCard(wait: wait!));
}

/// A payment that waits for the next round and is asked again once it is through: planned
/// leaves given up for leaves no plan names, leaves the library names to settle first (with
/// when it said they are through), channels closed, leaves too deep refreshed, or the wallet's
/// own refresh of the asset already in a round.
class _ReleasingCard extends StatelessWidget {
  const _ReleasingCard({required this.wait});
  final ReleaseWait wait;

  String get _why {
    final n = wait.coins.length;
    final ids = wait.coins.map((c) => _short(c, 6)).join(', ');
    switch (wait.why) {
      case 'settle':
        final by = wait.finalBy;
        return '${wait.command}: ${n == 0 ? 'the asset\'s leaves' : '$n leaf(s) ($ids)'} settle first in the next round '
            '(settle_first${by == null ? '' : ', waiting for ${by.step ?? 'the round'}'}). '
            '${settleWords(by?.at, LeafService.instance.settleMinutesNow(), DateTime.now())}.';
      case 'channel':
        return '${wait.command}: $n channel(s) ($ids) are closed into the next round; the payment is asked again once it is final.';
      case 'depth':
        return '${wait.command}: $n leaf(s) ($ids) are too many payments from a round and are refreshed in the next one first.';
      case 'round':
        return '${wait.command}: the wallet\'s own refresh of $n leaf(s) ($ids) is in a round; the payment goes once it ends.';
      default:
        return '${wait.command}: the unplanned leaves fall short, so $n planned leaf(s) ($ids) are given up in the next round '
            'for leaves no plan names; the payment is asked again once that round is final.';
    }
  }

  @override
  Widget build(BuildContext context) => AmbraCard(
        key: const Key('leaf-releasing'),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const SectionLabel('Paying through the next round'),
          const SizedBox(height: 8),
          Text(_why, style: AmbraText.sub),
        ]),
      );
}

// ---------------------------------------------------------------------------
// Status
// ---------------------------------------------------------------------------

class _StatusCard extends StatefulWidget {
  const _StatusCard({required this.svc});
  final LeafService svc;
  @override
  State<_StatusCard> createState() => _StatusCardState();
}

class _StatusCardState extends State<_StatusCard> {
  bool _busy = false;
  LeafRefusal? _err;
  String? _note;

  Future<void> _sync() async {
    setState(() {
      _busy = true;
      _err = null;
    });
    try {
      final r = await widget.svc.syncNow(priority: LeafPriority.user);
      final n = arrivals(r['mailbox']).length;
      _note = 'Synced: $n received from the mailbox.';
    } catch (e) {
      _err = LeafRefusal.of(e);
    }
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.svc;
    final sch = s.schedule;
    return AmbraCard(
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const SectionLabel('Operator'),
        const SizedBox(height: 8),
        Text(s.operator?.server ?? '', style: AmbraText.mono),
        const SizedBox(height: 4),
        Text(s.open ? 'Open on this phone' : 'Not open', style: AmbraText.sub),
        // The operator does not answer: every leaf below still goes home from this wallet's
        // record and the chain alone, one leaf at a time, by its Exit drill.
        if (s.unreachable != null) ...[
          const SizedBox(height: 8),
          Text('The operator cannot be reached: ${s.unreachable!.note ?? s.unreachable!.why}',
              key: const Key('leaf-unreachable'), style: const TextStyle(color: AmbraColors.red)),
          Text(
              'Since ${s.unreachableSince?.toUtc().toIso8601String().replaceFirst('T', ' ').split('.').first} UTC. '
              'Each leaf below still goes home from this wallet\'s record and the chain alone: its Exit drill asks nothing of the operator.',
              style: AmbraText.sub),
        ],
        if (sch != null) ...[
          const SizedBox(height: 4),
          Text('Next sync: ${sch['next_sync_at'] == null ? 'nothing waits' : _when(sch['next_sync_at'], sch['now'])}',
              key: const Key('leaf-next-sync'), style: AmbraText.sub),
          if (sch['why'] != null) Text('${sch['why']}', style: AmbraText.sub),
        ],
        if (s.lastSync != null) Text('Last sync: ${s.lastSync!.toLocal()}', style: AmbraText.sub),
        const SizedBox(height: 12),
        SecondaryButton(key: const Key('leaf-sync'), label: _busy ? 'Syncing…' : 'Sync now', icon: Icons.sync, onPressed: _busy ? null : _sync),
        if (_note != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(_note!, key: const Key('leaf-sync-note'), style: AmbraText.sub)),
        if (_err != null) RefusalText(_err!),
        if (_err == null && s.lastError != null) RefusalText(s.lastError!),
      ]),
    );
  }
}

// ---------------------------------------------------------------------------
// Balance
// ---------------------------------------------------------------------------

class _BalanceCard extends StatelessWidget {
  const _BalanceCard({required this.svc});
  final LeafService svc;
  @override
  Widget build(BuildContext context) {
    final b = svc.balance;
    final arca = (b?['arca'] as Map?) ?? const {};
    final onchain = (b?['sequentia_onchain'] as Map?) ?? const {};
    final frozenOnchain = (b?['sequentia_onchain_frozen'] as Map?) ?? const {};
    final assets = {...arca.keys, ...onchain.keys, ...frozenOnchain.keys}.map((e) => '$e').toList()..sort();
    return AmbraCard(
      key: const Key('leaf-balance'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const SectionLabel('Leaf balance'),
        const SizedBox(height: 8),
        const Text('BTC: none in leaves. A tree on Sequentia holds no BTC; BTC stays on its own chain and on Lightning.',
            style: AmbraText.sub),
        if (assets.isEmpty)
          const Padding(padding: EdgeInsets.only(top: 8), child: Text('No leaves yet.', style: AmbraText.muted)),
        for (final a in assets) ...[
          const SizedBox(height: 10),
          Text(SeqAssets.labelFor(a).ticker, style: AmbraText.body),
          for (final e in ((arca[a] as Map?) ?? const {}).entries)
            Text('${_amount(a, e.value)} ${e.key}', style: AmbraText.mono),
          if (onchain[a] != null) Text('${_amount(a, onchain[a])} on-chain, for boards and exit fees', style: AmbraText.mono),
          if (frozenOnchain[a] != null) Text('${_amount(a, frozenOnchain[a])} on-chain and frozen by its issuer (landed)', style: AmbraText.mono),
        ],
      ]),
    );
  }
}

// ---------------------------------------------------------------------------
// Receive
// ---------------------------------------------------------------------------

class _ReceiveCard extends StatefulWidget {
  const _ReceiveCard();
  @override
  State<_ReceiveCard> createState() => _ReceiveCardState();
}

class _ReceiveCardState extends State<_ReceiveCard> {
  final _asset = TextEditingController();
  final _amount = TextEditingController();
  String? _request;
  LeafRefusal? _err;
  bool _busy = false;

  Future<void> _go() async {
    setState(() {
      _busy = true;
      _err = null;
      _request = null;
    });
    try {
      final r = await LeafService.instance.pay('receive', {
        if (_asset.text.trim().isNotEmpty) 'asset': _asset.text.trim(),
        if (_amount.text.trim().isNotEmpty) 'amount': _amount.text.trim(),
      });
      _request = (r is Map ? r['request'] : null)?.toString() ?? jsonEncode(r);
      await LeafService.instance.refresh();
    } catch (e) {
      _err = LeafRefusal.of(e);
    }
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _share() async {
    final r = _request;
    if (r == null) return;
    try {
      await const MethodChannel('ambra/leaves').invokeMethod('share', {'text': r});
    } catch (_) {
      await Clipboard.setData(ClipboardData(text: r));
    }
  }

  @override
  Widget build(BuildContext context) => AmbraCard(
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const SectionLabel('Receive'),
          const SizedBox(height: 8),
          AmbraField(key: const Key('recv-asset'), label: 'Asset id (optional)', controller: _asset, mono: true),
          const SizedBox(height: 10),
          AmbraField(key: const Key('recv-amount'), label: 'Amount in atoms (optional)', controller: _amount, mono: true),
          const SizedBox(height: 12),
          PrimaryButton(key: const Key('recv-go'), label: 'Make a request', icon: Icons.qr_code, busy: _busy, onPressed: _busy ? null : _go),
          if (_request != null) ...[
            const SizedBox(height: 14),
            Center(
              child: Container(
                color: Colors.white,
                padding: const EdgeInsets.all(8),
                child: QrImageView(data: _request!, size: 200),
              ),
            ),
            const SizedBox(height: 10),
            SelectableText(_request!, key: const Key('recv-request'), style: AmbraText.mono.copyWith(fontSize: 11)),
            const SizedBox(height: 10),
            Row(children: [
              Expanded(
                child: SecondaryButton(
                    label: 'Copy',
                    icon: Icons.copy,
                    onPressed: () => Clipboard.setData(ClipboardData(text: _request!))),
              ),
              const SizedBox(width: 10),
              Expanded(child: SecondaryButton(key: const Key('recv-share'), label: 'Share', icon: Icons.share, onPressed: _share)),
            ]),
          ],
          if (_err != null) RefusalText(_err!),
        ]),
      );
}

// ---------------------------------------------------------------------------
// Send
// ---------------------------------------------------------------------------

class _SendCard extends StatefulWidget {
  const _SendCard();
  @override
  State<_SendCard> createState() => _SendCardState();
}

class _SendCardState extends State<_SendCard> {
  final _request = TextEditingController();
  final _amount = TextEditingController();
  final _asset = TextEditingController();
  String? _done;
  LeafRefusal? _err;
  bool _busy = false;

  Future<void> _go() async {
    setState(() {
      _busy = true;
      _err = null;
      _done = null;
    });
    try {
      final r = await LeafService.instance.pay('send', {
        'request': _request.text.trim(),
        if (_amount.text.trim().isNotEmpty) 'amount': _amount.text.trim(),
        if (_asset.text.trim().isNotEmpty) 'asset': _asset.text.trim(),
      });
      _done = const JsonEncoder.withIndent(' ').convert(r);
      await LeafService.instance.refresh();
    } catch (e) {
      _err = LeafRefusal.of(e);
    }
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) => AmbraCard(
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const SectionLabel('Send to a request'),
          const SizedBox(height: 8),
          AmbraField(key: const Key('send-request'), label: 'Receive request', controller: _request, mono: true, maxLines: 3),
          const SizedBox(height: 10),
          AmbraField(key: const Key('send-amount'), label: 'Amount in atoms (if the request names none)', controller: _amount, mono: true),
          const SizedBox(height: 10),
          AmbraField(key: const Key('send-asset'), label: 'Asset id (if the request names none)', controller: _asset, mono: true),
          const SizedBox(height: 12),
          PrimaryButton(key: const Key('send-go'), label: 'Send', icon: Icons.north_east, busy: _busy, onPressed: _busy ? null : _go),
          if (_done != null)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: SelectableText(_done!, key: const Key('send-done'), style: AmbraText.mono.copyWith(fontSize: 11)),
            ),
          if (_err != null) RefusalText(_err!),
        ]),
      );
}

// ---------------------------------------------------------------------------
// Settle now
// ---------------------------------------------------------------------------

class _SettleCard extends StatefulWidget {
  const _SettleCard();
  @override
  State<_SettleCard> createState() => _SettleCardState();
}

class _SettleCardState extends State<_SettleCard> {
  List<dynamic>? _quote;
  String? _done;
  LeafRefusal? _err;
  bool _busy = false;

  Future<void> _ask() async {
    setState(() {
      _busy = true;
      _err = null;
      _done = null;
    });
    try {
      final q = await LeafService.instance.run('quote', const {}, LeafPriority.user);
      _quote = (q is Map ? q['coins'] as List? : null) ?? const [];
    } catch (e) {
      _err = LeafRefusal.of(e);
    }
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _settle() async {
    setState(() {
      _busy = true;
      _err = null;
    });
    try {
      final r = await LeafService.instance.pay('participate', {'shown': _quote});
      _done = const JsonEncoder.withIndent(' ').convert(r);
      _quote = null;
      await LeafService.instance.refresh();
    } catch (e) {
      _err = LeafRefusal.of(e);
    }
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) => AmbraCard(
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const SectionLabel('Settle now'),
          const SizedBox(height: 8),
          const Text(
              'A coin received off the chain is operator-confirmed until it is refreshed into a leaf of its own in the '
              'operator\'s next round. Settling asks for that refresh now; the fee is shown before anything is signed.',
              style: AmbraText.sub),
          const SizedBox(height: 12),
          SecondaryButton(key: const Key('settle-quote'), label: 'Show the fee', icon: Icons.receipt_long, onPressed: _busy ? null : _ask),
          if (_quote != null) ...[
            const SizedBox(height: 10),
            if (_quote!.isEmpty) const Text('No coin to settle.', style: AmbraText.muted),
            for (final c in _quote!)
              SelectableText(jsonEncode(c), key: const Key('settle-fee'), style: AmbraText.mono.copyWith(fontSize: 11)),
            if (_quote!.isNotEmpty) ...[
              const SizedBox(height: 10),
              PrimaryButton(key: const Key('settle-go'), label: 'Settle at this fee', icon: Icons.check, busy: _busy, onPressed: _busy ? null : _settle),
            ],
          ],
          if (_done != null)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: SelectableText(_done!, key: const Key('settle-done'), style: AmbraText.mono.copyWith(fontSize: 11)),
            ),
          if (_err != null) RefusalText(_err!),
        ]),
      );
}

// ---------------------------------------------------------------------------
// Channels: each with both sides, its credit, and Read, Fold and Exit
// ---------------------------------------------------------------------------

/// Developer mode's channels. A channel leaf holds a balance for this wallet and one for the
/// operator; a payment from it into another wallet's channel of the same operator is final for the
/// receiver at once, with no round between: the operator signs the receiver a credit note,
/// enforceable on the chain without anyone's help, against capacity already in the receiver's
/// leaf. The payer relies on the operator for that one request. Care opens a channel in each asset
/// the operator makes channels of, folds the credit it was paid, and closes it into a round near
/// its expiry; Exit takes it home on the chain alone, one step a run. The web wallet's Channels card.
class _ChannelsCard extends StatefulWidget {
  const _ChannelsCard({required this.svc});
  final LeafService svc;
  @override
  State<_ChannelsCard> createState() => _ChannelsCardState();
}

class _ChannelsCardState extends State<_ChannelsCard> {
  String? _busy, _said;
  LeafRefusal? _err;

  Future<void> _do(String what, String leaf) async {
    setState(() {
      _busy = '$what $leaf';
      _err = null;
      _said = null;
    });
    try {
      final v = await widget.svc.pay(what, {'leaf_id': leaf});
      _said = '$what ${leaf.substring(0, 8)}: ${v is Map ? '${v['state'] ?? ''} ${(v['steps'] as List?)?.map((s) => '${(s as Map)['what']} ${s['txid']}').join(', ') ?? ''}' : v}';
      await widget.svc.refresh();
    } catch (e) {
      _err = LeafRefusal.of(e);
    }
    if (mounted) setState(() => _busy = null);
  }

  @override
  Widget build(BuildContext context) {
    final list = widget.svc.channels.whereType<Map>().toList();
    return AmbraCard(
      key: const Key('leaf-channels'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const SectionLabel('Channels'),
        const SizedBox(height: 8),
        const Text(
            'A payment from a channel into another wallet\'s channel of the same operator is final for the receiver at once, '
            'with no round between: the operator signs the receiver a credit note against capacity already in its leaf. '
            'Care opens one in each asset the operator makes channels of and folds the credit it was paid.',
            style: AmbraText.sub),
        if (list.isEmpty) const Padding(padding: EdgeInsets.only(top: 8), child: Text('No channels.', style: AmbraText.muted)),
        for (final ch in list) ...[
          const SizedBox(height: 10),
          Text(
              '${SeqAssets.labelFor('${ch['asset']}').ticker} channel ${'${ch['leaf_id']}'.substring(0, 8)} · ${ch['coin_state'] ?? '?'}'
              '${ch['final'] == true ? ', final' : ', not final'}${ch['pending'] == true ? ' · a state sent, not answered' : ''}',
              style: AmbraText.mono.copyWith(fontSize: 12)),
          Text('This wallet\'s side ${ch['balance'] ?? '?'} · the operator\'s ${ch['operator_side'] ?? '?'}', style: AmbraText.sub),
          Text('Credit ${ch['credit'] ?? 0}, of which not folded ${ch['credit_not_folded'] ?? 0}', style: AmbraText.sub),
          const SizedBox(height: 6),
          Wrap(spacing: 8, children: [
            GhostButton(label: 'Read', onPressed: _busy != null ? null : () => _do('channel_sync', '${ch['leaf_id']}')),
            GhostButton(
                label: 'Fold',
                onPressed: _busy != null || ch['coin_state'] != 'live' || (BigInt.tryParse('${ch['credit_not_folded'] ?? 0}') ?? BigInt.zero) <= BigInt.zero
                    ? null
                    : () => _do('channel_fold', '${ch['leaf_id']}')),
            GhostButton(
                label: 'Exit',
                onPressed: _busy != null || !['live', 'exiting', 'given', 'pending'].contains(ch['coin_state'])
                    ? null
                    : () => _do('channel_exit', '${ch['leaf_id']}')),
          ]),
        ],
        if (_said != null) Padding(padding: const EdgeInsets.only(top: 8), child: SelectableText(_said!, style: AmbraText.sub)),
        if (_err != null) RefusalText(_err!),
      ]),
    );
  }
}

// ---------------------------------------------------------------------------
// Coins, their dates, and the exit drill
// ---------------------------------------------------------------------------

class _CoinsCard extends StatefulWidget {
  const _CoinsCard({required this.svc});
  final LeafService svc;
  @override
  State<_CoinsCard> createState() => _CoinsCardState();
}

class _CoinsCardState extends State<_CoinsCard> {
  final Map<String, String> _exitSaid = {};
  final Map<String, LeafRefusal> _exitErr = {};
  String? _busy;

  Future<void> _exit(String leaf) async {
    // The fees are shown before anything is signed: the library quotes this run of the drill, and
    // the run broadcasts only on the fees shown.
    setState(() {
      _busy = leaf;
      _exitErr.remove(leaf);
    });
    Map q;
    try {
      final r = await LeafService.instance.run('exit_quote', {'leaf_id': leaf}, LeafPriority.user);
      q = r is Map ? r : const {};
    } catch (e) {
      _exitErr[leaf] = LeafRefusal.of(e);
      if (mounted) setState(() => _busy = null);
      return;
    }
    if (mounted) setState(() => _busy = null);
    if (!mounted) return;
    final steps = (q['steps'] as List?)?.length ?? 0;
    final claim = q['claim'] is Map ? q['claim'] as Map : const {};
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: AmbraColors.panel,
        title: const Text('Run the exit drill?', style: AmbraText.title),
        content: Text(
            'This takes the coin on-chain without the operator: its path from the batch is published, and once the '
            'exit delay has run, it is claimed to an address of this wallet. Run it again, or sync, to move it on.\n\n'
            'This run: $steps transaction(s), fee ${_fees(q['unroll'])}. The claim later: fee '
            '${claim['fee'] != null ? _fees(claim['fee']) : 'quoted when it is made'}. Each fee is the node\'s floor now, '
            'in its asset\'s own atoms; the run goes ahead only on the fees shown.',
            key: const Key('exit-quote'),
            style: AmbraText.muted),
        actions: [
          GhostButton(label: 'Cancel', onPressed: () => Navigator.pop(context, false)),
          TextButton(key: const Key('exit-confirm'), onPressed: () => Navigator.pop(context, true), child: const Text('Exit')),
        ],
      ),
    );
    if (ok != true) return;
    setState(() {
      _busy = leaf;
      _exitErr.remove(leaf);
    });
    try {
      final r = await LeafService.instance.pay('exit', {
        'leaf_id': leaf,
        'shown': q['unroll'] ?? const {},
        if (q['fee_asset'] != null) 'fee_asset': q['fee_asset'],
      });
      _exitSaid[leaf] = const JsonEncoder.withIndent(' ').convert(r);
      await LeafService.instance.refresh();
    } catch (e) {
      _exitErr[leaf] = LeafRefusal.of(e);
    }
    if (mounted) setState(() => _busy = null);
  }

  @override
  Widget build(BuildContext context) {
    final coins = widget.svc.coins;
    final now = widget.svc.schedule?['now'];
    final planned = plannedCoins(widget.svc.plans);
    return AmbraCard(
      key: const Key('leaf-coins'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const SectionLabel('Coins and their dates'),
        if (coins.isEmpty) const Padding(padding: EdgeInsets.only(top: 8), child: Text('No coins yet.', style: AmbraText.muted)),
        for (final c in coins.whereType<Map>()) ...[
          const Divider(color: AmbraColors.line),
          Text('${_amount('${c['asset']}', c['value'])} · ${c['state']} · ${c['kind']}', style: AmbraText.body),
          Text(_short('${c['leaf_id']}'), style: AmbraText.mono.copyWith(fontSize: 11)),
          if ((c['standing'] ?? '') != '' && c['standing'] != c['state']) Text('${c['standing']}', style: AmbraText.sub),
          if (c['refresh_from'] != null) Text('Refresh from ${_when(c['refresh_from'], now)}', style: AmbraText.sub),
          if (c['home_from'] != null) Text('Home from ${_when(c['home_from'], now)}', style: AmbraText.sub),
          if (c['exit_by'] != null) Text('Exit by ${_when(c['exit_by'], now)}', style: AmbraText.sub),
          if (batchProfileLine(c['batch_profile']) case final line?)
            Text(line, key: Key('leaf-batch-${c['leaf_id']}'), style: AmbraText.sub),
          if (c['landing'] != null)
            Text('Lands at ${c['landing']} (this wallet\'s landing key: a supervised asset\'s leaf leaves the tree only there)',
                key: Key('leaf-landing-${c['leaf_id']}'), style: AmbraText.sub),
          if (c['frozen'] is Map) ...[
            Text(
                'Frozen: ${(c['frozen']['frozen'] == true || c['frozen']['paused'] == true) ? (c['frozen']['paused'] == true ? 'yes: the issuer paused the asset' : 'yes: the issuer froze this landing') : 'no'}',
                key: Key('leaf-frozen-${c['leaf_id']}'),
                style: AmbraText.sub),
            if (c['frozen']['frozen'] == true || c['frozen']['paused'] == true)
              Text(frozenSentence(formatAtoms('${c['value'] ?? '0'}', SeqAssets.labelFor('${c['asset']}').precision), SeqAssets.labelFor('${c['asset']}').ticker),
                  style: const TextStyle(color: AmbraColors.amber2, fontSize: 12)),
            if ('${c['frozen']['note'] ?? ''}'.isNotEmpty) Text('${c['frozen']['note']}', style: AmbraText.sub),
          ],
          if (planned['${c['leaf_id']}'] case final p?)
            Text('Planned: plan ${_short('${p['plan_id']}', 6)}, ${p['state']}: paid out of round only once released into the next round',
                key: Key('leaf-planned-${c['leaf_id']}'), style: AmbraText.sub),
          if ('${c['note'] ?? ''}'.isNotEmpty) Text('${c['note']}', style: AmbraText.sub),
          if (!{'spent', 'exited', 'lost'}.contains(c['state'])) ...[
            const SizedBox(height: 6),
            SecondaryButton(
              key: Key('exit-${c['leaf_id']}'),
              label: _busy == c['leaf_id'] ? 'Exiting…' : (c['state'] == 'exiting' ? 'Exit drill: next step' : 'Exit drill'),
              icon: Icons.logout,
              onPressed: _busy != null ? null : () => _exit('${c['leaf_id']}'),
            ),
          ],
          if (_exitSaid[c['leaf_id']] != null)
            SelectableText(_exitSaid[c['leaf_id']]!, style: AmbraText.mono.copyWith(fontSize: 11)),
          if (_exitErr[c['leaf_id']] != null) RefusalText(_exitErr[c['leaf_id']]!),
        ],
      ]),
    );
  }
}

// ---------------------------------------------------------------------------
// Board
// ---------------------------------------------------------------------------

class _BoardCard extends StatefulWidget {
  const _BoardCard();
  @override
  State<_BoardCard> createState() => _BoardCardState();
}

class _BoardCardState extends State<_BoardCard> {
  final _asset = TextEditingController();
  final _amount = TextEditingController();
  String? _address;
  String? _done;
  LeafRefusal? _err;
  bool _busy = false;

  Future<void> _addr() async {
    try {
      final r = await LeafService.instance.run('address', const {}, LeafPriority.user);
      setState(() => _address = r is Map ? '${r['address']}' : '$r');
    } catch (e) {
      setState(() => _err = LeafRefusal.of(e));
    }
  }

  Future<void> _go() async {
    setState(() {
      _busy = true;
      _err = null;
      _done = null;
    });
    try {
      // The fee is shown before anything is signed: the library quotes the board, and boards only on
      // the fee shown.
      final args = {'asset': _asset.text.trim(), 'amount': _amount.text.trim()};
      final q = await LeafService.instance.run('board_quote', args, LeafPriority.user);
      final quote = q is Map ? q : const {};
      if (!mounted) return;
      final fee = quote['fee'] is Map ? quote['fee'] as Map : const {};
      final ok = await showDialog<bool>(
        context: context,
        builder: (_) => AlertDialog(
          backgroundColor: AmbraColors.panel,
          title: const Text('Board this coin?', style: AmbraText.title),
          content: Text(
              'Board ${_leafAmount(args['asset']!, args['amount'])}: fee ${_leafAmount('${fee['asset']}', fee['amount'])}, the '
              'node\'s floor now; ${quote['vsize']} vB, spending ${quote['inputs']} coin(s). The board goes ahead only on '
              'this fee.',
              key: const Key('board-quote'),
              style: AmbraText.muted),
          actions: [
            GhostButton(label: 'Cancel', onPressed: () => Navigator.pop(context, false)),
            TextButton(key: const Key('board-confirm'), onPressed: () => Navigator.pop(context, true), child: const Text('Sign and board')),
          ],
        ),
      );
      if (ok != true) {
        if (mounted) setState(() => _busy = false);
        return;
      }
      final r = await LeafService.instance.pay('board', {...args, 'shown': quote['fee']});
      _done = const JsonEncoder.withIndent(' ').convert(r);
      await LeafService.instance.refresh();
    } catch (e) {
      _err = LeafRefusal.of(e);
    }
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) => AmbraCard(
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const SectionLabel('Board from on-chain'),
          const SizedBox(height: 8),
          const Text('A board turns an on-chain coin of the leaf wallet into a leaf. Pay the coin to its address first.',
              style: AmbraText.sub),
          const SizedBox(height: 10),
          SecondaryButton(label: 'Show the leaf wallet\'s address', icon: Icons.account_balance_wallet_outlined, onPressed: _addr),
          if (_address != null) SelectableText(_address!, style: AmbraText.mono.copyWith(fontSize: 12)),
          const SizedBox(height: 10),
          AmbraField(label: 'Asset id', controller: _asset, mono: true),
          const SizedBox(height: 10),
          AmbraField(label: 'Amount in atoms', controller: _amount, mono: true),
          const SizedBox(height: 12),
          PrimaryButton(label: 'Board', icon: Icons.upload, busy: _busy, onPressed: _busy ? null : _go),
          if (_done != null) SelectableText(_done!, style: AmbraText.mono.copyWith(fontSize: 11)),
          if (_err != null) RefusalText(_err!),
        ]),
      );
}

// ---------------------------------------------------------------------------
// Refusals
// ---------------------------------------------------------------------------

class _RefusalsCard extends StatefulWidget {
  const _RefusalsCard();
  @override
  State<_RefusalsCard> createState() => _RefusalsCardState();
}

class _RefusalsCardState extends State<_RefusalsCard> {
  List<dynamic>? _rows;
  LeafRefusal? _err;

  Future<void> _load() async {
    try {
      final r = await LeafService.instance.run('refusals', const {}, LeafPriority.user);
      setState(() => _rows = (r as List?) ?? const []);
    } catch (e) {
      setState(() => _err = LeafRefusal.of(e));
    }
  }

  @override
  Widget build(BuildContext context) => AmbraCard(
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const SectionLabel('What the wallet refused'),
          const SizedBox(height: 8),
          SecondaryButton(label: 'Show', icon: Icons.block, onPressed: _load),
          if (_rows != null && _rows!.isEmpty) const Text('Nothing refused.', style: AmbraText.muted),
          for (final r in (_rows ?? const []).whereType<Map>())
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text('${r['what']}: ${r['reason']}', style: AmbraText.sub),
            ),
          if (_err != null) RefusalText(_err!),
        ]),
      );
}

// ---------------------------------------------------------------------------
// What the wallet keeps by itself: claims, plans
// ---------------------------------------------------------------------------

/// The library's `care`, which the wallet runs by itself at a sync (the first after a
/// start, then at most every ten minutes, in the app and in the scheduled job): what
/// it did last, and the lists behind it. Distributions (`distributions`), the claims
/// named for this wallet's keys (`claims {scan}`), and the plans (`plans`), each open
/// one with Cancel (`plan_cancel`) and Release (`plan_release` of the plan's current
/// leaf: given up in the next round for a leaf no plan names, which ends the plan).
class _CareCard extends StatefulWidget {
  const _CareCard({required this.svc});
  final LeafService svc;
  @override
  State<_CareCard> createState() => _CareCardState();
}

class _CareCardState extends State<_CareCard> {
  String? _list; // which list is shown
  dynamic _rows;
  LeafRefusal? _err;
  bool _busy = false;
  String? _released;

  Future<void> _show(String what) async {
    setState(() {
      _busy = true;
      _err = null;
      _list = what;
      _rows = null;
    });
    try {
      final args = what == 'claims' ? careArgs(await LeafService.scanNext()) : const <String, dynamic>{};
      _rows = await widget.svc.run(what, args, LeafPriority.user);
    } catch (e) {
      _err = LeafRefusal.of(e);
    }
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _careNow() async {
    setState(() => _busy = true);
    await widget.svc.careIfDue(force: true);
    await widget.svc.refresh();
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _cancel(String plan) async {
    setState(() {
      _busy = true;
      _err = null;
    });
    try {
      await widget.svc.run('plan_cancel', {'plan': plan}, LeafPriority.user);
      await _show('plans');
    } catch (e) {
      _err = LeafRefusal.of(e);
    }
    if (mounted) setState(() => _busy = false);
  }

  /// Release a planned coin: its plan's current leaf given up in the next round for a
  /// leaf of the wallet's own that no plan names (`plan_release`); the plan ends once
  /// that round is final. The refresh fee is the asset's schedule's then (none in the
  /// leaf's free window), within the library's bound.
  Future<void> _release(String coin) async {
    setState(() {
      _busy = true;
      _err = null;
      _released = null;
    });
    try {
      final r = await widget.svc.run('plan_release', {'leaves': [coin]}, LeafPriority.user);
      _released = const JsonEncoder.withIndent(' ').convert(r);
      await widget.svc.refresh();
      await _show('plans');
    } catch (e) {
      _err = LeafRefusal.of(e);
    }
    if (mounted) setState(() => _busy = false);
  }

  Widget _planRow(Map p) {
    final open = p['state'] == 'open';
    final current = plannedCoins([p]).keys.firstOrNull ?? '${p['coin']}';
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text('${_short('${p['plan_id']}', 6)} · ${p['state']} · coin ${_short('${p['coin']}', 6)}', style: AmbraText.mono.copyWith(fontSize: 11)),
        Text('${_amount('${p['asset']}', p['value'])} · covered until ${_when(p['covered_until'], null)} · sync by ${_when(p['sync_by'], null)}',
            style: AmbraText.sub),
        if (p['reason'] != null) Text('${p['reason']}', style: AmbraText.sub),
        if (open)
          Row(children: [
            Expanded(child: SecondaryButton(key: Key('plan-cancel-${p['plan_id']}'), label: 'Cancel', icon: Icons.close, onPressed: _busy ? null : () => _cancel('${p['plan_id']}'))),
            const SizedBox(width: 8),
            Expanded(child: SecondaryButton(key: Key('plan-release-${p['plan_id']}'), label: 'Release', icon: Icons.lock_open, onPressed: _busy ? null : () => _release(current))),
          ]),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final svc = widget.svc;
    final sum = careSummary(svc.lastCare);
    final rows = _rows;
    final plans = rows is Map ? rows['plans'] : null;
    return AmbraCard(
      key: const Key('care-card'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const SectionLabel('Kept by itself'),
        const SizedBox(height: 8),
        const Text(
            'At a sync (the first after the app starts, then at most every ten minutes, here and in the scheduled '
            'job) the wallet takes up every claim named for an address it handed out, cancels each plan whose coin '
            'moved, and plans a leaf of a round once its refresh could run within ten days, two expiries ahead, each '
            'step\'s fee at most 0.2% of the coin and taken from it in its own asset, so a closed wallet keeps it across '
            'its expiry; until then the leaf is free to trade and pay. A coin of no round (a '
            'board, a coin received or taken up out of round) is free to pay, and is refreshed into a round once its '
            'refresh could run within ten days, then planned at a later sync. A coin the operator will not plan stays '
            'unplanned and is refreshed by the sync while the app is open. A planned leaf is paid out of round by no '
            'wallet: a payment the unplanned leaves cannot cover gives the planned leaves it needs up in the next '
            'round and is made once that round is final, by itself. Release does that for one plan now.',
            style: AmbraText.sub),
        const SizedBox(height: 10),
        Text(
            svc.lastCareAt == null
                ? 'Not run yet in this session.'
                : 'Last run ${svc.lastCareAt!.toLocal().toString().substring(0, 19)}: claims taken up ${sum.claimed} · '
                    'plans cancelled ${sum.cancelled} · coins planned ${sum.planned} · refreshed into a round '
                    '${sum.refreshing} · not yet within reach ${sum.later}',
            key: const Key('care-summary'),
            style: AmbraText.body),
        for (final r in sum.refusals) Text(r, style: const TextStyle(color: AmbraColors.red, fontSize: 12)),
        if (svc.careError != null) RefusalText(svc.careError!),
        const SizedBox(height: 10),
        Wrap(spacing: 8, runSpacing: 8, children: [
          SecondaryButton(key: const Key('care-run'), label: 'Run now', icon: Icons.autorenew, onPressed: _busy ? null : _careNow),
          SecondaryButton(key: const Key('care-distributions'), label: 'Distributions', icon: Icons.call_split, onPressed: _busy ? null : () => _show('distributions')),
          SecondaryButton(key: const Key('care-claims'), label: 'Claims', icon: Icons.redeem, onPressed: _busy ? null : () => _show('claims')),
          SecondaryButton(key: const Key('care-plans'), label: 'Plans', icon: Icons.event_repeat, onPressed: _busy ? null : () => _show('plans')),
        ]),
        if (_list == 'plans' && plans is List) ...[
          if (plans.isEmpty) const Padding(padding: EdgeInsets.only(top: 8), child: Text('No plans.', style: AmbraText.muted)),
          for (final p in plans.whereType<Map>()) _planRow(p),
        ] else if (rows != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: SelectableText(const JsonEncoder.withIndent(' ').convert(rows),
                key: Key('care-$_list'), style: AmbraText.mono.copyWith(fontSize: 11)),
          ),
        if (_released != null)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: SelectableText(_released!, key: const Key('release-done'), style: AmbraText.mono.copyWith(fontSize: 11)),
          ),
        if (_err != null) RefusalText(_err!),
      ]),
    );
  }
}

// ---------------------------------------------------------------------------
// The operator's bond
// ---------------------------------------------------------------------------

/// The operator's equivocation bond as this wallet reads it at care's pace (`bond`), and
/// the last watch of its evidence (`watch_bond`), with Watch now.
class _BondCard extends StatefulWidget {
  const _BondCard({required this.svc});
  final LeafService svc;
  @override
  State<_BondCard> createState() => _BondCardState();
}

class _BondCardState extends State<_BondCard> {
  bool _busy = false;

  Future<void> _watch() async {
    setState(() => _busy = true);
    await widget.svc.watchBond();
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final svc = widget.svc;
    final b = svc.bond;
    final w = svc.lastWatch;
    final ev = w?['evidence'] is Map ? w!['evidence'] as Map : const {};
    final slashed = (w?['slashed'] as List?) ?? const [];
    final covers = b?['covers'];
    return AmbraCard(
      key: const Key('bond-card'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const SectionLabel('The operator\'s bond'),
        const SizedBox(height: 8),
        const Text(
            'The operator\'s equivocation bond: two messages its key signed under one coin\'s salt burn it whole. The '
            'wallet reads it at care\'s pace and, once it has seen it bonded, takes no payment out of round while it is '
            'missing or in notice, nor more than it is worth. It also watches its evidence against the chain and sends '
            'the slash itself should the operator key sign twice.',
            style: AmbraText.sub),
        const SizedBox(height: 10),
        if (b == null && svc.bondError == null) const Text('Not read yet in this session.', style: AmbraText.muted),
        if (b != null) ...[
          Text('State: ${b['state']}', key: const Key('bond-state'), style: AmbraText.body),
          if (b['asset'] != null) Text('Bond: ${_amount('${b['asset']}', b['value'])}', key: const Key('bond-value'), style: AmbraText.mono),
          if (b['coin'] != null) Text('Coin: ${b['coin']}', style: AmbraText.mono.copyWith(fontSize: 11)),
          if (b['withdrawable_at'] != null) Text('Withdrawable ${_when(b['withdrawable_at'], svc.schedule?['now'])}', style: AmbraText.sub),
          Text('Required by this wallet: ${b['required'] == true ? 'yes: seen bonded' : 'no: never seen bonded'}', style: AmbraText.sub),
          Text('Covers what this wallet holds out of round: ${covers == true ? 'yes' : covers == false ? 'no' : '$covers'}', style: AmbraText.sub),
          if (b['why'] != null) Text('${b['why']}', style: AmbraText.sub),
        ],
        if (svc.bondError != null) RefusalText(svc.bondError!),
        if (svc.lastWatchAt != null) ...[
          const SizedBox(height: 8),
          Text(
              'Last watch ${svc.lastWatchAt!.toLocal().toString().substring(0, 19)}: ${ev['lines'] ?? 0} evidence line(s), '
              '${ev['salts'] ?? 0} salt(s), ${slashed.length} slash(es) sent',
              key: const Key('bond-watch'),
              style: AmbraText.body),
          if (svc.watchError != null) RefusalText(svc.watchError!),
          if (w != null) SelectableText(const JsonEncoder.withIndent(' ').convert(w), style: AmbraText.mono.copyWith(fontSize: 10)),
        ],
        const SizedBox(height: 10),
        SecondaryButton(key: const Key('bond-watch-now'), label: _busy ? 'Watching…' : 'Watch now', icon: Icons.visibility, onPressed: _busy ? null : _watch),
      ]),
    );
  }
}

// ---------------------------------------------------------------------------
// Issuer-operated assets
// ---------------------------------------------------------------------------

/// Each asset the operator serves issuer-operated, with Supply: the operator's report of
/// what it minted, burned and holds under burn-only sweeps (`supply`), each mint and burn
/// it lists read again from this wallet's node.
class _SupplyCard extends StatefulWidget {
  const _SupplyCard({required this.svc});
  final LeafService svc;
  @override
  State<_SupplyCard> createState() => _SupplyCardState();
}

class _SupplyCardState extends State<_SupplyCard> {
  final Map<String, Map> _report = {};
  final Map<String, LeafRefusal> _err = {};
  String? _busy;

  Future<void> _supply(String asset) async {
    setState(() {
      _busy = asset;
      _err.remove(asset);
    });
    try {
      _report[asset] = Map.from(await widget.svc.run('supply', {'asset': asset}, LeafPriority.user) as Map);
    } catch (e) {
      _err[asset] = LeafRefusal.of(e);
    }
    if (mounted) setState(() => _busy = null);
  }

  @override
  Widget build(BuildContext context) {
    final assets = issuerAssetsOf(widget.svc.info);
    return AmbraCard(
      key: const Key('supply-card'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const SectionLabel('Issuer-operated assets'),
        const SizedBox(height: 8),
        const Text(
            'The operator serves these assets issuer-operated: each round\'s float is minted by the issuer through its '
            'mint limiter, and every batch\'s sweep can only burn. Supply asks the operator for its report and reads each '
            'mint and burn it lists again on this wallet\'s node; it does not prove the list complete.',
            style: AmbraText.sub),
        for (final a in assets) ...[
          const Divider(color: AmbraColors.line),
          Text(SeqAssets.labelFor(a).ticker, style: AmbraText.body),
          Text(_short(a), style: AmbraText.mono.copyWith(fontSize: 11)),
          if (_report[a] case final r?) ...[
            for (final k in ['minted', 'burned', 'in_batches'])
              if (r[k] != null && r[k] is! Map && r[k] is! List)
                Text('${k.replaceAll('_', ' ')}: ${_amount(a, r[k])}', key: Key('supply-$k-$a'), style: AmbraText.mono),
            Text('Checked on this node: ${r['checked_on_the_node'] == true ? 'yes: every listed mint and burn agrees' : 'no'}',
                key: Key('supply-checked-$a'), style: AmbraText.sub),
            SelectableText(const JsonEncoder.withIndent(' ').convert(r), style: AmbraText.mono.copyWith(fontSize: 10)),
          ],
          if (_err[a] != null) RefusalText(_err[a]!),
          const SizedBox(height: 6),
          SecondaryButton(
              key: Key('supply-$a'),
              label: _busy == a ? 'Reading…' : 'Supply',
              icon: Icons.account_balance,
              onPressed: _busy != null ? null : () => _supply(a)),
        ],
      ]),
    );
  }
}

