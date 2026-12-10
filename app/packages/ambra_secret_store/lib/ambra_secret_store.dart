// Ambra's own secret store on Android: values sealed in the app's process under one data key, which a
// keystore key wraps. Every Flutter engine of the app registers it (the screen's and the background
// job's), and they share one lock and one opened store, so a value is never torn between them.
//
// A write returns once the value is on the disk (written, synced, read back, renamed over the old one,
// the directory synced), so a returned write survives a kill and a power cut. A read gives the value,
// nothing, or one of the errors below, told apart.

import 'package:flutter/services.dart';

/// Why a call did not give a value.
enum SecretStoreError {
  /// No store has been built on this phone.
  noStore,

  /// The keystore gives no key, the unwrap fails, the check value does not open, or a file does not read.
  unavailable,

  /// The value's file exists and does not open under a key whose check value does.
  damaged,

  /// A write or a delete over a value that read as damaged or unavailable in this process.
  refused,

  /// The import is running; try again later. Never "no wallet".
  notReady,

  /// The earlier storage's file is there and does not parse: the import cannot run.
  importFailed,

  /// Anything else (a disk error).
  failed,
}

class SecretStoreException implements Exception {
  const SecretStoreException(this.error, this.message);
  final SecretStoreError error;
  final String message;
  @override
  String toString() => 'SecretStoreException(${error.name}): $message';
}

/// The store's directories by kind: `secure`, `staging`, `aside`, each with its numbers ascending (and
/// `importing`: `[1]` while the import runs or was cut off).
typedef StoreLayout = Map<String, List<int>>;

/// One file of the current store: a value, or a value set aside (with when). [name] is null when the file
/// does not open (damaged).
class StoreEntry {
  const StoreEntry({required this.name, required this.file, required this.asideAt, required this.damaged});
  final String? name;
  final String file;
  final String? asideAt;
  final bool damaged;
}

/// What the background job may do with the store: read, and nothing else. Its engine is declared read-only
/// to the plugin as well, so a write from it is refused there too.
class SecretStoreReader {
  SecretStoreReader._();

  static Future<SecretStoreReader> declare() async {
    await SecretStore._call<void>('declareReadOnly');
    return SecretStoreReader._();
  }

  Future<String?> read(String name) => SecretStore.read(name);
  Future<List<String>> names() => SecretStore.names();
  Future<StoreLayout> layout() => SecretStore.layout();
}

abstract final class SecretStore {
  static const _channel = MethodChannel('ambra/secret_store');

  static Future<T?> _call<T>(String method, [Map<String, Object?>? args]) async {
    try {
      return await _channel.invokeMethod<T>(method, args);
    } on PlatformException catch (e) {
      final error = switch (e.code) {
        'no_store' => SecretStoreError.noStore,
        'unavailable' => SecretStoreError.unavailable,
        'damaged' => SecretStoreError.damaged,
        'refused' => SecretStoreError.refused,
        'not_ready' => SecretStoreError.notReady,
        'import_failed' => SecretStoreError.importFailed,
        _ => SecretStoreError.failed,
      };
      throw SecretStoreException(error, e.message ?? e.code);
    }
  }

  /// The directories that exist.
  static Future<StoreLayout> layout() async {
    final m = await _call<Map<Object?, Object?>>('layout') ?? const {};
    return {for (final e in m.entries) '${e.key}': [for (final n in (e.value as List? ?? const [])) n as int]};
  }

  /// Opens the current store (the highest `secure.<n>`).
  static Future<void> open() => _call<void>('open');

  /// The screen's start, before anything else: unfinished builds discarded, a stale importing state cleared.
  static Future<void> recoverAtStart() => _call<void>('recoverAtStart');

  /// What the start reads from the store's own directories (design §6): `staging`, `secure`, `aside`,
  /// `importing`; `current` (null when no store exists; else `opens`, and when it opens the `names` it
  /// holds, the names of values set `asides`, the `damaged` files); `others` (every lower `secure.*` and
  /// every `aside.*`: `dir`, `opens`, and the same lists when it opens).
  static Future<Map<String, Object?>> startFacts() async =>
      (await _call<Map<Object?, Object?>>('startFacts'))!.map((k, v) => MapEntry('$k', v));

  /// What the earlier storage plugin left (read-only): `present`, `source`, `values` (name, esp, value),
  /// `unread` (name, stored, esp, raw, mayBePhrase, why), `mirrors` (list to text), `files` (name to size
  /// and hash). Throws [SecretStoreError.failed] with "import_failed" when a file is there and none parses.
  static Future<Map<String, Object?>> readPluginFiles() async =>
      (await _call<Map<Object?, Object?>>('readPluginFiles'))!.map((k, v) => MapEntry('$k', v));

  /// The import's commit: a new store built through staging with [values], `import.done` = [done] last.
  static Future<void> importCommit(Map<String, String> values, String done) =>
      _call<void>('importCommit', {'values': values, 'done': done});

  /// Removing the wallet: the earlier plugin's files and the plain trade files, every aside store, every
  /// kept phrase and the unread part, then the phrase and the lock setting, in that order.
  static Future<void> removeWallet() => _call<void>('removeWallet');

  /// Every value and every value set aside in the current store.
  static Future<List<StoreEntry>> entries() async => [
        for (final m in (await _call<List<Object?>>('entries')) ?? const [])
          if (m is Map)
            StoreEntry(
              name: m['name'] as String?,
              file: m['file'] as String,
              asideAt: m['asideAt'] as String?,
              damaged: m['damaged'] == true,
            ),
      ];

  /// Builds a new store: as `staging.<n>`, renamed to `secure.<n>` once its key and check value are
  /// written. Refused while a current store exists.
  static Future<void> build() => _call<void>('build');

  /// The value under [name], or null when there is none.
  static Future<String?> read(String name) => _call<String>('read', {'name': name});

  /// Writes [value] under [name]; returns once it is on the disk.
  static Future<void> write(String name, String value) => _call<void>('write', {'name': name, 'value': value});

  static Future<void> delete(String name) => _call<void>('delete', {'name': name});

  /// The names the current store holds.
  static Future<List<String>> names() async => [...?(await _call<List<Object?>>('names'))?.cast<String>()];

  /// Renames a damaged value aside (nothing is deleted); only on the person's explicit act.
  static Future<void> setValueAside(String name) => _call<void>('setValueAside', {'name': name});

  /// Set up again's first step: the current store becomes `aside.<n>`; returns `n`.
  static Future<int> setStoreAside() async => (await _call<int>('setStoreAside'))!;
}
