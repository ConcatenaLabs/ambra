// value_rule.dart: which of the values found in the earlier storage become live.
//
// The import from the storage plugin's files (design: "Ambra for Android: where the recovery phrase and the
// records are kept", §1.6 and §5.7) reads three sources for each store: the encrypted entries (E, the
// plugin's EncryptedSharedPreferences), the entries under readable names (R, the plugin's older cipher), and
// the six trade lists' plain files (M). It is pure: no storage, no plugin, no Flutter, so every state the
// released app can leave behind can be run through it in a test.
//
// ONE RULE: the import makes live exactly what the released app's own next start would have made live,
// from the same files, by the released code's own read order, for the kind of start that phone has. Never more, never less. Everything else
// is kept: FOUND AGAIN where that start would have shown nothing, KEPT BESIDE where it is another version of
// something live. Nothing is dropped. The one exception is two different phrases: nothing opens until the
// person picks.
//
// The released start's order (tag v0.17.28: main.dart:49-53; screens/shell.dart:128-160): the node settings
// are loaded with readable-name reads (R as it stands); then the wallet is loaded with an ESP-mode call,
// which moves every readable-name entry into E over the value there; every read after that sees no
// readable name. So the phrase, the app lock, the leaf values and the site keys are R's where R has one,
// else E's; the reference currency, placed orders, channel moves, the cross-chain record, the older reverse
// records and the receipts read nothing; each trade list adopts its plain file, when that is a list with
// entries (data/trade_slots.dart:226-257), and a legacy single record is not adopted (its key was moved).
//
// A phone whose encrypted part has entries that do not open (its master key lost or invalidated) has no
// healthy start: every start of the released app is a fallback session (flutter_secure_storage 9.2.4,
// FlutterSecureStorage.java:172-176: the encrypted part fails to open, the session uses the readable names
// for every store and moves nothing). That start reads every store as R holds it: the reference currency,
// placed orders, channel moves, the cross-chain and reverse records and the receipts included; and each
// trade list first adopts its legacy single record from R, then takes R's list when R holds anything, else
// the plain file.

import 'dart:convert';

import 'phrase_check.dart';

/// Where a value was found.
enum Source { encrypted, readable, plainFile }

/// The store names the released app (tag v0.17.28) wrote, each declared once.
abstract final class StoreNames {
  static const phrase = 'ambra.mnemonic';
  static const lock = 'ambra.lock.enabled';
  static const leafOperator = 'ambra.leaves.operator';
  static const leafPassword = 'ambra.leaves.node_password';
  static const sitesPrefix = 'ambra.sites.';
  static const nodeOrigin = 'ambra.node.origin';
  static const nodeToken = 'ambra.node.token';
  static const nodeUser = 'ambra.node.user';
  static const nodePass = 'ambra.node.pass';
  static const refCurrency = 'ambra.refccy';
  static const placedOrders = 'ambra.dex.placed';
  static const receipts = 'ambra.dex.receipts';
  static const channelMoves = 'ambra.ln.channelMoves';
  static const crossChain = 'ambra.xchain.active';
  static const reverseActive = 'ambra.xchain.reverse.active';
  static const reverseOrphaned = 'ambra.xchain.reverse.orphaned';

  /// The six trade lists, each with the single record an earlier version kept.
  static const tradeLists = <String, String>{
    'ambra.subasset.buys': 'ambra.subasset.buy.active',
    'ambra.subasset.sells': 'ambra.subasset.sell.active',
    'ambra.xrswaps': 'ambra.xrswap.active',
    'ambra.bridges': 'ambra.bridge.active',
    'ambra.ln.takes': 'ambra.ln.active',
    'ambra.subswaps': 'ambra.subswap.active',
  };

  static const nodeGroup = [nodeOrigin, nodeToken, nodeUser, nodePass];

  /// Single values read by an ESP-mode store after the move: R's where R has one, else E's.
  static const afterMoveValues = [lock, leafOperator, leafPassword];

  /// Stores read after the move with no plain file to adopt: the released start shows none of them.
  static const unseenRecordStores = [placedOrders, channelMoves, receipts, crossChain, reverseActive, reverseOrphaned];
}

/// An entry the import could not read: kept, encrypted, with the name it was stored under.
class UnreadEntry {
  const UnreadEntry(this.storedName, this.raw, {required this.mayBePhrase, required this.reason});
  final String storedName;
  final String raw;
  final bool mayBePhrase;
  final String reason;
}

/// What the import read: E and R decrypted (name to value), M by list name, and what did not read.
class ImportSources {
  ImportSources({Map<String, String>? e, Map<String, String>? r, Map<String, String>? m, List<UnreadEntry>? unread, this.espOpens = true})
      : e = e ?? {},
        r = r ?? {},
        m = m ?? {},
        unread = unread ?? [];
  final Map<String, String> e;
  final Map<String, String> r;
  final Map<String, String> m;
  final List<UnreadEntry> unread;

