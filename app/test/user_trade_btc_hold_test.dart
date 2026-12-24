// Hold-invoice BTC purchase flow (data/user_trade_btc.dart through data/user_trade.dart):
// non-blocking pay (wait: false), persistence before pay, desk-cancel recovery, pre-pay and
// post-pay restart recovery, local 'none' desk-check guard, library-known preimage adoption,
// and v1 backward-compatibility fallback.
import 'dart:convert';

import 'package:ambra/src/data/btc_lightning.dart';
import 'package:ambra/src/data/lsp_client.dart';
import 'package:ambra/src/data/user_trade.dart';
import 'package:ambra/src/data/user_trade_btc.dart';
import 'package:flutter_test/flutter_test.dart';

import 'btc_lightning_test.dart' show inv0, withHash;
import 'user_trade_btc_test.dart' show StandIn, h, p, x;

class HoldBtc implements BtcLightning {
  HoldBtc(this.s);
  final HoldStandIn s;

  @override
  Future<BigInt> balance() async => BigInt.from(500000);

  @override
  Future<Map<String, dynamic>> invoice({required BigInt sats, String description = 'trade'}) async =>
      {'invoice': 'lnbcrt-wallet', 'payment_hash': h, 'expires_at': s.nowMs ~/ 1000 + 3600};

  @override
  Future<Map<String, dynamic>> decode(String invoice) async => {
        'sats': s.makerSats ?? s.lastWant,
        'payment_hash': h,
        'expires_at': s.nowMs ~/ 1000 + s.invoiceLeftSeconds,
        'min_final_cltv': 18,
      };

  @override
  Future<Map<String, dynamic>> invoiceStatus(String hash) async => {'status': 'unpaid'};

  @override
  Future<void> cancelInvoice(String hash) async {}

  @override
  Future<Map<String, dynamic>> pay({required String invoice, BigInt? maxFeeSats, int? maxDelay, bool wait = true}) async {
    s.paySnapshots.add(s.stored);
    s.btcPaid.add(invoice);
    s.payWaits.add(wait);
    s.maxDelay = maxDelay;
    if (s.payThrows != null) throw s.payThrows!;
    return Map<String, dynamic>.from(s.payResult);
  }

  @override
  Future<Map<String, dynamic>> payStatus(String hash) async {
    if (s.payStatusThrows != null) throw s.payStatusThrows!;
    return Map<String, dynamic>.from(s.payStatusResult);
  }

  @override
  Future<({BigInt fee, int delay})?> payRoute(String invoice) async => s.route;
}

class HoldStandIn extends StandIn {
  int nowMs = 1700000000000;
  int invoiceLeftSeconds = 300; // 5 min hold TTL, well below v1's 2400s floor
  Object? deskHold = true; // true | false | null (omitted)
  Map<String, dynamic> lockResponse = {'swap': 's-hold', 'state': 'awaiting_hold', 'leg': null};
  Object? lockThrows;
  String? deskPaidState;
  bool deskPaidThrows = false;
  Map<String, dynamic> payResult = {'state': 'pending'};
  Object? payThrows;
  Map<String, dynamic> payStatusResult = {'state': 'pending'};
  Object? payStatusThrows;
  Object? claimThrows;
  int claimCalls = 0;
  int postPreimageCalls = 0;
  final paySnapshots = <String?>[];
  final lockSnapshots = <String?>[];

  @override
  Future<dynamic> run(String cmd, Map<String, dynamic> a) async {
    if (cmd == 'lightning_post_preimage') {
      postPreimageCalls++;
      return super.run(cmd, a);
    }
    if (cmd == 'lightning_receive_preimage') {
      claimCalls++;
      if (claimThrows != null) {
        final err = claimThrows!;
        claimThrows = null;
        throw err;
      }
      return super.run(cmd, a);
    }
    return super.run(cmd, a);
  }

