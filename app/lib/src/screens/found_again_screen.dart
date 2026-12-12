// found_again_screen.dart: what the import brought over from the earlier storage but did not make live
// (design §5.8). One card per record, every version of it on the card; nothing is acted on until the person
// does. Resume makes a record live (never over a live one of the same id: an earlier copy of a live record
// can only be kept); Hide hides a card and keeps its bytes in Ambra's storage (Remove keeps them too).

import 'dart:convert';
import 'dart:io' show Platform;

import 'package:ambra_secret_store/ambra_secret_store.dart';
import 'package:flutter/material.dart';

import '../data/channel_move_service.dart';
import '../data/placed_orders.dart';
import '../data/secret_import/secret_start.dart';
import '../data/secret_import/value_rule.dart';
import '../data/trade_slots.dart';
import '../data/wallet_repository.dart';
import '../data/xchain_swap_service.dart';
import '../theme/theme.dart';
import '../widgets/widgets.dart';

/// One kept value, as the import wrote it.
class FoundRecord {
  FoundRecord(this.name, this.store, this.id, this.from, this.value);
  final String name, store, from, value;
  final String? id;

  /// Records that can hold refund or claim material: the person is told before Dismiss.
  bool get holdsFunds => StoreNames.tradeLists.containsKey(store) || store == StoreNames.crossChain || store == StoreNames.channelMoves || store == StoreNames.placedOrders || store.startsWith('ambra.xchain.reverse');
}

/// A record's title in words: its kind and a short form of its id; never a storage name.
String recordTitle(String store, String id) {
  const kinds = {
    'ambra.subasset.buys': 'An asset purchase',
    'ambra.subasset.sells': 'An asset sale',
    'ambra.xrswaps': 'A bitcoin swap',
    'ambra.bridges': 'A Lightning transfer',
    'ambra.ln.takes': 'A Lightning swap',
    'ambra.subswaps': 'A swap',
    'ambra.dex.placed': 'A resting order',
    'ambra.dex.receipts': 'A trade receipt',
    'ambra.ln.channelMoves': 'A channel move',
    'ambra.xchain.active': 'A cross-chain swap',
    'ambra.xchain.reverse.active': 'An earlier reverse swap',
    'ambra.xchain.reverse.orphaned': 'An earlier reverse swap',
  };
  final short = id.length <= 10 ? id : '${id.substring(0, 10)}…';
  return '${kinds[store] ?? 'A record'} · $short';
}

/// The cards: found-again records grouped by store and id, without those dismissed.
Future<Map<(String, String), List<FoundRecord>>> foundCards() async {
  final names = await SecretStore.names();
  final dismissed = {for (final x in jsonDecode(await SecretStore.read(_dismissed) ?? '[]') as List) '$x'};
  final out = <(String, String), List<FoundRecord>>{};
  for (final n in names.where((n) => n.startsWith(ImportNames.foundPrefix) && n != _dismissed && !dismissed.contains(n))) {
    final m = jsonDecode((await SecretStore.read(n))!) as Map;
    final r = FoundRecord(n, '${m['store']}', m['id'] as String?, '${m['from']}', '${m['value']}');
    (out[(r.store, r.id ?? n)] ??= []).add(r);
  }
  return out;
}

bool _recordStore(String store) => StoreNames.tradeLists.containsKey(store) || StoreNames.unseenRecordStores.contains(store);

/// Records that are live in Ambra and of which an earlier copy is kept (a version kept beside): one card
/// each, which says so and offers no Resume for the copy.
Future<Map<(String, String), List<FoundRecord>>> liveWithCopies() async {
  final names = await SecretStore.names();
  final dismissed = {for (final x in jsonDecode(await SecretStore.read(_dismissed) ?? '[]') as List) '$x'};
  final out = <(String, String), List<FoundRecord>>{};
  for (final n in names.where((n) => n.startsWith(ImportNames.keptPrefix) && !n.startsWith(ImportNames.keptPhrasePrefix) && !dismissed.contains(n))) {
    try {
      final m = jsonDecode((await SecretStore.read(n))!) as Map;
      final store = '${m['store']}', id = m['id'];
      if (id == null || !_recordStore(store)) continue;
      if (!await _isLive(store, '$id')) continue;
      (out[(store, '$id')] ??= []).add(FoundRecord(n, store, '$id', '${m['from']}', '${m['value']}'));
    } catch (_) {}
  }
  return out;
}

