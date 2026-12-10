// What the person sees of the one-mode upgrade: the records it set aside, each with Resume and
// Dismiss, in plain words; and, when the secure store cannot be opened, a screen that offers no way
// to create a wallet.

import 'package:ambra/src/data/secure_store.dart';
import 'package:ambra/src/data/trade_slots.dart';
import 'package:ambra/src/screens/found_again_card.dart';
import 'package:ambra/src/screens/onboarding.dart' show WelcomeScreen;
import 'package:ambra/src/data/wallet_repository.dart';
import 'package:ambra/src/screens/storage_unavailable_screen.dart';
import 'package:ambra/src/data/stored_registry.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('each record set aside is listed in plain words, with Resume and Dismiss', (t) async {
    final items = [
      FoundAgain(listKey: kSubswapsKey, record: {'id': 'r1', 'broadcastAt': DateTime.utc(2026, 8, 3, 12).millisecondsSinceEpoch}),
      const FoundAgain(listKey: kBridgesKey, record: {'id': 'b1'}),
      const FoundAgain(listKey: kLnTakesKey, record: {'id': 'l1'}),
    ];
    await t.pumpWidget(MaterialApp(home: Scaffold(body: ListView(children: [FoundAgainCard(load: () async => items)]))));
    await t.pumpAndSettle();
    expect(find.text(FoundAgainWords.title), findsOneWidget);
    expect(find.textContaining("can't tell whether"), findsOneWidget);
    expect(find.text('A swap between Lightning and the chain, started 3 Aug 2026'), findsOneWidget);
    expect(find.text('An asset bought with Bitcoin over Lightning, started before this update'), findsOneWidget);
    expect(find.byKey(const ValueKey('foundAgainResume-r1')), findsOneWidget);
    expect(find.byKey(const ValueKey('foundAgainDismiss-b1')), findsOneWidget);
    // A Lightning trade locked nothing here: no Resume that would do nothing, and it says what to do.
    expect(find.byKey(const ValueKey('foundAgainResume-l1')), findsNothing);
    expect(find.text(FoundAgainWords.lightningNote), findsOneWidget);
    expect(find.byKey(const ValueKey('foundAgainDismiss-l1')), findsOneWidget);
    // No machinery in what it says.
    for (final w in t.widgetList<Text>(find.byType(Text))) {
      expect(w.data ?? '', isNot(matches(RegExp(r'preimage|HTLC|encrypted|mirror|listKey', caseSensitive: false))));
    }
  });

  testWidgets('nothing set aside: nothing shown', (t) async {
    await t.pumpWidget(MaterialApp(home: Scaffold(body: FoundAgainCard(load: () async => const []))));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('foundAgain')), findsNothing);
  });

  testWidgets('Dismiss says coins can be lost', (t) async {
    final items = [const FoundAgain(listKey: kSubswapsKey, record: {'id': 'r1'})];
    await t.pumpWidget(MaterialApp(home: Scaffold(body: ListView(children: [FoundAgainCard(load: () async => items)]))));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('foundAgainDismiss-r1')));
    await t.pumpAndSettle();
    expect(find.text(FoundAgainWords.dismissBody), findsOneWidget);
    expect(FoundAgainWords.dismissBody, contains('coins can be lost'));
  });

  testWidgets('a record whose wallet cannot be told says so, and is never called another wallet\'s', (t) async {
    final items = [
      const FoundAgain(listKey: kSubSellsKey, record: {'id': 'u1'}, owned: false, ownerUnknown: true),
      const FoundAgain(listKey: kSubSellsKey, record: {'id': 'o1'}, owned: false),
    ];
    await t.pumpWidget(MaterialApp(home: Scaffold(body: ListView(children: [FoundAgainCard(load: () async => items)]))));
    await t.pumpAndSettle();
    expect(find.text(kOwnerUnknownRecord), findsOneWidget);
    expect(find.text(kNotThisWalletsRecord), findsOneWidget, reason: 'only the record another wallet\'s key names');
    expect(find.byKey(const ValueKey('foundAgainResume-u1')), findsNothing);
  });

  testWidgets('the storage screen says to close and reopen, and warns before a restore; no new wallet', (t) async {
    // The store did not open: nothing can be written, so no restore is offered.
    SecureSession.state = SecureState.unavailable;
    await t.pumpWidget(const MaterialApp(home: StorageUnavailableScreen()));
    await t.pumpAndSettle();
    expect(find.text('Restore from recovery phrase'), findsNothing);
    // A read was refused with no proof that the store opened (it may be the plugin's plain fallback):
    // nothing can be written, so no restore is offered; the way out is to restart, then set up again.
    SecureSession.state = SecureState.refused;
    WalletRepository.instance.phraseUnreadable = false;
    await t.pumpWidget(const MaterialApp(home: StorageUnavailableScreen(key: ValueKey('refused'))));
    await t.pumpAndSettle();
    expect(find.text(StorageUnavailableScreen.title), findsOneWidget);
    expect(find.textContaining('Close Ambra and open it again'), findsOneWidget);
    expect(find.text('Restore from recovery phrase'), findsNothing);
    // The store is proven open and only the phrase is refused: a restore can be written, after the warning.
    WalletRepository.instance.phraseUnreadable = true;
    await t.pumpWidget(const MaterialApp(home: StorageUnavailableScreen(key: ValueKey('again'))));
    await t.pumpAndSettle();
    expect(find.text('Try again'), findsNothing, reason: 'it cannot work in this session');
    expect(find.textContaining('Create'), findsNothing);
    expect(find.textContaining('new wallet'), findsNothing);
    await t.tap(find.text('Restore from recovery phrase'));
    await t.pumpAndSettle();
    expect(find.text(StorageUnavailableScreen.restoreBody), findsOneWidget);
    expect(StorageUnavailableScreen.restoreBody, contains('replaces the wallet on this phone'));
    WalletRepository.instance.phraseUnreadable = false;
    SecureSession.reset();
  });

  test('the words promise only what each row offers', () {
    // Resume is offered only on rows of the open wallet; Remove on every other row.
    expect(FoundAgainWords.intro, contains('Where Resume is offered'));
    expect(FoundAgainWords.intro, contains('Dismiss or Remove'));
    // A trade whose wallet cannot be told does not carry on after a restore.
    expect(StorageUnavailableScreen.phraseNext, contains('Those Ambra can tell belong to the wallet you restore carry on'));
    expect(StorageUnavailableScreen.phraseNext, contains('cannot tell whose they are'));
  });

  testWidgets('only the phrase cannot be read: its own words, a restore, and never Set up again', (t) async {
    SecureSession.state = SecureState.refused;
    WalletRepository.instance.phraseUnreadable = true;
    WalletRepository.instance.canSetUpAgain = false;
    await t.pumpWidget(const MaterialApp(home: StorageUnavailableScreen()));
    await t.pumpAndSettle();
    expect(find.text(StorageUnavailableScreen.phraseTitle), findsOneWidget);
    expect(find.text(StorageUnavailableScreen.phraseBody), findsOneWidget);
    expect(find.text(StorageUnavailableScreen.phraseNext), findsOneWidget);
    expect(find.text(StorageUnavailableScreen.title), findsNothing, reason: 'the storage did open');
    expect(find.text('Restore from recovery phrase'), findsOneWidget);
    expect(find.text(StorageUnavailableScreen.setUpAgainLabel), findsNothing);
    WalletRepository.instance.phraseUnreadable = false;
    SecureSession.reset();
  });

  testWidgets('values read but the plugin\'s file cannot be read: restart, and the phrase; never Set up again',
      (t) async {
    SecureSession.state = SecureState.unavailable;
    WalletRepository.instance.storageUnchecked = true;
    WalletRepository.instance.canSetUpAgain = false;
    await t.pumpWidget(const MaterialApp(home: StorageUnavailableScreen()));
    await t.pumpAndSettle();
    expect(find.text(StorageUnavailableScreen.title), findsOneWidget);
    expect(find.text(StorageUnavailableScreen.body), findsOneWidget);
    expect(find.text(StorageUnavailableScreen.cannotCheck), findsOneWidget);
    expect(StorageUnavailableScreen.cannotCheck,
        endsWith('If this continues, restore your wallet from its recovery phrase in Ambra on another phone.'),
        reason: 'it says what to do');
    expect(find.text(StorageUnavailableScreen.restartFirst), findsNothing);
    expect(find.text(StorageUnavailableScreen.setUpAgainLabel), findsNothing, reason: 'it could not move the file');
    expect(find.text('Restore from recovery phrase'), findsNothing);
    WalletRepository.instance.storageUnchecked = false;
    SecureSession.reset();
  });

  testWidgets('a wallet was here and its phrase is gone: the welcome screen says so and offers Restore first',
      (t) async {
    // The test font draws every glyph as a full square, wider than any real font: the welcome screen's
    // own layout overflows in it with or without this sentence, which takes the description's place.
    final orig = FlutterError.onError;
    FlutterError.onError = (d) {
      if ('${d.exception}'.contains('overflowed')) return;
      orig?.call(d);
    };
    addTearDown(() => FlutterError.onError = orig);
    WalletRepository.instance.walletWasHere = true;
    addTearDown(() => WalletRepository.instance.walletWasHere = false);
    await t.pumpWidget(const MaterialApp(home: WelcomeScreen()));
    await t.pumpAndSettle();
    expect(find.text(WelcomeScreen.walletGone), findsOneWidget);
    final restore = t.getTopLeft(find.text('Import a recovery phrase')).dy;
    final create = t.getTopLeft(find.text('Create new wallet')).dy;
    expect(restore, lessThan(create), reason: 'Restore first');
    WalletRepository.instance.walletWasHere = false;
    await t.pumpWidget(const MaterialApp(home: WelcomeScreen(key: ValueKey('fresh'))));
    await t.pumpAndSettle();
    expect(find.text(WelcomeScreen.walletGone), findsNothing);
    expect(t.getTopLeft(find.text('Create new wallet')).dy, lessThan(t.getTopLeft(find.text('Import a recovery phrase')).dy));
  });
}
