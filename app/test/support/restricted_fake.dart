import 'package:ambra/src/data/restricted_engine.dart';
import 'package:ambra/src/data/restricted_trade.dart';
import 'package:ambra/src/data/user_trade.dart';

final restrictedAsset = 'aa' * 32, paymentAsset = 'bb' * 32;

class FakeRestrictedHost extends RestrictedHost {
  bool online = true,
      enrolled = true,
      refused = false,
      lost = false,
      spending = false;
  BigInt balance = BigInt.from(100000),
      arriving = BigInt.zero,
      tradeFee = BigInt.from(7);
  BigInt? limit;
  String chain = 'pending';
  Map<String, dynamic>? move;
  Object? moveError;
  int takes = 0, ensures = 0;
  final checks = <BigInt>[];
  List<Map<String, dynamic>>? pinned;
  List<Map<String, dynamic>> offers = [];
  FakeRestrictedHost() {
    offers = [
      {
        '_verified': true,
        'offer_id': 'offer',
        'pair': {'base_asset': restrictedAsset, 'quote_asset': paymentAsset},
        'trade_dir': 'TRADE_DIR_SELL',
        'base_amount': '300',
        'want_amount': '500',
        'offer_amount': '450',
        'restricted': {'policy_server': 'test'},
      },
    ];
  }
  @override
  Future<bool> available() async => online;
  @override
  bool isRestricted(String a) => a == restrictedAsset;
  @override
  String name(String a) => a == restrictedAsset ? 'BOND' : 'USD';
  @override
  Future<List<Map<String, dynamic>>> book(String p, String r) async => offers;
  @override
  Future<List<String>> sellers(String a, {required bool sell}) async => [
    paymentAsset,
  ];
  @override
  Future<RestrictedCard?> eligible(String a, BigInt n) async {
    checks.add(n);
    return !enrolled
        ? approvalCard({'code': 'unregistered'}, {'ticker': 'BOND'}, 'AID')
        : limit != null && n > limit!
        ? approvalCard({'code': 'limit'}, {'ticker': 'BOND'}, 'AID')
        : null;
  }

  @override
  Future<BigInt> held(String a) async => balance;
  @override
  Future<BigInt> onItsWay(String a) async => arriving;
  @override
  Future<String?> feeAsset(String p, String r) async => isRestricted(p) ? r : p;
  @override
  Future<BigInt> fee(String a) async => tradeFee;
  @override
  Future<Map<String, dynamic>?> moveQuote(
    List<Map<String, dynamic>> needs,
  ) async {
    if (moveError != null) throw moveError!;
    return move;
  }

  @override
  Future<void> ensure(
    List<Map<String, dynamic>> needs, {
    int? walletGeneration,
  }) async {
    ensures++;
  }

  @override
  Future<String> take(
    RestrictedChoice c,
    Future<void> Function(String, List<Map<String, dynamic>>) onTxid, {
    int? walletGeneration,
  }) async {
    takes++;
    pinned = c.only;
    if (refused) throw StateError('refused');
    await onTxid('tx', [
      {'txid': 'own', 'vout': 0},
    ]);
    if (lost) throw StateError('lost response');
    return 'tx';
  }

  @override
  Future<String> status(String txid) async {
    if (chain == 'error') throw StateError('offline');
    return chain;
  }

  @override
  Future<String> address() async => 'own-address';
  @override
  Future<bool> unspent(Map outpoint) async => !spending;
}

UserTradeEngine restrictedTestEngine(FakeRestrictedHost host) {
  String? stored;
  return UserTradeEngine(
    UserTradeDeps(
      restricted: host,
      run: (c, a) async => [],
      fetchJson: (u, {post}) async => {},
      makers: () => [],
      relayBook: (p, r) async => [],
      admitted: () async => (pairs: null, genesis: null),
      read: () async => stored,
      write: (v) async {
        stored = v;
      },
    ),
  );
}