  @override
  Future<Map<String, dynamic>> fetchJson(String url, {Map<String, dynamic>? post}) async {
    if (url.endsWith('/v1/quotes')) {
      return {
        'quotes': [
          {'give_asset': x, 'want_asset': 'BTC', 'rate_num': '1', 'rate_den': '2', 'min_give': '1000', 'max_give': '1000000'},
        ]
      };
    }
    posts.add([url.split('/v1/btc/').last, post]);
    if (url.endsWith('/v1/btc/firm')) {
      final give = BigInt.parse('${post!['give']}');
      lastWant = (give + BigInt.one) ~/ BigInt.two;
      return {
        'swap': 's-hold',
        'invoice': 'lnbcrt-maker-hold',
        'give': post['give'],
        'want': '$lastWant',
        'expires_at': nowMs ~/ 1000 + 300,
        if (deskHold != null) 'hold': deskHold,
      };
    }
    if (url.endsWith('/v1/btc/lock')) {
      locks++;
      lockSnapshots.add(stored);
      if (lockThrows != null) throw lockThrows!;
      return Map<String, dynamic>.from(lockResponse);
    }
    if (url.endsWith('/v1/btc/paid')) {
      if (deskPaidThrows) throw Exception('desk unreachable');
      return {'swap': post?['swap'], if (deskPaidState != null) 'state': deskPaidState};
    }
    return {};
  }
}

UserTradeEngine holdEngine(HoldStandIn s) {
  final btc = HoldBtc(s);
  return UserTradeEngine(UserTradeDeps(
    run: s.run,
    fetchJson: s.fetchJson,
    makers: () => ['http://m'],
    relayBook: (_, _) async => const [],
    admitted: () async => (
      pairs: {
        'chains': {
          'g': {
            'pairs': [
              {'pay': 'BTC', 'receive': x, 'sources': ['btc-gateway']}
            ]
          }
        }
      },
      genesis: 'g',
    ),
    read: () async => s.stored,
    write: (v) async => s.stored = v,
    btc: () => btc,
    now: () => s.nowMs,
  ));
}

