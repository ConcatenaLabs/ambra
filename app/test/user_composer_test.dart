// Default mode's Swap tab (screens/user_composer.dart) drawn with a stand-in maker and relay:
// both pickers open the searchable chooser, You pay and You receive are tethered both ways, Max
// fills what is held, and the pair's market shows last, under the button and the trades, as in the
// web wallet's user-composer.js.
import 'dart:async';

import 'package:ambra/src/data/user_trade.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:ambra/src/screens/user_composer.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

final x = 'aa' * 32, y = 'bb' * 32, z = 'cc' * 32;

UserTradeEngine engine({void Function()? onBtcStatus, String? btcStatus, bool soon = false, bool empty = false, String coin = 'live', int? held, String? paying, int? Function()? anchorDepth}) =>
    UserTradeEngine(UserTradeDeps(
      held: held == null ? null : (_) async => BigInt.from(held),
      anchorDepth: anchorDepth,
      btcStatus: () { onBtcStatus?.call(); return btcStatus; },
      run: (cmd, _) async => cmd == 'coins'
          ? [
              {'leaf_id': 'c1', 'asset': x, 'value': '3000000', 'state': coin}
            ]
          : {'plans': []},
      fetchJson: (u, {post}) async => {
            'after_next_round': soon ? [{'give_asset': y, 'want_asset': x}] : [],
            'quotes': [
              if (!empty)
              {'give_asset': y, 'want_asset': x, 'rate_num': '4', 'rate_den': '3', 'max_give': '1000000', 'min_give': '10000'}
            ]
          },
      makers: () => ['http://m'],
      relayBook: (_, _) async => [],
      admitted: () async => (
            pairs: {
              'chains': {
                'g': {
                  'pairs': [
                    {'pay': paying ?? x, 'receive': y, 'sources': ['leaf-maker']}
                  ]
                }
              }
            },
            genesis: 'g'
          ),
      read: () async => null,
      write: (_) async {},
    ));

Future<Map?> relay(String path) async {
  if (path.contains('/trades')) {
    return {
      'trades': [
        {'ts': DateTime.now().millisecondsSinceEpoch ~/ 1000 - 120, 'price': 1.3333, 'size': 300000, 'side': 'buy'}
      ]
    };
  }
  if (path.contains('/ticker')) return {'last': 1};
  return null;
}

