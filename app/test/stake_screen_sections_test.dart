// The Stake screen builds every section at once. The question and a due reminder reach the stake
// list and the pool section through their keys; on a phone the stake list sits far below the
// screen, and a lazily built list (ListView) left it unbuilt, so Take back from the question and a
// due reminder silently did nothing (SA4e, on the emulator).

import 'package:ambra/src/screens/stake_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('the stake list is built on a phone screen before it is scrolled into view', (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(1080, 1920);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: StakeScreen()));
    await tester.pump(const Duration(seconds: 1));
    final list = find.byType(StakesSection, skipOffstage: false);
    expect(list, findsOneWidget);
    expect(tester.getTopLeft(list).dy, greaterThan(640), reason: 'below the screen: the case that failed');
    expect(tester.state(list), isNotNull);
    // Let the screen's own lookups time out (no network in tests) before the tree is torn down.
    await tester.pump(const Duration(seconds: 30));
  });
}
