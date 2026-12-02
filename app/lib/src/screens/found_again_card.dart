import 'package:flutter/material.dart';

import '../data/channel_move_service.dart';
import '../data/lsp_bridge_service.dart';
import '../data/subasset_buy_service.dart';
import '../data/subasset_sell_service.dart';
import '../data/subswap_service.dart';
import '../data/trade_slots.dart';
import '../data/xr_swap_service.dart';
import '../theme/theme.dart';
import '../widgets/widgets.dart';

/// What the found-again card says, in either mode.
class FoundAgainWords {
  FoundAgainWords._();
  static const title = 'Found again after the update';
  static const intro =
      'Ambra kept these aside: an earlier version of Ambra saved them, or they were copies Ambra could not '
      'match to the trades it lists. Ambra can\'t tell whether they finished, so it leaves each one alone '
      'until you choose: Resume picks it up where it was, if you believe it may still be in progress; '
      'Dismiss forgets it.';
  static const otherWalletNote =
      'This belongs to another wallet that was on this phone. Restore that wallet\'s recovery phrase to '
      'finish it; this wallet cannot.';
  static const resume = 'Resume';
  static const dismiss = 'Dismiss';
  static const dismissTitle = 'Dismiss this record?';
  static const dismissBody =
      'Ambra forgets it, and coins can be lost: if this trade had not finished, resuming it is the only '
      'way this app can finish it or get its coins back. Dismiss it only if you know it ended.';

  /// A Lightning trade locked nothing on this phone, so there is nothing to resume.
  static const lightningNote =
      'Nothing was locked on this phone for it, so there is nothing to resume: if it did not finish, '
      'nothing was taken. Check your balance, then remove it.';
  static const remove = 'Remove';
  static String resuming(String kind) => 'Resuming: $kind.';
  static String row(String kind, DateTime? when) =>
      when == null ? '$kind, started before this update' : '$kind, started ${_day(when)}';
  static String kind(String listKey) => switch (listKey) {
        'ambra.subswaps' => 'A swap between Lightning and the chain',
        'ambra.subasset.buys' => 'An asset bought with on-chain Bitcoin',
        'ambra.subasset.sells' => 'An asset sold for on-chain Bitcoin',
        'ambra.xrswaps' => 'An asset sold for on-chain Bitcoin, both on-chain',
        'ambra.bridges' => 'An asset bought with Bitcoin over Lightning',
        'ambra.ln.takes' => 'A Lightning trade',
        'ambra.ln.channelMoves' => 'A move of coins into a Lightning channel',
        'ambra.dex.placed' => 'A resting order',
        _ => 'A trade',
      };
  static String _day(DateTime d) {
    const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    final l = d.toLocal();
    return '${l.day} ${months[l.month - 1]} ${l.year}';
  }
}

/// The resume of each list: the normal one, run on the tap for the record just put back. A
/// Lightning trade has none (it locks nothing on the phone): its row offers Remove instead.
Future<void> Function()? resumeFor(String listKey) => switch (listKey) {
      'ambra.subswaps' => () => SubswapService.resume(byPerson: true),
      'ambra.subasset.buys' => () => SubassetBuyService.resume(byPerson: true),
      'ambra.subasset.sells' => () => SubassetSellService.resume(byPerson: true),
      'ambra.xrswaps' => () async => XrSwapService.resume(byPerson: true),
      'ambra.bridges' => () async => LspBridgeService.resume(byPerson: true),
      'ambra.ln.channelMoves' => () => ChannelMoveService.resume(byPerson: true),
      _ => null,
    };

/// The records the one-mode upgrade set aside ([FoundAgainStore]), each with Resume and Dismiss.
/// Nothing in the app resumes them by itself.
class FoundAgainCard extends StatefulWidget {
  const FoundAgainCard({super.key, this.load = FoundAgainStore.all});

  /// Where the records come from (a test passes its own).
  final Future<List<FoundAgain>> Function() load;

  @override
  State<FoundAgainCard> createState() => _FoundAgainCardState();
}

class _FoundAgainCardState extends State<FoundAgainCard> {
  List<FoundAgain> _items = const [];
  String? _busy;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    try {
      final items = await widget.load();
      if (mounted) setState(() => _items = items);
    } catch (_) {}
  }

  void _snack(String s) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(ambraSnack(s));
  }

  Future<void> _resume(FoundAgain f) async {
    setState(() => _busy = f.entryKey);
    try {
      await FoundAgainStore.restore(f);
      _snack(FoundAgainWords.resuming(FoundAgainWords.kind(f.listKey)));
      final run = resumeFor(f.listKey);
      if (run != null) await run().catchError((Object _) {});
    } catch (e) {
      _snack('$e');
    } finally {
      if (mounted) setState(() => _busy = null);
      await _refresh();
    }
  }

  Future<void> _dismiss(FoundAgain f) async {
    if (resumeFor(f.listKey) == null) {
      await FoundAgainStore.dismiss(f);
      await _refresh();
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: AmbraColors.panel,
        title: const Text(FoundAgainWords.dismissTitle, style: AmbraText.title),
        content: const Text(FoundAgainWords.dismissBody, style: AmbraText.muted),
        actions: [
          GhostButton(label: 'Cancel', onPressed: () => Navigator.pop(context, false)),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text(FoundAgainWords.dismiss, style: TextStyle(color: AmbraColors.amber2, fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await FoundAgainStore.dismiss(f);
    await _refresh();
  }

  @override
  Widget build(BuildContext context) {
    if (_items.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: AmbraCard(
        key: const ValueKey('foundAgain'),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const Text(FoundAgainWords.title, style: AmbraText.title),
          const SizedBox(height: 6),
          const Text(FoundAgainWords.intro, style: AmbraText.sub),
          for (final f in _items) ...[
            const SizedBox(height: 12),
            Text(FoundAgainWords.row(FoundAgainWords.kind(f.listKey), f.when), style: AmbraText.body),
            const SizedBox(height: 6),
            if (f.otherWallet || resumeFor(f.listKey) == null) ...[
              Text(f.otherWallet ? FoundAgainWords.otherWalletNote : FoundAgainWords.lightningNote, style: AmbraText.sub),
              const SizedBox(height: 6),
              GhostButton(
                key: ValueKey('foundAgainDismiss-${f.id}'),
                label: FoundAgainWords.remove,
                onPressed: _busy != null ? null : () => _dismiss(f),
              ),
            ] else
            Row(children: [
              Expanded(
                child: SecondaryButton(
                  key: ValueKey('foundAgainResume-${f.id}'),
                  label: _busy == f.entryKey ? '…' : FoundAgainWords.resume,
                  onPressed: _busy != null ? null : () => _resume(f),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: GhostButton(
                  key: ValueKey('foundAgainDismiss-${f.id}'),
                  label: FoundAgainWords.dismiss,
                  onPressed: _busy != null ? null : () => _dismiss(f),
                ),
              ),
            ]),
          ],
        ]),
      ),
    );
  }
}
