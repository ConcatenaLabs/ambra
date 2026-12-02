// Every secure store in the app is built from the one constant in lib/src/data/secure_store.dart.
// On Android two storage modes in one app lose whatever the second mode wrote (ambra #295), so a
// store built any other way fails here.

import 'dart:io';

import 'package:ambra/src/data/secure_store.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the secure store is the encrypted one', () {
    expect(kSecureStorage.aOptions.toMap()['encryptedSharedPreferences'], 'true');
  });

  test('no secure store is built except from kSecureStorage', () {
    final offenders = <String>[];
    final files = Directory('lib').listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart'));
    for (final f in files) {
      if (f.path.endsWith('secure_store.dart')) continue;
      final lines = f.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        final l = lines[i];
        if (l.trimLeft().startsWith('//')) continue;
        if (l.contains('FlutterSecureStorage(') ||
            l.contains('AndroidOptions(') ||
            l.contains('IOSOptions(') ||
            l.contains('encryptedSharedPreferences')) {
          offenders.add('${f.path}:${i + 1}: ${l.trim()}');
        }
      }
    }
    expect(offenders, isEmpty, reason: 'build every secure store from kSecureStorage (lib/src/data/secure_store.dart)');
  });

  test('the guard sees a store built another way', () {
    // The test above would not notice anything if it read no source at all.
    final lines = File('lib/src/data/secure_store.dart').readAsStringSync();
    expect(lines.contains('FlutterSecureStorage('), isTrue);
    expect(Directory('lib').listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart')).length,
        greaterThan(50));
  });

  test('a FlutterSecureStorage type is still usable for a field', () {
    const FlutterSecureStorage s = kSecureStorage;
    expect(identical(s, kSecureStorage), isTrue);
  });
}
