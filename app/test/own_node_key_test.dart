// A record keeps the wallet's own node key as the LSP gave it, and the LSP is asked with exactly that
// string. Whose the record is compares the key it names with the wallet's own by the public key's bytes:
// two spellings of one key are one key, two keys are never equal, and a string that is not a key tells
// nothing. Nothing about a spelling is remembered, so a restart changes nothing.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ambra/src/data/channel_move_service.dart';
import 'package:ambra/src/data/lsp_client.dart';
import 'package:ambra/src/data/secure_store.dart';
import 'package:ambra/src/data/seqln_keys.dart' show ownNodeKeyForBtc, ownNodeKeyForAsset;
import 'package:ambra/src/data/trade_slots.dart';
import 'package:ambra/src/rust/api/signer.dart' show LnNodeKeys;
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/test_wallet.dart';

/// The core's node keys: a compressed public key in lower-case hexadecimal, as the device's static key is.
class _Keys implements RustLibApi {
  @override
  dynamic noSuchMethod(Invocation i) {
    final n = i.memberName.toString();
    if (n.contains('SeqlnDeriveNode') || n.contains('SeqlnDeriveAsset')) {
      final m = '${i.namedArguments[#mnemonic]}:${i.namedArguments[#node] ?? i.namedArguments[#assetId] ?? ''}';
      return LnNodeKeys(transportPrivkey: Uint8List.fromList(sha256.convert(utf8.encode('node:$m')).bytes), signingSeed: 'x');
    }
    if (n.contains('DevicePubkey')) return '03${sha256.convert(i.namedArguments[#staticPrivkey] as List<int>)}';
    throw UnimplementedError(n);
  }
}

