import 'package:ambra/src/data/api_client.dart';
import 'package:ambra/src/data/price_service.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final json = <String, dynamic>{
    'SEQ': {'price': 2},
    'tBTC': {'price': 100000},
    'USDC': {'price': 1, 'alias_of': ''},
    'EURC': {'price': 1.1},
    'TSEQ': {'price': 2, 'alias_of': 'SEQ'},
    'SBTC': {'price': 100000, 'alias_of': 'tBTC'},
    'USDC.E': {'price': 1, 'alias_of': 'USDC'},
    'EURC.E': {'price': 1.1, 'alias_of': 'EURC'},
    'OTHER': 3,
    'USD': 1,
    'BTC': 100000,
    'BAD': {'price': -1},
  };

  test(
    'aliases remain priced but reference choices are unique market assets',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final service = PriceService(
        fetchPrices: () async => PriceFeed.parse(json),
      );
      addTearDown(service.dispose);
      await service.load();
      expect(service.refOptions(), [
        'USD',
        'BTC',
        'EURC',
        'OTHER',
        'SEQ',
        'USDC',
      ]);
      for (final entry in {
        'TSEQ': 2.0,
        'SBTC': 100000.0,
        'USDC.E': 1.0,
        'EURC.E': 1.1,
      }.entries) {
        expect(service.usdPrice(entry.key.toLowerCase()), entry.value);
        expect(service.refValue(entry.key, '100', 2), entry.value);
        expect(service.approx(entry.key, '100', 2), endsWith(' USD'));
        expect(
          service.atomsForRef(entry.key, entry.value, 2),
          BigInt.from(100),
        );
      }
    },
  );

  for (final alias in ['TSEQ', 'SBTC', 'USDC.E', 'EURC.E']) {
    test(
      'saved $alias still resolves without reappearing in the picker',
      () async {
        FlutterSecureStorage.setMockInitialValues({'ambra.refccy': alias});
        final service = PriceService(
          fetchPrices: () async => PriceFeed.parse(json),
        );
        addTearDown(service.dispose);
        await service.load();
        expect(service.ref, alias);
        expect(service.refOptions(), isNot(contains(alias)));
        expect(service.refValue(alias, '100', 2), 1);
        expect(service.approx(alias, '100', 2), '≈ 1.00 $alias');
      },
    );
  }

  test('failed refresh preserves prices and alias metadata together', () async {
    var fail = false;
    final service = PriceService(
      fetchPrices: () async {
        if (fail) throw Exception('offline');
        return PriceFeed.parse(json);
      },
    );
    addTearDown(service.dispose);
    await service.refreshPrices();
    fail = true;
    await service.refreshPrices();
    expect(service.usdPrice('SBTC'), 100000);
    expect(service.refOptions(), isNot(contains('SBTC')));
    fail = false;
    json['OTHER'] = {'price': 4, 'alias_of': 'SEQ'};
    await service.refreshPrices();
    expect(service.usdPrice('OTHER'), 4);
    expect(service.refOptions(), isNot(contains('OTHER')));
  });
}
