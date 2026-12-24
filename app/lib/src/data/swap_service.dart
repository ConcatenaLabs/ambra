import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../rust/api.dart' as core;
import 'config.dart';
import 'market_walk.dart' show interactiveProRata;
import 'seqdex_client.dart';
import 'seqob_client.dart' show SeqObOffer;

/// A priced, oriented same-chain swap ready to execute: what the taker pays
/// (assetP/amountP) and receives (assetR/amountR), the fee, and the market/side
/// the daemon needs. Amounts are atoms.
class SwapQuote {
  SwapQuote({
    required this.market,
    required this.side, // 'BUY' | 'SELL'
    required this.assetP,
    required this.amountP,
    required this.assetR,
    required this.amountR,
    required this.feeAsset,
    required this.feeAmount,
    required this.feeRate,
  });
  final Market market;
  final String side;
  final String assetP;
  final BigInt amountP;
  final String assetR;
  final BigInt amountR;
  final String feeAsset;
  final BigInt feeAmount;
  // The fee asset's published exchange rate (atoms of feeAsset per 1e8 native),
  // used only for the dust threshold when funding the fee output.
  final BigInt feeRate;
}

/// Decoded inner protobuf message from a maker's sealed `swap_msg`: either a
/// `seqdex.v1.SwapAccept` (`transaction` non-empty) or a `seqdex.v1.SwapFail`
/// (`isFail == true`, maker declined without co-signing).
class SwapAcceptWire {
  const SwapAcceptWire({
    required this.id,
    required this.requestId,
    required this.transaction,
    this.failureCode,
    this.failureMessage,
  });

  final String id;
  final String requestId;
  final String transaction;
  final int? failureCode;
  final String? failureMessage;

  bool get isFail => failureMessage != null && transaction.isEmpty;
}

/// How long a taker waits for an online maker's co-signed SwapAccept from sending
/// its SwapRequest (matches the web wallet's `COSIGN_WAIT_MS = 60_000`).
const Duration kCosignWait = Duration(seconds: 60);

/// Injectable transport and crypto hooks for [SwapService.liftInteractive].
/// Production callers omit this to use the live WebSocket and `ambra_core` FFIs.
class InteractiveLiftDeps {
  const InteractiveLiftDeps({
    this.wsUrl,
    this.wsConnect,
    this.ephemeralKey,
    this.seal,
    this.open,
    this.buildSwapRequest,
    this.signAccept,
    this.finalizeAndBroadcast,
    this.nowUnix,
    this.connectTimeout = const Duration(seconds: 15),
    this.acceptTimeout = const Duration(seconds: 20),
    this.cosignTimeout = kCosignWait,
    this.broadcastRetryDelay = const Duration(milliseconds: 500),
  });

  final String Function()? wsUrl;
  final Future<WebSocket> Function(String url, {Map<String, dynamic>? headers})? wsConnect;
  final Future<({String privHex, String pubHex})> Function()? ephemeralKey;
  final Future<Uint8List> Function({
    required String myPrivHex,
    required String peerPubHex,
    required Uint8List plaintext,
  })? seal;
  final Future<Uint8List> Function({
    required String myPrivHex,
    required String peerPubHex,
    required Uint8List sealed,
  })? open;
  final Future<({String id, String swapRequestJson})> Function({
    required String mnemonic,
    required String esploraUrl,
    required String assetP,
    required BigInt amountP,
    required String assetR,
    required BigInt amountR,
    required String feeAsset,
    required BigInt feeAmount,
    required BigInt feeRate,
    required bool confidential,
  })? buildSwapRequest;
  final Future<String> Function({
    required String mnemonic,
    required String esploraUrl,
    required String swapRequestJson,
    required String acceptPset,
  })? signAccept;
  final Future<String> Function({
    required String mnemonic,
    required String esploraUrl,
    required String pset,
  })? finalizeAndBroadcast;
  final int Function()? nowUnix;
  final Duration connectTimeout;
  final Duration acceptTimeout;
  final Duration cosignTimeout;
  final Duration broadcastRetryDelay;
}

