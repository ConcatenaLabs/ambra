// The faucet pays BTC on the Bitcoin ark when the wallet gives it a receive code carrying its ark
// address, as the web wallet's requestFaucetBtc does: on the chain it pays its smallest tier, which
// can be the ark's least board, and less the board's fee that BTC could never move into the ark
// where trades and payments in seconds take BTC from.
//
//   cd app && flutter test test/faucet_btc_test.dart

import 'dart:async';
import 'dart:convert';

import 'package:ambra/src/data/api_client.dart';
import 'package:ambra/src/data/ark_btc_service.dart';
import 'package:ambra/src/data/default_words.dart';
import 'package:ambra/src/data/pay_code.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:ambra/src/screens/faucet_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FaucetBtcCore implements RustLibApi {
  _FaucetBtcCore({required this.address, required this.arkAddress});
  final String address;
  final String arkAddress;
  Completer<void> syncStarted = Completer<void>();
  Completer<void> syncGate = Completer<void>();
  int syncCalls = 0;
  int balanceCalls = 0;

  @override
  dynamic noSuchMethod(Invocation i) {
    switch (i.memberName) {
      case #crateApiReceiveAddressAt:
        return Future.value(core.AddressInfo(address: address, index: 0));
      case #crateApiArkBtcArkAddress:
        return Future.value(jsonEncode({'address': arkAddress}));
      case #crateApiArkBtcArkSync:
        syncCalls++;
        if (!syncStarted.isCompleted) syncStarted.complete();
        return syncGate.future.then((_) => '{}');
      case #crateApiArkBtcArkBalance:
        balanceCalls++;
        return Future.value('{"spendable":"50000"}');
    }
    throw StateError('Unexpected core call: ${i.memberName}');
  }
}

void main() {
  const addr = 'tb1qxm8zewmgn4n8a9xp7s8yt3lqjdz568gtxennx8';
  const ark = 'tark1pnglpcr3qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq';

  test('with an ark address: a code the faucet reads both from, the ark first', () {
    final to = faucetBtcTo(addr, ark);
    final c = PayCode.read(to)!;
    expect(c.address, addr);
    expect(c.ark, ark);
  });

  test('without one: the chain address as it is', () {
    expect(faucetBtcTo(addr, null), addr);
    expect(faucetBtcTo(addr, ''), addr);
  });

  // ambra#279: BTC the faucet paid on the ark is said to have arrived only once the ark wallet has
  // synced, so its figure agrees with the words.
  testWidgets('the faucet screen syncs the ark wallet before saying BTC arrived', (t) async {
    final fakeCore = _FaucetBtcCore(address: addr, arkAddress: ark);
    RustLib.initMock(api: fakeCore);
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({'ambra.mnemonic': 'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about'});
    String? postedAddress;
    var arkPaid = true;
    final arkSvc = ArkBtcService.instance;
    final oldOpen = arkSvc.open, oldBalance = arkSvc.balance;
    arkSvc.open = true;
    addTearDown(() {
      arkSvc.open = oldOpen;
      arkSvc.balance = oldBalance;
    });

    MockClient makeClient() => MockClient((req) async {
          if (req.method == 'GET' && req.url.path.endsWith('/claimed')) {
            return http.Response(jsonEncode({'claimed': []}), 200);
          }
          if (req.method == 'POST') {
            final body = jsonDecode(req.body) as Map<String, dynamic>;
            postedAddress = body['address'] as String?;
            return http.Response(
              jsonEncode({'amount': '0.0005', 'asset': 'BTC', 'txid': 'tx1', 'ark': arkPaid}),
              200,
            );
          }
          return http.Response('{}', 404);
        });

    await http.runWithClient(() async {
      await t.pumpWidget(const MaterialApp(home: FaucetScreen()));
      await t.pumpAndSettle();

      await t.tap(find.byKey(const Key('faucet-BTC')));
      await t.pump();
      await t.pump();

      try {
        expect(fakeCore.syncStarted.isCompleted, isTrue,
            reason: 'faucet screen must start ark sync before reporting arrival');
        expect(postedAddress, faucetBtcTo(addr, ark));
        expect(fakeCore.syncCalls, 1);
        // While ark sync is still in flight, the screen must NOT say BTC has arrived yet.
        expect(find.text(DefaultWords.received('0.0005', 'BTC')), findsNothing);
      } finally {
        if (!fakeCore.syncGate.isCompleted) fakeCore.syncGate.complete();
        await t.pumpAndSettle();
      }
      expect(fakeCore.balanceCalls, greaterThanOrEqualTo(1));
      expect(find.text(DefaultWords.received('0.0005', 'BTC')), findsOneWidget);

      // When the faucet pays on-chain (ark: false), ark sync is not called and block message shows.
      arkPaid = false;
      fakeCore.syncCalls = 0;
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpWidget(const MaterialApp(home: FaucetScreen()));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('faucet-BTC')));
      await t.pumpAndSettle();
      expect(fakeCore.syncCalls, 0);
      expect(find.text('The faucet sent 0.0005 BTC. It arrives after a Bitcoin block.'), findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
    }, makeClient);
  });
}
