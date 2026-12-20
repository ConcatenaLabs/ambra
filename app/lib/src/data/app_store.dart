// app_store.dart: the one way the app's stores read and write their secrets.
//
// On Android the values live in Ambra's own store (packages/ambra_secret_store): sealed under a key that
// stays in the phone's keystore, written to the disk before a write returns, one lock across engines and
// processes. Elsewhere (iOS, and the host's tests) they stay in flutter_secure_storage, unchanged.
//
// A read gives the value, or null only when there is no such value. Every other outcome is a
// [StoreUnreadable]: the store did not open, the value is damaged, the import is still running. No caller
// turns it into an empty value, and nothing writes an empty or shorter value over one it could not read:
// a store that cannot read says so, and the screen that shows it says so too.

import 'dart:convert';
import 'dart:io' show Platform;

import 'package:ambra_secret_store/ambra_secret_store.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'secret_import/secret_start.dart' show ImportNames;
import 'secret_import/value_rule.dart' show StoreNames;

/// Why a value could not be read. Never "no value".
class StoreUnreadable implements Exception {
  const StoreUnreadable(this.name, this.why, {this.notReady = false, this.importUnread = false});
  final String name;
  final String why;

  /// The import is running: try again later (the background job does; it is never "no wallet").
  final bool notReady;

  /// An unresolved `import.unread` entry (or an unreadable/malformed `import.unread` list) blocks
  /// reading this record store: mirror recovery must never bypass it.
  final bool importUnread;

  @override
  String toString() => 'StoreUnreadable($name): $why';
}

abstract class AppStore {
  /// The value under [name], or null when there is none; any other outcome throws [StoreUnreadable].
  Future<String?> read(String name);

  /// Writes [value] under [name]; on Android it is on the disk when this returns.
  Future<void> write(String name, String value);

  Future<void> delete(String name);

  /// A value that did not read is renamed aside (kept, never deleted), so the person's new choice can be
  /// written under its name: only on the person's explicit act. Nothing happens where nothing is there.
  Future<void> setAside(String name);

  /// The store every part of the app uses (tests replace it).
  static AppStore instance = Platform.isAndroid ? SecretStoreAppStore() : PluginAppStore();

  /// A record store whose readable entry failed decryption during import (and was not rescued by a plain
  /// file) stays in `import.unread` until resolved: never read as absent.
  static Future<void> _throwIfImportUnread(
    String name, {
    required bool hasLiveValue,
    required Future<String?> Function(String) rawRead,
  }) async {
    if (!StoreNames.recordStoreKeys.contains(name)) return;
    final String? rawUnread;
    try {
      rawUnread = await rawRead(ImportNames.unread);
    } on StoreUnreadable {
      throw StoreUnreadable(name, 'the unread import list could not be read', importUnread: true);
    }
    if (rawUnread == null) return;
    if (rawUnread.isEmpty) {
      throw StoreUnreadable(name, 'the unread import list is malformed', importUnread: true);
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(rawUnread);
    } catch (_) {
      throw StoreUnreadable(name, 'the unread import list does not decode', importUnread: true);
    }
    if (decoded is! List) throw StoreUnreadable(name, 'the unread import list is malformed', importUnread: true);
    for (final item in decoded) {
      if (item is! Map) throw StoreUnreadable(name, 'an unread import entry is malformed', importUnread: true);
      if (item.containsKey('store')) {
        final store = item['store'];
        if (store == null) {
          final stored = item['stored'];
          if (stored is! String || stored.isEmpty) {
            throw StoreUnreadable(name, 'an unread import entry is malformed', importUnread: true);
          }
          continue;
        }
        if (store is! String || store.isEmpty) {
          throw StoreUnreadable(name, 'an unread import entry is malformed', importUnread: true);
        }
        if (store == name) throw StoreUnreadable(name, 'the import could not read it', importUnread: true);
        continue;
      }
      if (item['esp'] == true || item['moved'] == true) continue;
      final stored = item['stored'];
      if (stored is! String || stored.isEmpty) {
        throw StoreUnreadable(name, 'an unread import entry is malformed', importUnread: true);
      }
      if (!stored.startsWith(StoreNames.readablePrefix) &&
          !StoreNames.recordStoreKeys.contains(stored) &&
          !StoreNames.tradeLists.containsValue(stored)) {
        continue;
      }
      final key = stored.startsWith(StoreNames.readablePrefix) ? stored.substring(StoreNames.readablePrefix.length) : stored;
      final target = StoreNames.recordStoreForKey(key);
      if (target == name && (key != name || !hasLiveValue)) {
        throw StoreUnreadable(name, 'the import could not read it', importUnread: true);
      }
    }
  }
}

/// Android: Ambra's own store.
class SecretStoreAppStore implements AppStore {
  Future<T> _guard<T>(String name, Future<T> Function() body) async {
    try {
      return await body();
    } on SecretStoreException catch (e) {
      throw StoreUnreadable(name, '${e.error.name}: ${e.message}', notReady: e.error == SecretStoreError.notReady);
    }
  }

  Future<String?> _rawRead(String name) => _guard(name, () => SecretStore.read(name));

  @override
  Future<String?> read(String name) async {
    final String? v;
    try {
      v = await _rawRead(name);
    } on StoreUnreadable {
      await AppStore._throwIfImportUnread(name, hasLiveValue: false, rawRead: _rawRead);
      rethrow;
    }
    await AppStore._throwIfImportUnread(name, hasLiveValue: v != null && v.isNotEmpty, rawRead: _rawRead);
    return v;
  }

  @override
  Future<void> write(String name, String value) => _guard(name, () => SecretStore.write(name, value));

  @override
  Future<void> delete(String name) => _guard(name, () => SecretStore.delete(name));

  @override
  Future<void> setAside(String name) async {
    try {
      if (await SecretStore.read(name) == null) return;
    } on SecretStoreException {
      // Damaged or unavailable: the value exists on disk and is renamed aside below.
    }
    await _guard(name, () => SecretStore.setValueAside(name));
  }
}

/// iOS and the host: flutter_secure_storage, each store with exactly the options it had, so the keychain
/// items it wrote are the ones it finds. A plugin error is still never a null.
class PluginAppStore implements AppStore {
  static const _wallet = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device),
  );
  static const _sites = FlutterSecureStorage(aOptions: AndroidOptions(encryptedSharedPreferences: true));
  static const _plain = FlutterSecureStorage();
  static const _walletNames = {'ambra.mnemonic', 'ambra.lock.enabled', 'ambra.leaves.operator', 'ambra.leaves.node_password'};

  static FlutterSecureStorage _for(String name) =>
      _walletNames.contains(name) ? _wallet : (name.startsWith('ambra.sites.') ? _sites : _plain);

  Future<String?> _rawRead(String name) async {
    try {
      return await _for(name).read(key: name);
    } catch (e) {
      throw StoreUnreadable(name, '$e');
    }
  }

  @override
  Future<String?> read(String name) async {
    final String? v;
    try {
      v = await _rawRead(name);
    } on StoreUnreadable {
      await AppStore._throwIfImportUnread(name, hasLiveValue: false, rawRead: _rawRead);
      rethrow;
    }
    await AppStore._throwIfImportUnread(name, hasLiveValue: v != null && v.isNotEmpty, rawRead: _rawRead);
    return v;
  }

  @override
  Future<void> write(String name, String value) => _for(name).write(key: name, value: value);

  @override
  Future<void> delete(String name) => _for(name).delete(key: name);

  /// The keychain refuses nothing it could not read: a write replaces it.
  @override
  Future<void> setAside(String name) async {}
}
