// Direct production tests of fundsInFlight(), unread imported record stores, AppStore.setAside error
// propagation, and the storage / removal screens' user-facing wording and commit-pending handling.

import 'dart:convert';

import 'package:ambra/src/data/app_store.dart';
import 'package:ambra/src/data/funds_in_flight.dart';
import 'package:ambra/src/data/ln_take_service.dart';
import 'package:ambra/src/data/lsp_client.dart' show SubOffer;
import 'package:ambra/src/data/placed_orders.dart';
import 'package:ambra/src/data/secret_import/phrase_acts.dart';
import 'package:ambra/src/data/secret_import/secret_start.dart';
import 'package:ambra/src/data/secret_import/start_rows.dart';
import 'package:ambra/src/data/secret_import/value_rule.dart';
import 'package:ambra/src/data/subasset_buy_service.dart';
import 'package:ambra/src/data/subasset_sell_service.dart';
import 'package:ambra/src/data/subswap_service.dart';
import 'package:ambra/src/data/trade_slots.dart';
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

import 'released_phone.dart' show kPhraseA, kPhraseB;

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
  _CustomAppStore(this._inner, {this.onRead, this.onWrite});
  final AppStore _inner;
  final Future<String?> Function(String name, AppStore inner)? onRead;
  final Future<void> Function(String name, String value, AppStore inner)? onWrite;

  @override
  Future<String?> read(String name) => onRead != null ? onRead!(name, _inner) : _inner.read(name);
  @override
  Future<void> write(String name, String value) => onWrite != null ? onWrite!(name, value, _inner) : _inner.write(name, value);
  @override
  Future<void> delete(String name) => _inner.delete(name);
  @override
  Future<void> setAside(String name) => _inner.setAside(name);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final origStore = AppStore.instance;
  final origMirror = TradeListStore.mirror;
  final origInFlight = PhraseActs.inFlight;
  final origReleased = PhraseActs.releasedPhrase;
  final origOpens = PhraseActs.storeOpens;
  final origGateNew = WalletRepository.gateNewPhrase;
  final origUseSecretStart = WalletRepository.useSecretStart;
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
    PhraseActs.inFlight = fundsInFlight;
    PhraseActs.releasedPhrase = () async => kPhraseB;
    PhraseActs.storeOpens = () async => true;
    WalletRepository.gateNewPhrase = true;
    WalletRepository.useSecretStart = false;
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
    PhraseActs.inFlight = origInFlight;
    PhraseActs.releasedPhrase = origReleased;
    PhraseActs.storeOpens = origOpens;
    WalletRepository.gateNewPhrase = origGateNew;
    WalletRepository.useSecretStart = origUseSecretStart;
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

    testWidgets('StorageScreen Set up again from post-start row 8 succeeds when SecretStore.open succeeds and a trade is in flight', (tester) async {
      WalletRepository.useSecretStart = true;
      WalletRepository.gateNewPhrase = true;
      var bootCount = 1;
      var setAsideCount = 0;
      var failLock = true;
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
          case 'open':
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
              'current': secKeys.isEmpty ? null : holds(dirs[secKeys.last]!),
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
          if (name == StoreNames.lock && failLock) throw StateError('unexpected post-start lock exception');
          return inner.read(name);
        },
      );
      PhraseActs.inFlight = () async => ['A swap (t1)'];
      PhraseActs.storeOpens = () async {
        await SecretStore.open();
        return true;
      };

      await tester.runAsync(() async {
        await WalletRepository.instance.restart();
        expect(WalletRepository.instance.start?.row.number, 8);
        expect(WalletRepository.instance.start?.row.acts, isNot(contains(Act.setUpAgain)));
        bootCount = 2;
        await WalletRepository.instance.restart();
      });
      final row8 = WalletRepository.instance.start!;
      expect(row8.row.number, 8);
      expect(row8.row.acts, contains(Act.setUpAgain));
      expect(row8.storeUnusable, isTrue);

      failLock = false;
      await tester.pumpWidget(MaterialApp(home: StorageScreen(outcome: row8)));
      await tester.tap(find.text('Set up again'));
      await tester.pumpAndSettle();
      await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Set up again')));
      await tester.pumpAndSettle();

      expect(find.textContaining('Not while trades are in progress.'), findsNothing);
      expect(setAsideCount, 1);
      expect(dirs.containsKey('aside.1'), isTrue, reason: 'previous store kept aside untouched');
      expect(WalletRepository.instance.start?.row.number, 9);
    });

    test('post-start row 8 Set up again works with real fundsInFlight and unread trade while preserving row 9 trade gate', () async {
      WalletRepository.useSecretStart = true;
      WalletRepository.gateNewPhrase = true;
      var bootCount = 1;
      var failLock = true;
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
          case 'open':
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
              'current': secKeys.isEmpty ? null : holds(dirs[secKeys.last]!),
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

      AppStore.instance = _CustomAppStore(
        SecretStoreAppStore(),
        onRead: (name, inner) async {
          if (name == StoreNames.lock && failLock) throw StateError('unexpected post-start lock exception');
          return inner.read(name);
        },
      );
      PhraseActs.inFlight = fundsInFlight;
      PhraseActs.storeOpens = () async {
        await SecretStore.open();
        return true;
      };
      PhraseActs.releasedPhrase = () async => kPhraseB;

      // Usable store: direct gate(setUpAgain) with storeOpens == true and unread trade MUST still refuse.
      await expectLater(PhraseActs.gate(PhraseAct.setUpAgain), throwsA(isA<FundsInFlight>()));

      // 2 boots of post-start lock failure land on row 8 with Act.setUpAgain and storeUnusable == true.
      await WalletRepository.instance.restart();
      bootCount = 2;
      await WalletRepository.instance.restart();
      final row8 = WalletRepository.instance.start!;
      expect(row8.row.number, 8);
      expect(row8.row.acts, contains(Act.setUpAgain));
      expect(row8.storeUnusable, isTrue);

      // Set up again from post-start row 8 succeeds without deleting anything.
      failLock = false;
      await PhraseActs.gate(PhraseAct.setUpAgain, storeUnusable: row8.storeUnusable);
      await SecretStore.setStoreAside();
      await WalletRepository.instance.restart();
      expect(dirs.containsKey('aside.1'), isTrue);
      expect(WalletRepository.instance.start?.row.number, 9);

      // On row 9, import.unread was brought into secure.2 so trade protection still blocks another phrase.
      await expectLater(WalletRepository.instance.persistNewWallet(kPhraseA), throwsA(isA<FundsInFlight>()));
      // Opening the released phrase is allowed.
      final kept = await PhraseActs.kept();
      expect(kept.map((k) => k.phrase), contains(kPhraseB));
      await PhraseActs.useKept(kept.firstWhere((k) => k.phrase == kPhraseB));
      expect(dirs[currentDir()]![StoreNames.phrase], kPhraseB);
    });
  });
}
