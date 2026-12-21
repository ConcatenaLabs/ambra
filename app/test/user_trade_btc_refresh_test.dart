// A BTC desk whose price moves between its quotes and its firm offer (issue #126): its quotes are
// read again, once, and the firm offer is held to what they say then. Through the engine, against
// the stand-ins of user_trade_btc_test.dart.
import 'dart:async';

import 'package:ambra/src/data/user_trade.dart';
import 'package:ambra/src/data/user_trade_btc.dart';
import 'package:flutter_test/flutter_test.dart';

import 'user_trade_btc_test.dart' show FakeBtc, StandIn, engine, x;

/// A desk with a rate of its quotes and a rate of its firm offers, each as (num, den) of the asset
/// paid for one unit of what is received. [quoteRates] are answered in turn, the last one for good.
class Desk extends StandIn {
  Desk({required this.quoteRates, required this.firmRates, this.minGive = 1000, this.maxGive = 1000000});

  /// (num, den) of each reading of /v1/quotes.
  final List<(int, int)> quoteRates;

  /// (num, den) of each firm offer.
  final List<(int, int)> firmRates;
  final int minGive, maxGive;
  int quoteReads = 0, firms = 0;

  /// An error the second reading of the quotes throws.
  Object? refreshThrows;

  /// The second reading of the quotes never answers, or answers with none.
  bool refreshStalls = false, refreshEmpty = false;

  /// The wallet's sell-side invoices by hash: every one made, and every one cancelled.
  final made = <String>[], cancelled = <String>[];

  /// What `lightning_pay_quote` answers over its true figures.
  Map<String, dynamic> payQuote = const {};

  @override
  Future<dynamic> run(String cmd, Map<String, dynamic> a) async {
    final r = await super.run(cmd, a);
    return cmd == 'lightning_pay_quote' ? {...r as Map, 'payment_hash': made.last, ...payQuote} : r;
  }

  static (int, int) _at(List<(int, int)> l, int i) => l[i < l.length ? i : l.length - 1];
  static BigInt _ceil(BigInt a, BigInt b) => (a + b - BigInt.one) ~/ b;

  List<BigInt> get asked => [for (final e in posts) if (e[0] == 'firm') BigInt.parse('${(e[1] as Map)['give']}')];
  int get released => posts.where((e) => e[0] == 'release').length;

  @override
  Future<Map<String, dynamic>> fetchJson(String url, {Map<String, dynamic>? post}) async {
    if (url.endsWith('/v1/quotes')) {
      final (n, d) = _at(quoteRates, quoteReads);
      if (quoteReads++ > 0) {
        if (refreshThrows != null) throw refreshThrows!;
        if (refreshStalls) return Completer<Map<String, dynamic>>().future;
        if (refreshEmpty) return {'quotes': []};
      }
      Map<String, String> level(String give, String want) =>
          {'give_asset': give, 'want_asset': want, 'rate_num': '$n', 'rate_den': '$d', 'min_give': '$minGive', 'max_give': '$maxGive'};
      return {
        'quotes': [level('BTC', x), level(x, 'BTC')]
      };
    }
    if (url.endsWith('/v1/btc/firm')) {
      posts.add(['firm', post]);
      final (n, d) = _at(firmRates, firms++);
      final cost = _ceil(BigInt.parse('${post!['give']}') * BigInt.from(n), BigInt.from(d));
      if (post['give_asset'] == 'BTC') {
        want = '$cost';
        return {'swap': 's$firms', 'invoice': 'lnsqrt-x', 'give': post['give'], 'want': want, 'expires_at': 4000000000};
      }
      lastWant = cost;
      return {'swap': 's$firms', 'invoice': 'lnbcrt-maker', 'give': post['give'], 'want': '$cost', 'expires_at': 4000000000};
    }
    return super.fetchJson(url, post: post);
  }
}

/// A [FakeBtc] whose every invoice has a hash of its own, noted on the desk.
class TrackingBtc extends FakeBtc {
  TrackingBtc(this.desk) : super(desk);
  final Desk desk;
  @override
  Future<Map<String, dynamic>> invoice({required BigInt sats, String description = 'trade'}) async {
    final hash = (desk.made.length + 1).toRadixString(16).padLeft(64, '0');
    desk.made.add(hash);
    return {...await super.invoice(sats: sats, description: description), 'payment_hash': hash};
  }

