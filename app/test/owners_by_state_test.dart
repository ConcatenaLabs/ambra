// Whose a record is, for every record type in every state it is written in, as it was written before
// owners were recorded (no owner field). Each row holds the fields its write site sets in that state,
// with keys derived from the test wallet. A row whose proving field is there is stamped at the first
// start and passes every resume's owner filter; a row without one is set aside, says Ambra cannot tell
// whose it is, and locks nothing of the wallet's in that state. And an older sale being claimed, the
// case that once had no proving field, is stamped, resumed, and its Bitcoin claim goes out.
import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/config.dart';
import 'package:ambra/src/data/secure_store.dart';
import 'package:ambra/src/data/seqln_keys.dart';
import 'package:ambra/src/data/subasset_sell_service.dart';
import 'package:ambra/src/data/stored_registry.dart';
import 'package:ambra/src/data/wallet_repository.dart';
import 'package:ambra/src/data/trade_slots.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/android_fss_sim.dart';
import 'support/test_wallet.dart';

final _hostLib = Platform.environment['AMBRA_CORE_LIB'] ?? '../ambra_core/target/debug/libambra_core.so';

/// The counterparty's wallet (a BIP39 test vector): its keys stand for the maker's.
const _maker = 'legal winner thank year wave sausage worth useful legal winner thank yellow';
final _asset = 'ab' * 32;
final _preimage = 'cd' * 32;
final _hash = sha256.convert(List<int>.generate(32, (_) => 0xcd)).toString();

/// One row of the table: a record of [list] in [state], and whether a field in it proves whose it is.
typedef Row = ({String list, String state, Map<String, dynamic> record, bool proved});

/// The registry's key for a list named [name].
RecordsKey keyOf(String name) => kStored.firstWhere((e) => e.key == name).records;

