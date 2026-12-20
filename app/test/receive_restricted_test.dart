import 'dart:async';
import 'package:ambra/src/data/api_client.dart';
import 'package:ambra/src/widgets/restricted_receive_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final assets = [
    for (final ticker in ['ONE', 'TWO'])
      OpenAmpAsset(id: ticker, ticker: ticker, name: ticker, precision: 8),
  ];
  Widget card(
    List<OpenAmpAsset> list,
    Future<String?> Function(String) fetch, {
    void Function(String)? copy,
  }) => MaterialApp(
    home: Scaffold(
      body: SingleChildScrollView(
        child: RestrictedReceiveCard(
          aid: 'account-id',
          assets: list,
          depositAddress: fetch,
          copy: copy ?? (_) {},
        ),
      ),
    ),
  );

  testWidgets('multiple assets select their own deposit address and copy it', (
    tester,
  ) async {
    final copied = <String>[];
    await tester.pumpWidget(
      card(assets, (id) async => 'deposit-$id', copy: copied.add),
    );
    await tester.pumpAndSettle();
    expect(find.text('deposit-ONE'), findsOneWidget);
    await tester.tap(find.byKey(const Key('restricted-asset-picker')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('TWO').last);
    await tester.pumpAndSettle();
    expect(find.text('Deposit address for TWO'), findsOneWidget);
    expect(find.text('deposit-TWO'), findsOneWidget);
    expect(find.text('deposit-ONE'), findsNothing);
    await tester.tap(find.text('Copy').last);
    expect(copied, ['deposit-TWO']);
  });

  testWidgets('single asset needs no picker; account alone also works', (
    tester,
  ) async {
    await tester.pumpWidget(card([assets.first], (id) async => 'deposit-$id'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('restricted-asset-picker')), findsNothing);
    expect(find.text('deposit-ONE'), findsOneWidget);
    await tester.pumpWidget(card([], (id) async => 'unused'));
    await tester.pumpAndSettle();
    expect(find.text('account-id'), findsOneWidget);
    expect(find.text('deposit-ONE'), findsNothing);
  });

  testWidgets('late responses and failed loads never show the wrong address', (
    tester,
  ) async {
    final first = Completer<String?>(), second = Completer<String?>();
    await tester.pumpWidget(
      card(assets, (id) => id == 'ONE' ? first.future : second.future),
    );
    await tester.tap(find.byKey(const Key('restricted-asset-picker')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('TWO').last);
    await tester.pumpAndSettle();
    first.complete('wrong-address');
    await tester.pump();
    expect(find.text('wrong-address'), findsNothing);
    second.completeError(Exception('offline'));
    await tester.pumpAndSettle();
    expect(
      find.text('Deposit address unavailable. Try again.'),
      findsOneWidget,
    );
    expect(find.text('Copy'), findsOneWidget); // account only
    expect(tester.takeException(), isNull);
  });
}
