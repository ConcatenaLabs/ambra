// The one way Ambra opens the platform's secure store.
//
// On Android, flutter_secure_storage keeps every entry in one preferences file, in one of two
// modes: encrypted preferences (`encryptedSharedPreferences: true`) or its own cipher over plain
// preferences. A call in the encrypted mode moves every entry of the other mode into the encrypted
// store and removes it from the plain one, and a read in the other mode looks only in the plain
// one. Two modes in one app therefore lose whatever the second mode wrote, as soon as the first
// is used. Every store in the app is built from [kSecureStorage], so there is one mode, and
// `test/secure_store_test.dart` fails if a store is built any other way.
//
// Entries an earlier version wrote in the other mode were already moved into the encrypted store
// under the same names, so they are found again through this one.

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// The secure store: Android encrypted preferences (Keystore-backed), the iOS Keychain readable
/// after the first unlock (so a background task can read it), this device only.
const kSecureStorage = FlutterSecureStorage(
  aOptions: AndroidOptions(encryptedSharedPreferences: true),
  iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device),
);