  @override
  Future<void> cancelInvoice(String hash) async => desk.cancelled.add(hash);
}

// Buying: 0.5 sat for a unit, then dearer.
const was = (1, 2), now = (51, 100), dearer = (52, 100);
// Selling for BTC: 2 units for a sat, then more.
const sold = (2, 1), soldNow = (21, 10), soldDearer = (22, 10);

Future<QuoteResult> buy(Desk s) => engine(s, 'BTC', x).quote(pay: 'BTC', receive: x, amount: BigInt.from(50000));
Future<QuoteResult> sell(Desk s, {int? firmMs, int? readMs}) => engine(s, x, 'BTC', withBtc: TrackingBtc(s), firmMs: firmMs, readMs: readMs)
    .quote(pay: x, receive: 'BTC', amount: BigInt.from(200000));

/// Refused as a price nobody confirms, every offer let go of.
void expectRefused(Desk s, QuoteResult q) {
  expect(q.ok, isFalse);
  expect(q.why, 'no-firm-offer');
  expect(s.released, s.firms, reason: 'every firm offer is released');
  expect(s.cancelled, unorderedEquals(s.made), reason: 'every invoice is cancelled');
}

/// Every invoice but the one of the ticket's own offer is cancelled.
void expectOnlyTakenKept(Desk s, QuoteResult q) {
  final kept = '${q.choice!.btc!.invoice!['payment_hash']}';
  expect(s.made, contains(kept));
  expect(s.cancelled, unorderedEquals(s.made.where((h) => h != kept)));
}