const _removed = 'legal winner thank year wave sausage worth useful legal winner thank yellow';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.initMock(api: _Keys()));
  void phone() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    SecureSession.reset();
  }

  setUp(phone);
  tearDown(() => LspClient.client = http.Client());

  late String own, bare;
  setUp(() {
    own = ownNodeKeyForBtc(kTestPhrase);
    bare = own.substring('btc:'.length);
  });

  Map<String, dynamic> move(String nodeKey, {String? wfp, String? asset}) => ChannelMove.fromJson({
        'id': 'move:1', 'chain': asset == null ? 'btc' : 'seq', 'asset': ?asset, 'ticker': 'BTC', 'amountAtoms': '5000',
        'nodeKey': nodeKey, 'startedMs': 1, 'wfp': ?wfp,
      }).toJson();
  Future<Owner> owner(Map<String, dynamic> r) => ownerOf(kChannelMovesKey, r, phrase: kTestPhrase);

  test('the one comparison: an optional prefix of its kind, then one compressed key, compared by its bytes', () {
    expect(sameNodeKey(bare, own, prefix: 'btc:'), isTrue);
    expect(sameNodeKey('BTC:${bare.toUpperCase()}', own, prefix: 'btc:'), isTrue);
    expect(sameNodeKey(own, bare, prefix: 'btc:'), isTrue);
    expect(sameNodeKey('btc:02${'ab' * 32}', own, prefix: 'btc:'), isFalse);
    for (final notAKey in ['btc:x', '', 'btc:', '04${bare.substring(2)}', '${bare}00', bare.substring(2), 'seq:$bare',
        'btc:btc:$bare', '$bare$bare', ' $bare']) {
      expect(sameNodeKey(notAKey, own, prefix: 'btc:'), isNull, reason: '"$notAKey" is not a key of its kind');
    }
  });

  test('a record whose key is spelt another way is the open wallet\'s; another key is not; a non-key tells nothing',
      () async {
    for (final spelling in [own, bare, bare.toUpperCase(), 'BTC:$bare', 'btc:${bare.toUpperCase()}']) {
      expect(await owner(move(spelling)), Owner.mine, reason: spelling);
      expect(await owner(move(spelling, wfp: kTestWalletFp)), Owner.mine, reason: '$spelling, stamped');
    }
    // An asset node, with and without its prefix.
    final asset = 'ab' * 32;
    final ownAsset = ownNodeKeyForAsset(kTestPhrase, asset);
    final assetPub = ownAsset.split(':').last;
    for (final spelling in [ownAsset, assetPub, 'SEQ:${asset.toUpperCase()}:$assetPub']) {
      expect(await owner(move(spelling, asset: asset)), Owner.mine, reason: spelling);
    }
    // Another wallet's key.
    final theirs = ownNodeKeyForBtc(_removed);
    expect(await owner(move(theirs)), Owner.other);
    expect(await owner(move(theirs.substring(4).toUpperCase())), Owner.other);
    expect(await owner(move(theirs, wfp: kTestWalletFp)), Owner.unknown, reason: 'stamped as this wallet\'s, another key');
    // Not a key: cannot tell.
    for (final notAKey in ['btc:x', 'seq:x', '$bare$bare']) {
      expect(await owner(move(notAKey)), Owner.unknown, reason: notAKey);
    }
  });

  test('a restart in between changes nothing: nothing about a spelling is remembered', () async {
    final before = [for (final s in [own, bare, 'BTC:$bare']) await owner(move(s))];
    phone(); // a new start: fresh stores, a fresh session
    final after = [for (final s in [own, bare, 'BTC:$bare']) await owner(move(s))];
    expect(after, before);
    expect(after, everyElement(Owner.mine));
    final service = File('lib/src/data/lightning_service.dart').readAsStringSync();
    expect(service, isNot(contains('Spelling')), reason: 'no spelling is kept in memory');
  });

  test('a channel move asks the LSP with exactly the key it stored', () async {
    final asked = <String>[];
    LspClient.client = MockClient((req) async {
      if (req.url.path.endsWith('/channel/open')) {
        asked.add('${(jsonDecode(req.body) as Map)['node']}');
        return http.Response(jsonEncode({'ok': true, 'job_id': 'j1', 'status': 'active', 'reused_existing': true}), 202);
      }
      if (req.url.path.endsWith('/node/onchain')) {
        asked.add(req.url.queryParameters['node']!);
        return http.Response(jsonEncode({'ok': true, 'node_up': true, 'onchain_msat': 0, 'channels': 1,
          'channel_states': [{'state': 'CHANNELD_NORMAL'}]}), 200);
      }
      return http.Response('{}', 404);
    });
    // As an LSP that spells the key otherwise gave it.
    final rec = ChannelMove.fromJson(move('BTC:${bare.toUpperCase()}', wfp: kTestWalletFp));
    await ChannelMoveStore.put(rec);
    expect((await ChannelMoveService.drive(rec)).isActive, isTrue);
    expect(asked, ['BTC:${bare.toUpperCase()}', 'BTC:${bare.toUpperCase()}'], reason: 'the open and the deposit check');
  });

  test('the recovery finds a move recorded in another spelling, and asks the LSP with the stored string', () async {
    FlutterSecureStorage.setMockInitialValues({'ambra.mnemonic': kTestPhrase});
    final connect = ChannelMoveService.connect, configured = ChannelMoveService.lightningConfigured;
    addTearDown(() {
      ChannelMoveService.connect = connect;
      ChannelMoveService.lightningConfigured = configured;
    });
    final stored = 'BTC:${bare.toUpperCase()}';
    await ChannelMoveStore.put(ChannelMove.fromJson(move(stored, wfp: kTestWalletFp)));
    ChannelMoveService.connect = (m, chain, asset) async => stored;
    ChannelMoveService.lightningConfigured = () => true;
    final asked = <String>[];
    LspClient.client = MockClient((req) async {
      if (req.url.path.endsWith('/node/onchain')) {
        final node = req.url.queryParameters['node']!;
        asked.add(node);
        if (!node.toLowerCase().contains(bare)) return http.Response('{}', 404); // the asset nodes: never provisioned
        // A deposit that never became a channel: a move no record named would be opened for it.
        return http.Response(jsonEncode({'ok': true, 'node_up': true, 'onchain_msat': 50000000, 'channels': 0,
          'channel_states': []}), 200);
      }
      return http.Response('{}', 404);
    });
    await ChannelMoveService.recoverFromNodes();
    expect(asked.where((k) => k.toLowerCase().contains(bare)), [stored], reason: 'asked once, with the stored string');
    expect([for (final r in await ChannelMoveStore.list()) r.nodeKey], [stored], reason: 'no second move opened');
  });

  test('a move recorded for a node is found by the key it names, not its spelling', () {
    final move = File('lib/src/data/channel_move_service.dart').readAsStringSync();
    final shell = File('lib/src/screens/shell.dart').readAsStringSync();
    expect(move, contains(".where((r) => sameNodeKey(r, own, prefix: chain == 'btc' ? 'btc:' : 'seq:\$asset:') == true)"));
    expect(move, isNot(contains('recorded.contains(')));
    expect(shell, contains('final prior = await ChannelMoveService.recordedFor(nodeKey, chain: leg.chain, asset: leg.asset);'));
    expect(shell, contains('id: prior?.id ?? ChannelMoveService.idFor(nodeKey),'));
  });

  test('the move form finds the move recorded for a node in any spelling, by its key or by its id', () async {
    // One the comparison reads (another case, the prefix), and one it cannot (a spelling that is not a
    // key): the second is found by its id, which is made of the very string the LSP gave.
    final readable = 'BTC:${bare.toUpperCase()}';
    await ChannelMoveStore.put(ChannelMove.fromJson({...move(readable, wfp: kTestWalletFp), 'id': ChannelMoveService.idFor(readable)}));
    expect((await ChannelMoveService.recordedFor(own, chain: 'btc'))?.nodeKey, readable);
    final unreadable = 'btc-node/$bare';
    await ChannelMoveStore.remove(ChannelMoveService.idFor(readable), reason: 'test');
    await ChannelMoveStore.put(
        ChannelMove.fromJson({...move(unreadable, wfp: kTestWalletFp), 'id': ChannelMoveService.idFor(unreadable)}));
    expect(sameNodeKey(unreadable, own, prefix: 'btc:'), isNull);
    expect((await ChannelMoveService.recordedFor(unreadable, chain: 'btc'))?.id, ChannelMoveService.idFor(unreadable));
    expect(await ChannelMoveService.recordedFor(ownNodeKeyForBtc('legal winner thank year wave sausage worth useful legal winner thank yellow'), chain: 'btc'),
        isNull, reason: 'another node is not this one');
  });

  test('the resumes hand the LSP the stored key as it is', () {
    String src(String f) => File('lib/src/data/$f').readAsStringSync();
    expect('rec.btcNodeKey.isNotEmpty ? rec.btcNodeKey : await LightningService.instance.connectNode('
        .allMatches(src('subswap_service.dart')), hasLength(2), reason: 'the swap\'s two pays');
    expect(src('subasset_buy_service.dart'), contains('invoiceStatus(nodeKey: r.nodeKey, paymentHash: r.hashHex)'));
    expect('nodeOnchain)(rec.nodeKey)'.allMatches(src('channel_move_service.dart')).length +
        'nodeOnchain(rec.nodeKey)'.allMatches(src('channel_move_service.dart')).length, 2, reason: 'the move\'s two checks');
    // connectNode gives back the LSP's key, as the records keep it.
    final service = src('lightning_service.dart');
    final at = service.indexOf('Future<String> connectNode(');
    expect(service.substring(at, service.indexOf('\n  }', at)), contains('final nodeKey = node.key.isNotEmpty\n        ? node.key'));
  });
}
