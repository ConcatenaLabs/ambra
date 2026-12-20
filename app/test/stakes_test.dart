import 'dart:async';
import 'dart:convert';

import 'package:ambra/src/data/app_store.dart';
import 'package:ambra/src/data/config.dart';
import 'package:ambra/src/data/idle_stake.dart';
import 'package:ambra/src/data/leaf_service.dart';
import 'package:ambra/src/data/pool_state.dart';
import 'package:ambra/src/data/stake_words.dart';
import 'package:ambra/src/data/stakes.dart';
import 'package:ambra/src/data/wallet_cache.dart';
import 'package:ambra/src/data/wallet_repository.dart';
import 'package:ambra/src/data/wallet_switch.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/screens/stake_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

core.StakeEntry entry({
  String txid = '',
  String state = 'bonded',
  String lock = 'height',
  int? height = 100,
  int? maturesAtHeight,
  int? maturesAtTime,
  int? claimableAtAnchor,
  int? tipAnchor,
}) =>
    core.StakeEntry(
      txid: txid.isEmpty ? 'ab' * 32 : txid,
      vout: 0,
      value: BigInt.from(4000000000000),
      lock: lock,
      state: state,
      height: height,
      maturesAtHeight: maturesAtHeight,
      maturesAtTime: maturesAtTime == null ? null : BigInt.from(maturesAtTime),
      claimableAtAnchor: claimableAtAnchor,
      tipAnchor: tipAnchor,
    );

/// The words user mode never shows (W4.4's list).
const developerWords = [
  'leaf', 'leaves', 'round', 'plan', 'claim', 'distribution', 'expiry', 'operator',
  'forfeit', 'covenant', 'anchor', 'atoms', 'unroll', 'refresh', 'csv',
];

