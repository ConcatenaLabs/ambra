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
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

  Future<String?> read({required String key}) => _plugin.read(key: key);
  Future<bool> containsKey({required String key}) => _plugin.containsKey(key: key);
  Future<Map<String, String>> readAll() => _plugin.readAll();

  Future<void> write({required String key, required String? value}) async {
    _refuseIfNotOpened(key);
    await _plugin.write(key: key, value: value);
  }

  Future<void> delete({required String key}) async {
    _refuseIfNotOpened(key);
    await _plugin.delete(key: key);
  }

  static void _refuseIfNotOpened(String key) {
    if (SecureSession.state == SecureState.unavailable) throw SecureStoreUnavailable(key);
  }
}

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
  @visibleForTesting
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

  /// The encrypted entries' count and the plain entries' keys, or null when [xml] is not a
  /// preferences file whose every name is of a known form.
  static ({int encrypted, Set<String> plain})? parse(String xml) {
    final t = xml.trim();
    if (!(t.contains('<map>') && t.contains('</map>')) && !t.contains('<map />') && !t.contains('<map/>')) {
      return null;
    }
    var encrypted = 0;
    final plain = <String>{};
    for (final m in _entry.allMatches(t)) {
      final name = _unescape(m.group(2)!);
      if (keysetNames.contains(name) || algorithmNames.contains(name)) continue;
      if (name.startsWith('${keyPrefix}_')) {
        plain.add(name.substring(keyPrefix.length + 1));
      } else if (_base64.hasMatch(name) && name.length >= 16) {
        encrypted++;
      } else {
        return null; // a name of no known form: no verdict
      }
    }
    return (encrypted: encrypted, plain: plain);
  }

  /// The verdict from the file's text ([xml], null when it could not be read) and the keys the
  /// plugin's `readAll` returned this session.
  static StoreFileVerdict verdict(String? xml, Set<String> returned) {
    if (xml == null) return StoreFileVerdict.unknown;
    final f = parse(xml);
    if (f == null) return StoreFileVerdict.unknown;
    if (f.encrypted == 0) return StoreFileVerdict.opened; // nothing encrypted that could be missed
    return returned.every(f.plain.contains) ? StoreFileVerdict.didNotOpen : StoreFileVerdict.opened;
  }

  /// Reads the file and decides. Call once at start, after the plugin's first read and before any
  /// write of the session.
  static Future<StoreFileVerdict> check(Set<String> returned) async {
    try {
      final p = await path();
      if (p == null) return StoreFileVerdict.unknown;
      final f = File(p);
      if (!f.existsSync()) return StoreFileVerdict.unknown;
      return verdict(f.readAsStringSync(), returned);
    } catch (_) {
      return StoreFileVerdict.unknown;
    }
  }
}

/// What the app says when it cannot open its secure store and refuses to act on an empty read.
const kSecureStoreUnavailableMessage =
    "Ambra can't read its secure storage in this session, so it changes nothing it saved on this phone. "
    'Close Ambra and open it again; if this keeps happening, restart the phone.';

/// Set (in SharedPreferences) once the one-mode upgrade's check value has read back at a start.
const kOneModeUpgradedKey = 'ambra.storage.oneModeUpgraded';

/// Written into the secure store as the upgrade's last write. The done flag is set at a later start,
/// once this reads back: the secure store's writes reach the disk later than the flag's.
const kOneModeCheckKey = 'ambra.storage.oneModeCheck';
const kOneModeCheckValue = 'one-mode-1';

/// What this session's secure store is, decided once at start (`WalletRepository.load`), before
/// anything else reads it.
enum SecureState {
  /// The phrase reads, or nothing says a wallet is here and no read was refused.
  healthy,

  /// Something says a wallet is here, and the phrase does not read: the store did not open.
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

  static bool get degraded => state != SecureState.healthy || upgradeFailed;

  /// Throws [SecureStoreUnavailable] in a degraded session: called before every write to a store the
  /// upgrade covers.
  static void requireWritable(String key) {
    if (degraded) throw SecureStoreUnavailable(key);
  }

  /// A new start (tests).
  static void reset() {
    state = SecureState.healthy;
    upgradeFailed = false;
  }
}

/// An empty read of a store whose marker says it holds something: the secure store could not be
/// opened. Nothing may be computed from that read.
class SecureStoreUnavailable implements Exception {
  const SecureStoreUnavailable(this.key);
  final String key;
  @override
  String toString() => kSecureStoreUnavailableMessage;
}

/// Markers, kept in SharedPreferences (outside the secure store), that a secure-store key holds
/// something. They hold no secret: only that a value exists.
class SecureMarkers {
  SecureMarkers._();

  static String _name(String key) => 'ambra.secureHas.$key';

  static Future<bool> says(String key) async {
    try {
      return (await SharedPreferences.getInstance()).getBool(_name(key)) ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> set(String key, bool present) async {
    final p = await SharedPreferences.getInstance();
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
Future<String?> guardedSecureRead(String key) async {
  final v = await kSecureStorage.read(key: key);
  final empty = v == null || v.isEmpty;
  if (empty) {
    if (await SecureMarkers.says(key)) throw SecureStoreUnavailable(key);
  } else {
    await SecureMarkers.set(key, true);
  }
  return v;
}

/// Write [value] under [key]; [holdsSomething] says whether it is more than an empty list.
Future<void> guardedSecureWrite(String key, String value, {required bool holdsSomething}) async {
  SecureSession.requireWritable(key);
  await kSecureStorage.write(key: key, value: value);
  await SecureMarkers.set(key, holdsSomething);
}

/// Delete [key] and its marker.
Future<void> guardedSecureDelete(String key) async {
  SecureSession.requireWritable(key);
  await kSecureStorage.delete(key: key);
  await SecureMarkers.set(key, false);
}
