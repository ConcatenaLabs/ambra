// Max on the Send screen: the payment is reviewed as Max's drain only while it is the one Max set.
import 'package:ambra/src/data/config.dart';
import 'package:ambra/src/data/default_words.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/screens/send_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const to = 'tb1qexampleexampleexampleexampleexampleexample';
  final set = (addr: to, amount: '12.3456');

  test('the payment Max set is reviewed as its drain', () {
    expect(isMaxPayment(SeqAssets.policy, set, to, '12.3456'), isTrue);
  });

  test('an amount or an address changed since Max: an ordinary payment', () {
    expect(isMaxPayment(SeqAssets.policy, set, to, '12'), isFalse);
    expect(isMaxPayment(SeqAssets.policy, set, '${to}x', '12.3456'), isFalse);
    expect(isMaxPayment(SeqAssets.policy, null, to, '12.3456'), isFalse);
  });

  test('only the asset the fee is paid in', () {
    expect(isMaxPayment('ab' * 32, set, to, '12.3456'), isFalse);
  });

  test('the figure says what is ready and what is still arriving', () {
    expect(DefaultWords.sendReady('3', 'tSEQ'), 'Ready to send: 3 tSEQ.');
    expect(DefaultWords.sendArriving('1', 'tSEQ'), contains('arriving'));
  });

  group('Max read again at Review', () {
    tearDown(() => drainForTest = null);
    Future<String?> open(WidgetTester t, {required String shown, required BigInt pays, bool dev = false}) async {
      String? told;
      drainForTest = (_, _) async => core.DrainPlan(pset: 'p', amount: pays, fee: BigInt.from(4321));
      await t.pumpWidget(MaterialApp(
          home: Scaffold(body: maxReviewSheetForTest(amountStr: shown, onDrainAmount: (a) => told = a, dev: dev))));
      await t.pumpAndSettle();
      return told;
    }

    testWidgets('unchanged: the amount shown, nothing more said', (t) async {
      final told = await open(t, shown: '12.3456', pays: BigInt.from(1234560000));
      expect(told, isNull);
      expect(find.text(DefaultWords.maxAmountChanged), findsNothing);
      expect(find.textContaining('12.3456'), findsWidgets);
    });

    testWidgets('the coins changed: the field is filled again, and one line says why', (t) async {
      final told = await open(t, shown: '12.3456', pays: BigInt.from(1000000000));
      expect(told, '10');
      expect(find.text(DefaultWords.maxAmountChanged), findsOneWidget);
      expect(find.textContaining('12.3456'), findsNothing, reason: 'the review shows the drain\'s amount');
    });

    testWidgets('the fee shown is the drain\'s own', (t) async {
      await open(t, shown: '12.3456', pays: BigInt.from(1234560000), dev: true);
      expect(find.textContaining('0.00004321'), findsOneWidget);
    });
  });
}
