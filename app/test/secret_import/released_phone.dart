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

  // ---- the plugin ---------------------------------------------------------------------------------
  /// Any call of a store opened in encrypted mode: the phrase read at every start
  /// (R/wallet_repository.dart:29), the leaf job's password read (R/leaf_service.dart:160), a site
  /// read, a cross-chain claim or refund reading the phrase (R/xchain_swap_service.dart:472,497).
  void encryptedCall() {
    log.add('encrypted call (moves)');
    e.addAll(r);
    r.clear();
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
    r[list] = mm; // the write-back
    return arr;
  }

  /// `_writeList` (:198-202): R first, then the plain file.
  void _writeList(String list, List<dynamic> arr, {bool killedBetween = false}) {
    final enc = jsonEncode(arr);
    r[list] = enc;
    if (!killedBetween) m[list] = enc;
  }

  /// `upsert` (:347-358). [killedBetween]: the process dies after R's write, before the plain file's.
  void upsert(String list, String id, {bool killedBetween = false}) {
    log.add('upsert $list $id${killedBetween ? ' (killed before the plain file)' : ''}');
    final arr = _readArr(list);
    final rec = jsonDecode(_rec(id));
    final i = arr.indexWhere((x) => x is Map && x['id'] == id);
    if (i >= 0) {
      arr[i] = rec;
    } else {
      arr.add(rec);
    }
    _writeList(list, arr, killedBetween: killedBetween);
    _written(list, id);
  }

  /// `removeById` (:362-373): the key deleted from both targets once the list is empty.
  void removeById(String list, String id) {
    log.add('remove $list $id');
    final arr = _readArr(list)..removeWhere((x) => x is Map && x['id'] == id);
    if (arr.isEmpty) {
      r.remove(list);
      m.remove(list);
    } else {
      _writeList(list, arr);
    }
    _deleted(list, id);
  }

  /// `readAll` (:259-310): adopts a legacy single record first (:314-331), then reads the list.
  void readAll(String list) {
    log.add('readAll $list');
    final legacy = StoreNames.tradeLists[list]!;
    final raw = r[legacy];
    if (raw != null && raw.isNotEmpty) {
      final rec = jsonDecode(raw) as Map<String, dynamic>;
      final arr = _readArr(list);
      if (!arr.any((x) => x is Map && x['id'] == rec['id'])) {
        arr.insert(0, rec);
        _writeList(list, arr);
      }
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
  void reverseSweep() {
    log.add('reverse sweep');
    final raw = r[StoreNames.reverseActive];
    if (raw == null || raw.isEmpty) return;
    r[StoreNames.reverseOrphaned] = raw;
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
  void setOrigin(String origin, {String pass = ''}) {
    log.add('node set $origin${pass.isEmpty ? '' : ' with a password'}');
    r[StoreNames.nodeOrigin] = origin;
    // `_writeOrDelete`: an empty value is a delete of the readable name.
    r.remove(StoreNames.nodeToken);
    r.remove(StoreNames.nodeUser);
    if (pass.isEmpty) {
      r.remove(StoreNames.nodePass);
    } else {
      r[StoreNames.nodePass] = pass;
    }
    nodeReset = false;
  }

  void resetNode() {
    log.add('node reset');
    for (final n in StoreNames.nodeGroup) {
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

  void deleteWallet({bool fallback = false}) {
    log.add('remove wallet${fallback ? ' in a fallback session' : ''}');
    lockChoice = null; // the removal deletes the lock setting with the phrase (:57-58)
    if (fallback) {
      r.remove(StoreNames.phrase);
      r.remove(StoreNames.lock);
    } else {
      encryptedCall();
      e.remove(StoreNames.phrase);
      e.remove(StoreNames.lock);
    }
  }

  // ---- the leaf wallet (R/leaf_service.dart:160-170, 667-668) and the sites (R/site_service.dart:49-63)
  void leafSetup(String tag, {bool fallback = false}) {
    log.add('leaf setup $tag${fallback ? ' in a fallback session' : ''}');
    final target = fallback ? r : e;
    if (!fallback) encryptedCall();
    target[StoreNames.leafOperator] = jsonEncode({'op': tag});
    target[StoreNames.leafPassword] = 'pw-$tag';
  }

  void siteSave(String tag, String value, {bool fallback = false}) {
    log.add('site save $tag${fallback ? ' in a fallback session' : ''}');
    if (!fallback) encryptedCall();
    (fallback ? r : e)['${StoreNames.sitesPrefix}$tag'] = value;
  }
}
