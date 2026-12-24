// A faucet payment to the receive code is taken in by a mailbox read, never a whole sync, so the
// faucet screen says Received within seconds of the faucet's answer (sequentia-faucet#25).
//
//   cd app && flutter test test/faucet_take_in_test.dart

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:ambra/src/data/api_client.dart';
import 'package:ambra/src/data/default_words.dart';
import 'package:ambra/src/data/dev_mode.dart';
import 'package:ambra/src/data/leaf_service.dart';
import 'package:ambra/src/data/user_trade.dart' show forbiddenIn;
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:ambra/src/screens/faucet_screen.dart';

class _FaucetTakeInCore implements RustLibApi {
  @override
  dynamic noSuchMethod(Invocation i) {
    if (i.memberName == #crateApiReceiveAddressAt) {
      return Future.value(const core.AddressInfo(address: 'tb1qxm8zewmgn4n8a9xp7s8yt3lqjdz568gtxennx8', index: 0));
    }
    if (i.memberName == #crateApiLeavesLeavesWakeIn) return null;
    throw StateError('Unexpected core call: ${i.memberName}');
  }
}

void main() {
  test('the mailbox is read every two seconds until the coin is there', () async {
    var t = DateTime(2026);
    var reads = 0;
    var there = false;
    final got = await readUntil(
      came: () => there,
      read: () async {
        reads++;
        if (reads == 3) there = true;
      },
      now: () => t,
      sleep: (d) async => t = t.add(d),
    );
    expect(got, isTrue);
    expect(reads, 3);
    expect(t.difference(DateTime(2026)), const Duration(seconds: 4));
  });

  test('a coin another read took in first counts with no read; one that never comes ends at 45 s', () async {
    var reads = 0;
    expect(await readUntil(came: () => true, read: () async => reads++), isTrue);
    expect(reads, 0);
    var t = DateTime(2026);
    expect(
        await readUntil(came: () => false, read: () async => reads++, now: () => t, sleep: (d) async => t = t.add(d)),
        isFalse);
    expect(t.difference(DateTime(2026)), takeInWithin);
    expect(takeInWithin, const Duration(seconds: 45));
    expect(reads, 23);
  });

  test('a read the library does not answer in time (busy with a sync) is not waited for', () async {
    final sw = Stopwatch()..start();
    final got = await readUntil(
        came: () => false, read: () => Completer<void>().future, within: const Duration(milliseconds: 300));
    expect(got, isFalse);
    expect(sw.elapsedMilliseconds, lessThan(1000));
  });

  test('the faucet busy is told apart from a refusal the address would get past', () {
    final busy = FaucetRefused.of(429, {'error': 'The faucet has many requests waiting; please try again in a minute.', 'reason': 'busy', 'claimed': false});
    expect(busy.busy, isTrue);
    expect(busy.alreadyPaid, isFalse);
    expect(busy.status, 429);
    final paid = FaucetRefused.of(429, {'error': 'This wallet has already received its USDX from the faucet.', 'reason': 'wallet', 'claimed': true});
    expect(paid.busy, isFalse);
    expect(paid.alreadyPaid, isTrue);
    expect(FaucetRefused.of(503, {'error': 'The faucet has no USDX in leaves to pay now; please try again later.'}).busy, isFalse);
  });

  test('the words while the coin is on its way are the web wallet\'s, and say nothing of how it travels', () {
    final s = DefaultWords.faucetOnItsWay('5,000', 'OILX');
    expect(s, 'The faucet sent 5,000 OILX. It shows in your balance as soon as your wallet has taken it in, usually within a few minutes.');
    expect(forbiddenIn(s), isEmpty);
  });

  testWidgets('the faucet screen takes the coin in by the mailbox, never by a sync, and keeps a busy or claimed faucet off the address', (t) async {
    const oilx = '4dfe69c334a9cdf4005ddf3889bba1bc397703fa8da669254877f3209caf7c8f';
    RustLib.initMock(api: _FaucetTakeInCore());
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('ambra/leaves'),
      (_) async => null,
    );
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({'ambra.mnemonic': 'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about'});
    await DevMode.instance.loadFor('faucet-take-in-wallet');
    await DevMode.instance.set(false);

    final l = LeafService.instance;
    final oldOpen = l.open, oldJoined = l.joined, oldInfo = l.info, oldBalance = l.balance;
    final oldArrived = l.arrivedCount;
    l.resetReadsForTest();
    l.open = true;
    l.joined = true;

    // One unified clock (FakeAsync's clock) drives both FaucetScreen's `since` and LeafService's takeIn.
    LeafService.debugNow = () => t.binding.clock.now();

    final leafCmds = <String>[];
    var mailboxDelivers = true;
    LeafService.debugLibrary = (cmd, raw) async {
      leafCmds.add(cmd);
      Object answer = {};
      switch (cmd) {
        case 'receive':
          answer = {'request': 'seqleaf1testrequest'};
        case 'mailbox':
          answer = {
            'accepted': mailboxDelivers
                ? [
                    {'leaf_id': 'l1', 'asset': oilx, 'value': '500000000000', 'kind': 'transfer'}
                  ]
                : [],
          };
        case 'balance':
          answer = {'arca': {oilx: {'live': '500000000000'}}};
        case 'coins':
        case 'participations':
        case 'channels':
          answer = [];
        case 'schedule':
          answer = {'now': 1000, 'due': false};
        case 'plans':
        case 'info':
          answer = {};
      }
      return jsonEncode({'result': answer});
    };

    final posts = <Map<String, dynamic>>[];
    Future<http.Response> Function(Map<String, dynamic>) faucetReply = (body) async => http.Response(
          jsonEncode({
            'amount': '5,000',
            'asset': 'OILX',
            'txid': '',
            'leaf': {'asset': oilx},
          }),
          200,
        );
    MockClient makeClient() => MockClient((req) async {
          if (req.method == 'GET' && req.url.path.endsWith('/claimed')) {
            return http.Response(jsonEncode({'claimed': []}), 200);
          }
          if (req.method == 'POST') {
            final body = Map<String, dynamic>.from(jsonDecode(req.body) as Map);
            posts.add(body);
            return faucetReply(body);
          }
          return http.Response('{}', 404);
        });

    addTearDown(() async {
      LeafService.debugLibrary = null;
      LeafService.debugNow = DateTime.now;
      l.open = oldOpen;
      l.joined = oldJoined;
      l.info = oldInfo;
      l.balance = oldBalance;
      l.arrivedCount = oldArrived;
      l.resetReadsForTest();
      await DevMode.instance.load();
    });

    await http.runWithClient(() async {
      // 1. Mailbox delivers the coin: Received is shown using mailbox reads, never sync.
      await t.pumpWidget(const MaterialApp(home: FaucetScreen()));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('faucet-OILX')));
      await t.pumpAndSettle();
      expect(posts, hasLength(1));
      expect(posts.single['request'], 'seqleaf1testrequest');
      expect(posts.single.containsKey('address'), isFalse);
      expect(leafCmds, contains('mailbox'));
      expect(leafCmds, isNot(contains('sync')));
      expect(find.text(DefaultWords.received('5,000', 'OILX')), findsOneWidget);

      // 2. An earlier arrival of the same asset (1 s before the new tap) does NOT satisfy the new
      // request: mailbox is polled again, and when nothing new arrives within takeInWithin,
      // faucetOnItsWay is shown (still never sync).
      await t.pump(const Duration(seconds: 1));
      posts.clear();
      leafCmds.clear();
      mailboxDelivers = false;
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpWidget(const MaterialApp(home: FaucetScreen()));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('faucet-OILX')));
      await t.pump();
      for (var i = 0; i < 25; i++) {
        await t.pump(const Duration(seconds: 2));
      }
      await t.pumpAndSettle();
      expect(leafCmds, contains('mailbox'));
      expect(leafCmds, isNot(contains('sync')));
      expect(find.text(DefaultWords.faucetOnItsWay('5,000', 'OILX')), findsOneWidget);

