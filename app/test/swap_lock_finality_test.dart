// ambra#291 — a swap buyer refuses the other side's lock unless it is FINAL: nLockTime 0 and every
// input's nSequence at least 0xfffffffe (no BIP125 replacement signal), read from the buyer's OWN
// explorer (`/tx/<txid>`: `locktime`, `vin[].sequence`), failing CLOSED on anything missing or unreadable.
//
//   1. THE RULE (checkLockFinality / requireFinalLock): final locks pass; a replaceable input or a
//      locktime is refused for good (SwapLockRefused); missing/empty vin, a missing/unparseable sequence
//      or locktime, or the wrong transaction fails closed (SwapLockUnreadable).
//   2. THE FORWARD CROSS LIFT (XchainSwapService.claimSeq, the reveal): driven against a mocked core + a
//      mocked explorer, a lock that is not final is refused BEFORE the claim that reveals the secret is
//      ever built or broadcast; a final lock goes on to the claim.
//   3. THE WORDS: every refusal reads as a plain sentence, so prettyErr shows it as it is (the reason
//      surfaces, never "Something went wrong").
//
// The Lightning bridge's reveal gate is exercised in lsp_bridge_service_test.dart.
//
//   cd app && flutter test test/swap_lock_finality_test.dart

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:ambra/src/data/app_store.dart';
import 'package:ambra/src/data/config.dart';
import 'package:ambra/src/data/format.dart';
import 'package:ambra/src/data/lsp_bridge_service.dart' show kBridgeLockRefusedOutcome;
import 'package:ambra/src/data/pretty_error.dart';
import 'package:ambra/src/data/subswap_service.dart' show kSubLockRefusedOutcome;
import 'package:ambra/src/data/swap_lock_finality.dart';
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

/// The core, as far as the forward claim uses it: canned answers, and every call recorded so the test
/// can tell whether the secret-revealing claim was ever built or broadcast.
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

void main() {
  group('the rule (checkLockFinality)', () {
    test('locktime 0 and every input at 0xfffffffe or 0xffffffff: final', () {
      for (final seqs in [
        [0xfffffffe],
        [0xffffffff],
        [0xfffffffe, 0xffffffff],
        [0xffffffff, 0xfffffffe, 0xffffffff],
        ['4294967295'], // an explorer that writes the field as decimal digits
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
      // block's lock with a locktime can still be held back), and with '1' as decimal digits.
      expect(checkLockFinality(lockTx(locktime: 7, sequences: [0xffffffff]), txid: kLegTxid).unsafe, isTrue);
      expect(checkLockFinality(lockTx(locktime: '1'), txid: kLegTxid).unsafe, isTrue);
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
        'sequence as hex text': lockTx(sequences: ['0xffffffff']),
        'sequence as words': lockTx(sequences: ['final']),
        'sequence empty text': lockTx(sequences: ['']),
        'sequence a bool': lockTx(sequences: [true]),
        'locktime missing': lockTx()..remove('locktime'),
        'locktime null': lockTx(locktime: null),
        'locktime negative': lockTx(locktime: -1),
        'locktime above 32 bits': lockTx(locktime: 0x100000000),
        'locktime fractional': lockTx(locktime: 0.0),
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
  });

  group('the forward cross lift: refused BEFORE the claim reveals the secret', () {
    late _MockCore mock;

    setUpAll(() {
      mock = _MockCore();
      RustLib.initMock(api: mock);
    });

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
