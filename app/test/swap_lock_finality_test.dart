// ambra#291 — a swap buyer refuses the other side's lock unless it is FINAL: nLockTime 0 and every
// input's nSequence at least 0xfffffffe (no BIP125 replacement signal), read from the buyer's OWN
// explorer (`/tx/<txid>`: `locktime`, `vin[].sequence`), failing CLOSED on anything missing or unreadable.
//
//   1. THE RULE (checkLockFinality / requireFinalLock): final locks pass; a replaceable input or a
//      locktime is refused for good (SwapLockRefused); missing/empty vin, a sequence or locktime that is
//      not a JSON integer in 0..0xffffffff (missing, null, a string even of digits, a float, a bool,
//      out of range), or the wrong transaction fails closed (SwapLockUnreadable).
//   2. THE FORWARD CROSS LIFT (XchainSwapService.claimSeq, the reveal): driven against a mocked core + a
//      mocked explorer, a lock that is not final is refused BEFORE the claim that reveals the secret is
//      ever built or broadcast; a final lock goes on to the claim.
//   3. THE SUBMARINE REVERSE BUY (SubswapService.runReverseBuy, the pay): driven against a mocked core
//      and a loopback relay + explorer (no live network), a maker's lock that is not final is refused,
//      and the maker told, BEFORE the Lightning invoice is paid; a final lock passes this gate.
//   4. THE WORDS: every refusal reads as a plain sentence, so prettyErr shows it as it is (the reason
//      surfaces, never "Something went wrong").
//
// The Lightning bridge's reveal gate is exercised in lsp_bridge_service_test.dart.
//
//   cd app && flutter test test/swap_lock_finality_test.dart

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:ambra/src/data/app_store.dart';
import 'package:ambra/src/data/config.dart';
import 'package:ambra/src/data/format.dart';
import 'package:ambra/src/data/lsp_bridge_service.dart' show kBridgeLockRefusedOutcome;
import 'package:ambra/src/data/pretty_error.dart';
import 'package:ambra/src/data/record_mirror.dart' show RecordMirror;
import 'package:ambra/src/data/subswap_service.dart'
    show kSubLockRefusedOutcome, SubState, SubswapRecord, SubswapService, SubswapStore, XcSubType;
import 'package:ambra/src/data/swap_lock_finality.dart';
import 'package:ambra/src/data/trade_slots.dart' show NoTradeMirror, TradeListStore;
import 'package:ambra/src/data/xchain_client.dart' show XSeqLeg;
import 'package:ambra/src/data/xchain_swap_service.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/rust/frb_generated.dart';

const String kAsset = '2a515539da5e6a60caa7766ecd65bac0c10d15717ddd2088844ba58f4d04b9de';
const String kRedeem = 'aabbcc';
const String kSpk = 'a914001122334455667788990011223344556677889987';
final String kLegTxid = 'ab' * 32;
final String kSecret = '11' * 32;
const int kBtcLocktime = 4321;

/// The explorer's `/tx/<txid>` JSON for a lock: [sequences] one per input (null = the field absent).
Map<String, dynamic> lockTx({
  Object? locktime = 0,
  List<Object?> sequences = const [0xfffffffe, 0xffffffff],
  String? txid,
}) =>
    {
      'txid': txid ?? kLegTxid,
      'version': 2,
      'locktime': locktime,
      'vin': [
        for (var i = 0; i < sequences.length; i++)
          {
            'txid': 'cc' * 32,
            'vout': i,
            'is_coinbase': false,
            if (sequences[i] != null) 'sequence': sequences[i],
          }
      ],
      'vout': [
        {'scriptpubkey': kSpk, 'value': 1000, 'asset': kAsset}
      ],
      'status': {'confirmed': true, 'block_height': 90, 'block_hash': 'cd' * 32},
    };

