// released_phone.dart: a model of what the released app (tag v0.17.28) leaves in the storage plugin's
// files, for the value rule's tests. Every operation below is one the released code performs, in the
// order it performs it; the places are given as R = `git show v0.17.28:app/lib/src/data/<file>` and
// F = flutter_secure_storage 9.2.4's `FlutterSecureStorage.java`.
//
// The plugin, as the model keeps it:
// - E: the encrypted (EncryptedSharedPreferences) entries; R: the readable-name entries; M: the six
//   trade lists' plain files.
// - Every call of a store opened in encrypted mode first MOVES every readable-name entry into E, over
//   any value there, and deletes the readable name (F:149-171, 219-236).
// - A store opened in the plain mode reads and writes R only; its delete removes only the readable name
//   (F:72-79, 111-136).
// - A session whose encrypted mode could not open writes an encrypted-mode store's values under readable
//   names and moves nothing (F:172-176). The flag that says so lives in the plugin's one storage object
//   (FlutterSecureStoragePlugin.java:34), so it holds for one engine's life: a fallback can be one session
//   (the encrypted part failed to open once), or every session (its master key lost or invalidated while
//   it has entries: the keysets never open again).
//
// The model spells every store name itself, as the released code does (THE NAME TABLE below), and does not
// borrow the rule's: a name the rule leaves out is then a difference the oracle sees.
//
// Beside the files, the model keeps what the app meant (the truth the tests judge the rule against):
// the ids each store deleted and has not written since, the person's last app-lock choice, whether the
// node settings were last reset.

import 'dart:convert';

import 'dart:collection';

import 'package:ambra/src/data/secret_import/value_rule.dart' show ImportSources, UnreadEntry;

import 'java_hash_map.dart';

/// The plugin's prefix of a readable name (F:30).
const _prefix = 'VGhpcyBpcyB0aGUgcHJlZml4IGZvciBhIHNlY3VyZSBzdG9yYWdlCg_';

/// A released read of a readable entry that does not decrypt throws (F:72-79).
class ReadFails implements Exception {}

/// The readable-name entries: a write or a delete of a name makes it decrypt again (the plugin writes it
/// anew under its cipher); [bad] are those that no longer decrypt.
class RMap extends MapBase<String, String> {
  final Map<String, String> _m = {};
  final Set<String> bad = {};
  @override
  String? operator [](Object? key) => _m[key];
  @override
  void operator []=(String key, String value) {
    bad.remove(key);
    _m[key] = value;
  }

  @override
  void clear() {
    bad.clear();
    _m.clear();
  }

  @override
  Iterable<String> get keys => _m.keys;
  @override
  String? remove(Object? key) {
    bad.remove(key);
    return _m.remove(key);
  }
}

/// THE NAME TABLE: the keys the released code (tag v0.17.28) writes, spelled out from its files.
abstract final class Released {
  static const phrase = 'ambra.mnemonic'; // R/wallet_repository.dart:20
  static const lock = 'ambra.lock.enabled'; // R/wallet_repository.dart:21
  static const leafOperator = 'ambra.leaves.operator'; // R/leaf_service.dart
  static const leafPassword = 'ambra.leaves.node_password'; // R/leaf_service.dart
  static const sitesPrefix = 'ambra.sites.'; // R/site_service.dart
  static const node = ['ambra.node.origin', 'ambra.node.token', 'ambra.node.user', 'ambra.node.pass']; // R/node_config.dart
  static const refCurrency = 'ambra.refccy'; // R/price_service.dart
  static const placedOrders = 'ambra.dex.placed'; // R/placed_orders.dart
  static const receipts = 'ambra.dex.receipts'; // R/trade_receipts.dart
  static const channelMoves = 'ambra.ln.channelMoves'; // R/channel_move_service.dart
  static const crossChain = 'ambra.xchain.active'; // R/xchain_swap_service.dart
  static const reverseActive = 'ambra.xchain.reverse.active'; // R/subswap_service.dart
  static const reverseOrphaned = 'ambra.xchain.reverse.orphaned'; // R/subswap_service.dart

