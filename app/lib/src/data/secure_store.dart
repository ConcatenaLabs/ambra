// The one way Ambra opens the platform's secure store, and the guard against reading it as empty
// when it could not be opened.
//
// On Android, flutter_secure_storage keeps every entry in one preferences file, in one of two
// modes: encrypted preferences (`encryptedSharedPreferences: true`) or its own cipher over plain
// preferences. A call in the encrypted mode moves every entry of the other mode into the encrypted
// store and removes it from the plain one, and a read in the other mode looks only in the plain
// one. Two modes in one app therefore lose whatever the second mode wrote, as soon as the first
// is used. Every store in the app is built from [kSecureStorage], so there is one mode, and
// `test/secure_store_test.dart` fails if anything else in `lib/` touches the plugin.
//
// Entries an earlier version wrote in the other mode were moved into the encrypted store under the
// same names, and so were entries that version had since deleted, because its delete reached only
// the plain copy. `oneModeUpgrade` (trade_slots.dart) sorts those out once, at the first start of
// this version: nothing that version had finished is driven again by itself.
//
// When the encrypted store cannot be opened (a keystore fault), the plugin falls back to the plain
// one for the rest of the session, where everything reads as empty, and where anything written is later
// moved over the newer encrypted value. [StoreFile] and `WalletRepository.load` decide once, at start,
// whether the store opened ([SecureSession]); where it did not, [kSecureStorage] writes nothing. A store that wrote a list
// computed from such a read would replace the real one at the next healthy start. So every store
// without a second copy keeps a marker outside the secure store ([SecureMarkers]) saying it holds
// something; an empty read while the marker says otherwise is [SecureStoreUnavailable], and nothing
// is written. A session found unable to read the store at start ([SecureSession]) writes none of them.

import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';
import 'prefs.dart';
import 'stored_registry.dart';
export 'stored_registry.dart' show kOneModeUpgradedKey, kOneModeFromStartKey, kOneModeCheckKey;

/// The plugin, in its one mode: Android encrypted preferences (Keystore-backed), the iOS Keychain
/// readable after the first unlock (so a background task can read it), this device only.
const _plugin = FlutterSecureStorage(
  aOptions: AndroidOptions(encryptedSharedPreferences: true),
  iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device),
);

/// The secure store every store in the app uses. It writes nothing in a session whose encrypted
/// store did not open ([SecureSession]): such a write would land in the plugin's plain store, and the
/// plugin would later move it over the newer encrypted value.
const kSecureStorage = SecureStore._();

class SecureStore {
  const SecureStore._();

  AndroidOptions get aOptions => _plugin.aOptions;

  /// A read the plugin refuses marks [key] unreadable for the session ([SecureSession.unreadable]).
  Future<String?> read({required SecureKey key}) => _read(key.name);

  Future<String?> _read(String name) async {
    try {
      final v = await _plugin.read(key: name);
      // Read now: it is known again, so a write computed from it loses nothing.
      SecureSession.unreadable.remove(name);
      return v;
    } catch (_) {
      SecureSession.unreadable.add(name);
      throw SecureStoreUnavailable(name, unreadable: true);
    }
  }

  Future<bool> containsKey({required SecureKey key}) => _plugin.containsKey(key: key.name);

  /// Every entry, by name.
  Future<Map<String, String>> readAll() => _plugin.readAll();

  Future<void> write({required SecureKey key, required String? value}) async {
    _refuse(key.name);
    await _plugin.write(key: key.name, value: value);
  }

  Future<void> delete({required SecureKey key}) => _delete(key.name);

  Future<void> _delete(String name) async {
    _refuse(name);
    await _plugin.delete(key: name);
  }

  /// The value under [name], a key found in the store ([readAll]) rather than named in code; with
  /// [remove], the entry is removed instead. Nothing is ever written through this.
  Future<String?> readBack(String name, {bool remove = false}) async {
    if (!remove) return _read(name);
    await _delete(name);
    return null;
  }

  /// A recovery phrase the person set (restored or created): it is not computed from any read, so it
  /// may be written over a phrase that could not be read. Nothing is written where the store did not open.
  Future<void> writePhrase({required SecureKey key, required String value}) async {
    if (!SecureSession.canWrite) throw SecureStoreUnavailable(key.name);
    await _plugin.write(key: key.name, value: value);
    SecureSession.unreadable.remove(key.name);
  }

