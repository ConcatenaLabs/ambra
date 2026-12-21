// A ticket whose terms no longer hold at confirm (data/user_trade.dart, data/user_trade_btc.dart):
// nothing was attempted or signed, so no trade row is left of it, and a trade being priced again
// stays as it was.
import 'dart:async';
import 'dart:convert';

import 'package:ambra/src/data/dev_mode.dart';
import 'package:ambra/src/data/user_trade.dart';
import 'package:ambra/src/screens/user_composer.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'restricted_composed_test.dart' show BtcRestrictedHost;
import 'user_trade_btc_test.dart' as btc;
import 'user_trade_resting_test.dart' as resting;
import 'user_trade_test.dart' as leaf;

/// A time, in the offers' seconds, long past.
const gone = 1;

class WatchedBtc extends btc.FakeBtc {
  WatchedBtc(super.s);
  final cancelled = <String>[];
  @override
  Future<void> cancelInvoice(String hash) async => cancelled.add(hash);
}

/// A wallet whose coins moved between the ticket and the payment.
class MovedCoins extends btc.StandIn {
  @override
  Future<dynamic> run(String cmd, Map<String, dynamic> a) async {
    if (cmd == 'lightning_pay') throw Exception('refused: the payment\'s spends changed since it was shown');
    return super.run(cmd, a);
  }
}

/// A wallet that makes the receive on other terms than the ticket's.
class OtherReceive extends btc.StandIn {
  OtherReceive(this.field);
  final String field;
  @override
  Future<dynamic> run(String cmd, Map<String, dynamic> a) async {
    final r = await super.run(cmd, a);
    if (cmd == 'lightning_receive') (r as Map)[field] = '1';
    return r;
  }
}

/// The engine's deps [d] with some of them replaced.
UserTradeEngine over(
  UserTradeDeps d, {
  Future<dynamic> Function(String, Map<String, dynamic>)? run,
  Future<String?> Function()? read,
  Future<void> Function(String)? write,
  int Function()? now,
}) =>
    UserTradeEngine(UserTradeDeps(
      run: run ?? d.run,
      fetchJson: d.fetchJson,
      makers: d.makers,
      relayBook: d.relayBook,
      admitted: d.admitted,
      read: read ?? d.read,
      write: write ?? d.write,
      sleep: d.sleep,
      btc: d.btc,
      restricted: d.restricted,
      now: now,
    ));

/// Holds back the answers of the store reads made while [armed], each as the store was when asked.
class Gate {
  var armed = false;
  final open = Completer<void>();
  Future<String?> read(Future<String?> Function() real) async {
    final hold = armed;
    final v = await real();
    if (hold) await open.future;
    return v;
  }
}

/// Stops the command [at] until [go], telling [reached].
class Stop {
  Stop(this.at);
  final String at;
  final reached = Completer<void>(), go = Completer<void>();
  Future<void> call(String cmd) async {
    if (cmd != at || reached.isCompleted) return;
    reached.complete();
    await go.future;
  }
}

/// A composed purchase (BTC to a restricted bond) over [s].
Future<(UserTradeEngine, QuoteResult)> composedTicket(
  btc.StandIn s, {
  Future<void> Function(String cmd)? before,
  Future<String?> Function(Future<String?> Function() real)? read,
  Future<void> Function(List<dynamic> list, Future<void> Function() real)? write,
}) async {
  s
    ..makerSats = BigInt.from(50000)
    ..claimed = '99384';
  final first = btc.engine(s, 'BTC', btc.x).d;
  final e = UserTradeEngine(UserTradeDeps(
    restricted: BtcRestrictedHost(),
    makers: first.makers,
    fetchJson: first.fetchJson,
    relayBook: first.relayBook,
    admitted: first.admitted,
    read: read == null ? first.read : () => read(first.read),
    write: write == null ? first.write : (v) => write(jsonDecode(v) as List, () => first.write(v)),
    btc: first.btc,
    run: (cmd, a) async {
      await before?.call(cmd);
      return cmd == 'offboard_quote' ? {'amount': '99371', 'fee': {'amount': '10'}} : s.run(cmd, a);
    },
  ));
  final q = await e.quote(pay: 'BTC', receive: BtcRestrictedHost.bond, amount: BigInt.from(50000));
  expect(q.ok, isTrue, reason: q.why);
  expect(q.ticket!.source, 'composed');
  return (e, q);
}

