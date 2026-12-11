// The question about a stake in no pool and the waiting coins of earlier joins, against the rules
// both Sequentia wallets share: the pools offered on the pool board's real answer shape
// (test/fixtures/pool-board-listpools.json, the web wallet's fixture, itself the pool board's own
// test sample), the take-back reminder, a choice made at start-up, the readings that must fail
// loudly, and what a join says it does with the coins earlier joins left.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/config.dart';
import 'package:ambra/src/data/idle_stake.dart';
import 'package:ambra/src/data/pool_state.dart';
import 'package:ambra/src/data/stake_words.dart';
import 'package:ambra/src/data/stakes.dart';
import 'package:ambra/src/data/wallet_repository.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/screens/shell.dart';
import 'package:ambra/src/screens/stake_screen.dart';
import 'package:ambra/src/theme/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The board's own answer, as the pool board sends it.
final Map<String, dynamic> kBoard =
    jsonDecode(File('test/fixtures/pool-board-listpools.json').readAsStringSync()) as Map<String, dynamic>;

/// A pool like the board's declared one (or, with [self], its undeclared staker), changing only
/// fields it already carries; a value of null removes one, as the node leaves out
/// `policy_in_force` while no policy binds. Never a shape the board does not send.
Map<String, dynamic> poolLike(Map<String, Object?> changes, {bool self = false}) {
  final base = jsonDecode(jsonEncode((kBoard['pools'] as List)[self ? 1 : 0])) as Map<String, dynamic>;
  changes.forEach((k, v) {
    if (!base.containsKey(k)) throw ArgumentError('the board\'s pools carry no field "$k"');
    if (v == null) {
      base.remove(k);
    } else {
      base[k] = v;
    }
  });
  return base;
}

/// A board of [pools]: the fixture's own fields, its weight and counts made to agree.
Map<String, dynamic> boardOf(List<Map<String, dynamic>> pools) {
  final b = jsonDecode(jsonEncode(kBoard)) as Map<String, dynamic>;
  b['pools'] = pools;
  final total = pools.fold<int>(0, (t, p) => t + (p['weight'] as num).toInt());
  b['network_weight'] = total;
  b['declared_pools'] = pools.where((p) => p['declared'] == true).length;
  b['stakers'] = pools.length;
  return b;
}

String sig(String b) => '02${b * 32}';
Map<String, dynamic> policy(String mode, [int bp = 500]) => {'activation': 90000, 'mode': mode, 'commission_bp': bp};

/// The board's declared pool, as it stands with no change announced (the sample's has one).
Map<String, dynamic> settled(Map<String, Object?> changes) => poolLike({'policy_pending': <Object>[], ...changes});

List<String> offeredOf(Map<String, dynamic> board) => offeredPools(poolChoicesFrom(board),
        networkWeight: BigInt.parse('${board['network_weight']}'))
    .map((p) => p.signer.substring(2, 4))
    .toList();

core.StakeEntry stake(String id, String state, {int? maturesAtTime}) => core.StakeEntry(
      txid: id * 32,
      vout: 0,
      value: BigInt.from(4000000000000),
      lock: state == 'unbonding' || state == 'claimable' ? '' : 'time',
      state: state,
      height: 100,
      maturesAtTime: maturesAtTime == null ? null : BigInt.from(maturesAtTime),
    );

core.PoolThresholds thresholds() => core.PoolThresholds(
      createFee: BigInt.from(740),
      moveFee: BigInt.from(826),
      leaveFee: BigInt.from(470),
      floorLeaveFee: BigInt.from(24),
      leastRecord: BigInt.from(1826),
      joinRecord: BigInt.from(100000),
      joinPayment: BigInt.from(100740),
      joinCreateFee: BigInt.from(740),
      leastJoinCoin: BigInt.from(2566),
    );