/// Orchestrates SeqDEX same-chain swaps:
/// - [liftInteractive]: lifts a live-maker interactive same-chain offer over the
///   SeqOB relay courier (`seqdexBuildSwapRequest` -> E2E `SwapRequest` -> maker
///   `SwapAccept` -> `seqdexSignAccept` verifying the maker's answer ->
///   `finalizeAndBroadcast` -> E2E `SwapComplete` receipt).
/// - [execute]: legacy RFQ daemon path.
class SwapService {
  SwapService._();

  static String _randId() {
    final r = Random.secure();
    return List<int>.generate(8, (_) => r.nextInt(256)).map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  }

  /// Relay WebSocket endpoint derived from [Backend.seqob].
  static String wsUrl() => '${Backend.seqob.replaceFirst(RegExp(r'^http'), 'ws')}/v1/ws';

  /// Lift a live-maker interactive same-chain [offer] over the SeqOB relay
  /// courier. Verifies the offer, pro-rata bounds, relay maker key echo, and
  /// the maker's co-signed PSET (via `seqdexSignAccept` -> `seqdex_verify_accept`)
  /// BEFORE signing anything, then self-broadcasts and couriers `SwapComplete`.
  ///
  /// Returns the broadcast txid. Throws on refusal, tampering, or timeout with
  /// nothing signed when the error occurs before `seqdexSignAccept`.
  static Future<String> liftInteractive({
    required String mnemonic,
    required SeqObOffer offer,
    required BigInt takeBaseAtoms,
    required String payAsset,
    required BigInt payAtoms,
    required String recvAsset,
    required BigInt recvAtoms,
    required String feeAsset,
    required BigInt feeAmount,
    required BigInt feeRate,
    bool confidential = false,
    void Function(String)? onStatus,
    InteractiveLiftDeps deps = const InteractiveLiftDeps(),
  }) async {
    // 1. Pre-flight validation: never open a session or build a PSET for an
    //    unverified, expired, incompatible, or out-of-bounds offer.
    if (offer.confidential) {
      if (!confidential) {
        throw Exception('A confidential offer requires blinded receive.');
      }
      if (offer.isFillableCovenant || offer.sameChain == null || offer.offerId.isEmpty) {
        throw Exception('This offer cannot be lifted interactively.');
      }
    } else if (!offer.isInteractiveSameChain) {
      throw Exception('This offer cannot be lifted interactively.');
    }
    if (!offer.verified) {
      throw Exception('Refusing an unverified offer; nothing signed.');
    }
    final makerPubHex = offer.makerPubkey.trim().toLowerCase();
    if (!_isCompressedPubkeyHex(makerPubHex)) {
      throw Exception('Offer carries an invalid maker public key; nothing signed.');
    }
    final now = (deps.nowUnix ?? () => DateTime.now().millisecondsSinceEpoch ~/ 1000)();
    if (offer.expiresAtUnix > 0 && offer.expiresAtUnix <= now) {
      throw Exception('This offer has expired; reload the book and try again.');
    }

    final payNorm = payAsset.trim().toLowerCase();
    final recvNorm = recvAsset.trim().toLowerCase();
    if (payNorm.isEmpty || recvNorm.isEmpty || payNorm == recvNorm || payNorm == 'btc' || recvNorm == 'btc') {
      throw Exception('Invalid swap assets; nothing signed.');
    }
    if (payNorm != offer.wantAsset.toLowerCase() || recvNorm != offer.offerAsset.toLowerCase()) {
      throw Exception('Offer assets do not match the requested swap; nothing signed.');
    }
    if (takeBaseAtoms <= BigInt.zero || takeBaseAtoms > offer.activeBaseAtoms) {
      throw Exception('Requested take exceeds what this offer still rests at.');
    }
    final proRata = interactiveProRata(offer, takeBaseAtoms);
    if (proRata == null || proRata.takeBase != takeBaseAtoms) {
      throw Exception('Requested size does not satisfy this offer’s terms.');
    }
    if (payAtoms <= BigInt.zero || recvAtoms <= BigInt.zero) {
      throw Exception('Swap amount must be positive.');
    }
    // Never pay more or receive less than the reviewed terms.
    if (proRata.recv < recvAtoms || proRata.pay > payAtoms) {
      throw Exception('Offer terms no longer match the reviewed amounts; nothing signed.');
    }

    // Open fee market: SWK forbids an explicit taker fee in the received asset
    // (fee_amount == 0 delegates it to the maker).
    final feeNorm = feeAsset.trim().toLowerCase();
    final effectiveFeeAmount = (feeNorm.isEmpty || feeNorm == recvNorm) ? BigInt.zero : feeAmount;

    // 2. Open the relay courier WebSocket with a fresh ephemeral session key.
    final ephemFn = deps.ephemeralKey ??
        () async {
          final kp = await core.seqobEphemeralKey();
          return (privHex: kp.privHex, pubHex: kp.pubHex);
        };
    final sealFn = deps.seal ??
        ({required String myPrivHex, required String peerPubHex, required Uint8List plaintext}) =>
            core.seqobE2ESeal(myPrivHex: myPrivHex, peerPubHex: peerPubHex, plaintext: plaintext);
    final openFn = deps.open ??
        ({required String myPrivHex, required String peerPubHex, required Uint8List sealed}) =>
            core.seqobE2EOpen(myPrivHex: myPrivHex, peerPubHex: peerPubHex, sealed: sealed);
    final buildFn = deps.buildSwapRequest ??
        ({
          required String mnemonic,
          required String esploraUrl,
          required String assetP,
          required BigInt amountP,
          required String assetR,
          required BigInt amountR,
          required String feeAsset,
          required BigInt feeAmount,
          required BigInt feeRate,
          required bool confidential,
        }) async {
          final out = await core.seqdexBuildSwapRequest(
            mnemonic: mnemonic,
            esploraUrl: esploraUrl,
            assetP: assetP,
            amountP: amountP,
            assetR: assetR,
            amountR: amountR,
            feeAsset: feeAsset,
            feeAmount: feeAmount,
            feeRate: feeRate,
            confidential: confidential,
          );
          return (id: out.id, swapRequestJson: out.swapRequestJson);
        };
    final signFn = deps.signAccept ??
        ({
          required String mnemonic,
          required String esploraUrl,
          required String swapRequestJson,
          required String acceptPset,
        }) =>
            core.seqdexSignAccept(
              mnemonic: mnemonic,
              esploraUrl: esploraUrl,
              swapRequestJson: swapRequestJson,
              acceptPset: acceptPset,
            );
    final broadcastFn = deps.finalizeAndBroadcast ??
        ({required String mnemonic, required String esploraUrl, required String pset}) =>
            core.finalizeAndBroadcast(mnemonic: mnemonic, esploraUrl: esploraUrl, pset: pset);

    final kp = await ephemFn();
    onStatus?.call('Opening lift…');
    final url = (deps.wsUrl ?? wsUrl)();
    final headers = Backend.authHeaders.isEmpty ? null : Map<String, dynamic>.from(Backend.authHeaders);
    final WebSocket ws;
    try {
      ws = await (deps.wsConnect != null
              ? deps.wsConnect!(url, headers: headers)
              : WebSocket.connect(url, headers: headers))
          .timeout(deps.connectTimeout);
    } catch (_) {
      throw Exception('Could not reach the order-book relay.');
    }

    final inbox = _WsInbox(ws);
    try {
      // 3. StartLift handshake + MITM key check.
      ws.add(jsonEncode({
        'start_lift': {
          'offer_id': offer.offerId,
          'maker_pubkey': makerPubHex,
          'take_amount': takeBaseAtoms.toString(),
          'taker_fee_asset': feeNorm,
          'taker_session_pubkey': base64Encode(_hexBytes(kp.pubHex)),
        },
      }));

      Map<String, dynamic>? la;
      final acceptDeadline = DateTime.now().add(deps.acceptTimeout);
      for (var n = 0; n < 16 && la == null; n++) {
        final rem = acceptDeadline.difference(DateTime.now());
        if (rem <= Duration.zero) break;
        Map<String, dynamic> m;
        try {
          m = await inbox.next(rem);
        } on _WsEndedException catch (e) {
          throw Exception('The relay did not accept the lift (${e.message}).');
        }
        final errObj = m['error'];
        if (errObj != null) {
          final msg = errObj is Map ? '${pick(errObj, ['message', 'error']) ?? jsonEncode(errObj)}' : '$errObj';
          throw Exception('relay: $msg');
        }
        final accepted = m['lift_accepted'] ?? m['liftAccepted'];
        if (accepted is Map) la = Map<String, dynamic>.from(accepted);
      }
      if (la == null) {
        throw Exception('The relay did not accept the lift.');
      }

      // SECURITY: derive the E2E key from the signed offer's maker_pubkey, never
      // from the relay echo. If the relay echoes a different key (base64 or hex),
      // abort at once before building or sealing anything.
      final echo = la['maker_session_pubkey'] ?? la['makerSessionPubkey'];
      if (echo != null && '$echo'.isNotEmpty && !_pubkeyEchoMatches(makerPubHex, '$echo')) {
        throw Exception('The relay returned a mismatched maker key (possible MITM); aborting.');
      }
      final sessionId = '${la['session_id'] ?? la['sessionId'] ?? ''}';
      if (sessionId.isEmpty) {
        throw Exception('The relay did not accept the lift.');
      }

      // 4. Build taker SwapRequest (unsigned/unblinded PSETv2 + revealed blinders).
      onStatus?.call('Building your half of the swap…');
      final built = await buildFn(
        mnemonic: mnemonic,
        esploraUrl: Backend.esplora,
        assetP: payNorm,
        amountP: proRata.pay,
        assetR: recvNorm,
        amountR: proRata.recv,
        feeAsset: feeNorm.isEmpty ? payNorm : feeNorm,
        feeAmount: effectiveFeeAmount,
        feeRate: feeRate,
        confidential: confidential,
      );
      final reqJson = jsonDecode(built.swapRequestJson) as Map<String, dynamic>;
      _assertSwapRequestMatches(reqJson, assetP: payNorm, amountP: proRata.pay, assetR: recvNorm, amountR: proRata.recv);

      // 5. Encode protobuf, seal E2E to the verified maker key, and send.
      final sealedReq = await sealFn(
        myPrivHex: kp.privHex,
        peerPubHex: makerPubHex,
        plaintext: encodeSwapRequest(reqJson),
      );
      onStatus?.call('Sent to the maker; awaiting co-sign…');
      ws.add(jsonEncode({
        'swap_msg': {'session_id': sessionId, 'ciphertext': base64Encode(sealedReq)},
      }));

      // 6. Await the maker's sealed SwapAccept (or SwapFail) under ONE total deadline.
      //    Until this arrives nothing is signed, so a quiet or refusing maker leaves
      //    zero committed state.
      SwapAcceptWire? acc;
      final cosignDeadline = DateTime.now().add(deps.cosignTimeout);
      var badFrames = 0;
      while (acc == null) {
        final rem = cosignDeadline.difference(DateTime.now());
        if (rem <= Duration.zero) {
          throw Exception(
              'maker did not answer: the other side did not co-sign in time, and this wallet signed nothing, so nothing was traded');
        }
        Map<String, dynamic> m;
        try {
          m = await inbox.next(rem);
        } on _WsEndedException {
          throw Exception(
              'maker did not answer: the other side did not co-sign in time, and this wallet signed nothing, so nothing was traded');
        }
        final errObj = m['error'];
        if (errObj != null) {
          final msg = errObj is Map ? '${pick(errObj, ['message', 'error']) ?? jsonEncode(errObj)}' : '$errObj';
          throw Exception('maker: $msg');
        }
        final sm = m['swap_msg'] ?? m['swapMsg'];
        if (sm is! Map) continue;
        final smSid = '${sm['session_id'] ?? sm['sessionId'] ?? ''}';
        if (smSid.isNotEmpty && smSid != sessionId) continue;
        final ct = sm['ciphertext'];
        if (ct is! String || ct.isEmpty) continue;
        Uint8List opened;
        try {
          opened = await openFn(
            myPrivHex: kp.privHex,
            peerPubHex: makerPubHex,
            sealed: base64Decode(ct),
          );
        } catch (_) {
          if (++badFrames >= 8) {
            throw Exception('Received unreadable responses from the maker; nothing signed.');
          }
          continue;
        }
        SwapAcceptWire decoded;
        try {
          decoded = decodeSwapAccept(opened);
        } catch (_) {
          if (++badFrames >= 8) {
            throw Exception('Received malformed responses from the maker; nothing signed.');
          }
          continue;
        }
        if (decoded.isFail) {
          final reason = (decoded.failureMessage ?? '').trim();
          throw Exception(
              'maker refused: ${reason.isNotEmpty ? reason : 'the maker could not co-sign this lift'}; this wallet signed nothing, so nothing was traded');
        }
        if (decoded.requestId.isNotEmpty && built.id.isNotEmpty && decoded.requestId != built.id) {
          throw Exception("refusing the maker's swap: accept request_id does not match our request");
        }
        if (decoded.transaction.isEmpty) {
          throw Exception('No co-signed swap returned by the maker; nothing signed.');
        }
        acc = decoded;
      }

      // 7. Verify the maker's PSET against our SwapRequest BEFORE signing (Rust
      //    `wollet.seqdex_verify_accept` checks every input, output, asset, amount,
      //    scriptPubKey, and blinding form), then sign and strip bip32 fields.
      onStatus?.call('Verifying and signing…');
      final stripped = await signFn(
        mnemonic: mnemonic,
        esploraUrl: Backend.esplora,
        swapRequestJson: built.swapRequestJson,
        acceptPset: acc.transaction,
      );

      // 8. Finalize and self-broadcast (with transient retry once signed, since
      //    both parties' signatures are now present), then best-effort courier
      //    SwapComplete.
      onStatus?.call('Broadcasting…');
      String? txid;
      for (var attempt = 0; attempt < 3; attempt++) {
        try {
          txid = await broadcastFn(
            mnemonic: mnemonic,
            esploraUrl: Backend.esplora,
            pset: stripped,
          );
          break;
        } catch (e) {
          if (attempt == 2 || _isPermanentBroadcastRefusal(e)) rethrow;
          final delay = deps.broadcastRetryDelay * (1 << attempt);
          if (delay > Duration.zero) await Future<void>.delayed(delay);
        }
      }
      final broadcastTxid = txid!;
      try {
        final completeBytes = encodeSwapComplete(
          id: _randId(),
          acceptId: acc.id,
          transaction: stripped,
        );
        final sealedComplete = await sealFn(
          myPrivHex: kp.privHex,
          peerPubHex: makerPubHex,
          plaintext: completeBytes,
        );
        ws.add(jsonEncode({
          'swap_msg': {'session_id': sessionId, 'ciphertext': base64Encode(sealedComplete)},
        }));
      } catch (_) {
        // Non-fatal: the transaction is already broadcast on-chain.
      }
      return broadcastTxid;
    } finally {
      await inbox.close();
    }
  }

