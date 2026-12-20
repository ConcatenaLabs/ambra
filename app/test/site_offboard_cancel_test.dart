// A site's move out of the Ark (prepareCoins) that ends while it waits: LeafService.payCancellable
// and payThroughRelease read the request's end before every command they ask of the library, after
// the wallet's restore and after every wait for a round, so nothing is asked once it has ended. A
// command the library already answered stands, so what it moved is counted.
import 'dart:async';
import 'dart:convert';

import 'package:ambra/src/data/leaf_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FrbLike {
  _FrbLike(this.message);
  final String message;
  @override
  String toString() => message;
}

String _refusal(Map<String, Object?> error) => jsonEncode({'error': error});

Matcher get _ended => throwsA(isA<LeafRefusal>().having((r) => r.code, 'code', 'ended').having((r) => r.message, 'message', kPayEnded));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('payThroughRelease, with the request able to end', () {
    test('ended before anything is asked: nothing is asked', () async {
      final asked = <String>[];
      await expectLater(
          payThroughRelease('offboard', const {}, run: (cmd, args) async => asked.add(cmd), cancelled: () => true), _ended);
      expect(asked, isEmpty);
    });

    test('ended while a round frees the planned coins: the move is never asked again', () async {
      var ended = false;
      final asked = <String>[];
      Future<dynamic> run(String cmd, Map<String, dynamic> args) async {
        asked.add(cmd);
        switch (cmd) {
          case 'offboard':
            throw _FrbLike(_refusal({'kind': 'planned', 'message': 'planned coins would cover it', 'asset': 'aa', 'release': ['c1']}));
          case 'coins':
            return [
              {'leaf_id': 'c1', 'state': 'given'},
            ];
        }
        return <String, dynamic>{};
      }

      final waits = <ReleaseWait?>[];
      await expectLater(
          payThroughRelease('offboard', {'asset': 'aa'}, run: run, onWait: waits.add, sleep: (_) async => ended = true, cancelled: () => ended),
          _ended);
      expect(asked, ['offboard', 'plan_release', 'sync', 'coins'], reason: 'nothing asked after the wait in which it ended');
      expect(waits.last, isNull, reason: 'the wait is told ended');
      // Not ended: the same wait asks the move again once the round is through.
      final again = <String>[];
      var free = false;
      final out = await payThroughRelease('offboard', {'asset': 'aa'}, run: (cmd, args) async {
        again.add(cmd);
        if (cmd == 'offboard' && !free) {
          throw _FrbLike(_refusal({'kind': 'planned', 'message': 'planned coins would cover it', 'asset': 'aa', 'release': ['c1']}));
        }
        if (cmd == 'coins') {
          free = true;
          return [
            {'leaf_id': 'c1', 'state': 'spent'},
          ];
        }
        return cmd == 'offboard' ? {'offboard': 'o1'} : <String, dynamic>{};
      }, sleep: (_) async {}, cancelled: () => false);
      expect(out, {'offboard': 'o1'});
      expect(again.where((c) => c == 'offboard'), hasLength(2));
    });

    test('ended while coins settle first: no further settle, and the move is never asked again', () async {
      var ended = false;
      final asked = <String>[];
      Future<dynamic> run(String cmd, Map<String, dynamic> args) async {
        asked.add(cmd);
        if (cmd == 'offboard') {
          throw _FrbLike(_refusal({'kind': 'settle_first', 'message': 'coins still arriving', 'coins': ['c9']}));
        }
        if (cmd == 'settle_first') return {'ready': false};
        return <String, dynamic>{};
      }

      await expectLater(
          payThroughRelease('offboard', {'asset': 'aa'}, run: run, sleep: (_) async => ended = true, cancelled: () => ended), _ended);
      expect(asked, ['offboard', 'settle_first']);
    });

    test('ended while a coin waits to be called live: the move is never asked again', () async {
      var ended = false;
      final asked = <String>[];
      await expectLater(
          payThroughRelease('offboard', {'asset': 'aa'}, run: (cmd, args) async {
            asked.add(cmd);
            if (cmd == 'offboard') throw _FrbLike(_refusal({'kind': 'refused', 'message': 'coin not_live yet', 'code': 'not_live'}));
            return <String, dynamic>{};
          }, sleep: (_) async => ended = true, cancelled: () => ended),
          _ended);
      expect(asked, ['offboard']);
    });

    test('ended while channels close into a round: nothing more is given up, and the move is never asked again', () async {
      var ended = false;
      final asked = <String>[];
      await expectLater(
          payThroughRelease('offboard', {'asset': 'aa'}, run: (cmd, args) async {
            asked.add(cmd);
            if (cmd == 'offboard') throw _FrbLike(_refusal({'kind': 'in_channel', 'message': 'in a channel', 'close': ['ch1']}));
            if (cmd == 'quote') {
              ended = true;
              return {'coins': []};
            }
            return <String, dynamic>{};
          }, sleep: (_) async {}, cancelled: () => ended),
          _ended);
      expect(asked, ['offboard', 'quote'], reason: 'never participate, never the move again');
    });

    test('ended while the library makes the move: its answer stands, so what moved is counted', () async {
      var ended = false;
      final out = await payThroughRelease('offboard', {'asset': 'aa'}, run: (cmd, args) async {
        ended = true;
        return {'offboard': 'o1'};
      }, cancelled: () => ended);
      expect(out, {'offboard': 'o1'});
    });
  });

  group('LeafService.payCancellable', () {
    final service = LeafService.instance;
    late List<String> asked;
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      asked = [];
      service.open = true;
      LeafService.debugLibrary = (command, argsJson) async {
        asked.add(command);
        return jsonEncode({
          'result': {'offboard': 'o1'},
        });
      };
    });
    tearDown(() {
      service.restoring = null;
      service.open = false;
      LeafService.debugLibrary = null;
    });

    test('cancellation during reopen prevents native dispatch', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'), (_) async => '/tmp/site-reopen');
      LeafService.debugLibrary = (_, _) async => throw LeafRefusal('io', 'LEAF_COMMAND_TIMEOUT');
      await expectLater(service.run('coins'), throwsA(isA<LeafRefusal>()));
      final entered = Completer<void>();
      final release = Completer<void>();
      LeafService.debugReopen = () async {
        entered.complete();
        await release.future;
      };
      LeafService.debugLibrary = (command, _) async {
        asked.add(command);
        return '{"result": {"offboard": "o1"}}';
      };
      var ended = false;
      try {
        final paying = service.payCancellable('offboard', const {}, cancelled: () => ended);
        final checked = expectLater(paying, _ended);
        await entered.future;
        ended = true;
        release.complete();
        await checked;
        expect(asked, isEmpty);
        expect(await service.payCancellable('offboard', const {}, cancelled: () => false), {'offboard': 'o1'});
        expect(asked, ['offboard']);
      } finally {
        LeafService.debugReopen = null;
      }
    });

    test('ended while the wallet restores: refused, the library never asked', () async {
      service.restoring = RestoreState(since: DateTime.now());
      var ended = false;
      final paying = service.payCancellable('offboard', {'asset': 'aa', 'amount': '5', 'address': 'tex1q'}, cancelled: () => ended);
      final settled = paying.then<Object?>((v) => v, onError: (Object e) => e);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      ended = true;
      final t = Stopwatch()..start();
      expect(payEndedRefusal((await settled)!), isTrue);
      expect(t.elapsedMilliseconds, lessThan(1500));
      expect(asked, isEmpty);
      expect(service.releasing, isNull);
    });

    test('ended as the restore finishes: refused right after it, the library never asked', () async {
      service.restoring = RestoreState(since: DateTime.now());
      var ended = false;
      final paying = service.payCancellable('offboard', {'asset': 'aa', 'amount': '5', 'address': 'tex1q'}, cancelled: () => ended);
      final settled = paying.then<Object?>((v) => v, onError: (Object e) => e);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      // The restore ends and the request with it, together: the move that waited for it is not made.
      service.restoring = null;
      ended = true;
      expect(payEndedRefusal((await settled)!), isTrue);
      expect(asked, isEmpty);
    });

    test('ended while the move waits behind another of the library\'s commands: never made', () async {
      final busy = Completer<void>();
      LeafService.debugLibrary = (command, argsJson) async {
        asked.add(command);
        if (command == 'sync') await busy.future;
        return jsonEncode({
          'result': {'offboard': 'o1'},
        });
      };
      // The wallet's own upkeep holds the library.
      final upkeep = service.run('sync');
      await pumpEventQueue();
      var ended = false;
      final paying = service.payCancellable('offboard', {'asset': 'aa', 'amount': '5', 'address': 'tex1q'}, cancelled: () => ended);
      final settled = paying.then<Object?>((v) => v, onError: (Object e) => e);
      await pumpEventQueue();
      expect(asked, ['sync'], reason: 'the move waits its turn');
      ended = true;
      busy.complete();
      await upkeep;
      expect(payEndedRefusal((await settled)!), isTrue);
      expect(asked, ['sync'], reason: 'never made once its turn came');
      // An ask that lasts is made in its turn.
      final later = service.payCancellable('offboard', {'asset': 'aa', 'amount': '5', 'address': 'tex1q'}, cancelled: () => false);
      expect(await later, {'offboard': 'o1'});
      expect(asked, ['sync', 'offboard']);
    });

    test('not ended: made once the restore finishes, as asked', () async {
      service.restoring = RestoreState(since: DateTime.now());
      final paying = service.payCancellable('offboard', {'asset': 'aa', 'amount': '5', 'address': 'tex1q'}, cancelled: () => false);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(asked, isEmpty, reason: 'it waits for the restore');
      service.restoring = null;
      expect(await paying, {'offboard': 'o1'});
      expect(asked, ['offboard']);
    });
  });
}
