import 'dart:io';
import 'dart:convert';
import 'package:ambra/src/data/trade_slots.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class FailingFile implements File {
  FailingFile(this.file, this.failWrite);
  final File file;
  final bool failWrite;
  @override
  void writeAsStringSync(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) {
    file.writeAsStringSync(
      contents,
      mode: mode,
      encoding: encoding,
      flush: flush,
    );
    if (failWrite) throw const FileSystemException('write failed');
  }

  @override
  File renameSync(String path) =>
      throw const FileSystemException('rename failed');
  @override
  bool existsSync() => file.existsSync();
  @override
  void deleteSync({bool recursive = false}) =>
      file.deleteSync(recursive: recursive);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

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
  for (final failWrite in [true, false]) {
    test(
      'failure cleans temporary file and preserves original: $failWrite',
      () async {
        await mirror.write('record', 'original');
        final paths = <String>[];
        final failing = FileTradeMirror(
          tempFileFactory: (path) {
            paths.add(path);
            return FailingFile(File(path), failWrite);
          },
        );
        for (var i = 0; i < 2; i++) {
          await expectLater(
            failing.write('record', 'replacement'),
            throwsA(isA<FileSystemException>()),
          );
          expect(await mirror.read('record'), 'original');
          expect(
            Directory(
              '${root.path}/trade-mirror',
            ).listSync().where((entry) => entry.path.endsWith('.tmp')),
            isEmpty,
          );
        }
        expect(paths.toSet().length, 2);
        expect(
          paths.every(
            (path) =>
                path.startsWith(
                  '${root.path}/trade-mirror/record.json.$pid.',
                ) &&
                path.endsWith('.tmp'),
          ),
          isTrue,
        );
      },
    );
  }
  test('corrupt content remains intact', () async {
    await mirror.write('record', 'not json');
    expect(await mirror.read('record'), 'not json');
    File('${root.path}/trade-mirror/record.json').writeAsBytesSync([0xff]);
    await expectLater(
      mirror.read('record'),
      throwsA(isA<FileSystemException>()),
    );
  });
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
}
