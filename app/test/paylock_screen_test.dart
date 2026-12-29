// The payment lock's screen: what is shown before anything is committed, and what a wrong tap does.

import 'dart:async';

import 'package:ambra/src/data/config.dart';
import 'package:ambra/src/data/paylock.dart';
import 'package:ambra/src/data/paylock_service.dart';
import 'package:ambra/src/data/seqob_client.dart' show CrossOffer;
import 'package:ambra/src/data/trade_refusal.dart';
import 'package:ambra/src/screens/paylock_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

final _asset = 'ab' * 32;
CrossOffer _offer(String id, int atoms, int sats, {bool sells = true}) =>
    CrossOffer(offerId: id, seqAsset: _asset, makerSellsAsset: sells, assetAtoms: BigInt.from(atoms), btcSats: BigInt.from(sats), makerPubkey: '02');

/// Answers for the service: [answers] by offer id is an error to throw, or 'terms', or 'old'.
class _Maker {
  _Maker(this.answers);
  final Map<String, Object> answers;
  final asked = <(String, int, int)>[];
  PayLockAnswer? said;
  Duration within = const Duration(seconds: 150);
  Future<PayLockTake> call(CrossOffer o,
      {required BigInt atoms, required BigInt sats, required bool patient, required Future<PayLockAnswer> Function(Map<String, dynamic>, Duration) confirm, void Function()? onWait}) async {
    asked.add((o.offerId, atoms.toInt(), sats.toInt()));
    final a = answers[o.offerId]!;
    if (a == 'old') return PayLockTake.unsupported;
    if (a != 'terms') throw a;
    said = await confirm({'asset': _asset, 'atoms': atoms.toInt(), 'price_sat': sats.toInt()}, within);
    if (said == PayLockAnswer.late) throw PayLockException('The swap was not confirmed in time.');
    return said == PayLockAnswer.yes ? PayLockTake.started : PayLockTake.declined;
  }
}