  /// Whether the encrypted part opens: false when it has entries and does not (the released app's starts
  /// are then fallback sessions).
  final bool espOpens;
}

/// One record or value kept but not live, under a name of its own.
class Kept {
  const Kept({required this.store, required this.name, required this.value, required this.from, this.id});

  /// The store's name (a list's name for a record of it).
  final String store;

  /// The name it is kept under in the new store.
  final String name;

  /// The record's JSON, or the value as it was.
  final String value;
  final Source from;
  final String? id;
  @override
  String toString() => 'Kept($store, $id, $from)';
}

/// A phrase offered to the person when two different ones were found.
class PhraseChoice {
  const PhraseChoice(this.phrase, this.from, {required this.usedLast});
  final String phrase;
  final Source from;

  /// The released app would have opened this one (the readable entry is moved over the encrypted one).
  final bool usedLast;
}

/// What the person is told after the import.
enum Notice { pickAPhrase, nodeSettingsKept, foundOnThisPhone, partNotRead }

/// The import's result: the values the new store holds as live, the records found again, the versions and
/// values kept beside, the unread entries, the phrases to pick from, and the notices.
class ImportResult {
  final Map<String, String> current = {};
  final List<Kept> foundAgain = [];
  final List<Kept> keptBeside = [];
  final List<UnreadEntry> unread = [];
  final List<PhraseChoice> phraseChoices = [];
  final Set<Notice> notices = {};
  int _next = 1;

  /// The wallet marker is set when a phrase is brought in as live.
  bool get phraseCurrent => current.containsKey(StoreNames.phrase);

  /// Something unread may be a phrase (the start then counts it as a kept phrase).
  bool get unreadMayBePhrase => unread.any((u) => u.mayBePhrase);

  /// Every phrase the result holds: live, to be picked, or kept beside.
  List<String> get phrases => [
        if (current[StoreNames.phrase] != null) current[StoreNames.phrase]!,
        for (final c in phraseChoices) c.phrase,
        for (final k in keptBeside)
          if (k.store == StoreNames.phrase) k.value,
      ];

  /// The ids live in a record store (what occupies its slots).
  Set<String> liveIds(String store) => {for (final rec in liveRecords(store)) recordId(store, rec)};

  /// The records live in a record store.
  List<Map<String, dynamic>> liveRecords(String store) {
    final raw = current[store];
    return raw == null ? const [] : decodeRecords(raw);
  }

  /// The found-again records, one card per (store, id): every version of that record in it.
  Map<(String, String), List<Kept>> cards() {
    final out = <(String, String), List<Kept>>{};
    for (final k in foundAgain) {
      (out[(k.store, k.id ?? '')] ??= []).add(k);
    }
    return out;
  }
}

/// The records a stored value holds: a JSON list of objects, or one object. Non-objects are ignored here.
List<Map<String, dynamic>> decodeRecords(String raw) {
  try {
    final d = jsonDecode(raw);
    if (d is List) return [for (final x in d) if (x is Map) x.cast<String, dynamic>()];
    if (d is Map) return [d.cast<String, dynamic>()];
  } catch (_) {}
  return const [];
}

bool _decodes(String raw) {
  try {
    final d = jsonDecode(raw);
    return d is List || d is Map;
  } catch (_) {
    return false;
  }
}

/// A plain file the released trade store would adopt: a JSON list with at least one entry
/// (trade_slots.dart:_entryCount > 0).
bool _adoptable(String? raw) {
  if (raw == null || raw.isEmpty) return false;
  try {
    final d = jsonDecode(raw);
    return d is List && d.isNotEmpty;
  } catch (_) {
    return false;
  }
}

/// A record's identity in its store.
String recordId(String store, Map<String, dynamic> r) {
  if (store == StoreNames.placedOrders) return '${r['covTxid'] ?? ''}:${r['covVout'] ?? ''}';
  if (store == StoreNames.crossChain || store == StoreNames.reverseActive || store == StoreNames.reverseOrphaned) {
    return '${r['hashHex'] ?? r['id'] ?? ''}';
  }
  return '${r['id'] ?? ''}';
}

String _canon(Map<String, dynamic> r) => jsonEncode(r);

