import 'package:ambra/src/data/name_stock.dart';
import 'package:ambra/src/data/receive_index.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('stock indices match the web window and reuse rules', () {
    expect(pickStockIndices(3), [0, 1, 2]);
    expect(pickStockIndices(3, nextUnused: 5, held: [5, 7]), [6, 8, 9]);
    expect(pickStockIndices(3, handed: [0, 1, 2, 3], gap: 5), [4, 0, 1]);
    final all = pickStockIndices(50, nextUnused: 10, held: [12]);
    expect(all.length, receiveGap - 1);
    expect(all.every((i) => i >= 10 && i < 10 + receiveGap && i != 12), isTrue);
    expect(pickStockIndices(0), isEmpty);
  });

  test('other profiles do not reduce this wallet target', () {
    const now = 1000000;
    final mine = <String, StockCode>{
      'a': (index: 1, until: now + 3 * 86400),
      'b': (index: 2, until: now + 60),
      'c': (index: 3, until: null),
      'd': (index: 4, until: null),
    };
    final plan = planTopUp(mine: mine, held: ['a', 'b', 'c', 'x'], nowS: now);
    expect(plan.served, ['d']);
    expect(plan.drop, ['b']);
    expect(plan.keep, ['a', 'c']);
    expect(plan.make, 8);
    expect(planTopUp(mine: {}, held: [], nowS: now).make, defaultStockSize);
    expect(planTopUp(mine: {}, held: ['x'], nowS: now).make, defaultStockSize);
    expect(stockMarginS, greaterThanOrEqualTo(3600));
  });

  test('a full own stock never requests a negative top-up', () {
    expect(
      planTopUp(
        mine: {'a': (index: 1, until: null)},
        held: ['a', 'x'],
        nowS: 0,
        size: 0,
      ).make,
      0,
    );
  });
}
