/// What the approval of a site's transaction says: the extension's `src/psetscope.js`, which the
/// web wallet's page channel vendors too, so every Sequentia wallet says the same thing for the
/// same transaction (the extension's `doc/PROVIDER.md`, `signPset`).
///
/// The facts come from the kit, never from here: `site_pset_scope` (ambra_core `api/site.rs`, the
/// kit's `Wollet::signing_scope`) reads the transaction the signer will sign, witnesses aside, and
/// the wallet's own records (its coins by outpoint, its scripts), refuses what the wallet does not
/// sign with a code, and answers what each of the wallet's signatures covers. `site_sign_pset`
/// signs only that. This file puts the wallets' words on the kit's answer and on its refusal codes.
/// Its words carry none of default mode's developer words ([forbiddenIn]): an input is "a coin it
/// spends", an output "a payment".
///
/// Pure: no Flutter, no native code.
library;

/// The refusal of a PSET that gives no transaction.
const kPsetUnreadable = 'this wallet cannot read that transaction, so it signs nothing';

/// An integer's digits in threes with plain spaces (deterministic across locales, exact).
String groupDigits(Object n) {
  final s = '$n';
  final neg = s.startsWith('-');
  final d = neg ? s.substring(1) : s;
  if (!RegExp(r'^\d+$').hasMatch(d)) return s;
  final b = StringBuffer();
  for (var i = 0; i < d.length; i++) {
    if (i > 0 && (d.length - i) % 3 == 0) b.write(' ');
    b.write(d[i]);
  }
  return '${neg ? '-' : ''}$b';
}

bool _isDataScript(Object? script) => script is String && RegExp(r'^6a([0-9a-f]{2})*$', caseSensitive: false).hasMatch(script);

String? _readableAddress(Object? script, String? Function(String script)? address) {
  if (script is! String || script.isEmpty || address == null) return null;
  final a = address(script);
  if (a == null || a.isEmpty || a.startsWith('the script ')) return null;
  return a;
}

BigInt _big(Object? v) => BigInt.parse('$v');

/// The words of a site's transaction approval (the extension's `SCOPE_WORDS`).
class ScopeWords {
  static const signature = 'Your signature';
  static const coin = 'Your coin it spends';
  static const payment = 'The one payment it covers';
  static const paymentAll = 'Payment';
  static const dataOutput = 'Data';
  static const toYou = 'to this wallet';
  static String to(String address) => 'to $address';
  static const toUnreadable = 'to an address this wallet cannot read';
  static const toUnspendable = 'to an unspendable data record (cannot be spent)';
  static const hiddenAmount = 'a hidden amount (amount and asset cannot be read)';
  static String unreadableAssetAmount(String atoms) => '${groupDigits(atoms)} of the smallest units of an asset this wallet cannot read';
  static const dataRecord = 'data record (no coins)';
  static const feePayment = 'network fee';
  static const note = 'Note';
  static const youSend = 'You send';
  static const youReceive = 'You receive';
  static const fee = 'Network fee';
  static String feeOf(String amount) => '$amount for the whole transaction; what your coins pay of it is in You send';
  static String feeOfReceive(String amount) =>
      '$amount for the whole transaction; what your coins pay of it comes out of what you receive (You receive is already net of it)';
  static String feeOfOther(String amount) => '$amount for the whole transaction; none of it comes out of your balance';
  static String feeInPayment(String amount) => '$amount in the one payment your signature covers; whoever completes the transaction can add more';
  static const counts = 'What you send and receive here counts only what all of your signatures cover.';
  static const feeFree = 'not covered by your signature: whoever completes the transaction sets it';
  static const feeNone = 'none: this transaction pays no network fee';
  static String staysValid(String? ticker) =>
      'It stays valid until this coin is spent: to cancel the order, send all ${ticker != null ? 'your $ticker' : 'of that asset'} to yourself, which spends this coin too.';
  static const hidden =
      'A hidden payment to this wallet is not counted: whoever built this transaction can make it one this wallet can never read or spend.';
  static String issues(String what) => 'Another coin in this transaction creates $what; none of yours are used for it.';
  static String unnamed(String atoms, String asset) =>
      '${groupDigits(atoms)} of the smallest units of an asset this wallet has no name for (${asset.substring(0, asset.length < 8 ? asset.length : 8)}…)';
  static String unnamedAsset(String asset) => 'an asset this wallet has no name for (${asset.substring(0, asset.length < 8 ? asset.length : 8)}…)';
  static String lockBlocks(int n, String coin) => 'This transaction cannot confirm until $n ${n == 1 ? 'block' : 'blocks'} after your coin of $coin confirmed.';
  static String lockTime(String span, String coin) => 'This transaction cannot confirm until about $span after your coin of $coin confirmed.';
  static String lockHeight(int h) => 'It cannot be confirmed until after block $h.';
  static String lockUntil(String iso) => 'It cannot be confirmed until after $iso.';

