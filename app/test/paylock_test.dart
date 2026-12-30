// The payment lock's engine (paylock.dart) over chains and a kit made up here: what it refuses, in
// what order it writes and pays, and that one swap has one driver; then finding a sale from the
// phrase. The web wallet's paylock.test.mjs and paylock-recover.test.mjs, case for case. The same
// engine runs against real nodes in tool/paylock_ambra.py.

import 'dart:async';
import 'dart:convert';

import 'package:ambra/src/data/paylock.dart';
import 'package:ambra/src/data/paylock_recover.dart';
import 'package:ambra/src/rust/api/paylock.dart' as core;
import 'package:flutter_test/flutter_test.dart';

final _asset = 'aa' * 32, _lock = 'bb' * 32, _pay = 'cc' * 32, _cancel = 'dd' * 32, _claim = 'ee' * 32, _refund = '11' * 32;
Map<String, dynamic> _terms() => {
      'asset': _asset, 'atoms': 1000, 'price_sat': 50000, 'buyer': 'B' * 16, 'seller': 'S', 'receive_key': 'R', //
      'floor': 99, 'deadline': 106, 'refund_at': 106,
    };

/// One maker, one service, two chains. Every action is written to [did] in order.
class World implements PayLockBtc, PayLockSeq, PayLockKit, PayLockStore, PayLockSession {
  final did = <String>[], failed = <String>[], sent = <Map<String, dynamic>>[];
  int tip = 100;
  String saved = '[]', wallet = 'w1';
  Object reply = {'type': 'pay_lock_terms', 'pay_lock': {'terms': _terms()}};
  Map<String, dynamic> payable = {'payable': true, 'lock_anchor': 100, 'anchor_hash': 'h100'};
  List<String> ownReasons = [];
  bool poor = false, noFee = false, claimed = false, taken = false, mined = false, saveFails = false, down = false, refundTaken = true, lockFails = false;
  List<PayLockPaid> paidTo = [];
  Set<String> refundsMined = {};
  Map<String, dynamic>? posted;
  List<String>? heldAtPay, asideAtPay, heldAtAside;
  String refusal = 'lock_failed no coins';
  @override
  final maker = '02ab';
  @override
  Future<List<PayLockAsideCoin>> setAside(String terms, String maker, List<String> held) async {
    heldAtAside = held;
    if (held.contains('u1:0')) throw Exception(kSetAside);
    did.add('set aside');
    return [(coin: 'u1:0', sig: 'by $maker')];
  }

  late final engine = PayLockEngine(btc: this, seq: this, kit: this, store: this, services: const [PayLockServiceAt('http://svc')], ask: _ask, walletId: () => wallet, poll: const Duration(milliseconds: 1));

  Future<Map<String, dynamic>> _ask(PayLockServiceAt v, String method, String path, [Map<String, dynamic>? body]) async {
    did.add('${method.toLowerCase()} $path');
    if (down) throw PayLockException('connection refused');
    if (path == '/jobs/none') throw PayLockException('no such job');
    if (path == '/check-lock') return payable;
    if (path == '/check-funding') return {'refused': <String, dynamic>{}};
    if (path == '/refunds') return refundTaken ? {'id': 'r1'} : throw PayLockException('storage is full');
    if (path == '/jobs') {
      posted = body;
      return {'id': 'job1'};
    }
    return {'state': 'final'};
  }

  Future<PayLockRecord?> buy({Future<PayLockAnswer> Function()? confirm}) =>
      engine.buy(session: this, asset: _asset, atoms: 1000, sats: 50000, confirm: (_, _) => confirm?.call() ?? Future.value(PayLockAnswer.yes));
  Future<PayLockRecord?> sell() => engine.sell(session: this, asset: _asset, atoms: 1000, sats: 50000, confirm: (_, _) async => PayLockAnswer.yes);
  int at(String what) => did.indexWhere((d) => d.startsWith(what));

  // the session
  @override
  Future<void> send(Map<String, dynamic> msg) async {
    sent.add(msg);
    did.add('send ${msg['type']}');
  }

