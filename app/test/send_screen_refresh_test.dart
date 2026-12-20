import 'package:ambra/src/data/config.dart';
import 'package:ambra/src/data/leaf_service.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/screens/send_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  var reads = 0;
  var atoms = '1000000000';
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    reads = 0;
    atoms = '1000000000';
    sendSyncForTest = () async {
      reads++;
      return core.WalletSync(tipHeight: 1, tipHash: '', nextIndex: 0,
          balances: [core.AssetBalance(assetId: SeqAssets.policy, atoms: atoms)],
          largestCoins: []);
    };
  });
  tearDown(() => sendSyncForTest = null);

  testWidgets('board notifications refresh Send; unrelated notifications do not', (t) async {
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: SendTab())));
    await t.pumpAndSettle();
    expect(reads, 1);
    final leaves = LeafService.instance;
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    leaves.notifyListeners();
    await t.pumpAndSettle();
    expect(reads, 1);
    atoms = '0';
    leaves.boardsMade++;
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    leaves.notifyListeners();
    await t.pumpAndSettle();
    expect(reads, 2);
    await t.tap(find.byKey(const ValueKey('send-asset-picker')));
    await t.pumpAndSettle();
    expect(find.textContaining('10 tSEQ'), findsNothing);
    await t.pumpWidget(const SizedBox());
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    leaves.notifyListeners();
    expect(reads, 2);
  });

  testWidgets('review reads fresh chain state even without a board notification', (t) async {
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: SendTab())));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('send-asset-picker')));
    await t.pumpAndSettle();
    await t.tap(find.text('tSEQ').last);
    await t.pumpAndSettle();
    final fields = find.byType(TextField);
    await t.enterText(fields.at(0), 'tb1qexampleexampleexampleexampleexampleexample');
    await t.enterText(fields.at(1), '1');
    atoms = '0';
    await t.ensureVisible(find.byKey(const Key('send-review')));
    await t.tap(find.byKey(const Key('send-review')));
    await t.pumpAndSettle();
    expect(reads, 2);
    expect(find.textContaining('Amount exceeds'), findsOneWidget);
  });
}
