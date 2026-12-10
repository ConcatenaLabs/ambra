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
//   names and moves nothing (F:172-176).
//
// Beside the files, the model keeps what the app meant (the truth the tests judge the rule against):
// the ids each store deleted and has not written since, the person's last app-lock choice, whether the
// node settings were last reset.

import 'dart:convert';

import 'package:ambra/src/data/secret_import/value_rule.dart';

/// Two valid recovery phrases for the tests: the all-zero BIP-39 vectors of 12 and of 24 words.
const kPhraseA = 'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about';
const kPhraseB = 'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon art';

/// What the released app's own next healthy start makes live, from the files as they are: the oracle the
/// import is judged against (R/main.dart:49-53; R/src/screens/shell.dart:128-160).
class ReleasedStart {
  /// The node settings, read with readable-name reads before the wallet's first ESP call.
  final Map<String, String> node = {};

  /// The values ESP-mode stores read after that call moved every readable-name entry into E.
  final Map<String, String> espValues = {};

  /// Each trade list's records, as adopted from its plain file (exact JSON of each).
  final Map<String, Set<String>> lists = {};
}

class ReleasedPhone {
  final Map<String, String> e = {};
  final Map<String, String> r = {};
  final Map<String, String> m = {};
  int _v = 0;

  // ---- what the app meant -------------------------------------------------------------------------
  final Map<String, Set<String>> deleted = {};
  bool? lockChoice;
  bool nodeReset = false;
  final List<String> log = [];

  void _deleted(String store, String id) => (deleted[store] ??= {}).add(id);
  void _written(String store, String id) => deleted[store]?.remove(id);

  ImportSources sources() => ImportSources(e: {...e}, r: {...r}, m: {...m});

  /// The released app's next healthy start, run on a copy of the files: what it would make live.
  ReleasedStart nextStart() {
    final out = ReleasedStart();
    final e2 = {...e}, r2 = {...r}, m2 = {...m};
    // NodeConfig.load (R/src/data/node_config.dart:53-57): readable-name reads, before any ESP call.
    for (final n in StoreNames.nodeGroup) {
      if (r2[n] != null) out.node[n] = r2[n]!;
    }
    // WalletRepository.load (R/src/data/wallet_repository.dart:28-30): containsKey, an ESP call: the move.
    e2.addAll(r2);
    r2.clear();
    for (final n in [StoreNames.phrase, ...StoreNames.afterMoveValues, ...e2.keys.where((k) => k.startsWith(StoreNames.sitesPrefix))]) {
      if (e2[n] != null) out.espValues[n] = e2[n]!;
    }
    // PriceService.load and every plain store read later: R is empty, so they show nothing.
    // The shell's resumes: each trade list's readAll. The legacy key is gone (moved), so no adoption; the
    // readable entry is gone, so the plain file is adopted when it is a list with entries
    // (R/src/data/trade_slots.dart:226-257).
    for (final list in StoreNames.tradeLists.keys) {
      final raw = m2[list];
      if (raw == null || raw.isEmpty) continue;
      try {
        final d = jsonDecode(raw);
        if (d is! List || d.isEmpty) continue;
        out.lists[list] = {for (final x in d) if (x is Map) jsonEncode(x)};
      } catch (_) {}
    }
    return out;
  }

  // ---- the plugin ---------------------------------------------------------------------------------
  /// Any call of a store opened in encrypted mode: the phrase read at every start
  /// (R/wallet_repository.dart:29), the leaf job's password read (R/leaf_service.dart:160), a site
  /// read, a cross-chain claim or refund reading the phrase (R/xchain_swap_service.dart:472,497).
  void encryptedCall() {
    log.add('encrypted call (moves)');
    e.addAll(r);
    r.clear();
  }

  /// The move killed part-way (F:224-227: per entry, put into E, then remove from R): the first entry is
  /// in E and still in R; the rest are not moved.
  void encryptedCallKilled() {
    log.add('encrypted call killed during its move');
    if (r.isEmpty) return;
    final first = (r.keys.toList()..sort()).first;
    e[first] = r[first]!;
  }

  // ---- six trade lists: R/trade_slots.dart TradeListStore -----------------------------------------
  String _rec(String id) => jsonEncode({'id': id, 'v': ++_v});

