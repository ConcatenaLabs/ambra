// The direct check that the encrypted store opened this session ([StoreFile]), on synthetic files
// built by hand (nothing here came from a device), and against the plugin source the build uses.

import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/secure_store.dart';
import 'package:flutter_test/flutter_test.dart';

const _p = StoreFile.keyPrefix;
const _keysets = '<string name="__androidx_security_crypto_encrypted_prefs_key_keyset__">k</string>'
    '<string name="__androidx_security_crypto_encrypted_prefs_value_keyset__">v</string>';

String xml(List<String> names, {bool keysets = true}) =>
    "<?xml version='1.0' encoding='utf-8' standalone='yes' ?>\n<map>\n"
    '${keysets ? _keysets : ''}${names.map((n) => '    <string name="$n">x</string>\n').join()}</map>\n';

String plainName(String key) => '${_p}_$key';
String encName(String key) => base64Encode(utf8.encode('ciphertext-of-$key-0123456789'));

void main() {
  group('what the file says', () {
    test('encrypted entries only, and the plugin returned them: opened', () {
      final f = xml([encName('a'), encName('b')]);
      expect(StoreFile.parse(f)!.encrypted, 2);
      expect(StoreFile.verdict(StoreFile.parse(f), {'a', 'b'}), StoreFileVerdict.opened);
    });
    test('encrypted entries the plugin did not return: did not open', () {
      expect(StoreFile.verdict(StoreFile.parse(xml([encName('a'), encName('b')])), {}), StoreFileVerdict.didNotOpen);
    });
    test('mixed, and the plugin returned only the plain ones: did not open', () {
      final f = xml([encName('a'), plainName('node'), plainName('ccy')]);
      expect(StoreFile.parse(f)!.plain, {'node', 'ccy'});
      expect(StoreFile.verdict(StoreFile.parse(f), {'node', 'ccy'}), StoreFileVerdict.didNotOpen);
    });
    test('mixed, and the plugin returned an encrypted one too: opened', () {
      expect(StoreFile.verdict(StoreFile.parse(xml([encName('a'), plainName('node')])), {'node', 'a'}), StoreFileVerdict.opened);
    });
    test('plain entries only (an earlier version that never used the encrypted mode): opened', () {
      expect(StoreFile.verdict(StoreFile.parse(xml([plainName('node')], keysets: false)), {'node'}), StoreFileVerdict.opened);
    });
    test('empty: nothing encrypted could be missed', () {
      expect(StoreFile.verdict(StoreFile.parse('<map />'), {}), StoreFileVerdict.opened);
      expect(StoreFile.verdict(StoreFile.parse(xml([])), {}), StoreFileVerdict.opened);
    });
    test('the cipher choice entries are not values', () {
      final f = '<map><string name="FlutterSecureSAlgorithmKey">RSA</string>'
          '<string name="FlutterSecureSAlgorithmStorage">AES</string></map>';
      expect(StoreFile.parse(f)!.encrypted, 0);
    });
    test('no file, not a preferences file, or a name of no known form: no verdict', () {
      expect(StoreFile.verdict(null, {}), StoreFileVerdict.unknown);
      expect(StoreFile.verdict(StoreFile.parse('<map><string name="half'), {}), StoreFileVerdict.unknown);
      expect(StoreFile.verdict(StoreFile.parse('not xml at all'), {}), StoreFileVerdict.unknown);
      expect(StoreFile.verdict(StoreFile.parse(xml([encName('a'), 'some.other.name'])), {}), StoreFileVerdict.unknown);
    });
    test('a file that cannot be read gives no verdict', () async {
      final dir = Directory.systemTemp.createTempSync('ambra-file-');
      addTearDown(() => dir.deleteSync(recursive: true));
      StoreFile.path = () async => '${dir.path}/absent.xml';
      expect(await StoreFile.check({}), StoreFileVerdict.unknown);
      final d = Directory('${dir.path}/a-directory.xml')..createSync();
      StoreFile.path = () async => d.path;
      expect(await StoreFile.check({}), StoreFileVerdict.unknown);
    });
  });

  test("the plugin's file name and key prefix are the ones the check reads", () {
    // The plugin source the build uses, from the package config pub wrote.
    final config = jsonDecode(File('.dart_tool/package_config.json').readAsStringSync()) as Map;
    final pkg = (config['packages'] as List).cast<Map>().firstWhere((p) => p['name'] == 'flutter_secure_storage');
    var root = '${pkg['rootUri']}';
    root = root.startsWith('file://') ? Uri.parse(root).toFilePath() : File('.dart_tool/$root').absolute.path;
    final java = File('$root/android/src/main/java/com/it_nomads/fluttersecurestorage/FlutterSecureStorage.java')
        .readAsStringSync();
    expect(RegExp(r'SHARED_PREFERENCES_NAME = "([^"]+)"').firstMatch(java)!.group(1), StoreFile.fileName,
        reason: 'the plugin renamed its file: recheck StoreFile before upgrading it');
    expect(RegExp(r'ELEMENT_PREFERENCES_KEY_PREFIX = "([^"]+)"').firstMatch(java)!.group(1), StoreFile.keyPrefix,
        reason: 'the plugin changed its key prefix: recheck StoreFile before upgrading it');
    // Every key is stored with the prefix, and readAll returns only names that carry it.
    expect(java, contains('return ELEMENT_PREFERENCES_KEY_PREFIX + "_" + key;'));
    expect(java, contains('if (keyWithPrefix.contains(ELEMENT_PREFERENCES_KEY_PREFIX)) {'));
    // The encrypted mode encrypts names (deterministic AES-SIV) and values: the check counts encrypted
    // entries by their base64 names. A host test reads the source, so it notices a plugin that stops
    // asking for name encryption, not a library that would behave otherwise at run time.
    expect(java, contains('EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV'),
        reason: 'the plugin no longer encrypts names: the check could not tell encrypted entries apart');
    expect(java, contains('EncryptedSharedPreferences.create('));
    final factory = File('$root/android/src/main/java/com/it_nomads/fluttersecurestorage/ciphers/StorageCipherFactory.java')
        .readAsStringSync();
    expect(factory, contains('ELEMENT_PREFERENCES_ALGORITHM_PREFIX = "FlutterSecureSAlgorithm"'));
  });
}
