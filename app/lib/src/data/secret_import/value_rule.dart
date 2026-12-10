// value_rule.dart: which of the values found in the released storage plugin's files become current.
//
// The one import from the plugin's files (design: "Ambra for Android: where the recovery phrase and the
// records are kept", §5.6) reads three sources for each store: the encrypted entries (E, the plugin's
// EncryptedSharedPreferences), the entries under readable names (R, the plugin's older cipher), and the
// six trade lists' plain files (M). This file decides, store by store, what becomes current, what is
// found again, what is kept beside, and what the person is told. It is pure: no storage, no plugin, no
// Flutter, so every sequence the released app can leave behind can be run through it in a test.
//
// One principle decides every row. R is the later write wherever it exists, because the plugin writes
// a readable name only after its last move into E. A value held only in E, or only in a plain file, may
// be one the released app deleted (a delete in its plain mode removes only the readable name), so it is
// never made live by that alone. A record kept but not live is FOUND AGAIN when no live record has its
// id (never in a slot, never in flight, never acted on until the person does) or KEPT BESIDE when a live
// record has its id and differs (it can only be dismissed). Identical copies are one.

import 'dart:convert';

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
  static const leafGroup = [leafOperator, leafPassword];

  /// The kept-beside name of a readable-name phrase found beside the encrypted one.
  static const phraseReadable = 'ambra.mnemonic.readable';
}

/// An entry the import could not read: kept, encrypted, under the name it was stored under.
class UnreadEntry {
  const UnreadEntry(this.storedName, this.raw, {required this.mayBePhrase, required this.reason});
  final String storedName;
  final String raw;
  final bool mayBePhrase;
  final String reason;
}

/// What the import read: E and R decrypted (name to value), M by list name, and what did not read.
class ImportSources {
  ImportSources({Map<String, String>? e, Map<String, String>? r, Map<String, String>? m, List<UnreadEntry>? unread})
      : e = e ?? {},
        r = r ?? {},
        m = m ?? {},
        unread = unread ?? [];
  final Map<String, String> e;
  final Map<String, String> r;
  final Map<String, String> m;
  final List<UnreadEntry> unread;
}

/// One record or value kept but not current.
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

/// What the person is told after the import.
enum Notice { secondPhrase, nodeSettingsKept, earlierReceipts, foundOnThisPhone, partNotRead }

/// The import's result: the values the new store holds as current, the records found again, the
/// versions and values kept beside, the unread entries, and the notices.
class ImportResult {
  final Map<String, String> current = {};
  final List<Kept> foundAgain = [];
  final List<Kept> keptBeside = [];
  final List<UnreadEntry> unread = [];
  final Set<Notice> notices = {};
  int _next = 1;

  /// The wallet marker is set when a phrase is brought in as current.
  bool get phraseCurrent => current.containsKey(StoreNames.phrase);

  /// Something unread may be a phrase (the start then counts it as a kept phrase).
  bool get unreadMayBePhrase => unread.any((u) => u.mayBePhrase);

  /// Every phrase the result holds, current or kept beside.
  List<String> get phrases => [
        if (current[StoreNames.phrase] != null) current[StoreNames.phrase]!,
        for (final k in keptBeside)
          if (k.store == StoreNames.phrase) k.value,
      ];

  /// The ids live in a list store (what occupies its slots).
  Set<String> liveIds(String store) => {
        for (final rec in liveRecords(store)) recordId(store, rec),
      };

  /// The records live in a list store (or the one live record of a single-record store).
  List<Map<String, dynamic>> liveRecords(String store) {
    final out = <Map<String, dynamic>>[];
    final raw = current[store];
    if (raw != null) out.addAll(decodeRecords(raw));
    final legacy = StoreNames.tradeLists[store];
    if (legacy != null && current[legacy] != null) out.addAll(decodeRecords(current[legacy]!));
    return out;
  }
}

/// The records a stored value holds: a JSON list of objects, or one object. Non-objects are ignored
/// here (they stay in the value verbatim).
List<Map<String, dynamic>> decodeRecords(String raw) {
  try {
    final d = jsonDecode(raw);
    if (d is List) return [for (final x in d) if (x is Map) x.cast<String, dynamic>()];
    if (d is Map) return [d.cast<String, dynamic>()];
  } catch (_) {}
  return const [];
}

