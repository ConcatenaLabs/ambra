// What a release build is made of carries none of the secret store's proof machinery: the deliberate writes
// live in the app's androidTest source set only, the kill hook does something only in debug builds, and
// release builds enforce that native libraries embed no builder home-directory paths.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

Iterable<File> _kotlin(String dir) => Directory(dir).existsSync()
    ? Directory(dir).listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.kt') || f.path.endsWith('.java'))
    : const [];

Uint8List _utf16Le(String s) {
  final out = BytesBuilder();
  for (final unit in s.codeUnits) {
    out.addByte(unit & 0xFF);
    out.addByte((unit >> 8) & 0xFF);
  }
  return out.toBytes();
}

void _writeZipEntries(Directory tmp, String zipPath, Map<String, List<int>> entries) {
  final manifest = File('${tmp.path}/zip_manifest.json');
  manifest.writeAsStringSync(
    jsonEncode(entries.map((k, v) => MapEntry(k, base64Encode(v)))),
  );
  final res = Process.runSync('python3', [
    '-c',
    '''
import base64, json, sys, zipfile
with open(sys.argv[1], "r") as fh:
    entries = json.load(fh)
with zipfile.ZipFile(sys.argv[2], "w") as zf:
    for name, b64 in entries.items():
        zf.writestr(name, base64.b64decode(b64))
''',
    manifest.path,
    zipPath,
  ]);
  expect(res.exitCode, 0, reason: '${res.stderr}');
}