  /// Nothing is written where the store did not open, nor from the background job; and a value that
  /// could not be read this session is never written over or deleted.
  static void _refuse(String key) {
    if (!SecureSession.canWrite) throw SecureStoreUnavailable(key);
    if (SecureSession.unreadable.contains(key)) throw SecureStoreUnavailable(key, unreadable: true);
  }

  /// The way out for one value that stays unreadable ([UnreadableLists.useSavedCopy]): the plugin's
  /// backup copy and then its file are copied aside (kept, each under its own name), and only then is
  /// that one entry removed from the store. While an earlier write is still being applied the main file
  /// can be half written, and the value's only whole copy is in the backup, which the plugin then
  /// deletes: so the backup is copied first, and if a copy of either file that exists cannot be made,
  /// nothing is removed.
  Future<void> setAsideUnreadable(SecureKey key) async {
    if (!SecureSession.canWrite) throw SecureStoreUnavailable(key.name);
    final path = await StoreFile.path();
    if (path != null) {
      final stamp = utcStamp();
      for (final p in ['$path.bak', path]) {
        if (!File(p).existsSync()) continue;
        try {
          File(p).copySync('$p.kept-${key.name}-$stamp');
        } catch (_) {
          throw SecureStoreUnavailable(key.name, unreadable: true);
        }
      }
    }
    await _plugin.delete(key: key.name);
  }
}

/// A UTC time stamp for file names.
String utcStamp() => DateTime.now().toUtc().toIso8601String().replaceAll(RegExp(r'[^0-9T]'), '');

/// What the plugin's own file says about this session, read once at start (Android; elsewhere
/// unknown). The plugin keeps both of its modes in one preferences file
/// (`FlutterSecureStorage.java:32`, `:156`) and prefixes every key it stores (`:30`, `:68-70`). In its
/// plain mode a name is stored as `<prefix>_<key>`; in its encrypted mode the whole name is
/// encrypted and stored as base64, beside the two keyset entries of androidx security-crypto. Its
/// `readAll` returns only the names that carry the prefix once read (`:85-104`), so in a session
/// where the encrypted store did not open it returns the plain entries alone, and none of the
/// encrypted ones.
enum StoreFileVerdict {
  /// Encrypted entries are on disk and the plugin returned none of them.
  didNotOpen,

  /// The plugin returned something the plain entries do not explain, or nothing encrypted is on disk.
  opened,

  /// The file is missing or unreadable, or holds a name of a form not recognised: no verdict.
  unknown,
}

/// What the plugin's file holds ([StoreFile.read]).
class StoreReading {
  const StoreReading(
      {required this.encrypted, required this.plain, required this.known, this.entries = const {}, this.backup = false});

  /// How many encrypted entries it holds.
  final int encrypted;

  /// The keys its plain entries are under.
  final Set<String> plain;

  /// Every name in it is of a known form.
  final bool known;

  /// Each encrypted entry's stored text, by its (encrypted) name.
  final Map<String, String> entries;

  /// A backup copy (`.bak`) is beside the main file: a write is still being applied, or was cut off.
  final bool backup;
}

class StoreFile {
  StoreFile._();

  /// The plugin's file name and key prefix (`FlutterSecureStorage.java:32`, `:30`). A test reads them
  /// from the plugin source the build uses, and fails if a plugin upgrade changes them.
  static const fileName = 'FlutterSecureStorage';
  static const keyPrefix = 'VGhpcyBpcyB0aGUgcHJlZml4IGZvciBhIHNlY3VyZSBzdG9yYWdlCg';

  /// androidx security-crypto's keyset entries (`EncryptedSharedPreferences`), and the plugin's cipher
  /// choice entries (`StorageCipherFactory.java:46-48`): neither is a stored value.
  static const keysetNames = {
    '__androidx_security_crypto_encrypted_prefs_key_keyset__',
    '__androidx_security_crypto_encrypted_prefs_value_keyset__',
  };
  static const algorithmNames = {'FlutterSecureSAlgorithmKey', 'FlutterSecureSAlgorithmStorage'};

  /// Where the file is: `<data>/shared_prefs/FlutterSecureStorage.xml` (tests point it elsewhere).
  static Future<String?> Function() path = () async {
    if (!Platform.isAndroid) return null;
    return '${(await getApplicationSupportDirectory()).parent.path}/shared_prefs/$fileName.xml';
  };

  static final _entry = RegExp(r'<(string|boolean|int|long|float|set)\s+name="([^"]*)"');
  static final _base64 = RegExp(r'^[A-Za-z0-9+/]+={0,2}$');

