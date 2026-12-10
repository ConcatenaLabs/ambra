// What a release build is made of carries none of the secret store's proof machinery: the deliberate writes
// live in the app's androidTest source set only, and the kill hook does something only in debug builds.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

Iterable<File> _kotlin(String dir) => Directory(dir).existsSync()
    ? Directory(dir).listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.kt') || f.path.endsWith('.java'))
    : const [];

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
}