void main() {
  BigInt n(int v) => BigInt.from(v);

  test('buying: the price moves before the second firm offer, after the route fee resize', () async {
    final s = Desk(quoteRates: [was, now], firmRates: [was, now])..route = (fee: n(2), delay: 40);
    final q = await buy(s);
    expect(q.ok, isTrue, reason: q.why);
    expect(s.quoteReads, 2);
    // The second ask was over, was accepted at the new price, and did not fit: sized at the new one.
    expect(s.asked.length, 3);
    expect(s.asked[1], n(100000 - 4 - 1));
    expect(q.ticket!.amountIn <= n(50000), isTrue);
  });

  test('buying: the price moves before the first firm offer, and the resize uses the new rate', () async {
    final s = Desk(quoteRates: [was, now], firmRates: [now]);
    final q = await buy(s);
    expect(q.ok, isTrue, reason: q.why);
    expect(s.quoteReads, 2);
    // 100,000 X cost 51,000 sat: 1,000 over is ceil(1000 * 100 / 51) = 1961 X (2000 at the old rate).
    expect(s.asked, [n(100000), n(100000 - 1961 - 1)]);
    expect(s.released, 1);
    expect(q.ticket!.amountIn, n(50000));
  });

  test('buying: the resize is held to the new minimum', () async {
    final s = _MinimumMoves();
    final q = await buy(s);
    expectRefused(s, q);
    expect(s.asked, everyElement(n(100000)), reason: 'the smaller size is under the desk\'s new minimum, and never asked');
  });

  test('buying: a desk over even its new quotes is refused and released', () async {
    final s = Desk(quoteRates: [was, now], firmRates: [dearer]);
    final q = await buy(s);
    expectRefused(s, q);
    expect(s.quoteReads, 2, reason: 'read again once in a price, however often the desk is asked');
  });

  test('buying: the quotes are read once for each firm, however often the price moves', () async {
    final s = Desk(quoteRates: [was, now, dearer], firmRates: [now, dearer]);
    final q = await buy(s);
    expect(q.ok, isFalse);
    expect(s.quoteReads, 2);
    expect(s.released, s.firms);
  });

  test('buying: new quotes that do not cover the size are not taken', () async {
    final s = _MaximumMoves();
    expectRefused(s, await buy(s));
  });

  test('buying: quotes that cannot be read again leave the offer refused', () async {
    final s = Desk(quoteRates: [was], firmRates: [now])..refreshThrows = Exception('down');
    expectRefused(s, await buy(s));
  });

  test('buying: an invoice for another amount is refused without reading the quotes again', () async {
    final s = Desk(quoteRates: [was, now], firmRates: [now])..makerSats = n(51001);
    expectRefused(s, await buy(s));
    expect(s.quoteReads, 1);
  });

  test('buying: an invoice too near its end is refused without reading the quotes again', () async {
    final s = Desk(quoteRates: [was, now], firmRates: [now])..expired = true;
    expectRefused(s, await buy(s));
    expect(s.quoteReads, 1);
  });

  test('selling for BTC: the price moves before the firm offer', () async {
    final s = Desk(quoteRates: [sold, soldNow], firmRates: [soldNow]);
    final q = await sell(s);
    expect(q.ok, isTrue, reason: q.why);
    expect(s.quoteReads, 2);
    expect(s.asked.length, 2);
    // 100,000 sat take 210,000 and 680 of fees: the 10,680 over is sized off at the new rate.
    expect(s.asked[1], n(100000 - 5086 - 1));
    expect(q.ticket!.amountIn <= n(200000), isTrue);
    expect(s.made.toSet().length, 2);
    expectOnlyTakenKept(s, q);
  });

  test('selling for BTC: a desk over even its new quotes is refused and released', () async {
    final s = Desk(quoteRates: [sold, soldNow], firmRates: [soldDearer]);
    expectRefused(s, await sell(s));
    expect(s.quoteReads, 2);
  });

  test('selling for BTC: terms that are not the offer\'s are refused without reading the quotes again', () async {
    final s = _OtherAmount();
    expectRefused(s, await sell(s));
    expect(s.quoteReads, 1);
  });

  for (final (what, over) in [('hash', {'payment_hash': 'ab' * 32}), ('asset', {'asset': 'bb' * 32})]) {
    test('selling for BTC: an invoice of another $what is refused without reading the quotes again', () async {
      final s = Desk(quoteRates: [sold, soldNow], firmRates: [soldNow])..payQuote = over;
      expectRefused(s, await sell(s));
      expect(s.made, isNotEmpty);
      expect(s.quoteReads, 1);
    });
  }

  test('the ticket carries the level read again, not the one first priced', () async {
    for (final selling in [false, true]) {
      final s = _BoundsMove(selling ? [sold, soldNow] : [was, now], [selling ? soldNow : now]);
      final q = await (selling ? sell(s) : buy(s));
      expect(q.ok, isTrue, reason: q.why);
      final entry = q.choice!.entry, rate = selling ? soldNow : now;
      expect((entry.rateNum, entry.rateDen), (n(rate.$1), n(rate.$2)));
      expect((entry.minReceive, entry.maxReceive), (n(2000), n(900000)));
      expect(entry.raw['rate_num'], '${rate.$1}');
    }
  });

  for (final selling in [false, true]) {
    final side = selling ? 'selling for BTC' : 'buying';
    Desk moved() => Desk(quoteRates: [selling ? sold : was], firmRates: [selling ? soldNow : now]);
    Future<QuoteResult> ask(Desk s, {int? firmMs, int? readMs}) =>
        selling ? sell(s, firmMs: firmMs, readMs: readMs) : engine(s, 'BTC', x, firmMs: firmMs, readMs: readMs).quote(pay: 'BTC', receive: x, amount: n(50000));

    test('$side: quotes that stall are given up on at the price\'s deadline', () async {
      final s = moved()..refreshStalls = true;
      // The wallet's own reading time is far longer: only the refresh's bound ends this in time.
      final q = await ask(s, firmMs: 500, readMs: 60000).timeout(const Duration(seconds: 10));
      expect(s.firms, 1);
      expect(s.quoteReads, 2);
      expectRefused(s, q);
    });

    test('$side: quotes that come back empty leave the offer refused', () async {
      final s = moved()..refreshEmpty = true;
      expectRefused(s, await ask(s));
      expect(s.quoteReads, 2);
    });

    test('$side: quotes that throw leave the offer refused', () async {
      final s = moved()..refreshThrows = Exception('down');
      expectRefused(s, await ask(s));
      expect(s.quoteReads, 2);
    });

    final bad = <String, Future<List<BtcLevel>?> Function()>{
      'null': () async => null,
      'no levels': () async => const [],
      'an error thrown at once': () => throw StateError('down'),
      'a zero rate denominator': () async => [(rateNum: n(3), rateDen: n(0), minReceive: n(1), maxReceive: n(1000000))],
      'a zero rate numerator': () async => [(rateNum: n(0), rateDen: n(1), minReceive: n(1), maxReceive: n(1000000))],
      'a negative rate': () async => [(rateNum: n(-3), rateDen: n(-1), minReceive: n(1), maxReceive: n(1000000))],
      'a negative minimum': () async => [(rateNum: n(3), rateDen: n(1), minReceive: n(-1), maxReceive: n(1000000))],
      'a maximum under its minimum': () async => [(rateNum: n(3), rateDen: n(1), minReceive: n(200000), maxReceive: n(1000))],
    };
    for (final MapEntry(key: what, value: refresh) in bad.entries) {
      test('$side: a refresh answering $what is refused and let go of', () async {
        final s = moved();
        final t = await desk(s).firm(
          maker: 'http://m',
          rateNum: n(selling ? 2 : 1),
          rateDen: n(selling ? 1 : 2),
          minReceive: n(1000),
          payAsset: selling ? x : 'BTC',
          receiveAsset: selling ? 'BTC' : x,
          pay: n(selling ? 200000 : 50000),
          have: n(500000),
          first: n(100000),
          refresh: refresh,
        );
        expect(t, isNull);
        expect(s.firms, 1);
        expect(s.released, 1);
        expect(s.made.length, selling ? 1 : 0);
        expect(s.cancelled, s.made);
      });
    }
  }
}