  static String _unescape(String s) => s
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&amp;', '&');

  /// What one text of the plugin's file holds: its encrypted entries' count, its plain entries' keys,
  /// every entry's stored text by name, and whether every name in it is of a known form. Null when
  /// [xml] is not a whole preferences file.
  static StoreReading? parse(String xml) {
    final t = xml.trim();
    if (!(t.contains('<map>') && t.contains('</map>')) && !t.contains('<map />') && !t.contains('<map/>')) {
      return null;
    }
    var encrypted = 0;
    var known = true;
    final plain = <String>{};
    final entries = <String, String>{};
    for (final m in _entry.allMatches(t)) {
      final name = _unescape(m.group(2)!);
      if (keysetNames.contains(name) || algorithmNames.contains(name)) continue;
      if (name.startsWith('${keyPrefix}_')) {
        plain.add(name.substring(keyPrefix.length + 1));
      } else if (_base64.hasMatch(name) && name.length >= 16) {
        encrypted++;
        final end = t.indexOf('<', m.end);
        entries[name] = end < 0 ? '' : t.substring(m.end, end);
      } else {
        known = false; // a name of no known form
      }
    }
    return StoreReading(encrypted: encrypted, plain: plain, known: known, entries: entries);
  }

  /// The plugin's file, read in one place: every reader of it goes through here. Android writes the
  /// file by first moving the old one to `.bak`, and at its next load restores from that backup
  /// whenever one exists. So the backup always counts, and a backup that cannot be read or is not a
  /// whole preferences file leaves the whole reading unknown. Beside a backup, a main file that is not
  /// whole is the write it interrupted, which Android drops; a whole one counts too, as the plugin may
  /// have loaded it already. The reading holds the entries of both. Null where neither file exists, or
  /// the one Android would load cannot be read.
  static StoreReading? read(String p) {
    StoreReading? of(File f) => parse(f.readAsStringSync());
    final main = File(p), backup = File('$p.bak');
    if (backup.existsSync()) {
      final b = of(backup);
      if (b == null) return null;
      final m = main.existsSync() ? of(main) : null;
      if (m == null) return StoreReading(encrypted: b.encrypted, plain: b.plain, known: b.known, entries: b.entries, backup: true);
      return StoreReading(
          encrypted: b.encrypted + m.encrypted,
          plain: {...b.plain, ...m.plain},
          known: b.known && m.known,
          entries: {...m.entries, ...b.entries},
          backup: true);
    }
    return main.existsSync() ? of(main) : null;
  }

  static StoreReading? _readOrNull(String p) {
    try {
      return read(p);
    } catch (_) {
      return null;
    }
  }

  /// How long a write is waited for, from the moment the plugin's write call returns, measured by a
  /// stopwatch in the app ([landed], [durable]), and how often the file is read meanwhile.
  @visibleForTesting
  static Duration landingWait = const Duration(seconds: 3);
  @visibleForTesting
  static Duration landingPoll = const Duration(milliseconds: 50);

  /// The file now, once no backup is beside the main file (an earlier write still being applied), or
  /// as it is after [landingWait]. Null where the platform keeps no plain store or nothing is there.
  static Future<StoreReading?> snapshot() async {
    final p = await path();
    if (p == null) return null;
    final watch = Stopwatch()..start();
    var r = _readOrNull(p);
    while (r != null && r.backup && watch.elapsed < landingWait) {
      await Future<void>.delayed(landingPoll);
      r = _readOrNull(p);
    }
    return r;
  }

  /// An encrypted entry that is new or changed since [before].
  static bool _changed(StoreReading? before, StoreReading now) =>
      now.entries.entries.any((e) => before?.entries[e.key] != e.value);

  /// After the first write ([key]) to a store not proven open: whether it reached the disk in the
  /// encrypted store, so that the store is proven open as at a start. True where the platform keeps no
  /// plain store. False at once when [key] shows as a plain entry; true when a whole file with no backup
  /// beside it shows a new or changed encrypted entry since [before], and still does when read again
  /// after [settle]; false when neither shows within [landingWait].
  static Future<bool> landed(String key, StoreReading? before) async {
    final p = await path();
    if (p == null) return true;
    bool ok(StoreReading? r) => r != null && !r.backup && !r.plain.contains(key) && _changed(before, r);
    final watch = Stopwatch()..start();
    while (watch.elapsed < landingWait) {
      final r = _readOrNull(p);
      if (r != null && r.plain.contains(key)) return false;
      if (ok(r)) {
        await Future<void>.delayed(settle);
        return ok(_readOrNull(p));
      }
      await Future<void>.delayed(landingPoll);
    }
    return false;
  }

