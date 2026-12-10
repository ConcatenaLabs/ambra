// A wallet moves to another phone by its recovery phrase only: nothing of Ambra's leaves the phone by
// cloud backup or by a phone-to-phone transfer. The secure store could not be opened on the other
// phone, and the trade copies beside it hold swap secrets.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _domains = ['root', 'file', 'database', 'sharedpref', 'external'];
const _deviceDomains = ['device_root', 'device_file', 'device_database', 'device_sharedpref'];

void main() {
  final manifest = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();

  test('the manifest turns backup off and names both rule files', () {
    expect(manifest, contains('android:allowBackup="false"'));
    expect(manifest, contains('android:dataExtractionRules="@xml/data_extraction_rules"'));
    expect(manifest, contains('android:fullBackupContent="@xml/backup_rules"'));
  });

  test('Android 12 and later: every domain excluded from cloud backup, device transfer and transfer to an iPhone', () {
    final rules = File('android/app/src/main/res/xml/data_extraction_rules.xml').readAsStringSync();
    for (final section in ['cloud-backup', 'device-transfer', 'cross-platform-transfer platform="ios"']) {
      final close = section.split(' ').first;
      final body = RegExp('<$section>(.*?)</$close>', dotAll: true).firstMatch(rules)!.group(1)!;
      expect(body, isNot(contains('<include')), reason: section);
      for (final d in [..._domains, ..._deviceDomains]) {
        expect(body, contains('<exclude domain="$d" path="." />'), reason: '$section: $d');
      }
    }
  });

  test('Android 11 and lower: every domain excluded', () {
    final rules = File('android/app/src/main/res/xml/backup_rules.xml').readAsStringSync();
    expect(rules, isNot(contains('<include')));
    for (final d in _domains) {
      expect(rules, contains('<exclude domain="$d" path="." />'), reason: d);
    }
  });
}
