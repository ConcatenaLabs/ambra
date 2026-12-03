// A record names the wallet's own node by the key the wallet derives, never by the LSP's answer: the key
// is what proves the record is the open wallet's. An LSP that spells the key otherwise still gives a
// record that reads as this wallet's.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ambra/src/data/channel_move_service.dart';
import 'package:ambra/src/data/lightning_service.dart';
import 'package:ambra/src/data/secure_store.dart';
import 'package:ambra/src/data/seqln_keys.dart' show ownNodeKeyForBtc;
import 'package:ambra/src/data/trade_slots.dart';
import 'package:ambra/src/rust/api/signer.dart' show LnNodeKeys;
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/android_fss_sim.dart';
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
    AndroidFssSim().install();
    SecureSession.reset();
  });

  test('an LSP that spells the node key otherwise still gives a record of the open wallet', () async {
    final derived = ownNodeKeyForBtc(kTestPhrase);
    // The LSP answers with the bare public key, without the chain in front.
    final lsp = derived.substring('btc:'.length);
    final key = ownNodeKeyFrom(lspKey: lsp, derived: derived);
    expect(key, derived);
    ChannelMove move(String nodeKey) => ChannelMove.fromJson({
          'id': 'move:1', 'chain': 'btc', 'ticker': 'BTC', 'amountAtoms': '5000', 'nodeKey': nodeKey, 'startedMs': 1,
          'wfp': kTestWalletFp,
        });
    expect(await ownerOf(kChannelMovesKey, move(key).toJson(), phrase: kTestPhrase), Owner.mine);
    // Recorded as the LSP spelled it, the stamp and the key would disagree: nothing would drive it.
    expect(await ownerOf(kChannelMovesKey, move(lsp).toJson(), phrase: kTestPhrase), Owner.unknown);
    // An LSP that answers with the same key, or none, changes nothing.
    expect(ownNodeKeyFrom(lspKey: derived, derived: derived), derived);
    expect(ownNodeKeyFrom(lspKey: '', derived: derived), derived);
  });

  test('the node a record names is the one connectNode returns, and that is the derived key', () {
    final src = File('lib/src/data/lightning_service.dart').readAsStringSync();
    final at = src.indexOf('Future<String> connectNode(');
    final body = src.substring(at, src.indexOf('\n  }', at));
    expect(body, contains('final nodeKey = ownNodeKeyFrom('));
    expect(body, isNot(contains('? node.key')));
  });
}
