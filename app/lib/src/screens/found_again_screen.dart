// found_again_screen.dart: what the import brought over from the earlier storage but did not make live
// (design §5.8). One card per record, every version of it on the card; nothing is acted on until the person
// does. Resume makes a record live (never over a live one of the same id: an earlier copy of a live record
// can only be kept); Hide hides a card and keeps its bytes in Ambra's storage (Remove keeps them too).
// Earlier copies of a setting or a record list kept beside the one Ambra uses (ambra#300) are listed here
// too, by kind only. The screen is reachable in default mode: no title or sentence here says a word of
// DefaultWords.forbidden.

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

/// Each record list's kind in words, one record and the list (default mode's words: never a storage name).
const recordKinds = <String, (String, String)>{
  'ambra.subasset.buys': ('An asset purchase', 'asset purchases'),
  'ambra.subasset.sells': ('An asset sale', 'asset sales'),
  'ambra.xrswaps': ('A bitcoin swap', 'bitcoin swaps'),
  'ambra.bridges': ('A purchase paid in BTC', 'purchases paid in BTC'),
  'ambra.ln.takes': ('An instant swap', 'instant swaps'),
  'ambra.subswaps': ('A swap', 'swaps'),
  'ambra.dex.placed': ('A resting order', 'resting orders'),
  'ambra.dex.receipts': ('A trade receipt', 'trade receipts'),
  'ambra.ln.channelMoves': ('A move into instant payments', 'moves into instant payments'),
  'ambra.xchain.active': ('A cross-chain swap', 'cross-chain swaps'),
  'ambra.xchain.reverse.active': ('An earlier reverse swap', 'reverse swaps'),
  'ambra.xchain.reverse.orphaned': ('An earlier reverse swap', 'reverse swaps'),
};

/// A record's title in words: its kind and a short form of its id; never a storage name.
String recordTitle(String store, String id) {
  final short = id.length <= 10 ? id : '${id.substring(0, 10)}…';
  return '${recordKinds[store]?.$1 ?? 'A record'} · $short';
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

/// One copy of a setting or a record list kept beside the one Ambra uses: the earlier storage's fallback copy
/// of a value it held twice, which the import did not let replace the encrypted one (ambra#300; the app lock:
/// the copy that does not say on). Listed by its kind, never by its value (a site key or a password is a
/// secret).
class EarlierEntry {
  const EarlierEntry(this.name, this.store);

  /// The name it is kept under (`kept.<n>.<name>`), and the setting's or the record list's own name.
  final String name, store;
}

/// An earlier entry in words: its kind; never a storage name or a value.
String earlierEntryTitle(String store) {
  final list = recordKinds[store];
  if (list != null) return 'An earlier copy of your ${list.$2}';
  if (store.startsWith(StoreNames.sitesPrefix)) return 'Earlier site pairings';
  return switch (store) {
    StoreNames.lock => 'An earlier app lock setting',
    StoreNames.leafOperator => 'An earlier wallet connection setting',
    StoreNames.leafPassword => 'An earlier connection password',
    StoreNames.nodeOrigin => 'An earlier server address',
    StoreNames.nodeToken => 'An earlier server access token',
    StoreNames.nodeUser => 'An earlier server user name',
    StoreNames.nodePass => 'An earlier server password',
    StoreNames.refCurrency => 'An earlier choice of currency',
    _ => 'An earlier setting',
  };
}

/// Every earlier entry the import kept ([Kept.earlier]), not hidden. A kept value that does not read is left
/// out here and stays in the store.
Future<List<EarlierEntry>> earlierEntries() async {
  final names = await SecretStore.names();
  final dismissed = {for (final x in jsonDecode(await SecretStore.read(_dismissed) ?? '[]') as List) '$x'};
  final out = <EarlierEntry>[];
  for (final n in names.where((n) => n.startsWith(ImportNames.keptPrefix) && !n.startsWith(ImportNames.keptPhrasePrefix) && !dismissed.contains(n))) {
    try {
      final m = jsonDecode((await SecretStore.read(n))!) as Map;
      if (m['earlier'] != true) continue;
      out.add(EarlierEntry(n, '${m['store']}'));
    } catch (_) {}
  }
  return out;
}

/// Told each time Found on this phone closes: what it lists may have changed (a Hide, a Resume), so every line
/// that counts it counts again.
final foundOnThisPhoneClosed = ValueNotifier<int>(0);

/// Opens Found on this phone. Every way to it goes through here, so no count outlives what it counted.
Future<void> openFoundOnThisPhone(BuildContext context) async {
  await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const FoundAgainScreen()));
  foundOnThisPhoneClosed.value++;
}

