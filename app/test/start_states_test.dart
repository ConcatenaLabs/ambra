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

import 'package:ambra/src/data/node_config.dart' show kNodeResetByUpdateKey;
import 'package:ambra/src/data/channel_move_service.dart';
import 'package:ambra/src/data/placed_orders.dart';
import 'package:ambra/src/data/secure_store.dart';
import 'package:ambra/src/data/subswap_service.dart';
import 'package:ambra/src/data/trade_slots.dart';
import 'package:ambra/src/data/wallet_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/android_fss_sim.dart';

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
      if (wallet) return (shows: Shows.a, degraded: false);
      return f == F.file || !evidence ? w : sc; // H4c: Create once the file says the store opened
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
      return wallet ? (shows: Shows.a, degraded: true) : sc; // with no phrase, the refused read is the verdict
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
      'preparedJson': '{}',
      'expiryLocktime': 5,
      'posted': true,
      'createdMs': 1,
    };

late AndroidFssSim sim;
late MemMirror mirror;
late Directory support;
var fileMode = F.file;
late MemMirror keptFiles;

/// The phone's boot id (a restart gives a new one), and whether the app closed itself.
var boot = 'boot-1';
var exited = false;

/// The live submarine record an earlier version kept in its mirror (still in progress).
final liveRec = rec('live', SubState.claiming, preimage: 'cd' * 32).toJson();

