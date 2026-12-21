// Balance at launch (#156): before the leaf wallet opens, the figure holds what it last read.
import 'dart:convert';

import 'package:ambra/src/data/app_store.dart';
import 'package:ambra/src/data/hidden_assets.dart';
import 'package:ambra/src/data/leaf_service.dart';
import 'package:ambra/src/screens/shell.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/mem_store.dart';

const wallet = 'balance wallet phrase';
final asset = 'ab' * 32;

void main() {
  testWidgets('cached on-chain coins and the kept leaf figure, then the live one', (tester) async {
    final before = AppStore.instance;
    addTearDown(() async {
      await LeafService.instance.forget();
      AppStore.instance = before;
    });
    const operator = {'server': 'http://operator.test', 'node_url': 'http://node.test'};
    AppStore.instance = MemStore({'ambra.mnemonic': wallet, 'ambra.leaves.operator': jsonEncode(operator)});
    SharedPreferences.setMockInitialValues({
      'ambra.cache.balances': jsonEncode([
        {'a': asset, 'v': '100000000'}
      ]),
      'ambra.leaves.snapshot.${HiddenAssets.fingerprintOf(wallet)}':
          jsonEncode({'operator': operator['server'], 'leaves': {asset: '200000000'}}),
    });
    tester.view
      ..physicalSize = const Size(800, 2000)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: BalanceTab(isActive: false))));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.text('3'), findsOneWidget);

    // A live reading with nothing in leaves: only the coins on the chain are left.
    LeafService.instance.balance = {'held': <String, String>{}, 'sequentia_onchain': {}};
    await LeafService.instance.loadSnapshot();
    await tester.pump();
    expect(find.text('3'), findsNothing);
    expect(find.text('1'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
