// A model of flutter_secure_storage 9.2.4's Android side (FlutterSecureStorage.java), for host tests
// of what Ambra does across the one-mode change. From the first review of #295 (RV158).
//  - Both modes live in one preferences file: plain entries as written, encrypted entries under
//    their encryption (two maps here).
//  - Every call in the encrypted mode first moves every plain entry into the encrypted store
//    (overwriting) and removes it from the plain one.
//  - A call in the plain mode reads, writes and deletes only the plain entries.
//  - [restartEngine] with `fail: true` models a session where the encrypted store cannot be opened:
//    the plugin falls back to the plain mode for the engine's life.
// Host tests send Linux options, so the mode cannot be read off the channel: every key is in the
// encrypted mode here unless [encryptedKey] says otherwise (Ambra now keeps every store in it).

import 'package:ambra/src/data/trade_slots.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const MethodChannel kFssChannel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

class AndroidFssSim {
  final Map<String, String> plain = {};
  final Map<String, String> enc = {};
  bool failEncrypted = false;
  bool _failedLatched = false;
  final List<String> log = [];

  bool Function(String key) encryptedKey = (_) => true;

  bool _encMode(String? key) {
    if (!encryptedKey(key ?? '')) return false;
    if (failEncrypted) _failedLatched = true;
    return !_failedLatched;
  }

  /// The next app start: a fresh plugin instance, so the fallback latch resets.
  void restartEngine({bool fail = false}) {
    _failedLatched = false;
    failEncrypted = fail;
  }

  Future<Object?> handle(MethodCall call) async {
    final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? const <String, dynamic>{};
    final key = args['key'] as String?;
    final e = _encMode(key);
    if (e && plain.isNotEmpty) {
      log.add('migrate ${plain.keys.toList()} plain->enc');
      enc.addAll(plain);
      plain.clear();
    }
    final store = e ? enc : plain;
    log.add('${call.method} ${e ? 'enc' : 'plain'} $key');
    switch (call.method) {
      case 'read':
        return store[key];
      case 'containsKey':
        return store.containsKey(key);
      case 'write':
        store[key!] = args['value'] as String;
        return null;
      case 'delete':
        store.remove(key);
        return null;
      case 'readAll':
        return Map<String, String>.from(store);
      case 'deleteAll':
        store.clear();
        return null;
    }
    return null;
  }

  void install() =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(kFssChannel, handle);
}

/// The trade mirror files, in memory.
class MemMirror implements TradeMirrorTarget {
  final Map<String, String> files = {};
  @override
  Future<String?> read(String listKey) async => files[listKey];
  @override
  Future<void> write(String listKey, String value) async => files[listKey] = value;
  @override
  Future<void> delete(String listKey) async => files.remove(listKey);
}
