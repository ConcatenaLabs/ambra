import 'dart:async';
import 'package:ambra/src/data/restricted_composed.dart';
import 'package:ambra/src/data/restricted_engine.dart';
import 'package:ambra/src/data/user_trade.dart';
import 'package:flutter_test/flutter_test.dart';
import 'support/restricted_fake.dart';
import 'user_trade_btc_test.dart' as btc;

Future<QuoteResult> firstQuote(FakeRestrictedHost host) async {
  final q = (await restrictedQuote(
    host,
    pay: paymentAsset,
    receive: restrictedAsset,
    amount: BigInt.from(500),
  ))!;
  return QuoteResult.ok(
    Ticket(
      payAsset: 'BTC',
      receiveAsset: paymentAsset,
      amountIn: BigInt.from(100),
      amountOut: BigInt.from(1000),
      fees: [
        {'asset': paymentAsset, 'atoms': '3'},
      ],
      source: 'btc-gateway',
    ),
    q.choice,
  );
}

class ComposedRig {
  final host = FakeRestrictedHost();
  int time = 1000, moved = 0, confirmed = 0;
  bool paid = false,
      throwMove = false,
      throwSync = false,
      throwList = false,
      listEmpty = false;
  BigInt moveFee = BigInt.from(10);
  Map<String, dynamic> coin = {
    'coin': {'leaf_id': 'bought', 'value': '1000', 'asset': paymentAsset},
  };
  final records = <Map<String, dynamic>>[];
  late final Map<String, dynamic> rec;
  ComposedRig() {
    rec = {
      'id': 'parent',
      'first': 'first',
      'at': 1,
      'state': 'sent',
      'source': 'composed',
      'via': paymentAsset,
      'moveFee': '10',
      'secondFee': '7',
      'secondFeeAsset': paymentAsset,
      'ticket': {'receiveAsset': restrictedAsset, 'amountOut': '300'},
    };
    records.addAll([
      rec,
      {'id': 'first', 'state': 'settled', 'partOf': 'parent'},
    ]);
  }
  Future<Map<String, dynamic>> put(Map<String, dynamic> r) async {
    records.removeWhere((x) => x['id'] == r['id']);
    records.add(r);
    return r;
  }

  Future<Map<String, dynamic>> advance() => composedAdvance(
    host,
    rec,
    ComposedEngine(
      records: () async => records.toList(),
      put: put,
      now: () => time,
      stepCoin: (_) async => coin,
      run: (cmd, a) async {
        if (cmd == 'coins') {
          return [
            {
              'leaf_id': 'bought',
              if (moved > 0) 'note': 'offboard move',
              if (paid) 'spent_by': 'participation move',
            },
          ];
        }
        if (cmd == 'sync') {
          if (throwSync) throw StateError('offline');
          return {};
        }
        if (cmd == 'offboard_quote') {
          return {
            'amount': '${BigInt.from(1000) - moveFee}',
            'fee': {'amount': '$moveFee'},
          };
        }
        if (cmd == 'offboard') {
          moved++;
          expect(a['coins'], ['bought']);
          if (throwMove) throw StateError('lost answer');
          return {'offboard': 'move'};
        }
        if (cmd == 'offboards') {
          if (throwList) throw StateError('offline');
          if (listEmpty) return [];
          return [
            {
              'offboard': 'move',
              'asset': paymentAsset,
              'address': 'own-address',
              'state': paid ? 'paid' : 'waiting',
              if (paid) 'txid': 'landed',
              if (paid) 'vout': 2,
              'amount': '990',
            },
          ];
        }
        throw StateError(cmd);
      },
      confirm: (c, t, extra) async {
        confirmed++;
        expect(c.restricted!.only, [
          {'txid': 'landed', 'vout': 2, 'asset': paymentAsset},
        ]);
        return put({...extra, 'state': 'sent', 'ticket': t.toJson()});
      },
    ),
  );
}

class BtcRestrictedHost extends FakeRestrictedHost {
  static final bond = 'cc' * 32;
  BtcRestrictedHost() {
    (offers.first['pair'] as Map)['base_asset'] = bond;
    (offers.first['pair'] as Map)['quote_asset'] = btc.x;
  }
  @override
  bool isRestricted(String a) => a == bond;
  @override
  Future<List<String>> sellers(String a, {required bool sell}) async => [btc.x];
}