  @override
  Future<Map<String, dynamic>> recv(List<String> types, Duration timeout) async {
    if (types.contains('pay_lock_locked') && lockFails) throw Exception('The maker failed the lift: $refusal');
    if (types.contains('pay_lock_locked')) return {'type': 'pay_lock_locked', 'pay_lock': {'txid': _lock, 'vout': 0}};
    final r = reply;
    return r is Map<String, dynamic> ? r : throw r;
  }

  @override
  Future<void> fail(String code, String message) async => failed.add(code);
  @override
  Future<void> close() async {}

  // the store
  @override
  Future<List<PayLockRecord>> load() async => (jsonDecode(saved) as List).cast<PayLockRecord>();
  @override
  Future<void> save(List<PayLockRecord> records) async {
    if (saveFails) throw StateError('storage is full');
    saved = jsonEncode(records);
    did.add('save ${records.last['status']}');
  }

  // both chains
  @override
  Future<PayLockTxStatus> txStatus(String txid) async => switch (txid) {
        _ when txid == _pay => (known: mined, confirmed: mined, height: 101, blockHash: 'x', anchorHeight: null),
        _ when txid == _claim || txid == _cancel => (known: false, confirmed: false, height: null, blockHash: null, anchorHeight: null),
        _ => (known: true, confirmed: true, height: 5, blockHash: 'x', anchorHeight: 100),
      };
  @override
  Future<PayLockOutspend> outspend(String txid, int vout) async {
    PayLockOutspend by(String? t) => (known: true, spent: t != null, confirmed: t != null, txid: t);
    if (txid == _lock) return by(claimed ? _claim : refundsMined.firstOrNull);
    return by(taken ? _cancel : null);
  }

  @override
  Future<String> txHex(String txid) async => 'raw$txid';
  @override
  Future<String> broadcast(String hex) async {
    did.add('broadcast $hex');
    if (hex == 'pay') claimed = true;
    if (hex == 'cancel' || hex == 'collect') taken = true;
    if (hex.startsWith('refund') && tip >= 106) refundsMined.add(txidOf(hex));
    return hex == 'collect' ? 'collected' : hex;
  }

  static String txidOf(String hex) => hex == 'lockhex' || hex == 'raw$_lock' ? _lock : hex.startsWith('refund') ? _refund : _claim;

  // Bitcoin
  @override
  Future<int> tipHeight() async => tip;
  @override
  Future<String> blockHash(int height) async => 'h$height';
  @override
  Future<String> header(int height) async => 'header$height';
  @override
  Future<List<String>> blockTxids(String hash) async => ['coinbase'];
  @override
  Future<List<PayLockPaid>> paymentsTo(PayLockScript to) async => paidTo;
  @override
  Future<void> ensure(int sats, List<String> held) async => poor ? throw PayLockException('Your confirmed BTC does not cover this') : null;
  @override
  Future<PayLockSigned> pay(String terms, List<String> held, List<String> aside) async {
    did.add('sign payment');
    heldAtPay = held;
    asideAtPay = aside;
    return (hex: 'pay', txid: _pay, inputs: ['${'22' * 32}:0'], cancelHex: 'cancel', cancelTxid: _cancel);
  }

  @override
  Future<String> collect(int index, String terms, PayLockPaid paid) async => 'collect';

  // Sequentia
  @override
  Future<int> blockTime(String txid) async => DateTime.now().millisecondsSinceEpoch ~/ 1000;
  @override
  Future<int?> tipAnchor() async => 100;
  @override
  Future<List<PayLockPoint>> findLock(String spk) async => [];
  @override
  Future<int> feeAtoms(String asset, int vsize) async => noFee ? throw PayLockException('no fee rate') : 5;
  @override
  Future<PayLockBuilt> buildLock(String terms, Future<Set<String>> Function(List<String>) refused) async {
    did.add('sign lock');
    await refused(['parent']);
    return (hex: 'lockhex', txid: _lock, vout: 0);
  }

  // the kit
  @override
  Future<PayLockSwapKeys> keys(int index) async => (buyer: 'B' * 16, seller: 'S', receiveKey: 'R');
  @override
  Future<PayLockScript> scripts(String terms) async => (spk: 'spk', receiveAddress: 'addr', receiveSpk: 'rspk');
  @override
  Future<List<String>> check(String terms, String lockTx, int vout, int lockAnchor, int btcTip) async => ownReasons;
  @override
  Future<int> topFee(String claim, int value) async => 20;
  @override
  Future<String> signClaim(int index, String terms, String lockTx, int vout, int fee) async => 'claim$fee';
  @override
  Future<String> signRefund(int index, String terms, String lockTx, int vout, int fee) async {
    did.add('sign refund');
    return 'refund$fee';
  }

