// #211: BTC at the address moves into the ark only once it is confirmed, and only confirmed coins
// fund the board (the web wallet's `btcDrainUnsigned`). The board drains every confirmed coin, its
// fee priced for as many inputs as there are coins (the web wallet's `boardAmount`), so it goes
// through with one coin, three or ten. A pass belongs to the wallet it began on: a wallet stopped
// or exchanged for another meanwhile has nothing of its handed to, counted for or said of the new one.
import 'dart:async';
import 'dart:convert';

import 'package:ambra/src/data/app_store.dart';
import 'package:ambra/src/data/ark_btc_service.dart';
import 'package:ambra/src/data/ark_limits.dart';
import 'package:ambra/src/data/user_onchain.dart';
import 'package:ambra/src/data/btc_state.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

/// The phrase, in memory.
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

/// Script lengths: a board's funding address is taproot, the kit's change P2WPKH.
const _p2tr = 34, _p2wpkh = 22, _dust = 294;

/// The core's fee for `nin` P2WPKH inputs to outputs of these script lengths, at 2 sat/vB
/// (btc_confirmed.rs `fee_at`).
int _feeAt(int nin, List<int> outs) => ((10.75 + 68 * nin + outs.fold<int>(0, (s, l) => s + 9 + l)).ceil() * 2.0).ceil();

/// What draining `n` confirmed coins to a board's funding costs (the core's `btc_drain_fee`).
int _drain(int n) => _feeAt(n, [_p2tr]);

/// The core as a board uses it: the coins at the address, each confirmed or not, and the ark.
class _Core implements RustLibApi {
  /// The coins at the address: (sats, confirmed).
  List<(int, bool)> coins = [];
  final List<String> calls = [];

  /// What the kit was asked to pay the board's funding address, in order.
  final List<BigInt> prepared = [];
  final List<String> boardedTx = [];

  /// How many inputs each drain fee was asked for.
  final List<int> drainAsked = [];

  /// Steps held until the test lets them go (the wallet is switched meanwhile), by call name; and
  /// each step's arrival.
  final Map<String, Completer<void>> gates = {};
  final Map<String, Completer<void>> reached = {};

  int get confirmed => coins.where((c) => c.$2).fold(0, (s, c) => s + c.$1);
  int get unconfirmed => coins.where((c) => !c.$2).fold(0, (s, c) => s + c.$1);

  Future<T> _step<T>(String name, T Function() answer) async {
    final at = reached[name];
    if (at != null && !at.isCompleted) at.complete();
    final gate = gates[name];
    if (gate != null) await gate.future;
    return answer();
  }

  /// The core's selection over the confirmed coins (btc_confirmed.rs `select`): the largest first
  /// until they cover the amount and a change output's fee; change at or below dust, or a drain
  /// whose coins do not cover a change output's fee besides, goes to the fee. Anything else it
  /// cannot cover is refused, as the core refuses it.
  core.BtcTx _select(BigInt amountSats) {
    final amount = amountSats.toInt();
    final pool = coins.where((c) => c.$2).map((c) => c.$1).toList()..sort((a, b) => b.compareTo(a));
    if (pool.isEmpty) throw StateError('no confirmed BTC to move');
    var sum = 0, n = 0;
    for (final v in pool) {
      sum += v;
      n++;
      if (sum >= amount + _feeAt(n, [_p2tr, _p2wpkh])) break;
    }
    final withChange = _feeAt(n, [_p2tr, _p2wpkh]);
    int fee;
    if (sum >= amount + withChange && sum - amount - withChange > _dust) {
      fee = withChange;
    } else if (sum >= amount + _feeAt(n, [_p2tr])) {
      fee = sum - amount;
    } else {
      throw StateError('insufficient confirmed BTC for amount + fee');
    }
    prepared.add(amountSats);
    return core.BtcTx(hex: 'aa${prepared.length}', txid: 'tx${prepared.length}', feeSats: '$fee', vsize: BigInt.from(153), inputs: n);
  }

