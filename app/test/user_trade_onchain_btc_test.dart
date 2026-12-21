import 'package:ambra/src/data/user_trade.dart';
import 'package:ambra/src/data/user_onchain.dart';
import 'package:flutter_test/flutter_test.dart';
import 'user_trade_btc_test.dart' show StandIn, FakeBtc, x;

class FundedBtc extends FakeBtc {
  FundedBtc(super.s);
  BigInt available = BigInt.zero;
  @override
  Future<BigInt> balance() async => available;
}

void main() {
  test(
    'BTC funding confirms once, resumes after credit, then locks the trade',
    () async {
      final s = StandIn();
      final btc = FundedBtc(s);
      var moves = 0, chainReads = 0;
      var unavailable = false, throwsChain = false, arriving = false;
      UserTradeEngine engine() => UserTradeEngine(
        UserTradeDeps(
          run: s.run,
          fetchJson: s.fetchJson,
          makers: () => ['http://m'],
          relayBook: (_, _) async => [],
          admitted: () async => (
            pairs: {
              'chains': {
                'g': {
                  'pairs': [
                    {
                      'pay': 'BTC',
                      'receive': x,
                      'sources': ['btc-gateway'],
                    },
                  ],
                },
              },
            },
            genesis: 'g',
          ),
          read: () async => s.stored,
          write: (v) async {
            s.stored = v;
          },
          btc: () => btc,
          held: (_) async => BigInt.from(300000),
          btcArriving: () => arriving ? BigInt.from(300000) : BigInt.zero,
          btcAtAddress: () async => unavailable ? BigInt.from(300000) : BigInt.zero,
          btcMove: (_) {},
          chain: (_) async {
            chainReads++;
            if (throwsChain) throw StateError('unavailable');
            if (unavailable) return null;
            return ChainMoney(
            atoms: BigInt.from(300000),
            movable: BigInt.from(300000),
            margin: BigInt.from(2000),
            minutes: 30,
            blocks: 2,
          );
          },
          bringIn: (_, want, bound, prepared) async {
            await prepared(BigInt.from(100));
            moves++;
            return BigInt.from(100);
          },
        ),
      );
      unavailable = true;
      for (final throwing in [false, true]) {
        throwsChain = throwing;
        final moving = await engine().quote(pay: 'BTC', receive: x, amount: BigInt.from(50000));
        expect(moving.why, 'btc-moving');
      }
      arriving = true;
      for (final have in [0, 30000]) {
        btc.available = BigInt.from(have);
        chainReads = 0;
        final q = await engine().quote(pay: 'BTC', receive: x, amount: BigInt.from(50000));
        expect(q.why, 'btc-moving');
        expect(chainReads, 0);
      }
      arriving = false;
      unavailable = false;
      btc.available = BigInt.from(300000);
      chainReads = 0;
      final covered = await engine().quote(pay: 'BTC', receive: x, amount: BigInt.from(50000));
      expect(covered.ok, true);
      expect(chainReads, 0);
      btc.available = BigInt.zero;
      throwsChain = false;
      var e = engine();
      final q = await e.quote(
        pay: 'BTC',
        receive: x,
        amount: BigInt.from(50000),
      );
      expect(q.ok, true, reason: q.why);
      expect(q.ticket!.bringBlocks, 2);
      expect(moves, 0);
      var r = await e.confirm(q.choice!, q.ticket!);
      r = await e.advance(r);
      expect(moves, 1);
      expect(s.locks, 0);
      e = engine();
      r = await e.advance(r);
      expect(s.locks, 0);
      btc.available = BigInt.from(300000);
      r = await e.advance(r);
      expect(moves, 1);
      expect(s.locks, 1);
      expect(r['bringFee'], '100');
      expect(s.btcPaid, isEmpty);
    },
  );
}