late AndroidFssSim sim;
late MemMirror mirror;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final rows = <Row>[];
  late String btcClaim, legScript, legKey, btcRefundKey;

  setUpAll(() async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(_hostLib));
    final seq = (await core.xchainSeqClaimPubkey(mnemonic: kTestPhrase)).toLowerCase();
    btcClaim = (await core.xchainBtcClaimPubkey(mnemonic: kTestPhrase)).toLowerCase();
    final btcRefund = (await core.xchainBtcRefundPubkey(mnemonic: kTestPhrase)).toLowerCase();
    btcRefundKey = btcRefund;
    final makerSeq = (await core.xchainSeqClaimPubkey(mnemonic: _maker)).toLowerCase();
    final makerBtc = (await core.xchainBtcClaimPubkey(mnemonic: _maker)).toLowerCase();
    final btcNode = ownNodeKeyForBtc(kTestPhrase);
    final assetNode = ownNodeKeyForAsset(kTestPhrase, _asset);
    // The locks as each flow builds them.
    final buyLeg = (await core.xchainSeqHtlcForward(
            mnemonic: kTestPhrase, hashHex: _hash, makerSeqRefundPubHex: makerSeq, seqLocktime: 999))
        .redeemScriptHex;
    final sellLeg = (await core.xchainSeqHtlcReverse(
            mnemonic: kTestPhrase, hashHex: _hash, makerSeqClaimPubHex: makerSeq, seqLocktime: 999))
        .redeemScriptHex;
    final btcLock = await core.xchainBtcHtlc(hashHex: _hash, claimPubHex: btcClaim, refundPubHex: makerBtc, locktime: 200);
    legScript = btcLock.redeemScriptHex;
    legKey = btcLock.p2ShSpkHex;
    final btcLeg = {
      'txid': 'f0' * 32, 'vout': 0, 'amount': '50000', 'redeem_script': btcLock.redeemScriptHex,
      'taker_claim_pubkey': btcClaim, 'maker_refund_pubkey': makerBtc, 't_btc': 200,
    };
    final recipe = (await core.covenantPrepareOffer(
            mnemonic: kTestPhrase, sellAsset: _asset, sellAtoms: BigInt.from(1000), buyAsset: 'ef' * 32,
            buyAtoms: BigInt.from(2000), tipHeight: 100, expiryBlocks: 0, makerIndex: 7))
        .preparedJson;
    var n = 0;
    void row(String list, String state, Map<String, dynamic> fields, {required bool proved}) =>
        rows.add((list: list, state: state, record: {'id': 'r${n++}', ...fields}, proved: proved));

    // Submarine swaps (`subswap_service.dart`). A buy has no key of the wallet before `verified`, and
    // pays nothing before `paying`; a sell funds nothing before `funding`.
    const sub = 'ambra.subswaps';
    for (final s in ['starting', 'verifying']) {
      row(sub, 'buy $s', {'buy': true, 'state': s, 'asset': _asset}, proved: false);
    }
    row(sub, 'buy verified', {'buy': true, 'state': 'verified', 'legRedeem': buyLeg}, proved: true);
    row(sub, 'buy paying', {'buy': true, 'state': 'paying', 'legRedeem': buyLeg, 'bolt11': 'lntb1'}, proved: true);
    for (final s in ['claiming', 'settled', 'failed', 'unknown']) {
      row(sub, 'buy $s', {'buy': true, 'state': s, 'legRedeem': buyLeg, 'btcNodeKey': btcNode}, proved: true);
    }
    row(sub, 'sell starting', {'buy': false, 'state': 'starting', 'asset': _asset}, proved: false);
    for (final s in ['funding', 'settling', 'settled', 'refunded', 'failed']) {
      row(sub, 'sell $s', {'buy': false, 'state': s, 'legRedeem': sellLeg, 'btcNodeKey': btcNode}, proved: true);
    }
    // Sub-asset buys (`subasset_buy_service.dart`): created at `secretReady` with the node and the refund
    // key, both kept through every step.
    for (final s in ['secretReady', 'funding', 'funded', 'holding', 'settled', 'refunded', 'failed']) {
      row('ambra.subasset.buys', s, {'step': s, 'asset': _asset, 'nodeKey': assetNode, 'refundPub': btcRefund},
          proved: true);
    }
    // Sub-asset sales (`subasset_sell_service.dart`): the claim key at `paying`; from `claiming` on, the
    // Bitcoin lock bound to it (earlier versions did not keep `btcClaimPub` there).
    const sells = 'ambra.subasset.sells';
    row(sells, 'paying', {'step': 'paying', 'asset': _asset, 'btcClaimPub': btcClaim, 'swapNonce': 'n'}, proved: true);
    for (final s in ['claiming', 'done']) {
      row(sells, '$s (lock only)', {'step': s, 'asset': _asset, 'preimage': _preimage, 'hashHex': _hash, 'btcLeg': btcLeg},
          proved: true);
    }
    row(sells, 'failed', {'step': 'failed', 'asset': _asset, 'btcClaimPub': btcClaim}, proved: true);
    // Cross-rail swaps (`xr_swap_service.dart`): both keys are required from the first write.
    for (final s in ['btcLocked', 'btcConfirmed', 'seqFunding', 'seqFunded', 'secretRevealed', 'btcClaimed', 'refunded', 'failed']) {
      row('ambra.xrswaps', s, {'step': s, 'takerBtcClaimPub': btcClaim, 'takerSeqRefundPub': seq}, proved: true);
    }
    // Bridges (`lsp_bridge_service.dart`): the node is recorded just before the hold is paid, which
    // can happen while the state is still `confirming`; the claim leg's redeem holds the claim key.
    // `unknown` can follow any state, with or without them.
    const bridges = 'ambra.bridges';
    for (final s in ['starting', 'confirming', 'unknown']) {
      row(bridges, '$s, no node yet', {'state': s, 'asset': _asset}, proved: false);
    }
    for (final s in ['confirming', 'held', 'unknown']) {
      row(bridges, '$s, node recorded (hold may be paid)', {'state': s, 'btc_node_key': btcNode}, proved: true);
    }
    for (final s in ['claiming', 'settled', 'failed', 'unknown']) {
      row(bridges, '$s, claim leg', {'state': s, 'btc_node_key': btcNode, 'leg_redeem': buyLeg}, proved: true);
    }
    // Lightning trades lock nothing on the phone: never stamped without an owner; Remove only.
    row('ambra.ln.takes', 'any', {'state': 'failed', 'asset': _asset}, proved: false);
    // The cross-chain swap (`xchain_swap_service.dart`): one record, its Bitcoin refund key written
    // before its first save, in every step.
    for (final s in ['secretReady', 'btcFunding', 'btcLocked', 'seqLocked', 'seqVerified', 'seqClaimed', 'btcClaimed', 'refunded', 'failed']) {
      row(kCrossChainKey.name, s, {'step': s, 'hashHex': _hash, 'btcRefundPub': btcRefundKey}, proved: true);
    }
    // Placed orders: the core's recipe names the maker's own address (`api/mod.rs` prepare_offer).
    for (final s in ['unfunded', 'funded', 'posted']) {
      row(kPlacedOrdersKey.name, s, {
        'makerIndex': 7, 'preparedJson': recipe, 'covTxid': s == 'unfunded' ? '' : 'c0' * 32,
        'covVout': 0, 'posted': s == 'posted', 'covenantSpkHex': '51', 'pay': _asset, 'receive': 'ef' * 32,
      }, proved: true);
    }
    // Channel moves: the node is required from the first write.
    for (final sent in [false, true]) {
      row(kChannelMovesKey.name, sent ? 'sent' : 'not sent', {
        'chain': 'btc', 'ticker': 'BTC', 'amountAtoms': '5000', 'nodeKey': btcNode, 'startedMs': 1, 'sent': sent,
      }, proved: true);
    }
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    sim = AndroidFssSim()..install();
    mirror = MemMirror();
    TradeListStore.mirror = mirror;
    TradeListStore.kept = MemMirror();
    SecureSession.reset();
    sim.enc['ambra.mnemonic'] = kTestPhrase;
  });

  test('every record type in every state: stamped and resumable where a key proves it, set aside where not', () async {
    expect(rows, hasLength(greaterThan(40)));
    // Every record store the registry names in the secure store has its rows here.
    expect({for (final r in rows) r.list}, {for (final e in kSecureRecords) e.key});
    for (final r in rows) {
      sim.enc.clear();
      mirror.files.clear();
      sim.enc['ambra.mnemonic'] = kTestPhrase;
      final one = r.list == kCrossChainKey.name; // one record, not a list
      final raw = jsonEncode(one ? r.record : [r.record]);
      sim.enc[r.list] = raw;
      if (kCopiedLists.contains(keyOf(r.list))) mirror.files[r.list] = raw;
      await stampOwners(phrase: kTestPhrase);
      final what = '${r.list} ${r.state}';
      final stored = jsonDecode(sim.enc[r.list] ?? (one ? 'null' : '[]'));
      final live = one ? [if (stored is Map) stored] : [for (final e in stored as List) e as Map];
      final aside = [for (final e in jsonDecode(sim.enc[foundAgainKey(keyOf(r.list)).name] ?? '[]') as List) e as Map];
      if (r.proved) {
        expect(live.map((e) => e['id']), [r.record['id']], reason: '$what: stays live');
        expect(live.single['wfp'], kTestWalletFp, reason: '$what: stamped');
        expect(await idsNotThisWallets(keyOf(r.list)), isEmpty, reason: '$what: every resume takes it');
        expect(aside, isEmpty, reason: what);
      } else {
        expect(live, isEmpty, reason: '$what: not given an owner it cannot prove');
        expect(aside.map((e) => e['id']), [r.record['id']], reason: '$what: set aside');
        if (r.list != 'ambra.ln.takes') {
          expect(ownerUnknown(keyOf(r.list), aside.single.cast<String, dynamic>()), isTrue, reason: what);
        }
      }
    }
  });

  test('one value unreadable at the first start after the update: the person\'s own records stay theirs', () async {
    // One record of every type, as the earlier version wrote it (no owner field): its proving key is
    // there. Lightning trades carry none, and lock nothing.
    final one = <String, Map<String, dynamic>>{
      for (final r in rows)
        if (r.proved) r.list: r.record,
    };
    expect(one.keys.toSet(), {for (final e in kSecureRecords) if (e.key != 'ambra.ln.takes') e.key});
    // Every key the registry names in the secure store, each in turn the one that cannot be read.
    for (final bad in kSecureKeysBesidesPhrase) {
      SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true}); // the first start after the update
      sim = AndroidFssSim()..install();
      mirror = MemMirror();
      TradeListStore.mirror = mirror;
      TradeListStore.kept = MemMirror();
      SecureSession.reset();
      sim.enc['ambra.mnemonic'] = kTestPhrase;
      for (final e in one.entries) {
        final raw = jsonEncode(e.key == kCrossChainKey.name ? e.value : [e.value]);
        sim.enc[e.key] = raw;
        if (kCopiedLists.contains(keyOf(e.key))) mirror.files[e.key] = raw;
      }
      sim.enc[bad.name] ??= '"a value"';
      final before = sim.enc[bad.name];
      sim.refuse.add(bad.name);
      // The start, as `main` runs it: the upgrade throws on the value it cannot read, and the stamping
      // after it does not run.
      await WalletRepository.instance.load();
      try {
        await UnreadableLists.checkAtStart();
        await oneModeUpgrade();
        await stampOwners();
      } catch (_) {
        SecureSession.upgradeFailed = true;
      }
      for (final list in one.keys.where((l) => l != bad.name)) {
        final raw = sim.enc[list];
        if (raw == null) continue; // set aside: checked below, as found again
        final live = list == kCrossChainKey.name ? [jsonDecode(raw) as Map] : (jsonDecode(raw) as List).cast<Map>();
        for (final r in live) {
          expect(await ownerOf(keyOf(list), r), Owner.mine, reason: '$bad unreadable: $list ${r['id'] ?? ''} is the person\'s own');
        }
        if (list != kCrossChainKey.name) {
          expect(await idsNotThisWallets(keyOf(list)), isEmpty, reason: '$bad unreadable: every resume drives $list');
        }
      }
      for (final f in await FoundAgainStore.all()) {
        expect(f.owned, isTrue, reason: '$bad unreadable: ${f.listKey} ${f.id} is listed as the person\'s');
      }
      expect(sim.enc[bad.name], before, reason: 'nothing is written over $bad');
    }
  });

  test('a sale\'s claiming record keeps its claim key, at both places it is written', () {
    final src = File('lib/src/data/subasset_sell_service.dart').readAsStringSync();
    final writes = RegExp(r'SubSellRecord\(\s*id:[^;]*?step: SubSellStep\.claiming[^;]*?\);', dotAll: true).allMatches(src).toList();
    expect(writes, hasLength(2));
    for (final w in writes) {
      expect(w.group(0), contains('btcClaimPub: btcClaimPub'));
    }
  });

  test('an older sale being claimed: stamped at the first start, resumed, and the claim goes out', () async {
    final posted = <String>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final path = req.uri.path;
      if (req.method == 'POST' && path.endsWith('/testnet4/api/tx')) {
        posted.add(await utf8.decodeStream(req));
        req.response.write('ee' * 32);
      } else if (path.endsWith('/testnet4/api/tx/${'f0' * 32}')) {
        req.response.write(jsonEncode({
          'txid': 'f0' * 32,
          'vout': [{'scriptpubkey': legKey, 'value': 50000}],
          'status': {'confirmed': true, 'block_height': 100},
        }));
      } else if (path.endsWith('/testnet4/api/blocks/tip/height')) {
        req.response.write('110');
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });
    final origin = Backend.origin;
    Backend.origin = 'http://127.0.0.1:${server.port}';
    addTearDown(() async {
      Backend.origin = origin;
      await server.close(force: true);
    });

    // As an earlier version wrote it at `claiming`: the asset paid, the claim key only in the lock.
    final sale = {
      'id': 'old-sale', 'step': 'claiming', 'asset': _asset, 'ticker': 'EURX', 'preimage': _preimage,
      'hashHex': _hash, 'expectedBtc': '50000', 'swapNonce': 'n1',
      'btcLeg': {
        'txid': 'f0' * 32, 'vout': 0, 'amount': '50000', 'redeem_script': legScript,
        'taker_claim_pubkey': btcClaim,
        'maker_refund_pubkey': (await core.xchainBtcClaimPubkey(mnemonic: _maker)).toLowerCase(), 't_btc': 200,
      },
    };
    final raw = jsonEncode([sale]);
    sim.enc['ambra.subasset.sells'] = raw;
    mirror.files['ambra.subasset.sells'] = raw;
    await stampOwners(phrase: kTestPhrase);
    expect((jsonDecode(sim.enc['ambra.subasset.sells']!) as List).single['wfp'], kTestWalletFp);
    await SubassetSellService.resume();
    expect(posted, hasLength(1), reason: 'the Bitcoin claim was broadcast');
    final after = (jsonDecode(sim.enc['ambra.subasset.sells']!) as List).single as Map;
    expect(after['step'], 'done');
    expect(after['claimTxid'], 'ee' * 32);
  });
}
