// ambra#134: once the address a receive code shows has been paid, the code moves to the next one,
// without Balance being opened: Receive reads the Bitcoin chain while it is in front, and a board
// reads it again. ambra#132: what is said to have arrived, and what `received` names, is what was
// credited, not the invoice's amount.
import 'dart:async';
import 'dart:convert';

import 'package:ambra/src/data/app_store.dart';
import 'package:ambra/src/data/ark_btc_service.dart';
import 'package:ambra/src/data/ark_limits.dart';
import 'package:ambra/src/data/btc_state.dart';
import 'package:ambra/src/data/config.dart';
import 'package:ambra/src/data/default_words.dart';
import 'package:ambra/src/data/dev_mode.dart';
import 'package:ambra/src/data/wallet_repository.dart';
import 'package:ambra/src/data/wallet_switch.dart' as wallet_switch;
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:ambra/src/screens/shell.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MemStore implements AppStore {
  final Map<String, String> data = {'ambra.mnemonic': '${'abandon ' * 11}about'};
  @override
  Future<String?> read(String name) async => data[name];
  @override
  Future<void> write(String name, String value) async => data[name] = value;
  @override
  Future<void> delete(String name) async => data.remove(name);
  @override
  Future<void> setAside(String name) async {}
}

class _Core implements RustLibApi {
  int externalNext = 0;
  int scans = 0;
  Completer<void>? scanGate;
  bool syncFails = false;
  Map<String, Object> balance = {};
  Map<String, Object> status = {'state': 'waiting'};
  List<Object> movements = [];