void main() {
  test('hold-first happy path: sends hold: true, persists before lock & pay(wait: false), nudges /v1/btc/paid, claims and settles', () async {
    final s = HoldStandIn()
      ..makerSats = BigInt.from(50000)
      ..claimed = '${100000 - 616}'
      ..namesLeaf = true;
    final eng = holdEngine(s);

    final q = await eng.quote(pay: 'BTC', receive: x, amount: BigInt.from(50000));
    expect(q.ok, isTrue, reason: q.why);
    final firmPost = s.posts.firstWhere((e) => e[0] == 'firm')[1] as Map;
    expect(firmPost['hold'], isTrue, reason: 'wallet requests hold: true');

    var r = await eng.confirm(q.choice!, q.ticket!);
    expect(r['hold'], isTrue);
    expect(r['state'], 'sent');
    expect(r['payAnswered'], isTrue);
    expect(r['payCalledAt'], s.nowMs);
    expect(s.payWaits, [false], reason: 'non-blocking hold payment');

    // Trade state persisted BEFORE /v1/btc/lock and BEFORE pay was called.
    final atLock = (jsonDecode(s.lockSnapshots.single!) as List).single as Map;
    expect(atLock['hold'], isTrue);
    expect(atLock['invoiceX'], 'lnsqrt-x');
    final atPay = (jsonDecode(s.paySnapshots.single!) as List).single as Map;
    expect(atPay['state'], 'sent');
    expect(atPay['payCalledAt'], s.nowMs);
    expect(atPay['payAnswered'], isFalse);

    // /v1/btc/lock called before /v1/btc/paid nudge.
    final names = [for (final e in s.posts) e[0]];
    expect(names.indexOf('lock'), greaterThanOrEqualTo(0));
    expect(names.indexOf('paid'), greaterThan(names.indexOf('lock')));

    // followFast keeps polling fast while waiting for the desk to settle the hold.
    expect(followFast([r], s.nowMs + kFollowFastMs + 1000), isTrue);
    expect(followFast([r], s.nowMs + kSlowSettleMin * 60000 + 1000), isFalse);

    // While HTLC is held pending, advance nudges /v1/btc/paid and stays sent.
    r = await eng.advance((await eng.records()).first);
    expect(r['state'], 'sent');
    expect(r['preimage'], isNull);
    expect(s.posts.where((e) => e[0] == 'paid').length, 2);

    // Desk locks htlc-1 and settles hold -> payStatus returns complete with preimage.
    s.receives[h]!['state'] = 'issuing';
    s.payStatusResult = {'state': 'complete', 'preimage': p};
    r = await eng.advance((await eng.records()).first);
    expect(r['preimage'], p);
    expect(s.posted, p);
    expect(r['receiveState'], 'received');
    expect(s.calls.indexOf('lightning_post_preimage'), lessThan(s.calls.indexOf('lightning_receive_preimage')));
    expect((r['settleTargets'] as List).single['leaf_id'], 'r1');
    expect(r['settle'], isNotNull);

    // Settle round finishes -> trade settled.
    for (final pt in s.parts) {
      pt['state'] = 'released';
      pt['new_leaves'] = [
        {'state': 'live'}
      ];
    }
    r = await eng.advance((await eng.records()).first);
    expect(r['state'], 'settled');
  });

  test('hold-first invoice expiry floor: rejects invoice with less than kHoldInvoiceLeftSeconds left', () async {
    final s = HoldStandIn()
      ..makerSats = BigInt.from(50000)
      ..invoiceLeftSeconds = kHoldInvoiceLeftSeconds - 1;
    final eng = holdEngine(s);
    final q = await eng.quote(pay: 'BTC', receive: x, amount: BigInt.from(50000));
    expect(q.ok, isFalse);
    expect(s.posts.any((e) => e[0] == 'release'), isTrue);
  });

  test('desk-cancel recovery: payStatus returning none with desk void returns trade and releases offer', () async {
    final s = HoldStandIn()
      ..makerSats = BigInt.from(50000)
      ..claimed = '${100000 - 616}';
    final eng = holdEngine(s);
    final q = await eng.quote(pay: 'BTC', receive: x, amount: BigInt.from(50000));
    var r = await eng.confirm(q.choice!, q.ticket!);
    expect(r['state'], 'sent');

    // Desk cancels hold -> Bark fails back and drops payment -> payStatus returns none.
    s.payStatusResult = {'state': 'none'};
    s.deskPaidState = 'void';
    r = await eng.advance((await eng.records()).first);
    expect(r['state'], 'returned');
    expect(r['preimage'], isNull);
    expect(s.posts.any((e) => e[0] == 'release'), isTrue);
  });

  test('refused /v1/btc/lock (throw, terminal state, missing state, or mismatched swap) never calls btc.pay and returns trade', () async {
    // 1. /v1/btc/lock throws (409).
    final s1 = HoldStandIn()
      ..makerSats = BigInt.from(50000)
      ..lockThrows = Exception('the offer lapsed');
    final eng1 = holdEngine(s1);
    final q1 = await eng1.quote(pay: 'BTC', receive: x, amount: BigInt.from(50000));
    final r1 = await eng1.confirm(q1.choice!, q1.ticket!);
    expect(r1['state'], 'returned');
    expect(s1.btcPaid, isEmpty);
    expect(s1.posts.any((e) => e[0] == 'release'), isTrue);

    // 2. /v1/btc/lock answers terminal state, missing state, or mismatched swap.
    for (final bad in const [
      {'swap': 's-hold', 'state': 'lapsed'},
      {'swap': 's-hold', 'state': 'offered'},
      {'swap': 'other-swap', 'state': 'awaiting_hold'},
      <String, dynamic>{},
    ]) {
      final s2 = HoldStandIn()
        ..makerSats = BigInt.from(50000)
        ..lockResponse = Map<String, dynamic>.from(bad);
      final eng2 = holdEngine(s2);
      final q2 = await eng2.quote(pay: 'BTC', receive: x, amount: BigInt.from(50000));
      final r2 = await eng2.confirm(q2.choice!, q2.ticket!);
      expect(r2['state'], 'returned', reason: 'bad lock ack $bad must be rejected');
      expect(s2.btcPaid, isEmpty, reason: 'bad lock ack $bad must never call btc.pay');
      expect(s2.posts.any((e) => e[0] == 'release'), isTrue);
    }
  });

  test('immediate pay failure on confirm returns trade and releases offer', () async {
    final s = HoldStandIn()
      ..makerSats = BigInt.from(50000)
      ..payResult = {'state': 'failed', 'reason': 'no route'};
    final eng = holdEngine(s);
    final q = await eng.quote(pay: 'BTC', receive: x, amount: BigInt.from(50000));
    final r = await eng.confirm(q.choice!, q.ticket!);
    expect(r['state'], 'returned');
    expect(r['why'], 'no route');
    expect(s.posts.any((e) => e[0] == 'release'), isTrue);
  });

  test('immediate pay complete on confirm persists preimage and next advance claims and settles', () async {
    final s = HoldStandIn()
      ..makerSats = BigInt.from(50000)
      ..claimed = '${100000 - 616}'
      ..namesLeaf = true
      ..payResult = {'state': 'complete', 'preimage': p};
    final eng = holdEngine(s);
    final q = await eng.quote(pay: 'BTC', receive: x, amount: BigInt.from(50000));
    var r = await eng.confirm(q.choice!, q.ticket!);
    expect(r['state'], 'sent');
    expect(r['preimage'], p);
    expect(s.posts.where((e) => e[0] == 'paid'), isEmpty);

    s.receives[h]!['state'] = 'issuing';
    r = await eng.advance((await eng.records()).first);
    expect(r['receiveState'], 'received');
    expect(s.posted, p);
    for (final pt in s.parts) {
      pt['state'] = 'released';
      pt['new_leaves'] = [
        {'state': 'live'}
      ];
    }
    r = await eng.advance((await eng.records()).first);
    expect(r['state'], 'settled');
  });

  test('restart recovery (pre-pay): app restarts after receive created in confirming or sent without payCalledAt; never auto-pays stale offer', () async {
    // Case A: crashed in 'confirming' after lightning_receive created the receive, before /v1/btc/lock or pay.
    final s1 = HoldStandIn()..payStatusResult = {'state': 'none'};
    s1.receives[h] = {'state': 'waiting'};
    s1.stored = jsonEncode([
      {
        'id': 't-pre-1',
        'source': 'btc-gateway',
        'dir': 'buy',
        'state': 'confirming',
        'hold': true,
        'maker': 'http://m',
        'swap': 's-hold',
        'hash': h,
        'invoiceBtc': 'lnbcrt-maker-hold',
        'invoiceX': 'lnsqrt-x',
        'sats': '50000',
        'minFinalCltv': 18,
        'routeFee': '0',
        'routeDelay': 18,
        'receiveAsset': x,
        'claimed': '${100000 - 616}',
        'at': s1.nowMs,
        'ticket': {'payAsset': 'BTC', 'receiveAsset': x},
      }
    ]);
    final eng1 = holdEngine(s1);
    final r1 = await eng1.advance((await eng1.records()).first);
    expect(r1['state'], 'returned');
    expect(r1['why'], 'the trade did not finish starting');
    expect(s1.btcPaid, isEmpty, reason: 'must never auto-pay a stale offer after restart');
    expect(s1.posts.any((e) => e[0] == 'release'), isTrue);

    // Case B: crashed in 'sent' after /v1/btc/lock, before payCalledAt was written.
    final s2 = HoldStandIn()..payStatusResult = {'state': 'none'};
    s2.receives[h] = {'state': 'waiting'};
    s2.stored = jsonEncode([
      {
        'id': 't-pre-2',
        'source': 'btc-gateway',
        'dir': 'buy',
        'state': 'sent',
        'hold': true,
        'maker': 'http://m',
        'swap': 's-hold',
        'hash': h,
        'invoiceBtc': 'lnbcrt-maker-hold',
        'invoiceX': 'lnsqrt-x',
        'sats': '50000',
        'minFinalCltv': 18,
        'routeFee': '0',
        'routeDelay': 18,
        'receiveAsset': x,
        'claimed': '${100000 - 616}',
        'at': s2.nowMs,
        'sentAt': s2.nowMs,
        'ticket': {'payAsset': 'BTC', 'receiveAsset': x},
      }
    ]);
    final eng2 = holdEngine(s2);
    final r2 = await eng2.advance((await eng2.records()).first);
    expect(r2['state'], 'returned');
    expect(r2['why'], 'the trade did not finish starting');
    expect(s2.btcPaid, isEmpty);
    expect(s2.posts.any((e) => e[0] == 'release'), isTrue);
  });

  test('restart recovery (post-pay): unanswered pay waits up to kPaySettleMs when payStatus is none, then returns if desk is not live', () async {
    final s = HoldStandIn()
      ..makerSats = BigInt.from(50000)
      ..payThrows = Exception('connection dropped before answer')
      ..payStatusResult = {'state': 'none'}
      ..deskPaidState = 'awaiting_hold';
    final eng = holdEngine(s);
    final q = await eng.quote(pay: 'BTC', receive: x, amount: BigInt.from(50000));
    var r = await eng.confirm(q.choice!, q.ticket!);
    expect(r['state'], 'sent');
    expect(r['payCalledAt'], s.nowMs);
    expect(r['payAnswered'], isFalse);

    // Within kPaySettleMs: treat 'none' as pending (call may still start payment).
    s.nowMs += kPaySettleMs - 1000;
    r = await eng.advance((await eng.records()).first);
    expect(r['state'], 'sent');
    expect(s.btcPaid.length, 1, reason: 'never calls pay a second time');

    // Past kPaySettleMs and desk still awaiting_hold -> returned cleanly.
    s.nowMs += 2000;
    r = await eng.advance((await eng.records()).first);
    expect(r['state'], 'returned');
    expect(s.posts.any((e) => e[0] == 'release'), isTrue);
  });

  test('local payStatus none desk-check guard: transient desk error stays sent, active/settled desk stays sent, then adopts library-known preimage', () async {
    final s = HoldStandIn()
      ..makerSats = BigInt.from(50000)
      ..claimed = '${100000 - 616}'
      ..namesLeaf = true;
    final eng = holdEngine(s);
    final q = await eng.quote(pay: 'BTC', receive: x, amount: BigInt.from(50000));
    await eng.confirm(q.choice!, q.ticket!);

    // Transient error calling /v1/btc/paid when payStatus is none must stay sent (inconclusive).
    s.payStatusResult = {'state': 'none'};
    s.deskPaidThrows = true;
    var r = await eng.advance((await eng.records()).first);
    expect(r['state'], 'sent', reason: 'transient desk error must not abandon trade');
    s.deskPaidThrows = false;

    // Simulate local BTC store reset: payStatus returns none while desk is active/settled.
    for (final state in const ['locking', 'locked', 'settled', 'done']) {
      s.deskPaidState = state;
      r = await eng.advance((await eng.records()).first);
      expect(r['state'], 'sent', reason: 'must not abandon while desk reports $state');
    }

    // Operator delivers preimage via library sync -> wallet adopts preimage, claims, and settles!
    s.receives[h]!['state'] = 'issuing';
    s.receives[h]!['preimage'] = p;
    r = await eng.advance((await eng.records()).first);
    expect(r['preimage'], p);
    expect(r['receiveState'], 'received');
    expect(s.posted, p);

    for (final pt in s.parts) {
      pt['state'] = 'released';
      pt['new_leaves'] = [
        {'state': 'live'}
      ];
    }
    r = await eng.advance((await eng.records()).first);
    expect(r['state'], 'settled');
  });

  test('transient lightning_receive_preimage error retries on next advance without re-posting preimage', () async {
    final s = HoldStandIn()
      ..makerSats = BigInt.from(50000)
      ..claimed = '${100000 - 616}'
      ..namesLeaf = true;
    final eng = holdEngine(s);
    final q = await eng.quote(pay: 'BTC', receive: x, amount: BigInt.from(50000));
    await eng.confirm(q.choice!, q.ticket!);

    s.receives[h]!['state'] = 'issuing';
    s.payStatusResult = {'state': 'complete', 'preimage': p};
    s.claimThrows = Exception('operator busy');

    var r = await eng.advance((await eng.records()).first);
    expect(r['preimage'], p);
    expect(r['posted'], isTrue);
    expect(r['receiveState'], 'issuing');
    expect(s.postPreimageCalls, 1);
    expect(s.claimCalls, 1);

    // Next advance skips postPreimage (already posted) and succeeds claiming.
    r = await eng.advance((await eng.records()).first);
    expect(r['receiveState'], 'received');
    expect(s.postPreimageCalls, 1);
    expect(s.claimCalls, 2);
  });

  test('v1 fallback: desk omitting hold or returning hold: false runs v1 wait-first flow with wait: true', () async {
    for (final holdFlag in [null, false]) {
      final s = HoldStandIn()
        ..deskHold = holdFlag
        ..makerSats = BigInt.from(50000)
        ..claimed = '${100000 - 616}'
        ..invoiceLeftSeconds = 7200
        ..payResult = {'state': 'complete', 'preimage': p}
        ..payStatusResult = {'state': 'none'};
      final eng = holdEngine(s);
      final q = await eng.quote(pay: 'BTC', receive: x, amount: BigInt.from(50000));
      expect(q.ok, isTrue, reason: 'hold=$holdFlag: ${q.why}');

      var r = await eng.confirm(q.choice!, q.ticket!);
      expect(r['hold'], isNull);
      expect(r['state'], 'waiting', reason: 'v1 waits for desk lock before paying');
      expect(s.btcPaid, isEmpty);

      s.receives[h]!['state'] = 'issuing';
      s.ready = true;
      r = await eng.advance((await eng.records()).first);
      expect(s.btcPaid.length, 1);
      expect(s.payWaits, [true], reason: 'v1 uses blocking wait: true');
      expect(r['preimage'], p);
    }
  });

  test('HostedBtcLightning hold-invoice flow: timeout during held pay falls back to pending, nudges desk, then claims and settles on complete', () async {
    final bolt11 = withHash(inv0, h);
    // inv0 was created at 1496314658 with 60s expiry (expires_at = 1496314718) and 250,000 sat.
    final nowMs = 1496314658000;
    final lsp = _HoldFakeLsp();
    String? holdStore;
    final hosted = HostedBtcLightning(
      lsp: lsp,
      nodeKey: () async => 'btc:02aa',
      spendable: () async => BigInt.from(500000),
      read: () async => holdStore,
      write: (v) async => holdStore = v,
      now: () => nowMs,
    );

    final s = HoldStandIn()
      ..nowMs = nowMs
      ..claimed = '${500000 - 616}'
      ..namesLeaf = true;
    final eng = UserTradeEngine(UserTradeDeps(
      run: s.run,
      fetchJson: (url, {post}) async {
        if (url.endsWith('/v1/quotes')) {
          return {
            'quotes': [
              {'give_asset': x, 'want_asset': 'BTC', 'rate_num': '1', 'rate_den': '2', 'min_give': '1000', 'max_give': '1000000'},
            ]
          };
        }
        s.posts.add([url.split('/v1/btc/').last, post]);
        if (url.endsWith('/v1/btc/firm')) {
          return {
            'swap': 's-hosted',
            'invoice': bolt11,
            'give': post!['give'],
            'want': '250000',
            'expires_at': nowMs ~/ 1000 + 300,
            'hold': true,
          };
        }
        if (url.endsWith('/v1/btc/lock')) return {'swap': 's-hosted', 'state': 'awaiting_hold', 'leg': null};
        if (url.endsWith('/v1/btc/paid')) return {'swap': 's-hosted', 'state': lsp.deskState};
        return {};
      },
      makers: () => ['http://m'],
      relayBook: (_, _) async => const [],
      admitted: () async => (
        pairs: {
          'chains': {
            'g': {
              'pairs': [
                {'pay': 'BTC', 'receive': x, 'sources': ['btc-gateway']}
              ]
            }
          }
        },
        genesis: 'g',
      ),
      read: () async => s.stored,
      write: (v) async => s.stored = v,
      btc: () => hosted,
      now: () => nowMs,
    ));

    final q = await eng.quote(pay: 'BTC', receive: x, amount: BigInt.from(250002));
    expect(q.ok, isTrue, reason: q.why);

    // Hosted LSP /node/pay times out with 502 while HTLC is held -> payStatus reports pending.
    lsp.payErr = LspHttpException(502, 'pay: timed out');
    lsp.status = {'state': 'pending'};
    var r = await eng.confirm(q.choice!, q.ticket!);
    expect(r['hold'], isTrue);
    expect(r['state'], 'sent');
    expect(r['payAnswered'], isTrue);
    expect(s.posts.any((e) => e[0] == 'paid'), isTrue);

    // Desk settles hold -> hosted payStatus returns complete with preimage -> claim and settle.
    s.receives[h]!['state'] = 'issuing';
    lsp.status = {'state': 'complete', 'preimage': p};
    lsp.deskState = 'settled';
    r = await eng.advance((await eng.records()).first);
    expect(r['preimage'], p);
    expect(r['receiveState'], 'received');
    for (final pt in s.parts) {
      pt['state'] = 'released';
      pt['new_leaves'] = [
        {'state': 'live'}
      ];
    }
    r = await eng.advance((await eng.records()).first);
    expect(r['state'], 'settled');
  });
}

class _HoldFakeLsp implements BtcLsp {
  Object? payErr;
  Map<String, dynamic> status = {'state': 'none'};
  String deskState = 'awaiting_hold';

  @override
  Future<Map<String, dynamic>> invoice(Map<String, dynamic> body) async => throw UnimplementedError();

  @override
  Future<Map<String, dynamic>> invoiceStatus(String nodeKey, String hash) async => throw UnimplementedError();

  @override
  Future<void> settle(String nodeKey, String hash, String preimage) async => throw UnimplementedError();

  @override
  Future<Map<String, dynamic>> pay(Map<String, dynamic> body) async {
    if (payErr != null) throw payErr!;
    return {'paid': true, 'preimage': p};
  }

  @override
  Future<Map<String, dynamic>> payStatus(String nodeKey, String hash) async => Map<String, dynamic>.from(status);

  @override
  Future<Map<String, dynamic>> payQuote(String nodeKey, String bolt11) async => {'route_found': true, 'fee_msat': 1001, 'delay': 52};
}
