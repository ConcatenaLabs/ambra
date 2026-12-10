// Every start state of the app, and what it does in each: the secure store at this start (rows) by
// what the phone already has (columns), each with the one-mode upgrade not run, killed after each of
// its writes, checked, or done. On the plugin model in support/android_fss_sim.dart.
//
// Rows: S1 opens with content; S2 opens empty; S3 cannot be opened (the plugin fell back for the
// engine's life); S4 a single value refused (the phrase, or another value).
// Columns: H0 nothing; H1 an earlier version's wallet that never synced; H2 one that synced; H3 a
// wallet with the marker; H4a a wallet removed in this version; H4b one removed in an earlier version
// after syncing; H4c one removed in an earlier version before it ever synced (the open cell: it looks
// exactly like H1).

import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/hidden_assets.dart';
import 'package:ambra/src/data/channel_move_service.dart';
import 'package:ambra/src/data/lightning_service.dart';
import 'package:ambra/src/data/lsp_client.dart';
import 'package:ambra/src/data/seqln_keys.dart';
import 'package:ambra/src/data/placed_orders.dart';
import 'package:ambra/src/data/secure_store.dart';
import 'package:ambra/src/data/subswap_service.dart';
import 'package:ambra/src/data/trade_slots.dart';
import 'package:ambra/src/data/wallet_repository.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:ambra/src/data/stored_registry.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/android_fss_sim.dart';
import 'support/test_wallet.dart';

enum S { s1, s2, s3, s4phrase, s4other }

enum H { h0, h1, h2, h3, h4a, h4b, h4c }

/// What the app shows: W the welcome screen (Create and Restore), Sc the storage screen (no Create),
/// A the app.
enum Shows { w, sc, a }

typedef Cell = ({Shows shows, bool degraded});

/// The plugin's file at this start: as the plugin left it, missing, or not a preferences file.
enum F { file, missing, malformed }

/// The table (handed back as 00_states.md). Null: the cell cannot occur.
Cell? expected(S s, H h, F f) {
  final wallet = h == H.h1 || h == H.h2 || h == H.h3;
  // What the earlier evidence says when the file gives no verdict: H4c looks like a wallet.
  final evidence = wallet || h == H.h4c;
  const sc = (shows: Shows.sc, degraded: true);
  const w = (shows: Shows.w, degraded: false);
  switch (s) {
    case S.s1:
      if (h == H.h0) return null; // nothing was written
      // Values read, and with no plain names to check them against, none proves the store open.
      if (f != F.file) return sc;
      if (wallet) return (shows: Shows.a, degraded: false);
      return w;
    case S.s2:
      if (f == F.file) return w; // opened and empty: nothing to lose
      return evidence ? sc : w;
    case S.s3:
      if (h == H.h0) return w; // nothing encrypted on disk
      if (f == F.file) return sc; // encrypted entries the plugin did not return
      return evidence ? sc : w;
    case S.s4phrase:
      return wallet ? sc : null; // no phrase stored to refuse
    case S.s4other:
      if (h == H.h0) return null;
      if (f != F.file) return sc;
      // The records that read prove the store open: with its phrase, the wallet; with none, no wallet.
      return wallet ? (shows: Shows.a, degraded: true) : (shows: Shows.w, degraded: true);
  }
}

SubswapRecord rec(String id, SubState state, {String preimage = ''}) => SubswapRecord(
      id: id,
      buy: true,
      state: state,
      asset: 'aa11bb22',
      assetAtoms: BigInt.from(1000),
      btcSats: BigInt.from(50000),
      offerId: 'offer-$id',
      makerPubkey: '02deadbeef',
      hashHex: 'ab' * 32,
      preimageHex: preimage,
      legTxid: 'ef' * 32,
      legVout: 0,
      seqLocktime: 999999,
      makerRefundPub: '02${'11' * 32}',
    );

/// An order as earlier versions stored it: no id, no file copy.
Map<String, dynamic> oldOrder() => {
      'covTxid': 'c0' * 32,
      'covVout': 0,
      'pay': 'aa' * 32,
      'receive': 'bb' * 32,
      'sellAtoms': '1000',
      'recvAtoms': '2000',
      'makerIndex': 7,
      'covenantSpkHex': '5120${'cc' * 32}',
      'preparedJson': jsonEncode({'maker_recv_address': ownMakerAddress}),
      'expiryLocktime': 5,
      'posted': true,
      'createdMs': 1,
    };

/// The test wallet's maker address for index 7 (set once the core is loaded).
var ownMakerAddress = '';

late AndroidFssSim sim;
late MemMirror mirror;
late Directory support;
var fileMode = F.file;
late MemMirror keptFiles;

/// The phone's boot id (a restart gives a new one), and whether the app closed itself.
var boot = 'i1:b1';
var exited = false;

/// The live submarine record an earlier version kept in its mirror (still in progress). Written
/// before owners were recorded, it is the test wallet's by the key in its redeem script.
final liveRec = (rec('live', SubState.claiming, preimage: 'cd' * 32)..legRedeem = ownRedeem).toJson();

/// A redeem script holding the test wallet's claim key (set once the core is loaded).
var ownRedeem = '';

final _hostLib = Platform.environment['AMBRA_CORE_LIB'] ?? '../ambra_core/target/debug/libambra_core.so';

