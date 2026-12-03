// Every piece of a record that the owner rule reads, in five cases: absent, empty and malformed prove
// nothing (Ambra cannot tell); only a well-formed key that is not the wallet's proves the record another
// wallet's, and the wallet's own key proves it this wallet's. The core's derivations are faked with the
// shapes the core gives: compressed public keys in lower-case hexadecimal, a bech32 address.
import 'dart:convert';
import 'dart:typed_data';

import 'package:ambra/src/data/hidden_assets.dart';
import 'package:ambra/src/data/seqln_keys.dart' show ownNodeKeyForBtc, ownNodeKeyForAsset;
import 'package:ambra/src/data/stored_registry.dart';
import 'package:ambra/src/data/trade_slots.dart';
import 'package:ambra/src/rust/api.dart' show CovenantMakerAddress;
import 'package:ambra/src/rust/api/signer.dart' show LnNodeKeys;
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/test_wallet.dart';

String _hash(String s) => sha256.convert(utf8.encode(s)).toString();

class _Core implements RustLibApi {
  @override
  dynamic noSuchMethod(Invocation i) {
    final n = i.memberName.toString();
    final m = '${i.namedArguments[#mnemonic]}';
    if (n.contains('XchainSeqClaimPubkey')) return Future<String>.value('02${_hash('seq:$m')}');
    if (n.contains('XchainBtcRefundPubkey')) return Future<String>.value('03${_hash('btcRefund:$m')}');
    if (n.contains('XchainBtcClaimPubkey')) return Future<String>.value('02${_hash('btcClaim:$m')}');
    if (n.contains('SeqlnDeriveNode') || n.contains('SeqlnDeriveAsset')) {
      final which = '${i.namedArguments[#node] ?? i.namedArguments[#assetId] ?? ''}';
      return LnNodeKeys(transportPrivkey: Uint8List.fromList(sha256.convert(utf8.encode('node:$m:$which')).bytes), signingSeed: 'x');
    }
    if (n.contains('DevicePubkey')) return '03${sha256.convert(i.namedArguments[#staticPrivkey] as List<int>)}';
    if (n.contains('CovenantMakerAddress')) {
      const charset = 'qpzry9x8gf2tvdw0s3jn54khce6mua7l';
      final h = sha256.convert(utf8.encode('maker:$m:${i.namedArguments[#index]}')).bytes;
      final body = [for (final b in [...h, ...h]) charset[b % 32]].join().substring(0, 58);
      return Future<CovenantMakerAddress>.value(
          CovenantMakerAddress(programHex: '', spkHex: '', address: 'tex1p$body', internalKeyHex: '', path: ''));
    }
    throw UnimplementedError(n);
  }
}

const _other = 'legal winner thank year wave sausage worth useful legal winner thank yellow';
final _asset = 'ab' * 32;