/// What an earlier version leaves for [h]: secure entries, file copies, preferences, scan stores.
Map<String, Object> seed(H h) {
  final prefs = <String, Object>{};
  if (h == H.h0) return prefs;
  prefs['ambra.shell.tab'] = 0; // every earlier install wrote something outside the secure store
  // The encrypted copy: a finished record (deleted only from the plain copy), the live one, an old
  // single-record buy, a node choice, an order with no id.
  sim.enc['ambra.subswaps'] = jsonEncode([rec('done1', SubState.claiming).toJson(), liveRec]);
  mirror.files['ambra.subswaps'] = jsonEncode([liveRec]);
  sim.enc['ambra.subswap.active'] = jsonEncode(rec('legacy', SubState.claiming).toJson()..remove('id'));
  sim.enc['ambra.node.origin'] = 'https://old-node.example';
  sim.enc['ambra.dex.placed'] = jsonEncode([oldOrder()]);
  sim.enc['ambra.sites.default'] = '[{"pairing":1}]';
  final wallet = h == H.h1 || h == H.h2 || h == H.h3;
  if (wallet) sim.enc['ambra.mnemonic'] = 'test phrase';
  final scan = Directory('${support.path}/liquid-testnet/enc_cache/w1')..createSync(recursive: true);
  switch (h) {
    case H.h2:
      prefs['ambra.cache.balances'] = '[]';
    case H.h3:
      prefs[kWalletPresentKey] = true;
    case H.h4a:
      prefs[kWalletPresentKey] = false;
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

Future<bool> done() async => (await SharedPreferences.getInstance()).getBool(kOneModeUpgradedKey) == true;

Future<void> setUpPhone(H h) async {
  sim = AndroidFssSim()..install();
  mirror = MemMirror();
  TradeListStore.mirror = mirror;
  support = Directory.systemTemp.createTempSync('ambra-support-');
  WalletRepository.supportDir = () async => support.path;
  keptFiles = MemMirror();
  TradeListStore.kept = keptFiles;
  boot = 'boot-1';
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
      for (final f in await FoundAgainStore.all()) if (f.listKey == 'ambra.subswaps') f.id,
    ];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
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
            expect(sim.enc.containsKey(kOneModeCheckKey), isFalse);
            if (SecureSession.state == SecureState.unavailable) {
              // The store did not open: nothing the upgrade covers is written.
              await expectLater(
                  TradeListStore(listKey: 'ambra.subswaps', legacyKey: 'ambra.subswap.active').upsert({'id': 'new'}),
                  throwsA(isA<SecureStoreUnavailable>()));
              await expectLater(PlacedOrders.put(PlacedCovenant.fromJson({...oldOrder(), 'covenantSpkHex': 'dd'})),
                  throwsA(isA<SecureStoreUnavailable>()));
            }
          }
          expect(sim.reads.length, greaterThan(readsBefore));
          if (cell.degraded && SecureSession.state == SecureState.unavailable) {
            // The store did not open: nothing at all is written to it, by any path.
            await expectLater(kSecureStorage.write(key: 'any', value: 'v'), throwsA(isA<SecureStoreUnavailable>()));
            await expectLater(WalletRepository.instance.persistNewWallet('another phrase'), throwsA(isA<SecureStoreUnavailable>()));
          }
          if (s == S.s1 && !cell.degraded && h != H.h0) {
            // Sorted: the finished record and the old key set aside, the live one kept, the node dropped.
            expect((await SubswapStore.loadAll()).map((r) => r.id), ['live']);
            expect((await FoundAgainStore.all()).map((f) => f.id).toSet(), {'done1', 'legacy-ambra.subswap.active'});
            expect(sim.enc.containsKey('ambra.node.origin'), isFalse);
            expect(sim.enc[kOneModeCheckKey], kOneModeCheckValue);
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
              expect((await FoundAgainStore.all()).where((x) => x.listKey == 'ambra.subswaps').map((x) => x.id).toSet(),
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
    test('a file that says "did not open" never outweighs a phrase or a check value just read', () async {
      await setUpPhone(H.h3);
      // A file whose plain names explain every key the plugin returns, with encrypted entries too.
      StoreFile.path = () async {
        final x = File('${support.path}/lying.xml');
        const prefix = StoreFile.keyPrefix;
        x.writeAsStringSync('<map>${[for (final k in sim.enc.keys) '<string name="${prefix}_$k">v</string>'].join()}'
            '<string name="QUJDREVGR0hJSktMTU5PUFFSU1RVVg">v</string></map>');
        return x.path;
      };
      expect(await start(), Shows.a, reason: 'the phrase read back');
      sim.enc.remove('ambra.mnemonic');
      sim.enc[kOneModeCheckKey] = kOneModeCheckValue;
      expect(await start(), Shows.w, reason: 'the check value read back');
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
          expect((await SharedPreferences.getInstance()).getBool(kNodeResetByUpdateKey), isTrue, reason: 'kill $k');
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
      sim.enc[kOneModeCheckKey] = kOneModeCheckValue;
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
      expect(sim.reads, contains(kOneModeCheckKey));
      expect(sim.enc, before);
    });

    test('a first install: never marked done while the store is empty; its own data is never sorted', () async {
      await setUpPhone(H.h0);
      await start();
      expect(await done(), isFalse);
      // The person creates a wallet, sets a node and trades in the first session.
      await WalletRepository.instance.persistNewWallet('fresh phrase');
      await kSecureStorage.write(key: 'ambra.node.origin', value: 'http://my-node');
      await TradeListStore(listKey: 'ambra.subswaps', legacyKey: 'ambra.subswap.active').upsert(liveRec);
      mirror.files.remove('ambra.subswaps'); // even a lost file copy changes nothing
      await start();
      await start();
      expect(await done(), isTrue);
      expect(await kSecureStorage.read(key: 'ambra.node.origin'), 'http://my-node');
      expect((await SubswapStore.loadAll()).map((r) => r.id), ['live']);
      expect(await FoundAgainStore.all(), isEmpty);
    });
  });

  group('across starts', () {
    setUp(() => fileMode = F.file);

    Future<void> faultAcrossARestart() async {
      for (var n = 1; n <= 3; n++) {
        if (n == 3) boot = 'boot-2'; // the phone restarted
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
      await TradeListStore(listKey: 'ambra.subswaps', legacyKey: 'ambra.subswap.active').upsert(liveRec);
      expect(jsonDecode(mirror.files['ambra.subswaps']!).first['wfp'], isNotNull, reason: 'the owner is written in');
      await faultAcrossARestart();
      await setUpAgainAndReopen();
      expect(support.listSync().whereType<File>().where((f) => f.path.contains('FlutterSecureStorage.xml.set-aside-')), hasLength(1));
      expect(mirror.files.containsKey('ambra.subswaps'), isFalse, reason: 'the copy is set aside, not left to be adopted');
      expect(keptFiles.files['ambra.subswaps'], contains('"id":"live"'));
      // Restore from the same phrase: nothing is adopted by itself.
      await WalletRepository.instance.persistNewWallet('test phrase');
      expect(await SubswapStore.loadAll(), isEmpty);
      final f = (await FoundAgainStore.all(phrase: 'test phrase')).singleWhere((x) => x.id == 'live');
      expect(f.owned, isTrue);
      expect(f.kept, isTrue);
      await FoundAgainStore.restore(f, phrase: 'test phrase');
      expect((await SubswapStore.loadAll()).map((r) => r.id), ['live']);
      expect(keptFiles.files.containsKey('ambra.subswaps'), isFalse);
    });

    test('set up again, the wrong phrase, then the right one: the trade is resumed by a tap', () async {
      await setUpPhone(H.h3);
      await start();
      await start();
      await TradeListStore(listKey: 'ambra.subswaps', legacyKey: 'ambra.subswap.active').upsert(liveRec);
      await faultAcrossARestart();
      await setUpAgainAndReopen();
      await WalletRepository.instance.persistNewWallet('another phrase');
      var f = (await FoundAgainStore.all(phrase: 'another phrase')).singleWhere((x) => x.id == 'live');
      expect(f.owned, isFalse);
      await expectLater(FoundAgainStore.restore(f, phrase: 'another phrase'), throwsA(isA<StateError>()));
      expect(await SubswapStore.loadAll(), isEmpty);
      await WalletRepository.instance.removeWallet();
      await WalletRepository.instance.persistNewWallet('test phrase');
      f = (await FoundAgainStore.all(phrase: 'test phrase')).singleWhere((x) => x.id == 'live');
      expect(f.owned, isTrue);
      await FoundAgainStore.restore(f, phrase: 'test phrase');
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
      expect(prefs.getKeys().where((k) => kSecureLayerPrefixes.any(k.startsWith) && !k.startsWith('ambra.storage.failures')), isEmpty);
      await WalletRepository.instance.persistNewWallet('test phrase');
      expect(await ChannelMoveStore.list(), isEmpty, reason: 'no stale marker blocks the list');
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
      await WalletRepository.instance.persistNewWallet('test phrase');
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
      final store = TradeListStore(listKey: 'ambra.subswaps', legacyKey: 'ambra.subswap.active');
      await store.upsert(settled);
      await store.upsert(other);
      await SubswapService.resume(byPerson: true, onlyId: 'a');
      expect((await SubswapStore.loadAll()).map((r) => r.id), contains('b'), reason: 'b was not driven');
      expect((await SubswapStore.loadAll()).map((r) => r.id), isNot(contains('a')), reason: 'a was driven (a settled record is cleared)');
    });

    test('a start whose only sign is the file (no wallet) does not count toward the way out', () async {
      StoreFile.settle = const Duration(milliseconds: 1);
      await setUpPhone(H.h0);
      sim.enc['ambra.node.origin'] = 'https://a.example';
      sim.restartEngine(fail: true); // what the file shows: encrypted entries, nothing returned
      for (var n = 1; n <= 3; n++) {
        if (n == 3) boot = 'boot-2';
        await start();
      }
      expect(WalletRepository.instance.canSetUpAgain, isFalse);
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
            TradeListStore(listKey: 'ambra.subswaps', legacyKey: 'ambra.subswap.active').upsert({'id': 'x'}),
            throwsA(isA<SecureStoreUnavailable>().having((e) => e.unreadable, 'unreadable', isTrue)));
      }
      // The value itself is never written over or deleted this session, and the list is not served
      // from its older copy.
      await expectLater(kSecureStorage.write(key: 'ambra.subswaps', value: '[]'), throwsA(isA<SecureStoreUnavailable>()));
      await expectLater(kSecureStorage.delete(key: 'ambra.subswaps'), throwsA(isA<SecureStoreUnavailable>()));
      await expectLater(TradeListStore(listKey: 'ambra.subswaps', legacyKey: 'ambra.subswap.active').readAll(),
          throwsA(isA<SecureStoreUnavailable>()));
      // Another list is written by the person's own claim as built.
      await TradeListStore(listKey: 'ambra.subasset.sells', legacyKey: 'ambra.subasset.sell.active')
          .upsert({'id': 's1', 'step': 'claimed'});
      expect(sim.enc['ambra.subasset.sells'], contains('claimed'));
      // Unreadable across a phone restart: its saved copy can be used, and is set aside, not adopted.
      expect((await UnreadableLists.current()).single.earned, isFalse);
      await expectLater(UnreadableLists.useSavedCopy('ambra.subswaps'), throwsA(isA<StateError>()),
          reason: 'not before a phone restart');
      boot = 'boot-2';
      await start();
      expect((await UnreadableLists.current()).single.earned, isTrue);
      await UnreadableLists.useSavedCopy('ambra.subswaps');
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
      expect(sim.enc[kOneModeCheckKey], kOneModeCheckValue);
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
        if (n == 2) boot = 'boot-2';
        sim.enc.clear();
        sim.restartEngine();
        expect(await start(), Shows.sc, reason: 'start $n');
      }
      expect(WalletRepository.instance.canSetUpAgain, isTrue);
    });

    test('the file lagging the plugin\'s own move gives no verdict; a settled fallback does', () async {
      StoreFile.settle = const Duration(milliseconds: 10);
      final dir = Directory.systemTemp.createTempSync('ambra-lag-');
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
      expect(await kSecureStorage.read(key: 'ambra.mnemonic'), 'test phrase');
      await expectLater(kSecureStorage.write(key: 'ambra.node.origin', value: 'x'), throwsA(isA<SecureStoreUnavailable>()));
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
        expect(sim.enc[foundAgainKey('ambra.subswaps')] ?? '', isNot(contains('"rev":4')));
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
      final store = TradeListStore(listKey: 'ambra.subswaps', legacyKey: 'ambra.subswap.active');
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
      sim.enc[foundAgainKey('ambra.subswaps')] = jsonEncode([{...liveRec, 'state': 'paying', 'preimageHex': ''}]);
      expect(await FoundAgainStore.all(), isEmpty);
      final raw = jsonDecode(sim.enc[foundAgainKey('ambra.subswaps')]!) as List;
      await FoundAgainStore.restore(FoundAgain(listKey: 'ambra.subswaps', record: (raw.single as Map).cast<String, dynamic>()));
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
