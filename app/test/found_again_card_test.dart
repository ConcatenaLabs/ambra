// What the person sees of the one-mode upgrade: the records it set aside, each with Resume and
// Dismiss, in plain words; and, when the secure store cannot be opened, a screen that offers no way
// to create a wallet.

import 'package:ambra/src/data/trade_slots.dart';
import 'package:ambra/src/screens/found_again_card.dart';
import 'package:ambra/src/screens/storage_unavailable_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('each record set aside is listed in plain words, with Resume and Dismiss', (t) async {
    final items = [
      FoundAgain(listKey: 'ambra.subswaps', record: {'id': 'r1', 'broadcastAt': DateTime.utc(2026, 8, 3, 12).millisecondsSinceEpoch}),
      const FoundAgain(listKey: 'ambra.bridges', record: {'id': 'b1'}),
    ];
    await t.pumpWidget(MaterialApp(home: Scaffold(body: ListView(children: [FoundAgainCard(load: () async => items)]))));
    await t.pumpAndSettle();
    expect(find.text(FoundAgainWords.title), findsOneWidget);
    expect(find.textContaining("can't tell whether"), findsOneWidget);
    expect(find.text('A Lightning swap, started 3 Aug 2026'), findsOneWidget);
    expect(find.text('A bridge transfer, started before this update'), findsOneWidget);
    expect(find.byKey(const ValueKey('foundAgainResume-r1')), findsOneWidget);
    expect(find.byKey(const ValueKey('foundAgainDismiss-b1')), findsOneWidget);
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

  testWidgets('the storage screen offers Try again and a restore, and no new wallet', (t) async {
    await t.pumpWidget(const MaterialApp(home: StorageUnavailableScreen()));
    await t.pumpAndSettle();
    expect(find.text(StorageUnavailableScreen.title), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
    expect(find.text('Restore from recovery phrase'), findsOneWidget);
    expect(find.textContaining('Create'), findsNothing);
    expect(find.textContaining('new wallet'), findsNothing);
  });
}
