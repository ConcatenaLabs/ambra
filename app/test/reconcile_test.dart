// Cells of the start-state table about the two copies of a list: a session whose store fell back
// writes nothing; the two copies of a list are reconciled record by record at the next healthy start;
// an unreadable file copy fails closed; channel moves, acted on without a tap, are set aside.

import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/channel_move_service.dart';
import 'package:ambra/src/data/hidden_assets.dart';
import 'package:ambra/src/data/secure_store.dart';
import 'package:ambra/src/data/seqln_keys.dart' show ownNodeKeyForBtc;
import 'package:ambra/src/data/subswap_service.dart';
import 'package:ambra/src/data/trade_slots.dart';
import 'package:ambra/src/data/wallet_repository.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:ambra/src/data/stored_registry.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/android_fss_sim.dart';
import 'support/test_wallet.dart';

Map<String, dynamic> sub(String id, String state, {String p = ''}) => SubswapRecord(
      id: id,
      buy: true,
      state: SubState.values.byName(state),
      asset: 'aa11bb22',
      assetAtoms: BigInt.from(1000),
      btcSats: BigInt.from(50000),
      offerId: 'offer-$id',
      makerPubkey: '02deadbeef',
      hashHex: 'ab' * 32,
      preimageHex: p,
      legTxid: 'ef' * 32,
      legVout: 0,
      seqLocktime: 999999,
      makerRefundPub: '02${'11' * 32}',
      legRedeem: ownRedeem,
    ).toJson();

/// A redeem script holding the test wallet's claim key, so a record from before owners were recorded is
/// proved the test wallet's (set once the core is loaded).
var ownRedeem = '';
var ownMakerAddress = '';
var ownRefund = '';
final _hostLib = Platform.environment['AMBRA_CORE_LIB'] ?? '../ambra_core/target/debug/libambra_core.so';

late AndroidFssSim sim;
late MemMirror mirror;

Future<void> start() async {
  SecureSession.reset();
  await WalletRepository.instance.load();
  try {
    await UnreadableLists.checkAtStart();
    await oneModeUpgrade();
    await stampOwners();
  } catch (_) {
    SecureSession.upgradeFailed = true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(_hostLib));
    ownRedeem = 'a914${(await core.xchainSeqClaimPubkey(mnemonic: kTestPhrase)).toLowerCase()}87';
    ownMakerAddress = (await core.covenantMakerAddress(mnemonic: kTestPhrase, index: 1)).address;
    ownRefund = (await core.xchainBtcRefundPubkey(mnemonic: kTestPhrase)).toLowerCase();
  });
  setUp(() {
    sim = AndroidFssSim()..install();
    mirror = MemMirror();
    TradeListStore.mirror = mirror;
    final dir = Directory.systemTemp.createTempSync('ambra-rec-');
    addTearDown(() => dir.deleteSync(recursive: true));
    WalletRepository.supportDir = () async => dir.path;
    StoreFile.path = () async {
      final f = File('${dir.path}/FlutterSecureStorage.xml')..writeAsStringSync(sim.toXml());
      return f.path;
    };
    sim.enc['ambra.mnemonic'] = kTestPhrase;
    SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true});
  });
  tearDown(SecureSession.reset);

  Future<void> upgraded() async {
    await start();
    await start();
    expect((await SharedPreferences.getInstance()).getBool(kOneModeUpgradedKey.name), isTrue);
  }

  test('a store that fell back and came back: the fallback session writes nothing; the newer encrypted list survives', () async {
    await upgraded();
    final newer = sub('x', 'claiming', p: 'cd' * 32);
    sim.enc['ambra.subswaps'] = jsonEncode([newer]);
    mirror.files['ambra.subswaps'] = jsonEncode([sub('x', 'paying')]); // an older copy
    sim.restartEngine(fail: true);
    await start();
    expect(SecureSession.state, SecureState.unavailable);
    try {
      await SubswapStore.loadAll(); // reads; adopts the mirror in memory, writes nothing back
    } catch (_) {}
    expect(sim.plain, isEmpty, reason: 'nothing written to the store in a session where it did not open');
    sim.restartEngine();
    await start();
    // Reconciled record by record: the newer version (it holds the preimage) live, the older dropped.
    expect((await SubswapStore.loadAll()).single.state, SubState.claiming);
    expect(await FoundAgainStore.all(), isEmpty);
    expect((jsonDecode(mirror.files['ambra.subswaps']!) as List).single['preimageHex'], newer['preimageHex']);
  });

  test('reconcile: a record only the file copy holds is set aside, never made live', () async {
    await upgraded();
    sim.enc['ambra.subswaps'] = jsonEncode([sub('a', 'claiming')]);
    mirror.files['ambra.subswaps'] = jsonEncode([sub('a', 'claiming'), sub('stale', 'claiming')]);
    await start();
    expect((await SubswapStore.loadAll()).map((r) => r.id), ['a']);
    expect((await FoundAgainStore.all()).map((f) => f.id), ['stale']);
  });

  test('an unreadable file copy at the upgrade: every encrypted record set aside', () async {
    sim.enc['ambra.subswaps'] = jsonEncode([sub('a', 'claiming'), sub('b', 'paying')]);
    mirror.files['ambra.subswaps'] = '{not json';
    await start();
    expect(sim.enc.containsKey('ambra.subswaps'), isFalse);
    expect((await FoundAgainStore.all()).map((f) => f.id).toSet(), {'a', 'b'});
    expect(mirror.files['ambra.subswaps'], '{not json', reason: 'the unreadable file is left as it is');
  });

  test('channel moves an earlier version kept are set aside, and the cold-start drive reads none', () async {
    sim.enc[kChannelMovesKey.name] = jsonEncode([
      {'id': 'move:n1', 'chain': 'btc', 'ticker': 'BTC', 'amountAtoms': '1000', 'nodeKey': ownNodeKeyForBtc(kTestPhrase), 'startedMs': 1, 'wfp': HiddenAssets.fingerprintOf(kTestPhrase)},
    ]);
    await start();
    expect(sim.enc.containsKey(kChannelMovesKey.name), isFalse);
    expect(await ChannelMoveStore.list(), isEmpty);
    final f = (await FoundAgainStore.all()).single;
    expect(f.listKey, kChannelMovesKey);
    // Resume puts it back where the drive finds it.
    await upgraded();
    await FoundAgainStore.restore(f);
    expect((await ChannelMoveStore.list()).single.id, 'move:n1');
  });

  test('the cross-chain swap and placed orders stay, and say they came back', () async {
    // As an earlier version wrote it: its Bitcoin refund key is the wallet's, from the first write.
    sim.enc[kCrossChainKey.name] = jsonEncode({'step': 'btcLocked', 'seqAsset': 'aa', 'seqAmount': '1', 'btcAmount': '1', 'feeBtc': '1',
        'btcRefundPub': ownRefund});
    sim.enc['ambra.dex.placed'] = jsonEncode([
      {'covTxid': 'c0', 'covVout': 0, 'pay': 'a', 'receive': 'b', 'sellAtoms': '1', 'recvAtoms': '2', 'makerIndex': 1,
       'covenantSpkHex': '5120ab', 'preparedJson': jsonEncode({'maker_recv_address': ownMakerAddress}),
       'expiryLocktime': 5, 'posted': true, 'createdMs': 1},
    ]);
    await start();
    expect((jsonDecode(sim.enc[kCrossChainKey.name]!) as Map)['cameBack'], isTrue);
    expect((jsonDecode(sim.enc['ambra.dex.placed']!) as List).single['cameBack'], isTrue);
  });
}