/// The rest of the store the swap reads and writes: the phrase and the swap record, in memory.
class _MemStore implements AppStore {
  final Map<String, String> data = {'ambra.mnemonic': 'abandon ' * 11 + 'about'};
  @override
  Future<String?> read(String name) async => data[name];
  @override
  Future<void> write(String name, String value) async => data[name] = value;
  @override
  Future<void> delete(String name) async => data.remove(name);
  @override
  Future<void> setAside(String name) async {}
}

/// The core, as far as the forward claim and the reverse buy use it: canned answers (the courier's E2E
/// seal is the identity), and every call recorded so the test can tell whether the secret-revealing claim
/// was ever built or broadcast, or the anchor gate ever asked.
class _MockCore implements RustLibApi {
  final List<String> calls = [];

  @override
  dynamic noSuchMethod(Invocation i) {
    final name = RegExp(r'"(.*)"').firstMatch(i.memberName.toString())!.group(1)!;
    calls.add(name);
    switch (name) {
      case 'crateApiXchainSeqRedeemScript':
        return Future.value(kRedeem);
      case 'crateApiXchainSeqHtlcForward':
        return Future.value(const core.SeqHtlcInfo(redeemScriptHex: kRedeem, p2ShAddress: 'addr', p2ShSpkHex: kSpk));
      case 'crateApiXchainVerifySeqLegSafe':
        return Future.value(const core.AnchorEvidence(
            seqAnchorHeight: 101, btcLegHeight: 100, btcTip: 102, anchorStatus: 'ok', depth: 2, ok: true));
      case 'crateApiReceiveAddress':
        return Future.value('tb1qdestination');
      case 'crateApiXchainSeqClaim':
        return Future.value('00claimhex');
      case 'crateApiXchainSeqBroadcast':
        return Future.value('ef' * 32);
      case 'crateApiXchainSeqClaimPubkey':
        return Future.value('02${'dd' * 32}');
      case 'crateApiSeqobEphemeralKey':
        return Future.value(core.SeqobKeypair(privHex: '33' * 32, pubHex: '02${'44' * 32}'));
      case 'crateApiSeqobE2ESeal':
        return Future.value(i.namedArguments[#plaintext] as Uint8List);
      case 'crateApiSeqobE2EOpen':
        return Future.value(i.namedArguments[#sealed] as Uint8List);
    }
    return super.noSuchMethod(i);
  }
}

XchainSwapRecord _record() => XchainSwapRecord(
      step: XStep.seqLocked,
      seqAsset: kAsset,
      seqAmount: BigInt.from(1000),
      btcAmount: BigInt.from(5000),
      feeBtc: BigInt.zero,
      secretHex: kSecret,
      hashHex: '22' * 32,
      seqClaimPub: '02${'dd' * 32}',
      btcRefundPub: '02${'ee' * 32}',
      makerBtcClaimPub: '02${'ff' * 32}',
      makerSeqRefundPub: '02${'aa' * 32}',
      btcLocktime: kBtcLocktime,
      seqLocktime: 5000,
      quoteId: 'courier:off-1',
      btcRedeemScript: 'aa',
      btcP2shAddress: 'addr',
      btcP2shSpkHex: 'a914${'00' * 20}87',
      btcFundingTxid: 'ee' * 32,
      btcVout: 0,
      btcHp: 100,
      seqLeg: XSeqLeg(
        txid: kLegTxid,
        vout: 0,
        blockHash: 'cd' * 32,
        anchorHeight: 101,
        redeemScript: kRedeem,
        amount: BigInt.from(1000),
        assetId: kAsset,
      ),
    );

/// Run [body] against a mocked explorer serving [tx] as the leg, a Sequentia tip well below the maker's
/// refund height, and a fee rate for the asset.
Future<T> _withExplorer<T>(Map<String, dynamic> tx, Future<T> Function() body) => http.runWithClient(
      body,
      () => MockClient((req) async {
        final u = req.url.toString();
        if (u == '${Backend.esplora}/tx/$kLegTxid') return http.Response(jsonEncode(tx), 200);
        if (u == '${Backend.esplora}/blocks/tip/height') return http.Response('100', 200);
        if (u == Backend.feerates) return http.Response(jsonEncode({kAsset: '100000000'}), 200);
        return http.Response('not found', 404);
      }),
    );

/// A loopback relay + explorer for one reverse buy. The relay accepts the lift and answers the terms
/// request with the maker's asset lock (and its invoice); the explorer serves [tx] as that lock. Every
/// request is recorded, and the `fail` the wallet sends the maker is caught. Nothing else is served: a
/// tip read, an anchor proof or the LSP's pay is recorded and answered 404.
class _Relay {
  _Relay(this.tx);
  final Map<String, dynamic> tx;
  late final HttpServer _server;
  final List<String> paths = [];
  final Completer<Map<String, dynamic>> failed = Completer();

  String get origin => 'http://${_server.address.address}:${_server.port}';

  static String _seal(Map<String, dynamic> xc) => base64Encode(utf8.encode(jsonEncode(xc)));

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen((req) async {
      paths.add(req.uri.path);
      if (req.uri.path == '/seqob/v1/ws' && WebSocketTransformer.isUpgradeRequest(req)) {
        final ws = await WebSocketTransformer.upgrade(req);
        ws.listen((data) => _onFrame(ws, '$data'));
        return;
      }
      if (req.uri.path == '/api/tx/$kLegTxid') {
        req.response
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(tx));
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });
  }

  void _onFrame(WebSocket ws, String frame) {
    final m = jsonDecode(frame) as Map<String, dynamic>;
    if (m['start_lift'] != null) {
      ws.add(jsonEncode({
        'lift_accepted': {'session_id': 'sess-1'}
      }));
      return;
    }
    final env = m['swap_msg'] as Map<String, dynamic>?;
    if (env == null) return;
    final xc = jsonDecode(utf8.decode(base64Decode(env['ciphertext'] as String))) as Map<String, dynamic>;
    if (xc['type'] == XcSubType.termsRequest) {
      ws.add(jsonEncode({
        'swap_msg': {
          'session_id': 'sess-1',
          'ciphertext': _seal({
            'type': XcSubType.assetLocked,
            'leg': {
              'txid': kLegTxid,
              'vout': 0,
              'amount': '1000',
              'asset': kAsset,
              'locktime': 5000,
              'redeem_script': kRedeem,
            },
            'bolt11': 'lntb50u1maker',
            'hash_h': '22' * 32,
            'maker_refund_pub': '02${'aa' * 32}',
            'seq_locktime': 5000,
          }),
        }
      }));
    } else if (xc['type'] == 'fail' && !failed.isCompleted) {
      failed.complete(xc);
    }
  }

  Future<void> close() => _server.close(force: true);
}

void main() {
  final mock = _MockCore();
  setUpAll(() => RustLib.initMock(api: mock));

  // The swaps' second (file) copies stay in memory: no test writes outside its store.
  setUp(() {
    final tradeMirror = TradeListStore.mirror, recordMirror = RecordMirror.target;
    TradeListStore.mirror = const NoTradeMirror();
    RecordMirror.target = const NoTradeMirror();
    addTearDown(() {
      TradeListStore.mirror = tradeMirror;
      RecordMirror.target = recordMirror;
    });
  });

  group('the rule (checkLockFinality)', () {
    test('locktime 0 and every input at 0xfffffffe or 0xffffffff: final', () {
      for (final seqs in [
        [0xfffffffe],
        [0xffffffff],
        [0xfffffffe, 0xffffffff],
        [0xffffffff, 0xfffffffe, 0xffffffff],
      ]) {
        final v = checkLockFinality(lockTx(sequences: seqs), txid: kLegTxid);
        expect(v.ok, isTrue, reason: '$seqs: $v');
        expect(v.unsafe || v.unreadable, isFalse);
        expect(() => requireFinalLock(lockTx(sequences: seqs), txid: kLegTxid), returnsNormally);
      }
      // The txid is compared without regard to case.
      expect(checkLockFinality(lockTx(txid: kLegTxid.toUpperCase()), txid: kLegTxid).ok, isTrue);
      // With no txid asked for, the JSON's own is not needed.
      expect(checkLockFinality(lockTx()..remove('txid')).ok, isTrue);
    });

    test('any input below 0xfffffffe signals replacement: refused for good', () {
      for (final bad in [0xfffffffd, 0, 1, 0x7fffffff, 0x80000000, 0xfffffff0]) {
        for (final seqs in [
          [bad],
          [0xffffffff, bad],
          [bad, 0xfffffffe, 0xffffffff],
        ]) {
          final v = checkLockFinality(lockTx(sequences: seqs), txid: kLegTxid);
          expect(v.ok, isFalse, reason: '$seqs');
          expect(v.unsafe, isTrue, reason: '$seqs');
          expect(v.unreadable, isFalse);
          final i = seqs.indexOf(bad);
          expect(v.reason, 'its input $i signals replacement (sequence $bad)');
          expect(() => requireFinalLock(lockTx(sequences: seqs), txid: kLegTxid),
              throwsA(isA<SwapLockRefused>().having((e) => e.reason, 'reason', v.reason)));
        }
      }
    });

    test('a non-zero locktime is refused for good, whatever the inputs say', () {
      for (final lt in [1, 144, 200000, 499999999, 500000000, 0xffffffff]) {
        final v = checkLockFinality(lockTx(locktime: lt), txid: kLegTxid);
        expect(v.unsafe, isTrue, reason: '$lt');
        expect(v.reason, 'it carries a locktime ($lt)');
        expect(() => requireFinalLock(lockTx(locktime: lt), txid: kLegTxid), throwsA(isA<SwapLockRefused>()));
      }
      // Also when every input is final (0xffffffff makes nLockTime moot at consensus, but a replaced
      // block's lock with a locktime can still be held back).
      expect(checkLockFinality(lockTx(locktime: 7, sequences: [0xffffffff]), txid: kLegTxid).unsafe, isTrue);
    });

    test('missing or empty vin, a missing or unparseable sequence or locktime: fails closed', () {
      final cases = <String, Object?>{
        'no transaction': null,
        'not a map': 'tx',
        'a list': [lockTx()],
        'vin missing': lockTx()..remove('vin'),
        'vin empty': lockTx(sequences: const []),
        'vin null': lockTx()..['vin'] = null,
        'vin not a list': lockTx()..['vin'] = {'0': {'sequence': 0xffffffff}},
        'an input not a map': lockTx()..['vin'] = [0xffffffff],
        'sequence missing': lockTx(sequences: [0xffffffff, null]),
        'sequence null': lockTx()..['vin'] = [{'sequence': null}],
        'sequence negative': lockTx(sequences: [-1]),
        'sequence above 32 bits': lockTx(sequences: [0x100000000]),
        'sequence fractional': lockTx(sequences: [4294967295.0]),
        'sequence fractional 0xfffffffe': lockTx(sequences: [4294967294.0]),
        'sequence as decimal text 0xffffffff': lockTx(sequences: ['4294967295']),
        'sequence as decimal text 0xfffffffe': lockTx(sequences: ['4294967294']),
        'sequence as decimal text, the other input an integer': lockTx(sequences: [0xffffffff, '4294967294']),
        'sequence as hex text': lockTx(sequences: ['0xffffffff']),
        'sequence as words': lockTx(sequences: ['final']),
        'sequence empty text': lockTx(sequences: ['']),
        'sequence a bool': lockTx(sequences: [true]),
        'locktime missing': lockTx()..remove('locktime'),
        'locktime null': lockTx(locktime: null),
        'locktime negative': lockTx(locktime: -1),
        'locktime above 32 bits': lockTx(locktime: 0x100000000),
        'locktime fractional': lockTx(locktime: 0.0),
        'locktime as decimal text 0': lockTx(locktime: '0'),
        'locktime as decimal text 1': lockTx(locktime: '1'),
        'locktime a bool': lockTx(locktime: false),
        'locktime as words': lockTx(locktime: 'zero'),
        'txid missing': lockTx()..remove('txid'),
        'another transaction': lockTx(txid: 'cd' * 32),
      };
      cases.forEach((what, tx) {
        final v = checkLockFinality(tx, txid: kLegTxid);
        expect(v.ok, isFalse, reason: what);
        expect(v.unreadable, isTrue, reason: '$what: $v');
        expect(v.reason, isNotEmpty, reason: what);
        expect(() => requireFinalLock(tx, txid: kLegTxid), throwsA(isA<SwapLockUnreadable>()), reason: what);
      });
    });

    test('read from the explorer\'s JSON text: only JSON integers count', () {
      String body({required String locktime, required List<String> sequences}) => '{"txid":"$kLegTxid",'
          '"locktime":$locktime,"vin":[${sequences.map((s) => '{"txid":"${'cc' * 32}","vout":0,"sequence":$s}').join(',')}]}';
      Object? decoded(String locktime, List<String> sequences) =>
          jsonDecode(body(locktime: locktime, sequences: sequences));

      // Integers: final, or refused for good.
      expect(checkLockFinality(decoded('0', ['4294967294', '4294967295']), txid: kLegTxid).ok, isTrue);
      expect(checkLockFinality(decoded('0', ['4294967293']), txid: kLegTxid).unsafe, isTrue);
      expect(checkLockFinality(decoded('1', ['4294967295']), txid: kLegTxid).unsafe, isTrue);

      // Strings (even of the right digits), floats, null, out of range: unreadable, refused.
      for (final (lt, seqs) in [
        ('"0"', ['4294967295']),
        ('0', ['"4294967294"']),
        ('0', ['"4294967295"']),
        ('"0"', ['"4294967295"']),
        ('0.0', ['4294967295']),
        ('0', ['4294967295.0']),
        ('0', ['4.294967295e9']),
        ('null', ['4294967295']),
        ('0', ['null']),
        ('0', ['4294967296']),
        ('-1', ['4294967295']),
      ]) {
        final v = checkLockFinality(decoded(lt, seqs), txid: kLegTxid);
        expect(v.unreadable, isTrue, reason: 'locktime $lt, sequences $seqs: $v');
      }
    });
  });

  group('the forward cross lift: refused BEFORE the claim reveals the secret', () {
    setUp(() {
      mock.calls.clear();
      AppStore.instance = _MemStore();
    });

    const revealing = ['crateApiXchainSeqClaim', 'crateApiXchainSeqBroadcast'];

    test('a final lock (0xfffffffe and 0xffffffff, locktime 0) goes on to the claim', () async {
      final rec = _record();
      final out = await _withExplorer(lockTx(), () => XchainSwapService.claimSeq(rec));
      expect(out.step, XStep.seqClaimed);
      expect(out.seqClaimTxid, 'ef' * 32);
      expect(mock.calls, containsAllInOrder(['crateApiXchainVerifySeqLegSafe', ...revealing]));
    });

    test('a lock with a replaceable input is refused; the claim is never built nor broadcast', () async {
      for (final seqs in [
        [0xfffffffd],
        [0],
        [0xffffffff, 0xfffffffd],
        [0xfffffffe, 0],
      ]) {
        mock.calls.clear();
        final rec = _record();
        await expectLater(
          _withExplorer(lockTx(sequences: seqs), () => XchainSwapService.claimSeq(rec)),
          throwsA(isA<SwapLockRefused>()
              .having((e) => e.reason, 'reason', contains('signals replacement'))
              .having((e) => e.message, 'message', contains('Your secret was not revealed'))
              .having((e) => e.message, 'message', contains('refundable after block $kBtcLocktime'))),
          reason: '$seqs',
        );
        for (final c in revealing) {
          expect(mock.calls, isNot(contains(c)), reason: '$seqs');
        }
        // Refused before the anchor gate is even asked.
        expect(mock.calls, isNot(contains('crateApiXchainVerifySeqLegSafe')));
        expect(rec.step, isNot(XStep.seqClaimed));
        expect(rec.seqClaimTxid, isEmpty);
        expect(rec.refundable, isTrue); // the BTC refund stays the way out
      }
    });

    test('a lock with a locktime is refused; the claim is never built nor broadcast', () async {
      for (final lt in [1, 200000, 500000000]) {
        mock.calls.clear();
        final rec = _record();
        await expectLater(
          _withExplorer(lockTx(locktime: lt), () => XchainSwapService.claimSeq(rec)),
          throwsA(isA<SwapLockRefused>().having((e) => e.reason, 'reason', 'it carries a locktime ($lt)')),
        );
        for (final c in revealing) {
          expect(mock.calls, isNot(contains(c)), reason: '$lt');
        }
        expect(rec.step, isNot(XStep.seqClaimed));
      }
    });

    test('a lock that cannot be read whole fails closed; the claim is never built nor broadcast', () async {
      for (final tx in [
        lockTx()..remove('vin'),
        lockTx(sequences: const []),
        lockTx(sequences: [0xffffffff, null]),
        lockTx()..remove('locktime'),
        lockTx(locktime: 'x'),
        lockTx(locktime: '0'), // digits as a string: not the integer the explorer serves
        lockTx(sequences: ['4294967295']),
      ]) {
        mock.calls.clear();
        final rec = _record();
        await expectLater(
          _withExplorer(tx, () => XchainSwapService.claimSeq(rec)),
          throwsA(isA<SwapLockUnreadable>()),
        );
        for (final c in revealing) {
          expect(mock.calls, isNot(contains(c)));
        }
        expect(rec.step, isNot(XStep.seqClaimed));
      }
    });

    test('the swap screen\'s gate (checkAnchor) refuses the same lock', () async {
      await expectLater(
        _withExplorer(lockTx(sequences: [0xfffffffd]), () => XchainSwapService.checkAnchor(_record())),
        throwsA(isA<SwapLockRefused>()),
      );
      final ev = await _withExplorer(lockTx(), () => XchainSwapService.checkAnchor(_record()));
      expect(ev.ok, isTrue);
    });
  });

  group('the submarine reverse buy: refused BEFORE the Lightning invoice is paid', () {
    setUp(() {
      mock.calls.clear();
      AppStore.instance = _MemStore();
      final origin = Backend.origin;
      addTearDown(() => Backend.origin = origin);
    });

    /// Drive a reverse buy whose maker locked the asset in [tx]; returns what stopped it.
    Future<({Object error, _Relay relay, SubswapRecord rec})> drive(Map<String, dynamic> tx) async {
      final relay = _Relay(tx);
      await relay.start();
      addTearDown(relay.close);
      Backend.origin = relay.origin;
      final rec = SubswapRecord(
        buy: true,
        state: SubState.starting,
        asset: kAsset,
        assetAtoms: BigInt.from(1000),
        btcSats: BigInt.from(5000),
        offerId: 'off-1',
        makerPubkey: '02${'cc' * 32}',
      );
      Object? error;
      try {
        await SubswapService.runReverseBuy(rec);
      } catch (e) {
        error = e;
      }
      expect(error, isNotNull, reason: 'the buy must stop before paying');
      return (error: error!, relay: relay, rec: rec);
    }

    /// The pay persists the invoice and a `paying` marker right before it pays, then asks the node:
    /// none of that happened, in memory or on disk.
    Future<void> expectNotPaid(SubswapRecord rec) async {
      for (final r in [rec, await SubswapStore.load(id: rec.id)]) {
        expect(r, isNotNull);
        expect(r!.state, isNot(SubState.paying));
        expect(r.bolt11, isEmpty);
        expect(r.btcNodeKey, isEmpty);
        expect(r.preimageHex, isEmpty);
        expect(r.seqClaimTxid, isEmpty);
      }
    }

    Future<void> expectRefused(Map<String, dynamic> tx, Matcher error, String failCode) async {
      final d = await drive(tx);
      expect(d.error, error);
      await expectNotPaid(d.rec);
      expect(d.rec.state, SubState.verifying, reason: 'refused before the leg was taken as verified');
      expect(d.rec.legTxid, isEmpty);
      // Nothing past the lock's own read was asked: no tip read, no anchor proof, no LSP pay.
      expect(d.relay.paths.toSet(), {'/seqob/v1/ws', '/api/tx/$kLegTxid'});
      expect(mock.calls, isNot(contains('crateApiXchainVerifySeqLegSafe')));
      // The maker was told why.
      final fail = await d.relay.failed.future.timeout(const Duration(seconds: 5));
      expect(fail['code'], failCode);
    }

    test('a lock with a replaceable input is refused before the pay, and the maker told', () async {
      for (final seqs in [
        [0xfffffffd],
        [0],
        [0xffffffff, 0xfffffffd],
      ]) {
        mock.calls.clear();
        await expectRefused(
          lockTx(sequences: seqs),
          isA<SwapLockRefused>()
              .having((e) => e.reason, 'reason', contains('signals replacement'))
              .having((e) => e.message, 'message', endsWith(kSubLockRefusedOutcome)),
          'SEQ_LEG_NOT_FINAL',
        );
      }
    });

    test('a lock with a locktime is refused before the pay, and the maker told', () async {
      await expectRefused(
        lockTx(locktime: 200000),
        isA<SwapLockRefused>().having((e) => e.reason, 'reason', 'it carries a locktime (200000)'),
        'SEQ_LEG_NOT_FINAL',
      );
    });

    test('a lock that cannot be read whole fails closed before the pay', () async {
      for (final tx in [
        lockTx()..remove('vin'),
        lockTx(sequences: ['4294967295']), // a string, not the integer the explorer serves
        lockTx(locktime: '0'),
      ]) {
        mock.calls.clear();
        await expectRefused(tx, isA<SwapLockUnreadable>(), 'SEQ_LEG_UNREADABLE');
      }
    });

    test('a final lock passes this gate (and stops at the next one, still unpaid)', () async {
      final d = await drive(lockTx());
      expect(d.error, isNot(isA<SwapLockRefused>()));
      expect(d.error, isNot(isA<SwapLockUnreadable>()));
      expect('${d.error}', contains('tip is unreadable')); // the explorer here serves no tip
      expect(d.rec.state, SubState.verified);
      expect(d.rec.legTxid, kLegTxid);
      expect(d.relay.paths, contains('/api/blocks/tip/height'));
      await expectNotPaid(d.rec);
      expect((await d.relay.failed.future.timeout(const Duration(seconds: 5)))['code'], 'SEQ_TIP_UNREADABLE');
    });
  });

  group('the words: the refusal reason surfaces', () {
    test('every refusal reads as a plain sentence and is shown as it is', () {
      final forward = XchainSwapService.lockRefused(
          _record(), SwapLockRefused('its input 0 signals replacement (sequence 4294967293)'));
      final messages = [
        forward.message,
        SwapLockRefused('it carries a locktime (200000)', outcome: kSubLockRefusedOutcome).message,
        SwapLockRefused('its input 2 signals replacement (sequence 0)', outcome: kBridgeLockRefusedOutcome).message,
        SwapLockUnreadable('its inputs could not be read').message,
      ];
      for (final m in messages) {
        expect(prettyErr(m), m, reason: m);
        expect(prettyErr(Exception(m)), m, reason: m);
        expect(friendlyError(m), m.length > 160 ? '${m.substring(0, 160)}…' : m);
      }
      expect(forward.message, contains('not final'));
      expect(forward.message, contains('Your secret was not revealed, and your Bitcoin is refundable after block $kBtcLocktime.'));
      expect(prettyErr(forward), forward.message);
    });

    test('the longest refusal still fits the plain-sentence bound', () {
      final r = _record();
      final longest = XchainSwapService.lockRefused(
        XchainSwapRecord.fromJson(r.toJson()..['btcLocktime'] = 999999999),
        SwapLockRefused('its input 9999 signals replacement (sequence 4294967293)'),
      );
      expect(longest.message.length, lessThanOrEqualTo(300));
      expect(looksPlain(longest.message), isTrue);
      expect(prettyErr(longest), longest.message);
    });
  });
}
