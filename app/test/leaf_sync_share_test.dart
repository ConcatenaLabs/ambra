// The leaf library's commands through LeafService while trades are open (ambra#129): one sync
// answers every caller that asks while it waits for its turn, a caller asking while one runs waits
// for the one after it (shared likewise), a person's command goes before the wallet's own, a
// sync's failure reaches every caller that shared it without holding the line, and a sync of a
// wallet closed meanwhile touches nothing of the next one's.
//
//   cd app && flutter test test/leaf_sync_share_test.dart

import 'dart:async';
import 'dart:convert';

import 'package:ambra/src/data/leaf_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A stand-in library: the commands in the order it ran them, each answered at once unless held
/// ([hold], until [release]) or made to fail ([fails]). A command answers with what it saw as it
/// began: a sync held while [syncAnswer] changes (a coin spent elsewhere, a block landed) answers
/// what was before.
class _Library {
  final ran = <String>[];
  final syncArgs = <Map>[];
  final _gates = <String, Completer<void>>{};
  final fails = <String, String>{};
  Map<String, dynamic> syncAnswer = {'mailbox': {'accepted': []}};

  void hold(String command) => _gates[command] = Completer<void>();
  void release(String command) => _gates.remove(command)!.complete();

  Future<String> call(String command, String argsJson) async {
    ran.add(command);
    if (command == 'sync') syncArgs.add(jsonDecode(argsJson) as Map);
    final answer = jsonEncode({'result': _answer(command)});
    final gate = _gates[command];
    if (gate != null) await gate.future;
    final fail = fails[command];
    if (fail != null) throw fail;
    return answer;
  }

  Object? _answer(String command) => switch (command) {
        'sync' => syncAnswer,
        'coins' || 'claims' || 'participations' || 'channels' => [],
        'schedule' => null,
        _ => {'command': command},
      };

