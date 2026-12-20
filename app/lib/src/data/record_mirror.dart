// record_mirror.dart: the second copy of the two single-record stores that carry a swap's secret or what
// a refund needs: the cross-chain swap record and the moves into Lightning. The trade lists have had such
// a copy for long (FileTradeMirror); these two kept theirs only in secure storage, so a phone that lost its
// keystore key lost them, and a restore from the recovery phrase did not bring them back.
//
// The copy is the same kind of file as the trade lists': app-private documents directory
// (`trade-mirror/<store key>.json`), written synchronously and atomically (temp file, flush, rename) by
// FileTradeMirror, so a stalled lookup never blocks it, and left out of every Android backup and device
// transfer (backup_rules.xml and data_extraction_rules.xml exclude the whole app data). It holds the same
// secrets as the secure store, in the clear: that is the price the trade lists already pay.
//
// WHOSE it is. Records carry no owner, so the file does: an envelope with the fingerprint of the phrase
// that wrote it. A copy is read back only while the open wallet's phrase has that fingerprint, so the same
// phrase restored after a lost keystore finds its swap, and another phrase never reads, adopts or confuses
// it. A phrase that cannot be read means no copy is read (and none is written).
//
// WHEN it is read: only when secure storage gives nothing (no value, or a read that fails). A value that
// is there always wins and is never written over by the copy. A copy that is missing, damaged, not an
// envelope, another wallet's or not a record of the store is ignored, and the secure store's own answer
// (a value, none, or its error) stands.
//
// WHEN it goes: with the record (clear / last move removed), and by [RecordMirror.wipeAll] when the wallet
// is removed, and [RecordMirror.dropForeign] when another phrase becomes the open one.

import 'dart:convert';

import 'package:flutter/services.dart' show MissingPluginException;

import 'package:crypto/crypto.dart';

import 'app_store.dart';
import 'secret_import/value_rule.dart' show StoreNames;
import 'store_log.dart';
import 'trade_slots.dart' show FileTradeMirror, TradeMirrorTarget;

class RecordMirror {
  const RecordMirror(this.key);

  /// The store key; also the file's name.
  final String key;

  /// The mirrored stores.
  static const crossChain = RecordMirror(StoreNames.crossChain);
  static const channelMoves = RecordMirror(StoreNames.channelMoves);
  static const all = [crossChain, channelMoves];

  /// The file target (tests inject an in-memory one). Unlike the trade lists' it is live on Android too:
  /// that is where a keystore is lost.
  static TradeMirrorTarget target = FileTradeMirror();

  /// The fingerprint of the open wallet's phrase, or null when there is none or it cannot be read.
  static Future<String?> Function() ownerOf = _openOwner;

  static Future<String?> _openOwner() async {
    final phrase = await AppStore.instance.read(StoreNames.phrase);
    return phrase == null ? null : ownerOfPhrase(phrase);
  }

  static String? ownerOfPhrase(String phrase) {
    // The same normal form onboarding and ambra_core use, so spacing and case never change the owner.
    final p = phrase.trim().toLowerCase().split(RegExp(r'\s+')).join(' ');
    if (p.isEmpty) return null;
    return sha256.convert(utf8.encode('ambra.record-mirror.v1:$p')).toString();
  }

  Future<String?> _owner() async {
    try {
      return await ownerOf();
    } catch (_) {
      return null;
    }
  }

  /// The value under [key]: secure storage's when it has one; otherwise this wallet's copy when it is a
  /// value [valid] accepts, written back to secure storage when that read did not fail; otherwise what
  /// secure storage said (null, or its error).
  Future<String?> read(bool Function(String) valid) async {
    String? s;
    Object? err;
    try {
      s = await AppStore.instance.read(key);
    } on StoreUnreadable catch (e) {
      if (e.importUnread) rethrow; // an unresolved import entry blocks the store: no copy bypasses it
      err = e;
    } catch (e) {
      err = e;
    }
    if (s != null && s.isNotEmpty) {
      await _backfill(s, valid);
      return s;
    }
    final m = await _copy(valid);
    if (m == null) {
      if (err != null) throw err;
      return s;
    }
    storeLog('ADOPT-FROM-MIRROR for "$key": secure storage yielded ${err != null ? 'a read error' : 'nothing'} '
        'and this wallet\'s copy holds a record');
    if (err == null) {
      try {
        await AppStore.instance.write(key, m);
      } catch (e) {
        storeLog('write-back to secure storage failed for "$key" (the copy is still served): $e');
      }
    }
    return m;
  }

