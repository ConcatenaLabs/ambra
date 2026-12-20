import 'package:ambra/src/screens/history_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'History restricted request uses plain words and switches with mode',
    (tester) async {
      var tapped = 0;
      for (final dev in [false, true, false]) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: RestrictedRequestHistoryAction(
                devMode: dev,
                onPressed: () => tapped++,
              ),
            ),
          ),
        );
        final shown = dev
            ? 'Sign an OpenAMP request'
            : 'Approved a restricted-asset request';
        expect(find.text(shown), findsOneWidget);
        expect(
          find.text(
            dev
                ? 'Approved a restricted-asset request'
                : 'Sign an OpenAMP request',
          ),
          findsNothing,
        );
        await tester.tap(find.text(shown));
      }
      expect(tapped, 3);
    },
  );
}