  /// The six trade lists (R/trade_slots.dart and their services), each with its earlier single record.
  static const lists = <String, String>{
    'ambra.subasset.buys': 'ambra.subasset.buy.active',
    'ambra.subasset.sells': 'ambra.subasset.sell.active',
    'ambra.xrswaps': 'ambra.xrswap.active',
    'ambra.bridges': 'ambra.bridge.active',
    'ambra.ln.takes': 'ambra.ln.active',
    'ambra.subswaps': 'ambra.subswap.active',
  };

  /// The ESP-mode values read at the start, by the wallet, the leaf wallet and the sites.
  static const espSingles = [phrase, lock, leafOperator, leafPassword];

  /// The other record stores, each one list under one name.
  static const recordStores = [placedOrders, channelMoves, receipts, crossChain, reverseActive, reverseOrphaned];

  /// A record's identity in its store (the released stores' own keys).
  static String id(String store, Map r) {
    if (store == placedOrders) return '${r['covTxid'] ?? ''}:${r['covVout'] ?? ''}';
    if (store == crossChain || store == reverseActive || store == reverseOrphaned) return '${r['hashHex'] ?? r['id'] ?? ''}';
    return '${r['id'] ?? ''}';
  }
}

/// Two valid recovery phrases for the tests: the all-zero BIP-39 vectors of 12 and of 24 words.
const kPhraseA = 'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about';
const kPhraseB = 'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon art';

/// What the released app's own next start makes live, from the files as they are: the oracle the import is
/// judged against (R/main.dart:49-53; R/src/screens/shell.dart:128-160).
class ReleasedStart {
  ReleasedStart({required this.fallback});

  /// A fallback start: the phone's encrypted part has entries and does not open.
  final bool fallback;

  /// The reference currency it shows (none: the default).
  String? refCurrency;

  /// The other record stores' records as it reads them (exact JSON of each); empty at a healthy start.
  final Map<String, Set<String>> records = {};

  /// The node settings, read with readable-name reads before the wallet's first ESP call.
  final Map<String, String> node = {};

  /// The values ESP-mode stores read after that call moved every readable-name entry into E.
  final Map<String, String> espValues = {};

  /// Each trade list's records, as adopted from its plain file (exact JSON of each).
  final Map<String, Set<String>> lists = {};
}

/// The records a stored value holds, as the released stores decode it: a list of objects, or one object.
List<Map> _records(String raw) {
  try {
    final d = jsonDecode(raw);
    if (d is List) return [for (final x in d) if (x is Map) x];
    if (d is Map) return [d];
  } catch (_) {}
  return const [];
}

class ReleasedPhone {
  final Map<String, String> e = {};
  final RMap r = RMap();
  final Map<String, String> m = {};
  int _v = 0;

  /// The encrypted part has been opened (its keysets exist).
  bool espMade = false;

  /// Its master key is lost while it has keysets: every session from now on is a fallback.
  bool broken = false;

  bool _fb(bool fallback) => fallback || broken;

  /// A readable entry stops decrypting (a damaged file, a key that changed under it).
  void corruptR(String name) {
    if (r.containsKey(name)) {
      log.add('the readable entry of $name stops decrypting');
      r.bad.add(name);
    }
  }

  /// A released plain read: the value, or a throw when the entry does not decrypt.
  String? _rRead(String name) {
    if (r.bad.contains(name)) throw ReadFails();
    return r[name];
  }

  /// The order the released move walks the readable names in: a Java HashMap copy of the loaded file
  /// (java_hash_map.dart), with the encrypted part's entries and its two keysets beside them.
  List<String> _moveOrder() {
    final keys = [
      for (final n in r.keys) '$_prefix$n',
      for (final n in e.keys) 'ESP:$n',
      if (espMade) ...['__androidx_security_crypto_encrypted_prefs_key_keyset__', '__androidx_security_crypto_encrypted_prefs_value_keyset__'],
    ]..sort();
    return [for (final k in javaHashMapOrder(keys)) if (k.startsWith(_prefix)) k.substring(_prefix.length)];
  }

