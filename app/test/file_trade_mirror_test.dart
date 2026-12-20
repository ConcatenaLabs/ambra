import 'dart:io';
import 'package:ambra/src/data/trade_slots.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late FileTradeMirror mirror;
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  setUp(() {
    root = Directory.systemTemp.createTempSync('ambra-mirror-');
    mirror = FileTradeMirror();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async => root.path);
  });
  tearDown(() {
    root.deleteSync(recursive: true);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });
  test(
    'directory creation, missing records, atomic replacement and deletion',
    () async {
      expect(await mirror.read('record'), isNull);
      expect(Directory('${root.path}/trade-mirror').existsSync(), isTrue);
      await mirror.delete('record');
      await mirror.write('record', '[1]');
      await mirror.write('record', '[2]');
      expect(await mirror.read('record'), '[2]');
      expect(
        File('${root.path}/trade-mirror/record.json.tmp').existsSync(),
        isFalse,
      );
      await mirror.delete('record');
      expect(await mirror.read('record'), isNull);
    },
  );
  test(
    'failed write preserves original; corrupt content remains intact',
    () async {
      await mirror.write('record', 'not json');
      Directory('${root.path}/trade-mirror/record.json.tmp').createSync();
      await expectLater(
        mirror.write('record', '[]'),
        throwsA(isA<FileSystemException>()),
      );
      expect(await mirror.read('record'), 'not json');
      File('${root.path}/trade-mirror/record.json').writeAsBytesSync([0xff]);
      await expectLater(
        mirror.read('record'),
        throwsA(isA<FileSystemException>()),
      );
    },
  );
  test('directory failure propagates and retries', () async {
    final blocker = File('${root.path}/trade-mirror')
      ..writeAsStringSync('blocked');
    await expectLater(
      mirror.read('record'),
      throwsA(isA<FileSystemException>()),
    );
    blocker.deleteSync();
    await mirror.write('record', '[]');
    expect(await mirror.read('record'), '[]');
  });
  test('hot paths do not dispatch asynchronous filesystem calls', () {
    final source = File('lib/src/data/trade_slots.dart')
        .readAsStringSync()
        .split('class FileTradeMirror')
        .last
        .split('class NoTradeMirror')
        .first;
    expect(
      RegExp(
        r'\.(exists|create|readAsString|writeAsString|delete|rename)\(',
      ).hasMatch(source),
      isFalse,
    );
  });
}
