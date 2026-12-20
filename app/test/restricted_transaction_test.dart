import 'package:flutter_test/flutter_test.dart';
import 'package:ambra/src/data/restricted_transaction.dart';

void main() {
  final plain = buildRestrictedTx(
    [
      {'txid': '01' * 32, 'vout': 0},
    ],
    [
      {'asset': '02' * 32, 'value': BigInt.one, 'script': '51'},
    ],
  );
  for (final entry in {
    'issuance': (41, 128),
    'peg-in': (41, 64),
    'asset': (48, 10),
    'value': (81, 8),
    'nonce': (90, 2),
  }.entries) {
    test('rejects ${entry.key}', () {
      final b = tradeHexBytes(plain);
      b[entry.value.$1] = entry.value.$2;
      expect(() => readRestrictedTx(tradeHex(b)), throwsFormatException);
    });
  }
  test(
    'rejects trailing bytes',
    () => expect(() => readRestrictedTx('${plain}00'), throwsFormatException),
  );
  test('rejects each non-empty proof', () {
    final signed = restrictedWitnesses(plain, [[]]);
    final end = readRestrictedTx(plain)['bodyEnd'] as int;
    for (final offset in [0, 1, 4, 5]) {
      final b = tradeHexBytes(signed);
      b[end + offset] = 1;
      b.insert(end + offset + 1, 42);
      expect(() => readRestrictedTx(tradeHex(b)), throwsFormatException);
    }
  });
}