/// What an earlier version leaves for [h]: secure entries, file copies, preferences, scan stores.
Map<String, Object> seed(H h) {
  final prefs = <String, Object>{};
  if (h == H.h0) return prefs;
  prefs['ambra.shell.tab'] = 0; // every earlier install wrote something outside the secure store
  // The encrypted copy: a finished record (deleted only from the plain copy), the live one, an old
  // single-record buy, a node choice, an order with no id.
  sim.enc['ambra.subswaps'] = jsonEncode([(rec('done1', SubState.claiming)..legRedeem = ownRedeem).toJson(), liveRec]);
  mirror.files['ambra.subswaps'] = jsonEncode([liveRec]);
  sim.enc['ambra.subswap.active'] = jsonEncode(rec('legacy', SubState.claiming).toJson()..remove('id'));
  sim.enc['ambra.node.origin'] = 'https://old-node.example';
  sim.enc['ambra.dex.placed'] = jsonEncode([oldOrder()]);
  sim.enc['ambra.sites.default'] = '[{"pairing":1}]';
  final wallet = h == H.h1 || h == H.h2 || h == H.h3;
  if (wallet) sim.enc['ambra.mnemonic'] = kTestPhrase;
  final scan = Directory('${support.path}/liquid-testnet/enc_cache/w1')..createSync(recursive: true);
  switch (h) {
    case H.h2:
      prefs['ambra.cache.balances'] = '[]';
    case H.h3:
      prefs[kWalletPresentKey.name] = true;
    case H.h4a:
      prefs[kWalletPresentKey.name] = false;
      prefs['ambra.cache.balances'] = '[]'; // a sync that finished after Remove
    case H.h4b:
      File('${scan.path}/000000000000').writeAsStringSync('update');
    default:
      break;
  }
  return prefs;
}

void applyS(S s) {
  switch (s) {
    case S.s1:
      break;
    case S.s2:
      sim.enc.clear();
      sim.plain.clear();
    case S.s3:
      sim.restartEngine(fail: true);
    case S.s4phrase:
      sim.refuse.add('ambra.mnemonic');
    case S.s4other:
      sim.enc['ambra.xrswaps'] = '[]';
      sim.refuse.add('ambra.xrswaps');
  }
}

/// One start of the app, as `main` runs it (without the node and currency loads, which need the core).
Future<Shows> start() async {
  SecureSession.reset();
  await WalletRepository.instance.load();
  try {
    await UnreadableLists.checkAtStart();
    await oneModeUpgrade();
    await stampOwners();
  } catch (_) {
    SecureSession.upgradeFailed = true;
  }
  final r = WalletRepository.instance;
  return r.storageUnavailable ? Shows.sc : (r.hasWallet ? Shows.a : Shows.w);
}

Future<bool> done() async => (await SharedPreferences.getInstance()).getBool(kOneModeUpgradedKey.name) == true;

Future<void> setUpPhone(H h) async {
  sim = AndroidFssSim()..install();
  mirror = MemMirror();
  TradeListStore.mirror = mirror;
  support = Directory.systemTemp.createTempSync('ambra-support-');
  final made = support;
  addTearDown(() {
    if (made.existsSync()) made.deleteSync(recursive: true);
  });
  WalletRepository.supportDir = () async => support.path;
  keptFiles = MemMirror();
  TradeListStore.kept = keptFiles;
  boot = 'i1:b1';
  exited = false;
  FailureLedger.bootMarker = () async => boot;
  WalletRepository.exitApp = () => exited = true;
  StoreFile.path = () async {
    final xml = File('${support.path}/FlutterSecureStorage.xml');
    switch (fileMode) {
      case F.file:
        xml.writeAsStringSync(sim.toXml());
      case F.missing:
        if (xml.existsSync()) xml.deleteSync();
      case F.malformed:
        xml.writeAsStringSync('<map><string name="half');
    }
    return xml.path;
  };
  SharedPreferences.setMockInitialValues(seed(h));
}