  int get syncs => ran.where((c) => c == 'sync').length;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final service = LeafService.instance;
  late _Library lib;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    lib = _Library();
    LeafService.debugLibrary = lib.call;
    LeafService.debugScopedClose = (_, _) {};
    service.open = true;
  });
  tearDown(() async {
    await service.stop();
    LeafService.debugLibrary = null;
    LeafService.debugScopedClose = null;
  });

  group('one sync for every caller', () {
    test('syncs asked while one waits for its turn are that one: the library syncs once for all of them, at the most pressing caller\'s priority', () async {
      lib.hold('coins');
      final busy = service.run('coins', const {}, LeafPriority.user);
      await pumpEventQueue();
      // The wallet's own read, asked before any sync.
      final upkeep = service.run('balance');
      // The schedule's sync, a trade followed to its end, a payment waiting for a round, a person's.
      final asked = [
        service.run('sync'),
        service.pay('sync', const {}, true, false),
        service.run('sync', const {}, LeafPriority.waiting),
        service.run('sync', const {}, LeafPriority.user),
      ];
      await pumpEventQueue();
      expect(lib.ran, ['coins'], reason: 'nothing more is asked of the library while the sync waits');
      lib.release('coins');
      await busy;
      final answers = await Future.wait(asked);
      await upkeep;
      expect(lib.syncs, 1, reason: 'one sync after the command running, never four back to back');
      expect(lib.ran, ['coins', 'sync', 'balance'],
          reason: 'the shared sync went at the person\'s priority, before the upkeep read asked before it');
      for (final a in answers) {
        expect(identical(a, answers.first), isTrue, reason: 'every caller has that sync\'s answer');
      }
      // Once it has answered, the next caller's sync is a new one.
      await service.run('sync');
      expect(lib.syncs, 2);
    });

    test('a sync asked while one runs is never that one: every caller asking meanwhile shares one sync after it', () async {
      lib.hold('sync');
      final running = service.run('sync');
      await pumpEventQueue();
      expect(lib.ran, ['sync']);
      final stale = lib.syncAnswer;
      // Meanwhile, elsewhere: another device of the phrase spends a coin, a maker completes a swap,
      // a block lands on the operator. The sync running began before and cannot show it.
      lib.syncAnswer = {
        'mailbox': {'accepted': []},
        'after': 'what happened elsewhere',
      };
      // The wallet's own read, asked before the callers below.
      final read = service.run('coins');
      final asked = [
        service.run('sync'),
        service.pay('sync', const {}, true, false),
        service.run('sync', const {}, LeafPriority.waiting),
        service.run('sync', const {}, LeafPriority.user),
      ];
      await pumpEventQueue();
      expect(lib.ran, ['sync'], reason: 'nothing more is asked of the library while the first sync runs');
      lib.release('sync');
      final first = await running;
      expect(first, stale);
      final answers = await Future.wait(asked);
      await read;
      for (final a in answers) {
        expect(identical(a, first), isFalse, reason: 'no caller has the answer of a sync that began before it asked');
        expect(a, lib.syncAnswer, reason: 'every caller sees what happened before it asked');
        expect(identical(a, answers.first), isTrue, reason: 'one sync after the running one answers every caller');
      }
      expect(lib.syncs, 2, reason: 'the one running and one after it for the four callers: not one, nor five');
      expect(lib.ran, ['sync', 'sync', 'coins'],
          reason: 'the sync after it went at the person\'s priority, before the upkeep read asked before it');
    });

    test('however many callers ask, each set of arguments has at most one sync running and one waiting', () async {
      lib.hold('sync');
      final first = service.run('sync');
      await pumpEventQueue();
      final second = [for (var i = 0; i < 5; i++) service.run('sync', const {}, i.isEven ? LeafPriority.upkeep : LeafPriority.waiting)];
      await pumpEventQueue();
      expect(lib.syncs, 1);
      // The first ends; the one after it begins, and is held in turn.
      lib.release('sync');
      lib.hold('sync');
      await first;
      await pumpEventQueue();
      expect(lib.syncs, 2, reason: 'the five callers\' sync began once the first ended');
      // Callers asking now that it runs wait for the one after it, never for it.
      final third = [for (var i = 0; i < 5; i++) service.run('sync')];
      await pumpEventQueue();
      expect(lib.syncs, 2, reason: 'nothing more is asked while it runs');
      lib.release('sync');
      final b = await Future.wait(second);
      final c = await Future.wait(third);
      expect(lib.syncs, 3, reason: 'three syncs for eleven callers, never one per caller');
      for (final a in b) {
        expect(identical(a, b.first), isTrue);
      }
      for (final a in c) {
        expect(identical(a, c.first), isTrue);
      }
      expect(identical(b.first, c.first), isFalse, reason: 'a caller asking while a sync runs has the one after it');
    });

    test('a sync with other arguments is its own', () async {
      lib.hold('coins');
      final busy = service.run('coins');
      final a = service.run('sync', const {'deposits': false});
      final b = service.run('sync');
      final c = service.run('sync', const {'deposits': false});
      await pumpEventQueue();
      lib.release('coins');
      await Future.wait([busy, a, b, c]);
      expect(lib.syncArgs, [
        {'deposits': false},
        <String, dynamic>{},
      ]);
    });

    test('a queued sync a more pressing caller joins goes at that caller\'s priority, in the place it was asked', () async {
      lib.hold('coins');
      final busy = service.run('coins');
      await pumpEventQueue();
      final others = [
        service.run('balance'),
        service.pay('swaps', const {}, true, false),
        service.run('sync'),
        service.run('plans'),
      ];
      await pumpEventQueue();
      // A person's payment waits on that sync: it goes before the trade's read asked before it.
      final joined = service.run('sync', const {}, LeafPriority.user);
      lib.release('coins');
      await Future.wait([busy, ...others, joined]);
      expect(lib.ran, ['coins', 'sync', 'swaps', 'balance', 'plans']);
    });

    test('a sync joined by a trade followed to its end goes before the upkeep asked before it', () async {
      lib.hold('coins');
      final busy = service.run('coins');
      await pumpEventQueue();
      final others = [service.run('balance'), service.run('sync'), service.run('plans')];
      await pumpEventQueue();
      final joined = service.pay('sync', const {}, true, false);
      lib.release('coins');
      await Future.wait([busy, ...others, joined]);
      expect(lib.ran, ['coins', 'sync', 'balance', 'plans']);
    });

    test('two syncs of the wallet\'s own that share one tell each coin it took in once', () async {
      lib.syncAnswer = {
        'mailbox': {
          'accepted': [
            {'leaf_id': 'c1', 'asset': 'aa' * 32, 'value': '5'},
          ],
        },
      };
      lib.hold('coins');
      final busy = service.run('coins');
      await pumpEventQueue();
      final before = service.arrivedCount;
      final a = service.syncNow(by: 'tick');
      final b = service.syncNow(by: 'receive', priority: LeafPriority.waiting);
      await pumpEventQueue();
      lib.release('coins');
      await busy;
      final answers = await Future.wait([a, b]);
      expect(identical(answers[0], answers[1]), isTrue);
      expect(lib.syncs, 1);
      expect(service.arrivedCount - before, 1, reason: 'the coin is counted and told once');
    });
  });

  group('a person\'s command first', () {
    test('a payment and a quote\'s read asked behind syncs and the upkeep wait only for the command running', () async {
      // The reliability run's 117 s payment: three syncs and the upkeep's reads were asked first.
      lib.hold('sync');
      final upkeep = [
        service.run('sync'),
        service.run('balance'),
        service.run('coins'),
        service.run('participations'),
        service.run('sync', const {'deposits': false}),
      ];
      await pumpEventQueue();
      final follow = service.pay('swaps', const {}, true, false);
      final read = service.pay('swap_read', const {'offer': 'o'}, true);
      final send = service.pay('send', const {'request': 'r', 'asset': 'a', 'amount': '1'}, true);
      await pumpEventQueue();
      expect(lib.ran, ['sync'], reason: 'the sync running is not cut short');
      lib.release('sync');
      await Future.wait([...upkeep, follow, read, send]);
      expect(lib.ran.take(4), ['sync', 'swap_read', 'send', 'swaps'],
          reason: 'the person\'s commands first, as asked, then the trade followed, then the upkeep');
      expect(lib.ran.skip(4), ['balance', 'coins', 'participations', 'sync']);
    });

    test('the steps of a payment\'s wait for a round go by the wait\'s runner, the payment by its own', () async {
      final asked = <(String, String)>[];
      var free = false;
      final out = await payThroughRelease('send', const {'asset': 'aa'}, run: (c, a) async {
        asked.add(('person', c));
        if (c == 'send' && !free) {
          throw jsonEncode({
            'error': {'kind': 'planned', 'message': 'planned coins would cover it', 'asset': 'aa', 'release': ['c1']},
          });
        }
        return {'sent': true};
      }, waits: (c, a) async {
        asked.add(('waiting', c));
        if (c == 'coins') {
          free = true;
          return [
            {'leaf_id': 'c1', 'state': 'spent'},
          ];
        }
        return <String, dynamic>{};
      }, sleep: (_) async {});
      expect(out, {'sent': true});
      expect(asked, [
        ('person', 'send'),
        ('waiting', 'plan_release'),
        ('waiting', 'sync'),
        ('waiting', 'coins'),
        ('person', 'send'),
      ]);
    });
  });

  group('failures', () {
    test('a sync that fails answers every caller that shared it with the failure; the next sync is asked anew and the line goes on', () async {
      lib.hold('coins');
      final busy = service.run('coins');
      await pumpEventQueue();
      lib.fails['sync'] = 'the node did not answer';
      final shared = [
        service.run('sync'),
        service.pay('sync', const {}, true, false),
        service.run('sync', const {}, LeafPriority.user),
      ];
      final checked = [
        for (final s in shared) expectLater(s, throwsA(isA<LeafRefusal>().having((r) => r.message, 'message', 'the node did not answer'))),
      ];
      final send = service.pay('send', const {'request': 'r', 'asset': 'a', 'amount': '1'}, true);
      await pumpEventQueue();
      lib.release('coins');
      await busy;
      await Future.wait(checked);
      expect(await send, {'command': 'send'}, reason: 'the failed sync never holds the line');
      expect(lib.syncs, 1);
      lib.fails.remove('sync');
      expect(await service.run('sync'), lib.syncAnswer, reason: 'a new sync, not the failed one');
      expect(lib.syncs, 2);
    });

    test('a caller whose ask ended never stops a sync another caller waits on; a sync every caller left is never made', () async {
      lib.hold('coins');
      final busy = service.run('coins');
      await pumpEventQueue();
      var endedA = false;
      final a = service.runCancellable('sync', const {}, () => endedA);
      final b = service.run('sync');
      endedA = true;
      await pumpEventQueue();
      // A new ask that has ended already is refused at once.
      await expectLater(service.runCancellable('sync', const {}, () => true), throwsA(predicate(payEndedRefusal)));
      lib.release('coins');
      await busy;
      expect(await b, lib.syncAnswer);
      expect(await a, lib.syncAnswer, reason: 'the library was asked for the caller that stayed: its answer stands');
      expect(lib.syncs, 1);

      lib.hold('coins');
      final busy2 = service.run('coins');
      await pumpEventQueue();
      var endedC = false, endedD = false;
      final c = service.runCancellable('sync', const {}, () => endedC);
      final d = service.runCancellable('sync', const {}, () => endedD);
      final cChecked = expectLater(c, throwsA(predicate(payEndedRefusal)));
      final dChecked = expectLater(d, throwsA(predicate(payEndedRefusal)));
      endedC = endedD = true;
      lib.release('coins');
      await busy2;
      await cChecked;
      await dChecked;
      expect(lib.syncs, 1, reason: 'nobody waited on the second sync: it was never made');
    });

    test('a closed wallet\'s commands still waiting fail at once, and the next wallet\'s sync is its own', () async {
      lib.hold('sync');
      final old = service.run('sync');
      final oldChecked = expectLater(old, throwsA(isA<LeafRefusal>().having((r) => r.message, 'message', 'The wallet was closed.')));
      final waiting = service.run('coins');
      final waitingChecked = expectLater(waiting, throwsA(isA<LeafRefusal>().having((r) => r.message, 'message', 'The wallet was closed.')));
      await pumpEventQueue();
      await service.stop();
      await waitingChecked;
      service.open = true;
      // The old wallet's sync still runs: the next wallet's sync neither joins it nor waits for it.
      final fresh = service.run('sync').timeout(const Duration(seconds: 2));
      await pumpEventQueue();
      expect(lib.ran, ['sync', 'sync']);
      lib.release('sync');
      await oldChecked;
      expect(await fresh, lib.syncAnswer);
      expect(lib.ran, ['sync', 'sync'], reason: 'the closed wallet\'s read was never made');
    });

    test('a sync of a wallet closed meanwhile sets none of the next wallet\'s times, catch-up or arrivals', () async {
      final notified = <Object?>[];
      const host = MethodChannel('ambra/leaves');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(host, (call) async {
        if (call.method == 'notify') notified.add(call.arguments);
        return null;
      });
      addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(host, null));
      final asset = 'aa' * 32;
      // A coin taken in, and a coin paid to a code another wallet of the phrase handed out, which
      // starts the wait for the catch-up.
      lib.syncAnswer = {
        'mailbox': {
          'accepted': [
            {'leaf_id': 'c1', 'asset': asset, 'value': '5'},
          ],
          'refused': [
            {'leaf_id': 'p1', 'reason': 'refused: a coin for owner nonce ab12, which this wallet never drew'},
          ],
        },
      };
      service.catchUp = null;
      final t0 = DateTime.now();
      lib.hold('sync');
      final old = service.syncNow(by: 'tick');
      final oldChecked = expectLater(old, throwsA(isA<LeafRefusal>().having((r) => r.message, 'message', 'The wallet was closed.')));
      await pumpEventQueue();
      expect(lib.ran, ['sync']);
      await service.stop();
      // The next wallet opens while the closed one's sync is still in the library.
      service.open = true;
      final lastSync = service.lastSync;
      final arrived = service.arrivedCount;
      lib.release('sync');
      await oldChecked;
      await pumpEventQueue();
      expect(service.lastSync, lastSync, reason: 'the next wallet\'s last sync is not the closed one\'s');
      expect(service.arrivedCount, arrived, reason: 'the closed wallet\'s coin is not counted as the next one\'s');
      expect(service.arrivedSince(asset, t0), isFalse);
      expect(notified, isEmpty, reason: 'nobody is told of the closed wallet\'s coin as the next one\'s');
      expect(service.catchUp, isNull, reason: 'the next wallet\'s wait for the catch-up is not started by the closed one\'s sync');
      expect(lib.ran, ['sync'], reason: 'no upkeep ran after the closed wallet\'s sync');

      // The same answer to the open wallet's own sync is read in: the checks above are not vacuous.
      await service.syncNow(by: 'tick');
      expect(service.lastSync, isNot(lastSync));
      expect(service.arrivedCount, arrived + 1);
      expect(service.arrivedSince(asset, t0), isTrue);
      expect(notified, hasLength(1));
      expect(service.catchUp?.pending, ['p1']);
    });
  });

  group('a pass of a wallet closed meanwhile touches nothing of the next one\'s', () {
    test('a pass and the opening sync finishing after the switch leave the next wallet\'s schedule, error and ticking flag alone', () async {
      service.schedule = null;
      service.lastError = null;
      lib.hold('schedule');
      final tick = service.tickForTest(ticking: false);
      await pumpEventQueue();
      expect(service.tickingForTest, isTrue);
      await service.stop();
      expect(service.tickingForTest, isFalse, reason: 'the closed wallet\'s flag does not hold the next wallet back');
      service.open = true;
      // The next wallet's own pass is running when the old one ends.
      service.schedule = {'now': 1};
      service.lastError = null;
      lib.release('schedule');
      await tick;
      await pumpEventQueue();
      expect(service.schedule, {'now': 1});
      expect(service.lastError, isNull);
      expect(service.passPlanned, isFalse, reason: 'the closed wallet\'s pass plans nothing');

      lib.fails['sync'] = 'boom';
      lib.hold('sync');
      final opening = service.openingSync();
      await pumpEventQueue();
      expect(service.tickingForTest, isTrue);
      await service.stop();
      service.open = true;
      lib.release('sync');
      await opening;
      await pumpEventQueue();
      expect(service.lastError, isNull, reason: 'the closed wallet\'s sync failure is not the next one\'s');
      expect(service.tickingForTest, isFalse);
      expect(service.passPlanned, isFalse);
    });

    test('a care finishing after the switch sets none of the next wallet\'s care, error or clock', () async {
      service.lastCare = null;
      service.careError = null;
      service.lastCareAt = null;
      lib.hold('care');
      final old = service.careIfDue(force: true);
      await pumpEventQueue();
      expect(lib.ran, contains('care'));
      await service.stop();
      service.open = true;
      lib.release('care');
      await old;
      await pumpEventQueue();
      expect(service.lastCare, isNull);
      expect(service.careError, isNull);
      expect(service.lastCareAt, isNull);
      expect(await LeafService.careClock(), isNull, reason: 'the closed wallet\'s care does not set the clock');

      lib.fails['care'] = 'boom';
      lib.hold('care');
      final failing = service.careIfDue(force: true);
      await pumpEventQueue();
      await service.stop();
      service.open = true;
      lib.release('care');
      await failing;
      await pumpEventQueue();
      expect(service.careError, isNull, reason: 'the closed wallet\'s refusal is not the next one\'s');

      // The same care of the open wallet is read in: the checks above are not vacuous.
      lib.fails.clear();
      await service.careIfDue(force: true);
      expect(service.lastCare, isNotNull);
      expect(service.lastCareAt, isNotNull);
    });
  });
}
