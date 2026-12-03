// ---------------------------------------------------------------------------
// trade_slots.dart — the MULTI-RECORD substrate for the per-trade stores + the SHARED concurrent-trade
// slot count, the mobile twin of the web wallet's SUBSWAPS/BUYS/SELLS arrays + MAX_CONCURRENT_TRADES /
// tradeSlotsFree / buySlotsFree (swap.js).
//
// Every rail-crossing trade store used to be SINGLE-SLOT ('ambra.<kind>.active'): starting a second
// trade of the same kind was hard-refused because a second record would have OVERWRITTEN the first's
// recovery material (preimage / HTLC terms — the only handle to locked funds). This substrate keeps a
// bounded LIST of records instead, each with a stable per-record `id`, so:
//
//   • a new record NEVER clobbers a live one (upsert is by id — the structural fund-safety the
//     single-slot guards existed to enforce);
//   • up to [kMaxConcurrentTrades] trades may be in flight ACROSS the rail-crossing kinds
//     (buys + sells + subswaps + bridge + xr), enforced at dispatch with the web's honest message;
//   • resume paths iterate every non-terminal record INDEPENDENTLY, so one stuck counterparty never
//     blocks another trade's settle/refund (the web resumeSubswap lesson).
//
// MIGRATION (one-time, never-lossy): each store's legacy single-slot record is ADOPTED into the list
// on first read. The adoption is crash-safe by ordering: (1) the legacy blob is REWRITTEN in place
// with its new `id` injected, (2) the record is prepended to the list and the list written, (3) the
// legacy key is deleted. A crash between any two steps leaves either a re-adoptable legacy blob or a
// dedupable duplicate (matched by id), never a lost record. An UNDECODABLE legacy blob is LEFT IN
// PLACE untouched (never deleted — it may be the only copy of reclaim material) and reported to the
// owning store, which surfaces its existing corrupt-recovery affordance.
//
// Ambra is a single OS process, so the web's multi-tab merge/tombstone machinery is deliberately NOT
// ported; a simple per-store async serialisation lock makes read-modify-write safe against
// interleaved async callers in this one process.
//
// MIRRORED PERSISTENCE (the keystore-invalidation incident): on Android a keystore invalidation /
// EncryptedSharedPreferences failure makes flutter_secure_storage reads silently return null —
// indistinguishable from "key absent" — so every trade record (each holding the preimage that is the
// ONLY handle to committed funds) can vanish without a trace. Every list write therefore lands in TWO
// independent targets: secure storage first, then a plain JSON file per store under the app documents
// directory (<docs>/trade-mirror/<listKey>.json). A read that finds secure storage EMPTY while the
// mirror still holds records ADOPTS the mirror copy — returning it and writing it back to secure storage
// best-effort — and logs loudly. A read that THROWS adopts nothing: the value that could not be read is
// never written over, and its list is not driven this session ([SecureSession.unreadable]). The mirror
// is never consulted while secure storage has entries, except once, by [oneModeUpgrade] (end of this
// file), where the mirror is the live list and what only the secure copy holds is set aside. The mirror
// file is SAME-SANDBOX app-internal storage (the trust boundary the web wallet's localStorage already
// accepts for identical material); it must never move to external storage or into logs, and backup and
// device transfer exclude it (AndroidManifest allowBackup=false, res/xml/data_extraction_rules.xml), so
// it does not leave the device.
// ---------------------------------------------------------------------------

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path_provider/path_provider.dart';
import 'prefs.dart';

import 'store_log.dart';
import 'stored_registry.dart';
export 'stored_registry.dart' show kCopiedLists, kTradeLists, kMarkedStoreKeys, kChannelMovesKey, kCrossChainKey, foundAgainOf;

import 'lsp_bridge_service.dart' show LspBridgeStore;
import 'subasset_buy_service.dart' show SubBuyStore;
import 'subasset_sell_service.dart' show SubSellStore;
import 'subswap_service.dart' show SubswapStore;
import 'xr_swap_service.dart' show XrSwapStore;
import 'secure_store.dart';
import 'node_config.dart' show kNodeKeys, kNodeResetByUpdateKey;
import 'channel_move_service.dart' show ChannelMove, ChannelMoveStore;
import 'xchain_swap_service.dart' show XchainStore, XchainSwapRecord;
import 'hidden_assets.dart' show HiddenAssets;
import 'placed_orders.dart' show kPlacedOrdersKey, PlacedOrders, PlacedCovenant;
import 'seqln_keys.dart' show ownNodeKeyForBtc, ownNodeKeyForAsset;
import '../rust/api.dart' as core;
import 'wallet_repository.dart' show WalletRepository;

/// NOT a product limit — a runaway backstop (web swap.js MAX_CONCURRENT_TRADES, same value).
/// Rail-crossing trades are independent per-record state machines and there is no principled
/// ceiling on how many a trader may run; this bound exists only so a bug that spawns trades
/// in a loop cannot lock funds without bound. Set far above any human trading pattern.
const int kMaxConcurrentTrades = 100;