  /// Every fixed sentence and a sample of each worded one, for the forbidden-words check.
  static List<String> all() => [
    signature, coin, payment, paymentAll, dataOutput, toYou, to('tb1q…'), toUnreadable, toUnspendable, hiddenAmount,
    unreadableAssetAmount('1000'), dataRecord, feePayment, note, youSend, youReceive, fee, feeOf('1 GOLD'), feeOfReceive('1 GOLD'),
    feeOfOther('1 GOLD'), feeInPayment('1 GOLD'), counts, feeFree, feeNone, staysValid('GOLD'), staysValid(null), hidden,
    issues('5 GOLD'), unnamed('1000', 'ab' * 32), unnamedAsset('ab' * 32), lockBlocks(1, '1 GOLD'), lockBlocks(144, '1 GOLD'),
    lockTime('2 hours', '1 GOLD'), lockHeight(100), lockUntil('2027-01-01 00:00:00 UTC'),
    for (final s in [
      {'output': 0, 'thisInputOnly': true},
      {'output': 0, 'thisInputOnly': false},
      {'output': null, 'thisInputOnly': true},
    ])
      scopeWords(s),
  ];
}

/// What one signature narrower than "all" leaves free.
String scopeWords(Map s) {
  if (s['output'] != null && s['thisInputOnly'] == true) {
    return 'covers only this coin and this one payment. Everything else in the transaction can still change after you sign: other coins and payments can be added, removed or replaced.';
  }
  if (s['output'] != null) {
    return 'covers every coin in the transaction but only this one payment. The other payments can still change after you sign.';
  }
  return 'covers every payment but only this coin. Other coins can be added to the transaction or taken out after you sign.';
}

