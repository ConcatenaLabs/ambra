// A model of flutter_secure_storage 9.2.4's Android side (FlutterSecureStorage.java), for host tests
// of what Ambra does across the one-mode change (#295).
//  - Both modes live in one preferences file: plain entries as written, encrypted entries under
//    their encryption (two maps here).
//  - Every call in the encrypted mode first moves every plain entry into the encrypted store
//    (overwriting) and removes it from the plain one.
//  - A call in the plain mode reads, writes and deletes only the plain entries.
//  - [restartEngine] with `fail: true` models a session where the encrypted store cannot be opened:
//    the plugin falls back to the plain mode for the engine's life.
// Host tests send Linux options, so the mode cannot be read off the channel: every key is in the
// encrypted mode here unless [encryptedKey] says otherwise (Ambra now keeps every store in it).

import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/secure_store.dart' show StoreFile;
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

  /// How many times each key was written: an encrypted value's stored text differs at every write.
  final Map<String, int> _writes = {};

  bool Function(String key) encryptedKey = (_) => true;

  /// Keys whose read the plugin refuses (a value it cannot decrypt): read throws, and so does readAll
  /// while such a key is stored.
  final Set<String> refuse = {};

  /// Every key a read or containsKey asked for, in order.
  final List<String> reads = [];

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
    if (call.method == 'read' || call.method == 'containsKey') reads.add(key ?? '');
    if (call.method == 'read' && refuse.contains(key) && store.containsKey(key)) {
      throw PlatformException(code: 'Exception encountered', message: 'read');
    }
    if (call.method == 'readAll' && store.keys.any(refuse.contains)) {
      throw PlatformException(code: 'Exception encountered', message: 'readAll');
    }
    switch (call.method) {
      case 'read':
        return store[key];
      case 'containsKey':
        return store.containsKey(key);
      case 'write':
        store[key!] = args['value'] as String;
        _writes[key] = (_writes[key] ?? 0) + 1;
        refuse.remove(key); // a new value is encrypted with the current key, so it reads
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

  /// The plugin's file as it would be on disk now (synthetic: the names, and a stored text that changes
  /// with the value and at every write). Plain-mode entries are named `<prefix>_<key>`; encrypted entries get a base64
  /// name, as the encrypted mode's encrypted names are; the two keyset entries are there once the
  /// encrypted mode has run.
  String toXml({bool keysets = true}) {
    const prefix = 'VGhpcyBpcyB0aGUgcHJlZml4IGZvciBhIHNlY3VyZSBzdG9yYWdlCg';
    String esc(String v) => v.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('"', '&quot;');
    final b = StringBuffer("<?xml version='1.0' encoding='utf-8' standalone='yes' ?>\n<map>\n");
    if (keysets && enc.isNotEmpty) {
      b.writeln('    <string name="__androidx_security_crypto_encrypted_prefs_key_keyset__">x</string>');
      b.writeln('    <string name="__androidx_security_crypto_encrypted_prefs_value_keyset__">x</string>');
    }
    // Each stored text changes with its value and at every write, as a ciphertext with a fresh nonce.
    String text(MapEntry<String, String> e) => base64Encode(utf8.encode('${e.value}#${_writes[e.key] ?? 0}'));
    for (final e in enc.entries) {
      final name = base64Encode(utf8.encode('encrypted-name:${e.key}')).replaceAll('=', '');
      b.writeln('    <string name="$name">${text(e)}</string>');
    }
    for (final e in plain.entries) {
      b.writeln('    <string name="${esc('${prefix}_${e.key}')}">${text(e)}</string>');
    }
    b.write('</map>\n');
    return b.toString();
  }

  /// Answers the plugin's channel, and points [StoreFile.path] at the plugin's file as it is at each
  /// read ([toXml]): on Android both of the plugin's stores live in that file. A test may point it
  /// elsewhere afterwards.
  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(kFssChannel, handle);
    final dir = Directory.systemTemp.createTempSync('fss-sim-');
    final before = StoreFile.path;
    addTearDown(() {
      StoreFile.path = before;
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    StoreFile.path = () async => (File('${dir.path}/${StoreFile.fileName}.xml')..writeAsStringSync(toXml())).path;
  }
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
