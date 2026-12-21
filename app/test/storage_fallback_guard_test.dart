// storage_fallback_guard_test.dart: ambra#300, what the compiler cannot check. On Android the earlier storage
// plugin (flutter_secure_storage 9.2.4) stays registered in every engine, and any call of it in its encrypted
// mode runs `checkAndMigrateToEncrypted`, which puts every entry of its fallback store over the encrypted value
// under the same name. Ambra never calls it there: every engine the app makes closes its channel
// (ReleasedPluginGate) right after its plugins are registered (the screen's engine in configureFlutterEngine,
// right after GeneratedPluginRegistrant.registerWith(flutterEngine); the background job's engine before it
// runs Dart), and nothing else in the app names the plugin. This test fails if an engine is made without the gate, if the gate comes too late, or if a
// plugin upgrade changes the channel or the move the gate and the import's value rule were written against.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _gate = 'packages/ambra_secret_store/android/src/main/kotlin/io/sequentia/ambra/store/ReleasedPluginGate.kt';
const _activity = 'android/app/src/main/kotlin/io/sequentia/ambra/MainActivity.kt';
const _worker = 'android/app/src/main/kotlin/io/sequentia/ambra/LeafSyncWorker.kt';

String _read(String path) => File(path).readAsStringSync();

/// Source without its comments, so a comment that names a thing does not count as code that does.
String _code(String source) => source.replaceAll(RegExp(r'/\*.*?\*/|//[^\n]*', dotAll: true), '');

/// The resolved flutter_secure_storage package's root.
Directory _pluginRoot() {
  final config = jsonDecode(_read('.dart_tool/package_config.json')) as Map;
  final entry = (config['packages'] as List).cast<Map>().singleWhere((p) => p['name'] == 'flutter_secure_storage');
  final root = Uri.parse('${Directory.current.uri}.dart_tool/').resolve('${entry['rootUri']}');
  return Directory.fromUri(root);
}

String _pluginJava(String file) => File('${_pluginRoot().path}/android/src/main/java/com/it_nomads/fluttersecurestorage/$file').readAsStringSync();

/// The Kotlin and Java the app and its own package build into the app (not the generated registrant, not tests).
List<File> _nativeSources() => [
      for (final dir in ['android/app/src/main', 'packages/ambra_secret_store/android/src/main'])
        ...Directory(dir).listSync(recursive: true).whereType<File>().where((f) =>
            (f.path.endsWith('.kt') || f.path.endsWith('.java')) && !f.path.endsWith('GeneratedPluginRegistrant.java')),
    ];

String _gateChannel() => RegExp(r'const val CHANNEL = "([^"]+)"').firstMatch(_read(_gate))!.group(1)!;

