// ---------------------------------------------------------------------------
// paylock_host.dart: what paylock.dart needs of a wallet, over two Esplora servers and ambra_core.
// The twin of the web wallet's paylock-host.js. No Flutter, so the proof on real nodes
// (tool/paylock_regtest_taker.dart) runs this same file.
// ---------------------------------------------------------------------------

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:http/http.dart' as http;

import '../rust/api.dart' as api;
import '../rust/api/paylock.dart' as core;
import 'cross_courier.dart';
import 'paylock.dart';

typedef Mnemonic = Future<String> Function();
typedef Headers = Map<String, String> Function();

/// The fee rate every Sequentia transaction of the app pays, in reference units per 1000 vB
/// (ambra_core's DEFAULT_FEERATE_SAT_KVB).
const int _seqFeeRate = 2000;

/// One Esplora server. A transaction is said to be unknown only on the server's own word (a 404),
/// never on a failure to read, which throws: the callers retry a failure and act on an answer.
class PayLockEsplora {
  PayLockEsplora(this.base, {this.headers});
  final String base;
  final Headers? headers;

  Future<http.Response?> _get(String path) async {
    final r = await http.get(Uri.parse('$base$path'), headers: headers?.call()).timeout(const Duration(seconds: 15));
    if (r.statusCode == 404) return null;
    if (r.statusCode != 200) throw PayLockException('the explorer answered ${r.statusCode}');
    return r;
  }

  Future<String> text(String path) async {
    final r = await _get(path);
    if (r == null) throw PayLockException('the explorer does not know $path');
    return r.body.trim();
  }

  Future<dynamic> json(String path) async => jsonDecode(await text(path));

  Future<int> tipHeight() async {
    final n = int.tryParse(await text('/blocks/tip/height'));
    if (n == null || n <= 0) throw PayLockException('the tip height is unreadable');
    return n;
  }

  Future<Map<String, dynamic>?> tx(String txid) async {
    final r = await _get('/tx/$txid');
    return r == null ? null : jsonDecode(r.body) as Map<String, dynamic>;
  }

  Future<PayLockOutspend> outspend(String txid, int vout) async {
    final r = await _get('/tx/$txid/outspend/$vout');
    if (r == null) return (known: false, spent: false, confirmed: false, txid: null);
    final o = jsonDecode(r.body) as Map<String, dynamic>;
    return (known: true, spent: o['spent'] == true, confirmed: (o['status'] as Map?)?['confirmed'] == true, txid: o['txid'] as String?);
  }

  /// An Esplora server indexes a script by the reversed hash of it.
  Future<List<Map<String, dynamic>>> ofScript(String spk, String what) async =>
      ((await json('/scripthash/${sha256.convert(_bytes(spk))}/$what')) as List).cast<Map<String, dynamic>>();
}

List<int> _bytes(String hex) => [for (var i = 0; i + 1 < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)];

final _already = RegExp(r'already[- ]in[- ](mempool|block ?chain)|already known|txn-already|outputs already in utxo set', caseSensitive: false);

class PayLockBtcLive implements PayLockBtc {
  PayLockBtcLive(this._api, this._mnemonic, {Headers? headers, required this.feeRate}) : _x = PayLockEsplora(_api, headers: headers);
  final String _api;
  final Mnemonic _mnemonic;
  final PayLockEsplora _x;

  /// sat/vB for the next block.
  final Future<double> Function() feeRate;

  @override
  Future<int> tipHeight() => _x.tipHeight();
  @override
  Future<String> blockHash(int height) => _x.text('/block-height/$height');
  @override
  Future<String> header(int height) async => _x.text('/block/${await blockHash(height)}/header');
  @override
  Future<List<String>> blockTxids(String hash) async => ((await _x.json('/block/$hash/txids')) as List).cast<String>();
  @override
  Future<String> txHex(String txid) => _x.text('/tx/$txid/hex');
  @override
  Future<PayLockOutspend> outspend(String txid, int vout) => _x.outspend(txid, vout);

  @override
  Future<PayLockTxStatus> txStatus(String txid) async {
    final t = await _x.tx(txid);
    final st = (t?['status'] as Map?) ?? const {};
    return (known: t != null, confirmed: st['confirmed'] == true, height: st['block_height'] as int?, blockHash: st['block_hash'] as String?, anchorHeight: null);
  }

