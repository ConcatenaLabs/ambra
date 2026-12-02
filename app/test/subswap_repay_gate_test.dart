// A resumed submarine buy re-pays its saved invoice only under the gates of the first payment:
// the hash, the amount, the claim window and the invoice's hold time limit.

import 'package:ambra/src/data/subswap_service.dart';
import 'package:flutter_test/flutter_test.dart';

// The BOLT11 specification's example: 2500u (250,000 sat), payment hash 0001…0102, no `c` field
// (the default min_final_cltv, 18).
const _inv =
    'lnbc2500u1pvjluezpp5qqqsyqcyq5rqwzqfqqqsyqcyq5rqwzqfqqqsyqcyq5rqwzqfqypqdq5xysxxatsyp3k7enxv4jsxqzpuaztrnwngzn3kdzw5hydlzf03qdgm2hdq27cqv3agm2awhz5se903vruatfhq77w3ls4evs3ch9zw97j25emudupq63nyw24cg27h2rspfj9srp';
const _hash = '0001020304050607080900010203040506070809000102030405060708090102';
final _sats = BigInt.from(250000);
const _tip = 1000;

String? gate({String bolt11 = _inv, String hash = _hash, BigInt? sats, int locktime = _tip + 100000, int tip = _tip}) =>
    repayRefusal(bolt11: bolt11, hashHex: hash, btcSats: sats ?? _sats, seqLocktime: locktime, seqTip: tip);

void main() {
  test('the fixture decodes as the gates read it', () {
    expect(bolt11PaymentHash(_inv), _hash);
    expect(bolt11AmountMsat(_inv), BigInt.from(250000000));
    expect(bolt11MinFinalCltv(_inv), 18);
  });

  test('the invoice of this swap, with time to claim: re-paid', () {
    expect(gate(), isNull);
  });

  test('an invoice for another hash: not re-paid', () {
    expect(gate(hash: 'ff' * 32), contains('does not pay this swap'));
    expect(gate(bolt11: 'lnbc1garbage'), contains('does not pay this swap'));
  });

  test('an invoice for another amount: not re-paid', () {
    expect(gate(sats: BigInt.from(250001)), contains('different amount'));
  });

  test('the claim window closed: not re-paid', () {
    expect(gate(locktime: _tip + kSubClaimMargin), contains('claim window has closed'));
  });

  test('an invoice that could be held past the claim window: not re-paid', () {
    // The window is still open by the margin, but a hold of 18 Bitcoin blocks outlasts it.
    expect(gate(locktime: _tip + kSubClaimMargin + 1), contains('held past the claim window'));
  });

  test('the chain height unknown: not re-paid yet', () {
    expect(gate(tip: -1), contains('Could not read the chain height'));
  });
}
