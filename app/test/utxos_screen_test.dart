// The UTXO view: what it lists, what a consolidation shows before it is sent, and what stops it.

import 'dart:async';

import 'package:ambra/src/data/utxos.dart';
import 'package:ambra/src/rust/api/utxos.dart' as core;
import 'package:ambra/src/screens/utxos_screen.dart';
import 'package:ambra/src/widgets/widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

core.WalletUtxo _u(int i, int sats, {bool confirmed = true, String asset = '', bool change = false, bool blinded = false}) => core.WalletUtxo(
    txid: i.toRadixString(16).padLeft(64, '0'), vout: 0, asset: asset, value: '$sats', address: 'tb1qexampleaddress${i.toString().padLeft(20, '0')}',
    confirmed: confirmed, blinded: blinded, change: change, index: i);

core.Consolidation _c({String? refused, int joined = 9, int waiting = 0, int small = 0, int more = 0}) => core.Consolidation(
    refused: refused, hex: 'beef', txid: 'aa', address: 'tb1qnewaddressofthewallet0000000000abcdef', joined: joined, fee: '1308', out: '88692', waiting: waiting, small: small, more: more);

class _Source extends UtxoSource {
  _Source({this.list, this.made});
  List<core.WalletUtxo>? list;
  core.Consolidation? made;
  bool ok = true, paying = false;
  Object? fails;
  final sent = <String>[];
  Completer<void>? gate;
  @override
  Future<List<core.WalletUtxo>> btc() async => list ?? (throw Exception('HTTP 502'));
  @override
  Future<List<core.WalletUtxo>> sequentia() async => [_u(90, 500000000, asset: 'ab' * 32), _u(91, 100000000, asset: 'ab' * 32, blinded: true)];
  @override
  BigInt arkSats() => BigInt.from(12345);
  @override
  bool swapPaying() => paying;
  @override
  Future<core.Consolidation> plan() async => made ?? _c();
  @override
  Future<bool> authorize() async => ok;
  @override
  Future<String> send(String hex) async {
    sent.add(hex);
    await gate?.future;
    if (fails != null) throw fails!;
    return 'aa';
  }
}

void main() {
  final nine = [for (var i = 1; i <= 9; i++) _u(i, 10000, change: i == 9)];

  Future<void> open(WidgetTester t, _Source s) async {
    t.view.physicalSize = const Size(1080, 4200);
    t.view.devicePixelRatio = 2.5;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(home: UtxosScreen(source: s)));
    await t.pumpAndSettle();
  }

  bool enabled(WidgetTester t) => t.widget<PrimaryButton>(find.byKey(const Key('utxos-consolidate'))).onPressed != null;
  Future<void> press(WidgetTester t) async {
    await t.tap(find.byKey(const Key('utxos-consolidate')));
    await t.pumpAndSettle();
  }

  String? note(WidgetTester t) => find.byKey(const Key('utxos-note')).evaluate().isEmpty ? null : t.widget<Text>(find.byKey(const Key('utxos-note'))).data;

  testWidgets('every UTXO with its address, then one transaction, sent once', (t) async {
    final s = _Source(list: nine, made: _c(waiting: 1))..gate = Completer();
    await open(t, s);
    expect(find.text('9 UTXOs · 0.0009 BTC'), findsOneWidget);
    expect(find.text('Receiving address 2'), findsOneWidget);
    expect(find.text('Change address 10'), findsOneWidget);
    expect(find.textContaining('0.00012345 BTC in the Ark, as VTXOs'), findsOneWidget);
    expect(s.sent, isEmpty);
    await press(t);
    expect(find.text('Consolidate 9 UTXOs into one'), findsOneWidget);
    expect(find.text('0.00001308 BTC'), findsOneWidget);
    expect(find.text('0.00088692 BTC in one UTXO'), findsOneWidget);
    expect(find.text('1 UTXO still waiting for confirmation'), findsOneWidget);
    expect(s.sent, isEmpty);
    await t.tap(find.byKey(const Key('utxos-consolidate')));
    await t.tap(find.byKey(const Key('utxos-consolidate')), warnIfMissed: false);
    await t.pump();
    s.gate!.complete();
    await t.pumpAndSettle();
    expect(s.sent, ['beef']);
    expect(note(t), 'Sent. Your 9 UTXOs become one with the next Bitcoin confirmation.');
  });

  testWidgets('Cancel goes back to the list and sends nothing', (t) async {
    final s = _Source(list: nine);
    await open(t, s);
    await press(t);
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    expect(find.text('Bitcoin'), findsOneWidget);
    expect(s.sent, isEmpty);
  });

  testWidgets('nothing to consolidate, an explorer that does not answer, a swap about to pay: said, and the button is off', (t) async {
    for (final (s, why) in [
      (_Source(list: [_u(1, 5000)]), UtxoWords.one),
      (_Source(list: [_u(1, 5000), _u(2, 5000, confirmed: false)]), UtxoWords.one),
      (_Source(), UtxoWords.notRead),
      (_Source(list: nine)..paying = true, UtxoWords.swap),
    ]) {
      await t.pumpWidget(const SizedBox());
      await open(t, s);
      expect(note(t), why);
      expect(enabled(t), isFalse);
    }
    await t.pumpWidget(const SizedBox());
    await open(t, _Source(list: nine, made: _c(refused: 'small')));
    await press(t);
    expect(note(t), UtxoWords.small);
    expect(find.text('Consolidate 9 UTXOs into one'), findsNothing);
  });

  testWidgets('a swap that starts meanwhile, no authorisation, a refusal: nothing goes, and it can be tried again', (t) async {
    final s = _Source(list: nine);
    await open(t, s);
    await press(t);
    s.paying = true;
    await press(t);
    expect(note(t), UtxoWords.swap);
    s
      ..paying = false
      ..ok = false;
    await press(t);
    expect(note(t), UtxoWords.auth);
    expect(s.sent, isEmpty);
    s
      ..ok = true
      ..fails = Exception('bad-txns-inputs-missingorspent');
    await press(t);
    expect(note(t), startsWith('Not sent: A UTXO this transaction spends has already been spent'));
    s.fails = null;
    await press(t);
    expect(s.sent.length, 2);
    expect(note(t), startsWith('Sent.'));
  });
}
