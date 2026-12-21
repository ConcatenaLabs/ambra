import 'package:ambra/src/data/user_trade.dart';
import 'package:ambra/src/data/user_onchain.dart';
import 'package:flutter_test/flutter_test.dart';
import 'user_trade_settle_first_test.dart' show SettleStandIn, x, y;

void main() {
  for (final enough in [true, false]) {
    test('chain failure is optional; enough tree $enough', () async {
      final l = SettleStandIn(deepAt: 'none');
      if (!enough) l.coins.clear();
      var calls = 0;
      final e = UserTradeEngine(UserTradeDeps(
        run: l.run, fetchJson: l.fetchJson, makers: () => ['http://m'],
        relayBook: (_, _) async => [],
        admitted: () async => (pairs: {'chains': {'g': {'pairs': [
          {'pay': x, 'receive': y, 'sources': ['leaf-maker']}
        ]}}}, genesis: 'g'),
        read: () async => null, write: (_) async {},
        chain: (_) async { calls++; throw StateError('unavailable'); },
        bringIn: (_, _, _, _) async => throw StateError('unexpected'),
      ));
      final q = await e.quote(pay: x, receive: y, amount: BigInt.from(400000));
      expect(calls, enough ? 0 : 1);
      expect(q.ok, enough);
    });
  }
  for (final outcome in ['ok', 'refused', 'early', 'switch', 'fee']) {
    for (final split in [false, true]) {
      test(
        'bring-in quote, confirm, credit, trade; split $split, $outcome; restart never boards twice',
        () async {
          final l = SettleStandIn(deepAt: 'none');
          l.coins.clear();
          var clock = 1000000, moves = 0;
          var credited = false, current = true;
          final tree = split ? BigInt.from(100000) : BigInt.zero;
          final fee = BigInt.from(1000);
          if (split) {
            l.coins.add({
              'leaf_id': 'tree',
              'asset': x,
              'value': '$tree',
              'state': 'live',
            });
          }
          UserTradeEngine engine() => UserTradeEngine(
            UserTradeDeps(
              current: () => current,
              run: (cmd, a) async {
                if (cmd == 'balance') {
                  return {
                    'arca': {
                      x: {'live': credited ? '3000000' : '$tree'},
                    },
                  };
                }
                if (cmd == 'settle_first') return {'ready': credited};
                if (cmd == 'sync') {
                  if (moves > 0 && !credited) {
                    credited = true;
                    l.coins.add({
                      'leaf_id': 'boarded',
                      'asset': x,
                      'value': '2900000',
                      'state': 'live',
                    });
                  }
                  return {};
                }
                return l.run(cmd, a);
              },
              held: (_) async => BigInt.from(3000000),
              chain: (_) async => credited
                  ? null
                  : ChainMoney(
                      atoms: BigInt.from(3000000) - tree,
                      movable: BigInt.from(3000000) - tree,
                      margin: BigInt.from(16000),
                    ),
              bringIn: (asset, want, bound, prepared) async {
                expect(l.stored, contains('bringAsked'));
                expect(asset, x);
                if (outcome == 'early') throw StateError('network unavailable');
                if (outcome == 'refused') throw const BringRefusal('unserved');
                await prepared(outcome == 'fee' ? BigInt.from(20000) : fee);
                moves++;
                return fee;
              },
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
              now: () => clock,
              sleep: (_) async {},
            ),
          );
          var e = engine();
          final q = await e.quote(
            pay: x,
            receive: y,
            amount: BigInt.from(400000),
          );
          expect(q.ok, true);
          expect(moves, 0);
          expect(q.ticket!.fees.single['most'], true);
          var r = await e.confirm(q.choice!, q.ticket!);
          expect(r['state'], 'settling');
          expect(moves, 0);
          if (outcome == 'switch') {
            current = false;
            await expectLater(e.advance(r), throwsA(isA<BringRefusal>()));
            expect(moves, 0);
            expect(l.calls, isNot(contains('swap_accept')));
            return;
          }
          r = await e.advance(r);
          if (outcome == 'refused' || outcome == 'early') {
            expect(r['state'], 'returned');
            expect(r['whyKind'], 'refused');
            expect(moves, 0);
            return;
          }
          expect(moves, 1);
          e = engine();
          for (var i = 0; i < 8 && !l.calls.contains('swap_accept'); i++) {
            clock += 10000;
            r = await e.advance(r);
          }
          expect(moves, 1);
          if (outcome == 'fee') {
            expect(l.calls, isNot(contains('swap_accept')));
            expect(r['state'], 'returned');
            return;
          }
          expect(l.calls, contains('swap_accept'));
          expect(r['bringFee'], '$fee');
        },
      );
    }
  }
}