/// The composer over [engine], reviewed and confirmed, the screen free and the step still out.
Widget composer(UserTradeEngine engine, {Key? key}) => MaterialApp(
      home: Scaffold(
        body: UserComposer(
          key: key,
          engine: engine,
          assets: () => [resting.x, received],
          known: () => [resting.x, received],
          held: (a) => a == resting.x ? BigInt.from(2000000) : BigInt.zero,
          ticker: (a) => a == resting.x ? 'XT' : 'YT',
          precision: (_) => 0,
          admittedReceives: (_) async => [received],
          relay: () => 'http://relay',
          marketGet: (_) async => null,
        ),
      ),
    );

Future<void> confirmAndFree(WidgetTester tester, UserTradeEngine engine) async {
  SharedPreferences.setMockInitialValues({});
  tester.view.physicalSize = const Size(1080, 2400);
  tester.view.devicePixelRatio = 2.5;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(composer(engine));
  await tester.pumpAndSettle();
  await tester.enterText(find.byKey(const ValueKey('ucAmount')), '400503');
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('ucReview')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('ucConfirm')));
  await tester.pump(kConfirmShownFor);
  await tester.pump();
}

String typed(WidgetTester tester) => tester
    .widget<EditableText>(find.descendant(of: find.byKey(const ValueKey('ucAmount')), matching: find.byType(EditableText)))
    .controller
    .text;

List<String> released(btc.StandIn s) => [
      for (final post in s.posts)
        if ('${post[0]}'.endsWith('release')) '${(post[1] as Map)['swap']}',
    ];

Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 60));

final received = resting.y;

Future<(UserTradeEngine, QuoteResult)> restingTicket(resting.Resting s) async {
  final e = s.engine();
  final q = await e.quote(pay: resting.x, receive: received, amount: BigInt.from(400503));
  expect(q.ok, isTrue, reason: q.why);
  return (e, q);
}

/// A trade accepted earlier, waiting in [state], as the store keeps it.
Map<String, dynamic> waiting(String state, Ticket t, {int? since}) {
  final now = DateTime.now().millisecondsSinceEpoch;
  return {
    'id': 'kept',
    'at': since ?? now,
    'source': 'leaf-resting',
    'state': state,
    'ticket': t.toJson(),
    'accepted': t.toJson(),
    if (state == 'repricing') 'repriceSince': since ?? now,
    if (state == 'settling') 'settleSince': since ?? now,
  };
}

