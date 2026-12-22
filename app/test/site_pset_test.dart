// A paired site's own transactions (data/site_pset.dart), against fakes of the kit: the approval is
// what the kit read from the PSET's bytes (ambra_core api/site.rs, whose Rust tests read and sign
// real PSETs), a PSET the kit refuses is refused with no prompt, and the wallet is checked unlocked,
// the same phrase and the same generation before the approval, after it, right before the signature
// and before the signature goes back.
import 'dart:async';

import 'package:ambra/src/data/pset_scope.dart';
import 'package:ambra/src/data/site_link.dart';
import 'package:ambra/src/data/site_pset.dart';
import 'package:ambra/src/data/user_trade.dart' show forbiddenIn;
import 'package:ambra/src/screens/sites_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const seq = 'c8eccacf0953e1931cd31e434d8319101cc36e6c38b0e2104d8687552fae3e40';
const theirs = 'tb1qwamhwamhwamhwamhwamhwamhwamhwamhn2r3x3';
const mine = 'tb1qcr8te4kr609gcawutmrza0j4xv80jy8z306fyu';

/// The kit's reading of a loan's PSET: the wallet's 0.06 tSEQ coin in, 0.04 to the lender, 0.0199
/// back to the wallet, 0.0001 network fee.
Map<String, dynamic> loanScope({String digest = 'd1'}) => {
  'refusal': null,
  'signedTxid': 't',
  'lockTime': 0,
  'lockTimeBinds': false,
  'digest': digest,
  'signed': [
    {'index': 0, 'outpoint': 'x:0', 'asset': seq, 'value': '6000000', 'sighash': 1, 'sighashName': 'all', 'output': null, 'thisInputOnly': false,
      'sequence': 0xffffffff, 'relativeLock': null},
  ],
  'outputs': [
    {'index': 0, 'script': '0014aa', 'address': theirs, 'mine': false, 'hiddenToWallet': false, 'fee': false, 'asset': seq, 'value': '4000000'},
    {'index': 1, 'script': '0014bb', 'address': mine, 'mine': true, 'hiddenToWallet': false, 'fee': false, 'asset': seq, 'value': '1990000'},
    {'index': 2, 'script': '', 'address': null, 'mine': false, 'hiddenToWallet': false, 'fee': true, 'asset': seq, 'value': '10000'},
  ],
  'covered': [0, 1, 2],
  'balance': {seq: '-4010000'},
  'coversAllOutputs': true,
  'fees': [
    {'asset': seq, 'value': '10000'},
  ],
  'coversAllInputs': true,
  'issuances': [],
};

String amount(String atoms, String asset) {
  final v = BigInt.parse(atoms);
  final one = BigInt.from(10).pow(8);
  final frac = (v % one).toString().padLeft(8, '0').replaceFirst(RegExp(r'0+$'), '');
  return '${v ~/ one}${frac.isEmpty ? '' : '.$frac'} ${asset == seq ? 'tSEQ' : asset.substring(0, 6)}';
}

/// The wallet, the kit and the person, faked.
class World {
  bool unlocked = true;
  String? phrase = 'one';
  int gen = 7;
  bool paired = true;
  bool current = true;
  bool accept = true;
  int scopes = 0, signs = 0, prompts = 0, phraseReads = 0;
  Map<String, dynamic> Function() reading = loanScope;
  Map<String, dynamic> Function() signing = () => {'pset': 'cHNldP8signed'};
  final seen = <(String, List<String>, String?)>[];
  SiteApproval? shown;
  void Function()? onApprove, onScope, onSign;
  void Function(int read)? onPhraseRead;
  Future<bool> Function(SiteApproval a)? approveWith;
  final cancel = SiteCancel();

  SitePset handler() => SitePset(
    isUnlocked: () => unlocked,
    mnemonic: () async {
      phraseReads++;
      onPhraseRead?.call(phraseReads);
      if (!unlocked) throw StateError('the wallet is locked');
      return phrase;
    },
    generation: () => gen,
    paired: () => paired,
    scope: (m, pset, allow) async {
      scopes++;
      seen.add((pset, allow, null));
      onScope?.call();
      return reading();
    },
    sign: (m, pset, allow, digest) async {
      expect(m, 'one');
      signs++;
      seen.add((pset, allow, digest));
      onSign?.call();
      return signing();
    },
    approve: (a) async {
      shown = a;
      prompts++;
      onApprove?.call();
      if (approveWith != null) return approveWith!(a);
      return accept;
    },
    amount: amount,
    ticker: (a) => a == seq ? 'tSEQ' : null,
    cancel: cancel,
    current: () => current,
  );