/// A join's plan as the core gives it: from a coin at the staking address, or with a payment.
core.JoinPlan plan({int? coin, List<String>? paymentCoins, int paymentFee = 380, String? paymentRefused}) {
  final t = thresholds();
  return core.JoinPlan(
    coin: coin == null ? null : core.StakeCoin(txid: 'aa' * 32, vout: 0, value: BigInt.from(coin)),
    payment: coin == null ? t.joinPayment : BigInt.zero,
    paymentCoins: coin == null ? (paymentCoins ?? ['${'bb' * 32}:1']) : const [],
    paymentFee: coin == null && (paymentCoins == null || paymentCoins.isNotEmpty) ? BigInt.from(paymentFee) : BigInt.zero,
    paymentRefused: paymentRefused,
    familyCoins: const [],
    record: coin == null ? t.joinRecord : BigInt.from(coin) - t.createFee,
    createFee: t.createFee,
    rate: BigInt.from(100000000),
    thresholds: t,
  );
}

void main() {
  group("the pools the question offers, on the board's real answer", () {
    test("the board's own sample: its declared pool holds 62.5% of all stake, its other staker declared nothing", () {
      expect(poolChoicesFrom(kBoard).first.policyIsInForce, isTrue, reason: 'an object, with its mode');
      expect(offeredOf(kBoard), isEmpty);
      expect(noPoolOffered(poolChoicesFrom(kBoard)), StakeWords.idleNoPoolOffered,
          reason: 'pools are making blocks: never "no pool is making blocks"');
    });

    test('a third or more of all stake is never offered; less is', () {
      final b = boardOf([
        settled({'signer': sig('aa'), 'weight': 3000}),
        settled({'signer': sig('bb'), 'weight': 1000, 'policy_in_force': policy('split')}),
        poolLike({'signer': sig('cc'), 'weight': 5000}, self: true),
      ]);
      expect(offeredOf(b), ['bb'], reason: '3000 of 9000 is a third: left out');
    });

    test('a direct pool that would come first is left out; a lottery pool is offered (lead, 2026-12-02)', () {
      final b = boardOf([
        settled({'signer': sig('dd'), 'weight': 100, 'policy_in_force': policy('direct')}),
        settled({'signer': sig('ee'), 'weight': 300, 'policy_in_force': policy('lottery')}),
        settled({'signer': sig('ff'), 'weight': 400, 'policy_in_force': policy('split')}),
        poolLike({'signer': sig('11'), 'weight': 10000}, self: true),
      ]);
      expect(offeredOf(b), ['ee', 'ff']);
      final lottery = poolChoicesFrom(b)[1];
      expect(lottery.payoutWords, StakeWords.payLottery('a 5% commission'));
      expect(poolChoicesFrom(b)[2].payoutWords, StakeWords.paySplit('a 5% commission'));
    });

    test('announced only (no policy in force), unrated or not producing: not offered', () {
      final b = boardOf([
        settled({'signer': sig('aa'), 'weight': 100, 'policy_in_force': null}),
        settled({'signer': sig('bb'), 'weight': 100, 'reliability': null}),
        settled({'signer': sig('cc'), 'weight': 100, 'reliability': 0}),
        settled({'signer': sig('dd'), 'weight': 100, 'eligible': false}),
        poolLike({'signer': sig('ee'), 'weight': 1000}, self: true),
      ]);
      expect(offeredOf(b), isEmpty);
      expect(noPoolOffered(poolChoicesFrom(b)), StakeWords.idleNoPoolOffered);
    });

    test('producing their share first, then the smallest; at most three', () {
      final b = boardOf([
        settled({'signer': sig('aa'), 'weight': 900, 'reliability': 0.95}),
        settled({'signer': sig('bb'), 'weight': 100, 'reliability': 0.7}),
        settled({'signer': sig('cc'), 'weight': 500, 'reliability': 0.9}),
        settled({'signer': sig('dd'), 'weight': 50, 'reliability': 0.5}),
        poolLike({'signer': sig('ee'), 'weight': 10000}, self: true),
      ]);
      expect(offeredOf(b), ['cc', 'aa', 'dd']);
    });

    test('a pool that has announced a change to its terms is not offered, whatever the change (lead, 2026-12-02)', () {
      final b = boardOf([
        poolLike({'signer': sig('aa'), 'weight': 100}), // the sample's own pending change, smallest
        settled({'signer': sig('bb'), 'weight': 400}),
        poolLike({'signer': sig('11'), 'weight': 10000}, self: true),
      ]);
      expect((kBoard['pools'] as List).first['policy_pending'], isNotEmpty, reason: 'the sample carries one');
      expect(offeredOf(b), ['bb']);
    });

    test('a pool that keeps everything (100% commission) is not offered; each line states its commission', () {
      final b = boardOf([
        settled({'signer': sig('aa'), 'weight': 100, 'policy_in_force': policy('split', 10000)}),
        settled({'signer': sig('bb'), 'weight': 400, 'policy_in_force': policy('split', 9999)}),
        poolLike({'signer': sig('11'), 'weight': 10000}, self: true),
      ]);
      expect(offeredOf(b), ['bb']);
      final offered = offeredPools(poolChoicesFrom(b), networkWeight: BigInt.parse('${b['network_weight']}'));
      expect(offered.single.payoutWords, StakeWords.paySplit('a 99.99% commission'));
    });

    test('only when no pool at all is making blocks does it say so', () {
      final b = boardOf([
        poolLike({'signer': sig('aa'), 'weight': 100, 'reliability': 0}),
        poolLike({'signer': sig('bb'), 'weight': 100, 'reliability': 0}, self: true),
      ]);
      expect(noPoolOffered(poolChoicesFrom(b)), StakeWords.idleNoPool);
      expect(noPoolOffered(const []), StakeWords.idleNoPool);
    });
  });

  group('take back when it unlocks: a reminder, never a signature', () {
    final locked = stake('11', 'bonded');
    final ready = stake('22', 'unbondable');
    final returning = stake('33', 'claimable');

    // Every call to the step that signs, so a test can say none was made.
    final signed = <core.StakeEntry>[];
    final joinedAny = <String>[];
    IdleFlow flow(List<core.StakeEntry> stakes, IdleAnswers store, IdleAnswers reminders,
            {IdleChoice? Function()? answer, bool delegated = false, List<ReminderStep>? shown, bool unlocked = true}) =>
        IdleFlow(
          read: () async => IdleReading(
              stakes: stakes,
              delegated: delegated,
              pools: const [],
              networkWeight: BigInt.zero),
          store: store,
          canAsk: () => unlocked,
          ask: (idle, offered, r) async => answer?.call(),
          join: (p) async {
            joinedAny.add(p);
            return false;
          },
          takeBack: (s) async {
            signed.add(s);
            return false;
          },
          reminders: reminders,
          remind: (step) async {
            shown?.add(step);
            return false;
          },
        );

    setUp(() {
      IdleFlow.remindedThisRun.clear();
      signed.clear();
      joinedAny.clear();
    });

    test('choosing it sets the reminder for that one stake and signs nothing', () async {
      final store = MapIdleAnswers(), reminders = MapIdleAnswers();
      final shown = <ReminderStep>[];
      final o = await flow([locked], store, reminders, answer: () => IdleChoice.takeBackLater(locked), shown: shown).run();
      expect(o, IdleOutcome.remindLater);
      expect(reminders.read(), [stakeId(locked)]);
      expect(store.read(), [stakeId(locked)]);
      expect(shown, isEmpty);
      expect(signed, isEmpty, reason: 'no take-back step is started');
      expect(joinedAny, isEmpty);
    });

    test('once the lock has passed, its confirmation is shown once per opening', () async {
      final reminders = MapIdleAnswers()..v = [stakeId(ready)];
      final store = MapIdleAnswers()..v = [stakeId(ready)];
      final shown = <ReminderStep>[];
      expect(await flow([ready], store, reminders, shown: shown).run(), IdleOutcome.reminded);
      expect(shown.single.unbond, isTrue);
      expect(await flow([ready], store, reminders, shown: shown).run(), IdleOutcome.nothingIdle, reason: 'once');
      IdleFlow.remindedThisRun.clear(); // the next opening of the app
      expect(await flow([ready], store, reminders, shown: shown).run(), IdleOutcome.reminded);
    });

    test('the later step that returns the coins is reminded the same way', () async {
      final reminders = MapIdleAnswers()..v = [returning.txid];
      final shown = <ReminderStep>[];
      expect(await flow([returning], MapIdleAnswers(), reminders, shown: shown).run(), IdleOutcome.reminded);
      expect(shown.single.unbond, isFalse);
    });

    test('back in a pool before it unlocks: the reminder is dropped without a word', () async {
      final reminders = MapIdleAnswers()..v = [stakeId(ready)];
      final shown = <ReminderStep>[];
      expect(await flow([ready], MapIdleAnswers(), reminders, shown: shown, delegated: true).run(), IdleOutcome.nothingIdle);
      expect(reminders.read(), isEmpty);
      expect(shown, isEmpty);
    });

    test('never shown above the lock screen', () async {
      final reminders = MapIdleAnswers()..v = [stakeId(ready)];
      final shown = <ReminderStep>[];
      expect(await flow([ready], MapIdleAnswers(), reminders, shown: shown, unlocked: false).run(), IdleOutcome.notAsked);
      expect(shown, isEmpty);
    });

    test("an unbond sent from a reminder hands the flag to the unbonding coin; Keep staked drops it", () async {
      final r = MapIdleAnswers()..v = [stakeId(ready), 'x'];
      await followUnbond(r, ready, 'ab' * 32);
      expect(r.read(), ['x', 'ab' * 32]);
      await unflag(r, ['x']);
      expect(r.read(), ['ab' * 32]);
      expect(reminderLine(locked, [stakeId(locked)]), StakeWords.reminderSet);
      expect(reminderLine(ready, [stakeId(ready)]), StakeWords.reminderDue);
      expect(reminderLine(ready, const []), isNull);
    });
  });

  group('a choice made at start-up is never dropped silently', () {
    final ready = stake('22', 'unbondable');
    IdleFlow flow({bool delegated = false, bool fails = false, List<core.StakeEntry>? stakes}) => IdleFlow(
          read: () async {
            if (fails) throw IdleUnread('the pool board');
            return IdleReading(
                stakes: stakes ?? [ready],
                delegated: delegated,
                pools: const [],
                networkWeight: BigInt.zero);
          },
          store: MapIdleAnswers(),
          canAsk: () => true,
          ask: (a, b, c) async => null,
          join: (_) async => true,
          takeBack: (_) async => true,
        );

    test('each way it can fail is said in words', () async {
      final unread = await flow(fails: true).run(already: IdleChoice.join(sig('aa')));
      expect(choiceNotCarriedOut(unread), StakeWords.choiceUnread);
      final inPool = await flow(delegated: true).run(already: IdleChoice.join(sig('aa')));
      expect(choiceNotCarriedOut(inPool), StakeWords.choiceInPool);
      final gone = await flow(stakes: [stake('22', 'unbonding')]).run(already: IdleChoice.takeBack(ready));
      expect(choiceNotCarriedOut(gone), StakeWords.choiceStale);
      final locked = await flow(stakes: [stake('22', 'bonded')]).run(already: IdleChoice.takeBack(ready));
      expect(choiceNotCarriedOut(locked), StakeWords.choiceStale, reason: 'the fresh reading disagrees');
      expect(choiceNotCarriedOut(IdleOutcome.notAsked), StakeWords.choiceLocked);
      expect(choiceNotCarriedOut(IdleOutcome.joined), isNull);
      expect(choiceNotCarriedOut(IdleOutcome.notDone), isNull, reason: 'cancelled at its own confirmation');
    });
  });

  group('the live reading fails loudly', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      StakeHoldings.instance.debugSet([stake('11', 'bonded')]);
    });
    tearDown(StakeHoldings.instance.clear);

    const none = PoolState(PoolRow.notInPool);
    http.Client answering(int boardStatus) => MockClient((r) async {
          if (r.url.toString() == Backend.pools) return http.Response(jsonEncode(kBoard), boardStatus);
          return http.Response('100', 200);
        });

    test('a pool board answering 503 is an error, never an empty board', () async {
      await expectLater(
          readIdleLive('m', client: answering(503), refreshHoldings: () async {}, poolState: (_) async => none),
          throwsA(isA<IdleUnread>()));
    });

    test('a failed reading of the stakes is an error, never "no stakes"', () async {
      await expectLater(
          readIdleLive('m',
              client: answering(200),
              refreshHoldings: () async => StakeHoldings.instance.debugFail('the explorer answered 503'),
              poolState: (_) async => none),
          throwsA(isA<IdleUnread>()));
    });

    test('a membership lookup answering 503 is an error, never "in no pool"', () async {
      await expectLater(
          readIdleLive('m',
              client: answering(200),
              refreshHoldings: () async {},
              poolState: (_) async => const PoolState(PoolRow.couldNotRead)),
          throwsA(isA<IdleUnread>()));
    });

    test('leaving, a record waiting, or a live join family is not "in no pool": no question', () async {
      for (final row in PoolRow.values.where((r) => r != PoolRow.notInPool && r != PoolRow.couldNotRead)) {
        final r = await readIdleLive('m',
            client: answering(200),
            refreshHoldings: () async {},
            poolState: (_) async => PoolState(row, stepKind: 'leave'));
        expect(r.delegated, isTrue, reason: '$row');
      }
    });

    test('when every part answers, the reading carries the board and the stakes', () async {
      final r = await readIdleLive('m', client: answering(200), refreshHoldings: () async {}, poolState: (_) async => none);
      expect(r.stakes.length, 1);
      expect(r.pools.length, 2);
      expect(r.delegated, isFalse);
    });
  });

  group('the question is never asked above the lock screen, in both places', () {
    Future<bool Function()> guard(WidgetTester tester, {bool covered = false, bool active = true}) async {
      final key = GlobalKey<_ProbeState>();
      await tester.pumpWidget(MaterialApp(home: _Probe(key: key)));
      if (covered) {
        Navigator.of(key.currentContext!).push(MaterialPageRoute(builder: (_) => const Text('lock screen')));
        await tester.pumpAndSettle();
      }
      return idleCanAskIn(key.currentState!, active: () => active);
    }

    testWidgets('unlocked, in front: may ask', (tester) async {
      WalletRepository.instance.unlocked = true;
      expect((await guard(tester))(), isTrue);
    });
    testWidgets('locked: never', (tester) async {
      WalletRepository.instance.unlocked = false;
      expect((await guard(tester))(), isFalse);
      WalletRepository.instance.unlocked = true;
    });
    testWidgets('another route covering it: never', (tester) async {
      WalletRepository.instance.unlocked = true;
      expect((await guard(tester, covered: true))(), isFalse);
    });
    testWidgets('Balance not the tab shown: never', (tester) async {
      WalletRepository.instance.unlocked = true;
      expect((await guard(tester, active: false))(), isFalse);
    });
    // Each place's own flow, as it makes it: locked, covered or (Balance) not shown, it never asks.
    Future<void> checkGuard(WidgetTester tester, IdleFlow flow, BuildContext context) async {
      WalletRepository.instance.unlocked = false;
      expect(flow.canAsk(), isFalse, reason: 'locked');
      WalletRepository.instance.unlocked = true;
      expect(flow.canAsk(), isTrue, reason: 'unlocked, in front');
      Navigator.of(context).push(MaterialPageRoute(builder: (_) => const Text('lock screen')));
      await tester.pump(const Duration(seconds: 1));
      expect(flow.canAsk(), isFalse, reason: 'covered');
      Navigator.of(context).pop();
      await tester.pump(const Duration(seconds: 1));
      expect(flow.canAsk(), isTrue);
    }

    testWidgets('the Stake screen\'s own question asks only through the guard', (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({});
      final made = <IdleFlow>[];
      debugIdleFlowMade = made.add;
      addTearDown(() => debugIdleFlowMade = null);
      await tester.pumpWidget(const MaterialApp(home: StakeScreen()));
      await tester.pump(const Duration(seconds: 1));
      expect(made, isEmpty, reason: 'no wallet: nothing asked');
      final state = tester.state(find.byType(StakeScreen)) as dynamic;
      unawaited(state.debugAskIdle('words') as Future<void>);
      await tester.pump(const Duration(seconds: 1));
      expect(made, hasLength(1));
      await checkGuard(tester, made.single, tester.element(find.byType(StakeScreen)));
      await tester.pump(const Duration(seconds: 30));
    });

    testWidgets('Balance\'s own question asks only through the guard, and only while it is shown', (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({});
      StakeHoldings.instance.debugSet([stake('ee' * 32, 'bonded')]);
      addTearDown(StakeHoldings.instance.clear);
      final made = <IdleFlow>[];
      debugIdleFlowMade = made.add;
      addTearDown(() => debugIdleFlowMade = null);
      Widget tab(bool shown) => MaterialApp(home: Scaffold(body: BalanceTab(key: const ValueKey('b'), isActive: shown)));
      await tester.pumpWidget(tab(true));
      final state = tester.state(find.byType(BalanceTab)) as dynamic;
      unawaited(state.debugAskIdleAtStartup('words') as Future<void>);
      await tester.pump(const Duration(seconds: 1));
      expect(made, hasLength(1));
      await checkGuard(tester, made.single, tester.element(find.byType(BalanceTab)));
      await tester.pumpWidget(tab(false));
      expect(made.single.canAsk(), isFalse, reason: 'Balance not the tab shown');
      await tester.pump(const Duration(seconds: 30));
    });
  });

  group('a join\'s review: the same rows whichever coin funds it', () {
    test('from a payment: what is kept, the fees, that the stake stays', () {
      final rows = joinReviewRows(plan());
      expect(rows.map((r) => r.$1), [StakeWords.rowKept, StakeWords.rowFees, StakeWords.rowStake]);
      expect(rows.first.$2, StakeWords.joinKeeps('0.001'));
    });

    test('from a coin at the staking address: the kept row is still there, and one fee', () {
      final rows = joinReviewRows(plan(coin: 50000));
      expect(rows.map((r) => r.$1), [StakeWords.rowKept, StakeWords.rowFee, StakeWords.rowStake]);
      expect(rows.first.$2, StakeWords.joinKeeps('0.0004926'));
    });

    test('a pool that would hold a third or more says its size in the review', () {
      final large = PoolShare(after: BigInt.from(40), all: BigInt.from(100), min: BigInt.one);
      final rows = joinReviewRows(plan(), share: large);
      expect(rows.map((r) => r.$1), contains(StakeWords.rowPoolSize));
      expect(rows.firstWhere((r) => r.$1 == StakeWords.rowPoolSize).$2, StakeWords.poolLarge('40.0%'));
      final small = PoolShare(after: BigInt.from(30), all: BigInt.from(100), min: BigInt.one);
      expect(joinReviewRows(plan(), share: small).map((r) => r.$1), isNot(contains(StakeWords.rowPoolSize)));
    });

    test('a join from a coin moves nothing out of the Ark; a payment does unless the chain holds it', () {
      expect(joinMoveOutNeed(plain: true, plan: plan(coin: 50000), onChain: BigInt.zero), isNull);
      expect(joinMoveOutNeed(plain: true, plan: plan(), onChain: BigInt.zero), BigInt.from(100740) + BigInt.from(1000000));
      expect(joinMoveOutNeed(plain: true, plan: plan(), onChain: BigInt.from(2000000)), isNull);
      expect(joinMoveOutNeed(plain: true, plan: plan(), onChain: BigInt.from(1100739)), isNotNull);
    });
  });

  group('the question on a phone', () {
    Future<void> open(WidgetTester tester, {double textScale = 1}) async {
      tester.view.physicalSize = const Size(1080, 1920);
      tester.view.devicePixelRatio = 3; // 360 × 640 logical
      addTearDown(tester.view.reset);
      final offered = [
        for (final b in ['aa', 'bb', 'cc'])
          PoolChoice(
            signer: sig(b),
            weight: BigInt.from(100),
            reliability: 0.95,
            eligible: true,
            declared: true,
            delegators: 3,
            policyInForce: policy('split'),
          ),
      ];
      final reading = IdleReading(
          stakes: [stake('11', 'bonded'), stake('22', 'unbondable')],
          delegated: false,
          pools: offered,
          networkWeight: BigInt.from(1000));
      await tester.pumpWidget(MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(size: const Size(360, 640), textScaler: TextScaler.linear(textScale)),
          child: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => askAboutIdleStake(context, idle: reading.stakes, offered: offered, reading: reading),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
    }

    for (final scale in [1.0, 2.0]) {
      testWidgets('the three choices are in view without scrolling (text at ${scale}x)', (tester) async {
        await open(tester, textScale: scale);
        final screen = Offset.zero & const Size(360, 640);
        for (final k in ['idleJoin', 'idleTakeBack', 'idleNotNow']) {
          final r = tester.getRect(find.byKey(ValueKey(k)));
          expect(screen.contains(r.topLeft) && screen.contains(r.bottomRight - const Offset(0.01, 0.01)), isTrue,
              reason: '$k at $r');
        }
        final scroll = tester.widget<SingleChildScrollView>(find.byKey(const ValueKey('idleScroll')));
        expect(scroll, isNotNull);
        expect(tester.takeException(), isNull, reason: 'nothing overflows');
      });
    }

    testWidgets('the scrollbar thumb shows on the dark panel', (tester) async {
      await open(tester);
      final bar = find.byKey(const ValueKey('idleScrollbar'));
      expect(tester.widget<Scrollbar>(bar).thumbVisibility, isTrue);
      final theme = ScrollbarTheme.of(tester.element(bar));
      expect(theme.thumbColor?.resolve(const {}), AmbraColors.dim, reason: 'not the default dark thumb');
    });
  });

  group("a stake's line", () {
    final flagged = [stakeId(stake('22', 'unbondable')), stakeId(stake('11', 'bonded'))];
    test('due: only that its lock has passed and the person chose to take it back', () {
      expect(stakeLineText(stake('22', 'unbondable'), flagged, plain: true), StakeWords.reminderDue);
    });
    test('still locked: where it stands, then the reminder', () {
      final line = stakeLineText(stake('11', 'bonded'), flagged, plain: true);
      expect(line, endsWith(' · ${StakeWords.reminderSet}'));
    });
    test('no reminder: where it stands alone', () {
      expect(stakeLineText(stake('33', 'unbondable'), flagged, plain: true), isNot(contains(StakeWords.reminderDue)));
    });
  });
}

class _Probe extends StatefulWidget {
  const _Probe({super.key});
  @override
  State<_Probe> createState() => _ProbeState();
}

class _ProbeState extends State<_Probe> {
  @override
  Widget build(BuildContext context) => const Text('probe');
}
