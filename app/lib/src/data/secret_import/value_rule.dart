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
// something live. Nothing is dropped. Two exceptions:
// - two different phrases: nothing opens until the person picks;
// - a value held twice (ambra#300): where the encrypted part opens and both of the plugin's stores hold a
//   copy of a setting or a record list that reads, and the two differ, the encrypted copy is live: the import
//   reads it wherever the released start reads that name, before the move or after it, as if the move had
//   never reached the fallback copy. The fallback copy is kept beside under a name of its own
//   (kept.<n>.<name>), and the person is told an earlier entry was found (Notice.earlierEntryKept). That is
//   every setting (the node settings, the app lock, the leaf values, the site keys, the reference currency)
//   and every record list (the six trade lists, each with its earlier single record, and the other six record
//   stores). The node settings go as one group, so a credential never goes to an origin it was not written
//   with. The app lock is on where either copy says on. Where only one store holds a copy, the released
//   start's reads stand.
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

  /// Written by the import where a node setting is there and could not be read: the app connects to no node
  /// until the person chooses one.
  static const nodeUnread = 'ambra.node.unread';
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

  /// Every setting and every record list, a trade list's earlier single record included: where both of the
  /// plugin's stores hold a copy that reads and the two differ, the encrypted copy is live and the fallback
  /// copy never replaces it (ambra#300). Not the phrase: two different phrases wait for the person's pick.
  static bool encryptedFirst(String name) =>
      nodeGroup.contains(name) ||
      afterMoveValues.contains(name) ||
      name.startsWith(sitesPrefix) ||
      name == refCurrency ||
      recordStoreForKey(name) != null;

  /// The plugin's readable-name prefix (`FlutterSecureStorage.java:30`).
  static const readablePrefix = 'VGhpcyBpcyB0aGUgcHJlZml4IGZvciBhIHNlY3VyZSBzdG9yYWdlCg_';

  /// Stores read after the move with no plain file to adopt: the released start shows none of them.
  static const unseenRecordStores = [placedOrders, channelMoves, receipts, crossChain, reverseActive, reverseOrphaned];

  /// Every record store key in the app's storage.
  static const recordStoreKeys = <String>{
    'ambra.subasset.buys',
    'ambra.subasset.sells',
    'ambra.xrswaps',
    'ambra.bridges',
    'ambra.ln.takes',
    'ambra.subswaps',
    placedOrders,
    channelMoves,
    receipts,
    crossChain,
    reverseActive,
    reverseOrphaned,
  };

  /// Maps a record store key or legacy single-slot trade key to its owning record store key.
  static String? recordStoreForKey(String key) {
    if (recordStoreKeys.contains(key)) return key;
    for (final e in tradeLists.entries) {
      if (e.value == key) return e.key;
    }
    return null;
  }

  /// Maps a stored plugin entry name (prefixed readable name or plain key) to its owning record store key.
  static String? recordStoreForStoredName(String stored) {
    final plain = stored.startsWith(readablePrefix) ? stored.substring(readablePrefix.length) : stored;
    return recordStoreForKey(plain);
  }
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
  ImportSources({
    Map<String, String>? e,
    Map<String, String>? r,
    Map<String, String>? m,
    List<UnreadEntry>? unread,
    this.espOpens = true,
    Set<String>? rNotMoved,
    Set<String>? rUnread,
  })  : e = e ?? {},
        r = r ?? {},
        m = m ?? {},
        unread = unread ?? [],
        rNotMoved = rNotMoved ?? {},
        rUnread = rUnread ?? {};
  final Map<String, String> e;
  final Map<String, String> r;
  final Map<String, String> m;
  final List<UnreadEntry> unread;

  /// Whether the encrypted part opens: false when it has entries and does not (the released app's starts
  /// are then fallback sessions).
  final bool espOpens;

  /// Readable-name entries the released start's move would NOT reach: it stops at the first entry whose
  /// decode throws (F:219-236), and every entry after that stays under its readable name. Plain names.
  final Set<String> rNotMoved;

  /// Readable-name entries that are there and could not be read, by plain name. Nothing older and no default
  /// is ever made live over one of these.
  final Set<String> rUnread;
}

