// Write first, then move coins: a placed order's record (its only reclaim data) is stored, and read
// back from both of its copies, before the covenant is funded; a failed write refuses the funding. A
// record whose funding is never seen clears itself.

import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/placed_orders.dart';
import 'package:ambra/src/data/secure_store.dart';
import 'package:ambra/src/data/trade_slots.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'support/android_fss_sim.dart';
import 'support/test_wallet.dart';

class _BrokenMirror extends MemMirror {
  @override
  Future<void> write(String listKey, String value) async => throw const FileSystemException('disk full');
}

final _spk = '5120${'cc' * 32}';
const _addr = 'tex1qcovenant';

PlacedCovenant unfunded({int createdMs = 1000, bool pegged = false}) => PlacedCovenant(
      covTxid: '',
      covVout: kVoutUnknown,
      pay: 'aa' * 32,
      receive: 'bb' * 32,
      sellAtoms: '1000',
      recvAtoms: '2000',
      makerIndex: 7,
      covenantSpkHex: _spk,
      preparedJson: '{"recipe":1}',
      expiryLocktime: 5,
      posted: false,
      createdMs: createdMs,
      pegged: pegged,
      advertiseAs: pegged ? 'btc' : null,
      covenantAddress: _addr,
    );

late AndroidFssSim sim;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    sim = AndroidFssSim()..install();
    TradeListStore.mirror = MemMirror();
    SecureSession.reset();
  });
  tearDown(SecureSession.reset);

  test('the record is in both copies before funding', () async {
    await PlacedOrders.putBeforeFunding(unfunded());
    expect(jsonDecode(sim.enc[kPlacedOrdersKey.name]!), hasLength(1));
    expect(jsonDecode((await TradeListStore.mirror.read(kPlacedOrdersKey.name))!), hasLength(1));
    final rec = (await PlacedOrders.list()).single;
    expect(rec.funded, isFalse);
    expect(rec.preparedJson, '{"recipe":1}');
  });

  // The record as each funding flow builds it: the swap screen's plain order and the bridge service's
  // pegged one, written with the wallet open as on a phone.
  for (final pegged in [false, true]) {
    test('${pegged ? 'the bridge service' : 'the swap screen'}: written and read back with its owner', () async {
      expect(SecureSession.walletFp, kTestWalletFp);
      await PlacedOrders.putBeforeFunding(unfunded(pegged: pegged));
      for (final raw in [sim.enc[kPlacedOrdersKey.name], await TradeListStore.mirror.read(kPlacedOrdersKey.name)]) {
        final rec = (jsonDecode(raw!) as List).single as Map;
        expect(rec['wfp'], kTestWalletFp);
        expect(rec['pegged'], pegged);
      }
    });
  }

  test('a record that reads back as another wallet\'s refuses the funding', () async {
    await PlacedOrders.putBeforeFunding(unfunded());
    SecureSession.walletFp = 'another wallet';
    await expectLater(PlacedOrders.putBeforeFunding(unfunded()), throwsA(isA<StateError>()));
  });

  test('with no wallet open, nothing is funded', () async {
    SecureSession.walletFp = null;
    await expectLater(PlacedOrders.putBeforeFunding(unfunded()), throwsA(isA<StateError>()));
    expect(sim.enc[kPlacedOrdersKey.name], isNull);
  });

  test('a file copy that cannot be written refuses the funding', () async {
    TradeListStore.mirror = _BrokenMirror();
    await expectLater(PlacedOrders.putBeforeFunding(unfunded()), throwsA(isA<StateError>()));
  });

  test('a session that cannot read its secure store refuses the funding', () async {
    SecureSession.state = SecureState.unavailable;
    await expectLater(PlacedOrders.putBeforeFunding(unfunded()), throwsA(isA<SecureStoreUnavailable>()));
  });

  test('both funding flows store the record before they broadcast', () {
    for (final f in ['lib/src/screens/swap_screen.dart', 'lib/src/data/sbtc_peg_service.dart']) {
      final src = File(f).readAsStringSync();
      final first = src.indexOf('PlacedOrders.putBeforeFunding(');
      final broadcast = src.indexOf('core.finalizeAndBroadcast(', first < 0 ? 0 : first - 4000);
      expect(first, greaterThan(0), reason: f);
      expect(broadcast, greaterThan(first), reason: '$f: the record comes first');
      // No broadcast of a covenant funding before the record in the same function.
      final fnStart = src.lastIndexOf('Future<', first);
      expect(src.substring(fnStart, first).contains('finalizeAndBroadcast'), isFalse, reason: f);
    }
  });

  group('an order whose funding was not learned', () {
    http.Response txs(List<Object> list) => http.Response(jsonEncode(list), 200);

    test('funded at its address: it gets its transaction', () async {
      await PlacedOrders.put(unfunded());
      await PlacedOrders.resolveUnfunded(get: (_) async => txs([
            {'txid': 'f1' * 32, 'vout': [{'scriptpubkey': 'other'}, {'scriptpubkey': _spk}]},
          ]));
      final rec = (await PlacedOrders.list()).single;
      expect(rec.covTxid, 'f1' * 32);
      expect(rec.covVout, 1);
    });

    test('never funded, older than an hour: it clears itself', () async {
      await PlacedOrders.put(unfunded(createdMs: 0));
      await PlacedOrders.resolveUnfunded(get: (_) async => txs([]), nowMs: kUnfundedOrderTtl.inMilliseconds + 1);
      expect(await PlacedOrders.list(), isEmpty);
    });

    test('not funded yet, recent, or the lookup fails: kept', () async {
      await PlacedOrders.put(unfunded(createdMs: 0));
      await PlacedOrders.resolveUnfunded(get: (_) async => txs([]), nowMs: 1000);
      await PlacedOrders.resolveUnfunded(get: (_) async => http.Response('down', 503), nowMs: 1 << 40);
      expect(await PlacedOrders.list(), hasLength(1));
    });
  });
}
