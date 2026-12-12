import 'dart:async';

import 'package:ambra/src/data/stakes.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/screens/stake_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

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