/// Apply the rule to everything the import read.
ImportResult applyValueRule(ImportSources s) {
  final out = ImportResult();
  final known = <String>{};

  // Before the move: the node settings, as R holds them.
  for (final n in StoreNames.nodeGroup) {
    if (s.r[n] != null) out.current[n] = s.r[n]!;
    if (s.e[n] != null && s.e[n] != s.r[n]) _beside(out, 'node', n, s.e[n]!, Source.encrypted);
  }
  if (StoreNames.nodeGroup.any((n) => s.e[n] != null && s.e[n] != s.r[n])) out.notices.add(Notice.nodeSettingsKept);
  known.addAll(StoreNames.nodeGroup);

  // The move: R's value over E's, for the stores read after it through ESP.
  _phrase(s, out);
  for (final n in StoreNames.afterMoveValues) {
    _afterMove(s, out, n);
  }
  for (final n in {...s.e.keys, ...s.r.keys}.where((n) => n.startsWith(StoreNames.sitesPrefix))) {
    _afterMove(s, out, n);
    known.add(n);
  }
  known.addAll([StoreNames.phrase, ...StoreNames.afterMoveValues]);

  // The reference currency. A healthy start reads it after the move: nothing (the default currency), both
  // copies kept. A fallback start reads R's.
  final fallback = !s.espOpens;
  if (fallback && s.r[StoreNames.refCurrency] != null) out.current[StoreNames.refCurrency] = s.r[StoreNames.refCurrency]!;
  for (final (src, map) in [(Source.readable, s.r), (Source.encrypted, s.e)]) {
    final v = map[StoreNames.refCurrency];
    if (v != null && out.current[StoreNames.refCurrency] != v) _beside(out, StoreNames.refCurrency, StoreNames.refCurrency, v, src);
  }
  known.add(StoreNames.refCurrency);

  // The six trade lists: what the start's read of each takes is live; every other copy kept.
  for (final e in StoreNames.tradeLists.entries) {
    fallback ? _tradeListFallback(s, out, e.key, e.value) : _tradeList(s, out, e.key, e.value);
    known.addAll([e.key, e.value]);
  }

  // The other record stores. A healthy start reads them after the move: nothing live, every record found
  // again. A fallback start reads each as R holds it: live when it decodes.
  for (final name in StoreNames.unseenRecordStores) {
    final r = s.r[name];
    final live = <String, Map<String, dynamic>>{};
    if (fallback && r != null && _decodes(r)) {
      out.current[name] = r;
      for (final x in decodeRecords(r)) {
        live[recordId(name, x)] = x;
      }
    }
    _sortOthers(out, name, live, [
      if (r != null && !(fallback && _decodes(r))) (r, Source.readable),
      if (s.e[name] != null) (s.e[name]!, Source.encrypted),
    ]);
    known.add(name);
  }

  // A name the rule does not know is kept beside as it is, from each source.
  for (final (src, map) in [(Source.encrypted, s.e), (Source.readable, s.r)]) {
    for (final n in map.keys.where((n) => !known.contains(n))) {
      _beside(out, n, n, map[n]!, src);
    }
  }
  for (final n in s.m.keys.where((n) => !StoreNames.tradeLists.containsKey(n))) {
    _beside(out, n, n, s.m[n]!, Source.plainFile);
  }

  out.unread.addAll(s.unread);
  if (out.unread.isNotEmpty) out.notices.add(Notice.partNotRead);
  if (out.foundAgain.isNotEmpty) out.notices.add(Notice.foundOnThisPhone);
  return out;
}

/// Each value kept beside gets a name of its own: `kept.<n>.<name>`, numbered across the whole result.
void _beside(ImportResult out, String store, String name, String value, Source from, {String? id}) {
  final dup = out.keptBeside.any((k) => k.store == store && k.value == value && k.id == id);
  if (!dup) out.keptBeside.add(Kept(store: store, name: 'kept.${out._next++}.$name', value: value, from: from, id: id));
}

/// Each record found again gets a name of its own: `found.<n>.<store>`.
void _found(ImportResult out, String store, Map<String, dynamic> rec, Source from) {
  final v = _canon(rec);
  final dup = out.foundAgain.any((k) => k.store == store && k.value == v);
  if (!dup) out.foundAgain.add(Kept(store: store, name: 'found.${out._next++}.$store', value: v, from: from, id: recordId(store, rec)));
}

/// The phrase. A value is a phrase only when it is a valid one; anything else under that name is unread.
/// R's moves over E's at the released start; two different valid phrases wait for the person's pick.
void _phrase(ImportSources s, ImportResult out) {
  final valid = <(String, Source)>[];
  for (final (src, map) in [(Source.readable, s.r), (Source.encrypted, s.e)]) {
    final v = map[StoreNames.phrase];
    if (v == null || v.isEmpty) continue;
    if (isValidPhrase(v)) {
      valid.add((v.trim(), src));
    } else {
      out.unread.add(UnreadEntry(StoreNames.phrase, v, mayBePhrase: true, reason: 'not a valid recovery phrase'));
    }
  }
  final distinct = {for (final (p, _) in valid) p};
  if (distinct.length == 1) {
    out.current[StoreNames.phrase] = distinct.single;
  } else if (distinct.length > 1) {
    for (final (p, src) in valid) {
      out.phraseChoices.add(PhraseChoice(p, src, usedLast: src == Source.readable));
    }
    out.notices.add(Notice.pickAPhrase);
  }
}

