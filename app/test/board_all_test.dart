// The automatic board of everything held less its own fee, against a library that prices a
// board's coins at a size before it knows the real one (wallet.rs board_tx: value plus the fee of
// 300 vB must be held, then the real fee of the smaller transaction is charged).
import 'dart:convert';

import 'package:ambra/src/data/default_words.dart';
import 'package:ambra/src/data/dev_mode.dart';
import 'package:ambra/src/data/leaf_service.dart';
import 'package:ambra/src/data/stake_words.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:ambra/src/screens/shell.dart' show BalanceTab, kChainReadEvery;
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _BoardAllCore implements RustLibApi {
  int syncCalls = 0;
  String oilxAtoms = '100000000';

  @override
  dynamic noSuchMethod(Invocation i) {
    switch (i.memberName) {
      case #crateApiSyncWallet:
        syncCalls++;
        return Future.value(core.WalletSync(
          tipHeight: 100 + syncCalls,
          tipHash: '00' * 32,
          nextIndex: 1,
          balances: [
            core.AssetBalance(
              assetId: '4dfe69c334a9cdf4005ddf3889bba1bc397703fa8da669254877f3209caf7c8f',
              atoms: oilxAtoms,
            ),
          ],
          largestCoins: [],
        ));
      case #crateApiBtcSync:
        return Future.value(const core.BtcBalance(balanceSats: '0', externalNext: 1, changeNext: 0));
      case #crateApiLeavesLeavesWakeIn:
        return null;
      case #crateApiStakerPublicKey:
        return Future.value('02${'00' * 32}');
    }
    throw StateError('Unexpected core call: ${i.memberName}');
  }
}