/// One record or value kept but not live, under a name of its own.
class Kept {
  const Kept({required this.store, required this.name, required this.value, required this.from, this.id, this.earlier = false});

  /// The store's name (a list's name for a record of it).
  final String store;

  /// The name it is kept under in the new store.
  final String name;

  /// The record's JSON, or the value as it was.
  final String value;
  final Source from;
  final String? id;

  /// An earlier entry (ambra#300): the copy of a setting or a record list held twice that is not live, kept
  /// whole. The fallback store's copy; for the app lock, the copy that does not say on.
  final bool earlier;
  @override
  String toString() => 'Kept($store, $id, $from${earlier ? ', earlier' : ''})';
}

/// A phrase offered to the person when two different ones were found.
class PhraseChoice {
  const PhraseChoice(this.phrase, this.from, {required this.usedLast});
  final String phrase;
  final Source from;

  /// The released app would have opened this one (the readable entry is moved over the encrypted one).
  final bool usedLast;
}

/// What the person is told after the import. [earlierEntryKept]: a setting or a record list had a different
/// copy in the fallback store; the one Ambra uses is the encrypted one, the other is kept beside (ambra#300).
enum Notice { pickAPhrase, nodeSettingsKept, foundOnThisPhone, partNotRead, earlierEntryKept }

/// The import's result: the values the new store holds as live, the records found again, the versions and
/// values kept beside, the unread entries, the phrases to pick from, and the notices.
class ImportResult {
  final Map<String, String> current = {};
  final List<Kept> foundAgain = [];
  final List<Kept> keptBeside = [];
  final List<UnreadEntry> unread = [];
  final List<PhraseChoice> phraseChoices = [];
  final Set<Notice> notices = {};

  /// Record stores whose readable entry would have been read by the released start and failed decryption
  /// (with no plain-file rescue): never read as empty.
  final Set<String> unreadStores = {};
  int _next = 1;

  /// The wallet marker is set when a phrase is brought in as live.
  bool get phraseCurrent => current.containsKey(StoreNames.phrase);

  /// Something unread may be a phrase (the start then counts it as a kept phrase).
  bool get unreadMayBePhrase => unread.any((u) => u.mayBePhrase);

