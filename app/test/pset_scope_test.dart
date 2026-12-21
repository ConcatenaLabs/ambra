// The approval's words for the kit's signing scope (data/pset_scope.dart): the extension's
// test/psetscope.test.mjs, case for case, so Ambra says what the extension and the web wallet say
// for the same transaction. The facts and the refusals are the kit's (ambra_core api/site.rs, its
// Rust tests read and sign real PSET bytes); here, that the rows say what the scope says and only
// that: absolute amounts, a fee row per asset, notes only on what the signatures cover, and none of
// default mode's developer words.
import 'package:ambra/src/data/pset_scope.dart';
import 'package:ambra/src/data/user_trade.dart' show forbiddenIn;
import 'package:flutter_test/flutter_test.dart';

final g = 'a' * 64, u = 'b' * 64, z = 'c' * 64;
// Q's real name, given by its owner or the registry, is the start of its id and an ellipsis.
final q = 'abcdef12'.padRight(64, '0');
final names = {g: 'GOLD', u: 'USDX', q: 'abcdef12…'};
String? ticker(String h) => names[h];

/// Eight decimals, trailing zeros dropped: the test's own formatting of a named asset.
String dec(String atoms) {
  final v = BigInt.parse(atoms);
  final one = BigInt.from(10).pow(8);
  final frac = (v % one).toString().padLeft(8, '0').replaceFirst(RegExp(r'0+$'), '');
  return frac.isEmpty ? '${v ~/ one}' : '${v ~/ one}.$frac';
}

String amount(String atoms, String h) => '${names[h] != null ? dec(atoms) : atoms} ${names[h] ?? '${h.substring(0, 8)}…'}';
String? address(String s) => 'addr:${s.substring(0, s.length < 6 ? s.length : 6)}';

Map<String, dynamic> out(int index, [Map<String, dynamic> o = const {}]) => {
  'index': index,
  'script': '0014${'$index' * 4}',
  'mine': false,
  'hiddenToWallet': false,
  'fee': false,
  'asset': g,
  'value': '0',
  ...o,
};
Map<String, dynamic> coin([Map<String, dynamic> o = const {}]) => {
  'index': 0,
  'outpoint': 'x:0',
  'asset': g,
  'value': '1000000000',
  'sighash': 1,
  'sighashName': 'all',
  'output': null,
  'thisInputOnly': false,
  'sequence': 0xffffffff,
  'relativeLock': null,
  ...o,
};
Map<String, dynamic> scope([Map<String, dynamic> o = const {}]) => {
  'signedTxid': 't',
  'lockTime': 0,
  'lockTimeBinds': false,
  'digest': 'd',
  'signed': [],
  'outputs': [],
  'covered': [],
  'balance': {},
  'coversAllOutputs': true,
  'fees': [],
  'coversAllInputs': true,
  'issuances': [],
  ...o,
};
List<(String, String)> rows(Map<String, dynamic> s) => approvalLines(s, amount: amount, address: address, ticker: ticker);
String fee(String a) => ScopeWords.feeOf(a);