  /// Legacy RFQ daemon path: execute [q] with the wallet's [mnemonic]; returns the settled txid.
  static Future<String> execute(String mnemonic, SwapQuote q) async {
    final out = await core.seqdexBuildSwapRequest(
      mnemonic: mnemonic,
      esploraUrl: Backend.esplora,
      assetP: q.assetP,
      amountP: q.amountP,
      assetR: q.assetR,
      amountR: q.amountR,
      // The taker funds the network fee itself: lwk adds a fee input + an explicit
      // fee output in feeAsset to the swap PSET. feeRate is only for the dust fold.
      feeAsset: q.feeAsset,
      feeAmount: q.feeAmount,
      feeRate: q.feeRate,
      // Transparent by default: the swap pays the wallet's usual address in the clear.
      confidential: false,
    );
    final swapReq = jsonDecode(out.swapRequestJson) as Map<String, dynamic>;
    // The network fee now lives in the PSET (taker-funded); the wire fee_amount is
    // the market COMMISSION channel only — send 0 so the daemon doesn't double the
    // fee or shift the maker's receive amount.
    final accept = await SeqdexClient.propose(q.market, q.side, swapReq, BigInt.zero, q.feeAsset);
    // The maker's answer is checked against this wallet's own request before anything is signed.
    final stripped = await core.seqdexSignAccept(
        mnemonic: mnemonic, esploraUrl: Backend.esplora, swapRequestJson: out.swapRequestJson, acceptPset: accept.transaction);
    try {
      return await SeqdexClient.complete(_randId(), accept.id, stripped);
    } catch (_) {
      // Daemon couldn't finalize/relay; the stripped PSET keeps both parties'
      // signatures, so we can finalize + broadcast it ourselves.
      return await core.finalizeAndBroadcast(mnemonic: mnemonic, esploraUrl: Backend.esplora, pset: stripped);
    }
  }
}

