// A BTC payment out of the ark is reviewed with its fee, and made only on what was reviewed.

import 'dart:async';

import 'package:ambra/src/data/ark_btc_service.dart';
import 'package:ambra/src/data/btc_lightning.dart' show decodeBtcInvoice;
import 'package:ambra/src/data/default_words.dart';
import 'package:ambra/src/data/dev_mode.dart';
import 'package:ambra/src/data/wallet_cache.dart';
import 'package:ambra/src/data/config.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:ambra/src/screens/send_screen.dart';
import 'package:ambra/src/widgets/ln_cards.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _cs = 'qpzry9x8gf2tvdw0s3jn54khce6mua7l';

/// A testnet invoice (1000 sats unless [hrp] says otherwise) that reads and checksums, its
/// payment hash all zeroes.
String _invoice([String hrp = 'lntb10u']) {
  int polymod(List<int> values) {
    var chk = 1;
    for (final v in values) {
      final top = chk >> 25;
      chk = ((chk & 0x1ffffff) << 5) ^ v;
      for (var i = 0; i < 5; i++) {
        if ((top >> i) & 1 == 1) chk ^= const [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3][i];
      }
    }
    return chk;
  }

  final data = [...List.filled(7, 0), 1, 1, 20, ...List.filled(52, 0), ...List.filled(104, 0)];
  final expanded = [...hrp.codeUnits.map((c) => c >> 5), 0, ...hrp.codeUnits.map((c) => c & 31)];
  final check = polymod([...expanded, ...data, 0, 0, 0, 0, 0, 0]) ^ 1;
  return '${hrp}1${[...data, for (var i = 0; i < 6; i++) (check >> (5 * (5 - i))) & 31].map((v) => _cs[v]).join()}';
}

const _onchain = 'tb1qexampleexampleexampleexampleexampleexample';
const _arkAddress = 'tark1exampleexampleexample';

/// An own Lightning channel able to send [sats] of BTC.
Map _channel(int sats) =>
    {'node_key': 'own', 'chain': 'btc', 'state': 'CHANNELD_NORMAL', 'active': true, 'spendable_units': '$sats'};

class _ArkCore implements RustLibApi {
  final calls = <String>[];
  Future<String> Function() payFee = () async => '{"fee":"3","gross":"1003","max_route_delay":40}';
  Future<String> Function() offboardFee = () async => '{"fee":"250","gross":"1250","vtxos":1}';
  Future<String> Function() pay = () async => '{"state":"complete","preimage":"00"}';
  Future<String> Function() send = () async => '{"kind":"sent"}';
  Future<String> Function() payStatus = () async => '{"state":"complete"}';