void main() {
  test('all: everything that leaves the wallet, covered non-wallet payment, without a minus; the fee stated, never who paid it', () {
    final s = scope({
      'signed': [coin()],
      'outputs': [out(0, {'value': '300000000'}), out(1, {'mine': true, 'value': '699900000'}), out(2, {'fee': true, 'script': '', 'value': '100000'})],
      'covered': [0, 1, 2],
      'balance': {g: '-300100000'},
      'fees': [
        {'asset': g, 'value': '100000'},
      ],
    });
    expect(rows(s), [
      ('You send', '3.001 GOLD'),
      ('Payment', '3 GOLD to addr:001400'),
      ('Network fee', '0.001 GOLD for the whole transaction; what your coins pay of it is in You send'),
    ]);
  });

  test('every fee the kit totals is shown, one row per asset, matching wallet balance direction', () {
    final s = scope({
      'signed': [coin()],
      'covered': [0, 1, 2],
      'balance': {g: '-300300000'},
      'fees': [
        {'asset': g, 'value': '300000'},
        {'asset': u, 'value': '7'},
      ],
    });
    expect(rows(s).where((r) => r.$1 == 'Network fee').toList(), [
      ('Network fee', fee('0.003 GOLD')),
      ('Network fee', ScopeWords.feeOfOther('0.00000007 USDX')),
    ]);
  });

  test('a resting order: the coin, the one payment, how long it stays valid and how to cancel it', () {
    final c = coin({'sighash': 0x83, 'sighashName': 'single|anyonecanpay', 'output': 0, 'thisInputOnly': true});
    final s = scope({
      'signed': [c],
      'outputs': [out(0, {'mine': true, 'asset': u, 'value': '500000000'})],
      'covered': [0],
      'balance': {g: '-1000000000', u: '500000000'},
      'coversAllOutputs': false,
      'coversAllInputs': false,
    });
    expect(rows(s), [
      ('Your signature', scopeWords(c)),
      ('Your coin it spends', '10 GOLD'),
      ('The one payment it covers', '5 USDX to this wallet'),
      ('Note', 'It stays valid until this coin is spent: to cancel the order, send all your GOLD to yourself, which spends this coin too.'),
      ('Note', ScopeWords.counts),
      ('You send', '10 GOLD'),
      ('You receive', '5 USDX'),
      ('Network fee', ScopeWords.feeFree),
    ]);
    expect(scopeWords(c), startsWith('covers only this coin and this one payment'));
  });

  test('a fee output the one covered payment is: that fee, and never "for the whole transaction"', () {
    final s = scope({
      'signed': [coin({'sighash': 0x03, 'output': 0})],
      'outputs': [out(0, {'fee': true, 'script': '', 'value': '100000'})],
      'covered': [0],
      'coversAllOutputs': false,
      'fees': [
        {'asset': g, 'value': '100000'},
      ],
      'balance': {g: '-1000000000'},
    });
    expect(rows(s).where((r) => r.$1 == 'Network fee').toList(), [('Network fee', ScopeWords.feeInPayment('0.001 GOLD'))]);
    expect(rows(s).any((r) => r.$2.contains('whole transaction')), isFalse);
    expect(rows(s), contains(('The one payment it covers', '0.001 GOLD network fee')));
  });

  test('single and all|anyonecanpay say what stays free', () {
    expect(scopeWords({'output': 1, 'thisInputOnly': false}), contains('every coin in the transaction but only this one payment'));
    expect(scopeWords({'output': null, 'thisInputOnly': true}), contains('every payment but only this coin'));
  });

  test('a hidden payment is noted only when the signatures cover it', () {
    final hidden = {'mine': false, 'hiddenToWallet': true, 'asset': null, 'value': null};
    final covered = scope({
      'signed': [coin()],
      'outputs': [out(0, hidden)],
      'covered': [0],
      'balance': {g: '-1'},
    });
    expect(rows(covered).last, ('Note', ScopeWords.hidden));
    final free = scope({
      'signed': [coin({'sighash': 0x83, 'output': 1, 'thisInputOnly': true})],
      'outputs': [out(0, hidden), out(1)],
      'covered': [1],
      'coversAllOutputs': false,
      'coversAllInputs': false,
      'balance': {g: '-1'},
    });
    expect(rows(free).any((r) => r.$2 == ScopeWords.hidden), isFalse);
  });

  test('an issuance the kit reports (only under a signature that covers it) shows its asset and amount', () {
    final s = scope({
      'signed': [coin()],
      'balance': {g: '-1'},
      'issuances': [
        {'index': 1, 'asset': g, 'amount': '5000000000', 'token': u, 'tokenAmount': '0', 'reissuance': true},
      ],
    });
    expect(rows(s).last, ('Note', 'Another coin in this transaction creates 50 GOLD; none of yours are used for it.'));
    final zs = scope({
      'signed': [coin()],
      'balance': {g: '-1'},
      'issuances': [
        {'index': 1, 'asset': z, 'amount': '5000000000', 'token': u, 'tokenAmount': '0', 'reissuance': false},
      ],
    });
    expect(rows(zs).last, (
      'Note',
      'Another coin in this transaction creates 5 000 000 000 of the smallest units of an asset this wallet has no name for (cccccccc…); none of yours are used for it.',
    ));
    final withToken = scope({
      'signed': [coin()],
      'balance': {g: '-1'},
      'issuances': [
        {'index': 1, 'asset': g, 'amount': '100000000', 'token': u, 'tokenAmount': '100000000', 'reissuance': false},
      ],
    });
    expect(rows(withToken).last.$2, 'Another coin in this transaction creates 1 GOLD and 1 USDX; none of yours are used for it.');
    expect(rows(scope({'signed': [coin()], 'balance': {g: '-1'}})).any((r) => r.$2.contains('creates')), isFalse);
  });

  test('an asset with no name, which the wallets show by the start of its id, reads as such in every row', () {
    const noName = '5 000 000 000 of the smallest units of an asset this wallet has no name for (cccccccc…)';
    final s = scope({
      'signed': [coin({'asset': z, 'value': '5000000000', 'sighash': 0x83, 'sighashName': 'single|anyonecanpay', 'output': 0, 'thisInputOnly': true})],
      'outputs': [out(0, {'mine': true, 'asset': z, 'value': '5000000000'})],
      'covered': [0],
      'balance': {z: '0'},
      'coversAllOutputs': false,
      'coversAllInputs': false,
    });
    final r = rows(s);
    expect(r[1], ('Your coin it spends', noName));
    expect(r[2], ('The one payment it covers', '$noName to this wallet'));
    expect(r[3], ('Note', 'It stays valid until this coin is spent: to cancel the order, send all of that asset to yourself, which spends this coin too.'));
    final all = scope({
      'signed': [coin()],
      'balance': {g: '-1', z: '5000000000'},
      'fees': [
        {'asset': z, 'value': '5000000000'},
      ],
      'issuances': [
        {'index': 1, 'asset': z, 'amount': null, 'token': u, 'tokenAmount': '0', 'reissuance': true},
      ],
    });
    final a = rows(all);
    expect(a, contains(('You receive', noName)));
    expect(a, contains(('Network fee', ScopeWords.feeOfReceive(noName))));
    expect(a, contains(('Note', 'Another coin in this transaction creates a hidden amount of an asset this wallet has no name for (cccccccc…); none of yours are used for it.')));
    expect(a.any((r) => r.$2.contains('cccccccc… ')), isFalse, reason: 'never the id as if it were a name');
  });

  test('a name the wallet has is the name, whatever it looks like', () {
    final s = scope({
      'signed': [coin({'asset': q, 'value': '100000000'})],
      'balance': {q: '-100000000'},
      'fees': [
        {'asset': q, 'value': '100000'},
      ],
    });
    expect(rows(s), [('You send', '1 abcdef12…'), ('Network fee', fee('0.001 abcdef12…'))]);
  });

  test('a relative lock on the signed coin, and a lock time, in plain words', () {
    final blocks = scope({
      'signed': [coin({'relativeLock': {'blocks': 10}})],
      'balance': {g: '-1'},
    });
    expect(rows(blocks), contains(('Note', 'This transaction cannot confirm until 10 blocks after your coin of 10 GOLD confirmed.')));
    final time = scope({
      'signed': [coin({'relativeLock': {'seconds': 5120}})],
      'balance': {g: '-1'},
      'lockTime': 800000,
      'lockTimeBinds': true,
    });
    final r = rows(time);
    expect(r, contains(('Note', 'This transaction cannot confirm until about 85 minutes after your coin of 10 GOLD confirmed.')));
    expect(r.last, ('Note', 'It cannot be confirmed until after block 800000.'));
    final until = scope({
      'signed': [coin()],
      'balance': {g: '-1'},
      'lockTime': 1800000000,
      'lockTimeBinds': true,
    });
    expect(rows(until).last, ('Note', 'It cannot be confirmed until after 2027-01-15 08:00:00 UTC.'));
    final days = scope({
      'signed': [coin({'relativeLock': {'seconds': 512 * 1000}})],
      'balance': {g: '-1'},
    });
    expect(rows(days), contains(('Note', 'This transaction cannot confirm until about 6 days after your coin of 10 GOLD confirmed.')));
  });

  test('a lock time no node enforces (every sequence final) is not said', () {
    final s = scope({
      'signed': [coin()],
      'balance': {g: '-1'},
      'lockTime': 216,
      'lockTimeBinds': false,
    });
    expect(rows(s).any((r) => r.$2.contains('cannot be confirmed until')), isFalse);
  });

  test('no fee output under signatures that cover every output: no fee, not a fee someone else sets', () {
    final all = scope({
      'signed': [coin()],
      'balance': {g: '-1'},
    });
    expect(rows(all).where((r) => r.$1 == 'Network fee').toList(), [('Network fee', ScopeWords.feeNone)]);
    final one = scope({
      'signed': [coin({'sighash': 0x03, 'output': 0})],
      'outputs': [out(0)],
      'covered': [0],
      'coversAllOutputs': false,
      'balance': {g: '-1'},
    });
    expect(rows(one).where((r) => r.$1 == 'Network fee').toList(), [('Network fee', ScopeWords.feeFree)]);
  });

  test('allowSighash as the kit takes it', () {
    expect(allowList(null), isEmpty);
    expect(allowList(''), isEmpty);
    expect(allowList('single|anyonecanpay'), ['single|anyonecanpay']);
    expect(allowList(['single', 'all|anyonecanpay']), ['single', 'all|anyonecanpay']);
    // Anything else goes to the kit as a name, which it refuses as no name of its own.
    expect(allowList(3), ['3']);
  });

  test("the kit's refusal codes in the wallets' words", () {
    expect(refusalWords({'code': 'witness-utxo-mismatch', 'input': 0}),
        "input 0 describes this wallet's coin differently from the coin the wallet holds; it signs nothing");
    expect(refusalWords({'code': 'sighash-not-allowed', 'input': 1, 'sighash': 0x83, 'sighashName': 'single|anyonecanpay'}),
        'input 1 asks for a signature with hash type single|anyonecanpay, which the site did not declare (allowSighash: "single|anyonecanpay")');
    expect(refusalWords({'code': 'fee-not-explicit', 'input': 5}), 'output 5 is a network fee whose amount this wallet cannot read; it signs nothing');
    expect(refusalWords({'code': 'sighash-name-covers-no-output', 'name': 'none'}), 'allowSighash: "none" covers no output, and this wallet never signs it');
    expect(refusalWords({'code': 'something-new', 'message': "the kit's sentence"}), "the kit's sentence");
    expect(refusalWords({'code': 'unreadable'}), kPsetUnreadable);
    expect(refusalWords(null), kPsetUnreadable);
    expect(refusalWords({'code': 'no-own-input'}), 'this wallet holds none of the inputs in that transaction');
    expect(refusalWords({'code': 'coin-not-held', 'input': 2}), contains('does not hold unspent'));
    expect(refusalWords({'code': 'issuance-on-own-coin', 'input': 0}), contains('would issue an asset'));
    expect(refusalWords({'code': 'pegin-on-own-coin', 'input': 0}), contains('peg-in'));
    expect(refusalWords({'code': 'sighash-covers-no-output', 'input': 0, 'sighashName': 'none'}), contains('never signs that'));
    expect(refusalWords({'code': 'sighash-no-output-at-index', 'input': 3, 'sighashName': 'single'}), contains('has no output 3'));
    expect(refusalWords({'code': 'sighash-rangeproof-flag', 'input': 0, 'sighashName': '0x41'}), contains('rangeproof flag'));
    expect(refusalWords({'code': 'sighash-unsupported', 'input': 0, 'sighashName': '0x04'}), contains('does not sign with'));
    expect(refusalWords({'code': 'sighash-name-unknown', 'name': 'most'}), contains('is not a hash type name'));
    expect(refusalWords({'code': 'digest-mismatch'}), 'the transaction is not the one shown; nothing was signed');
    expect(refusalWords({'code': 'not-all-signed'}), 'this wallet could not sign every coin it showed; nothing was signed');
  });

  test('full-output approval: pure self-transfer / consolidation lists no non-wallet payments', () {
    final s = scope({
      'signed': [coin()],
      'outputs': [out(0, {'mine': true, 'value': '999900000'}), out(1, {'fee': true, 'script': '', 'value': '100000'})],
      'covered': [0, 1],
      'balance': {g: '-100000'},
      'fees': [
        {'asset': g, 'value': '100000'},
      ],
    });
    expect(rows(s), [('You send', '0.001 GOLD'), ('Network fee', fee('0.001 GOLD'))]);
  });

  test('full-output approval: multiple non-wallet payments (same/different addresses, unnamed asset, no fee duplication)', () {
    final s = scope({
      'signed': [coin()],
      'outputs': [
        out(0, {'script': '0014aaaa', 'asset': g, 'value': '200000000'}),
        out(1, {'script': '0014aaaa', 'asset': u, 'value': '150000000'}),
        out(2, {'script': '0014bbbb', 'asset': z, 'value': '10000000000'}),
        out(3, {'mine': true, 'script': '0014cccc', 'asset': g, 'value': '799900000'}),
        out(4, {'fee': true, 'script': '', 'asset': g, 'value': '100000'}),
      ],
      'covered': [0, 1, 2, 3, 4],
      'balance': {g: '-200100000', u: '-150000000', z: '-10000000000'},
      'fees': [
        {'asset': g, 'value': '100000'},
      ],
    });
    expect(rows(s).where((r) => r.$1 == 'Payment').toList(), [
      ('Payment', '2 GOLD to addr:0014aa'),
      ('Payment', '1.5 USDX to addr:0014aa'),
      ('Payment', '10 000 000 000 of the smallest units of an asset this wallet has no name for (cccccccc…) to addr:0014bb'),
    ]);
  });

  test('full-output approval: hidden/confidential outputs, unreadable scripts, and OP_RETURN data outputs', () {
    String? addrWithUnknown(String s) => s.startsWith('0014') ? 'addr:${s.substring(0, 6)}' : null;
    final s = scope({
      'signed': [coin()],
      'outputs': [
        out(0, {'script': '0014aaaa', 'asset': null, 'value': null}),
        out(1, {'script': '51', 'asset': g, 'value': '100000000'}),
        out(2, {'script': '51', 'asset': null, 'value': null}),
        out(3, {'script': '6a04deadbeef', 'asset': g, 'value': '0'}),
        out(4, {'script': '6a04deadbeef', 'asset': g, 'value': '200000000'}),
        out(5, {'script': '0014bbbb', 'mine': false, 'hiddenToWallet': true, 'asset': null, 'value': null}),
        out(6, {'fee': true, 'script': '', 'asset': g, 'value': '100000'}),
      ],
      'covered': [0, 1, 2, 3, 4, 5, 6],
      'balance': {g: '-1000000000'},
      'fees': [
        {'asset': g, 'value': '100000'},
      ],
    });
    expect(approvalLines(s, amount: amount, address: addrWithUnknown, ticker: ticker), [
      ('You send', '10 GOLD'),
      ('Payment', 'a hidden amount (amount and asset cannot be read) to addr:0014aa'),
      ('Payment', '1 GOLD to an address this wallet cannot read'),
      ('Payment', 'a hidden amount (amount and asset cannot be read) to an address this wallet cannot read'),
      ('Data', 'data record (no coins)'),
      ('Payment', '2 GOLD to an unspendable data record (cannot be spent)'),
      ('Network fee', fee('0.001 GOLD')),
      ('Note', ScopeWords.hidden),
    ]);
    // Fallback strings ("the script ...") are unreadable addresses too.
    final legacy = approvalLines(
      scope({
        'signed': [coin()],
        'outputs': [out(0, {'script': '51', 'asset': g, 'value': '100000000'})],
        'covered': [0],
        'balance': {g: '-100000000'},
      }),
      amount: amount,
      address: (hex) => 'the script $hex',
      ticker: ticker,
    );
    expect(legacy, contains(('Payment', '1 GOLD to an address this wallet cannot read')));
  });

  test('full-output approval: partially blinded outputs show whichever of amount or asset is readable', () {
    final s = scope({
      'signed': [coin()],
      'outputs': [
        out(0, {'script': '0014aaaa', 'asset': null, 'value': '2500000'}),
        out(1, {'script': '0014aaaa', 'asset': g, 'value': null}),
        out(2, {'script': '0014bbbb', 'asset': z, 'value': null}),
        out(3, {'script': '0014cccc', 'asset': null, 'value': null}),
        out(4, {'fee': true, 'script': '', 'asset': g, 'value': '100000'}),
      ],
      'covered': [0, 1, 2, 3, 4],
      'balance': {g: '-1000000000'},
      'fees': [
        {'asset': g, 'value': '100000'},
      ],
    });
    expect(rows(s).where((r) => r.$1 == 'Payment').toList(), [
      ('Payment', '2 500 000 of the smallest units of an asset this wallet cannot read to addr:0014aa'),
      ('Payment', 'a hidden amount of GOLD to addr:0014aa'),
      ('Payment', 'a hidden amount of an asset this wallet has no name for (cccccccc…) to addr:0014bb'),
      ('Payment', 'a hidden amount (amount and asset cannot be read) to addr:0014cc'),
    ]);
  });

  test('full-output approval: all|anyonecanpay (coversAllOutputs true) also lists covered non-wallet payments', () {
    final s = scope({
      'signed': [coin({'sighash': 0x81, 'sighashName': 'all|anyonecanpay', 'output': null, 'thisInputOnly': true})],
      'outputs': [
        out(0, {'script': '0014aaaa', 'asset': g, 'value': '300000000'}),
        out(1, {'mine': true, 'value': '699900000'}),
        out(2, {'fee': true, 'script': '', 'value': '100000'}),
      ],
      'covered': [0, 1, 2],
      'balance': {g: '-300100000'},
      'coversAllOutputs': true,
      'coversAllInputs': false,
      'fees': [
        {'asset': g, 'value': '100000'},
      ],
    });
    expect(rows(s), contains(('Payment', '3 GOLD to addr:0014aa')));
  });

  test('groupDigits formats integers and big strings deterministically with 3-digit space grouping', () {
    expect(groupDigits(0), '0');
    expect(groupDigits('999'), '999');
    expect(groupDigits('1000'), '1 000');
    expect(groupDigits('100000000'), '100 000 000');
    expect(groupDigits('10000000000'), '10 000 000 000');
    expect(groupDigits(BigInt.parse('12345678901234567890123456')), '12 345 678 901 234 567 890 123 456');
    expect(groupDigits('-5000000000'), '-5 000 000 000');
    expect(groupDigits('10000000000').contains('.'), isFalse, reason: 'never invents a decimal point');
  });

  test('fee wording matches You send, You receive, or unchanged balance for each fee asset', () {
    final recvOnly = scope({
      'signed': [coin()],
      'outputs': [out(0, {'mine': true, 'asset': g, 'value': '1500000000'}), out(1, {'fee': true, 'script': '', 'asset': g, 'value': '100000'})],
      'covered': [0, 1],
      'balance': {g: '500000000'},
      'fees': [
        {'asset': g, 'value': '100000'},
      ],
    });
    final rRecv = rows(recvOnly);
    expect(rRecv.any((r) => r.$1 == 'You send'), isFalse);
    final feeRecv = rRecv.firstWhere((r) => r.$1 == 'Network fee').$2;
    expect(feeRecv, ScopeWords.feeOfReceive('0.001 GOLD'));
    expect(feeRecv, isNot(contains('You send')));
    expect(feeRecv, contains('You receive'));

    final neutral = scope({
      'signed': [coin()],
      'outputs': [out(0, {'mine': true, 'asset': g, 'value': '1000000000'}), out(1, {'fee': true, 'script': '', 'asset': u, 'value': '200000'})],
      'covered': [0, 1],
      'balance': {g: '0'},
      'fees': [
        {'asset': u, 'value': '200000'},
      ],
    });
    final feeNeutral = rows(neutral).firstWhere((r) => r.$1 == 'Network fee').$2;
    expect(feeNeutral, ScopeWords.feeOfOther('0.002 USDX'));
    expect(feeNeutral, isNot(matches(RegExp('You send|You receive'))));

    final mixed = scope({
      'signed': [coin()],
      'covered': [0, 1, 2],
      'balance': {g: '-100000000', u: '500000000', z: '0'},
      'fees': [
        {'asset': g, 'value': '100000'},
        {'asset': u, 'value': '200000'},
        {'asset': z, 'value': '5000'},
      ],
    });
    expect(rows(mixed).where((r) => r.$1 == 'Network fee').toList(), [
      ('Network fee', ScopeWords.feeOf('0.001 GOLD')),
      ('Network fee', ScopeWords.feeOfReceive('0.002 USDX')),
      ('Network fee', ScopeWords.feeOfOther('5 000 of the smallest units of an asset this wallet has no name for (cccccccc…)')),
    ]);
  });

  test("the approval's words carry none of default mode's developer words", () {
    for (final t in ScopeWords.all()) {
      expect(forbiddenIn(t), isEmpty, reason: t);
    }
  });
}
