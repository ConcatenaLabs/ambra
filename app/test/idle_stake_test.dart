import 'package:ambra/src/data/config.dart';
import 'package:ambra/src/data/fee_asset_rule.dart';
import 'package:ambra/src/data/idle_stake.dart';
import 'package:ambra/src/data/stake_words.dart';
import 'package:ambra/src/data/stakes.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/screens/stake_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

core.StakeEntry stake(String id, String state, {int? maturesAtTime}) => core.StakeEntry(
      txid: id * 32,
      vout: 0,
      value: BigInt.from(4000000000000),
      lock: state == 'unbonding' || state == 'claimable' ? '' : 'time',
      state: state,
      height: 100,
      maturesAtTime: maturesAtTime == null ? null : BigInt.from(maturesAtTime),
    );

PoolChoice pool(String id, int weight, double? reliability, {bool eligible = true, bool declared = true}) =>
    PoolChoice(signer: id * 33, weight: BigInt.from(weight), reliability: reliability, eligible: eligible, declared: declared);

void main() {
  group('a stake in no pool', () {
    final bonded = stake('11', 'bonded');
    final ready = stake('22', 'unbondable');
    final leaving = stake('33', 'unbonding');
    final back = stake('44', 'claimable');
    final waiting = stake('55', 'pending');
    final all = [bonded, ready, leaving, back, waiting];

    test('is a bonded stake, locked or not, while the wallet is in no pool', () {
      expect(idleStakes(all, delegated: false, waitingJoin: BigInt.zero, answered: const []), [bonded, ready]);
    });

    test('is never asked about while the wallet is in a pool, or a join of it waits to finish', () {
      expect(idleStakes(all, delegated: true, waitingJoin: BigInt.zero, answered: const []), isEmpty);
      expect(idleStakes(all, delegated: false, waitingJoin: BigInt.from(100500), answered: const []), isEmpty);
    });

    test('is asked about once: an answer, Not now included, is kept', () async {
      final store = MapIdleAnswers();
      await markAnswered(store, [bonded]);
      expect(idleStakes(all, delegated: false, waitingJoin: BigInt.zero, answered: store.read()), [ready]);
      await markAnswered(store, [ready, bonded]);
      expect(store.read().toSet(), {stakeId(bonded), stakeId(ready)});
      expect(idleStakes(all, delegated: false, waitingJoin: BigInt.zero, answered: store.read()), isEmpty);
    });
  });

  test('the pools offered are the smallest producing their share first, then the smallest producing at all', () {
    final offered = smallestProducingFirst([
      pool('aa', 900, 0.95),
      pool('bb', 100, 0.92),
      pool('cc', 50, 0.7),
      pool('dd', 10, null), // not producing yet
      pool('ee', 5, 0.99, eligible: false), // too small to make blocks
      pool('ff', 1, 0.99, declared: false), // a staker, not a pool
      pool('00', 400, 0.9),
    ]);
    expect(offered.map((p) => p.signer.substring(0, 2)), ['bb', '00', 'aa', 'cc']);
  });

  test('the board is read into the pools the question weighs', () {
    final pools = poolChoicesFrom({
      'pools': [
        {'signer': 'ab' * 33, 'weight': '700', 'reliability': 0.93, 'eligible': true},
        {'signer': 'cd' * 33, 'weight': 5, 'declared': false},
        {'weight': 1},
      ],
    });
    expect(pools.length, 2);
    expect(pools[0].weight, BigInt.from(700));
    expect(pools[0].declared, isTrue);
    expect(pools[1].declared, isFalse);
    expect(pools[1].reliability, isNull);
  });

  test('a join waiting to finish counts in what is held at the staking key', () {
    StakeHoldings.instance.debugSet([stake('11', 'bonded')], waitingJoin: BigInt.from(100500));
    expect(StakeHoldings.instance.stakedAtoms, BigInt.from(4000000000000 + 100500));
    StakeHoldings.instance.clear();
  });

  test("a pool's own transactions pay in tSEQ at the node's rate, and refuse when it takes none", () {
    final fee = poolFeeFrom({'bitcoin': BigInt.from(17469477)});
    expect(fee.assetId, SeqAssets.policy);
    expect(fee.rate, BigInt.from(17469477));
    expect(() => poolFeeFrom({'USDX': BigInt.from(100000000)}), throwsA(isA<Exception>()));
  });

  Future<IdleAnswer?> ask(WidgetTester tester, List<core.StakeEntry> idle, PoolChoice? p, String tap) async {
    IdleAnswer? answer;
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () async => answer = await askAboutIdleStake(context, idle: idle, pool: p),
            child: const Text('open'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('idleQuestion')), findsOneWidget);
    expect(find.text(StakeWords.idleTitle), findsOneWidget);
    await tester.tap(find.byKey(ValueKey(tap)));
    await tester.pumpAndSettle();
    return answer;
  }

  testWidgets('the question offers the pool it was given to join', (tester) async {
    final locked = stake('11', 'bonded', maturesAtTime: 1798761600); // 1 Jan 2027
    expect(await ask(tester, [locked], pool('bb', 100, 0.95), 'idleJoin'), IdleAnswer.join);
    expect(find.byKey(const ValueKey('idleTakeBack')), findsNothing);
  });

  testWidgets('a locked stake cannot be taken back from the question; the question says until when', (tester) async {
    final locked = stake('11', 'bonded', maturesAtTime: 1798761600);
    IdleAnswer? answer;
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () async => answer = await askAboutIdleStake(context, idle: [locked], pool: null),
            child: const Text('open'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text(StakeWords.idleNoPool), findsOneWidget);
    expect(find.byKey(const ValueKey('idleJoin')), findsNothing);
    expect(find.byKey(const ValueKey('idleTakeBack')), findsNothing);
    expect(find.textContaining('Locked until about'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('idleNotNow')));
    await tester.pumpAndSettle();
    expect(answer, IdleAnswer.notNow);
  });

  testWidgets('a stake past its lock can be taken back from the question', (tester) async {
    expect(await ask(tester, [stake('22', 'unbondable')], pool('bb', 100, 0.95), 'idleTakeBack'), IdleAnswer.takeBack);
  });
}