  @override
  Future<List<PayLockPaid>> paymentsTo(PayLockScript to) async {
    final out = <String, PayLockPaid>{};
    for (final t in await _x.ofScript(to.receiveSpk, 'txs')) {
      final st = (t['status'] as Map?) ?? const {};
      for (final (vout, o) in ((t['vout'] as List?) ?? const []).indexed) {
        if ((o as Map)['scriptpubkey'] != to.receiveSpk) continue;
        out['${t['txid']}:$vout'] =
            (txid: t['txid'] as String, vout: vout, value: (o['value'] as num).toInt(), confirmed: st['confirmed'] == true, height: st['block_height'] as int?);
      }
    }
    return out.values.toList();
  }

  @override
  Future<void> ensure(int sats, List<String> held) async =>
      core.paylockCanPay(mnemonic: await _mnemonic(), t4Api: _api, sats: BigInt.from(sats), feeRate: await feeRate(), held: held);

  @override
  Future<List<PayLockAsideCoin>> setAside(String terms, String maker, List<String> held) async => [
        for (final c in await core.paylockSetAside(mnemonic: await _mnemonic(), t4Api: _api, terms: terms, maker: maker, feeRate: await feeRate(), held: held)) (coin: c.coin, sig: c.sig),
      ];

  @override
  Future<PayLockSigned> pay(String terms, List<String> held, List<String> aside) async {
    final p = await core.paylockPay(mnemonic: await _mnemonic(), t4Api: _api, terms: terms, feeRate: await feeRate(), held: held, aside: aside);
    return (hex: p.hex, txid: p.txid, inputs: p.inputs, cancelHex: p.cancelHex, cancelTxid: p.cancelTxid);
  }

  @override
  Future<String> collect(int index, String terms, PayLockPaid paid) async => core.paylockCollect(
      mnemonic: await _mnemonic(), t4Api: _api, index: index, terms: terms, txid: paid.txid, vout: paid.vout, sats: BigInt.from(paid.value), feeRate: await feeRate());

  @override
  Future<String> broadcast(String hex) async {
    try {
      return await api.btcBroadcast(t4Api: _api, txHex: hex);
    } catch (e) {
      if (_already.hasMatch('$e')) return core.paylockBtcTxid(txHex: hex); // one the node has counts as sent
      rethrow;
    }
  }
}

class PayLockSeqLive implements PayLockSeq {
  PayLockSeqLive(this._api, this._mnemonic, {Headers? headers, required this.feeRateOf, required this.feeAssets, this.anchorOf})
      : _x = PayLockEsplora(_api, headers: headers);
  final String _api;
  final Mnemonic _mnemonic;
  final PayLockEsplora _x;

  /// The node's rate for an asset (atoms per reference unit, scaled 1e8); throws when it takes no
  /// fee in it: a claim whose fee no producer takes is never mined, and the seller would refund.
  final Future<BigInt> Function(String asset) feeRateOf;

  /// What may pay the fee of a lock of an asset, best first.
  final Future<List<api.FeeAsset>> Function(String asset) feeAssets;

  /// The Bitcoin height a block is anchored at, when the explorer's status does not carry it.
  final Future<int?> Function(String blockHash)? anchorOf;

  Future<int?> _anchorIn(Map st) async {
    final h = (st['bitcoin_anchor'] as Map?)?['height'];
    if (h is int) return h;
    final hash = st['block_hash'];
    return hash is String && anchorOf != null ? anchorOf!(hash) : null;
  }

  @override
  Future<String> txHex(String txid) => _x.text('/tx/$txid/hex');
  @override
  Future<PayLockOutspend> outspend(String txid, int vout) => _x.outspend(txid, vout);

  @override
  Future<PayLockTxStatus> txStatus(String txid) async {
    final t = await _x.tx(txid);
    final st = (t?['status'] as Map?) ?? const {};
    final confirmed = st['confirmed'] == true;
    return (known: t != null, confirmed: confirmed, height: st['block_height'] as int?, blockHash: st['block_hash'] as String?, anchorHeight: confirmed ? await _anchorIn(st) : null);
  }

  @override
  Future<int> blockTime(String txid) async =>
      (((await _x.tx(txid))?['status'] as Map?)?['block_time'] as int?) ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;

  @override
  Future<int?> tipAnchor() async {
    final hash = await _x.text('/blocks/tip/hash');
    return _anchorIn({...(await _x.json('/block/$hash') as Map), 'block_hash': hash});
  }

  @override
  Future<List<PayLockPoint>> findLock(String spk) async => [for (final u in await _x.ofScript(spk, 'utxo')) (txid: u['txid'] as String, vout: (u['vout'] as int?) ?? 0)];

  @override
  Future<int> feeAtoms(String asset, int vsize) async {
    final rate = await feeRateOf(asset), ref = BigInt.from((_seqFeeRate * vsize / 1000).ceil());
    return ((ref * BigInt.from(100000000) + rate - BigInt.one) ~/ rate).toInt();
  }

