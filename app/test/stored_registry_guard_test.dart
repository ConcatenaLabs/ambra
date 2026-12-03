// One writer each. `lib/src/data/secure_store.dart` is the only file that touches the secure-storage
// plugin, and `lib/src/data/prefs.dart` the only one that touches the preferences; each refuses a key
// the registry (`lib/src/data/stored_registry.dart`) does not name. So this checks only what no spelling
// gets around: no other file imports either plugin or names its class. And the registry's own entries:
// each is a key the code keeps, and each kind of record is listed and resumed by the found-again card.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/prefs.dart';
import 'package:ambra/src/data/secure_store.dart';
import 'package:ambra/src/data/stored_registry.dart';
import 'package:ambra/src/screens/found_again_card.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/android_fss_sim.dart';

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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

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

  group('a write through a wrapper under a key the registry does not name is refused', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      AndroidFssSim().install();
      SecureSession.reset();
    });
    final refused = throwsA(isA<StateError>());

    test('the secure store, called by cascade or through a parameter', () async {
      // A cascade drops the write's future: its refusal is caught in a zone of its own.
      final errors = <Object>[];
      await runZonedGuarded(() async {
        // The cascade is the form under test.
        // ignore: avoid_single_cascade_in_expression_statements
        kSecureStorage..write(key: 'ambra.unnamed', value: 'v');
        await Future<void>.delayed(Duration.zero);
      }, (e, _) => errors.add(e));
      expect(errors.single, isA<StateError>());
      Future<void> keep(SecureStore s) => s.write(key: 'ambra.unnamed', value: 'v');
      await expectLater(keep(kSecureStorage), refused);
      await kSecureStorage.write(key: 'ambra.lock.enabled', value: '0'); // a named key is written
    });

    test('the preferences, a JSON value or a list of strings', () async {
      final p = await Prefs.getInstance();
      await expectLater(p.setString('ambra.refunds', json.encode([1])), refused);
      await expectLater(p.setStringList('ambra.refunds', ['1']), refused);
      expect(await p.setString('ambra.shell.tab', '0'), isTrue);
    });
  });

  test('every entry of the registry is a key the code keeps', () {
    final code = [
      for (final f in Directory('lib').listSync(recursive: true))
        if (f is File && f.path.endsWith('.dart') && !f.path.endsWith('stored_registry.dart')) f.readAsStringSync(),
    ].join('\n');
    for (final e in kStored) {
      final key = e.prefix ? e.key.replaceFirst(RegExp(r'\.$'), '') : e.key;
      expect(code.contains("'$key"), isTrue, reason: '${e.key} is named by the registry and kept by no code');
    }
  });

  test('every record store in the secure store is listed and resumed by the found-again card', () {
    for (final e in kSecureRecords) {
      expect(FoundAgainWords.kind(e.key), isNot('A trade'), reason: '${e.key} has no words on the card');
      if (e.key != 'ambra.ln.takes') expect(resumeFor(e.key), isNotNull, reason: '${e.key} has no resume');
    }
  });
}