  /// The readable names the move reaches: those before the first that does not decrypt.
  List<String> _reached() {
    final out = <String>[];
    for (final n in _moveOrder()) {
      if (r.bad.contains(n)) break;
      out.add(n);
    }
    return out;
  }

  // ---- what the app meant -------------------------------------------------------------------------
  final Map<String, Set<String>> deleted = {};
  bool? lockChoice;
  bool nodeReset = false;
  final List<String> log = [];

  void _deleted(String store, String id) => (deleted[store] ??= {}).add(id);
  void _written(String store, String id) => deleted[store]?.remove(id);

  /// What the import's reader gets: on a broken phone the encrypted entries do not read (each kept, unread).
  ImportSources sources() {
    final readable = {for (final x in r.entries) if (!r.bad.contains(x.key)) x.key: x.value};
    final badUnread = [
      for (final n in r.bad) UnreadEntry('$_prefix$n', 'enc:${r[n]}', mayBePhrase: n == Released.phrase, reason: 'does not decrypt'),
    ];
    if (broken) {
      return ImportSources(r: readable, m: {...m}, espOpens: false, rUnread: {...r.bad}, unread: [
        for (final x in e.entries) UnreadEntry('enc:${x.key}', x.value, mayBePhrase: true, reason: 'the keysets do not open'),
        ...badUnread,
      ]);
    }
    final order = _moveOrder();
    final stop = order.indexWhere(r.bad.contains);
    return ImportSources(
      e: {...e},
      r: readable,
      m: {...m},
      unread: badUnread,
      rUnread: {...r.bad},
      rNotMoved: stop < 0 ? const {} : order.sublist(stop).toSet(),
    );
  }

  /// The master key lost (or invalidated): with keysets made, every later session is a fallback; before
  /// any, the next session makes a new key and keysets, and nothing changes.
  void loseMasterKey() {
    log.add('master key lost');
    if (espMade) broken = true;
  }

  /// The released app's next start, run on a copy of the files: what it would make live.
  ///
  /// [reading]: names every read of which, before the move or after it, plain or in encrypted mode, takes the
  /// value given (null: nothing), the move leaving them where they are. The oracle states the import's
  /// departure for a value held twice (ambra#300) with it, in the released start's own terms. Empty, this is
  /// the released start exactly.
  ReleasedStart nextStart({Map<String, String?> reading = const {}}) {
    final out = ReleasedStart(fallback: broken);
    // NodeConfig.load (R/src/data/node_config.dart:53-57): readable-name reads, before any ESP call.
    for (final n in Released.node) {
      final v = reading.containsKey(n) ? reading[n] : (r.bad.contains(n) ? null : r[n]);
      if (v != null) out.node[n] = v;
    }
    // WalletRepository.load (R/src/data/wallet_repository.dart:28-30): containsKey, an ESP call: the move,
    // which stops at the first readable entry that does not decrypt (F:219-236). A fallback session moves
    // nothing, and its encrypted-mode reads read R.
    final e2 = {...e};
    final r2 = <String, String>{...r};
    final bad = {...r.bad};
    if (!broken) {
      for (final n in _reached()) {
        if (!reading.containsKey(n)) e2[n] = r2.remove(n)!;
      }
    }
    for (final x in reading.entries) {
      bad.remove(x.key);
      for (final view in [e2, r2]) {
        final v = x.value;
        v == null ? view.remove(x.key) : view[x.key] = v;
      }
    }
    final espView = broken ? r2 : e2;
    for (final n in [...Released.espSingles, ...espView.keys.where((k) => k.startsWith(Released.sitesPrefix))]) {
      if (espView[n] != null && !(broken && bad.contains(n))) out.espValues[n] = espView[n]!;
    }
    // Plain reads (PriceService.load, the record stores, the trade lists) see what the move did not reach;
    // one that does not decrypt is a read that throws.
    String? plain(String n) => bad.contains(n) ? throw ReadFails() : r2[n];
    try {
      out.refCurrency = plain(Released.refCurrency);
    } on ReadFails {/* the default currency */}
    for (final n in Released.recordStores) {
      try {
        final raw = plain(n);
        if (raw == null) continue;
        final d = jsonDecode(raw);
        out.records[n] = {
          if (d is List) for (final x in d) if (x is Map) jsonEncode(x),
          if (d is Map) jsonEncode(d),
        };
      } catch (_) {}
    }
    // Each trade list as `readAll` reads it (R/trade_slots.dart:226-331): the legacy record adopted first
    // (a legacy read that throws is skipped), then R's list when R holds anything, else the plain file when
    // it holds entries (also when R's read throws: the mirror rescue).
    for (final e in Released.lists.entries) {
      final list = e.key;
      List<dynamic>? arr;
      String? rl;
      var rThrew = false;
      try {
        rl = plain(list);
      } on ReadFails {
        rThrew = true;
      }
      try {
        if (!rThrew && rl != null && rl.isNotEmpty) {
          final d = jsonDecode(rl);
          arr = d is List ? d : null; // a list that is not one: reported damaged, nothing taken
        } else {
          final mm = m[list];
          final d = mm == null || mm.isEmpty ? null : jsonDecode(mm);
          arr = d is List && d.isNotEmpty ? d : (rThrew ? null : []);
        }
      } catch (_) {
        arr = rThrew || (rl != null && rl.isNotEmpty) ? null : [];
      }
      if (arr == null) continue;
      String? lr;
      try {
        lr = plain(e.value);
      } on ReadFails {/* adoption deferred */}
      if (lr != null && lr.isNotEmpty) {
        try {
          final d = jsonDecode(lr);
          if (d is Map && !arr.any((x) => x is Map && '${x['id'] ?? ''}' == '${d['id'] ?? ''}')) arr.insert(0, d);
        } catch (_) {}
      }
      if (arr.isNotEmpty) out.lists[list] = {for (final x in arr) if (x is Map) jsonEncode(x)};
    }
    return out;
  }