  @override
  Future<String> complete(String terms, String claim,
          {required int height, required List<String> headers, required List<String> txids, required String coinbase, required String payment, required int lockAnchor}) async =>
      'complete';
  @override
  String txid(String hex) => txidOf(hex);
  @override
  Future<String> sealNote(String lock, String note) async => 'sealed:$lock:$note';
}

void main() {
  test("terms that are not the offer's, not this wallet's, or leave no time are refused", () {
    final want = PayLockWant(asset: _asset, atoms: 1000, sats: 50000, buyer: 'B' * 16);
    expect(payLockTermsRefusal(_terms(), want, 100), isNull);
    for (final (k, v, re) in <(String, Object, String)>[
      ('asset', 'ab', 'offer'), ('atoms', 999, 'offer'), ('price_sat', 50001, 'offer'), ('buyer', 'X', 'keys'), ('seller', 'B' * 16, 'one key'), //
      ('refund_at', 107, 'refund'), ('floor', 100, 'floor'), ('deadline', 103, 'refund'), ('atoms', 1.5, 'usable'), ('fee_pot', {'atoms': 1}, 'fee pot'),
    ]) {
      expect(payLockTermsRefusal({..._terms(), k: v}, want, 100), contains(re), reason: k);
    }
    expect(payLockTermsRefusal({..._terms(), 'deadline': 103, 'refund_at': 103}, want, 100), contains('no time'));
    expect(payLockTermsRefusal({..._terms(), 'deadline': 125, 'refund_at': 125}, want, 100), contains('more than 24'));
    expect(payLockTermsRefusal(null, want, 100), 'no terms');
  });

  test('a purchase: the lock is checked twice before the payment is written down, and written before it is sent', () async {
    final w = World();
    final s = await w.buy();
    expect(s!['status'], PL.done);
    expect(w.at('post /check-lock'), lessThan(w.at('sign payment')), reason: 'nothing is signed before the check');
    expect(w.did.where((d) => d == 'post /check-lock').length, 2);
    expect(w.at('save paying'), allOf(greaterThan(w.at('sign payment')), lessThan(w.at('post /jobs')), lessThan(w.at('broadcast pay'))));
    expect(w.posted!['payment_hex'], 'pay');
    expect(w.posted!['cancel'], 'cancel', reason: 'a service takes the payment back if it does not confirm, this app closed or not');
    expect(jsonEncode(w.sent), isNot(contains('"pay"')), reason: 'the maker is never handed the payment');
  });

  test('a user who says no, or too late, commits nothing', () async {
    final w = World();
    expect(await w.buy(confirm: () async => PayLockAnswer.no), isNull);
    expect(w.failed, ['cancelled']);
    await expectLater(w.buy(confirm: () async => PayLockAnswer.late), throwsA(predicate((e) => '$e'.contains('confirmed in time'))));
    expect(w.did.where((d) => d.startsWith('save') || d.startsWith('sign')), isEmpty);
  });

  test('a maker without the payment lock is told apart, with its own answer kept', () async {
    final w = World()..reply = <String, dynamic>{'type': 'terms', 'btc_amount': 5};
    await expectLater(w.buy(), throwsA(isA<PayLockUnsupported>().having((e) => e.reply!['btc_amount'], 'reply', 5)));
    w.reply = Exception('The maker failed the lift: bad_pubkey');
    await expectLater(w.sell(), throwsA(isA<PayLockUnsupported>()));
    expect(w.saved, '[]');
  });

  test('short of BTC, or an asset the network takes no fee in: the seller is asked for nothing', () async {
    final w = World()..poor = true;
    await expectLater(w.buy(), throwsA(isA<PayLockException>()));
    w
      ..poor = false
      ..noFee = true;
    await expectLater(w.buy(), throwsA(isA<PayLockUnsupported>()));
    expect(w.sent, isEmpty);
  });

  test('a lock that is not payable is never paid, and the purchase ends at the deadline', () async {
    final w = World()..payable = {'payable': false, 'reasons': ['not certified yet']};
    Timer(const Duration(milliseconds: 60), () => w.tip = 103);
    await expectLater(w.buy(), throwsA(predicate((e) => '$e'.contains('not certified yet') && '$e'.contains('Nothing was spent'))));
    expect(w.did, isNot(contains('sign payment')));
    expect(w.engine.list().single['status'], PL.cancelled);
  });

  test('a seller that cannot lock says so, and the purchase ends at once', () async {
    final w = World()..lockFails = true;
    await expectLater(w.buy(), throwsA(predicate((e) => '$e'.contains('could not lock the asset - nothing was spent'))));
    expect(w.engine.list().single['status'], PL.cancelled);
  });

  test("the wallet's own checks count as much as a service's", () async {
    for (final spoil in [(World w) => w.ownReasons = ['leaves'], (World w) => w.payable = {...w.payable, 'anchor_hash': 'other'}, (World w) => w.payable = {...w.payable, 'lock_anchor': 99}]) {
      final w = World();
      spoil(w);
      Timer(const Duration(milliseconds: 40), () => w.tip = 103);
      await expectLater(w.buy(), throwsA(isA<PayLockException>()));
      expect(w.did, isNot(contains('sign payment')));
    }
  });

  test('a seller that asks is told which UTXOs will pay before it locks, and those pay', () async {
    final w = World()..reply = {'type': 'pay_lock_terms', 'pay_lock': {'terms': _terms(), 'notice': true}};
    expect((await w.buy())!['status'], PL.done);
    Map accept(World w) => w.sent.firstWhere((m) => m['type'] == 'pay_lock_accept')['pay_lock'] as Map;
    expect(accept(w), {'coins': [{'txid': 'u1', 'vout': 0, 'sig': 'by 02ab'}]});
    expect(w.at('save agreed') < w.at('send pay_lock_accept'), isTrue);
    expect(w.asideAtPay, ['u1:0']);
    expect(w.heldAtPay, isNot(contains('u1:0')), reason: 'its own UTXOs are not held from it');
    final old = World();
    await old.buy();
    expect(accept(old), isEmpty);
  });

  test("a seller's refusal is said in words the user can act on, and the BTC is free again", () async {
    for (final (code, words) in [('utxo_busy', 'set aside for another swap'), ('utxo_unpaid', 'not paid in time'), ('utxo_unknown', 'held for longer'), ('utxo_spent', 'one confirmation'), ('other', 'could not lock')]) {
      final w = World()
        ..reply = {'type': 'pay_lock_terms', 'pay_lock': {'terms': _terms(), 'notice': true}}
        ..lockFails = true
        ..refusal = '$code said the maker';
      await expectLater(w.buy(), throwsA(predicate((e) => '$e'.contains(words) && '$e'.toLowerCase().contains('nothing was spent'))), reason: code);
      expect(describePayLock(((jsonDecode(w.saved) as List).single as Map).cast()).text, contains(code == 'other' ? 'did not go through' : words));
      expect(w.at('sign payment'), -1);
      final next = World()..saved = w.saved..reply = w.reply;
      await next.buy();
      expect(next.heldAtAside, isEmpty);
    }
  });

  test('UTXOs of an open purchase, or of one given up after the seller locked, are not offered again', () async {
    Map<String, dynamic> record(Map<String, dynamic> over) => {'id': 'other', 'wallet': 'w2', 'role': 'buyer', 'index': 1, 'terms': _terms(), 'status': PL.agreed, 'aside': ['u1:0'], ...over};
    World after(Map<String, dynamic> over) => World()
      ..reply = {'type': 'pay_lock_terms', 'pay_lock': {'terms': _terms(), 'notice': true}}
      ..saved = jsonEncode([record(over)]);
    final at = DateTime.now().add(const Duration(hours: 5)).millisecondsSinceEpoch;
    await expectLater(after({}).buy(), throwsA(predicate((e) => '$e'.contains('still open'))));
    await expectLater(after({'status': PL.cancelled, 'aside_until': at}).buy(), throwsA(predicate((e) => '$e'.contains('did not pay') && '$e'.contains('other BTC'))));
    expect((await after({'status': PL.cancelled, 'aside_until': 1}).buy())!['status'], PL.done);
    expect((await after({'status': PL.done}).buy())!['status'], PL.done);
    // Given up here: a day after the deadline, six blocks away.
    final w = World()
      ..reply = {'type': 'pay_lock_terms', 'pay_lock': {'terms': _terms(), 'notice': true}}
      ..payable = {'payable': false, 'reasons': ['no']};
    Timer(const Duration(milliseconds: 30), () => w.tip = 103);
    await expectLater(w.buy(), throwsA(anything));
    final until = ((jsonDecode(w.saved) as List).single as Map)['aside_until'] as int;
    expect((until - DateTime.now().millisecondsSinceEpoch) / 60000, closeTo(24 * 60 + 30, 1));
  });

  test('a payment that cannot be written down is not sent', () async {
    final w = World();
    var writes = 0;
    final s = w.engine.buy(session: w, asset: _asset, atoms: 1000, sats: 50000, confirm: (_, _) async => PayLockAnswer.yes);
    // The storage fills between the check and the payment.
    Timer.periodic(const Duration(microseconds: 100), (t) {
      if (w.did.contains('sign payment') || writes++ > 100000) {
        w.saveFails = true;
        t.cancel();
      }
    });
    w.payable = {'payable': false, 'reasons': ['wait']};
    await Future<void>.delayed(const Duration(milliseconds: 20));
    w
      ..saveFails = true
      ..payable = {'payable': true, 'lock_anchor': 100, 'anchor_hash': 'h100'};
    Timer(const Duration(milliseconds: 60), () => w
      ..tip = 103
      ..saveFails = false);
    await expectLater(s, throwsA(isA<PayLockException>()));
    expect(w.did, contains('sign payment'));
    expect(w.did.where((d) => d == 'broadcast pay' || d == 'post /jobs'), isEmpty);
  });

  test('a payment that does not confirm in time is taken back', () async {
    final w = World();
    final e = PayLockEngine(btc: _NoClaim(w), seq: w, kit: w, store: w, services: w.engine.services, ask: w.engine.ask, walletId: () => 'w1', poll: const Duration(milliseconds: 1));
    Timer(const Duration(milliseconds: 40), () => w.tip = 104);
    final s = await e.buy(session: w, asset: _asset, atoms: 1000, sats: 50000, confirm: (_, _) async => PayLockAnswer.yes);
    expect(w.did, contains('broadcast cancel'));
    expect((s!['status'], s['returned']), (PL.cancelled, _cancel));
    expect(describePayLock(s).text, contains('took it back'));
  });

  test('a closed app goes on from its record, once, and only with its own wallet', () async {
    final w = World();
    w.saved = jsonEncode([{'id': 'x', 'wallet': 'w1', 'role': 'buyer', 'index': 1, 'terms': _terms(), 'status': PL.agreed, 'created': 1}]);
    w.wallet = 'other';
    await w.engine.resume();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(w.did, isEmpty);
    w.wallet = 'w1';
    await Future.wait([w.engine.resume(), w.engine.resume()]);
    // No message now: the lock is looked for on the chain, and there is none until the deadline.
    w.tip = 103;
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(w.engine.list().single['status'], PL.cancelled);
  });

  test('records that do not read stop every write, and are read again', () async {
    final w = World()..saved = 'not json';
    await expectLater(w.buy(), throwsA(isA<FormatException>()));
    expect(w.saved, 'not json');
    w.saved = '[]';
    expect((await w.buy())!['status'], PL.done);
  });

  test('a sale: the way back is with a service before the lock is sent, and the bitcoin is moved home', () async {
    final w = World()..paidTo = [(txid: _pay, vout: 0, value: 50000, confirmed: true, height: 101)];
    w
      ..mined = true
      ..tip = 100;
    final sale = w.sell();
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(w.at('post /refunds'), allOf(greaterThan(w.at('sign refund')), lessThan(w.at('save locking')), lessThan(w.at('broadcast lockhex'))));
    expect(w.at('send pay_lock_locked'), greaterThan(w.at('broadcast lockhex')));
    expect(w.did.where((d) => d == 'broadcast collect').length, 1, reason: 'moved once');
    w.engine.stop();
    expect((await sale)!['collected'], {'$_pay:0': 'collected'});
  });

  test('no service takes the way back: nothing is locked', () async {
    final w = World()..refundTaken = false;
    await expectLater(w.sell(), throwsA(predicate((e) => '$e'.contains('took the refund'))));
    expect(w.did.where((d) => d.startsWith('broadcast') || d.startsWith('save')), isEmpty);
    expect(w.failed, ['lock_failed']);
  });

  test('nobody pays: the asset comes home, whoever sends the refund', () async {
    final w = World();
    Timer(const Duration(milliseconds: 30), () => w.tip = 106);
    final s = await w.sell();
    expect((s!['status'], s['refund_txid']), (PL.refunded, _refund));
  });

  group('a sale found from the phrase', () {
    core.PayLockCandidate candidate() => core.PayLockCandidate(txid: _lock, vout: 0, asset: _asset, atoms: BigInt.from(1000), script: 'spk', txHex: 'lockhex');

    test('not paid yet: from the note a service keeps, and it goes on', () async {
      final w = World(), f = _Finder([candidate()], note: jsonEncode({'index': 7, 'terms': _terms()}));
      final e = PayLockEngine(
          btc: w, seq: w, kit: w, store: w, services: w.engine.services, walletId: () => 'w1', poll: const Duration(milliseconds: 1), //
          ask: (v, m, p, [b]) async => p.startsWith('/refunds/') ? {'note': 'sealed', 'refund_txids': [_refund]} : await w.engine.ask(v, m, p, b));
      final checked = <String>{};
      final found = await PayLockRecovery(engine: e, finder: f).find(checked);
      expect(found.single, containsPair('refund_ids', [_refund]));
      expect(found.single['terms'], _terms());
      expect(checked, isEmpty, reason: 'looked at again until it ends');
      expect(await e.adopt(found.single), isTrue);
      expect(await e.adopt(found.single), isFalse);
      expect(await PayLockRecovery(engine: e, finder: f).find(checked), isEmpty, reason: 'known now');
      e.stop();
    });

    test('already claimed: from the chain alone, until its bitcoin is home', () async {
      final w = World()
        ..claimed = true
        ..down = true
        ..paidTo = [(txid: _pay, vout: 0, value: 50000, confirmed: true, height: 101)];
      final f = _Finder([candidate()], sale: core.PayLockSale(index: 7, terms: jsonEncode(_terms())));
      final checked = <String>{};
      expect((await PayLockRecovery(engine: w.engine, finder: f).find(checked)).single['index'], 7);
      w.taken = true; // the payment was moved
      expect(await PayLockRecovery(engine: w.engine, finder: f).find(checked), isEmpty);
      expect(checked, {_lock}, reason: 'at its end: no other look');
    });

    test('no service answers: not known yet, never taken as none', () async {
      final w = World()..down = true, checked = <String>{};
      expect(await PayLockRecovery(engine: w.engine, finder: _Finder([candidate()])).find(checked), isEmpty);
      expect(checked, isEmpty);
    });
  });
}