  @override
  dynamic noSuchMethod(Invocation i) {
    switch (i.memberName) {
      case #crateApiReceiveAddressAt:
        final index = i.namedArguments[#index] as int;
        return Future.value(core.AddressInfo(address: 'tb1qshared$index', index: index));
      case #crateApiBtcSync:
        scans++;
        return () async {
          final next = externalNext;
          await scanGate?.future;
          return core.BtcBalance(balanceSats: '0', externalNext: next, changeNext: 0);
        }();
      case #crateApiBtcConfirmed:
        return Future.value(const core.BtcConfirmed(confirmedSats: '100000', unconfirmedSats: '0', confirmedCoins: 1));
      case #crateApiBtcDrainFee:
        return '200';
      case #crateApiBtcPrepareConfirmed:
        return Future.value(core.BtcTx(hex: 'aa', txid: 'tx', feeSats: '200', vsize: BigInt.from(100), inputs: 1));
      case #crateApiArkBtcArkBoardAddress:
        return Future.value(jsonEncode({'address': 'tb1pboard', 'key_index': 1, 'expiry_height': 900}));
      case #crateApiArkBtcArkBoardWith:
        return Future.value('{}');
      case #crateApiArkBtcArkSync:
        return syncFails ? Future<String>.error(StateError('ark unreachable')) : Future.value('{}');
      case #crateApiArkBtcArkBalance:
        return Future.value(jsonEncode(balance));
      case #crateApiArkBtcArkAddress:
        return Future.value(jsonEncode({'address': 'tark1example'}));
      case #crateApiArkBtcArkKindOf:
        return 'onchain';
      case #crateApiArkBtcArkInvoice:
        return Future.value(jsonEncode({
          'invoice': 'lntbexample',
          'payment_hash': 'AA',
          'expires_at': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600,
        }));
      case #crateApiArkBtcArkReceiveStatus:
        return Future.value(jsonEncode(status));
      case #crateApiArkBtcArkHistory:
        return Future.value(jsonEncode(movements));
    }
    throw StateError('Unexpected core call: ${i.memberName}');
  }
}

Map<String, Object> _movement(String hash, int credited, {String state = 'successful'}) => {
      'status': state,
      'subsystem': {'name': 'bark.lightning_receive'},
      'metadata': {'payment_hash': hash},
      'effective_balance': credited,
    };

void main() {
  final mock = _Core();
  setUpAll(() => RustLib.initMock(api: mock));
  final ark = ArkBtcService.instance;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final store = AppStore.instance, ws = Backend.lnWsUrl;
    AppStore.instance = _MemStore();
    Backend.lnWsUrl = '';
    final repo = WalletRepository.instance;
    repo
      ..hasWallet = true
      ..lockEnabled = false
      ..unlocked = true;
    mock
      ..scans = 0
      ..externalNext = 0
      ..scanGate = null
      ..syncFails = false
      ..balance = {'spendable': '0'}
      ..status = {'state': 'waiting'}
      ..movements = [];
    BtcState.instance.reset();
    addTearDown(() {
      ark.open = false;
      ark.stop();
      ark.boardError = null;
      debugArkLimits = null;
      BtcState.instance.reset();
      repo
        ..hasWallet = false
        ..lockEnabled = false
        ..unlocked = false;
      AppStore.instance = store;
      Backend.lnWsUrl = ws;
    });
  });

  Future<void> pumpReceive(WidgetTester t, {bool active = true}) async {
    await t.pumpWidget(MaterialApp(home: Scaffold(body: ReceiveTab(isActive: active))));
    for (var i = 0; i < 5; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  /// The code a payer is handed: what Copy puts on the clipboard.
  Future<String> code(WidgetTester t) async {
    String? copied;
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    await t.ensureVisible(find.byKey(const Key('receive-copy')));
    await t.tap(find.byKey(const Key('receive-copy')));
    await t.pump();
    // The "copied" note leaves on its own timer.
    await t.pump(const Duration(seconds: 5));
    await t.pump(const Duration(seconds: 1));
    return copied!;
  }

  Future<void> openArk() async {
    await DevMode.instance.loadFor('receive after deposit');
    await DevMode.instance.set(false);
    ark.open = true;
    ark.balance = Map.of(mock.balance);
  }

  testWidgets('a payment to the address shown moves the code on while Receive is in front', (t) async {
    await openArk();
    await pumpReceive(t);
    expect(await code(t), contains('shared0'));
    mock.externalNext = 1; // the deposit, seen on the chain
    await t.pump(kReceiveScanEvery);
    await t.pump(const Duration(milliseconds: 100));
    await t.pump(const Duration(milliseconds: 100));
    expect(BtcState.instance.unifiedNext, 1);
    expect(await code(t), contains('shared1'));
    expect(await code(t), isNot(contains('shared0')));
    expect((await SharedPreferences.getInstance()).getInt('ambra.leaves.scan_next'), 1);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('opening Receive after a deposit reads the chain at once', (t) async {
    await openArk();
    await pumpReceive(t, active: false);
    mock.externalNext = 1;
    await pumpReceive(t);
    expect(await code(t), contains('shared1'));
    await t.pumpWidget(const SizedBox());
  });

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 3; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  /// No read of the chain over several periods.
  Future<void> expectNoScans(WidgetTester t) async {
    final before = mock.scans;
    for (var i = 0; i < 3; i++) {
      await t.pump(kReceiveScanEvery);
    }
    expect(mock.scans, before);
  }

  /// One read at once, then one a period (a single timer, not two).
  Future<void> expectScanning(WidgetTester t, int before) async {
    await settle(t);
    expect(mock.scans, before + 1);
    await t.pump(kReceiveScanEvery);
    await settle(t);
    expect(mock.scans, before + 2);
  }

  testWidgets('another tab stops the reading of the chain, and coming back restarts it', (t) async {
    await openArk();
    await pumpReceive(t);
    expect(mock.scans, 1);
    await pumpReceive(t, active: false);
    await expectNoScans(t);
    final before = mock.scans;
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: ReceiveTab(isActive: true))));
    await expectScanning(t, before);
    await t.pumpWidget(const SizedBox());
    await expectNoScans(t);
  });

  testWidgets('a locked wallet reads no chain until it is unlocked again', (t) async {
    await openArk();
    await pumpReceive(t);
    final repo = WalletRepository.instance..lockEnabled = true;
    repo.lock();
    await expectNoScans(t);
    final before = mock.scans;
    await repo.setLockEnabled(false); // opens the wallet and says so
    await expectScanning(t, before);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a backgrounded or inactive app reads no chain until resumed', (t) async {
    await openArk();
    await pumpReceive(t);
    addTearDown(() => t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    for (final away in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
      t.binding.handleAppLifecycleStateChanged(away);
      await expectNoScans(t);
    }
    final before = mock.scans;
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await expectScanning(t, before);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a scan under way when the wallet locks or is exchanged publishes nothing', (t) async {
    await openArk();
    final repo = WalletRepository.instance..lockEnabled = true;
    for (final leave in <void Function()>[repo.lock, () => wallet_switch.walletGeneration++]) {
      await repo.setLockEnabled(false);
      repo.lockEnabled = true;
      final gate = Completer<void>();
      mock
        ..scanGate = gate
        ..externalNext = 5;
      final before = mock.scans;
      await pumpReceive(t);
      expect(mock.scans, before + 1);
      leave();
      gate.complete();
      await settle(t);
      expect(BtcState.instance.unifiedNext, 0);
      expect(BtcState.instance.last, isNull);
      await t.pumpWidget(const SizedBox());
    }
  });

  test('a scan from before a reset never restores the old balance or receive index', () {
    final state = BtcState.instance;
    const old = core.BtcBalance(balanceSats: '7', externalNext: 9, changeNext: 0);
    final generation = state.generation;
    state.reset();
    var told = 0;
    void count() => told++;
    state.addListener(count);
    state.observe(btc: old, seqNext: 12, generation: generation);
    state.removeListener(count);
    expect(state.last, isNull);
    expect(state.unifiedNext, 0);
    expect(state.btcScanAt, isNull);
    expect(state.seqScanAt, isNull);
    expect(told, 0);
    state.observe(btc: old, generation: state.generation);
    expect(state.unifiedNext, 9);
  });

  test('a board reads the chain, so the index passes the paid address, even if the ark does not sync', () async {
    debugArkLimits = ArkLimits(btc: const ArkFigures(board: null, hold: null, direct: null), asset: kArkLimits.asset);
    ark.open = true;
    ark.balance = {'min_board': '20000', 'spendable': '0'};
    mock
      ..externalNext = 1
      ..syncFails = true;
    final boards = ark.boardsMade;
    await ark.autoBoard(asked: true);
    expect(ark.boardsMade, boards + 1);
    expect(ark.boardError, isNull);
    expect(BtcState.instance.unifiedNext, 1);
  });

  test("a scan begun for a wallet since exchanged never moves the next one's index", () async {
    final gate = Completer<void>();
    final scan = BtcState.instance.rescan(() async {
      await gate.future;
      return const core.BtcBalance(balanceSats: '1', externalNext: 9, changeNext: 0);
    });
    BtcState.instance.reset();
    gate.complete();
    await scan;
    expect(BtcState.instance.unifiedNext, 0);
    expect(BtcState.instance.last, isNull);
  });

  test('what was credited: the movement, else the estimated net, else the amount', () {
    BigInt of(Map status, List<Map> ms) => ArkBtcService.creditedSats(status, ms, 'AA', BigInt.from(300000));
    final paid = {'amount': '300000', 'net': '299000'};
    expect(of(paid, [_movement('aa', 299300)]), BigInt.from(299300));
    expect(of({'amount': '300000'}, [_movement('aa', 299300)]), BigInt.from(299300));
    expect(of(paid, [_movement('bb', 1), _movement('aa', 2, state: 'pending')]), BigInt.from(299000));
    expect(of({'amount': '300000'}, []), BigInt.from(300000));
    // A malformed negative figure is not one that arrived.
    expect(of({'amount': '300000', 'net': '-5'}, []), BigInt.from(300000));
    expect(of({'amount': '-300000', 'net': '-5'}, []), BigInt.from(300000));
  });

  testWidgets('a paid invoice: "Received" and `received` name the net that arrived', (t) async {
    await openArk();
    await pumpReceive(t);
    await ark.invoice(BigInt.from(300000));
    // The server holds the payment: the gross amount counts as arriving.
    ark.balance = {'spendable': '0', 'claimable_lightning_receive': '300000'};
    mock.balance = Map.of(ark.balance!.cast<String, Object>());
    await ark.refresh();
    await t.pump(const Duration(milliseconds: 100));
    // Claimed: 700 sat of fee off, with no estimate in the status.
    mock
      ..balance = {'spendable': '299300'}
      ..status = {'state': 'paid', 'amount': '300000'}
      ..movements = [_movement('aa', 299300)];
    await t.pump(ArkBtcService.watchEvery);
    for (var i = 0; i < 5; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(ark.received?.sats, BigInt.from(299300));
    expect(find.text(DefaultWords.received('0.002993', 'BTC')), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });
}