  // ---- the plugin ---------------------------------------------------------------------------------
  /// Any call of a store opened in encrypted mode: the phrase read at every start
  /// (R/wallet_repository.dart:29), the leaf job's password read (R/leaf_service.dart:160), a site
  /// read, a cross-chain claim or refund reading the phrase (R/xchain_swap_service.dart:472,497).
  void encryptedCall() {
    if (broken) {
      log.add('encrypted call in a fallback session (moves nothing)');
      return;
    }
    log.add('encrypted call (moves)');
    for (final n in _reached()) {
      e[n] = r[n]!;
      r.remove(n);
    }
    espMade = true;
  }

  /// The move killed part-way (F:224-227: per entry, put into E, then remove from R): the first entry is
  /// in E and still in R; the rest are not moved.
  void encryptedCallKilled() {
    log.add('encrypted call killed during its move');
    if (broken) return;
    final reached = _reached();
    espMade = true;
    if (reached.isEmpty) return;
    // Per entry, put into E, then remove from R (F:224-227): killed between, the first is in both.
    e[reached.first] = r[reached.first]!;
  }

  // ---- six trade lists: R/trade_slots.dart TradeListStore -----------------------------------------
  String _rec(String id) => jsonEncode({'id': id, 'v': ++_v});

  /// `_readListRawMirrored` (:226-257): R when it holds anything; else the plain file, written back.
  List<dynamic> _readArr(String list) {
    String? s;
    var threw = false;
    try {
      s = _rRead(list);
    } on ReadFails {
      threw = true;
    }
    if (s != null && s.isNotEmpty) return jsonDecode(s) as List<dynamic>;
    final mm = m[list];
    if (mm == null || mm.isEmpty) {
      if (threw) throw ReadFails(); // no rescue: the read's error stands
      return [];
    }
    final arr = jsonDecode(mm) as List<dynamic>;
    if (arr.isEmpty) return [];
    r[list] = mm; // the write-back: the released app takes the plain file's records as live again,
    for (final x in arr) {
      if (x is Map) _written(list, '${x['id']}'); // a removed one included (design §8.5)
    }
    return arr;
  }

