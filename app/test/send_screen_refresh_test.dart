import 'dart:async';
import 'package:ambra/src/data/ark_btc_service.dart';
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
    final boards = LeafService.instance.boardsMade;
    addTearDown(() => LeafService.instance.boardsMade = boards);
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
    await t.tap(find.byKey(const ValueKey('send-asset-picker')));
    await t.pumpAndSettle();
    await t.tap(find.text('tSEQ').last);
    await t.pumpAndSettle();
    expect(find.text('balance 10'), findsOneWidget);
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
    expect(find.text('balance 0'), findsOneWidget);
    expect(find.text('balance 10'), findsNothing);
    final ark = ArkBtcService.instance;
    final boards = ark.boardsMade;
    addTearDown(() => ark.boardsMade = boards);
    ark.boardsMade++;
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    ark.notifyListeners();
    await t.pumpAndSettle();
    expect(reads, 3);
    await t.pumpWidget(const SizedBox());
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    leaves.notifyListeners();
    expect(reads, 3);
  });

  testWidgets('double tap reloads once and asset switch cancels review', (t) async {
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: SendTab())));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('send-asset-picker')));
    await t.pumpAndSettle();
    await t.tap(find.text('tSEQ').last);
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField).at(0), 'tb1qexampleexampleexampleexampleexampleexample');
    await t.enterText(find.byType(TextField).at(1), '1');
    final pending = Completer<core.WalletSync>();
    sendSyncForTest = () { reads++; return pending.future; };
    final review = find.byKey(const Key('send-review'));
    await t.ensureVisible(review);
    await t.tap(review);
    await t.tap(review);
    await t.pump();
    expect(reads, 2);
    await t.ensureVisible(find.byKey(const ValueKey('send-asset-picker')));
    await t.tap(find.byKey(const ValueKey('send-asset-picker')));
    await t.pumpAndSettle();
    await t.tap(find.text('BTC').last);
    await t.pumpAndSettle();
    pending.complete(core.WalletSync(tipHeight: 1, tipHash: '', nextIndex: 0,
        balances: [core.AssetBalance(assetId: SeqAssets.policy, atoms: '1000000000')], largestCoins: []));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('send-review-title')), findsNothing);
    expect(find.textContaining('Amount exceeds'), findsNothing);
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
