// A resting order comes back from the note its funding carries (ambra#254): after a restore from the
// phrase or a reinstall, My orders lists it again at the coin it rests at, ready for Reclaim; an
// order filled or taken back is not listed again, and nothing the phone wrote is replaced.

import 'dart:async';
import 'dart:convert';

import 'package:ambra/src/data/app_store.dart';
import 'package:ambra/src/data/order_notes.dart';
import 'package:ambra/src/data/placed_orders.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/screens/my_orders_screen.dart';
import 'package:ambra/src/widgets/widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

class _Store implements AppStore {
  final Map<String, String> data = {};
  bool broken = false; // every read throws, as when the keystore key is lost
  @override
  Future<String?> read(String name) async {
    if (broken) throw StoreUnreadable(name, 'keystore key lost');
    return data[name];
  }

  @override
  Future<void> write(String name, String value) async {
    if (broken) throw StoreUnreadable(name, 'keystore key lost');
    data[name] = value;
  }

  @override
  Future<void> delete(String name) async => data.remove(name);
  @override
  Future<void> setAside(String name) async => data.remove(name);
}

const _pay = '2a515539da5e6a60caa7766ecd65bac0c10d15717ddd2088844ba58f4d04b9de';
const _recv = 'e39685e718516156679088d9400d11a1eb82bf7cc27c5b9f5a614b8c91246d13';
String _spk(String b) => '5120${b * 32}';

core.NoteOrder _found(String spk, {String fund = 'f1', int expiry = 4321, int maker = 7}) => core.NoteOrder(
      fundTxid: fund * 32,
      fundVout: 1,
      pay: _pay,
      receive: _recv,
      sellAtoms: '1000000',
      recvAtoms: '900',
      makerIndex: maker,
      covenantSpkHex: spk,
      preparedJson: '{"spk_hex":"$spk","maker_index":$maker}',
      expiryLocktime: expiry,
    );

PlacedCovenant _placed(String spk, {String txid = 'aa', int vout = 0}) => PlacedCovenant(
      covTxid: txid * 32,
      covVout: vout,
      pay: _pay,
      receive: _recv,
      sellAtoms: '5',
      recvAtoms: '6',
      makerIndex: 1,
      covenantSpkHex: spk,
      preparedJson: '{}',
      expiryLocktime: 100,
      posted: true,
      createdMs: 1,
    );

/// An explorer that knows, per script id, its unspent coins and its history; a script it was not
/// told of fails its read.
class _Explorer {
  final Map<String, List<Map<String, Object?>>> utxo = {};
  final Map<String, List<Map<String, Object?>>> txs = {};
  final List<String> asked = [];

  void rests(String spk, {required String txid, required int vout, required int value, String asset = _pay}) {
    final id = explorerScriptHash(spk);
    (utxo[id] ??= []).add({'txid': txid, 'vout': vout, 'value': value, 'asset': asset, 'status': {'confirmed': true}});
    (txs[id] ??= []).add({'txid': txid, 'status': {'confirmed': true}});
  }

  void gone(String spk, {bool confirmed = true}) {
    final id = explorerScriptHash(spk);
    utxo[id] = [];
    txs[id] = [
      {'txid': 'f' * 64, 'status': {'confirmed': true}},
      {'txid': 'e' * 64, 'status': {'confirmed': confirmed}},
    ];
  }

  Future<http.Response> get(Uri u) async {
    asked.add(u.path);
    final m = RegExp(r'/scripthash/([0-9a-f]{64})/(utxo|txs)$').firstMatch(u.path);
    if (m == null) return http.Response('not found', 404);
    final list = (m.group(2) == 'utxo' ? utxo : txs)[m.group(1)];
    if (list == null) return http.Response('busy', 503);
    return http.Response(jsonEncode(list), 200);
  }
}