  /// `_writeList` (:198-202): R first (an `apply()`), then the plain file. [kill]: `between` = the
  /// process dies after R's write, before the plain file's; `rLost` = R's `apply()` never reached the
  /// disk, while the plain file's write did (a kill right after it).
  void _writeList(String list, List<dynamic> arr, {String? kill}) {
    // What the app writes into its list is what it means to be live, a record it had removed and read
    // back included (a lost delete, or the plain file adopted after a kill between the deletes: §8.5).
    for (final x in arr) {
      if (x is Map) _written(list, '${x['id']}');
    }
    final enc = jsonEncode(arr);
    if (kill != 'rLost') r[list] = enc;
    if (kill != 'between') m[list] = enc;
  }

  /// `_deleteList` (:205-208): R first, then the plain file; the same two kills.
  void _deleteList(String list, {String? kill}) {
    if (kill != 'rLost') r.remove(list);
    if (kill != 'between') m.remove(list);
  }

  /// `upsert` (:347-358). [kill]: see [_writeList].
  void upsert(String list, String id, {String? kill}) {
    log.add('upsert $list $id${kill == null ? '' : ' (kill: $kill)'}');
    final arr = _readArr(list);
    final rec = jsonDecode(_rec(id));
    final i = arr.indexWhere((x) => x is Map && x['id'] == id);
    if (i >= 0) {
      arr[i] = rec;
    } else {
      arr.add(rec);
    }
    _writeList(list, arr, kill: kill);
    _written(list, id);
  }

  /// `removeById` (:362-373): the key deleted from both targets once the list is empty. [kill]: see
  /// [_writeList] and [_deleteList].
  void removeById(String list, String id, {String? kill}) {
    log.add('remove $list $id${kill == null ? '' : ' (kill: $kill)'}');
    final arr = _readArr(list)..removeWhere((x) => x is Map && x['id'] == id);
    if (arr.isEmpty) {
      _deleteList(list, kill: kill);
    } else {
      _writeList(list, arr, kill: kill);
    }
    _deleted(list, id);
  }

  /// `readAll` (:259-310): adopts a legacy single record first (:314-331): (1) its id written into it
  /// when missing, (2) the list written (R, then the plain file), (3) the legacy key deleted. Then it
  /// reads the list. [killAfter]: `list` = the process dies after (2), before (3); `between` and `rLost`
  /// as in [_writeList], inside (2).
  void readAll(String list, {String? killAfter}) {
    log.add('readAll $list${killAfter == null ? '' : ' (kill: $killAfter)'}');
    final legacy = Released.lists[list]!;
    String? raw;
    try {
      raw = _rRead(legacy);
    } on ReadFails {/* adoption deferred to a later read */}
    if (raw != null && raw.isNotEmpty) {
      final rec = jsonDecode(raw) as Map<String, dynamic>;
      final arr = _readArr(list);
      if (!arr.any((x) => x is Map && x['id'] == rec['id'])) {
        arr.insert(0, rec);
        _writeList(list, arr, kill: killAfter == 'list' ? null : killAfter);
      }
      if (killAfter != null) return;
      r.remove(legacy);
    }
    _readArr(list);
  }

  /// An earlier release's single-slot store wrote its one record under the legacy key.
  void legacyWrite(String list, String id) {
    log.add('earlier version wrote $id under the legacy key of $list');
    r[Released.lists[list]!] = _rec(id);
    _written(list, id);
  }

  // ---- placed orders (R/placed_orders.dart:121-147) and channel moves
  // (R/channel_move_service.dart:134-172): one list under one name, read, changed, written whole ------
  String _placed(String id) => jsonEncode({'covTxid': id, 'covVout': 0, 'v': ++_v});
  String _move(String id) => jsonEncode({'id': id, 'v': ++_v});

  List<dynamic> _readPlain(String name) {
    final s = _rRead(name);
    if (s == null || s.isEmpty) return [];
    return jsonDecode(s) as List<dynamic>;
  }

