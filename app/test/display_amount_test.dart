import 'package:ambra/src/data/format.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('formatDisplayAtoms', () {
    test('fee dust rounds for reading, exact figure stays intact', () {
      expect(formatDisplayAtoms('24999999997', 8), '250');
      expect(formatAtoms('24999999997', 8), '249.99999997');
    });
    test('amounts of 1 or more round to 4 decimals with grouping', () {
      expect(formatDisplayAtoms('123456789012', 8), '1,234.5679');
      expect(formatDisplayAtoms('100000000', 8), '1');
      expect(formatDisplayAtoms('-24999999997', 8), '-250');
    });
    test('amounts under 1 stay exact and never show as 0', () {
      expect(formatDisplayAtoms('1', 8), '0.00000001');
      expect(formatDisplayAtoms('99999999', 8), '0.99999999');
      expect(formatDisplayAtoms('0', 8), '0');
      for (final a in ['1', '3', '49', '9999']) {
        expect(formatDisplayAtoms(a, 8), isNot('0'));
      }
    });
    test('low-precision assets are untouched', () {
      expect(formatDisplayAtoms('12345', 2), formatAtoms('12345', 2));
      expect(formatDisplayAtoms('7', 0), '7');
    });
    test('displayIsExact flags rounding only', () {
      expect(displayIsExact('24999999997', 8), isFalse);
      expect(displayIsExact('25000000000', 8), isTrue);
      expect(displayIsExact('1', 8), isTrue);
    });
    test('exact formatting and parsing (Max fill / reviews) round-trip', () {
      const atoms = '24999999997';
      expect(parseAtoms(formatAtoms(atoms, 8).replaceAll(',', ''), 8), BigInt.parse(atoms));
    });
  });

  group('formatDisplayAtoms boundaries', () {
    test('large BigInt amounts keep every whole digit', () {
      expect(formatDisplayAtoms('9999999999999999999999999', 8), '100,000,000,000,000,000');
      expect(formatDisplayAtoms('9999999999999999999990000', 8), '99,999,999,999,999,999.9999');
      expect(displayIsExact('9999999999999999999999999', 8), isFalse);
    });
    test('negative amounts', () {
      expect(formatDisplayAtoms('-24999999997', 8), '-250');
      expect(formatDisplayAtoms('-1', 8), '-0.00000001');
      expect(displayIsExact('-24999999997', 8), isFalse);
      expect(displayIsExact('-1', 8), isTrue);
    });
    test('precision 0, 4 and 10', () {
      expect(formatDisplayAtoms('123456', 0), '123,456');
      expect(formatDisplayAtoms('12345678', 4), '1,234.5678');
      expect(displayIsExact('12345678', 4), isTrue);
      expect(formatDisplayAtoms('24999999999997', 10), '2,500');
      expect(formatDisplayAtoms('9999999999', 10), '0.9999999999');
    });
    test('1.00004 rounds down, 1.00005 rounds up', () {
      expect(formatDisplayAtoms('100004000', 8), '1');
      expect(formatDisplayAtoms('100005000', 8), '1.0001');
      expect(displayIsExact('100004000', 8), isFalse);
      expect(displayIsExact('100010000', 8), isTrue);
    });
    test('malformed input falls back to zero', () {
      expect(formatDisplayAtoms('abc', 8), '0');
      expect(formatDisplayAtoms('', 8), '0');
      expect(displayIsExact('abc', 8), isTrue);
    });
  });

  group('exactAmountTip in a tappable row', () {
    testWidgets('normal tap reaches the row, long-press shows the exact figure', (t) async {
      var taps = 0;
      await t.pumpWidget(MaterialApp(
          home: Scaffold(
              body: InkWell(
        onTap: () => taps++,
        child: Padding(
            padding: const EdgeInsets.all(24),
            child: exactAmountTip('24999999997', 8, 'GOLD', const Text('250 GOLD'), preserveRowTap: true)),
      ))));
      await t.tap(find.text('250 GOLD'));
      await t.pump(const Duration(milliseconds: 500));
      expect(taps, 1);
      expect(find.text('Exact: 249.99999997 GOLD'), findsNothing);
      await t.longPress(find.text('250 GOLD'));
      await t.pump(const Duration(milliseconds: 500));
      expect(find.text('Exact: 249.99999997 GOLD'), findsWidgets);
    });
  });

  group('exactAmountTip', () {
    testWidgets('dust amount carries the exact figure in a tooltip', (t) async {
      await t.pumpWidget(MaterialApp(
          home: Scaffold(body: exactAmountTip('24999999997', 8, 'GOLD', const Text('250 GOLD')))));
      final tip = t.widget<Tooltip>(find.byType(Tooltip));
      expect(tip.message, 'Exact: 249.99999997 GOLD');
      await t.tap(find.text('250 GOLD'));
      await t.pump(const Duration(milliseconds: 500));
      expect(find.text('Exact: 249.99999997 GOLD'), findsWidgets);
    });
    testWidgets('exact amount has no tooltip', (t) async {
      await t.pumpWidget(MaterialApp(
          home: Scaffold(body: exactAmountTip('25000000000', 8, 'GOLD', const Text('250 GOLD')))));
      expect(find.byType(Tooltip), findsNothing);
    });
  });
}