  @override
  dynamic noSuchMethod(Invocation i) {
    final name = RegExp(r'"(.*)"').firstMatch(i.memberName.toString())!.group(1)!;
    calls.add(name);
    switch (name) {
      case 'crateApiBtcConfirmed':
        return _step(
            name,
            () => core.BtcConfirmed(
                confirmedSats: '$confirmed', unconfirmedSats: '$unconfirmed', confirmedCoins: coins.where((c) => c.$2).length));
      // The balance a scan reads counts every coin, confirmed or not.
      case 'crateApiBtcSync':
        return _step(name, () => core.BtcBalance(balanceSats: '${confirmed + unconfirmed}', externalNext: 0, changeNext: 0));
      case 'crateApiBtcDrainFee':
        expect(i.namedArguments[#address], 'tb1pboard');
        expect(i.namedArguments[#feeRate], ArkBtcService.boardFeeRate);
        final n = i.namedArguments[#inputs] as int;
        drainAsked.add(n);
        return '${_drain(n)}';
      case 'crateApiBtcPrepareConfirmed':
        return _step(name, () => _select(i.namedArguments[#amountSats] as BigInt));
      case 'crateApiArkBtcArkBoardAddress':
        return _step(name, () => jsonEncode({'address': 'tb1pboard', 'key_index': 7, 'expiry_height': 900}));
      case 'crateApiArkBtcArkBoardWith':
        boardedTx.add(i.namedArguments[#txHex] as String);
        return _step(name, () => jsonEncode({'amount': '${prepared.last}', 'funding_txid': 'tx', 'broadcast_error': null}));
      case 'crateApiArkBtcArkSync':
        return _step(name, () => '{}');
      case 'crateApiArkBtcArkBalance':
        return _step(name, () => jsonEncode(_balance));
    }
    return super.noSuchMethod(i);
  }
}

/// The ark's figures: its least board 20 000 sat (the wallet boards from 21 000), nothing held.
const _balance = {'min_board': '20000', 'boards_in_progress': 0, 'spendable': '0'};

/// Another wallet's ark, opened while a pass of the first was under way.
const _other = {'min_board': '20000', 'boards_in_progress': 0, 'spendable': '777', 'wallet': 'B'};

void main() {
  final mock = _Core();
  setUpAll(() => RustLib.initMock(api: mock));

  setUp(() {
    final service = ArkBtcService.instance;
    final boards = service.boardsMade;
    final store = AppStore.instance;
    final chain = BtcState.instance.last;
    AppStore.instance = _MemStore();
    // No band: every confirmed sat at the address may move in.
    debugArkLimits = ArkLimits(btc: const ArkFigures(board: null, hold: null, direct: null), asset: kArkLimits.asset);
    mock
      ..coins = []
      ..calls.clear()
      ..prepared.clear()
      ..boardedTx.clear()
      ..drainAsked.clear()
      ..gates.clear()
      ..reached.clear();
    service.open = true;
    service.balance = Map<String, dynamic>.from(_balance);
    addTearDown(() {
      for (final g in mock.gates.values) {
        if (!g.isCompleted) g.complete();
      }
      service.open = false;
      service.stop();
      service.boardsMade = boards;
      service.boardError = null;
      BtcState.instance.last = chain;
      AppStore.instance = store;
      debugArkLimits = null;
    });
  });

  /// Holds the step [name] until the returned completer is completed; [arrived] completes once the
  /// pass is at it.
  ({Completer<void> gate, Future<void> arrived}) hold(String name) {
    final gate = Completer<void>(), arrived = Completer<void>();
    mock.gates[name] = gate;
    mock.reached[name] = arrived;
    return (gate: gate, arrived: arrived.future);
  }

  /// The wallet stopped and another opened, as a switch does (wallet_switch.dart, then start()).
  void switchWallet() {
    final service = ArkBtcService.instance;
    service.open = false; // no native handle was opened
    service.stop();
    service.open = true;
    service.balance = Map<String, dynamic>.from(_other);
    BtcState.instance.last = core.BtcBalance(balanceSats: '777', externalNext: 0, changeNext: 0);
  }

  test('explicit bring-in reads confirmed funds and checkpoints its bounded fee before broadcast', () async {
    final service = ArkBtcService.instance;
    mock.coins = [(100000, true), (900000, false)];
    final plan = await service.chainMoney();
    expect(plan!.atoms, BigInt.from(100000));
    expect(mock.boardedTx, isEmpty);
    var saved = false;
    final fee = await service.bringIn(BigInt.from(50000), plan.margin, (fee) async {
      expect(mock.boardedTx, isEmpty);
      expect(fee <= plan.margin, true);
      saved = true;
    });
    expect(saved, true);
    expect(fee > BigInt.zero, true);
    expect(mock.boardedTx, hasLength(1));
  });

  for (final field in ['boards_in_progress', 'pending_board', 'pending_in_round', 'claimable_lightning_receive']) {
    test('funding unavailable while $field is positive', () async {
      final service = ArkBtcService.instance;
      service.balance = {...?service.balance, field: field == 'boards_in_progress' ? 1 : '1'};
      expect(await service.chainMoney(), isNull);
      expect(mock.calls, isEmpty);
    });
  }

  test('explicit bring-in refuses a fee above review without broadcasting', () async {
    final service = ArkBtcService.instance;
    mock.coins = [(100000, true)];
    await expectLater(service.bringIn(BigInt.from(50000), BigInt.one, (_) async => fail('not prepared')),
      throwsA(isA<BringRefusal>()));
    expect(mock.boardedTx, isEmpty);
  });

  test('explicit bring-in wallet switch during checkpoint never broadcasts', () async {
    final service = ArkBtcService.instance;
    mock.coins = [(100000, true)];
    await expectLater(service.bringIn(BigInt.from(50000), BigInt.from(2000), (_) async => switchWallet()),
      throwsA(isA<BringRefusal>()));
    expect(mock.boardedTx, isEmpty);
  });

  test('a payment still in the mempool is not boarded; once confirmed it is, at once', () async {
    final service = ArkBtcService.instance;
    final boards = service.boardsMade;
    // A faucet payment of 100 000 sat, not yet in a block (the testnet boarded 99 518 sat of it).
    mock.coins = [(100000, false)];
    await service.autoBoard();
    expect(mock.calls, contains('crateApiBtcConfirmed'));
    expect(mock.prepared, isEmpty);
    expect(mock.boardedTx, isEmpty);
    expect(mock.calls, isNot(contains('crateApiArkBtcArkBoardAddress')));
    expect(service.boardsMade, boards);
    // Waiting for a block is no refusal.
    expect(service.boardError, isNull);

    // Its block comes: the next pass boards it, with no refusal's wait between.
    mock.coins = [(100000, true)];
    await service.autoBoard();
    expect(mock.boardedTx, hasLength(1));
    expect(mock.drainAsked, [1]);
    expect(mock.prepared, [BigInt.from(100000 - _drain(1))]);
    expect(service.boardsMade, boards + 1);
    expect(service.boardError, isNull);
  });

  test('requested board waits for unconfirmed coins without a refusal', () async {
    final service = ArkBtcService.instance;
    mock.coins = [(100000, false)];
    service.boardFor(BigInt.from(50000));
    await Future<void>.delayed(Duration.zero);
    expect(mock.calls, contains('crateApiBtcConfirmed'));
    expect(service.boardError, isNull);
    expect(mock.boardedTx, isEmpty);
    mock.coins = [(100000, true)];
    await service.autoBoard();
    expect(mock.boardedTx, hasLength(1));
    expect(service.boardError, isNull);
  });

  test('stop clears both opening and boarding errors', () {
    final service = ArkBtcService.instance;
    service.lastError = StateError('opening failed');
    service.boardError = StateError('boarding failed');
    service.open = false;
    service.stop();
    expect(service.lastError, isNull);
    expect(service.boardError, isNull);
  });

  test('confirmed and unconfirmed BTC together: only the confirmed part is boarded', () async {
    final service = ArkBtcService.instance;
    mock.coins = [(30000, true), (100000, false)];
    await service.autoBoard();
    expect(mock.boardedTx, hasLength(1));
    // The board is the confirmed 30 000 sat less its fee; the 100 000 unconfirmed stays at the address.
    expect(mock.drainAsked, [1]);
    expect(mock.prepared, [BigInt.from(30000 - _drain(1))]);
    // Every build was asked of the confirmed coins alone, never of the kit's payment from every coin.
    expect(mock.calls, isNot(contains('crateApiBtcPrepare')));
    expect(service.boardError, isNull);
  });

  test('unconfirmed BTC never lifts the confirmed part over the least board', () async {
    final service = ArkBtcService.instance;
    // 15 000 confirmed is under the least board (21 000); 500 000 more is in the mempool.
    mock.coins = [(15000, true), (500000, false)];
    await service.autoBoard();
    expect(mock.prepared, isEmpty);
    expect(mock.boardedTx, isEmpty);
    expect(service.boardError, isNull);
  });

  test('three or ten confirmed coins are drained, the fee priced for every one of them', () async {
    final service = ArkBtcService.instance;
    for (final n in [3, 10]) {
      mock
        ..coins = [for (var i = 1; i <= n; i++) (8000 + 1000 * i, true), (400000, false)]
        ..prepared.clear()
        ..boardedTx.clear()
        ..drainAsked.clear();
      service.balance = Map<String, dynamic>.from(_balance);
      final boards = service.boardsMade;
      final have = mock.confirmed;
      await service.autoBoard();
      expect(service.boardError, isNull, reason: '$n coins');
      expect(mock.drainAsked, [n], reason: 'priced for $n inputs');
      expect(mock.prepared, [BigInt.from(have - _drain(n))], reason: '$n coins: everything less the drain\'s fee');
      expect(mock.boardedTx, hasLength(1));
      expect(service.boardsMade, boards + 1);
    }
    // Priced for one input and 200 sat more, as it was, the core refuses the drain of three coins:
    // the board failed at every pass, ten minutes apart.
    mock.coins = [(9000, true), (10000, true), (11000, true)];
    expect(_feeAt(1, [_p2tr, _p2wpkh]) + 200, lessThan(_drain(3)));
    expect(() => mock._select(BigInt.from(30000 - _feeAt(1, [_p2tr, _p2wpkh]) - 200)), throwsStateError);
  });

  test('two passes at once: the second finds the first under way and builds nothing', () async {
    final service = ArkBtcService.instance;
    mock.coins = [(100000, true)];
    final first = service.autoBoard();
    final second = service.autoBoard(asked: true);
    await Future.wait([first, second]);
    expect(mock.calls.where((c) => c == 'crateApiBtcConfirmed'), hasLength(1));
    expect(mock.boardedTx, hasLength(1));
    expect(service.boardError, isNull);
  });

  test('a wallet exchanged while its board is built: nothing of it reaches the new wallet', () async {
    final service = ArkBtcService.instance;
    final boards = service.boardsMade;
    mock.coins = [(9000, true), (10000, true), (11000, true)];
    final build = hold('crateApiBtcPrepareConfirmed');
    final pass = service.autoBoard();
    await build.arrived;
    switchWallet();
    // The new wallet's own pass waits for the old one to step aside.
    await service.autoBoard();
    expect(mock.calls.where((c) => c == 'crateApiBtcConfirmed'), hasLength(1));
    build.gate.complete();
    await pass;
    // The old wallet's funding is never handed to the new wallet's ark, and nothing of it is counted.
    expect(mock.boardedTx, isEmpty);
    expect(service.balance, _other);
    expect(service.boardsMade, boards);
    expect(service.boardError, isNull);
    expect(mock.calls, isNot(contains('crateApiBtcSync')));
    expect(BtcState.instance.last?.balanceSats, '777');
    // The new wallet boards at once: no wait, no pass left holding the board.
    await service.autoBoard();
    expect(mock.boardedTx, hasLength(1));
    expect(service.boardsMade, boards + 1);
  });

  test('a refusal met after the wallet was exchanged is not the new wallet\'s', () async {
    final service = ArkBtcService.instance;
    mock.coins = [(100000, true)];
    final address = hold('crateApiArkBtcArkBoardAddress');
    final pass = service.autoBoard();
    await address.arrived;
    switchWallet();
    // The old wallet's ark is closed: its answer is a refusal.
    mock.gates.remove('crateApiArkBtcArkBoardAddress');
    address.gate.completeError(StateError('the Bitcoin wallet is not open'));
    await pass;
    expect(service.boardError, isNull);
    expect(service.balance, _other);
    // No ten minutes' wait was set for the new wallet: it boards at once.
    await service.autoBoard();
    expect(mock.boardedTx, hasLength(1));
    expect(service.boardError, isNull);
  });

  test('a wallet exchanged while its board registers: nothing after it is counted for the new one', () async {
    final service = ArkBtcService.instance;
    final boards = service.boardsMade;
    mock.coins = [(100000, true)];
    final registering = hold('crateApiArkBtcArkBoardWith');
    final pass = service.autoBoard();
    await registering.arrived;
    switchWallet();
    registering.gate.complete();
    await pass;
    expect(mock.boardedTx, hasLength(1), reason: 'registered with the wallet it was built for');
    expect(service.boardsMade, boards);
    expect(service.balance, _other);
    expect(mock.calls, isNot(contains('crateApiArkBtcArkSync')));
    expect(mock.calls, isNot(contains('crateApiBtcSync')));
    expect(BtcState.instance.last?.balanceSats, '777');
  });

  test('a wallet exchanged while the address is read again after a board: its figure is not the new one\'s', () async {
    final service = ArkBtcService.instance;
    mock.coins = [(100000, true)];
    final scan = hold('crateApiBtcSync');
    final pass = service.autoBoard();
    await scan.arrived;
    switchWallet();
    scan.gate.complete();
    await pass;
    expect(BtcState.instance.last?.balanceSats, '777');
    expect(service.balance, _other);
    expect(mock.calls, isNot(contains('crateApiArkBtcArkBalance')));
  });

  test('a balance read begun on a wallet since exchanged is not the new one\'s', () async {
    final service = ArkBtcService.instance;
    final read = hold('crateApiArkBtcArkBalance');
    final refreshing = service.refresh();
    await read.arrived;
    switchWallet();
    read.gate.complete();
    await refreshing;
    expect(service.balance, _other);
  });

  test('an asked board with arriving ark BTC or unconfirmed coins clears prior boardError without failing', () async {
    final service = ArkBtcService.instance;
    service.boardError = StateError('earlier failure');
    service.balance = {
      'spendable': '0',
      'pending_in_round': '100000',
      'min_board': '20000',
      'max_board': '1000000',
    };
    mock.coins = [];
    await service.autoBoard(asked: true);
    expect(service.boardError, isNull);
    expect(mock.boardedTx, isEmpty);

    service.boardError = StateError('earlier failure');
    service.balance = {
      'spendable': '0',
      'pending_in_round': '0',
      'min_board': '20000',
      'max_board': '1000000',
    };
    mock.coins = [(50000, false)];
    await service.autoBoard(asked: true);
    expect(service.boardError, isNull);
    expect(mock.boardedTx, isEmpty);
  });
}