      // 3. Busy refusal (429 reason=busy) is rethrown and NEVER falls back to posting the address.
      posts.clear();
      faucetReply = (_) async => http.Response(
            jsonEncode({'error': 'The faucet has many requests waiting; please try again in a minute.', 'reason': 'busy', 'claimed': false}),
            429,
          );
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpWidget(const MaterialApp(home: FaucetScreen()));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('faucet-OILX')));
      await t.pumpAndSettle();
      expect(posts, hasLength(1));
      expect(posts.single.containsKey('address'), isFalse);
      expect(find.text('The faucet has many requests waiting; please try again in a minute.'), findsOneWidget);

      // 4. Already-paid refusal (429 claimed=true) is rethrown and NEVER falls back to posting the address.
      posts.clear();
      faucetReply = (_) async => http.Response(
            jsonEncode({'error': 'This wallet has already received its OILX from the faucet.', 'reason': 'wallet', 'claimed': true}),
            429,
          );
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpWidget(const MaterialApp(home: FaucetScreen()));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('faucet-OILX')));
      await t.pumpAndSettle();
      expect(posts, hasLength(1));
      expect(posts.single.containsKey('address'), isFalse);
      expect(find.text('This wallet has already received its OILX from the faucet.'), findsOneWidget);

      // 5. Any other refusal (e.g. 503 no leaves) DOES fall back to posting the address.
      posts.clear();
      faucetReply = (body) async {
        if (body.containsKey('request')) {
          return http.Response(jsonEncode({'error': 'No leaves right now.'}), 503);
        }
        return http.Response(jsonEncode({'amount': '5,000', 'asset': 'OILX', 'txid': 'tx2'}), 200);
      };
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpWidget(const MaterialApp(home: FaucetScreen()));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('faucet-OILX')));
      await t.pumpAndSettle();
      expect(posts, hasLength(2));
      expect(posts[0].containsKey('request'), isTrue);
      expect(posts[1]['address'], 'tb1qxm8zewmgn4n8a9xp7s8yt3lqjdz568gtxennx8');
      await t.pumpWidget(const SizedBox.shrink());
    }, makeClient);
  });
}
