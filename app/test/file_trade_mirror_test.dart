// The trade copies on disk ([FileTradeMirror]) use only synchronous file calls.
//
// Dart serves asynchronous file calls from the same worker threads as its DNS lookups. On a network whose
// DNS never answers, those threads sit in the lookup and an asynchronous read of a trade copy waits for
// minutes: seen on a device, where the found-again card did not appear for over nine minutes. Here every
// file and folder the mirror touches refuses every asynchronous call, so a change back to one fails.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/trade_slots.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// A real file or folder (made outside the overrides) that answers only the synchronous calls the mirror
/// needs; anything else, every asynchronous call included, throws.
class _SyncOnlyFile implements File {
  _SyncOnlyFile(String path) : _f = Zone.root.run(() => File(path));
  final File _f;
  @override
  String get path => _f.path;
  @override
  bool existsSync() => _f.existsSync();
  @override
  String readAsStringSync({Encoding encoding = utf8}) => _f.readAsStringSync(encoding: encoding);
  @override
  void writeAsStringSync(String contents,
          {FileMode mode = FileMode.write, Encoding encoding = utf8, bool flush = false}) =>
      _f.writeAsStringSync(contents, mode: mode, encoding: encoding, flush: flush);
  @override
  void deleteSync({bool recursive = false}) => _f.deleteSync(recursive: recursive);
  @override
  dynamic noSuchMethod(Invocation i) => throw StateError('the mirror used ${i.memberName} on a file');
}

class _SyncOnlyDir implements Directory {
  _SyncOnlyDir(String path) : _d = Zone.root.run(() => Directory(path));
  final Directory _d;
  @override
  String get path => _d.path;
  @override
  bool existsSync() => _d.existsSync();
  @override
  void createSync({bool recursive = false}) => _d.createSync(recursive: recursive);
  @override
  dynamic noSuchMethod(Invocation i) => throw StateError('the mirror used ${i.memberName} on a folder');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory docs;

  setUp(() {
    docs = Directory.systemTemp.createTempSync('mirror-sync');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'), (c) async => docs.path);
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), null);
    docs.deleteSync(recursive: true);
  });

  for (final dirName in ['trade-mirror', 'trade-kept']) {
    test('$dirName: write, read, delete and a missing copy, with no asynchronous file call', () async {
      await IOOverrides.runZoned(() async {
        final m = FileTradeMirror(dirName: dirName);
        expect(await m.read('ambra.subswaps'), isNull);
        await m.write('ambra.subswaps', '[{"id":"a"}]');
        expect(await m.read('ambra.subswaps'), '[{"id":"a"}]');
        await m.delete('ambra.subswaps');
        expect(await m.read('ambra.subswaps'), isNull);
      }, createFile: _SyncOnlyFile.new, createDirectory: _SyncOnlyDir.new);
      expect(Directory('${docs.path}/$dirName').existsSync(), isTrue);
    });
  }
}
