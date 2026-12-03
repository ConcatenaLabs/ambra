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
  // The plugin's channel name, even built in pieces ('plugins.it_' 'nomads.com/flutter_' 'secure_storage').
  'nomads',
  'secure_storage',
];

/// The offending lines of [content], the file at [path] (relative to the app). Comments are skipped:
/// a comment builds no store.
List<String> offences(String path, String content) {
  if (path.replaceAll('\\', '/') == kStoreModule) return moduleOffences(content);
  final out = <String>[];
  final lines = content.split('\n');
  for (var i = 0; i < lines.length; i++) {
    final l = lines[i].trimLeft();
    if (l.startsWith('//')) continue;
    if (kForbidden.any(l.contains)) out.add('$path:${i + 1}: ${l.trim()}');
  }
  return out;
}

/// The store module itself: exactly one store, its options given once, and no other name for the class.
List<String> moduleOffences(String content) {
  final code = [for (final l in content.split('\n')) if (!l.trimLeft().startsWith('//')) l].join('\n');
  final out = <String>[];
  final stores = RegExp(r'FlutterSecureStorage\s*\(').allMatches(code).length;
  if (stores != 1) out.add('$kStoreModule: $stores stores built (one allowed)');
  if (RegExp(r'\btypedef\b').hasMatch(code)) out.add('$kStoreModule: a typedef (another name for the class)');
  // The options are given once, in the store's constant: never per call.
  for (final o in ['aOptions:', 'iOptions:', 'AndroidOptions(', 'IOSOptions(']) {
    final n = o.allMatches(code).length;
    if (n > 1) out.add('$kStoreModule: $o given $n times (once, in the constant)');
  }
  if (code.contains('defaultOptions')) out.add('$kStoreModule: per-call default options');
  return out;
}

/// A platform channel is named by a string literal, so the scan reads its name: a name built at run
/// time (pieces of string, character codes) could be the plugin's.
List<String> channelOffences(String path, String content) => [
      for (final m in RegExp(r'(?:MethodChannel|EventChannel|BasicMessageChannel)\s*\(\s*([^,)]*)').allMatches(content))
        if (!RegExp(r"^'[^']*'$").hasMatch(m.group(1)!.trim())) '$path: a channel named by ${m.group(1)!.trim()}',
    ];

/// Native code: only the generated plugin registrant may name the plugin.
List<String> nativeOffences(String path, String content) {
  if (path.endsWith('GeneratedPluginRegistrant.java')) return const [];
  return [
    for (final t in const ['FlutterSecureStorage', 'it_nomads', 'secure_storage'])
      if (content.contains(t)) '$path: names $t',
  ];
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
    final channels = [
      for (final f in files)
        if (!f.path.replaceAll('\\', '/').contains('lib/src/rust/')) ...channelOffences(f.path, f.readAsStringSync())
    ];
    expect(channels, isEmpty, reason: 'name every platform channel by a string literal');
  });

  test('no native code of ours names the plugin', () {
    final dir = Directory('android/app/src');
    final files = dir.listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.kt') || f.path.endsWith('.java')).toList();
    expect(files, isNotEmpty);
    expect([for (final f in files) ...nativeOffences(f.path, f.readAsStringSync())], isEmpty);
  });

  group('the scan sees a store built another way', () {
    // A store built under a name like the store module's, an import of the plugin, and the plain constructor.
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
    // The plugin's channel and its options, built in other ways.
    test('the channel name built in pieces, with no options (the plain mode)', () {
      const planted = "const c = MethodChannel('plugins.it_' 'nomads.com/flutter_' 'secure_storage');";
      expect(offences('lib/a.dart', planted), isNotEmpty);
    });
    test('a second store, or a typedef, inside the store module', () {
      expect(offences(kStoreModule, 'const a = FlutterSecureStorage(x);\nconst b = FlutterSecureStorage();'), hasLength(1));
      expect(offences(kStoreModule, 'const a = FlutterSecureStorage(x);\ntypedef Box = FlutterSecureStorage;'), hasLength(1));
    });
    test('native code naming the plugin', () {
      expect(nativeOffences('android/app/src/main/kotlin/X.kt', 'FlutterSecureStorage()'), hasLength(1));
      expect(nativeOffences('android/app/src/main/java/GeneratedPluginRegistrant.java', 'FlutterSecureStoragePlugin'), isEmpty);
    });
    // A channel named by character codes or by pieces, and per-call options
    // inside the store module.
    test('a channel named by character codes, or by pieces of string', () {
      expect(channelOffences('lib/a.dart', "const c = MethodChannel(String.fromCharCodes([112, 108]));"), hasLength(1));
      expect(channelOffences('lib/a.dart', "const c = MethodChannel('plugins.it_' 'noma' 'ds.com');"), hasLength(1));
      expect(channelOffences('lib/a.dart', "const c = MethodChannel('ambra/leaf_job');"), isEmpty);
    });
    test('per-call options inside the store module', () {
      const module = 'const _plugin = FlutterSecureStorage(aOptions: AndroidOptions(x: true), iOptions: IOSOptions());\n'
          '  _plugin.write(key: k, value: v, aOptions: AndroidOptions.defaultOptions);';
      expect(offences(kStoreModule, module), isNotEmpty);
    });
    // A found-again key built in pieces cannot be seen by text: found_again_guard_test drives every
    // resume and watches the channel instead.
    test('the store module itself, and comments, are not offences', () {
      expect(offences(kStoreModule, 'const kSecureStorage = FlutterSecureStorage();'), isEmpty);
      expect(offences('lib/a.dart', '// flutter_secure_storage keeps both modes in one file'), isEmpty);
      expect(offences('lib/a.dart', 'final _storage = kSecureStorage;'), isEmpty);
    });
  });
}