/// Every id in the live list and the found-again list of the submarine swaps.
Future<List<String>> submarineIds() async => [
      for (final r in await SubswapStore.loadAll()) r.id,
      for (final f in await FoundAgainStore.all()) if (f.listKey == kSubswapsKey) f.id,
    ];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // Whose an earlier version's record is can be told only from the keys in it, derived by the core.
  setUpAll(() async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(_hostLib));
    ownRedeem = '21${(await core.xchainSeqClaimPubkey(mnemonic: kTestPhrase)).toLowerCase()}ac';
    ownMakerAddress = (await core.covenantMakerAddress(mnemonic: kTestPhrase, index: 7)).address;
  });
  tearDown(() {
    debugUpgradeAfterWrite = null;
    SecureSession.reset();
  });

  group('every cell', () {
    for (final f in F.values) {
    for (final s in S.values) {
      for (final h in H.values) {
        final cell = expected(s, h, f);
        if (cell == null) continue;
        test('${f.name}: ${s.name} x ${h.name}: shows ${cell.shows.name}, ${cell.degraded ? 'degraded' : 'healthy'}', () async {
          fileMode = f;
          await setUpPhone(h);
          applyS(s);
          final readsBefore = sim.reads.length;
          final shows = await start();
          expect(shows, cell.shows);
          expect(SecureSession.degraded, cell.degraded);
          expect(await done(), isFalse, reason: 'never marked done in the start that sorted');
          if (cell.degraded) {
            // No automatic resume reads anything.
            final n = sim.reads.length;
            await SubswapService.resume();
            expect(sim.reads.length, n, reason: 'a degraded session drives nothing by itself');
            // Where nothing proved the store open, the upgrade writes nothing.
            if (!SecureSession.canWrite) expect(sim.enc.containsKey(kOneModeCheckKey.name), isFalse);
            if (SecureSession.state == SecureState.unavailable) {
              // The store did not open: nothing the upgrade covers is written.
              await expectLater(
                  TradeListStore(listKey: kSubswapsKey, legacyKey: kSubswapOldKey).upsert({'id': 'new'}),
                  throwsA(isA<SecureStoreUnavailable>()));
              await expectLater(PlacedOrders.put(PlacedCovenant.fromJson({...oldOrder(), 'covenantSpkHex': 'dd'})),
                  throwsA(isA<SecureStoreUnavailable>()));
            }
          }
          expect(sim.reads.length, greaterThan(readsBefore));
          if (cell.degraded && SecureSession.state == SecureState.unavailable) {
            // The store did not open: nothing at all is written to it, by any path.
            await expectLater(kSecureStorage.write(key: kRefCurrencyKey, value: 'v'), throwsA(isA<SecureStoreUnavailable>()));
            await expectLater(WalletRepository.instance.persistNewWallet('another phrase'), throwsA(isA<SecureStoreUnavailable>()));
          }
          if (s == S.s1 && !cell.degraded && h != H.h0) {
            // Sorted: the finished record and the old key set aside, the live one kept, the node dropped.
            expect((await SubswapStore.loadAll()).map((r) => r.id), ['live']);
            expect((await FoundAgainStore.all()).map((f) => f.id).toSet(), {'done1', 'legacy-ambra.subswap.active'});
            expect(sim.enc.containsKey('ambra.node.origin'), isFalse);
            expect(sim.enc[kOneModeCheckKey.name], kOneModeCheckValue);
            // The next start finds the check and sets the flag, and changes nothing else.
            final before = Map.of(sim.enc);
            await start();
            expect(await done(), isTrue);
            expect(sim.enc, before);
          }
          if (s == S.s3 && cell.degraded) {
            // The next start, healthy, sorts as S1 does.
            sim.restartEngine();
            final next = expected(S.s1, h, f)!;
            expect(await start(), next.shows);
            if (!next.degraded) {
              expect((await FoundAgainStore.all()).where((x) => x.listKey == kSubswapsKey).map((x) => x.id).toSet(),
                  {'done1', 'legacy-ambra.subswap.active'});
            }
          }
        });
      }
    }
    }
  });

  group('the store opened, by precedence', () {
    setUp(() => fileMode = F.file);
    test('after the upgrade: a check value that does not read back means the store did not open', () async {
      for (final h in [H.h3, H.h4a]) {
        await setUpPhone(h);
        await start();
        await start();
        expect(await done(), isTrue);
        sim.restartEngine(fail: true);
        expect(await start(), Shows.sc, reason: h.name);
        expect(SecureSession.state, SecureState.unavailable, reason: h.name);
      }
    });
    test('a value proves the store open only where the plugin\'s file holds no plain entry of its key', () async {
      await setUpPhone(H.h3);
      // A file with a plain entry under every key the plugin returns, with encrypted entries too; and
      // then the same file without the one under [free].
      String? free;
      StoreFile.path = () async {
        final x = File('${support.path}/plain-twins.xml');
        const prefix = StoreFile.keyPrefix;
        x.writeAsStringSync('<map>${[for (final k in sim.enc.keys) if (k != free) '<string name="${prefix}_$k">v</string>'].join()}'
            '<string name="QUJDREVGR0hJSktMTU5PUFFSU1RVVg">v</string></map>');
        return x.path;
      };
      expect(await start(), Shows.sc, reason: 'every value read may be the plain store\'s');
      expect(SecureSession.canWrite, isFalse);
      free = kMnemonicKey.name;
      expect(await start(), Shows.a, reason: 'the phrase read back with no plain entry');
      sim.enc.remove('ambra.mnemonic');
      sim.enc[kOneModeCheckKey.name] = kOneModeCheckValue;
      free = kOneModeCheckKey.name;
      expect(await start(), Shows.w, reason: 'the check value read back with no plain entry, and no phrase');
      expect(SecureSession.state, SecureState.healthy);
    });
  });

  group('a kill after every write of the upgrade', () {
    for (final h in [H.h1, H.h2, H.h3, H.h4a, H.h4b]) {
      test('${h.name}: every kill point, then starts until done', () async {
        // How many writes a clean run makes.
        await setUpPhone(h);
        final writes = <String>[];
        debugUpgradeAfterWrite = (w) async => writes.add(w);
        await start();
        debugUpgradeAfterWrite = null;
        expect(writes.last, 'check');
        expect(writes.length, greaterThan(8));
        for (var k = 1; k <= writes.length; k++) {
          await setUpPhone(h);
          var n = 0;
          debugUpgradeAfterWrite = (w) async {
            if (++n == k) throw StateError('killed after $w');
          };
          await start(); // the kill: caught as main catches it
          expect(await done(), isFalse, reason: 'kill $k');
          debugUpgradeAfterWrite = null;
          var starts = 0;
          while (!await done()) {
            expect(++starts, lessThan(4), reason: 'kill $k: the upgrade must finish');
            sim.restartEngine();
            await start();
          }
          // Nothing lost, nothing doubled, the live list is the mirror's, the node choice is gone.
          final ids = await submarineIds();
          expect(ids.toSet(), {'live', 'done1', 'legacy-ambra.subswap.active'}, reason: 'kill $k');
          expect(ids.length, 3, reason: 'kill $k: nothing doubled');
          expect((await SubswapStore.loadAll()).map((r) => r.id), ['live'], reason: 'kill $k');
          expect(sim.enc.containsKey('ambra.node.origin'), isFalse, reason: 'kill $k');
          expect((await SharedPreferences.getInstance()).getBool(kNodeResetByUpdateKey.name), isTrue, reason: 'kill $k');
          final orders = await PlacedOrders.list();
          expect(orders.map((o) => o.id), ['5120${'cc' * 32}'], reason: 'kill $k');
          expect(jsonDecode(mirror.files['ambra.dex.placed']!), hasLength(1), reason: 'kill $k');
          expect(await SecureMarkers.says('ambra.sites.default'), isTrue, reason: 'kill $k');
        }
      });
    }
  });

  group('upgrade states', () {
    test('checked: the next start sets the flag and sorts nothing again', () async {
      await setUpPhone(H.h3);
      sim.enc[kOneModeCheckKey.name] = kOneModeCheckValue;
      final before = Map.of(sim.enc);
      await start();
      expect(await done(), isTrue);
      // Nothing sorted again; the live records only gain their owner.
      expect(sim.enc.map((k, v) => MapEntry(k, v.replaceAll(RegExp(r',"wfp":"[0-9a-f]+"'), ''))), before,
          reason: 'the steps are not run again');
    });

    test('done: only the check value is read (done without it is not done); nothing is sorted again', () async {
      await setUpPhone(H.h3);
      await start();
      await start();
      expect(await done(), isTrue);
      final before = Map.of(sim.enc);
      sim.reads.clear();
      await start();
      expect(sim.reads.where((k) => k.endsWith('.foundAgain')), isEmpty);
      expect(sim.reads, contains(kOneModeCheckKey.name));
      expect(sim.enc, before);
    });

    test('a first install: never marked done while the store is empty; its own data is never sorted', () async {
      await setUpPhone(H.h0);
      await start();
      expect(await done(), isFalse);
      // The person creates a wallet, sets a node and trades in the first session.
      await WalletRepository.instance.persistNewWallet('fresh phrase');
      await kSecureStorage.write(key: kNodeOriginKey, value: 'http://my-node');
      await TradeListStore(listKey: kSubswapsKey, legacyKey: kSubswapOldKey).upsert(liveRec);
      mirror.files.remove('ambra.subswaps'); // even a lost file copy changes nothing
      await start();
      await start();
      expect(await done(), isTrue);
      expect(await kSecureStorage.read(key: kNodeOriginKey), 'http://my-node');
      expect((await SubswapStore.loadAll()).map((r) => r.id), ['live']);
      expect(await FoundAgainStore.all(), isEmpty);
    });
  });

  group('across starts', () {
    setUp(() => fileMode = F.file);

    test('only the phrase cannot be read: no Set up again across a restart; a restore writes over it; records stay', () async {
      await setUpPhone(H.h3);
      SharedPreferences.setMockInitialValues(seed(H.h3));
      await start();
      await start();
      expect(await done(), isTrue);
      final records = sim.enc['ambra.subswaps'];
      sim.refuse.add('ambra.mnemonic');
      for (var n = 1; n <= 3; n++) {
        if (n == 3) boot = 'i1:b2'; // the phone restarted
        expect(await start(), Shows.sc, reason: 'start $n');
        expect(WalletRepository.instance.phraseUnreadable, isTrue, reason: 'start $n');
        expect(WalletRepository.instance.canSetUpAgain, isFalse, reason: 'start $n');
      }
      // The person restores: the phrase they type is written over the one that could not be read.
      await WalletRepository.instance.persistNewWallet(kTestPhrase);
      expect(sim.enc['ambra.mnemonic'], kTestPhrase);
      expect(sim.enc['ambra.subswaps'], records, reason: 'nothing was set aside');
      expect(keptFiles.files, isEmpty);
      expect(await start(), Shows.a);
    });

    test('the store did not open and nothing in it reads: Set up again after a restart; nothing is written', () async {
      await setUpPhone(H.h3);
      SharedPreferences.setMockInitialValues(seed(H.h3));
      await start();
      await start();
      sim.refuse.addAll(sim.enc.keys);
      for (var n = 1; n <= 3; n++) {
        if (n == 3) boot = 'i1:b2';
        expect(await start(), Shows.sc, reason: 'start $n');
        expect(WalletRepository.instance.phraseUnreadable, isFalse);
        expect(WalletRepository.instance.canSetUpAgain, n == 3, reason: 'start $n');
        // A refused read without proof that the store opened may be the plugin's plain fallback.
        expect(SecureSession.canWrite, isFalse, reason: 'start $n');
      }
      await expectLater(WalletRepository.instance.persistNewWallet(kTestPhrase), throwsA(isA<SecureStoreUnavailable>()));
    });

    // Only the phrase refused, and the only other value that reads is a channel move or the
    // cross-chain swap, with or without the check value. Neither has a plain entry, so it was read from
    // the encrypted store: the store opened, and only the phrase is lost to this session.
    for (final only in [kChannelMovesKey, kCrossChainKey]) {
      for (final check in [false, true]) {
        test('only the phrase refused, and $only reads beside it ${check ? 'with' : 'without'} the check value: '
            'Restore, never Set up again; the record stays where it is', () async {
          await setUpPhone(H.h0);
          SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true});
          sim.enc['ambra.mnemonic'] = kTestPhrase;
          if (check) sim.enc[kOneModeCheckKey.name] = kOneModeCheckValue;
          sim.enc[only.name] = only == kChannelMovesKey
              ? jsonEncode([{'id': 'move:x', 'chain': 'btc', 'ticker': 'BTC', 'amountAtoms': '1', 'nodeKey': 'btc:x', 'startedMs': 1}])
              : jsonEncode({'step': 'btcLocked', 'hashHex': 'aa' * 32, 'btcRefundPub': '02aa'});
          sim.refuse.add('ambra.mnemonic');
          for (var n = 1; n <= 3; n++) {
            if (n == 3) boot = 'i1:b2'; // the phone restarted
            final before = sim.enc[only.name];
            expect(await start(), Shows.sc, reason: 'start $n');
            expect(WalletRepository.instance.phraseUnreadable, isTrue, reason: 'start $n');
            expect(WalletRepository.instance.canSetUpAgain, isFalse, reason: 'start $n');
            expect(SecureSession.canWrite, isTrue, reason: 'start $n');
            expect(sim.enc[only.name], before, reason: 'start $n: kept where it is, not sorted before the restore');
          }
          await WalletRepository.instance.persistNewWallet(kTestPhrase);
          expect(sim.enc['ambra.mnemonic'], kTestPhrase, reason: 'written over the refused phrase');
          expect(sim.plain, isEmpty);
          // Kept: where it is, or, as one Ambra cannot tell is the restored wallet's, listed on the Swap tab.
          final listed = (await FoundAgainStore.all()).any((f) => f.listKey == only);
          expect(sim.enc[only.name] != null || listed, isTrue);
        });
      }
    }

    test('a store that fell back to plain mode, with an old plain value that cannot be read: restart, then '
        'Set up again; no restore is offered or written', () async {
      // The first start after the update, the keystore key gone: the encrypted store does not open, the
      // plugin reads its plain mode, and a value the earlier version left there throws with the key.
      await setUpPhone(H.h0);
      SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true});
      sim.enc['ambra.mnemonic'] = kTestPhrase;
      sim.enc['ambra.subasset.sells'] = jsonEncode([{'id': 'sale1', 'step': 'claiming', 'asset': 'aa', 'wfp': kTestWalletFp}]);
      sim.plain['ambra.refccy'] = 'EUR';
      sim.refuse.add('ambra.refccy');
      for (var n = 1; n <= 3; n++) {
        if (n == 3) boot = 'i1:b2';
        sim.restartEngine(fail: true);
        expect(await start(), Shows.sc, reason: 'start $n');
        expect(SecureSession.state, SecureState.refused, reason: 'start $n');
        expect(WalletRepository.instance.phraseUnreadable, isFalse, reason: 'start $n: no proof the store opened');
        expect(SecureSession.canWrite, isFalse, reason: 'start $n');
        expect(WalletRepository.instance.canSetUpAgain, n == 3, reason: 'start $n');
      }
      await expectLater(WalletRepository.instance.persistNewWallet(kTestPhrase), throwsA(isA<SecureStoreUnavailable>()));
      expect(sim.plain.containsKey('ambra.mnemonic'), isFalse, reason: 'no phrase written into the plain store');
      expect(sim.enc['ambra.subasset.sells'], contains('sale1'), reason: 'the sale is still where the store keeps it');
    });

    test('a limit: only the phrase refused and only the per-wallet site pairings read: Set up again after a boot', () async {
      // The pairings' key is named by the wallet's fingerprint, which only the phrase gives, and the
      // plugin refuses to list its keys while one value cannot be read: no read can name it, nothing
      // proves the store open, and this phone is treated as one whose store did not open.
      await setUpPhone(H.h0);
      final sites = 'ambra.sites.$kTestWalletFp';
      SharedPreferences.setMockInitialValues({kWalletPresentKey.name: true});
      sim.enc['ambra.mnemonic'] = kTestPhrase;
      sim.enc[sites] = '[{"pairing":1}]';
      sim.refuse.add('ambra.mnemonic');
      for (var n = 1; n <= 3; n++) {
        if (n == 3) boot = 'i1:b2';
        expect(await start(), Shows.sc, reason: 'start $n');
        expect(WalletRepository.instance.canSetUpAgain, n == 3, reason: 'start $n');
      }
    });


    test('with no wallet open, no store writes a record', () async {
      await setUpPhone(H.h0);
      SecureSession.walletFp = null;
      final store = TradeListStore(listKey: kSubswapsKey, legacyKey: kSubswapOldKey);
      await expectLater(store.upsert(rec('none', SubState.starting).toJson()), throwsA(isA<StateError>()));
      await expectLater(ChannelMoveStore.put(ChannelMove(id: 'move:n', chain: 'btc', asset: null, ticker: 'BTC',
          amountAtoms: '1', nodeKey: 'n', pollPath: null, startedMs: 1)), throwsA(isA<StateError>()));
      expect(sim.enc.containsKey('ambra.subswaps'), isFalse);
      expect(sim.enc.containsKey(kChannelMovesKey.name), isFalse);
    });

    test('a start with no wallet has no wallet open', () async {
      for (final h in [H.h0, H.h4a]) {
        await setUpPhone(h);
        SharedPreferences.setMockInitialValues(seed(h));
        SecureSession.walletFp = kTestWalletFp; // as the test harness opens one before every test
        expect(await start(), Shows.w, reason: '$h');
        expect(SecureSession.walletFp, isNull, reason: '$h: nothing reads, so no wallet is open');
      }
      await setUpPhone(H.h3);
      SharedPreferences.setMockInitialValues(seed(H.h3));
      await start();
      await WalletRepository.instance.removeWallet();
      expect(SecureSession.walletFp, isNull, reason: 'a removed wallet');
      expect(await start(), Shows.w);
      expect(SecureSession.walletFp, isNull);
    });

    Future<void> faultAcrossARestart() async {
      for (var n = 1; n <= 3; n++) {
        if (n == 3) boot = 'i1:b2'; // the phone restarted
        sim.restartEngine(fail: true);
        expect(await start(), Shows.sc, reason: 'start $n');
        // Two app starts in one boot do not earn it: only a phone restart that did not help does.
        expect(WalletRepository.instance.canSetUpAgain, n == 3, reason: 'start $n');
      }
    }

    Future<void> setUpAgainAndReopen() async {
      await WalletRepository.instance.setUpAgain();
      expect(exited, isTrue, reason: 'the app closes itself inside the step');
      sim.enc.clear(); // the next process: the plugin opens a new, empty store
      sim.plain.clear();
      sim.restartEngine();
      expect(await start(), Shows.w);
      expect(SecureSession.state, SecureState.healthy);
    }

    test('S3 at every start: restart the phone first; set up again; the kept trade resumed by a tap', () async {
      await setUpPhone(H.h3);
      await start();
      await start();
      await TradeListStore(listKey: kSubswapsKey, legacyKey: kSubswapOldKey).upsert(liveRec);
      expect(jsonDecode(mirror.files['ambra.subswaps']!).first['wfp'], isNotNull, reason: 'the owner is written in');
      await faultAcrossARestart();
      await setUpAgainAndReopen();
      expect(support.listSync().whereType<File>().where((f) => f.path.contains('FlutterSecureStorage.xml.set-aside-')), hasLength(1));
      expect(mirror.files.containsKey('ambra.subswaps'), isFalse, reason: 'the copy is set aside, not left to be adopted');
      expect(keptFiles.files['ambra.subswaps'], contains('"id":"live"'));
      // Restore from the same phrase: nothing is adopted by itself.
      await WalletRepository.instance.persistNewWallet(kTestPhrase);
      expect(await SubswapStore.loadAll(), isEmpty);
      final f = (await FoundAgainStore.all(phrase: kTestPhrase)).singleWhere((x) => x.id == 'live');
      expect(f.owned, isTrue);
      expect(f.kept, isTrue);
      await FoundAgainStore.restore(f, phrase: kTestPhrase);
      expect((await SubswapStore.loadAll()).map((r) => r.id), ['live']);
      expect(keptFiles.files.containsKey('ambra.subswaps'), isFalse);
    });

    test('set up again, the wrong phrase, then the right one: the trade is resumed by a tap', () async {
      await setUpPhone(H.h3);
      await start();
      await start();
      await TradeListStore(listKey: kSubswapsKey, legacyKey: kSubswapOldKey).upsert(liveRec);
      await faultAcrossARestart();
      await setUpAgainAndReopen();
      await WalletRepository.instance.persistNewWallet('another phrase');
      var f = (await FoundAgainStore.all(phrase: 'another phrase')).singleWhere((x) => x.id == 'live');
      expect(f.owned, isFalse);
      await expectLater(FoundAgainStore.restore(f, phrase: 'another phrase'), throwsA(isA<StateError>()));
      expect(await SubswapStore.loadAll(), isEmpty);
      await WalletRepository.instance.removeWallet();
      await WalletRepository.instance.persistNewWallet(kTestPhrase);
      f = (await FoundAgainStore.all(phrase: kTestPhrase)).singleWhere((x) => x.id == 'live');
      expect(f.owned, isTrue);
      await FoundAgainStore.restore(f, phrase: kTestPhrase);
      expect((await SubswapStore.loadAll()).map((r) => r.id), ['live']);
    });

    test('updated straight into the fault, no fingerprint: another phrase cannot take the kept trade', () async {
      await setUpPhone(H.h3);
      sim.enc['ambra.subswaps'] = jsonEncode([liveRec]); // written by an earlier version: no owner
      mirror.files['ambra.subswaps'] = sim.enc['ambra.subswaps']!;
      await faultAcrossARestart();
      await setUpAgainAndReopen();
      await WalletRepository.instance.persistNewWallet('another phrase');
      expect(await SubswapStore.loadAll(), isEmpty, reason: 'nothing adopted');
      final f = (await FoundAgainStore.all(phrase: 'another phrase')).singleWhere((x) => x.id == 'live');
      expect(f.owned, isFalse, reason: 'no key in it derives from this phrase');
    });

    test('set up again clears every preference the secure layer keeps, so channel recovery runs', () async {
      await setUpPhone(H.h3);
      await start();
      await start();
      await ChannelMoveStore.put(ChannelMove(
          id: 'move:n1', chain: 'btc', asset: null, ticker: 'BTC', amountAtoms: '5000', nodeKey: 'n1', pollPath: null, startedMs: 1));
      await faultAcrossARestart();
      await setUpAgainAndReopen();
      final prefs = await SharedPreferences.getInstance();
      // Everything is cleared but the wallet marker, which now says no wallet is here.
      expect(
          prefs.getKeys().where((k) =>
              kSecureLayerPrefixes.any(k.startsWith) && !k.startsWith('ambra.storage.failures') && k != kWalletPresentKey.name),
          isEmpty);
      expect(prefs.getBool(kWalletPresentKey.name), isFalse);
      await WalletRepository.instance.persistNewWallet(kTestPhrase);
      expect(await ChannelMoveStore.list(), isEmpty, reason: 'no stale marker blocks the list');

      // Node recovery, through a fake node: this wallet's BTC node holds a deposit that never became
      // a channel. Recovery attaches the device, records the move, opens the channel, and clears it.
      final btcNode = ownNodeKeyForBtc(kTestPhrase);
      final attached = <String>[];
      final opened = <Map<String, dynamic>>[];
      ChannelMoveService.lightningConfigured = () => true;
      ChannelMoveService.connect = (m, chain, asset) async {
        expect(m, kTestPhrase);
        attached.add(chain);
        return chain == 'btc' ? btcNode : ownNodeKeyForAsset(m, asset!);
      };
      LspClient.client = MockClient((r) async {
        if (r.url.path.endsWith('/node/onchain')) {
          if (r.url.queryParameters['node'] != btcNode) return http.Response('{}', 404);
          return http.Response(
              jsonEncode({'node_up': true, 'onchain_msat': 5000000, 'channels': 0, 'channel_states': []}), 200);
        }
        if (r.url.path.endsWith('/channel/open') && r.method == 'POST') {
          opened.add(jsonDecode(r.body) as Map<String, dynamic>);
          return http.Response(jsonEncode({'job_id': 'j1', 'poll': '/channel/open/j1', 'status': 'active'}), 200);
        }
        return http.Response('{}', 404);
      });
      addTearDown(() {
        ChannelMoveService.lightningConfigured = () => LightningService.instance.configured;
        ChannelMoveService.connect =
            (m, chain, asset) => LightningService.instance.connectNode(m, chain: chain, asset: asset);
        LspClient.client = http.Client();
      });
      await ChannelMoveService.recoverFromNodes();
      expect(attached, contains('btc'));
      expect(opened, [
        {'chain': 'btc', 'amount': 5000, 'node': btcNode},
      ]);
      expect(await ChannelMoveStore.list(), isEmpty, reason: 'the channel is active, so the move is done');
    });

    test('every preference the secure layer writes is one set up again clears', () async {
      await setUpPhone(H.h3);
      final seeded = (await SharedPreferences.getInstance()).getKeys().toSet();
      // Every flow of the secure layer: starts, the upgrade (a node notice), markers, a store that
      // fails across a restart, a wallet removed and restored, a list that cannot be read.
      await start();
      await start();
      await PlacedOrders.put(PlacedCovenant.fromJson({...oldOrder(), 'covenantSpkHex': 'ee'}));
      await ChannelMoveStore.put(ChannelMove(
          id: 'move:n2', chain: 'btc', asset: null, ticker: 'BTC', amountAtoms: '5', nodeKey: 'n2', pollPath: null, startedMs: 1));
      sim.refuse.add('ambra.bridges');
      sim.enc['ambra.bridges'] = '[]';
      await start();
      sim.refuse.clear();
      await WalletRepository.instance.removeWallet();
      await WalletRepository.instance.persistNewWallet(kTestPhrase);
      await faultAcrossARestart();
      final written = (await SharedPreferences.getInstance()).getKeys().difference(seeded);
      expect(written, isNotEmpty);
      expect(written.where((k) => !kSecureLayerPrefixes.any(k.startsWith)), isEmpty,
          reason: 'a preference the secure layer keeps must start with a prefix that set up again clears');
      await setUpAgainAndReopen();
      expect((await SharedPreferences.getInstance()).getKeys().intersection(written).where((k) => !k.startsWith('ambra.storage.failures')),
          isEmpty);
    });

    test('the person\'s Resume drives only the record opened', () async {
      await setUpPhone(H.h3);
      await start();
      await start();
      final settled = rec('a', SubState.settled).toJson();
      final other = rec('b', SubState.settled).toJson();
      final store = TradeListStore(listKey: kSubswapsKey, legacyKey: kSubswapOldKey);
      await store.upsert(settled);
      await store.upsert(other);
      await SubswapService.resume(byPerson: true, onlyId: 'a');
      expect((await SubswapStore.loadAll()).map((r) => r.id), contains('b'), reason: 'b was not driven');
      expect((await SubswapStore.loadAll()).map((r) => r.id), isNot(contains('a')), reason: 'a was driven (a settled record is cleared)');
    });

    test('no resume drives a live record another wallet wrote', () async {
      await setUpPhone(H.h3);
      await start();
      await start();
      final store = TradeListStore(listKey: kSubswapsKey, legacyKey: kSubswapOldKey);
      await store.upsert(rec('mine', SubState.settled).toJson());
      await store.upsert({...rec('theirs', SubState.settled).toJson(), 'wfp': HiddenAssets.fingerprintOf('legal winner thank year wave sausage worth useful legal winner thank yellow')});
      await SubswapService.resume();
      await SubswapService.resume(byPerson: true, onlyId: 'theirs');
      final left = (await SubswapStore.loadAll()).map((r) => r.id);
      expect(left, isNot(contains('mine')), reason: 'this wallet\'s settled record was driven, and cleared');
      expect(left, contains('theirs'), reason: 'the other wallet\'s was not driven');
    });

    test('a start whose only sign is the file (no wallet) counts like any failed start: Set up again at the '
        'second boot', () async {
      // The plugin's own move into the encrypted store is written by the process that made it; a later
      // process finds it on disk or not at all, and the settle covers the start that made it.
      StoreFile.settle = const Duration(milliseconds: 1);
      await setUpPhone(H.h0);
      SharedPreferences.setMockInitialValues({kWalletPresentKey.name: false});
      sim.enc['ambra.node.origin'] = 'https://a.example';
      sim.restartEngine(fail: true); // what the file shows: encrypted entries, nothing returned
      for (var n = 1; n <= 3; n++) {
        if (n == 3) boot = 'i1:b2';
        expect(await start(), Shows.sc, reason: 'start $n');
        expect(WalletRepository.instance.canSetUpAgain, n == 3, reason: 'start $n');
        expect(SecureSession.canWrite, isFalse, reason: 'start $n');
      }
    });

    test('a list refused at every start: it is not driven or written; the other lists work as built', () async {
      await setUpPhone(H.h3);
      await start();
      await start();
      final newer = jsonEncode([{...liveRec, 'rev': 7}]);
      sim.enc['ambra.subswaps'] = newer; // claiming, with the preimage
      mirror.files['ambra.subswaps'] = jsonEncode([{...liveRec, 'rev': 6, 'state': 'paying', 'preimageHex': ''}]);
      sim.refuse.add('ambra.subswaps');
      sim.enc['ambra.subasset.sells'] = jsonEncode([{'id': 's1', 'step': 'paying', 'rev': 1}]);
      for (var n = 1; n <= 3; n++) {
        expect(await start(), Shows.a, reason: 'start $n');
        expect(SecureSession.unreadable, contains('ambra.subswaps'));
        expect(SecureSession.degraded, isFalse, reason: 'the lists that read are unaffected');
        // Neither the person nor anything automatic drives it, and its older copy is not written back.
        try {
          await SubswapService.resume(byPerson: true);
        } catch (_) {}
        try {
          await SubswapService.resume();
        } catch (_) {}
        expect(sim.enc['ambra.subswaps'], newer);
        expect(jsonDecode(mirror.files['ambra.subswaps']!).single['rev'], 6);
        await expectLater(
            TradeListStore(listKey: kSubswapsKey, legacyKey: kSubswapOldKey).upsert({'id': 'x'}),
            throwsA(isA<SecureStoreUnavailable>().having((e) => e.unreadable, 'unreadable', isTrue)));
      }
      // The value itself is never written over or deleted this session, and the list is not served
      // from its older copy.
      await expectLater(kSecureStorage.write(key: kSubswapsKey, value: '[]'), throwsA(isA<SecureStoreUnavailable>()));
      await expectLater(kSecureStorage.delete(key: kSubswapsKey), throwsA(isA<SecureStoreUnavailable>()));
      await expectLater(TradeListStore(listKey: kSubswapsKey, legacyKey: kSubswapOldKey).readAll(),
          throwsA(isA<SecureStoreUnavailable>()));
      // Another list is written by the person's own claim as built.
      await TradeListStore(listKey: kSubSellsKey, legacyKey: kSubSellOldKey)
          .upsert({'id': 's1', 'step': 'claimed'});
      expect(sim.enc['ambra.subasset.sells'], contains('claimed'));
      // Unreadable across a phone restart: its saved copy can be used, and is set aside, not adopted.
      expect((await UnreadableLists.current()).single.earned, isFalse);
      await expectLater(UnreadableLists.useSavedCopy(kSubswapsKey), throwsA(isA<StateError>()),
          reason: 'not before a phone restart');
      boot = 'i1:b2';
      await start();
      expect((await UnreadableLists.current()).single.earned, isTrue);
      await UnreadableLists.useSavedCopy(kSubswapsKey);
      expect(sim.enc.containsKey('ambra.subswaps'), isFalse, reason: 'the value moved aside');
      expect(support.listSync().whereType<File>().where((f) => f.path.contains('.kept-ambra.subswaps-')), hasLength(1));
      expect(keptFiles.files['ambra.subswaps'], contains('"rev":6'));
      expect(await SubswapStore.loadAll(), isEmpty, reason: 'set aside, not adopted');
    });

    test('an earlier build of this pull request (its done key, no check value): sorted again, then Create after Remove', () async {
      await setUpPhone(H.h3);
      SharedPreferences.setMockInitialValues({...seed(H.h3), 'ambra.storage.oneModeUpgraded': true});
      await start();
      await start();
      expect(await done(), isTrue);
      expect(sim.enc[kOneModeCheckKey.name], kOneModeCheckValue);
      await WalletRepository.instance.removeWallet();
      for (var n = 1; n <= 2; n++) {
        expect(await start(), Shows.w, reason: 'after Remove, start $n');
      }
    });

    test('preferences kept, secure file wiped: the storage screen, and set up again after a restart', () async {
      await setUpPhone(H.h3);
      await start();
      await start();
      expect(await done(), isTrue);
      for (var n = 1; n <= 2; n++) {
        if (n == 2) boot = 'i1:b2';
        sim.enc.clear();
        sim.restartEngine();
        expect(await start(), Shows.sc, reason: 'start $n');
      }
      expect(WalletRepository.instance.canSetUpAgain, isTrue);
    });

    test('the file lagging the plugin\'s own move gives no verdict; a settled fallback does', () async {
      StoreFile.settle = const Duration(milliseconds: 10);
      final dir = Directory.systemTemp.createTempSync('ambra-lag-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final f = File('${dir.path}/FlutterSecureStorage.xml');
      const p = StoreFile.keyPrefix;
      const enc = '<string name="QUJDREVGR0hJSktMTU5PUFFSU1RVVg">v</string>';
      f.writeAsStringSync('<map>$enc<string name="${p}_ambra.node.origin">v</string></map>');
      StoreFile.path = () async {
        // The plugin's move lands while the check waits.
        Future<void>.delayed(const Duration(milliseconds: 2), () => f.writeAsStringSync('<map>$enc$enc</map>'));
        return f.path;
      };
      expect(await StoreFile.check({'ambra.node.origin'}), StoreFileVerdict.unknown);
      f.writeAsStringSync('<map>$enc<string name="${p}_ambra.node.origin">v</string></map>');
      StoreFile.path = () async => f.path; // nothing moves: a fallback
      expect(await StoreFile.check({'ambra.node.origin'}), StoreFileVerdict.didNotOpen);
    });

    test('the background job\'s engine writes nothing to the secure store', () async {
      await setUpPhone(H.h3);
      SecureSession.backgroundReadOnly = true;
      expect(await kSecureStorage.read(key: kMnemonicKey), kTestPhrase);
      await expectLater(kSecureStorage.write(key: kNodeOriginKey, value: 'x'), throwsA(isA<SecureStoreUnavailable>()));
      expect(File('lib/main.dart').readAsStringSync(), contains('SecureSession.backgroundReadOnly = true;'));
    });

    test('a kill between the secure write and the file write: the higher revision is live, the lower dropped', () async {
      await setUpPhone(H.h3);
      await start();
      await start();
      final older = {...liveRec, 'rev': 4, 'state': 'paying', 'preimageHex': ''};
      final newer = {...liveRec, 'rev': 5};
      // The secure copy a step ahead, then the file copy a step ahead.
      for (final (sec, file) in [(newer, older), (older, newer)]) {
        sim.enc['ambra.subswaps'] = jsonEncode([sec]);
        mirror.files['ambra.subswaps'] = jsonEncode([file]);
        await start();
        expect((await SubswapStore.loadAll()).single.preimageHex, 'cd' * 32);
        expect((await FoundAgainStore.all()).where((f) => f.id == 'live'), isEmpty,
            reason: 'the older version is dropped, not set aside');
        expect(sim.enc[foundAgainKey(kSubswapsKey).name] ?? '', isNot(contains('"rev":4')));
      }
    });

    test('a newer revision is live even when it holds fewer values (a dead job cleared)', () async {
      await setUpPhone(H.h3);
      await start();
      await start();
      final newer = {...liveRec, 'rev': 6, 'jobId': ''};
      final older = {...liveRec, 'rev': 5, 'jobId': 'dead-job'};
      sim.enc['ambra.subswaps'] = jsonEncode([older]);
      mirror.files['ambra.subswaps'] = jsonEncode([newer]);
      await start();
      expect((jsonDecode(sim.enc['ambra.subswaps']!) as List).single['rev'], 6);
    });

    test('every write raises the revision', () async {
      await setUpPhone(H.h3);
      await start(); // the earlier version's records are given their owner first, as on a phone
      final store = TradeListStore(listKey: kSubswapsKey, legacyKey: kSubswapOldKey);
      await store.upsert({...liveRec});
      await store.upsert({...liveRec, 'detail': 'later'});
      expect((jsonDecode(sim.enc['ambra.subswaps']!) as List).singleWhere((r) => r['id'] == 'live')['rev'], 2);
    });

    test('an earlier build of this pull request, its wallet removed before the update: Create', () async {
      await setUpPhone(H.h4a);
      SharedPreferences.setMockInitialValues({...seed(H.h4a), 'ambra.storage.oneModeUpgraded': true});
      expect(await start(), Shows.w);
      expect(SecureSession.state, SecureState.healthy);
    });

    test('a found-again record whose id is live is not listed, and Resume never replaces the live one', () async {
      await setUpPhone(H.h3);
      await start();
      await start();
      sim.enc['ambra.subswaps'] = jsonEncode([liveRec]);
      mirror.files['ambra.subswaps'] = sim.enc['ambra.subswaps']!;
      sim.enc[foundAgainKey(kSubswapsKey).name] = jsonEncode([{...liveRec, 'state': 'paying', 'preimageHex': ''}]);
      expect(await FoundAgainStore.all(), isEmpty);
      final raw = jsonDecode(sim.enc[foundAgainKey(kSubswapsKey).name]!) as List;
      await FoundAgainStore.restore(FoundAgain(listKey: kSubswapsKey, record: (raw.single as Map).cast<String, dynamic>()));
      expect((await SubswapStore.loadAll()).single.preimageHex, 'cd' * 32);
    });

    test('at the upgrade, two versions of one record from before revisions: the fuller one is live', () async {
      await setUpPhone(H.h3);
      sim.enc['ambra.subswaps'] = jsonEncode([liveRec]); // claiming, with the preimage
      mirror.files['ambra.subswaps'] = jsonEncode([{...liveRec, 'state': 'paying', 'preimageHex': ''}]);
      await start();
      expect((await SubswapStore.loadAll()).single.preimageHex, 'cd' * 32);
      expect((await FoundAgainStore.all()).where((f) => f.id == 'live'), isEmpty);
    });
  });
}