  /// Whether a write has become durable: Android writes the file by renaming the main file to `.bak`,
  /// writing the new main file, syncing it, and only then deleting `.bak`, and at its next load a
  /// `.bak` that exists replaces the main file. So a write is durable once a whole main file with NO
  /// backup beside it shows a new or changed encrypted entry since [before]. True where the platform
  /// keeps no plain store (its writes are not queued); false when that does not show within
  /// [landingWait].
  static Future<bool> durable(StoreReading? before) async {
    final p = await path();
    if (p == null) return true;
    final watch = Stopwatch()..start();
    while (watch.elapsed < landingWait) {
      final r = _readOrNull(p);
      if (r != null && !r.backup && _changed(before, r)) return true;
      await Future<void>.delayed(landingPoll);
    }
    return false;
  }

  /// The verdict from the file's reading ([read]; null when it could not be read) and the keys the
  /// plugin's `readAll` returned this session.
  static StoreFileVerdict verdict(StoreReading? r, Set<String> returned) {
    if (r == null || !r.known) return StoreFileVerdict.unknown;
    // Neither the main file nor its backup holds an encrypted entry: nothing encrypted could be missed.
    if (r.encrypted == 0) return StoreFileVerdict.opened;
    return returned.every(r.plain.contains) ? StoreFileVerdict.didNotOpen : StoreFileVerdict.opened;
  }

  /// Reads the file and decides. Call once at start, after the plugin's first read and before any
  /// write of the session.
  /// The plugin writes with `apply()`, so its own move of plain entries into the encrypted store
  /// reaches the disk a moment after its first read. While plain entries are on disk, the file is read
  /// again after [settle]; if they are still moving, there is no verdict.
  @visibleForTesting
  static Duration settle = const Duration(milliseconds: 400);

  static Future<StoreFileVerdict> check(Set<String> returned) async {
    try {
      final p = await path();
      if (p == null) return StoreFileVerdict.unknown;
      final first = read(p);
      if (first != null && first.plain.isNotEmpty) {
        await Future<void>.delayed(settle);
        final second = read(p);
        if (second == null || second.encrypted != first.encrypted || !_sameSet(second.plain, first.plain)) {
          return StoreFileVerdict.unknown; // the plugin's own move is still reaching the disk
        }
      }
      return verdict(first, returned);
    } catch (_) {
      return StoreFileVerdict.unknown;
    }
  }

  /// The keys the plugin's plain store holds an entry under: the names `<prefix>_<key>` in its file
  /// ([read]), whatever else the file holds. Empty where the platform keeps no plain store ([path] is
  /// null: only the Android plugin falls back to one). Null where the file cannot be read: then no
  /// value proves the encrypted store open.
  /// Read after the plugin's first call of the session and before any write. An older copy holds more
  /// plain entries, never fewer, as until the app writes the plugin only removes them (its move into
  /// the encrypted store). While plain entries are on disk, the file is read again after [settle], so a
  /// move still reaching the disk is seen.
  /// Whether the plugin's file is there at all: its main file or its backup exists. False where the
  /// path is unknown. "Set up again" renames these files aside, so it can help only where one exists.
  static Future<bool> exists() async {
    try {
      final p = await path();
      return p != null && (File(p).existsSync() || File('$p.bak').existsSync());
    } catch (_) {
      return false;
    }
  }

  static Future<Set<String>?> plainNames() async {
    try {
      final p = await path();
      if (p == null) return const {};
      final first = read(p)?.plain;
      if (first == null || first.isEmpty) return first;
      await Future<void>.delayed(settle);
      return read(p)?.plain;
    } catch (_) {
      return null;
    }
  }

  static bool _sameSet(Set<String> a, Set<String> b) => a.length == b.length && a.containsAll(b);
}

/// What the app says when it cannot open its secure store and refuses to act on an empty read.
const kSecureStoreUnavailableMessage =
    "Ambra can't read its secure storage in this session, so it changes nothing it saved on this phone. "
    'Close Ambra and open it again; if this keeps happening, restart the phone.';

/// Every preference the secure layer keeps outside the store starts with one of these, and
/// [clearSecureLayerPrefs] clears them all (a test fails on a key outside them).
const kSecureLayerPrefixes = ['ambra.storage.', 'ambra.secureHas.'];

