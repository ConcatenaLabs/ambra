import 'dart:convert';

import 'package:ambra/src/data/confidential_pay.dart';
import 'package:ambra/src/data/default_words.dart';
import 'package:ambra/src/data/dev_mode.dart';
import 'package:ambra/src/data/fee_asset_rule.dart' show noFeeAssetMessage;
import 'package:ambra/src/data/leaf_service.dart';
import 'package:ambra/src/data/on_chain_need.dart';
import 'package:ambra/src/data/stake_words.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:ambra/src/screens/send_screen.dart' show SendTab, sendFeeRatesForTest, sendSyncForTest;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ConfidentialSendCore implements RustLibApi {
  static const ownPlainAddress = 'tb1qown000000000000000000000000000000000';
  static const ownConfAddress =
      'tsqb1qqownconfaddress000000000000000000000000000000000000000000000000000000000000000000000000';
  final List<({int index, bool confidential})> addressAtCalls = [];
  List<core.Recipient>? builtRecipients;

  @override
  dynamic noSuchMethod(Invocation i) {
    final a = i.namedArguments;
    switch (i.memberName) {
      case #crateApiReceiveAddress:
        return Future.value(ownPlainAddress);
      case #crateApiReceiveAddressAt:
        final idx = a[#index] as int;
        final conf = a[#confidential] as bool;
        addressAtCalls.add((index: idx, confidential: conf));
        return Future.value(core.AddressInfo(
          address: conf ? ownConfAddress : 'tb1qown$idx',
          index: idx,
        ));
      case #crateApiBuildSendTx:
        builtRecipients = List<core.Recipient>.from(a[#recipients] as List);
        return Future.value('fake-pset');
      case #crateApiPsetFee:
        return Future.value(const core.PsetFee(
          assetId: '4dfe69c334a9cdf4005ddf3889bba1bc397703fa8da669254877f3209caf7c8f',
          atoms: '2000',
        ));
      case #crateApiLeavesLeavesWakeIn:
        return null;
      case #crateApiArkBtcArkKindOf:
        return 'onchain';
      case #crateApiIsConflictRefusal:
        return false;
    }
    throw StateError('Unexpected core call: ${i.memberName}');
  }
}

void main() {
  final fakeCore = _ConfidentialSendCore();
  setUpAll(() => RustLib.initMock(api: fakeCore));

  test('a confidential address is told from a plain one, an invoice and a code', () {
    const conf = 'tsqb1qqw4pjausmn2njdkeyn0r5lz3eaqcmwvddkjk0gcskywgpm0vzlw6hh6gqx3nc6fdeyvqnx5yqzgs6tyg2c3jj0nq9qfwjngkj';
    expect(isConfidentialAddress(conf), isTrue);
    expect(isConfidentialAddress(' ${conf.toUpperCase()} '), isTrue);
    expect(isConfidentialAddress('tb1qsfc8lg5yz0y4u2u4u3u0x3w9zr2gk0qpn2nq7d'), isFalse);
    expect(isConfidentialAddress('bitcoin:tb1qsfc8lg5yz0y4u2u4u3u0x3w9zr2gk0qpn2nq7d?sequentia=abc'), isFalse);
    expect(isConfidentialAddress('lntb20u1pjexample'), isFalse);
    expect(isConfidentialAddress(''), isFalse);
  });

  test('the fee margin is the web wallet\'s: twice 1,000 vB at 2 per vB, in the asset\'s own atoms', () {
    // At a rate of 1e8 the margin is 4,000 atoms: the web wallet moved "1,000.00004 USDX" for 1,000.
    expect(feeMarginAtoms(BigInt.from(100000000)), BigInt.from(4000));
    expect(feeMarginAtoms(BigInt.from(10000000000)), BigInt.from(40));
    expect(feeMarginAtoms(BigInt.from(300000000)), BigInt.from(1334));
    expect(() => feeMarginAtoms(BigInt.zero), throwsArgumentError);
  });

  test('a move under way to the wallet\'s address counts once, until it is paid there', () {
    const a = 'aa', b = 'bb', own = 'tb1own', other = 'tb1other';
    final offboards = [
      {'offboard': '1', 'asset': a, 'amount': '10', 'address': own, 'state': 'waiting'},
      {'offboard': '2', 'asset': a, 'amount': '20', 'address': own, 'state': 'in_round'},
      {'offboard': '3', 'asset': a, 'amount': '40', 'address': own, 'state': 'unlocking'},
      {'offboard': '4', 'asset': a, 'amount': '80', 'address': own, 'state': 'paid'},
      {'offboard': '5', 'asset': a, 'amount': '160', 'address': own, 'state': 'not_made'},
      {'offboard': '6', 'asset': a, 'amount': '320', 'address': other, 'state': 'waiting'},
      {'offboard': '7', 'asset': b, 'amount': '640', 'address': own, 'state': 'waiting'},
    ];
    final r = movesComing(offboards, own, a);
    expect(r.atoms, BigInt.from(70));
    expect(r.waiting, isTrue);
    expect(movesComing(offboards.sublist(1, 3), own, a).waiting, isFalse);
    expect(movesComing(null, own, a).atoms, BigInt.zero);
  });

  test('what the screen says while the coins move is the contract\'s sentence', () {
    expect(DefaultWords.movingOut('1.00004 USDX', DefaultWords.confidentialPurpose, 10),
        'Getting 1.00004 USDX ready to be sent confidentially. Ready within 10 minutes. Keep this screen open.');
    expect(DefaultWords.notEnough('1', 'USDX'), 'Not enough USDX: 1 USDX short.');
    // A stake says the same sentences.
    expect(StakeWords.movingOut('1 tSEQ', StakeWords.purposeStake), DefaultWords.movingOut('1 tSEQ', 'staked', null));
    expect(StakeWords.notEnough('1'), 'Not enough tSEQ: 1 tSEQ short.');
    expect(StakeWords.notArrived, DefaultWords.notReady);
  });

  final u = BigInt.from(100000000), mg = BigInt.from(4000);
  ConfidentialPlan p(BigInt move, bool hides) => ConfidentialPlan(move: move, hides: hides);

  test('the round amount: the smallest power of ten above the need, at least one unit', () {
    expect(bucketAtoms(BigInt.one, 8), u);
    expect(bucketAtoms(u + BigInt.from(8000), 8), u * BigInt.from(10));
    expect(bucketAtoms(u * BigInt.from(37), 8), u * BigInt.from(100));
    expect(bucketAtoms(BigInt.from(3), 0), BigInt.from(10));
  });

  test('the web wallet\'s plan: a round amount moves out, never the payment\'s own', () {
    final ml = BigInt.from(1000000);
    expect(confidentialPlan(amount: u, margin: mg, onchain: BigInt.zero, instant: u * BigInt.from(500000), minLeaf: ml), p(u * BigInt.from(10), true));
    expect(confidentialPlan(amount: u, margin: mg, onchain: BigInt.zero, instant: u * BigInt.from(3), minLeaf: ml), p(u * BigInt.from(3), true));
    expect(confidentialPlan(amount: u, margin: mg, onchain: u * BigInt.from(4), instant: u * BigInt.from(100)), p(BigInt.zero, true));
    expect(confidentialPlan(amount: u * BigInt.from(5), margin: mg, onchain: u * BigInt.from(4), instant: u * BigInt.from(100)), p(u * BigInt.from(6), true));
    expect(confidentialPlan(amount: u, margin: mg, onchain: u + mg, instant: BigInt.zero), p(BigInt.zero, false));
    expect(confidentialPlan(amount: u, margin: mg, onchain: BigInt.zero, instant: u + mg), p(u + mg, false));
    expect(confidentialPlan(amount: u, margin: mg, onchain: BigInt.zero, instant: u).short, mg);
    expect(ownShare(amount: u, margin: mg, onchain: u * BigInt.from(10)), u * BigInt.from(9) - mg);
    expect(ownShare(amount: u, margin: mg, onchain: u + mg + mg - BigInt.one), BigInt.zero);
  });

  testWidgets('Send pays a confidential address with its amount hidden, never out of the Ark to it', (t) async {
    const oilx = '4dfe69c334a9cdf4005ddf3889bba1bc397703fa8da669254877f3209caf7c8f';
    const conf = 'tsqb1qqw4pjausmn2njdkeyn0r5lz3eaqcmwvddkjk0gcskywgpm0vzlw6hh6gqx3nc6fdeyvqnx5yqzgs6tyg2c3jj0nq9qfwjngkj';
    fakeCore.addressAtCalls.clear();
    fakeCore.builtRecipients = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('ambra/leaves'),
      (_) async => null,
    );
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({'ambra.mnemonic': 'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about'});
    await DevMode.instance.loadFor('conf-send-wallet');
    await DevMode.instance.set(false);

    final l = LeafService.instance;
    final oldOpen = l.open, oldJoined = l.joined, oldInfo = l.info, oldBalance = l.balance;
    final oldBoards = l.boardsMade, oldArrived = l.arrivedCount;
    // Start with partial on-chain balance (2 OILX) and send 5 OILX so plan.move (8 OILX) != onchain + plan.move (10 OILX).
    var onchainAtoms = u * BigInt.from(2);
    var largest = <core.AssetBalance>[];
    final offboards = <Map<String, dynamic>>[];

    l.resetReadsForTest();
    l.open = true;
    l.joined = true;
    l.info = {
      'operator': 'op',
      'genesis_hash': 'gen',
      'server_info': {
        'assets': [
          {'asset': oilx, 'min_leaf': '1000000'},
        ],
        'fills': {'round_interval_seconds': 60, 'block_seconds': 60},
      },
    };
    l.balance = {
      'arca': {
        oilx: {'live': '5000000000'},
      },
    };
    LeafService.debugLibrary = (cmd, raw) async {
      final a = Map<String, dynamic>.from(jsonDecode(raw) as Map);
      Object answer = {};
      switch (cmd) {
        case 'offboards':
          answer = [];
        case 'offboard_quote':
          answer = {
            'fee': {'asset': oilx, 'amount': '500'},
            'change': '0',
          };
        case 'offboard':
          offboards.add(a);
          answer = {'offboard': 'ob1', 'state': 'waiting'};
        case 'sync':
          answer = {'mailbox': {'accepted': []}};
        case 'balance':
          answer = l.balance!;
        case 'coins':
        case 'participations':
        case 'channels':
        case 'claims':
          answer = [];
        case 'schedule':
          answer = {'now': 1000, 'due': false};
        case 'care':
        case 'plans':
        case 'bond':
        case 'watch_bond':
          answer = {};
        case 'info':
          answer = l.info!;
      }
      return jsonEncode({'result': answer});
    };
    sendSyncForTest = () async => core.WalletSync(
          tipHeight: 10,
          tipHash: '00' * 32,
          nextIndex: 1,
          balances: [if (onchainAtoms > BigInt.zero) core.AssetBalance(assetId: oilx, atoms: '$onchainAtoms')],
          largestCoins: largest.isNotEmpty
              ? largest
              : [if (onchainAtoms > BigInt.zero) core.AssetBalance(assetId: oilx, atoms: '$onchainAtoms')],
        );
    sendFeeRatesForTest = {oilx: BigInt.from(100000000)};
    addTearDown(() async {
      LeafService.debugLibrary = null;
      sendSyncForTest = null;
      sendFeeRatesForTest = null;
      l.open = oldOpen;
      l.joined = oldJoined;
      l.info = oldInfo;
      l.balance = oldBalance;
      l.boardsMade = oldBoards;
      l.arrivedCount = oldArrived;
      l.resetReadsForTest();
      await DevMode.instance.load();
    });

    await t.pumpWidget(const MaterialApp(home: Scaffold(body: SendTab(isActive: true))));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('send-asset-picker')));
    await t.pumpAndSettle();
    await t.tap(find.text('OILX').last);
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField).at(0), conf);
    await t.enterText(find.byType(TextField).at(1), '5');
    await t.ensureVisible(find.byKey(const Key('send-review')));
    await t.tap(find.byKey(const Key('send-review')));
    await t.pump();
    await t.pump(const Duration(milliseconds: 200));

    // A confidential address never receives an offboard directly: only the missing 8 OILX to reach
    // onchain + plan.move (10 OILX) is moved to the wallet's own plain address first.
    expect(offboards, hasLength(1));
    expect(offboards.single['address'], _ConfidentialSendCore.ownPlainAddress);
    expect(offboards.single['address'], isNot(conf));
    expect(offboards.single['amount'], '${u * BigInt.from(8)}');
    expect(find.byKey(const Key('send-moving')), findsOneWidget);
    expect(find.textContaining(DefaultWords.confidentialPurpose), findsOneWidget);

    // Waiting at 9 OILX (< onchain + plan.move = 10 OILX) does not finish yet; reaching 10 OILX does.
    onchainAtoms = u * BigInt.from(9);
    await t.pump(const Duration(seconds: 10));
    await t.pump(const Duration(milliseconds: 200));
    expect(fakeCore.builtRecipients, isNull, reason: 'ensureOnChain must wait for full onchain + plan.move (10 OILX)');

    onchainAtoms = u * BigInt.from(10);
    await t.pump(const Duration(seconds: 10));
    await t.pumpAndSettle();

    expect(offboards.any((o) => o['address'] == conf), isFalse);
    expect(fakeCore.addressAtCalls.any((c) => c.confidential && c.index >= 1), isTrue);
    expect(fakeCore.builtRecipients, isNotNull);
    expect(fakeCore.builtRecipients!, hasLength(2));
    expect(fakeCore.builtRecipients![0].address, conf);
    expect(fakeCore.builtRecipients![0].assetId, oilx);
    expect(fakeCore.builtRecipients![0].satoshi, u * BigInt.from(5));
    expect(fakeCore.builtRecipients![1].address, _ConfidentialSendCore.ownConfAddress);
    expect(fakeCore.builtRecipients![1].assetId, oilx);
    expect(fakeCore.builtRecipients![1].satoshi, ownShare(amount: u * BigInt.from(5), margin: mg, onchain: onchainAtoms));
    expect(find.textContaining(DefaultWords.confidentialAmountHidden('OILX')), findsOneWidget);

    // Dismiss sheet, then verify moved: true prevents a second move when post-move review sees
    // enough to pay (amount + margin) but less than the hiding bucket.
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    offboards.clear();
    fakeCore.builtRecipients = null;
    var postMoveReads = 0;
    onchainAtoms = BigInt.zero;
    sendSyncForTest = () async {
      postMoveReads++;
      // Initial _onChainAtoms -> 0; ensureOnChain initial -> 0; ensureOnChain poll -> 10 OILX;
      // post-move _load & _reviewOnce(moved: true) -> 1 OILX + margin (covers payment, below bucket).
      final atoms = postMoveReads <= 2
          ? BigInt.zero
          : (postMoveReads == 3 ? u * BigInt.from(10) : u + mg);
      return core.WalletSync(
        tipHeight: 10 + postMoveReads,
        tipHash: '00' * 32,
        nextIndex: 1,
        balances: [if (atoms > BigInt.zero) core.AssetBalance(assetId: oilx, atoms: '$atoms')],
        largestCoins: [if (atoms > BigInt.zero) core.AssetBalance(assetId: oilx, atoms: '$atoms')],
      );
    };
    await t.enterText(find.byType(TextField).at(1), '1');
    await t.ensureVisible(find.byKey(const Key('send-review')));
    await t.tap(find.byKey(const Key('send-review')));
    await t.pump();
    await t.pump(const Duration(seconds: 10));
    await t.pumpAndSettle();
    expect(offboards, hasLength(1), reason: 'moved: true prevents a second move loop');
    expect(fakeCore.builtRecipients, isNotNull);
    expect(fakeCore.builtRecipients!, hasLength(1));
    expect(fakeCore.builtRecipients!.single.address, conf);
    expect(find.textContaining(DefaultWords.confidentialSeen), findsOneWidget);

    // Dismiss sheet, then verify confidentialSaid == null guard: when _feeAsset is null despite
    // sufficient leaves, a confidential address still NEVER falls through to _reviewOffboard.
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    offboards.clear();
    fakeCore.builtRecipients = null;
    onchainAtoms = u * BigInt.from(10);
    largest = [core.AssetBalance(assetId: 'cc' * 32, atoms: '100')]; // non-accepted asset -> _feeAsset == null
    sendSyncForTest = () async => core.WalletSync(
          tipHeight: 20,
          tipHash: '00' * 32,
          nextIndex: 1,
          balances: [core.AssetBalance(assetId: oilx, atoms: '$onchainAtoms')],
          largestCoins: largest,
        );
    await t.enterText(find.byType(TextField).at(1), '1');
    await t.ensureVisible(find.byKey(const Key('send-review')));
    await t.tap(find.byKey(const Key('send-review')));
    await t.pumpAndSettle();
    expect(offboards, isEmpty, reason: 'confidential payment never offboards even when _feeAsset is null');
    expect(find.byKey(const Key('send-offboard-confirm')), findsNothing);
    expect(find.descendant(of: find.byType(SnackBar), matching: find.text(noFeeAssetMessage)), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });

  test('ensureOnChain keeps coins off autoBoard before calling offboard and after arrival', () async {
    const oilx = '4dfe69c334a9cdf4005ddf3889bba1bc397703fa8da669254877f3209caf7c8f';
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({'ambra.mnemonic': 'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about'});
    await DevMode.instance.loadFor('keep-on-chain-wallet');
    await DevMode.instance.set(false);

    var now = DateTime.utc(2026, 6, 1, 12, 0, 0);
    final l = LeafService.instance;
    final oldOpen = l.open, oldInfo = l.info, oldBalance = l.balance;
    final oldBoards = l.boardsMade, oldArrived = l.arrivedCount;
    l.resetReadsForTest();
    l.open = true;
    l.info = {
      'server_info': {
        'assets': [
          {'asset': oilx, 'min_leaf': '1000000'},
        ],
      },
    };
    l.balance = {
      'arca': {
        oilx: {'live': '5000000000'},
      },
    };
    var onchainReads = 0;
    DateTime? keepUntilWhenOffboardCalled;
    final boardCalls = <String>[];

    LeafService.debugNow = () => now;
    LeafService.debugLibrary = (cmd, raw) async {
      Object answer = {};
      switch (cmd) {
        case 'offboards':
          answer = [];
        case 'offboard_quote':
          answer = {'fee': {'asset': oilx, 'amount': '500'}, 'change': '0'};
        case 'offboard':
          keepUntilWhenOffboardCalled = l.keepUntilForTest;
          answer = {'offboard': 'ob1', 'state': 'waiting'};
        case 'balance':
          answer = {'sequentia_onchain': {oilx: '1000000000'}};
        case 'board_quote':
          boardCalls.add('board_quote');
          answer = {'fee': {'asset': oilx, 'amount': '30'}};
        case 'board':
          boardCalls.add('board');
          answer = {'boarded': true};
        case 'coins':
        case 'participations':
        case 'channels':
          answer = [];
        case 'schedule':
          answer = {'now': 1000, 'due': false};
        case 'plans':
          answer = {};
        case 'info':
          answer = l.info!;
      }
      return jsonEncode({'result': answer});
    };
    addTearDown(() async {
      LeafService.debugLibrary = null;
      LeafService.debugNow = DateTime.now;
      l.open = oldOpen;
      l.info = oldInfo;
      l.balance = oldBalance;
      l.boardsMade = oldBoards;
      l.arrivedCount = oldArrived;
      l.resetReadsForTest();
      await DevMode.instance.load();
    });

    final moved = await ensureOnChain(
      asset: oilx,
      ticker: 'OILX',
      precision: 8,
      need: u * BigInt.from(10),
      onChain: () async => (++onchainReads == 1) ? BigInt.zero : u * BigInt.from(10),
      purpose: DefaultWords.confidentialPurpose,
      say: (_) {},
      leavesIn: l,
      poll: Duration.zero,
    );
    expect(moved, isTrue);
    // keepOnChain(kMoveWait + kKeepOnChain) was already set BEFORE pay('offboard') ran.
    expect(keepUntilWhenOffboardCalled, isNotNull);
    expect(keepUntilWhenOffboardCalled!.difference(now), kMoveWait + kKeepOnChain);

    // Past boardQuiet (so personBusy is false) but still inside kKeepOnChain: autoBoard does not board.
    now = now.add(LeafService.boardQuiet + const Duration(seconds: 5));
    expect(l.personBusy, isFalse);
    await l.autoBoard();
    expect(boardCalls, isEmpty);

    // Once the keep window expires, autoBoard boards the on-chain coins.
    now = now.add(kMoveWait + kKeepOnChain);
    await l.autoBoard();
    expect(boardCalls, contains('board'));
  });

  test('LeafService.autoBoard leaves coins on the chain while keepOnChain is active', () async {
    const oilx = '4dfe69c334a9cdf4005ddf3889bba1bc397703fa8da669254877f3209caf7c8f';
    SharedPreferences.setMockInitialValues({});
    await DevMode.instance.loadFor('kept-on-chain-wallet');
    await DevMode.instance.set(false);
    var now = DateTime.utc(2026, 6, 1, 12, 0, 0);
    final l = LeafService.instance;
    final oldOpen = l.open, oldInfo = l.info, oldBalance = l.balance;
    final oldBoards = l.boardsMade, oldArrived = l.arrivedCount;
    final boardsBefore = l.boardsMade;
    final cmds = <String>[];

    l.resetReadsForTest();
    l.open = true;
    l.info = {
      'server_info': {
        'assets': [
          {'asset': oilx, 'min_leaf': '1000000'},
        ],
      },
    };
    l.balance = {'sequentia_onchain': {oilx: '5000000'}};
    LeafService.debugNow = () => now;
    LeafService.debugLibrary = (cmd, raw) async {
      cmds.add(cmd);
      Object answer = {};
      switch (cmd) {
        case 'balance':
          answer = {'sequentia_onchain': {oilx: '5000000'}};
        case 'board_quote':
          answer = {'fee': {'asset': oilx, 'amount': '30'}};
        case 'board':
          answer = {'boarded': true};
        case 'coins':
        case 'participations':
        case 'channels':
          answer = [];
        case 'schedule':
          answer = {'now': 1000, 'due': false};
        case 'plans':
          answer = {};
        case 'info':
          answer = l.info!;
      }
      return jsonEncode({'result': answer});
    };
    addTearDown(() async {
      LeafService.debugLibrary = null;
      LeafService.debugNow = DateTime.now;
      l.open = oldOpen;
      l.info = oldInfo;
      l.balance = oldBalance;
      l.boardsMade = oldBoards;
      l.arrivedCount = oldArrived;
      l.resetReadsForTest();
      await DevMode.instance.load();
    });

    l.keepOnChain(const Duration(minutes: 15));
    await l.autoBoard();
    expect(cmds, isNot(contains('board_quote')));
    expect(cmds, isNot(contains('board')));

    now = now.add(const Duration(minutes: 14));
    await l.autoBoard();
    expect(cmds, isNot(contains('board')));

    now = now.add(const Duration(minutes: 2));
    await l.autoBoard();
    expect(cmds, contains('board'));
    expect(l.boardsMade, boardsBefore + 1);
  });

  test('what can be moved now, by the library\'s own refusal of a larger move', () {
    const msg = "refused: the wallet's live coins of asset 2a515539da5e6a60caa7766ecd65bac0c10d15717ddd2088844ba58f4d04b9de hold 399999981 and an offboard of 799999961 and its fee need 800000049 (refresh 0, offboard 88), with any change at least the operator's smallest leaf of 1000000";
    expect(liveFromRefusal(msg), BigInt.from(399999981 - 88));
    expect(liveFromRefusal('the operator is unreachable'), isNull);
    expect(confidentialPlan(amount: u, margin: mg, onchain: BigInt.zero, instant: liveFromRefusal(msg), minLeaf: BigInt.from(1000000)),
        ConfidentialPlan(move: BigInt.from(399999893), hides: true));
  });
}