void main() {
  final held = BigInt.parse('49799999999221');
  final min = BigInt.from(1000000);
  const realFee = 30, firstGuess = 60;

  Future<dynamic> Function(String, [Map<String, dynamic>]) library(List<String> calls) =>
      (String cmd, [Map<String, dynamic> a = const {}]) async {
        final v = BigInt.parse('${a['amount']}');
        calls.add('$cmd $v');
        if (v + BigInt.from(firstGuess) > held) {
          throw LeafRefusal('refused', 'the wallet holds $held of asset x on-chain that it can spend, and needs ${v + BigInt.from(firstGuess)}');
        }
        final fee = {'asset': 'x', 'amount': '$realFee'};
        if (cmd == 'board') {
          expect(a['shown'], fee);
          return {'boarded': true};
        }
        return {'fee': fee};
      };

  test('everything less the fee is boarded, after the library asks for more room once', () async {
    final calls = <String>[];
    final r = await boardAll(library(calls), asset: 'x', held: held, min: min);
    expect(r, isNotNull);
    expect(r!.$2, BigInt.from(realFee));
    expect(r.$1 + r.$2 <= held, isTrue);
    expect(calls.last, startsWith('board '));
    // The first quote of held less the real fee is refused; the room is doubled; then it boards.
    expect(calls.where((c) => c.startsWith('board_quote')).length, 3);
  });

  test('nothing is boarded below the smallest leaf, nor when a person asks meanwhile', () async {
    expect(await boardAll(library([]), asset: 'x', held: BigInt.from(1000020), min: min), isNull);
    expect(await boardAll(library([]), asset: 'x', held: held, min: min, stop: () => true), isNull);
  });

  test('a board\'s coins are not counted on the chain and as arriving at once', () {
    final l = LeafService.instance;
    expect(l.onchainLessBoards('y', BigInt.from(500)), BigInt.from(500));
    l.debugBoarded('y', spent: BigInt.from(470), held: BigInt.from(500));
    // The chain reading has not seen the board's spend: the board's coins come off.
    expect(l.onchainLessBoards('y', BigInt.from(500)), BigInt.from(30));
    // Once it has, the reading is taken as it is, and the record goes.
    expect(l.onchainLessBoards('y', BigInt.from(30)), BigInt.from(30));
    expect(l.onchainLessBoards('y', BigInt.from(500)), BigInt.from(500));
  });

  test('a coin that reaches the address after a board never vanishes from the figure (sequentia-web-wallet#574)', () {
    final l = LeafService.instance;
    final at = DateTime.now().subtract(const Duration(seconds: 30));
    // 1 OILX boarded whole, fee included; a second 1 OILX reaches the address, and a scan begun
    // after the board holds the board's spend and the new coin at once.
    final one = BigInt.from(100000000);
    l.debugBoarded('z', spent: one, held: one, at: at);
    expect(l.onchainLessBoards('z', one, readFrom: at.add(const Duration(seconds: 5))), one);
    // A scan begun before the board, holding the board's coin and the new one: the new one stays.
    l.debugBoarded('z', spent: one, held: one, at: at);
    expect(l.onchainLessBoards('z', one * BigInt.two, readFrom: at.subtract(const Duration(seconds: 5))), one);
    // One that has not seen the boarded coin yet takes nothing off for it: the leaf counts it.
    expect(l.onchainLessBoards('z', BigInt.zero, readFrom: at.subtract(const Duration(seconds: 5))), BigInt.zero);
    // Other coins the library had not read when it boarded stay counted.
    l.debugBoarded('z', spent: BigInt.from(1000), held: BigInt.from(1000), at: at);
    expect(l.onchainLessBoards('z', BigInt.from(1500), readFrom: at.subtract(const Duration(seconds: 5))), BigInt.from(500));
  });

  test('a payment to an address states the most the whole way to the other wallet takes, not the settlement alone', () {
    // The settlement, two blocks (its own and its certificate's), the operator's unlock (ten
    // minutes when it publishes none) and two minutes of reads, rounded up to five.
    expect(addressArrivalMinutes(60, 60), 15);
    expect(addressArrivalMinutes(60, null), 15);
    expect(addressArrivalMinutes(600, 60), 25);
    expect(addressArrivalMinutes(60, 600), 35);
    expect(addressArrivalMinutes(60, 60, 120), 10, reason: 'an unlock time the operator publishes counts as it says');
    expect(addressArrivalMinutes(60, 60, 0), 15, reason: 'none published: ten minutes');
    expect(addressArrivalMinutes(null, 60), isNull);
    expect(addressArrivalMinutes(0, 60), isNull);
    // Every payment measured on the testnet (189 to 356 s from Send) is within what is stated.
    for (final s in [189, 223, 231, 313, 317, 340, 356]) {
      expect(s <= addressArrivalMinutes(60, 60)! * 60, isTrue);
    }
    expect(DefaultWords.arrivesIn(addressArrivalMinutes(60, 60)), 'It arrives within 15 minutes.');
    // A move to the wallet's own address waits on no other wallet: fourteen on the testnet.
    expect(moveOutMinutes(60, 60), 14);
    expect(moveOutMinutes(60, 60, 120), 6);
    expect(moveOutMinutes(null, 60), isNull);
    expect(DefaultWords.arrivesIn(null), 'It arrives shortly.');
    expect(StakeWords.movingOut('1 tSEQ', 'staked', 10), 'Getting 1 tSEQ ready to be staked. Ready within 10 minutes. Keep this screen open.');
  });

  test('the same payment to an address asked again while the first is on its way is never said to be sent twice', () {
    expect(offboardAlready({'offboard': 'ab', 'state': 'pending', 'already': true}), isTrue);
    expect(offboardAlready({'offboard': 'ab', 'state': 'pending'}), isFalse);
    expect(offboardAlready(null), isFalse);
    expect(DefaultWords.sentAlready('1', 'OILX', '${DefaultWords.arrivesIn(10)} ${DefaultWords.keepOpen}'),
        '1 OILX to this address is already on its way, so nothing more was sent. It arrives within 10 minutes. Keep this screen open meanwhile. To pay the same again, send once it has arrived.');
    expect(DefaultWords.sentThen('1', 'OILX', '${DefaultWords.arrivesIn(10)} ${DefaultWords.keepOpen}'),
        'Sent 1 OILX. It arrives within 10 minutes. Keep this screen open meanwhile.');
  });

  testWidgets('a payment to the address shows while Balance stays in front', (t) async {
    expect(kChainReadEvery, const Duration(seconds: 60));
    final fakeCore = _BoardAllCore();
    RustLib.initMock(api: fakeCore);
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({'ambra.mnemonic': 'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about'});
    await DevMode.instance.loadFor('balance-chain-watch-wallet');
    await DevMode.instance.set(false);
    addTearDown(() async => DevMode.instance.load());

    await http.runWithClient(() async {
      await t.pumpWidget(const MaterialApp(home: Scaffold(body: BalanceTab(isActive: true))));
      await t.pump();
      await t.pump(const Duration(milliseconds: 100));
      expect(fakeCore.syncCalls, 1);
      expect(find.text('1'), findsOneWidget);

      // A new payment lands on the chain while Balance remains open in front.
      fakeCore.oilxAtoms = '300000000';
      await t.pump(kChainReadEvery);
      await t.pump(const Duration(milliseconds: 100));
      expect(fakeCore.syncCalls, 2);
      expect(find.text('3'), findsOneWidget);

      // A second periodic interval fires too (rejecting a one-shot timer).
      fakeCore.oilxAtoms = '400000000';
      await t.pump(kChainReadEvery);
      await t.pump(const Duration(milliseconds: 100));
      expect(fakeCore.syncCalls, 3);
      expect(find.text('4'), findsOneWidget);

      // While Balance is not the active tab, the periodic timer does not re-read the chain.
      await t.pumpWidget(const MaterialApp(home: Scaffold(body: BalanceTab(isActive: false))));
      await t.pump();
      final callsWhenInactive = fakeCore.syncCalls;
      await t.pump(kChainReadEvery);
      await t.pump(const Duration(milliseconds: 100));
      expect(fakeCore.syncCalls, callsWhenInactive);

      await t.pumpWidget(const SizedBox.shrink());
    }, () => MockClient((_) async => http.Response('{}', 200)));
  });

  test('autoBoard reads the balance again without waiting for a sync, rate-limited by boardRead', () async {
    expect(LeafService.boardRead <= const Duration(seconds: 60), isTrue);
    SharedPreferences.setMockInitialValues({});
    await DevMode.instance.loadFor('auto-board-read-wallet');
    await DevMode.instance.set(false);
    final l = LeafService.instance;
    final oldOpen = l.open, oldInfo = l.info, oldBalance = l.balance;
    final oldBoards = l.boardsMade, oldArrived = l.arrivedCount;
    var now = DateTime.utc(2026, 6, 1, 12, 0, 0);
    const assetId = '4dfe69c334a9cdf4005ddf3889bba1bc397703fa8da669254877f3209caf7c8f';
    var chainAtoms = '5000000';
    final cmds = <String>[];
    final boardedAmounts = <String>[];

    l.resetReadsForTest();
    l.open = true;
    l.info = {
      'server_info': {
        'assets': [
          {'asset': assetId, 'min_leaf': '1000000'},
        ],
      },
    };
    // Stale balance from an earlier sync showing 0 on-chain.
    l.balance = {'sequentia_onchain': {assetId: '0'}};
    LeafService.debugNow = () => now;
    LeafService.debugLibrary = (cmd, raw) async {
      cmds.add(cmd);
      final a = jsonDecode(raw) as Map;
      Object answer = {};
      switch (cmd) {
        case 'balance':
          answer = {'sequentia_onchain': {assetId: chainAtoms}};
        case 'board_quote':
          answer = {'fee': {'asset': assetId, 'amount': '30'}};
        case 'board':
          boardedAmounts.add('${a['amount']}');
          chainAtoms = '0';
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

    // First autoBoard reads the fresh balance and boards without any sync.
    await l.autoBoard();
    expect(cmds, contains('balance'));
    expect(cmds, isNot(contains('sync')));
    expect(boardedAmounts, ['4999970']);

    // 1 ms before boardRead expires: a second autoBoard does NOT re-read balance.
    cmds.clear();
    chainAtoms = '6000000';
    now = now.add(LeafService.boardRead - const Duration(milliseconds: 1));
    await l.autoBoard();
    expect(cmds, isNot(contains('balance')));
    expect(boardedAmounts, ['4999970']);

    // At the exact boardRead boundary (+1 ms): autoBoard reads balance again and boards the new coin.
    cmds.clear();
    now = now.add(const Duration(milliseconds: 1));
    await l.autoBoard();
    expect(cmds, contains('balance'));
    expect(cmds, isNot(contains('sync')));
    expect(boardedAmounts, ['4999970', '5999970']);
  });
}