void _assertSwapRequestMatches(
  Map<String, dynamic> reqJson, {
  required String assetP,
  required BigInt amountP,
  required String assetR,
  required BigInt amountR,
}) {
  final ap = '${pick(reqJson, ['asset_p', 'assetP']) ?? ''}'.toLowerCase();
  final ar = '${pick(reqJson, ['asset_r', 'assetR']) ?? ''}'.toLowerCase();
  final amtP = BigInt.tryParse('${pick(reqJson, ['amount_p', 'amountP']) ?? ''}');
  final amtR = BigInt.tryParse('${pick(reqJson, ['amount_r', 'amountR']) ?? ''}');
  final tx = '${pick(reqJson, ['transaction']) ?? ''}';
  if (ap != assetP || ar != assetR || amtP != amountP || amtR != amountR || tx.isEmpty) {
    throw Exception('Built swap request did not match requested terms; aborting.');
  }
}

bool _isCompressedPubkeyHex(String hex) =>
    hex.length == 66 && (hex.startsWith('02') || hex.startsWith('03')) && RegExp(r'^[0-9a-f]{66}$').hasMatch(hex);

bool _pubkeyEchoMatches(String expectedHex, String echo) {
  final expected = _hexBytes(expectedHex);
  final trimmed = echo.trim();
  Uint8List actual;
  if (trimmed.length == 66 && RegExp(r'^[0-9a-fA-F]{66}$').hasMatch(trimmed)) {
    actual = _hexBytes(trimmed);
  } else {
    try {
      actual = base64Decode(base64.normalize(trimmed));
    } catch (_) {
      return false;
    }
  }
  if (actual.length != expected.length) return false;
  for (var i = 0; i < expected.length; i++) {
    if (actual[i] != expected[i]) return false;
  }
  return true;
}