  String _idIn(String name, Map x) => Released.id(name, x);

  /// `put`: newest first, replacing the same id.
  void put(String name, String id) {
    log.add('put $name $id');
    final rec = jsonDecode(name == Released.placedOrders ? _placed(id) : _move(id)) as Map;
    final items = _readPlain(name)..removeWhere((x) => x is Map && _idIn(name, x) == _idIn(name, rec));
    items.insert(0, rec);
    r[name] = jsonEncode(items);
    _written(name, _idIn(name, rec));
  }

  /// `remove`: writes the list back, even when it is empty.
  void removePlain(String name, String id) {
    log.add('remove $name $id');
    final items = _readPlain(name)
      ..removeWhere((x) => x is Map && _idIn(name, x) == (name == Released.placedOrders ? '$id:0' : id));
    r[name] = jsonEncode(items);
    _deleted(name, name == Released.placedOrders ? '$id:0' : id);
  }

  // ---- trade receipts (R/trade_receipts.dart:65-110) -----------------------------------------------
  void logReceipt(String id) {
    log.add('receipt $id');
    final items = _readPlain(Released.receipts);
    final i = items.indexWhere((x) => x is Map && x['id'] == id);
    final rec = {'id': id, 'status': 'step ${++_v}'};
    if (i >= 0) {
      items[i] = rec;
    } else {
      items.insert(0, rec);
    }
    r[Released.receipts] = jsonEncode(items.take(50).toList());
    _written(Released.receipts, id);
  }

  /// `clear`: deletes the readable name only.
  void clearReceipts() {
    log.add('clear receipts');
    for (final x in _readPlain(Released.receipts)) {
      if (x is Map) _deleted(Released.receipts, '${x['id']}');
    }
    // What the app meant: every receipt it had ever logged is gone, the ones only E still holds too.
    for (final x in _records(e[Released.receipts] ?? '[]')) {
      _deleted(Released.receipts, '${x['id']}');
    }
    r.remove(Released.receipts);
  }

  // ---- the cross-chain record (R/xchain_swap_service.dart:159-173) ---------------------------------
  void saveCrossChain(String hash) {
    log.add('cross-chain save $hash');
    r[Released.crossChain] = jsonEncode({'hashHex': hash, 'step': ++_v});
    _written(Released.crossChain, hash);
  }

  /// `clear` after Done (R/screens/xchain_swap_screen.dart:195-196): the readable name only.
  void clearCrossChain() {
    log.add('cross-chain clear');
    for (final x in [..._records(r[Released.crossChain] ?? 'null'), ..._records(e[Released.crossChain] ?? 'null')]) {
      _deleted(Released.crossChain, '${x['hashHex']}');
    }
    r.remove(Released.crossChain);
  }

  // ---- the older reverse records (R/subswap_service.dart:543-630) ----------------------------------
  void reverseWrite(String hash) {
    log.add('earlier version wrote reverse $hash');
    r[Released.reverseActive] = jsonEncode({'hashHex': hash, 'step': ++_v});
    _written(Released.reverseActive, hash);
  }

  /// `sweepLegacyReverseRecord`: write the orphan key first, then delete the active one.
  void reverseSweep({bool killed = false}) {
    log.add('reverse sweep${killed ? ' (killed after the orphan write)' : ''}');
    final raw = _rRead(Released.reverseActive);
    if (raw == null || raw.isEmpty) return;
    r[Released.reverseOrphaned] = raw;
    if (killed) {
      _written(Released.reverseOrphaned, '${(jsonDecode(raw) as Map)['hashHex']}');
      return;
    }
    r.remove(Released.reverseActive);
    for (final x in _records(raw)) {
      _deleted(Released.reverseActive, '${x['hashHex']}');
      _written(Released.reverseOrphaned, '${x['hashHex']}');
    }
  }

