import 'package:ambra/src/data/restricted_trade.dart';
import 'package:ambra/src/data/restricted_transaction.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ambra/src/data/user_trade.dart' show forbiddenIn;
import 'support/restricted_fake.dart';

void main() {
  test(
    'approval date comes from the stated height without requesting enrollment',
    () {
      final c = approvalCard(
        {'code': 'lockin', 'reason': 'until height 2440', 'height': 1000},
        {'ticker': 'BOND'},
        'aid',
        now: () => DateTime.utc(2026, 11, 12).millisecondsSinceEpoch,
      );
      expect(c.text, contains('13 Nov 2026'));
      expect(c.code, isNull);
    },
  );
  test(
    'protobuf key bytes normalize without changing asset IDs or the original offer',
    () {
      final raw = {
        'restricted': {'policy_x': 'AQID'},
        'offer_id': 'id',
      };
      final normalized = normalizeRestrictedOffer(raw);
      expect((normalized['restricted'] as Map)['policy_x'], '010203');
      expect((raw['restricted'] as Map)['policy_x'], 'AQID');
    },
  );
  test('restricted button words stay within default-mode vocabulary', () {
    for (final words in [
      RestrictedWords.copyCode,
      RestrictedWords.keep('1 USD'),
      RestrictedWords.takes(6),
      RestrictedWords.choice('pay', 'USD'),
    ]) {
      expect(forbiddenIn(words), isEmpty);
    }
  });

  test('verified whole offers are directed and never quoted in BTC', () {
    final h = FakeRestrictedHost();
    List<RestrictedEntry> entries() => restrictedEntries(
      h.offers,
      payAsset: paymentAsset,
      receiveAsset: restrictedAsset,
    );
    expect(entries().single.rateNum, BigInt.from(500));
    h.offers.first['_verified'] = false;
    expect(entries(), isEmpty);
    h.offers.first['_verified'] = true;
    h.offers.first['trade_dir'] = 'TRADE_DIR_BUY';
    expect(entries(), isEmpty);
    expect(
      restrictedEntries(
        h.offers,
        payAsset: restrictedAsset,
        receiveAsset: paymentAsset,
      ).single.rateDen,
      BigInt.from(450),
    );
    (h.offers.first['pair'] as Map)['quote_asset'] = 'BTC';
    expect(
      restrictedEntries(
        h.offers,
        payAsset: restrictedAsset,
        receiveAsset: 'BTC',
      ),
      isEmpty,
    );
  });
  test('gated fills round up and preserve the least lot', () {
    final g = {'rate_num': '3', 'rate_den': '2', 'min_lot': '10'};
    expect(
      gatedFill(g, BigInt.from(100), BigInt.from(33)).required,
      BigInt.from(50),
    );
    for (final amount in [0, 5, 95, 101]) {
      expect(
        () => gatedFill(g, BigInt.from(100), BigInt.from(amount)),
        throwsStateError,
      );
    }
    expect(
      gatedFill(g, BigInt.from(100), BigInt.from(100)).remainder,
      BigInt.zero,
    );
  });
  test('approval names issuer and rejects non-HTTPS links', () {
    final card = approvalCard(
      {
        'code': 'category',
        'onboarding': {'name': 'Issuer', 'url': 'https://issuer.example/apply'},
      },
      {'ticker': 'BOND'},
      'aid',
    );
    expect(card.text, contains('approved by Issuer'));
    expect(card.code, 'aid');
    expect(card.url, 'https://issuer.example/apply');
    expect(
      approvalCard(
        {
          'onboarding': {'url': 'javascript:foo'},
        },
        {'ticker': 'BOND'},
        'aid',
      ).url,
      isNull,
    );
    for (final code in [
      'lockin',
      'vesting',
      'limit',
      'velocity',
      'holder_cap',
      'sender_frozen',
      'receive_window',
      'rules',
    ]) {
      final c = approvalCard({'code': code}, {'ticker': 'BOND'}, 'aid');
      expect(c.code, isNull);
      expect(c.url, isNull);
    }
  });
  test('transaction roundtrip and witness preserve transaction id', () {
    final ins = [
          {'txid': '12' * 32, 'vout': 1},
        ],
        outs = [
          {'asset': paymentAsset, 'value': BigInt.from(123456), 'script': '51'},
        ];
    final hex = buildRestrictedTx(ins, outs),
        tx = readRestrictedTx(buildRestrictedTx(ins, outs));
    expect((tx['outputs'] as List).single['value'], BigInt.from(123456));
    final signed = restrictedWitnesses(hex, [
      ['aa', 'bb'],
    ]);
    expect(readRestrictedTx(signed)['txid'], tx['txid']);
    expect(() => checkRestrictedSigned(hex, signed, {0}), returnsNormally);
    expect(() => checkRestrictedSigned(hex, signed, {}), throwsStateError);
    expect(() => readRestrictedTx('${hex}00'), throwsFormatException);
  });
  test('checker verifies receipts, change and offered inputs', () {
    final coin = {
      'txid': '12' * 32,
      'vout': 0,
      'asset': paymentAsset,
      'value': BigInt.from(600),
      'script': '51',
    };
    final seller = {
      'txid': '34' * 32,
      'vout': 0,
      'asset': restrictedAsset,
      'value': BigInt.from(300),
      'script': '53',
    };
    final ins = [coin, seller];
    final outs = [
      {'asset': restrictedAsset, 'value': BigInt.from(300), 'script': '52'},
      {'asset': paymentAsset, 'value': BigInt.from(500), 'script': '53'},
      {'asset': paymentAsset, 'value': BigInt.from(93), 'script': '51'},
      {'asset': paymentAsset, 'value': BigInt.from(7), 'script': ''},
    ];
    final side = {
      'offered': [coin],
      'walletOwns': {'${coin['txid']}:0'},
      'ours': ['51', '52'],
      'gives': {paymentAsset: BigInt.from(507)},
      'gets': [
        {'asset': restrictedAsset, 'value': BigInt.from(300), 'script': '52'},
      ],
    };
    expect(
      checkTrade(readRestrictedTx(buildRestrictedTx(ins, outs)), ins, side),
      isNull,
    );
    outs[2]['value'] = BigInt.from(92);
    expect(
      checkTrade(readRestrictedTx(buildRestrictedTx(ins, outs)), ins, side),
      contains('more than agreed'),
    );
  });
  test('anchor settlement requires live active chain evidence and burial', () {
    final e = {
      'ok': true,
      'anchor_height': 1,
      'anchor_status': 'ok',
      'poscertified': true,
      'anchordepth': 2,
    };
    expect(restrictedAnchorFinal(e, 2), isTrue);
    expect(restrictedAnchorFinal(e, 3), isFalse);
    expect(restrictedAnchorFinal({...e, 'on_active_chain': false}, 0), isFalse);
    expect(restrictedAnchorFinal({...e, 'posfinal': false}, 0), isFalse);
  });
}