/// The Bitcoin of a [World] whose payments no miner takes.
class _NoClaim implements PayLockBtc {
  _NoClaim(this.w);
  final World w;
  @override
  Future<String> broadcast(String hex) async {
    if (hex == 'pay') return hex;
    return w.broadcast(hex);
  }

  @override
  dynamic noSuchMethod(Invocation i) => switch (i.memberName) {
        #tipHeight => w.tipHeight(),
        #blockHash => w.blockHash(i.positionalArguments[0] as int),
        #txStatus => w.txStatus(i.positionalArguments[0] as String),
        #outspend => w.outspend(i.positionalArguments[0] as String, i.positionalArguments[1] as int),
        #ensure => w.ensure(0, const []),
        #pay => w.pay('', const [], const []),
        _ => super.noSuchMethod(i),
      };
}

class _Finder implements PayLockFinder {
  _Finder(this.list, {this.note, this.sale});
  final List<core.PayLockCandidate> list;
  final String? note;
  final core.PayLockSale? sale;
  @override
  Future<List<core.PayLockCandidate>> candidates(Set<String> checked) async => [for (final c in list) if (!checked.contains(c.txid)) c];
  @override
  Future<core.PayLockSale?> saleOfClaim(String claimTx, core.PayLockCandidate lock, int blockTime) async => sale;
  @override
  Future<String?> openNote(String lock, String sealed) async => note;
}
