// One writer each, and keys only the registry can make. `lib/src/data/secure_store.dart` is the only file
// that touches the secure-storage plugin, and `lib/src/data/prefs.dart` the only one that touches the
// preferences; each takes a key of the registry (`lib/src/data/stored_registry.dart`), never a string, so
// the compiler refuses a key the registry does not name, and a suffix on an exact key. This checks what
// the compiler cannot: that no other file imports either plugin or names its class, and that every key of
// the registry is listed in it and used by code. And each kind of record is listed and resumed by the
// found-again card.
import 'dart:io';

import 'package:ambra/src/data/stored_registry.dart';
import 'package:ambra/src/screens/found_again_card.dart';
import 'package:flutter_test/flutter_test.dart';

/// Each plugin, its wrapper, and what only the wrapper may name.
const _plugins = [
  (wrapper: 'lib/src/data/secure_store.dart', package: 'package:flutter_secure_storage/', name: 'FlutterSecureStorage'),
  (wrapper: 'lib/src/data/prefs.dart', package: 'package:shared_preferences/', name: 'SharedPreferences'),
];

/// Source without comments (a comment may name a plugin).
String _code(String src) => src
    .split('\n')
    .where((l) => !l.trimLeft().startsWith('//'))
    .map((l) => l.replaceFirst(RegExp(r'\s//.*$'), ''))
    .join('\n');

/// What in [src], the file at [path], touches a plugin outside its wrapper.
List<String> offences(String path, String src) => [
      for (final p in _plugins)
        if (path != p.wrapper && (src.contains(p.package) || RegExp('\\b${p.name}\\b').hasMatch(_code(src))))
          '$path touches ${p.name}',
    ];

/// The keys the registry declares: each constant's name, and the key (or a family's start) it holds.
List<({String constant, String key})> registryKeys(String src) => [
      for (final m in RegExp(r"const (k\w+) = (?:SecureKey|RecordsKey|PrefKey|SecureKeys|PrefKeys)\._\('([^']+)'\)").allMatches(src))
        (constant: m.group(1)!, key: m.group(2)!),
    ];

const _registry = 'lib/src/data/stored_registry.dart';

void main() {
  test('no file but its wrapper imports a storage plugin or names its class', () {
    final found = [
      for (final f in Directory('lib').listSync(recursive: true))
        if (f is File && f.path.endsWith('.dart')) ...offences(f.path, f.readAsStringSync()),
    ];
    expect(found, isEmpty);
    // And each wrapper does touch its plugin, so the check is about the right names.
    for (final p in _plugins) {
      expect(File(p.wrapper).readAsStringSync(), contains(p.package));
    }
  });

  test('a plugin used directly from another file is caught, however it is spelt', () {
    expect(offences('lib/a.dart', "import 'package:flutter_secure_storage/flutter_secure_storage.dart';\n"
        "Future<void> m() => const FlutterSecureStorage().write(key: 'ambra.unnamed', value: 'v');"), isNotEmpty);
    expect(offences('lib/a.dart', "import 'package:shared_preferences/shared_preferences.dart';\n"
        "Future<void> m() async => (await SharedPreferences.getInstance()).setString('ambra.refunds', json.encode([1]));"), isNotEmpty);
    expect(offences('lib/a.dart', "import 'package:shared_preferences/shared_preferences.dart' as p;\n"
        "Future<void> m() async => (await p.SharedPreferences.getInstance()).setStringList('ambra.refunds', ['1']);"), isNotEmpty);
  });

  test('every key of the registry is listed in it and used by code', () {
    final keys = registryKeys(File(_registry).readAsStringSync());
    expect(keys, isNotEmpty);
    // Listed: each constant is an entry or an entry's earlier key, and each of those is a constant.
    expect({for (final k in keys) k.key}, {
      for (final e in kStored) e.key,
      for (final e in kStored)
        if (e.legacy != null) e.legacy!.name,
    });
    // Used: each constant appears in a file other than the registry.
    final code = [
      for (final f in Directory('lib').listSync(recursive: true))
        if (f is File && f.path.endsWith('.dart') && !f.path.endsWith('stored_registry.dart')) _code(f.readAsStringSync()),
    ].join('\n');
    for (final k in keys) {
      expect(RegExp('\\b${k.constant}\\b').hasMatch(code), isTrue, reason: '${k.key} is in the registry and kept by no code');
    }
  });

  test('every record store in the secure store is listed and resumed by the found-again card', () {
    for (final e in kSecureRecords) {
      expect(FoundAgainWords.kind(e.key), isNot('A trade'), reason: '${e.key} has no words on the card');
      if (e.handle != kLnTakesKey) expect(resumeFor(e.key), isNotNull, reason: '${e.key} has no resume');
    }
  });
}