void main() {
  test('waiting parent carries first step deadlines', () async {
    final r = ComposedRig();
    r.records.last.addAll({
      'state': 'waiting',
      'waitBy': 1234,
      'waitFirstBy': 1200,
    });
    await r.advance();
    expect(r.rec['waitBy'], 1234);
    expect(r.rec['waitFirstBy'], 1200);
  });

  test(
    'lost move answer reconciles by recorded coin without resubmission',
    () async {
      final r = ComposedRig()..throwMove = true;
      await r.advance();
      expect((r.rec['move'] as Map)['offboard'], isNull);
      r.time += movePollMs;
      r.throwSync = true;
      r.paid = true;
      await r.advance();
      expect(r.moved, 1);
      expect(r.confirmed, 1);
    },
  );
  for (final offline in [true, false]) {
    test(
      'ambiguous move expires after a day even when reads fail: $offline',
      () async {
        final r = ComposedRig()..throwMove = true;
        await r.advance();
        r.throwList = offline;
        r.listEmpty = !offline;
        r.time += movePollMs;
        await r.advance();
        expect(r.moved, offline ? 1 : 2);
        r.time += composedSecondMs;
        await r.advance();
        expect(r.rec['endWhy'], 'time');
      },
    );
  }
  test('missing first record after settlement still checks the coin', () async {
    final r = ComposedRig();
    r.rec['firstSettledAt'] = r.time;
    r.records.removeLast();
    await r.advance();
    expect(r.moved, 1);
  });

  test(
    'engine confirms a composed BTC purchase once and resumes both steps',
    () async {
      final host = BtcRestrictedHost();
      final stand = btc.StandIn()
        ..makerSats = BigInt.from(50000)
        ..claimed = '99384'
        ..namesLeaf = true;
      final firstDeps = btc.engine(stand, 'BTC', btc.x).d;
      var now = 1000000, moves = 0;
      final engine = UserTradeEngine(
        UserTradeDeps(
          restricted: host,
          makers: firstDeps.makers,
          fetchJson: firstDeps.fetchJson,
          relayBook: firstDeps.relayBook,
          admitted: firstDeps.admitted,
          read: firstDeps.read,
          write: firstDeps.write,
          btc: firstDeps.btc,
          now: () => now,
          run: (cmd, args) async {
            if (cmd == 'offboard_quote') {
              return {
                'amount': '99371',
                'fee': {'amount': '10'},
              };
            }
            if (cmd == 'offboard') {
              moves++;
              expect(args['coins'], ['r1']);
              return {'offboard': 'move'};
            }
            if (cmd == 'offboards') {
              return [
                {
                  'offboard': 'move',
                  'state': 'paid',
                  'txid': 'via-tx',
                  'vout': 1,
                  'amount': '99371',
                },
              ];
            }
            return stand.run(cmd, args);
          },
        ),
      );
      final q = await engine.quote(
        pay: 'BTC',
        receive: BtcRestrictedHost.bond,
        amount: BigInt.from(50000),
      );
      expect(q.ok, isTrue, reason: q.why);
      expect(q.ticket!.source, 'composed');
      final parent = await engine.confirm(q.choice!, q.ticket!);
      expect((await engine.records()).length, 2);
      expect(stand.btcPaid, isEmpty);
      stand.ready = true;
      for (var i = 0; i < 4; i++) {
        await engine.resume();
        for (final p in stand.parts) {
          p['state'] = 'released';
        }
        now += 1000;
      }
      now += movePollMs;
      await engine.resume();
      await engine.resume();
      expect(moves, 1);
      expect(host.takes, 1);
      expect(stand.btcPaid.length, 1);
      expect(host.pinned, [
        {'txid': 'via-tx', 'vout': 1, 'asset': btc.x},
      ]);
      host.chain = 'final';
      await engine.resume();
      await engine.resume();
      expect(
        (await engine.records()).singleWhere(
          (r) => r['id'] == parent['id'],
        )['state'],
        'settled',
      );
    },
  );
  test('one ticket includes first trade, move and second fee', () async {
    final h = FakeRestrictedHost();
    var drops = 0;
    final q = await composedQuote(
      h,
      receive: restrictedAsset,
      vias: [paymentAsset],
      quoteFirst: (_) => firstQuote(h),
      drop: (_) {
        drops++;
      },
      now: 1000,
      run: (cmd, a) async {
        expect(cmd, 'offboard_quote');
        expect(a['value'], '1000');
        expect(a.containsKey('coins'), isFalse);
        return {'amount': '990'};
      },
    );
    expect(q!.ticket!.payAsset, 'BTC');
    expect(q.ticket!.amountOut, BigInt.from(300));
    expect(q.ticket!.fees.map((f) => '${f['atoms']}'), ['3', '10', '7']);
    expect(drops, 0);
  });
  for (final reason in ['btc-opening', 'btc-unavailable', 'btc-channel', 'btc-moving', 'btc-board-failed', 'btc-balance-unavailable']) {
    test('composed BTC purchase preserves $reason', () async {
      final q = await composedQuote(
        FakeRestrictedHost(), receive: restrictedAsset, vias: [paymentAsset],
        quoteFirst: (_) async => QuoteResult.no(reason),
        drop: (_) => fail('A refused quote has no reservation'),
        now: 1,
        run: (_, _) async => fail('A refused first leg cannot move assets'),
      );
      expect(q?.why, reason);
    });
  }
  test('unused first quote is released when move or approval fails', () async {
    final h = FakeRestrictedHost();
    final first = await firstQuote(h);
    for (final approval in [false, true]) {
      var drops = 0;
      h.enrolled = !approval;
      final q = await composedQuote(
        h,
        receive: restrictedAsset,
        vias: [paymentAsset],
        quoteFirst: (_) async => first,
        drop: (_) {
          drops++;
        },
        now: 1,
        run: (_, a) async => {'amount': approval ? '990' : '0'},
      );
      expect(drops, 1);
      expect(q?.ok ?? false, isFalse);
      if (approval) expect(q!.card!.code, 'AID');
    }
  });
  test(
    'moves only the purchased coin, takes only its outpoint, then settles',
    () async {
      final r = ComposedRig();
      await r.advance();
      expect(r.moved, 1);
      expect(r.confirmed, 0);
      r.time += movePollMs;
      r.paid = true;
      await r.advance();
      expect(r.confirmed, 1);
      expect(r.moved, 1);
      r.records.singleWhere((x) => x['id'] == 'parent.2')['state'] = 'settled';
      await r.advance();
      expect(r.rec['state'], 'settled');
      expect(r.rec['viaHeld'], false);
    },
  );
  for (final why in ['gone', 'merged']) {
    test('$why coin never substitutes another holding', () async {
      final r = ComposedRig()..coin = {why: true};
      await r.advance();
      expect(r.rec['ended'], 'via');
      expect(r.moved, 0);
      expect(r.confirmed, 0);
    });
  }
  test('move fee increase waits, then stops at a day', () async {
    final r = ComposedRig()..moveFee = BigInt.from(11);
    await r.advance();
    expect(r.moved, 0);
    expect(r.rec['why'], contains('more than'));
    r.time += composedSecondMs;
    await r.advance();
    expect(r.rec['ended'], 'via');
  });
  test('approval and second fee changes hold the intermediate asset', () async {
    for (final approval in [false, true]) {
      final r = ComposedRig();
      await r.advance();
      r.paid = true;
      r.time += movePollMs;
      if (approval) {
        r.host.enrolled = false;
      } else {
        r.host.tradeFee = BigInt.from(8);
      }
      await r.advance();
      expect(r.confirmed, 0);
      expect(r.rec['viaHeld'], true);
    }
  });
  test('first step returned makes no move', () async {
    final r = ComposedRig();
    r.records.last['state'] = 'returned';
    await r.advance();
    expect(r.rec['state'], 'returned');
    expect(r.moved, 0);
  });
  test(
    'spent intermediate outpoint ends without touching another coin',
    () async {
      final r = ComposedRig();
      await r.advance();
      r.paid = true;
      r.host.spending = true;
      r.time += movePollMs;
      await r.advance();
      expect(r.rec['endWhy'], 'spent');
      expect(r.confirmed, 0);
    },
  );
  test('claim is exclusive while pending and released after errors', () async {
    final gate = Completer<void>();
    var calls = 0;
    final first = claimComposed('same', () async {
      calls++;
      await gate.future;
    });
    await claimComposed('same', () async {
      calls++;
    });
    expect(calls, 1);
    gate.complete();
    await first;
    await expectLater(
      claimComposed('same', () async => throw StateError('failed')),
      throwsStateError,
    );
    await claimComposed('same', () async {
      calls++;
    });
    expect(calls, 2);
  });
  test(
    'a prior returned transaction that lands settles with its own ticket',
    () async {
      final r = ComposedRig();
      r.rec['firstSettledAt'] = r.time;
      r.rec['viaOut'] = {'txid': 'landed', 'vout': 2, 'value': '990'};
      r.host.spending = true;
      r.host.chain = 'final';
      r.records.add({
        'id': 'parent.2',
        'state': 'returned',
        'txid': 'earlier',
        'ticket': {'amountOut': '301'},
      });
      await r.advance();
      r.time += composedRetryMs;
      await r.advance();
      expect(r.rec['state'], 'settled');
      expect(r.rec['landedLate'], 'earlier');
      expect(r.confirmed, 0);
      expect(
        r.records.singleWhere((x) => x['id'] == 'parent.2')['state'],
        'settled',
      );
    },
  );
  test('bounded history keeps settled steps of an open purchase', () {
    final r = ComposedRig();
    expect(openComposedIds(r.records), {'parent', 'first'});
    expect(boundedRecords(r.records, 0, 0).length, 2);
  });
}
