import 'dart:async';
import 'dart:convert';

import 'package:ambra/src/data/default_words.dart';
import 'package:ambra/src/data/dev_mode.dart';
import 'package:ambra/src/data/leaf_service.dart';
import 'package:ambra/src/data/user_trade.dart';
import 'package:ambra/src/screens/user_composer.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'user_composer_test.dart' as fixture;

class _ReviewEngine extends UserTradeEngine {
  _ReviewEngine() : super(fixture.engine().d);
  int reviews = 0;
  @override
  Future<QuoteResult> quote({required String pay, required String receive, required BigInt amount}) async {
    reviews++;
    return QuoteResult.no('too-small');
  }
}

class _SlowPrefs extends InMemorySharedPreferencesStore {
  _SlowPrefs(super.data) : super.withData();
  final ready = Completer<void>();
  @override
  Future<Map<String, Object>> getAll() async {
    await ready.future;
    return super.getAll();
  }
}

Widget _screen(_ReviewEngine engine, {bool active = true, List<String>? assets}) => MaterialApp(
  home: IndexedStack(index: active ? 0 : 1, children: [
    Scaffold(body: UserComposer(
      engine: engine, isActive: active, waitForLiveWallet: true, draftKey: 'draft',
      assets: () => assets ?? [fixture.x, fixture.y],
      held: (_) => BigInt.from(3000000),
      ticker: (a) => a == fixture.x ? 'GOLD' : 'BTC',
      precision: (_) => 4,
      admittedReceives: (_) async => [fixture.y],
    )),
    const SizedBox.shrink(),
  ]),
);

Map<String, Object> _draft() => {'draft': jsonEncode({
  'pay': fixture.x, 'get': fixture.y, 'payChosen': true, 'getChosen': true,
  'amount': '50', 'reviewing': true,
})};

