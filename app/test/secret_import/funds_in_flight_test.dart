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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final origStore = AppStore.instance;
  final origMirror = TradeListStore.mirror;
  final origInFlight = PhraseActs.inFlight;
  final origReleased = PhraseActs.releasedPhrase;
  final origOpens = PhraseActs.storeOpens;
  final origGateNew = WalletRepository.gateNewPhrase;
  final origUseSecretStart = WalletRepository.useSecretStart;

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
    StartPrefs.get = SharedPreferences.getInstance;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_secureCh, null);
    messenger.setMockMethodCallHandler(_storeCh, null);
  });

  group('direct production fundsInFlight()', () {
    test('empty stores return nothing in flight', () async {
      expect(await fundsInFlight(), isEmpty);
    });

    test('in-flight LnTakeRecord is reported and blocks switching, removing, and replacing the phrase; failed does not', () async {
      await LnTakeStore.save(LnTakeRecord(
        id: 'lntake-failed',
        state: 'failed',
        side: 'buy',
        asset: 'aa11',
        assetAtoms: BigInt.from(100),
        quoteAtoms: BigInt.from(200),
        startedMs: 10,
      ));
      expect(await fundsInFlight(), isEmpty, reason: 'a terminal failed take never blocks phrase acts');

      await LnTakeStore.save(LnTakeRecord(
        id: 'lntake-live1',
        state: 'inflight',
        side: 'sell',
        asset: 'aa11',
        assetAtoms: BigInt.from(1000),
        quoteAtoms: BigInt.from(5000),
        startedMs: 20,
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
  });
}
