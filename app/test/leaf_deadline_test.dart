import 'dart:async';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ambra/src/data/leaf_service.dart';
import 'package:ambra/src/data/wallet_repository.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => '/tmp/leaf-deadline');
  });
  group('wallet lifecycle', () {
    final service = LeafService.instance;
    setUp(() {
      service.open = true;
      service.debugSession('wallet A', 'password A');
      LeafService.debugScopedClose = (_, _) {};
    });
    tearDown(() async {
      await service.stop();
      LeafService.debugScopedClose = null;
      LeafService.debugOpen = null;
      LeafService.debugLibrary = null;
      FlutterSecureStorage.setMockInitialValues({});
    });
    Future<void> timeout() async {
      LeafService.debugLibrary = (_, _) async => throw LeafRefusal('io', 'LEAF_COMMAND_TIMEOUT');
      await expectLater(service.run('coins'), throwsA(isA<LeafRefusal>()));
      LeafService.debugLibrary = (_, _) async => '{"result": []}';
    }

    test('reopen uses captured credentials after repository changes', () async {
      FlutterSecureStorage.setMockInitialValues({
        'ambra.mnemonic': 'wallet B',
        'ambra.leaves.node_password': 'password B',
      });
      expect(await WalletRepository.instance.readMnemonic(), 'wallet B');
      expect(await LeafService.nodePassword(), 'password B');
      await timeout();
      final opened = <String>[];
      LeafService.debugOpen = (dir, mnemonic, password) async {
        opened.addAll([mnemonic, password]);
      };
      expect(await service.run('coins'), isEmpty);
      expect(opened, ['wallet A', 'password A']);
    });

    test('stop during reopen closes the stale wallet with its identity', () async {
      await timeout();
      final entered = Completer<void>();
      final release = Completer<void>();
      final closes = <(String?, String?)>[];
      var nativeOpen = false;
      LeafService.debugScopedClose = (dir, mnemonic) {
        closes.add((dir, mnemonic));
        nativeOpen = false;
      };
      LeafService.debugOpen = (_, _, _) async {
        entered.complete();
        await release.future;
        nativeOpen = true;
      };
      final command = expectLater(service.run('coins'), throwsA(isA<LeafRefusal>()));
      await entered.future;
      await service.stop();
      release.complete();
      await command;
      expect(closes, [(null, null), ('/tmp/leaf-deadline', 'wallet A')]);
      expect(nativeOpen, isFalse);
      expect(service.open, isFalse);
    });

    test('stop resets command tail so a stalled generation cannot block the next', () async {
      final entered = Completer<void>();
      final release = Completer<String>();
      LeafService.debugLibrary = (_, _) {
        entered.complete();
        return release.future;
      };
      final old = service.run('coins');
      await entered.future;
      await service.stop();
      service.open = true;
      LeafService.debugLibrary = (_, _) async => '{"result": []}';
      expect(await service.run('coins').timeout(const Duration(seconds: 2)), isEmpty);
      release.complete('{"result": []}');
      await old;
    });
  });

  test('native timeout closes, reopens, logs and permits later commands', () async {
    final service = LeafService.instance..open = true;
    final logs = <String>[];
    final oldPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) { logs.add(message ?? ''); };
    var closes = 0;
    var reopens = 0;
    var calls = 0;
    LeafService.debugClose = () { closes++; };
    LeafService.debugReopen = () async { reopens++; };
    LeafService.debugLibrary = (command, args) async {
      if (calls++ == 0) throw LeafRefusal('io', 'LEAF_COMMAND_TIMEOUT');
      return '{"result": []}';
    };
    try {
      await expectLater(service.run('coins'), throwsA(isA<LeafRefusal>().having((e) => e.message, 'message', contains('Reading'))));
      expect(await service.run('coins'), isEmpty);
      expect(await service.run('send'), isEmpty);
      expect(closes, 0);
      expect(reopens, 1);
      expect(logs.any((s) => s.contains('coins start')), isTrue);
      expect(logs.any((s) => s.contains(' ms timeout')), isTrue);
      expect(logs.any((s) => s.contains(' ms ok')), isTrue);
    } finally {
      service.open = false;
      LeafService.debugLibrary = null;
      LeafService.debugClose = null;
      LeafService.debugReopen = null;
      debugPrint = oldPrint;
    }
  });
  test('reopen timeout does not claim an unstarted write completed', () async {
    final service = LeafService.instance..open = true;
    LeafService.debugLibrary = (_, _) async => throw LeafRefusal('io', 'LEAF_COMMAND_TIMEOUT');
    LeafService.debugReopen = () async => throw LeafRefusal('io', 'LEAF_COMMAND_TIMEOUT');
    try {
      await expectLater(service.run('coins'), throwsA(isA<LeafRefusal>()));
      await expectLater(service.run('send'), throwsA(isA<LeafRefusal>()
          .having((e) => e.message, 'message', contains('has not started'))));
    } finally {
      LeafService.debugReopen = () async {};
      LeafService.debugLibrary = (_, _) async => '{"result": []}';
      await service.run('coins');
      service.open = false;
      LeafService.debugReopen = null;
      LeafService.debugLibrary = null;
    }
  });
  test('write and unknown timeout outcomes remain uncertain', () {
    expect(leafTimeoutWords('send'), contains('Check your balance and history'));
    expect(leafTimeoutWords('unknown'), contains('may have completed'));
  });
}