/// The BTC trades alone, over [s]'s stand-ins.
BtcTrades desk(Desk s) {
  final btc = TrackingBtc(s);
  return BtcTrades(
    run: (cmd, [args = const {}]) => s.run(cmd, args),
    btc: () => btc,
    fetchJson: s.fetchJson,
    put: (rec) async => rec,
    log: (_) {},
    now: () => DateTime.now().millisecondsSinceEpoch,
    settleStep: (_) async => false,
    maxFeePpm: kMaxFeePpm,
    firmMarginMs: kFirmMarginMs,
  );
}

/// The desk's new quotes also move its bounds.
class _BoundsMove extends Desk {
  _BoundsMove(List<(int, int)> quotes, List<(int, int)> firms) : super(quoteRates: quotes, firmRates: firms);
  @override
  Future<Map<String, dynamic>> fetchJson(String url, {Map<String, dynamic>? post}) async {
    final r = await super.fetchJson(url, post: post);
    if (url.endsWith('/v1/quotes') && quoteReads > 1) {
      for (final q in r['quotes'] as List) {
        (q as Map)['min_give'] = '2000';
        q['max_give'] = '900000';
      }
    }
    return r;
  }
}

/// The desk's new quotes raise its minimum to the size first asked.
class _MinimumMoves extends Desk {
  _MinimumMoves() : super(quoteRates: [was, now], firmRates: [now]);
  @override
  Future<Map<String, dynamic>> fetchJson(String url, {Map<String, dynamic>? post}) async {
    final r = await super.fetchJson(url, post: post);
    if (url.endsWith('/v1/quotes') && quoteReads > 1) {
      for (final q in r['quotes'] as List) {
        (q as Map)['min_give'] = '100000';
      }
    }
    return r;
  }
}

/// The desk's new quotes offer less than the size asked.
class _MaximumMoves extends Desk {
  _MaximumMoves() : super(quoteRates: [was, now], firmRates: [now]);
  @override
  Future<Map<String, dynamic>> fetchJson(String url, {Map<String, dynamic>? post}) async {
    final r = await super.fetchJson(url, post: post);
    if (url.endsWith('/v1/quotes') && quoteReads > 1) {
      for (final q in r['quotes'] as List) {
        (q as Map)['max_give'] = '99999';
      }
    }
    return r;
  }
}

/// The maker's invoice asks for another amount than its offer, and more than the quotes' price.
class _OtherAmount extends Desk {
  _OtherAmount() : super(quoteRates: [sold, soldNow], firmRates: [soldNow]);
  @override
  Future<dynamic> run(String cmd, Map<String, dynamic> a) async {
    final r = await super.run(cmd, a);
    return cmd == 'lightning_pay_quote' ? {...r as Map, 'amount': '1'} : r;
  }
}
