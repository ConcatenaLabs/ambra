// #211: BTC at the address moves into the ark only once it is confirmed, and only confirmed coins
// fund the board (the web wallet's `btcDrainUnsigned`).
import 'dart:convert';

import 'package:ambra/src/data/app_store.dart';
import 'package:ambra/src/data/ark_btc_service.dart';
import 'package:ambra/src/data/ark_limits.dart';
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

/// What the core prices a payment from one confirmed coin to a board's (taproot) funding address
/// with change, at 2 sat/vB; the board leaves 200 sat more for further inputs.
const _fee = 306;

/// The core as a board uses it: the coins at the address, each confirmed or not, and the ark.
class _Core implements RustLibApi {
  /// The coins at the address: (sats, confirmed).
  List<(int, bool)> coins = [];
  final List<String> calls = [];

  /// What the kit was asked to pay the board's funding address, in order (the probe, then the board).
  final List<BigInt> prepared = [];
  final List<String> boardedTx = [];

  int get confirmed => coins.where((c) => c.$2).fold(0, (s, c) => s + c.$1);
  int get unconfirmed => coins.where((c) => !c.$2).fold(0, (s, c) => s + c.$1);

  @override
  dynamic noSuchMethod(Invocation i) {
    final name = RegExp(r'"(.*)"').firstMatch(i.memberName.toString())!.group(1)!;
    calls.add(name);
    switch (name) {
      case 'crateApiBtcConfirmed':
        return Future.value(core.BtcConfirmed(
            confirmedSats: '$confirmed',
            unconfirmedSats: '$unconfirmed',
            confirmedCoins: coins.where((c) => c.$2).length));
      // The balance a scan reads counts every coin, confirmed or not.
      case 'crateApiBtcSync':
        return Future.value(core.BtcBalance(balanceSats: '${confirmed + unconfirmed}', externalNext: 0, changeNext: 0));
      case 'crateApiBtcPrepareConfirmed':
        final amount = i.namedArguments[#amountSats] as BigInt;
        // Confirmed coins only pay: what they cannot cover is refused, as the core refuses it.
        if (amount + BigInt.from(_fee) > BigInt.from(confirmed)) {
          return Future<core.BtcTx>.error(StateError('insufficient confirmed BTC for amount + fee'));
        }
        prepared.add(amount);
        return Future.value(core.BtcTx(
            hex: 'aa${prepared.length}', txid: 'tx${prepared.length}', feeSats: '$_fee', vsize: BigInt.from(153), inputs: 1));
      case 'crateApiArkBtcArkBoardAddress':
        return Future.value(jsonEncode({'address': 'tb1pboard', 'key_index': 7, 'expiry_height': 900}));
      case 'crateApiArkBtcArkBoardWith':
        boardedTx.add(i.namedArguments[#txHex] as String);
        return Future.value(jsonEncode({'amount': '${prepared.last}', 'funding_txid': 'tx', 'broadcast_error': null}));
      case 'crateApiArkBtcArkSync':
        return Future.value('{}');
      case 'crateApiArkBtcArkBalance':
        return Future.value(jsonEncode(_balance));
    }
    return super.noSuchMethod(i);
  }
}

/// The ark's figures: its least board 20 000 sat (the wallet boards from 21 000), nothing held.
const _balance = {'min_board': '20000', 'boards_in_progress': 0, 'spendable': '0'};

void main() {
  final mock = _Core();
  setUpAll(() => RustLib.initMock(api: mock));

  setUp(() {
    final service = ArkBtcService.instance;
    final boards = service.boardsMade;
    final store = AppStore.instance;
    AppStore.instance = _MemStore();
    // No band: every confirmed sat at the address may move in.
    debugArkLimits = ArkLimits(btc: const ArkFigures(board: null, hold: null, direct: null), asset: kArkLimits.asset);
    mock
      ..coins = []
      ..calls.clear()
      ..prepared.clear()
      ..boardedTx.clear();
    service.open = true;
    service.balance = Map<String, dynamic>.from(_balance);
    addTearDown(() {
      service.open = false;
      service.stop();
      service.boardsMade = boards;
      service.boardError = null;
      AppStore.instance = store;
      debugArkLimits = null;
    });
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
    expect(mock.prepared.last, BigInt.from(100000 - _fee - 200));
    expect(service.boardsMade, boards + 1);
    expect(service.boardError, isNull);
  });

  test('confirmed and unconfirmed BTC together: only the confirmed part is boarded', () async {
    final service = ArkBtcService.instance;
    mock.coins = [(30000, true), (100000, false)];
    await service.autoBoard();
    expect(mock.boardedTx, hasLength(1));
    // The board is the confirmed 30 000 sat less its fee; the 100 000 unconfirmed stays at the address.
    expect(mock.prepared.last, BigInt.from(30000 - _fee - 200));
    for (final amount in mock.prepared) {
      expect(amount + BigInt.from(_fee) <= BigInt.from(mock.confirmed), isTrue, reason: '$amount');
    }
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
}