void main() {
  late _Store store;
  setUp(() {
    store = _Store();
    AppStore.instance = store;
    OrderNotes.reset();
  });

  test('the explorer is asked by the plain SHA-256 of the script (its recorded testnet answer)', () {
    // sequentia-web-wallet tooling/fixtures/explorer-scripthash-answer.json: the coin is listed
    // under this id, and nothing under its byte-reversed form.
    expect(explorerScriptHash('5120795339b740b8c2927fde9aa4a9d920519693b491b88be2439e0a7052a6d59173'),
        '5ff65f73fff93a0594e568828104d63972d1eb4b692dd4c9586c8605b8f7df2d');
    expect(() => explorerScriptHash('51z0'), throwsFormatException);
    expect(() => explorerScriptHash(''), throwsFormatException);
  });

  group('where an order\'s coin rests', () {
    test('the largest unspent coin of the asset locked, wherever a partial fill re-rested it', () async {
      final x = _Explorer()
        ..rests(_spk('11'), txid: 'a' * 64, vout: 0, value: 400)
        ..rests(_spk('11'), txid: 'b' * 64, vout: 2, value: 600000)
        ..rests(_spk('11'), txid: 'c' * 64, vout: 1, value: 9000000, asset: _recv); // not the asset locked
      final at = await restingCoin(_spk('11'), _pay.toUpperCase(), get: x.get);
      expect(at, isA<RestsAt>());
      at as RestsAt;
      expect((at.txid, at.vout, at.value), ('b' * 64, 2, BigInt.from(600000)));
    });

    test('gone only when nothing is left and every transaction of the script is in a block', () async {
      final x = _Explorer()
        ..gone(_spk('22'))
        ..gone(_spk('33'), confirmed: false);
      x.utxo[explorerScriptHash(_spk('44'))] = [];
      x.txs[explorerScriptHash(_spk('44'))] = [];
      expect(await restingCoin(_spk('22'), _pay, get: x.get), isA<Gone>());
      expect(await restingCoin(_spk('33'), _pay, get: x.get), isNull, reason: 'a spend still in the mempool');
      expect(await restingCoin(_spk('44'), _pay, get: x.get), isNull, reason: 'nothing indexed yet');
      await expectLater(restingCoin(_spk('55'), _pay, get: x.get), throwsException, reason: 'a failed read decides nothing');
    });

    test('the tip\'s median time is read from the tip block', () async {
      Future<http.Response> get(Uri u) async {
        if (u.path.endsWith('/blocks/tip/hash')) return http.Response('${'ab' * 32}\n', 200);
        if (u.path.endsWith('/block/${'ab' * 32}')) return http.Response(jsonEncode({'mediantime': 1794551401}), 200);
        return http.Response('no', 404);
      }

      expect(await tipMedianTime(get: get), 1794551401);
      await expectLater(tipMedianTime(get: (u) async => http.Response('no', 500)), throwsException);
    });
  });

  group('restore', () {
    test('an order its note rebuilds goes back in My orders, at its coin, ready for Reclaim', () async {
      await PlacedOrders.put(_placed(_spk('0a')));
      final x = _Explorer()..rests(_spk('11'), txid: 'b' * 64, vout: 2, value: 600000);
      List<String>? known;
      final n = await OrderNotes.restore(
        scan: (k) async {
          known = k;
          return [_found(_spk('0a')), _found(_spk('11'), expiry: 1794551400, maker: 65535)];
        },
        get: x.get,
        nowMs: 77,
      );
      expect(n, 1);
      expect(known, [_spk('0a')], reason: 'the core skips what the records hold');
      final list = await PlacedOrders.list();
      expect(list.length, 2);
      final r = list.first;
      expect(r.fromNote, isTrue);
      expect(r.posted, isFalse);
      expect(r.key, '${'b' * 64}:2', reason: 'the coin it rests at now, not the funding');
      expect((r.pay, r.receive, r.sellAtoms, r.recvAtoms), (_pay, _recv, '600000', '900'),
          reason: 'the live remainder amount locked at the coin, not the original funding');
      expect((r.makerIndex, r.expiryLocktime, r.covenantSpkHex), (65535, 1794551400, _spk('11')));
      expect(r.preparedJson, '{"spk_hex":"${_spk('11')}","maker_index":65535}');
      expect(r.createdMs, 77);
      // It survives storage, and the record this phone wrote is untouched.
      final back = PlacedCovenant.fromJson(jsonDecode(jsonEncode(r.toJson())) as Map<String, dynamic>);
      expect(back.fromNote, isTrue);
      expect(list.last.toJson(), _placed(_spk('0a')).toJson());
      expect(_placed(_spk('0a')).toJson().containsKey('fromNote'), isFalse, reason: 'records written here keep their shape');
    });

    test('an order filled or taken back is not listed, and one that cannot be located now is asked again', () async {
      final x = _Explorer()..gone(_spk('22'));
      List<String>? known;
      Future<List<core.NoteOrder>> scan(List<String> k) async {
        known = k;
        return [_found(_spk('22')), _found(_spk('33'))].where((o) => !k.contains(o.covenantSpkHex)).toList();
      }

      expect(await OrderNotes.restore(scan: scan, get: x.get), 0);
      expect(await PlacedOrders.list(), isEmpty);
      // The explorer answers for the second script now: it comes back; the first is not asked again.
      x.rests(_spk('33'), txid: 'c' * 64, vout: 0, value: 1000000);
      x.asked.clear();
      expect(await OrderNotes.restore(scan: scan, get: x.get), 1);
      expect(known, contains(_spk('22')));
      expect(x.asked.where((p) => p.contains(explorerScriptHash(_spk('22')))), isEmpty);
      expect((await PlacedOrders.list()).single.covenantSpkHex, _spk('33'));
      // Found once: not put twice.
      expect(await OrderNotes.restore(scan: scan, get: x.get), 0);
      expect((await PlacedOrders.list()).length, 1);
    });

    test('a record the phone wrote is never replaced, whatever the note says', () async {
      // The placement's own record, written while the look was reading the chain.
      final x = _Explorer()..rests(_spk('11'), txid: 'b' * 64, vout: 1, value: 1000000);
      final n = await OrderNotes.restore(
        scan: (k) async {
          await PlacedOrders.put(_placed(_spk('11'), txid: 'f1', vout: 1));
          return [_found(_spk('11'))];
        },
        get: x.get,
      );
      expect(n, 0);
      final list = await PlacedOrders.list();
      expect(list.single.fromNote, isFalse);
      expect(list.single.posted, isTrue);
      // Same outpoint, another script: not added over it either.
      expect(await PlacedOrders.putIfNew(_placed(_spk('99'), txid: 'f1', vout: 1)), isFalse);
      expect(await PlacedOrders.putIfNew(_placed(_spk('99'), txid: 'f2', vout: 1)), isTrue);
    });

    test('an order just reclaimed is not found again while the explorer may not show the refund', () async {
      final x = _Explorer()..rests(_spk('11'), txid: 'b' * 64, vout: 1, value: 1000000);
      Future<List<core.NoteOrder>> scan(List<String> k) async =>
          [_found(_spk('11'))].where((o) => !k.contains(o.covenantSpkHex)).toList();
      OrderNotes.noteReclaimed(_spk('11').toUpperCase(), nowMs: 1000);
      expect(await OrderNotes.restore(scan: scan, get: x.get, nowMs: 1000 + 60 * 1000), 0);
      expect(await PlacedOrders.list(), isEmpty);
      // A refund that never reached a block leaves the coin resting: after the grace it comes back.
      final later = 1000 + OrderNotes.reclaimGrace.inMilliseconds;
      expect(await OrderNotes.restore(scan: scan, get: x.get, nowMs: later), 1);
    });

    test('records that cannot be read are never written over, and the chain is not read', () async {
      store.broken = true;
      var scanned = false;
      await expectLater(
        OrderNotes.restore(scan: (k) async {
          scanned = true;
          return [_found(_spk('11'))];
        }),
        throwsA(isA<StoreUnreadable>()),
      );
      expect(scanned, isFalse);
      store.broken = false;
      expect(store.data, isEmpty);
    });

    test('a restored order later partly filled moves to its live remainder, where Reclaim can spend it', () async {
      final x = _Explorer()..rests(_spk('11'), txid: 'b' * 64, vout: 2, value: 1000000);
      Future<List<core.NoteOrder>> scan(List<String> k) async =>
          [_found(_spk('11'))].where((o) => !k.contains(o.covenantSpkHex)).toList();
      expect(await OrderNotes.restore(scan: scan, get: x.get, nowMs: 1000), 1);
      expect((await PlacedOrders.list()).single.key, '${'b' * 64}:2');
      // A taker fills part of it: the funding coin is spent, a remainder rests at the same script.
      final id = explorerScriptHash(_spk('11'));
      x.utxo[id] = [
        {'txid': 'd' * 64, 'vout': 0, 'value': 250000, 'asset': _pay, 'status': {'confirmed': true}},
      ];
      x.txs[id] = [
        {'txid': 'b' * 64, 'status': {'confirmed': true}},
        {'txid': 'd' * 64, 'status': {'confirmed': true}},
      ];
      final later = 1000 + OrderNotes.reclaimGrace.inMilliseconds;
      expect(await OrderNotes.restore(scan: scan, get: x.get, nowMs: later), 0);
      final r = (await PlacedOrders.list()).single;
      expect(r.key, '${'d' * 64}:0', reason: 'the outpoint Reclaim spends is the live one');
      expect(r.sellAtoms, '250000');
      expect((r.fromNote, r.posted, r.recvAtoms, r.expiryLocktime), (true, false, '900', 4321));
      // Looked at again: the same coin stays, nothing moves.
      expect(await OrderNotes.restore(scan: scan, get: x.get, nowMs: later + 1), 0);
      expect((await PlacedOrders.list()).single.key, '${'d' * 64}:0');
    });

    test('a restored order later filled whole is dropped, a record not yet indexed is left alone', () async {
      final x = _Explorer()..rests(_spk('11'), txid: 'b' * 64, vout: 2, value: 1000000);
      Future<List<core.NoteOrder>> scan(List<String> k) async =>
          [_found(_spk('11'))].where((o) => !k.contains(o.covenantSpkHex)).toList();
      expect(await OrderNotes.restore(scan: scan, get: x.get, nowMs: 1000), 1);
      // A record this phone just wrote whose funding the explorer does not know yet.
      await PlacedOrders.put(PlacedCovenant.fromJson({..._placed(_spk('0a')).toJson(), 'createdMs': 1000}));
      final later = 1000 + OrderNotes.reclaimGrace.inMilliseconds;
      x.gone(_spk('11'));
      x.utxo[explorerScriptHash(_spk('0a'))] = [];
      x.txs[explorerScriptHash(_spk('0a'))] = [];
      expect(await OrderNotes.restore(scan: scan, get: x.get, nowMs: later - 1), 0);
      expect((await PlacedOrders.list()).map((r) => r.covenantSpkHex), [_spk('0a'), _spk('11')],
          reason: 'inside the grace nothing is dropped');
      expect(await OrderNotes.restore(scan: scan, get: x.get, nowMs: later), 0);
      expect((await PlacedOrders.list()).map((r) => r.covenantSpkHex), [_spk('0a')],
          reason: 'the filled order goes; the one the explorer has not indexed stays');
      // An explorer that cannot answer decides nothing.
      x.utxo.remove(explorerScriptHash(_spk('0a')));
      expect(await OrderNotes.restore(scan: scan, get: x.get, nowMs: later), 0);
      expect((await PlacedOrders.list()).length, 1);
    });

    test('a look whose wallet changed before it finished writes nothing', () async {
      final x = _Explorer()
        ..rests(_spk('11'), txid: 'b' * 64, vout: 2, value: 1000000)
        ..rests(_spk('0a'), txid: 'd' * 64, vout: 0, value: 250000);
      await PlacedOrders.put(_placed(_spk('0a'), txid: 'aa'));
      final before = store.data['ambra.dex.placed'];
      var active = true; // the wallet this look began for
      final n = await OrderNotes.restore(
        scan: (k) async {
          active = false; // the user switched wallets while the scan was in flight
          return [_found(_spk('11'))];
        },
        get: x.get,
        nowMs: 1000000000,
        stillActive: () async => active,
      );
      expect(n, 0);
      expect(store.data['ambra.dex.placed'], before, reason: 'PlacedOrders is not touched');
      // The look can be made again for the wallet that is active now.
      expect(await OrderNotes.restore(scan: (k) async => [_found(_spk('11'))], get: x.get, nowMs: 1000000000), 1);
    });

    test('one look at a time', () async {
      final x = _Explorer()..rests(_spk('11'), txid: 'b' * 64, vout: 1, value: 1000000);
      final gate = Completer<void>();
      final first = OrderNotes.restore(
        scan: (k) async {
          await gate.future;
          return [_found(_spk('11'))];
        },
        get: x.get,
      );
      expect(await OrderNotes.restore(scan: (k) async => [_found(_spk('11'))], get: x.get), 0);
      gate.complete();
      expect(await first, 1);
      expect((await PlacedOrders.list()).length, 1);
    });
  });

  group('the refund lock', () {
    test('a height lock opens when the tip reaches it', () {
      expect(orderLock(500, tipHeight: 0).known, isFalse);
      expect(orderLock(500, tipHeight: 0).open, isFalse);
      final l = orderLock(500, tipHeight: 480);
      expect((l.time, l.known, l.open, l.until, l.blocksLeft), (false, true, false, 'block 500', 20));
      expect(orderLock(500, tipHeight: 500).open, isTrue);
      expect(orderLock(500, tipHeight: 501).blocksLeft, 0);
    });

    test('a time lock (the web wallet\'s orders) opens once the tip\'s median time has passed it', () {
      const e = 1794551400; // 2026-11-13 06:30 UTC
      final unknown = orderLock(e, tipHeight: 999999);
      expect((unknown.time, unknown.known, unknown.open, unknown.until), (true, false, false, '2026-11-13 06:30 UTC'));
      expect(orderLock(e, tipHeight: 999999, tipMedianTime: e).open, isFalse, reason: 'BIP 113: the lock must be below the median time');
      expect(orderLock(e, tipHeight: 0, tipMedianTime: e + 1).open, isTrue);
      expect(orderLock(e, tipHeight: 0, tipMedianTime: e + 1).blocksLeft, isNull);
    });
  });

  group('My orders', () {
    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(seconds: 5));
      }
    }

    testWidgets('lists an order found again on the chain, with Reclaim once its time lock has passed', (tester) async {
      const e = 1794551400;
      var looks = 0;
      await tester.pumpWidget(MaterialApp(
        home: MyOrdersScreen(
          tipHeight: 1000,
          findFromNotes: () async {
            looks++;
            final o = _found(_spk('11'), expiry: e);
            await PlacedOrders.putIfNew(PlacedCovenant(
              covTxid: 'b' * 64,
              covVout: 1,
              pay: o.pay,
              receive: o.receive,
              sellAtoms: o.sellAtoms,
              recvAtoms: o.recvAtoms,
              makerIndex: o.makerIndex,
              covenantSpkHex: o.covenantSpkHex,
              preparedJson: o.preparedJson,
              expiryLocktime: o.expiryLocktime,
              posted: false,
              createdMs: 1,
              fromNote: true,
            ));
            return 1;
          },
          readMedianTime: () async => e + 60,
        ),
      ));
      await settle(tester);
      expect(looks, 1);
      expect(find.textContaining('Found again on the chain · reclaimable now'), findsOneWidget);
      final reclaim = tester.widget<PrimaryButton>(find.widgetWithText(PrimaryButton, 'Reclaim funds'));
      expect(reclaim.onPressed, isNotNull);
      expect(find.text('Delist'), findsNothing, reason: 'never posted from this phone');
    });

    testWidgets('a time lock not yet passed says when it opens, and a look that fails leaves the list as it is',
        (tester) async {
      const e = 1794551400;
      await PlacedOrders.put(PlacedCovenant(
        covTxid: 'b' * 64,
        covVout: 1,
        pay: _pay,
        receive: _recv,
        sellAtoms: '1000000',
        recvAtoms: '900',
        makerIndex: 3,
        covenantSpkHex: _spk('11'),
        preparedJson: '{}',
        expiryLocktime: e,
        posted: false,
        createdMs: 1,
        fromNote: true,
      ));
      await tester.pumpWidget(MaterialApp(
        home: MyOrdersScreen(
          tipHeight: 1000,
          findFromNotes: () async => throw Exception('offline'),
          readMedianTime: () async => e - 600,
        ),
      ));
      await settle(tester);
      expect(find.textContaining('reclaimable after 2026-11-13 06:30 UTC'), findsOneWidget);
      final reclaim = tester.widget<PrimaryButton>(find.widgetWithText(PrimaryButton, 'Reclaim after expiry'));
      expect(reclaim.onPressed, isNull);
      expect(find.textContaining('Looking on the chain'), findsNothing);
    });

    testWidgets('a refresh reads the tip\'s median time again, so Reclaim opens once the lock has matured',
        (tester) async {
      const e = 1794551400;
      await PlacedOrders.put(PlacedCovenant(
        covTxid: 'b' * 64,
        covVout: 1,
        pay: _pay,
        receive: _recv,
        sellAtoms: '1000000',
        recvAtoms: '900',
        makerIndex: 3,
        covenantSpkHex: _spk('11'),
        preparedJson: '{}',
        expiryLocktime: e,
        posted: false,
        createdMs: 1,
        fromNote: true,
      ));
      Object now = e - 600; // what the node answers: a median time, or a failure
      var reads = 0;
      await tester.pumpWidget(MaterialApp(
        home: MyOrdersScreen(
          tipHeight: 1000,
          findFromNotes: () async => 0,
          readMedianTime: () async {
            reads++;
            final t = now;
            if (t is Error) throw t;
            return t as int;
          },
        ),
      ));
      await settle(tester);
      PrimaryButton reclaim() => tester.widget<PrimaryButton>(find.widgetWithText(PrimaryButton, 'Reclaim after expiry'));
      expect(reclaim().onPressed, isNull);
      final firstReads = reads;
      // A refresh whose read fails keeps the median time it had.
      now = StateError('offline');
      await tester.fling(find.byType(Scrollable).first, const Offset(0, 400), 1000);
      await settle(tester);
      expect(reads, greaterThan(firstReads), reason: 'every refresh reads it again');
      expect(reclaim().onPressed, isNull);
      // The next refresh finds the lock matured while the screen stayed open.
      now = e + 60;
      await tester.fling(find.byType(Scrollable).first, const Offset(0, 400), 1000);
      await settle(tester);
      expect(find.widgetWithText(PrimaryButton, 'Reclaim after expiry'), findsNothing);
      final open = tester.widget<PrimaryButton>(find.widgetWithText(PrimaryButton, 'Reclaim funds'));
      expect(open.onPressed, isNotNull);
    });

    testWidgets('an order placed here keeps its height lock wording', (tester) async {
      await PlacedOrders.put(_placed(_spk('0a')));
      await tester.pumpWidget(MaterialApp(home: MyOrdersScreen(tipHeight: 90, findFromNotes: () async => 0)));
      await settle(tester);
      expect(find.textContaining('Resting · reclaimable at block 100 (~10 blocks left)'), findsOneWidget);
    });
  });
}