/// Clears everything the secure layer keeps outside the store: the wallet marker, the upgrade's
/// flags, the failure ledger, the presence markers.
Future<void> clearSecureLayerPrefs() async {
  final prefs = await Prefs.getInstance();
  for (final k in prefs.getKeys().toList()) {
    if (kSecureLayerPrefixes.any(k.startsWith)) await prefs.readBack(k, remove: true);
  }
}

/// Failures that persist across starts, by name (`store`, or `list:<key>`). A way out that cannot be
/// undone is earned only by failures in two different boots of this install. Each failure is marked
/// with Android's boot count, which only a phone restart raises, and with when this install was made
/// (`ambra/boot`, `MainActivity.kt`). A history from another install (restored with the app's data)
/// or from a later boot than this one, and any mark not in that form (such as one taken from the
/// clock), never counts. Where Android gives no boot count, the way out is not offered.
class FailureLedger {
  FailureLedger._();

  /// This boot's mark, `i<install time>:b<boot count>`; null where Android does not give both.
  static Future<String?> Function() bootMarker = androidBootMarker;

  static const _boot = MethodChannel('ambra/boot');

  /// The mark from Android (`MainActivity.kt`); null with no boot count or install time, or no channel.
  static Future<String?> androidBootMarker() async {
    try {
      final m = await _boot.invokeMapMethod<String, Object?>('mark');
      final boots = m?['bootCount'];
      final installed = m?['firstInstall'];
      if (boots is int && boots > 0 && installed is int && installed > 0) return 'i$installed:b$boots';
    } catch (_) {}
    return null;
  }

  static PrefKey _key(String name) => kFailureKeys.of(name);

  static ({String install, int boot})? _parse(String? mark) {
    final m = RegExp(r'^i(\d+):b(\d+)$').firstMatch(mark ?? '');
    return m == null ? null : (install: m.group(1)!, boot: int.parse(m.group(2)!));
  }

  /// Notes a failure of [name] at this start; returns whether the way out is now earned.
  static Future<bool> failed(String name) async {
    final prefs = await Prefs.getInstance();
    final marks = prefs.getStringList(_key(name)) ?? const <String>[];
    final now = await bootMarker();
    final next = [...marks, ?now];
    await prefs.setStringList(_key(name), next.length > 10 ? next.sublist(next.length - 10) : next);
    return _earned(next, now);
  }

  static Future<bool> earned(String name) async =>
      _earned((await Prefs.getInstance()).getStringList(_key(name)) ?? const [], await bootMarker());

  /// Failures in at least two different boots of this install, none later than this boot.
  static bool _earned(List<String> marks, String? now) {
    final here = _parse(now);
    if (here == null) return false;
    final boots = {
      for (final m in marks.map(_parse))
        if (m != null && m.install == here.install && m.boot <= here.boot) m.boot,
    };
    return boots.length >= 2;
  }

  static Future<void> cleared(String name) async => (await Prefs.getInstance()).remove(_key(name));
}

/// Written into the secure store ([kOneModeCheckKey]) as the upgrade's last write. The done flag
/// ([kOneModeUpgradedKey]) is set at a later start, once this reads back: the secure store's writes
/// reach the disk later than the flag's. [kOneModeFromStartKey] is set at a first start of this app on
/// a phone where nothing was kept before: there is nothing an earlier version left to sort out.
const kOneModeCheckValue = 'one-mode-1';

/// What this session's secure store is, decided once at start (`WalletRepository.load`), before
/// anything else reads it.
enum SecureState {
  /// No read was refused, and a value proved the store open, or nothing at all is kept.
  healthy,

  /// No read was refused and nothing proved the store open, while something says a store or a
  /// wallet is here: the store may not have opened.
  unavailable,

  /// A read of the secure store threw.
  refused,
}

/// The session's secure store, and whether the session is degraded: then no automatic resume runs,
/// and nothing is written to the stores the one-mode upgrade covers. Every start state, and what the
/// app does in it, is walked by `test/start_states_test.dart`.
class SecureSession {
  SecureSession._();
  static SecureState state = SecureState.healthy;

  /// The one-mode upgrade threw this session (it stays not done, and runs again at the next start).
  static bool upgradeFailed = false;

  /// The background job's engine, which never decides its store: it may read, never write.
  static bool backgroundReadOnly = false;

  /// Keys whose read the plugin refused, until a read of them succeeds: never written or deleted
  /// meanwhile, and their trade lists are not driven.
  static final Set<String> unreadable = {};

