// A ticket whose terms no longer hold at confirm (data/user_trade.dart, data/user_trade_btc.dart):
// nothing was attempted or signed, so no trade row is left of it, and a trade being priced again
// stays as it was.
import 'dart:convert';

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
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 2.5;
    addTearDown(tester.view.reset);
    final s = SlowDearerFee();
    final engine = s.engine();
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: UserComposer(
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
    ));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('ucAmount')), '400503');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ucReview')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ucConfirm')));
    await tester.pump(kConfirmShownFor);
    await tester.pump();
    await tester.pump(SlowDearerFee.wait);
    await tester.pumpAndSettle();
    expect(find.text(UserWords.priceMoved), findsOneWidget);
    expect(find.byKey(const ValueKey('ucConfirm')), findsOneWidget);
    expect(await engine.records(), isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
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