  @override
  dynamic noSuchMethod(Invocation i) {
    final a = i.namedArguments;
    switch (i.memberName) {
      case #crateApiArkBtcArkKindOf:
        final d = a[#destination] as String;
        return d.startsWith('lntb') ? 'lightning' : (d.startsWith('tark') ? 'ark' : 'onchain');
      case #crateApiArkBtcArkPayFee:
        calls.add('payFee ${a[#sats]}');
        return payFee();
      case #crateApiArkBtcArkOffboardFee:
        calls.add('offboardFee ${a[#destination]} ${a[#sats]}');
        return offboardFee();
      case #crateApiArkBtcArkPay:
        calls.add('pay max ${a[#maxFeeSats]}');
        return pay();
      case #crateApiArkBtcArkSend:
        calls.add('send ${a[#destination]} ${a[#sats]}');
        return send();
      case #crateApiArkBtcArkPayStatus:
        return payStatus();
      case #crateApiArkBtcArkClose:
        return null;
      case #crateApiArkBtcArkBalance:
        return Future.value('{"spendable":"100000"}');
    }
    throw StateError('Unexpected core call: ${i.memberName}');
  }
}

void main() {
  final fake = _ArkCore();
  setUpAll(() => RustLib.initMock(api: fake));

  final ark = ArkBtcService.instance;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await DevMode.instance.loadFor('ark fee wallet');
    await DevMode.instance.set(false);
    fake.calls.clear();
    fake.payFee = () async => '{"fee":"3","gross":"1003","max_route_delay":40}';
    fake.offboardFee = () async => '{"fee":"250","gross":"1250","vtxos":1}';
    fake.pay = () async => '{"state":"complete","preimage":"00"}';
    fake.send = () async => '{"kind":"sent"}';
    fake.payStatus = () async => '{"state":"complete"}';
    final oldOpen = ark.open, oldBalance = ark.balance;
    addTearDown(() {
      ark.open = oldOpen;
      ark.balance = oldBalance;
    });
    ark.open = true;
    ark.balance = {'spendable': '100000'};
    sendSyncForTest = () async =>
        core.WalletSync(tipHeight: 1, tipHash: '', nextIndex: 0, balances: [], largestCoins: []);
  });
  tearDown(() {
    sendSyncForTest = null;
    sendBtcSyncForTest = null;
    sendLnChannelsForTest = null;
  });

  Future<void> review(WidgetTester t, String destination, {String amount = '0.00001'}) async {
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: SendTab())));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField).at(0), destination);
    await t.enterText(find.byType(TextField).at(1), amount);
    await t.ensureVisible(find.byKey(const Key('send-review')));
    await t.tap(find.byKey(const Key('send-review')));
    await t.pumpAndSettle();
  }

  String? feeRow(WidgetTester t) {
    final row = find.byKey(const Key('send-btc-fee'));
    return row.evaluate().isEmpty ? null : t.widget<Text>(row).data;
  }

  Future<void> done(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pumpAndSettle();
  }

  Future<void> confirm(WidgetTester t) async {
    await t.tap(find.byKey(const Key('send-btc-confirm')));
    await t.pumpAndSettle();
  }

  test('quotes read the fee, and whether coins were found to pay it', () {
    expect(ArkBtcService.payQuoteOf({'fee': '3'}), (fee: BigInt.from(3), payable: true));
    expect(ArkBtcService.offboardQuoteOf({'fee': 250, 'vtxos': 2}), (fee: BigInt.from(250), payable: true));
    expect(ArkBtcService.offboardQuoteOf({'fee': '250', 'vtxos': 0}), (fee: BigInt.from(250), payable: false));
    for (final bad in [<String, dynamic>{}, {'fee': 'x'}, {'fee': '-1'}]) {
      expect(() => ArkBtcService.payQuoteOf(bad), throwsFormatException);
      expect(() => ArkBtcService.offboardQuoteOf(bad), throwsFormatException);
    }
    expect(ArkBtcService.feeRefused("refused: the payment's fee of 9 sat is more than the 3 allowed"), isTrue);
    expect(ArkBtcService.feeRefused('no route'), isFalse);
    expect(decodeBtcInvoice(_invoice())['sats'], BigInt.from(1000));
  });

  test('a payment to another wallet of the ark is quoted as free, with nothing asked', () async {
    expect(await ark.quote('ark', _arkAddress, BigInt.from(5)), (fee: BigInt.zero, payable: true));
    expect(fake.calls, isEmpty);
  });

  testWidgets('an invoice is reviewed with its fee and held to it', (t) async {
    final invoice = _invoice();
    await review(t, invoice);
    expect(feeRow(t), DefaultWords.fee('0.00000003', 'BTC'));
    expect(fake.calls, ['payFee 1000']);
    await confirm(t);
    expect(fake.calls, ['payFee 1000', 'pay max 3']);
    await done(t);
  });

  testWidgets('a Bitcoin address is reviewed with the fee of taking it out', (t) async {
    await review(t, _onchain);
    expect(feeRow(t), DefaultWords.fee('0.0000025', 'BTC'));
    expect(fake.calls, ['offboardFee $_onchain 1000']);
    await confirm(t);
    expect(fake.calls.last, 'send $_onchain 1000');
    await done(t);
  });

  testWidgets('an address of the ark is reviewed as free', (t) async {
    await review(t, _arkAddress);
    expect(feeRow(t), DefaultWords.noFees);
    expect(fake.calls, isEmpty);
    await confirm(t);
    expect(fake.calls, ['send $_arkAddress 1000']);
    await done(t);
  });

  testWidgets('cancel pays nothing', (t) async {
    await review(t, _onchain);
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    expect(fake.calls, ['offboardFee $_onchain 1000']);
    await done(t);
  });

  testWidgets('a fee that moved since the review is shown again before anything is paid', (t) async {
    var fee = 3;
    fake.payFee = () async => '{"fee":"$fee","gross":"${1000 + fee}","max_route_delay":40}';
    await review(t, _invoice());
    fee = 9;
    fake.pay = () async => throw "refused: the payment's fee of 9 sat is more than the 3 allowed";
    await confirm(t);
    expect(find.text(DefaultWords.feeChanged), findsOneWidget);
    expect(feeRow(t), DefaultWords.fee('0.00000009', 'BTC'));
    fake.pay = () async => '{"state":"complete"}';
    await confirm(t);
    expect(fake.calls, ['payFee 1000', 'pay max 3', 'payFee 1000', 'pay max 9']);
    await done(t);
  });

  testWidgets('an invoice whose fee the ark cannot also cover says the most it can send', (t) async {
    ark.balance = {'spendable': '1002'};
    await review(t, _invoice());
    expect(find.byKey(const Key('send-btc-confirm')), findsNothing);
    expect(find.text(DefaultWords.btcUpTo('0.00000999')), findsOneWidget);
    await done(t);
  });

  testWidgets('an amount and fee that just fit are reviewed', (t) async {
    ark.balance = {'spendable': '1250'};
    await review(t, _onchain);
    expect(feeRow(t), DefaultWords.fee('0.0000025', 'BTC'));
    await done(t);
  });

  for (final vtxos in [1, 0]) {
    testWidgets('an address the ark cannot pay with its fee (coins $vtxos), nor the chain', (t) async {
      // With coins found the balance is a sat short; with none the ark cannot make it at all.
      ark.balance = {'spendable': vtxos == 1 ? '1249' : '100000'};
      fake.offboardFee = () async => '{"fee":"250","gross":"1250","vtxos":$vtxos}';
      sendBtcSyncForTest = () async => const core.BtcBalance(balanceSats: '0', externalNext: 0, changeNext: 0);
      await review(t, _onchain);
      expect(find.byKey(const Key('send-btc-confirm')), findsNothing);
      expect(find.text(vtxos == 1 ? DefaultWords.btcUpTo('0.00000999') : DefaultWords.couldNotSend), findsOneWidget);
      await done(t);
    });
  }

  testWidgets('a quote that fails shows no review: an invoice own Lightning covers is paid there', (t) async {
    sendLnChannelsForTest = [_channel(1000)];
    fake.payFee = () async => throw 'server away';
    await review(t, _invoice());
    expect(find.byKey(const Key('send-btc-confirm')), findsNothing);
    expect(find.byType(LnPayScreen), findsOneWidget);
    expect(fake.calls, ['payFee 1000']);
    await done(t);
  });

  for (final held in [<Map>[], [_channel(999)]]) {
    testWidgets('a quote that fails refuses an invoice own Lightning cannot cover ($held)', (t) async {
      sendLnChannelsForTest = held;
      fake.payFee = () async => throw 'server away';
      await review(t, _invoice());
      expect(find.text(DefaultWords.couldNotSend), findsOneWidget);
      expect(find.byType(LnPayScreen), findsNothing);
      await done(t);
    });
  }

  testWidgets('an asset changed while quoting drops the review', (t) async {
    final answer = Completer<String>();
    fake.offboardFee = () => answer.future;
    sendSyncForTest = () async => core.WalletSync(
        tipHeight: 1,
        tipHash: '',
        nextIndex: 0,
        balances: [core.AssetBalance(assetId: SeqAssets.policy, atoms: '100000000')],
        largestCoins: []);
    await review(t, _onchain);
    await t.tap(find.byKey(const ValueKey('send-asset-picker')));
    await t.pumpAndSettle();
    await t.tap(find.text(SeqAssets.labelFor(SeqAssets.policy).ticker).last);
    await t.pumpAndSettle();
    answer.complete('{"fee":"250","gross":"1250","vtxos":1}');
    await t.pumpAndSettle();
    expect(find.byKey(const Key('send-btc-confirm')), findsNothing);
    await done(t);
  });

  String field(WidgetTester t, int i) => t.widget<TextField>(find.byType(TextField).at(i)).controller!.text;
  void setAmount(WidgetTester t, String v) => t.widget<TextField>(find.byType(TextField).at(1)).controller!.text = v;

  testWidgets('a form changed under the review is not paid', (t) async {
    await review(t, _onchain);
    setAmount(t, '0.00002');
    await confirm(t);
    expect(fake.calls, ['offboardFee $_onchain 1000']);
    await done(t);
  });

  testWidgets('a form changed while paying is not quoted again', (t) async {
    final answer = Completer<String>();
    fake.pay = () => answer.future;
    await review(t, _invoice());
    await t.tap(find.byKey(const Key('send-btc-confirm')));
    await t.pump();
    setAmount(t, '0.00002');
    answer.completeError("refused: the payment's fee of 9 sat is more than the 3 allowed");
    await t.pumpAndSettle();
    expect(find.text(DefaultWords.couldNotSend), findsOneWidget);
    expect(find.byKey(const Key('send-btc-confirm')), findsNothing);
    expect(fake.calls, ['payFee 1000', 'pay max 3']);
    await done(t);
  });

  for (final (name, destination, error) in <(String, String?, String?)>[
    ('an invoice paid', null, null),
    ('an invoice refused', null, 'no route'),
    ('an invoice refused for its fee', null, "refused: the payment's fee of 9 sat is more than the 3 allowed"),
    ('an address paid', _onchain, null),
    ('an address refused', _onchain, 'no route'),
    ('an ark address refused', _arkAddress, 'no route'),
  ]) {
    testWidgets('a wallet switched while paying hears nothing of $name', (t) async {
      sendLnChannelsForTest = [_channel(100000)];
      final answer = Completer<String>();
      fake.pay = () => answer.future;
      fake.send = () => answer.future;
      final to = destination ?? _invoice();
      await review(t, to);
      await t.tap(find.byKey(const Key('send-btc-confirm')));
      await t.pump();
      final calls = [...fake.calls];
      ark.stop();
      if (error == null) {
        answer.complete('{"state":"complete","kind":"sent"}');
      } else {
        answer.completeError(error);
      }
      await t.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);
      expect(find.byType(LnPayScreen), findsNothing);
      expect(find.byKey(const Key('send-btc-confirm')), findsNothing);
      expect(field(t, 0), to);
      expect(field(t, 1), '0.00001');
      expect(fake.calls, calls);
      expect(await WalletCache.loadLnHistory(), isEmpty);
      await done(t);
    });
  }

  testWidgets('a payment finishing after the screen is left is still in History', (t) async {
    final answer = Completer<String>();
    fake.send = () => answer.future;
    await review(t, _arkAddress);
    await t.tap(find.byKey(const Key('send-btc-confirm')));
    await t.pump();
    await t.pumpWidget(const SizedBox());
    answer.complete('{"kind":"sent"}');
    await t.pumpAndSettle();
    expect((await WalletCache.loadLnHistory()).single['rail'], 'ark');
  });

  testWidgets('a held payment is not reported to a wallet switched to meanwhile', (t) async {
    final status = Completer<String>();
    fake.pay = () async => '{"state":"pending"}';
    fake.payStatus = () => status.future;
    await review(t, _invoice());
    await confirm(t);
    ark.stop();
    ark.open = true;
    status.complete('{"state":"none"}');
    await t.pumpAndSettle();
    expect(find.text(DefaultWords.payCameBack), findsNothing);
    await done(t);
  });

  testWidgets('an invoice for zero is neither quoted nor reviewed by the ark', (t) async {
    await review(t, _invoice('lntb0u'));
    expect(find.byKey(const Key('send-btc-confirm')), findsNothing);
    expect(fake.calls, isEmpty);
    await done(t);
  });

  test('only a whole, positive count of coins makes an offboard payable', () {
    for (final vtxos in [1.5, 1.0, -1, '1', null]) {
      expect(ArkBtcService.offboardQuoteOf({'fee': '250', 'vtxos': vtxos}).payable, isFalse, reason: '$vtxos');
    }
  });

  for (final (name, invoice, spendable) in [('an address', false, '250'), ('an address', false, '200'), ('an invoice', true, '1002')]) {
    testWidgets('$name whose fee takes all of $spendable sat says so, never "up to 0"', (t) async {
      ark.balance = {'spendable': spendable};
      fake.payFee = () async => '{"fee":"2000"}';
      sendBtcSyncForTest = () async => const core.BtcBalance(balanceSats: '0', externalNext: 0, changeNext: 0);
      await review(t, invoice ? _invoice() : _onchain, amount: '0.000002');
      expect(find.text(DefaultWords.btcFeeShort), findsOneWidget);
      expect(find.textContaining('up to'), findsNothing);
      await done(t);
    });
  }

  testWidgets('an empty ark says nothing can be sent, never "up to 0"', (t) async {
    ark.balance = {'spendable': '0'};
    await review(t, _arkAddress);
    expect(find.text(DefaultWords.noBtcThisWay), findsOneWidget);
    expect(find.textContaining('up to'), findsNothing);
    await done(t);
  });

  for (final change in ['amount', 'wallet', 'screen']) {
    testWidgets('a quote answered after the $change changed reviews nothing', (t) async {
      final answer = Completer<String>();
      fake.offboardFee = () => answer.future;
      await review(t, _onchain);
      if (change == 'amount') {
        await t.enterText(find.byType(TextField).at(1), '0.00002');
      } else if (change == 'wallet') {
        ark.stop();
      } else {
        await t.pumpWidget(const SizedBox());
      }
      answer.complete('{"fee":"250","gross":"1250","vtxos":1}');
      await t.pumpAndSettle();
      expect(find.byKey(const Key('send-btc-confirm')), findsNothing);
      expect(fake.calls, ['offboardFee $_onchain 1000']);
      await done(t);
    });
  }
}
