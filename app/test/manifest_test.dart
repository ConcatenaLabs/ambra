// The Android manifest's promises that the secret store rests on.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final manifest = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();

  test('no component runs in a process of its own: the job shares the screen\'s process and lock', () {
    expect(RegExp(r'android:process\s*=').hasMatch(manifest), isFalse);
  });

  test('release builds do not allow cleartext traffic', () {
    expect(manifest, contains('android:usesCleartextTraffic="false"'));
    expect(manifest, isNot(contains('android:usesCleartextTraffic="true"')));
    final debug = File('android/app/src/debug/AndroidManifest.xml').readAsStringSync();
    expect(debug, contains('android:usesCleartextTraffic="true"'));
    final profile = File('android/app/src/profile/AndroidManifest.xml').readAsStringSync();
    expect(profile, isNot(contains('android:usesCleartextTraffic="true"')));
  });

  test('nothing is backed up or carried to another phone', () {
    expect(manifest, contains('android:allowBackup="false"'));
    expect(manifest, contains('android:dataExtractionRules="@xml/data_extraction_rules"'));
    expect(manifest, contains('android:fullBackupContent="@xml/backup_rules"'));
    final rules = File('android/app/src/main/res/xml/data_extraction_rules.xml').readAsStringSync();
    for (final section in ['cloud-backup', 'device-transfer']) {
      final body = RegExp('<$section>([\\s\\S]*?)</$section>').firstMatch(rules)!.group(1)!;
      for (final domain in ['root', 'file', 'database', 'sharedpref', 'external']) {
        expect(body, contains('<exclude domain="$domain" path="." />'), reason: '$section $domain');
      }
    }
  });
}
