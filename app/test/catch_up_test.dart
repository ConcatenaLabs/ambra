// A payment to a code another wallet of the phrase handed out (the payment name hands out the codes
// every wallet of a phrase leaves with the name service): the library refuses it at the mailbox
// read when the operator does not serve it yet, and only its catch-up, a step of `sync` it runs at
// most once every ten minutes of median time, takes it in. The wallet keeps the refused coins and
// syncs for them once the catch-up is open by the library's own clock, until it holds each one; and
// it reads the mailbox at every tick while any request it handed out waits, not only for an hour
// (ambra#270; the web wallet's catch-up-wait.test.mjs runs the same rules against its page).
//
//   cd app && flutter test test/catch_up_test.dart

import 'dart:convert';

import 'package:ambra/src/data/catch_up.dart';
import 'package:ambra/src/data/dev_mode.dart';
import 'package:ambra/src/data/leaf_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const never = 'refused: a coin for owner nonce ab12, which this wallet never drew';
Map<String, dynamic> refusal(String id) => {
      'accepted': [],
      'refused': [
        {'leaf_id': id, 'reason': never},
      ],
      'waiting': [],
    };

/// The library as the wallet sees it: its median time [now] (seconds), a schedule a day away, one
/// request handed out [requestAge] seconds ago. `sync` runs the catch-up only once [kCatchUpEveryS]
/// have passed since the last; the catch-up takes in every coin paid to another store's code that
/// the operator has settled ([settled]). The mailbox refuses such a coin once.
class FakeLibrary {
  int now = 1800000000;
  int requestAge = 7200;
  int? lastCatchUp;
  final List<String> elsewhere = [];
  final Set<String> refusedOnce = {};
  final Set<String> settled = {};
  final List<Map<String, dynamic>> syncs = [];
  final List<String> commands = [];
  int mailboxReads = 0;
  // The node or the operator not answering a schedule read; a catch-up that answers with an error.
  bool scheduleThrows = false;
  // What `coins` lists.
  List<Map<String, dynamic>> coinList = [];
  bool catchUpErrs = false;

  Map<String, dynamic> mailbox() {
    mailboxReads++;
    final refused = [
      for (final id in elsewhere)
        if (refusedOnce.add(id)) {'leaf_id': id, 'reason': never},
    ];
    return {'accepted': [], 'refused': refused, 'waiting': []};
  }

  Object? answer(String command, Map args) {
    commands.add(command);
    switch (command) {
      case 'schedule':
        if (scheduleThrows) throw StateError('the node does not answer');
        return {
          'now': now,
          'due': false,
          'next_sync_at': now + 86400,
          'receive_requests': [
            {'owner': 'k', 'state': 'waiting', 'asked_at': now - requestAge, 'lapses_at': now - requestAge + 27 * 86400},
          ],
        };
      case 'mailbox':
        return mailbox();
      case 'sync':
        final mb = mailbox();
        Map<String, dynamic>? caughtUp;
        if (catchUpErrs) {
          caughtUp = {'error': 'the operator did not answer the catch-up'};
        } else if (lastCatchUp == null || now - lastCatchUp! >= kCatchUpEveryS) {
          lastCatchUp = now;
          final ripe = elsewhere.where(settled.contains).toList();
          elsewhere.removeWhere(ripe.contains);
          caughtUp = {
            'restored': [
              for (final id in ripe) {'leaf_id': id, 'asset': 'bb' * 32, 'value': '5', 'kind': 'mailbox'},
            ],
            'given_elsewhere': [],
          };
        }
        syncs.add({'args': args, 'caughtUp': caughtUp != null});
        return {'mailbox': mb, 'caught_up': caughtUp, 'schedule': {'now': now}};
      case 'balance':
        return {'arca': {}};
      case 'coins':
        return coinList;
      case 'claims':
      case 'participations':
        return [];
      default:
        return {};
    }
  }

