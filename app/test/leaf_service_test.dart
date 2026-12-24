import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:ambra/src/data/dev_mode.dart';
import 'package:ambra/src/data/leaf_service.dart';
import 'package:ambra/src/data/payment_name_service.dart';
import 'package:ambra/src/data/user_trade.dart' show forbiddenIn, admittedSources, admittedReceives;
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/rust/frb_generated.dart';

class _LeafServiceCore implements RustLibApi {
  String? lastJobCareJson;
  int jobCalls = 0;

  @override
  dynamic noSuchMethod(Invocation i) {
    final a = i.namedArguments;
    switch (i.memberName) {
      case #crateApiReceiveAddressAt:
        final idx = a[#index] as int;
        return Future.value(core.AddressInfo(address: 'tb1qstock$idx', index: idx));
      case #crateApiLeavesLeavesJob:
        jobCalls++;
        lastJobCareJson = a[#careJson] as String;
        return Future.value(jsonEncode({
          'joined': true,
          'arrived': const [],
          'closed': {'closed': ['ch1']},
          'schedule': {'now': 1000, 'next_sync_at': 2000},
          'wake_in': 600,
          'care': const {},
        }));
      case #crateApiLeavesLeavesWakeIn:
        return null;
    }
    throw StateError('Unexpected core call: ${i.memberName}');
  }
}

class _FrbLike {
  _FrbLike(this.message);
  final String message;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fakeCore = _LeafServiceCore();
  setUpAll(() {
    RustLib.initMock(api: fakeCore);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('ambra/leaves'),
      (_) async => null,
    );
  });

  test('of what is arriving, the coins a Bitcoin reorganisation took back are counted apart', () {
    final coins = [
      {'asset': 'a', 'value': '700', 'state': 'pending', 'redoing': true},
      {'asset': 'a', 'value': '300', 'state': 'pending', 'redoing': false},
      {'asset': 'b', 'value': '5', 'state': 'pending', 'redoing': true},
      {'asset': 'a', 'value': '9', 'state': 'live'},
    ];
    expect(redoingAtomsOf(coins), {'a': BigInt.from(700), 'b': BigInt.from(5)});
    expect(redoingAtomsOf(null), isEmpty);
  });

  test('a coin kept safe while the wallet was away is read from the library balance', () {
    final balance = {
      'arca': {
        'a': {'exiting': '2000000', 'kept_safe': '2000000'},
        'b': {'live': '9'},
      },
    };
    expect(keptSafeAtomsOf(balance), {'a': BigInt.from(2000000)});
    expect(keptSafeAtomsOf(null), isEmpty);
  });

  group('LeafRefusal.of', () {
    test('reads the library refusal in its own words', () {
      final r = LeafRefusal.of(_FrbLike(
          '{"error":{"kind":"server_refused","message":"the server refused cosign_transfer (409 key_reused): an output\'s key already owns a leaf","code":"key_reused","status":409}}'));
      expect(r.kind, 'server_refused');
      expect(r.code, 'key_reused');
      expect(r.status, 409);
      expect(r.message, "the server refused cosign_transfer (409 key_reused): an output's key already owns a leaf");
      expect('$r', r.message);
    });
    test('keeps any other text whole', () {
      expect(LeafRefusal.of(_FrbLike('no answer')).message, 'no answer');
      expect(LeafRefusal.of(StateError('x')).message, contains('x'));
    });
  });

  test('arrivals are the mailbox accepted coins', () {
    expect(arrivals(null), isEmpty);
    expect(arrivals({'note': 'the witness did not succeed'}), isEmpty);
    final a = arrivals({
      'accepted': [
        {'leaf_id': 'l1', 'asset': 'aa', 'value': '300000', 'kind': 'transfer'}
      ]
    });
    expect(a.single['value'], '300000');
  });

  test('something moving: a pending coin, or a participation not done', () {
    expect(inFlight([{'state': 'live'}], []), isFalse);
    expect(inFlight([{'state': 'pending'}], []), isTrue);
    expect(inFlight([], [{'state': 'waiting'}]), isTrue);
    expect(inFlight([], [{'state': 'done'}]), isFalse);
  });

  test('a request handed out in the last hour is read every tick', () {
    final s = {
      'now': 10000,
      'receive_requests': [
        {'state': 'waiting', 'asked_at': 9000}
      ]
    };
    expect(freshRequestWaits(s, DateTime.now()), isTrue);
    expect(freshRequestWaits({...s, 'now': 20000}, DateTime.now()), isFalse);
    expect(
        freshRequestWaits({
          'now': 10000,
          'receive_requests': [
            {'state': 'lapsed', 'asked_at': 9000}
          ]
        }, DateTime.now()),
        isFalse);
  });

  test('the app asks the schedule again within a minute, every 30 s while moving', () {
    expect(nextAsk(null, true), const Duration(seconds: 30));
    expect(nextAsk({'now': 100, 'next_sync_at': 120}, false), const Duration(seconds: 20));
    expect(nextAsk({'now': 100, 'next_sync_at': 100000}, false), LeafService.tick);
    expect(nextAsk({'now': 100, 'next_sync_at': 50}, false), const Duration(seconds: 5));
    expect(nextAsk({'now': 100, 'next_sync_at': null}, false), LeafService.tick);
  });

  test('the app syncs when the time the schedule first gave arrives, though the schedule moves it on and is not due', () {
    var d = syncDecision({'now': 1000, 'next_sync_at': 4600, 'due': false}, null, false);
    expect((d.sync, d.why, d.held), (false, null, 4600));
    d = syncDecision({'now': 2000, 'next_sync_at': 5600, 'due': false}, d.held, false);
    expect((d.sync, d.held), (false, 4600), reason: 'the time first given is held, not the one read now');
    d = syncDecision({'now': 4600, 'next_sync_at': 8200, 'due': false}, d.held, false);
    expect((d.sync, d.why, d.held), (true, 'time', null));
    d = syncDecision({'now': 1, 'next_sync_at': 9, 'due': true}, 5, false);
    expect((d.sync, d.why), (true, 'schedule'));
    d = syncDecision({'now': 1, 'next_sync_at': 9, 'due': false}, null, true);
    expect((d.sync, d.why), (true, 'moving'));
  });

  test('care runs at the first sync, then at most every ten minutes, and scans 20 past the kit\'s next index', () {
    final t = DateTime.utc(2026, 10, 21, 12);
    expect(careDue(null, t), isTrue, reason: 'never run: due');
    expect(careDue(t, t.add(const Duration(minutes: 9, seconds: 59))), isFalse);
    expect(careDue(t, t.add(const Duration(minutes: 10))), isTrue);
    expect(careArgs(7), {'channels': true, 'scan': 27},
        reason: 'the library\'s own planning reach, and the wallet\'s channels cared for');
  });

  // Default mode keeps its money in coins: no channel named in receive codes or name-stock codes,
  // and receiveCode runs at user priority ahead of queued upkeep.
  test('default mode asks receive with channels false, for the code and the name stock', () async {
    expect(receiveArgs(false), {'channels': false});
    expect(receiveArgs(true), isEmpty);

    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      'ambra.mnemonic': 'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about',
    });
    await DevMode.instance.loadFor('receive-args-wallet');

    final l = LeafService.instance;
    final oldOpen = l.open;
    l.open = true;

    final calls = <({String cmd, Map<String, dynamic> args})>[];
    Completer<void>? gate;
    LeafService.debugLibrary = (cmd, raw) async {
      final args = Map<String, dynamic>.from(jsonDecode(raw) as Map);
      calls.add((cmd: cmd, args: args));
      if (cmd == 'balance' && gate != null) {
        await gate.future;
      }
      if (cmd == 'receive') {
        return jsonEncode({'result': {'request': 'req-${args['channels'] ?? 'default'}'}});
      }
      return jsonEncode({'result': {}});
    };
    addTearDown(() async {
      LeafService.debugLibrary = null;
      l.open = oldOpen;
      l.resetReadsForTest();
      await DevMode.instance.load();
    });

    // Default mode: receiveCode passes channels: false AND jumps ahead of BOTH waiting and upkeep commands (LeafPriority.user).
    await DevMode.instance.set(false);
    gate = Completer<void>();
    final blocker = l.run('balance');
    final queuedWaiting = l.run('schedule', const {}, LeafPriority.waiting);
    final queuedUpkeep = l.run('coins');
    final codeF = l.receiveCode();
    gate.complete();
    gate = null;
    await blocker;
    final codeDefault = await codeF;
    await queuedWaiting;
    await queuedUpkeep;
    expect(codeDefault, 'req-false');
    expect(calls.map((c) => c.cmd).toList(), ['balance', 'receive', 'schedule', 'coins'],
        reason: 'receiveCode must run at LeafPriority.user ahead of both waiting and upkeep commands');
    expect(calls[1].args, {'channels': false});

    // Developer mode: receiveCode passes empty args (channels allowed).
    calls.clear();
    await DevMode.instance.set(true);
    expect(await l.receiveCode(), 'req-default');
    expect(calls.single.cmd, 'receive');
    expect(calls.single.args, isEmpty);

    // Name stock codes follow the same default-vs-developer receiveArgs rule.
    calls.clear();
    await DevMode.instance.set(false);
    final stockDefault = await PaymentNameService.instance.stockCodeForTest(3);
    expect(stockDefault, isNotNull);
    expect(stockDefault, contains('req-false'));
    expect(calls.single.cmd, 'receive');
    expect(calls.single.args, {'channels': false});

    calls.clear();
    await DevMode.instance.set(true);
    final stockDev = await PaymentNameService.instance.stockCodeForTest(4);
    expect(stockDev, isNotNull);
    expect(stockDev, contains('req-default'));
    expect(calls.single.cmd, 'receive');
    expect(calls.single.args, isEmpty);
  });

  // The closed-app job passes default mode's care args (channels: false) when care is due,
  // and foreground care closes live channels in default mode only.
  test('the closed-app job passes default mode care args and foreground care closes live channels', () async {
    const phrase = 'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about';
    SharedPreferences.setMockInitialValues({'ambra.leaves.scan_next': 7});
    FlutterSecureStorage.setMockInitialValues({'ambra.mnemonic': phrase});
    await DevMode.instance.loadFor(phrase);
    await DevMode.instance.set(false);
    fakeCore.lastJobCareJson = null;
    fakeCore.jobCalls = 0;

    final l = LeafService.instance;
    addTearDown(() async {
      LeafService.debugLibrary = null;
      l.open = false;
      await l.forget();
      l.channels = const [];
      l.resetReadsForTest();
      await DevMode.instance.load();
    });

    // Default mode background job: careJson carries channels: false and scan: 27, and summary reports closed channels.
    const host = MethodChannel('ambra/leaves');
    final rDefault = await leafBackgroundPass(
      host,
      isAndroid: true,
      readPhrase: () async => phrase,
      dataDir: () async => '/tmp',
    );
    expect(fakeCore.jobCalls, 1);
    expect(jsonDecode(fakeCore.lastJobCareJson!), {'channels': false, 'scan': 27});
    expect(rDefault['summary'], contains('1 channel(s) closing'));

    // Immediately running again (care not due): careJson is empty.
    await leafBackgroundPass(
      host,
      isAndroid: true,
      readPhrase: () async => phrase,
      dataDir: () async => '/tmp',
    );
    expect(fakeCore.lastJobCareJson, '');

    // Developer mode background job (after clearing care clock): careJson carries channels: true.
    await LeafService.forgetCare(channel: host);
    SharedPreferences.setMockInitialValues({'ambra.leaves.scan_next': 7});
    await DevMode.instance.loadFor(phrase);
    await DevMode.instance.set(true);
    await leafBackgroundPass(
      host,
      isAndroid: true,
      readPhrase: () async => phrase,
      dataDir: () async => '/tmp',
    );
    expect(jsonDecode(fakeCore.lastJobCareJson!), {'channels': true, 'scan': 27});

    // Foreground careIfDue in default mode runs care with channels: false AND closes live channels.
    final cmds = <({String cmd, Map<String, dynamic> args})>[];
    l.open = true;
    l.resetReadsForTest();
    LeafService.debugLibrary = (cmd, raw) async {
      final args = Map<String, dynamic>.from(jsonDecode(raw) as Map);
      cmds.add((cmd: cmd, args: args));
      Object answer = {};
      switch (cmd) {
        case 'care':
          answer = {'claims': [], 'cancelled': [], 'planned': [], 'refreshing': []};
        case 'channels':
          answer = [{'leaf_id': 'ch1', 'coin_state': 'live'}];
        case 'coins':
          answer = [{'leaf_id': 'ch1', 'state': 'live'}];
        case 'quote':
          answer = {'coins': [{'leaf_id': 'ch1', 'fee': '3'}]};
        case 'participate':
          answer = {'participation': 'p1'};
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

    await DevMode.instance.set(false);
    await l.careIfDue(force: true);
    final defaultCare = cmds.firstWhere((c) => c.cmd == 'care');
    expect(defaultCare.args['channels'], isFalse);
    expect(cmds.any((c) => c.cmd == 'quote' && (c.args['leaves'] as List).contains('ch1')), isTrue);
    expect(cmds.any((c) => c.cmd == 'participate' && (c.args['leaves'] as List).contains('ch1')), isTrue);

    // Foreground careIfDue in developer mode runs care with channels: true and does NOT close channels.
    cmds.clear();
    await DevMode.instance.set(true);
    await l.careIfDue(force: true);
    final devCare = cmds.firstWhere((c) => c.cmd == 'care');
    expect(devCare.args['channels'], isTrue);
    expect(cmds.any((c) => c.cmd == 'participate'), isFalse);
  });

  test('default mode keeps its money in coins: care opens no channel, and each live one is closed', () {
    expect(careArgs(7, channels: false), {'channels': false, 'scan': 27});
    expect(careArgs(7, channels: true), {'channels': true, 'scan': 27});
    final chans = [
      {'leaf_id': 'a', 'coin_state': 'live'},
      {'leaf_id': 'b', 'coin_state': 'given'},
      {'leaf_id': 'c', 'coin_state': 'live'},
      {'coin_state': 'live'},
    ];
    expect(channelsToClose(chans), ['a', 'c']);
    expect(channelsToClose(chans, [{'leaf_id': 'c', 'state': 'given'}]), ['a'], reason: 'one already in a round is left alone');
    expect(channelsToClose(const []), isEmpty);
  });

  test('a care answer is counted part by part, refusals named', () {
    final sum = careSummary({
      'claims': [
        {'claim': 'c1', 'leaf_id': 'l1', 'value': '5', 'taken_up': {}},
        {'claim': 'c2', 'state': 'pending', 'note': 'not open'},
        {'claim': 'c3', 'refused': 'gone'},
      ],
      'cancelled': [
        {'plan_id': 'p1', 'coin': 'x', 'state': 'cancelled'}
      ],
      'planned': [
        {'plan_id': 'p2'},
        {'coin': 'y', 'asset': 'a', 'error': 'the operator will not plan in this asset'}
      ],
      'refreshing': [
        {'coin': 'z', 'participation': 'q', 'state': 'waiting', 'error': null}
      ],
      'not_yet_planned': 4,
      'plan_within': 864000,
      'max_fee_ppm': 2000,
    });
    expect((sum.claimed, sum.cancelled, sum.planned, sum.refreshing, sum.later), (1, 1, 1, 1, 4));
    expect(sum.refusals, ['c3: gone', 'y: the operator will not plan in this asset']);
    expect(careSummary(null).claimed, 0);
    expect(careSummary({'claims': {'error': 'no operator'}}).refusals, ['claims: no operator']);
  });

  group('paying a planned coin through the next round', () {
    const planned = '{"error":{"kind":"planned","message":"the wallet holds 100 of asset aa in live coins; 900 more is in coins an offline-refresh plan names","asset":"aa","release":["c1","c2"]}}';

    test('a planned refusal names its asset and the coins to release', () {
      final r = LeafRefusal.of(_FrbLike(planned));
      expect(r.kind, 'planned');
      expect(r.asset, 'aa');
      expect(r.release, ['c1', 'c2']);
      expect(LeafRefusal.of(_FrbLike('{"error":{"kind":"refused","message":"no"}}')).release, isEmpty);
    });

    test('the released coins are done once none is held or in the round', () {
      expect(releaseDone([], ['c1']), isTrue, reason: 'gone from the store');
      expect(releaseDone([{'leaf_id': 'c1', 'state': 'live'}], ['c1']), isFalse);
      for (final st in ['pending', 'given', 'offered', 'sending', 'forfeited']) {
        expect(releaseDone([{'leaf_id': 'c1', 'state': st}], ['c1']), isFalse, reason: st);
      }
      expect(releaseDone([{'leaf_id': 'c1', 'state': 'spent'}, {'leaf_id': 'c2', 'state': 'refreshed'}], ['c1', 'c2']), isTrue);
      expect(releaseDone([{'leaf_id': 'c1', 'state': 'spent'}, {'leaf_id': 'c2', 'state': 'live'}], ['c1', 'c2']), isFalse);
    });

    test('a planned leaf is the current coin of an open or stopped plan', () {
      final m = plannedCoins({
        'plans': [
          {'plan_id': 'p1', 'coin': 'a', 'state': 'open', 'steps': [{'leaf_id': null}]},
          {'plan_id': 'p2', 'coin': 'b', 'state': 'stopped', 'steps': [{'leaf_id': 'b2'}, {'leaf_id': null}]},
          {'plan_id': 'p3', 'coin': 'c', 'state': 'cancelled', 'steps': []},
        ]
      });
      expect(m.keys.toSet(), {'a', 'b2'});
      expect(m['b2']!['plan_id'], 'p2');
      expect(plannedCoins(null), isEmpty);
    });

    // A fake leaf wallet: `send` is refused `planned` until the released coins are gone.
    ({List<String> calls, Future<dynamic> Function(String, Map<String, dynamic>) run}) wallet({int roundsUntilFree = 2, bool plannedAgain = false}) {
      final calls = <String>[];
      var released = false, syncs = 0, refusedTwice = false;
      Future<dynamic> run(String cmd, Map<String, dynamic> args) async {
        calls.add(cmd);
        switch (cmd) {
          case 'send':
            if (!released || (plannedAgain && !refusedTwice)) {
              if (released) refusedTwice = true;
              if (released) {
                released = false;
                syncs = 0;
              }
              throw _FrbLike(planned);
            }
            return {'sent': '900'};
          case 'plan_release':
            expect(args['leaves'], ['c1', 'c2']);
            released = true;
            return {'participation': 'p'};
          case 'sync':
            syncs++;
            return {'mailbox': {'accepted': []}};
          case 'coins':
            final free = released && syncs >= roundsUntilFree;
            return [
              {'leaf_id': 'c1', 'state': free ? 'spent' : 'given'},
              {'leaf_id': 'c2', 'state': free ? 'spent' : 'live'},
              {'leaf_id': 'n1', 'state': 'live'},
            ];
        }
        throw _FrbLike('{"error":{"kind":"refused","message":"no such command"}}');
      }

      return (calls: calls, run: run);
    }

    test('release, sync until that round is final, ask again: no prompt', () async {
      final w = wallet();
      final waits = <ReleaseWait?>[];
      final slept = <Duration>[];
      final out = await payThroughRelease('send', {'request': 'r'},
          run: w.run, sleep: (d) async => slept.add(d), onWait: waits.add);
      expect(out, {'sent': '900'});
      expect(w.calls, ['send', 'plan_release', 'sync', 'coins', 'sync', 'coins', 'send']);
      expect(slept, [kReleasePoll]);
      expect(kReleasePoll, const Duration(seconds: 15));
      expect(waits.length, 2);
      expect(waits.first!.coins, ['c1', 'c2']);
      expect(waits.first!.asset, 'aa');
      expect(waits.first!.command, 'send');
      expect(waits.last, isNull, reason: 'the wait ends');
    });

    test('a release that falls short is asked again, at most three releases', () async {
      final w = wallet(plannedAgain: true, roundsUntilFree: 1);
      expect(await payThroughRelease('send', const {}, run: w.run, sleep: (_) async {}), {'sent': '900'});
      expect(w.calls.where((c) => c == 'plan_release').length, 2);
      var n = 0;
      Future<dynamic> always(String cmd, Map<String, dynamic> a) async {
        if (cmd == 'send') {
          n++;
          throw _FrbLike(planned);
        }
        if (cmd == 'coins') return [];
        return {};
      }

      await expectLater(payThroughRelease('send', const {}, run: always, sleep: (_) async {}),
          throwsA(isA<LeafRefusal>().having((r) => r.kind, 'kind', 'planned')));
      expect(n, 1 + kReleaseTries);
      expect(kReleaseTries, 3);
    });

    test('every other refusal is the library\'s, untouched, and nothing is released', () async {
      final calls = <String>[];
      await expectLater(
          payThroughRelease('send', const {}, run: (cmd, a) async {
            calls.add(cmd);
            throw _FrbLike('{"error":{"kind":"server_refused","message":"(409 frozen) the issuer froze it","code":"frozen","status":409}}');
          }),
          throwsA(isA<LeafRefusal>().having((r) => r.code, 'code', 'frozen').having((r) => r.message, 'message', '(409 frozen) the issuer froze it')));
      expect(calls, ['send']);
    });

    test('a round that does not come within three hours: nothing paid, ask again later', () async {
      var t = DateTime.utc(2026, 10, 22);
      final w = wallet(roundsUntilFree: 1 << 30);
      await expectLater(
          payThroughRelease('send', const {}, run: w.run, now: () => t, sleep: (d) async => t = t.add(d)),
          throwsA(isA<LeafRefusal>().having((r) => r.message, 'message', kReleaseTimeout)));
      expect(kReleaseWait, const Duration(hours: 3));
      expect(w.calls.where((c) => c == 'sync').length, 3 * 3600 ~/ 15 + 1);
      expect(w.calls.where((c) => c == 'send').length, 1, reason: 'not asked again after the timeout');
    });
  });

  group('supervised assets', () {
    final info = {
      'landing_address': 'tex1qlanding',
      'server_info': {
        'assets': [
          {'asset': 'xx', 'supervised': null},
          {'asset': 'zz', 'supervised': {'landing_allowance': '24'}},
          {'asset': 'ii', 'issuer': {'limiter': 'm'}},
        ]
      }
    };

    test('the operator\'s supervised assets come from its info', () {
      expect(supervisedAssetsOf(info), ['zz']);
      expect(supervisedAssetsOf(null), isEmpty);
      expect(supervisedAssetsOf({'server_info': {'unreachable': 'x'}}), isEmpty);
    });

    test('frozen atoms: held leaves frozen or paused, and frozen coins on the chain', () {
      final coins = [
        {'asset': 'zz', 'value': '100', 'state': 'live', 'frozen': {'frozen': true, 'paused': false}},
        {'asset': 'zz', 'value': '7', 'state': 'exiting', 'frozen': {'frozen': false, 'paused': true}},
        {'asset': 'zz', 'value': '50', 'state': 'live', 'frozen': {'frozen': false, 'paused': false}},
        {'asset': 'zz', 'value': '900', 'state': 'spent', 'frozen': {'frozen': true}},
        {'asset': 'xx', 'value': '5', 'state': 'live'},
      ];
      final f = frozenAtomsOf(coins, {
        'sequentia_onchain_frozen': {'zz': '1000'}
      });
      expect(f, {'zz': BigInt.from(1107)});
      expect(frozenAtomsOf(const [], null), isEmpty);
    });

    test('one plain sentence, the same in the three wallets, free of the developer words', () {
      expect(frozenSentence('17.2', 'USDC.e'), "17.2 USDC.e is frozen by its issuer: it can't be sent until the issuer lifts the freeze.");
      expect(kFrozenRefusal, 'This asset is frozen by its issuer for this wallet: nothing was sent.');
      expect(forbiddenIn(frozenSentence('1', 'ZT')), isEmpty);
      expect(forbiddenIn(kFrozenRefusal), isEmpty);
    });

    test('user mode says a frozen refusal plainly, every other as the library does', () {
      final f = plainRefusal(LeafRefusal('server_refused', 'the server refused cosign_transfer (409 frozen): …', code: 'frozen', status: 409));
      expect(f.message, kFrozenRefusal);
      expect(f.plain, isTrue);
      expect(f.code, 'frozen');
      expect(plainRefusal(LeafRefusal('refused', "refused: the issuer has frozen this coin's landing")).message, kFrozenRefusal);
      expect(plainRefusal(LeafRefusal('refused', 'the asset is paused by its issuer')).plain, isTrue);
      final o = LeafRefusal('refused', 'the request was paid already');
      expect(identical(plainRefusal(o), o), isTrue);
      expect(o.plain, isFalse);
    });

    test('an operator that asks for the wallet to be updated is said so in user mode, in the web wallet\'s words', () {
      final d = plainRefusal(LeafRefusal('server_refused',
          'the server refused submit_participation (422 declined): this wallet hands over its forfeits only after a round is broadcast, and this operator builds batches without a sweep, whose rounds go out only once every forfeit is in: update the wallet to refresh, offboard or pay out here. Nothing was taken: the coins given up are still yours',
          code: 'declined', status: 422));
      expect(d.message, 'This wallet is out of date for this: update it, then try again. Nothing was taken.');
      expect(d.message, kUpdateRefusal);
      expect(d.plain, isTrue);
      expect(d.code, 'declined');
      expect(forbiddenIn(kUpdateRefusal), isEmpty);
    });

    test('a payment the operator declines reads plainly in user mode, in the words the three wallets share', () {
      final d = plainRefusal(LeafRefusal('server_refused',
          'the server refused cosign_transfer (422 declined): the signer: the signer declined: policy: …',
          code: 'declined', status: 422));
      expect(d.message, 'This payment was declined; nothing was sent.');
      expect(d.message, kDeclinedRefusal);
      expect(d.plain, isTrue);
      expect(d.code, 'declined');
      expect(d.status, 422);
      expect(forbiddenIn(kDeclinedRefusal), isEmpty);
      // An operator not reached is no refusal: said as the library says it.
      final u = LeafRefusal('unreachable', 'cosign_transfer: the server answered 503 signer_unavailable: …');
      expect(identical(plainRefusal(u), u), isTrue);
    });

    test('a pair with a supervised asset keeps only the in-tree swap', () {
      final pairs = {
        'chains': {
          'g': {
            'pairs': [
              {'pay': 'xx', 'receive': 'zz', 'sources': ['leaf-maker', 'covenant-round', 'leaf-resting']},
              {'pay': 'zz', 'receive': 'BTC', 'sources': ['btc-lightning']},
              {'pay': 'xx', 'receive': 'yy', 'sources': ['leaf-maker', 'covenant-round']},
            ]
          }
        }
      };
      final s = servedPairs(pairs, ['zz'])!;
      final ps = (s['chains']['g']['pairs'] as List).cast<Map>();
      expect(ps[0]['sources'], ['leaf-maker']);
      expect(ps[1]['sources'], isEmpty);
      expect(ps[2]['sources'], ['leaf-maker', 'covenant-round']);
      expect(identical(servedPairs(pairs, const []), pairs), isTrue);
      expect(servedPairs(null, ['zz']), isNull);
      expect(admittedSources(s, 'g', 'xx', 'zz'), ['leaf-maker']);
      expect(admittedReceives(s, 'g', 'zz'), isEmpty, reason: 'nothing is offered for the supervised asset but the in-tree swap');
    });
  });

  group('the operator\'s bond', () {
    test('a refusal of the bond is said plainly in user mode, the same words in the three wallets', () {
      for (final m in ['refused: the operator\'s bond is missing', 'the bond is noticed: it can be withdrawn', 'more than the bond\'s 5000000 covers']) {
        final r = plainRefusal(LeafRefusal('refused', m));
        expect(r.message, kBondRefusal, reason: m);
        expect(r.plain, isTrue);
      }
      expect(kBondRefusal,
          'Not accepted: the security deposit that backs these instant payments is missing or being withdrawn, so this wallet takes no payment that rests on it. Nothing was signed.');
      expect(forbiddenIn(kBondRefusal), isEmpty);
      expect(bondRefusal(LeafRefusal('refused', 'a bondage of words')), isFalse);
      // The bond stands and the wallet holds what it was just paid out of round up to what it
      // covers (faucet#30: a new wallet's five faucet assets): said as settling, not as missing.
      final held = plainRefusal(LeafRefusal('refused',
          'refused: with this payment the wallet would hold out of round 204008250000000 atoms of the reference unit at this node\'s rates, more than the bond\'s 175368870000000: a double-sign would pay the operator more than its bond costs it; have coins refreshed in a round first'));
      expect(held.message, kHoldingRefusal);
      expect(held.plain, isTrue);
      expect(kHoldingRefusal,
          'Not yet: this wallet is settling what it was just paid, and takes a new instant payment once that is done, in a few minutes. Nothing was signed.');
      expect(forbiddenIn(kHoldingRefusal), isEmpty);
      expect(plainRefusal(LeafRefusal('refused', 'the request was paid already')).plain, isFalse);
    });
  });

  test('issuer-operated assets and a leaf\'s batch profile, for developer mode', () {
    final info = {
      'server_info': {
        'assets': [
          {'asset': 'xx'},
          {'asset': 'ii', 'issuer': {'limiter': 'm'}},
          {'asset': 'zz', 'supervised': {}},
        ]
      }
    };
    expect(issuerAssetsOf(info), ['ii']);
    expect(issuerAssetsOf(null), isEmpty);
    expect(batchProfileLine('issuer-operated'), 'Batch: issuer-operated: its sweep can only burn');
    expect(batchProfileLine('open'), 'Batch: open: its sweep pays the operator');
    expect(batchProfileLine(null), isNull);
  });

  test('a leaf whose exit landed counts once: the figure takes held less on-chain', () {
    // A supervised leaf exited into its landing key: still `exiting` in the per-state
    // balance, while its claim's output is on the chain at a key of the phrase.
    final balance = {
      'arca': {'zz': {'exiting': '2300000', 'live': '1000'}, 'xx': {'live': '500'}},
      'held': {'zz': '2300976', 'xx': '700'},
      'sequentia_onchain': {'zz': '2299976', 'xx': '200'},
      'sequentia_onchain_frozen': {'zz': '2299976'},
    };
    expect(leafAtomsOf(balance), {'zz': BigInt.from(1000), 'xx': BigInt.from(500)});
    expect(leafAtomsOf({'arca': {'xx': {'live': '5', 'pending': '2'}}}), {'xx': BigInt.from(7)}, reason: 'a library with no held');
    expect(leafAtomsOf(null), isEmpty);
    final coins = [
      {'asset': 'zz', 'value': '2300000', 'state': 'exiting', 'note': 'claimed by d7e9…, which is in_mempool', 'frozen': {'frozen': true}},
      {'asset': 'zz', 'value': '7', 'state': 'exiting', 'note': 'unrolling', 'frozen': {'frozen': true}},
    ];
    expect(frozenAtomsOf(coins, balance), {'zz': BigInt.from(2299983)}, reason: 'the landed coin once, on the chain');
  });

  test('a channel read: what came in, what a payer can pay, and when the code is made again', () {
    final x = 'aa' * 32, y = 'bb' * 32;
    final before = [
      {'leaf_id': 'c1', 'asset': x, 'credit': '100', 'coin_state': 'live', 'final': true},
      {'leaf_id': 'c2', 'asset': y, 'credit': '0', 'coin_state': 'live', 'final': true},
      {'leaf_id': 'c3', 'error': 'not read'},
    ];
    final after = [
      {'leaf_id': 'c1', 'asset': x, 'credit': '1100', 'coin_state': 'live', 'final': true},
      {'leaf_id': 'c2', 'asset': y, 'credit': '0', 'coin_state': 'live', 'final': true},
      {'leaf_id': 'c3', 'asset': y, 'credit': '50'},
      {'leaf_id': 'c4', 'asset': y, 'credit': '70'},
    ];
    expect(channelArrivals(before, after), [
      {'leaf_id': 'c1', 'asset': x, 'value': '1000', 'kind': 'channel'}
    ], reason: 'only a channel read before, whose credit grew');
    expect(channelArrivals(null, after), isEmpty);
    expect(payableChannels(before), {x: 'c1', y: 'c2'});
    expect(payableChannels([
      {'leaf_id': 'n', 'asset': x, 'coin_state': 'live', 'final': false},
      {'leaf_id': 'e', 'asset': y, 'coin_state': 'exiting', 'final': true},
    ]), isEmpty, reason: 'a channel not final, or not live, is not named');
    expect(careMovedChannels({'channels': {'folded': ['c1'], 'opened': []}}), isTrue);
    expect(careMovedChannels({'channels': {'folded': [], 'opened': [{'error': 'no room'}]}}), isFalse);
    expect(careMovedChannels({'channels': {'opened': [{'participation': 'p'}]}}), isTrue);
    expect(careMovedChannels({'claims': []}), isFalse);
    expect(LeafService.channelPoll, const Duration(milliseconds: 300));
    expect(LeafService.channelIdle, const Duration(seconds: 5));
    expect(LeafService.channelFastFor, const Duration(minutes: 3));
  });
}
