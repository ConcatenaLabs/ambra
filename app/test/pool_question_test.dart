// The question about a stake in no pool and the waiting coins of earlier joins, against the rules
// both Sequentia wallets share: the pools offered on the pool board's real answer shape
// (test/fixtures/pool-board-listpools.json, the web wallet's fixture, itself the pool board's own
// test sample), the take-back reminder, a choice made at start-up, the readings that must fail
// loudly, and what a join says it does with the coins earlier joins left.

import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/config.dart';
import 'package:ambra/src/data/idle_stake.dart';
import 'package:ambra/src/data/stake_words.dart';
import 'package:ambra/src/data/stakes.dart';
import 'package:ambra/src/data/wallet_repository.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/screens/stake_screen.dart';
import 'package:flutter/material.dart';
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

core.WaitingJoinCoin coin(String id, int v) => core.WaitingJoinCoin(txid: id * 32, vout: 0, value: BigInt.from(v));

core.PoolThresholds thresholds() => core.PoolThresholds(
      createFee: BigInt.from(738),
      moveFee: BigInt.from(826),
      leaveFee: BigInt.from(470),
      floorLeaveFee: BigInt.from(24),
      leastRecord: BigInt.from(1826),
      joinRecord: BigInt.from(100000),
      joinPayment: BigInt.from(100740),
      joinCreateFee: BigInt.from(740),
      leastJoinCoin: BigInt.from(2566),
    );

core.JoinPlan plan(List<core.WaitingJoinCoin> coins) {
  final t = thresholds();
  core.WaitingJoinCoin? uses;
  for (final c in coins) {
    if (c.value >= t.leastJoinCoin && (uses == null || c.value > uses.value)) uses = c;
  }
  return core.JoinPlan(
    coins: coins,
    uses: uses,
    record: uses == null ? t.joinRecord : uses.value - t.createFee,
    createFee: uses == null ? t.joinCreateFee : t.createFee,
    payment: uses == null ? t.joinPayment : BigInt.zero,
    thresholds: t,
  );
}