  /// The open wallet's fingerprint (a hash of its phrase), stamped into every trade record it writes.
  static String? walletFp;

  /// No automatic resume runs in a degraded session. Where the store opened (a value refused, or the
  /// upgrade failed), the person's own Resume, claim and refund still run, and write.
  static bool get degraded => state != SecureState.healthy || upgradeFailed;

  /// Whether anything may be written to the secure store this session: not where it did not open, not
  /// where a read was refused without proof that it opened ([openedProven]), and not from the
  /// background job.
  static bool get canWrite =>
      state != SecureState.unavailable && (state != SecureState.refused || openedProven) && !backgroundReadOnly;

  /// Whether a value read back at start proved the encrypted store open: a value whose key has no
  /// entry in the plugin's plain store, which therefore could not have come from it
  /// ([WalletRepository.load]). A value whose key has a plain entry is no such proof. A session without
  /// it may be the plugin's plain fallback, so nothing is written there, unless nothing at all is kept.
  static bool openedProven = true;

  /// Whether a resume may run: the person's own ([byPerson]) wherever the store can be written; an
  /// automatic one only in a session that is not degraded.
  static bool mayResume({required bool byPerson}) => canWrite && (byPerson || !degraded);

  /// Throws [SecureStoreUnavailable] where nothing may be written: called before every write to a
  /// store the upgrade covers.
  static void requireWritable(String key) {
    if (!canWrite) throw SecureStoreUnavailable(key);
  }

  /// A new start (tests). The open wallet ([walletFp]) is left to the test harness, which opens one
  /// before every test.
  static void reset() {
    state = SecureState.healthy;
    openedProven = true;
    upgradeFailed = false;
    backgroundReadOnly = false;
    unreadable.clear();
  }
}

/// Said once in a session where the store opened but part of it could not be read: the automatic
/// resumes are off, and the person's own still work.
const kAutoResumePausedMessage =
    'Ambra could not read part of what it saved on this phone, so in this session it is not picking up '
    'your trades by itself. You can still open a trade and finish it yourself.';

/// An empty read of a store whose marker says it holds something: the secure store could not be
/// opened. Nothing may be computed from that read.
class SecureStoreUnavailable implements Exception {
  const SecureStoreUnavailable(this.key, {this.unreadable = false});
  final String key;

  /// The value itself could not be read this session (the store opened).
  final bool unreadable;
  @override
  String toString() => unreadable ? kTradeUnreadableMessage : kSecureStoreUnavailableMessage;
}

/// What the person is told when a trade's saved record cannot be read in this session.
const kTradeUnreadableMessage =
    'Ambra cannot read this trade right now, so it changes nothing about it. Close Ambra and open it '
    'again; if this keeps happening, restart the phone.';

/// Markers, kept in SharedPreferences (outside the secure store), that a secure-store key holds
/// something. They hold no secret: only that a value exists. Each is named by the secure key's name
/// ([kSecureHasKeys]).
class SecureMarkers {
  SecureMarkers._();

  static PrefKey _name(String key) => kSecureHasKeys.of(key);

  static Future<bool> says(String key) async {
    try {
      return (await Prefs.getInstance()).getBool(_name(key)) ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> set(String key, bool present) async {
    final p = await Prefs.getInstance();
    if (present) {
      await p.setBool(_name(key), true);
    } else {
      await p.remove(_name(key));
    }
  }
}

/// Read [key] for a read-modify-write. Throws [SecureStoreUnavailable] when the read is empty but the
/// marker says the key holds something; a non-empty read sets the marker (an install from before the
/// markers learns it here).
Future<String?> guardedSecureRead(SecureKey key) async {
  final v = await kSecureStorage.read(key: key);
  final empty = v == null || v.isEmpty;
  if (empty) {
    if (await SecureMarkers.says(key.name)) throw SecureStoreUnavailable(key.name);
  } else {
    await SecureMarkers.set(key.name, true);
  }
  return v;
}

/// Write [value] under [key]; [holdsSomething] says whether it is more than an empty list.
Future<void> guardedSecureWrite(SecureKey key, String value, {required bool holdsSomething}) async {
  SecureSession.requireWritable(key.name);
  await kSecureStorage.write(key: key, value: value);
  await SecureMarkers.set(key.name, holdsSomething);
}

/// Delete [key] and its marker.
Future<void> guardedSecureDelete(SecureKey key) async {
  SecureSession.requireWritable(key.name);
  await kSecureStorage.delete(key: key);
  await SecureMarkers.set(key.name, false);
}
