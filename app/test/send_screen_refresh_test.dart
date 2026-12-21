import 'package:ambra/src/rust/frb_generated.dart';
import 'package:ambra/src/data/default_words.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:ambra/src/data/ark_btc_service.dart';
import 'package:ambra/src/data/config.dart';
import 'package:ambra/src/data/fee_asset_rule.dart';
import 'package:ambra/src/data/dev_mode.dart';
import 'package:ambra/src/data/leaf_service.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/screens/send_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _InvoiceCore implements RustLibApi {
  static int fundingReads = 0;
  @override
  dynamic noSuchMethod(Invocation i) {
    if (i.memberName == #crateApiArkBtcArkKindOf) {
      return (i.namedArguments[#destination] as String).toLowerCase().startsWith('lntb') ? 'lightning' : 'onchain';
    }
    if (i.memberName == #crateApiArkBtcArkPayFee) {
      return Future.value('{"fee":"3","gross":"1003","max_route_delay":40}');
    }
    if (i.memberName == #crateApiArkBtcArkOffboardFee) {
      return Future.value('{"fee":"250","gross":"1250","vtxos":1}');
    }
    if (i.memberName == #crateApiBtcConfirmed) fundingReads++;
    throw StateError('Unexpected core call: ${i.memberName}');
  }
}

void main() {
  setUpAll(() => RustLib.initMock(api: _InvoiceCore()));
  var reads = 0;
  var atoms = '1000000000';
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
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
  tearDown(() { sendSyncForTest = null; sendBtcSyncForTest = null; });

  testWidgets('an invoice with insufficient instant BTC never starts funding', (t) async {
    await DevMode.instance.loadFor('invoice shortage');
    await DevMode.instance.set(false);
    FlutterSecureStorage.setMockInitialValues({'ambra.mnemonic': '${'abandon ' * 11}about'});
    final ark = ArkBtcService.instance;
    final oldOpen = ark.open, oldBalance = ark.balance;
    addTearDown(() { ark.open = oldOpen; ark.balance = oldBalance; });
    ark.open = true;
    ark.balance = {'spendable': '0'};
    _InvoiceCore.fundingReads = 0;
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: SendTab())));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField).at(0), 'lntb10u1example');
    await t.enterText(find.byType(TextField).at(1), '0.00001');
    await t.ensureVisible(find.byKey(const Key('send-review')));
    await t.tap(find.byKey(const Key('send-review')));
    await t.pumpAndSettle();
    expect(find.text(DefaultWords.btcUpTo('0')), findsOneWidget);
    expect(find.byKey(const Key('send-btc-confirm')), findsNothing);
    expect(_InvoiceCore.fundingReads, 0);
    await t.pumpWidget(const SizedBox());
  });

  for (final dev in [false, true]) {
    for (final code in [false, true]) {
      for (final limit in [0, 999, 1000, 1001]) {
        testWidgets('invoice 1000 sats: limit $limit, code $code, developer $dev', (t) async {
          final ark = ArkBtcService.instance;
          final leaves = LeafService.instance;
          final oldOpen = ark.open;
          final oldBalance = ark.balance;
          final oldLeafOpen = leaves.open;
          final oldInfo = leaves.info;
          addTearDown(() async {
            ark.open = oldOpen;
            ark.balance = oldBalance;
            leaves.open = oldLeafOpen;
            leaves.info = oldInfo;
            await DevMode.instance.set(false);
          });
          await DevMode.instance.loadFor('invoice test');
          await DevMode.instance.set(dev);
          ark.open = true;
          ark.balance = {'spendable': '1000000'};
          leaves.open = true;
          leaves.info = {'server_info': {'lightning': {'bitcoin': {'node': {
            'max_payment': {'send': '$limit', 'receive': '999999'}
          }}}}};
          await t.pumpWidget(const MaterialApp(home: Scaffold(body: SendTab())));
          await t.pumpAndSettle();
          const inv = 'lntb10u1example';
          await t.enterText(find.byType(TextField).at(0), code ? 'bitcoin:tb1qexample?amount=0.00001&lightning=$inv' : inv);
          await t.enterText(find.byType(TextField).at(1), '0.00001');
          await t.ensureVisible(find.byKey(const Key('send-review')));
          await t.tap(find.byKey(const Key('send-review')));
          await t.pumpAndSettle();
          final refused = !dev && !code && limit < 1000;
          expect(find.text('This invoice is more than can be paid in seconds now. Ask for a receive code or a Bitcoin address instead, and pay that from Send.'), refused ? findsOneWidget : findsNothing);
          expect(find.byKey(const Key('send-btc-confirm')), !dev && !refused ? findsOneWidget : findsNothing);
          if (!dev && code && limit < 1000) expect(find.byKey(const Key('send-why')), findsOneWidget);
          expect(DefaultWords.payTooLarge, contains('Ask for a receive code'));
          await t.pumpWidget(const SizedBox());
        });
      }
    }
  }

  testWidgets('network fee warning follows chain funding and recipient', (t) async {
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: SendTab())));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('send-asset-picker')));
    await t.pumpAndSettle();
    await t.tap(find.text('tSEQ').last);
    await t.pumpAndSettle();
    expect(find.text(noFeeAssetMessage), findsNothing);
    await t.enterText(find.byType(TextField).at(0), 'tb1qexampleexampleexampleexampleexampleexample');
    await t.enterText(find.byType(TextField).at(1), '1');
    await t.pumpAndSettle();
    expect(find.text('NETWORK FEE'), findsOneWidget);
    expect(find.text(noFeeAssetMessage), findsOneWidget);
    await t.enterText(find.byType(TextField).at(1), '11');
    await t.pumpAndSettle();
    expect(find.text(noFeeAssetMessage), findsNothing);
    final vectors = jsonDecode(File('test/pay_code_vectors.json').readAsStringSync()) as Map;
    final leaves = LeafService.instance;
    final info = leaves.info;
    final open = leaves.open;
    final joined = leaves.joined;
    addTearDown(() {
      leaves.info = info;
      leaves.open = open;
      leaves.joined = joined;
    });
    leaves.open = true;
    leaves.joined = true;
    leaves.info = Map<String, dynamic>.from(vectors['info'] as Map);
    await t.enterText(find.byType(TextField).at(0), vectors['cases'][0]['library'] as String);
    await t.enterText(find.byType(TextField).at(1), '1');
    await t.pumpAndSettle();
    expect(find.text(noFeeAssetMessage), findsNothing);
  });

  for (final dev in [false, true]) {
    testWidgets('tree-only USDX fee panel in developer mode $dev', (t) async {
      const usd = '2a515539da5e6a60caa7766ecd65bac0c10d15717ddd2088844ba58f4d04b9de';
      final leaves = LeafService.instance;
      final oldOpen = leaves.open;
      final oldJoined = leaves.joined;
      final oldBalance = leaves.balance;
      final oldInfo = leaves.info;
      addTearDown(() async {
        leaves.open = oldOpen;
        leaves.joined = oldJoined;
        leaves.balance = oldBalance;
        leaves.info = oldInfo;
        await DevMode.instance.load();
      });
      await DevMode.instance.loadFor('fee panel test wallet');
      await DevMode.instance.set(dev);
      final vectors = jsonDecode(File('test/pay_code_vectors.json').readAsStringSync()) as Map;
      leaves.open = true;
      leaves.joined = true;
      leaves.info = Map<String, dynamic>.from(vectors['info'] as Map);
      leaves.balance = {'held': {usd: '1000000000'}};
      sendSyncForTest = () async => core.WalletSync(
          tipHeight: 1, tipHash: '', nextIndex: 0, balances: [], largestCoins: []);
      await t.pumpWidget(const MaterialApp(home: Scaffold(body: SendTab())));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('send-asset-picker')));
      await t.pumpAndSettle();
      await t.tap(find.text('USDX').last);
      await t.pumpAndSettle();
      for (final destination in [
        'tb1qexampleexampleexampleexampleexampleexample',
        vectors['cases'][0]['library'] as String,
      ]) {
        await t.enterText(find.byType(TextField).at(0), destination);
        await t.enterText(find.byType(TextField).at(1), '1');
        await t.pumpAndSettle();
        expect(find.text(noFeeAssetMessage), dev ? findsOneWidget : findsNothing);
        expect(find.text('NETWORK FEE'), findsNothing);
        expect(find.text('PAY FEE IN'), dev ? findsOneWidget : findsNothing);
      }
      await t.pumpWidget(const SizedBox());
    });
  }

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

  testWidgets('BTC board refreshes figure and review reads fresh balance', (t) async {
    var sats = '100000000';
    var btcReads = 0;
    sendBtcSyncForTest = () async {
      btcReads++;
      return core.BtcBalance(balanceSats: sats, externalNext: 0, changeNext: 0);
    };
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: SendTab())));
    await t.pumpAndSettle();
    expect(find.text('balance 1'), findsOneWidget);
    sats = '50000000';
    final ark = ArkBtcService.instance;
    final boards = ark.boardsMade;
    addTearDown(() => ark.boardsMade = boards);
    ark.boardsMade++;
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    ark.notifyListeners();
    await t.pumpAndSettle();
    expect(find.text('balance 0.5'), findsOneWidget);
    expect(btcReads, 2);
    await t.enterText(find.byType(TextField).at(0), 'tb1qexampleexampleexampleexampleexampleexample');
    await t.enterText(find.byType(TextField).at(1), '0.25');
    sats = '0';
    await t.ensureVisible(find.byKey(const Key('send-review')));
    await t.tap(find.byKey(const Key('send-review')));
    await t.pumpAndSettle();
    expect(btcReads, 3);
    expect(find.text('Amount exceeds your BTC balance'), findsOneWidget);
  });

  testWidgets('instant receive code review survives explorer failure', (t) async {
    final leaves = LeafService.instance;
    final oldOpen = leaves.open;
    final oldJoined = leaves.joined;
    final oldInfo = leaves.info;
    final oldBalance = leaves.balance;
    addTearDown(() {
      leaves.open = oldOpen;
      leaves.joined = oldJoined;
      leaves.info = oldInfo;
      leaves.balance = oldBalance;
    });
    final vectors = jsonDecode(File('test/pay_code_vectors.json').readAsStringSync()) as Map;
    leaves.open = true;
    leaves.joined = true;
    leaves.info = Map<String, dynamic>.from(vectors['info'] as Map);
    leaves.balance = {'held': {SeqAssets.policy: '1000000000'}};
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: SendTab())));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('send-asset-picker')));
    await t.pumpAndSettle();
    await t.tap(find.text('tSEQ').last);
    await t.pumpAndSettle();
    sendSyncForTest = () async => throw StateError('explorer unavailable');
    final boards = leaves.boardsMade;
    addTearDown(() => leaves.boardsMade = boards);
    leaves.boardsMade++;
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    leaves.notifyListeners();
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField).at(0), vectors['cases'][0]['library'] as String);
    await t.enterText(find.byType(TextField).at(1), '1');
    await t.ensureVisible(find.byKey(const Key('send-review')));
    await t.tap(find.byKey(const Key('send-review')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('send-code-confirm')), findsOneWidget);
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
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