  /// `_readListRawMirrored` (:226-257): R when it holds anything; else the plain file, written back.
  List<dynamic> _readArr(String list) {
    final s = r[list];
    if (s != null && s.isNotEmpty) return jsonDecode(s) as List<dynamic>;
    final mm = m[list];
    if (mm == null || mm.isEmpty) return [];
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
    final legacy = StoreNames.tradeLists[list]!;
    final raw = r[legacy];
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
    r[StoreNames.tradeLists[list]!] = _rec(id);
    _written(list, id);
  }

  // ---- placed orders (R/placed_orders.dart:121-147) and channel moves
  // (R/channel_move_service.dart:134-172): one list under one name, read, changed, written whole ------
  String _placed(String id) => jsonEncode({'covTxid': id, 'covVout': 0, 'v': ++_v});
  String _move(String id) => jsonEncode({'id': id, 'v': ++_v});

  List<dynamic> _readPlain(String name) {
    final s = r[name];
    if (s == null || s.isEmpty) return [];
    return jsonDecode(s) as List<dynamic>;
  }

  String _idIn(String name, Map x) => recordId(name, x.cast<String, dynamic>());

  /// `put`: newest first, replacing the same id.
  void put(String name, String id) {
    log.add('put $name $id');
    final rec = jsonDecode(name == StoreNames.placedOrders ? _placed(id) : _move(id)) as Map;
    final items = _readPlain(name)..removeWhere((x) => x is Map && _idIn(name, x) == _idIn(name, rec));
    items.insert(0, rec);
    r[name] = jsonEncode(items);
    _written(name, _idIn(name, rec));
  }

  /// `remove`: writes the list back, even when it is empty.
  void removePlain(String name, String id) {
    log.add('remove $name $id');
    final items = _readPlain(name)
      ..removeWhere((x) => x is Map && _idIn(name, x) == (name == StoreNames.placedOrders ? '$id:0' : id));
    r[name] = jsonEncode(items);
    _deleted(name, name == StoreNames.placedOrders ? '$id:0' : id);
  }

  // ---- trade receipts (R/trade_receipts.dart:65-110) -----------------------------------------------
  void logReceipt(String id) {
    log.add('receipt $id');
    final items = _readPlain(StoreNames.receipts);
    final i = items.indexWhere((x) => x is Map && x['id'] == id);
    final rec = {'id': id, 'status': 'step ${++_v}'};
    if (i >= 0) {
      items[i] = rec;
    } else {
      items.insert(0, rec);
    }
    r[StoreNames.receipts] = jsonEncode(items.take(50).toList());
    _written(StoreNames.receipts, id);
  }

  /// `clear`: deletes the readable name only.
  void clearReceipts() {
    log.add('clear receipts');
    for (final x in _readPlain(StoreNames.receipts)) {
      if (x is Map) _deleted(StoreNames.receipts, '${x['id']}');
    }
    // What the app meant: every receipt it had ever logged is gone, the ones only E still holds too.
    for (final x in decodeRecords(e[StoreNames.receipts] ?? '[]')) {
      _deleted(StoreNames.receipts, '${x['id']}');
    }
    r.remove(StoreNames.receipts);
  }

  // ---- the cross-chain record (R/xchain_swap_service.dart:159-173) ---------------------------------
  void saveCrossChain(String hash) {
    log.add('cross-chain save $hash');
    r[StoreNames.crossChain] = jsonEncode({'hashHex': hash, 'step': ++_v});
    _written(StoreNames.crossChain, hash);
  }

  /// `clear` after Done (R/screens/xchain_swap_screen.dart:195-196): the readable name only.
  void clearCrossChain() {
    log.add('cross-chain clear');
    for (final x in [...decodeRecords(r[StoreNames.crossChain] ?? 'null'), ...decodeRecords(e[StoreNames.crossChain] ?? 'null')]) {
      _deleted(StoreNames.crossChain, '${x['hashHex']}');
    }
    r.remove(StoreNames.crossChain);
  }

  // ---- the older reverse records (R/subswap_service.dart:543-630) ----------------------------------
  void reverseWrite(String hash) {
    log.add('earlier version wrote reverse $hash');
    r[StoreNames.reverseActive] = jsonEncode({'hashHex': hash, 'step': ++_v});
    _written(StoreNames.reverseActive, hash);
  }

