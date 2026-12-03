// The wallet's own node can have two spellings: the LSP's, and the key the wallet derives from its
// phrase. A record names the node by the derived key, which is what proves the record is the open
// wallet's; the LSP is always spoken to in its own spelling, including for a node a record names.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ambra/src/data/channel_move_service.dart';
import 'package:ambra/src/data/lightning_service.dart';
import 'package:ambra/src/data/lsp_client.dart';
import 'package:ambra/src/data/secure_store.dart';
import 'package:ambra/src/data/seqln_keys.dart' show ownNodeKeyForBtc;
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

/// The core's node-key derivations, as a hash of the phrase.
class _Keys implements RustLibApi {
  @override
  dynamic noSuchMethod(Invocation i) {
    final n = i.memberName.toString();
    if (n.contains('SeqlnDeriveNode') || n.contains('SeqlnDeriveAsset')) {
      final m = '${i.namedArguments[#mnemonic]}';
      return LnNodeKeys(transportPrivkey: Uint8List.fromList(sha256.convert(utf8.encode('node:$m')).bytes), signingSeed: 'x');
    }
    if (n.contains('DevicePubkey')) return '03${sha256.convert(i.namedArguments[#staticPrivkey] as List<int>)}';
    throw UnimplementedError(n);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.initMock(api: _Keys()));
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    SecureSession.reset();
  });
  tearDown(() => LspClient.client = http.Client());

  final ln = LightningService.instance;
  late String derived, lsp;
  setUp(() {
    derived = ownNodeKeyForBtc(kTestPhrase);
    // The LSP answers with the bare public key, without the chain in front.
    lsp = derived.substring('btc:'.length);
  });

  ChannelMove move(String nodeKey) => ChannelMove.fromJson({
        'id': 'move:1', 'chain': 'btc', 'ticker': 'BTC', 'amountAtoms': '5000', 'nodeKey': nodeKey, 'startedMs': 1,
        'wfp': kTestWalletFp,
      });

  test('connecting gives the LSP its own spelling back; the record names the derived key, and is the open wallet\'s',
      () async {
    final logged = <String>[];
    late String connected;
    runZoned(() {
      connected = ln.nodeKeyFromLsp(lspKey: lsp, derived: derived);
      ln.nodeKeyFromLsp(lspKey: lsp, derived: derived); // a second connect
    }, zoneSpecification: ZoneSpecification(print: (_, _, _, line) => logged.add(line)));
    expect(connected, lsp, reason: 'what connectNode returns, for every call to the LSP');
    expect(logged.where((l) => l.contains('[ambra-store] own node')), hasLength(1), reason: 'logged once');
    expect(ln.ownerKeyOf(lsp), derived);
    expect(ln.lspKeyOf(derived), lsp);
    expect(await ownerOf(kChannelMovesKey, move(ln.ownerKeyOf(lsp)).toJson(), phrase: kTestPhrase), Owner.mine);
    // Named in the LSP's spelling, the record's stamp and key would disagree: nothing would drive it.
    expect(await ownerOf(kChannelMovesKey, move(lsp).toJson(), phrase: kTestPhrase), Owner.unknown);
    // An LSP that answers with the derived key, or none, changes nothing.
    expect(ln.nodeKeyFromLsp(lspKey: derived, derived: derived), derived);
    expect(ln.nodeKeyFromLsp(lspKey: '', derived: derived), derived);
    expect(ln.ownerKeyOf(derived), derived);
  });

  test('a move the record names by the derived key still asks the LSP in its own spelling', () async {
    ln.nodeKeyFromLsp(lspKey: lsp, derived: derived);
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
    final rec = move(derived);
    await ChannelMoveStore.put(rec);
    expect((await ChannelMoveService.drive(rec)).isActive, isTrue);
    expect(asked, [lsp, lsp], reason: 'the channel open and the deposit check');
  });

  test('every call to the LSP with a node a record names goes through its spelling; every record of an '
      'owner key takes the derived one', () {
    String src(String f) => File('lib/src/data/$f').readAsStringSync();
    final service = src('lightning_service.dart');
    final at = service.indexOf('Future<String> connectNode(');
    expect(service.substring(at, service.indexOf('\n  }', at)), contains('final nodeKey = nodeKeyFromLsp('));
    // The record's key, handed to the LSP.
    for (final (f, use) in [
      ('channel_move_service.dart', 'lspKeyOf(record.nodeKey)'),
      ('channel_move_service.dart', 'lspKeyOf(rec.nodeKey)'),
      ('subasset_buy_service.dart', 'lspKeyOf(r.nodeKey)'),
      ('subswap_service.dart', 'lspKeyOf(rec.btcNodeKey)'),
    ]) {
      expect(src(f), contains(use), reason: f);
    }
    for (final (f, field) in [('subasset_buy_service.dart', 'r.nodeKey'), ('channel_move_service.dart', 'rec.nodeKey'),
        ('channel_move_service.dart', 'record.nodeKey'), ('subswap_service.dart', 'rec.btcNodeKey')]) {
      final bare = RegExp('(nodeKey: |nodeOnchain\\)\\(|nodeOnchain\\(|node: )${RegExp.escape(field)}\\b');
      expect(bare.hasMatch(src(f)), isFalse, reason: '$f hands $field to the LSP as the record spells it');
    }
    // The owner key written into a record.
    // Both places a buy writes its node key: the swap's start, and the node brought up to settle.
    expect('r.nodeKey = LightningService.instance.ownerKeyOf('.allMatches(src('subasset_buy_service.dart')), hasLength(2));
    expect(RegExp(r'r\.nodeKey = await ').hasMatch(src('subasset_buy_service.dart')), isFalse);
    expect(src('lsp_bridge_service.dart'), contains('rec.btcNodeKey = LightningService.instance.ownerKeyOf(nodeKey)'));
    expect(src('subswap_service.dart'), contains('rec.btcNodeKey = LightningService.instance.ownerKeyOf(btcNodeKey)'));
    expect('..btcNodeKey = LightningService.instance.ownerKeyOf(btcNodeKey)'.allMatches(src('subswap_service.dart')), hasLength(2));
    expect(File('lib/src/screens/shell.dart').readAsStringSync(), contains('nodeKey: LightningService.instance.ownerKeyOf(nodeKey)'));
  });
}
