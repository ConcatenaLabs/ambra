import 'package:ambra/src/data/config.dart';
import 'package:ambra/src/data/fee_asset_rule.dart';
import 'package:ambra/src/data/format.dart';
import 'package:ambra/src/data/idle_stake.dart';
import 'package:ambra/src/data/pool_refusal.dart';
import 'package:ambra/src/data/stake_words.dart';
import 'package:ambra/src/data/stakes.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/screens/stake_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

core.StakeEntry stake(String id, String state, {int? maturesAtTime, int? maturesAtHeight, String lock = 'time'}) =>
    core.StakeEntry(
      txid: id * 32,
      vout: 0,
      value: BigInt.from(4000000000000),
      lock: state == 'unbonding' || state == 'claimable' ? '' : lock,
      state: state,
      height: 100,
      maturesAtTime: maturesAtTime == null ? null : BigInt.from(maturesAtTime),
      maturesAtHeight: maturesAtHeight,
    );

PoolChoice pool(String id, int weight, double? reliability,
        {bool eligible = true, bool declared = true, String? mode = 'split'}) =>
    PoolChoice(
        signer: id * 33,
        weight: BigInt.from(weight),
        reliability: reliability,
        eligible: eligible,
        declared: declared,
        payout: 'pays every delegator its share (split), commission 5%',
        delegators: 3,
        policyInForce: mode == null ? null : {'activation': 90000, 'mode': mode, 'commission_bp': 500});

core.DelegationRecord record(String signer) =>
    core.DelegationRecord(txid: 'ee' * 32, vout: 0, value: BigInt.from(100000), signer: signer, confirmed: true);

/// A board of pools as `/pools` gives it.
Map<String, dynamic> board(List<PoolChoice> pools) => {
      'pools': [
        for (final p in pools)
          {
            'signer': p.signer,
            'weight': '${p.weight}',
            'reliability': p.reliability,
            'eligible': p.eligible,
            'declared': p.declared,
            'policy_in_force': ?p.policyInForce,
          },
      ],
      'network_weight': '100000',
      'block_seconds': 60,
    };

/// A flow over fakes, recording what it asked and did.
class Harness {
  Harness({
    this.stakes = const [],
    this.waitingJoin,
    this.boardFails = false,
    this.delegationFails = false,
    this.delegatedUnder,
    this.unlocked = true,
    this.answer,
    this.joinSent = true,
    this.takeBackSent = true,
    List<PoolChoice>? pools,
  }) : pools = pools ?? [pool('bb', 100, 0.95)];
  final List<core.StakeEntry> stakes;
  final BigInt? waitingJoin;
  final bool boardFails;
  final bool delegationFails;

  /// The signer a membership is found under, when probed for it.
  final String? delegatedUnder;
  final bool unlocked;
  final IdleChoice? Function(List<core.StakeEntry> idle, List<PoolChoice> offered)? answer;
  final bool joinSent;
  final bool takeBackSent;
  final List<PoolChoice> pools;
  final store = MapIdleAnswers();
  int asked = 0;
  List<String> probed = [];
  List<String> joined = [];
  List<core.StakeEntry> tookBack = [];

  IdleFlow flow() => IdleFlow(
        read: () => readIdle(
          board: () async {
            if (boardFails) throw IdleUnread('the pool board');
            return board(pools);
          },
          holdings: () async => (stakes: stakes, waitingJoin: waitingJoin ?? BigInt.zero),
          hints: () async => const <String>[],
          delegation: (probes) async {
            probed = probes;
            if (delegationFails) throw Exception('the explorer answered 503');
            final d = delegatedUnder;
            return d != null && probes.contains(d) ? record(d) : null;
          },
        ),
        store: store,
        canAsk: () => unlocked,
        ask: (idle, offered, r) async {
          asked++;
          return answer?.call(idle, offered);
        },
        join: (p) async {
          joined.add(p);
          return joinSent;
        },
        takeBack: (s) async {
          tookBack.add(s);
          return takeBackSent;
        },
      );
}

