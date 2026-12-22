import 'package:ambra/src/data/site_link.dart';
import 'package:ambra/src/data/site_message.dart';
import 'package:ambra/src/screens/sites_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late String? wallet;
  late String address;
  late int prompts, signatures;
  late bool accepted;
  late bool unlocked;
  late void Function() change;
  late SiteMessage handler;
  late SiteApproval shown;
  setUp(() {
    wallet = 'one';
    address = 'tb1qexample';
    prompts = signatures = 0;
    accepted = true;
    unlocked = true;
    change = () {};
    handler = SiteMessage(
      isUnlocked: () => unlocked,
      mnemonic: () async => wallet,
      address: (_) async => address,
      sign: (m, text) async {
        expect(m, 'one');
        signatures++;
        return (address: address, signature: 'base64');
      },
      approve: (a) async {
        shown = a;
        prompts++;
        change();
        return accepted;
      },
    );
  });
  Matcher error(String text) =>
      throwsA(isA<StateError>().having((e) => e.message, 'message', text));
  test('capabilities', () {
    expect(kSiteMethods, contains('signMessage'));
    expect(kSiteFeatures, contains('sign-message'));
  });
  test('all invalid inputs refused before approval', () async {
    final values = <Object?>[null, 1, true, [], {}, '', '   ', '\u00a0', '\u3000', 'x' * 1001];
    for (final range in [
      (0, 31),
      (127, 159),
      (0x200b, 0x200f),
      (0x2028, 0x202e),
      (0x2060, 0x2069),
      (0xfeff, 0xfeff),
    ]) {
      for (var c = range.$1; c <= range.$2; c++) {
        values.add('a${String.fromCharCode(c)}b');
      }
    }
    for (final v in values) {
      await expectLater(
        handler.request('Emissio', v),
        error(SiteMessage.invalid),
      );
    }
    expect(prompts, 0);
    expect(signatures, 0);
  });
  test('the approval names the address the site claims', () async {
    await handler.request('Emissio', 'hello', claims: 'https://trusted.example/');
    expect(shown.rows, contains((SiteLinkWords.saysItIs, 'https://trusted.example/')));
    await handler.request('Emissio', 'hello');
    expect(shown.rows, contains((SiteLinkWords.saysItIs, SiteLinkWords.noAddress)));
  });
  test('approve without connect accepts 1000 characters', () async {
    expect(await handler.request('Emissio', 'x' * 1000), {
      'address': address,
      'signature': 'base64',
    });
    expect(signatures, 1);
  });
  test('reject never signs or returns address', () async {
    accepted = false;
    await expectLater(
      handler.request('Emissio', 'hello'),
      error(SiteLinkWords.rejected),
    );
    expect(signatures, 0);
  });
  test('locked refuses before prompt', () async {
    wallet = null;
    await expectLater(
      handler.request('Emissio', 'hello'),
      error('the wallet is locked'),
    );
    expect(prompts, 0);
  });
  test('stored mnemonic while locked refuses before prompt', () async {
    unlocked = false;
    await expectLater(handler.request('Emissio', 'hello'), error('the wallet is locked'));
    expect(wallet, 'one');
    expect(prompts, 0);
    expect(signatures, 0);
  });
  test('locks during approval with mnemonic retained never signs', () async {
    change = () => unlocked = false;
    await expectLater(handler.request('Emissio', 'hello'), error('the wallet is locked'));
    expect(wallet, 'one');
    expect(prompts, 1);
    expect(signatures, 0);
  });
  for (final kind in ['switch', 'remove', 'address']) {
    test('$kind during approval refuses', () async {
      change = () {
        if (kind == 'address') {
          address = 'tb1qchanged';
        } else {
          wallet = kind == 'remove' ? null : 'two';
        }
      };
      await expectLater(
        handler.request('Emissio', 'hello'),
        error('the wallet changed; request a new approval'),
      );
      expect(signatures, 0);
    });
  }
  testWidgets('1000-character sheet respects status bar without overflow', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = FakeViewPadding(top: 48);
    addTearDown(tester.view.reset);
    await handler.request('Emissio', 'x' * 1000);
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (context) => Scaffold(
      body: TextButton(onPressed: () => showSiteApproval(context, shown), child: const Text('Open')),
    ))));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(tester.getTopLeft(find.text(shown.title)).dy, greaterThanOrEqualTo(48));
    expect(find.text('x' * 1000), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('site-decline')));
    await tester.tap(find.byKey(const Key('site-decline')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
  testWidgets('sheet shows exact approval details', (tester) async {
    await handler.request('Emissio', ' exact message ');
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => showSiteApproval(context, shown),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    for (final text in [
      'Emissio',
      SiteMessage.explanation,
      ' exact message ',
      address,
    ]) {
      expect(find.text(text), findsOneWidget);
    }
    await tester.tap(find.byKey(const Key('site-decline')));
    await tester.pumpAndSettle();
  });
}