void main() {
  for (final sell in [true, false]) {
    final pay = sell ? btc.x : 'BTC', receive = sell ? 'BTC' : btc.x;
    Future<(btc.StandIn, WatchedBtc, UserTradeEngine, QuoteResult)> ticket([btc.StandIn? stand]) async {
      final s = stand ?? btc.StandIn();
      if (!sell) s.makerSats = BigInt.from(50000);
      final b = WatchedBtc(s);
      final e = btc.engine(s, pay, receive, withBtc: b);
      final q = await e.quote(pay: pay, receive: receive, amount: BigInt.from(sell ? 200680 : 50000));
      expect(q.ok, isTrue, reason: q.why);
      await settle();
      s.posts.clear();
      b.cancelled.clear();
      return (s, b, e, q);
    }

    void letGo(btc.StandIn s, WatchedBtc b) {
      expect(released(s), [sell ? 's1' : 's2']);
      expect(b.cancelled, sell ? [btc.h] : isEmpty);
    }

    test('BTC ${sell ? 'sale' : 'purchase'} confirmed after its offer ran out: no record, the offer let go', () async {
      final (s, b, e, q) = await ticket();
      q.choice!.btc!.offer['expires_at'] = gone;
      final started = <String>[];
      await expectLater(e.confirm(q.choice!, q.ticket!, started: started.add), throwsA(isA<LapsedError>()));
      await settle();
      expect(await e.records(), isEmpty);
      expect(started, isEmpty);
      expect(s.calls, isNot(contains(sell ? 'lightning_pay' : 'lightning_receive')));
      letGo(s, b);
    });

    test('BTC ${sell ? 'sale' : 'purchase'} whose offer runs out once its record is written: taken back', () async {
      final (s, b, e, q) = await ticket();
      await expectLater(
        e.confirm(q.choice!, q.ticket!, started: (_) => q.choice!.btc!.offer['expires_at'] = gone),
        throwsA(isA<LapsedError>()),
      );
      await settle();
      expect(await e.records(), isEmpty);
      expect(s.calls, isNot(contains(sell ? 'lightning_pay' : 'lightning_receive')));
      letGo(s, b);
    });

    if (sell) {
      test('BTC sale whose payment changed since it was shown: no record, the offer and invoice let go', () async {
        final (s, b, e, q) = await ticket(MovedCoins());
        await expectLater(e.confirm(q.choice!, q.ticket!), throwsA(isA<LapsedError>()));
        await settle();
        expect(await e.records(), isEmpty);
        letGo(s, b);
      });
    }
  }

  for (final inStep in [false, true]) {
    test('a maker\'s offer that runs out ${inStep ? 'once the record is written' : 'before confirm'}: no record, the offer let go', () async {
      final s = leaf.StandIn();
      final e = s.engine(now: () => 100000);
      final q = await e.quote(pay: leaf.x, receive: leaf.y, amount: BigInt.from(400000));
      expect(q.ok, isTrue, reason: q.why);
      await settle();
      s.posts.clear();
      void lapse() => q.choice!.offer!['expires_at'] = gone;
      if (!inStep) lapse();
      await expectLater(
        e.confirm(q.choice!, q.ticket!, started: inStep ? (_) => lapse() : null),
        throwsA(isA<LapsedError>()),
      );
      await settle();
      expect(await e.records(), isEmpty);
      expect(s.posts, ['release']);
    });
  }

  for (final (name, make) in [
    ('price', () => resting.Resting(moved: true, movedPrice: '400002')),
    ('fee', () => DearerFee()),
  ]) {
    test('a resting order that moved to a worse $name: no record', () async {
      final s = make();
      final (e, q) = await restingTicket(s);
      String? id;
      await expectLater(e.confirm(q.choice!, q.ticket!, started: (i) => id = i), throwsA(isA<LapsedError>()));
      expect(await e.records(), isEmpty);
      expect(e.confirmingNow(id), isFalse);
      // A pass that read the record before it was taken back does not write it again.
      await e.advance({'id': id, 'source': 'leaf-resting', 'state': 'confirming', 'ticket': q.ticket!.toJson()});
      expect(await e.records(), isEmpty);
    });
  }

  for (final state in ['settling', 'repricing']) {
    for (final inStep in [false, true]) {
      test('a $state trade whose new terms lapse ${inStep ? 'at the step' : 'before the step'} keeps its record', () async {
        final s = resting.Resting(moved: inStep, movedPrice: '400002');
        final (e, q) = await restingTicket(s);
        final prior = waiting(state, q.ticket!);
        s.stored = jsonEncode([prior]);
        var choice = q.choice!;
        if (!inStep) {
          final m = leaf.StandIn();
          final mq = await m.engine(now: () => 100000).quote(pay: leaf.x, receive: leaf.y, amount: BigInt.from(400000));
          choice = mq.choice!..offer!['expires_at'] = gone;
        }
        await expectLater(e.confirm(choice, q.ticket!, prior: (await e.records()).single), throwsA(isA<LapsedError>()));
        expect(await e.records(), [prior]);
      });
    }
  }

  test('priced again and lapsed at the step: the trade waits to be priced again', () async {
    final s = resting.Resting();
    final (e, q) = await restingTicket(s);
    final prior = waiting('repricing', q.ticket!);
    s.stored = jsonEncode([prior]);
    s
      ..moved = true
      ..atCoin = 'coin-1';
    final worse = DearerFee.of(s);
    final r = await worse.advance((await worse.records()).single);
    expect(r['state'], 'repricing');
    expect(await worse.records(), [prior]);
  });

  test('priced again and lapsed past the time given: returned, never failed', () async {
    final s = DearerFee()..moved = false;
    final (e, q) = await restingTicket(s);
    s.moved = true;
    s.stored = jsonEncode([waiting('repricing', q.ticket!, since: DateTime.now().millisecondsSinceEpoch - kRepriceMostMs - 1)]);
    final r = await e.advance((await e.records()).single);
    expect(r['state'], 'returned');
    expect(r['whyKind'], 'moved');
  });

  for (final inStep in [false, true]) {
    test('a composed trade whose first step lapses ${inStep ? 'once its records are written' : 'before confirm'}: no records', () async {
      final s = btc.StandIn()
        ..makerSats = BigInt.from(50000)
        ..claimed = '99384';
      final first = btc.engine(s, 'BTC', btc.x).d;
      Candidate? choice;
      final written = <List<dynamic>>[];
      final e = UserTradeEngine(UserTradeDeps(
        restricted: BtcRestrictedHost(),
        makers: first.makers,
        fetchJson: first.fetchJson,
        relayBook: first.relayBook,
        admitted: first.admitted,
        read: first.read,
        write: (v) async {
          await first.write(v);
          final list = jsonDecode(v) as List;
          written.add(list);
          if (inStep && list.length == 2) choice!.composed!.first.btc!.offer['expires_at'] = gone;
        },
        btc: first.btc,
        run: (cmd, a) async => cmd == 'offboard_quote'
            ? {'amount': '99371', 'fee': {'amount': '10'}}
            : s.run(cmd, a),
      ));
      final q = await e.quote(pay: 'BTC', receive: BtcRestrictedHost.bond, amount: BigInt.from(50000));
      expect(q.ok, isTrue, reason: q.why);
      expect(q.ticket!.source, 'composed');
      choice = q.choice;
      await settle();
      s.posts.clear();
      if (!inStep) choice!.composed!.first.btc!.offer['expires_at'] = gone;
      await expectLater(e.confirm(q.choice!, q.ticket!), throwsA(isA<LapsedError>()));
      await settle();
      expect(await e.records(), isEmpty);
      expect(written, inStep ? isNotEmpty : isEmpty);
      expect(released(s), ['s2']);
      expect(s.calls, isNot(contains('lightning_receive')));
    });
  }

  testWidgets('a lapse after the screen was freed: priced again and said, with no row', (tester) async {
    final engine = SlowDearerFee().engine();
    await confirmAndFree(tester, engine);
    await tester.pump(SlowDearerFee.wait);
    await tester.pumpAndSettle();
    expect(find.text(UserWords.priceMoved), findsOneWidget);
    expect(find.byKey(const ValueKey('ucConfirm')), findsOneWidget);
    expect(await engine.records(), isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a lapse after the wallet changed: nothing is priced on the screen left behind', (tester) async {
    final s = SlowDearerFee();
    final engine = s.engine();
    await confirmAndFree(tester, engine);
    await DevMode.instance.loadFor('another wallet');
    await tester.pump(SlowDearerFee.wait);
    await tester.pumpAndSettle();
    expect(typed(tester), isEmpty);
    expect(find.text(UserWords.priceMoved), findsNothing);
    expect(find.byKey(const ValueKey('ucConfirm')), findsNothing);
    expect(await engine.records(), isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a lapse after another wallet\'s screen took its place: that screen is left alone', (tester) async {
    final s = SlowDearerFee();
    final engine = s.engine();
    await confirmAndFree(tester, engine);
    final other = resting.Resting();
    await tester.pumpWidget(composer(other.engine(), key: const ValueKey('other')));
    await tester.pump();
    await tester.enterText(find.byKey(const ValueKey('ucAmount')), '123456');
    await tester.pump(SlowDearerFee.wait);
    await tester.pumpAndSettle();
    expect(typed(tester), '123456');
    expect(find.text(UserWords.priceMoved), findsNothing);
    expect(find.byKey(const ValueKey('ucConfirm')), findsNothing);
    expect(await engine.records(), isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a lapse after the form was edited: what was typed stays', (tester) async {
    final s = SlowDearerFee();
    final engine = s.engine();
    await confirmAndFree(tester, engine);
    await tester.enterText(find.byKey(const ValueKey('ucAmount')), '123456');
    await tester.pump(SlowDearerFee.wait);
    await tester.pumpAndSettle();
    expect(typed(tester), '123456');
    expect(find.text(UserWords.priceMoved), findsNothing);
    expect(find.byKey(const ValueKey('ucConfirm')), findsNothing);
    expect(await engine.records(), isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final state in [null, 'settling', 'repricing']) {
    test('a follow that read a ${state ?? 'new'} trade\'s record before it was taken back writes nothing', () async {
      final s = DearerFee();
      final (seed, q) = await restingTicket(s);
      final prior = state == null ? null : waiting(state, q.ticket!);
      if (prior != null) s.stored = jsonEncode([prior]);
      final gate = Gate(), stop = Stop('order_fill_resting');
      final d = DearerFee.of(s).d;
      final e = over(d, read: () => gate.read(d.read), run: (cmd, a) async {
        await stop(cmd);
        if (cmd == 'settle_first') return {'ready': false};
        return d.run(cmd, a);
      });
      String? id;
      final confirmed = expectLater(e.confirm(q.choice!, q.ticket!, prior: prior, started: (i) => id = i), throwsA(isA<LapsedError>()));
      await stop.reached.future;
      final snapshot = (await seed.records()).single;
      expect(snapshot['state'], 'confirming');
      gate.armed = true;
      final followed = e.advance(snapshot);
      gate.armed = false;
      stop.go.complete();
      await confirmed;
      expect(e.confirmingNow(id), isFalse);
      // The follow reads again and moves on from what is stored now: the order is still dearer.
      s
        ..moved = true
        ..atCoin = 'coin-1';
      gate.open.complete();
      await followed;
      expect(await e.records(), [?prior]);
    });
  }

  test('a follow that read a composed trade\'s records before they were taken back writes nothing', () async {
    final s = OtherReceive('fee');
    final gate = Gate(), stop = Stop('lightning_receive');
    final (e, q) = await composedTicket(s, before: stop.call, read: gate.read);
    final confirmed = expectLater(e.confirm(q.choice!, q.ticket!), throwsA(isA<LapsedError>()));
    await stop.reached.future;
    final snapshot = await e.records();
    expect(snapshot.map((r) => r['state']), ['confirming', 'confirming']);
    gate.armed = true;
    final followed = [for (final r in snapshot) e.advance(r)];
    gate.armed = false;
    stop.go.complete();
    await confirmed;
    gate.open.complete();
    await Future.wait(followed);
    expect(await e.records(), isEmpty);
  });

  for (final state in ['settling', 'repricing']) {
    test('a $state trade lapsing with fees already paid keeps every figure of its record', () async {
      final s = DearerFee();
      final (_, q) = await restingTicket(s);
      final prior = {
        ...waiting(state, q.ticket!),
        'settleMost': 1234567,
        'settledFirst': true,
        'gave': [
          {'order': 'o', 'why': 'gone', 'whose': 'taker'},
        ],
        'cancelFees': '7',
        'bringFee': '11',
      };
      s.stored = jsonEncode([prior]);
      expect(paidAlready(prior), BigInt.from(18));
      final d = DearerFee.of(s).d;
      final written = <Map<String, dynamic>>[];
      final e = over(d, write: (v) {
        written.addAll([for (final r in jsonDecode(v) as List) Map<String, dynamic>.from(r as Map)]);
        return d.write(v);
      });
      for (var i = 0; i < 2; i++) {
        s
          ..moved = true
          ..atCoin = 'coin-1';
        await expectLater(e.confirm(q.choice!, q.ticket!, prior: (await e.records()).single), throwsA(isA<LapsedError>()));
        expect(await e.records(), [prior]);
      }
      final transient = written.firstWhere((r) => r['state'] == 'confirming');
      expect(transient['cancelFees'], '7');
      expect(transient['bringFee'], '11');
      expect(BigInt.parse('${(transient['ticket'] as Map)['amountIn']}'), q.ticket!.amountIn + BigInt.from(18));
    });
  }

  for (final (state, since, most) in [
    ('repricing', 'repriceSince', kRepriceMostMs),
    ('settling', 'settleSince', kSettleMostMs),
    ('settling', 'settleSince', 1234567),
  ]) {
    test('a $state trade lapsing over and over is held to its first $since ($most ms), then returned', () async {
      const start = 1000000000;
      var clock = start;
      final s = DearerFee();
      final (_, q) = await restingTicket(s);
      final prior = {...waiting(state, q.ticket!, since: start), if (most == 1234567) 'settleMost': most};
      s.stored = jsonEncode([prior]);
      final d = DearerFee.of(s).d;
      var fills = 0;
      final e = over(d, now: () => clock, run: (cmd, a) async {
        if (cmd == 'settle_first') return {'ready': true};
        if (cmd == 'order_fill_resting') fills++;
        return d.run(cmd, a);
      });
      Future<Map<String, dynamic>> pass() async {
        s
          ..moved = true
          ..atCoin = 'coin-1';
        return e.advance((await e.records()).single);
      }

      for (final at in [1, most ~/ 3, most ~/ 2, most]) {
        clock = start + at;
        final r = await pass();
        expect(r['state'], state, reason: 'at $at ms');
        expect(await e.records(), [prior], reason: 'at $at ms');
      }
      expect(fills, 4, reason: 'each pass reached the step');
      clock = start + most + 1;
      final r = await pass();
      expect(r['state'], 'returned');
      expect(r['whyKind'], 'moved');
      expect(r[since], start);
    });
  }

  for (final field in ['fee', 'value']) {
    test('BTC purchase whose receive\'s $field changed since it was shown: no record, the offer let go', () async {
      final s = OtherReceive(field)..makerSats = BigInt.from(50000);
      final e = btc.engine(s, 'BTC', btc.x);
      final q = await e.quote(pay: 'BTC', receive: btc.x, amount: BigInt.from(50000));
      expect(q.ok, isTrue, reason: q.why);
      await settle();
      s.posts.clear();
      await expectLater(e.confirm(q.choice!, q.ticket!), throwsA(isA<LapsedError>()));
      await settle();
      expect(await e.records(), isEmpty);
      expect(released(s), ['s2']);
      expect(s.locks, 0);
      expect(s.btcPaid, isEmpty);
    });
  }

  test('BTC purchase priced again whose receive changed: its record stays as it was', () async {
    final s = OtherReceive('fee')..makerSats = BigInt.from(50000);
    final e = btc.engine(s, 'BTC', btc.x);
    final q = await e.quote(pay: 'BTC', receive: btc.x, amount: BigInt.from(50000));
    final prior = {...waiting('repricing', q.ticket!), 'source': 'btc-gateway'};
    s.stored = jsonEncode([prior]);
    await expectLater(e.confirm(q.choice!, q.ticket!, prior: prior), throwsA(isA<LapsedError>()));
    expect(await e.records(), [prior]);
  });

  final notTakenBack = throwsA(allOf(isA<TakeBackError>(), isA<StorageFullError>(), isNot(isA<LapsedError>())));

  for (final state in [null, 'repricing']) {
    for (final followed in [false, if (state != null) true]) {
      test('a ${state ?? 'new'} trade\'s record the store will not take back${followed ? ', followed' : ''}: a storage error, no lapse', () async {
        final s = DearerFee();
        final (_, q) = await restingTicket(s);
        final prior = state == null ? null : waiting(state, q.ticket!);
        if (prior != null) s.stored = jsonEncode([prior]);
        final d = DearerFee.of(s).d;
        var full = false;
        final e = over(d, run: (cmd, a) async {
          if (cmd == 'order_fill_resting') full = true;
          return d.run(cmd, a);
        }, write: (v) async {
          if (full) throw Exception('no space left');
          await d.write(v);
        });
        await expectLater(followed ? e.advance(prior!) : e.confirm(q.choice!, q.ticket!, prior: prior), notTakenBack);
        final left = (await e.records()).single;
        expect(left['state'], 'confirming');
        expect(e.confirmingNow(left['id']), isFalse);
      });
    }
  }

  test('a composed trade\'s records the store will not take back: a storage error, no lapse', () async {
    final s = OtherReceive('fee');
    var full = false;
    final (e, q) = await composedTicket(s, before: (cmd) async {
      if (cmd == 'lightning_receive') full = true;
    }, write: (list, real) async {
      if (full) throw Exception('no space left');
      await real();
    });
    await expectLater(e.confirm(q.choice!, q.ticket!), notTakenBack);
    expect(await e.records(), hasLength(2));
  });

  test('taking back a lapsed record trims old ended trades to fit a tight store', () async {
    final s = DearerFee();
    final (_, q) = await restingTicket(s);
    final oldEnded = [
      for (var i = 0; i < 6; i++)
        {'id': 'ended-$i', 'at': i, 'endedAt': i, 'state': 'settled', 'source': 'leaf-resting', 'ticket': q.ticket!.toJson()},
    ];
    s.stored = jsonEncode(oldEnded);
    final d = DearerFee.of(s).d;
    var tight = false;
    var trimmed = false;
    final e = over(d, run: (cmd, a) async {
      if (cmd == 'order_fill_resting') tight = true;
      return d.run(cmd, a);
    }, write: (v) async {
      if (tight && (jsonDecode(v) as List).length >= oldEnded.length) {
        trimmed = true;
        throw Exception('no space left');
      }
      await d.write(v);
    });
    await expectLater(e.confirm(q.choice!, q.ticket!), throwsA(isA<LapsedError>()));
    expect(trimmed, isTrue);
    final kept = await e.records();
    expect(kept.where((r) => r['state'] == 'confirming'), isEmpty);
    expect(kept.length, lessThan(oldEnded.length));
  });
}

/// An order that moved to a coin where the fill's fee is higher than the one shown.
class DearerFee extends resting.Resting {
  DearerFee() : super(moved: true);

  /// An engine over [s]'s wallet and store that finds the moved order dearer.
  static UserTradeEngine of(resting.Resting s) {
    final d = s.engine().d;
    return UserTradeEngine(UserTradeDeps(
      run: (cmd, a) async {
        final r = await d.run(cmd, a);
        if (cmd == 'order_fill_resting_quote' && s.atCoin == 'coin-2') (r as Map)['fee'] = {'asset': resting.x, 'amount': '301'};
        return r;
      },
      fetchJson: d.fetchJson,
      makers: d.makers,
      relayBook: d.relayBook,
      admitted: d.admitted,
      read: d.read,
      write: d.write,
      sleep: d.sleep,
    ));
  }

  @override
  Map<String, dynamic> quote(String amount) => {
        ...super.quote(amount),
        if (atCoin == 'coin-2') 'fee': {'asset': resting.x, 'amount': '301'},
      };
}

/// [DearerFee] behind a library slow enough for the screen to be freed before the step answers.
class SlowDearerFee extends DearerFee {
  static const wait = Duration(seconds: 3);
  @override
  Future<dynamic> run(String cmd, Map<String, dynamic> a) async {
    if (cmd == 'order_fill_resting' && moved) await Future<void>.delayed(wait);
    return super.run(cmd, a);
  }
}
