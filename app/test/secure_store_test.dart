// Every secure store in the app is built from the one constant in lib/src/data/secure_store.dart.
// On Android two storage modes in one app lose whatever the second mode wrote (ambra #295), so
// nothing else in lib/ may name the plugin, its class or its options: not a store built another
// way, not a typedef of the class, not a per-call options override.

import 'dart:io';

import 'package:ambra/src/data/secure_store.dart';
import 'package:flutter_test/flutter_test.dart';

/// The one file allowed to name the plugin.
const kStoreModule = 'lib/src/data/secure_store.dart';

/// What no other file may name.
const kForbidden = [
  'flutter_secure_storage',
  'FlutterSecureStorage',
  'AndroidOptions',
  'IOSOptions',
  'aOptions',
  'iOptions',
  'it_nomads',
];

/// The offending lines of [content], the file at [path] (relative to the app). Comments are skipped:
/// a comment builds no store.
List<String> offences(String path, String content) {
  if (path.replaceAll('\\', '/') == kStoreModule) return const [];
  final out = <String>[];
  final lines = content.split('\n');
  for (var i = 0; i < lines.length; i++) {
    final l = lines[i].trimLeft();
    if (l.startsWith('//')) continue;
    if (kForbidden.any(l.contains)) out.add('$path:${i + 1}: ${l.trim()}');
  }
  return out;
}

void main() {
  test('the secure store is the encrypted one', () {
    expect(kSecureStorage.aOptions.toMap()['encryptedSharedPreferences'], 'true');
  });

  test('nothing in lib/ names the plugin except the store module', () {
    final files = Directory('lib').listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart')).toList();
    expect(files.length, greaterThan(50), reason: 'the scan must read the source');
    expect(files.map((f) => f.path.replaceAll('\\', '/')), contains(kStoreModule));
    final found = [for (final f in files) ...offences(f.path, f.readAsStringSync())];
    expect(found, isEmpty, reason: 'build every secure store from kSecureStorage ($kStoreModule)');
  });

  group('the scan sees a store built another way', () {
    // The four plantings of the first review, and the plain constructor.
    test('a file named like the store module', () {
      expect(offences('lib/src/data/zz_secure_store.dart', 'const s = FlutterSecureStorage();'), hasLength(1));
      expect(offences('lib/secure_store.dart', 'const s = FlutterSecureStorage();'), hasLength(1));
    });
    test('a typedef of the class', () {
      expect(offences('lib/a.dart', 'typedef Store = FlutterSecureStorage;\nconst s = Store();'), hasLength(1));
    });
    test('a constructor split across lines', () {
      expect(offences('lib/a.dart', 'const s = FlutterSecureStorage\n    ();'), hasLength(1));
    });
    test('a per-call options override', () {
      const planted = "kSecureStorage.write(key: 'k', value: 'v',\n    aOptions: AndroidOptions.defaultOptions);";
      expect(offences('lib/a.dart', planted), hasLength(1));
    });
    test('the import of the plugin', () {
      expect(offences('lib/a.dart', "import 'package:flutter_secure_storage/flutter_secure_storage.dart';"), hasLength(1));
    });
    test('the store module itself, and comments, are not offences', () {
      expect(offences(kStoreModule, 'const kSecureStorage = FlutterSecureStorage();'), isEmpty);
      expect(offences('lib/a.dart', '// flutter_secure_storage keeps both modes in one file'), isEmpty);
      expect(offences('lib/a.dart', 'final _storage = kSecureStorage;'), isEmpty);
    });
  });
}