  /// `sweepLegacyReverseRecord`: write the orphan key first, then delete the active one.
  void reverseSweep({bool killed = false}) {
    log.add('reverse sweep${killed ? ' (killed after the orphan write)' : ''}');
    final raw = r[StoreNames.reverseActive];
    if (raw == null || raw.isEmpty) return;
    r[StoreNames.reverseOrphaned] = raw;
    if (killed) {
      _written(StoreNames.reverseOrphaned, '${(jsonDecode(raw) as Map)['hashHex']}');
      return;
    }
    r.remove(StoreNames.reverseActive);
    for (final x in decodeRecords(raw)) {
      _deleted(StoreNames.reverseActive, '${x['hashHex']}');
      _written(StoreNames.reverseOrphaned, '${x['hashHex']}');
    }
  }

  /// `discardOrphanedLegacyReverse`, after the person confirmed.
  void reverseDiscard() {
    log.add('reverse discard');
    for (final x in [...decodeRecords(r[StoreNames.reverseOrphaned] ?? 'null'), ...decodeRecords(e[StoreNames.reverseOrphaned] ?? 'null')]) {
      _deleted(StoreNames.reverseOrphaned, '${x['hashHex']}');
    }
    r.remove(StoreNames.reverseOrphaned);
  }

  // ---- node settings (R/node_config.dart:53-91) ----------------------------------------------------
  /// `setOrigin` (:60-71): the origin, then token, user and password, one write or delete each (an
  /// empty value is a delete). Each credential's value names the origin it was written with, so a test
  /// can see a credential taken for another origin. [killAfter]: the number of steps done (1 to 3).
  void setOrigin(String origin, {bool credentials = false, int? killAfter}) {
    log.add('node set $origin${credentials ? ' with credentials' : ''}${killAfter == null ? '' : ' (killed after $killAfter)'}');
    final steps = <void Function()>[
      () => r[StoreNames.nodeOrigin] = origin,
      for (final n in [StoreNames.nodeToken, StoreNames.nodeUser, StoreNames.nodePass])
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
    for (final n in StoreNames.nodeGroup.take(killAfter ?? 4)) {
      r.remove(n);
    }
    nodeReset = true;
  }

  // ---- reference currency (R/price_service.dart:25-38) ---------------------------------------------
  void setRefCurrency(String c) {
    log.add('reference currency $c');
    r[StoreNames.refCurrency] = c;
  }

  // ---- the wallet (R/wallet_repository.dart:29-58), in encrypted mode or in a fallback session -------
  void createWallet(String phrase, {bool fallback = false}) {
    log.add('create wallet${fallback ? ' in a fallback session' : ''}');
    if (fallback) {
      r[StoreNames.phrase] = phrase;
    } else {
      encryptedCall();
      e[StoreNames.phrase] = phrase;
    }
  }

  void setLock(bool on, {bool fallback = false}) {
    log.add('app lock ${on ? 'on' : 'off'}${fallback ? ' in a fallback session' : ''}');
    if (fallback) {
      r[StoreNames.lock] = on ? '1' : '0';
    } else {
      encryptedCall();
      e[StoreNames.lock] = on ? '1' : '0';
    }
    lockChoice = on;
  }

  /// The removal deletes the phrase, then the lock setting (:56-58). [killed]: after the phrase.
  void deleteWallet({bool fallback = false, bool killed = false}) {
    log.add('remove wallet${fallback ? ' in a fallback session' : ''}${killed ? ' (killed after the phrase)' : ''}');
    lockChoice = null;
    final target = fallback ? r : e;
    if (!fallback) encryptedCall();
    target.remove(StoreNames.phrase);
    if (!killed) target.remove(StoreNames.lock);
  }

  // ---- the leaf wallet (R/leaf_service.dart:160-170, 667-668) and the sites (R/site_service.dart:49-63)
  /// The operator, then the password (:667-668). [killed]: after the operator.
  void leafSetup(String tag, {bool fallback = false, bool killed = false}) {
    log.add('leaf setup $tag${fallback ? ' in a fallback session' : ''}${killed ? ' (killed after the operator)' : ''}');
    final target = fallback ? r : e;
    if (!fallback) encryptedCall();
    target[StoreNames.leafOperator] = jsonEncode({'op': tag});
    if (!killed) target[StoreNames.leafPassword] = 'pw-$tag';
  }

  void siteSave(String tag, String value, {bool fallback = false}) {
    log.add('site save $tag${fallback ? ' in a fallback session' : ''}');
    if (!fallback) encryptedCall();
    (fallback ? r : e)['${StoreNames.sitesPrefix}$tag'] = value;
  }
}