void main() {
  final now = DateTime.utc(2026, 10, 21, 12);

  test('the Sequence token at the staking key is every stake, every unbonding output and the record', () {
    expect(stakedTotal([BigInt.from(5), BigInt.from(7)], BigInt.from(3)), BigInt.from(15));
    expect(stakedTotal(const [], null), BigInt.zero);
  });

  test('each state reads in plain words, with no developer word', () {
    final lines = [
      stakeStatusText(entry(state: 'pending', height: null), now: now),
      stakeStatusText(entry(maturesAtHeight: 43300), tip: 200, now: now),
      stakeStatusText(entry(lock: 'time', maturesAtTime: DateTime.utc(2026, 11, 4, 12).millisecondsSinceEpoch ~/ 1000), now: now),
      stakeStatusText(entry(state: 'unbondable'), now: now),
      stakeStatusText(entry(state: 'unbonding', lock: '', claimableAtAnchor: 130000, tipAnchor: 128000), now: now),
      stakeStatusText(entry(state: 'unbonding', lock: '', height: null), now: now),
      stakeStatusText(entry(state: 'claimable', lock: ''), now: now),
    ];
    expect(lines, [
      'Waiting to confirm',
      'Locked until block 43300 (about 20 Nov 2026)',
      'Locked until about 4 Nov 2026',
      'Unlocked: you can unbond it',
      'Unbonding: can return to your wallet after Bitcoin block 130000 (about 4 Nov 2026)',
      'Unbonding, waiting to confirm',
      'Unbonded: ready to return to your wallet',
    ]);
    for (final l in lines) {
      for (final w in developerWords) {
        expect(RegExp('\\b$w', caseSensitive: false).hasMatch(l), isFalse, reason: '"$l" says "$w"');
      }
    }
  });

  testWidgets('the stake list offers Unbond once a lock has passed and Return once unbonding is over', (tester) async {
    StakeHoldings.instance.debugSet([
      entry(txid: '11' * 32, maturesAtHeight: 43300),
      entry(txid: '22' * 32, lock: 'time', state: 'unbondable'),
      entry(txid: '33' * 32, lock: '', state: 'claimable'),
    ]);
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: SingleChildScrollView(child: StakesSection(autoLoad: false)))));
    expect(find.text('Your stakes'), findsOneWidget);
    expect(find.text('Unbond'), findsOneWidget);
    expect(find.text('Return to wallet'), findsOneWidget);
    expect(find.textContaining('Locked until block 43300'), findsOneWidget);
    expect(find.text('Unlocked: you can unbond it'), findsOneWidget);
    expect(find.text('Unbonded: ready to return to your wallet'), findsOneWidget);
    expect(find.byWidgetPredicate((w) => w is Text && (w.data ?? '').startsWith('40') && (w.data ?? '').endsWith(' tSEQ')),
        findsNWidgets(3));
    StakeHoldings.instance.clear();
  });

  testWidgets('a second tap while the rates load starts nothing: one review, not two', (tester) async {
    StakeHoldings.instance.debugSet([entry(txid: '22' * 32, lock: 'time', state: 'unbondable')]);
    final reviews = <String>[];
    final held = Completer<core.FeeAsset?>();
    var made = 0;
    debugStakeStepPort = (screen) {
      made++;
      return _HeldRates(screen, held, reviews);
    };
    addTearDown(() => debugStakeStepPort = null);
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: SingleChildScrollView(child: StakesSection(autoLoad: false)))));
    final button = find.byKey(ValueKey('stakeStep-${'22' * 4}'));
    await tester.tap(button);
    await tester.pump();
    await tester.tap(button, warnIfMissed: false);
    await tester.pump();
    held.complete(core.FeeAsset(assetId: 'aa' * 32, rate: BigInt.from(1000)));
    await tester.pumpAndSettle();
    expect(made, 1);
    expect(reviews, ['unbond']);
    StakeHoldings.instance.clear();
  });

  testWidgets('a take back whose build fails leaves every stake button working: pressed again, it asks again',
      (tester) async {
    StakeHoldings.instance.debugSet([
      entry(txid: '22' * 32, lock: 'time', state: 'unbondable'),
      entry(txid: '33' * 32, lock: '', state: 'claimable'),
    ]);
    final reviews = <String>[];
    debugStakeStepPort = (screen) => _FailingBuild(screen, reviews);
    addTearDown(() => debugStakeStepPort = null);
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: SingleChildScrollView(child: StakesSection(autoLoad: false)))));
    await tester.tap(find.text('Unbond'));
    await tester.pumpAndSettle();
    expect(reviews, ['unbond']);
    // The build failed: both buttons can be pressed again.
    await tester.tap(find.text('Unbond'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Return to wallet'));
    await tester.pumpAndSettle();
    expect(reviews, ['unbond', 'unbond', 'return']);
    StakeHoldings.instance.clear();
  });

  group('StakeHoldings wallet-switch race protection', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      StakeHoldings.clock = DateTime.now;
      StakeHoldings.debugListStakes = null;
      StakeHoldings.debugFindDelegation = null;
      StakeHoldings.instance.clear();
    });

    tearDown(() {
      StakeHoldings.clock = DateTime.now;
      StakeHoldings.debugListStakes = null;
      StakeHoldings.debugFindDelegation = null;
      StakeHoldings.instance.clear();
    });

    test('in-flight refresh for wallet A finishing after clear() does not populate wallet B or suppress wallet B refresh', () async {
      final h = StakeHoldings.instance;
      final t0 = DateTime.utc(2026, 12, 16, 12, 0);
      StakeHoldings.clock = () => t0;

      final walletAList = Completer<List<core.StakeEntry>>();
      final walletBList = Completer<List<core.StakeEntry>>();
      final calls = <String>[];

      StakeHoldings.debugListStakes = (mnemonic) {
        calls.add(mnemonic);
        if (mnemonic == 'phrase-a') return walletAList.future;
        return walletBList.future;
      };
      StakeHoldings.debugFindDelegation = (mnemonic) async => core.DelegationRecord(
            txid: (mnemonic == 'phrase-a' ? 'aa' : 'bb') * 32,
            vout: 0,
            value: BigInt.from(mnemonic == 'phrase-a' ? 100000 : 250000),
            signer: '02${'11' * 32}',
            confirmed: true,
          );

      // Start wallet A refresh, then switch wallets (clear()) mid-flight.
      final refreshA = h.refresh('phrase-a');
      expect(calls, ['phrase-a']);

      h.clear();

      var notificationsAfterClear = 0;
      void listener() => notificationsAfterClear++;
      h.addListener(listener);
      addTearDown(() => h.removeListener(listener));

      // Wallet A's stale refresh finishes AFTER clear().
      walletAList.complete([entry(txid: 'aa' * 32)]);
      await refreshA;

      expect(h.stakes, isEmpty, reason: 'stale wallet A stakes must not populate after clear()');
      expect(h.delegation, isNull, reason: 'stale wallet A delegation must not populate after clear()');
      expect(h.readAt, isNull, reason: 'stale wallet A readAt must not suppress wallet B inside minInterval');
      expect(h.stakedAtoms, BigInt.zero);
      expect(notificationsAfterClear, 0, reason: 'stale completion must not notify listeners');

      // Wallet B's non-forced refresh inside minInterval MUST run and populate wallet B's holdings.
      StakeHoldings.clock = () => t0.add(const Duration(seconds: 5));
      final refreshB = h.refresh('phrase-b');
      expect(calls, ['phrase-a', 'phrase-b'], reason: 'wallet B refresh must not be suppressed by minInterval');
      walletBList.complete([entry(txid: 'bb' * 32)]);
      await refreshB;

      expect(h.stakes.map((s) => s.txid), ['bb' * 32]);
      expect(h.delegation?.txid, 'bb' * 32);
      expect(h.delegation?.value, BigInt.from(250000));
      expect(h.readAt, t0.add(const Duration(seconds: 5)));
      expect(notificationsAfterClear, 1);

      // Concurrent race: wallet A2 starts, clear() runs, wallet B2 starts while A2 is still in flight,
      // then A2 finishes/fails — A2 must NOT clobber B2's in-flight future or error/holdings.
      final a2 = Completer<List<core.StakeEntry>>();
      final b2 = Completer<List<core.StakeEntry>>();
      StakeHoldings.debugListStakes = (mnemonic) {
        calls.add(mnemonic);
        return mnemonic == 'phrase-a2' ? a2.future : b2.future;
      };
      h.clear();
      final fA2 = h.refresh('phrase-a2');
      h.clear();
      final fB2 = h.refresh('phrase-b2');
      a2.completeError(StateError('explorer 503'));
      await fA2;
      expect(h.error, isNull, reason: 'stale error from wallet A2 must not overwrite wallet B2');
      // Calling refresh again while B2 is still in flight must reuse B2's in-flight future (not clobbered by A2).
      final fB2Dup = h.refresh('phrase-b2');
      expect(identical(fB2, fB2Dup), isTrue, reason: 'stale A2 completion must not clear B2 _inFlight');
      b2.complete([entry(txid: 'cc' * 32)]);
      await fB2;
      expect(h.stakes.map((s) => s.txid), ['cc' * 32]);
    });

    test('forgetOpenWallet() clears StakeHoldings and resets idleAsked cleanly', () async {
      final h = StakeHoldings.instance;
      h.debugSet(
        [entry(txid: 'dd' * 32)],
        delegation: core.DelegationRecord(
          txid: 'ee' * 32,
          vout: 0,
          value: BigInt.from(100000),
          signer: '02${'22' * 32}',
          confirmed: true,
        ),
      );
      h.idleAsked = true;
      final genBefore = h.generation;
      expect(h.stakes, isNotEmpty);
      expect(h.delegation, isNotNull);
      expect(h.readAt, isNotNull);
      expect(h.idleAsked, isTrue);

      await forgetOpenWallet();

      expect(h.stakes, isEmpty);
      expect(h.delegation, isNull);
      expect(h.delegationAt, isNull);
      expect(h.readAt, isNull);
      expect(h.error, isNull);
      expect(h.stakedAtoms, BigInt.zero);
      expect(h.idleAsked, isFalse);
      expect(h.generation, greaterThan(genBefore));
    });

    test('expectedGen mismatch on refresh and setDelegation returns without reading, mutating, or notifying', () async {
      final h = StakeHoldings.instance;
      final t0 = DateTime.utc(2026, 12, 16, 14, 0);
      StakeHoldings.clock = () => t0;

      final listCalls = <String>[];
      final delegCalls = <String>[];
      StakeHoldings.debugListStakes = (mnemonic) async {
        listCalls.add(mnemonic);
        return [entry(txid: '11' * 32)];
      };
      StakeHoldings.debugFindDelegation = (mnemonic) async {
        delegCalls.add(mnemonic);
        return core.DelegationRecord(
          txid: '22' * 32,
          vout: 0,
          value: BigInt.from(100000),
          signer: '02${'33' * 32}',
          confirmed: true,
        );
      };

      final staleGen = h.generation;
      h.clear();

      var notifications = 0;
      void listener() => notifications++;
      h.addListener(listener);
      addTearDown(() => h.removeListener(listener));

      await h.refresh('phrase-a', force: true, expectedGen: staleGen);
      expect(listCalls, isEmpty, reason: 'stale expectedGen must not start listStakes');
      expect(delegCalls, isEmpty, reason: 'stale expectedGen must not start findDelegation');
      expect(h.stakes, isEmpty);
      expect(h.delegation, isNull);
      expect(h.delegationAt, isNull);
      expect(h.readAt, isNull);
      expect(h.error, isNull);
      expect(notifications, 0);

      final staleRecord = core.DelegationRecord(
        txid: '44' * 32,
        vout: 0,
        value: BigInt.from(200000),
        signer: '02${'55' * 32}',
        confirmed: true,
      );
      h.setDelegation(staleRecord, expectedGen: staleGen);
      expect(h.delegation, isNull);
      expect(h.delegationAt, isNull);
      expect(notifications, 0);

      // Matching expectedGen proceeds normally for both refresh and setDelegation.
      final currentGen = h.generation;
      await h.refresh('phrase-b', force: true, readDelegation: false, expectedGen: currentGen);
      expect(listCalls, ['phrase-b']);
      expect(h.stakes.map((s) => s.txid), ['11' * 32]);
      expect(h.readAt, t0);
      expect(notifications, 1);

      h.setDelegation(staleRecord, expectedGen: currentGen);
      expect(h.delegation?.txid, '44' * 32);
      expect(h.delegationAt, t0);
      expect(notifications, 2);
    });

    testWidgets('StakesSection._load drops stale wallet refresh when clear() runs mid-load', (tester) async {
      final h = StakeHoldings.instance;
      final savedStore = AppStore.instance;
      final phraseGate = Completer<String?>();
      AppStore.instance = _DelayedReadStore({'ambra.mnemonic': phraseGate.future});
      addTearDown(() => AppStore.instance = savedStore);

      final listCalls = <String>[];
      StakeHoldings.debugListStakes = (mnemonic) async {
        listCalls.add(mnemonic);
        return [entry(txid: 'aa' * 32)];
      };

      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: SingleChildScrollView(child: StakesSection(autoLoad: true)))),
      );
      await tester.pump();

      // Wallet switches while _load() is still awaiting readMnemonic().
      h.clear();
      phraseGate.complete('phrase-a');
      await tester.pumpAndSettle();

      expect(listCalls, isEmpty, reason: 'stale StakesSection._load must not refresh for the replaced wallet');
      expect(h.stakes, isEmpty);
      expect(h.readAt, isNull);
      expect(find.text(StakeWords.looking), findsOneWidget,
          reason: 'stale StakesSection._load must not clear _loading after generation changed');
    });

    test('readIdleLive with stale expectedGen after clear() does not refresh into new generation or suppress new wallet refresh',
        () async {
      final h = StakeHoldings.instance;
      final t0 = DateTime.utc(2026, 12, 16, 15, 0);
      StakeHoldings.clock = () => t0;

      final listCalls = <String>[];
      StakeHoldings.debugListStakes = (mnemonic) async {
        listCalls.add(mnemonic);
        return [entry(txid: (mnemonic == 'phrase-a' ? 'aa' : 'bb') * 32)];
      };
      StakeHoldings.debugFindDelegation = (mnemonic) async => null;

      final boardBody = jsonEncode({
        'pools': const [],
        'network_weight': '100000000000000',
        'min_stake': '4000000000000',
        'block_seconds': 60,
      });

      // Case 1: readIdleLive called after clear() with oldGen must bail without reading or mutating StakeHoldings.
      final oldGen = h.generation;
      h.clear();

      var notifications = 0;
      void listener() => notifications++;
      h.addListener(listener);
      addTearDown(() => h.removeListener(listener));

      var boardCalls = 0;
      final immediateClient = MockClient((r) async {
        boardCalls++;
        if (r.url.toString() == Backend.pools) return http.Response(boardBody, 200);
        return http.Response('100', 200);
      });

      await expectLater(
        readIdleLive(
          'phrase-a',
          expectedGen: oldGen,
          client: immediateClient,
          poolState: (_) async => const PoolState(PoolRow.notInPool),
        ),
        throwsA(isA<IdleUnread>()),
      );

      expect(boardCalls, 0, reason: 'stale expectedGen must bail before fetching the pool board');
      expect(listCalls, isEmpty, reason: 'stale expectedGen must not refresh into the new generation');
      expect(h.stakes, isEmpty);
      expect(h.readAt, isNull);
      expect(notifications, 0);

      // Case 2: clear() runs mid-flight while readIdleLive is awaiting the pool board HTTP response.
      final midGen = h.generation;
      final boardStarted = Completer<void>();
      final boardGate = Completer<http.Response>();
      final delayedClient = MockClient((r) {
        if (r.url.toString() == Backend.pools) {
          boardStarted.complete();
          return boardGate.future;
        }
        return Future.value(http.Response('100', 200));
      });

      final inFlight = readIdleLive(
        'phrase-a',
        expectedGen: midGen,
        client: delayedClient,
        poolState: (_) async => const PoolState(PoolRow.notInPool),
      );
      await boardStarted.future;
      h.clear();
      notifications = 0;
      boardGate.complete(http.Response(boardBody, 200));
      await expectLater(inFlight, throwsA(isA<IdleUnread>()));

      expect(listCalls, isEmpty, reason: 'mid-flight wallet switch must prevent stale refresh');
      expect(h.stakes, isEmpty);
      expect(h.readAt, isNull);
      expect(notifications, 0);

      // The new wallet's non-forced refresh inside minInterval must still run and populate holdings.
      StakeHoldings.clock = () => t0.add(const Duration(seconds: 5));
      await h.refresh('phrase-b');
      expect(listCalls, ['phrase-b'], reason: 'new wallet non-forced refresh must not be suppressed');
      expect(h.stakes.map((s) => s.txid), ['bb' * 32]);
      expect(h.readAt, t0.add(const Duration(seconds: 5)));
      expect(notifications, 1);
    });

    testWidgets('idleCanAskIn returns false once clear() advances generation', (tester) async {
      final h = StakeHoldings.instance;
      final prevUnlocked = WalletRepository.instance.unlocked;
      WalletRepository.instance.unlocked = true;
      addTearDown(() => WalletRepository.instance.unlocked = prevUnlocked);

      final key = GlobalKey();
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: _GenProbe(key: key))));
      final gen = h.generation;
      final canAsk = idleCanAskIn(key.currentState!, expectedGen: gen);
      expect(canAsk(), isTrue);

      h.clear();
      expect(canAsk(), isFalse, reason: 'wallet switch must immediately prevent idle prompts for the old generation');
    });

    test('forgetOpenWallet() still clears StakeHoldings and WalletCache when LeafService.forget() throws', () async {
      final h = StakeHoldings.instance;
      h.debugSet(
        [entry(txid: 'dd' * 32)],
        delegation: core.DelegationRecord(
          txid: 'ee' * 32,
          vout: 0,
          value: BigInt.from(100000),
          signer: '02${'22' * 32}',
          confirmed: true,
        ),
      );
      h.idleAsked = true;
      await WalletCache.saveBtc('77777');
      final genBefore = h.generation;

      // With open == true in a host test without FFI init, LeafService.forget() -> leavesClose() throws.
      LeafService.instance.open = true;
      addTearDown(() => LeafService.instance.open = false);

      try {
        await forgetOpenWallet();
      } catch (_) {}

      expect(h.stakes, isEmpty, reason: 'StakeHoldings must clear even when LeafService.forget() throws');
      expect(h.delegation, isNull);
      expect(h.delegationAt, isNull);
      expect(h.readAt, isNull);
      expect(h.idleAsked, isFalse);
      expect(h.generation, greaterThan(genBefore));
      expect(await WalletCache.loadBtc(), isNull, reason: 'WalletCache must still clear after an earlier step throws');
    });
  });
}

