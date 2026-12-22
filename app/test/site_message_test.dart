import 'package:ambra/src/data/site_link.dart';
import 'package:ambra/src/data/site_message.dart';
import 'package:ambra/src/data/site_service.dart';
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
    expect(shown.rows, contains((SiteLinkWords.saysItIs, 'https://trusted.example/ (${SiteLinkWords.claimedUnverified})')));
    await handler.request('Emissio', 'hello');
    expect(shown.rows, contains((SiteLinkWords.saysItIs, SiteLinkWords.noAddress)));
    expect(shown.rows.map((r) => '${r.$1} ${r.$2}').join('\n'), isNot(contains(SiteLinkWords.claimedUnverified)));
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

  testWidgets('a message approval labels the address the site claims as not verified', (tester) async {
    await handler.request('Emissio', 'hello', claims: 'https://trusted.example/');
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (context) => Scaffold(
      body: TextButton(onPressed: () => showSiteApproval(context, shown), child: const Text('Open')),
    ))));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.textContaining('https://trusted.example/'), findsOneWidget);
    expect(find.textContaining(SiteLinkWords.claimedUnverified), findsOneWidget);
    expect(find.text(SiteLinkWords.noAddress), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.tap(find.byKey(const Key('site-decline')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('the pairing sheet labels the address in the code as claimed and not verified', (tester) async {
    final u = parsePairingUri(
        'nostrconnect://${'ab' * 32}?relay=${Uri.encodeComponent('wss://relay.one')}&secret=c0ffee&name=SeqDEX&url=${Uri.encodeComponent('https://trusted.example/dex/')}&protocol=$kSiteProtocol');
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (context) => Scaffold(
      body: TextButton(onPressed: () => showSiteApproval(context, pairingApproval(u)), child: const Text('Open')),
    ))));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.text('SeqDEX'), findsOneWidget);
    expect(find.textContaining('https://trusted.example/dex/'), findsOneWidget);
    expect(find.textContaining(SiteLinkWords.claimedUnverified), findsOneWidget);
    expect(find.text(SiteLinkWords.check), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.byKey(const Key('site-decline')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('site-approval')), findsNothing);
  });

  testWidgets('the paired list labels a claimed address as not verified, and two claims of it stay two sites', (tester) async {
    final link = AmbraSites.instance.link;
    final previous = [...link.sites];
    addTearDown(() {
      link.sites = previous;
      link.notifyListeners();
    });
    const url = 'https://trusted.example/dex/';
    link.sites = [
      SitePairing(clientPubkey: 'aa' * 32, relays: const [], name: 'SeqDEX', url: url, secretHex: 's', pubkeyHex: 'cd' * 32, pairedAt: 0),
      SitePairing(clientPubkey: 'bb' * 32, relays: const [], name: 'Other', url: url, secretHex: 's2', pubkeyHex: 'ef' * 32, pairedAt: 1),
    ];
    await tester.pumpWidget(const MaterialApp(home: SitesScreen()));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('site-aaaaaaaa')), findsOneWidget);
    expect(find.byKey(const Key('site-bbbbbbbb')), findsOneWidget);
    expect(find.textContaining(url), findsNWidgets(2));
    expect(find.textContaining(SiteLinkWords.claimedUnverified), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });
}