void main() {
  final bonded = stake('11', 'bonded');
  final ready = stake('22', 'unbondable');
  final ready2 = stake('33', 'unbondable');

  group('which stakes are in no pool', () {
    final leaving = stake('44', 'unbonding');
    final back = stake('55', 'claimable');
    final waiting = stake('66', 'pending');
    final all = [bonded, ready, leaving, back, waiting];

    test('a bonded stake, locked or not, while the wallet is in no pool', () {
      expect(idleStakes(all, delegated: false, waitingJoin: BigInt.zero, answered: const []), [bonded, ready]);
    });

    test('none while the wallet is in a pool, or a join of it waits to finish', () {
      expect(idleStakes(all, delegated: true, waitingJoin: BigInt.zero, answered: const []), isEmpty);
      expect(idleStakes(all, delegated: false, waitingJoin: BigInt.from(100500), answered: const []), isEmpty);
    });
  });

  group('the question is asked only from a full reading', () {
    test('a pool board that did not answer: nothing is asked or remembered', () async {
      final h = Harness(stakes: [bonded], boardFails: true, answer: (i, o) => const IdleChoice.notNow());
      expect(await h.flow().run(), IdleOutcome.unread);
      expect(h.asked, 0);
      expect(h.store.read(), isEmpty);
    });

    test('a membership lookup that failed is an error, never "in no pool"', () async {
      final h = Harness(stakes: [bonded], delegationFails: true, answer: (i, o) => const IdleChoice.notNow());
      expect(await h.flow().run(), IdleOutcome.unread);
      expect(h.asked, 0);
    });

    test("a membership moved by another device is found under the board's signers", () async {
      final p = pool('cc', 500, 0.97);
      final h = Harness(stakes: [bonded], pools: [p], delegatedUnder: p.signer);
      expect(await h.flow().run(), IdleOutcome.nothingIdle);
      expect(h.probed, contains(p.signer));
      expect(h.asked, 0);
    });

    test('locked, or another screen in front: not asked', () async {
      final h = Harness(stakes: [bonded], unlocked: false);
      expect(await h.flow().run(), IdleOutcome.notAsked);
      expect(h.asked, 0);
    });
  });

  group('what is remembered', () {
    test('dismissed (a tap outside, Back): nothing, so it may come back', () async {
      final h = Harness(stakes: [bonded]);
      expect(await h.flow().run(), IdleOutcome.dismissed);
      expect(h.store.read(), isEmpty);
    });

    test('Not now: every stake asked about', () async {
      final h = Harness(stakes: [bonded, ready], answer: (i, o) => const IdleChoice.notNow());
      expect(await h.flow().run(), IdleOutcome.putOff);
      expect(h.store.read().toSet(), {stakeId(bonded), stakeId(ready)});
      expect(await h.flow().run(), IdleOutcome.nothingIdle, reason: 'asked once');
    });

    test('a join that was not sent (cancelled at its confirmation, or refused): nothing', () async {
      final h = Harness(stakes: [bonded], joinSent: false, answer: (i, o) => IdleChoice.join(o.first.signer));
      expect(await h.flow().run(), IdleOutcome.notDone);
      expect(h.joined, [pool('bb', 100, 0.95).signer]);
      expect(h.store.read(), isEmpty);
    });

    test('a join that was sent: every stake asked about', () async {
      final h = Harness(stakes: [bonded, ready], answer: (i, o) => IdleChoice.join(o.first.signer));
      expect(await h.flow().run(), IdleOutcome.joined);
      expect(h.store.read().toSet(), {stakeId(bonded), stakeId(ready)});
    });

    test('a take-back handles one stake, the one named, and only it is remembered', () async {
      final h = Harness(stakes: [ready, ready2], answer: (i, o) => IdleChoice.takeBack(ready2));
      expect(await h.flow().run(), IdleOutcome.tookBack);
      expect(h.tookBack, [ready2]);
      expect(h.store.read(), [stakeId(ready2)]);
    });

    test('a take-back that was not sent, or of a locked stake: nothing', () async {
      final h = Harness(stakes: [ready], takeBackSent: false, answer: (i, o) => IdleChoice.takeBack(ready));
      expect(await h.flow().run(), IdleOutcome.notDone);
      expect(h.store.read(), isEmpty);
      final l = Harness(stakes: [bonded], answer: (i, o) => IdleChoice.takeBack(bonded));
      expect(await l.flow().run(), IdleOutcome.stale, reason: 'still locked by the fresh reading');
      expect(l.tookBack, isEmpty);
    });

    test('a choice made at start-up is carried out on the Stake screen without asking again', () async {
      final h = Harness(stakes: [bonded]);
      final p = pool('bb', 100, 0.95).signer;
      expect(await h.flow().run(already: IdleChoice.join(p)), IdleOutcome.joined);
      expect(h.asked, 0);
      expect(h.joined, [p]);
    });
  });

  test('the pools offered: policy in force, producing, those at 0.9 first, the smallest first, at most three', () {
    final offered = offeredPools(networkWeight: BigInt.from(100000), [
      pool('aa', 900, 0.95),
      pool('bb', 100, 0.92),
      pool('cc', 50, 0.7),
      pool('dd', 10, null), // not producing
      pool('ee', 5, 0.99, eligible: false), // too small to make blocks
      pool('ff', 1, 0.99, declared: false), // no payout policy in force
      pool('00', 400, 0.9),
      pool('11', 20, 0.5),
    ]);
    expect(offered.map((p) => p.signer.substring(0, 2)), ['bb', '00', 'aa']);
    expect(offeredPools([pool('cc', 50, 0.7), pool('11', 20, 0.5), pool('99', 1000, 0.95)]).map((p) => p.signer.substring(0, 2)),
        ['11', 'cc'],
        reason: 'only the lower tier, still the smallest first');
  });

  test('the board is read into the pools the question shows', () {
    final pools = poolChoicesFrom({
      'pools': [
        {'signer': 'ab' * 33, 'weight': '700', 'reliability': 0.93, 'eligible': true, 'payout': 'x', 'delegators': 4},
        {'signer': 'cd' * 33, 'weight': 5, 'declared': false},
        {'weight': 1},
      ],
    });
    expect(pools.length, 2);
    expect(pools[0].weight, BigInt.from(700));
    expect(pools[0].delegators, 4);
    expect(pools[1].declared, isFalse);
  });

  test('a join waiting to finish counts in what is held at the staking key', () {
    StakeHoldings.instance.debugSet([stake('11', 'bonded')], waitingJoin: BigInt.from(100500));
    expect(StakeHoldings.instance.stakedAtoms, BigInt.from(4000000000000 + 100500));
    StakeHoldings.instance.clear();
  });

  group('refusals are shown as written', () {
    test("a pool's own transactions pay in tSEQ at the node's rate, and refuse when it takes none", () {
      final fee = poolFeeFrom({'bitcoin': BigInt.from(17469477)});
      expect(fee.assetId, SeqAssets.policy);
      expect(fee.rate, BigInt.from(17469477));
      expect(() => poolFeeFrom({'USDX': BigInt.from(100000000)}), throwsA(isA<PoolRefusal>()));
    });

    test('never as a connection fault', () {
      expect(friendlyError(PoolRefusal(noPoolFeeMessage)), noPoolFeeMessage);
      const core1 = 'AnyhowException([refusal] Moving now would leave too little with this pool to pay for a move '
          'after it. Leave this pool, then join the other one.)';
      expect(friendlyError(core1), startsWith('Moving now would leave too little'));
      expect(friendlyError(core1), endsWith('then join the other one.'));
      expect(friendlyError('below the 1000 the network will relay'), isNot(contains("Couldn't reach")));
      expect(friendlyError('error sending request: dns error'), contains("Couldn't reach the network"));
    });
  });

  test('a locked stake says from when it can be taken back, from the chain', () {
    final t = stake('11', 'bonded', maturesAtTime: 1798761600);
    expect(takeBackFrom(t), DateTime.fromMillisecondsSinceEpoch(1798761600 * 1000));
    final h = stake('22', 'bonded', lock: 'height', maturesAtHeight: 1101);
    final now = DateTime.utc(2026, 12, 2);
    expect(takeBackFrom(h, tip: 1000, blockSeconds: 60, now: now), now.add(const Duration(minutes: 100)));
    expect(takeBackFrom(h), isNull, reason: 'no tip: not dated');
  });

  // The dialog itself.
  Future<IdleChoice?> ask(WidgetTester tester, List<core.StakeEntry> idle, List<PoolChoice> offered,
      Future<void> Function() act, {int? tip}) async {
    IdleChoice? answer;
    var done = false;
    final reading = IdleReading(
        stakes: idle, delegated: false, waitingJoin: BigInt.zero, pools: offered, networkWeight: BigInt.from(1000), tip: tip);
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () async {
              answer = await askAboutIdleStake(context, idle: idle, offered: offered, reading: reading);
              done = true;
            },
            child: const Text('open'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('idleQuestion')), findsOneWidget);
    await act();
    await tester.pumpAndSettle();
    expect(done, isTrue);
    return answer;
  }

  testWidgets('the question offers up to three pools to pick from, and joins the one picked', (tester) async {
    final offered = [pool('aa', 100, 0.95), pool('bb', 200, 0.95), pool('cc', 300, 0.91)];
    final a = await ask(tester, [bonded], offered, () async {
      expect(find.text(StakeWords.idleJoinIntro), findsOneWidget);
      expect(find.text(StakeWords.idleJoinPick), findsOneWidget, reason: 'nothing picked yet');
      for (final p in offered) {
        expect(find.byKey(ValueKey('idlePool-${p.signer.substring(0, 8)}')), findsOneWidget);
      }
      expect(find.textContaining('% of all stake'), findsNWidgets(3));
      expect(find.textContaining('Pays each member its share'), findsNWidgets(3));
      final pick = find.byKey(ValueKey('idlePool-${offered[1].signer.substring(0, 8)}'));
      await tester.ensureVisible(pick);
      await tester.tap(pick);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('idleJoinPick')), findsNothing, reason: 'the hint goes once a pool is picked');
      await tester.ensureVisible(find.byKey(const ValueKey('idleJoin')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('idleJoin')));
    });
    expect(a?.answer, IdleAnswer.join);
    expect(a?.pool, offered[1].signer);
  });

  testWidgets('a locked stake: its date, and a reminder for when it unlocks, never a signature', (tester) async {
    final locked = stake('11', 'bonded', maturesAtTime: 1798761600); // 1 Jan 2027
    final a = await ask(tester, [locked], const [], () async {
      expect(find.text(StakeWords.idleNoPool), findsOneWidget);
      expect(tester.widget<TextButton>(find.byKey(const ValueKey('idleJoin'))).onPressed, isNull, reason: 'no pool to join');
      expect(find.text(StakeWords.idleTakeBackLater(formatDay(DateTime.fromMillisecondsSinceEpoch(1798761600 * 1000)))),
          findsOneWidget);
      expect(find.text(StakeWords.idleTakeBackLaterButton), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('idleTakeBack')));
    });
    expect(a?.answer, IdleAnswer.takeBackLater);
    expect(a?.stake, locked);
  });

  testWidgets('taking back names one stake and its amount', (tester) async {
    final a = await ask(tester, [ready, ready2], [pool('bb', 100, 0.95)], () async {
      expect(find.text(StakeWords.idleTakeBack), findsOneWidget);
      expect(find.text(StakeWords.idleTakeBackWhich('40,000')), findsOneWidget);
      await tester.ensureVisible(find.byKey(const ValueKey('idleTakeBack')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('idleTakeBack')));
    });
    expect(a?.answer, IdleAnswer.takeBack);
    expect(a?.stake, ready);
  });

  testWidgets('a tap outside is no answer', (tester) async {
    final a = await ask(tester, [bonded], [pool('bb', 100, 0.95)], () async {
      await tester.tapAt(const Offset(5, 5));
    });
    expect(a, isNull);
  });
}