  /// The settings and record lists held twice, whose other copy is kept beside the live one (ambra#300), by
  /// name (a trade list's earlier single record by its list's): what the person is told was found. Names
  /// only, never a value.
  Set<String> get earlierEntries => {for (final k in keptBeside) if (k.earlier) k.store};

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

/// The records a stored value holds: a JSON list of objects, or one object. Non-object elements inside a
/// JSON list are skipped; a value that does not decode as a JSON list or object throws [FormatException].
List<Map<String, dynamic>> decodeRecords(String raw) {
  final d = jsonDecode(raw);
  if (d is List) return [for (final x in d) if (x is Map) x.cast<String, dynamic>()];
  if (d is Map) return [d.cast<String, dynamic>()];
  throw const FormatException('not a JSON record or list');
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

/// The phrase kept beside under a name the kept phrases are listed by (`kept.phrase.<n>`).
const _keptPhrase = 'kept.phrase.';

/// Apply the rule to everything the import read.
///
/// The released start's reads, as one view: the node settings read R before the move; the stores read in
/// encrypted mode see E with the moved entries over it (a fallback session: R); the stores read in plain
/// mode see the entries the move did not reach (a fallback session: every readable entry). Three stated
/// departures where an entry is there and could not be read: the phrase does not open (every copy is kept),
/// the app lock stays on, and the node settings make no node live (the app connects to none until the
/// person chooses). Nothing older and no default is made live over an entry that could not be read. And one
/// where both copies read (ambra#300): a setting or a record list held twice takes its encrypted copy, read
/// wherever the released start reads that name; the fallback copy is kept beside as an earlier entry, with
/// [Notice.earlierEntryKept] (the app lock: on where either copy says on; two phrases: the pick).
ImportResult applyValueRule(ImportSources s) {
  final out = ImportResult();
  final known = <String>{};
  final fallback = !s.espOpens;
  // ambra#300: the settings and record lists held twice. Every read below sees the encrypted copy of each,
  // whether the released start's move would have reached the fallback copy or not.
  final twice = {for (final n in s.e.keys) if (StoreNames.encryptedFirst(n) && _heldTwice(s, n)) n};
  final visibleR = fallback ? {...s.r} : {for (final x in s.r.entries) if (s.rNotMoved.contains(x.key)) x.key: x.value};
  final espView = fallback ? {...s.r} : {...s.e, for (final x in s.r.entries) if (!s.rNotMoved.contains(x.key)) x.key: x.value};
  for (final n in twice) {
    visibleR[n] = espView[n] = s.e[n]!;
  }
  bool unreadR(String n) => s.rUnread.contains(n);

  // Before the move: the node settings, as R holds them. One of them there and unreadable: none live. One of
  // them held twice: the encrypted group, whole, so a credential never goes to an origin it was not written
  // with; each fallback copy that differs is kept beside, the copy held twice as an earlier entry.
  final nodeUnread = StoreNames.nodeGroup.any(unreadR);
  final nodeRead = StoreNames.nodeGroup.any(twice.contains) ? s.e : s.r;
  for (final n in StoreNames.nodeGroup) {
    final live = nodeUnread ? null : nodeRead[n];
    if (live != null) out.current[n] = live;
    for (final (v, src) in [(s.r[n], Source.readable), (s.e[n], Source.encrypted)]) {
      if (v != null && v != live) _beside(out, n, n, v, src, earlier: src == Source.readable && twice.contains(n));
    }
  }
  if (nodeUnread) out.current[StoreNames.nodeUnread] = '1';
  if (nodeUnread || StoreNames.nodeGroup.any((n) => s.e[n] != null && s.e[n] != s.r[n])) out.notices.add(Notice.nodeSettingsKept);
  known.addAll(StoreNames.nodeGroup);

  // The encrypted-mode stores after the move.
  _phrase(s, out, espView);
  for (final n in [...StoreNames.afterMoveValues, ...{...s.e.keys, ...s.r.keys, ...s.rUnread}.where((n) => n.startsWith(StoreNames.sitesPrefix))]) {
    _single(s, out, n, espView, held: twice.contains(n));
    known.add(n);
  }
  known.addAll([StoreNames.phrase, ...StoreNames.afterMoveValues]);

  // The reference currency: a plain read of what the move did not reach (held twice: the encrypted copy).
  final rc = visibleR[StoreNames.refCurrency];
  if (rc != null) out.current[StoreNames.refCurrency] = rc;
  for (final (src, map) in [(Source.readable, s.r), (Source.encrypted, s.e)]) {
    final v = map[StoreNames.refCurrency];
    if (v != null && rc != v) {
      _beside(out, StoreNames.refCurrency, StoreNames.refCurrency, v, src, earlier: src == Source.readable && twice.contains(StoreNames.refCurrency));
    }
  }
  known.add(StoreNames.refCurrency);

  // The six trade lists: what the start's read of each takes is live; every other copy kept.
  for (final e in StoreNames.tradeLists.entries) {
    _tradeList(s, out, e.key, e.value, visibleR, twice);
    known.addAll([e.key, e.value]);
  }

  // The other record stores: plain reads of what the move did not reach (held twice: the encrypted copy),
  // live when they decode; the fallback copy of one held twice kept whole as an earlier entry; every other
  // record found again or kept beside.
  for (final name in StoreNames.unseenRecordStores) {
    if (s.rUnread.contains(name) && (fallback || s.rNotMoved.contains(name))) {
      out.unreadStores.add(name);
    }
    final r = visibleR[name];
    final live = <String, Map<String, dynamic>>{};
    if (r != null && _decodes(r)) {
      out.current[name] = r;
      for (final x in decodeRecords(r)) {
        live[recordId(name, x)] = x;
      }
    }
    if (twice.contains(name)) _beside(out, name, name, s.r[name]!, Source.readable, earlier: true);
    _sortOthers(out, name, live, [
      if (s.r[name] != null && !(r != null && _decodes(r) && r == s.r[name])) (s.r[name]!, Source.readable),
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
  for (final st in out.unreadStores) {
    if (!out.unread.any((u) => StoreNames.recordStoreForStoredName(u.storedName) == st)) {
      out.unread.add(UnreadEntry('${StoreNames.readablePrefix}$st', '', mayBePhrase: false, reason: 'could not be read'));
    }
  }
  if (out.unread.isNotEmpty) out.notices.add(Notice.partNotRead);
  if (out.foundAgain.isNotEmpty) out.notices.add(Notice.foundOnThisPhone);
  if (out.keptBeside.any((k) => k.earlier)) out.notices.add(Notice.earlierEntryKept);
  return out;
}

/// Both of the plugin's stores hold a copy of [name] that reads, and the two differ (ambra#300). A phone whose
/// encrypted part does not open holds nothing there that reads.
bool _heldTwice(ImportSources s, String name) => s.espOpens && s.e[name] != null && s.r[name] != null && s.e[name] != s.r[name];

/// Each value kept beside gets a name of its own: `kept.<n>.<name>` (a phrase: `kept.phrase.<n>`, where the
/// kept phrases are listed), numbered across the whole result. [earlier]: an earlier entry ([Kept.earlier]);
/// each is kept before any other copy of its store, so a copy already kept never hides one.
void _beside(ImportResult out, String store, String name, String value, Source from, {String? id, bool earlier = false}) {
  final dup = out.keptBeside.any((k) => k.store == store && k.value == value && k.id == id);
  if (dup) return;
  final n = out._next++;
  out.keptBeside.add(Kept(
    store: store,
    name: store == StoreNames.phrase ? '$_keptPhrase$n' : 'kept.$n.$name',
    value: value,
    from: from,
    id: id,
    earlier: earlier,
  ));
}

/// Each record found again gets a name of its own: `found.<n>.<store>`.
void _found(ImportResult out, String store, Map<String, dynamic> rec, Source from) {
  final v = _canon(rec);
  final dup = out.foundAgain.any((k) => k.store == store && k.value == v);
  if (!dup) out.foundAgain.add(Kept(store: store, name: 'found.${out._next++}.$store', value: v, from: from, id: recordId(store, rec)));
}

/// The phrase. A value is a phrase only when it is a valid one; anything else under that name is unread.
/// What the released start opens is [espView]'s; a different valid copy beside it waits for the person's
/// pick, the one the released start opens marked used last. A copy that is there and could not be read:
/// nothing opens, and every valid copy is kept (Use a phrase kept on this phone).
void _phrase(ImportSources s, ImportResult out, Map<String, String> espView) {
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
  if (s.rUnread.contains(StoreNames.phrase)) {
    for (final (p, src) in valid) {
      _beside(out, StoreNames.phrase, StoreNames.phrase, p, src);
    }
    return;
  }
  final opened = espView[StoreNames.phrase]?.trim();
  final distinct = {for (final (p, _) in valid) p};
  if (distinct.length == 1) {
    final p = distinct.single;
    if (p == opened) {
      out.current[StoreNames.phrase] = p;
    } else {
      // The released start would open nothing (its copy stays where its reads do not look): kept.
      _beside(out, StoreNames.phrase, StoreNames.phrase, p, valid.first.$2);
    }
  } else if (distinct.length > 1) {
    for (final (p, src) in valid) {
      out.phraseChoices.add(PhraseChoice(p, src, usedLast: p == opened));
    }
    out.notices.add(Notice.pickAPhrase);
  }
}

/// A value of an encrypted-mode store: [espView]'s, every other copy that differs kept beside. When the
/// readable app-lock entry is there and could not be read, the lock stays on (design §1.6, §8.13).
///
/// [held]: both stores hold a copy and the two differ (ambra#300). [espView] then holds the encrypted one: the
/// released start's move would put the readable one over it (`checkAndMigrateToEncrypted` does not look at
/// what is there), and a readable entry of an encrypted-mode store is what an earlier version wrote in a start
/// where the encrypted part did not open. The copy not live is kept beside as an earlier entry. The app lock
/// is the one exception: where the two copies differ it is on, the copy that says off kept beside, as it stays
/// on where its readable entry cannot be read. Where the encrypted part holds nothing under [name],
/// [espView]'s value is the readable one where the move reaches it, as the released start makes it.
void _single(ImportSources s, ImportResult out, String name, Map<String, String> espView, {required bool held}) {
  final e = s.e[name], r = s.r[name];
  if (name == StoreNames.lock && s.rUnread.contains(name)) {
    out.current[name] = '1';
    for (final (v, src) in [(r, Source.readable), (e, Source.encrypted)]) {
      if (v != null) _beside(out, name, name, v, src);
    }
    return;
  }
  final live = name == StoreNames.lock && held && (e == '1' || r == '1') ? '1' : espView[name];
  if (live != null) out.current[name] = live;
  for (final (v, src) in [(r, Source.readable), (e, Source.encrypted)]) {
    if (v != null && v != live) _beside(out, name, name, v, src, earlier: held);
  }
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

/// A trade list as the released `readAll` reads it (R/trade_slots.dart:226-331), over [visibleR] (the
/// readable entries its plain reads see): the legacy single record adopted first, prepended unless its id is
/// listed; then the list in R when R holds anything, else the plain file when it holds entries (a list in R
/// that is there and could not be read is a read that throws: the released code then adopts the plain file
/// too). A list in R that does not decode is not adopted (reported damaged there): nothing live. Every other
/// copy is kept beside a live record of its id, or found again.
///
/// The list or its earlier single record held twice ([twice], ambra#300): [visibleR] holds the encrypted
/// copy, so that is what is read, the plain file not taken over it; the fallback copy is kept whole as an
/// earlier entry, and its records are sorted with the rest.
void _tradeList(ImportSources s, ImportResult out, String list, String legacy, Map<String, String> visibleR, Set<String> twice) {
  for (final n in [list, legacy]) {
    if (twice.contains(n)) _beside(out, list, n, s.r[n]!, Source.readable, earlier: true);
  }
  final r = visibleR[list], m = s.m[list];
  final rHolds = r != null && r.isNotEmpty;
  final rUnreadHere = s.rUnread.contains(list) && (!s.espOpens || s.rNotMoved.contains(list));
  final legUnreadHere = s.rUnread.contains(legacy) && (!s.espOpens || s.rNotMoved.contains(legacy));
  final base = rHolds ? r : (_adoptable(m) ? m : null);
  final baseOk = base == null ? !rUnreadHere : _isList(base);
  if ((rUnreadHere && !_adoptable(m)) || legUnreadHere) out.unreadStores.add(list);
  Map<String, dynamic>? leg;
  final lr = visibleR[legacy];
  if (lr != null && lr.isNotEmpty) {
    try {
      final d = jsonDecode(lr);
      if (d is Map) leg = d.cast<String, dynamic>();
    } catch (_) {}
  }
  String? liveRaw;
  if (baseOk) {
    final arr = base == null ? <dynamic>[] : jsonDecode(base) as List<dynamic>;
    if (leg != null && !arr.any((x) => x is Map && '${x['id'] ?? ''}' == '${leg!['id'] ?? ''}')) arr.insert(0, leg);
    if (arr.isNotEmpty) {
      liveRaw = (leg != null && arr.first == leg) ? jsonEncode(arr) : base!;
      out.current[list] = liveRaw;
    }
  }
  final live = {for (final x in liveRaw == null ? const <Map<String, dynamic>>[] : decodeRecords(liveRaw)) recordId(list, x): x};
  _sortOthers(out, list, live, [
    if (m != null && m.isNotEmpty && !(baseOk && base == m)) (m, Source.plainFile),
    if (s.r[list] != null && s.r[list]!.isNotEmpty && !(baseOk && base == s.r[list])) (s.r[list]!, Source.readable),
    if (s.e[list] != null) (s.e[list]!, Source.encrypted),
    if (s.r[legacy] != null && s.r[legacy]!.isNotEmpty) (s.r[legacy]!, Source.readable),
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
