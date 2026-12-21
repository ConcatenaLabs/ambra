// The leaf library's commands, one at a time, a person's first (data/leaf_queue.dart): the web
// wallet's leaf-queue.test.mjs, in the app's three priorities (ambra#129).
//
//   cd app && flutter test test/leaf_queue_test.dart

import 'dart:async';

import 'package:ambra/src/data/leaf_queue.dart';
import 'package:flutter_test/flutter_test.dart';

/// A stand-in library: each command answers when the test lets it go ([release]), and the order it
/// ran them in, and how many ran at once, are kept.
class _Library {
  final ran = <String>[];
  final _held = <String, Completer<String>>{};
  var _busy = 0;
  var most = 0;

  Future<String> Function() command(String name, {bool hold = false, Object? fails}) => () async {
        ran.add(name);
        _busy++;
        if (_busy > most) most = _busy;
        try {
          if (hold) await (_held[name] = Completer<String>()).future;
          if (fails != null) throw fails;
          return name;
        } finally {
          _busy--;
        }
      };

  void release(String name) => _held.remove(name)!.complete(name);
}

void main() {
  test('a person\'s command goes ahead of every command of the upkeep and of what is waited on, and waits only for the one running', () async {
    final lib = _Library();
    final q = LeafQueue();
    final running = q.add(LeafPriority.upkeep, lib.command('sync', hold: true));
    final later = [
      q.add(LeafPriority.upkeep, lib.command('care')),
      q.add(LeafPriority.waiting, lib.command('swaps')),
      q.add(LeafPriority.upkeep, lib.command('claims')),
    ];
    final pay = q.add(LeafPriority.user, lib.command('send'));
    await pumpEventQueue();
    expect(lib.ran, ['sync'], reason: 'the library runs one command at a time');
    expect(q.running, LeafPriority.upkeep);
    expect(q.waiting, 4);
    lib.release('sync');
    expect(await pay, 'send');
    expect(lib.ran.take(2), ['sync', 'send'], reason: 'the person\'s command was next, ahead of all asked before it');
    await Future.wait([running, ...later]);
    expect(lib.ran, ['sync', 'send', 'swaps', 'care', 'claims']);
    expect(lib.most, 1, reason: 'one command in the library at a time');
    expect(q.running, isNull);
    expect(q.waiting, 0);
  });

  test('among equals the first asked runs first; what is waited on goes after a person and before the upkeep', () async {
    Future<List<String>> order(List<(LeafPriority, String)> asked) async {
      final lib = _Library();
      final q = LeafQueue();
      final all = [
        q.add(LeafPriority.upkeep, lib.command('first', hold: true)),
        for (final (p, name) in asked) q.add(p, lib.command(name)),
      ];
      await pumpEventQueue();
      lib.release('first');
      await Future.wait(all);
      return lib.ran;
    }

    // Fewer than a fair turn of commands go past each: the order is the priorities', then the asking's.
    expect(
        await order([
          (LeafPriority.upkeep, 'u1'),
          (LeafPriority.waiting, 'w1'),
          (LeafPriority.user, 'p1'),
          (LeafPriority.upkeep, 'u2'),
          (LeafPriority.user, 'p2'),
        ]),
        ['first', 'p1', 'p2', 'w1', 'u1', 'u2']);
    expect(
        await order([
          (LeafPriority.waiting, 'w1'),
          (LeafPriority.upkeep, 'u1'),
          (LeafPriority.waiting, 'w2'),
          (LeafPriority.user, 'p1'),
        ]),
        ['first', 'p1', 'w1', 'w2', 'u1']);
  });

  test('a command still waiting is raised to a more pressing priority, keeping its place among those asked after it; one running is not', () async {
    final lib = _Library();
    final q = LeafQueue();
    final ticketFirst = LeafTicket();
    final first = q.add(LeafPriority.upkeep, lib.command('first', hold: true), ticket: ticketFirst);
    final person = q.add(LeafPriority.user, lib.command('person'));
    final step = LeafTicket();
    final sync = q.add(LeafPriority.upkeep, lib.command('sync'), ticket: step);
    final after = q.add(LeafPriority.user, lib.command('after'));
    final up = q.add(LeafPriority.upkeep, lib.command('up'));
    await pumpEventQueue();
    expect(q.raise(ticketFirst, LeafPriority.user), isFalse, reason: 'it runs already');
    expect(q.raise(step, LeafPriority.user), isTrue);
    expect(q.raise(step, LeafPriority.waiting), isFalse, reason: 'never lowered');
    expect(q.raise(step, LeafPriority.user), isFalse, reason: 'already there');
    expect(q.raise(LeafTicket(), LeafPriority.user), isFalse, reason: 'a ticket that holds nothing');
    lib.release('first');
    await Future.wait([first, person, sync, after, up]);
    expect(lib.ran, ['first', 'person', 'sync', 'after', 'up'],
        reason: 'the raised sync went with the person\'s commands, in the place it was asked');
    expect(q.raise(step, LeafPriority.user), isFalse, reason: 'it ran');
  });

  test('fair turns: a person\'s commands back to back never keep the rest from their turn for good', () async {
    final lib = _Library();
    final q = LeafQueue();
    expect(q.fairTurn, kLeafFairTurn);
    expect(kLeafFairTurn, 3);
    // Eight of a person's commands wait at once behind the one running, with one command of what is
    // waited on and one of the upkeep, asked before them.
    final all = [
      q.add(LeafPriority.upkeep, lib.command('first', hold: true)),
      q.add(LeafPriority.waiting, lib.command('w1')),
      q.add(LeafPriority.upkeep, lib.command('u1')),
      for (var i = 1; i <= 8; i++) q.add(LeafPriority.user, lib.command('P$i')),
    ];
    await pumpEventQueue();
    lib.release('first');
    await Future.wait(all);
    // fairTurn of the person's commands go past, then what is waited on has its turn, then the
    // upkeep (gone past fairTurn times and more), then the person's again.
    expect(lib.ran, ['first', 'P1', 'P2', 'P3', 'w1', 'u1', 'P4', 'P5', 'P6', 'P7', 'P8']);
  });

  test('fair turns: a stream of a person\'s commands, each asked as the last is answered, leaves at most one of each other priority between two', () async {
    final lib = _Library();
    final q = LeafQueue();
    var n = 0;
    Future<void> persons() async {
      while (n < 12) {
        n++;
        await q.add(LeafPriority.user, lib.command('P$n'));
      }
    }

    // Two streams of the person's at once, so one of theirs always waits.
    final p = Future.wait([persons(), persons()]);
    final lower = [
      q.add(LeafPriority.waiting, lib.command('w1')),
      q.add(LeafPriority.waiting, lib.command('w2')),
      q.add(LeafPriority.upkeep, lib.command('u1')),
      q.add(LeafPriority.upkeep, lib.command('u2')),
    ];
    await Future.wait([p, ...lower]);
    final at = lib.ran.indexOf;
    expect(at('w1'), lessThanOrEqualTo(kLeafFairTurn + 1), reason: lib.ran.join(' '));
    expect(at('u1'), lessThanOrEqualTo(kLeafFairTurn + 2), reason: lib.ran.join(' '));
    final last = lib.ran.lastIndexWhere((c) => c.startsWith('P'));
    expect(at('w2') < last && at('u2') < last, isTrue, reason: 'every lower command ran while the person kept asking: ${lib.ran.join(' ')}');
    final ps = [for (var i = 0; i < lib.ran.length; i++) if (lib.ran[i].startsWith('P')) i];
    for (var k = 1; k < ps.length; k++) {
      expect(ps[k] - ps[k - 1] - 1, lessThanOrEqualTo(2), reason: lib.ran.join(' '));
    }
  });

  test('a command that fails answers its caller with the failure, and the line goes on', () async {
    final lib = _Library();
    final q = LeafQueue();
    final failing = q.add(LeafPriority.upkeep, lib.command('sync', hold: true, fails: StateError('the node did not answer')));
    final thrown = q.add<String>(LeafPriority.user, () => throw ArgumentError('refused before it started'));
    final next = q.add(LeafPriority.user, lib.command('send'));
    final checked = expectLater(failing, throwsA(isA<StateError>()));
    await pumpEventQueue();
    lib.release('sync');
    await checked;
    await expectLater(thrown, throwsA(isA<ArgumentError>()), reason: 'a command that throws at once fails as well');
    expect(await next, 'send', reason: 'a failed command never holds the line');
    expect(await q.add(LeafPriority.upkeep, lib.command('coins')), 'coins');
    expect(lib.ran, ['sync', 'send', 'coins']);
  });

  test('a closed wallet\'s commands still waiting fail at once; the one running answers as it comes', () async {
    final lib = _Library();
    final q = LeafQueue();
    final running = q.add(LeafPriority.upkeep, lib.command('sync', hold: true));
    final a = q.add(LeafPriority.user, lib.command('send'));
    final b = q.add(LeafPriority.upkeep, lib.command('coins'));
    final closed = StateError('The wallet was closed.');
    q.failWaiting(closed);
    expect(q.waiting, 0);
    await expectLater(a, throwsA(same(closed)));
    await expectLater(b, throwsA(same(closed)));
    lib.release('sync');
    expect(await running, 'sync');
    expect(lib.ran, ['sync'], reason: 'nothing that waited was made');
  });
}