void main() {
  testWidgets('manual review stays enabled without a joined wallet', (tester) async {
    SharedPreferences.setMockInitialValues({});
    LeafService.instance.open = false;
    LeafService.instance.joined = false;
    final engine = _ReviewEngine();
    await tester.pumpWidget(_screen(engine));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('ucAmount')), '50');
    expect(tester.widget<FilledButton>(find.byKey(const ValueKey('ucReview'))).onPressed, isNotNull);
    await tester.tap(find.byKey(const ValueKey('ucReview')));
    await tester.pumpAndSettle();
    expect(engine.reviews, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  for (final edit in [false, true]) {
    testWidgets('slow draft read preserves fields and saving after cancellation: $edit', (tester) async {
      SharedPreferences.setMockInitialValues({});
      await DevMode.instance.loadFor('wallet A');
      final prefs = _SlowPrefs({'flutter.draft': _draft()['draft']!});
      SharedPreferences.resetStatic();
      SharedPreferencesStorePlatform.instance = prefs;
      final engine = _ReviewEngine();
      await tester.pumpWidget(_screen(engine));
      if (edit) await tester.enterText(find.byKey(const ValueKey('ucAmount')), '60');
      await tester.pumpWidget(_screen(engine, active: false));
      prefs.ready.complete();
      await tester.pumpAndSettle();
      await tester.pumpWidget(_screen(engine));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(find.byKey(const ValueKey('ucAmount'))).controller!.text, edit ? '60' : '50');
      expect(engine.reviews, 0);
      await tester.enterText(find.byKey(const ValueKey('ucAmount')), '70');
      await tester.pumpAndSettle();
      final saved = await SharedPreferences.getInstance();
      expect(jsonDecode(saved.getString('draft')!)['amount'], '70');
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
  testWidgets('cancel before assets arrive keeps 50 GOLD', (tester) async {
    SharedPreferences.setMockInitialValues(_draft());
    LeafService.instance.joined = true;
    LeafService.instance.open = false;
    final engine = _ReviewEngine();
    await tester.pumpWidget(_screen(engine, assets: [fixture.y]));
    await tester.pumpAndSettle();
    await tester.pumpWidget(_screen(engine, active: false, assets: [fixture.y]));
    await tester.pumpAndSettle();
    await tester.pumpWidget(_screen(engine));
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('ucPay-${fixture.x}')), findsOneWidget);
    expect(tester.widget<TextField>(find.byKey(const ValueKey('ucAmount'))).controller!.text, '50');
    expect(engine.reviews, 0);
    final prefs = await SharedPreferences.getInstance();
    expect(jsonDecode(prefs.getString('draft')!)['pay'], fixture.x);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  for (final action in ['open', 'edit', 'pair', 'dispose', 'switch', 'lock', 'hidden', 'inactive', 'initially inactive']) {
    testWidgets('kept review waits for live coins: $action', (tester) async {
      final leaves = LeafService.instance;
      leaves.open = false;
      leaves.joined = true;
      SharedPreferences.setMockInitialValues({
        'draft': jsonEncode({
          'pay': fixture.x,
          'get': fixture.y,
          'payChosen': true,
          'getChosen': true,
          'amount': '50',
          'reviewing': true,
        }),
      });
      await DevMode.instance.loadFor('wallet A');
      final coins = Completer<String>();
      LeafService.debugLibrary = (cmd, _) async => switch (cmd) {
        'coins' => coins.future,
        'balance' => '{"result":{}}',
        'participations' || 'channels' => '{"result":[]}',
        _ => '{"result":{}}',
      };
      LeafService.debugClose = () {};
      addTearDown(() async {
        leaves.open = false;
        await leaves.stop();
        LeafService.debugLibrary = null;
        LeafService.debugClose = null;
      });
      final engine = _ReviewEngine();
      Widget screen({bool visible = true}) => MaterialApp(
        home: IndexedStack(
          index: visible ? 0 : 1,
          children: [TickerMode(
          enabled: action == 'hidden' ? visible : true,
          child: Scaffold(
            body: UserComposer(
              engine: engine,
              isActive: visible,
              waitForLiveWallet: true,
              draftKey: 'draft',
              assets: () => [fixture.x, fixture.y],
              held: (_) => BigInt.from(3000000),
              ticker: (a) => a == fixture.x ? 'XT' : 'YT',
              precision: (_) => 4,
              admittedReceives: (_) async => [fixture.y],
            ),
          ),
        ), const SizedBox.shrink()],
        ),
      );
      await tester.pumpWidget(screen(visible: action != 'initially inactive'));
      await tester.pumpAndSettle();
      if (action != 'initially inactive') expect(find.text('Opening your wallet…'), findsOneWidget);
      for (final word in DefaultWords.forbidden) {
        expect('Opening your wallet…'.toLowerCase().contains(word.toLowerCase()), isFalse);
      }
      expect(engine.reviews, 0);
      leaves.open = true;
      final read = leaves.refresh();
      await tester.pump();
      expect(leaves.liveBalancesReady, isFalse);
      expect(engine.reviews, 0);
      if (action == 'edit') await tester.enterText(find.byKey(const ValueKey('ucAmount')), '60');
      if (action == 'pair') await tester.tap(find.byKey(const ValueKey('ucFlip')));
      if (action == 'dispose') await tester.pumpWidget(const SizedBox.shrink());
      if (action == 'switch') await DevMode.instance.loadFor('wallet B');
      if (action == 'lock') {
        leaves.open = false;
        await leaves.stop();
      }
      if (action == 'hidden' || action == 'inactive') await tester.pumpWidget(screen(visible: false));
      coins.complete('{"result":[]}');
      await tester.pumpAndSettle();
      await read;
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      expect(engine.reviews, action == 'open' ? 1 : 0);
      if (action == 'hidden' || action == 'inactive') {
        await tester.pumpWidget(screen());
        await tester.pumpAndSettle();
        expect(engine.reviews, 0);
      }
      if (action == 'switch') {
        final p = await SharedPreferences.getInstance();
        expect(jsonDecode(p.getString('draft')!)['amount'], '50');
      }
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