/// Whether part of the earlier storage stays unread in the store (it is tried again at every start).
Future<bool> partNotRead() async => (await SecretStore.names()).contains(ImportNames.unread);

/// The line shown while part of the earlier storage does not read, with a way to try again.
class PartNotReadLine extends StatefulWidget {
  const PartNotReadLine({super.key, this.top = 0});
  final double top;
  @override
  State<PartNotReadLine> createState() => _PartNotReadLineState();
}

class _PartNotReadLineState extends State<PartNotReadLine> {
  bool _show = false;

  @override
  void initState() {
    super.initState();
    if (!Platform.isAndroid) return;
    partNotRead().then((v) {
      if (mounted) setState(() => _show = v);
    }, onError: (_) {});
  }

  @override
  Widget build(BuildContext context) {
    if (!_show) return const SizedBox.shrink();
    return Padding(
      padding: EdgeInsets.only(top: widget.top),
      child: AmbraCard(
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const Text(
            'Part of Ambra\'s earlier storage on this phone could not be read. It stays on this phone, and Ambra '
            'tries again each time it opens.',
            style: AmbraText.body,
          ),
          const SizedBox(height: 10),
          SecondaryButton(label: 'Try again now', onPressed: () => WalletRepository.instance.restart()),
        ]),
      ),
    );
  }
}

const _dismissed = 'found.dismissed';

/// Whether a record of [store] with [id] is live now.
Future<bool> _isLive(String store, String id) async {
  if (StoreNames.tradeLists.containsKey(store)) {
    final read = await TradeListStore(listKey: store, legacyKey: StoreNames.tradeLists[store]!).readAll();
    return read.entries.any((e) => '${e['id']}' == id);
  }
  if (store == StoreNames.placedOrders) return (await PlacedOrders.list()).any((p) => p.key == id);
  if (store == StoreNames.channelMoves) return (await ChannelMoveStore.list()).any((c) => c.id == id);
  if (store == StoreNames.crossChain) return await XchainStore.load() != null; // one slot
  return false;
}

/// Makes a found-again record live in its store. Refused when a live record of that id is there.
Future<String> resumeFound(FoundRecord r) async {
  final rec = (jsonDecode(r.value) as Map).cast<String, dynamic>();
  if (await _isLive(r.store, r.id ?? '')) return 'A live record of this trade is already in Ambra; this copy stays kept.';
  if (StoreNames.tradeLists.containsKey(r.store)) {
    await TradeListStore(listKey: r.store, legacyKey: StoreNames.tradeLists[r.store]!).upsert(rec);
  } else if (r.store == StoreNames.placedOrders) {
    await PlacedOrders.put(PlacedCovenant.fromJson(rec));
  } else if (r.store == StoreNames.channelMoves) {
    await ChannelMoveStore.put(ChannelMove.fromJson(rec));
  } else if (r.store == StoreNames.crossChain) {
    await XchainStore.save(XchainSwapRecord.fromJson(rec));
  } else {
    return 'This record is kept on this phone; Ambra has nothing to resume for it.';
  }
  await _dismiss(r.name);
  return 'Resumed: Ambra drives it from its next start.';
}

Future<void> _dismiss(String name) async {
  final list = [for (final x in jsonDecode(await SecretStore.read(_dismissed) ?? '[]') as List) '$x', name];
  await SecretStore.write(_dismissed, jsonEncode(list));
}