  /// A record that predates the copy (or whose copy is gone, stale or another wallet's) gets its copy now,
  /// while the phrase is readable. Best effort: a healthy read never fails because of it.
  Future<void> _backfill(String s, bool Function(String) valid) async {
    try {
      if (!valid(s)) return;
      if (await _copy(valid) == s) return;
      final owner = await _owner();
      if (owner == null) return;
      await target.write(key, jsonEncode({'v': 1, 'owner': owner, 'value': s}));
      storeLog('mirror copy of "$key" backfilled from secure storage');
    } catch (e) {
      storeLog('mirror backfill failed for "$key": $e');
    }
  }

  Future<String?> _copy(bool Function(String) valid) async {
    try {
      final owner = await _owner();
      if (owner == null) return null;
      final raw = await target.read(key);
      if (raw == null || raw.isEmpty) return null;
      final d = jsonDecode(raw);
      if (d is! Map || d['owner'] != owner) return null;
      final v = d['value'];
      if (v is! String || v.isEmpty || !valid(v)) return null;
      return v;
    } catch (e) {
      storeLog('mirror copy of "$key" not usable: $e');
      return null;
    }
  }

  /// Secure storage first (authoritative; its error propagates), then the copy (best effort).
  Future<void> write(String value) async {
    await AppStore.instance.write(key, value);
    try {
      final owner = await _owner();
      if (owner == null) {
        storeLog('no copy of "$key" written: the open phrase is not readable');
        return;
      }
      await target.write(key, jsonEncode({'v': 1, 'owner': owner, 'value': value}));
    } catch (e) {
      storeLog('mirror write failed for "$key" (secure-storage copy is current): $e');
    }
  }

  /// The copy first (so a stale one can never outlive the record), then secure storage.
  Future<void> delete() async {
    await _dropCopyOrTombstone();
    await AppStore.instance.delete(key);
  }

  /// Removes the copy; when that fails, overwrites it with a cleared marker (never read as a record). When
  /// both fail the error propagates, so secure storage is left alone and nothing is ever resurrected.
  Future<void> _dropCopyOrTombstone() async {
    try {
      await target.delete(key);
    } on MissingPluginException {
      // Host tests with no path_provider plugin have no file mirror to delete or resurrect from.
      return;
    } catch (e) {
      storeLog('mirror delete failed for "$key", writing a cleared marker: $e');
      await target.write(key, jsonEncode({'v': 1, 'cleared': true}));
    }
  }

  Future<void> _dropCopy() async {
    try {
      await target.delete(key);
    } catch (e) {
      storeLog('mirror delete failed for "$key": $e');
    }
  }

  /// Every copy gone: the wallet is removed.
  static Future<void> wipeAll() async {
    for (final m in all) {
      await m._dropCopy();
    }
  }

  /// Every copy that is not the open phrase's is gone. Nothing is touched while the open phrase cannot be
  /// read (a lost keystore: the copy is what a restore will look for).
  static Future<void> dropForeign() async {
    final String? owner;
    try {
      owner = await ownerOf();
    } catch (_) {
      return;
    }
    if (owner == null) return;
    for (final m in all) {
      try {
        final raw = await target.read(m.key);
        if (raw == null) continue;
        Object? d;
        try {
          d = jsonDecode(raw);
        } catch (_) {}
        if (d is Map && d['owner'] == owner) continue;
        await m._dropCopy();
        storeLog('mirror copy of "${m.key}" dropped: not the open wallet\'s');
      } catch (e) {
        storeLog('mirror check failed for "${m.key}": $e');
      }
    }
  }
}