/// The approval's rows for the kit's signing scope (`site_pset_scope`'s answer, decoded).
///
///   amount(atoms, asset) -> "1.5 GOLD": the wallet's own formatting
///   address(scriptHex)   -> an address, or null
///   ticker(asset)        -> "GOLD": the asset's name in the wallet's own record, or null when the
///                           wallet has no record of it
///
/// Every amount is absolute. You send is everything that leaves the wallet, its part of the fee
/// included; the fee row states the transaction's fee in its asset.
List<(String, String)> approvalLines(
  Map<String, dynamic> scope, {
  required String Function(String atoms, String asset) amount,
  String? Function(String script)? address,
  String? Function(String asset)? ticker,
}) {
  final rows = <(String, String)>[];
  final outputs = [for (final o in (scope['outputs'] as List?) ?? const []) o as Map];
  final byIndex = {for (final o in outputs) o['index']: o};
  final covered = {...((scope['covered'] as List?) ?? const [])};
  final signed = [for (final s in (scope['signed'] as List?) ?? const []) s as Map];
  // The asset's name, or null when the wallet has no record of it.
  String? nameOf(String asset) {
    final t = ticker?.call(asset);
    return t == null || t.isEmpty ? null : t;
  }

  // An amount in the wallet's own words, or, for an asset with no name, in its smallest units and
  // said so.
  String units(Object atoms, String asset) => nameOf(asset) != null ? amount('$atoms', asset) : ScopeWords.unnamed('$atoms', asset);
  String toOther(Map o) {
    if (_isDataScript(o['script'])) return ScopeWords.toUnspendable;
    final a = _readableAddress(o['script'], address);
    return a != null ? ScopeWords.to(a) : ScopeWords.toUnreadable;
  }

  bool isZeroData(Map o) => _isDataScript(o['script']) && o['asset'] != null && o['value'] != null && _big(o['value']) == BigInt.zero;

  for (final s in signed) {
    if (s['sighash'] != 1) {
      rows.add((ScopeWords.signature, scopeWords(s)));
      rows.add((ScopeWords.coin, units(s['value'], '${s['asset']}')));
      if (s['output'] != null) {
        final o = byIndex[s['output']];
        if (o != null) {
          if (o['fee'] != true && o['mine'] != true && o['hiddenToWallet'] != true && isZeroData(o)) {
            rows.add((ScopeWords.payment, ScopeWords.dataRecord));
          } else {
            final what = o['asset'] != null && o['value'] != null ? units(o['value'], '${o['asset']}') : 'a hidden amount';
            final to = o['fee'] == true
                ? ScopeWords.feePayment
                : (o['mine'] == true || o['hiddenToWallet'] == true)
                ? ScopeWords.toYou
                : toOther(o);
            rows.add((ScopeWords.payment, '$what $to'));
          }
        }
      }
      if (s['thisInputOnly'] == true) rows.add((ScopeWords.note, ScopeWords.staysValid(nameOf('${s['asset']}'))));
    }
    // A relative lock on the coin: every signature on it commits to its sequence.
    final lock = s['relativeLock'];
    if (lock is Map && lock['blocks'] != null) {
      rows.add((ScopeWords.note, ScopeWords.lockBlocks((lock['blocks'] as num).toInt(), units(s['value'], '${s['asset']}'))));
    }
    if (lock is Map && lock['seconds'] != null) {
      rows.add((ScopeWords.note, ScopeWords.lockTime(_span((lock['seconds'] as num).toInt()), units(s['value'], '${s['asset']}'))));
    }
  }
  if (signed.any((s) => s['sighash'] != 1)) rows.add((ScopeWords.note, ScopeWords.counts));

  // What leaves the wallet and what reaches it, each in its asset, as the kit counts them: whatever
  // the wallet's coins pay of the fee is in what leaves it (or already taken out of what it
  // receives). The fee rows say the fee the signatures cover, one row per asset, and never guess
  // who paid it.
  final balance = (scope['balance'] as Map?) ?? const {};
  final deltas = [
    for (final e in balance.entries)
      if (_big(e.value) != BigInt.zero) ('${e.key}', _big(e.value)),
  ];
  final deltaByAsset = {for (final (a, v) in deltas) a: v};
  for (final (a, v) in deltas) {
    if (v < BigInt.zero) rows.add((ScopeWords.youSend, units(-v, a)));
  }
  for (final (a, v) in deltas) {
    if (v > BigInt.zero) rows.add((ScopeWords.youReceive, units(v, a)));
  }

  final coversAll = scope['coversAllOutputs'] == true;
  // When every output is covered, each covered payment that neither returns to this wallet nor pays
  // the fee, with its amount, asset and address.
  if (coversAll) {
    for (final o in outputs) {
      if (!covered.contains(o['index']) || o['fee'] == true || o['mine'] == true || o['hiddenToWallet'] == true) continue;
      if (isZeroData(o)) {
        rows.add((ScopeWords.dataOutput, ScopeWords.dataRecord));
        continue;
      }
      final asset = o['asset'] == null ? null : '${o['asset']}';
      final String what;
      if (asset != null && o['value'] != null) {
        what = units(o['value'], asset);
      } else if (asset != null) {
        what = 'a hidden amount of ${nameOf(asset) ?? ScopeWords.unnamedAsset(asset)}';
      } else if (o['value'] != null) {
        what = ScopeWords.unreadableAssetAmount('${o['value']}');
      } else {
        what = ScopeWords.hiddenAmount;
      }
      rows.add((ScopeWords.paymentAll, '$what ${toOther(o)}'));
    }
  }

  // No fee output among those covered: none at all when the signatures cover every output (nobody
  // can add one), otherwise whoever completes the transaction sets it.
  final fees = [for (final f in (scope['fees'] as List?) ?? const []) f as Map];
  if (fees.isEmpty) rows.add((ScopeWords.fee, coversAll ? ScopeWords.feeNone : ScopeWords.feeFree));
  for (final f in fees) {
    final asset = '${f['asset']}';
    final amt = units(f['value'], asset);
    final String line;
    if (!coversAll) {
      line = ScopeWords.feeInPayment(amt);
    } else {
      final d = deltaByAsset[asset] ?? BigInt.zero;
      line = d < BigInt.zero ? ScopeWords.feeOf(amt) : (d > BigInt.zero ? ScopeWords.feeOfReceive(amt) : ScopeWords.feeOfOther(amt));
    }
    rows.add((ScopeWords.fee, line));
  }

  // Notes only on what the signatures commit to.
  if (outputs.any((o) => o['hiddenToWallet'] == true && covered.contains(o['index']))) rows.add((ScopeWords.note, ScopeWords.hidden));
  for (final i in [for (final i in (scope['issuances'] as List?) ?? const []) i as Map]) {
    final asset = '${i['asset']}';
    final what = i['amount'] != null ? units(i['amount'], asset) : 'a hidden amount of ${nameOf(asset) ?? ScopeWords.unnamedAsset(asset)}';
    final token = i['tokenAmount'] != null && '${i['tokenAmount']}' != '0' ? ' and ${units(i['tokenAmount'], '${i['token']}')}' : '';
    rows.add((ScopeWords.note, ScopeWords.issues('$what$token')));
  }
  // A lock time is a delay only when a node enforces it: when every signature commits to a sequence
  // that is not final (the kit's lockTimeBinds). Otherwise nothing is said about it.
  final lockTime = (scope['lockTime'] as num?)?.toInt() ?? 0;
  if (lockTime != 0 && scope['lockTimeBinds'] == true) {
    rows.add((
      ScopeWords.note,
      lockTime < 500000000
          ? ScopeWords.lockHeight(lockTime)
          : ScopeWords.lockUntil(DateTime.fromMillisecondsSinceEpoch(lockTime * 1000, isUtc: true)
                .toIso8601String()
                .replaceFirst('T', ' ')
                .replaceFirst(RegExp(r'\.\d+Z$'), ' UTC')),
    ));
  }
  return rows;
}

