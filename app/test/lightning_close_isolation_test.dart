import 'dart:async';
import 'dart:convert';
import 'package:ambra/src/data/dev_mode.dart';
import 'package:ambra/src/data/leaf_service.dart';
import 'package:ambra/src/data/lightning_to_ark.dart';
import 'package:ambra/src/data/lsp_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const mnemonic = 'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about';
  Map channel(String kind) => {
    'state': 'CHANNELD_NORMAL',
    'short_channel_id': '1x1x0',
    'node_key': 'own-$kind',
    'chain': kind == 'BTC' ? 'btc' : 'seq',
    'asset': kind == 'BTC' ? null : kind,
    'balance_units': '2000',
    'spendable_units': '0',
  };
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    LeafService.instance.open = false;
    await LeafService.instance.stop();
    await DevMode.instance.loadFor(mnemonic);
  });
  tearDown(() {
    LeafService.debugLibrary = null;
    LeafService.instance.open = false;
  });
  test('upgrade merges every legacy record and removes unsuffixed keys', () async {
    final p = await SharedPreferences.getInstance();
    final tag = DevMode.instance.tag;
    for (final base in ['paid', 'invoices', 'givenUp']) {
      await p.setStringList('ambra.lnToArk.$base', ['old', 'shared']);
      await p.setStringList('ambra.lnToArk.$base.$tag', ['new', 'shared']);
    }
    final record = {'at': DateTime.now().millisecondsSinceEpoch, 'type': 'mutual', 'txid': 'tx', 'kind': 'BTC', 'left': '2000'};
    await p.setString('ambra.lnToArk.closed', jsonEncode({'old': record, 'shared': record}));
    await p.setString('ambra.lnToArk.closed.$tag', jsonEncode({'new': record, 'shared': {...record, 'left': '3000'}}));
    final moves = LightningToArk.instance;
    expect(await moves.ownInvoices(), {'old', 'new', 'shared'});
    for (final base in ['paid', 'invoices', 'givenUp']) {
      expect(p.getStringList('ambra.lnToArk.$base.$tag')!.toSet(), {'old', 'new', 'shared'});
      expect(p.containsKey('ambra.lnToArk.$base'), isFalse);
    }
    expect(p.containsKey('ambra.lnToArk.closed'), isFalse);
    await moves.closeEmptiedForTest(mnemonic, 'BTC', [], min: BigInt.one);
    expect(moves.closing('BTC', []), BigInt.from(7000));
    expect(await moves.ownInvoices(), {'old', 'new', 'shared'});
  });
  test('display refresh failure still pays the recorded receive', () async {
    final asset = 'ab' * 32;
    final moves = LightningToArk.instance;
    LeafService.instance.open = true;
    LeafService.debugLibrary = (cmd, _) async {
      if (cmd == 'lightning_receives') throw StateError('unavailable');
      return jsonEncode({'result': {'payment_hash': 'hash', 'invoice': 'invoice'}});
    };
    var payments = 0;
    moves.debugPay = (invoice, kind) async {
      payments++;
      expect(invoice, 'invoice');
      expect(kind, asset);
      final p = await SharedPreferences.getInstance();
      expect(p.getStringList('ambra.lnToArk.paid.${DevMode.instance.tag}'), contains('hash'));
      throw TimeoutException('pending');
    };
    await moves.moveAssetForTest(asset, BigInt.from(9000));
    expect(payments, 1);
  });
  test('failed close check allows the next asset close', () async {
    final first = 'ab' * 32, second = 'cd' * 32;
    final moves = LightningToArk.instance..debugOwnNode = ((_, kind) => 'own-$kind');
    LeafService.instance.open = true;
    var reads = 0;
    LeafService.debugLibrary = (_, _) async {
      if (++reads == 1) throw StateError('unavailable');
      return '{"result":{}}';
    };
    final closed = <String>[];
    moves.debugCloseFee = (_) async => BigInt.one;
    moves.debugClose = (_, kind, _) async {
      closed.add(kind);
      return CloseResult.fromJson({'closing_txid': 'tx', 'type': 'mutual'});
    };
    for (final asset in [first, second]) {
      await moves.closeAssetForTest(mnemonic, asset, [channel(asset)], min: BigInt.from(5000));
    }
    expect(closed, [second]);
  });
  test('strict quarter boundary', () {
    for (final fee in [499, 500, 501]) {
      final v = closeVerdict(
        channel: channel('BTC'),
        left: BigInt.from(2000),
        spendable: BigInt.zero,
        fee: BigInt.from(fee),
        min: BigInt.from(5000),
      );
      expect(v.close, fee < 500);
      expect(v.why == null, fee < 500);
    }
  });
  for (final action in ['close', 'switch', 'lock', 'foreign']) {
    test('close fee wait preserves wallet ownership: $action', () async {
      final moves = LightningToArk.instance..debugOwnNode = ((_, kind) => 'own-$kind');
      final fee = Completer<BigInt?>();
      final reached = Completer<void>();
      var closes = 0;
      moves.debugCloseFee = (_) {
        reached.complete();
        return fee.future;
      };
      moves.debugClose = (_, kind, c) async {
        closes++;
        return CloseResult.fromJson({'closing_txid': 'tx', 'type': 'mutual', 'destination': 'own'});
      };
      final c = channel('BTC');
      if (action == 'foreign') c['node_key'] = 'another wallet';
      final work = moves.closeEmptiedForTest(mnemonic, 'BTC', [c], min: BigInt.from(5000));
      if (action == 'foreign') {
        await work;
        expect(closes, 0);
        return;
      }
      final result = action == 'switch' || action == 'lock' ? expectLater(work, throwsStateError) : work;
      await reached.future;
      if (action == 'switch') await DevMode.instance.loadFor('wallet B');
      if (action == 'lock') await LeafService.instance.stop();
      fee.complete(BigInt.from(400));
      await result;
      expect(closes, action == 'close' ? 1 : 0);
      expect(LightningToArk.instance.closing('BTC', []), action == 'close' ? BigInt.from(2000) : BigInt.zero);
      if (action == 'close') expect(moves.closing('BTC', [c]), BigInt.zero);
    });
  }
  test('an answer after a switch cannot enter the next wallet records', () async {
    final moves = LightningToArk.instance..debugOwnNode = ((_, kind) => 'own-$kind');
    final answer = Completer<CloseResult>();
    final asked = Completer<void>();
    moves.debugClose = (_, _, _) {
      asked.complete();
      return answer.future;
    };
    final work = moves.closeEmptiedForTest(mnemonic, 'BTC', [channel('BTC')], min: BigInt.from(5000));
    final ended = expectLater(work, throwsStateError);
    await asked.future;
    expect(moves.closing('BTC', []), BigInt.from(2000));
    await DevMode.instance.loadFor('wallet B');
    answer.complete(CloseResult.fromJson({'closing_txid': 'old', 'type': 'mutual'}));
    await ended;
    expect(LightningToArk.instance.closing('BTC', []), BigInt.zero);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys().where((k) => k.endsWith('.${DevMode.instance.tag}')), isEmpty);
  });
  test('costly and funded channels stay open with a reason', () async {
    final moves = LightningToArk.instance..debugOwnNode = ((_, kind) => 'own-$kind');
    var closes = 0;
    moves.debugClose = (_, _, _) async {
      closes++;
      throw StateError('unexpected');
    };
    moves.debugCloseFee = (_) async => BigInt.from(500);
    await moves.closeEmptiedForTest(mnemonic, 'BTC', [channel('BTC')], min: BigInt.from(5000));
    expect(moves.closeWhy['1x1x0'], contains('cost too much'));
    final funded = channel('BTC')..['spendable_units'] = '10000';
    await moves.closeEmptiedForTest(mnemonic, 'BTC', [funded], min: BigInt.from(5000));
    expect(moves.closeWhy['1x1x0'], 'it still holds enough to move');
    expect(closes, 0);
  });
  test('an active receive prevents an asset close', () async {
    final asset = 'ab' * 32;
    final moves = LightningToArk.instance..debugOwnNode = ((_, kind) => 'own-$kind');
    var closes = 0;
    moves.debugClose = (_, _, _) async {
      closes++;
      throw StateError('unexpected');
    };
    LeafService.instance.open = true;
    LeafService.debugLibrary = (_, _) async => '{"result":{"payment":{"asset":"$asset","state":"issuing"}}}';
    await moves.closeEmptiedForTest(mnemonic, asset, [channel(asset)], min: BigInt.from(5000));
    expect(closes, 0);
  });
  test('failed receives read never closes or clears moving amount', () async {
    final asset = 'ab' * 32;
    final moves = LightningToArk.instance..debugOwnNode = ((_, kind) => 'own-$kind');
    moves.movingAssets = {asset: BigInt.from(900)};
    var closes = 0;
    moves.debugClose = (_, _, _) async {
      closes++;
      throw StateError('unexpected');
    };
    LeafService.instance.open = true;
    LeafService.debugLibrary = (_, _) async => throw StateError('unavailable');
    await expectLater(
      moves.closeEmptiedForTest(mnemonic, asset, [channel(asset)], min: BigInt.from(5000)),
      throwsA(anything),
    );
    expect(closes, 0);
    expect(moves.movingAssets[asset], BigInt.from(900));
  });
}
