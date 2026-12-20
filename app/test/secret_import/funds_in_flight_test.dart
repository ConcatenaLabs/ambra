// Direct production tests of fundsInFlight(), unread imported record stores, AppStore.setAside error
// propagation, and the storage / removal screens' user-facing wording and commit-pending handling.

import 'dart:convert';

import 'package:ambra/src/data/app_store.dart';
import 'package:ambra/src/data/funds_in_flight.dart';
import 'package:ambra/src/data/ln_take_service.dart';
import 'package:ambra/src/data/lsp_client.dart' show SubOffer;
import 'package:ambra/src/data/placed_orders.dart';
import 'package:ambra/src/data/record_mirror.dart';
import 'package:ambra/src/data/pool_state.dart';
import 'package:ambra/src/data/secret_import/phrase_acts.dart';
import 'package:ambra/src/data/secret_import/secret_start.dart';
import 'package:ambra/src/data/secret_import/start_rows.dart';
import 'package:ambra/src/data/secret_import/value_rule.dart';
import 'package:ambra/src/data/stakes.dart';
import 'package:ambra/src/data/subasset_buy_service.dart';
import 'package:ambra/src/data/subasset_sell_service.dart';
import 'package:ambra/src/data/subswap_service.dart';
import 'package:ambra/src/data/trade_slots.dart';
import 'package:ambra/src/data/wallet_cache.dart';
import 'package:ambra/src/data/wallet_repository.dart';
import 'package:ambra/src/data/xchain_swap_service.dart';
import 'package:ambra/src/data/xr_swap_service.dart';
import 'package:ambra/src/data/lsp_bridge_service.dart';
import 'package:ambra/src/screens/kept_phrases_screen.dart';
import 'package:ambra/src/screens/onboarding.dart' show SecuritySetupScreen;
import 'package:ambra/src/screens/shell.dart' show MoreTab;
import 'package:ambra/src/screens/storage_screen.dart';
import 'package:ambra_secret_store/ambra_secret_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/secret_import/released_phone.dart' show kPhraseA, kPhraseB;

const _secureCh = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
const _storeCh = MethodChannel('ambra/secret_store');
const _bootCh = MethodChannel('ambra/boot');

class _MemTradeMirror implements TradeMirrorTarget {
  final Map<String, String> data = {};
  @override
  Future<String?> read(String listKey) async => data[listKey];
  @override
  Future<void> write(String listKey, String value) async => data[listKey] = value;
  @override
  Future<void> delete(String listKey) async => data.remove(listKey);
}

class _CustomAppStore implements AppStore {
  _CustomAppStore(this._inner, {this.onRead, this.onWrite, this.onSetAside});
  final AppStore _inner;
  final Future<String?> Function(String name, AppStore inner)? onRead;
  final Future<void> Function(String name, String value, AppStore inner)? onWrite;
  final Future<void> Function(String name, AppStore inner)? onSetAside;

  @override
  Future<String?> read(String name) => onRead != null ? onRead!(name, _inner) : _inner.read(name);
  @override
  Future<void> write(String name, String value) => onWrite != null ? onWrite!(name, value, _inner) : _inner.write(name, value);
  @override
  Future<void> delete(String name) => _inner.delete(name);
  @override
  Future<void> setAside(String name) => onSetAside != null ? onSetAside!(name, _inner) : _inner.setAside(name);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final origStore = AppStore.instance;
  final origMirror = TradeListStore.mirror;
  final origRecordTarget = RecordMirror.target;
  final origInFlight = PhraseActs.inFlight;
  final origReleased = PhraseActs.releasedPhrase;
  final origOpens = PhraseActs.storeOpens;
  final origGateNew = WalletRepository.gateNewPhrase;
  final origUseSecretStart = WalletRepository.useSecretStart;
  final origStakerKeyOf = WalletRepository.stakerKeyOf;
  final origOpenNotes = WalletRepository.openNotes;
  final origNowMs = fundsInFlightNowMs;

  final mem = <String, String>{};
  final storeMem = <String, String>{};

