// Pre-Ark wallet upgrade & Lightning-to-Ark migration invariants (#143):
// - LeafService.refresh() recovers operator asset/lightning info after an unreachable startup.
// - movingOf / movingFor stop double-counting the moment a claimed leaf is held (live/pending,
//   not only receiving), while spent/exited coins from earlier chunks never hide a new move.
// - Asset channel moves verify /node/pay-status before giving up on HTTP/proxy errors, handle
//   paid:false, hold movingFrom across all channels of the asset, preserve daily-limit backoff
//   if receives refresh fails, and close emptied channels as soon as a move finishes.
// - BTC channel moves keep the balance whole (no dip, no double-count via btcPart), survive
//   timeouts/restarts without double-paying, and never close on a stale pre-move channel read.
import 'dart:async';
import 'dart:convert';

import 'package:ambra/src/data/ark_btc_service.dart';
import 'package:ambra/src/data/dev_mode.dart';
import 'package:ambra/src/data/leaf_service.dart';
import 'package:ambra/src/data/lightning_to_ark.dart';
import 'package:ambra/src/data/lsp_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const mnemonic = 'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about';
  final usdx = '2a515539da5e6a60caa7766ecd65bac0c10d15717ddd2088844ba58f4d04b9de';

  Map<String, dynamic> operatorInfo({bool reachable = true}) => reachable
      ? {
          'operator': 'b6' * 32,
          'server_info': {
            'assets': [
              {
                'asset': usdx,
                'min_leaf': '1000000',
                'lightning': {'state': 'up', 'receives': true},
              },
            ],
          },
        }
      : {
          'operator': 'b6' * 32,
          'server_info': {'unreachable': 'connection timed out'},
        };

  Map<String, dynamic> assetChannel({
    String scid = '2x1x0',
    String state = 'CHANNELD_NORMAL',
    Object? owner = 'channeld',
    int spendable = 5000000000,
    int balance = 5050000000,
  }) =>
      {
        'node_key': 'own-$usdx',
        'chain': 'seq',
        'leg': usdx,
        'asset': usdx,
        'state': state,
        'owner': owner,
        'short_channel_id': scid,
        'spendable_units': '$spendable',
        'balance_units': '$balance',
      };

  Map<String, dynamic> btcChannel({
    String scid = '1x1x0',
    String state = 'CHANNELD_NORMAL',
    Object? owner = 'channeld',
    int spendable = 100000,
    int balance = 101000,
  }) =>
      {
        'node_key': 'own-BTC',
        'chain': 'btc',
        'leg': 'btc',
        'asset_label': 'BTC',
        'state': state,
        'owner': owner,
        'short_channel_id': scid,
        'spendable_units': '$spendable',
        'balance_units': '$balance',
      };

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    LeafService.debugLibrary = null;
    LeafService.instance.open = false;
    await LeafService.instance.stop();
    LeafService.instance.info = null;
    LeafService.instance.coins = const [];
    ArkBtcService.instance.open = false;
    ArkBtcService.instance.stop();
    await DevMode.instance.loadFor(mnemonic);
  });

  tearDown(() async {
    LeafService.debugLibrary = null;
    LeafService.instance.open = false;
    await LeafService.instance.stop();
    LeafService.instance.info = null;
    LeafService.instance.coins = const [];
    ArkBtcService.instance.open = false;
    ArkBtcService.instance.stop();
  });

  group('LeafService info recovery after unreachable startup', () {
    test('infoHasAssets rejects unreachable server_info and refresh re-reads info once operator answers', () async {
      expect(infoHasAssets(null), isFalse);
      expect(infoHasAssets(operatorInfo(reachable: false)), isFalse);
      expect(infoHasAssets(operatorInfo(reachable: true)), isTrue);

      var infoCalls = 0;
      var reachable = false;
      LeafService.instance.open = true;
      LeafService.debugLibrary = (cmd, _) async {
        switch (cmd) {
          case 'balance':
            return jsonEncode({'result': {'held': {}, 'sequentia_onchain': {usdx: '5000000'}}});
          case 'coins':
          case 'participations':
          case 'channels':
          case 'plans':
            return jsonEncode({'result': []});
          case 'schedule':
            return jsonEncode({'result': {'now': 1000}});
          case 'info':
            infoCalls++;
            return jsonEncode({'result': operatorInfo(reachable: reachable)});
          default:
            return jsonEncode({'result': {}});
        }
      };

      // First refresh while operator is unreachable: info is non-null but carries no assets.
      await LeafService.instance.refresh();
      expect(infoCalls, 1);
      expect(minLeaves(LeafService.instance.info), isEmpty);
      expect(lightningLegs(LeafService.instance.info), isEmpty);

      // Operator comes back: refresh must re-read info instead of staying stuck on unreachable.
      reachable = true;
      await LeafService.instance.refresh();
      expect(infoCalls, 2);
      expect(minLeaves(LeafService.instance.info)[usdx], BigInt.from(1000000));
      expect(lightningLegs(LeafService.instance.info), [usdx]);

      // Once assets are loaded, subsequent refreshes do not re-fetch info unnecessarily.
      await LeafService.instance.refresh();
      expect(infoCalls, 2);
    });
  });

  group('movingOf, channelLockedIn, and btcChannelPart pure rules', () {
    test('movingOf stops counting as soon as leaf is live or pending, but ignores spent/exited coins', () {
      final receives = {
        'h1': {'asset': usdx, 'state': 'issuing', 'amount': '90000000000', 'value': '89999999999'},
      };
      // Still no coin: moving.
      expect(movingOf(receives, const [], {'h1'}), {usdx: BigInt.from(90000000000)});
      // Receiving or live or pending: leaf already counts in balance -> stop counting as moving.
      for (final state in ['receiving', 'live', 'pending', 'held', 'offered', 'given']) {
        expect(
          movingOf(receives, [{'state': state, 'asset': usdx, 'value': '89999999999'}], {'h1'}),
          isEmpty,
          reason: 'state=$state should stop double-counting',
        );
      }
      // Spent/exited leaf of identical amount from a previous day must NOT hide today's move.
      for (final state in ['spent', 'exited', 'lost', 'handed', 'void', 'expired']) {
        expect(
          movingOf(receives, [{'state': state, 'asset': usdx, 'value': '89999999999'}], {'h1'}),
          {usdx: BigInt.from(90000000000)},
          reason: 'gone state=$state must not hide new move',
        );
      }
      // Pre-existing live leaf of identical (asset, value) captured in baseline must NOT hide a Day-2 move.
      final day1Coin = {'leaf_id': 'leaf-day1', 'state': 'live', 'asset': usdx, 'value': '89999999999'};
      final base = {'h1': coinBaseline([day1Coin], usdx, '89999999999')};
      expect(movingOf(receives, [day1Coin], {'h1'}, baseline: base), {usdx: BigInt.from(90000000000)});
      // Only a NEW coin (different leaf_id) stops Day-2's move from counting.
      final day2Coin = {'leaf_id': 'leaf-day2', 'state': 'live', 'asset': usdx, 'value': '89999999999'};
      expect(movingOf(receives, [day1Coin, day2Coin], {'h1'}, baseline: base), isEmpty);
    });

    test('channelLockedIn rejects channels with null or empty owner', () {
      expect(channelLockedIn({'state': 'CHANNELD_NORMAL'}), isTrue);
      expect(channelLockedIn({'state': 'CHANNELD_NORMAL', 'owner': 'channeld'}), isTrue);
      expect(channelLockedIn({'state': 'CHANNELD_NORMAL', 'owner': null}), isFalse);
      expect(channelLockedIn({'state': 'CHANNELD_NORMAL', 'owner': ''}), isFalse);
      expect(channelLockedIn({'state': 'CHANNELD_AWAITING_LOCKIN', 'owner': 'channeld'}), isFalse);
    });

    test('btcChannelPart prevents dips while in flight and double-counts once landed', () {
      final from = BigInt.from(101000);
      final move = BigInt.from(98990);
      // In flight, not yet in ark: holds total at `from` whether channel read is stale or updated.
      expect(btcChannelPart(BigInt.from(101000), moving: move, from: from, landed: false), BigInt.from(101000));
      expect(btcChannelPart(BigInt.from(1500), moving: move, from: from, landed: false), BigInt.from(101000));
      // Landed in ark: stale pre-move channel read is clamped to what stayed (from - move); fresh read stands.
      expect(btcChannelPart(BigInt.from(101000), moving: move, from: from, landed: true), BigInt.from(2010));
      expect(btcChannelPart(BigInt.from(1500), moving: move, from: from, landed: true), BigInt.from(1500));
      // No move: raw read.
      expect(btcChannelPart(BigInt.from(77)), BigInt.from(77));
    });
  });

  group('LightningToArk asset channel migration', () {
    test('HTTP/proxy error during payInvoice keeps move active when pay-status is pending (no double-pay)', () async {
      var now = DateTime.fromMillisecondsSinceEpoch(1800000000000);
      final receives = <String, dynamic>{};
      var payCalls = 0;

      LeafService.instance.open = true;
      LeafService.instance.info = operatorInfo(reachable: true);
      LeafService.instance.coins = const [];
      LeafService.debugLibrary = (cmd, argsJson) async {
        final args = jsonDecode(argsJson) as Map;
        if (cmd == 'lightning_receives') return jsonEncode({'result': receives});
        if (cmd == 'lightning_receive_quote') return jsonEncode({'result': {'value': args['amount']}});
        if (cmd == 'lightning_receive') {
          final h = 'ha${args['amount']}';
          final v = (BigInt.parse('${args['amount']}') - BigInt.one).toString();
          receives[h] = {
            'asset': args['asset'],
            'state': 'waiting',
            'amount': args['amount'],
            'value': v,
            'expires_at': now.millisecondsSinceEpoch ~/ 1000 + 600,
          };
          return jsonEncode({'result': {'payment_hash': h, 'invoice': 'lnsq$h', 'value': v, 'fee': '1'}});
        }
        return jsonEncode({'result': {}});
      };

      final moves = LightningToArk.instance;
      moves.debugNow = () => now;
      moves.debugMnemonic = () async => mnemonic;
      moves.debugOwnNode = (_, kind) => 'own-$kind';
      moves.debugAllowance = (_) async => null;
      moves.debugStatus = (_) async => [assetChannel()];
      moves.debugPay = (_, _) async {
        payCalls++;
        throw Exception('LSP /node/pay -> HTTP 504: Gateway Timeout');
      };
      moves.debugPayStatus = (_, _) async => {'state': 'pending'};

      await moves.tickAssets();
      expect(payCalls, 1);
      final expectedMove = LightningToArk.amountToMove(BigInt.from(5000000000), min: BigInt.from(1000000))!;
      expect(moves.movingFor(usdx), expectedMove);

      // Even past retry window, the pending receive stays under way and is NOT paid twice.
      now = now.add(const Duration(minutes: 3));
      await moves.tickAssets();
      expect(payCalls, 1);
      expect(moves.movingFor(usdx), expectedMove);

      // The moment the claimed leaf appears as `live` in LeafService.coins, live movingFor drops
      // to null immediately (before the next tickAssets).
      LeafService.instance.coins = [
        {'state': 'live', 'asset': usdx, 'value': (expectedMove - BigInt.one).toString()},
      ];
      expect(moves.movingFor(usdx), isNull);
    });

    test('paid:false with pay-status failed unmarks receive and clears moving', () async {
      var now = DateTime.fromMillisecondsSinceEpoch(1800000000000);
      final receives = <String, dynamic>{};

      LeafService.instance.open = true;
      LeafService.instance.info = operatorInfo(reachable: true);
      LeafService.instance.coins = const [];
      LeafService.debugLibrary = (cmd, argsJson) async {
        final args = jsonDecode(argsJson) as Map;
        if (cmd == 'lightning_receives') return jsonEncode({'result': receives});
        if (cmd == 'lightning_receive_quote') return jsonEncode({'result': {'value': args['amount']}});
        if (cmd == 'lightning_receive') {
          final h = 'hf${args['amount']}';
          receives[h] = {
            'asset': args['asset'],
            'state': 'waiting',
            'amount': args['amount'],
            'value': '${args['amount']}',
            'expires_at': now.millisecondsSinceEpoch ~/ 1000 + 600,
          };
          return jsonEncode({'result': {'payment_hash': h, 'invoice': 'lnsq$h', 'value': '${args['amount']}', 'fee': '0'}});
        }
        return jsonEncode({'result': {}});
      };

      final moves = LightningToArk.instance;
      moves.debugNow = () => now;
      moves.debugMnemonic = () async => mnemonic;
      moves.debugOwnNode = (_, kind) => 'own-$kind';
      moves.debugAllowance = (_) async => null;
      moves.debugStatus = (_) async => [assetChannel()];
      moves.debugPay = (_, _) async => NodePayResult.fromJson(const {'paid': false});
      moves.debugPayStatus = (_, _) async => {'state': 'failed'};

      await moves.tickAssets();
      expect(moves.movingFor(usdx), isNull);
      expect(moves.movingAssets, isEmpty);
      final p = await SharedPreferences.getInstance();
      expect(p.getStringList('ambra.lnToArk.paid.${DevMode.instance.tag}'), isEmpty);
      expect(p.getStringList('ambra.lnToArk.givenUp.${DevMode.instance.tag}'), isNotEmpty);
    });

    test('movingFrom spans all asset channels (including awaiting-lockin) and emptied channel closes immediately when leaf lands', () async {
      var now = DateTime.fromMillisecondsSinceEpoch(1800000000000);
      final receives = <String, dynamic>{};
      final closed = <String>[];
      var channels = [
        assetChannel(scid: '2x1x0', spendable: 5000000000, balance: 5050000000),
        assetChannel(scid: '3x1x0', state: 'CHANNELD_AWAITING_LOCKIN', spendable: 0, balance: 500000000),
      ];

      LeafService.instance.open = true;
      LeafService.instance.info = operatorInfo(reachable: true);
      LeafService.instance.coins = const [];
      LeafService.debugLibrary = (cmd, argsJson) async {
        final args = jsonDecode(argsJson) as Map;
        if (cmd == 'lightning_receives') return jsonEncode({'result': receives});
        if (cmd == 'lightning_receive_quote') return jsonEncode({'result': {'value': args['amount']}});
        if (cmd == 'lightning_receive') {
          final h = 'hm${args['amount']}';
          final v = (BigInt.parse('${args['amount']}') - BigInt.one).toString();
          receives[h] = {
            'asset': args['asset'],
            'state': 'issuing',
            'amount': args['amount'],
            'value': v,
            'expires_at': now.millisecondsSinceEpoch ~/ 1000 + 600,
          };
          return jsonEncode({'result': {'payment_hash': h, 'invoice': 'lnsq$h', 'value': v, 'fee': '1'}});
        }
        return jsonEncode({'result': {}});
      };

      final moves = LightningToArk.instance;
      moves.debugNow = () => now;
      moves.debugMnemonic = () async => mnemonic;
      moves.debugOwnNode = (_, kind) => 'own-$kind';
      moves.debugAllowance = (_) async => null;
      moves.debugStatus = (_) async => channels;
      moves.debugPay = (_, _) async => NodePayResult.fromJson(const {'paid': true});
      moves.debugCloseFee = (_) async => BigInt.from(1000);
      moves.debugClose = (_, _, c) async {
        closed.add('${c['short_channel_id']}');
        return CloseResult.fromJson({'closing_txid': 'cc' * 32, 'type': 'mutual', 'destination': 'tb1qown'});
      };

      await moves.tickAssets();
      final moved = LightningToArk.amountToMove(BigInt.from(5000000000), min: BigInt.from(1000000))!;
      expect(moves.movingFor(usdx), moved);
      // Both channels (5,050,000,000 + 500,000,000) are included in movingFrom, never clamped to 5,050,000,000.
      expect(moves.channelPart(usdx, BigInt.from(5550000000)), BigInt.from(5550000000));
      expect(closed, isEmpty);

      // Leaf lands 10 seconds later (well inside the 2-minute throttle) and receive completes:
      // tickAssets closes the emptied locked-in channel immediately.
      now = now.add(const Duration(seconds: 10));
      receives.clear();
      LeafService.instance.coins = [
        {'state': 'live', 'asset': usdx, 'value': (moved - BigInt.one).toString()},
      ];
      channels = [
        assetChannel(scid: '2x1x0', spendable: 0, balance: 50000010),
        assetChannel(scid: '3x1x0', state: 'CHANNELD_AWAITING_LOCKIN', spendable: 0, balance: 500000000),
      ];
      await moves.tickAssets();
      expect(moves.movingFor(usdx), isNull);
      expect(closed, ['2x1x0']);
    });

    test('daily-limit refusal preserves 6-hour backoff even when receives refresh fails', () async {
      var now = DateTime.fromMillisecondsSinceEpoch(1800000000000);
      final receives = <String, dynamic>{};
      var refuseReceives = false;
      var payCalls = 0;

      LeafService.instance.open = true;
      LeafService.instance.info = operatorInfo(reachable: true);
      LeafService.instance.coins = const [];
      LeafService.debugLibrary = (cmd, argsJson) async {
        final args = jsonDecode(argsJson) as Map;
        if (cmd == 'lightning_receives') {
          if (refuseReceives) throw StateError('read unavailable');
          return jsonEncode({'result': receives});
        }
        if (cmd == 'lightning_receive_quote') return jsonEncode({'result': {'value': args['amount']}});
        if (cmd == 'lightning_receive') {
          final h = 'hl${args['amount']}-$payCalls';
          receives[h] = {
            'asset': args['asset'],
            'state': 'waiting',
            'amount': args['amount'],
            'value': '${args['amount']}',
            'expires_at': now.millisecondsSinceEpoch ~/ 1000 + 600,
          };
          return jsonEncode({'result': {'payment_hash': h, 'invoice': 'lnsq$h', 'value': '${args['amount']}', 'fee': '0'}});
        }
        return jsonEncode({'result': {}});
      };

      final moves = LightningToArk.instance;
      moves.debugNow = () => now;
      moves.debugMnemonic = () async => mnemonic;
      moves.debugOwnNode = (_, kind) => 'own-$kind';
      moves.debugAllowance = (_) async => null;
      moves.debugStatus = (_) async => [assetChannel()];
      moves.debugPay = (_, _) async {
        payCalls++;
        refuseReceives = true;
        throw Exception('Your device declined this payment: over the daily limit');
      };

      await moves.tickAssets();
      expect(payCalls, 1);
      expect(moves.movingAssets, isEmpty);

      // 16 minutes later (> retry, < limitWait): must NOT retry yet.
      refuseReceives = false;
      now = now.add(const Duration(minutes: 16));
      await moves.tickAssets();
      expect(payCalls, 1);

      // After 6 hours (limitWait): retries.
      now = now.add(const Duration(hours: 6));
      await moves.tickAssets();
      expect(payCalls, 2);
    });

    test('Day-2 capped move stays moving despite Day-1 live coin of identical value until a new leaf lands', () async {
      var now = DateTime.fromMillisecondsSinceEpoch(1800000000000);
      final receives = <String, dynamic>{};
      final capped = BigInt.from(90000000000); // 90% of 1000 USDX daily allowance
      final leafVal = (capped - BigInt.one).toString();
      final day1Coin = {'leaf_id': 'leaf-day1', 'state': 'live', 'asset': usdx, 'value': leafVal};

      LeafService.instance.open = true;
      LeafService.instance.info = operatorInfo(reachable: true);
      LeafService.instance.coins = [day1Coin];
      LeafService.debugLibrary = (cmd, argsJson) async {
        final args = jsonDecode(argsJson) as Map;
        if (cmd == 'lightning_receives') return jsonEncode({'result': receives});
        if (cmd == 'lightning_receive_quote') return jsonEncode({'result': {'value': args['amount']}});
        if (cmd == 'lightning_receive') {
          final h = 'hd2-${args['amount']}';
          receives[h] = {
            'asset': args['asset'],
            'state': 'issuing',
            'amount': args['amount'],
            'value': leafVal,
            'expires_at': now.millisecondsSinceEpoch ~/ 1000 + 600,
          };
          return jsonEncode({'result': {'payment_hash': h, 'invoice': 'lnsq$h', 'value': leafVal, 'fee': '1'}});
        }
        return jsonEncode({'result': {}});
      };

      final moves = LightningToArk.instance;
      moves.debugNow = () => now;
      moves.debugMnemonic = () async => mnemonic;
      moves.debugOwnNode = (_, kind) => 'own-$kind';
      moves.debugAllowance = (_) async => BigInt.from(100000000000);
      moves.debugStatus = (_) async => [assetChannel(spendable: 108000000000, balance: 108000000000)];
      moves.debugPay = (_, _) async => NodePayResult.fromJson(const {'paid': true});

      await moves.tickAssets();
      // Day-1's live leaf of identical value must NOT drop Day-2's active move.
      expect(moves.movingFor(usdx), capped);
      expect(moves.channelPart(usdx, BigInt.from(18000000000)), BigInt.from(108000000000));

      // Even after Day-1's coin is spent, Day-2 stays moving until Day-2's own leaf lands.
      LeafService.instance.coins = [
        {'leaf_id': 'leaf-day1', 'state': 'spent', 'asset': usdx, 'value': leafVal},
      ];
      expect(moves.movingFor(usdx), capped);

      // Once Day-2's new leaf arrives, moving clears immediately.
      LeafService.instance.coins = [
        day1Coin,
        {'leaf_id': 'leaf-day2', 'state': 'live', 'asset': usdx, 'value': leafVal},
      ];
      expect(moves.movingFor(usdx), isNull);
    });

    test('unreadable pay-status keeps asset move active and blocks premature close; explicit none/failed cleans up', () async {
      for (final scenario in ['unreadable', 'unknown', 'none', 'failed']) {
        SharedPreferences.setMockInitialValues({});
        LeafService.instance.open = false;
        await LeafService.instance.stop();
        await DevMode.instance.loadFor(mnemonic);

        var now = DateTime.fromMillisecondsSinceEpoch(1800000000000);
        final receives = <String, dynamic>{};
        var closes = 0;

        LeafService.instance.open = true;
        LeafService.instance.info = operatorInfo(reachable: true);
        LeafService.instance.coins = const [];
        LeafService.debugLibrary = (cmd, argsJson) async {
          final args = jsonDecode(argsJson) as Map;
          if (cmd == 'lightning_receives') return jsonEncode({'result': receives});
          if (cmd == 'lightning_receive_quote') return jsonEncode({'result': {'value': args['amount']}});
          if (cmd == 'lightning_receive') {
            final h = 'hs-$scenario';
            receives[h] = {
              'asset': args['asset'],
              'state': 'waiting',
              'amount': args['amount'],
              'value': '${args['amount']}',
              'expires_at': now.millisecondsSinceEpoch ~/ 1000 + 3600,
            };
            return jsonEncode({'result': {'payment_hash': h, 'invoice': 'lnsq$h', 'value': '${args['amount']}', 'fee': '0'}});
          }
          return jsonEncode({'result': {}});
        };

        final moves = LightningToArk.instance;
        moves.debugNow = () => now;
        moves.debugMnemonic = () async => mnemonic;
        moves.debugOwnNode = (_, kind) => 'own-$kind';
        moves.debugAllowance = (_) async => null;
        moves.debugStatus = (_) async => [assetChannel()];
        moves.debugPay = (_, _) async => throw Exception('LSP /node/pay -> HTTP 502: Bad Gateway');
        moves.debugPayStatus = (_, _) async {
          if (scenario == 'unreadable') throw Exception('HTTP 504');
          return {'state': scenario};
        };
        moves.debugCloseFee = (_) async => BigInt.from(100);
        moves.debugClose = (_, _, _) async {
          closes++;
          return CloseResult.fromJson({'closing_txid': 'ee' * 32, 'type': 'mutual'});
        };

        await moves.tickAssets();
        final shouldKeep = scenario == 'unreadable' || scenario == 'unknown';
        final p = await SharedPreferences.getInstance();
        if (shouldKeep) {
          expect(moves.movingFor(usdx), isNotNull, reason: scenario);
          expect(p.getStringList('ambra.lnToArk.givenUp.${DevMode.instance.tag}'), isNull, reason: scenario);
          // Channel close must NOT proceed while the move is kept active.
          await moves.closeEmptiedForTest(
            mnemonic,
            usdx,
            [assetChannel(spendable: 0, balance: 50000010)],
            min: BigInt.from(1000000),
          );
          expect(closes, 0, reason: scenario);
        } else {
          expect(moves.movingFor(usdx), isNull, reason: scenario);
          expect(moves.movingAssets, isEmpty, reason: scenario);
          expect(p.getStringList('ambra.lnToArk.givenUp.${DevMode.instance.tag}'), contains('hs-$scenario'),
              reason: scenario);
        }
      }
    });
  });

  group('LightningToArk BTC channel migration', () {
    test('interrupted BTC move is followed across restarts without paying twice and closes only on fresh read', () async {
      var now = DateTime.fromMillisecondsSinceEpoch(1800000000000);
      var payCalls = 0;
      var arkState = 'waiting';
      var payState = 'pending';
      var statusReads = 0;
      final closed = <String>[];

      ArkBtcService.instance.open = true;
      ArkBtcService.instance.balance = {'min_board': '20000', 'max_board': '10000000', 'spendable': '0'};

      void wire(LightningToArk m, {required bool forbidPay}) {
        m.debugNow = () => now;
        m.debugSleep = (_) async {};
        m.debugMnemonic = () async => mnemonic;
        m.debugOwnNode = (_, kind) => 'own-$kind';
        m.debugAllowance = (_) async => null;
        m.debugArkInvoice = (sats) async => (
              invoice: 'lntb$sats',
              paymentHash: 'hb$sats',
              expiresAt: now.millisecondsSinceEpoch ~/ 1000 + 600,
            );
        m.debugArkReceiveStatus = (_) async => {'state': arkState};
        m.debugArkRefresh = () async {};
        m.debugPayStatus = (_, _) async => {'state': payState};
        m.debugCloseFee = (_) async => BigInt.from(400);
        m.debugClose = (_, _, c) async {
          closed.add('${c['short_channel_id']}');
          return CloseResult.fromJson({'closing_txid': 'bb' * 32, 'type': 'mutual', 'destination': 'tb1qbtc'});
        };
        m.debugStatus = (_) async {
          statusReads++;
          // First 2 reads after landing are stale (still show 101000); 3rd reflects the emptied channel.
          if (arkState == 'paid' && statusReads >= 4) {
            return [btcChannel(spendable: 0, balance: 2010)];
          }
          return [btcChannel(spendable: 100000, balance: 101000)];
        };
        m.debugPay = (_, _) async {
          payCalls++;
          if (forbidPay) throw StateError('must not pay a second time');
          throw TimeoutException('request timed out while held');
        };
      }

      final moves = LightningToArk.instance;
      wire(moves, forbidPay: false);

      // First tick: payInvoice times out while pending -> persists BTC move and keeps moving active.
      await moves.tick();
      expect(payCalls, 1);
      expect(moves.moving, BigInt.from(98990));
      // btcPart holds figure at 101,000 while in flight; switches to 2,010 once arkClaimable covers it.
      expect(moves.btcPart(BigInt.from(1500)), BigInt.from(101000));
      expect(moves.btcPart(BigInt.from(101000), arkClaimable: BigInt.from(98990)), BigInt.from(2010));

      // Simulate restart (wallet reload -> fresh LightningToArk instance with same persisted prefs).
      await LeafService.instance.stop();
      final moves2 = LightningToArk.instance;
      wire(moves2, forbidPay: true);

      // Still pending after restart: follows without paying again.
      await moves2.tick();
      expect(payCalls, 1);
      expect(moves2.moving, BigInt.from(98990));
      expect(closed, isEmpty);

      // Ark claims the payment: completes, waits for fresh channel read, and closes emptied channel.
      arkState = 'paid';
      await moves2.tick();
      expect(payCalls, 1);
      expect(moves2.moving, isNull);
      expect(closed, ['1x1x0']);
      // Stale channel read after landing still clamps to 2,010; fresh read clears the hold.
      expect(moves2.btcPart(BigInt.from(101000)), BigInt.from(2010));
      expect(moves2.btcPart(BigInt.from(1500)), BigInt.from(1500));
    });

    test('emptied BTC channel is never closed on a stale pre-move reading', () async {
      final now = DateTime.fromMillisecondsSinceEpoch(1800000000000);
      final closed = <String>[];
      ArkBtcService.instance.open = true;
      ArkBtcService.instance.balance = {'min_board': '20000', 'max_board': '10000000', 'spendable': '0'};

      final moves = LightningToArk.instance;
      moves.debugNow = () => now;
      moves.debugSleep = (_) async {};
      moves.debugMnemonic = () async => mnemonic;
      moves.debugOwnNode = (_, kind) => 'own-$kind';
      moves.debugAllowance = (_) async => null;
      moves.debugArkInvoice = (sats) async => (invoice: 'lntb$sats', paymentHash: 'hs$sats', expiresAt: null);
      moves.debugArkRefresh = () async {};
      // Channel status never catches up (always returns the pre-move balance of 101,000).
      moves.debugStatus = (_) async => [btcChannel(spendable: 100000, balance: 101000)];
      moves.debugPay = (_, _) async => NodePayResult.fromJson(const {'paid': true});
      moves.debugCloseFee = (_) async => BigInt.from(400);
      moves.debugClose = (_, _, c) async {
        closed.add('${c['short_channel_id']}');
        return CloseResult.fromJson({'closing_txid': 'dd' * 32, 'type': 'mutual'});
      };

      await moves.tick();
      expect(closed, isEmpty);
      // Even a direct closeEmptied call with a stale balance (spendable 0, balance still 101,000) is refused.
      await moves.closeEmptiedForTest(
        mnemonic,
        'BTC',
        [btcChannel(spendable: 0, balance: 101000)],
        min: BigInt.from(LightningToArk.minMove),
      );
      expect(closed, isEmpty);
    });

    test('unrelated claimable Ark BTC does not prematurely mark move landed, and unreadable status holds until invoice expiry', () async {
      var now = DateTime.fromMillisecondsSinceEpoch(1800000000000);
      final expiresAtSec = now.millisecondsSinceEpoch ~/ 1000 + 3600; // 1 hour expiry (> 10 min landedHold)
      var payCalls = 0;

      // Wallet already has an unrelated 200,000-sat claimable Ark receive before the channel move starts.
      ArkBtcService.instance.open = true;
      ArkBtcService.instance.balance = {
        'min_board': '20000',
        'max_board': '10000000',
        'spendable': '0',
        'claimable_lightning_receive': '200000',
      };

      final moves = LightningToArk.instance;
      moves.debugNow = () => now;
      moves.debugSleep = (_) async {};
      moves.debugMnemonic = () async => mnemonic;
      moves.debugOwnNode = (_, kind) => 'own-$kind';
      moves.debugAllowance = (_) async => null;
      moves.debugArkInvoice = (sats) async => (invoice: 'lntb$sats', paymentHash: 'hu$sats', expiresAt: expiresAtSec);
      moves.debugArkReceiveStatus = (_) async => {'state': 'waiting'};
      moves.debugArkRefresh = () async {};
      moves.debugPayStatus = (_, _) async => throw Exception('HTTP 504: Gateway Timeout');
      moves.debugStatus = (_) async => [btcChannel(spendable: 100000, balance: 101000)];
      moves.debugPay = (_, _) async {
        payCalls++;
        throw Exception('LSP /node/pay -> HTTP 502: Bad Gateway');
      };

      await moves.tick();
      expect(payCalls, 1);
      expect(moves.moving, BigInt.from(98990));

      // The pre-existing 200,000-sat unrelated claimable balance must NOT mark the 98,990-sat move landed.
      expect(moves.btcPart(BigInt.from(101000), arkClaimable: BigInt.from(200000)), BigInt.from(101000));
      expect(moves.btcPart(BigInt.from(1500), arkClaimable: BigInt.from(200000)), BigInt.from(101000));

      // 20 minutes later (> 10 min landedHold, but still BEFORE invoice expiry): unreadable status MUST keep holding.
      now = now.add(const Duration(minutes: 20));
      await moves.tick();
      expect(payCalls, 1);
      expect(moves.moving, BigInt.from(98990));

      // Once both the unrelated 200,000 AND the 98,990 move are claimable, btcPart marks it landed.
      expect(moves.btcPart(BigInt.from(101000), arkClaimable: BigInt.from(298990)), BigInt.from(2010));

      // After invoice expiry + 60s grace, unreadable status finally releases the pending record.
      now = DateTime.fromMillisecondsSinceEpoch((expiresAtSec + 120) * 1000);
      await moves.tick();
      expect(payCalls, 1);
      expect(moves.moving, isNull);
    });
  });
}
