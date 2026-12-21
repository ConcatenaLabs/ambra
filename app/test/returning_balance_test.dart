// What a sweep took and is being repaid is the wallet's, shown as arriving, and not spendable.

import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/default_words.dart';
import 'package:ambra/src/data/dev_mode.dart';
import 'package:ambra/src/data/leaf_service.dart';
import 'package:ambra/src/data/receive_watch.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/screens/send_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _usd = '2a515539da5e6a60caa7766ecd65bac0c10d15717ddd2088844ba58f4d04b9de';

Map<String, dynamic> _balance(Map<String, String> states) => {
      'held': {_usd: '${states.values.fold(BigInt.zero, (s, v) => s + BigInt.parse(v))}'},
      'arca': {_usd: states},
    };

void main() {
  final leaves = LeafService.instance;
  setUp(() {
    final old = leaves.balance, open = leaves.open, joined = leaves.joined, info = leaves.info;
    addTearDown(() {
      leaves.balance = old;
      leaves.open = open;
      leaves.joined = joined;
      leaves.info = info;
    });
  });

  for (final (name, states, arriving) in [
    ('pending', {'live': '100', 'pending': '30'}, 30),
    ('returning', {'live': '100', 'returning': '50'}, 50),
    ('both', {'live': '100', 'pending': '30', 'returning': '50'}, 80),
    ('returning alone', {'returning': '50'}, 50),
  ]) {
    test('$name counts as arriving and not as spendable', () {
      leaves.balance = _balance(states);
      expect(arrivingAtomsOf(leaves.balance), {_usd: BigInt.from(arriving)});
      expect(leaves.spendableAtoms(_usd), BigInt.parse(states['live'] ?? '0'));
    });
  }

  test('announced coins add to what is arriving, and take nothing from what is spendable', () {
    leaves.balance = _balance({'live': '100', 'returning': '50'});
    final schedule = {'pending_coins': [{'asset': _usd, 'value': '7'}]};
    expect(arrivingAtomsOf(leaves.balance, schedule), {_usd: BigInt.from(57)});
    expect(leaves.spendableAtoms(_usd), BigInt.from(100));
  });

  test('a coin that starts coming back is neither a payment received nor money twice', () {
    Map<String, ReceiveFigure> figures(Map<String, dynamic> b) => receiveFigures(
        onchain: const {}, held: leafAtomsOf(b), arriving: arrivingAtomsOf(b), channels: const {});
    final watch = ReceiveWatch()..start(figures(_balance({'live': '150'})));
    final after = figures(_balance({'live': '100', 'returning': '50'}));
    expect(after[_usd], (settled: BigInt.from(100), arriving: BigInt.from(50)));
    expect(watch.update(after), isNull);
  });

  testWidgets('a payment to a code does not spend what is coming back', (t) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await DevMode.instance.loadFor('returning wallet');
    await DevMode.instance.set(true);
    addTearDown(() async {
      sendSyncForTest = null;
      await DevMode.instance.set(false);
    });
    sendSyncForTest = () async =>
        core.WalletSync(tipHeight: 1, tipHash: '', nextIndex: 0, balances: [], largestCoins: []);
    final vectors = jsonDecode(File('test/pay_code_vectors.json').readAsStringSync()) as Map;
    leaves.open = true;
    leaves.joined = true;
    leaves.info = Map<String, dynamic>.from(vectors['info'] as Map);
    leaves.balance = _balance({'live': '50000000', 'returning': '150000000'});
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: SendTab())));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('send-asset-picker')));
    await t.pumpAndSettle();
    await t.tap(find.text('USDX').last);
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField).at(0), vectors['cases'][0]['library'] as String);
    await t.enterText(find.byType(TextField).at(1), '1');
    await t.ensureVisible(find.byKey(const Key('send-review')));
    await t.tap(find.byKey(const Key('send-review')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('send-code-confirm')), findsNothing);
    expect(find.text(DefaultWords.stillArriving('USDX')), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });
}