  setUp(() async {
    mem.clear();
    storeMem.clear();
    SharedPreferences.resetStatic();
    SharedPreferences.setMockInitialValues({});
    StartPrefs.get = SharedPreferences.getInstance;
    AppStore.instance = PluginAppStore();
    TradeListStore.mirror = const NoTradeMirror();
    RecordMirror.target = const NoTradeMirror();
    PhraseActs.inFlight = fundsInFlight;
    PhraseActs.releasedPhrase = () async => kPhraseB;
    PhraseActs.storeOpens = () async => true;
    WalletRepository.gateNewPhrase = true;
    WalletRepository.useSecretStart = false;
    WalletRepository.stakerKeyOf = null;
    WalletRepository.openNotes = PrefsNoteStore.open;
    fundsInFlightNowMs = () => 1000000;

    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_secureCh, (call) async {
      final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? const {};
      final key = args['key'] as String?;
      switch (call.method) {
        case 'read':
          return key == null ? null : mem[key];
        case 'write':
          if (key != null) mem[key] = args['value'] as String;
          return null;
        case 'delete':
          if (key != null) mem.remove(key);
          return null;
        case 'readAll':
          return Map<String, String>.from(mem);
        case 'deleteAll':
          mem.clear();
          return null;
        default:
          return null;
      }
    });
    messenger.setMockMethodCallHandler(_storeCh, (call) async {
      final a = (call.arguments as Map?)?.cast<String, Object?>() ?? const {};
      switch (call.method) {
        case 'names':
          return storeMem.keys.toList()..sort();
        case 'read':
          return storeMem[a['name'] as String];
        case 'write':
          storeMem[a['name'] as String] = a['value'] as String;
          return null;
        case 'delete':
          storeMem.remove(a['name'] as String);
          return null;
        case 'commit':
          storeMem.addAll((a['writes'] as Map).cast<String, String>());
          for (final d in (a['deletes'] as List).cast<String>()) {
            storeMem.remove(d);
          }
          return null;
        case 'removeWallet':
          storeMem
            ..remove(StoreNames.phrase)
            ..remove(StoreNames.lock);
          return null;
        default:
          return null;
      }
    });

    await SubBuyStore.clear();
    await SubSellStore.clear();
    await SubswapStore.clear();
    await XrSwapStore.clear();
    await LspBridgeStore.clear();
    await LnTakeStore.clear();
    mem.clear();
  });

  tearDown(() {
    AppStore.instance = origStore;
    TradeListStore.mirror = origMirror;
    RecordMirror.target = origRecordTarget;
    PhraseActs.inFlight = origInFlight;
    PhraseActs.releasedPhrase = origReleased;
    PhraseActs.storeOpens = origOpens;
    WalletRepository.gateNewPhrase = origGateNew;
    WalletRepository.useSecretStart = origUseSecretStart;
    WalletRepository.stakerKeyOf = origStakerKeyOf;
    WalletRepository.openNotes = origOpenNotes;
    fundsInFlightNowMs = origNowMs;
    StartPrefs.get = SharedPreferences.getInstance;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_secureCh, null);
    messenger.setMockMethodCallHandler(_storeCh, null);
    messenger.setMockMethodCallHandler(_bootCh, null);
  });

  group('direct production fundsInFlight()', () {
    test('empty stores return nothing in flight', () async {
      expect(await fundsInFlight(), isEmpty);
    });

    test('in-flight LnTakeRecord blocks only while fresh (or zero/future startedMs); stale past timeout and failed do not', () async {
      const now = 1000000;
      fundsInFlightNowMs = () => now;

      await LnTakeStore.save(LnTakeRecord(
        id: 'lntake-failed',
        state: 'failed',
        side: 'buy',
        asset: 'aa11',
        assetAtoms: BigInt.from(100),
        quoteAtoms: BigInt.from(200),
        startedMs: now - 1000,
      ));
      expect(await fundsInFlight(), isEmpty, reason: 'a terminal failed take never blocks phrase acts');

      // Stale inflight past kLnLspTimeoutMs ("did not settle · funds are safe"): does not block.
      await LnTakeStore.save(LnTakeRecord(
        id: 'lntake-stale-exact',
        state: 'inflight',
        side: 'sell',
        asset: 'aa11',
        assetAtoms: BigInt.from(1000),
        quoteAtoms: BigInt.from(5000),
        startedMs: now - kLnLspTimeoutMs,
      ));
      await LnTakeStore.save(LnTakeRecord(
        id: 'lntake-stale-old',
        state: 'inflight',
        side: 'sell',
        asset: 'aa11',
        assetAtoms: BigInt.from(1000),
        quoteAtoms: BigInt.from(5000),
        startedMs: now - kLnLspTimeoutMs - 60000,
      ));
      expect(await fundsInFlight(), isEmpty, reason: 'stale pure-LN takes past kLnLspTimeoutMs must not block phrase acts');

      // Fresh inflight inside kLnLspTimeoutMs blocks all phrase acts.
      await LnTakeStore.save(LnTakeRecord(
        id: 'lntake-live1',
        state: 'inflight',
        side: 'sell',
        asset: 'aa11',
        assetAtoms: BigInt.from(1000),
        quoteAtoms: BigInt.from(5000),
        startedMs: now - (kLnLspTimeoutMs - 1),
      ));
      expect(await fundsInFlight(), ['A Lightning swap (lntake-liv)']);

      const kept = KeptPhrase(name: 'kept.phrase.1', phrase: kPhraseA, from: 'encrypted');
      await expectLater(
        PhraseActs.pick(
          const PhraseChoice(kPhraseA, Source.encrypted, usedLast: false),
          const [PhraseChoice(kPhraseA, Source.encrypted, usedLast: false), PhraseChoice(kPhraseB, Source.readable, usedLast: true)],
        ),
        throwsA(isA<FundsInFlight>()),
      );
      await expectLater(PhraseActs.openInstead(kept), throwsA(isA<FundsInFlight>()));
      await expectLater(PhraseActs.useKept(kept), throwsA(isA<FundsInFlight>()));
      await expectLater(PhraseActs.removeWallet(), throwsA(isA<FundsInFlight>()));
      await expectLater(WalletRepository.instance.persistNewWallet(kPhraseA), throwsA(isA<FundsInFlight>()));

      // Missing (0) or future-skewed startedMs fails closed (blocks).
      await LnTakeStore.clear();
      await LnTakeStore.save(LnTakeRecord(
        id: 'lntake-zero',
        state: 'inflight',
        side: 'buy',
        asset: 'aa11',
        assetAtoms: BigInt.from(100),
        quoteAtoms: BigInt.from(200),
        startedMs: 0,
      ));
      await LnTakeStore.save(LnTakeRecord(
        id: 'lntake-future',
        state: 'inflight',
        side: 'buy',
        asset: 'aa11',
        assetAtoms: BigInt.from(100),
        quoteAtoms: BigInt.from(200),
        startedMs: now + 60000,
      ));
      expect(await fundsInFlight(), [
        'A Lightning swap (lntake-zer)',
        'A Lightning swap (lntake-fut)',
      ]);

      // Unreadable LnTakeStore reports Lightning swaps: could not be read.
      mem['ambra.ln.takes'] = '{corrupt-list';
      expect(await fundsInFlight(), ['Lightning swaps: could not be read']);
    });

    test('directly detects ambra.xchain.reverse.active and ambra.xchain.reverse.orphaned', () async {
      mem['ambra.xchain.reverse.active'] = '';
      mem['ambra.xchain.reverse.orphaned'] = '';
      expect(await fundsInFlight(), isEmpty, reason: 'empty strings are not active records');

      mem['ambra.xchain.reverse.active'] = '{"hashHex":"aa"}';
      expect(await fundsInFlight(), ['An earlier reverse swap in progress']);
      await expectLater(PhraseActs.removeWallet(), throwsA(isA<FundsInFlight>()));

      mem.remove('ambra.xchain.reverse.active');
      mem['ambra.xchain.reverse.orphaned'] = '{"hashHex":"bb"}';
      expect(await fundsInFlight(), ['An earlier reverse swap waiting for recovery']);
      await expectLater(
        PhraseActs.openInstead(const KeptPhrase(name: 'kept.phrase.1', phrase: kPhraseA, from: 'encrypted')),
        throwsA(isA<FundsInFlight>()),
      );

      mem['ambra.xchain.reverse.active'] = '{"hashHex":"aa"}';
      expect(await fundsInFlight(), [
        'An earlier reverse swap in progress',
        'An earlier reverse swap waiting for recovery',
      ]);
    });
  });

  group('unread imported trade and order records on a fallback phone', () {
    test('block fundsInFlight, phrase switch, and new trade/order creation until resolved', () async {
      final sources = ImportSources(
        espOpens: false,
        r: {StoreNames.phrase: kPhraseB},
        rUnread: {'ambra.subswaps', 'ambra.dex.placed', 'ambra.xchain.active'},
        unread: const [
          UnreadEntry('${StoreNames.readablePrefix}ambra.subswaps', 'enc:sub', mayBePhrase: false, reason: 'BadPaddingException'),
          UnreadEntry('${StoreNames.readablePrefix}ambra.dex.placed', 'enc:ord', mayBePhrase: false, reason: 'BadPaddingException'),
          UnreadEntry('${StoreNames.readablePrefix}ambra.xchain.active', 'enc:xc', mayBePhrase: false, reason: 'BadPaddingException'),
        ],
      );
      final result = applyValueRule(sources);
      expect(result.unreadStores, containsAll(['ambra.subswaps', 'ambra.dex.placed', 'ambra.xchain.active']));
      storeMem.addAll(importValues(result));
      AppStore.instance = SecretStoreAppStore();

      // A trade list rescued by its plain file is not marked unread.
      final rescued = applyValueRule(ImportSources(
        espOpens: false,
        r: {StoreNames.phrase: kPhraseB},
        m: {'ambra.subswaps': '[{"id":"s1","state":"settled"}]'},
        rUnread: {'ambra.subswaps'},
        unread: const [
          UnreadEntry('${StoreNames.readablePrefix}ambra.subswaps', 'enc:sub', mayBePhrase: false, reason: 'BadPaddingException'),
        ],
      ));
      expect(rescued.unreadStores, isNot(contains('ambra.subswaps')));

      final active = await fundsInFlight();
      expect(active, containsAll([
        'Swaps: could not be read',
        'Resting orders: could not be read',
        'The cross-chain swap: could not be read',
      ]));

      // Blocks switching to another phrase, removing, or replacing with another phrase.
      const keptOther = KeptPhrase(name: 'kept.phrase.1', phrase: kPhraseA, from: 'aside.1');
      await expectLater(PhraseActs.openInstead(keptOther), throwsA(isA<FundsInFlight>()));
      await expectLater(PhraseActs.removeWallet(), throwsA(isA<FundsInFlight>()));
      await expectLater(WalletRepository.instance.persistNewWallet(kPhraseA), throwsA(isA<FundsInFlight>()));

      // Blocks trade creation and order placement.
      final slotRefusal = await TradeSlots.refusalIfFull();
      expect(slotRefusal, isNotNull);
      expect(slotRefusal, contains('could not all be read'));
      await expectLater(
        SubassetBuyService.begin(
          asset: 'aa11',
          offer: SubOffer(
            offerId: 'o1',
            makerPubkey: '02aa',
            makerClaimPub: '02bb',
            assetAmount: BigInt.from(1000),
            btcSats: BigInt.from(5000),
            onchainCltv: 100,
            raw: const {},
          ),
        ),
        throwsA(predicate((e) => '$e'.contains('could not all be read'))),
      );
      await expectLater(
        PlacedOrders.put(PlacedCovenant(
          covTxid: '11' * 32,
          covVout: 0,
          pay: '22' * 32,
          receive: '33' * 32,
          sellAtoms: '100',
          recvAtoms: '200',
          makerIndex: 0,
          covenantSpkHex: '00',
          preparedJson: '{}',
          expiryLocktime: 10,
          posted: false,
          createdMs: 1,
        )),
        throwsA(isA<StoreUnreadable>()),
      );
      await expectLater(XchainStore.inFlightWithFunds(), throwsA(isA<StoreUnreadable>()));

      // Once resolved (late read clears import.unread), fundsInFlight and trade creation unblock.
      storeMem.remove(ImportNames.unread);
      expect(await fundsInFlight(), isEmpty);
      expect(await TradeSlots.refusalIfFull(), isNull);
    });

    test('nonempty stale mirror NEVER bypasses unread import entry in fundsInFlight, upsert, or removeById', () async {
      final mirror = _MemTradeMirror();
      mirror.data['ambra.subswaps'] = jsonEncode([
        {'id': 'stale-settled', 'state': 'settled'},
      ]);
      TradeListStore.mirror = mirror;
      AppStore.instance = SecretStoreAppStore();

      final sources = ImportSources(
        espOpens: false,
        r: {StoreNames.phrase: kPhraseB},
        rUnread: {'ambra.subswaps'},
        unread: const [
          UnreadEntry('${StoreNames.readablePrefix}ambra.subswaps', 'enc:sub', mayBePhrase: false, reason: 'BadPaddingException'),
        ],
      );
      storeMem.addAll(importValues(applyValueRule(sources)));

      // (a) fundsInFlight still reports the store unreadable and blocks phrase acts.
      expect(await fundsInFlight(), contains('Swaps: could not be read'));
      await expectLater(PhraseActs.removeWallet(), throwsA(isA<FundsInFlight>()));
      await expectLater(WalletRepository.instance.persistNewWallet(kPhraseA), throwsA(isA<FundsInFlight>()));

      // (b) upsert() and removeById() throw StoreUnreadable(importUnread: true) and do NOT write over the live key.
      final listStore = TradeListStore(listKey: 'ambra.subswaps', legacyKey: 'ambra.subswap.active');
      await expectLater(
        listStore.upsert({'id': 'new-swap', 'state': 'pending'}),
        throwsA(isA<StoreUnreadable>().having((e) => e.importUnread, 'importUnread', isTrue)),
      );
      await expectLater(
        listStore.removeById('stale-settled', reason: 'test'),
        throwsA(isA<StoreUnreadable>().having((e) => e.importUnread, 'importUnread', isTrue)),
      );
      expect(storeMem.containsKey('ambra.subswaps'), isFalse, reason: 'live key must not be written over an unread import');

      // Malformed import.unread entry also fails closed and never consults the mirror.
      storeMem[ImportNames.unread] = jsonEncode(['not-a-map']);
      expect(await fundsInFlight(), contains('Swaps: could not be read'));
      await expectLater(
        listStore.upsert({'id': 'new-swap', 'state': 'pending'}),
        throwsA(isA<StoreUnreadable>().having((e) => e.importUnread, 'importUnread', isTrue)),
      );

      // Ordinary (non-importUnread) storage read errors still keep mirror rescue.
      storeMem.remove(ImportNames.unread);
      AppStore.instance = _CustomAppStore(
        SecretStoreAppStore(),
        onRead: (name, inner) async {
          if (name == 'ambra.subswaps') throw const StoreUnreadable('ambra.subswaps', 'ordinary keystore read error');
          return inner.read(name);
        },
      );
      final rescued = await listStore.readAll();
      expect(rescued.entries.map((e) => e['id']).toList(), ['stale-settled']);
    });

    test('raw read throwing StoreUnreadable still checks import.unread on SecretStoreAppStore and PluginAppStore', () async {
      final mirror = _MemTradeMirror();
      mirror.data['ambra.subswaps'] = jsonEncode([
        {'id': 'stale-settled', 'state': 'settled'},
      ]);
      TradeListStore.mirror = mirror;
      final listStore = TradeListStore(listKey: 'ambra.subswaps', legacyKey: 'ambra.subswap.active');

      final unreadJson = jsonEncode([
        {'store': 'ambra.subswaps', 'stored': '${StoreNames.readablePrefix}ambra.subswaps', 'raw': 'enc:sub', 'mayBePhrase': false, 'why': 'BadPaddingException'},
      ]);
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

      // (1) SecretStoreAppStore: raw read throws damaged while import.unread names ambra.subswaps.
      storeMem[ImportNames.unread] = unreadJson;
      messenger.setMockMethodCallHandler(_storeCh, (call) async {
        final a = (call.arguments as Map?)?.cast<String, Object?>() ?? const {};
        if (call.method == 'read') {
          final name = a['name'] as String;
          if (name == 'ambra.subswaps') throw PlatformException(code: 'damaged', message: 'ambra.subswaps is damaged');
          return storeMem[name];
        }
        if (call.method == 'write') {
          storeMem[a['name'] as String] = a['value'] as String;
          return null;
        }
        return null;
      });
      AppStore.instance = SecretStoreAppStore();

      await expectLater(
        AppStore.instance.read('ambra.subswaps'),
        throwsA(isA<StoreUnreadable>().having((e) => e.importUnread, 'importUnread', isTrue)),
      );
      expect(await fundsInFlight(), contains('Swaps: could not be read'));
      await expectLater(
        listStore.upsert({'id': 'new-swap', 'state': 'pending'}),
        throwsA(isA<StoreUnreadable>().having((e) => e.importUnread, 'importUnread', isTrue)),
      );
      await expectLater(
        listStore.removeById('stale-settled', reason: 'test'),
        throwsA(isA<StoreUnreadable>().having((e) => e.importUnread, 'importUnread', isTrue)),
      );
      expect(storeMem.containsKey('ambra.subswaps'), isFalse);

      // Control: once import.unread is removed, the same damaged read rescues from mirror.
      storeMem.remove(ImportNames.unread);
      final rescuedSecret = await listStore.readAll();
      expect(rescuedSecret.entries.map((e) => e['id']).toList(), ['stale-settled']);

      // (2) PluginAppStore: raw read throws PlatformException while import.unread names ambra.subswaps.
      mem[ImportNames.unread] = unreadJson;
      messenger.setMockMethodCallHandler(_secureCh, (call) async {
        final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? const {};
        final key = args['key'] as String?;
        if (call.method == 'read') {
          if (key == 'ambra.subswaps') throw PlatformException(code: 'read_failed', message: 'keychain read failed');
          return key == null ? null : mem[key];
        }
        if (call.method == 'write' && key != null) {
          mem[key] = args['value'] as String;
          return null;
        }
        return null;
      });
      AppStore.instance = PluginAppStore();

      await expectLater(
        AppStore.instance.read('ambra.subswaps'),
        throwsA(isA<StoreUnreadable>().having((e) => e.importUnread, 'importUnread', isTrue)),
      );
      expect(await fundsInFlight(), contains('Swaps: could not be read'));
      await expectLater(
        listStore.upsert({'id': 'new-swap', 'state': 'pending'}),
        throwsA(isA<StoreUnreadable>().having((e) => e.importUnread, 'importUnread', isTrue)),
      );
      await expectLater(
        listStore.removeById('stale-settled', reason: 'test'),
        throwsA(isA<StoreUnreadable>().having((e) => e.importUnread, 'importUnread', isTrue)),
      );
      expect(mem.containsKey('ambra.subswaps'), isFalse);

      // Control: without import.unread, ordinary PluginAppStore read error still rescues from mirror.
      mem.remove(ImportNames.unread);
      final rescuedPlugin = await listStore.readAll();
      expect(rescuedPlugin.entries.map((e) => e['id']).toList(), ['stale-settled']);
    });

    test('strict import.unread validation rejects empty string, non-String/empty store, bare null store, and empty map', () async {
      final mirror = _MemTradeMirror();
      mirror.data['ambra.subswaps'] = jsonEncode([
        {'id': 'stale-settled', 'state': 'settled'},
      ]);
      TradeListStore.mirror = mirror;
      final listStore = TradeListStore(listKey: 'ambra.subswaps', legacyKey: 'ambra.subswap.active');

      final malformedPayloads = <String, String>{
        'empty string': '',
        'non-String store': jsonEncode([{'store': 42}]),
        'empty String store': jsonEncode([{'store': ''}]),
        'null store without stored': jsonEncode([{'store': null}]),
        'empty map': jsonEncode([{}]),
        'non-String stored without store': jsonEncode([{'stored': 99}]),
      };

      for (final store in <AppStore>[SecretStoreAppStore(), PluginAppStore()]) {
        AppStore.instance = store;
        final backing = store is SecretStoreAppStore ? storeMem : mem;
        for (final entry in malformedPayloads.entries) {
          backing[ImportNames.unread] = entry.value;
          await expectLater(
            store.read('ambra.subswaps'),
            throwsA(isA<StoreUnreadable>().having((e) => e.importUnread, 'importUnread', isTrue)),
            reason: '${store.runtimeType} must reject ${entry.key}',
          );
          await expectLater(
            listStore.upsert({'id': 'new-swap', 'state': 'pending'}),
            throwsA(isA<StoreUnreadable>().having((e) => e.importUnread, 'importUnread', isTrue)),
            reason: '${store.runtimeType} upsert must reject ${entry.key}',
          );
        }

        // Control: legitimate resolved non-blocking entry (store: null with non-empty stored) passes cleanly.
        backing[ImportNames.unread] = jsonEncode([
          {'stored': '${StoreNames.readablePrefix}ambra.subswaps', 'raw': 'enc:sub', 'mayBePhrase': false, 'why': 'BadPaddingException', 'store': null},
        ]);
        expect(await store.read('ambra.subswaps'), isNull);
      }
    });
  });

  group('SecretStoreAppStore.setAside error propagation', () {
    test('short-circuits on absent value, sets aside damaged value, and propagates rename errors', () async {
      final calls = <String>[];
      var readState = 'absent'; // absent | present | damaged
      var failSetAside = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_storeCh, (call) async {
        calls.add(call.method);
        if (call.method == 'read') {
          if (readState == 'absent') return null;
          if (readState == 'damaged') throw PlatformException(code: 'damaged', message: 'damaged');
          return '1';
        }
        if (call.method == 'setValueAside') {
          if (failSetAside) throw PlatformException(code: 'failed', message: 'IOException: the rename failed');
          return null;
        }
        return null;
      });
      final store = SecretStoreAppStore();

      // Absent: no setValueAside call.
      await store.setAside('ambra.lock.enabled');
      expect(calls, ['read']);

      // Damaged + rename fails: propagates StoreUnreadable (never swallows).
      calls.clear();
      readState = 'damaged';
      failSetAside = true;
      await expectLater(store.setAside('ambra.lock.enabled'), throwsA(isA<StoreUnreadable>()));
      expect(calls, ['read', 'setValueAside']);

      // Present + rename fails: propagates StoreUnreadable.
      calls.clear();
      readState = 'present';
      await expectLater(store.setAside('ambra.lock.enabled'), throwsA(isA<StoreUnreadable>()));
      expect(calls, ['read', 'setValueAside']);

      // Damaged + rename succeeds: completes cleanly.
      calls.clear();
      readState = 'damaged';
      failSetAside = false;
      await store.setAside('ambra.lock.enabled');
      expect(calls, ['read', 'setValueAside']);
    });
  });

  group('user-facing wording and post-commit error handling', () {
    testWidgets('row 9 Create warning says a phrase may remain and row 8 does not promise opening a kept phrase', (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: StorageScreen(
          outcome: StartOutcome(
            const StartRow(8, {Act.restart, Act.setUpAgain}),
            const StartFacts(secure: true, store: StoreState.unavailableTwoBoots),
          ),
        ),
      ));
      expect(find.textContaining('Ambra still cannot open its storage on this phone.'), findsOneWidget);
      expect(find.textContaining('after a phone restart'), findsNothing);
      expect(find.textContaining('unreadable storage aside'), findsOneWidget);
      expect(find.textContaining('recovery phrase you wrote down'), findsOneWidget);
      expect(find.textContaining('open a phrase still kept'), findsNothing);

      await tester.pumpWidget(MaterialApp(
        home: StorageScreen(
          outcome: StartOutcome(
            const StartRow(9, {Act.restore, Act.createBehindWarning}),
            const StartFacts(secure: true, unread: true),
          ),
        ),
      ));
      await tester.tap(find.text('Create a new wallet'));
      await tester.pumpAndSettle();
      expect(find.textContaining('may still remain on this phone'), findsOneWidget);
      expect(find.textContaining('stays kept on this phone'), findsNothing);
    });

    test('Remove dialog says list could not be read on error, and post-commit WalletMarker.clear error still restarts', () async {
      final unreadableText = MoreTab.removeWalletDialogText(android: true, kept: -1);
      expect(unreadableText, contains('could not be read'));
      expect(unreadableText, isNot(contains('The other recovery phrases kept on this phone stay.')));

      // WalletRepository.removeWallet completes and restarts even if StartPrefs.get throws on WalletMarker.clear.
      WalletRepository.useSecretStart = true;
      storeMem[StoreNames.phrase] = kPhraseA;
      var removeCalled = false;
      var startFactsCalls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_storeCh, (call) async {
        switch (call.method) {
          case 'removeWallet':
            removeCalled = true;
            storeMem.remove(StoreNames.phrase);
            return null;
          case 'recoverAtStart':
            return null;
          case 'startFacts':
            startFactsCalls++;
            return {
              'staging': false,
              'secure': true,
              'aside': false,
              'importing': false,
              'current': {'opens': true, 'names': storeMem.keys.toList(), 'asides': <String>[], 'damaged': <String>[]},
              'others': <Object>[],
            };
          case 'pluginFileCount':
            return 0;
          case 'readPluginFiles':
            return {'present': false, 'espOpens': true, 'values': <Object>[], 'unread': <Object>[], 'mirrors': <String, String>{}, 'files': <String, String>{}};
          case 'read':
            return storeMem[(call.arguments as Map)['name'] as String];
          default:
            return null;
        }
      });
      StartPrefs.get = () async => throw StateError('preferences unavailable');

      await WalletRepository.instance.removeWallet();
      expect(removeCalled, isTrue);
      expect(startFactsCalls, greaterThan(0), reason: 'restart() still ran after WalletMarker.clear threw');
      expect(WalletRepository.instance.hasWallet, isFalse);
    });

    test('WalletRepository.removeWallet scopes pool-note clearing to the removed wallet strictly after store removal', () async {
      final keyA = '02${'aa' * 32}';
      final keyB = '02${'bb' * 32}';
      WalletRepository.useSecretStart = true;
      AppStore.instance = SecretStoreAppStore();
      WalletRepository.stakerKeyOf = (m) async => m == kPhraseA ? keyA : (m == kPhraseB ? keyB : null);

      storeMem[StoreNames.phrase] = kPhraseB;
      storeMem['kept.phrase.1'] = jsonEncode({'store': StoreNames.phrase, 'value': kPhraseA, 'from': 'opened before'});

      var removeCalled = false;
      var failRemove = false;
      var sawBNotesInsideRemove = false;
      var startFactsCalls = 0;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_storeCh, (call) async {
        switch (call.method) {
          case 'removeWallet':
            removeCalled = true;
            // Strictly before store removal returns, wallet B's notes must STILL exist on disk.
            final during = await PrefsNoteStore.open();
            final listDuring = (jsonDecode(during.get(kPoolNotesKey) ?? '[]') as List).cast<Map>();
            sawBNotesInsideRemove = listDuring.any((n) => n['key'] == keyB);
            if (failRemove) throw PlatformException(code: 'failed', message: 'removeWallet failed');
            storeMem.remove(StoreNames.phrase);
            return null;
          case 'recoverAtStart':
            return null;
          case 'startFacts':
            startFactsCalls++;
            return {
              'staging': false,
              'secure': true,
              'aside': false,
              'importing': false,
              'current': {'opens': true, 'names': storeMem.keys.toList(), 'asides': <String>[], 'damaged': <String>[]},
              'others': <Object>[],
            };
          case 'pluginFileCount':
            return 0;
          case 'readPluginFiles':
            return {'present': false, 'espOpens': true, 'values': <Object>[], 'unread': <Object>[], 'mirrors': <String, String>{}, 'files': <String, String>{}};
          case 'read':
            return storeMem[(call.arguments as Map)['name'] as String];
          case 'names':
            return storeMem.keys.toList()..sort();
          default:
            return null;
        }
      });

      final walletANote = {
        'key': keyA,
        'txid': '11' * 32,
        'expiry': 500,
        'kind': 'join',
        'signer': '02${'cc' * 32}',
        'coin': 'p1:0',
        'at': 100,
        'pay': 'p1',
        'payIns': ['in1:0', 'in2:1'],
      };
      final walletBNote = {
        'key': keyB,
        'txid': '22' * 32,
        'expiry': 600,
        'kind': 'join',
        'signer': '02${'dd' * 32}',
        'coin': 'p2:0',
        'at': 120,
      };
      final seededNotes = jsonEncode([walletANote, walletBNote]);
      final legacyB = jsonEncode({'key': keyB, 'txid': '33' * 32, 'kind': 'move', 'signer': '02${'dd' * 32}'});
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(kPoolNotesKey, seededNotes);
      await prefs.setString(kLastRecordKey, legacyB);
      await prefs.setString(kPoolNoticeKey, keyB);

      // (a) Refused by FundsInFlight: phrase stays and ALL pool notes are untouched.
      PhraseActs.inFlight = () async => ['A swap (sub-01)'];
      await expectLater(WalletRepository.instance.removeWallet(), throwsA(isA<FundsInFlight>()));
      expect(removeCalled, isFalse);
      expect(storeMem[StoreNames.phrase], kPhraseB);
      final afterRefusal = await PrefsNoteStore.open();
      expect(afterRefusal.get(kPoolNotesKey), seededNotes);
      expect(afterRefusal.get(kLastRecordKey), legacyB);
      expect(afterRefusal.get(kPoolNoticeKey), keyB);

      // (b) Store removal failure preserves ALL notes (both wallet A and wallet B).
      PhraseActs.inFlight = () async => [];
      failRemove = true;
      await expectLater(WalletRepository.instance.removeWallet(), throwsA(isA<SecretStoreException>()));
      expect(removeCalled, isTrue);
      expect(sawBNotesInsideRemove, isTrue, reason: 'notes must still exist while store removeWallet runs');
      expect(storeMem[StoreNames.phrase], kPhraseB);
      final afterStoreErr = await PrefsNoteStore.open();
      expect(afterStoreErr.get(kPoolNotesKey), seededNotes);
      expect(afterStoreErr.get(kLastRecordKey), legacyB);
      expect(afterStoreErr.get(kPoolNoticeKey), keyB);

      // (c) Removal succeeds: B's notes exist during removeWallet, then ONLY B's notes and legacy entries
      // are removed while wallet A's live join-family notes remain completely intact.
      removeCalled = false;
      sawBNotesInsideRemove = false;
      failRemove = false;
      await WalletRepository.instance.removeWallet();
      expect(removeCalled, isTrue);
      expect(sawBNotesInsideRemove, isTrue, reason: 'wallet B notes must still exist before store removal returns');
      expect(storeMem.containsKey(StoreNames.phrase), isFalse);
      expect(WalletRepository.instance.hasWallet, isFalse);
      final afterSuccess = await PrefsNoteStore.open();
      final remaining = (jsonDecode(afterSuccess.get(kPoolNotesKey)!) as List).cast<Map<String, dynamic>>();
      expect(remaining, [walletANote], reason: 'wallet A live join-family notes must remain intact');
      expect(afterSuccess.get(kLastRecordKey), isNull);
      expect(afterSuccess.get(kPoolNoticeKey), isNull);

      // (d) Legacy entries belonging to wallet A are preserved when wallet B is removed.
      storeMem[StoreNames.phrase] = kPhraseB;
      final legacyA = jsonEncode({'key': keyA, 'txid': '44' * 32, 'kind': 'join', 'signer': '02${'cc' * 32}'});
      await prefs.setString(kPoolNotesKey, seededNotes);
      await prefs.setString(kLastRecordKey, legacyA);
      await prefs.setString(kPoolNoticeKey, keyA);
      await WalletRepository.instance.removeWallet();
      final afterLegacyA = await PrefsNoteStore.open();
      expect(afterLegacyA.get(kLastRecordKey), legacyA);
      expect(afterLegacyA.get(kPoolNoticeKey), keyA);
      expect((jsonDecode(afterLegacyA.get(kPoolNotesKey)!) as List).cast<Map<String, dynamic>>(), [walletANote]);

      // (e) When stakerKeyOf returns null, removal still finishes and preserves other wallets' pool notes.
      storeMem[StoreNames.phrase] = kPhraseB;
      WalletRepository.instance.hasWallet = true;
      WalletRepository.stakerKeyOf = (_) async => null;
      await prefs.setString(kPoolNotesKey, seededNotes);
      await prefs.setString(kLastRecordKey, legacyA);
      await prefs.setString(kPoolNoticeKey, keyA);
      await WalletRepository.instance.removeWallet();
      expect(storeMem.containsKey(StoreNames.phrase), isFalse);
      expect(WalletRepository.instance.hasWallet, isFalse);
      final afterNullKey = await PrefsNoteStore.open();
      expect(afterNullKey.get(kPoolNotesKey), seededNotes, reason: 'unknown removed key must never wipe other wallets notes');
      expect(afterNullKey.get(kLastRecordKey), legacyA);
      expect(afterNullKey.get(kPoolNoticeKey), keyA);
      WalletRepository.stakerKeyOf = (m) async => m == kPhraseA ? keyA : keyB;

      // (f) A prefs failure inside clearNotesForKey still finishes hasWallet = false and restart() cleanly.
      storeMem[StoreNames.phrase] = kPhraseB;
      WalletRepository.instance.hasWallet = true;
      final failingNotes = MapNoteStore()
        ..v[kPoolNotesKey] = seededNotes
        ..failWrites = true;
      WalletRepository.openNotes = () async => failingNotes;
      final beforeRestartCount = startFactsCalls;
      await WalletRepository.instance.removeWallet();
      expect(storeMem.containsKey(StoreNames.phrase), isFalse);
      expect(WalletRepository.instance.hasWallet, isFalse);
      expect(startFactsCalls, greaterThan(beforeRestartCount), reason: 'restart() still ran after clearNotesForKey threw');
      WalletRepository.openNotes = PrefsNoteStore.open;

      // (f) Single-phrase path (useSecretStart = false): deletes phrase + lock strictly before clearNotes().
      WalletRepository.useSecretStart = false;
      AppStore.instance = PluginAppStore();
      mem[StoreNames.phrase] = kPhraseB;
      mem[StoreNames.lock] = '1';
      await prefs.setString(kPoolNotesKey, seededNotes);
      await prefs.setString(kLastRecordKey, legacyB);
      await prefs.setString(kPoolNoticeKey, keyB);
      final deletedBeforeClear = <String>[];
      var notesExistedDuringDelete = true;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_secureCh, (call) async {
        final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? const {};
        final key = args['key'] as String?;
        if (call.method == 'delete' && key != null) {
          final current = await PrefsNoteStore.open();
          if (current.get(kPoolNotesKey) == null) notesExistedDuringDelete = false;
          deletedBeforeClear.add(key);
          mem.remove(key);
          return null;
        }
        return null;
      });
      await WalletRepository.instance.removeWallet();
      expect(deletedBeforeClear, [StoreNames.phrase, StoreNames.lock]);
      expect(notesExistedDuringDelete, isTrue, reason: 'notes must still exist until both deletes succeed');
      final afterSingle = await PrefsNoteStore.open();
      expect(afterSingle.get(kPoolNotesKey), isNull);
      expect(afterSingle.get(kLastRecordKey), isNull);
      expect(afterSingle.get(kPoolNoticeKey), isNull);
    });

    testWidgets('commit_pending errors tell the user the action may have completed and to restart to check', (tester) async {
      expect(
        PhraseActs.actErrorMessage(
          const SecretStoreException(SecretStoreError.commitPending, 'apply failed'),
          prefix: 'Removing the wallet did not finish.',
        ),
        'Removing the wallet did not finish. The action may have completed; restart Ambra to check.',
      );

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_storeCh, (call) async {
        if (call.method == 'names') {
          return ['kept.phrase.1'];
        }
        if (call.method == 'read') {
          return jsonEncode({'store': StoreNames.phrase, 'value': kPhraseA, 'from': 'encrypted'});
        }
        if (call.method == 'commit') {
          throw PlatformException(code: 'commit_pending', message: 'a commit could not be finished: IOException');
        }
        return null;
      });
      PhraseActs.inFlight = () async => [];

      await tester.pumpWidget(const MaterialApp(home: KeptPhrasesScreen(walletOpen: false)));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open this wallet'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Nothing was changed'), findsNothing);
      expect(find.textContaining('The action may have completed; restart Ambra to check.'), findsOneWidget);
    });

    test('WalletMarker.set throwing in persistNewWallet leaves phrase saved and wallet open', () async {
      WalletRepository.useSecretStart = true;
      WalletRepository.gateNewPhrase = false;
      AppStore.instance = SecretStoreAppStore();
      StartPrefs.get = () async => throw StateError('SharedPreferences unavailable');

      await WalletRepository.instance.persistNewWallet(kPhraseA);
      expect(storeMem[StoreNames.phrase], kPhraseA);
      expect(WalletRepository.instance.hasWallet, isTrue);
      expect(WalletRepository.instance.unlocked, isTrue);
      expect(WalletRepository.instance.start?.row.number, 13);
    });

    testWidgets('SecuritySetupScreen catching CommitPending shows restart message instead of Nothing was changed', (tester) async {
      WalletRepository.gateNewPhrase = false;
      WalletRepository.useSecretStart = true;
      const localAuthCh = MethodChannel('plugins.flutter.io/local_auth');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(localAuthCh, (call) async => false);
      addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(localAuthCh, null));

      AppStore.instance = _CustomAppStore(
        SecretStoreAppStore(),
        onWrite: (name, value, inner) async {
          throw const StoreUnreadable(StoreNames.phrase, 'commitPending: the directory sync failed after rename');
        },
      );

      await tester.pumpWidget(const MaterialApp(home: SecuritySetupScreen(mnemonic: kPhraseA)));
      // Disable app lock so Finish goes straight to persistNewWallet without snackbar noise.
      await tester.tap(find.byType(SwitchListTile));
      await tester.pump();
      await tester.tap(find.text('Finish'));
      await tester.pumpAndSettle();

      expect(find.textContaining('Your wallet could not be saved on this phone. The action may have completed; restart Ambra to check.'), findsOneWidget);
      expect(find.textContaining('Nothing was changed'), findsNothing);
    });

    testWidgets('SecuritySetupScreen handles setLockEnabled(true) failure cleanly after persistNewWallet', (tester) async {
      WalletRepository.gateNewPhrase = false;
      WalletRepository.useSecretStart = true;
      const localAuthCh = MethodChannel('plugins.flutter.io/local_auth');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(localAuthCh, (call) async => true);
      addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(localAuthCh, null));

      AppStore.instance = _CustomAppStore(
        SecretStoreAppStore(),
        onWrite: (name, value, inner) async {
          if (name == StoreNames.lock) throw const StoreUnreadable(StoreNames.lock, 'lock write failed');
          return inner.write(name, value);
        },
      );

      final navKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(MaterialApp(
        navigatorKey: navKey,
        home: const Scaffold(body: Center(child: Text('Wallet home'))),
      ));
      navKey.currentState!.push(MaterialPageRoute<void>(builder: (_) => const SecuritySetupScreen(mnemonic: kPhraseA)));
      await tester.pumpAndSettle();

      WalletRepository.instance
        ..lockEnabled = false
        ..lockUnreadable = false;
      await tester.tap(find.text('Finish'));
      await tester.pumpAndSettle();

      expect(storeMem[StoreNames.phrase], kPhraseA);
      expect(WalletRepository.instance.hasWallet, isTrue);
      expect(WalletRepository.instance.lockEnabled, isFalse, reason: 'failed lock write must not enable lock in memory');
      expect(find.text('Your wallet was saved, but the app lock could not be turned on. Turn it on in More.'), findsOneWidget);
      expect(find.textContaining('Nothing was changed'), findsNothing);
      expect(find.text('Wallet home'), findsOneWidget, reason: 'screen popped cleanly back to wallet root');

      // Standalone (first route): _busy resets cleanly instead of staying stuck.
      await tester.pumpWidget(MaterialApp(key: UniqueKey(), home: const SecuritySetupScreen(mnemonic: kPhraseA)));
      await tester.tap(find.text('Finish'));
      await tester.pumpAndSettle();
      expect(WalletRepository.instance.lockEnabled, isFalse);
      expect(find.text('Your wallet was saved, but the app lock could not be turned on. Turn it on in More.'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing, reason: '_busy must be reset');
    });

    test('WalletRepository.setLockEnabled leaves lockEnabled unchanged when write fails', () async {
      final repo = WalletRepository.instance;
      repo
        ..hasWallet = true
        ..unlocked = true
        ..lockEnabled = false
        ..lockUnreadable = false;

      var failWrite = true;
      var failSetAside = false;
      var writeCalls = 0;
      var setAsideCalls = 0;
      AppStore.instance = _CustomAppStore(
        SecretStoreAppStore(),
        onSetAside: (name, inner) async {
          setAsideCalls++;
          if (failSetAside) throw const StoreUnreadable(StoreNames.lock, 'setAside failed');
        },
        onWrite: (name, value, inner) async {
          writeCalls++;
          if (failWrite) throw const StoreUnreadable(StoreNames.lock, 'write failed');
          return inner.write(name, value);
        },
      );

      // Failed setLockEnabled(true) must leave lockEnabled false so app pause does not lock the wallet.
      var notifications = 0;
      void listener() => notifications++;
      repo.addListener(listener);
      addTearDown(() => repo.removeListener(listener));

      await expectLater(repo.setLockEnabled(true), throwsA(isA<StoreUnreadable>()));
      expect(repo.lockEnabled, isFalse);
      expect(notifications, 0);
      repo.lock();
      expect(repo.unlocked, isTrue, reason: 'app pause must not lock wallet after a failed setLockEnabled(true)');

      // When lockUnreadable is true and setAside fails, lockUnreadable stays true and write is not called.
      repo
        ..lockEnabled = true
        ..unlocked = false
        ..lockUnreadable = true;
      failSetAside = true;
      writeCalls = 0;
      await expectLater(repo.setLockEnabled(false), throwsA(isA<StoreUnreadable>()));
      expect(setAsideCalls, 1);
      expect(writeCalls, 0);
      expect(repo.lockUnreadable, isTrue);
      expect(repo.lockEnabled, isTrue);
      expect(repo.unlocked, isFalse);

      // When setAside succeeds but write fails, lockUnreadable is cleared while lockEnabled stays true.
      failSetAside = false;
      await expectLater(repo.setLockEnabled(false), throwsA(isA<StoreUnreadable>()));
      expect(setAsideCalls, 2);
      expect(writeCalls, 1);
      expect(repo.lockUnreadable, isFalse);
      expect(repo.lockEnabled, isTrue);
      expect(repo.unlocked, isFalse);

      // Once write succeeds, lockEnabled and unlocked update and listeners are notified.
      failWrite = false;
      await repo.setLockEnabled(false);
      expect(repo.lockEnabled, isFalse);
      expect(repo.unlocked, isTrue);
      expect(notifications, 1);
    });

    testWidgets('StorageScreen _showOldPhrase ignores malformed values entries without throwing a cast error', (tester) async {
      const localAuthCh = MethodChannel('plugins.flutter.io/local_auth');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(localAuthCh, (call) async => false);
      addTearDown(() => messenger.setMockMethodCallHandler(localAuthCh, null));

      List<Object?> pluginValues = ['not-a-map', {'name': StoreNames.phrase, 'value': 123}];
      messenger.setMockMethodCallHandler(_storeCh, (call) async {
        if (call.method == 'readPluginFiles') {
          return {
            'present': true,
            'espOpens': true,
            'values': pluginValues,
            'unread': const <Object>[],
            'mirrors': const <String, String>{},
            'files': const <String, String>{},
          };
        }
        return null;
      });

      await tester.pumpWidget(MaterialApp(
        home: StorageScreen(
          outcome: StartOutcome(
            const StartRow(9, {Act.showPhraseFromOldStorage, Act.restore}),
            const StartFacts(secure: true, phrase: PhraseState.damaged, oldPhrase: true),
          ),
        ),
      ));

      await tester.tap(find.text('Show my recovery phrase'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Your recovery phrase'), findsOneWidget);
      expect(find.text('No recovery phrase could be read from the earlier storage.'), findsOneWidget);
      expect(find.textContaining('Nothing was changed'), findsNothing);

      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();

      pluginValues = ['not-a-map', {'name': StoreNames.phrase, 'value': kPhraseA}];
      await tester.tap(find.text('Show my recovery phrase'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(kPhraseA), findsOneWidget);
      expect(find.textContaining('Nothing was changed'), findsNothing);

      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
    });

    test('real PhraseActs._storeOpens gates setUpAgain strictly on store usability', () async {
      PhraseActs.storeOpens = origOpens;
      PhraseActs.inFlight = () async => throw StateError('funds check failed');

      var startFactsThrows = false;
      var startFactsOpens = true;
      String? phraseBehavior = 'unavailable'; // unavailable | damaged | ok
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_storeCh, (call) async {
        final a = (call.arguments as Map?)?.cast<String, Object?>() ?? const {};
        switch (call.method) {
          case 'open':
            return null;
          case 'startFacts':
            if (startFactsThrows) throw PlatformException(code: 'failed', message: 'startFacts failed');
            return {
              'staging': false,
              'secure': true,
              'aside': false,
              'importing': false,
              'current': {'opens': startFactsOpens, 'names': [StoreNames.phrase], 'asides': const <String>[], 'damaged': const <String>[]},
              'others': const <Object>[],
            };
          case 'read':
            if (a['name'] == StoreNames.phrase) {
              if (phraseBehavior == 'unavailable') throw PlatformException(code: 'unavailable', message: 'phrase read failed');
              if (phraseBehavior == 'damaged') throw PlatformException(code: 'damaged', message: 'phrase damaged');
              return kPhraseB;
            }
            return null;
          default:
            return null;
        }
      });

      // open() succeeds, read(phrase) throws unavailable, fundsInFlight fails -> gate(setUpAgain) passes.
      await PhraseActs.gate(PhraseAct.setUpAgain);

      // open() succeeds, read(phrase) succeeds, startFacts() throws -> gate(setUpAgain) passes.
      phraseBehavior = 'ok';
      startFactsThrows = true;
      await PhraseActs.gate(PhraseAct.setUpAgain);

      // open() succeeds, read(phrase) succeeds, startFacts() reports current.opens == false -> gate(setUpAgain) passes.
      startFactsThrows = false;
      startFactsOpens = false;
      await PhraseActs.gate(PhraseAct.setUpAgain);

      // open() succeeds, startFacts() opens, read(phrase) succeeds with live swap -> gate(setUpAgain) throws FundsInFlight.
      startFactsOpens = true;
      PhraseActs.inFlight = () async => ['A swap (t1)'];
      await expectLater(PhraseActs.gate(PhraseAct.setUpAgain), throwsA(isA<FundsInFlight>()));

      // open() succeeds, startFacts() opens, read(phrase) returns damaged (row 9, not closed store) with live swap -> still throws FundsInFlight.
      phraseBehavior = 'damaged';
      await expectLater(PhraseActs.gate(PhraseAct.setUpAgain), throwsA(isA<FundsInFlight>()));
    });

    testWidgets('post-start row 8 offers Try again on usable store without bypassing trade gate, and Set up again only when store cannot open', (tester) async {
      WalletRepository.useSecretStart = true;
      WalletRepository.gateNewPhrase = true;
      PhraseActs.storeOpens = origOpens;
      PhraseActs.inFlight = () async => ['A swap (t1)'];

      var bootCount = 1;
      var setAsideCount = 0;
      var failLock = true;
      var storeBroken = false;
      final dirs = <String, Map<String, String>>{
        'secure.1': {
          StoreNames.phrase: kPhraseB,
          ImportNames.done: jsonEncode({'files': {'FlutterSecureStorage.xml': '1:aa'}}),
        },
      };
      String currentDir() => (dirs.keys.where((k) => k.startsWith('secure.')).toList()..sort()).last;

      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_bootCh, (call) async => {'bootCount': bootCount, 'firstInstall': 1000});
      messenger.setMockMethodCallHandler(_storeCh, (call) async {
        final a = (call.arguments as Map?)?.cast<String, Object?>() ?? const {};
        final secKeys = dirs.keys.where((k) => k.startsWith('secure.')).toList()..sort();
        final asideKeys = dirs.keys.where((k) => k.startsWith('aside.')).toList()..sort();
        switch (call.method) {
          case 'recoverAtStart':
            return null;
          case 'open':
            if (storeBroken) throw PlatformException(code: 'unavailable', message: 'store key lost');
            return null;
          case 'build':
            dirs['secure.${dirs.length + 1}'] = {};
            return null;
          case 'setStoreAside':
            setAsideCount++;
            final cur = secKeys.last;
            final n = int.parse(cur.split('.').last);
            dirs['aside.$n'] = dirs.remove(cur)!;
            return n;
          case 'startFacts':
            Map<String, Object?> holds(Map<String, String> m) => {
                  'opens': true,
                  'names': (m.keys.toList()..sort()),
                  'asides': const <String>[],
                  'damaged': const <String>[],
                };
            return {
              'staging': false,
              'secure': secKeys.isNotEmpty,
              'aside': asideKeys.isNotEmpty,
              'importing': false,
              'current': secKeys.isEmpty ? null : (storeBroken ? {'opens': false} : holds(dirs[secKeys.last]!)),
              'others': [
                for (final k in [...secKeys.take(secKeys.length > 1 ? secKeys.length - 1 : 0), ...asideKeys])
                  {'dir': k, ...holds(dirs[k]!)},
              ],
            };
          case 'readOtherStore':
            final d = dirs[a['dir'] as String];
            return d == null ? null : {'values': Map<String, String>.from(d), 'unread': const <String>[]};
          case 'pluginFingerprints':
            return <String, String>{};
          case 'readPluginFiles':
            return const {'present': false, 'espOpens': true, 'values': <Object>[], 'unread': <Object>[], 'mirrors': <String, String>{}, 'files': <String, String>{}};
          case 'names':
            return dirs[currentDir()]!.keys.toList()..sort();
          case 'read':
            return dirs[currentDir()]![a['name'] as String];
          case 'write':
            dirs[currentDir()]![a['name'] as String] = a['value'] as String;
            return null;
          case 'commit':
            final cur = dirs[currentDir()]!;
            cur.addAll((a['writes'] as Map).cast<String, String>());
            for (final d in (a['deletes'] as List).cast<String>()) {
              cur.remove(d);
            }
            return null;
          default:
            return null;
        }
      });

      AppStore.instance = _CustomAppStore(
        SecretStoreAppStore(),
        onRead: (name, inner) async {
          if (name == StoreNames.lock && failLock) throw StateError('transient post-start lock exception');
          return inner.read(name);
        },
      );

      // (1) Usable store + live swap: boot 1 and boot 2 offer Try again, NEVER Set up again.
      await tester.runAsync(() async {
        await WalletRepository.instance.restart();
        expect(WalletRepository.instance.start?.row.number, 8);
        expect(WalletRepository.instance.start?.row.acts, contains(Act.tryAgain));
        expect(WalletRepository.instance.start?.row.acts, isNot(contains(Act.setUpAgain)));
        bootCount = 2;
        await WalletRepository.instance.restart();
      });
      final usableRow8 = WalletRepository.instance.start!;
      expect(usableRow8.row.number, 8);
      expect(usableRow8.row.acts, contains(Act.tryAgain));
      expect(usableRow8.row.acts, isNot(contains(Act.setUpAgain)));
      await expectLater(PhraseActs.gate(PhraseAct.setUpAgain), throwsA(isA<FundsInFlight>()));

      // Tapping Try again once transient error clears recovers cleanly to the wallet without setting aside.
      await tester.pumpWidget(MaterialApp(home: StorageScreen(outcome: usableRow8)));
      expect(find.textContaining('Your storage is intact'), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
      expect(find.text('Set up again'), findsNothing);
      failLock = false;
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();

      expect(setAsideCount, 0);
      expect(WalletRepository.instance.start?.row.number, 13);
      expect(WalletRepository.instance.hasWallet, isTrue);

      // (2) Store genuinely does not open across 2 boots -> row 8 offers Set up again and succeeds cleanly.
      storeBroken = true;
      bootCount = 3;
      await tester.runAsync(() async {
        await WalletRepository.instance.restart();
        expect(WalletRepository.instance.start?.row.number, 8);
        expect(WalletRepository.instance.start?.row.acts, isNot(contains(Act.tryAgain)));
        expect(WalletRepository.instance.start?.row.acts, isNot(contains(Act.setUpAgain)));
        bootCount = 4;
        await WalletRepository.instance.restart();
      });
      final closedRow8 = WalletRepository.instance.start!;
      expect(closedRow8.row.number, 8);
      expect(closedRow8.row.acts, contains(Act.setUpAgain));
      expect(closedRow8.row.acts, isNot(contains(Act.tryAgain)));

      await tester.pumpWidget(MaterialApp(home: StorageScreen(outcome: closedRow8)));
      await tester.tap(find.text('Set up again'));
      await tester.pumpAndSettle();
      // Keep storeBroken true during gate check; once setStoreAside runs, the new secure.2 opens cleanly.
      await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Set up again')));
      await tester.pumpAndSettle();

      expect(find.textContaining('Not while trades are in progress.'), findsNothing);
      expect(setAsideCount, 1);
      expect(dirs.containsKey('aside.1'), isTrue);
    });

    test('SecretStart.runSafely catch offers Try again when store opens and Set up again only when closed after 2 boots', () async {
      PhraseActs.storeOpens = origOpens;
      PhraseActs.inFlight = fundsInFlight;
      var bootCount = 1;
      var recoverThrows = true;
      var storeBroken = false;
      final dirs = <String, Map<String, String>>{
        'secure.1': {
          StoreNames.phrase: kPhraseB,
          ImportNames.done: jsonEncode({'files': {'FlutterSecureStorage.xml': '1:aa'}}),
          'import.file.FlutterSecureStorage.xml': 'copy',
          ImportNames.unread: jsonEncode([
            {'store': 'ambra.subswaps', 'stored': '${StoreNames.readablePrefix}ambra.subswaps', 'raw': 'enc:sub', 'mayBePhrase': false, 'why': 'BadPaddingException'},
          ]),
        },
      };
      String currentDir() => (dirs.keys.where((k) => k.startsWith('secure.')).toList()..sort()).last;

      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_bootCh, (call) async => {'bootCount': bootCount, 'firstInstall': 1000});
      messenger.setMockMethodCallHandler(_storeCh, (call) async {
        final a = (call.arguments as Map?)?.cast<String, Object?>() ?? const {};
        final secKeys = dirs.keys.where((k) => k.startsWith('secure.')).toList()..sort();
        final asideKeys = dirs.keys.where((k) => k.startsWith('aside.')).toList()..sort();
        switch (call.method) {
          case 'recoverAtStart':
            if (recoverThrows) throw StateError('transient recover error');
            return null;
          case 'open':
            if (storeBroken) throw PlatformException(code: 'unavailable', message: 'keystore unavailable');
            return null;
          case 'build':
            dirs['secure.${dirs.length + 1}'] = {};
            return null;
          case 'setStoreAside':
            final cur = secKeys.last;
            final n = int.parse(cur.split('.').last);
            dirs['aside.$n'] = dirs.remove(cur)!;
            return n;
          case 'startFacts':
            Map<String, Object?> holds(Map<String, String> m) => {
                  'opens': true,
                  'names': (m.keys.toList()..sort()),
                  'asides': const <String>[],
                  'damaged': const <String>[],
                };
            return {
              'staging': false,
              'secure': secKeys.isNotEmpty,
              'aside': asideKeys.isNotEmpty,
              'importing': false,
              'current': secKeys.isEmpty ? null : (storeBroken ? {'opens': false} : holds(dirs[secKeys.last]!)),
              'others': [
                for (final k in [...secKeys.take(secKeys.length > 1 ? secKeys.length - 1 : 0), ...asideKeys])
                  {'dir': k, ...holds(dirs[k]!)},
              ],
            };
          case 'readOtherStore':
            final d = dirs[a['dir'] as String];
            return d == null ? null : {'values': Map<String, String>.from(d), 'unread': const <String>[]};
          case 'pluginFingerprints':
            return <String, String>{};
          case 'readPluginFiles':
            return {
              'present': true,
              'espOpens': false,
              'values': [
                {'name': StoreNames.phrase, 'esp': false, 'value': kPhraseB, 'moved': false},
              ],
              'unread': [
                {'name': 'ambra.subswaps', 'stored': '${StoreNames.readablePrefix}ambra.subswaps', 'esp': false, 'raw': 'enc:sub', 'mayBePhrase': false, 'why': 'BadPaddingException', 'moved': false},
              ],
              'mirrors': <String, String>{},
              'files': {'FlutterSecureStorage.xml': '1:aa'},
            };
          case 'names':
            return dirs[currentDir()]!.keys.toList()..sort();
          case 'read':
            return dirs[currentDir()]![a['name'] as String];
          case 'write':
            dirs[currentDir()]![a['name'] as String] = a['value'] as String;
            return null;
          case 'commit':
            final cur = dirs[currentDir()]!;
            cur.addAll((a['writes'] as Map).cast<String, String>());
            for (final d in (a['deletes'] as List).cast<String>()) {
              cur.remove(d);
            }
            return null;
          default:
            return null;
        }
      });
      AppStore.instance = SecretStoreAppStore();

      // Usable store with transient SecretStart.run failure across 2 boots -> Try again, NOT Set up again.
      final o1 = await SecretStart.runSafely();
      expect(o1.row.number, 8);
      expect(o1.row.acts, contains(Act.tryAgain));
      expect(o1.row.acts, isNot(contains(Act.setUpAgain)));
      bootCount = 2;
      final o2 = await SecretStart.runSafely();
      expect(o2.row.number, 8);
      expect(o2.row.acts, contains(Act.tryAgain));
      expect(o2.row.acts, isNot(contains(Act.setUpAgain)));
      await expectLater(PhraseActs.gate(PhraseAct.setUpAgain), throwsA(isA<FundsInFlight>()));

      // Closed store after 2 boots -> Set up again offered and allowed; row 9 trade gate remains intact.
      storeBroken = true;
      final o3 = await SecretStart.runSafely();
      expect(o3.row.number, 8);
      expect(o3.row.acts, contains(Act.setUpAgain));
      expect(o3.row.acts, isNot(contains(Act.tryAgain)));

      await PhraseActs.gate(PhraseAct.setUpAgain);
      await SecretStore.setStoreAside();
      recoverThrows = false;
      storeBroken = false;
      final next = await SecretStart.runSafely();
      expect(dirs.containsKey('aside.1'), isTrue);
      expect(next.row.number, 9);

      // Row 9 still blocks another phrase while import.unread is unresolved, and allows the released phrase.
      await expectLater(WalletRepository.instance.persistNewWallet(kPhraseA), throwsA(isA<FundsInFlight>()));
      final kept = await PhraseActs.kept();
      expect(kept.map((k) => k.phrase), contains(kPhraseB));
      await PhraseActs.useKept(kept.firstWhere((k) => k.phrase == kPhraseB));
      expect(dirs[currentDir()]![StoreNames.phrase], kPhraseB);
    });

    testWidgets('wallet-switch screens (useKept, pick, setUpAgain, persistNewWallet) forget open-wallet StakeHoldings', (tester) async {
      WalletRepository.useSecretStart = true;
      WalletRepository.gateNewPhrase = false;
      PhraseActs.inFlight = () async => [];
      PhraseActs.storeOpens = () async => false;
      AppStore.instance = SecretStoreAppStore();

      final holdings = StakeHoldings.instance;
      addTearDown(holdings.clear);

      void seedHoldings() {
        holdings.debugSet(const []);
        holdings.idleAsked = true;
      }

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_storeCh, (call) async {
        final a = (call.arguments as Map?)?.cast<String, Object?>() ?? const {};
        switch (call.method) {
          case 'names':
            return storeMem.keys.toList()..sort();
          case 'read':
            return storeMem[a['name'] as String];
          case 'write':
            storeMem[a['name'] as String] = a['value'] as String;
            return null;
          case 'commit':
            storeMem.addAll((a['writes'] as Map).cast<String, String>());
            for (final d in (a['deletes'] as List).cast<String>()) {
              storeMem.remove(d);
            }
            return null;
          case 'setStoreAside':
            storeMem.clear();
            return 1;
          case 'recoverAtStart':
            return null;
          case 'startFacts':
            return {
              'staging': false,
              'secure': true,
              'aside': false,
              'importing': false,
              'current': {'opens': true, 'names': storeMem.keys.toList(), 'asides': <String>[], 'damaged': <String>[]},
              'others': <Object>[],
            };
          case 'pluginFileCount':
            return 0;
          case 'readPluginFiles':
            return {'present': false, 'espOpens': true, 'values': <Object>[], 'unread': <Object>[], 'mirrors': <String, String>{}, 'files': <String, String>{}};
          default:
            return null;
        }
      });

      // (1) KeptPhrasesScreen useKept (walletOpen: false) clears StakeHoldings + idleAsked.
      storeMem['kept.phrase.1'] = jsonEncode({'store': StoreNames.phrase, 'value': kPhraseA, 'from': 'encrypted'});
      seedHoldings();
      final genBeforeUseKept = holdings.generation;
      await tester.pumpWidget(const MaterialApp(home: KeptPhrasesScreen(walletOpen: false)));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open this wallet'));
      await tester.pumpAndSettle();
      expect(holdings.readAt, isNull);
      expect(holdings.idleAsked, isFalse);
      expect(holdings.generation, greaterThan(genBeforeUseKept));

      // (2) StorageScreen row 12 pick clears StakeHoldings + idleAsked.
      seedHoldings();
      final genBeforePick = holdings.generation;
      const choiceA = PhraseChoice(kPhraseA, Source.encrypted, usedLast: true);
      const choiceB = PhraseChoice(kPhraseB, Source.readable, usedLast: false);
      await tester.pumpWidget(MaterialApp(
        home: StorageScreen(
          outcome: StartOutcome(
            const StartRow(12, {Act.pickPhrase}),
            const StartFacts(secure: true),
            choices: const [choiceA, choiceB],
          ),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open this wallet').first);
      await tester.pumpAndSettle();
      expect(holdings.readAt, isNull);
      expect(holdings.idleAsked, isFalse);
      expect(holdings.generation, greaterThan(genBeforePick));

      // (3) StorageScreen setUpAgain clears StakeHoldings + idleAsked.
      seedHoldings();
      final genBeforeSetUp = holdings.generation;
      await tester.pumpWidget(MaterialApp(
        home: StorageScreen(
          outcome: StartOutcome(
            const StartRow(8, {Act.restart, Act.setUpAgain}),
            const StartFacts(secure: true, store: StoreState.unavailableTwoBoots),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Set up again'));
      await tester.pumpAndSettle();
      await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Set up again')));
      await tester.pumpAndSettle();
      expect(holdings.readAt, isNull);
      expect(holdings.idleAsked, isFalse);
      expect(holdings.generation, greaterThan(genBeforeSetUp));

      // (4) WalletRepository.persistNewWallet (restore/create path) clears StakeHoldings + idleAsked.
      seedHoldings();
      final genBeforePersist = holdings.generation;
      await WalletRepository.instance.persistNewWallet(kPhraseB);
      expect(holdings.readAt, isNull);
      expect(holdings.idleAsked, isFalse);
      expect(holdings.generation, greaterThan(genBeforePersist));
    });

    testWidgets('KeptPhrasesScreen openInstead does not clear open wallet on refusal or commit failure, and clears only after success',
        (tester) async {
      WalletRepository.useSecretStart = true;
      AppStore.instance = SecretStoreAppStore();

      final holdings = StakeHoldings.instance;
      addTearDown(holdings.clear);

      var failCommit = false;
      bool? holdingsIntactDuringCommit;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_storeCh, (call) async {
        final a = (call.arguments as Map?)?.cast<String, Object?>() ?? const {};
        switch (call.method) {
          case 'names':
            return storeMem.keys.toList()..sort();
          case 'read':
            return storeMem[a['name'] as String];
          case 'commit':
            holdingsIntactDuringCommit = holdings.readAt != null && holdings.idleAsked;
            if (failCommit) {
              throw PlatformException(code: 'store_unavailable', message: 'commit failed');
            }
            storeMem.addAll((a['writes'] as Map).cast<String, String>());
            for (final d in (a['deletes'] as List).cast<String>()) {
              storeMem.remove(d);
            }
            return null;
          case 'recoverAtStart':
            return null;
          case 'startFacts':
            return {
              'staging': false,
              'secure': true,
              'aside': false,
              'importing': false,
              'current': {'opens': true, 'names': storeMem.keys.toList(), 'asides': <String>[], 'damaged': <String>[]},
              'others': <Object>[],
            };
          case 'pluginFileCount':
            return 0;
          case 'readPluginFiles':
            return {'present': false, 'espOpens': true, 'values': <Object>[], 'unread': <Object>[], 'mirrors': <String, String>{}, 'files': <String, String>{}};
          default:
            return null;
        }
      });

      storeMem[StoreNames.phrase] = kPhraseA;
      storeMem['kept.phrase.1'] = jsonEncode({'store': StoreNames.phrase, 'value': kPhraseB, 'from': 'encrypted'});
      holdings.debugSet(const []);
      holdings.idleAsked = true;
      await WalletCache.saveBtc('55555');
      final genBefore = holdings.generation;

      await tester.pumpWidget(const MaterialApp(home: KeptPhrasesScreen(walletOpen: true)));
      await tester.pumpAndSettle();

      // (a) FundsInFlight refusal: open wallet's holdings and cache stay intact.
      PhraseActs.releasedPhrase = () async => kPhraseA;
      PhraseActs.inFlight = () async => ['A swap (sub-01)'];
      await tester.tap(find.text('Open this wallet instead'));
      await tester.pumpAndSettle();
      await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Open')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Not while trades are in progress'), findsOneWidget);
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(holdings.readAt, isNotNull, reason: 'FundsInFlight refusal must not clear StakeHoldings');
      expect(holdings.idleAsked, isTrue);
      expect(holdings.generation, genBefore);
      expect(await WalletCache.loadBtc(), '55555');

      // (b) Commit failure after gate passes: open wallet's holdings and cache STILL stay intact.
      PhraseActs.inFlight = () async => [];
      failCommit = true;
      await tester.tap(find.text('Open this wallet instead'));
      await tester.pumpAndSettle();
      await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Open')));
      await tester.pumpAndSettle();
      expect(find.text('That did not finish. Nothing was changed; try again.'), findsOneWidget);
      expect(holdingsIntactDuringCommit, isTrue, reason: 'forgetOpenWallet must not run before openInstead commits');
      expect(holdings.readAt, isNotNull, reason: 'failed openInstead commit must not clear StakeHoldings');
      expect(holdings.idleAsked, isTrue);
      expect(holdings.generation, genBefore);
      expect(await WalletCache.loadBtc(), '55555', reason: 'failed openInstead commit must not clear WalletCache');

      // (c) Successful openInstead: holdings are intact during commit, then cleared strictly after commit succeeds.
      failCommit = false;
      holdingsIntactDuringCommit = null;
      await tester.tap(find.text('Open this wallet instead'));
      await tester.pumpAndSettle();
      await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Open')));
      await tester.pumpAndSettle();
      expect(holdingsIntactDuringCommit, isTrue, reason: 'forgetOpenWallet must run strictly after openInstead succeeds');
      expect(storeMem[StoreNames.phrase], kPhraseB);
      expect(holdings.readAt, isNull);
      expect(holdings.idleAsked, isFalse);
      expect(holdings.generation, greaterThan(genBefore));
      expect(await WalletCache.loadBtc(), isNull);
    });
  });
}