void main() {
  // The source sets a release build compiles: the app's main, and the store plugin's main and release.
  const releaseSets = [
    'android/app/src/main',
    'packages/ambra_secret_store/android/src/main',
    'packages/ambra_secret_store/android/src/release',
    'packages/ambra_secret_store/android/src/profile',
  ];

  test('no release source set contains a deliberate write', () {
    for (final dir in releaseSets) {
      for (final f in _kotlin(dir)) {
        expect(f.readAsStringSync().contains('deliberateWrite'), isFalse, reason: f.path);
      }
    }
    expect(File('android/app/src/androidTest/kotlin/io/sequentia/ambra/StoreProofs.kt').readAsStringSync(), contains('deliberateWrite'),
        reason: 'the proofs keep it, in the test source set');
  });

  test('the kill hook does nothing in release and profile builds', () {
    for (final v in ['release', 'profile']) {
      final hook = File('packages/ambra_secret_store/android/src/$v/kotlin/io/sequentia/ambra/store/BuildHooks.kt').readAsStringSync();
      expect(hook.contains('killProcess'), isFalse, reason: v);
      expect(RegExp(r'fun step\(name: String\) \{\}').hasMatch(hook), isTrue, reason: v);
    }
  });

  group('release native path hygiene', () {
    test('Gradle enforces home-path verification on release builds', () {
      final gradle = File('android/app/build.gradle.kts').readAsStringSync();
      expect(gradle, contains('strip.*ReleaseDebugSymbols'));
      expect(gradle, contains('providers.environmentVariable'));
      expect(gradle, contains('/home/'));
      expect(gradle, contains('/Users/'));
      expect(gradle, contains('libapp.so'));
      expect(gradle, contains('allowHomePaths'));
    });

    test('release build scripts exist, pass bash -n, and remap Rust paths in general-to-specific order', () {
      const scripts = [
        '../scripts/check-apk-paths.sh',
        '../scripts/build-core-android.sh',
        '../scripts/build-release-apk.sh',
      ];
      for (final path in scripts) {
        final file = File(path);
        expect(file.existsSync(), isTrue, reason: path);
        final syntax = Process.runSync('bash', ['-n', path]);
        expect(syntax.exitCode, 0, reason: '$path: ${syntax.stderr}');
      }

      final envPrint = Process.runSync(
        'bash',
        ['../scripts/build-core-android.sh', '--print-env'],
        environment: {
          ...Platform.environment,
          'HOME': '/home/example-builder',
          'CARGO_HOME': '/home/example-builder/.cargo',
          'RUSTUP_HOME': '/home/example-builder/.rustup',
        },
      );
      expect(envPrint.exitCode, 0, reason: '${envPrint.stderr}');
      final out = envPrint.stdout as String;
      final homeIdx = out.indexOf('--remap-path-prefix=/home/example-builder=/build-home');
      final rustupIdx = out.indexOf('--remap-path-prefix=/home/example-builder/.rustup=/rustup');
      final cargoIdx = out.indexOf('--remap-path-prefix=/home/example-builder/.cargo=/cargo');
      final repoIdx = out.indexOf('=/ambra');
      expect(homeIdx, greaterThanOrEqualTo(0), reason: out);
      expect(rustupIdx, greaterThan(homeIdx), reason: 'specific prefix must follow \$HOME in rustc');
      expect(cargoIdx, greaterThan(homeIdx), reason: 'specific prefix must follow \$HOME in rustc');
      expect(repoIdx, greaterThanOrEqualTo(0), reason: out);
      expect(out, contains('-ffile-prefix-map=/home/example-builder=/build-home'));
      expect(out, contains('-ffile-prefix-map=/home/example-builder/.cargo=/cargo'));
    });

    test('build-release-apk.sh rejects home-directory staging paths', () {
      for (final badDir in ['/home/alice/ambra-build', '/Users/bob/ambra-build']) {
        final res = Process.runSync(
          'bash',
          ['../scripts/build-release-apk.sh', '--aot-only', '--build-dir', badDir],
        );
        expect(res.exitCode, isNot(0), reason: 'must reject $badDir');
        expect(res.stderr as String, contains('outside /home/ and /Users/'));
      }
    });

    test('check-apk-paths.sh catches leaked home paths in .so and .apk files without false positives', () {
      final tmp = Directory.systemTemp.createTempSync('ambra_path_check_');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final cleanBytes = utf8.encode(
        'package:ambra/src/main.dart\x00'
        '/v1/users/profile\x00'
        'file:///tmp/ambra-release-build/app/.dart_tool/flutter_build/dart_plugin_registrant.dart\x00'
        '/cargo/registry/src/foo.rs\x00',
      );
      final cleanSo = File('${tmp.path}/clean.so')..writeAsBytesSync(cleanBytes);
      final cleanRes = Process.runSync(
        'bash',
        ['../scripts/check-apk-paths.sh', '--no-home-env', cleanSo.path],
      );
      expect(cleanRes.exitCode, 0, reason: '${cleanRes.stdout}${cleanRes.stderr}');

      final leaks = <String, List<int>>{
        'linux_home.so': utf8.encode(
          'prefix\x00file:///home/alice/ambra/app/.dart_tool/flutter_build/dart_plugin_registrant.dart\x00',
        ),
        'macos_users.so': utf8.encode('prefix\x00/Users/bob/.cargo/registry/src/crate/lib.rs\x00'),
        'win_users.so': utf8.encode(r'prefix' '\x00' r'C:\Users\carol\ambra\src\lib.rs' '\x00'),
        'utf16_home.so': _utf16Le('file:///home/alice/ambra/app/lib/main.dart'),
        'utf16_win_users.so': _utf16Le(r'C:\Users\carol\ambra\src\lib.rs'),
      };
      for (final entry in leaks.entries) {
        final f = File('${tmp.path}/${entry.key}')..writeAsBytesSync(entry.value);
        final res = Process.runSync(
          'bash',
          ['../scripts/check-apk-paths.sh', '--no-home-env', f.path],
        );
        expect(res.exitCode, isNot(0), reason: '${entry.key} must fail');
      }

      // Custom $HOME outside /home/ and /Users/.
      final customHomeSo = File('${tmp.path}/custom_home.so')
        ..writeAsBytesSync(utf8.encode('prefix\x00/mnt/builders/ci-user/ambra/src/lib.rs\x00'));
      final customHomeRes = Process.runSync(
        'bash',
        ['../scripts/check-apk-paths.sh', customHomeSo.path],
        environment: {...Platform.environment, 'HOME': '/mnt/builders/ci-user'},
      );
      expect(customHomeRes.exitCode, isNot(0), reason: 'custom \$HOME must fail');

      // APK archives: clean passes, dirty libapp.so fails, dirty libambra_core.so fails, missing libapp.so fails.
      final cleanApk = '${tmp.path}/clean.apk';
      _writeZipEntries(tmp, cleanApk, {
        'lib/arm64-v8a/libapp.so': cleanBytes,
        'lib/arm64-v8a/libambra_core.so': cleanBytes,
      });
      expect(
        Process.runSync('bash', ['../scripts/check-apk-paths.sh', '--no-home-env', cleanApk]).exitCode,
        0,
      );

      final dirtyAppApk = '${tmp.path}/dirty_app.apk';
      _writeZipEntries(tmp, dirtyAppApk, {
        'lib/arm64-v8a/libapp.so': leaks['linux_home.so']!,
        'lib/arm64-v8a/libambra_core.so': cleanBytes,
      });
      expect(
        Process.runSync('bash', ['../scripts/check-apk-paths.sh', '--no-home-env', dirtyAppApk]).exitCode,
        isNot(0),
      );

      final dirtyCoreApk = '${tmp.path}/dirty_core.apk';
      _writeZipEntries(tmp, dirtyCoreApk, {
        'lib/arm64-v8a/libapp.so': cleanBytes,
        'lib/arm64-v8a/libambra_core.so': leaks['macos_users.so']!,
      });
      expect(
        Process.runSync('bash', ['../scripts/check-apk-paths.sh', '--no-home-env', dirtyCoreApk]).exitCode,
        isNot(0),
      );

      final missingLibappApk = '${tmp.path}/missing_libapp.apk';
      _writeZipEntries(tmp, missingLibappApk, {
        'lib/arm64-v8a/libambra_core.so': cleanBytes,
      });
      expect(
        Process.runSync('bash', ['../scripts/check-apk-paths.sh', '--no-home-env', missingLibappApk]).exitCode,
        isNot(0),
      );
    });
  });
}
