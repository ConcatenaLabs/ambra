import 'package:ambra/src/data/dev_mode.dart';
import 'package:ambra/src/data/lightning_to_ark.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/screens/shell.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  for (final dev in [false, true]) {
    for (final moving in [false, true]) {
      testWidgets('balance details: developer=$dev moving=$moving', (tester) async {
        SharedPreferences.setMockInitialValues({});
        await DevMode.instance.loadFor('balance regression wallet');
        await DevMode.instance.set(dev);
        final moves = LightningToArk.instance;
        final id = 'ab' * 32;
        moves.moving = moving ? BigInt.from(100000000) : null;
        moves.movingAssets = {id: BigInt.from(100000000)};
        addTearDown(() async {
          moves.moving = null;
          moves.movingAssets = const {};
          await DevMode.instance.load();
        });
        await tester.pumpWidget(MaterialApp(home: Scaffold(body: balanceRowsForTest(
          asset: core.AssetBalance(assetId: id, atoms: '300000000'),
          total: BigInt.from(300000000), arriving: BigInt.from(100000000),
        ))));
        expect(find.text('3'), findsNWidgets(2));
        for (final prefix in ['moving-', 'arriving-']) {
          final details = find.byWidgetPredicate((w) => w.key is ValueKey<String> &&
              (w.key! as ValueKey<String>).value.startsWith(prefix));
          expect(details, dev ? findsWidgets : findsNothing);
        }
        expect(find.byKey(Key(moving ? 'moving-BTC' : 'arriving-BTC')),
            dev ? findsOneWidget : findsNothing);
        expect(find.byWidgetPredicate((w) => w.key is ValueKey<String> &&
            (w.key! as ValueKey<String>).value.startsWith('frozen-')), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }
  }
}