/// Whether a stored value decodes as records at all (an undecodable value is kept whole).
bool _decodes(String raw) {
  try {
    final d = jsonDecode(raw);
    return d is List || d is Map;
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

  // The three stores the released app opened in encrypted mode: the phrase, the leaf wallet, the sites.
  _phrase(s, out);
  _lock(s, out);
  _group(s, out, StoreNames.leafGroup, store: 'leaf');
  for (final name in {...s.e.keys, ...s.r.keys}.where((n) => n.startsWith(StoreNames.sitesPrefix))) {
    _encryptedFirst(s, out, name);
    known.add(name);
  }
  known.addAll([StoreNames.phrase, StoreNames.lock, ...StoreNames.leafGroup]);

  // The eight stores it opened in its plain mode.
  _node(s, out);
  _refCurrency(s, out);
  for (final e in StoreNames.tradeLists.entries) {
    _tradeList(s, out, e.key, e.value);
    known.addAll([e.key, e.value]);
  }
  for (final name in [StoreNames.placedOrders, StoreNames.channelMoves, StoreNames.receipts]) {
    _readableList(s, out, name);
  }
  for (final name in [StoreNames.crossChain, StoreNames.reverseActive, StoreNames.reverseOrphaned]) {
    _readableRecord(s, out, name);
  }
  known.addAll([
    ...StoreNames.nodeGroup,
    StoreNames.refCurrency,
    StoreNames.placedOrders,
    StoreNames.channelMoves,
    StoreNames.receipts,
    StoreNames.crossChain,
    StoreNames.reverseActive,
    StoreNames.reverseOrphaned,
  ]);

  // A name the table does not know is kept beside as it is, from each source.
  for (final (src, map) in [(Source.encrypted, s.e), (Source.readable, s.r)]) {
    for (final n in map.keys.where((n) => !known.contains(n))) {
      _beside(out, n, '$n.${src.name}', map[n]!, src);
    }
  }
  for (final n in s.m.keys.where((n) => !StoreNames.tradeLists.containsKey(n))) {
    _beside(out, n, '$n.${Source.plainFile.name}', s.m[n]!, Source.plainFile);
  }

  out.unread.addAll(s.unread);
  if (s.unread.isNotEmpty) out.notices.add(Notice.partNotRead);
  if (out.foundAgain.isNotEmpty) out.notices.add(Notice.foundOnThisPhone);
  return out;
}

/// Each value kept beside gets a name of its own: [name] when it is free, else `<name>.<n>`, numbered
/// across the whole result, so a second never overwrites a first.
void _beside(ImportResult out, String store, String name, String value, Source from, {String? id}) {
  final dup = out.keptBeside.any((k) => k.store == store && k.value == value && k.id == id);
  if (dup) return;
  final taken = out.keptBeside.any((k) => k.name == name) || id != null;
  out.keptBeside.add(Kept(store: store, name: taken ? '$name.${out._next++}' : name, value: value, from: from, id: id));
}

/// Each record found again gets a name of its own: `<store>.found.<n>`.
void _found(ImportResult out, String store, Map<String, dynamic> rec, Source from) {
  final v = _canon(rec);
  final id = recordId(store, rec);
  final dup = out.foundAgain.any((k) => k.store == store && k.value == v);
  if (!dup) out.foundAgain.add(Kept(store: store, name: '$store.found.${out._next++}', value: v, from: from, id: id));
}

/// The phrase: E's when E has one that reads; R's otherwise. R's, when it differs, is kept beside under
/// its own name: the app never chooses between two phrases by itself.
void _phrase(ImportSources s, ImportResult out) {
  final e = s.e[StoreNames.phrase], r = s.r[StoreNames.phrase];
  if (e != null && e.isNotEmpty) {
    out.current[StoreNames.phrase] = e;
    if (r != null && r.isNotEmpty && r != e) {
      _beside(out, StoreNames.phrase, StoreNames.phraseReadable, r, Source.readable);
      out.notices.add(Notice.secondPhrase);
    }
  } else if (r != null && r.isNotEmpty) {
    out.current[StoreNames.phrase] = r;
  }
}

/// The app lock: on when either copy says on.
void _lock(ImportSources s, ImportResult out) {
  final e = s.e[StoreNames.lock], r = s.r[StoreNames.lock];
  if (e == null && r == null) return;
  out.current[StoreNames.lock] = (e == '1' || r == '1') ? '1' : '0';
}

/// A value of an encrypted-mode store: E's, else R's; R's kept beside when it differs.
void _encryptedFirst(ImportSources s, ImportResult out, String name) {
  final e = s.e[name], r = s.r[name];
  if (e != null) {
    out.current[name] = e;
    if (r != null && r != e) _beside(out, name, '$name.readable', r, Source.readable);
  } else if (r != null) {
    out.current[name] = r;
  }
}

/// A group of an encrypted-mode store, taken whole: E's when E holds any of it, else R's; the other
/// group kept beside when it differs.
void _group(ImportSources s, ImportResult out, List<String> names, {required String store}) {
  final eHas = names.any(s.e.containsKey), rHas = names.any(s.r.containsKey);
  if (!eHas && !rHas) return;
  final take = eHas ? s.e : s.r, other = eHas ? s.r : s.e;
  for (final n in names) {
    if (take[n] != null) out.current[n] = take[n]!;
  }
  final differs = names.any((n) => other.containsKey(n) && other[n] != take[n]);
  if (eHas && rHas && differs) {
    for (final n in names) {
      if (other[n] != null) _beside(out, store, '$n.readable', other[n]!, Source.readable);
    }
  }
}

/// Node settings, one group of four. The released app writes the origin, then the token, the user and
/// the password one by one, and deletes them one by one (R/node_config.dart:60-85), so a kill between
/// leaves a group whose credentials were not written with its origin, and nothing on the phone tells
/// which. Credentials are therefore never taken by inference: R's origin is current only when R holds no
/// credential; any other group (R's with a credential, R's credentials without an origin, E's) is kept
/// beside, the default node is used, and the person is told, with Use them again.
void _node(ImportSources s, ImportResult out) {
  const names = StoreNames.nodeGroup;
  const creds = [StoreNames.nodeToken, StoreNames.nodeUser, StoreNames.nodePass];
  final rHas = names.any(s.r.containsKey), eHas = names.any(s.e.containsKey);
  final rCreds = creds.any(s.r.containsKey);
  if (rHas && !rCreds) out.current[StoreNames.nodeOrigin] = s.r[StoreNames.nodeOrigin]!;
  var kept = false;
  if (rCreds) {
    for (final n in names) {
      if (s.r[n] != null) _beside(out, 'node', '$n.readable', s.r[n]!, Source.readable);
    }
    kept = true;
  }
  final sameAsCurrent = rHas && !rCreds && names.every((n) => s.e[n] == s.r[n]);
  if (eHas && !sameAsCurrent) {
    for (final n in names) {
      if (s.e[n] != null) _beside(out, 'node', '$n.encrypted', s.e[n]!, Source.encrypted);
    }
    kept = kept || !rHas || creds.any(s.e.containsKey);
  }
  if (kept) out.notices.add(Notice.nodeSettingsKept);
}

/// The reference currency: R's; when absent, E's (the released app never deletes it).
void _refCurrency(ImportSources s, ImportResult out) {
  final e = s.e[StoreNames.refCurrency], r = s.r[StoreNames.refCurrency];
  if (r != null) {
    out.current[StoreNames.refCurrency] = r;
    if (e != null && e != r) _beside(out, StoreNames.refCurrency, '${StoreNames.refCurrency}.encrypted', e, Source.encrypted);
  } else if (e != null) {
    out.current[StoreNames.refCurrency] = e;
  }
}

/// The records of [raws] not live: found again when no live record has their id, kept beside when one
/// does and differs, nothing when identical. A value that does not decode is kept beside whole.
void _sortOthers(ImportResult out, String store, Map<String, Map<String, dynamic>> live, List<(String, Source)> raws) {
  for (final (raw, from) in raws) {
    if (!_decodes(raw)) {
      _beside(out, store, '$store.${from.name}', raw, from);
      continue;
    }
    for (final rec in decodeRecords(raw)) {
      final id = recordId(store, rec);
      final l = live[id];
      if (l == null) {
        _found(out, store, rec, from);
      } else if (_canon(l) != _canon(rec)) {
        _beside(out, store, '$store.beside', _canon(rec), from, id: id);
      }
    }
  }
}

Map<String, Map<String, dynamic>> _byId(String store, Iterable<Map<String, dynamic>> recs) =>
    {for (final r in recs) recordId(store, r): r};

/// A trade list: a record is live only when R's list and the plain file hold it alike. The released app
/// writes R and then the plain file (R/trade_slots.dart:198-202) and deletes them in the same order
/// (:205-208); R's write is an `apply()`, which a kill can lose after the plain file's write has landed.
/// So where the two disagree, or one is missing, nothing on the phone says which is later, and either
/// may hold a record the person removed (after a kill between the two deletes, E can even agree with the
/// plain file). Every other record of R, E, the plain file and a legacy single record (whose adoption,
/// :314-331, ends with a delete that a kill can stop) is found again, or kept beside a live record of
/// its id; nothing of it resumes until the person picks.
void _tradeList(ImportSources s, ImportResult out, String list, String legacy) {
  final r = s.r[list], m = s.m[list], e = s.e[list];
  final inM = m == null ? const <String>{} : {for (final x in decodeRecords(m)) _canon(x)};
  final agreed = r == null ? const <Map<String, dynamic>>[] : [for (final x in decodeRecords(r)) if (inM.contains(_canon(x))) x];
  if (agreed.isNotEmpty) out.current[list] = jsonEncode(agreed);
  _sortOthers(out, list, _byId(list, agreed), [
    if (r != null) (r, Source.readable),
    if (m != null) (m, Source.plainFile),
    if (s.r[legacy] != null) (s.r[legacy]!, Source.readable),
    if (e != null) (e, Source.encrypted),
    if (s.e[legacy] != null) (s.e[legacy]!, Source.encrypted),
  ]);
}

/// A list kept only under one name (placed orders, channel moves, receipts): R's list is live; E's
/// records are found again or kept beside.
void _readableList(ImportSources s, ImportResult out, String name) {
  final r = s.r[name], e = s.e[name];
  if (r != null) out.current[name] = r;
  final live = _byId(name, r == null ? const [] : decodeRecords(r));
  if (e != null) {
    final before = out.foundAgain.length;
    _sortOthers(out, name, live, [(e, Source.encrypted)]);
    if (name == StoreNames.receipts && out.foundAgain.length > before) out.notices.add(Notice.earlierReceipts);
  }
}

/// A single record (the cross-chain swap, the older reverse records): R's is live; E's is kept beside
/// when it has R's id, found again otherwise. A found-again record never sits in the slot.
void _readableRecord(ImportSources s, ImportResult out, String name) => _readableList(s, out, name);