  @override
  Future<PayLockBuilt> buildLock(String terms, Future<Set<String>> Function(List<String>) refused) async {
    final asset = (jsonDecode(terms) as Map)['asset'] as String;
    final fees = await feeAssets(asset), bad = <String>{};
    for (var round = 0; round < 10; round++) {
      final core.PayLockLock l;
      try {
        l = await core.paylockBuildLock(mnemonic: await _mnemonic(), esploraUrl: _api, terms: terms, fees: fees, refused: bad.toList());
      } catch (e) {
        if (!'$e'.contains('refused-coins')) rethrow;
        throw PayLockException('What you received in the last hour or so cannot back this sale yet: try again a little later.');
      }
      final no = await refused(l.parents);
      if (no.isEmpty) return (hex: l.hex, txid: l.txid, vout: l.vout);
      bad.addAll(no);
    }
    throw PayLockException('no UTXOs a buyer would accept');
  }

  @override
  Future<void> broadcast(String hex) => core.paylockSend(esploraUrl: _api, txHex: hex);
}

class PayLockKitLive implements PayLockKit {
  PayLockKitLive(this._mnemonic);
  final Mnemonic _mnemonic;

  @override
  Future<PayLockSwapKeys> keys(int index) async {
    final k = await core.paylockKeys(mnemonic: await _mnemonic(), index: index);
    return (buyer: k.buyer, seller: k.seller, receiveKey: k.receiveKey);
  }

  @override
  Future<PayLockScript> scripts(String terms) async {
    final s = await core.paylockScripts(terms: terms);
    return (spk: s.scriptPubkey, receiveAddress: s.receiveAddress, receiveSpk: s.receiveScriptPubkey);
  }

  @override
  Future<List<String>> check(String terms, String lockTx, int vout, int lockAnchor, int btcTip) =>
      core.paylockCheck(terms: terms, lockTx: lockTx, vout: vout, lockAnchor: lockAnchor, btcTip: btcTip);
  @override
  Future<int> topFee(String claim, int value) async => (await core.paylockTopFee(claim: claim, value: BigInt.from(value))).toInt();
  @override
  Future<String> signClaim(int index, String terms, String lockTx, int vout, int fee) async =>
      core.paylockSignClaim(mnemonic: await _mnemonic(), index: index, terms: terms, lockTx: lockTx, vout: vout, fee: BigInt.from(fee));
  @override
  Future<String> signRefund(int index, String terms, String lockTx, int vout, int fee) async =>
      core.paylockSignRefund(mnemonic: await _mnemonic(), index: index, terms: terms, lockTx: lockTx, vout: vout, fee: BigInt.from(fee));
  @override
  Future<String> complete(String terms, String claim,
          {required int height, required List<String> headers, required List<String> txids, required String coinbase, required String payment, required int lockAnchor}) =>
      core.paylockComplete(terms: terms, claim: claim, height: height, headers: headers, txids: txids, coinbase: coinbase, payment: payment, lockAnchor: lockAnchor);
  @override
  String txid(String hex) => core.paylockTxid(txHex: hex);
  @override
  Future<String> sealNote(String lock, String note) async => core.paylockSealNote(mnemonic: await _mnemonic(), lock: lock, note: note);
}

/// The order book's courier session, as the engine speaks through it.
class PayLockCourier implements PayLockSession {
  PayLockCourier(this._c);
  final CrossCourier _c;
  @override
  String get maker => _c.makerPubHex;
  @override
  Future<void> send(Map<String, dynamic> msg) => _c.send(msg);
  @override
  Future<Map<String, dynamic>> recv(List<String> types, Duration timeout) => _c.recvAny(types, timeout: timeout);
  @override
  Future<void> fail(String code, String message) => _c.fail(code, message);
  @override
  Future<void> close() => _c.close();
}

/// Asks a completion service over HTTP.
Future<Map<String, dynamic>> askPayLockService(PayLockServiceAt v, String method, String path, [Map<String, dynamic>? body]) async {
  final uri = Uri.parse(v.url.replaceFirst(RegExp(r'/$'), '') + path);
  final headers = {if (body != null) 'content-type': 'application/json', if (v.token != null) 'authorization': 'Bearer ${v.token}'};
  final r = await (method == 'POST' ? http.post(uri, headers: headers, body: jsonEncode(body)) : http.get(uri, headers: headers)).timeout(const Duration(seconds: 15));
  Object? j;
  try {
    j = jsonDecode(r.body);
  } catch (_) {}
  if (r.statusCode ~/ 100 != 2 || j is! Map<String, dynamic>) {
    throw PayLockException('${j is Map && j['error'] != null ? j['error'] : 'the completion service answered ${r.statusCode}'}');
  }
  return j;
}
