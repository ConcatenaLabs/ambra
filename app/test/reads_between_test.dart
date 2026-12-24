// A payment to the receive code is read between the commands of the wallet's own upkeep (a sync
// and the care, claims and bond's watch after it), not only once the whole pass is over: the pass
// takes up to a minute, and every other read of the library waited for it.
//
//   cd app && flutter test test/reads_between_test.dart

import 'dart:async';
import 'dart:convert';
import 'dart:ui' show AppLifecycleState;

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:ambra/src/data/dev_mode.dart';
import 'package:ambra/src/data/leaf_service.dart';
import 'package:ambra/src/rust/frb_generated.dart';

class _ReadsBetweenCore implements RustLibApi {
  @override
  dynamic noSuchMethod(Invocation i) {
    if (i.memberName == #crateApiLeavesLeavesWakeIn) return null;
    throw StateError('Unexpected core call: ${i.memberName}');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    RustLib.initMock(api: _ReadsBetweenCore());
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('ambra/leaves'),
      (_) async => null,
    );
  });

  late DateTime now;
  late LeafService l;
  late bool oldOpen;
  late List<dynamic> oldChannels;
  late Map<String, dynamic>? oldSchedule;
  late Map<String, dynamic>? oldBalance;
  late int oldArrived;
  late int oldBoards;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await DevMode.instance.loadFor('reads-between-wallet');
    await DevMode.instance.set(false);
    now = DateTime.utc(2026, 6, 1, 12, 0, 0);
    l = LeafService.instance;
    oldOpen = l.open;
    oldChannels = l.channels;
    oldSchedule = l.schedule;
    oldBalance = l.balance;
    oldArrived = l.arrivedCount;
    oldBoards = l.boardsMade;
    l.resetReadsForTest();
    l.open = true;
    l.channels = const [];
    l.schedule = null;
    l.balance = null;
    LeafService.debugNow = () => now;
    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });

  tearDown(() async {
    l.stopPassesForTest();
    LeafService.debugLibrary = null;
    LeafService.debugNow = DateTime.now;
    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    l.open = oldOpen;
    l.channels = oldChannels;
    l.schedule = oldSchedule;
    l.balance = oldBalance;
    l.arrivedCount = oldArrived;
    l.boardsMade = oldBoards;
    l.resetReadsForTest();
    await DevMode.instance.load();
  });

  test('a sync is followed by a read between each of the steps after it', () async {
    final cmds = <String>[];
    l.channels = [
      {'leaf_id': 'ch1', 'asset': 'aa' * 32, 'credit': '0', 'coin_state': 'live', 'final': true},
    ];
    LeafService.debugLibrary = (cmd, raw) async {
      cmds.add(cmd);
      Object answer = {};
      switch (cmd) {
        case 'sync':
          answer = {'mailbox': {'accepted': []}};
        case 'mailbox':
          answer = {'accepted': []};
        case 'channel_sync':
          answer = [
            {'leaf_id': 'ch1', 'asset': 'aa' * 32, 'credit': '0', 'coin_state': 'live', 'final': true},
          ];
        case 'care':
          answer = {'claims': [], 'cancelled': [], 'planned': [], 'refreshing': []};
        case 'channels':
          answer = [
            {'leaf_id': 'ch1', 'asset': 'aa' * 32, 'credit': '0', 'coin_state': 'live', 'final': true},
          ];
        case 'coins':
        case 'participations':
        case 'claims':
          answer = [];
        case 'schedule':
          answer = {'now': 1000, 'due': false};
        case 'balance':
        case 'plans':
        case 'bond':
        case 'watch_bond':
        case 'info':
          answer = {};
      }
      return jsonEncode({'result': answer});
    };

    // Immediately after sync (no elapsed time): sync itself read the mailbox, so no redundant mailbox
    // read runs before care.
    await l.syncNow();
    final syncIdx = cmds.indexOf('sync');
    final careIdx = cmds.indexOf('care');
    expect(syncIdx, greaterThanOrEqualTo(0));
    expect(careIdx, greaterThan(syncIdx));
    expect(cmds.sublist(syncIdx + 1, careIdx), isNot(contains('mailbox')),
        reason: 'sync itself reads the mailbox and resets the mailbox timer');
    expect(cmds.sublist(syncIdx + 1, careIdx), contains('channel_sync'),
        reason: 'live channels are read right after sync');

    // When each upkeep step takes time, all three _readsBetween() calls in syncNow() are
    // independently observable:
    //   1) between sync and care
    //   2) between careIfDue (ending at watch_bond) and syncNow's own readClaims()
    //   3) between syncNow's own readClaims() and refresh()'s balance read.
    cmds.clear();
    l.resetReadsForTest();
    LeafService.debugLibrary = (cmd, raw) async {
      cmds.add(cmd);
      if (cmd == 'care' || cmd == 'claims') {
        now = now.add(const Duration(seconds: 15));
      } else if (cmd == 'watch_bond') {
        // Advance past kClaimsEvery so syncNow's own readClaims() runs after careIfDue().
        now = now.add(const Duration(minutes: 3));
      }
      Object answer = {};
      switch (cmd) {
        case 'sync':
          answer = {'mailbox': {'accepted': []}};
        case 'mailbox':
          answer = {'accepted': []};
        case 'channel_sync':
        case 'channels':
          answer = [
            {'leaf_id': 'ch1', 'asset': 'aa' * 32, 'credit': '0', 'coin_state': 'live', 'final': true},
          ];
        case 'care':
          answer = {'claims': [], 'cancelled': [], 'planned': [], 'refreshing': []};
        case 'coins':
        case 'participations':
        case 'claims':
          answer = [];
        case 'schedule':
          answer = {'now': 1000, 'due': false};
        case 'balance':
        case 'plans':
        case 'bond':
        case 'watch_bond':
        case 'info':
          answer = {};
      }
      return jsonEncode({'result': answer});
    };

    await l.syncNow();
    final iSync = cmds.indexOf('sync');
    final iCare = cmds.indexOf('care');
    final iCareClaims = cmds.indexOf('claims', iCare + 1);
    final iWatchBond = cmds.indexOf('watch_bond', iCareClaims + 1);
    final iSyncClaims = cmds.indexOf('claims', iWatchBond + 1);
    final iRefreshBalance = cmds.indexOf('balance', iSyncClaims + 1);

    expect(iSync, greaterThanOrEqualTo(0));
    expect(iCare, greaterThan(iSync));
    expect(iCareClaims, greaterThan(iCare));
    expect(iWatchBond, greaterThan(iCareClaims));
    expect(iSyncClaims, greaterThan(iWatchBond), reason: 'syncNow runs readClaims after careIfDue');
    expect(iRefreshBalance, greaterThan(iSyncClaims));

    // 1st _readsBetween(): between sync and care (channel_sync; mailbox was just read by sync).
    expect(cmds.sublist(iSync + 1, iCare), contains('channel_sync'));
    // Inside careIfDue(): between care and care's claims, and between care's claims and watch_bond.
    expect(cmds.sublist(iCare + 1, iCareClaims), containsAll(['mailbox', 'channel_sync']));
    expect(cmds.sublist(iCareClaims + 1, iWatchBond), containsAll(['mailbox', 'channel_sync']));
    // 2nd _readsBetween() in syncNow(): specifically between watch_bond and syncNow's readClaims().
    expect(cmds.sublist(iWatchBond + 1, iSyncClaims), containsAll(['mailbox', 'channel_sync']));
    // 3rd _readsBetween() in syncNow(): specifically between syncNow's readClaims() and refresh().
    expect(cmds.sublist(iSyncClaims + 1, iRefreshBalance), containsAll(['mailbox', 'channel_sync']));
  });

  test('care reads between itself, the claims and the bond’s watch', () async {
    final cmds = <String>[];
    l.channels = [
      {'leaf_id': 'ch1', 'asset': 'aa' * 32, 'credit': '0', 'coin_state': 'live', 'final': true},
    ];
    LeafService.debugLibrary = (cmd, raw) async {
      cmds.add(cmd);
      if (cmd == 'care' || cmd == 'claims') {
        now = now.add(const Duration(seconds: 15));
      }
      Object answer = {};
      switch (cmd) {
        case 'care':
          answer = {'claims': [], 'cancelled': [], 'planned': [], 'refreshing': []};
        case 'mailbox':
          answer = {'accepted': []};
        case 'channel_sync':
        case 'channels':
          answer = [
            {'leaf_id': 'ch1', 'asset': 'aa' * 32, 'credit': '0', 'coin_state': 'live', 'final': true},
          ];
        case 'coins':
        case 'claims':
          answer = [];
        case 'bond':
        case 'watch_bond':
          answer = {};
      }
      return jsonEncode({'result': answer});
    };

    await l.careIfDue(force: true);
    final iCare = cmds.indexOf('care');
    final iClaims = cmds.indexOf('claims');
    final iBond = cmds.indexOf('bond');
    final iWatch = cmds.indexOf('watch_bond');

    expect(iCare, greaterThanOrEqualTo(0));
    expect(iClaims, greaterThan(iCare));
    expect(iBond, greaterThan(iClaims));
    expect(iWatch, greaterThan(iBond));
    expect(cmds.sublist(iCare + 1, iClaims), containsAll(['mailbox', 'channel_sync']));
    expect(cmds.sublist(iClaims + 1, iBond), containsAll(['mailbox', 'channel_sync']));
  });

  testWidgets('the reads are the mailbox when due and the channels when due, never while a person asks', (t) async {
    final cmds = <String>[];
    var deliverTakeIn = false;
    final takeInAsset = 'bb' * 32;
    l.channels = [
      {'leaf_id': 'ch1', 'asset': 'aa' * 32, 'credit': '0', 'coin_state': 'live', 'final': true},
    ];
    l.schedule = {
      'now': 10000,
      'due': false,
      'receive_requests': [
        {'state': 'waiting', 'asked_at': 9900},
      ],
    };
    LeafService.debugLibrary = (cmd, raw) async {
      cmds.add(cmd);
      Object answer = {};
      switch (cmd) {
        case 'schedule':
          answer = l.schedule!;
        case 'sync':
          now = now.add(const Duration(seconds: 15));
          answer = {'mailbox': {'accepted': []}};
        case 'mailbox':
          answer = {
            'accepted': deliverTakeIn
                ? [
                    {'leaf_id': 'ti1', 'asset': takeInAsset, 'value': '100', 'kind': 'transfer'}
                  ]
                : [],
          };
        case 'channel_sync':
        case 'channels':
          answer = [
            {'leaf_id': 'ch1', 'asset': 'aa' * 32, 'credit': '0', 'coin_state': 'live', 'final': true},
          ];
        case 'care':
          answer = {'claims': [], 'cancelled': [], 'planned': [], 'refreshing': []};
        case 'coins':
        case 'participations':
        case 'claims':
          answer = [];
        case 'balance':
        case 'plans':
        case 'bond':
        case 'watch_bond':
        case 'info':
          answer = {};
      }
      return jsonEncode({'result': answer});
    };

    // With a fresh waiting request, mailbox is read at fastAsk (4 s), not before.
    await l.tickForTest(ticking: false);
    expect(cmds, contains('mailbox'));
    cmds.clear();

    now = now.add(const Duration(seconds: 3));
    await l.tickForTest(ticking: false);
    expect(cmds, isNot(contains('mailbox')));

    now = now.add(const Duration(seconds: 2));
    await l.tickForTest(ticking: false);
    expect(cmds, contains('mailbox'));

    // Without a fresh waiting request, mailbox waits for mailboxEvery (10 s).
    l.schedule = {'now': 10000, 'due': false, 'receive_requests': const []};
    cmds.clear();
    now = now.add(const Duration(seconds: 5));
    await l.careIfDue(force: true);
    expect(cmds, isNot(contains('mailbox')));

    cmds.clear();
    now = now.add(const Duration(seconds: 6));
    await l.careIfDue(force: true);
    expect(cmds, contains('mailbox'));

    // Channel sync from between-steps runs even while a tick is active (_ticking == true).
    cmds.clear();
    l.schedule = {'now': 10000, 'due': true};
    now = now.add(const Duration(seconds: 20));
    await l.tickForTest(ticking: false);
    expect(cmds, contains('channel_sync'));

    // Channel sync is rate-limited by _channelPace() (channelIdle = 5 s when not recently used):
    // 1 ms before the interval it is skipped; at the exact boundary it runs.
    l.stopPassesForTest();
    l.schedule = {'now': 10000, 'due': false, 'receive_requests': const []};
    cmds.clear();
    now = now.add(LeafService.channelIdle - const Duration(milliseconds: 1));
    await l.careIfDue(force: true);
    expect(cmds, isNot(contains('channel_sync')), reason: 'channel_sync skipped before channelIdle');

    cmds.clear();
    now = now.add(const Duration(milliseconds: 1));
    await l.careIfDue(force: true);
    expect(cmds, contains('channel_sync'), reason: 'channel_sync runs at exact channelIdle boundary');

    // While a person's operation holds _asking > 0 WITH THE LIBRARY QUEUE IDLE (takeIn sleeping
    // between its 2 s polls), careIfDue completes every upkeep command, yet _readsBetween skips
    // BOTH mailbox and channel_sync.
    l.stopPassesForTest();
    cmds.clear();
    var takeInSettled = false;
    bool? takeInResult;
    final takeInF = l.takeIn(takeInAsset, since: now, within: const Duration(minutes: 2)).then((v) {
      takeInResult = v;
      return v;
    }).whenComplete(() => takeInSettled = true);
    try {
      await t.pump(); // First takeIn mailbox poll runs and takeIn enters its 2 s sleep; queue is now idle!
      expect(cmds, contains('mailbox'));
      expect(l.personBusy, isTrue);

      cmds.clear();
      now = now.add(const Duration(seconds: 30)); // Both mailbox and channel_sync are due.
      await l.careIfDue(force: true);
      expect(cmds, containsAll(['care', 'claims', 'bond', 'watch_bond']),
          reason: 'care ran to completion while the queue was free');
      expect(cmds, isNot(contains('mailbox')), reason: '_asking > 0 suppresses mailbox in _readsBetween');
      expect(cmds, isNot(contains('channel_sync')), reason: '_asking > 0 suppresses channel_sync in _readsBetween');
    } finally {
      // Always finish takeIn and drain readUntil's timer so _asking returns to 0 even on failure.
      deliverTakeIn = true;
      for (var i = 0; i < 6 && !takeInSettled; i++) {
        now = now.add(takeInEvery);
        await t.pump(takeInEvery);
      }
      l.stopPassesForTest();
      await t.pump(const Duration(minutes: 3));
    }
    expect(takeInSettled, isTrue);
    expect(takeInResult, isTrue);
    expect(await takeInF, isTrue);

    // Prove both reads resume once _asking returns to 0.
    cmds.clear();
    now = now.add(const Duration(seconds: 30));
    await l.careIfDue(force: true);
    expect(cmds, containsAll(['mailbox', 'channel_sync']));
  });

  testWidgets('a send waiting for a round to free its coins leaves the reads on, and the sync it makes shows what came', (t) async {
    const plannedErr =
        '{"error":{"kind":"planned","message":"planned","asset":"aa","release":["c1"]}}';
    final cmds = <String>[];
    var sendCalls = 0;
    var syncCalls = 0;
    var coinsFree = false;
    var busyWhileWaiting = true;
    var busyOnSecondSend = false;
    var mailboxRanWhileWaiting = false;
    var payCompleted = false;
    Object? balanceSeenByListener;
    void onNotify() {
      final live = l.balance?['arca']?['aa' * 32]?['live'];
      if (live != null) balanceSeenByListener = live;
    }
    l.addListener(onNotify);
    addTearDown(() => l.removeListener(onNotify));
    final firstCoinsPolled = Completer<void>();

    LeafService.debugLibrary = (cmd, raw) async {
      cmds.add(cmd);
      Object answer = {};
      switch (cmd) {
        case 'send':
          sendCalls++;
          if (sendCalls == 1) throw Exception(plannedErr);
          busyOnSecondSend = l.personBusy;
          answer = {'sent': '900'};
        case 'plan_release':
          answer = {'participation': 'p1'};
        case 'sync':
          syncCalls++;
          if (syncCalls == 1) {
            busyWhileWaiting = l.personBusy;
            answer = {
              'mailbox': {
                'accepted': [
                  {'leaf_id': 'arr1', 'asset': 'aa' * 32, 'value': '500000', 'kind': 'transfer'}
                ],
              },
            };
          } else {
            answer = {'mailbox': {'accepted': []}};
          }
        case 'coins':
          if (!firstCoinsPolled.isCompleted) firstCoinsPolled.complete();
          answer = [
            {'leaf_id': 'c1', 'state': coinsFree ? 'spent' : 'given'},
          ];
        case 'mailbox':
          mailboxRanWhileWaiting = true;
          answer = {'accepted': []};
        case 'balance':
          answer = {
            'arca': {
              'aa' * 32: {'live': '500000'},
            },
          };
        case 'care':
          answer = {'claims': [], 'cancelled': [], 'planned': [], 'refreshing': []};
        case 'channels':
        case 'participations':
        case 'claims':
          answer = [];
        case 'schedule':
          answer = {'now': 1000, 'due': false};
        case 'plans':
        case 'bond':
        case 'watch_bond':
        case 'info':
          answer = {};
      }
      return jsonEncode({'result': answer});
    };

    final arrivedBefore = l.arrivedCount;
    var paySettled = false;
    final payF = l.pay('send', {'request': 'r'}).then((v) {
      payCompleted = true;
      return v;
    }).whenComplete(() => paySettled = true);
    try {
      await t.pump();
      await t.pump();
      expect(firstCoinsPolled.isCompleted, isTrue, reason: 'release wait must poll coins after first sync');

      // WHILE the payment is still waiting for the round (unresolved), the release sync's arrival
      // has ALREADY refreshed balance and notified listeners with the updated balance, and _asking
      // is released so reads run.
      expect(payCompleted, isFalse);
      expect(l.releasing, isNotNull);
      expect(busyWhileWaiting, isFalse);
      expect(l.personBusy, isFalse);
      expect(l.arrivedCount, arrivedBefore + 1);
      expect(cmds, contains('balance'), reason: 'an arrival during release sync refreshes balance immediately');
      expect(l.balance?['arca']?['aa' * 32]?['live'], '500000');
      expect(balanceSeenByListener, '500000',
          reason: 'notifyListeners fired after _readBalance updated the balance');

      // Upkeep reads (mailbox) also run while the send waits in kReleasePoll.
      now = now.add(const Duration(seconds: 15));
      await l.careIfDue(force: true);
      expect(mailboxRanWhileWaiting, isTrue);
    } finally {
      // Always free the planned coin so payF exits and resets _asking/releasing even on failure.
      coinsFree = true;
      for (var i = 0; i < 6 && !paySettled; i++) {
        now = now.add(kReleasePoll);
        await t.pump(kReleasePoll);
      }
    }

    expect(paySettled, isTrue);
    expect(await payF, {'sent': '900'});
    expect(payCompleted, isTrue);
    expect(l.releasing, isNull);
    expect(busyOnSecondSend, isTrue, reason: 'hold(true) is reacquired when the retry send runs');

    // After completion and past boardQuiet, hold(false) has released _asking so reads resume.
    cmds.clear();
    now = now.add(LeafService.boardQuiet + const Duration(seconds: 5));
    expect(l.personBusy, isFalse);
    await l.careIfDue(force: true);
    expect(cmds, contains('mailbox'), reason: 'hold(false) released _asking after pay completed');
  });

  test('the mailbox is read no oftener than twice what the last read took, on every path', () async {
    final cmds = <String>[];
    var mailboxDelaySec = 12;
    l.schedule = {
      'now': 10000,
      'due': false,
      'receive_requests': [
        {'state': 'waiting', 'asked_at': 9900},
      ],
    };
    LeafService.debugLibrary = (cmd, raw) async {
      cmds.add(cmd);
      if (cmd == 'mailbox') {
        now = now.add(Duration(seconds: mailboxDelaySec));
        return jsonEncode({'result': {'accepted': []}});
      }
      if (cmd == 'schedule') return jsonEncode({'result': l.schedule});
      if (cmd == 'claims' || cmd == 'channels' || cmd == 'coins' || cmd == 'participations') {
        return jsonEncode({'result': []});
      }
      return jsonEncode({'result': {}});
    };

    // First mailbox read takes 12 s -> next read must wait at least 24 s (2 * 12 s),
    // even though a fresh receive request waits (fastAsk = 4 s), on both _tick and _readsBetween.
    await l.tickForTest(ticking: false);
    expect(cmds.where((c) => c == 'mailbox'), hasLength(1));

    cmds.clear();
    now = now.add(const Duration(seconds: 20));
    await l.tickForTest(ticking: false);
    await l.careIfDue(force: true);
    expect(cmds, isNot(contains('mailbox')), reason: '20 s < 2 * 12 s cost backoff on every path');

    cmds.clear();
    now = now.add(const Duration(seconds: 4));
    await l.tickForTest(ticking: false);
    expect(cmds.where((c) => c == 'mailbox'), hasLength(1), reason: '24 s >= 2 * 12 s allows next read');

    // Reverse direction: a slow mailbox read originating from careIfDue (_readsBetween) also
    // enforces the 2 * cost backoff on a subsequent _tick.
    l.resetReadsForTest();
    cmds.clear();
    await l.careIfDue(force: true);
    expect(cmds.where((c) => c == 'mailbox'), hasLength(1));
    cmds.clear();
    now = now.add(const Duration(seconds: 20));
    await l.tickForTest(ticking: false);
    expect(cmds, isNot(contains('mailbox')), reason: 'slow _readsBetween mailbox enforces 2 * cost on _tick');

    // Old waiting request (> 1 h ago): in foreground, _tick polls at mailboxEvery (10 s) and runs
    // the direct mailbox branch (triggering refresh on arrival); in background, _tick skips the
    // direct branch and keeps nextAsk (60 s).
    mailboxDelaySec = 0;
    l.resetReadsForTest();
    l.schedule = {
      'now': 20000,
      'next_sync_at': 100000,
      'due': false,
      'receive_requests': [
        {'state': 'waiting', 'asked_at': 10000},
      ],
    };
    LeafService.debugLibrary = (cmd, raw) async {
      cmds.add(cmd);
      if (cmd == 'mailbox') {
        return jsonEncode({
          'result': {
            'accepted': [
              {'leaf_id': 'a1', 'asset': 'aa' * 32, 'value': '100', 'kind': 'transfer'}
            ],
          },
        });
      }
      if (cmd == 'schedule') return jsonEncode({'result': l.schedule});
      if (cmd == 'claims' || cmd == 'channels' || cmd == 'coins' || cmd == 'participations') {
        return jsonEncode({'result': []});
      }
      return jsonEncode({'result': {}});
    };

    cmds.clear();
    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await l.tickForTest(ticking: false);
    expect(l.plannedInForTest!.inSeconds, greaterThan(30),
        reason: 'background with stale request keeps nextAsk (60 s), not mailboxEvery (10 s)');
    expect(cmds, isNot(contains('participations')),
        reason: 'background skips _tick direct mailbox->refresh branch for stale requests');

    cmds.clear();
    l.resetReadsForTest();
    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await l.tickForTest(ticking: false);
    expect(l.plannedInForTest!.inSeconds, lessThanOrEqualTo(LeafService.mailboxEvery.inSeconds),
        reason: 'foreground with waiting request schedules at mailboxEvery (10 s)');
    expect(cmds, contains('participations'),
        reason: 'foreground takes _tick direct mailbox->refresh branch for waiting requests');
  });
}