  Future<Map<String, String>> ask([Map<String, dynamic>? params]) =>
      handler().request('Pignus', 'https://sequentiatestnet.com/lending/', params ?? {'pset': 'cHNldP8site'});
}

Matcher error(Object text) => throwsA(isA<StateError>().having((e) => e.message, 'message', text));

void main() {
  late World w;
  setUp(() => w = World());

  test('the methods and features a site that builds its transactions reads', () {
    for (final m in ['getNetwork', 'getAddress', 'getUtxos', 'signPset', 'broadcast', 'prepareCoins', 'signMessage', 'placeOrder']) {
      expect(kSiteMethods, contains(m));
    }
    expect(kSiteMethods.toSet().length, kSiteMethods.length, reason: 'each method once');
    for (final f in ['pset-site-built', 'pset-sighash', 'prepare-coins', 'sign-message']) {
      expect(kSiteFeatures, contains(f));
    }
  });

  test('approved: the approval is the kit\'s reading, what the wallet sends, the payment and the fee; the PSET signed as shown', () async {
    final r = await w.ask({'pset': ' cHNldP8site ', 'allowSighash': 'single|anyonecanpay'});
    expect(r, {'pset': 'cHNldP8signed'});
    expect(w.prompts, 1);
    expect(w.signs, 1);
    final a = w.shown!;
    expect(a.title, 'Sign a transaction for Pignus?');
    expect(a.text, SitePsetWords.text('Pignus'));
    expect(a.rows, [
      ('You send', '0.0401 tSEQ'),
      ('Payment', '0.04 tSEQ to $theirs'),
      ('Network fee', ScopeWords.feeOf('0.0001 tSEQ')),
      ('Asked by', 'Pignus, which says it is https://sequentiatestnet.com/lending/ (${SiteLinkWords.claimedUnverified})'),
    ]);
    // The signature is asked for the PSET read, the hash types declared, and the digest shown.
    expect([for (final (p, a, d) in w.seen) [p, ...a, d]], [
      ['cHNldP8site', 'single|anyonecanpay', null],
      ['cHNldP8site', 'single|anyonecanpay', 'd1'],
    ]);
    expect(a.withdrawn, same(w.cancel));
  });

  test('a site with no address is named by its name alone', () async {
    await w.handler().request('Pignus', null, {'pset': 'x'});
    expect(w.shown!.rows.last, ('Asked by', 'Pignus'));
  });

  test('params the wallet cannot read are refused before anything is read or asked', () async {
    for (final p in <Map<String, dynamic>>[{}, {'pset': ''}, {'pset': '   '}, {'pset': 7}, {'pset': null}]) {
      await expectLater(w.ask(p), error(SitePsetWords.psetRequired));
    }
    await expectLater(w.ask({'pset': 'A' * (kSitePsetMax + 1)}), error(SitePsetWords.tooLarge));
    expect(w.scopes, 0);
    expect(w.prompts, 0);
    expect(w.signs, 0);
  });

  // Deceptive PSETs: whatever the kit refuses from the bytes is refused with no prompt.
  for (final r in <Map<String, dynamic>>[
    {'code': 'witness-utxo-mismatch', 'input': 0},
    {'code': 'coin-not-held', 'input': 1},
    {'code': 'no-own-input'},
    {'code': 'issuance-on-own-coin', 'input': 0},
    {'code': 'pegin-on-own-coin', 'input': 0},
    {'code': 'fee-not-explicit', 'input': 2},
    {'code': 'sighash-not-allowed', 'input': 0, 'sighash': 0x83, 'sighashName': 'single|anyonecanpay'},
    {'code': 'sighash-covers-no-output', 'input': 0, 'sighash': 2, 'sighashName': 'none'},
    {'code': 'sighash-rangeproof-flag', 'input': 0, 'sighash': 0x41, 'sighashName': '0x41'},
    {'code': 'sighash-name-unknown', 'name': 'most'},
    {'code': 'unreadable'},
  ]) {
    test('a PSET the kit refuses (${r['code']}) is refused with no prompt and nothing signed', () async {
      w.reading = () => {'refusal': r};
      await expectLater(w.ask(), error(refusalWords(r)));
      expect(w.scopes, 1);
      expect(w.prompts, 0);
      expect(w.signs, 0);
    });
  }

  test('a reading with nothing to sign, or no digest, is never shown', () async {
    w.reading = () => {...loanScope(), 'digest': ''};
    await expectLater(w.ask(), error(kPsetUnreadable));
    w.reading = () => {...loanScope(), 'signed': []};
    await expectLater(w.ask(), error(kPsetUnreadable));
    expect(w.prompts, 0);
  });

  test('a reading that fails (the coins could not be read) signs nothing and asks nothing', () async {
    w.reading = () => throw Exception('esplora down');
    await expectLater(w.ask(), error(SitePsetWords.notRead));
    expect(w.prompts, 0);
    expect(w.signs, 0);
  });

  test('locked: refused before the PSET is read, the phrase still stored', () async {
    w.unlocked = false;
    await expectLater(w.ask(), error(SitePsetWords.locked));
    expect(w.phrase, 'one');
    expect(w.scopes, 0);
    expect(w.prompts, 0);
  });

  test('no phrase: refused as locked', () async {
    w.phrase = null;
    await expectLater(w.ask(), error(SitePsetWords.locked));
    expect(w.scopes, 0);
  });

  test('a site forgotten before it asked gets nothing', () async {
    w.paired = false;
    await expectLater(w.ask(), error(SitePsetWords.gone));
    expect(w.scopes, 0);
  });

  test('locked while the PSET is read: no prompt', () async {
    w.onScope = () => w.unlocked = false;
    await expectLater(w.ask(), error(SitePsetWords.locked));
    expect(w.prompts, 0);
    expect(w.signs, 0);
  });

  test('another wallet opened while the PSET is read: no prompt', () async {
    w.onScope = () => w.gen++;
    await expectLater(w.ask(), error(SitePsetWords.changed));
    expect(w.prompts, 0);
  });

  test('declined: nothing signed', () async {
    w.accept = false;
    await expectLater(w.ask(), error(SiteLinkWords.rejected));
    expect(w.signs, 0);
  });

  test('locked during the approval, the phrase kept: never signs', () async {
    w.onApprove = () => w.unlocked = false;
    await expectLater(w.ask(), error(SitePsetWords.locked));
    expect(w.phrase, 'one');
    expect(w.prompts, 1);
    expect(w.signs, 0);
  });

  for (final kind in ['switch', 'remove', 'generation']) {
    test('$kind during the approval: never signs', () async {
      w.onApprove = () {
        if (kind == 'switch') w.phrase = 'two';
        if (kind == 'remove') w.phrase = null;
        if (kind == 'generation') w.gen++;
      };
      await expectLater(w.ask(), error(SitePsetWords.changed));
      expect(w.signs, 0);
    });
  }

  test('the site forgotten during the approval: never signs', () async {
    w.onApprove = () => w.paired = false;
    await expectLater(w.ask(), error(SitePsetWords.gone));
    expect(w.signs, 0);
  });

  test('locked and unlocked again during the approval (the same wallet open again): never signs', () async {
    w.onApprove = () => w.current = false;
    await expectLater(w.ask(), error(SitePsetWords.changed));
    expect(w.signs, 0);
  });

  test('a session already ended before the PSET is read: nothing read, nothing asked', () async {
    w.current = false;
    await expectLater(w.ask(), error(SitePsetWords.changed));
    expect([w.scopes, w.prompts, w.signs], [0, 0, 0]);
  });

  test('approved, then locked right before the signature: never signs', () async {
    // The phrase is read once before the reading, once in the check before the prompt, and once in
    // the check after the approval: the wallet locks as that last read returns.
    w.onPhraseRead = (n) {
      if (n == 3) scheduleMicrotask(() => w.unlocked = false);
    };
    await expectLater(w.ask(), error(SitePsetWords.locked));
    expect(w.prompts, 1);
    expect(w.signs, 0);
  });

  test('approved, then another wallet opened right before the signature: never signs', () async {
    w.onPhraseRead = (n) {
      if (n == 3) scheduleMicrotask(() => w.gen++);
    };
    await expectLater(w.ask(), error(SitePsetWords.changed));
    expect(w.signs, 0);
  });

  test('locked while it signs: the signature is not handed over', () async {
    w.onSign = () => w.unlocked = false;
    await expectLater(w.ask(), error(SitePsetWords.locked));
    expect(w.signs, 1);
  });

  test('another wallet opened while it signs: the signature is not handed over', () async {
    w.onSign = () => w.phrase = 'two';
    await expectLater(w.ask(), error(SitePsetWords.changed));
  });

  test('the site gone while it signs: the signature is not handed over', () async {
    w.onSign = () => w.paired = false;
    await expectLater(w.ask(), error(SitePsetWords.gone));
  });

  test('the kit refuses to sign what was shown (the PSET changed): its words, nothing handed over', () async {
    w.signing = () => {
      'refusal': {'code': 'digest-mismatch'},
    };
    await expectLater(w.ask(), error('the transaction is not the one shown; nothing was signed'));
    w.signing = () => {
      'refusal': {'code': 'not-all-signed'},
    };
    await expectLater(w.ask(), error('this wallet could not sign every coin it showed; nothing was signed'));
    w.signing = () => {'pset': ''};
    await expectLater(w.ask(), error(refusalWords({'code': 'not-all-signed'})));
    w.signing = () => throw Exception('bridge');
    await expectLater(w.ask(), error(SitePsetWords.notSigned));
  });

  test('an approval withdrawn answers what happened, never rejected, and signs nothing', () async {
    // The link stopped: gone.
    w.approveWith = (a) async {
      a.withdrawn!.abort();
      return false;
    };
    await expectLater(w.ask(), error(SitePsetWords.gone));
    // Another wallet opened: the wallet changed.
    w = World()
      ..approveWith = (a) async {
        w.gen++;
        a.withdrawn!.abort();
        return false;
      };
    await expectLater(w.ask(), error(SitePsetWords.changed));
    // Withdrawn even though its owner pressed Approve as it closed: nothing is signed.
    w = World()
      ..approveWith = (a) async {
        a.withdrawn!.abort();
        return true;
      };
    await expectLater(w.ask(), error(SitePsetWords.gone));
    expect(w.signs, 0);
  });

  group('getAddress, getUtxos and broadcast, bound to the session they arrived in', () {
    late bool unlocked, paired, current;
    late int addresses, reads;
    late List<String> broadcasts;
    void Function()? onPhrase, onRead, onBroadcast;
    final pairing = SitePairing(
        clientPubkey: 'ab' * 32, relays: const [], name: 'Pignus', url: null, secretHex: 's', pubkeyHex: 'cd' * 32, pairedAt: 0);
    setUp(() {
      unlocked = paired = current = true;
      addresses = reads = 0;
      broadcasts = [];
      onPhrase = onRead = onBroadcast = null;
    });

    SiteSession session() => SiteSession(pairing, (generation: 7, unlock: 1), () => current);

    // As the app checks a request's session.
    SiteReads site() => SiteReads(
      check: (s) {
        if (!unlocked) throw StateError(SitePsetWords.locked);
        if (!paired) throw StateError(SitePsetWords.gone);
        if (!s.current) throw StateError(SitePsetWords.changed);
      },
      mnemonic: () async {
        onPhrase?.call();
        return unlocked ? 'one' : null;
      },
      address: (m, confidential) async {
        expect(m, 'one');
        addresses++;
        onRead?.call();
        return (address: confidential ? 'tlq1qconf' : 'tex1qplain', index: 0);
      },
      utxos: (m) async {
        reads++;
        onRead?.call();
        return [
          {'txid': 't1', 'asset': seq, 'value': '5'},
          {'txid': 't2', 'asset': 'ab' * 32, 'value': '9'},
        ];
      },
      broadcast: (m, b) async {
        broadcasts.add(b.hex ?? b.pset!);
        onBroadcast?.call();
        return 'txid1';
      },
    );

    test('answered while the session lasts', () async {
      expect(await site().getAddress(session(), {}), {'address': 'tex1qplain', 'index': 0});
      expect(await site().getAddress(session(), {'confidential': true}), {'address': 'tlq1qconf', 'index': 0});
      expect((await site().getUtxos(session(), {'asset': 'AB' * 32}))['utxos'], [
        {'txid': 't2', 'asset': 'ab' * 32, 'value': '9'},
      ]);
      expect((await site().getUtxos(session(), {}))['utxos'], hasLength(2));
      expect(await site().send(session(), {'hex': '00aa'}), {'txid': 'txid1'});
      expect(broadcasts, ['00aa']);
    });

    test('getAddress: a session that ended before it is read reads nothing', () async {
      current = false;
      await expectLater(site().getAddress(session(), {}), error(SitePsetWords.changed));
      expect(addresses, 0);
    });

    test('getAddress: a lock and an unlock while the phrase is read: no address made', () async {
      onPhrase = () => current = false;
      await expectLater(site().getAddress(session(), {}), error(SitePsetWords.changed));
      expect(addresses, 0);
    });

    test('getAddress: another wallet opened while the address is made: not answered', () async {
      onRead = () => current = false;
      await expectLater(site().getAddress(session(), {}), error(SitePsetWords.changed));
      expect(addresses, 1);
    });

    test('getUtxos: locked while the coins are read: not answered', () async {
      onRead = () => unlocked = false;
      await expectLater(site().getUtxos(session(), {}), error(SitePsetWords.locked));
      expect(reads, 1);
    });

    test('getUtxos: the link restarted while the phrase is read: no coins read', () async {
      onPhrase = () => current = false;
      await expectLater(site().getUtxos(session(), {}), error(SitePsetWords.changed));
      expect(reads, 0);
    });

    test('broadcast: locked while the phrase is read: refused, nothing broadcast', () async {
      onPhrase = () => unlocked = false;
      await expectLater(site().send(session(), {'hex': '00aa'}), error(SitePsetWords.locked));
      expect(broadcasts, isEmpty);
    });

    test('broadcast: the site forgotten while the phrase is read: refused, nothing broadcast', () async {
      onPhrase = () => paired = false;
      await expectLater(site().send(session(), {'hex': '00aa'}), error(SitePsetWords.gone));
      expect(broadcasts, isEmpty);
    });

    test('broadcast: locked and unlocked again while the phrase is read: refused, nothing broadcast', () async {
      onPhrase = () => current = false;
      await expectLater(site().send(session(), {'pset': 'cHNldP8signed'}), error(SitePsetWords.changed));
      expect(broadcasts, isEmpty);
    });

    test('broadcast: params it cannot read are refused before the phrase is read', () async {
      var phrases = 0;
      onPhrase = () => phrases++;
      await expectLater(site().send(session(), {}), error('pset or hex is required'));
      expect([phrases, broadcasts.length], [0, 0]);
    });

    test('broadcast: a session that ends while it is sent answers its txid, never an error saying it was not sent', () async {
      onBroadcast = () {
        unlocked = false;
        current = false;
      };
      expect(await site().send(session(), {'hex': '00aa'}), {'txid': 'txid1'});
      expect(broadcasts, ['00aa']);
    });

    test('broadcast: refused by the network: its own words, as before', () async {
      final s = SiteReads(
        check: (_) {},
        mnemonic: () async => 'one',
        address: (m, c) async => (address: '', index: 0),
        utxos: (m) async => [],
        broadcast: (m, b) async => throw StateError('bad-txns-inputs-missingorspent'),
      );
      await expectLater(s.send(session(), {'hex': '00aa'}), error('bad-txns-inputs-missingorspent'));
    });
  });

  test('getUtxos takes one asset or none', () {
    expect(siteUtxoAsset(null), isNull);
    expect(siteUtxoAsset(''), isNull);
    expect(siteUtxoAsset(seq.toUpperCase()), seq);
    for (final bad in ['zz', seq.substring(1), 5, true, ['x']]) {
      expect(() => siteUtxoAsset(bad), throwsA(isA<StateError>().having((e) => e.message, 'message', SitePsetWords.assetId)));
    }
  });

  test('broadcast takes exactly one signed transaction', () {
    expect(siteBroadcastParams({'pset': ' cHNldP8 '}), (pset: 'cHNldP8', hex: null, bitcoin: false));
    expect(siteBroadcastParams({'hex': '0200'}), (pset: null, hex: '0200', bitcoin: false));
    expect(siteBroadcastParams({'hex': '0200', 'chain': 'bitcoin'}), (pset: null, hex: '0200', bitcoin: true));
    expect(siteBroadcastParams({'hex': '0200', 'chain': 'sequentia'}).bitcoin, isFalse);
    for (final (p, m) in <(Map<String, dynamic>, String)>[
      ({}, 'pset or hex is required'),
      ({'pset': '', 'hex': ''}, 'pset or hex is required'),
      ({'pset': 'x', 'hex': '00'}, 'give pset or hex, not both'),
      ({'hex': 'zz'}, 'hex must be a transaction in hex'),
      ({'hex': 'abc'}, 'hex must be a transaction in hex'),
      ({'pset': 'cHNl', 'chain': 'bitcoin'}, 'a Bitcoin transaction is sent as hex'),
      ({'hex': '00', 'chain': 'liquid'}, 'chain must be sequentia or bitcoin'),
      ({'pset': 'A' * (kSitePsetMax + 1)}, SitePsetWords.tooLarge),
    ]) {
      expect(() => siteBroadcastParams(p), throwsA(isA<StateError>().having((e) => e.message, 'message', m)), reason: '$p');
    }
  });

  test('the words a person reads carry none of default mode\'s developer words', () {
    for (final t in [...SitePsetWords.all(), ...SiteLinkWords.all()]) {
      expect(forbiddenIn(t), isEmpty, reason: t);
    }
  });

  Future<void> host(WidgetTester tester, void Function(BuildContext) open) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = FakeViewPadding(top: 48);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: Builder(builder: (context) => Scaffold(body: TextButton(onPressed: () => open(context), child: const Text('Open')))),
    ));
  }

  testWidgets('the approval sheet shows what the wallet sends, the payment, the fee and the site, then signs on Approve', (tester) async {
    late Future<Map<String, String>> asked;
    await host(tester, (context) {
      w.approveWith = (a) => showSiteApproval(context, a);
      asked = w.ask();
    });
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.text('Sign a transaction for Pignus?'), findsOneWidget);
    for (final t in ['You send', '0.0401 tSEQ', 'Payment', '0.04 tSEQ to $theirs', 'Network fee', ScopeWords.feeOf('0.0001 tSEQ'), 'Asked by']) {
      expect(find.text(t), findsOneWidget, reason: t);
    }
    expect(find.textContaining(SiteLinkWords.claimedUnverified), findsOneWidget);
    expect(find.textContaining('https://sequentiatestnet.com/lending/'), findsOneWidget);
    expect(tester.takeException(), isNull);
    expect(w.signs, 0, reason: 'nothing is signed while the sheet shows');
    await tester.ensureVisible(find.byKey(const Key('site-approve')));
    await tester.tap(find.byKey(const Key('site-approve')));
    await tester.pumpAndSettle();
    expect(await asked, {'pset': 'cHNldP8signed'});
    expect(w.signs, 1);
  });

  testWidgets('the sheet closes, declined, when its request is withdrawn', (tester) async {
    final cancel = SiteCancel();
    late Future<bool> result;
    await host(tester, (context) => result = showSiteApproval(context, SiteApproval('Sign?', 'text', const [('You send', '1 tSEQ')], withdrawn: cancel)));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('site-approval')), findsOneWidget);
    cancel.abort();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('site-approval')), findsNothing);
    expect(await result, isFalse);
  });

  testWidgets('a request withdrawn before its sheet shows never shows it', (tester) async {
    final cancel = SiteCancel()..abort();
    late Future<bool> result;
    await host(tester, (context) => result = showSiteApproval(context, SiteApproval('Sign?', 'text', const [], withdrawn: cancel)));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('site-approval')), findsNothing);
    expect(await result, isFalse);
  });

  testWidgets('locked while the sheet shows: Approve signs nothing', (tester) async {
    late Future<Object?> asked;
    await host(tester, (context) {
      w.approveWith = (a) => showSiteApproval(context, a);
      // The outcome, error or answer, kept as it comes, so the refusal is read below.
      asked = w.ask().then<Object?>((v) => v, onError: (Object e) => e);
    });
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    w.unlocked = false;
    await tester.ensureVisible(find.byKey(const Key('site-approve')));
    await tester.tap(find.byKey(const Key('site-approve')));
    await tester.pumpAndSettle();
    expect(await asked, isA<StateError>().having((e) => e.message, 'message', SitePsetWords.locked));
    expect(w.signs, 0);
  });
}