  Future<String> call(String command, String argsJson) async {
    try {
      return jsonEncode({'result': answer(command, jsonDecode(argsJson) as Map)});
    } on StateError catch (e) {
      throw 'refused: ${e.message}';
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final scenario in ['channel', 'retry', 'forget', 'prune', 'corrupt', 'non-map']) {
    test('arrival receipts: $scenario', () async {
      SharedPreferences.setMockInitialValues({});
      const host = MethodChannel('receipt-test');
      const key = 'ambra.leaves.arrivalReceipts';
      final coin = <String, dynamic>{'leaf_id': 'same', 'asset': 'a', 'value': '5'};
      final p = await SharedPreferences.getInstance();
      var calls = 0;
      final leafCalls = <String>[];
      if (scenario == 'forget') {
        const leaves = MethodChannel('ambra/leaves');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(leaves, (call) async {
          leafCalls.add(call.method);
          return null;
        });
        addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(leaves, null));
      }
      if (scenario == 'corrupt' || scenario == 'non-map') {
        await p.setString(key, scenario == 'corrupt' ? '{broken' : '[]');
      }
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(host, (call) async {
        calls++;
        if (scenario == 'retry' && calls == 1) throw PlatformException(code: 'failed');
        return null;
      });
      addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(host, null));
      if (scenario == 'prune') {
        final old = DateTime.now().millisecondsSinceEpoch - kJobEntryKeepMs - 1000;
        await p.setString(key, jsonEncode({'same': old, 'obsolete': old}));
      }
      await notifyArrived(coin, channel: host, dedupe: scenario != 'channel');
      if (scenario == 'corrupt' || scenario == 'non-map') {
        expect(calls, 1);
        final receipts = jsonDecode(p.getString(key)!) as Map;
        expect(receipts.keys, ['same']);
        expect(receipts['same'], isA<int>());
      }
      if (scenario == 'retry') expect(p.getString(key), isNull);
      if (scenario == 'forget') {
        await LeafService.forgetCare(channel: const MethodChannel('ambra/leaves'));
        expect(leafCalls, contains('clearArrivalReceipts'));
        expect(p.getString(key), isNull);
      }
      await notifyArrived({...coin, 'value': '9'}, channel: host, dedupe: scenario != 'channel');
      expect(calls, ['prune', 'corrupt', 'non-map'].contains(scenario) ? 1 : 2);
      if (scenario == 'prune') expect((jsonDecode(p.getString(key)!) as Map).keys, ['same']);
    });
  }

  group('the rules', () {
    test('kept until held, whole catch-ups counted, every attempt counted, the gate in median time', () {
      expect(phraseCoinsRefused({
        'refused': [
          {'leaf_id': 'x', 'reason': never},
          {'leaf_id': 'y', 'reason': 'refused: other'},
        ],
      }), ['x']);
      var w = catchUpWait(null, mailbox: refusal('x'), now: 1000);
      var r = catchUpAfterSync(w, sync: {
        'caught_up': {
          'restored': [
            {'leaf_id': 'other'},
          ],
        },
      }, now: 5000);
      expect(r.arrived, isEmpty);
      expect(r.wait!.pending, ['x']);
      expect(r.wait!.tries, 1);
      expect(catchUpHeld(r.wait, [
        {'leaf_id': 'x', 'asset': 'a', 'value': '7', 'state': 'live'},
      ], 6000).wait, isNull);
      // One sync can refuse a coin at its mailbox step and restore it at its catch-up.
      r = catchUpAfterSync(null, sync: {
        'mailbox': refusal('z'),
        'caught_up': {
          'restored': [
            {'leaf_id': 'z', 'asset': 'a', 'value': '3'},
          ],
        },
      }, now: 1);
      expect(r.arrived.map((c) => c['leaf_id']), ['z']);
      w = catchUpAttempt(catchUpWait(null, mailbox: refusal('x'), now: 0), 10)!;
      expect(catchUpSyncIn(w, now: 10), kCatchUpRetryMs);
      expect(catchUpGate(null, {'caught_up': {'restored': []}, 'schedule': {'now': 1000}}, 900), 1000 + kCatchUpEveryS);
      expect(catchUpGate(500, {'caught_up': {'restored': [], 'more': true}}, 900), 0);
      expect(catchUpGate(null, {'caught_up': null}, 900), 900 + kCatchUpEveryS ~/ 2);
    });

    test('a coin still in the operator\'s word "pending" is not held yet', () {
      final w = catchUpWait(null, mailbox: refusal('x'), now: 0);
      expect(catchUpHeld(w, [
        {'leaf_id': 'x', 'state': 'pending'},
      ], 1).wait!.pending, ['x']);
    });

    test('the wait ends after six whole catch-ups, or a day', () {
      var w = catchUpWait(null, mailbox: refusal('x'), now: 0);
      for (var i = 0; i < kCatchUpTries; i++) {
        w = catchUpAfterSync(w, sync: {'caught_up': {'restored': []}}, now: i + 1).wait;
      }
      expect(w, isNull);
      w = catchUpWait(null, mailbox: refusal('x'), now: 0);
      expect(catchUpSyncIn(w, now: kCatchUpLastMs), isNull);
    });

    test('a catch-up that answers with an error ran none: it counts towards the slow cadence', () {
      var w = catchUpWait(null, mailbox: refusal('x'), now: 0);
      for (var i = 0; i < kCatchUpSlowAfter; i++) {
        w = catchUpAfterSync(w, sync: {'caught_up': {'error': 'no answer'}}, now: i).wait;
      }
      expect(w!.nulls, kCatchUpSlowAfter, reason: 'an error never resets the count');
      expect(w.tries, 0, reason: 'nor is it a whole catch-up');
      expect(catchUpSyncIn(w, now: kCatchUpSlowAfter), kCatchUpSlowMs - 1);
    });

    test('two writers merge by leaf id: neither undoes what the other added or took in (ambra#286)', () {
      CatchUpWait w(List<String> ids, {int since = 0, int tries = 0, int nulls = 0, int? at}) =>
          CatchUpWait(since: since, pending: ids, tries: tries, nulls: nulls, attemptAt: at);
      // The other took x in; this one still holds it: x is not waited for any more.
      expect(mergeWaits(w(['x']), w(['x']), null), isNull);
      // The other added y; this one wrote nothing since: y is waited for.
      expect(mergeWaits(null, null, w(['y']))!.pending, ['y']);
      // Both added, both still hold, one let go.
      expect(mergeWaits(w(['a', 'b']), w(['a', 'c']), w(['a', 'b', 'd']))!.pending, ['a', 'c', 'd']);
      final m = mergeWaits(w(['a']), w(['a'], since: 5, tries: 2, nulls: 1, at: 50), w(['a'], since: 3, tries: 1, nulls: 4, at: 70))!;
      expect([m.since, m.tries, m.nulls, m.attemptAt], [3, 2, 4, 70]);
      // The library's next catch-up: the other's when it changed it, else this one's.
      expect(mergeOpenAt(100, 100, 700), 700);
      expect(mergeOpenAt(100, 400, 100), 400);
    });

    test('the job wakes no later than the wait\'s next sync, rounded up to a second', () {
      expect(jobWakeIn(86400, null), 86400);
      expect(jobWakeIn(null, null), isNull);
      expect(jobWakeIn(null, 60000), 60);
      expect(jobWakeIn(86400, 1), 1);
      expect(jobWakeIn(30, 600000), 30);
    });

    test('a failing node slows the attempts down, never spins', () {
      var w = catchUpWait(null, mailbox: refusal('x'), now: 0);
      for (var i = 0; i < kCatchUpSlowAfter; i++) {
        w = catchUpAttempt(w, i);
      }
      expect(catchUpSyncIn(w, now: kCatchUpSlowAfter), kCatchUpSlowMs - 1);
    });

    test('a request waits for its whole life, a restored one is the library\'s', () {
      Map<String, dynamic> s(Map<String, dynamic> q) => {
            'now': 10000000,
            'receive_requests': [
              {'owner': 'k', 'state': 'waiting', ...q},
            ],
          };
      expect(requestWaits(s({'asked_at': 10000000 - 7200, 'lapses_at': null})), isTrue);
      expect(requestWaits(s({'asked_at': 10000000 - 20 * 86400, 'lapses_at': 10000000 + 86400})), isTrue);
      expect(requestWaits(s({'asked_at': 10000000 - kRequestHoldsS - 1, 'lapses_at': null})), isFalse);
      expect(requestWaits(s({'asked_at': 10000000 - 7200, 'lapses_at': 10000000 - 1})), isFalse);
      expect(requestWaits(s({'owner': 'restored', 'asked_at': 10000000 - 7200, 'lapses_at': 10000000 + 86400})), isFalse);
      expect(requestWaits(s({'state': 'paid', 'asked_at': 10000000 - 7200})), isFalse);
    });
  });

  group('the wallet\'s upkeep', () {
    late FakeLibrary lib;
    final l = LeafService.instance;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await LeafService.forgetCare();
      lib = FakeLibrary();
      LeafService.debugLibrary = lib.call;
      l.resetReadsForTest();
      l.open = true;
    });
    tearDown(() {
      l.stopPassesForTest();
      l.open = false;
      LeafService.debugLibrary = null;
    });

    test('a request handed out two hours ago is read for at every tick, in developer mode too', () async {
      await DevMode.instance.loadFor('abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about');
      await DevMode.instance.set(true);
      expect(DevMode.instance.on, isTrue);
      try {
        await l.tickForTest(ticking: false);
        expect(lib.mailboxReads, 1, reason: 'the name\'s codes are handed out up to a day after they are made');
      } finally {
        await DevMode.instance.set(false);
      }
    });

    test('a coin paid to another wallet\'s code is synced for at once, without the watchtowers, and shown', () async {
      lib.elsewhere.add('x');
      lib.settled.add('x');
      // The first pass reads the mailbox, which refuses the coin.
      await l.tickForTest(ticking: false);
      expect(l.catchUp?.pending, ['x']);
      expect(lib.syncs, isEmpty);
      final before = l.arrivedCount;
      // The next pass syncs for it: the library's catch-up is open, and it takes the coin in.
      await l.tickForTest(ticking: false);
      expect(lib.syncs, hasLength(1));
      expect(lib.syncs.single['args'], {'deposits': false});
      expect(lib.syncs.single['caughtUp'], isTrue);
      expect(l.arrivedCount, before + 1);
      expect(l.catchUp, isNull);
    });

    test('once a catch-up ran, the next sync for the wait waits for the library\'s clock', () async {
      lib.elsewhere.add('x');
      await l.tickForTest(ticking: false);
      await l.tickForTest(ticking: false);
      // The catch-up ran whole without the coin (the operator has not settled it yet).
      expect(lib.syncs, hasLength(1));
      expect(l.catchUp?.pending, ['x']);
      lib.settled.add('x');
      // A minute later by the wall: the library's catch-up is closed for ten minutes of its time.
      lib.now += 60;
      await l.tickForTest(ticking: false);
      expect(lib.syncs, hasLength(1));
      lib.now += kCatchUpEveryS;
      await l.tickForTest(ticking: false);
      expect(lib.syncs, hasLength(1), reason: 'a minute between two attempts, whatever the library\'s clock');
    });

    test('out of view the pass keeps its usual pace and reads no more than before (ambra#276)', () async {
      lib.requestAge = 7 * 86400;
      final b = TestWidgetsFlutterBinding.instance;
      b.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      try {
        await l.tickForTest(ticking: false);
        expect(l.plannedInForTest!.inSeconds, greaterThanOrEqualTo(50), reason: 'nextAsk, not the ten-second cap');
      } finally {
        b.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      }
      l.stopPassesForTest();
      l.resetReadsForTest();
      await l.tickForTest(ticking: false);
      expect(l.plannedInForTest!.inSeconds, lessThanOrEqualTo(LeafService.mailboxEvery.inSeconds), reason: 'in view, the ten-second cap');
    });

    test('out of view in developer mode, a week-old request is not read for at every pass', () async {
      lib.requestAge = 7 * 86400;
      await DevMode.instance.loadFor('abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about');
      await DevMode.instance.set(true);
      final b = TestWidgetsFlutterBinding.instance;
      b.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      try {
        await l.tickForTest(ticking: false);
        expect(lib.mailboxReads, 0);
      } finally {
        b.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await DevMode.instance.set(false);
      }
    });

    test('a node that throws keeps the wait\'s cadence: ten minutes after ten attempts, not a pass a minute (ambra#277)', () async {
      lib.elsewhere.add('x');
      await l.tickForTest(ticking: false);
      expect(l.catchUp?.pending, ['x']);
      lib.scheduleThrows = true;
      for (var i = 0; i < kCatchUpSlowAfter; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 3));
        await l.tickForTest(ticking: false);
      }
      expect(l.catchUp!.nulls, kCatchUpSlowAfter);
      expect(l.plannedInForTest!.inSeconds, greaterThan(9 * 60), reason: 'the next pass after ten failed attempts');
    });

    test('a catch-up that answers with an error is an attempt that ran none, never a reset (ambra#277)', () async {
      lib.elsewhere.add('x');
      lib.catchUpErrs = true;
      await l.tickForTest(ticking: false);
      await l.tickForTest(ticking: false);
      expect(lib.syncs, hasLength(1));
      expect(l.catchUp!.nulls, 1);
      expect(l.catchUp!.tries, 0);
    });

    test('a catch-up sync is followed by the watchtowers\' deposits (ambra#275)', () async {
      lib.elsewhere.add('x');
      lib.settled.add('x');
      await l.tickForTest(ticking: false);
      await l.tickForTest(ticking: false);
      expect(lib.syncs.single['args'], {'deposits': false});
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(lib.commands.indexOf('deposits'), greaterThan(lib.commands.indexOf('sync')));
    });

    test('back from the background, the wallet goes on with the wait as the job left it', () async {
      lib.elsewhere.add('x');
      await l.tickForTest(ticking: false);
      expect(l.catchUp?.pending, ['x']);
      await l.catchUpWrittenForTest();
      // The job took the coin in meanwhile and ended the wait: an entry of its own.
      final p = await SharedPreferences.getInstance();
      await p.setString('$kJobEntryPrefix${DateTime.now().millisecondsSinceEpoch.toString().padLeft(15, '0')}.00000001',
          jsonEncode(JobEntry(baseWait: l.catchUp, wait: null, openAt: lib.now + kCatchUpEveryS).toJson()));
      await l.openingSync(by: 'resume');
      expect(l.catchUp, isNull);
    });

    test('the wait survives the app closing', () async {
      lib.elsewhere.add('x');
      await l.tickForTest(ticking: false);
      await l.catchUpWrittenForTest();
      final kept = jsonDecode((await SharedPreferences.getInstance()).getString('ambra.leaves.catchUp')!) as Map;
      expect((kept['wait'] as Map)['pending'], ['x']);
    });
  });

  group('the scheduled job, with the app closed (ambra#278)', () {
    const host = MethodChannel('catch-up-test/job');
    final notified = <String>[];
    late int t0;
    setUp(() async {
      t0 = DateTime.now().millisecondsSinceEpoch;
      SharedPreferences.setMockInitialValues({});
      notified.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(host, (c) async {
        if (c.method == 'notify') notified.add('${(c.arguments as Map)['id']}');
        return null;
      });
    });
    Future<void> keep(CatchUpWait? w, {num? openAt}) async =>
        (await SharedPreferences.getInstance()).setString('ambra.leaves.catchUp', jsonEncode({'wait': w?.toJson(), 'openAt': openAt}));
    // The wait as it stands: the app's, with the job's entries folded in.
    Future<CatchUpWait?> kept() async => (await readCatchUpKept())!.wait;
    Map<String, dynamic> pass({Object? mailbox, Object? caughtUp, List coins = const [], int wake = 86400, int now = 1800000000}) => {
          'arrived': [],
          'schedule': {'now': now, 'next_sync_at': now + wake},
          'wake_in': wake,
          'sync': {'mailbox': mailbox ?? {'accepted': [], 'refused': []}, 'caught_up': caughtUp, 'schedule': {'now': now}},
          'coins': coins,
        };

    test('a refusal in the job starts the wait, kept for the app, and the job wakes for it', () async {
      final r = await jobOutcome(pass(mailbox: refusal('y'), caughtUp: {'restored': []}), host: host, nowMs: t0 + 1000);
      expect((await kept())!.pending, ['y']);
      // The catch-up just ran whole: the library opens it again ten minutes on.
      expect(r['wake_in'], kCatchUpEveryS);
    });

    test('a coin the app waited for, restored by the job\'s catch-up, is shown and ends the wait', () async {
      await keep(catchUpWait(null, mailbox: refusal('x'), now: t0));
      final r = await jobOutcome(pass(caughtUp: {'restored': [{'leaf_id': 'x', 'asset': 'aa', 'value': '5'}]}), host: host, nowMs: t0 + 1000);
      expect(notified, ['x']);
      expect(await kept(), isNull);
      expect(r['wake_in'], 86400);
    });

    test('a coin the wallet holds after the job ends the wait too', () async {
      await keep(catchUpWait(null, mailbox: refusal('x'), now: t0));
      await jobOutcome(pass(coins: [{'leaf_id': 'x', 'asset': 'aa', 'value': '5', 'state': 'live'}]), host: host, nowMs: t0 + 1000);
      expect(notified, ['x']);
      expect(await kept(), isNull);
    });

    test('a failed pass is an attempt: a minute on, then ten minutes after ten in a row', () async {
      await keep(catchUpWait(null, mailbox: refusal('x'), now: t0));
      expect(await jobFailed(nowMs: t0 + 1000), kCatchUpRetryMs ~/ 1000);
      for (var i = 1; i < kCatchUpSlowAfter; i++) {
        await jobFailed(nowMs: t0 + 1000 + i);
      }
      expect((await kept())!.nulls, kCatchUpSlowAfter);
      expect(await jobFailed(nowMs: t0 + 2000), kCatchUpSlowMs ~/ 1000);
    });

    test('without a wait, a failed pass names no wake time (the host retries in an hour)', () async {
      expect(await jobFailed(nowMs: t0 + 1000), isNull);
    });
  });

  // ambra#286: the scheduled job runs in the app's process on the wallet the app holds
  // open; the two must not write their copies of the wait over each other.
  group('the open app and the scheduled job, one wait (ambra#286)', () {
    late FakeLibrary lib;
    final l = LeafService.instance;
    const host = MethodChannel('catch-up-test/job-and-app');
    final notified = <String>[];

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await LeafService.forgetCare();
      lib = FakeLibrary();
      LeafService.debugLibrary = lib.call;
      l.resetReadsForTest();
      l.open = true;
      notified.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(host, (c) async {
        if (c.method == 'notify') notified.add('${(c.arguments as Map)['id']}');
        return null;
      });
    });
    tearDown(() {
      l.stopPassesForTest();
      l.open = false;
      LeafService.debugLibrary = null;
    });
    Future<CatchUpWait?> kept() async => (await readCatchUpKept())!.wait;
    Future<num?> keptOpenAt() async => (await readCatchUpKept())!.openAt;
    Map<String, dynamic> pass({required bool appHoldsIt, Object? mailbox, Object? caughtUp, List coins = const []}) => {
          'arrived': [],
          'schedule': {'now': lib.now, 'next_sync_at': lib.now + 86400},
          'wake_in': 86400,
          'sync': {'mailbox': mailbox ?? {'accepted': [], 'refused': []}, 'caught_up': caughtUp, 'schedule': {'now': lib.now}},
          'coins': coins,
          'opened_for_the_job': !appHoldsIt,
        };
    final live = {'leaf_id': 'x', 'asset': 'bb' * 32, 'value': '5', 'state': 'live'};

    // P5: the job's catch-up restores a coin the open app waits for.
    test('a coin the job restores while the app holds the wallet is shown once, by the app', () async {
      lib.elsewhere.add('x');
      await l.tickForTest(ticking: false);
      await l.catchUpWrittenForTest();
      expect(l.catchUp?.pending, ['x']);
      final before = l.arrivedCount;
      await jobOutcome(pass(appHoldsIt: true, caughtUp: {'restored': [live]}, coins: [live]), host: host);
      expect(notified, isEmpty, reason: 'the open app carries the wait');
      lib.coinList = [live];
      await l.run('coins');
      expect(l.arrivedCount, before + 1);
      expect(l.catchUp, isNull);
    });

    test('a coin a job of its own store took in is not shown again by the app, and the job\'s gate is kept', () async {
      lib.elsewhere.add('x');
      await l.tickForTest(ticking: false);
      await l.catchUpWrittenForTest();
      final before = l.arrivedCount;
      await jobOutcome(pass(appHoldsIt: false, caughtUp: {'restored': [live]}, coins: [live]), host: host);
      expect(notified, ['x']);
      final gate = await keptOpenAt();
      expect(gate, lib.now + kCatchUpEveryS);
      lib.coinList = [live];
      await l.run('coins');
      expect(l.arrivedCount, before, reason: 'the job showed it already');
      // A change of the app's own afterwards leaves the job's gate as it kept it.
      lib.elsewhere.add('z');
      await l.run('mailbox');
      await l.catchUpWrittenForTest();
      expect((await kept())!.pending, ['z']);
      expect(await keptOpenAt(), gate);
    });

    // P8: the job's sync refuses a coin, then the app syncs on its own.
    for (final holds in [true, false]) {
      test('a coin the job\'s sync refused stays waited for when the app writes next (${holds ? 'the app holds the wallet' : 'a job of its own store'})', () async {
        // The open app has read the wait already (none), as a live engine has.
        await l.run('mailbox');
        await l.catchUpWrittenForTest();
        await jobOutcome(pass(appHoldsIt: holds, mailbox: refusal('y'), caughtUp: {'restored': []}), host: host);
        expect((await kept())!.pending, ['y']);
        await l.run('sync');
        await l.catchUpWrittenForTest();
        expect(l.catchUp?.pending, ['y']);
        expect((await kept())!.pending, ['y']);
      });
    }
  });

  // ambra#287, ambra#288: the job leaves the wait to the app only while the app's upkeep really
  // runs, hands over the library's next catch-up time, and never writes over the app.
  group('the job, the app\'s upkeep and one writer (ambra#287, ambra#288)', () {
    late FakeLibrary lib;
    final l = LeafService.instance;
    const host = MethodChannel('catch-up-test/one-writer');
    final notified = <String>[];

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await LeafService.forgetCare();
      lib = FakeLibrary();
      LeafService.debugLibrary = lib.call;
      l.resetReadsForTest();
      notified.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(host, (c) async {
        if (c.method == 'notify') notified.add('${(c.arguments as Map)['id']}');
        return null;
      });
    });
    tearDown(() {
      l.stopPassesForTest();
      l.open = false;
      LeafService.debugLibrary = null;
      LeafService.debugBeforeCatchUpWrite = null;
    });
    final live = {'leaf_id': 'x', 'asset': 'bb' * 32, 'value': '5', 'state': 'live'};
    Map<String, dynamic> heldPass({Object? mailbox, Object? caughtUp, List coins = const []}) => {
          'arrived': [],
          'schedule': {'now': lib.now, 'next_sync_at': lib.now + 86400},
          'wake_in': 86400,
          'sync': {'mailbox': mailbox ?? {'accepted': [], 'refused': []}, 'caught_up': caughtUp, 'schedule': {'now': lib.now}},
          'coins': coins,
          // The native library holds the wallet in this process.
          'opened_for_the_job': false,
        };
    Future<void> appWaitedFor(String id) async {
      final p = await SharedPreferences.getInstance();
      await p.setString('ambra.leaves.catchUp',
          jsonEncode({'wait': catchUpWait(null, mailbox: refusal(id), now: DateTime.now().millisecondsSinceEpoch)!.toJson(), 'openAt': null}));
    }

    // P13: the process holds the wallet, but no upkeep of the app's runs: never stamped, or its
    // engine ended long ago (Back on the home screen of Android 7 to 11, the service keeping the
    // process alive).
    for (final stampedAgoMs in [null, kAppAliveMs + 60000]) {
      test('no app upkeep running (${stampedAgoMs == null ? 'never stamped' : 'stamp gone stale'}): the job carries the wait', () async {
        await appWaitedFor('x');
        if (stampedAgoMs != null) {
          await (await SharedPreferences.getInstance()).setInt(kAppAliveKey, DateTime.now().millisecondsSinceEpoch - stampedAgoMs);
        }
        final r = await jobOutcome(heldPass(caughtUp: {'restored': [live]}, coins: [live]), host: host);
        expect(notified, ['x'], reason: 'the coin is announced by the job');
        expect((await readCatchUpKept())!.wait, isNull);
        expect(r['wake_in'], 86400);
      });
    }

    test('the app\'s upkeep running: the job leaves the wait to it, and looks again once its stamp would go stale', () async {
      l.open = true;
      lib.elsewhere.add('x');
      await l.tickForTest(ticking: false);
      await l.catchUpWrittenForTest();
      final r = await jobOutcome(heldPass(caughtUp: {'restored': [live]}, coins: [live]), host: host);
      expect(notified, isEmpty);
      expect(r['wake_in'], lessThanOrEqualTo(kAppAliveMs ~/ 1000 + 1));
      expect((await readCatchUpKept())!.wait!.pending, ['x']);
    });

    // D4: the job's sync ran a whole catch-up; the app must not sync for it again at once.
    test('the job leaving the wait to the app hands over the library\'s next catch-up time', () async {
      l.open = true;
      lib.elsewhere.add('x');
      await l.tickForTest(ticking: false);
      await l.catchUpWrittenForTest();
      await jobOutcome(heldPass(caughtUp: {'restored': []}), host: host);
      expect((await readCatchUpKept())!.openAt, lib.now + kCatchUpEveryS);
      await l.run('mailbox');
      await l.catchUpWrittenForTest();
      final syncs = lib.syncs.length;
      await l.tickForTest(ticking: false);
      expect(lib.syncs.length, syncs, reason: 'the library\'s catch-up is closed for ten minutes');
    });

    test('an arrival claimed during the write hook is announced once', () async {
      l.open = true;
      lib.elsewhere.add('x');
      await l.tickForTest(ticking: false);
      await l.catchUpWrittenForTest();
      var once = false;
      LeafService.debugBeforeCatchUpWrite = () async {
        if (once) return;
        once = true;
        await (await SharedPreferences.getInstance()).remove(kAppAliveKey);
        await jobOutcome(heldPass(coins: [live]), host: host);
        await notifyArrived(live, channel: host, dedupe: true);
      };
      lib.elsewhere.add('z');
      await l.run('mailbox');
      await l.catchUpWrittenForTest();
      expect(once, isTrue);
      expect(notified, ['x']);
    });

    test('a retained folded entry is cleanup only for both readers', () async {
      final p = await SharedPreferences.getInstance();
      final now = DateTime.now().millisecondsSinceEpoch;
      final key = '$kJobEntryPrefix${now.toString().padLeft(15, '0')}.retained';
      final entry = JobEntry(wait: CatchUpWait(since: now, pending: const ['x']));
      await p.setString(key, jsonEncode(entry.toJson()));
      await p.setString('ambra.leaves.catchUp', jsonEncode({
        'wait': CatchUpWait(since: now, pending: const ['z']).toJson(),
        'folded': [key],
      }));
      expect(await readJobEntries(), isEmpty);
      expect((await readCatchUpKept())!.wait!.pending, ['z']);
      await jobOutcome(heldPass(coins: [live]), host: host);
      expect(notified, isEmpty);
      expect((await readCatchUpKept())!.wait!.pending, ['z']);
    });

    // L1: a job's pass written between the app's merge and its write.
    test('a job pass written between the app\'s merge and its write is not lost', () async {
      l.open = true;
      lib.elsewhere.add('x');
      await l.tickForTest(ticking: false);
      await l.catchUpWrittenForTest();
      var once = false;
      LeafService.debugBeforeCatchUpWrite = () async {
        if (once) return;
        once = true;
        await jobOutcome(heldPass(mailbox: refusal('y'), caughtUp: {'restored': []}), host: host);
      };
      lib.elsewhere.add('z');
      await l.run('mailbox');
      await l.catchUpWrittenForTest();
      expect(once, isTrue);
      expect({...?(await readCatchUpKept())!.wait?.pending}, {'x', 'y', 'z'});
      await l.run('mailbox');
      await l.catchUpWrittenForTest();
      expect({...?l.catchUp?.pending}, {'x', 'y', 'z'});
    });
  });
}
