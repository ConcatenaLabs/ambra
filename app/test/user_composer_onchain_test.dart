import 'package:ambra/src/data/user_onchain.dart';
import 'package:ambra/src/data/user_trade.dart';
import 'package:ambra/src/screens/user_composer.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'user_trade_settle_first_test.dart' show SettleStandIn, x, y;

void main() {
  testWidgets(
    'on-chain funding reviews the fee ceiling and wait without moving funds',
    (t) async {
      SharedPreferences.setMockInitialValues({});
      final l = SettleStandIn();
      l.coins.clear();
      var moves = 0;
      final e = UserTradeEngine(
        UserTradeDeps(
          run: l.run,
          fetchJson: l.fetchJson,
          makers: () => ['http://m'],
          relayBook: (_, _) async => [],
          admitted: () async => (
            pairs: {
              'chains': {
                'g': {
                  'pairs': [
                    {
                      'pay': x,
                      'receive': y,
                      'sources': ['leaf-maker'],
                    },
                  ],
                },
              },
            },
            genesis: 'g',
          ),
          read: () async => l.stored,
          write: (v) async {
            l.stored = v;
          },
          held: (_) async => BigInt.from(3000000),
          chain: (_) async => ChainMoney(
            atoms: BigInt.from(3000000),
            movable: BigInt.from(3000000),
            margin: BigInt.from(16000),
          ),
          bringIn: (_, want, bound, prepared) async {
            moves++;
            return BigInt.from(39);
          },
        ),
      );
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: UserComposer(
              engine: e,
              assets: () => [x, y],
              known: () => [x, y],
              held: (a) => a == x ? BigInt.from(3000000) : BigInt.zero,
              ticker: (a) => a == x ? 'XT' : 'YT',
              precision: (_) => 4,
              admittedReceives: (_) async => [y],
              relay: () => 'http://relay',
              marketGet: (_) async => null,
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.enterText(find.byKey(const ValueKey('ucAmount')), '40');
      await t.pump(const Duration(milliseconds: 500));
      await t.pumpAndSettle();
      await t.ensureVisible(find.byKey(const ValueKey('ucReview')));
      await t.tap(find.byKey(const ValueKey('ucReview')));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('ucConfirm')), findsOneWidget);
      expect(find.textContaining('at most'), findsOneWidget);
      expect(find.text(UserWords.bringIn(5)), findsWidgets);
      expect(moves, 0);
      await t.tap(find.byKey(const ValueKey('ucCancel')));
      await t.pumpAndSettle();
      expect(moves, 0);
      await t.pumpWidget(const SizedBox());
    },
  );
}
