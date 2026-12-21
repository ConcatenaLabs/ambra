// History's chain rows. Default mode lists a payment: what happened, when and how much, with no
// transaction id and no block (#179), and none of the wallet's own boards (#151). Developer mode
// keeps the id, the block and every transaction.
import 'dart:convert';

import 'package:ambra/src/data/app_store.dart';
import 'package:ambra/src/data/default_words.dart';
import 'package:ambra/src/data/dev_mode.dart';
import 'package:ambra/src/data/hidden_assets.dart';
import 'package:ambra/src/screens/history_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/forbidden_words.dart';
import 'support/mem_store.dart';

const wallet = 'history wallet phrase';
final paid = '1' * 64, got = '2' * 64, board = '3' * 64;

Map<String, dynamic> tx(String id, String kind, String atoms, {int? height, int? ts}) => {
      'id': id,
      'h': height,
      'ts': ts == null ? null : '$ts',
      'k': kind,
      'f': '0',
      'fa': '',
      'd': [
        {'a': 'ab' * 32, 'v': atoms}
      ],
    };

/// Every text on the screen.
String shown(WidgetTester t) => [
      for (final w in t.widgetList<Text>(find.byType(Text))) w.data ?? '',
    ].join('\n');

void main() {
  late AppStore before;

  setUp(() {
    before = AppStore.instance;
    AppStore.instance = MemStore({'ambra.mnemonic': wallet});
    SharedPreferences.setMockInitialValues({
      'ambra.cache.txs.${HiddenAssets.fingerprintOf(wallet)}': jsonEncode([
        tx(paid, 'outgoing', '-200000000', height: 4321, ts: 1790000000),
        tx(got, 'incoming', '300000000'),
        tx(board, 'outgoing', '-49799900000000', height: 4322, ts: 1790000100),
      ]),
      'ambra.leaves.boardTxids.${HiddenAssets.fingerprintOf(wallet)}': [board],
    });
  });

  tearDown(() async {
    AppStore.instance = before;
    await DevMode.instance.load();
  });

  Future<void> open(WidgetTester t, {required bool dev}) async {
    t.view
      ..physicalSize = const Size(600, 1600)
      ..devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await DevMode.instance.loadFor(wallet);
    await DevMode.instance.set(dev);
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: HistoryTab())));
    for (var i = 0; i < 5; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets('default mode: payments, without ids, blocks or the board', (t) async {
    await open(t, dev: false);
    expect(find.text(DefaultWords.rowSent), findsOneWidget);
    expect(find.text(DefaultWords.rowReceived), findsOneWidget);
    expect(find.text(DefaultWords.rowPending), findsOneWidget);
    expect(find.textContaining(RegExp(r'^2026-\d\d-\d\d \d\d:\d\d$')), findsOneWidget);
    final all = shown(t);
    expect(all, isNot(contains('111111')));
    expect(all, isNot(contains('222222')));
    expect(all, isNot(contains('333333')));
    expect(all, isNot(contains('497')), reason: 'the board is not money sent');
    expect(all, isNot(contains('block')));
    expect(find.text('OUT'), findsNothing);
    expect(find.text('IN'), findsNothing);

    await t.tap(find.text(DefaultWords.rowSent));
    await t.pumpAndSettle();
    final sheet = shown(t);
    expect(find.text(DefaultWords.rowSettled), findsOneWidget);
    expect(sheet, isNot(contains('block')));
    expect(find.textContaining(paid), findsNothing);
    for (final s in sheet.split('\n')) {
      expect(forbiddenIn(s), isEmpty, reason: s);
    }
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('developer mode: every transaction, with its id and block', (t) async {
    await open(t, dev: true);
    for (final id in [paid, got, board]) {
      expect(find.text('${id.substring(0, 12)}…'), findsOneWidget);
    }
    expect(find.text('block 4321'), findsOneWidget);
    expect(find.text('block 4322'), findsOneWidget);
    expect(find.text('OUT'), findsNWidgets(2));
    await t.pumpWidget(const SizedBox.shrink());
  });
}
