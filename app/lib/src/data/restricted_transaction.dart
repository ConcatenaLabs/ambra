import 'package:crypto/crypto.dart';
import 'restricted_trade.dart';

List<int> tradeHexBytes(String s) {
  if (s.length.isOdd || !RegExp(r'^[0-9a-fA-F]*$').hasMatch(s)) {
    throw const FormatException('Invalid transaction hex');
  }
  return [
    for (var i = 0; i < s.length; i += 2)
      int.parse(s.substring(i, i + 2), radix: 16),
  ];
}

String tradeHex(List<int> b) =>
    b.map((v) => v.toRadixString(16).padLeft(2, '0')).join();
List<int> _le(int n, int size) => [
  for (var i = 0; i < size; i++) (n >> (8 * i)) & 255,
];
List<int> _vi(int n) => n < 253
    ? [n]
    : n <= 65535
    ? [253, ..._le(n, 2)]
    : [254, ..._le(n, 4)];
List<int> _vb(List<int> b) => [..._vi(b.length), ...b];
List<int> _out(Map o) => [
  1,
  ...tradeHexBytes('${o['asset']}').reversed,
  1,
  ...[
    for (var i = 7; i >= 0; i--)
      ((restrictedBig(o['value']) >> (i * 8)) & BigInt.from(255)).toInt(),
  ],
  0,
  ..._vb(tradeHexBytes('${o['script']}')),
];
String buildRestrictedTx(List<Map> inputs, List<Map> outputs) => tradeHex([
  ..._le(2, 4),
  0,
  ..._vi(inputs.length),
  for (final i in inputs) ...[
    ...tradeHexBytes('${i['txid']}').reversed,
    ..._le(i['vout'] as int, 4),
    0,
    ..._le(0xffffffff, 4),
  ],
  ..._vi(outputs.length),
  for (final o in outputs) ..._out(o),
  ..._le(0, 4),
]);

/// Deliberately accepts only the explicit, non-issuance transactions this trade builds.
Map<String, dynamic> readRestrictedTx(String hex) {
  final b = tradeHexBytes(hex);
  var at = 0;
  List<int> read(int n) {
    if (n < 0 || at + n > b.length) {
      throw const FormatException('Truncated transaction');
    }
    final v = b.sublist(at, at + n);
    at += n;
    return v;
  }

  int le(int n) {
    final v = read(n);
    var x = 0;
    for (var i = 0; i < n; i++) {
      x |= v[i] << (8 * i);
    }
    return x;
  }

  int vi() {
    final n = le(1);
    return n < 253
        ? n
        : le(
            n == 253
                ? 2
                : n == 254
                ? 4
                : 8,
          );
  }

  List<int> vb() => read(vi());
  final version = le(4), flag = le(1);
  if (flag > 1) throw const FormatException('Unsupported transaction flags');
  final inputs = <Map<String, dynamic>>[];
  final count = vi();
  if (count > 10000) throw const FormatException('Too many inputs');
  for (var i = 0; i < count; i++) {
    final txid = tradeHex(read(32).reversed.toList()), vout = le(4);
    if (vout & 0xc0000000 != 0) {
      throw const FormatException('Unexpected issuance or peg-in');
    }
    final script = tradeHex(vb()), seq = le(4);
    inputs.add({
      'txid': txid,
      'vout': vout,
      'script': script,
      'sequence': seq,
      'witness': <String>[],
    });
  }
  final outputs = <Map<String, dynamic>>[];
  final nout = vi();
  if (nout > 10000) throw const FormatException('Too many outputs');
  for (var i = 0; i < nout; i++) {
    if (le(1) != 1) throw const FormatException('Confidential asset');
    final asset = tradeHex(read(32).reversed.toList());
    if (le(1) != 1) throw const FormatException('Confidential amount');
    var value = BigInt.zero;
    for (final n in read(8)) {
      value = (value << 8) + BigInt.from(n);
    }
    if (le(1) != 0) throw const FormatException('Confidential nonce');
    outputs.add({
      'asset': asset,
      'value': value,
      'script': tradeHex(vb()),
      'nonce': '',
    });
  }
  final locktime = le(4), bodyEnd = at;
  if (flag == 1) {
    for (final i in inputs) {
      if (vb().isNotEmpty || vb().isNotEmpty) {
        throw const FormatException('Unexpected issuance witness');
      }
      final n = vi();
      final stack = <String>[];
      for (var j = 0; j < n; j++) {
        stack.add(tradeHex(vb()));
      }
      i['witness'] = stack;
      if (vi() != 0) throw const FormatException('Unexpected peg-in witness');
    }
    for (final _ in outputs) {
      if (vb().isNotEmpty || vb().isNotEmpty) {
        throw const FormatException('Unexpected output proof');
      }
    }
  }
  if (at != b.length) throw const FormatException('Trailing transaction bytes');
  final plain = [...b.sublist(0, 4), 0, ...b.sublist(5, bodyEnd)];
  final txid = tradeHex(
    sha256.convert(sha256.convert(plain).bytes).bytes.reversed.toList(),
  );
  return {
    'version': version,
    'locktime': locktime,
    'inputs': inputs,
    'outputs': outputs,
    'txid': txid,
    'bodyEnd': bodyEnd,
  };
}

String restrictedWitnesses(String hex, List<List<String>> stacks) {
  final tx = readRestrictedTx(hex), b = tradeHexBytes(hex);
  return tradeHex([
    ...b.sublist(0, 4),
    1,
    ...b.sublist(5, tx['bodyEnd'] as int),
    for (final stack in stacks) ...[
      0,
      0,
      ..._vi(stack.length),
      for (final s in stack) ..._vb(tradeHexBytes(s)),
      0,
    ],
    for (final _ in tx['outputs'] as List) ...[0, 0],
  ]);
}

void checkRestrictedSigned(String before, String after, Set<int> allowed) {
  final a = readRestrictedTx(before), b = readRestrictedTx(after);
  if (a['txid'] != b['txid']) {
    throw StateError('refused: the signer changed the transaction');
  }
  final ai = a['inputs'] as List, bi = b['inputs'] as List;
  for (var i = 0; i < ai.length; i++) {
    final old = (ai[i]['witness'] as List).join(','),
        fresh = (bi[i]['witness'] as List).join(',');
    if ((!allowed.contains(i) && old != fresh) ||
        (allowed.contains(i) && fresh.isEmpty)) {
      throw StateError('refused: unexpected signature at input $i');
    }
  }
}
