// phrase_check.dart: whether a value is a recovery phrase: BIP-39 English words, a length of 12, 15, 18,
// 21 or 24, and a checksum that matches. The earlier storage's older cipher has no integrity, so a value
// decrypted under a wrong key can come out as text; it is called a phrase only when it is one.

import 'package:crypto/crypto.dart';

import '../bip39_wordlist.dart';

final Map<String, int> _index = {for (var i = 0; i < kBip39Words.length; i++) kBip39Words[i]: i};

bool isValidPhrase(String phrase) {
  final words = phrase.trim().split(RegExp(r'\s+'));
  if (!const [12, 15, 18, 21, 24].contains(words.length)) return false;
  final bits = StringBuffer();
  for (final w in words) {
    final i = _index[w];
    if (i == null) return false;
    bits.write(i.toRadixString(2).padLeft(11, '0'));
  }
  final all = bits.toString();
  final checksumBits = all.length ~/ 33;
  final entropyBits = all.length - checksumBits;
  final entropy = [
    for (var i = 0; i < entropyBits; i += 8) int.parse(all.substring(i, i + 8), radix: 2),
  ];
  final hash = sha256.convert(entropy).bytes;
  final expected = hash.map((b) => b.toRadixString(2).padLeft(8, '0')).join().substring(0, checksumBits);
  return all.substring(entropyBits) == expected;
}