void main() {
  test('the gate closes the plugin\'s own channel, and answers every call with an error, touching nothing', () {
    final plugin = _pluginJava('FlutterSecureStoragePlugin.java');
    final channel = RegExp(r'new MethodChannel\(messenger, "([^"]+)"\)').firstMatch(plugin)!.group(1);
    expect(_gateChannel(), channel);
    final refuse = RegExp(r'object Refuse[\s\S]*?\n    }\n').firstMatch(_code(_read(_gate)))!.group(0)!;
    expect(refuse, contains('result.error(REFUSED'));
    for (final touch in ['success', 'getSharedPreferences', 'File(', 'KeyStore', 'Context']) {
      expect(refuse, isNot(contains(touch)), reason: 'the gate must not $touch');
    }
  });

  test('the plugin is the version whose move the gate and the import were written against', () {
    final lock = _read('pubspec.lock');
    expect(RegExp(r'\n  flutter_secure_storage:\n[\s\S]*?version: "([^"]+)"').firstMatch(lock)!.group(1), '9.2.4');
    final storage = _code(_pluginJava('FlutterSecureStorage.java'));
    // Every call runs ensureInitialized; in the encrypted mode that runs the move, which writes each fallback
    // entry over the encrypted one without looking at it, then removes the fallback entry.
    expect(storage, contains('checkAndMigrateToEncrypted(nonEncryptedPreferences, preferences);'));
    final move = RegExp(r'private void checkAndMigrateToEncrypted[\s\S]*?\n    }\n').firstMatch(storage)!.group(0)!;
    expect(move, contains('target.edit().putString(key, (decodedValue)).apply();'));
    expect(move, contains('source.edit().remove(key).apply();'));
    expect(move, isNot(contains('target.contains')), reason: 'a move that looks first would change what the import\'s value rule is written for');
    // Registration loads nothing: a gate set after it is in time.
    final plugin = _code(_pluginJava('FlutterSecureStoragePlugin.java'));
    final init = RegExp(r'public void initInstance[\s\S]*?\n    }\n').firstMatch(plugin)!.group(0)!;
    for (final early in ['ensureInitialized', 'getSharedPreferences', '.read(', '.write(']) {
      expect(init, isNot(contains(early)));
    }
  });

  test('the screen\'s engine closes the channel in configureFlutterEngine, right after its plugins are registered', () {
    final body = RegExp(r'override fun configureFlutterEngine\(flutterEngine: FlutterEngine\) \{[\s\S]*?\n    \}\n')
        .firstMatch(_code(_read(_activity)))!
        .group(0)!;
    // super.configureFlutterEngine is where GeneratedPluginRegistrant.registerWith(flutterEngine) runs.
    const registers = 'super.configureFlutterEngine(flutterEngine)';
    final registered = body.indexOf(registers);
    final closed = body.indexOf('ReleasedPluginGate.close(flutterEngine.dartExecutor.binaryMessenger)');
    expect(registered, greaterThanOrEqualTo(0));
    expect(closed, greaterThan(registered));
    expect(body.substring(registered + registers.length, closed).trim(), isEmpty, reason: 'nothing runs between the two');
  });

  test('the background job\'s engine closes the channel after it is made, before it runs Dart', () {
    final code = _code(_read(_worker));
    final made = code.indexOf('FlutterEngine(applicationContext)');
    final closed = code.indexOf('ReleasedPluginGate.close(e.dartExecutor.binaryMessenger)');
    final runs = code.indexOf('executeDartEntrypoint(');
    expect(made, greaterThanOrEqualTo(0));
    expect(closed, greaterThan(made));
    expect(runs, greaterThan(closed));
  });

  test('every engine the app makes or configures closes the channel', () {
    for (final f in _nativeSources()) {
      final code = _code(f.readAsStringSync());
      final makes = RegExp(r'\bFlutterEngine\(').hasMatch(code) || code.contains('fun configureFlutterEngine(');
      if (makes) expect(code, contains('ReleasedPluginGate.close('), reason: f.path);
    }
  });

  test('nothing else in the app names the plugin, its channel or its class', () {
    final channel = _gateChannel();
    for (final f in _nativeSources()) {
      if (f.path.endsWith('ReleasedPluginGate.kt')) continue;
      final code = _code(f.readAsStringSync());
      expect(code, isNot(contains(channel)), reason: f.path);
      expect(code, isNot(contains('it_nomads')), reason: f.path);
      // The class; the reader's keystore alias `<package>.FlutterSecureStoragePluginKey` is a name it reads.
      expect(code, isNot(contains(RegExp(r'\bFlutterSecureStoragePlugin\b(?!Key)'))), reason: f.path);
    }
    for (final f in Directory('lib').listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart'))) {
      final code = _code(f.readAsStringSync());
      expect(code, isNot(contains(channel)), reason: f.path);
      if (f.path != 'lib/src/data/app_store.dart') {
        expect(code, isNot(contains('package:flutter_secure_storage/')), reason: f.path);
      }
    }
  });

  test('on Android every store reads Ambra\'s own store, never the plugin', () {
    final code = _code(_read('lib/src/data/app_store.dart'));
    expect(code, contains('static AppStore instance = Platform.isAndroid ? SecretStoreAppStore() : PluginAppStore();'));
    final android = RegExp(r'class SecretStoreAppStore[\s\S]*?\n}\n').firstMatch(code)!.group(0)!;
    expect(android, isNot(contains('_plugin')));
    expect(android, isNot(contains('FlutterSecureStorage')));
  });
}