/// A value of an ESP-mode store read after the move: R's where R has one, else E's; the other kept beside.
void _afterMove(ImportSources s, ImportResult out, String name) {
  final e = s.e[name], r = s.r[name];
  final live = r ?? e;
  if (live == null) return;
  out.current[name] = live;
  if (r != null && e != null && e != r) _beside(out, name, name, e, Source.encrypted);
}

/// The records of [raws] not live: found again when no live record has their id, kept beside when one does
/// and differs, nothing when identical. A value that does not decode is kept beside whole.
void _sortOthers(ImportResult out, String store, Map<String, Map<String, dynamic>> live, List<(String, Source)> raws) {
  for (final (raw, from) in raws) {
    if (!_decodes(raw)) {
      _beside(out, store, store, raw, from);
      continue;
    }
    for (final rec in decodeRecords(raw)) {
      final id = recordId(store, rec);
      final l = live[id];
      if (l == null) {
        _found(out, store, rec, from);
      } else if (_canon(l) != _canon(rec)) {
        _beside(out, store, store, _canon(rec), from, id: id);
      }
    }
  }
}

/// A trade list at a fallback start (R/trade_slots.dart:259-331): the legacy single record in R is adopted
/// first, prepended when its id is not in the list; the list is R's when R holds anything, else the plain
/// file when that is a list with entries. A list in R that does not decode is not adopted by the released
/// code either (it reports it as damaged): nothing live, everything kept.
void _tradeListFallback(ImportSources s, ImportResult out, String list, String legacy) {
  final r = s.r[list], m = s.m[list];
  final rHolds = r != null && r.isNotEmpty;
  final base = rHolds ? r : (_adoptable(m) ? m : null);
  final baseOk = base == null || _isList(base);
  Map<String, dynamic>? leg;
  final lr = s.r[legacy];
  if (lr != null && lr.isNotEmpty) {
    try {
      final d = jsonDecode(lr);
      if (d is Map) leg = d.cast<String, dynamic>();
    } catch (_) {}
  }
  final liveRaw = <String>[];
  if (baseOk) {
    final arr = base == null ? <dynamic>[] : jsonDecode(base) as List<dynamic>;
    if (leg != null && !arr.any((x) => x is Map && '${x['id'] ?? ''}' == '${leg!['id'] ?? ''}')) arr.insert(0, leg);
    if (arr.isNotEmpty) {
      final v = (leg != null && arr.first == leg) ? jsonEncode(arr) : base!;
      out.current[list] = v;
      liveRaw.add(v);
    }
  }
  final live = {for (final x in liveRaw.isEmpty ? const <Map<String, dynamic>>[] : decodeRecords(liveRaw.single)) recordId(list, x): x};
  _sortOthers(out, list, live, [
    if (m != null && m.isNotEmpty && !(baseOk && base == m)) (m, Source.plainFile),
    if (r != null && r.isNotEmpty && !(baseOk && base == r)) (r, Source.readable),
    if (s.e[list] != null) (s.e[list]!, Source.encrypted),
    if (lr != null && lr.isNotEmpty) (lr, Source.readable),
    if (s.e[legacy] != null) (s.e[legacy]!, Source.encrypted),
  ]);
}

bool _isList(String raw) {
  try {
    return jsonDecode(raw) is List;
  } catch (_) {
    return false;
  }
}

/// A trade list: the released start adopts its plain file when that is a list with entries; those records
/// are live and resume. Every other copy (R, E, a legacy single record, a plain file that does not decode)
/// is kept beside a live record of its id, or found again.
void _tradeList(ImportSources s, ImportResult out, String list, String legacy) {
  final m = s.m[list];
  final adopted = _adoptable(m);
  if (adopted) out.current[list] = m!;
  final live = {for (final x in adopted ? decodeRecords(m!) : const <Map<String, dynamic>>[]) recordId(list, x): x};
  _sortOthers(out, list, live, [
    if (m != null && !adopted && m.isNotEmpty) (m, Source.plainFile),
    if (s.r[list] != null) (s.r[list]!, Source.readable),
    if (s.e[list] != null) (s.e[list]!, Source.encrypted),
    if (s.r[legacy] != null) (s.r[legacy]!, Source.readable),
    if (s.e[legacy] != null) (s.e[legacy]!, Source.encrypted),
  ]);
}
