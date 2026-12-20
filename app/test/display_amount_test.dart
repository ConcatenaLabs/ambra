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