/// A fresh stable per-record id: 16 random bytes, hex. Assigned at record creation (or at legacy
/// adoption for a pre-list record), and the key every upsert/remove matches on.
String newTradeId() {
  final r = Random.secure();
  return List<int>.generate(16, (_) => r.nextInt(256)).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

/// The list blob is PRESENT but not a decodable JSON array — durable corruption of the whole store.
/// The blob is always LEFT IN PLACE (it may carry reclaim material); the owning store decides whether
/// to fail safe (SubswapStore) or degrade to an empty read (the stores whose load() already tolerated
/// an undecodable blob by returning null WITHOUT deleting it).
class TradeListCorruptException implements Exception {
  const TradeListCorruptException(this.key);
  final String key;
  @override
  String toString() => 'trade list under "$key" is present but undecodable';
}

/// What a [TradeListStore.readAll] found: the decodable entry maps, plus the corrupt material it
/// deliberately did NOT drop (undecodable list entries stay on disk verbatim; an undecodable legacy
/// blob stays under its own key).
class TradeListRead {
  const TradeListRead({required this.entries, required this.undecodableEntries, required this.legacyUndecodable});
  final List<Map<String, dynamic>> entries;
  final int undecodableEntries; // list entries that are not JSON objects (preserved on rewrite)
  final bool legacyUndecodable; // a legacy single-slot blob exists but cannot be decoded (left in place)
}

/// The MIRROR seam: the second, independent persistence target every [TradeListStore] writes through
/// to. Static + injectable so unit tests swap it for an in-memory fake (the same seam pattern as the
/// method-channel secure-storage fake); production uses [FileTradeMirror].
abstract class TradeMirrorTarget {
  Future<String?> read(String listKey);
  Future<void> write(String listKey, String value);
  Future<void> delete(String listKey);
}

/// The live mirror: one JSON file per store at `<app-docs>/trade-mirror/<listKey>.json` — app-internal,
/// same-sandbox storage that does NOT ride the Android keystore, so a keystore invalidation cannot
/// touch it. Errors propagate; the [TradeListStore] helpers make every mirror touch best-effort.
/// The file calls are synchronous: Dart serves asynchronous file calls from the same worker threads as
/// its DNS lookups, so on a network whose DNS never answers they wait behind those lookups for
/// minutes. These files hold a few kilobytes, and the way back to a trade must not depend on the network.
class FileTradeMirror implements TradeMirrorTarget {
  FileTradeMirror({this.dirName = 'trade-mirror'});

  /// The directory under the app's documents: `trade-mirror`, or `trade-kept` for the copies set aside.
  final String dirName;
  Future<Directory>? _dirFut;

  /// Resolve (and memoise) the mirror directory. A FAILED resolution is not cached, so one transient
  /// error at startup can never permanently disable the mirror.
  Future<Directory> _dir() {
    final cached = _dirFut;
    if (cached != null) return cached;
    final fut = (() async {
      final docs = await getApplicationDocumentsDirectory();
      final d = Directory('${docs.path}/$dirName');
      if (!d.existsSync()) d.createSync(recursive: true);
      return d;
    })();
    _dirFut = fut;
    fut.catchError((Object _) {
      _dirFut = null; // retry next touch
      return Directory(''); // value unused; the original future still errors for its awaiter
    });
    return fut;
  }

  Future<File> _file(String listKey) async => File('${(await _dir()).path}/$listKey.json');

  @override
  Future<String?> read(String listKey) async {
    final f = await _file(listKey);
    if (!f.existsSync()) return null;
    return f.readAsStringSync();
  }

  @override
  Future<void> write(String listKey, String value) async {
    (await _file(listKey)).writeAsStringSync(value, flush: true);
  }

  @override
  Future<void> delete(String listKey) async {
    final f = await _file(listKey);
    if (f.existsSync()) f.deleteSync();
  }
}

/// List-backed persistence for ONE trade kind: a JSON array under [listKey] with one-time, never-lossy
/// adoption of the legacy single-slot record under [legacyKey]. All mutations are serialised per store
/// (single-process async lock) so read-modify-write never drops a concurrent update. Every write lands
/// in secure storage AND the [mirror] (see the header); a mirror failure never fails the operation.
class TradeListStore {
  /// One store per list key, shared: the services' stores and the found-again restore
  /// ([FoundAgainStore.restore]) go through the same instance, so they share its lock.
  /// [marked]: the list also keeps a marker outside the secure store ([SecureMarkers]), so a read that
  /// finds neither copy while the marker says it holds something throws [SecureStoreUnavailable].
  factory TradeListStore({required SecureKey listKey, required SecureKey legacyKey, bool marked = false}) {
    final s = _byKey.putIfAbsent(listKey.name, () => TradeListStore._(listKey, legacyKey, marked));
    if (s.legacyKey != legacyKey.name || s.marked != marked) {
      throw StateError('"${listKey.name}" is already opened with other settings');
    }
    return s;
  }
  TradeListStore._(this.storeKey, this.oldKey, this.marked);
  static final Map<String, TradeListStore> _byKey = {};
  final SecureKey storeKey;
  final SecureKey oldKey;
  final bool marked;
  String get listKey => storeKey.name;
  String get legacyKey => oldKey.name;
  static const _storage = kSecureStorage;

  /// The shared second persistence target (tests inject an in-memory fake).
  static TradeMirrorTarget mirror = FileTradeMirror();

  /// The copies set aside by [setAsideAllCopies] (one file per list), each resumed only by the person's
  /// tap, into the wallet it belongs to (tests inject an in-memory fake).
  static TradeMirrorTarget kept = FileTradeMirror(dirName: 'trade-kept');

  Future<void> _chain = Future<void>.value();

  /// Serialise [body] behind every earlier mutation of THIS store (errors do not break the chain).
  Future<T> _locked<T>(Future<T> Function() body) {
    final run = _chain.then((_) => body());
    _chain = run.then((_) {}, onError: (_) {});
    return run;
  }

  // ---- mirror plumbing (best-effort on every touch; the mirror never fails an operation) -----------

  Future<String?> _mirrorRead() async {
    try {
      return await TradeListStore.mirror.read(listKey);
    } catch (e) {
      storeLog('mirror read failed for "$listKey": $e');
      return null;
    }
  }

  Future<void> _mirrorWrite(String value) async {
    try {
      await TradeListStore.mirror.write(listKey, value);
    } catch (e) {
      storeLog('mirror write failed for "$listKey" (secure-storage copy is current): $e');
    }
  }

  Future<void> _mirrorDelete() async {
    try {
      await TradeListStore.mirror.delete(listKey);
    } catch (e) {
      storeLog('mirror delete failed for "$listKey": $e');
    }
  }

  /// Write [arr] to BOTH targets: secure storage first (authoritative), then the mirror (best-effort).
  Future<void> _writeList(List<dynamic> arr) async {
    SecureSession.requireWritable(listKey);
    final enc = jsonEncode(arr);
    await _storage.write(key: storeKey, value: enc);
    if (marked) await SecureMarkers.set(listKey, arr.isNotEmpty);
    await _mirrorWrite(enc);
  }

  /// Delete the list from BOTH targets (empty-list tidy / explicit wipe).
  Future<void> _deleteList() async {
    SecureSession.requireWritable(listKey);
    await _storage.delete(key: storeKey);
    if (marked) await SecureMarkers.set(listKey, false);
    await _mirrorDelete();
  }

  /// How many decodable entries a raw list blob holds; -1 when the blob is not a JSON array.
  static int _entryCount(String raw) {
    try {
      final d = jsonDecode(raw);
      return d is List ? d.length : -1;
    } catch (_) {
      return -1;
    }
  }

  /// The raw list blob, MIRROR-BACKED: secure storage is authoritative whenever it yields ANYTHING
  /// (even an undecodable blob — never adopt over material the corrupt-recovery flow owns). When it
  /// yields NOTHING (null or empty) while the mirror still holds records, the mirror copy is ADOPTED:
  /// logged loudly, written back to secure storage best-effort, and returned. A read that THROWS adopts
  /// nothing and propagates: that value is never written over.
  Future<String?> _readListRawMirrored() async {
    String? s;
    try {
      s = await _storage.read(key: storeKey);
    } catch (e) {
      // A value that could not be read is never written over: the file copy is not adopted, and the
      // list is not driven this session (SecureSession.unreadable).
      storeLog('secure-storage read THREW for "$listKey": $e - the list is left alone this session');
      rethrow;
    }
    if (s != null && s.isNotEmpty) {
      if (marked && _entryCount(s) > 0) await SecureMarkers.set(listKey, true);
      return s;
    }
    final m = await _mirrorRead();
    if (m == null || m.isEmpty || _entryCount(m) <= 0) {
      if (m != null && m.isNotEmpty && _entryCount(m) < 0) {
        storeLog('mirror blob for "$listKey" is undecodable - not adopted');
      }
      if (marked && await SecureMarkers.says(listKey)) throw SecureStoreUnavailable(listKey);
      return null;
    }
    storeLog('ADOPT-FROM-MIRROR for "$listKey": secure storage yielded no entries but the mirror holds ${_entryCount(m)} '
        'record(s) - serving the mirror copy and writing it back to secure storage');
    try {
      if (SecureSession.canWrite) await _storage.write(key: storeKey, value: m);
    } catch (e) {
      storeLog('write-back to secure storage failed for "$listKey" (mirror copy still served): $e');
    }
    return m;
  }

  /// Read every entry, adopting the legacy single-slot record first (crash-safe, see the header).
  /// Storage READ errors propagate as-is (transient — the caller's fail-safe policy applies) unless the
  /// mirror rescues the read; a present-but-undecodable LIST blob throws [TradeListCorruptException]
  /// (durable; blob preserved).
  Future<TradeListRead> readAll() => _locked(_readAllInner);

  Future<TradeListRead> _readAllInner() async {
    var legacyUndecodable = false;
    // ADOPT the legacy record whenever the legacy key still holds one (covers both the first read and
    // a crash mid-adoption). A legacy READ error is logged and skipped (adoption simply re-runs on a
    // later read — the legacy blob stays in place, never-lossy) so a broken secure storage cannot block
    // the mirror-backed list read below. An undecodable legacy blob is left alone + flagged.
    String? legacyRaw;
    try {
      legacyRaw = await _storage.read(key: oldKey);
    } catch (e) {
      storeLog('secure-storage read THREW for legacy "$legacyKey" (adoption deferred to a later read): $e');
    }
    if (legacyRaw != null && legacyRaw.isNotEmpty) {
      Map<String, dynamic>? legacy;
      try {
        final d = jsonDecode(legacyRaw);
        legacy = d is Map ? d.cast<String, dynamic>() : null;
      } catch (_) {
        legacy = null;
      }
      if (legacy == null) {
        legacyUndecodable = true; // preserved in place; the owner surfaces recovery
        storeLog('legacy blob under "$legacyKey" is undecodable - left in place, recovery surfaced');
      } else {
        await _adoptInner(legacy, legacyRaw);
      }
    }
    final s = await _readListRawMirrored();
    if (s == null || s.isEmpty) {
      return TradeListRead(entries: const [], undecodableEntries: 0, legacyUndecodable: legacyUndecodable);
    }
    List<dynamic> arr;
    try {
      final d = jsonDecode(s);
      arr = d is List ? d : (throw const FormatException('not a JSON array'));
    } catch (_) {
      throw TradeListCorruptException(listKey);
    }
    final entries = <Map<String, dynamic>>[];
    var undecodable = 0;
    for (final e in arr) {
      if (e is Map) {
        entries.add(e.cast<String, dynamic>());
      } else {
        undecodable++; // preserved verbatim by every rewrite (see _writeArr callers)
      }
    }
    return TradeListRead(entries: entries, undecodableEntries: undecodable, legacyUndecodable: legacyUndecodable);
  }

  /// Crash-safe adoption of a decoded legacy record: inject the id INTO the legacy blob first (so a
  /// re-run can dedupe by id), then prepend to the list, then delete the legacy key — in that order, so
  /// no crash window loses the record.
  Future<void> _adoptInner(Map<String, dynamic> legacy, String legacyRaw) async {
    var id = '${legacy['id'] ?? ''}';
    if (id.isEmpty) {
      id = newTradeId();
      legacy['id'] = id;
      await _storage.write(key: oldKey, value: jsonEncode(legacy)); // (1) id survives a crash
    }
    final arr = await _readArrOrEmpty();
    final already = arr.any((e) => e is Map && '${e['id'] ?? ''}' == id);
    if (!already) {
      arr.insert(0, legacy);
      await _writeList(arr); // (2) write-first…
    }
    await _storage.delete(key: oldKey); // (3) …then delete
    storeLog('legacy adoption "$legacyKey" -> "$listKey": record id=$id ${already ? 'deduped (already in the list)' : 'adopted'}');
  }

  /// The raw stored array (undecodable entries preserved as-is); empty on absent. Mirror-backed like
  /// [readAll] so a mutation on a keystore-nulled store can never clobber the mirror's live records. An
  /// undecodable LIST blob throws [TradeListCorruptException] so a mutation can never overwrite corrupt
  /// material.
  Future<List<dynamic>> _readArrOrEmpty() async {
    final s = await _readListRawMirrored();
    if (s == null || s.isEmpty) return <dynamic>[];
    try {
      final d = jsonDecode(s);
      if (d is List) return d;
    } catch (_) {}
    throw TradeListCorruptException(listKey);
  }

  /// Insert-or-replace by `json['id']` (append when absent). Non-object / foreign-id entries are
  /// preserved verbatim, so an upsert can never drop another record's material.
  Future<void> upsert(Map<String, dynamic> json) => _locked(() async {
        final id = '${json['id'] ?? ''}';
        if (id.isEmpty) throw ArgumentError('trade record has no id');
        // Where nothing may be written, that is what is said; and every record has an owner from the
        // moment it is written: with no wallet open, none is written, stamped or not.
        SecureSession.requireWritable(listKey);
        if (SecureSession.walletFp == null) throw StateError(kNoWalletOpen);
        final arr = await _readArrOrEmpty();
        final i = arr.indexWhere((e) => e is Map && '${e['id'] ?? ''}' == id);
        // A stored record is changed only by the wallet it belongs to.
        if (i >= 0) await _requireOpenWallets(arr[i] as Map, id);
        // Every write raises the record's revision: of two versions of one record, the higher is newer.
        // (A copy: the caller's map is left as it was.)
        final had = i >= 0 ? recordRev(arr[i] as Map) : 0;
        final rec = {...json, 'rev': (had > recordRev(json) ? had : recordRev(json)) + 1};
        // Whose record it is, from the moment it is written: the open wallet's fingerprint.
        final owner = json['wfp'] ?? (i >= 0 ? (arr[i] as Map)['wfp'] : null) ?? SecureSession.walletFp;
        if (owner != null) rec['wfp'] = owner;
        if (i >= 0) {
          arr[i] = rec;
        } else {
          arr.add(rec);
        }
        await _writeList(arr);
      });

  /// Whether a stored record is the open wallet's: its owner is the open wallet's fingerprint.
  /// A stored record is changed or removed only when it is the open wallet's ([ownerOf]).
  Future<void> _requireOpenWallets(Map e, String id) async {
    final o = await ownerOf(storeKey, e);
    if (o == Owner.mine) return;
    storeLog('"$listKey": record $id is not the open wallet\'s (${o.name}) - not changed');
    throw StateError(refusalFor(o));
  }

  /// [upsert], then read the record back from BOTH copies: throws when either lacks it, or when what
  /// reads back is not the open wallet's. For a record that must exist before coins move.
  Future<void> upsertVerified(Map<String, dynamic> json) async {
    final fp = SecureSession.walletFp;
    if (fp == null) throw StateError('no wallet is open, so the record has no owner');
    await upsert(json);
    // The write adds the revision and the owner; the rest must read back as given, and the owner must
    // be the open wallet.
    String bare(Map m) => jsonEncode({for (final e in m.entries) if (e.key != 'rev' && e.key != 'wfp') e.key: e.value});
    final want = bare(json);
    bool holds(String? raw) {
      try {
        final d = jsonDecode(raw ?? '');
        return d is List && d.any((e) => e is Map && bare(e) == want && e['wfp'] == fp);
      } catch (_) {
        return false;
      }
    }

    if (!holds(await _storage.read(key: storeKey))) {
      throw StateError('the record did not read back from the secure store');
    }
    if (!holds(await TradeListStore.mirror.read(listKey))) {
      throw StateError('the record did not read back from its file copy');
    }
  }

  /// Remove the entry whose id matches; the key is deleted (from both targets) once the list is empty.
  /// [reason] is the caller's stated cause, logged loudly — a record removal must never be silent.
  /// [byPerson]: the person dismissed this record on the found-again card, warned that coins can be
  /// lost; only then is a record that is not the open wallet's removed.
  Future<void> removeById(String id, {String reason = 'unspecified', bool byPerson = false}) => _locked(() async {
        final arr = await _readArrOrEmpty();
        final before = arr.length;
        // A stored record is removed only by the wallet it belongs to.
        for (final e in arr) {
          if (!byPerson && e is Map && '${e['id'] ?? ''}' == id) await _requireOpenWallets(e, id);
        }
        arr.removeWhere((e) => e is Map && '${e['id'] ?? ''}' == id);
        storeLog('remove from "$listKey": id=$id ${before == arr.length ? '(absent)' : ''} reason: $reason');
        if (arr.isEmpty) {
          await _deleteList();
        } else {
          await _writeList(arr);
        }
      });

  /// Remove entries a predicate marks (used by corrupt-recovery to drop EXACTLY the undecodable /
  /// undrivable material after the user was warned — healthy records survive). Non-object entries are
  /// dropped only when [dropNonObjects] is set (the recovery flow's explicit choice).
  Future<void> removeWhere(bool Function(Map<String, dynamic>) test,
          {bool dropNonObjects = false, String reason = 'corrupt-recovery clear'}) =>
      _locked(() async {
        List<dynamic> arr;
        try {
          arr = await _readArrOrEmpty();
        } on TradeListCorruptException {
          return; // the whole blob is corrupt; only wipeListBlob may touch it
        }
        final before = arr.length;
        // Only the open wallet's records are ever removed.
        final phrase = await openPhrase();
        final drop = <Object>{
          for (final e in arr)
            if (e is! Map ? dropNonObjects : (test(e.cast<String, dynamic>()) && await ownerOf(storeKey, e, phrase: phrase) == Owner.mine)) e,
        };
        arr.removeWhere(drop.contains);
        if (before != arr.length) {
          storeLog('removeWhere on "$listKey": dropped ${before - arr.length} of $before entries reason: $reason');
        }
        if (arr.isEmpty) {
          await _deleteList();
        } else {
          await _writeList(arr);
        }
      });

  /// The raw legacy blob (for the corrupt-recovery inspect affordance). Best-effort.
  Future<String?> readRawLegacy() async {
    try {
      return await _storage.read(key: oldKey);
    } catch (_) {
      return null;
    }
  }

  /// The raw list blob (for the corrupt-recovery inspect affordance). Best-effort.
  Future<String?> readRawList() async {
    try {
      return await _storage.read(key: storeKey);
    } catch (_) {
      return null;
    }
  }

  /// Delete the undecodable LEGACY blob — corrupt-recovery only, after the user was warned.
  Future<void> deleteLegacyBlob() => _locked(() async {
        storeLog('deleteLegacyBlob "$legacyKey" (corrupt-recovery, user-warned)');
        await _storage.delete(key: oldKey);
      });

  /// Delete the (whole-blob-corrupt) LIST — corrupt-recovery only, after the user was warned. The
  /// mirror copy is wiped WITH it: the user explicitly chose to destroy this store's material, and a
  /// surviving mirror would silently resurrect it on the next read.
  Future<void> wipeListBlob() => _locked(() async {
        storeLog('wipeListBlob "$listKey" (corrupt-recovery, user-warned) - both targets');
        await _deleteList();
      });

  /// Full wipe of both keys, in BOTH targets. TEST/reset use and the guarded corrupt-recovery ONLY —
  /// production flows remove records individually so one trade's clear can never drop another's
  /// reclaim material.
  Future<void> wipeAll() => _locked(() async {
        storeLog('wipeAll "$listKey" + "$legacyKey" - both targets');
        await _deleteList();
        await _storage.delete(key: oldKey);
      });
}

/// The SHARED slot count across the rail-crossing trade kinds (web buySlotsFree: activeBuys +
/// activeSells + activeSubswaps + bridge < MAX_CONCURRENT_TRADES, here with the xr reverse-cross records
/// counted too). Pure-LN takes commit nothing client-side, so they do not occupy a slot.
///
/// Counting is a UX bound, not the fund-safety line — with per-record ids a new record can never
/// clobber a live one — so a transiently unreadable store counts 0 here (the per-kind guards, e.g.
/// SubswapStore's fail-safe machinery, still gate their own rail).
class TradeSlots {
  TradeSlots._();

  static Future<int> inFlightCount() async {
    var n = 0;
    try {
      n += (await SubBuyStore.loadAll()).where((r) => r.inFlight).length;
    } catch (_) {}
    try {
      n += (await SubSellStore.loadAll()).where((r) => r.inFlight).length;
    } catch (_) {}
    try {
      n += SubswapStore.primed
          ? SubswapStore.activeCount
          : (await SubswapStore.loadAll()).where((r) => !r.terminal).length;
    } catch (_) {
      // A failing subswap read fails SAFE inside its own store (activeCount holds >=1); mirror that.
      n += SubswapStore.activeCount;
    }
    try {
      n += (await XrSwapStore.inFlightWithFunds()).length;
    } catch (_) {}
    try {
      n += (await LspBridgeStore.inFlightWithFunds()).length;
    } catch (_) {}
    return n;
  }

  /// Null when a slot is free; otherwise the web wallet's honest block message, adapted to the
  /// composer's in-flight cards.
  static Future<String?> refusalIfFull() async {
    final n = await inFlightCount();
    if (n < kMaxConcurrentTrades) return null;
    return 'You already have $n trades in progress · see the in-flight cards above. '
        'Finish or reclaim one before starting another.';
  }
}


// ---- The one-mode upgrade, and the records it found again -----------------------------------------

/// The channel moves' and the cross-chain swap's keys.

/// Where a list's found-again records are kept. No resume reads it.
SecureKey foundAgainKey(RecordsKey listKey) => foundAgainOf(listKey);

List<Map<String, dynamic>> _decodeMaps(String? raw) {
  if (raw == null || raw.isEmpty) return [];
  try {
    final d = jsonDecode(raw);
    if (d is List) return [for (final e in d) if (e is Map) e.cast<String, dynamic>()];
  } catch (_) {}
  return [];
}



/// Called after each of the upgrade's writes (tests stop the upgrade there, as a kill would).
@visibleForTesting
Future<void> Function(String write)? debugUpgradeAfterWrite;

Future<void> _wrote(String what) async {
  final hook = debugUpgradeAfterWrite;
  if (hook != null) await hook(what);
}

/// Once, at the first start of a version that keeps every store in one mode (before the node choice
/// is loaded). An earlier version kept these stores in a mode whose entries the plugin moved into the
/// encrypted copy, and whose deletes never reached that copy, so the copy holds records that version
/// had finished or removed. For each trade list, the records in its file mirror (what that version
/// itself read) are the live list; every record only the encrypted copy holds, every encrypted version
/// that differs from the mirror's, and the old single-record key go to [foundAgainKey], which no resume
/// reads, for the person to resume or dismiss. A node choice found in the encrypted copy is dropped,
/// with its credentials, since the person may have reset it; the More screen says so. Placed orders get
/// their file copy, and every store without one gets its marker.
///
/// It runs only where this session may write the secure store ([SecureSession.canWrite]): a value
/// proved the encrypted store open, or nothing is kept at all; and, in a session where a read was
/// refused, only with a wallet open: where the phrase is refused, every record stays where it is until
/// the restore. Every step can run again, so a kill
/// mid-way only repeats it; its last write is a check value in the secure store, and the done flag is
/// set at a later start once that reads back. It never marks itself done in a session whose secure
/// store read entirely empty. It throws when a read it needs is refused; `main` catches that. A value
/// it does not sort that cannot be read (the app lock's setting, another wallet's site pairings) does
/// not stop it in a store proved open: then the site pairings it marks are the open wallet's.
Future<void> oneModeUpgrade() async {
  final prefs = await Prefs.getInstance();
  if (!SecureSession.canWrite || SecureSession.state == SecureState.refused && SecureSession.walletFp == null) {
    storeLog('one-mode upgrade: the secure store is not readable this session - nothing sorted or written');
    return;
  }
  if (prefs.getBool(kOneModeUpgradedKey) == true) {
    if (await kSecureStorage.read(key: kOneModeCheckKey) == kOneModeCheckValue) {
      await reconcileTradeLists();
      return;
    }
    // "Done" without a readable check value in a session whose store opened is not done.
    await prefs.remove(kOneModeUpgradedKey);
  }
  if (await kSecureStorage.read(key: kOneModeCheckKey) == kOneModeCheckValue) {
    await prefs.setBool(kOneModeUpgradedKey, true);
    storeLog('one-mode upgrade: done');
    await reconcileTradeLists();
    return;
  }
  Map<String, String>? all;
  try {
    all = await kSecureStorage.readAll();
  } catch (_) {
    // A value it cannot read, in a store this session may write: a value proved it open, as a store
    // that keeps nothing refuses nothing.
  }
  if (all != null && all.isEmpty) {
    // Nothing to sort, or a store that did not open: never marked done here. A phone that kept
    // nothing at all, outside the secure store either (no preference, no wallet scan store), is a first
    // install.
    if (prefs.getKeys().where((k) => !k.startsWith('ambra.storage.')).isEmpty &&
        !await WalletRepository.anyScanStoreExists()) {
      await prefs.setBool(kOneModeFromStartKey, true);
      storeLog('one-mode upgrade: a first install - nothing to sort');
    }
    return;
  }
  if (prefs.getBool(kOneModeFromStartKey) != true) {
    for (final l in kTradeLists) {
      await _upgradeList(l.list, l.legacy);
    }
    await _seedPlacedMirror();
    await _setAsideChannelMoves();
    await _markCrossChainCameBack();
    // The notice before the deletes, so a kill between them cannot lose it.
    final nodeHeld = <SecureKey>[];
    for (final k in kNodeKeys) {
      final v = await kSecureStorage.read(key: k);
      if (v != null) nodeHeld.add(k);
      if (v != null && v.isNotEmpty && prefs.getBool(kNodeResetByUpdateKey) != true) {
        await prefs.setBool(kNodeResetByUpdateKey, true);
        await _wrote('node notice');
      }
    }
    for (final k in nodeHeld) {
      await kSecureStorage.delete(key: k);
      await _wrote('delete $k');
    }
    if (nodeHeld.isNotEmpty) storeLog('one-mode upgrade: a node choice from the earlier version was dropped');
    // The site pairings, by the keys the store lists; where it cannot list them, the open wallet's.
    final fp = SecureSession.walletFp;
    final siteKeys = all == null
        ? [kSitesKeys.of('default'), if (fp != null) kSitesKeys.of(fp)]
        : [
            for (final k in all.keys)
              if (k.startsWith(kSitesKeys.start)) kSitesKeys.of(k.substring(kSitesKeys.start.length)),
          ];
    final markerKeys = [...kMarkedStoreKeys, ...siteKeys];
    for (final k in markerKeys) {
      final v = await kSecureStorage.read(key: k);
      await SecureMarkers.set(k.name, v != null && v.isNotEmpty && _decodeHolds(v));
      await _wrote('marker $k');
    }
  }
  await kSecureStorage.write(key: kOneModeCheckKey, value: kOneModeCheckValue);
  await _wrote('check');
  storeLog('one-mode upgrade: sorted - done once the check reads back at the next start');
}

/// Whether a stored value holds anything: a non-empty list, or any other JSON value.
bool _decodeHolds(String raw) {
  try {
    final d = jsonDecode(raw);
    return d is List ? d.isNotEmpty : d != null;
  } catch (_) {
    return true; // undecodable is still something: never treat it as empty
  }
}

/// The channel moves an earlier version kept: acted on without a tap at every start (the move is
/// driven), so every one is set aside, to be resumed or dismissed by the person.
Future<void> _setAsideChannelMoves() async {
  final raw = await kSecureStorage.read(key: kChannelMovesKey);
  if (raw == null || raw.isEmpty) return;
  final moves = _decodeMaps(raw);
  if (moves.isNotEmpty) {
    final kept = _decodeMaps(await kSecureStorage.read(key: foundAgainKey(kChannelMovesKey)));
    final keys = {for (final r in kept) _entryKey(r)};
    for (final r in moves) {
      if (keys.add(_entryKey(r))) kept.add(r);
    }
    await kSecureStorage.write(key: foundAgainKey(kChannelMovesKey), value: jsonEncode(kept));
    await _wrote('found again $kChannelMovesKey');
    storeLog('one-mode upgrade: ${moves.length} channel move(s) set aside as found again');
  } else if (_entryCountOf(raw) < 0) {
    storeLog('one-mode upgrade: the channel moves are undecodable - left as they are');
    return;
  }
  await kSecureStorage.delete(key: kChannelMovesKey);
  await _wrote('delete $kChannelMovesKey');
}

int _entryCountOf(String raw) => TradeListStore._entryCount(raw);

/// The cross-chain swap an earlier version kept only shows until a tap: it stays, and says it came
/// back with the update.
Future<void> _markCrossChainCameBack() async {
  final raw = await kSecureStorage.read(key: kCrossChainKey);
  if (raw == null || raw.isEmpty) return;
  try {
    final d = jsonDecode(raw);
    if (d is Map && d['cameBack'] != true) {
      await kSecureStorage.write(key: kCrossChainKey, value: jsonEncode({...d, 'cameBack': true}));
      await _wrote('came back $kCrossChainKey');
    }
  } catch (_) {}
}

/// [WalletRepository.setUpAgain]: every file copy is set aside ([TradeListStore.kept]), adopted by
/// nothing; each record is listed for the person and resumed only by their tap, into the wallet it
/// belongs to ([belongsToWallet]). Kept before the live copy is removed, so a kill loses nothing.
Future<void> setAsideAllCopies() async {
  for (final k in kCopiedLists) {
    final records = _decodeMaps(await TradeListStore.mirror.read(k.name));
    if (records.isEmpty) continue;
    await _keep(k.name, records);
    await TradeListStore.mirror.delete(k.name);
    storeLog('set up again: ${records.length} record(s) of "$k" set aside');
  }
}

Future<void> _keep(String listKey, List<Map<String, dynamic>> records) async {
  final kept = _decodeMaps(await TradeListStore.kept.read(listKey));
  final keys = {for (final r in kept) _entryKey(r)};
  for (final r in records) {
    if (keys.add(_entryKey(r))) kept.add(r);
  }
  await TradeListStore.kept.write(listKey, jsonEncode(kept));
}

/// At a healthy start with a wallet open, and when a wallet is set: a live record that carries no owner
/// (written before owners were recorded) gets the open wallet's fingerprint only when a key in it proves
/// it is this wallet's ([belongsToWallet]); every other one, and every record another wallet's owner is
/// written in, is set aside as found again, where only the person's tap resumes it, into the wallet it
/// belongs to. A wallet removed from this phone thus never hands its records to the next one, and they
/// are listed as that wallet's instead of as trades in progress. A list that cannot be read is left alone.
Future<void> stampOwners({String? phrase}) async {
  final fp = SecureSession.walletFp;
  if (fp == null || !SecureSession.canWrite) return;
  phrase ??= await openPhrase();
  if (phrase == null || HiddenAssets.fingerprintOf(phrase) != fp) return;
  // Every record store the registry names in the secure store, each by how it is kept.
  for (final e in kSecureRecords) {
    if (e.fileCopy) {
      await _sortList(e.records, fp, phrase);
    } else if (e.handle == kChannelMovesKey) {
      await _sortChannelMoves(fp, phrase);
    } else if (e.handle == kCrossChainKey) {
      await _sortCrossChain(fp, phrase);
    } else {
      throw StateError('"${e.key}" is in the registry, and the stamping does not sort it');
    }
  }
}

/// [stampOwners] for a list with a file copy: both copies are written with what stays live.
Future<void> _sortList(RecordsKey k, String fp, String phrase) async {
  String? raw;
  try {
    raw = await kSecureStorage.read(key: k);
  } catch (_) {
    return;
  }
  final records = _decodeMaps(raw);
  if (records.isEmpty || records.every((r) => r['wfp'] == fp)) return;
  final live = <Map<String, dynamic>>[];
  final aside = <Map<String, dynamic>>[];
  for (final r in records) {
    if (r['wfp'] == fp) {
      live.add(r);
    } else if (r['wfp'] != null) {
      aside.add(r); // another wallet's: listed as that wallet's, resumed once it is restored
    } else if (await belongsToWallet(k, r, phrase)) {
      live.add(r..['wfp'] = fp);
    } else {
      aside.add(r);
    }
  }
  // The found-again list first, so a kill after it loses nothing.
  if (aside.isNotEmpty) await _addFoundAgain(k, aside);
  if (live.isEmpty) {
    await kSecureStorage.delete(key: k);
    await TradeListStore.mirror.delete(k.name);
  } else {
    final enc = jsonEncode(live);
    await kSecureStorage.write(key: k, value: enc);
    await TradeListStore.mirror.write(k.name, enc);
  }
  storeLog('owners: "$k": ${records.length - aside.length} record(s) this wallet\'s, ${aside.length} set aside');
}

/// [stampOwners] for the channel moves, which keep no file copy: through their own store.
Future<void> _sortChannelMoves(String fp, String phrase) async {
  List<ChannelMove> moves;
  try {
    moves = await ChannelMoveStore.list();
  } catch (_) {
    return;
  }
  for (final mv in moves) {
    final r = mv.toJson();
    if (r['wfp'] == fp) continue;
    if (r['wfp'] == null && await belongsToWallet(kChannelMovesKey, r, phrase)) {
      await ChannelMoveStore.put(ChannelMove.fromJson({...r, 'wfp': fp}), sorting: true);
    } else {
      await _addFoundAgain(kChannelMovesKey, [r]);
      await ChannelMoveStore.remove(mv.id, reason: 'not this wallet\'s: set aside as found again', sorting: true);
    }
  }
}

/// The id of the one cross-chain swap, which carries none of its own.
String crossChainIdOf(Map<String, dynamic> r) => '${r['id'] ?? 'xchain-${r['hashHex'] ?? ''}'}';

/// [stampOwners] for the cross-chain swap: another wallet's is moved out of its slot, so it neither
/// blocks a new one nor can be cleared from this wallet, and is listed as that wallet's.
Future<void> _sortCrossChain(String fp, String phrase) async {
  Map<String, dynamic>? r;
  try {
    final d = jsonDecode(await kSecureStorage.read(key: kCrossChainKey) ?? 'null');
    if (d is Map) r = d.cast<String, dynamic>();
  } catch (_) {
    return;
  }
  if (r == null || r['wfp'] == fp) return;
  if (r['wfp'] == null && await belongsToWallet(kCrossChainKey, r, phrase)) {
    await kSecureStorage.write(key: kCrossChainKey, value: jsonEncode({...r, 'wfp': fp}));
    return;
  }
  await setCrossChainAside(r);
}

/// Moves [r], the cross-chain swap in the slot, to the found-again list (first), then empties the slot.
Future<void> setCrossChainAside(Map<String, dynamic> r) async {
  await _addFoundAgain(kCrossChainKey, [{...r, 'id': crossChainIdOf(r)}]);
  await guardedSecureDelete(kCrossChainKey);
  storeLog('owners: the cross-chain swap ${crossChainIdOf(r)} is not this wallet\'s: set aside');
}

/// Whether [record] of [listKey] is the open wallet's: its owner says so, or, written before owners
/// were recorded, a key in it proves it ([belongsToWallet]).
Future<bool> isOpenWallets(SecureKey listKey, Map<String, dynamic> record) async =>
    await ownerOf(listKey, record) == Owner.mine;

/// Whose a record is, as every reader decides it: the owner filter of resumes and actions, the stores'
/// refusal, the lists set aside and the cards.
enum Owner {
  /// The open wallet's: its stamp says so, or, with no stamp, a key in it derives from the open phrase.
  mine,

  /// Another wallet's: its stamp, or a key in it, shows a different wallet.
  other,

  /// Nothing in it can tell (no stamp, and no key of its kind), or no wallet is open to compare.
  unknown,
}

/// Whose [record] of [listKey] is. The stamp (`wfp`) records a proof already made; with none, the
/// proof is made here, from the record's own keys ([belongsToWallet]). So nothing depends on whether a
/// start got as far as stamping: an earlier version's record is the open wallet's when its keys say so.
///
/// With [phrase], the question is whether it is that phrase's wallet's; without, the open wallet's.
///
/// The stamp and the key are both read: when they disagree (a record stamped as this wallet's whose key
/// shows another, or the reverse), or the proof itself fails, Ambra cannot tell.
Future<Owner> ownerOf(SecureKey listKey, Map record, {String? phrase}) async {
  final fp = phrase != null ? HiddenAssets.fingerprintOf(phrase) : SecureSession.walletFp;
  final r = record.cast<String, dynamic>();
  phrase ??= await openPhrase();
  final usable = phrase != null && fp != null && HiddenAssets.fingerprintOf(phrase) == fp;
  final proof = usable ? await keyProof(listKey, r, phrase) : null;
  final stamp = record['wfp'];
  // Only a well-formed fingerprint is a stamp; anything else in its place tells nothing.
  if (stamp is String && _fingerprintShape.hasMatch(stamp)) {
    final stampMine = stamp.toLowerCase() == fp;
    if (proof == null || proof == stampMine) return stampMine ? Owner.mine : Owner.other;
    return Owner.unknown; // the stamp and the key disagree
  }
  if (proof == null) return Owner.unknown;
  return proof ? Owner.mine : Owner.other;
}

final _fingerprintShape = RegExp(r'^[0-9a-f]{16}$', caseSensitive: false);

/// The sentence for a record that is not the open wallet's.
String refusalFor(Owner o) => o == Owner.other ? kNotThisWalletsRecord : kOwnerUnknownRecord;

/// The open wallet's phrase, or null.
Future<String?> openPhrase() async {
  try {
    return await WalletRepository.instance.readMnemonic();
  } catch (_) {
    return null;
  }
}

/// Adds [records] to [listKey]'s found-again list, once each (by id and content).
Future<void> _addFoundAgain(RecordsKey listKey, List<Map<String, dynamic>> records) async {
  final kept = _decodeMaps(await kSecureStorage.read(key: foundAgainKey(listKey)));
  final keys = {for (final r in kept) _entryKey(r)};
  for (final r in records) {
    if (keys.add(_entryKey(r))) kept.add(r);
  }
  await kSecureStorage.write(key: foundAgainKey(listKey), value: jsonEncode(kept));
}

/// The ids in [listKey] that are not the open wallet's: written by another wallet, or carrying no
/// owner. No resume drives them, automatic or the person's.
Future<Set<String>> idsNotThisWallets(SecureKey listKey) async {
  final phrase = await openPhrase();
  return {
    for (final r in _decodeMaps(await kSecureStorage.read(key: listKey)))
      if (await ownerOf(listKey, r, phrase: phrase) != Owner.mine) '${r['id'] ?? ''}',
  };
}

/// Refuses to act on record [id] of [listKey] when it is another wallet's ([idsNotThisWallets]): every
/// action that takes a stored record and acts on it calls this first, as every resume filters its
/// records. A record not in the list (one being created) passes.
Future<void> requireThisWallets(SecureKey listKey, String id) async {
  for (final r in _decodeMaps(await kSecureStorage.read(key: listKey))) {
    if ('${r['id'] ?? ''}' != id) continue;
    final o = await ownerOf(listKey, r);
    if (o == Owner.mine) return;
    storeLog('"$listKey": record $id is not the open wallet\'s (${o.name}) - not acted on');
    throw StateError(refusalFor(o));
  }
}

/// [records] without those [idsNotThisWallets] names, saying what was skipped.
Future<List<T>> onlyThisWallets<T>(SecureKey listKey, List<T> records, String Function(T) id) async {
  if (records.isEmpty) return records;
  final others = await idsNotThisWallets(listKey);
  if (others.isEmpty) return records;
  final mine = [for (final r in records) if (!others.contains(id(r))) r];
  if (mine.length < records.length) {
    storeLog('"$listKey": ${records.length - mine.length} record(s) of another wallet skipped');
  }
  return mine;
}

/// Whether [record] of [listKey] belongs to the wallet of [phrase]: its owner's fingerprint when it
/// carries one; otherwise (written before owners were recorded) a key in it that derives from the
/// phrase. A Lightning trade carries no such key, and locked nothing on the phone.
Future<bool> belongsToWallet(SecureKey listKey, Map<String, dynamic> record, String? phrase) async =>
    phrase != null && phrase.isNotEmpty && await ownerOf(listKey, record, phrase: phrase) == Owner.mine;

/// Whether a key in [record] of [listKey] derives from [phrase]: true or false; null when its kind
/// carries no such key, the record has none of its keys, or the derivation fails (then Ambra cannot
/// tell from the key).
Future<bool?> keyProof(SecureKey listKey, Map<String, dynamic> record, String phrase) async {
  if (listKey == kLnTakesKey || ownerUnknown(listKey, {...record}..remove('wfp'))) return null;
  try {
    return await _keyDerives(listKey, record, phrase);
  } catch (_) {
    return null;
  }
}

/// Public keys derived from a phrase, kept per wallet (by fingerprint) for the life of the app: the
/// proof runs on every record a screen shows, and each derivation starts again from the phrase.
final Map<String, Map<String, String>> _derivedKeys = {};

Future<String> _derived(String phrase, String name, FutureOr<String> Function() derive) async {
  final keys = _derivedKeys.putIfAbsent(HiddenAssets.fingerprintOf(phrase), () => {});
  return keys[name] ??= (await derive()).toLowerCase();
}

Future<bool?> _keyDerives(SecureKey listKey, Map<String, dynamic> record, String phrase) async {
  String low(Object? v) => '${v ?? ''}'.toLowerCase();
  Future<String> seq() => _derived(phrase, 'seqClaim', () => core.xchainSeqClaimPubkey(mnemonic: phrase));
  Future<String> btcClaim() => _derived(phrase, 'btcClaim', () => core.xchainBtcClaimPubkey(mnemonic: phrase));
  Future<String> btcRefund() => _derived(phrase, 'btcRefund', () => core.xchainBtcRefundPubkey(mnemonic: phrase));
  // A node key is compared as the public key it names ([sameNodeKey]): null when the record has none of
  // that kind, or one that is not a key.
  Future<bool?> ownBtcNode(Object? key) async => low(key).isEmpty
      ? null
      : sameNodeKey('$key', await _derived(phrase, 'btcNode', () => ownNodeKeyForBtc(phrase)), prefix: 'btc:');
  Future<bool?> ownAssetNode(Object? key, Object? asset) async =>
      low(key).isEmpty || asset is! String || !RegExp(r'^[0-9a-f]{64}$', caseSensitive: false).hasMatch(asset)
      ? null
      : sameNodeKey('$key', await _derived(phrase, 'assetNode:$asset', () => ownNodeKeyForAsset(phrase, asset)),
          prefix: 'seq:$asset:');
  // A field that may name either node (a buy's or a move's `nodeKey`): the record's chain, or else the
  // key's prefix, says which; a key with neither is another wallet's only when it is neither of the
  // wallet's nodes it could be.
  Future<bool?> ownNode(Object? key, Object? asset, {Object? chain}) async {
    final s = low(key);
    if (chain == 'btc' || s.startsWith('btc:')) return ownBtcNode(key);
    if (chain == 'seq' || s.startsWith('seq:')) return ownAssetNode(key, asset);
    final btc = await ownBtcNode(key), seq = await ownAssetNode(key, asset);
    if (btc == true || seq == true) return true;
    return btc == false && seq == false ? false : null;
  }
  // True when any piece of the record proves it this wallet's; otherwise false when one proves it is not;
  // otherwise (only a node key that is not a key) Ambra cannot tell.
  bool? anyProof(List<bool?> proofs) => proofs.contains(true) ? true : proofs.contains(false) ? false : null;
  // Each field is read by its kind ([keyField], [scriptField], [addressField], [sameNodeKey]): the
  // wallet's own key proves the record this wallet's, a well-formed key that differs proves it another
  // wallet's, and an absent, empty or malformed field proves nothing.
  switch (listKey) {
    case kSubswapsKey:
      return anyProof([scriptField(record['legRedeem'], {await seq()}), await ownBtcNode(record['btcNodeKey'])]);
    case kSubBuysKey:
      // The Sequentia shape refunds to the SEQ claim key, the Bitcoin shape to the BTC refund key.
      return anyProof([
        keyField(record['refundPub'], {await seq(), await btcRefund()}),
        await ownNode(record['nodeKey'], record['asset']),
      ]);
    case kSubSellsKey:
      // The claim key: written at `paying`; from `claiming` on it is also in the Bitcoin lock.
      final keys = {await seq(), await btcClaim()};
      final leg = record['btcLeg'];
      return anyProof([
        keyField(record['btcClaimPub'], keys),
        if (leg is Map) keyField(leg['taker_claim_pubkey'] ?? leg['takerClaimPubkey'], keys),
        if (leg is Map) scriptField(leg['redeem_script'] ?? leg['redeemScript'], keys),
      ]);
    case kXrSwapsKey:
      return anyProof([
        keyField(record['takerBtcClaimPub'], {await btcClaim()}),
        keyField(record['takerSeqRefundPub'], {await seq()}),
      ]);
    case kBridgesKey:
      return anyProof([scriptField(record['leg_redeem'], {await seq()}), await ownBtcNode(record['btc_node_key'])]);
    case kPlacedOrdersKey:
      final index = record['makerIndex'];
      if (index is! num) return null;
      final recipe = jsonDecode('${record['preparedJson'] ?? '{}'}');
      if (recipe is! Map) return null;
      final mine = await _derived(phrase, 'maker:${index.toInt()}',
          () async => (await core.covenantMakerAddress(mnemonic: phrase, index: index.toInt())).address);
      return addressField(recipe['maker_recv_address'], mine);
    case kChannelMovesKey:
      return await ownNode(record['nodeKey'], record['asset'], chain: record['chain']);
    case kCrossChainKey:
      return keyField(record['btcRefundPub'], {await btcRefund()});
    default:
      return null; // a Lightning trade: nothing in it derives from the phrase
  }
}

/// Whether a record's node key [recorded] and the wallet's own [own] name the same public key, whatever
/// the spelling. Each is read as an optional [prefix] of its kind (`btc:`, `seq:<asset>:`), then exactly
/// one compressed public key in hexadecimal, in either case, and the keys' bytes are compared. Null when
/// [recorded] is not such a key: Ambra cannot tell from it. The one comparison of node keys in the owner
/// proof ([keyProof]).
bool? sameNodeKey(String recorded, String own, {required String prefix}) {
  final shape = RegExp('^(?:${RegExp.escape(prefix)})?(0[23][0-9a-f]{64})\$', caseSensitive: false);
  String? bytes(String key) => shape.firstMatch(key)?.group(1)!.toLowerCase();
  final a = bytes(recorded), b = bytes(own);
  if (a == null || b == null) return null;
  return a == b;
}

final _keyShape = RegExp(r'^0[23][0-9a-f]{64}$', caseSensitive: false);

/// A field that holds one public key: true when it is one of [own]; false when it is another
/// well-formed key; null when it is absent, empty or not a compressed public key in hexadecimal.
bool? keyField(Object? value, Set<String> own) {
  final s = value is String ? value : '';
  if (!_keyShape.hasMatch(s)) return null;
  return own.contains(s.toLowerCase());
}

/// A field that holds a script: true when it pushes one of [own]; false when it pushes public keys and
/// none of them is [own]; null when it is absent, empty, not a whole script in hexadecimal, or pushes no
/// public key.
bool? scriptField(Object? value, Set<String> own) {
  final pushed = _pushedKeys(value is String ? value : '');
  if (pushed == null || pushed.isEmpty) return null;
  return pushed.any(own.contains);
}

/// The compressed public keys [hex] pushes, in lower-case hexadecimal; null when it is not a whole script.
List<String>? _pushedKeys(String hex) {
  if (hex.isEmpty || hex.length.isOdd || !RegExp(r'^[0-9a-fA-F]+$').hasMatch(hex)) return null;
  final b = [for (var i = 0; i < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)];
  final out = <String>[];
  var i = 0;
  while (i < b.length) {
    final op = b[i++];
    final int n;
    if (op >= 1 && op <= 75) {
      n = op;
    } else if (op >= 0x4c && op <= 0x4e) {
      final width = op == 0x4c ? 1 : op == 0x4d ? 2 : 4;
      if (i + width > b.length) return null;
      var len = 0;
      for (var k = width - 1; k >= 0; k--) {
        len = len << 8 | b[i + k];
      }
      n = len;
      i += width;
    } else {
      continue;
    }
    if (i + n > b.length) return null;
    if (n == 33 && (b[i] == 2 || b[i] == 3)) out.add(hex.substring(i * 2, (i + n) * 2).toLowerCase());
    i += n;
  }
  return out;
}

final _addressShape = RegExp(r'^(?:[a-z]{1,12}1[02-9ac-hj-np-z]{20,120}|[1-9A-HJ-NP-Za-km-z]{25,40})$');

/// A field that holds an address: true when it is [own]; false when it is another well-formed address
/// (bech32, blech32 or base58); null when it is absent, empty or not an address.
bool? addressField(Object? value, String own) {
  final s = value is String ? value : '';
  final lower = s.toLowerCase();
  if (!_addressShape.hasMatch(s) && !(s == s.toUpperCase() && _addressShape.hasMatch(lower))) return null;
  return lower == own.toLowerCase();
}

/// Whether nothing in [record] can tell whose it is: it carries no owner (written before owners were
/// recorded) and none of the keys [belongsToWallet] checks for its kind, such as a sub-asset sale
/// saved before its claim key was recorded. A Lightning trade is not one: it locked nothing.
bool ownerUnknown(SecureKey listKey, Map<String, dynamic> record) {
  final owner = record['wfp'];
  if (owner is String && owner.isNotEmpty) return false;
  bool none(List<String> fields) => fields.every((f) => '${record[f] ?? ''}'.isEmpty);
  switch (listKey) {
    case kSubswapsKey:
      return none(['legRedeem', 'btcNodeKey']);
    case kSubBuysKey:
      return none(['refundPub', 'nodeKey']);
    case kSubSellsKey:
      final leg = record['btcLeg'];
      return none(['btcClaimPub']) &&
          (leg is! Map ||
              '${leg['taker_claim_pubkey'] ?? leg['takerClaimPubkey'] ?? ''}${leg['redeem_script'] ?? leg['redeemScript'] ?? ''}'.isEmpty);
    case kXrSwapsKey:
      return none(['takerBtcClaimPub', 'takerSeqRefundPub']);
    case kBridgesKey:
      return none(['leg_redeem', 'btc_node_key']);
    case kPlacedOrdersKey:
      try {
        final recipe = jsonDecode('${record['preparedJson'] ?? '{}'}');
        return record['makerIndex'] is! num || recipe is! Map || '${recipe['maker_recv_address'] ?? ''}'.isEmpty;
      } catch (_) {
        return true;
      }
    case kChannelMovesKey:
      return none(['nodeKey']);
    case kCrossChainKey:
      return none(['btcRefundPub']);
    default:
      return false;
  }
}

/// Trade lists whose saved value could not be read this session ([SecureSession.unreadable]). Such a
/// list is not driven; the person is told to close and reopen. When it stays unreadable across a phone
/// restart ([FailureLedger], `list:<key>`), they can use its saved copy instead.
class UnreadableLists {
  UnreadableLists._();

  /// At start: tries each copied list once, so a list that cannot be read is known before anything
  /// drives it, and notes it in the failure ledger.
  static Future<void> checkAtStart() async {
    if (!SecureSession.canWrite) return;
    for (final k in kCopiedLists) {
      try {
        await kSecureStorage.read(key: k);
        await FailureLedger.cleared('list:$k');
      } catch (_) {
        await FailureLedger.failed('list:$k');
        storeLog('unreadable: "$k" cannot be read this session');
      }
    }
  }

  /// The lists that cannot be read now, and whether each has earned "use the saved copy".
  static Future<List<({SecureKey listKey, bool earned})>> current() async => [
        for (final k in kCopiedLists)
          if (SecureSession.unreadable.contains(k.name)) (listKey: k, earned: await FailureLedger.earned('list:$k')),
      ];

  /// Moves the unreadable value aside (a copy of the plugin's file is kept first), then sets the list's
  /// file copy aside under the same rule as [setAsideAllCopies].
  static Future<void> useSavedCopy(SecureKey listKey) async {
    if (!await FailureLedger.earned('list:$listKey')) {
      throw StateError('restart the phone first: the list may read again after a restart');
    }
    await kSecureStorage.setAsideUnreadable(listKey);
    SecureSession.unreadable.remove(listKey.name);
    final records = _decodeMaps(await TradeListStore.mirror.read(listKey.name));
    if (records.isNotEmpty) await _keep(listKey.name, records);
    await TradeListStore.mirror.delete(listKey.name);
    await FailureLedger.cleared('list:$listKey');
    storeLog('unreadable: "$listKey" moved aside; its saved copy set aside (${records.length} record(s))');
  }
}

/// At every healthy start once the upgrade is done: each trade list's two copies, compared record by
/// record (by id, never one list over the other). The secure copy, written first, is the live list; a
/// record only the file copy holds, or a version of it that differs, is set aside as found again.
/// Placed orders, which only show until a tap, keep every record from either copy (a funded version
/// over one not funded). Nothing is written when the copies agree.
Future<void> reconcileTradeLists() async {
  for (final l in kTradeLists) {
    await _reconcile(l.list, setAside: true);
  }
  await _reconcile(kPlacedOrdersKey, setAside: false);
}

Future<void> _reconcile(RecordsKey listKey, {required bool setAside}) async {
  final String? secureRaw;
  try {
    secureRaw = await kSecureStorage.read(key: listKey);
  } catch (_) {
    return; // cannot be read this session: left alone, neither copy written
  }
  final mirrorRaw = await TradeListStore.mirror.read(listKey.name);
  if ((secureRaw ?? '') == (mirrorRaw ?? '')) return;
  if ((secureRaw ?? '').isNotEmpty && TradeListStore._entryCount(secureRaw!) < 0) return; // corrupt: its own recovery
  if ((mirrorRaw ?? '').isNotEmpty && TradeListStore._entryCount(mirrorRaw!) < 0) return; // left as it is
  final sec = _decodeMaps(secureRaw);
  final mir = _decodeMaps(mirrorRaw);
  final secById = {for (final r in sec) '${r['id'] ?? ''}': r};
  final live = <Map<String, dynamic>>[...sec];
  final aside = <Map<String, dynamic>>[];
  for (final m in mir) {
    final s = secById['${m['id'] ?? ''}'];
    if (s != null && jsonEncode(s) == jsonEncode(m)) continue;
    if (s != null) {
      // One record, one newest version: the newer is live, the older dropped. When that cannot be
      // told (two versions from before revisions), the secure one stays live and the other is set aside
      // (placed orders keep a funded version over one not funded).
      final n = newerOf(s, m);
      if (n == -1 || (!setAside && n == 0 && '${s['covTxid'] ?? ''}'.isEmpty && '${m['covTxid'] ?? ''}'.isNotEmpty)) {
        live[live.indexOf(s)] = m;
      } else if (n == 0 && setAside) {
        aside.add(m);
      }
    } else if (!setAside) {
      live.add(m);
    } else {
      aside.add(m); // only the file copy holds it: never made live by itself
    }
  }
  if (aside.isNotEmpty) {
    final kept = _decodeMaps(await kSecureStorage.read(key: foundAgainKey(listKey)));
    final keys = {for (final r in kept) _entryKey(r)};
    for (final r in aside) {
      if (keys.add(_entryKey(r))) kept.add(r);
    }
    await kSecureStorage.write(key: foundAgainKey(listKey), value: jsonEncode(kept));
    storeLog('reconcile "$listKey": ${aside.length} record(s) of the file copy set aside as found again');
  }
  final enc = jsonEncode(live);
  if (live.isEmpty) {
    if (secureRaw != null) await kSecureStorage.delete(key: listKey);
    await TradeListStore.mirror.delete(listKey.name);
  } else {
    if (enc != secureRaw) await kSecureStorage.write(key: listKey, value: enc);
    await TradeListStore.mirror.write(listKey.name, enc);
  }
}

/// A record's revision: raised at every write ([TradeListStore.upsert]); 0 on a record written before
/// revisions.
int recordRev(Map r) {
  final v = r['rev'];
  return v is num ? v.toInt() : 0;
}

bool _filled(Object? v) => !(v == null || v == '' || v == false || v == 0 || v == -1 || (v is List && v.isEmpty) || (v is Map && v.isEmpty));

/// Which of two versions of one record is newer: 1 when [a] is, -1 when [b] is, 0 when it cannot be
/// told. The higher revision is newer. Without revisions (records written before them), the version
/// that holds a value in every field the other holds one, and more, is newer. Most trade records only
/// gain values as they move on; three clear one: a sub-asset buy clears a dead Lightning job's id and
/// poll before it re-issues the job, and its count of empty scans; a submarine sell clears its
/// broadcast marks (attempted, when, at which height) before it broadcasts again. Keeping the fuller,
/// older version is harmless in each: the buy's resume finds the job dead and clears it again, the scan
/// count only delays an abandon, and the sell broadcasts again from the marks it would clear.
int newerOf(Map a, Map b) {
  final ra = recordRev(a), rb = recordRev(b);
  if (ra != rb) return ra > rb ? 1 : -1;
  final ka = {for (final e in a.entries) if (e.key != 'rev' && e.key != 'detail' && _filled(e.value)) e.key};
  final kb = {for (final e in b.entries) if (e.key != 'rev' && e.key != 'detail' && _filled(e.value)) e.key};
  if (ka.length > kb.length && ka.containsAll(kb)) return 1;
  if (kb.length > ka.length && kb.containsAll(ka)) return -1;
  return 0;
}

/// One record's identity in a found-again list: its id and its exact content, so two versions of one
/// record are two entries.
String _entryKey(Map<String, dynamic> r) => '${r['id'] ?? ''}#${jsonEncode(r)}';

Future<void> _upgradeList(RecordsKey listKey, SecureKey legacyKey) async {
  final secureRaw = await kSecureStorage.read(key: listKey);
  final mirrorRaw = await TradeListStore.mirror.read(listKey.name);
  final mirrorUnreadable = mirrorRaw != null && mirrorRaw.isNotEmpty && TradeListStore._entryCount(mirrorRaw) < 0;
  if (mirrorUnreadable) {
    // Fail closed: with no readable record of what the earlier version itself read, every encrypted
    // record is set aside. The unreadable file is left as it is.
    storeLog('one-mode upgrade: the mirror of "$listKey" is undecodable - every encrypted record set aside');
  }
  final mirror = mirrorUnreadable ? <Map<String, dynamic>>[] : _decodeMaps(mirrorRaw);
  final liveById = {for (final r in mirror) '${r['id'] ?? ''}': r};
  final found = <Map<String, dynamic>>[];
  var replaced = false;
  for (final r in _decodeMaps(secureRaw)) {
    final m = liveById['${r['id'] ?? ''}'];
    if (m == null) {
      found.add(r); // only in the encrypted copy: set aside, never dropped
    } else if (jsonEncode(m) != jsonEncode(r)) {
      // Two versions of one live record: the newer one is live, the older dropped (it holds nothing
      // the newer lacks); when that cannot be told, the file copy's stays live and the other is set aside.
      switch (newerOf(r, m)) {
        case 1:
          mirror[mirror.indexOf(m)] = r;
          replaced = true;
        case -1:
          break;
        default:
          found.add(r);
      }
    }
  }
  final legacyRaw = await kSecureStorage.read(key: legacyKey);
  if (legacyRaw != null && legacyRaw.isNotEmpty) {
    try {
      final d = jsonDecode(legacyRaw);
      if (d is Map) {
        final m = d.cast<String, dynamic>();
        if ('${m['id'] ?? ''}'.isEmpty) m['id'] = 'legacy-$legacyKey';
        found.add(m);
      }
    } catch (_) {
      storeLog('one-mode upgrade: the old record under "$legacyKey" is undecodable - left in place');
    }
  }
  // (1) The found-again list first, deduplicated by id and content, so a kill after it loses nothing.
  if (found.isNotEmpty) {
    final kept = _decodeMaps(await kSecureStorage.read(key: foundAgainKey(listKey)));
    final keys = {for (final r in kept) _entryKey(r)};
    for (final r in found) {
      if (keys.add(_entryKey(r))) kept.add(r);
    }
    await kSecureStorage.write(key: foundAgainKey(listKey), value: jsonEncode(kept));
    await _wrote('found again $listKey');
    storeLog('one-mode upgrade: ${found.length} record(s) of "$listKey" set aside as found again');
  }
  // (2) The live list is the mirror's (none, when the mirror cannot be read), with the newer version
  // of any record both copies hold; both copies are written with it.
  if (mirror.isEmpty) {
    if (secureRaw != null) {
      await kSecureStorage.delete(key: listKey);
      await _wrote('delete $listKey');
    }
  } else {
    final enc = replaced ? jsonEncode(mirror) : mirrorRaw!;
    if (secureRaw != enc) {
      await kSecureStorage.write(key: listKey, value: enc);
      await _wrote('live $listKey');
    }
    if (replaced) {
      await TradeListStore.mirror.write(listKey.name, enc);
      await _wrote('mirror $listKey');
    }
  }
  // (3) The old single-record key, now set aside, goes.
  if (legacyRaw != null && legacyRaw.isNotEmpty) {
    try {
      if (jsonDecode(legacyRaw) is Map) {
        await kSecureStorage.delete(key: legacyKey);
        await _wrote('delete $legacyKey');
      }
    } catch (_) {}
  }
}

/// Placed orders had no file copy before this version: give every entry its id and write the copy.
Future<void> _seedPlacedMirror() async {
  final raw = await kSecureStorage.read(key: kPlacedOrdersKey);
  final items = _decodeMaps(raw);
  if (items.isEmpty) return;
  for (final r in items) {
    if ('${r['id'] ?? ''}'.isEmpty) r['id'] = '${r['covenantSpkHex'] ?? ''}';
    r['cameBack'] = true; // its row says it came back with the update
  }
  final enc = jsonEncode(items);
  if (enc != raw) {
    await kSecureStorage.write(key: kPlacedOrdersKey, value: enc);
    await _wrote('placed ids');
  }
  await TradeListStore.mirror.write(kPlacedOrdersKey.name, enc);
  await _wrote('placed mirror');
}

/// A record the one-mode upgrade set aside: in the encrypted copy but not in the live list, so the
/// app cannot tell whether it finished.
class FoundAgain {
  const FoundAgain(
      {required this.listKey,
      required this.record,
      this.owned = true,
      this.kept = false,
      this.ownerUnknown = false,
      this.live = false});
  final RecordsKey listKey;
  final Map<String, dynamic> record;

  /// It belongs to the wallet now open ([belongsToWallet]): only then can the person resume it.
  final bool owned;

  /// A copy set aside by "Set up again" ([TradeListStore.kept]), not one found at the update.
  final bool kept;

  /// Nothing in it tells whose it is ([ownerUnknown]): not resumed with any wallet.
  final bool ownerUnknown;

  /// Still in its live list, and not the open wallet's: listed here because no screen shows it.
  final bool live;
  String get id => '${record['id'] ?? ''}';

  /// This entry among the found-again records (two versions of one record are two entries).
  String get entryKey => _entryKey(record);

  /// When the record was made, from the first time field it carries, or null.
  DateTime? get when {
    for (final k in const ['startedMs', 'started_ms', 'createdMs', 'broadcastAt']) {
      final v = record[k];
      final n = v is num ? v.toInt() : int.tryParse('$v');
      if (n == null || n <= 0) continue;
      return DateTime.fromMillisecondsSinceEpoch(n < 100000000000 ? n * 1000 : n);
    }
    return null;
  }
}

/// Why a set-aside record cannot be resumed into the wallet now open.
const kNotThisWalletsRecord =
    "This was saved for another wallet. Restore that wallet's recovery phrase on this phone, then resume it here.";

/// Why a trade is not saved with no wallet open: it would have no owner.
const kNoWalletOpen = 'No wallet is open on this phone, so Ambra saves no trade.';

/// Why a cross-chain swap that was set aside cannot go back now.
const kCrossChainBusy =
    'Another cross-chain swap is in progress on this phone. Finish it first, then resume this one.';

/// For a record nothing in which tells whose it is ([ownerUnknown]).
const kOwnerUnknownRecord =
    'Ambra cannot tell which wallet this trade belongs to: it was saved before Ambra recorded that, and '
    'nothing in it shows. So Ambra does not resume it with any wallet. You can keep it listed, or remove it.';

/// The found-again records: listed for the person, resumed or dismissed one at a time, read by no
/// resume.
class FoundAgainStore {
  FoundAgainStore._();

  /// Every list whose records can be found again: the six trade lists and the channel moves.
  static List<RecordsKey> get listKeys => [for (final e in kSecureRecords) e.records];

  /// The records set aside that their live list does not hold at all: a record whose id is live is
  /// never listed (the live one is its newest version).
  /// Each record is marked with whether it belongs to the wallet now open (only those can be resumed);
  /// [phrase] is that wallet's, read when not given.
  static Future<List<FoundAgain>> all({String? phrase}) async {
    final openFp = SecureSession.walletFp;
    // Live records are listed for the wallet open only, not as another phrase would see them.
    final listLive = openFp != null && (phrase == null || HiddenAssets.fingerprintOf(phrase) == openFp);
    phrase ??= await _openPhrase();
    final out = <FoundAgain>[];
    for (final k in listKeys) {
      final aside = [
        for (final r in _decodeMaps(await _readOrNull(foundAgainKey(k)))) (r, false),
        for (final r in _decodeMaps(await _keptOrNull(k))) (r, true),
      ];
      final live = aside.isEmpty ? const <String>{} : await _liveIds(k);
      for (final (r, kept) in aside) {
        if (live.contains('${r['id'] ?? ''}')) continue;
        final o = await ownerOf(k, r, phrase: phrase);
        out.add(FoundAgain(
            listKey: k, record: r, kept: kept, owned: o == Owner.mine, ownerUnknown: o == Owner.unknown));
      }
      // A live record that is not the open wallet's (the start that sets such records aside may not
      // have run): no screen shows it as this wallet's, so it is listed here, for the wallet open.
      for (final r in listLive ? await _liveRecords(k) : const <Map<String, dynamic>>[]) {
        final o = await ownerOf(k, r, phrase: phrase);
        if (o == Owner.mine) continue;
        out.add(FoundAgain(listKey: k, record: r, live: true, owned: false, ownerUnknown: o == Owner.unknown));
      }
    }
    return out;
  }

  /// A live list that cannot be read lists nothing here: no screen shows it either, and its own
  /// refusal says so where it is used.
  static Future<List<Map<String, dynamic>>> _liveRecords(SecureKey listKey) async {
    final raw = await _readOrNull(listKey);
    if (listKey == kCrossChainKey) {
      final d = raw == null ? null : jsonDecode(raw);
      return [if (d is Map) {...d.cast<String, dynamic>(), 'id': crossChainIdOf(d.cast<String, dynamic>())}];
    }
    return _decodeMaps(raw);
  }

  static Future<String?> _openPhrase() => openPhrase();

  static Future<String?> _keptOrNull(SecureKey listKey) async {
    try {
      return await TradeListStore.kept.read(listKey.name);
    } catch (_) {
      return null;
    }
  }

  static Future<String?> _readOrNull(SecureKey key) async {
    try {
      return await kSecureStorage.read(key: key);
    } catch (_) {
      return null;
    }
  }

  static Future<Set<String>> _liveIds(SecureKey listKey) async {
    final raw = await kSecureStorage.read(key: listKey);
    if (listKey == kCrossChainKey) {
      final d = jsonDecode(raw ?? 'null');
      return {if (d is Map) crossChainIdOf(d.cast<String, dynamic>())};
    }
    return {for (final r in _decodeMaps(raw)) '${r['id'] ?? ''}'};
  }

  static Future<void> _drop(FoundAgain f) async {
    if (f.kept) {
      final kept = _decodeMaps(await TradeListStore.kept.read(f.listKey.name))..removeWhere((r) => _entryKey(r) == f.entryKey);
      if (kept.isEmpty) {
        await TradeListStore.kept.delete(f.listKey.name);
      } else {
        await TradeListStore.kept.write(f.listKey.name, jsonEncode(kept));
      }
      return;
    }
    final kept = _decodeMaps(await kSecureStorage.read(key: foundAgainKey(f.listKey)))
      ..removeWhere((r) => _entryKey(r) == f.entryKey);
    if (kept.isEmpty) {
      await kSecureStorage.delete(key: foundAgainKey(f.listKey));
    } else {
      await kSecureStorage.write(key: foundAgainKey(f.listKey), value: jsonEncode(kept));
    }
  }

  /// Forget [f]: nothing is done with it.
  static Future<void> dismiss(FoundAgain f) async {
    if (f.live) {
      // The person dismissed it, warned that coins can be lost: it leaves its live list.
      if (f.listKey == kCrossChainKey) {
        await guardedSecureDelete(kCrossChainKey);
      } else if (f.listKey == kChannelMovesKey) {
        await ChannelMoveStore.remove(f.id, reason: 'dismissed by the person, not this wallet\'s', sorting: true);
      } else {
        final legacy = kStored.firstWhere((e) => e.handle == f.listKey).legacy!;
        await TradeListStore(listKey: f.listKey, legacyKey: legacy, marked: f.listKey == kPlacedOrdersKey)
            .removeById(f.id, reason: 'dismissed by the person, not this wallet\'s', byPerson: true);
      }
      storeLog('found again: "${f.listKey}" live record ${f.id} dismissed');
      return;
    }
    await _drop(f);
    storeLog('found again: "${f.listKey}" record ${f.id} dismissed');
  }

  /// Put [f] back in its live list (the caller then runs that list's resume). Written to the live list
  /// first, then dropped here, so a crash between the two leaves it in both, never in neither.
  static Future<void> restore(FoundAgain f, {String? phrase}) async {
    // Resume never replaces a live record: the live one is the newest version of it.
    if ((await _liveIds(f.listKey)).contains(f.id)) {
      await _drop(f);
      storeLog('found again: "${f.listKey}" record ${f.id} is already live - not put back');
      return;
    }
    // Only into the wallet it belongs to, checked again now.
    final o = await ownerOf(f.listKey, f.record, phrase: phrase ?? await _openPhrase());
    if (o != Owner.mine) throw StateError(refusalFor(o));
    if (f.listKey == kChannelMovesKey) {
      await ChannelMoveStore.put(ChannelMove.fromJson(f.record));
    } else if (f.listKey == kCrossChainKey) {
      // One cross-chain swap at a time: it goes back only into an empty slot.
      if (await kSecureStorage.read(key: kCrossChainKey) != null) throw StateError(kCrossChainBusy);
      await XchainStore.save(XchainSwapRecord.fromJson(f.record));
    } else if (f.listKey == kPlacedOrdersKey) {
      await PlacedOrders.put(PlacedCovenant.fromJson(f.record));
    } else {
      final legacy = kTradeLists.firstWhere((l) => l.list == f.listKey).legacy;
      await TradeListStore(listKey: f.listKey, legacyKey: legacy).upsert(f.record);
    }
    await _drop(f);
    // The submarine guard counts live records; count again with this one in.
    if (f.listKey == kSubswapsKey) await SubswapStore.loadAll();
    storeLog('found again: "${f.listKey}" record ${f.id} put back to be resumed');
  }
}