  /// `discardOrphanedLegacyReverse`, after the person confirmed.
  void reverseDiscard() {
    log.add('reverse discard');
    for (final x in [..._records(r[Released.reverseOrphaned] ?? 'null'), ..._records(e[Released.reverseOrphaned] ?? 'null')]) {
      _deleted(Released.reverseOrphaned, '${x['hashHex']}');
    }
    r.remove(Released.reverseOrphaned);
  }

  // ---- node settings (R/node_config.dart:53-91) ----------------------------------------------------
  /// `setOrigin` (:60-71): the origin, then token, user and password, one write or delete each (an
  /// empty value is a delete). Each credential's value names the origin it was written with, so a test
  /// can see a credential taken for another origin. [killAfter]: the number of steps done (1 to 3).
  void setOrigin(String origin, {bool credentials = false, int? killAfter}) {
    log.add('node set $origin${credentials ? ' with credentials' : ''}${killAfter == null ? '' : ' (killed after $killAfter)'}');
    final steps = <void Function()>[
      () => r[Released.node[0]] = origin,
      for (final n in Released.node.skip(1))
        credentials ? () => r[n] = '$n-for-$origin' : () => r.remove(n),
    ];
    for (final step in steps.take(killAfter ?? steps.length)) {
      step();
    }
    nodeReset = false;
  }

  /// `resetToDefault` (:73-85): four deletes, the origin first. [killAfter]: the deletes done (1 to 3).
  void resetNode({int? killAfter}) {
    log.add('node reset${killAfter == null ? '' : ' (killed after $killAfter)'}');
    for (final n in Released.node.take(killAfter ?? 4)) {
      r.remove(n);
    }
    nodeReset = true;
  }

  // ---- reference currency (R/price_service.dart:25-38) ---------------------------------------------
  void setRefCurrency(String c) {
    log.add('reference currency $c');
    r[Released.refCurrency] = c;
  }

  // ---- the wallet (R/wallet_repository.dart:29-58), in encrypted mode or in a fallback session -------
  void createWallet(String phrase, {bool fallback = false}) {
    fallback = _fb(fallback);
    log.add('create wallet${fallback ? ' in a fallback session' : ''}');
    if (fallback) {
      r[Released.phrase] = phrase;
    } else {
      encryptedCall();
      e[Released.phrase] = phrase;
    }
  }

  void setLock(bool on, {bool fallback = false}) {
    fallback = _fb(fallback);
    log.add('app lock ${on ? 'on' : 'off'}${fallback ? ' in a fallback session' : ''}');
    if (fallback) {
      r[Released.lock] = on ? '1' : '0';
    } else {
      encryptedCall();
      e[Released.lock] = on ? '1' : '0';
    }
    lockChoice = on;
  }

  /// The removal deletes the phrase, then the lock setting (:56-58). [killed]: after the phrase.
  void deleteWallet({bool fallback = false, bool killed = false}) {
    fallback = _fb(fallback);
    log.add('remove wallet${fallback ? ' in a fallback session' : ''}${killed ? ' (killed after the phrase)' : ''}');
    lockChoice = null;
    final target = fallback ? r : e;
    if (!fallback) encryptedCall();
    target.remove(Released.phrase);
    if (!killed) target.remove(Released.lock);
  }

  // ---- the leaf wallet (R/leaf_service.dart:160-170, 667-668) and the sites (R/site_service.dart:49-63)
  /// The operator, then the password (:667-668). [killed]: after the operator.
  void leafSetup(String tag, {bool fallback = false, bool killed = false}) {
    fallback = _fb(fallback);
    log.add('leaf setup $tag${fallback ? ' in a fallback session' : ''}${killed ? ' (killed after the operator)' : ''}');
    final target = fallback ? r : e;
    if (!fallback) encryptedCall();
    target[Released.leafOperator] = jsonEncode({'op': tag});
    if (!killed) target[Released.leafPassword] = 'pw-$tag';
  }

  void siteSave(String tag, String value, {bool fallback = false}) {
    fallback = _fb(fallback);
    log.add('site save $tag${fallback ? ' in a fallback session' : ''}');
    if (!fallback) encryptedCall();
    (fallback ? r : e)['${Released.sitesPrefix}$tag'] = value;
  }
}
