import 'package:ambra/src/data/user_onchain.dart';
import 'package:flutter_test/flutter_test.dart';

BigInt n(int v) => BigInt.from(v);
void main() {
  test('routing and Max exclude moves below the minimum', () {
    expect(codeRoute(amount: n(110), tree: n(100), chain: n(50), movable: n(50), margin: n(10), minimum: n(100)), 'tree');
    expect(codeRoute(amount: n(30), tree: n(0), chain: n(50), movable: n(50), margin: n(10), minimum: n(100), address: true), 'chain');
    expect(codeMost(tree: n(100), chain: n(50), movable: n(50), margin: n(10), minimum: n(100)), n(100));
    expect(codeMost(tree: n(0), chain: n(50), movable: n(50), margin: n(10), minimum: n(100), address: true), n(40));
  });
  for (final outcome in ['ok', 'bound', 'minimum', 'exhausted']) {
    test('multi-input needs retry stays bounded: $outcome', () async {
      var quotes = 0, boards = 0;
      final amounts = <String>[];
      final result = bringIn(asset: 'X', amount: n(700), bound: n(20),
        minimum: n(outcome == 'minimum' ? 685 : 100), current: () => true,
        prepared: (fee) async => expect(fee, n(15)),
        run: (cmd, args) async {
          if (cmd == 'board') { boards++; expect(args['amount'], '680'); return {}; }
          quotes++;
          amounts.add(args['amount'] as String);
          if (quotes == 2 || (outcome == 'exhausted' && quotes > 1)) throw StateError('coins needs more fee');
          return {'fee': {'asset': 'X', 'amount': quotes == 1 ? '10' : outcome == 'bound' ? '21' : '15'}};
        });
      if (outcome == 'ok') {
        expect(await result, n(15));
        expect(amounts, ['100', '690', '680']);
        expect(boards, 1);
      } else {
        await expectLater(result, throwsA(isA<BringRefusal>()));
        expect(boards, 0);
      }
    });
  }

  test('code Max compares available routes with the same reserves', () {
    expect(codeMost(tree: n(100), chain: n(700), movable: n(700), margin: n(20)), n(780));
    expect(codeMost(tree: n(100), chain: n(700), movable: n(0), margin: n(20)), n(100));
    expect(codeMost(tree: n(100), chain: n(700), movable: n(0), margin: n(20), address: true), n(680));
    expect(codeMost(tree: n(100), chain: n(0), movable: n(0), margin: n(20), onItsWay: n(30)), n(130));
  });
  test('code routing prefers tree, address, then a combined bring-in', () {
    String route(
      int tree,
      int chain, {
      bool address = false,
      int movable = 1000,
    }) => codeRoute(
      amount: n(500),
      tree: n(tree),
      chain: n(chain),
      movable: n(movable),
      margin: n(20),
      address: address,
    );
    expect(route(500, 1000), 'tree');
    expect(route(0, 1000, address: true), 'chain');
    expect(route(300, 300, movable: 300), 'bring-in');
    expect(route(0, 1000, movable: 0), 'tree');
  });
  test('planning includes the move and payment fee reserve, exactly', () {
    final c = ChainMoney(atoms: n(700), movable: n(700), margin: n(20));
    expect(bringPlan(amount: n(900), tree: n(220), chain: c)!.want, n(700));
    expect(bringPlan(amount: n(901), tree: n(220), chain: c), isNull);
    expect(bringPlan(amount: n(200), tree: n(220), chain: c), isNull);
    expect(
      bringPlan(
        amount: n(200),
        tree: n(0),
        chain: ChainMoney(
          atoms: n(1000),
          movable: n(0),
          margin: n(20),
          stays: 'frozen',
        ),
      ),
      isNull,
    );
  });
  test(
    'move subtracts its fee, checkpoints, then submits its exact quote',
    () async {
      final calls = <String>[];
      Map? submitted;
      final fee = await bringIn(
        asset: 'X',
        amount: n(700),
        bound: n(20),
        minimum: n(100),
        current: () => true,
        prepared: (f) async {
          calls.add('saved');
          expect(f, n(10));
        },
        run: (cmd, args) async {
          calls.add(cmd);
          if (cmd == 'board_quote') {
            expect(BigInt.parse('${args['amount']}') + n(10) <= n(700), true);
            if (calls.length == 1) expect(args['amount'], '100');
          }
          if (cmd == 'board') submitted = args;
          return {
            'fee': {'asset': 'X', 'amount': '10'},
          };
        },
      );
      expect(fee, n(10));
      expect(calls, ['board_quote', 'board_quote', 'saved', 'board']);
      expect(submitted!['amount'], '690');
      expect(submitted!['shown'], {'asset': 'X', 'amount': '10'});
    },
  );
  for (final fee in ['21', '-1', 'not an amount']) {
    test('refuses invalid or excessive fee $fee before submission', () async {
      final calls = <String>[];
      await expectLater(
        bringIn(
          asset: 'X',
          amount: n(700),
          bound: n(20),
          current: () => true,
          prepared: (_) async => fail('must not checkpoint'),
          run: (cmd, _) async {
            calls.add(cmd);
            return {
              'fee': {'asset': 'X', 'amount': fee},
            };
          },
        ),
        throwsA(isA<BringRefusal>()),
      );
      expect(calls, ['board_quote']);
    });
  }
  for (final during in ['quote', 'checkpoint']) {
    test(
      'wallet switch during $during never submits against new wallet',
      () async {
        var current = true;
        final calls = <String>[];
        await expectLater(
          bringIn(
            asset: 'X',
            amount: n(700),
            bound: n(20),
            current: () => current,
            prepared: (_) async {
              current = false;
            },
            run: (cmd, _) async {
              calls.add(cmd);
              if (during == 'quote') current = false;
              return {
                'fee': {'asset': 'X', 'amount': '10'},
              };
            },
          ),
          throwsA(isA<BringRefusal>()),
        );
        expect(calls, isNot(contains('board')));
      },
    );
  }
  test('checkpoint failure prevents signing', () async {
    await expectLater(
      bringIn(
        asset: 'X',
        amount: n(700),
        bound: n(20),
        current: () => true,
        prepared: (_) async => throw StateError('disk full'),
        run: (cmd, _) async {
          expect(cmd, 'board_quote');
          return {
            'fee': {'asset': 'X', 'amount': '10'},
          };
        },
      ),
      throwsStateError,
    );
  });
}