void main() {
  group("the pools the question offers, on the board's real answer", () {
    test("the board's own sample: its declared pool holds 62.5% of all stake, its other staker declared nothing", () {
      expect(poolChoicesFrom(kBoard).first.policyIsInForce, isTrue, reason: 'an object, with its mode');
      expect(offeredOf(kBoard), isEmpty);
      expect(noPoolOffered(poolChoicesFrom(kBoard)), StakeWords.idleNoPoolOffered,
          reason: 'pools are making blocks: never "no pool is making blocks" (RV156 M1)');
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

    IdleFlow flow(List<core.StakeEntry> stakes, IdleAnswers store, IdleAnswers reminders,
            {IdleChoice? Function()? answer, bool delegated = false, List<ReminderStep>? shown, bool unlocked = true}) =>
        IdleFlow(
          read: () async => IdleReading(
              stakes: stakes,
              delegated: delegated,
              waitingJoin: BigInt.zero,
              pools: const [],
              networkWeight: BigInt.zero),
          store: store,
          canAsk: () => unlocked,
          ask: (idle, offered, r) async => answer?.call(),
          join: (_) async => false,
          takeBack: (_) async => false,
          reminders: reminders,
          remind: (step) async {
            shown?.add(step);
            return false;
          },
        );

    setUp(IdleFlow.remindedThisRun.clear);

    test('choosing it sets the reminder for that one stake and signs nothing', () async {
      final store = MapIdleAnswers(), reminders = MapIdleAnswers();
      final shown = <ReminderStep>[];
      final o = await flow([locked], store, reminders, answer: () => IdleChoice.takeBackLater(locked), shown: shown).run();
      expect(o, IdleOutcome.remindLater);
      expect(reminders.read(), [stakeId(locked)]);
      expect(store.read(), [stakeId(locked)]);
      expect(shown, isEmpty);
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

  group('a choice made at start-up is never dropped silently (RV155 R4)', () {
    final ready = stake('22', 'unbondable');
    IdleFlow flow({bool delegated = false, bool fails = false, List<core.StakeEntry>? stakes}) => IdleFlow(
          read: () async {
            if (fails) throw IdleUnread('the pool board');
            return IdleReading(
                stakes: stakes ?? [ready],
                delegated: delegated,
                waitingJoin: BigInt.zero,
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

  group('the live reading fails loudly (RV155 R1)', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      StakeHoldings.instance.debugSet([stake('11', 'bonded')]);
    });
    tearDown(StakeHoldings.instance.clear);

    http.Client answering(int boardStatus) => MockClient((r) async {
          if (r.url.toString() == Backend.pools) return http.Response(jsonEncode(kBoard), boardStatus);
          return http.Response('100', 200);
        });

    test('a pool board answering 503 is an error, never an empty board', () async {
      await expectLater(
          readIdleLive('m', client: answering(503), refreshHoldings: () async {}, delegation: (_) async => null),
          throwsA(isA<IdleUnread>()));
    });

    test('a failed reading of the stakes is an error, never "no stakes"', () async {
      await expectLater(
          readIdleLive('m',
              client: answering(200),
              refreshHoldings: () async => StakeHoldings.instance.debugFail('the explorer answered 503'),
              delegation: (_) async => null),
          throwsA(isA<IdleUnread>()));
    });

    test('a membership lookup answering 503 is an error, never "in no pool"', () async {
      await expectLater(
          readIdleLive('m',
              client: answering(200),
              refreshHoldings: () async {},
              delegation: (_) async => throw Exception('could not read your pool membership (503)')),
          throwsException);
    });

    test('when every part answers, the reading carries the board and the stakes', () async {
      final r = await readIdleLive('m', client: answering(200), refreshHoldings: () async {}, delegation: (_) async => null);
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
    test('both places use the one guard', () {
      for (final f in ['lib/src/screens/stake_screen.dart', 'lib/src/screens/shell.dart']) {
        expect(File(f).readAsStringSync(), contains('canAsk: idleCanAskIn(this'), reason: f);
      }
    });
  });

  group('waiting coins, truthfully (KR218 F2, RV155 R3)', () {
    final least = BigInt.from(2566);
    test('the next join uses the largest coin that makes a membership; the others stay, counted', () {
      final w = splitWaiting([coin('aa', 2565), coin('bb', 100740), coin('cc', 5000)], least);
      expect(w.uses?.value, BigInt.from(100740));
      expect(w.tooSmall, BigInt.from(2565));
      expect(w.notUsed, BigInt.from(5000));
      final texts = waitingCoinTexts(w, total: BigInt.from(108305), inPool: false);
      expect(texts, [
        StakeWords.unfinishedJoin('0.0010074'),
        StakeWords.waitingTooSmall('0.00002565'),
        StakeWords.waitingNotUsed('0.00005'),
      ]);
    });

    test('a coin too small is never said to be used', () {
      final w = splitWaiting([coin('aa', 2565)], least);
      expect(w.uses, isNull);
      expect(waitingCoinTexts(w, total: BigInt.from(2565), inPool: false), [StakeWords.waitingTooSmall('0.00002565')]);
    });

    test('unsized (the rate could not be read): only that it is the wallet\'s', () {
      final w = splitWaiting([coin('aa', 100740)], null);
      expect(waitingCoinTexts(w, total: BigInt.from(100740), inPool: false), [StakeWords.waitingUnsized('0.0010074')]);
    });

    test('a join that cannot use a waiting coin says so, and the move out of the Ark is not skipped', () {
      final p = plan([coin('aa', 2565)]);
      expect(joinSkippedSmall(p), BigInt.from(2565));
      expect(joinMoveOutNeed(plain: true, plan: p, onChain: BigInt.zero), BigInt.from(100740) + BigInt.from(1000000));
    });

    test('a join that uses a waiting coin moves nothing out of the Ark and pays nothing', () {
      final p = plan([coin('aa', 2565), coin('bb', 100740)]);
      expect(joinMoveOutNeed(plain: true, plan: p, onChain: BigInt.zero), isNull);
      expect(joinSkippedSmall(p), BigInt.zero);
      expect(p.payment, BigInt.zero);
    });

    test('a join with enough on the chain moves nothing out', () {
      final p = plan(const []);
      expect(joinMoveOutNeed(plain: true, plan: p, onChain: BigInt.from(2000000)), isNull);
      expect(joinMoveOutNeed(plain: true, plan: p, onChain: BigInt.from(1100739)), isNotNull);
    });

    test('the question waits only for a coin a join will really use', () {
      StakeHoldings.instance.debugSet([stake('11', 'bonded')], coins: [coin('aa', 2565)], leastJoinCoin: least);
      expect(holdingsFrom(StakeHoldings.instance).waitingJoin, BigInt.zero, reason: 'too small: the question is asked');
      StakeHoldings.instance.debugSet([stake('11', 'bonded')], coins: [coin('aa', 100740)], leastJoinCoin: least);
      expect(holdingsFrom(StakeHoldings.instance).waitingJoin, BigInt.from(100740));
      expect(StakeHoldings.instance.stakedAtoms, BigInt.from(4000000000000 + 100740), reason: 'all counted');
      StakeHoldings.instance.clear();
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
          waitingJoin: BigInt.zero,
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