class _GenProbe extends StatefulWidget {
  const _GenProbe({super.key});
  @override
  State<_GenProbe> createState() => _GenProbeState();
}

class _GenProbeState extends State<_GenProbe> {
  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

class _DelayedReadStore implements AppStore {
  _DelayedReadStore(this._reads);
  final Map<String, Future<String?>> _reads;
  @override
  Future<String?> read(String name) => _reads[name] ?? Future.value(null);
  @override
  Future<void> write(String name, String value) async {}
  @override
  Future<void> delete(String name) async {}
  @override
  Future<void> setAside(String name) async {}
}

/// The screen's port for a stake's step whose rates are held until the test lets them go: what it
/// marks busy goes to the screen.
class _HeldRates implements StakeStepPort {
  _HeldRates(this.screen, this.rates_, this.reviews);
  final StakeStepPort screen;
  final Completer<core.FeeAsset?> rates_;
  final List<String> reviews;
  @override
  Future<core.FeeAsset?> rates() => rates_.future;
  @override
  Future<bool> review({required bool unbond}) async {
    reviews.add(unbond ? 'unbond' : 'return');
    return false;
  }

  @override
  Future<bool> authenticate() async => true;
  @override
  Future<String> build(core.FeeAsset fee, {required bool unbond}) async => throw StateError('not built');
  @override
  Future<String> broadcast(String raw) async => throw StateError('never sent');
  @override
  Future<void> after(String txid, {required bool unbond}) async {}
  @override
  void say(String words) {}
  @override
  void busy(bool on) => screen.busy(on);
}

/// The screen's port for a stake's step, whose build fails: what it marks busy goes to the screen.
class _FailingBuild implements StakeStepPort {
  _FailingBuild(this.screen, this.reviews);
  final StakeStepPort screen;
  final List<String> reviews;
  @override
  Future<core.FeeAsset?> rates() async => core.FeeAsset(assetId: 'aa' * 32, rate: BigInt.from(1000));
  @override
  Future<bool> review({required bool unbond}) async {
    reviews.add(unbond ? 'unbond' : 'return');
    return true;
  }

  @override
  Future<bool> authenticate() async => true;
  @override
  Future<String> build(core.FeeAsset fee, {required bool unbond}) async => throw StateError('the explorer did not answer');
  @override
  Future<String> broadcast(String raw) async => throw StateError('never sent');
  @override
  Future<void> after(String txid, {required bool unbond}) async {}
  @override
  void say(String words) {}
  @override
  void busy(bool on) => screen.busy(on);
}