bool _isPermanentBroadcastRefusal(Object e) {
  final s = '$e'.toLowerCase();
  return s.contains('bad-txns-') ||
      s.contains('txn-mempool-conflict') ||
      s.contains('mandatory-script-verify-flag') ||
      s.contains('min relay fee not met') ||
      s.contains('insufficient fee') ||
      s.contains('dust');
}

Uint8List _hexBytes(String hex) {
  final s = hex.startsWith('0x') ? hex.substring(2) : hex;
  if (s.length.isOdd) throw const FormatException('odd hex length');
  final out = Uint8List(s.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(s.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

// --- Pull-based WebSocket inbox with clean timer cancellation ----------------

class _WsEndedException implements Exception {
  const _WsEndedException(this.message);
  final String message;
  @override
  String toString() => message;
}

class _WsInbox {
  _WsInbox(this._ws) {
    _sub = _ws.listen(
      (data) {
        try {
          final s = data is String ? data : utf8.decode(data as List<int>);
          final m = jsonDecode(s);
          if (m is Map) {
            final map = Map<String, dynamic>.from(m);
            final w = _waiter;
            if (w != null && !w.isCompleted) {
              _waiter = null;
              w.complete(map);
            } else {
              _buffer.add(map);
            }
          }
        } catch (_) {/* ignore undecodable frames */}
      },
      onError: (_) => _failWaiter('relay connection error'),
      onDone: () {
        _closed = true;
        _failWaiter('relay connection closed');
      },
    );
  }

  final WebSocket _ws;
  final _buffer = <Map<String, dynamic>>[];
  Completer<Map<String, dynamic>>? _waiter;
  StreamSubscription? _sub;
  bool _closed = false;

  void _failWaiter(String msg) {
    final w = _waiter;
    _waiter = null;
    if (w != null && !w.isCompleted) {
      w.completeError(_WsEndedException(msg));
    }
  }

  Future<Map<String, dynamic>> next(Duration timeout) {
    if (_buffer.isNotEmpty) return Future.value(_buffer.removeAt(0));
    if (_closed) return Future.error(const _WsEndedException('relay connection closed'));
    final c = Completer<Map<String, dynamic>>();
    _waiter = c;
    final timer = Timer(timeout, () {
      if (identical(_waiter, c) && !c.isCompleted) {
        _waiter = null;
        c.completeError(const _WsEndedException('timed out waiting for the maker'));
      }
    });
    return c.future.whenComplete(timer.cancel);
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _failWaiter('relay connection closed');
    try {
      await _sub?.cancel();
    } catch (_) {}
    try {
      await _ws.close();
    } catch (_) {}
  }
}

// --- Minimal protobuf wire codec for inner swap messages ---------------------
// Byte-compatible with `seqdex.v1.SwapRequest`, `SwapAccept`, `SwapFail`, and
// `SwapComplete` (mirrors sequentia-web-wallet/seqob.js).

class _PbWriter {
  final _b = BytesBuilder(copy: false);

  Uint8List toBytes() => _b.toBytes();

  void _varint(BigInt v) {
    if (v.isNegative) throw ArgumentError('negative protobuf varint');
    var n = v;
    final mask = BigInt.from(0x7f);
    while (n > mask) {
      _b.addByte((n & mask).toInt() | 0x80);
      n >>= 7;
    }
    _b.addByte(n.toInt());
  }

  void _tag(int field, int wireType) {
    _varint((BigInt.from(field) << 3) | BigInt.from(wireType));
  }

  void str(int field, String? s) {
    if (s == null || s.isEmpty) return;
    final enc = utf8.encode(s);
    _tag(field, 2);
    _varint(BigInt.from(enc.length));
    _b.add(enc);
  }

  void uint(int field, Object? v) {
    if (v == null) return;
    final BigInt n;
    if (v is BigInt) {
      n = v;
    } else if (v is int) {
      n = BigInt.from(v);
    } else {
      n = BigInt.tryParse('$v') ?? BigInt.zero;
    }
    if (n.isNegative) throw ArgumentError('negative protobuf uint for field $field: $n');
    if (n == BigInt.zero) return;
    _tag(field, 0);
    _varint(n);
  }

  void msg(int field, Uint8List? sub) {
    if (sub == null) return;
    _tag(field, 2);
    _varint(BigInt.from(sub.length));
    _b.add(sub);
  }
}

({BigInt value, int next}) _readVarint(Uint8List b, int offset) {
  var i = offset;
  var shift = 0;
  var result = BigInt.zero;
  while (true) {
    if (i >= b.length) throw const FormatException('truncated protobuf varint');
    if (shift > 63) throw const FormatException('protobuf varint overflow');
    final byte = b[i++];
    result |= BigInt.from(byte & 0x7f) << shift;
    if ((byte & 0x80) == 0) break;
    shift += 7;
  }
  return (value: result, next: i);
}

Map<int, List<Object>> _readPbFields(Uint8List b) {
  final out = <int, List<Object>>{};
  var i = 0;
  while (i < b.length) {
    final tagRes = _readVarint(b, i);
    i = tagRes.next;
    final field = (tagRes.value >> 3).toInt();
    final wtype = (tagRes.value & BigInt.from(7)).toInt();
    if (field <= 0) throw const FormatException('invalid protobuf field number');
    Object val;
    if (wtype == 0) {
      final v = _readVarint(b, i);
      val = v.value;
      i = v.next;
    } else if (wtype == 2) {
      final lenRes = _readVarint(b, i);
      i = lenRes.next;
      if (lenRes.value.isNegative || lenRes.value > BigInt.from(b.length - i)) {
        throw const FormatException('truncated protobuf length-delimited field');
      }
      final n = lenRes.value.toInt();
      val = Uint8List.sublistView(b, i, i + n);
      i += n;
    } else if (wtype == 5) {
      if (i + 4 > b.length) throw const FormatException('truncated protobuf fixed32');
      val = Uint8List.sublistView(b, i, i + 4);
      i += 4;
    } else if (wtype == 1) {
      if (i + 8 > b.length) throw const FormatException('truncated protobuf fixed64');
      val = Uint8List.sublistView(b, i, i + 8);
      i += 8;
    } else {
      throw FormatException('unsupported protobuf wiretype $wtype');
    }
    (out[field] ??= []).add(val);
  }
  return out;
}

String _lastPbStr(Map<int, List<Object>> fields, int n) {
  final list = fields[n];
  if (list == null || list.isEmpty) return '';
  final v = list.last;
  return v is Uint8List ? utf8.decode(v) : '';
}

Uint8List _encodeUnblindedInput(Map<String, dynamic> u) {
  final w = _PbWriter();
  w.uint(1, u['index'] ?? 0);
  w.str(2, '${u['asset'] ?? ''}');
  w.uint(3, u['amount'] ?? 0);
  w.str(4, '${pick(u, ['asset_blinder', 'assetBlinder']) ?? ''}');
  w.str(5, '${pick(u, ['amount_blinder', 'amountBlinder']) ?? ''}');
  return w.toBytes();
}

/// Encode a `seqdex.v1.SwapRequest` JSON map (from `seqdexBuildSwapRequest`)
/// into protobuf wire bytes for the E2E courier.
Uint8List encodeSwapRequest(Map<String, dynamic> reqJson) {
  final w = _PbWriter();
  w.str(1, '${pick(reqJson, ['id']) ?? ''}');
  w.uint(2, pick(reqJson, ['amount_p', 'amountP']));
  w.str(3, '${pick(reqJson, ['asset_p', 'assetP']) ?? ''}');
  w.uint(4, pick(reqJson, ['amount_r', 'amountR']));
  w.str(5, '${pick(reqJson, ['asset_r', 'assetR']) ?? ''}');
  w.str(6, '${pick(reqJson, ['transaction']) ?? ''}');
  final ui = pick(reqJson, ['unblinded_inputs', 'unblindedInputs']);
  if (ui is List) {
    for (final e in ui) {
      if (e is Map) w.msg(7, _encodeUnblindedInput(Map<String, dynamic>.from(e)));
    }
  }
  return w.toBytes();
}

/// Decode a maker's sealed protobuf reply into either a `SwapAccept` or a
/// `SwapFail` (which shares fields 1-2 and carries `failure_code` varint at
/// field 3 and `failure_message` string at field 4). Follows proto3 last-wins
/// semantics for scalar fields.
SwapAcceptWire decodeSwapAccept(Uint8List bytes) {
  final f = _readPbFields(bytes);
  final v3 = (f[3] != null && f[3]!.isNotEmpty) ? f[3]!.last : null;
  final v4 = (f[4] != null && f[4]!.isNotEmpty) ? f[4]!.last : null;
  final f3Str = v3 is Uint8List ? utf8.decode(v3) : '';
  if (v3 is BigInt || (v4 is Uint8List && f3Str.isEmpty)) {
    return SwapAcceptWire(
      id: _lastPbStr(f, 1),
      requestId: _lastPbStr(f, 2),
      transaction: '',
      failureCode: v3 is BigInt ? v3.toInt() : 0,
      failureMessage: _lastPbStr(f, 4),
    );
  }
  return SwapAcceptWire(
    id: _lastPbStr(f, 1),
    requestId: _lastPbStr(f, 2),
    transaction: f3Str,
  );
}

/// Encode a `seqdex.v1.SwapComplete` receipt into protobuf wire bytes for the
/// E2E courier.
Uint8List encodeSwapComplete({
  required String id,
  required String acceptId,
  required String transaction,
}) {
  final w = _PbWriter();
  w.str(1, id);
  w.str(2, acceptId);
  w.str(3, transaction);
  return w.toBytes();
}