class FoundAgainScreen extends StatefulWidget {
  const FoundAgainScreen({super.key});
  @override
  State<FoundAgainScreen> createState() => _FoundAgainScreenState();
}

class _FoundAgainScreenState extends State<FoundAgainScreen> {
  Map<(String, String), List<FoundRecord>>? _cards;
  Map<(String, String), List<FoundRecord>> _live = const {};
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final c = await foundCards();
      final l = await liveWithCopies();
      if (mounted) {
        setState(() {
          _cards = c;
          _live = l;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = 'What Ambra found on this phone cannot be read right now.');
    }
  }

  Future<void> _resume(FoundRecord r) async {
    final msg = await resumeFound(r);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(ambraSnack(msg));
    await _load();
  }

  Future<void> _dismissCard(List<FoundRecord> versions) async {
    final warn = versions.first.holdsFunds;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Hide this record?'),
        content: Text(warn
            ? 'This record may hold what is needed to claim or refund coins. It is hidden, not deleted: it stays '
                'in Ambra\'s storage on this phone, through Remove too, until the app\'s data is cleared.'
            : 'It is hidden, not deleted: it stays in Ambra\'s storage on this phone, through Remove too, until '
                'the app\'s data is cleared.'),
        actions: [
          TextButton(onPressed: () => Navigator.of(c).pop(false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.of(c).pop(true), child: const Text('Hide')),
        ],
      ),
    );
    if (ok != true) return;
    for (final v in versions) {
      await _dismiss(v.name);
    }
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final cards = _cards;
    return Scaffold(
      appBar: AppBar(title: const Text('Found on this phone')),
      body: AmbraBackground(
        child: ListView(padding: const EdgeInsets.all(16), children: [
          const Text(
              'Ambra found these in its earlier storage and has not resumed them. Resume one to have Ambra drive it, '
              'or hide it.',
              style: AmbraText.muted),
          const SizedBox(height: 16),
          if (_error != null) Text(_error!, style: const TextStyle(color: AmbraColors.red)),
          const PartNotReadLine(),
          if (cards != null && cards.isEmpty && _live.isEmpty) const Text('Nothing is waiting here.', style: AmbraText.muted),
          for (final e in _live.entries)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: AmbraCard(
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Text(recordTitle(e.key.$1, e.key.$2), style: AmbraText.body),
                  const SizedBox(height: 8),
                  Text(
                    e.value.length == 1
                        ? 'Ambra drives this trade. An earlier copy of it is kept on this phone.'
                        : 'Ambra drives this trade. ${e.value.length} earlier copies of it are kept on this phone.',
                    style: AmbraText.sub,
                  ),
                  const SizedBox(height: 8),
                  GhostButton(label: 'Hide', onPressed: () => _dismissCard(e.value)),
                ]),
              ),
            ),
          for (final e in (cards ?? const {}).entries)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: AmbraCard(
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Text(recordTitle(e.key.$1, e.key.$2), style: AmbraText.body),
                  for (final (i, v) in e.value.indexed) ...[
                    const SizedBox(height: 8),
                    Text(_copy(v, i, e.value.length), style: AmbraText.sub),
                    const SizedBox(height: 6),
                    SecondaryButton(label: e.value.length > 1 ? 'Resume this copy' : 'Resume', onPressed: () => _resume(v)),
                  ],
                  const SizedBox(height: 8),
                  GhostButton(label: 'Hide', onPressed: () => _dismissCard(e.value)),
                ]),
              ),
            ),
        ]),
      ),
    );
  }

  /// A version, in words: which copy it is, and whether it reads.
  String _copy(FoundRecord v, int i, int n) {
    final which = n == 1 ? 'A copy from Ambra\'s earlier storage' : 'Copy ${i + 1} of $n from Ambra\'s earlier storage';
    try {
      jsonDecode(v.value);
      return which;
    } catch (_) {
      return '$which; it cannot be read, so it cannot be resumed';
    }
  }
}