/// The line shown while an earlier copy of a setting or a record list is kept on this phone (ambra#300), with
/// the way to it.
class EarlierEntriesLine extends StatefulWidget {
  const EarlierEntriesLine({super.key, this.top = 0});
  final double top;

  /// Whether this phone keeps Ambra's own store (Android only). A test sets its own.
  static bool Function() ownStore = () => Platform.isAndroid;

  @override
  State<EarlierEntriesLine> createState() => _EarlierEntriesLineState();
}

class _EarlierEntriesLineState extends State<EarlierEntriesLine> {
  int _count = 0;

  @override
  void initState() {
    super.initState();
    if (!EarlierEntriesLine.ownStore()) return;
    _load();
    foundOnThisPhoneClosed.addListener(_load);
  }

  @override
  void dispose() {
    foundOnThisPhoneClosed.removeListener(_load);
    super.dispose();
  }

  void _load() {
    earlierEntries().then((l) {
      if (mounted) setState(() => _count = l.length);
    }, onError: (_) {});
  }

  @override
  Widget build(BuildContext context) {
    if (_count == 0) return const SizedBox.shrink();
    return Padding(
      padding: EdgeInsets.only(top: widget.top),
      child: AmbraCard(
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(
            _count == 1
                ? 'Ambra found an earlier copy of a setting or a record on this phone, beside the one it uses. The '
                    'copy is kept aside, unchanged, and not used.'
                : 'Ambra found $_count earlier copies of settings or records on this phone, beside the ones it uses. '
                    'They are kept aside, unchanged, and not used.',
            style: AmbraText.body,
          ),
          const SizedBox(height: 10),
          SecondaryButton(label: 'Review', onPressed: () => openFoundOnThisPhone(context)),
        ]),
      ),
    );
  }
}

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
  List<EarlierEntry> _earlier = const [];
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
      final e = await earlierEntries();
      if (mounted) {
        setState(() {
          _cards = c;
          _live = l;
          _earlier = e;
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

  Future<void> _dismissCard(List<FoundRecord> versions) => _hide([for (final v in versions) v.name], warn: versions.first.holdsFunds);

  /// Hides the kept values [names] after the person confirms; their bytes stay in the store.
  Future<void> _hide(List<String> names, {required bool warn}) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Hide this record?'),
        content: Text(warn
            ? 'This record may hold what is needed to collect or refund coins. It is hidden, not deleted: it stays '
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
    for (final n in names) {
      await _dismiss(n);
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
          if (cards != null && cards.isEmpty && _live.isEmpty && _earlier.isEmpty) const Text('Nothing is waiting here.', style: AmbraText.muted),
          for (final x in _earlier)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: AmbraCard(
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Text(earlierEntryTitle(x.store), style: AmbraText.body),
                  const SizedBox(height: 8),
                  const Text(
                    'Found in Ambra\'s earlier storage beside the one Ambra uses. It is kept aside, unchanged, and not used.',
                    style: AmbraText.sub,
                  ),
                  const SizedBox(height: 8),
                  GhostButton(label: 'Hide', onPressed: () => _hide([x.name], warn: false)),
                ]),
              ),
            ),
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