/// One field the owner rule reads: how to put a value in a record of its list, and the value it takes
/// for a wallet ([phrase]).
typedef Field = ({String name, RecordsKey list, Future<String> Function(String phrase) value, Map<String, dynamic> Function(Object? v) record});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.initMock(api: _Core()));

  Future<String> seq(String p) async => '02${_hash('seq:$p')}';
  Future<String> btcRefund(String p) async => '03${_hash('btcRefund:$p')}';
  Future<String> btcClaim(String p) async => '02${_hash('btcClaim:$p')}';
  Future<String> script(String p, Future<String> Function(String) key) async =>
      '63a820${'cd' * 32}8821${await key(p)}6703e80300b17521${'02${'ee' * 32}'}68ac';
  Map<String, dynamic> put(String field, Object? v) => {'id': 'r1', if (v != #absent) field: v};

  final fields = <Field>[
    (name: 'subswap legRedeem', list: kSubswapsKey, value: (p) => script(p, seq), record: (v) => put('legRedeem', v)),
    (name: 'subswap btcNodeKey', list: kSubswapsKey, value: (p) async => ownNodeKeyForBtc(p), record: (v) => put('btcNodeKey', v)),
    (name: 'buy refundPub', list: kSubBuysKey, value: btcRefund, record: (v) => put('refundPub', v)),
    (name: 'buy nodeKey (Bitcoin node)', list: kSubBuysKey, value: (p) async => ownNodeKeyForBtc(p), record: (v) => put('nodeKey', v)),
    (name: 'buy nodeKey (asset node)', list: kSubBuysKey, value: (p) async => ownNodeKeyForAsset(p, _asset),
        record: (v) => {...put('nodeKey', v), 'asset': _asset}),
    (name: 'sale btcClaimPub', list: kSubSellsKey, value: btcClaim, record: (v) => put('btcClaimPub', v)),
    (name: 'sale btcLeg claim key', list: kSubSellsKey, value: btcClaim,
        record: (v) => {'id': 'r1', 'btcLeg': {if (v != #absent) 'taker_claim_pubkey': v}}),
    (name: 'sale btcLeg script', list: kSubSellsKey, value: (p) => script(p, btcClaim),
        record: (v) => {'id': 'r1', 'btcLeg': {if (v != #absent) 'redeem_script': v}}),
    (name: 'cross-rail takerBtcClaimPub', list: kXrSwapsKey, value: btcClaim, record: (v) => put('takerBtcClaimPub', v)),
    (name: 'cross-rail takerSeqRefundPub', list: kXrSwapsKey, value: seq, record: (v) => put('takerSeqRefundPub', v)),
    (name: 'bridge leg_redeem', list: kBridgesKey, value: (p) => script(p, seq), record: (v) => put('leg_redeem', v)),
    (name: 'bridge btc_node_key', list: kBridgesKey, value: (p) async => ownNodeKeyForBtc(p), record: (v) => put('btc_node_key', v)),
    (name: 'order maker_recv_address', list: kPlacedOrdersKey,
        value: (p) async => (await _Core().noSuchMethod(Invocation.method(#crateApiCovenantMakerAddress, [], {#mnemonic: p, #index: 7})) as CovenantMakerAddress).address,
        record: (v) => {'id': 'r1', 'makerIndex': 7, 'preparedJson': jsonEncode({if (v != #absent) 'maker_recv_address': v})}),
    (name: 'channel move nodeKey (Bitcoin node)', list: kChannelMovesKey, value: (p) async => ownNodeKeyForBtc(p),
        record: (v) => put('nodeKey', v)),
    (name: 'channel move nodeKey (asset node)', list: kChannelMovesKey, value: (p) async => ownNodeKeyForAsset(p, _asset),
        record: (v) => {...put('nodeKey', v), 'asset': _asset}),
    (name: 'cross-chain btcRefundPub', list: kCrossChainKey, value: btcRefund, record: (v) => put('btcRefundPub', v)),
  ];

  /// What a malformed value looks like for a field: a node key not spelt as a key, a key that is not a
  /// compressed key, a script that is not one, an address that is not one.
  String malformed(String own) => own.startsWith('btc:')
      ? 'node:btc:${own.substring(4)}'
      : own.startsWith('seq:')
          ? 'btc-node/${own.split(':').last}'
          : own.startsWith('tex1')
              ? 'not an address'
              : own.length == 66
                  ? '04${own.substring(2)}'
                  : '${own}0';

  Future<Owner> owner(Field f, Object? v) => ownerOf(f.list, f.record(v), phrase: kTestPhrase);

  for (final f in fields) {
    test('${f.name}: absent, empty and malformed tell nothing; another wallet\'s key is another\'s; its own is its own',
        () async {
      final own = await f.value(kTestPhrase), theirs = await f.value(_other);
      expect(own, isNot(theirs));
      expect(await owner(f, #absent), Owner.unknown, reason: 'absent');
      expect(await owner(f, ''), Owner.unknown, reason: 'empty');
      expect(await owner(f, malformed(own)), Owner.unknown, reason: 'malformed: ${malformed(own)}');
      expect(await owner(f, theirs), Owner.other, reason: 'another wallet\'s');
      expect(await owner(f, own), Owner.mine, reason: 'its own');
    });
  }

  test('the stamp: absent, empty and malformed tell nothing; another wallet\'s is another\'s; its own is its own', () async {
    Future<Owner> stamped(Object? wfp) => ownerOf(kSubswapsKey, {'id': 'r1', if (wfp != #absent) 'wfp': wfp}, phrase: kTestPhrase);
    expect(await stamped(#absent), Owner.unknown);
    expect(await stamped(''), Owner.unknown);
    expect(await stamped('a removed wallet'), Owner.unknown);
    expect(await stamped(HiddenAssets.fingerprintOf(_other)), Owner.other);
    expect(await stamped(kTestWalletFp), Owner.mine);
  });

  test('the asset a node key is read with: absent, empty or malformed, the asset node tells nothing', () async {
    final pub = ownNodeKeyForAsset(kTestPhrase, _asset).split(':').last;
    // The key without its prefix, so only the asset decides which node it is compared with.
    for (final asset in [#absent, '', 'not an asset', 'ab' * 31]) {
      final r = {'id': 'r1', 'nodeKey': pub, if (asset != #absent) 'asset': asset};
      expect(await ownerOf(kChannelMovesKey, r, phrase: kTestPhrase), Owner.unknown, reason: '$asset');
    }
    expect(await ownerOf(kChannelMovesKey, {'id': 'r1', 'nodeKey': pub, 'asset': _asset}, phrase: kTestPhrase), Owner.mine);
  });

  test('a move\'s chain says which node its key names; absent, empty or malformed, the key\'s prefix does', () async {
    final theirsBare = ownNodeKeyForBtc(_other).substring(4);
    final ownBtc = ownNodeKeyForBtc(kTestPhrase);
    Future<Owner> move(Object? chain, String key) =>
        ownerOf(kChannelMovesKey, {'id': 'r1', 'nodeKey': key, if (chain != #absent) 'chain': chain}, phrase: kTestPhrase);
    for (final chain in [#absent, '', 'neither']) {
      expect(await move(chain, ownBtc), Owner.mine, reason: '$chain, the prefix says Bitcoin');
      expect(await move(chain, 'btc:$theirsBare'), Owner.other, reason: '$chain, the prefix says Bitcoin');
      expect(await move(chain, theirsBare), Owner.unknown, reason: '$chain, no prefix and no asset: it could be an asset node');
    }
    expect(await move('btc', theirsBare), Owner.other, reason: 'a Bitcoin move: another wallet\'s Bitcoin node');
    expect(await move('btc', ownBtc.substring(4)), Owner.mine);
  });

  test('a script that is whole but pushes no key tells nothing', () async {
    for (final noKey in ['51', 'a914${'11' * 20}87', '6a']) {
      expect(await ownerOf(kSubswapsKey, {'id': 'r1', 'legRedeem': noKey}, phrase: kTestPhrase), Owner.unknown, reason: noKey);
      expect(await ownerOf(kBridgesKey, {'id': 'r1', 'leg_redeem': noKey}, phrase: kTestPhrase), Owner.unknown, reason: noKey);
    }
  });

  test('the maker index an order is read with: absent, empty or malformed tells nothing', () async {
    final own = (await _Core().noSuchMethod(Invocation.method(#crateApiCovenantMakerAddress, [], {#mnemonic: kTestPhrase, #index: 7}))
            as CovenantMakerAddress)
        .address;
    for (final index in [#absent, '', 'seven']) {
      final r = {'id': 'r1', if (index != #absent) 'makerIndex': index, 'preparedJson': jsonEncode({'maker_recv_address': own})};
      expect(await ownerOf(kPlacedOrdersKey, r, phrase: kTestPhrase), Owner.unknown, reason: '$index');
    }
  });

  test('records whose only key is a node key not spelt as a key: Ambra cannot tell', () async {
    final pub = ownNodeKeyForBtc(kTestPhrase).substring(4);
    expect(await ownerOf(kBridgesKey, {'id': 'b', 'btc_node_key': 'btc-node/$pub', 'leg_redeem': ''}, phrase: kTestPhrase),
        Owner.unknown);
    expect(await ownerOf(kSubswapsKey, {'id': 's', 'btcNodeKey': 'node:btc:$pub', 'legRedeem': ''}, phrase: kTestPhrase),
        Owner.unknown);
    expect(await ownerOf(kSubBuysKey, {'id': 'u', 'nodeKey': 'node:btc:$pub', 'refundPub': ''}, phrase: kTestPhrase),
        Owner.unknown);
  });
}
