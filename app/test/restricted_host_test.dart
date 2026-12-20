import 'package:flutter_test/flutter_test.dart';
import 'package:ambra/src/data/openamp_service.dart';
import 'package:ambra/src/data/api_client.dart';
import 'package:ambra/src/data/config.dart';
import 'package:ambra/src/data/cross_courier.dart';
import 'package:ambra/src/data/restricted_host.dart';
import 'package:ambra/src/data/restricted_engine.dart';
import 'package:ambra/src/data/restricted_trade.dart';
import 'package:ambra/src/data/restricted_transaction.dart';

final asset = 'aa' * 32, key = 'bb' * 32;
final own = '01' * 32, maker = '02' * 32;

class Courier implements CrossCourier {
  Map<String, dynamic> coins = {
    'dvp_coins': [
      {'txid': maker, 'vout': 0},
    ],
  };
  int expires = 9999;
  @override
  Future<void> send(Map<String, dynamic> m) async {}
  @override
  Future<Map<String, dynamic>> recv(String type, {Duration? timeout}) async =>
      type == 'dvp_coins'
      ? coins
      : {
          'expires_at': expires,
          'user_sigs': {'0': 'aa'},
          'expiry_sig': 'bb',
        };
  @override
  Future<void> close() async {}
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class Rig {
  int generation = 0, signs = 0, broadcasts = 0, reads = 0;
  String mineKey = key, makerScript = '51';
  bool changeSigned = false, wrongAnswer = false;
  String? switchAt;
  final courier = Courier();
  late final host = AppRestrictedHost(
    (_, _) async => [],
    generation: () => generation,
    account: () => 'aid',
    localKey: () => key,
    readMnemonic: () async {
      reads++;
      return 'pinned';
    },
    publicKey: (m) {
      expect(m, 'pinned');
      return key;
    },
    readRates: () async => {
      'bitcoin': BigInt.from(100000000),
      'USDX': BigInt.from(200000000),
    },
    addressInfo: (_, _) async => EnclaveAddressInfo(
      address: '',
      scriptPubkey: '52',
      transferLeaf: '',
      transferControl: '',
      userPubkey: mineKey,
    ),
    receiveScript: (_) async => '53',
    scriptOf: (_) async => '54',
    clock: () => 1000,
    gatedScript: (_) async => '51',
    openCourier: (_) async => courier,
    readCoins: (m) async => [
      {
        'txid': own,
        'vout': 0,
        'asset': SeqAssets.policy,
        'value': '10000',
        'script': '53',
        'chain': 0,
        'index': 0,
      },
    ],
    signInputs: (m, hex, coins) async {
      expect(m, 'pinned');
      signs++;
      final tx = readRestrictedTx(hex);
      final stacks = [
        for (final i in tx['inputs'] as List)
          [if (coins.any((c) => c['txid'] == i['txid'])) 'aa'],
      ];
      final signed = restrictedWitnesses(hex, stacks);
      return changeSigned ? '03000000${signed.substring(8)}' : signed;
    },
    request: (url, body) async {
      if (switchAt != null && url.endsWith(switchAt!)) generation++;
      if (url.endsWith('/v1/assets/$asset')) return {'policy_pub': key};
      if (url.contains('/address?')) return {'script_pubkey': '51'};
      if (url.endsWith('/outspend/0')) return {'spent': false};
      if (url.endsWith('/tx/$maker')) {
        return {
          'vout': [
            {'asset': asset, 'value': '300', 'scriptpubkey': makerScript},
          ],
        };
      }
      if (url.endsWith('/tx/$own')) {
        return {
          'vout': [
            {'asset': SeqAssets.policy, 'value': '10000', 'scriptpubkey': '53'},
          ],
        };
      }
      if (url.endsWith('/blocks')) {
        return [
          {'mediantime': 1000},
        ];
      }
      if (url.endsWith('/v1/check')) return {'ok': true};
      if (url.endsWith('/v1/cosign')) {
        broadcasts++;
        return {
          'txid': wrongAnswer
              ? own
              : readRestrictedTx(body!['tx'] as String)['txid'],
        };
      }
      throw StateError(url);
    },
  );
  RestrictedChoice choice({bool gated = false}) => RestrictedChoice(
    RestrictedEntry(
      id: 'offer',
      kind: gated ? 'gated' : 'dvp',
      whole: !gated,
      rateNum: BigInt.from(5),
      rateDen: BigInt.from(3),
      minReceive: BigInt.one,
      maxReceive: BigInt.from(300),
      raw: {
        'pair': {'base_asset': asset, 'quote_asset': SeqAssets.policy},
        'trade_dir': 'SELL',
        'base_amount': '300',
        gated ? 'gated_order' : 'restricted': {
          'policy_server': Backend.openamp,
          'policy_x': key,
          'maker_aid': 'maker',
          'maker_recv_address': 'maker',
          'covenant_txid': maker,
          'covenant_vout': 0,
          'maker_prog': key,
          'rate_num': '5',
          'rate_den': '3',
          'expiry': 9000,
        },
      },
    ),
    BigInt.from(500),
    BigInt.from(300),
    SeqAssets.policy,
    BigInt.from(2400),
  );
  Future<String> take(RestrictedChoice c, {bool switchOnSave = false}) =>
      host.take(c, (_, _) async {
        if (switchOnSave) generation++;
      });
}

void main() {
  test('registration follows key changes and forget clears identity', () async {
    final registered = <String>[];
    final service = OpenAmpService.forTest(
      deriveKey: (m) => m,
      computeAid: (k) => 'aid-$k',
      registerKey: (k) async {
        registered.add(k);
        return 'aid-$k';
      },
    );
    await service.ensureRegistered('A');
    await service.ensureRegistered('A');
    expect(registered, ['A']);
    await service.ensureRegistered('B');
    expect(registered, ['A', 'B']);
    expect(service.xonly, 'B');
    expect(service.aid, 'aid-B');
    service.forget();
    expect(service.aid, isNull);
    expect(service.xonly, isNull);
    expect(service.assets, isEmpty);
    await service.ensureRegistered('B');
    expect(registered, ['A', 'B', 'B']);
    service.dispose();
  });

  test('movingFor matches both destination and trade assets', () async {
    final host = AppRestrictedHost(
      (_, _) async => [],
      receiveAddress: () async => 'ours',
      readMoves: () async => [
        {'asset': asset, 'address': 'ours', 'state': 'waiting'},
        {'asset': 'other', 'address': 'theirs', 'state': 'waiting'},
      ],
    );
    expect(
      await host.movingFor({
        'moveAssets': [asset],
      }),
      isTrue,
    );
    expect(
      await host.movingFor({
        'moveAssets': ['other'],
      }),
      isFalse,
    );
  });
  test('gated capability follows supplied script verifier', () async {
    expect(AppRestrictedHost((_, _) async => []).supportsGated, isFalse);
    final r = Rig();
    expect(r.host.supportsGated, isTrue);
    final row = r.choice(gated: true).entry.raw;
    row['_verified'] = true;
    (row['gated_order'] as Map).addAll(<String, Object>{
      'asset_a': reverseAsset(asset),
      'asset_b': reverseAsset(SeqAssets.policy),
    });
    expect(
      restrictedEntries(
        [row],
        payAsset: SeqAssets.policy,
        receiveAsset: asset,
        supportsGated: false,
      ),
      isEmpty,
    );
    expect(
      restrictedEntries(
        [row],
        payAsset: SeqAssets.policy,
        receiveAsset: asset,
        supportsGated: true,
      ),
      hasLength(1),
    );
    await r.take(r.choice(gated: true));
    expect(r.broadcasts, 1);
  });

  test('ticker feed and 1200 vB at 2 reference atoms per vB', () async {
    final r = Rig();
    expect(await r.host.fee(SeqAssets.policy), BigInt.from(2400));
    final usd =
        '2a515539da5e6a60caa7766ecd65bac0c10d15717ddd2088844ba58f4d04b9de';
    expect(await r.host.fee(usd), BigInt.from(1200));
    expect(await r.host.feeAsset(SeqAssets.policy, asset), SeqAssets.policy);
  });
  test('real host signs and broadcasts with one mnemonic read', () async {
    final r = Rig();
    await r.take(r.choice());
    expect(r.signs, 1);
    expect(r.broadcasts, 1);
    expect(r.reads, 1);
  });
  test('account key mismatch refuses before signing', () async {
    final r = Rig()..mineKey = own;
    await expectLater(
      r.take(r.choice()),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('account belongs to another wallet'),
        ),
      ),
    );
    expect(r.signs, 0);
    expect(r.broadcasts, 0);
  });
  for (final boundary in ['/v1/check', '/v1/assets/$asset']) {
    test('wallet switch at $boundary refuses before signing', () async {
      final r = Rig()..switchAt = boundary;
      await expectLater(
        r.take(r.choice()),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('Wallet changed'),
          ),
        ),
      );
      expect(r.signs, 0);
      expect(r.broadcasts, 0);
    });
  }
  test('wallet switch during durable save prevents broadcast', () async {
    final r = Rig();
    await expectLater(
      r.take(r.choice(), switchOnSave: true),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('Wallet changed'),
        ),
      ),
    );
    expect(r.broadcasts, 0);
  });
  test('only never substitutes another wallet coin', () async {
    final r = Rig(), c = Rig().choice();
    c.only = [
      {'asset': SeqAssets.policy, 'txid': maker, 'vout': 0},
    ];
    await expectLater(
      r.take(c),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('not enough on hand'),
        ),
      ),
    );
    expect(r.signs, 0);
  });
  test('maker cannot name an unoffered wallet coin', () async {
    final r = Rig();
    r.courier.coins = {
      'dvp_coins': [
        {'txid': own, 'vout': 0},
      ],
    };
    await expectLater(
      r.take(r.choice()),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('maker named our coin'),
        ),
      ),
    );
    expect(r.signs, 0);
  });
  test('wrong maker script refuses before signing', () async {
    final r = Rig()..makerScript = '55';
    await expectLater(
      r.take(r.choice()),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('wrong maker coins'),
        ),
      ),
    );
    expect(r.signs, 0);
  });
  test('changed signed txid never broadcasts', () async {
    final r = Rig()..changeSigned = true;
    await expectLater(
      r.take(r.choice()),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('transaction'),
        ),
      ),
    );
    expect(r.broadcasts, 0);
  });
  test('cosign must answer with this transaction', () async {
    final r = Rig()..wrongAnswer = true;
    await expectLater(
      r.take(r.choice()),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('broadcast response'),
        ),
      ),
    );
    expect(r.broadcasts, 1);
  });
  test('expired maker signatures never broadcast', () async {
    final r = Rig();
    r.courier.expires = 999;
    await expectLater(
      r.take(r.choice()),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('maker signatures expired'),
        ),
      ),
    );
    expect(r.broadcasts, 0);
  });
  for (final wrongScript in [true, false]) {
    test(
      'gated order checks ${wrongScript ? 'script' : 'expiry'} before signing',
      () async {
        final r = Rig(), c = Rig().choice(gated: true);
        if (wrongScript) {
          r.makerScript = '55';
        } else {
          (c.entry.raw['gated_order'] as Map)['expiry'] = 999;
        }
        await expectLater(
          r.take(c),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains(wrongScript ? 'order script' : 'order expired'),
            ),
          ),
        );
        expect(r.signs, 0);
        expect(r.broadcasts, 0);
      },
    );
  }
}
