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
// one for the rest of the session, where everything reads as empty. A store that wrote a list
// computed from such a read would replace the real one at the next healthy start. So every store
// without a second copy keeps a marker outside the secure store ([SecureMarkers]) saying it holds
// something; an empty read while the marker says otherwise is [SecureStoreUnavailable], and nothing
// is written.

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The secure store: Android encrypted preferences (Keystore-backed), the iOS Keychain readable
/// after the first unlock (so a background task can read it), this device only.
const kSecureStorage = FlutterSecureStorage(
  aOptions: AndroidOptions(encryptedSharedPreferences: true),
  iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device),
);

/// What the app says when it cannot open its secure store and refuses to act on an empty read.
const kSecureStoreUnavailableMessage =
    "Ambra can't open its secure storage right now, so it can't read what it saved on this phone. "
    'Nothing was changed. Close Ambra and open it again; if this keeps happening, restart the phone.';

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
  await kSecureStorage.write(key: key, value: value);
  await SecureMarkers.set(key, holdsSomething);
}

/// Delete [key] and its marker.
Future<void> guardedSecureDelete(String key) async {
  await kSecureStorage.delete(key: key);
  await SecureMarkers.set(key, false);
}
