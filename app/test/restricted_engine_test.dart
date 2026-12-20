import 'package:ambra/src/data/restricted_engine.dart';
import 'package:ambra/src/data/user_trade.dart';
import 'package:flutter_test/flutter_test.dart';
import 'support/restricted_fake.dart';

void main() {
  test(
    'direct buy quotes before admitted pairs, checks actual amount, settles',
    () async {
      final host = FakeRestrictedHost(),
          engine = restrictedTestEngine(FakeRestrictedHost());
      final q = await restrictedQuote(
        host,
        pay: paymentAsset,
        receive: restrictedAsset,
        amount: BigInt.from(500),
      );
      expect(q!.ticket!.amountOut, BigInt.from(300));
      expect(host.checks, [BigInt.one, BigInt.from(300)]);
      expect(host.ensures, 0);
      expect(host.takes, 0);
      final eq = await engine.quote(
        pay: paymentAsset,
        receive: restrictedAsset,
        amount: BigInt.from(500),
      );
      final rec = await engine.confirm(eq.choice!, eq.ticket!);
      expect(rec['state'], 'sent');
      expect(rec['txid'], 'tx');
      final r = engine.d.restricted as FakeRestrictedHost;
      r.chain = 'final';
      expect((await engine.advance(rec))['state'], 'settled');
    },
  );
  test('sale uses received asset for fees', () async {
    final h = FakeRestrictedHost();
    h.offers.first['trade_dir'] = 'TRADE_DIR_BUY';
    final q = await restrictedQuote(
      h,
      pay: restrictedAsset,
      receive: paymentAsset,
      amount: BigInt.from(300),
    );
    expect(q!.ok, isTrue);
    expect(q.choice!.restricted!.feeAsset, paymentAsset);
    expect(q.ticket!.amountOut, BigInt.from(450));
  });
  test(
    'approval, unavailable, insufficient funds and amount bound are explicit',
    () async {
      final h = FakeRestrictedHost();
      Future<QuoteResult?> q() => restrictedQuote(
        h,
        pay: paymentAsset,
        receive: restrictedAsset,
        amount: BigInt.from(500),
      );
      h.enrolled = false;
      expect((await q())!.card!.code, 'AID');
      expect(h.takes, 0);
      h.online = false;
      expect((await q())!.why, 'unavailable');
      h.online = true;
      h.enrolled = true;
      h.limit = BigInt.from(100);
      expect((await q())!.why, 'approval');
      h.limit = null;
      h.balance = BigInt.from(500);
      expect((await q())!.why, 'no-funds');
      h.arriving = BigInt.from(7);
      expect((await q())!.why, 'settle-first');
    },
  );
  test('move fees and minutes are included before confirmation', () async {
    final h = FakeRestrictedHost()
      ..move = {
        'fees': [
          {'asset': paymentAsset, 'atoms': '88'},
        ],
        'minutes': 4,
      };
    final q = await restrictedQuote(
      h,
      pay: paymentAsset,
      receive: restrictedAsset,
      amount: BigInt.from(500),
    );
    expect(q!.ticket!.fees.length, 2);
    expect(q.ticket!.minutes, 6);
    expect(Ticket.fromJson(q.ticket!.toJson()).minutes, 6);
    h.balance = BigInt.from(507);
    expect(
      (await restrictedQuote(
        h,
        pay: paymentAsset,
        receive: restrictedAsset,
        amount: BigInt.from(500),
      ))!.why,
      'no-funds',
    );
  });
  test(
    'refused before broadcast ends; lost response keeps recorded transaction live',
    () async {
      for (final lost in [false, true]) {
        final h = FakeRestrictedHost()
          ..lost = lost
          ..refused = !lost;
        final e = restrictedTestEngine(h),
            q = await restrictedQuote(
              h,
              pay: paymentAsset,
              receive: restrictedAsset,
              amount: BigInt.from(500),
            );
        final r = await e.confirm(q!.choice!, q.ticket!);
        expect(r['state'], lost ? 'sent' : 'failed');
        if (lost) {
          h.chain = 'unknown';
          expect((await e.advance(r))['state'], 'sent');
        }
      }
    },
  );
  test('explorer errors never return a signed trade', () async {
    final h = FakeRestrictedHost()..chain = 'error';
    final r = <String, dynamic>{'id': 'r', 'state': 'sent', 'txid': 'tx'};
    final result = await restrictedAdvance(h, r, (r) async => r, () => 1000);
    expect(result['state'], 'sent');
    expect(result['chainNextCheck'], greaterThan(1000));
  });
  test('storage refusal prevents signing', () async {
    final h = FakeRestrictedHost();
    final q = await restrictedQuote(
      h,
      pay: paymentAsset,
      receive: restrictedAsset,
      amount: BigInt.from(500),
    );
    expect(
      () => restrictedConfirm(
        h,
        q!.choice!,
        {'ticket': q.ticket!.toJson()},
        (_) async => throw StateError('full'),
        () => 1,
      ),
      throwsStateError,
    );
    expect(h.takes, 0);
  });
  test('ordinary pair leaves existing engine unchanged', () async {
    expect(
      await restrictedQuote(
        FakeRestrictedHost(),
        pay: paymentAsset,
        receive: 'cc' * 32,
        amount: BigInt.one,
      ),
      isNull,
    );
  });
}