void main() {
  for (final reason in ['btc-opening', 'btc-unavailable', 'btc-channel', 'btc-moving']) {
    testWidgets('BTC refusal is displayed: $reason', (tester) async {
      var statusReads = 0;
      SharedPreferences.setMockInitialValues({});
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: UserComposer(
        engine: engine(paying: kUserBtc, btcStatus: reason, onBtcStatus: () { statusReads++; }),
        assets: () => [kUserBtc, y], known: () => [kUserBtc, y],
        held: (_) => BigInt.from(3000000),
        ticker: (a) => a == kUserBtc ? 'BTC' : 'YT',
        precision: (_) => 4, admittedReceives: (_) async => [y],
        relay: () => 'http://relay', marketGet: relay,
      ))));
      await tester.pumpAndSettle();
      for (final (side, ticker) in [('ucPay', 'BTC'), ('ucGet', 'YT')]) {
        await tester.tap(find.byKey(ValueKey(side)));
        await tester.pumpAndSettle();
        await tester.tap(find.text(ticker).last);
        await tester.pumpAndSettle();
      }
      await tester.enterText(find.byKey(const ValueKey('ucAmount')), '1');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ucReview')));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('You have no BTC to trade.'), findsNothing);
      final expected = switch (reason) {
        'btc-channel' => UserWords.btcChannel,
        'btc-opening' => UserWords.btcOpening,
        'btc-unavailable' => UserWords.btcUnavailable,
        _ => UserWords.btcMoving(2),
      };
      expect(find.text(expected), findsOneWidget);
      if (reason == 'btc-opening') {
        final before = statusReads;
        await tester.pump(const Duration(seconds: 30));
        await tester.pump(const Duration(seconds: 1));
        expect(statusReads, greaterThan(before));
      }
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
  for (final empty in [false, true]) {
    testWidgets('renders soon availability, empty: $empty', (tester) async {
      SharedPreferences.setMockInitialValues({});
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: UserComposer(
        engine: engine(soon: true, empty: empty),
        assets: () => [x, y],
        known: () => [x, y],
        held: (a) => a == x ? BigInt.from(3000000) : BigInt.zero,
        ticker: (a) => a == x ? 'XT' : a == y ? 'YT' : 'BTC',
        precision: (_) => 4,
        admittedReceives: (_) async => [y],
        relay: () => 'http://relay',
        marketGet: relay,
      ))));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 400));
      if (empty) {
        await tester.tap(find.byKey(const ValueKey('ucGet')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('YT').last);
        await tester.pumpAndSettle();
      }
      await tester.enterText(find.byKey(const ValueKey('ucAmount')), '400');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();

      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(find.text(empty ? UserWords.notOfferedSoon('YT', 'XT') : UserWords.bookUpToSoon('100 YT')), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('chooser, tethered amounts, Max and the market', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 2.5;
    addTearDown(tester.view.reset);
    final names = {x: 'XT', y: 'YT', z: 'ZT', kUserBtc: 'BTC'};
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: UserComposer(
          engine: engine(),
          assets: () => [kUserBtc, x],
          known: () => [y, z],
          held: (a) => a == x ? BigInt.from(3000000) : BigInt.zero,
          ticker: (a) => names[a] ?? a,
          precision: (a) => 4,
          admittedReceives: (pay) async => pay == x ? [y] : const [],
          relay: () => 'http://relay',
          marketGet: relay,
        ),
      ),
    ));
    await tester.pumpAndSettle(const Duration(seconds: 1));
    // XT is held, so it is what is paid; YT is what the book offers for it.
    expect(find.byKey(ValueKey('ucPay-$x')), findsOneWidget);
    expect(find.byKey(ValueKey('ucGet-$y')), findsOneWidget);
    expect(find.text('balance 300 XT'), findsOneWidget);
    // Each chooser reads as the asset it names, and the amount fields stay their own.
    expect(find.bySemanticsLabel('You pay: XT'), findsOneWidget);
    expect(find.bySemanticsLabel('You receive: YT'), findsOneWidget);
    // The market: the pair, the recent trade.
    expect(find.text('XT / YT'), findsOneWidget);
    expect(find.text('Recent trades'), findsOneWidget);
    // The assets first, then the market of the pair they make: the chart is under Review.
    expect(tester.getTopLeft(find.byKey(const ValueKey('ucMarketView'))).dy,
        greaterThan(tester.getBottomLeft(find.byKey(const ValueKey('ucReview'))).dy));

    // You pay 40 XT -> You receive 30 YT, by itself.
    await tester.enterText(find.byKey(const ValueKey('ucAmount')), '40');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect((tester.widget(find.byKey(const ValueKey('ucReceive'))) as TextField).controller!.text, '30');
    // And the other way: You receive 15 YT -> You pay 20 XT.
    await tester.enterText(find.byKey(const ValueKey('ucReceive')), '15');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect((tester.widget(find.byKey(const ValueKey('ucAmount'))) as TextField).controller!.text, '20');
    // More than the book fills: it says how much it can.
    await tester.enterText(find.byKey(const ValueKey('ucAmount')), '400');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(find.text('The book can fill up to 100 YT now.'), findsOneWidget);
    // Max: everything held.
    await tester.tap(find.byKey(const ValueKey('ucMax')));
    await tester.pumpAndSettle();
    expect((tester.widget(find.byKey(const ValueKey('ucAmount'))) as TextField).controller!.text, '300');

    // The receive chooser: a search box, YT before the rest, ZT reached by typing.
    await tester.tap(find.byKey(const ValueKey('ucGet')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('asset-sheet-search')), findsOneWidget);
    expect(find.text('Search assets'), findsOneWidget);
    expect(find.text('ZT'), findsNothing);
    await tester.enterText(find.byKey(const ValueKey('asset-sheet-search')), 'zt');
    await tester.pumpAndSettle();
    await tester.tap(find.text('ZT'));
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('ucGet-$z')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  Widget composer({String? draftKey, List<String> Function()? assets}) {
    final names = {x: 'XT', y: 'YT', z: 'ZT', kUserBtc: 'BTC'};
    return MaterialApp(
      home: Scaffold(
        body: UserComposer(
          engine: engine(),
          assets: assets ?? () => [kUserBtc, x, y],
          known: () => [y, z],
          held: (a) => a == x || a == y ? BigInt.from(3000000) : BigInt.zero,
          ticker: (a) => names[a] ?? a,
          precision: (a) => 4,
          admittedReceives: (pay) async => pay == x ? [y] : const [],
          draftKey: draftKey,
        ),
      ),
    );
  }

  // #166: the amount that follows the price is an estimate, and reads as one until Review.
  // #168: ⇅ swaps the two sides, each amount with its asset.
  testWidgets('the amount not typed reads "about"; ⇅ swaps You pay and You receive', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 2.5;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(composer());
    await tester.pumpAndSettle(const Duration(seconds: 1));
    await tester.enterText(find.byKey(const ValueKey('ucAmount')), '40');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    final recv = tester.widget<TextField>(find.byKey(const ValueKey('ucReceive')));
    expect(recv.controller!.text, '30');
    expect(recv.decoration!.prefixText, 'about ', reason: 'the estimate says it is one');
    expect(tester.widget<TextField>(find.byKey(const ValueKey('ucAmount'))).decoration!.prefixText, isNull,
        reason: 'what was typed is exact');
    expect(find.byTooltip(UserWords.flip), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('ucFlip')));
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('ucPay-$y')), findsOneWidget);
    expect(find.byKey(ValueKey('ucGet-$x')), findsOneWidget);
    // The amounts ride with their assets: 30 YT is now paid, 40 XT received.
    expect(tester.widget<TextField>(find.byKey(const ValueKey('ucAmount'))).controller!.text, '30');
    expect(tester.widget<TextField>(find.byKey(const ValueKey('ucReceive'))).controller!.text, '40');
    expect(tester.takeException(), isNull);
  });

  // #164: what was entered is there again after the app went away (the screen rebuilt from scratch,
  // as after a restart), even before the balances that list the assets are in.
  testWidgets('what was entered is kept and comes back', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 2.5;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(composer(draftKey: 'draft'));
    await tester.pumpAndSettle(const Duration(seconds: 1));
    await tester.enterText(find.byKey(const ValueKey('ucAmount')), '40');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    // Back, with the balances not read yet: only BTC to list at first.
    var held = [kUserBtc];
    await tester.pumpWidget(composer(draftKey: 'draft', assets: () => held));
    await tester.pumpAndSettle(const Duration(seconds: 1));
    expect(tester.widget<TextField>(find.byKey(const ValueKey('ucAmount'))).controller!.text, '40');
    held = [kUserBtc, x, y];
    await tester.pumpWidget(composer(draftKey: 'draft', assets: () => held));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('ucPay-$x')), findsOneWidget, reason: 'the asset chosen before, once listed');
    expect(tester.takeException(), isNull);
  });

  // #152: what an order, a payment or a move holds is said as that, never as waiting for Bitcoin's
  // blocks; more than the wallet holds names the whole of it.
  for (final (name, pay, coin, held, amount, words) in [
    ('held by an order', x, 'offered', 3000000, '40', UserWords.busy('XT')),
    ('BTC held by a payment under way', kUserBtc, 'live', 500000, '40', UserWords.busyMoving('BTC')),
    ('more than is held', x, 'live', 3000000, '400', UserWords.moreThanHeld('300 XT')),
  ]) {
    testWidgets('Review says why: $name', (tester) async {
      SharedPreferences.setMockInitialValues({});
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: UserComposer(
        engine: engine(coin: coin, held: held, paying: pay, anchorDepth: () => 2),
        assets: () => [pay],
        known: () => [y],
        held: (_) => BigInt.from(held),
        ticker: (a) => a == x ? 'XT' : a == y ? 'YT' : 'BTC',
        precision: (_) => 4,
        admittedReceives: (_) async => [y],
      ))));
      await tester.pumpAndSettle();
      for (final (side, ticker) in [('ucPay', pay == x ? 'XT' : 'BTC'), ('ucGet', 'YT')]) {
        await tester.tap(find.byKey(ValueKey(side)));
        await tester.pumpAndSettle();
        await tester.tap(find.text(ticker).last);
        await tester.pumpAndSettle();
      }
      await tester.enterText(find.byKey(const ValueKey('ucAmount')), amount);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ucReview')));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text(words), findsOneWidget);
      expect(find.textContaining('Bitcoin blocks'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  // ambra#129: the maker answered in time, but the wallet's library, held by its own syncs, had not
  // read the offer when Review's time ran out: Review says the wallet was busy, never that nobody
  // could confirm a price.
  testWidgets('a maker answered while the wallet was busy: Review says so, never "nobody could confirm"', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 2.5;
    addTearDown(tester.view.reset);
    // The library's reading of the maker's offer, held past Review's time.
    final held = Completer<Object?>();
    var firms = 0;
    final eng = UserTradeEngine(UserTradeDeps(
      run: (cmd, _) => switch (cmd) {
        'coins' => Future<Object?>.value([
            {'leaf_id': 'c1', 'asset': x, 'value': '3000000', 'state': 'live'}
          ]),
        'swap_read' => held.future,
        _ => Future<Object?>.value({'plans': []}),
      },
      fetchJson: (u, {post}) async {
        if (!u.endsWith('/v1/firm')) {
          return {
            'quotes': [
              {'give_asset': y, 'want_asset': x, 'rate_num': '4', 'rate_den': '3', 'max_give': '1000000', 'min_give': '10000'}
            ]
          };
        }
        firms++;
        return {'swap': 's$firms', 'offer': 'swap-offer:$firms', 'give': '${post!['give']}'};
      },
      makers: () => ['http://m'],
      relayBook: (_, _) async => [],
      admitted: () async => (
            pairs: {
              'chains': {
                'g': {
                  'pairs': [
                    {'pay': x, 'receive': y, 'sources': ['leaf-maker']}
                  ]
                }
              }
            },
            genesis: 'g'
          ),
      read: () async => null,
      write: (_) async {},
      quoteFirmMs: 200,
      quoteReadMs: 300,
    ));
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: UserComposer(
      engine: eng,
      assets: () => [x],
      known: () => [y],
      held: (a) => a == x ? BigInt.from(3000000) : BigInt.zero,
      ticker: (a) => a == x ? 'XT' : 'YT',
      precision: (_) => 4,
      admittedReceives: (pay) async => pay == x ? [y] : const [],
    ))));
    await tester.pumpAndSettle(const Duration(seconds: 1));
    await tester.enterText(find.byKey(const ValueKey('ucAmount')), '40');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ucReview')));
    for (var i = 0; i < 8 && find.text(UserWords.walletBusy).evaluate().isEmpty; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(firms, greaterThan(0), reason: 'the maker answered');
    expect(find.text(UserWords.walletBusy), findsOneWidget);
    expect(find.text(UserWords.noFirmOffer), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
