// The user-mode composer's engine (data/user_trade.dart) against a stand-in leaf library and
// maker, and its words against the word list. The same cases as the web wallet's
// user-trade.test.mjs.
import 'dart:async';
import 'dart:convert';

import 'package:ambra/src/data/restricted_trade.dart';
import 'package:ambra/src/data/user_trade.dart';
import 'package:ambra/src/data/user_trade_btc.dart';
import 'package:ambra/src/screens/user_composer.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/restricted_fake.dart';

final x = 'aa' * 32, y = 'bb' * 32;

String fmt(String a, BigInt n) => '$n ${a == x ? 'XT' : a == y ? 'YT' : 'BTC'}';

class StandIn {
  final coins = <Map<String, dynamic>>[
    {'leaf_id': 'c1', 'asset': x, 'value': '3000000', 'state': 'live', 'kind': 'board'}
  ];
  final swaps = <Map<String, dynamic>>[];
  final parts = <Map<String, dynamic>>[];
  final posts = <String>[];
  final firmGives = <String>[];
  List<Map<String, dynamic>>? quotes;
  List<String>? last;
  bool away = false;
  bool soon = false;
  bool refuseSoon = false;
  bool structuredSoon = false;
  Object? topUp;
  final settleQuotes = <Map<String, dynamic>>[];
  BigInt deduction = BigInt.zero;
  String? stored;

  /// Commands that answer only after this long (ms): the wallet's library busy with something else.
  final slowCommands = <String, int>{};

  /// The library's commands that have answered, in order.
  final answered = <String>[];

  int syncs = 0;
  Future<dynamic> run(String cmd, Map<String, dynamic> a) async {
    if (cmd == 'sync') syncs++;
    final wait = slowCommands[cmd];
    if (wait != null) await Future<void>.delayed(Duration(milliseconds: wait));
    answered.add(cmd);
    switch (cmd) {
      case 'coins':
        return [for (final c in coins) Map<String, dynamic>.from(c)];
      case 'plans':
        return {'plans': []};
      case 'swap_read':
        final p = '${a['offer']}'.split(':');
        return {
          'swap': 's1',
          'gets': {'asset': y, 'value': '${BigInt.parse(p[1]) - deduction}'},
          'tops_up': topUp,
          'gives': {'asset': x, 'value': p[2]},
          'pays': {'asset': x, 'margins': '192'},
          'change': {'asset': x, 'value': '${3000000 - int.parse(p[2]) - 192}'},
          'dates': {'expiry': 1800000000},
        };
      case 'settle_quote':
        settleQuotes.add(Map<String, dynamic>.from(a));
        return {'asset': a['asset'], 'value': a['value'], 'fee': '3', 'after': '${int.parse('${a['value']}') - 3}'};
      case 'swap_accept':
        last = '${a['offer']}'.split(':');
        swaps.add({'swap': 's1', 'role': 'taker', 'state': 'accepted'});
        coins[0]['state'] = 'offered';
        return {'swap': 's1', 'accept': 'swap-accept:xyz'};
      case 'swaps':
        return [for (final s in swaps) Map<String, dynamic>.from(s)];
      case 'sync':
        return {};
      case 'quote':
        return {
          'coins': [for (final l in a['leaves'] as List) {'leaf_id': l, 'fee': '3'}]
        };
      case 'participate':
        parts.add({'participation': 'p${parts.length}', 'state': 'pending', 'new_leaves': [{'state': null}]});
        return {'participations': [parts.last]};
      case 'participations':
        return [for (final p in parts) Map<String, dynamic>.from(p)];
      case 'swap_cancel':
        swaps.firstWhere((s) => s['swap'] == a['swap'])['state'] = 'cancelled';
        coins[0]['state'] = 'live';
        return {'cancelled': true};
    }
    throw StateError('no command $cmd');
  }

  bool held = false;
  int slowMs = 1500;
  final slowReleased = <String>[];

  /// How long the maker takes to let go of an offer it was asked to release (ms).
  int releaseMs = 20;

  /// When set, the maker answers a firm offer asked again (any after the first) only after this
  /// long (ms).
  int? againMs;

  Future<Map<String, dynamic>> fetchJson(String url, {Map<String, dynamic>? post}) async {
    if (url.endsWith('/v1/quotes')) {
      return {
        'after_next_round': soon ? [{'give_asset': y, 'want_asset': x}] : [],
        'quotes': quotes ?? [
          {'give_asset': y, 'want_asset': x, 'rate_num': '4', 'rate_den': '3', 'max_give': '1000000', 'min_give': '10000'}
        ]
      };
    }
    if (refuseSoon && url.endsWith('/v1/firm')) {
      refuseSoon = false;
      if (structuredSoon) throw MakerError('Conflict', {'after_next_round': true});
      throw Exception('after its next round');
    }
    posts.add(url.split('/v1/').last);
    // The maker holds its coin for an offer until the offer is released, a moment after it is
    // asked to, and refuses a second offer meanwhile, as the live maker does.
    // A second maker that answers a firm offer only after [slowMs].
    if (url.startsWith('http://slow')) {
      if (url.endsWith('/v1/release')) {
        slowReleased.add('${post!['swap']}');
        return {};
      }
      if (url.endsWith('/v1/firm')) {
        await Future<void>.delayed(Duration(milliseconds: slowMs));
        final give = BigInt.parse('${post!['give']}');
        return {'swap': 'slow1', 'offer': 'swap-offer:$give:${give * BigInt.two}', 'give': '$give', 'want': '${give * BigInt.two}'};
      }
    }
    if (url.endsWith('/v1/release')) {
      await Future<void>.delayed(Duration(milliseconds: releaseMs));
      held = false;
      return {};
    }
    if (url.endsWith('/v1/firm')) {
      firmGives.add('${post!['give']}');
      final again = againMs;
      if (again != null && firmGives.length > 1) await Future<void>.delayed(Duration(milliseconds: again));
      if (held) throw Exception('the maker does not hold that much now');
      held = true;
      final give = BigInt.parse('${post['give']}');
      final want = (give * BigInt.from(4) + BigInt.two) ~/ BigInt.from(3);
      return {'swap': 's1', 'offer': 'swap-offer:$give:$want', 'give': '$give', 'want': '$want'};
    }
    if (url.endsWith('/v1/accept')) {
      if (away) throw Exception('the maker is away');
      swaps.firstWhere((s) => s['swap'] == 's1')['state'] = 'done';
      coins[0]['state'] = 'spent';
      coins.add({'leaf_id': 'got', 'asset': y, 'value': last![1], 'state': 'live', 'kind': 'transfer'});
      coins.add({'leaf_id': 'chg', 'asset': x, 'value': '${3000000 - int.parse(last![2]) - 192}', 'state': 'live', 'kind': 'transfer'});
      return {'state': 'done'};
    }
    return {};
  }

