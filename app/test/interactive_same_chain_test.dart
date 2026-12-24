import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ambra/src/data/book_levels.dart';
import 'package:ambra/src/data/config.dart';
import 'package:ambra/src/data/market_walk.dart';
import 'package:ambra/src/data/pretty_error.dart';
import 'package:ambra/src/data/seqob_client.dart';
import 'package:ambra/src/data/swap_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

const _tseq = 'c8eccacf0953e1931cd31e434d8319101cc36e6c38b0e2104d8687552fae3e40';
const _usdx = '2a515539da5e6a60caa7766ecd65bac0c10d15717ddd2088844ba58f4d04b9de';
const _eurx = 'e39685e718516156679088d9400d11a1eb82bf7cc27c5b9f5a614b8c91246d13';

// Valid 33-byte compressed pubkey hex strings for testing.
const _makerPubA = '02aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _makerPubB = '03bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
const _ephemPriv = '1111111111111111111111111111111111111111111111111111111111111111';
const _ephemPub = '02cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc';

Uint8List _hexToBytes(String hex) {
  final out = Uint8List(hex.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

Map<String, dynamic> _rawInteractiveSell({
  String id = 'int-sell-1',
  String base = _tseq,
  String quote = _usdx,
  int baseAmt = 1000,
  int wantAmt = 500,
  String maker = _makerPubA,
  bool allowPartial = true,
  int minFill = 0,
  int expiresAt = 2000,
  bool confidential = false,
}) =>
    {
      'offer_id': id,
      'pair': {'base_asset': base, 'quote_asset': quote},
      'trade_dir': 'TRADE_DIR_SELL',
      'base_amount': '$baseAmt',
      'offer_amount': '$baseAmt',
      'offer_asset': base,
      'want_amount': '$wantAmt',
      'want_asset': quote,
      'allow_partial': allowPartial,
      'min_fill': '$minFill',
      'expires_at_unix': '$expiresAt',
      'maker_pubkey': maker,
      'confidential': confidential,
      'same_chain': {'maker_recv_address': 'tex1qmakerrecv'},
    };

Map<String, dynamic> _rawInteractiveBuy({
  String id = 'int-buy-1',
  String pairBase = _tseq,
  String pairQuote = _usdx,
  int baseAmt = 1000, // in pairBase (want_asset)
  int offerAmt = 400, // in pairQuote (offer_asset, maker gives)
  String maker = _makerPubB,
  bool allowPartial = true,
  int minFill = 0,
  int expiresAt = 2000,
}) =>
    {
      'offer_id': id,
      'pair': {'base_asset': pairBase, 'quote_asset': pairQuote},
      'trade_dir': 'TRADE_DIR_BUY',
      'base_amount': '$baseAmt',
      'offer_amount': '$offerAmt',
      'offer_asset': pairQuote,
      'want_amount': '$baseAmt',
      'want_asset': pairBase,
      'allow_partial': allowPartial,
      'min_fill': '$minFill',
      'expires_at_unix': '$expiresAt',
      'maker_pubkey': maker,
      'same_chain': {'maker_recv_address': 'tex1qmakerbuy'},
    };

Map<String, dynamic> _rawCovenantSell({
  String id = 'cov-sell-1',
  String base = _tseq,
  String quote = _usdx,
  int baseAmt = 1000,
  int wantAmt = 550,
  int minLot = 10,
  String maker = _makerPubB,
  int expiresAt = 2000,
}) =>
    {
      'offer_id': id,
      'pair': {'base_asset': base, 'quote_asset': quote},
      'trade_dir': 'TRADE_DIR_SELL',
      'base_amount': '$baseAmt',
      'offer_amount': '$baseAmt',
      'offer_asset': base,
      'want_amount': '$wantAmt',
      'want_asset': quote,
      'expires_at_unix': '$expiresAt',
      'maker_pubkey': maker,
      'covenant': {
        'covenant_txid': 'deadbeef' * 8,
        'covenant_vout': 0,
        'min_lot': '$minLot',
      },
    };

SeqObOffer _interactiveOffer({
  String id = 'int-1',
  String pairBase = _tseq,
  String pairQuote = _usdx,
  String? offerAsset,
  String? wantAsset,
  int signedOffer = 1000,
  int signedWant = 500,
  int? signedBase,
  int? activeBase,
  String maker = _makerPubA,
  bool verified = true,
  bool allowPartial = true,
  int minFill = 0,
  int expiresAt = 2000,
  bool confidential = false,
}) {
  final sb = BigInt.from(signedBase ?? signedOffer);
  final ab = BigInt.from(activeBase ?? (signedBase ?? signedOffer));
  final so = BigInt.from(signedOffer);
  final sw = BigInt.from(signedWant);
  final availRecv = ab >= sb ? so : (so * ab) ~/ sb;
  final availWant = ab >= sb ? sw : (sw * ab + sb - BigInt.one) ~/ sb;
  return SeqObOffer(
    raw: {
      'offer_id': id,
      'same_chain': {'maker_recv_address': 'tex1qmaker'},
    },
    offerId: id,
    baseAsset: pairBase,
    quoteAsset: pairQuote,
    offerAsset: offerAsset ?? pairBase,
    wantAsset: wantAsset ?? pairQuote,
    tradeDir: (offerAsset ?? pairBase) == pairBase ? 1 : 2,
    baseAtoms: availRecv,
    wantAtoms: availWant,
    signedOfferAtoms: so,
    signedWantAtoms: sw,
    signedBaseAtoms: sb,
    activeBaseAtoms: ab,
    minLot: allowPartial ? BigInt.from(minFill > 0 ? minFill : 1) : so,
    covenant: null,
    sameChain: const {'maker_recv_address': 'tex1qmaker'},
    allowPartial: allowPartial,
    minFill: BigInt.from(minFill),
    expiresAtUnix: expiresAt,
    makerPubkey: maker,
    verified: verified,
    confidential: confidential,
  );
}

Uint8List _encodePbSwapAccept({required String id, required String requestId, required String transaction}) {
  final b = BytesBuilder();
  void str(int field, String s) {
    if (s.isEmpty) return;
    final enc = utf8.encode(s);
    b.addByte((field << 3) | 2);
    var n = enc.length;
    while (n > 0x7f) {
      b.addByte((n & 0x7f) | 0x80);
      n >>= 7;
    }
    b.addByte(n);
    b.add(enc);
  }

  str(1, id);
  str(2, requestId);
  str(3, transaction);
  return b.toBytes();
}

Uint8List _encodePbSwapFail({required String id, required String requestId, required int code, required String message}) {
  final b = BytesBuilder();
  void varint(int v) {
    var n = v;
    while (n > 0x7f) {
      b.addByte((n & 0x7f) | 0x80);
      n >>= 7;
    }
    b.addByte(n);
  }

  void str(int field, String s) {
    if (s.isEmpty) return;
    final enc = utf8.encode(s);
    b.addByte((field << 3) | 2);
    varint(enc.length);
    b.add(enc);
  }

  str(1, id);
  str(2, requestId);
  if (code != 0) {
    b.addByte((3 << 3) | 0);
    varint(code);
  }
  str(4, message);
  return b.toBytes();
}

/// Loopback WebSocket relay server for testing [SwapService.liftInteractive].
class _FakeCourierRelay {
  late final HttpServer _server;
  final List<Map<String, dynamic>> received = [];
  void Function(WebSocket ws, Map<String, dynamic> msg)? onMessage;

  String get wsUrl => 'ws://${_server.address.address}:${_server.port}/seqob/v1/ws';

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen((req) async {
      if (WebSocketTransformer.isUpgradeRequest(req)) {
        final ws = await WebSocketTransformer.upgrade(req);
        ws.listen((data) {
          final m = jsonDecode('$data') as Map<String, dynamic>;
          received.add(m);
          onMessage?.call(ws, m);
        });
      } else {
        req.response.statusCode = 404;
        await req.response.close();
      }
    });
  }

  Future<void> close() => _server.close(force: true);
}

void main() {
  group('SeqObClient.fetchBook — interactive & covenant offers', () {
    test('lists verified interactive same-chain offers alongside covenant offers, cheapest-first', () async {
      final forwardBody = jsonEncode({
        'offers': [
          _rawCovenantSell(id: 'cov-expensive', baseAmt: 1000, wantAmt: 600), // 0.60
          _rawInteractiveSell(id: 'int-cheap', baseAmt: 1000, wantAmt: 500), // 0.50
          _rawCovenantSell(id: 'cov-mid', baseAmt: 1000, wantAmt: 550), // 0.55
        ],
      });
      final book = await SeqObClient.fetchBook(
        _tseq,
        _usdx,
        nowUnix: 1000,
        verifyOffer: (_) async => true,
        get: (u) async {
          if (u.path.endsWith('/$_tseq/$_usdx/orderbook')) return http.Response(forwardBody, 200);
          return http.Response(jsonEncode({'offers': []}), 200);
        },
      );
      expect(book.offers.map((o) => o.offerId).toList(), ['int-cheap', 'cov-mid', 'cov-expensive']);
      expect(book.offers[0].isInteractiveSameChain, isTrue);
      expect(book.offers[0].isFillableCovenant, isFalse);
      expect(book.offers[1].isFillableCovenant, isTrue);
      expect(book.offers[1].isInteractiveSameChain, isFalse);
      expect(book.depthBaseAtoms, BigInt.from(3000));
    });

    test('interactive-only pair (no covenants) populates the book cleanly', () async {
      final body = jsonEncode({
        'offers': [
          _rawInteractiveSell(id: 'only-live-1', base: _tseq, quote: _eurx, baseAmt: 5000, wantAmt: 4200),
          _rawInteractiveSell(id: 'only-live-2', base: _tseq, quote: _eurx, baseAmt: 3000, wantAmt: 2700),
        ],
      });
      final book = await SeqObClient.fetchBook(
        _tseq,
        _eurx,
        nowUnix: 1000,
        verifyOffer: (_) async => true,
        get: (u) async => u.path.endsWith('/$_tseq/$_eurx/orderbook')
            ? http.Response(body, 200)
            : http.Response('not found', 404),
      );
      expect(book.offers.length, 2);
      expect(book.best!.offerId, 'only-live-1');
      expect(book.offers.every((o) => o.isInteractiveSameChain), isTrue);
    });

    test('reads reversed-market BUY interactive offers and normalizes assets and sizes', () async {
      // User wants to receive USDX by paying tSEQ: fetchBook(USDX, tSEQ).
      // The canonical market is tSEQ/USDX, where a maker posted a BUY of 1000 tSEQ offering 400 USDX.
      final revBody = jsonEncode({
        'offers': [
          _rawInteractiveBuy(id: 'rev-buy', pairBase: _tseq, pairQuote: _usdx, baseAmt: 1000, offerAmt: 400),
          // Opposite-direction SELL on tSEQ/USDX (gives tSEQ, wants USDX) must NOT appear when buying USDX.
          _rawInteractiveSell(id: 'wrong-dir', base: _tseq, quote: _usdx, baseAmt: 1000, wantAmt: 450),
        ],
      });
      final book = await SeqObClient.fetchBook(
        _usdx,
        _tseq,
        nowUnix: 1000,
        verifyOffer: (_) async => true,
        get: (u) async {
          if (u.path.endsWith('/$_tseq/$_usdx/orderbook')) return http.Response(revBody, 200);
          return http.Response(jsonEncode({'offers': []}), 200);
        },
      );
      expect(book.offers.length, 1);
      final o = book.offers.single;
      expect(o.offerId, 'rev-buy');
      expect(o.offerAsset, _usdx);
      expect(o.wantAsset, _tseq);
      expect(o.baseIsReceive, isFalse);
      expect(o.baseAtoms, BigInt.from(400)); // available USDX to receive
      expect(o.wantAtoms, BigInt.from(1000)); // tSEQ to pay
      expect(o.signedBaseAtoms, BigInt.from(1000)); // in pair.base_asset (tSEQ) units
    });

    test('applies relay statuses active_amount and drops zero-active offers', () async {
      final body = jsonEncode({
        'offers': [
          _rawInteractiveSell(id: 'partial', baseAmt: 1000, wantAmt: 500, maker: _makerPubA),
          _rawInteractiveSell(id: 'exhausted', baseAmt: 1000, wantAmt: 400, maker: _makerPubB),
        ],
        'statuses': [
          {'offer_id': 'partial', 'maker_pubkey': _makerPubA, 'active_amount': '300'},
          {'offer_id': 'exhausted', 'maker_pubkey': _makerPubB, 'active_amount': '0'},
        ],
      });
      final book = await SeqObClient.fetchBook(
        _tseq,
        _usdx,
        nowUnix: 1000,
        verifyOffer: (_) async => true,
        get: (u) async => u.path.endsWith('/$_tseq/$_usdx/orderbook')
            ? http.Response(body, 200)
            : http.Response(jsonEncode({'offers': []}), 200),
      );
      expect(book.offers.length, 1);
      final o = book.offers.single;
      expect(o.offerId, 'partial');
      expect(o.activeBaseAtoms, BigInt.from(300));
      expect(o.baseAtoms, BigInt.from(300));
      expect(o.wantAtoms, BigInt.from(150));
      expect(o.priceAtomsPerBase, closeTo(0.5, 1e-9));
    });

    test('drops unverified interactive, expired, zero-amount, cross-chain, LN, leaf, restricted, and confidential offers', () async {
      final body = jsonEncode({
        'offers': [
          _rawInteractiveSell(id: 'good', baseAmt: 1000, wantAmt: 500),
          _rawInteractiveSell(id: 'unverified', baseAmt: 1000, wantAmt: 100),
          _rawInteractiveSell(id: 'expired', baseAmt: 1000, wantAmt: 100, expiresAt: 1000),
          _rawInteractiveSell(id: 'zero-base', baseAmt: 0, wantAmt: 100),
          _rawInteractiveSell(id: 'zero-want', baseAmt: 1000, wantAmt: 0),
          _rawInteractiveSell(id: 'conf', baseAmt: 1000, wantAmt: 100, confidential: true),
          {
            ..._rawInteractiveSell(id: 'no-recv-addr'),
            'same_chain': {'maker_recv_address': ''},
          },
          {
            ..._rawInteractiveSell(id: 'cross'),
            'cross_chain': {'btc_sentinel': 'BTC'},
          },
          {
            ..._rawInteractiveSell(id: 'ln'),
            'lightning': {'ln_direction': 1},
          },
          {
            ..._rawInteractiveSell(id: 'leaf'),
            'resting_leaf': {'order_id': 'x'},
          },
          {
            ..._rawInteractiveSell(id: 'simplicity'),
            'simplicity_covenant': {'template_hash': 'aa'},
          },
          {
            ..._rawInteractiveSell(id: 'restricted'),
            'restricted': {'policy_server': 'https://p'},
          },
          {
            ..._rawInteractiveSell(id: 'gated'),
            'gated_order': {'policy_server': 'https://p'},
          },
          _rawInteractiveSell(id: 'btc-sentinel', base: 'BTC', quote: _usdx),
        ],
      });
      final book = await SeqObClient.fetchBook(
        _tseq,
        _usdx,
        nowUnix: 1000,
        verifyOffer: (o) async => o['offer_id'] != 'unverified',
        get: (u) async => u.path.endsWith('/$_tseq/$_usdx/orderbook')
            ? http.Response(body, 200)
            : http.Response(jsonEncode({'offers': []}), 200),
      );
      expect(book.offers.map((o) => o.offerId).toList(), ['good']);
    });

    test('deduplicates offers across both orientations and throws when both endpoints fail', () async {
      final dup = _rawInteractiveSell(id: 'dup-1', baseAmt: 500, wantAmt: 250);
      final book = await SeqObClient.fetchBook(
        _tseq,
        _usdx,
        nowUnix: 1000,
        verifyOffer: (_) async => true,
        get: (_) async => http.Response(jsonEncode({'offers': [dup]}), 200),
      );
      expect(book.offers.length, 1);

      await expectLater(
        SeqObClient.fetchBook(
          _tseq,
          _usdx,
          nowUnix: 1000,
          verifyOffer: (_) async => true,
          get: (_) async => http.Response('boom', 502),
        ),
        throwsA(isA<Exception>()),
      );
    });

    test('omitted allow_partial defaults to false for interactive offers (proto3) and true for covenants', () async {
      final intOmitted = Map<String, dynamic>.from(_rawInteractiveSell(id: 'int-omitted'))..remove('allow_partial');
      final covOmitted = Map<String, dynamic>.from(_rawCovenantSell(id: 'cov-omitted'))..remove('allow_partial');
      final book = await SeqObClient.fetchBook(
        _tseq,
        _usdx,
        nowUnix: 1000,
        verifyOffer: (_) async => true,
        get: (u) async => u.path.endsWith('/$_tseq/$_usdx/orderbook')
            ? http.Response(jsonEncode({'offers': [intOmitted, covOmitted]}), 200)
            : http.Response(jsonEncode({'offers': []}), 200),
      );
      final i = book.offers.firstWhere((o) => o.offerId == 'int-omitted');
      final c = book.offers.firstWhere((o) => o.offerId == 'cov-omitted');
      expect(i.allowPartial, isFalse);
      expect(i.minLot, BigInt.from(1000));
      expect(c.allowPartial, isTrue);
      expect(c.minLot, BigInt.from(10));
    });
  });

  group('planMarketWalk & aggregateLevels — interactive same-chain offers', () {
    test('sweeps across interactive and covenant offers best-first, respecting active size and minFill', () {
      final intCheap = _interactiveOffer(
        id: 'int-cheap',
        signedOffer: 1000,
        signedWant: 500,
        activeBase: 400, // only 400 left
      );
      final intAon = _interactiveOffer(
        id: 'int-aon',
        signedOffer: 500,
        signedWant: 260,
        allowPartial: false, // cannot partial for 200 remainder
      );
      final intMinFill = _interactiveOffer(
        id: 'int-minfill',
        signedOffer: 1000,
        signedWant: 520,
        minFill: 300, // cannot partial for 200 remainder
      );
      final covNext = SeqObOffer(
        raw: const {},
        offerId: 'cov-next',
        baseAsset: _tseq,
        quoteAsset: _usdx,
        tradeDir: 1,
        baseAtoms: BigInt.from(1000),
        wantAtoms: BigInt.from(540),
        minLot: BigInt.one,
        covenant: const {'covenant_txid': 'deadbeef'},
        makerPubkey: _makerPubB,
        verified: true,
      );

      final plan = planMarketWalk(
        offers: [covNext, intMinFill, intAon, intCheap],
        wantBase: BigInt.from(600),
      );
      expect(plan.fills.map((f) => f.offer.offerId).toList(), ['int-cheap', 'cov-next']);
      expect(plan.fills[0].take, BigInt.from(400));
      expect(plan.fills[0].liftTakeBase, BigInt.from(400));
      expect(plan.fills[0].pay, BigInt.from(200));
      expect(plan.fills[1].take, BigInt.from(200));
      expect(plan.fills[1].pay, BigInt.from(108));
      expect(plan.totalRecv, BigInt.from(600));
      expect(plan.hasInteractive, isTrue);
      expect(plan.hasCovenant, isTrue);
    });

    test('plans reversed-market BUY interactive offer with liftTakeBase in pair.base_asset units', () {
      // Maker buys 100 tSEQ with 37 USDX -> taker receives USDX, pays tSEQ.
      final rev = _interactiveOffer(
        id: 'rev-1',
        pairBase: _tseq,
        pairQuote: _usdx,
        offerAsset: _usdx,
        wantAsset: _tseq,
        signedOffer: 37,
        signedWant: 100,
        signedBase: 100,
        activeBase: 100,
      );
      final plan = planMarketWalk(offers: [rev], wantBase: BigInt.from(10));
      expect(plan.fills.length, 1);
      final f = plan.fills.single;
      // ceil(10 * 100 / 37) = 28 tSEQ -> floor(37 * 28 / 100) = 10 USDX.
      expect(f.liftTakeBase, BigInt.from(28));
      expect(f.take, BigInt.from(10));
      expect(f.pay, BigInt.from(28));
    });

    test('skips unverified interactive offers and own offers in planMarketWalk', () {
      final unv = _interactiveOffer(id: 'unv', signedOffer: 100, signedWant: 10, verified: false);
      final mine = _interactiveOffer(id: 'mine', signedOffer: 100, signedWant: 20, maker: _makerPubA);
      final ok = _interactiveOffer(id: 'ok', signedOffer: 100, signedWant: 50, maker: _makerPubB);
      final plan = planMarketWalk(
        offers: [unv, mine, ok],
        wantBase: BigInt.from(50),
        ownMakerPubkey: _makerPubA.toUpperCase(),
      );
      expect(plan.fills.map((f) => f.offer.offerId).toList(), ['ok']);
    });

    test('aggregateLevels tracks interactive and covenant flags across price levels', () {
      final i1 = _interactiveOffer(id: 'i1', signedOffer: 100, signedWant: 200);
      final c1 = SeqObOffer(
        raw: const {},
        offerId: 'c1',
        baseAsset: _tseq,
        quoteAsset: _usdx,
        tradeDir: 1,
        baseAtoms: BigInt.from(50),
        wantAtoms: BigInt.from(100),
        minLot: BigInt.one,
        covenant: const {'covenant_txid': 'deadbeef'},
        makerPubkey: _makerPubB,
        verified: true,
      );
      final levels = aggregateLevels([i1, c1], (o) => o.priceAtomsPerBase);
      expect(levels.length, 1);
      expect(levels.single.sizeAtoms, BigInt.from(150));
      expect(levels.single.hasInteractive, isTrue);
      expect(levels.single.hasCovenant, isTrue);
    });

    test('interactiveSliceForPayBudget matches pro-rata on partial and reversed-market offers', () {
      // Maker buys 100 tSEQ with 37 USDX, 50 tSEQ active remaining.
      final rev = _interactiveOffer(
        id: 'rev-budget',
        pairBase: _tseq,
        pairQuote: _usdx,
        offerAsset: _usdx,
        wantAsset: _tseq,
        signedOffer: 37,
        signedWant: 100,
        signedBase: 100,
        activeBase: 50,
      );
      final s = interactiveSliceForPayBudget(rev, BigInt.from(28));
      expect(s, isNotNull);
      expect(s!.takeBase, BigInt.from(28));
      expect(s.pay, BigInt.from(28));
      expect(s.recv, BigInt.from(10));
      // Budget larger than remaining active size clamps to activeBase (50).
      final capped = interactiveSliceForPayBudget(rev, BigInt.from(500));
      expect(capped!.takeBase, BigInt.from(50));
      expect(capped.pay, BigInt.from(50));
      expect(capped.recv, BigInt.from(18));
    });

    test('quotePayForOffer uses covenant rate_num/rate_den when present', () {
      final cov = SeqObOffer(
        raw: const {},
        offerId: 'cov-rate',
        baseAsset: _tseq,
        quoteAsset: _usdx,
        tradeDir: 1,
        baseAtoms: BigInt.from(1000),
        wantAtoms: BigInt.from(9999), // ignored when rate_num/rate_den present
        minLot: BigInt.one,
        covenant: const {'covenant_txid': 'deadbeef', 'rate_num': '3', 'rate_den': '2'},
        makerPubkey: _makerPubB,
        verified: true,
      );
      expect(quotePayForOffer(cov, BigInt.from(5)), BigInt.from(8)); // ceil(5 * 3 / 2)
    });
  });

  group('Protobuf inner swap wire codec', () {
    test('encodes SwapRequest including uint64 > 2^53 and unblinded_inputs', () {
      final bigAmt = BigInt.parse('10000000000000000'); // > 2^53
      final bytes = encodeSwapRequest({
        'id': 'req-42',
        'amount_p': bigAmt.toString(),
        'asset_p': _usdx,
        'amount_r': '50000',
        'asset_r': _tseq,
        'transaction': 'cHNldP8B',
        'unblinded_inputs': [
          {
            'index': 0,
            'asset': _usdx,
            'amount': 99999,
            'asset_blinder': '00' * 32,
            'amount_blinder': '11' * 32,
          },
        ],
      });
      expect(bytes, isNotEmpty);
      // Field 1 tag = (1<<3)|2 = 0x0a, length 6, 'req-42'.
      expect(bytes.sublist(0, 8), [0x0a, 6, ...utf8.encode('req-42')]);
    });

    test('decodes SwapAccept and SwapFail cleanly and rejects truncated frames', () {
      final accBytes = _encodePbSwapAccept(id: 'acc-1', requestId: 'req-1', transaction: 'cHNldP8BAQ==');
      final acc = decodeSwapAccept(accBytes);
      expect(acc.isFail, isFalse);
      expect(acc.id, 'acc-1');
      expect(acc.requestId, 'req-1');
      expect(acc.transaction, 'cHNldP8BAQ==');

      final failBytes = _encodePbSwapFail(
        id: 'fail-1',
        requestId: 'req-1',
        code: 2,
        message: 'the maker cannot fund this lift right now',
      );
      final fail = decodeSwapAccept(failBytes);
      expect(fail.isFail, isTrue);
      expect(fail.failureCode, 2);
      expect(fail.failureMessage, 'the maker cannot fund this lift right now');

      // Truncated length-delimited field throws FormatException (no RangeError).
      expect(() => decodeSwapAccept(Uint8List.fromList([0x0a, 50, 65, 66])), throwsFormatException);
      // Unsupported wiretype (3 = start group) throws FormatException.
      expect(() => decodeSwapAccept(Uint8List.fromList([(1 << 3) | 3])), throwsFormatException);

      // Proto3 last-wins: a prepended varint field 3 followed by LEN field 3 decodes as SwapAccept.
      final combined = BytesBuilder()
        ..add([0x18, 42]) // field 3 varint = 42
        ..add(_encodePbSwapAccept(id: 'acc-last', requestId: 'req-last', transaction: 'cHNldA=='));
      final lastWins = decodeSwapAccept(combined.toBytes());
      expect(lastWins.isFail, isFalse);
      expect(lastWins.transaction, 'cHNldA==');

      // Negative uint throws ArgumentError instead of silently dropping.
      expect(() => encodeSwapRequest({'id': 'bad', 'amount_p': '-5'}), throwsArgumentError);
    });

    test('encodes SwapComplete with id, accept_id, and transaction', () {
      final bytes = encodeSwapComplete(id: 'c1', acceptId: 'a1', transaction: 'cHNldA==');
      expect(bytes, isNotEmpty);
      expect(bytes.sublist(0, 4), [0x0a, 2, ...utf8.encode('c1')]);
    });
  });

  group('SwapService.liftInteractive — full courier flow & security checks', () {
    late _FakeCourierRelay relay;
    setUp(() async {
      relay = _FakeCourierRelay();
      await relay.start();
    });
    tearDown(() async {
      await relay.close();
    });

    InteractiveLiftDeps makeDeps({
      Future<({String id, String swapRequestJson})> Function({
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
      })? build,
      Future<String> Function({
        required String mnemonic,
        required String esploraUrl,
        required String swapRequestJson,
        required String acceptPset,
      })? signAccept,
      Future<String> Function({
        required String mnemonic,
        required String esploraUrl,
        required String pset,
      })? broadcast,
      Duration cosignTimeout = const Duration(seconds: 2),
      Duration acceptTimeout = const Duration(seconds: 2),
      int nowUnix = 1000,
    }) =>
        InteractiveLiftDeps(
          wsUrl: () => relay.wsUrl,
          ephemeralKey: () async => (privHex: _ephemPriv, pubHex: _ephemPub),
          // Identity E2E seal/open for pure-Dart protocol tests (Rust tests cover AES-GCM crypto).
          seal: ({required String myPrivHex, required String peerPubHex, required Uint8List plaintext}) async {
            expect(myPrivHex, _ephemPriv);
            expect(peerPubHex, _makerPubA);
            return plaintext;
          },
          open: ({required String myPrivHex, required String peerPubHex, required Uint8List sealed}) async {
            expect(myPrivHex, _ephemPriv);
            expect(peerPubHex, _makerPubA);
            return sealed;
          },
          buildSwapRequest: build ??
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
              }) async =>
                  (
                    id: 'req-100',
                    swapRequestJson: jsonEncode({
                      'id': 'req-100',
                      'amount_p': amountP.toString(),
                      'asset_p': assetP,
                      'amount_r': amountR.toString(),
                      'asset_r': assetR,
                      'transaction': 'dGFrZXItcHNldA==',
                      'unblinded_inputs': const [],
                    }),
                  ),
          signAccept: signAccept ??
              ({
                required String mnemonic,
                required String esploraUrl,
                required String swapRequestJson,
                required String acceptPset,
              }) async =>
                  'c2lnbmVkLXBzZXQ=',
          finalizeAndBroadcast: broadcast ??
              ({
                required String mnemonic,
                required String esploraUrl,
                required String pset,
              }) async =>
                  'ab' * 32,
          cosignTimeout: cosignTimeout,
          acceptTimeout: acceptTimeout,
          broadcastRetryDelay: Duration.zero,
          nowUnix: () => nowUnix,
        );

    test('happy path: start_lift -> SwapRequest -> SwapAccept -> verify+sign -> broadcast -> SwapComplete', () async {
      final completeArrived = Completer<Map<String, dynamic>>();
      var sawSwapReq = false;
      relay.onMessage = (ws, m) {
        if (m['start_lift'] != null) {
          ws.add(jsonEncode({
            'lift_accepted': {
              'session_id': 'sess-42',
              'maker_session_pubkey': base64Encode(_hexToBytes(_makerPubA)),
            }
          }));
          return;
        }
        final sm = m['swap_msg'] as Map<String, dynamic>?;
        if (sm != null) {
          if (!sawSwapReq) {
            sawSwapReq = true;
            // Send an unrelated session's swap_msg first (must be ignored), then the real SwapAccept.
            ws.add(jsonEncode({
              'swap_msg': {'session_id': 'other-session', 'ciphertext': base64Encode([1, 2, 3])}
            }));
            ws.add(jsonEncode({
              'swap_msg': {
                'session_id': 'sess-42',
                'ciphertext': base64Encode(_encodePbSwapAccept(
                  id: 'acc-9',
                  requestId: 'req-100',
                  transaction: 'bWFrZXItYWNjZXB0LXBzZXQ=',
                )),
              }
            }));
          } else if (!completeArrived.isCompleted) {
            completeArrived.complete(sm);
          }
        }
      };

      bool? capturedConfidential;
      BigInt? capturedFeeAmt;
      String? capturedAcceptPset;
      final offer = _interactiveOffer(id: 'o-live', signedOffer: 1000, signedWant: 500, maker: _makerPubA);
      final txid = await SwapService.liftInteractive(
        mnemonic: 'test mnemonic',
        offer: offer,
        takeBaseAtoms: BigInt.from(400),
        payAsset: _usdx,
        payAtoms: BigInt.from(200),
        recvAsset: _tseq,
        recvAtoms: BigInt.from(400),
        feeAsset: _usdx,
        feeAmount: BigInt.from(300),
        feeRate: BigInt.from(100000000),
        deps: makeDeps(
          build: ({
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
            capturedConfidential = confidential;
            capturedFeeAmt = feeAmount;
            return (
              id: 'req-100',
              swapRequestJson: jsonEncode({
                'id': 'req-100',
                'amount_p': amountP.toString(),
                'asset_p': assetP,
                'amount_r': amountR.toString(),
                'asset_r': assetR,
                'transaction': 'dGFrZXItcHNldA==',
                'unblinded_inputs': const [],
              }),
            );
          },
          signAccept: ({
            required String mnemonic,
            required String esploraUrl,
            required String swapRequestJson,
            required String acceptPset,
          }) async {
            capturedAcceptPset = acceptPset;
            return 'c2lnbmVkLXBzZXQ=';
          },
        ),
      );

      expect(txid, 'ab' * 32);
      expect(capturedConfidential, isFalse);
      expect(capturedFeeAmt, BigInt.from(300));
      expect(capturedAcceptPset, 'bWFrZXItYWNjZXB0LXBzZXQ=');
      final completeEnv = await completeArrived.future.timeout(const Duration(seconds: 2));
      expect(completeEnv['session_id'], 'sess-42');
      final completeBytes = base64Decode(completeEnv['ciphertext'] as String);
      expect(utf8.decode(completeBytes, allowMalformed: true), contains('c2lnbmVkLXBzZXQ='));
    });

    test('feeAsset == recvAsset forces feeAmount to 0 for seqdexBuildSwapRequest', () async {
      relay.onMessage = (ws, m) {
        if (m['start_lift'] != null) {
          ws.add(jsonEncode({
            'lift_accepted': {'session_id': 'sess-fee'}
          }));
        } else if (m['swap_msg'] != null) {
          ws.add(jsonEncode({
            'swap_msg': {
              'session_id': 'sess-fee',
              'ciphertext': base64Encode(_encodePbSwapAccept(
                id: 'acc-1',
                requestId: 'req-100',
                transaction: 'bWFrZXI=',
              )),
            }
          }));
        }
      };

      BigInt? seenFee;
      final offer = _interactiveOffer(id: 'o-fee', signedOffer: 1000, signedWant: 500, maker: _makerPubA);
      await SwapService.liftInteractive(
        mnemonic: 'm',
        offer: offer,
        takeBaseAtoms: BigInt.from(200),
        payAsset: _usdx,
        payAtoms: BigInt.from(100),
        recvAsset: _tseq,
        recvAtoms: BigInt.from(200),
        feeAsset: _tseq, // same as recvAsset!
        feeAmount: BigInt.from(999),
        feeRate: BigInt.from(100000000),
        deps: makeDeps(
          build: ({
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
            seenFee = feeAmount;
            return (
              id: 'req-100',
              swapRequestJson: jsonEncode({
                'id': 'req-100',
                'amount_p': amountP.toString(),
                'asset_p': assetP,
                'amount_r': amountR.toString(),
                'asset_r': assetR,
                'transaction': 'dGFrZXI=',
                'unblinded_inputs': const [],
              }),
            );
          },
        ),
      );
      expect(seenFee, BigInt.zero);
    });

    test('tampered maker SwapAccept is rejected by seqdexSignAccept; never broadcasts', () async {
      relay.onMessage = (ws, m) {
        if (m['start_lift'] != null) {
          ws.add(jsonEncode({
            'lift_accepted': {'session_id': 'sess-tamper'}
          }));
        } else if (m['swap_msg'] != null) {
          ws.add(jsonEncode({
            'swap_msg': {
              'session_id': 'sess-tamper',
              'ciphertext': base64Encode(_encodePbSwapAccept(
                id: 'acc-bad',
                requestId: 'req-100',
                transaction: 'dGFtcGVyZWQtcHNldA==',
              )),
            }
          }));
        }
      };

      var broadcasted = false;
      final offer = _interactiveOffer(id: 'o-tamper', signedOffer: 1000, signedWant: 500, maker: _makerPubA);
      Object? caught;
      try {
        await SwapService.liftInteractive(
          mnemonic: 'm',
          offer: offer,
          takeBaseAtoms: BigInt.from(1000),
          payAsset: _usdx,
          payAtoms: BigInt.from(500),
          recvAsset: _tseq,
          recvAtoms: BigInt.from(1000),
          feeAsset: _usdx,
          feeAmount: BigInt.from(100),
          feeRate: BigInt.from(100000000),
          deps: makeDeps(
            signAccept: ({
              required String mnemonic,
              required String esploraUrl,
              required String swapRequestJson,
              required String acceptPset,
            }) async {
              throw Exception("refusing the maker's swap: receive output amount 999 != expected 1000");
            },
            broadcast: ({
              required String mnemonic,
              required String esploraUrl,
              required String pset,
            }) async {
              broadcasted = true;
              return 'should-not-happen';
            },
          ),
        );
      } catch (e) {
        caught = e;
      }

      expect(caught, isNotNull);
      expect(broadcasted, isFalse);
      expect(prettyErr(caught), contains('answered with a different swap'));
      expect(prettyErr(caught), contains('signed nothing and nothing moved'));
    });

    test('mismatched request_id in SwapAccept is rejected before signing', () async {
      relay.onMessage = (ws, m) {
        if (m['start_lift'] != null) {
          ws.add(jsonEncode({
            'lift_accepted': {'session_id': 'sess-rid'}
          }));
        } else if (m['swap_msg'] != null) {
          ws.add(jsonEncode({
            'swap_msg': {
              'session_id': 'sess-rid',
              'ciphertext': base64Encode(_encodePbSwapAccept(
                id: 'acc-wrong',
                requestId: 'different-request-id',
                transaction: 'bWFrZXI=',
              )),
            }
          }));
        }
      };

      var signed = false;
      final offer = _interactiveOffer(id: 'o-rid', signedOffer: 1000, signedWant: 500, maker: _makerPubA);
      await expectLater(
        SwapService.liftInteractive(
          mnemonic: 'm',
          offer: offer,
          takeBaseAtoms: BigInt.from(500),
          payAsset: _usdx,
          payAtoms: BigInt.from(250),
          recvAsset: _tseq,
          recvAtoms: BigInt.from(500),
          feeAsset: _usdx,
          feeAmount: BigInt.from(100),
          feeRate: BigInt.from(100000000),
          deps: makeDeps(
            signAccept: ({
              required String mnemonic,
              required String esploraUrl,
              required String swapRequestJson,
              required String acceptPset,
            }) async {
              signed = true;
              return 'bad';
            },
          ),
        ),
        throwsA(predicate((e) => '$e'.contains('request_id'))),
      );
      expect(signed, isFalse);
    });

    test('MITM relay echoing a different maker_session_pubkey aborts before building request', () async {
      relay.onMessage = (ws, m) {
        if (m['start_lift'] != null) {
          ws.add(jsonEncode({
            'lift_accepted': {
              'session_id': 'sess-mitm',
              'maker_session_pubkey': base64Encode(_hexToBytes(_makerPubB)), // mismatch!
            }
          }));
        }
      };

      var built = false;
      final offer = _interactiveOffer(id: 'o-mitm', signedOffer: 1000, signedWant: 500, maker: _makerPubA);
      await expectLater(
        SwapService.liftInteractive(
          mnemonic: 'm',
          offer: offer,
          takeBaseAtoms: BigInt.from(500),
          payAsset: _usdx,
          payAtoms: BigInt.from(250),
          recvAsset: _tseq,
          recvAtoms: BigInt.from(500),
          feeAsset: _usdx,
          feeAmount: BigInt.from(100),
          feeRate: BigInt.from(100000000),
          deps: makeDeps(
            build: ({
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
              built = true;
              throw StateError('should not build');
            },
          ),
        ),
        throwsA(predicate((e) => '$e'.contains('mismatched maker key'))),
      );
      expect(built, isFalse);
    });

    test('maker SwapFail refusal aborts cleanly without signing and formats via prettyErr', () async {
      relay.onMessage = (ws, m) {
        if (m['start_lift'] != null) {
          ws.add(jsonEncode({
            'lift_accepted': {'session_id': 'sess-fail'}
          }));
        } else if (m['swap_msg'] != null) {
          ws.add(jsonEncode({
            'swap_msg': {
              'session_id': 'sess-fail',
              'ciphertext': base64Encode(_encodePbSwapFail(
                id: 'f1',
                requestId: 'req-100',
                code: 1,
                message: 'the maker cannot fund this lift right now',
              )),
            }
          }));
        }
      };

      var signed = false;
      final offer = _interactiveOffer(id: 'o-fail', signedOffer: 1000, signedWant: 500, maker: _makerPubA);
      Object? caught;
      try {
        await SwapService.liftInteractive(
          mnemonic: 'm',
          offer: offer,
          takeBaseAtoms: BigInt.from(500),
          payAsset: _usdx,
          payAtoms: BigInt.from(250),
          recvAsset: _tseq,
          recvAtoms: BigInt.from(500),
          feeAsset: _usdx,
          feeAmount: BigInt.from(100),
          feeRate: BigInt.from(100000000),
          deps: makeDeps(
            signAccept: ({
              required String mnemonic,
              required String esploraUrl,
              required String swapRequestJson,
              required String acceptPset,
            }) async {
              signed = true;
              return 'bad';
            },
          ),
        );
      } catch (e) {
        caught = e;
      }

      expect(signed, isFalse);
      expect(caught, isNotNull);
      expect(prettyErr(caught), contains('The other side declined'));
      expect(prettyErr(caught), contains('signed nothing'));
    });

    test('maker timeout aborts cleanly without signing and formats via prettyErr', () async {
      relay.onMessage = (ws, m) {
        if (m['start_lift'] != null) {
          ws.add(jsonEncode({
            'lift_accepted': {'session_id': 'sess-quiet'}
          }));
        }
        // Maker never answers swap_msg.
      };

      var signed = false;
      final offer = _interactiveOffer(id: 'o-timeout', signedOffer: 1000, signedWant: 500, maker: _makerPubA);
      Object? caught;
      try {
        await SwapService.liftInteractive(
          mnemonic: 'm',
          offer: offer,
          takeBaseAtoms: BigInt.from(500),
          payAsset: _usdx,
          payAtoms: BigInt.from(250),
          recvAsset: _tseq,
          recvAtoms: BigInt.from(500),
          feeAsset: _usdx,
          feeAmount: BigInt.from(100),
          feeRate: BigInt.from(100000000),
          deps: makeDeps(
            cosignTimeout: const Duration(milliseconds: 120),
            signAccept: ({
              required String mnemonic,
              required String esploraUrl,
              required String swapRequestJson,
              required String acceptPset,
            }) async {
              signed = true;
              return 'bad';
            },
          ),
        );
      } catch (e) {
        caught = e;
      }

      expect(signed, isFalse);
      expect(caught, isNotNull);
      expect(prettyErr(caught), contains('did not answer in time'));
      expect(prettyErr(caught), contains('signed nothing'));
    });

    test('pre-flight guards reject unverified, expired, wrong-asset, over-active, and non-interactive offers before WS connect', () async {
      var wsOpened = false;
      final noWsDeps = makeDeps(
        nowUnix: 1000,
      );
      final guardDeps = InteractiveLiftDeps(
        wsUrl: noWsDeps.wsUrl,
        wsConnect: (url, {headers}) async {
          wsOpened = true;
          throw StateError('WS should never open on pre-flight failure');
        },
        ephemeralKey: noWsDeps.ephemeralKey,
        nowUnix: () => 1000,
      );

      Future<void> expectRejected(SeqObOffer o, {BigInt? take, String pay = _usdx, String recv = _tseq, BigInt? payAmt, BigInt? recvAmt}) async {
        await expectLater(
          SwapService.liftInteractive(
            mnemonic: 'm',
            offer: o,
            takeBaseAtoms: take ?? BigInt.from(500),
            payAsset: pay,
            payAtoms: payAmt ?? BigInt.from(250),
            recvAsset: recv,
            recvAtoms: recvAmt ?? BigInt.from(500),
            feeAsset: _usdx,
            feeAmount: BigInt.from(50),
            feeRate: BigInt.from(100000000),
            deps: guardDeps,
          ),
          throwsA(isA<Exception>()),
        );
      }

      // Unverified offer.
      await expectRejected(_interactiveOffer(verified: false));
      // Expired offer.
      await expectRejected(_interactiveOffer(expiresAt: 999));
      // Invalid maker pubkey.
      await expectRejected(_interactiveOffer(maker: 'not-a-pubkey'));
      // Wrong asset pair.
      await expectRejected(_interactiveOffer(), pay: _eurx);
      // Over-taking active amount.
      await expectRejected(_interactiveOffer(signedOffer: 1000, signedWant: 500, activeBase: 300), take: BigInt.from(500));
      // Reviewed price violated (caller expects 600 recv for take=500 which only yields 500).
      await expectRejected(_interactiveOffer(signedOffer: 1000, signedWant: 500), recvAmt: BigInt.from(600));
      // Partial fill of allowPartial: false offer.
      await expectRejected(_interactiveOffer(signedOffer: 1000, signedWant: 500, allowPartial: false), take: BigInt.from(500));
      // Confidential offer with confidential: false.
      await expectRejected(_interactiveOffer(confidential: true));
      // Covenant offer cannot be lifted interactively.
      await expectRejected(SeqObOffer(
        raw: const {},
        offerId: 'cov',
        baseAsset: _tseq,
        quoteAsset: _usdx,
        tradeDir: 1,
        baseAtoms: BigInt.from(1000),
        wantAtoms: BigInt.from(500),
        minLot: BigInt.one,
        covenant: const {'covenant_txid': 'deadbeef'},
        makerPubkey: _makerPubA,
        verified: true,
      ));

      expect(wsOpened, isFalse);
      // Verify Backend.seqob default is untouched.
      expect(Backend.seqob, endsWith('/seqob'));
    });

    test('retries transient broadcast failure after signing, does not retry permanent node refusal', () async {
      relay.onMessage = (ws, m) {
        if (m['start_lift'] != null) {
          // Also verify hex-encoded maker_session_pubkey echo is accepted cleanly.
          ws.add(jsonEncode({
            'lift_accepted': {'session_id': 'sess-retry', 'maker_session_pubkey': _makerPubA}
          }));
        } else if (m['swap_msg'] != null) {
          ws.add(jsonEncode({
            'swap_msg': {
              'session_id': 'sess-retry',
              'ciphertext': base64Encode(_encodePbSwapAccept(
                id: 'acc-r',
                requestId: 'req-100',
                transaction: 'bWFrZXI=',
              )),
            }
          }));
        }
      };

      final offer = _interactiveOffer(id: 'o-retry', signedOffer: 1000, signedWant: 500, maker: _makerPubA);
      var attempts = 0;
      final txid = await SwapService.liftInteractive(
        mnemonic: 'm',
        offer: offer,
        takeBaseAtoms: BigInt.from(200),
        payAsset: _usdx,
        payAtoms: BigInt.from(100),
        recvAsset: _tseq,
        recvAtoms: BigInt.from(200),
        feeAsset: _usdx,
        feeAmount: BigInt.from(50),
        feeRate: BigInt.from(100000000),
        deps: makeDeps(
          broadcast: ({
            required String mnemonic,
            required String esploraUrl,
            required String pset,
          }) async {
            attempts++;
            if (attempts < 3) throw Exception('esplora temporary 503');
            return 'cd' * 32;
          },
        ),
      );
      expect(attempts, 3);
      expect(txid, 'cd' * 32);

      // Permanent node refusal stops immediately without retrying.
      var permAttempts = 0;
      await expectLater(
        SwapService.liftInteractive(
          mnemonic: 'm',
          offer: offer,
          takeBaseAtoms: BigInt.from(200),
          payAsset: _usdx,
          payAtoms: BigInt.from(100),
          recvAsset: _tseq,
          recvAtoms: BigInt.from(200),
          feeAsset: _usdx,
          feeAmount: BigInt.from(50),
          feeRate: BigInt.from(100000000),
          deps: makeDeps(
            broadcast: ({
              required String mnemonic,
              required String esploraUrl,
              required String pset,
            }) async {
              permAttempts++;
              throw Exception('bad-txns-inputs-missingorspent');
            },
          ),
        ),
        throwsA(predicate((e) => '$e'.contains('bad-txns-inputs-missingorspent'))),
      );
      expect(permAttempts, 1);
    });
  });
}
