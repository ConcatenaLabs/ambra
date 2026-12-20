import 'package:ambra/src/screens/user_composer.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'support/restricted_fake.dart';

void main() {
  testWidgets('issuer approval card displays before any movement', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final host = FakeRestrictedHost()..enrolled = false;
    final engine = restrictedTestEngine(host);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: UserComposer(
            engine: engine,
            assets: () => [paymentAsset],
            known: () => [restrictedAsset],
            held: (_) => BigInt.from(100000),
            ticker: (a) => a == restrictedAsset ? 'BOND' : 'USD',
            precision: (_) => 0,
            admittedReceives: (_) async => [restrictedAsset],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ucGet')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('BOND').last);
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('ucAmount')), '500');
    await tester.pump(const Duration(milliseconds: 500));
    await tester.ensureVisible(find.byKey(const ValueKey('ucReview')));
    await tester.tap(find.byKey(const ValueKey('ucReview')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ucCard')), findsOneWidget);
    expect(find.text('Copy your approval code'), findsOneWidget);
    expect(host.takes, 0);
    expect(host.ensures, 0);
    expect(find.byKey(const ValueKey('ucConfirm')), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