void main() {
  late PayLockResult? left;
  late bool closed;

  Future<void> open(WidgetTester t, List<CrossOffer> offers, _Maker maker, {int? atoms}) async {
    left = null;
    closed = false;
    // The device's own check: no lock set on it.
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/local_auth'), (c) async => false);
    await t.pumpWidget(MaterialApp(
        home: Builder(
            builder: (context) => TextButton(
                onPressed: () async {
                  left = await Navigator.of(context).push<PayLockResult>(
                      MaterialPageRoute(builder: (_) => PayLockScreen(offers: offers, requestedAtoms: atoms == null ? null : BigInt.from(atoms), take: maker.call)));
                  closed = true;
                },
                child: const Text('go')))));
    await t.tap(find.text('go'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    await t.pump(const Duration(milliseconds: 400));
  }

  testWidgets('a purchase is confirmed once, whatever the taps', (t) async {
    final m = _Maker({'a': 'terms'});
    await open(t, [_offer('a', 100000000, 60000)], m, atoms: 50000000);
    expect(m.asked, [('a', 50000000, 30000)]);
    expect(find.text('0.0003 BTC'), findsOneWidget);
    expect(find.textContaining("can't be cancelled"), findsOneWidget);
    expect(find.textContaining('Keep Ambra open'), findsOneWidget);
    expect(find.textContaining('held for you for 2:'), findsOneWidget);
    final yes = find.text('Confirm: pay 0.0003 BTC');
    await t.ensureVisible(yes);
    await t.tap(yes);
    await t.tap(yes, warnIfMissed: false);
    await t.pumpAndSettle();
    expect((m.said, left), (PayLockAnswer.yes, PayLockResult.started));
  });

  testWidgets('Cancel, and leaving the screen, are both a no', (t) async {
    for (final leave in [(WidgetTester t) async { await t.ensureVisible(find.text('Cancel')); await t.tap(find.text('Cancel')); }, (WidgetTester t) async => t.pageBack()]) {
      final m = _Maker({'a': 'terms'});
      await open(t, [_offer('a', 100000000, 60000)], m);
      await leave(t);
      await t.pumpAndSettle();
      expect((m.said, closed), (PayLockAnswer.no, true));
    }
  });

  testWidgets('a price nobody confirms runs out, says so in words, and no other offer is asked', (t) async {
    final m = _Maker({'a': 'terms', 'b': 'terms'})..within = Duration.zero;
    await open(t, [_offer('a', 100000000, 60000), _offer('b', 100000000, 60000)], m);
    await t.pump(const Duration(seconds: 1));
    await t.pump();
    expect((m.said, m.asked.length), (PayLockAnswer.late, 1));
    expect(find.text('The time to confirm ran out. Try again to get a fresh price. Nothing was spent.'), findsOneWidget);
    m.within = const Duration(seconds: 150);
    await t.tap(find.text('Try again'));
    await t.pump();
    expect(find.text('Confirm: pay 0.0006 BTC'), findsOneWidget);
    await t.pageBack();
    await t.pumpAndSettle();
  });

  testWidgets('an offer that fails gives way to the next, and never to the hash-locked way', (t) async {
    var m = _Maker({'a': Exception('the relay did not respond in time'), 'b': 'terms'});
    await open(t, [_offer('a', 100000000, 60000), _offer('b', 100000000, 60100)], m);
    expect(m.asked.map((a) => a.$1), ['a', 'b']);
    await t.ensureVisible(find.text('Cancel'));
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    m = _Maker({'a': Exception('lift: offer_filled'), 'b': 'old'});
    await open(t, [_offer('a', 100000000, 60000), _offer('b', 100000000, 60100)], m);
    expect(closed, isFalse);
    expect(find.textContaining('Someone else has just taken this offer. Choose another one. Nothing was spent.'), findsOneWidget);
    await t.tap(find.text('Technical details'));
    await t.pumpAndSettle();
    expect(find.text('lift: offer_filled'), findsOneWidget);
    expect(find.text('Try again'), findsNothing, reason: 'the offer is gone');
    await t.tap(find.text('Back to the offers'));
    await t.pumpAndSettle();
    expect(closed, isTrue);
  });

  testWidgets('a maker without the payment lock is traded the way it knows', (t) async {
    await open(t, [_offer('a', 100000000, 60000)], _Maker({'a': 'old'}));
    await t.pumpAndSettle();
    expect(left, PayLockResult.hashLocked);
  });

  testWidgets("the wallet's own shortage is said as it is, and no other offer is asked", (t) async {
    final m = _Maker({'a': PayLockException('Your BTC is split into too many small coins for one swap.'), 'b': 'terms'});
    await open(t, [_offer('a', 100000000, 60000), _offer('b', 100000000, 60000)], m);
    expect(m.asked.length, 1);
    expect(find.text('Your BTC is split into too many small coins for one swap. Nothing was spent.'), findsOneWidget);
  });

  testWidgets('selling says what is sold, and what comes back', (t) async {
    final m = _Maker({'a': 'terms'});
    await open(t, [_offer('a', 100000000, 60001, sells: false)], m, atoms: 50000000);
    expect(m.asked, [('a', 50000000, 30000)], reason: 'rounded down: the buyer never pays more than its price');
    expect(find.textContaining('your asset comes back in about two hours'), findsOneWidget);
    await t.ensureVisible(find.text('Cancel'));
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
  });

  testWidgets('an amount too small is refused before anyone is asked', (t) async {
    final m = _Maker({'a': 'terms'});
    await open(t, [_offer('a', 100000000, 60000)], m, atoms: 100);
    expect(m.asked, isEmpty);
    expect(find.textContaining('smaller than the offer accepts'), findsOneWidget);
  });

  testWidgets('a swap under way says whether the app may be closed', (t) async {
    Future<void> card(Map<String, dynamic> s) => t.pumpWidget(MaterialApp(home: Scaffold(body: PayLockCard({'terms': {'asset': _asset, 'atoms': 100000000, 'price_sat': 60000}, ...s}, onDismiss: () {}))));
    await card({'role': 'buyer', 'status': PL.agreed});
    expect(find.text('Keep Ambra open until your payment is sent.'), findsOneWidget);
    await card({'role': 'buyer', 'status': PL.paid});
    expect(find.textContaining('You can close Ambra.'), findsOneWidget);
    await card({'role': 'seller', 'status': PL.locking, 'found': true});
    expect(find.text('Found again from your recovery phrase.'), findsOneWidget);
    await card({'role': 'seller', 'status': PL.refunded, 'refund_txid': 'x'});
    expect(find.text('Dismiss'), findsOneWidget);
    expect(find.text('Asset returned'), findsOneWidget);
  });

  test('the offers tried: near the best price, those that cover the amount first', () {
    final offers = [_offer('dear', 1000, 1100), _offer('small', 100, 100), _offer('big', 1000, 1010), _offer('best', 500, 500)];
    expect(payLockCandidates(offers, BigInt.from(800)).map((o) => o.offerId), ['big', 'best', 'small']);
    expect(payLockCandidates(offers, BigInt.from(50)).map((o) => o.offerId).first, 'best');
    final bids = [_offer('low', 1000, 900, sells: false), _offer('high', 1000, 1000, sells: false)];
    expect(payLockCandidates(bids, null).map((o) => o.offerId), ['high']);
  });

  test("refusals are in the web wallet's words", () {
    expect(tradeRefusal(Exception('relay: partly_taken: 5 left'))!.kind, 'size');
    expect(tradeRefusal('a lift in progress')!.kind, 'busy');
    expect(tradeRefusal("Terms didn't match the offer: x")!.kind, 'changed');
    expect(tradeRefusal('no completion service took the refund: x')!.kind, 'service');
    expect(tradeRefusal('something else'), isNull);
  });

  test('no completion service named: the payment lock is off', () => expect(Backend.payLockServices, isEmpty));
}
