import 'dart:convert';
import 'dart:io';
import 'package:ambra/src/data/user_onchain.dart';
import 'package:ambra/src/data/config.dart';
import 'package:ambra/src/data/default_words.dart';
import 'package:ambra/src/data/dev_mode.dart';
import 'package:ambra/src/data/leaf_service.dart';
import 'package:ambra/src/data/pending_sends.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:ambra/src/screens/send_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class SendCore implements RustLibApi {
  @override
  dynamic noSuchMethod(Invocation i) {
    if (i.memberName == #crateApiArkBtcArkKindOf) return 'onchain';
    throw StateError('Unexpected core call: ${i.memberName}');
  }
}

void main() {
  setUpAll(() => RustLib.initMock(api: SendCore()));
  for (final outcome in ['sync', 'settle_first', 'balance', 'quote', 'early']) {
    test('pending bring handles $outcome errors cleanly', () async {
      SharedPreferences.setMockInitialValues({});
      await DevMode.instance.loadFor('pending-bring');
      await DevMode.instance.set(false);
      final s = LeafService.instance;
      final oldOpen = s.open, oldInfo = s.info, oldBalance = s.balance;
      s.open = true;
      s.info = {'server_info': {'assets': [{'asset': 'X', 'min_leaf': '100'}]}};
      var live = false, boarded = false, failed = false, sent = false;
      final calls = <String>[];
      LeafService.debugLibrary = (cmd, raw) async {
        calls.add(cmd);
        if (outcome == 'early' && cmd == 'board_quote' || outcome == 'quote' && cmd == 'send_quote') {
          throw StateError('raw leaf board failure');
        }
        if (boarded && cmd == outcome && !failed) {
          failed = true;
          throw StateError('temporary read failure');
        }
        Object answer = {};
        if (cmd == 'balance') answer = {'sequentia_onchain': {'X': '1000'}, 'arca': {'X': {'live': live ? '1000' : '0'}}};
        if (cmd == 'board_quote') answer = {'fee': {'asset': 'X', 'amount': '10'}};
        if (cmd == 'board') { boarded = true; live = outcome == 'quote'; }
        if (cmd == 'settle_first' || cmd == 'sync' && failed) live = true;
        if (cmd == 'send_quote') answer = {'fee': '10'};
        if (cmd == 'send') { sent = true; answer = {'transfer': 'paid'}; }
        return jsonEncode({'result': answer});
      };
      addTearDown(() { LeafService.debugLibrary = null; s.open = oldOpen; s.info = oldInfo; s.balance = oldBalance; });
      final payment = s.payPending('send', {'asset': 'X', 'amount': '500', 'request': 'recipient'},
        kind: 'code', asset: 'X', atoms: BigInt.from(500), to: 'recipient',
        bring: BringPlan(want: BigInt.from(600), margin: BigInt.from(50), minutes: 1));
      if (outcome == 'early' || outcome == 'quote') {
        await expectLater(payment.timeout(const Duration(seconds: 5)), throwsA(isA<BringRefusal>().having((e) => e.reason, 'clean reason', DefaultWords.bringRefused)));
        expect(sent, false);
        if (outcome == 'early') { expect(boarded, false); expect(calls, isNot(contains('sync'))); }
      } else {
        await payment;
        expect(failed, true);
        expect(sent, true);
      }
    });
  }
  test(
    'moving sends resume with their original fee bound; asking sends never repeat',
    () {
      final store = MapPendingStore();
      final now = DateTime.now();
      putPending(store, 'A', {
        'id': 'move',
        'state': 'moving',
        'at': now.millisecondsSinceEpoch,
        'bringAsked': true,
        'bringFee': '10',
        'bringBound': '80',
      });
      putPending(store, 'A', {
        'id': 'asked',
        'state': 'asking',
        'at': now.millisecondsSinceEpoch,
      });
      final r = takePending(store, 'A', now);
      expect(r.resume.single['bringBound'], '80');
      expect(r.resume.single['bringAsked'], true);
      expect(r.dropped.single['id'], 'asked');
      expect(takePending(store, 'B', now).resume, isEmpty);
    },
  );
  test('bring refusals retain their type through payment retries', () async {
    final refusal = BringFeeMoved(BigInt.from(10));
    await expectLater(payThroughRelease('send', {}, run: (_, _) async => throw refusal), throwsA(same(refusal)));
  });
  test('bring refusals use only the default vocabulary', () {
    for (final reason in ['busy', 'unserved', 'wallet-changed', 'fee-moved', 'board failed', 'leaf error']) {
      final text = bringRefusalText(BringRefusal(reason));
      expect(text, DefaultWords.bringRefused);
      for (final word in DefaultWords.forbidden) {
        expect(RegExp('\\b${RegExp.escape(word)}\\b', caseSensitive: false).hasMatch(text), false);
      }
    }
    expect(bringRefusalText(const BringLate()), DefaultWords.bringLate);
    expect(bringRefusalText(BringFeeMoved(BigInt.one)), DefaultWords.feeMoved);
  });
  for (final costly in [false, true]) {
    testWidgets('receive-code bring-in review and payment; fee rises $costly', (
      t,
    ) async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      await DevMode.instance.loadFor('send-bring');
      await DevMode.instance.set(false);
      final s = LeafService.instance;
      final oldOpen = s.open, oldJoined = s.joined;
      final oldInfo = s.info, oldBalance = s.balance;
      final calls = <String>[];
      var live = false;
      var boardQuotes = 0;
      var sendQuotes = 0;
      final asset = SeqAssets.policy;
      final vectors =
          jsonDecode(File('test/pay_code_vectors.json').readAsStringSync())
              as Map;
      s.open = true;
      s.joined = true;
      s.info = Map<String, dynamic>.from(vectors['info'] as Map);
      s.info!['server_info'] = {
        'assets': [
          {'asset': asset, 'min_leaf': '1000'},
        ],
      };
      s.balance = {
        'held': {asset: '0'},
      };
      LeafService.debugLibrary = (cmd, raw) async {
        calls.add(cmd);
        final a = jsonDecode(raw) as Map;
        Object answer = {};
        switch (cmd) {
          case 'balance':
            answer = {
              'sequentia_onchain': {asset: live ? '0' : '1000000000'},
              'arca': {
                asset: {'live': live ? '100000070' : '0'},
              },
              'held': {asset: live ? '100000070' : '0'},
            };
          case 'board_quote':
            boardQuotes++;
            answer = {
              'fee': {'asset': asset, 'amount': boardQuotes >= 3 ? '5' : '10'},
            };
          case 'board':
            answer = {'board': 'b', 'value': a['amount']};
            live = true;
          case 'send_quote':
            sendQuotes++;
            answer = {'fee': costly && sendQuotes >= 2 ? '100' : '10'};
          case 'send':
            answer = {'transfer': 'paid'};
          case 'coins':
          case 'participations':
          case 'channels':
            answer = [];
          case 'settle_first':
            answer = {'ready': true};
        }
        return jsonEncode({'result': answer});
      };
      sendSyncForTest = () async => core.WalletSync(
        tipHeight: 1,
        tipHash: '',
        nextIndex: 0,
        balances: [core.AssetBalance(assetId: asset, atoms: '1000000000')],
        largestCoins: [],
      );
      addTearDown(() {
        LeafService.debugLibrary = null;
        sendSyncForTest = null;
        s.open = oldOpen;
        s.joined = oldJoined;
        s.info = oldInfo;
        s.balance = oldBalance;
      });
      await t.pumpWidget(const MaterialApp(home: Scaffold(body: SendTab())));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('send-asset-picker')));
      await t.pumpAndSettle();
      await t.tap(find.text('tSEQ').last);
      await t.pumpAndSettle();
      await t.enterText(
        find.byType(TextField).at(0),
        vectors['cases'][0]['library'] as String,
      );
      await t.pumpAndSettle();
      await t.ensureVisible(find.byKey(const Key('send-max')));
      await t.tap(find.byKey(const Key('send-max')));
      await t.pumpAndSettle();
      expect(t.widget<TextField>(find.byType(TextField).at(1)).controller!.text, '9.9999992');
      expect(calls, isNot(contains('board')));
      boardQuotes = 0;
      await t.enterText(find.byType(TextField).at(1), '1');
      await t.ensureVisible(find.byKey(const Key('send-review')));
      await t.tap(find.byKey(const Key('send-review')));
      await t.pumpAndSettle();
      expect(find.textContaining('At most'), findsOneWidget);
      expect(calls, isNot(contains('board')));
      await t.tap(find.byKey(const Key('send-code-confirm')));
      await t.pumpAndSettle();
      expect(calls.where((c) => c == 'board'), hasLength(1));
      expect(calls.contains('send'), !costly);
      if (costly) {
        expect(find.textContaining(DefaultWords.feeMoved), findsOneWidget);
        expect(find.byKey(const Key('send-code-confirm')), findsOneWidget);

      }
      await t.pumpWidget(const SizedBox());
    });
  }
}