/// A relative lock's span in plain words, rounded.
String _span(int seconds) {
  final m = (seconds / 60).round();
  if (m < 120) return '$m ${m == 1 ? 'minute' : 'minutes'}';
  final h = (seconds / 3600).round();
  if (h < 48) return '$h hours';
  return '${(seconds / 86400).round()} days';
}

/// The request's `allowSighash` as the kit takes it: a list of names.
List<String> allowList(Object? allowSighash) {
  if (allowSighash == null || allowSighash == '') return const [];
  return allowSighash is List ? [for (final a in allowSighash) '$a'] : ['$allowSighash'];
}

/// The wallets' words for the kit's refusal codes (`refusal` as the core gives it: { code, input,
/// sighash, sighashName, name, message }): what a site is told when the wallet signs nothing.
String refusalWords(Object? refusal) {
  final r = refusal is Map ? refusal : const {};
  final i = r['input'], name = r['sighashName'];
  final at = 'input $i asks for a signature with hash type $name';
  switch (r['code']) {
    case 'unreadable':
      return kPsetUnreadable;
    case 'no-own-input':
      return 'this wallet holds none of the inputs in that transaction';
    case 'coin-not-held':
      return 'input $i spends a coin of this wallet that it does not hold unspent; it signs only coins it holds';
    case 'witness-utxo-mismatch':
      return 'input $i describes this wallet\'s coin differently from the coin the wallet holds; it signs nothing';
    case 'issuance-on-own-coin':
      return 'input $i would issue an asset with this wallet\'s coin; this wallet does not sign that for a site';
    case 'pegin-on-own-coin':
      return 'input $i claims this wallet\'s coin is a peg-in; it signs nothing';
    case 'sighash-covers-no-output':
      return '$at: it would cover none of the outputs, so anyone could send the coin anywhere; this wallet never signs that';
    case 'sighash-no-output-at-index':
      return '$at, and the transaction has no output $i: the signature would cover no output; this wallet never signs that';
    case 'sighash-not-allowed':
      return '$at, which the site did not declare (allowSighash: "$name")';
    case 'sighash-rangeproof-flag':
      return '$at (the rangeproof flag), which this wallet does not sign with';
    case 'sighash-unsupported':
      return '$at, which this wallet does not sign with';
    case 'sighash-name-covers-no-output':
      return 'allowSighash: "${r['name']}" covers no output, and this wallet never signs it';
    case 'sighash-name-unknown':
      return 'allowSighash: "${r['name']}" is not a hash type name (all, single, all|anyonecanpay, single|anyonecanpay)';
    case 'fee-not-explicit':
      return 'output $i is a network fee whose amount this wallet cannot read; it signs nothing';
    case 'digest-mismatch':
      return 'the transaction is not the one shown; nothing was signed';
    case 'not-all-signed':
      return 'this wallet could not sign every coin it showed; nothing was signed';
    default:
      final m = r['message'];
      return m is String && m.isNotEmpty ? m : kPsetUnreadable;
  }
}
