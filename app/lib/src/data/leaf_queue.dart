/// The leaf library's commands, one at a time, a person's first: the web wallet's
/// `src/leaf-queue.js`, in the three priorities the app tells apart.
///
/// The library answers one command at a time, in the order it is asked. The app keeps at most one
/// command in it and holds the rest here ([LeafQueue]): the most pressing priority waiting goes
/// next ([LeafPriority]), the first asked first within one, and fairly: a priority with work
/// waiting that [LeafQueue.fairTurn] commands of more pressing ones have gone past is served next,
/// so no caller, however often it asks, keeps the rest from their turn for good.
library;

import 'dart:async';

/// Who waits on a command of the leaf library, the most pressing first.
enum LeafPriority {
  /// A person's own command: a payment, a trade's step and the reads that price it, a receive code.
  user,

  /// What a person waits on without asking it now: a trade followed to its end, a payment waiting
  /// for a round, a payment to the wallet looked for while a screen waits for it.
  waiting,

  /// The wallet's own upkeep: its scheduled syncs, the reads that keep what it shows current, its
  /// care, claims and boards.
  upkeep,
}

/// How many commands of more pressing priorities may go past work waiting before that work's turn
/// (the web wallet's FAIR_TURN).
const int kLeafFairTurn = 3;

/// A command's place in a [LeafQueue] while it waits: [LeafQueue.raise] moves it to a more pressing
/// priority when a caller of that priority comes to wait on it.
class LeafTicket {
  _Job<Object?>? _job;
}

/// The leaf library's commands, one at a time ([add]), the most pressing first.
class LeafQueue {
  LeafQueue({this.fairTurn = kLeafFairTurn});

  /// How many commands of more pressing priorities may go past work waiting before its turn.
  final int fairTurn;

  // In the order asked: a raised command keeps its place among those of its new priority.
  final List<_Job<Object?>> _waiting = [];
  _Job<Object?>? _running;

  // For each priority: how many commands of more pressing ones started while it had work waiting,
  // since it last started one.
  final Map<LeafPriority, int> _passed = {};

  /// How many commands wait for their turn.
  int get waiting => _waiting.length;

  /// The priority of the command the library runs now, or null when it runs none.
  LeafPriority? get running => _running?.priority;

  /// Runs [work] (one command of the library) once its turn comes: at once when the library runs
  /// nothing, else after the command running and every command more pressing, or as pressing and
  /// asked before, waiting then ([fairTurn] aside). Answers what [work] answers, or its error.
  /// [ticket], when given, holds its place while it waits, for [raise].
  Future<T> add<T>(LeafPriority priority, Future<T> Function() work, {LeafTicket? ticket}) {
    final job = _Job<T>(priority, work);
    ticket?._job = job;
    _waiting.add(job);
    _pump();
    return job.done.future;
  }

  /// Moves the command [ticket] holds to [priority] while it still waits, when that is more
  /// pressing: a caller of that priority now waits on it. It keeps its place in the line, the time
  /// it was asked. One that runs already, or ran, is not moved. Whether it was moved.
  bool raise(LeafTicket ticket, LeafPriority priority) {
    final job = ticket._job;
    if (job == null || priority.index >= job.priority.index || !_waiting.contains(job)) return false;
    job.priority = priority;
    return true;
  }

  /// Every command still waiting fails with [error] (the wallet it was asked of has closed); the
  /// one running answers as it comes.
  void failWaiting(Object error) {
    final gone = List.of(_waiting);
    _waiting.clear();
    for (final job in gone) {
      job.fail(error);
    }
  }

  void _pump() {
    if (_running != null || _waiting.isEmpty) return;
    final job = _running = _waiting.removeAt(_next());
    job.run().whenComplete(() {
      if (identical(_running, job)) _running = null;
      _pump();
    });
  }

  // The most pressing priority waiting, unless a less pressing one with work waiting has been gone
  // past [fairTurn] times (the most pressing such); the first asked within it.
  int _next() {
    final levels = {for (final j in _waiting) j.priority}.toList()..sort((a, b) => a.index - b.index);
    var level = levels.first;
    for (final l in levels.skip(1)) {
      if ((_passed[l] ?? 0) >= fairTurn) {
        level = l;
        break;
      }
    }
    for (final l in levels) {
      if (l.index > level.index) _passed[l] = (_passed[l] ?? 0) + 1;
    }
    _passed[level] = 0;
    return _waiting.indexWhere((j) => j.priority == level);
  }
}

class _Job<T> {
  _Job(this.priority, this.work);
  LeafPriority priority;
  final Future<T> Function() work;
  final done = Completer<T>();

  Future<void> run() => Future<T>.sync(work).then<void>(done.complete, onError: done.completeError);

  void fail(Object error) => done.completeError(error);
}