  UserTradeEngine engine({List<String> sources = const ['leaf-maker'], List<String> makers = const ['http://m'], String? paying, required int Function() now,
          Future<BigInt> Function(String)? held, void Function(String)? prepare, int? Function()? anchorDepth, int? quoteFirmMs, int? quoteReadMs}) =>
      UserTradeEngine(UserTradeDeps(
        run: run,
        fetchJson: fetchJson,
        makers: () => makers,
        relayBook: (_, _) async => [],
        admitted: () async => (
              pairs: {
                'chains': {
                  'g': {
                    'pairs': [
                      {'pay': paying ?? x, 'receive': y, 'sources': sources}
                    ]
                  }
                }
              },
              genesis: 'g'
            ),
        read: () async => stored,
        write: (v) async => stored = v,
        now: now,
        sleep: (_) async {},
        held: held,
        prepare: prepare,
        anchorDepth: anchorDepth,
        quoteFirmMs: quoteFirmMs,
        quoteReadMs: quoteReadMs,
      ));
}

void main() {
  for (final scenario in ['valid', 'short', 'wrong asset', 'negative', 'overflow', 'garbage', 'zero']) {
    test('maker top-up: $scenario', () async {
      final s = StandIn()
        ..deduction = BigInt.from(scenario == 'short' ? 8 : 7)
        ..topUp = {
          'asset': scenario == 'wrong asset' ? x : y,
          'margin': scenario == 'zero'
              ? '0'
              : scenario == 'negative' ? '-7' : scenario == 'overflow' ? '${BigInt.one << 64}' : '7',
        };
      if (scenario == 'garbage') s.topUp = 'garbage';
      var now = 0;
      final q = await s.engine(now: () => now += 1000).quote(pay: x, receive: y, amount: BigInt.from(400000));
      expect(q.ok, scenario == 'valid');
      if (q.ok) {
        final c = q.choice!;
        final gets = BigInt.parse('${(c.terms!['gets'] as Map)['value']}');
        expect(s.settleQuotes.where((a) => a['asset'] == y).last['value'], '$gets');
        expect(c.receive, gets - BigInt.from(3));
        expect(c.fees.any((f) => f['asset'] == y && f['atoms'] == BigInt.from(7)), isTrue);
        expect(q.ticket!.amountOut, c.receive);
        expect(costLine(c.fees, fmt, x), contains('10 YT'));
      }
    });
  }

  for (final topUp in <Object>[{'asset': y, 'margin': '0'}, 'garbage']) {
    test('maker top-up: non-deducting offer accepts $topUp', () async {
      final s = StandIn()
        ..deduction = BigInt.zero
        ..topUp = topUp;
      var now = 0;
      final q = await s.engine(now: () => now += 1000).quote(pay: x, receive: y, amount: BigInt.from(400000));
      expect(q.ok, isTrue, reason: q.why);
    });
  }

  // #163, #165: every source is asked at once, and one that has not answered by the quote's
  // deadline is left out and let go of, never waited for.
  test('quote: a source slower than the deadline is left out, the price comes from the others, and the late offer is released', () async {
    final s = StandIn();
    final eng = s.engine(makers: const ['http://m', 'http://slow'], now: () => DateTime.now().millisecondsSinceEpoch, quoteFirmMs: 400);
    final t0 = DateTime.now();
    final q = await eng.quote(pay: x, receive: y, amount: BigInt.from(400000));
    final ms = DateTime.now().difference(t0).inMilliseconds;
    expect(q.ok, isTrue, reason: q.why);
    expect(ms, lessThan(1200), reason: 'the slow maker (1.5 s) was not waited for: $ms ms');
    expect(s.slowReleased, isEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(s.slowReleased, ['slow1'], reason: 'its late offer is let go of, so its coins are free');
  });

  test('quote: nobody answers in time: a plain reason, within the deadline', () async {
    final s = StandIn()..slowMs = 3000;
    final eng = s.engine(makers: const ['http://slow'], now: () => DateTime.now().millisecondsSinceEpoch, quoteFirmMs: 300);
    final t0 = DateTime.now();
    final q = await eng.quote(pay: x, receive: y, amount: BigInt.from(400000));
    expect(q.why, 'no-firm-offer');
    expect(DateTime.now().difference(t0).inMilliseconds, lessThan(1500));
    expect(forbiddenIn(UserWords.noFirmOffer), isEmpty);
  });

  // ambra#129: the maker answered in time, but the wallet's library, held by its own syncs, had not
  // read the offer when the quote's time ran out: the wallet was busy, nobody refused a price.
  test('quote: a maker answered while the wallet\'s library was held: the wallet was busy, never "nobody could confirm"', () async {
    final s = StandIn()..slowCommands['swap_read'] = 1500;
    final eng = s.engine(now: () => DateTime.now().millisecondsSinceEpoch, quoteFirmMs: 100, quoteReadMs: 200);
    final t0 = DateTime.now();
    final q = await eng.quote(pay: x, receive: y, amount: BigInt.from(400000));
    expect(q.why, 'wallet-busy');
    expect(DateTime.now().difference(t0).inMilliseconds, lessThan(1200), reason: 'the quote kept its own time');
    expect(s.posts, contains('firm'), reason: 'the maker was asked, and answered');
    expect(forbiddenIn(UserWords.walletBusy), isEmpty);
    expect(UserWords.walletBusy, isNot(UserWords.noFirmOffer));
    // The reading that came after the quote is let go of, so the maker's coins are free again.
    expect(s.held, isTrue);
    s.slowCommands.remove('swap_read');
    for (var i = 0; i < 60 && s.held; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(s.held, isFalse);
    // Once the library answers in time, the same quote is priced.
    final again = await eng.quote(pay: x, receive: y, amount: BigInt.from(400000));
    expect(again.ok, isTrue, reason: again.why);
  });

  // ambra#129: only the library's own reading of an offer is the wallet's. The library read the
  // maker's offer in time; what ran past the quote's time was the network after it (the offer let
  // go of so a smaller one is asked, or the maker asked again): the wallet was never busy.
  for (final stalled in ['the offer\'s release', 'the maker asked again']) {
    test('quote: the library read the offer in time and $stalled stalls past the quote\'s time: never "the wallet was busy"', () async {
      final s = StandIn();
      // Either is well past the quote's whole time (300 ms here).
      if (stalled == 'the offer\'s release') {
        s.releaseMs = 800;
      } else {
        s.againMs = 1500;
      }
      final eng = s.engine(now: () => DateTime.now().millisecondsSinceEpoch, quoteFirmMs: 100, quoteReadMs: 200);
      final t0 = DateTime.now();
      final q = await eng.quote(pay: x, receive: y, amount: BigInt.from(400000));
      expect(DateTime.now().difference(t0).inMilliseconds, lessThan(1200), reason: 'the quote kept its own time');
      expect(s.answered, contains('swap_read'), reason: 'the library read the maker\'s offer, and answered, in time');
      expect(s.posts.where((p) => p == 'firm'), isNotEmpty, reason: 'the maker answered');
      expect(s.posts, contains('release'), reason: 'the offer read was let go of, to ask for a smaller one');
      if (stalled == 'the maker asked again') expect(s.firmGives, hasLength(2), reason: 'the maker was asked again');
      expect(q.why, isNot('wallet-busy'), reason: 'the library read nothing when the quote ended');
      expect(q.why, 'no-firm-offer');
      // What the maker held for the quote is let go of once the network answers.
      for (var i = 0; i < 60 && s.held; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(s.held, isFalse);
    });
  }

  // TR1: the wallet's library answers one command at a time, and a quote's steps on it (what it can
  // pay, its check of an offer) waited behind a sync and ate the makers' window (ambra#227).
  test('quote: an offer that came in time is priced although the wallet\'s check of it waits behind its library', () async {
    final s = StandIn()..slowCommands['swap_read'] = 300;
    final eng = s.engine(now: () => DateTime.now().millisecondsSinceEpoch, quoteFirmMs: 100, quoteReadMs: 2000);
    final t0 = DateTime.now();
    final q = await eng.quote(pay: x, receive: y, amount: BigInt.from(400000));
    expect(q.ok, isTrue, reason: q.why);
    expect(DateTime.now().difference(t0).inMilliseconds, greaterThanOrEqualTo(300));
  });

  test('quote: what the wallet can pay is taken from its last reading while fresh, never waited for', () async {
    final s = StandIn();
    final eng = s.engine(now: () => DateTime.now().millisecondsSinceEpoch);
    final q1 = await eng.quote(pay: x, receive: y, amount: BigInt.from(400000));
    expect(q1.ok, isTrue, reason: q1.why);
    eng.drop(q1.choice!);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    s.slowCommands['coins'] = 1000;
    s.slowCommands['plans'] = 1000;
    final t0 = DateTime.now();
    final q2 = await eng.quote(pay: x, receive: y, amount: BigInt.from(400000));
    expect(q2.ok, isTrue, reason: q2.why);
    expect(DateTime.now().difference(t0).inMilliseconds, lessThan(600));
  });

  // #165: a trade being confirmed is not looked for by a pass over open trades meanwhile (which
  // would call it failed before its step is taken).
  test('confirm: the record is there at once, and following it waits for its step', () async {
    final s = StandIn();
    var t = 0;
    final eng = s.engine(now: () => t += 10);
    final q = await eng.quote(pay: x, receive: y, amount: BigInt.from(400000));
    String? id;
    var wasConfirming = false;
    Future<List<Map<String, dynamic>>>? passed;
    final f = eng.confirm(q.choice!, q.ticket!, started: (i) {
      id = i;
      wasConfirming = eng.confirmingNow(i);
      // A pass over open trades while the step is being taken.
      passed = eng.resume();
    });
    final r = await f;
    expect(wasConfirming, isTrue);
    expect(r['state'], 'sent');
    final seen = await passed!;
    expect(seen.firstWhere((x) => x['id'] == id)['state'], 'confirming', reason: 'the pass left it alone');
    expect(tradeStateWord(seen.firstWhere((x) => x['id'] == id), t), UserWords.sending);
    expect((await eng.records()).firstWhere((x) => x['id'] == id)['state'], isNot('failed'));
    expect(eng.confirmingNow(id), isFalse);
  });

  test('no UserWords or RestrictedWords entry names a rail or developer word', () {
    for (final w in UserWords.all()) {
      expect(forbiddenIn(w), isEmpty, reason: w);
    }
    for (final w in [
      RestrictedWords.copyCode,
      RestrictedWords.choice('pay', 'XT'),
      RestrictedWords.choice('get', 'YT'),
      RestrictedWords.keep('1 XT'),
      RestrictedWords.takes(5),
    ]) {
      expect(forbiddenIn(w), isEmpty, reason: w);
    }
  });

  testWidgets('no string the user composer renders across its states names a rail or developer word', (t) async {
    List<String> renderedStrings() {
      final out = <String>[];
      void collect(String? s) {
        if (s != null && s.trim().isNotEmpty) out.add(s);
      }

      for (final e in find.byType(Text).evaluate()) {
        final w = e.widget as Text;
        collect(w.data);
        collect(w.textSpan?.toPlainText());
      }
      for (final e in find.byType(RichText).evaluate()) {
        final w = e.widget as RichText;
        collect(w.text.toPlainText());
      }
      for (final e in find.byType(TextField).evaluate()) {
        final d = (e.widget as TextField).decoration;
        collect(d?.hintText);
        collect(d?.labelText);
        collect(d?.prefixText);
        collect(d?.helperText);
        collect(d?.errorText);
      }
      for (final e in find.byType(Tooltip).evaluate()) {
        collect((e.widget as Tooltip).message);
      }
      for (final e in find.byType(Semantics).evaluate()) {
        collect((e.widget as Semantics).properties.label);
      }
      return out;
    }

    void assertClean(String phase) {
      final strings = renderedStrings();
      expect(strings, isNotEmpty, reason: '$phase rendered no strings');
      for (final s in strings) {
        expect(forbiddenIn(s), isEmpty, reason: '$phase rendered forbidden word in "$s"');
      }
    }

    SharedPreferences.setMockInitialValues({});
    final s = StandIn();
    final seededTrades = [
      {
        'id': 'tr-open',
        'state': 'sent',
        'source': 'leaf-maker',
        'at': DateTime.now().millisecondsSinceEpoch,
        'ticket': {'payAsset': x, 'receiveAsset': y, 'amountIn': '400000', 'amountOut': '300000'},
      },
      {
        'id': 'tr-settled',
        'state': 'settled',
        'source': 'leaf-maker',
        'at': DateTime.now().millisecondsSinceEpoch - 60000,
        'ticket': {'payAsset': x, 'receiveAsset': y, 'amountIn': '400000', 'amountOut': '300000'},
      },
      {
        'id': 'tr-returned',
        'state': 'returned',
        'source': 'leaf-maker',
        'at': DateTime.now().millisecondsSinceEpoch - 120000,
        'feesPaid': [
          {'asset': x, 'atoms': '100'},
        ],
        'ticket': {'payAsset': x, 'receiveAsset': y, 'amountIn': '400000', 'amountOut': '300000'},
      },
      {
        'id': 'tr-composed',
        'state': 'sent',
        'source': 'composed',
        'via': y,
        'viaHeld': true,
        'ended': 'via',
        'at': DateTime.now().millisecondsSinceEpoch - 180000,
        'ticket': {'payAsset': kUserBtc, 'receiveAsset': x, 'amountIn': '100000', 'amountOut': '300000'},
      },
    ];
    s.stored = jsonEncode(seededTrades);
    final eng = s.engine(now: () => DateTime.now().millisecondsSinceEpoch);

    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: UserComposer(
          engine: eng,
          assets: () => [x, y],
          known: () => [x, y],
          held: (a) => a == x ? BigInt.from(3000000) : BigInt.zero,
          ticker: (a) => a == x ? 'XT' : a == y ? 'YT' : 'BTC',
          precision: (_) => 4,
          admittedReceives: (_) async => [y],
        ),
      ),
    ));
    await t.pumpAndSettle();

    // 1. Idle state + open/past trade rows (settled, returned with fees, composed viaHeld).
    expect(find.byKey(const ValueKey('ucTrade-tr-open')), findsOneWidget);
    expect(find.byKey(const ValueKey('ucTrade-tr-settled')), findsOneWidget);
    expect(find.byKey(const ValueKey('ucTrade-tr-returned')), findsOneWidget);
    expect(find.byKey(const ValueKey('ucTrade-tr-composed')), findsOneWidget);
    assertClean('idle + trades');

    // 2. Empty review -> validation error.
    await t.tap(find.byKey(const ValueKey('ucReview')));
    await t.pumpAndSettle();
    expect(find.text(UserWords.enter), findsOneWidget);
    assertClean('empty review error');

    // 3. Asset chooser sheet.
    await t.tap(find.byKey(const ValueKey('ucPay')));
    await t.pumpAndSettle();
    expect(find.text(UserWords.pay), findsAtLeastNWidgets(2));
    assertClean('pay chooser sheet');
    await t.tap(find.text('XT').last);
    await t.pumpAndSettle();

    // 4. Live estimate.
    await t.enterText(find.byKey(const ValueKey('ucAmount')), '40');
    await t.pump(const Duration(milliseconds: 400));
    await t.pumpAndSettle();
    expect(t.widget<TextField>(find.byKey(const ValueKey('ucReceive'))).controller!.text, isNotEmpty);
    assertClean('estimated pair');

    // 5. In-progress pricing state, then firm review ticket + fees + Confirm/Cancel buttons.
    final priceGate = Completer<void>();
    final gatedEngine = UserTradeEngine(UserTradeDeps(
      run: (cmd, a) async {
        if (cmd == 'swap_read') await priceGate.future;
        return s.run(cmd, a);
      },
      fetchJson: s.fetchJson,
      makers: () => ['http://m'],
      relayBook: (_, _) async => [],
      admitted: () async => (
            pairs: {
              'chains': {
                'g': {
                  'pairs': [
                    {'pay': x, 'receive': y, 'sources': ['leaf-maker']}
                  ]
                }
              }
            },
            genesis: 'g',
          ),
      read: () async => null,
      write: (_) async {},
      now: () => DateTime.now().millisecondsSinceEpoch,
    ));
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: UserComposer(
          key: const ValueKey('composer-gated'),
          engine: gatedEngine,
          assets: () => [x, y],
          known: () => [x, y],
          held: (a) => a == x ? BigInt.from(3000000) : BigInt.zero,
          ticker: (a) => a == x ? 'XT' : a == y ? 'YT' : 'BTC',
          precision: (_) => 4,
          admittedReceives: (_) async => [y],
        ),
      ),
    ));
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const ValueKey('ucAmount')), '40');
    await t.pump(const Duration(milliseconds: 400));
    await t.ensureVisible(find.byKey(const ValueKey('ucReview')));
    await t.tap(find.byKey(const ValueKey('ucReview')));
    await t.pump();
    try {
      expect(find.text(UserWords.pricing), findsOneWidget);
      assertClean('pricing in progress');
    } finally {
      if (!priceGate.isCompleted) priceGate.complete();
      await t.pumpAndSettle();
    }
    expect(find.byKey(const ValueKey('ucIn')), findsOneWidget);
    expect(find.byKey(const ValueKey('ucOut')), findsOneWidget);
    expect(find.byKey(const ValueKey('ucCost')), findsOneWidget);
    expect(find.byKey(const ValueKey('ucConfirm')), findsOneWidget);
    expect(find.byKey(const ValueKey('ucCancel')), findsOneWidget);
    assertClean('firm review ticket');

    await t.tap(find.byKey(const ValueKey('ucCancel')));
    await t.pumpAndSettle();

    // 6. Refusal state (no quotes offered, fresh engine with empty maker book).
    s.quotes = [];
    final emptyEng = s.engine(now: () => DateTime.now().millisecondsSinceEpoch);
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: UserComposer(
          key: const ValueKey('composer-refusal'),
          engine: emptyEng,
          assets: () => [x, y],
          known: () => [x, y],
          held: (a) => a == x ? BigInt.from(3000000) : BigInt.zero,
          ticker: (a) => a == x ? 'XT' : a == y ? 'YT' : 'BTC',
          precision: (_) => 4,
          admittedReceives: (_) async => [y],
        ),
      ),
    ));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('ucGet')));
    await t.pumpAndSettle();
    await t.tap(find.text('YT').last);
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const ValueKey('ucAmount')), '40');
    await t.pump(const Duration(milliseconds: 400));
    await t.ensureVisible(find.byKey(const ValueKey('ucReview')));
    await t.tap(find.byKey(const ValueKey('ucReview')));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('ucNote')), findsOneWidget);
    expect(find.text(UserWords.notOffered('YT', 'XT')), findsOneWidget);
    assertClean('refusal state');

    // 7. Restricted issuer approval card state.
    final rHost = FakeRestrictedHost()..enrolled = false;
    final rEngine = restrictedTestEngine(rHost);
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: UserComposer(
          key: const ValueKey('composer-restricted'),
          engine: rEngine,
          assets: () => [paymentAsset],
          known: () => [restrictedAsset],
          held: (_) => BigInt.from(100000),
          ticker: (a) => a == restrictedAsset ? 'BOND' : 'USD',
          precision: (_) => 0,
          admittedReceives: (_) async => [restrictedAsset],
        ),
      ),
    ));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('ucGet')));
    await t.pumpAndSettle();
    await t.tap(find.text('BOND').last);
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const ValueKey('ucAmount')), '500');
    await t.pump(const Duration(milliseconds: 500));
    await t.ensureVisible(find.byKey(const ValueKey('ucReview')));
    await t.tap(find.byKey(const ValueKey('ucReview')));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('ucCard')), findsOneWidget);
    expect(find.text(RestrictedWords.copyCode), findsOneWidget);
    assertClean('restricted issuer card');

    await t.pumpWidget(const SizedBox.shrink());
    await t.pump(const Duration(seconds: 5));
  });

  test('the word list catches rail words as words', () {
    expect(forbiddenIn('Paid from your leaves in the next round'), ['round', 'leaves']);
    expect(forbiddenIn('Surrounded, relayed'), isEmpty);
  });

  test('the cost line: every fee in its own asset, the asset paid first', () {
    expect(costLine([{'asset': x, 'atoms': '536'}], fmt, x), 'Fees 536 XT, included above');
    expect(costLine([{'asset': y, 'atoms': '12'}, {'asset': x, 'atoms': '536'}, {'asset': x, 'atoms': '4'}], fmt, x), 'Fees 540 XT and 12 YT, included above');
    expect(costLine([{'asset': x, 'atoms': '0'}], fmt, x), 'No fees');
  });

  test('both pickers list BTC first, then what is held, then the rest', () {
    final cc = 'cc' * 32;
    expect(pickerOrder([cc, y, x], (a) => a == y ? BigInt.from(5) : BigInt.zero, (a) => a), [kUserBtc, y, x, cc]);
  });

  test('sizing and the choice match the web wallet', () {
    final e = BookEntry(source: 'covenant-round', id: 'o', rateNum: BigInt.from(4), rateDen: BigInt.from(3), maxReceive: BigInt.from(600000),
        minReceive: BigInt.from(10000), lot: BigInt.from(10000), raw: {});
    expect(sizeEntry(e, BigInt.from(400000))!.receive, BigInt.from(300000));
    expect(sizeEntry(e, BigInt.from(795000))!.receive, BigInt.from(590000));
    expect(sizeEntry(e, BigInt.from(100)), isNull);
    Candidate c(String s, String id, int r) => Candidate(source: s, id: id, entry: e, receive: BigInt.from(r), give: BigInt.one, fees: const []);
    expect(chooseCandidate([c('leaf-maker', 'b', 300), c('covenant-round', 'z', 300), c('leaf-maker', 'a', 299)])!.source, 'covenant-round');
    expect(chooseCandidate([c('leaf-maker', 'b', 301), c('covenant-round', 'a', 300)])!.id, 'b');
  });

  test('a covenant order is sized from the relay\'s status of it, not its signed amount', () {
    final o = {
      'offer_asset': y, 'want_asset': x, 'offer_amount': '600000', '_verified': true, '_status': {'active_amount': '250000'},
      'covenant': {'covenant_txid': 'ab' * 32, 'covenant_vout': 1, 'rate_num': '4', 'rate_den': '3', 'min_lot': '10000'}
    };
    final es = covenantRoundEntries([o], pay: x, receive: y);
    expect(es.single.maxReceive, BigInt.from(250000));
    expect(covenantRoundEntries([{...o, 'confidential': true}], pay: x, receive: y), isEmpty);
  });

  test('a pair is offered only as the drill admitted it', () {
    final pairs = {
      'chains': {
        'g1': {
          'pairs': [
            {'pay': x, 'receive': y, 'sources': ['leaf-maker']}
          ]
        }
      }
    };
    expect(admittedSources(pairs, 'g1', x, y), ['leaf-maker']);
    expect(admittedSources(pairs, 'g2', x, y), isEmpty);
    expect(admittedReceives(pairs, 'g1', x), [y]);
  });

  test('after next round list and quote explain more soon', () async {
    final s = StandIn()..quotes = [{'give_asset': y, 'want_asset': x, 'rate_num': '4', 'rate_den': '3', 'max_give': '1000000', 'min_give': '10000', 'after_next_round': true}];
    final eng = s.engine(now: () => 1000);
    final q = await eng.estimate(pay: x, receive: y, payAtoms: BigInt.from(4000000));
    expect(q.short, isNotNull);
    expect(q.soon, isTrue);
    expect(UserWords.bookUpToSoon('1 YT'), contains('more in a few minutes'));
    final empty = StandIn()..soon = true..quotes = [];
    final e = await empty.engine(now: () => 1000).estimate(pay: x, receive: y, payAtoms: BigInt.one);
    expect(e.why, 'soon');
    expect(UserWords.notOfferedSoon('YT', 'XT'), contains('in a few minutes'));
  });

  test('waiting coins with a pair available after the next round do not loop readying', () async {
    final s = StandIn()..soon = true..quotes = [];
    s.coins.first['state'] = 'pending';
    final q = await s.engine(now: () => 0, held: (_) async => BigInt.from(3000000))
        .quote(pay: x, receive: y, amount: BigInt.from(400000));
    expect(q.why, 'not-offered');
  });

  test('receive-side shortage says more soon', () async {
    final s = StandIn()..soon = true;
    final q = await s.engine(now: () => 0).estimate(pay: x, receive: y, receiveAtoms: BigInt.from(2000000));
    expect(q.short, isNotNull);
    expect(q.soon, isTrue);
  });

  test('structured next-round refusal halves the re-ask', () async {
    final s = StandIn()..refuseSoon = true..structuredSoon = true;
    final q = await s.engine(now: () => 1000).quote(pay: x, receive: y, amount: BigInt.from(400000));
    expect(q.ok, isTrue);
    expect(s.firmGives.first, '150000');
  });

  test('firm refused until next round is asked for less', () async {
    final s = StandIn()..refuseSoon = true;
    final q = await s.engine(now: () => 1000).quote(pay: x, receive: y, amount: BigInt.from(400000));
    expect(q.ok, isTrue);
    expect(s.firmGives.first, '150000');
    expect(q.ticket!.amountOut, lessThanOrEqualTo(BigInt.from(150000)));
  });

  for (final state in ['spent', 'given', 'offered', 'sending', 'exiting', 'exited', 'forfeited', null]) {
    test('released settlement with $state leaves completes', () async {
      final s = StandIn();
      final eng = s.engine(now: () => 1000);
      final q = await eng.quote(pay: x, receive: y, amount: BigInt.from(400000));
      await eng.confirm(q.choice!, q.ticket!);
      await eng.advance((await eng.records()).first);
      for (final p in s.parts) {
        p['state'] = 'released';
        p['new_leaves'] = [if (state != null) {'state': state}];
      }
      expect((await eng.advance((await eng.records()).first))['state'], 'settled');
    });
  }

  test('legacy value-only targets already spent finish settling', () async {
    final s = StandIn();
    final eng = s.engine(now: () => 1000);
    final q = await eng.quote(pay: x, receive: y, amount: BigInt.from(400000));
    await eng.confirm(q.choice!, q.ticket!);
    final r = await eng.advance((await eng.records()).first);
    r['settle'] = null;
    for (final t in r['settleTargets'] as List) { (t as Map).remove('leaf_id'); }
    for (final c in s.coins.skip(1)) { c['state'] = 'spent'; }
    s.stored = jsonEncode([r]);
    expect((await eng.advance(r))['state'], 'settled');
  });

  test('unlisted settlement is asked again', () async {
    final s = StandIn();
    final eng = s.engine(now: () => 1000);
    final q = await eng.quote(pay: x, receive: y, amount: BigInt.from(400000));
    await eng.confirm(q.choice!, q.ticket!);
    await eng.advance((await eng.records()).first);
    s.parts.clear();
    await eng.advance((await eng.records()).first);
    await eng.advance((await eng.records()).first);
    expect(s.parts, isNotEmpty);
  });

  test('engine: an in-tree trade from ticket to Settled', () async {
    final s = StandIn();
    var t = 0;
    final eng = s.engine(now: () => t += 1000);
    final q = await eng.quote(pay: x, receive: y, amount: BigInt.from(400000));
    expect(q.ok, isTrue, reason: q.why);
    expect(q.ticket!.amountIn <= BigInt.from(400000), isTrue);
    expect(s.posts.contains('release'), isTrue);
    final rec = await eng.confirm(q.choice!, q.ticket!);
    expect(rec['state'], 'sent');
    var r = await eng.advance((await eng.records()).first);
    expect((r['settle'] as Map)['coins'], hasLength(2));
    // The wait its row states once the settle is under way: the wallet's figure for a round.
    expect(r['settleMin'], settleMinutesOf(null));
    expect(tradeStateWord({...r, 'settleState': ['pending']}, r['settleSince'] as int), UserWords.receivedWithin(settleMinutesOf(null)));
    for (final p in s.parts) {
      p['state'] = 'released';
      p['new_leaves'] = [{'state': 'live'}];
    }
    r = await eng.advance((await eng.records()).first);
    expect(r['state'], 'settled');
    expect(jsonDecode(s.stored!), isA<List>());
  });

  test('engine: a maker that never completes: cancelled, the coin back, no action asked', () async {
    final s = StandIn()..away = true;
    var t = 0;
    final eng = s.engine(now: () => t);
    final q = await eng.quote(pay: x, receive: y, amount: BigInt.from(200000));
    await eng.confirm(q.choice!, q.ticket!);
    var r = await eng.advance((await eng.records()).first);
    expect(r['state'], 'sent');
    t += 10 * 60 * 1000;
    r = await eng.advance((await eng.records()).first);
    expect(r['state'], 'returned');
    expect(s.coins.first['state'], 'live');
  });

  test('engine: not listed, not offered, no funds', () async {
    final s = StandIn();
    expect((await s.engine(sources: const [], now: () => 0).quote(pay: x, receive: y, amount: BigInt.one)).why, 'not-listed');
    expect((await s.engine(makers: const [], now: () => 0).quote(pay: x, receive: y, amount: BigInt.from(400000))).why, 'not-offered');
    s.coins.first['state'] = 'spent';
    expect((await s.engine(now: () => 0).quote(pay: x, receive: y, amount: BigInt.from(400000))).why, 'no-funds');
    // More than the balance shows: said so at once, with what it shows, and nothing is made ready
    // for it (the web wallet's part-ready, "That is more than your …"); held nowhere: none.
    final prepared = <String>[];
    final e = s.engine(now: () => 0, held: (a) async => a == x ? BigInt.from(500) : BigInt.zero, prepare: prepared.add);
    final more = await e.quote(pay: x, receive: y, amount: BigInt.from(400000));
    expect([more.why, more.ready], ['part-ready', BigInt.from(500)]);
    expect(prepared, isEmpty);
    final none = s.engine(now: () => 0, held: (_) async => BigInt.zero, prepare: prepared.add);
    expect((await none.quote(pay: x, receive: y, amount: BigInt.from(400000))).why, 'no-funds');
    expect(prepared, isEmpty);
    expect(UserWords.moreThanHeld('500 USDX'), 'That is more than your 500 USDX.');
    expect(UserWords.notReady('USDX'), 'Your USDX is not ready to trade yet: it is once the next Bitcoin blocks settle it. Nothing has moved.');
  });

  // #152: BTC held with none payable and none on its way in is in a payment or a move under way:
  // never said to wait for Bitcoin's blocks.
  test('engine: BTC held by a payment under way is busy, not waiting on blocks', () async {
    final s = StandIn();
    Future<BigInt> held(String a) async => BigInt.from(500000);
    final e = s.engine(paying: kUserBtc, now: () => 0, held: held);
    final q = await e.quote(pay: kUserBtc, receive: y, amount: BigInt.from(400000));
    expect([q.why, q.moving], ['busy', true]);
    final w = UserWords.busyMoving('BTC');
    expect(w, 'Your BTC is held by a payment or a move still under way, and can be traded once that is done. Nothing has moved.');
    expect(UserWords.all(), contains(UserWords.busyMoving('XT')));
    expect(forbiddenIn(w), isEmpty);
    expect(w, isNot(contains('block')));
  });

  test('engine: a coin not live yet settles first at every anchor depth; one a reorganisation took back is being redone', () async {
    final s = StandIn();
    s.coins.first['state'] = 'pending';
    // A coin the balance covers that is not live yet waits for its round: a ticket that settles first
    // (the web wallet's D96), at every anchor depth, never "on its way" with nothing moved. The
    // words for BTC not ready yet still say how soon.
    Future<BigInt> held(String a) async => a == x ? BigInt.from(3000000) : BigInt.zero;
    for (final d in <int? Function()?>[() => 0, () => 2, () => null, null]) {
      final q = await s.engine(now: () => 0, held: held, anchorDepth: d).quote(pay: x, receive: y, amount: BigInt.from(400000));
      expect(q.why, isNot('not-ready'));
      expect(q.ok ? q.ticket!.source : q.why, q.ok ? 'settling' : 'readying', reason: '${q.why}');
    }
    expect(UserWords.notReady('USDX', true), 'Your USDX is on its way: it is ready to trade in a minute or two. Nothing has moved.');
    s.coins.first['redoing'] = true;
    final r = await s.engine(now: () => 0, held: held, anchorDepth: () => 0).quote(pay: x, receive: y, amount: BigInt.from(400000));
    expect(r.why, 'redoing');
    expect(UserWords.redoing('USDX'),
        'Your USDX is being redone after a Bitcoin reorganisation: it is still yours, and ready to trade again once that settles. Nothing has moved.');
    for (final w in [UserWords.notReady('USDX', true), UserWords.freeing('GOLD', true), UserWords.redoing('USDX'), UserWords.received]) {
      expect(forbiddenIn(w), isEmpty, reason: w);
    }
    final rec = {'source': 'leaf-maker', 'state': 'sent', 'sentAt': 0, 'swapState': 'done'};
    // One word for a received trade on every surface, with no promise of a time (#167).
    expect(tradeStateWord(rec, 30000), UserWords.received);
    // No count of minutes for a received trade (web #820): it would read as a promise.
    expect(tradeStateWord(rec, 3 * 60000), UserWords.received);
    expect(tradeStateWord({...rec, 'settleState': ['pending']}, 12 * 60000), UserWords.receivedSlow);
    for (final w in UserWords.all()) {
      expect(w, isNot(contains('minute or two) ')), reason: w);
      expect(w.contains('Settled after') || w.contains('Settled in'), isFalse, reason: w);
    }
  });

  test('engine: a maker quoting levels of one pair is asked for one firm offer, at the level that gives the most', () async {
    final s = StandIn()
      ..quotes = [
        {'give_asset': y, 'want_asset': x, 'rate_num': '4', 'rate_den': '3', 'max_give': '100000', 'min_give': '10000'},
        {'give_asset': y, 'want_asset': x, 'rate_num': '5', 'rate_den': '3', 'max_give': '1000000', 'min_give': '10000'},
        {'give_asset': y, 'want_asset': x, 'rate_num': '6', 'rate_den': '3', 'max_give': '2000000', 'min_give': '10000'},
      ];
    await s.engine(now: () => 0).quote(pay: x, receive: y, amount: BigInt.from(400000));
    // 400,000 at 5/3 gives 240,000, more than the first level's 100,000 cap or 200,000 at 6/3.
    expect(s.firmGives, ['240000'], reason: 'one firm offer, at the deeper level');
  });

  test('estimate: the amount typed stays, the other follows the best price now, in both directions', () async {
    final s = StandIn();
    final e = s.engine(now: () => 0);
    // 4 XT buys 3 YT; the maker gives up to 1,000,000 YT and no less than 10,000.
    final a = await e.estimate(pay: x, receive: y, payAtoms: BigInt.from(400000));
    expect(a.ok, isTrue);
    expect(a.receive, BigInt.from(300000));
    expect(a.short, isNull);
    final b = await e.estimate(pay: x, receive: y, receiveAtoms: BigInt.from(300000));
    expect(b.pay, BigInt.from(400000));
    // More than the book fills: what it can, and how much that is.
    final c = await e.estimate(pay: x, receive: y, payAtoms: BigInt.from(4000000));
    expect(c.receive, BigInt.from(1000000));
    expect(c.short!.receive, BigInt.from(1000000));
    final d = await e.estimate(pay: x, receive: y, receiveAtoms: BigInt.from(2000000));
    expect(d.receive, BigInt.from(1000000));
    expect(d.short, isNotNull);
    expect((await e.estimate(pay: x, receive: y, payAtoms: BigInt.from(4))).why, 'too-small');
    // No firm offer is asked for, so the maker holds nothing for an estimate.
    expect(s.firmGives, isEmpty);
    expect((await s.engine(sources: const [], now: () => 0).estimate(pay: x, receive: y, payAtoms: BigInt.one)).why, 'not-listed');
    expect((await s.engine(makers: const [], now: () => 0).estimate(pay: x, receive: y, payAtoms: BigInt.one)).why, 'not-offered');
  });

  test('estimate: the book is read once every few seconds per pair', () async {
    final s = StandIn();
    var reads = 0;
    var t = 0;
    final e = UserTradeEngine(UserTradeDeps(
      run: s.run,
      fetchJson: (u, {post}) {
        if (u.endsWith('/v1/quotes')) reads++;
        return s.fetchJson(u, post: post);
      },
      makers: () => ['http://m'],
      relayBook: (_, _) async => [],
      admitted: () async => (pairs: {'chains': {'g': {'pairs': [{'pay': x, 'receive': y, 'sources': ['leaf-maker']}]}}}, genesis: 'g'),
      read: () async => null,
      write: (_) async {},
      now: () => t,
    ));
    await e.estimate(pay: x, receive: y, payAtoms: BigInt.from(400000));
    t += 3000;
    await e.estimate(pay: x, receive: y, payAtoms: BigInt.from(500000));
    expect(reads, 1);
    t += 9000;
    await e.estimate(pay: x, receive: y, payAtoms: BigInt.from(500000));
    expect(reads, 2);
  });

  test('offered: what the book offers for the asset paid now', () async {
    final s = StandIn();
    expect(await s.engine(now: () => 0).offered(x), [y]);
    expect(await s.engine(makers: const [], now: () => 0).offered(x), isEmpty);
    expect(await s.engine(now: () => 0).offered(y), isEmpty);
  });

  test('quote: a pay asset held only in coins a refresh plan keeps is freed in the next round', () async {
    final released = <String>[];
    final e = UserTradeEngine(UserTradeDeps(
      run: (cmd, _) async => switch (cmd) {
        'coins' => [
            {'leaf_id': 'k1', 'asset': x, 'value': '3000000', 'state': 'live'},
            {'leaf_id': 'k2', 'asset': x, 'value': '5', 'state': 'live'},
          ],
        'plans' => {
            'plans': [
              {'coin': 'k1', 'state': 'open'},
              {'coin': 'old', 'state': 'open', 'steps': [{'leaf_id': 'k2'}]},
              {'coin': 'k3', 'state': 'done'},
            ]
          },
        _ => {},
      },
      fetchJson: (u, {post}) async => {'quotes': []},
      makers: () => ['http://m'],
      relayBook: (_, _) async => [],
      admitted: () async => (pairs: {'chains': {'g': {'pairs': [{'pay': x, 'receive': y, 'sources': ['leaf-maker']}]}}}, genesis: 'g'),
      read: () async => null,
      write: (_) async {},
      held: (_) async => BigInt.from(3000005),
      release: (a, leaves) => released.addAll(leaves),
    ));
    expect((await e.quote(pay: x, receive: y, amount: BigInt.from(100))).why, 'freeing');
    expect(released, ['k1', 'k2']);
    expect(UserWords.freeing('USDX'), 'Your USDX is being made ready to trade: it is ready once the next Bitcoin blocks settle it. Nothing has moved.');
    expect(spendableFrom([{'leaf_id': 'k2', 'asset': x, 'value': '5', 'state': 'live'}], {'plans': [{'coin': 'old', 'state': 'open', 'steps': [{'leaf_id': 'k2'}]}]}), isEmpty);
    // A coin given up in a refresh that waits pays: the trade takes the refresh back first.
    expect(spendableFrom([
      {'leaf_id': 'a', 'asset': x, 'value': '100', 'state': 'live'},
      {'leaf_id': 'r', 'asset': x, 'value': '600', 'state': 'given', 'refresh_waiting': 'p1'},
      {'leaf_id': 'o', 'asset': x, 'value': '40', 'state': 'given'},
    ], {'plans': []})[x], BigInt.from(700));
  });

  test('quote: a small free coin beside a planned one frees the planned coin, never too small', () async {
    final released = <String>[];
    final e = UserTradeEngine(UserTradeDeps(
      run: (cmd, _) async => switch (cmd) {
        'coins' => [
            {'leaf_id': 'k1', 'asset': x, 'value': '3000000', 'state': 'live'},
            {'leaf_id': 'k2', 'asset': x, 'value': '5', 'state': 'live'},
          ],
        'plans' => {
            'plans': [
              {'coin': 'k1', 'state': 'open'},
            ]
          },
        _ => {},
      },
      fetchJson: (u, {post}) async => {'quotes': []},
      makers: () => ['http://m'],
      relayBook: (_, _) async => [],
      admitted: () async => (pairs: {'chains': {'g': {'pairs': [{'pay': x, 'receive': y, 'sources': ['leaf-maker']}]}}}, genesis: 'g'),
      read: () async => null,
      write: (_) async {},
      held: (_) async => BigInt.from(3000005),
      release: (a, leaves) => released.addAll(leaves),
      anchorDepth: () => 0,
    ));
    final q = await e.quote(pay: x, receive: y, amount: BigInt.from(400000));
    expect([q.why, q.soon], ['freeing', true]);
    expect(released, ['k1']);
  });

  test('engine: one sync serves trades moving on together, and the next waits twice what the last took', () async {
    final s = StandIn()..slowCommands['sync'] = 30;
    var t = 0;
    final eng = s.engine(now: () => t);
    final q = await eng.quote(pay: x, receive: y, amount: BigInt.from(400000));
    await eng.confirm(q.choice!, q.ticket!);
    final rec = (await eng.records()).first;
    final before = s.syncs;
    // Three passes at once: one sync.
    await Future.wait([eng.advance(rec), eng.advance(rec), eng.advance(rec)]);
    expect(s.syncs - before, 1);
    // Just after it: none again.
    await eng.advance((await eng.records()).first);
    expect(s.syncs - before, 1);
    // Ten seconds on: the next.
    t += 10001;
    await eng.advance((await eng.records()).first);
    expect(s.syncs - before, 2);
  });
}
