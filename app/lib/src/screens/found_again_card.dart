import 'package:flutter/material.dart';

import '../data/channel_move_service.dart';
import '../data/lsp_bridge_service.dart';
import '../data/subasset_buy_service.dart';
import '../data/subasset_sell_service.dart';
import '../data/subswap_service.dart';
import '../data/secure_store.dart' show kTradeUnreadableMessage;
import '../data/stored_registry.dart' show SecureKey;
import '../data/trade_slots.dart';
import '../data/xr_swap_service.dart';
import '../theme/theme.dart';
import '../widgets/widgets.dart';

/// What the found-again card says, in either mode.
class FoundAgainWords {
  FoundAgainWords._();
  static const title = 'Found again after the update';
  static const intro =
      'Ambra kept these aside: an earlier version of Ambra saved them, they were copies Ambra could not '
      'match to the trades it lists, they were kept when Ambra was set up again, or they belong to another '
      'wallet that was on this phone. Ambra can\'t tell '
      'whether they finished, so it leaves each one alone until you choose. Where Resume is offered, it '
      'picks the trade up where it was, if you believe it may still be in progress; Dismiss or Remove '
      'forgets it.';
  static const unreadableTitle = 'Trades Ambra cannot read right now';
  static const restartFirst =
      'Restart the phone, then open Ambra again. If these still cannot be read after that, you can use '
      'their saved copy instead.';
  static const useSavedCopy = 'Use the saved copy';
  static const useSavedCopyBody =
      'Ambra moves the value it cannot read aside, where it is kept but no longer used, and lists this '
      'kind of trade\'s saved copy here, to be resumed by you if it belongs to this wallet. The saved copy '
      'may be one step behind the value that cannot be read.';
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
        'ambra.xchain.active' => 'A cross-chain swap',
        _ => 'A trade',
      };
  static String _day(DateTime d) {
    const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    final l = d.toLocal();
    return '${l.day} ${months[l.month - 1]} ${l.year}';
  }
}

/// The resume of each list, run on the tap for the one record just put back (and only that one). A
/// resting order is only put back (it shows under My orders), as is a cross-chain swap (the Swap tab
/// shows it); a Lightning trade has none (it locks nothing on the phone): its row offers Remove instead.
Future<void> Function(String id)? resumeFor(String listKey) => switch (listKey) {
      'ambra.subswaps' => (id) => SubswapService.resume(byPerson: true, onlyId: id),
      'ambra.subasset.buys' => (id) => SubassetBuyService.resume(byPerson: true, onlyId: id),
      'ambra.subasset.sells' => (id) => SubassetSellService.resume(byPerson: true, onlyId: id),
      'ambra.xrswaps' => (id) async => XrSwapService.resume(byPerson: true, onlyId: id),
      'ambra.bridges' => (id) async => LspBridgeService.resume(byPerson: true, onlyId: id),
      'ambra.ln.channelMoves' => (id) => ChannelMoveService.resume(byPerson: true, onlyId: id),
      'ambra.dex.placed' => (id) async {},
      'ambra.xchain.active' => (id) async {},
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
  List<({SecureKey listKey, bool earned})> _unreadable = const [];
  String? _busy;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    try {
      final items = await widget.load();
      final unreadable = await UnreadableLists.current();
      if (mounted) {
        setState(() {
          _items = items;
          _unreadable = unreadable;
        });
      }
    } catch (_) {}
  }

  void _snack(String s) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(ambraSnack(s));
  }

  Future<void> _resume(FoundAgain f) async {
    setState(() => _busy = f.entryKey);
    try {
      await FoundAgainStore.restore(f);
      _snack(FoundAgainWords.resuming(FoundAgainWords.kind(f.listKey.name)));
      final run = resumeFor(f.listKey.name);
      if (run != null) await run(f.id).catchError((Object _) {});
    } catch (e) {
      _snack('$e');
    } finally {
      if (mounted) setState(() => _busy = null);
      await _refresh();
    }
  }

  Future<void> _dismiss(FoundAgain f) async {
    // Only a Lightning trade of the open wallet goes without a word: it locked nothing. Anything else,
    // and everything of another wallet, warns first.
    if (f.owned && resumeFor(f.listKey.name) == null) {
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

  Future<void> _useSavedCopy(SecureKey listKey) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: AmbraColors.panel,
        title: const Text(FoundAgainWords.useSavedCopy, style: AmbraText.title),
        content: const Text(FoundAgainWords.useSavedCopyBody, style: AmbraText.muted),
        actions: [
          GhostButton(label: 'Cancel', onPressed: () => Navigator.pop(context, false)),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text(FoundAgainWords.useSavedCopy, style: TextStyle(color: AmbraColors.amber2, fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await UnreadableLists.useSavedCopy(listKey);
    } catch (e) {
      _snack('$e');
    }
    await _refresh();
  }

  @override
  Widget build(BuildContext context) {
    if (_items.isEmpty && _unreadable.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: AmbraCard(
        key: const ValueKey('foundAgain'),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (_unreadable.isNotEmpty) ...[
            const Text(FoundAgainWords.unreadableTitle, key: ValueKey('unreadableLists'), style: AmbraText.title),
            const SizedBox(height: 6),
            for (final u in _unreadable) ...[
              Text('${FoundAgainWords.kind(u.listKey.name)}: $kTradeUnreadableMessage', style: AmbraText.sub),
              const SizedBox(height: 6),
              if (u.earned)
                SecondaryButton(
                  key: ValueKey('useSavedCopy-${u.listKey}'),
                  label: FoundAgainWords.useSavedCopy,
                  onPressed: () => _useSavedCopy(u.listKey),
                )
              else
                const Text(FoundAgainWords.restartFirst, style: AmbraText.sub),
              const SizedBox(height: 10),
            ],
          ],
          if (_items.isNotEmpty) ...[
            const Text(FoundAgainWords.title, style: AmbraText.title),
            const SizedBox(height: 6),
            const Text(FoundAgainWords.intro, style: AmbraText.sub),
          ],
          for (final f in _items) ...[
            const SizedBox(height: 12),
            Text(FoundAgainWords.row(FoundAgainWords.kind(f.listKey.name), f.when), style: AmbraText.body),
            const SizedBox(height: 6),
            if (!f.owned || resumeFor(f.listKey.name) == null) ...[
              Text(
                  resumeFor(f.listKey.name) == null
                      ? FoundAgainWords.lightningNote
                      : f.ownerUnknown
                          ? kOwnerUnknownRecord
                          : kNotThisWalletsRecord,
                  style: AmbraText.sub),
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
