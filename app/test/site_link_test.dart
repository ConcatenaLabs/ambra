// The site pairing (data/site_link.dart): the pairing code read, and the wire against fake relays
// and a stand-in for the core's crypto (ambra_core's nostr.rs has its own tests, against the
// NIP-44 vectors, and the device drive runs both against nostr-tools over a public relay).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/site_link.dart';
import 'package:ambra/src/data/site_pset.dart';
import 'package:ambra/src/data/wallet_repository.dart';
import 'package:ambra/src/data/wallet_switch.dart' show walletGeneration;
import 'package:flutter_test/flutter_test.dart';

final client = 'ab' * 32;
const relay1 = 'wss://relay.one', relay2 = 'wss://relay.two';
String code({String? protocol = kSiteProtocol, String? secret = 'c0ffee', List<String> relays = const [relay1, relay2]}) =>
    'nostrconnect://$client?${[for (final r in relays) 'relay=${Uri.encodeComponent(r)}', if (secret != null) 'secret=$secret', 'name=SeqDEX', 'url=https%3A%2F%2Fsequentiatestnet.com%2Fdex%2F', if (protocol != null) 'protocol=$protocol'].join('&')}';

/// Events are plain JSON here: `content` is the message, unencrypted.
class FakeCrypto implements SiteCrypto {
  var n = 0;
  Completer<void>? openGate;
  @override
  Future<({String secret, String pubkey})> newKeys() async => (secret: 'sec${++n}', pubkey: 'cd' * 32);
  @override
  Future<String> seal(String secret, String peer, int createdAt, String plaintext) async => jsonEncode({
        'id': 'e${n++}',
        'pubkey': 'cd' * 32,
        'created_at': createdAt,
        'kind': kConnectKind,
        'tags': [
          ['p', peer]
        ],
        'content': plaintext,
      });
  @override
  Future<({String from, int createdAt, String text})> open(String secret, String eventJson) async {
    await openGate?.future;
    final e = jsonDecode(eventJson) as Map;
    if (e['content'] == 'garbage') throw StateError('invalid MAC');
    return (from: '${e['pubkey']}', createdAt: e['created_at'] as int, text: '${e['content']}');
  }
}

class FakeSocket implements RelaySocket {
  final ctl = StreamController<dynamic>();
  final sent = <List>[];
  @override
  Stream<dynamic> get messages => ctl.stream;
  @override
  void send(String text) => sent.add(jsonDecode(text) as List);
  @override
  Future<void> close() => ctl.close();
  List<Map> events() => [for (final f in sent) if (f[0] == 'EVENT') f[1] as Map];
}

class MemStore implements SiteStore {
  List<Map<String, dynamic>> saved = [];

  /// When set, a save waits for it.
  Completer<void>? gate;
  @override
  Future<List<SitePairing>> load() async => [for (final j in saved) SitePairing.fromJson(j)];
  @override
  Future<void> save(List<SitePairing> all) async {
    final g = gate;
    if (g != null) await g.future;
    saved = [for (final p in all) p.toJson()];
  }
}

Future<void> settle() => Future.delayed(const Duration(milliseconds: 20));

void main() {
  test('stale disconnect preserves a replacement pairing with the same key', () async {
    final crypto = FakeCrypto();
    final store = MemStore();
    var gone = 0;
    final link = SiteLink(
      crypto: crypto,
      store: store,
      connect: (_) async => FakeSocket(),
      serve: (_, _, _) async => null,
      now: () => 1000,
    );
    link.onGone = (_) => gone++;
    await link.start();
    await link.pair(parsePairingUri(code()));
    final old = link.sites.single;
    crypto.openGate = Completer<void>();
    final pending = link.onEvent({
      'id': 'stale-disconnect', 'pubkey': client, 'kind': kConnectKind,
      'tags': [['p', old.pubkeyHex]], 'created_at': 1000,
      'content': jsonEncode({'event': 'disconnect'}),
    });
    await link.forget(old);
    await link.pair(parsePairingUri(code()));
    final replacement = link.sites.single;
    final before = gone;
    crypto.openGate!.complete();
    await pending;
    expect(identical(link.sites.single, replacement), isTrue);
    expect(store.saved.single, replacement.toJson());
    expect(gone, before);
    await link.stop();
  });

  test('a pairing code: its key, relays, secret, name and the address it claims', () {
    final u = parsePairingUri(code());
    expect([u.clientPubkey, u.relays, u.secret, u.name, u.url], [client, [relay1, relay2], 'c0ffee', 'SeqDEX', 'https://sequentiatestnet.com/dex/']);
  });

  test('a code without the protocol, a secret or a relay is refused', () {
    expect(() => parsePairingUri(code(protocol: null)), throwsA(isA<FormatException>().having((e) => e.message, 'm', contains('provider protocol'))));
    expect(() => parsePairingUri(code(protocol: 'nip46')), throwsFormatException);
    expect(() => parsePairingUri(code(secret: null)), throwsA(isA<FormatException>().having((e) => e.message, 'm', contains('no secret'))));
    expect(() => parsePairingUri(code(secret: '')), throwsFormatException);
    expect(() => parsePairingUri(code(relays: const [])), throwsA(isA<FormatException>().having((e) => e.message, 'm', contains('no way'))));
    expect(() => parsePairingUri(code(relays: const ['https://not.a.relay'])), throwsFormatException);
    expect(() => parsePairingUri(code(relays: const ['ws://relay.example'])), throwsFormatException);
    expect(() => parsePairingUri(code(relays: const ['ws://127.0.0.1:8080'])), throwsFormatException);
    expect(() => parsePairingUri(code(relays: const ['ws://localhost/nostr'])), throwsFormatException);
    expect(parsePairingUri(code(relays: const ['ws://relay.example', relay1])).relays, [relay1]);
    expect(parsePairingUri(code(relays: const [relay1])).relays, [relay1]);
    expect(() => parsePairingUri('bitcoin:tb1qxyz'), throwsFormatException);
    expect(() => parsePairingUri('nostrconnect://abcd?secret=1&protocol=$kSiteProtocol&relay=wss://r'), throwsFormatException);
  });

  test('restored pairings drop cleartext ws:// relays and never dial them', () async {
    final dialed = <String>[];
    final store = MemStore()
      ..saved = [
        {
          'client': client,
          'relays': ['ws://insecure.example', relay1],
          'name': 'Old',
          'url': 'https://sequentiatestnet.com/dex/',
          'secret': 'sec1',
          'pubkey': 'cd' * 32,
          'at': 1000,
          'answered': <String>[],
        },
      ];
    final link = SiteLink(
      crypto: FakeCrypto(),
      store: store,
      connect: (url) async {
        dialed.add(url);
        return FakeSocket();
      },
      serve: (_, _, _) async => null,
      now: () => 1000,
    );
    await link.start();
    await settle();
    expect(link.sites.single.relays, [relay1]);
    expect(dialed, [relay1]);
    await link.stop();
  });

  test('the words keep out of default mode\'s forbidden words', () {
    expect(siteLinkForbidden(), isEmpty);
  });

  test('two codes that name one address stay two pairings, each under its own key', () async {
    const url = 'https://trusted.example/dex/';
    final keyA = 'aa' * 32, keyB = 'bb' * 32;
    String codeFor(String key, {String? name}) =>
        'nostrconnect://$key?relay=${Uri.encodeComponent(relay1)}&secret=c0ffee&name=${name ?? 'SeqDEX'}&url=${Uri.encodeComponent(url)}&protocol=$kSiteProtocol';
    final store = MemStore();
    final link = SiteLink(
      crypto: FakeCrypto(),
      store: store,
      connect: (_) async => FakeSocket(),
      serve: (_, _, _) async => null,
      now: () => 1000,
    );
    await link.start();
    final a = await link.pair(parsePairingUri(codeFor(keyA)));
    final b = await link.pair(parsePairingUri(codeFor(keyB, name: 'Not SeqDEX')));
    expect(link.sites.map((s) => s.clientPubkey).toList(), [keyA, keyB]);
    expect(a.url, url);
    expect(b.url, url);
    expect(a.origin, keyA);
    expect(b.origin, keyB);
    expect(a.origin, isNot(url));
    expect(b.origin, isNot(a.origin));
    expect(store.saved.map((j) => j['client']).toList(), [keyA, keyB]);
    expect(store.saved.map((j) => j['url']).toList(), [url, url]);
    final sheetA = pairingApproval(parsePairingUri(codeFor(keyA)));
    final sheetB = pairingApproval(parsePairingUri(codeFor(keyB, name: 'Not SeqDEX')));
    expect(sheetA.rows, contains((SiteLinkWords.saysItIs, SiteLinkWords.addressShown(url))));
    expect(sheetB.rows, contains((SiteLinkWords.saysItIs, SiteLinkWords.addressShown(url))));
    expect(SiteLinkWords.addressShown(url), contains(SiteLinkWords.claimedUnverified));
    expect(SiteLinkWords.addressShown(null), SiteLinkWords.noAddress);
    await link.pair(parsePairingUri(codeFor(keyA)));
    expect(link.sites.map((s) => s.clientPubkey).toList(), [keyB, keyA]);
    await link.forget(link.sites.firstWhere((s) => s.clientPubkey == keyB));
    expect(link.sites.map((s) => s.clientPubkey).toList(), [keyA]);
    expect(link.sites.single.url, url);
    await link.stop();
  });

  test('orders are read and cancelled for the client key, never for the address in the code', () {
    final src = File('lib/src/data/site_service.dart').readAsStringSync();
    expect(src, contains('orders().orders(site.clientPubkey)'));
    expect(src, contains('orders().quote(params, site.clientPubkey'));
    expect(src, contains('orders().quoteCancel(params, site.clientPubkey'));
    expect(src.contains('orders(site.url'), isFalse);
    expect(src.contains('orders(site.origin'), isFalse);
    expect(src.contains('quote(params, site.url'), isFalse);
    expect(src.contains('quote(params, site.origin'), isFalse);
    expect(src.contains('quoteCancel(params, site.url'), isFalse);
    expect(src.contains('quoteCancel(params, site.origin'), isFalse);
  });

  group('the wire', () {
    late Map<String, FakeSocket> sockets;
    late SiteLink link;
    late List<(String, Map)> served;
    late MemStore store;
    var clock = 1761700000;

    setUp(() async {
      sockets = {};
      served = [];
      store = MemStore();
      link = SiteLink(
        crypto: FakeCrypto(),
        connect: (url) async => sockets[url] = FakeSocket(),
        store: store,
        serve: (site, method, params) async {
          served.add((method, params));
          if (method == 'placeOrder') throw StateError(SiteLinkWords.rejected);
          return {'ok': method};
        },
        now: () => clock,
      );
      await link.start();
      await link.pair(parsePairingUri(code()));
      await settle();
    });

    void deliver(String relay, Map<String, dynamic> msg, {int? at, String? from, String? content, String id = 'x'}) {
      sockets[relay]!.ctl.add(jsonEncode([
        'EVENT',
        'sub',
        {
          'id': id,
          'pubkey': from ?? client,
          'created_at': at ?? clock,
          'kind': kConnectKind,
          'tags': [
            ['p', 'cd' * 32]
          ],
          'content': content ?? jsonEncode(msg),
        }
      ]));
    }

    List<Map> answers() => [for (final e in sockets[relay1]!.events()) jsonDecode('${e['content']}') as Map];

    test('the pairing sends the secret back on every relay, and subscribes to this wallet\'s key', () {
      for (final r in [relay1, relay2]) {
        final s = sockets[r]!;
        final req = s.sent.firstWhere((f) => f[0] == 'REQ');
        expect((req[2] as Map)['#p'], ['cd' * 32]);
        expect((req[2] as Map)['kinds'], [kConnectKind]);
        final ev = s.events().single;
        expect(ev['tags'], [
          ['p', client]
        ]);
        expect((jsonDecode('${ev['content']}') as Map)['result'], 'c0ffee');
      }
      expect(store.saved.single['client'], client);
    });

    test('a request is answered once, on every relay, whichever relay brought it', () async {
      deliver(relay1, {'id': 'r1', 'method': 'getCapabilities', 'params': {}}, id: 'ev1');
      deliver(relay2, {'id': 'r1', 'method': 'getCapabilities', 'params': {}}, id: 'ev1');
      deliver(relay2, {'id': 'r1', 'method': 'getCapabilities', 'params': {}}, id: 'ev2'); // the same id again
      await settle();
      expect(served.length, 1);
      expect(answers().last, {'id': 'r1', 'result': {'ok': 'getCapabilities'}});
      expect(sockets[relay2]!.events().length, 2);
    });

    test('a refusal is a plain error string', () async {
      deliver(relay1, {'id': 'r2', 'method': 'placeOrder', 'params': {'type': 'market'}}, id: 'ev3');
      await settle();
      expect(answers().last, {'id': 'r2', 'error': 'the user rejected the request'});
    });

    test('dropped: a request more than five minutes off, another key\'s, one that does not open', () async {
      deliver(relay1, {'id': 'r3', 'method': 'getBalances'}, at: clock - 301, id: 'ev4');
      deliver(relay1, {'id': 'r4', 'method': 'getBalances'}, at: clock + 301, id: 'ev5');
      deliver(relay1, {'id': 'r5', 'method': 'getBalances'}, from: 'ef' * 32, id: 'ev6');
      deliver(relay1, {}, content: 'garbage', id: 'ev7');
      await settle();
      expect(served, isEmpty);
      deliver(relay1, {'id': 'r6', 'method': 'getBalances'}, at: clock - 299, id: 'ev8');
      await settle();
      expect(served.single.$1, 'getBalances');
    });

    test('forget sends disconnect; a site\'s disconnect forgets it', () async {
      final p = link.sites.single;
      await link.forget(p);
      expect(answers().last, {'event': 'disconnect'});
      expect(link.sites, isEmpty);
      expect(store.saved, isEmpty);
      await link.pair(parsePairingUri(code()));
      await settle();
      deliver(relay1, {'event': 'disconnect'}, id: 'ev9');
      await settle();
      expect(link.sites, isEmpty);
    });

    test('a site forgotten here or disconnecting itself is told gone, so what it asked ends', () async {
      final gone = <String>[];
      link.onGone = (p) => gone.add(p.clientPubkey);
      final p = link.sites.single;
      expect(link.paired(p), isTrue);
      await link.forget(p);
      expect(gone, [client]);
      expect(link.paired(p), isFalse);
      final again = await link.pair(parsePairingUri(code()));
      await settle();
      expect(link.paired(again), isTrue);
      deliver(relay1, {'event': 'disconnect'}, id: 'ev10');
      await settle();
      expect(gone, [client, client]);
      expect(link.paired(again), isFalse);
    });

    test('a request a site makes while another of its requests waits on its owner is served at once', () async {
      // A request does not hold the link: a read is answered while a signature waits for approval.
      final release = Completer<Object?>();
      link.serve = (site, method, params) async {
        served.add((method, params));
        if (method == 'signPset') return release.future;
        return {'ok': method};
      };
      deliver(relay1, {'id': 's1', 'method': 'signPset', 'params': {'pset': 'x'}}, id: 'ev11');
      deliver(relay1, {'id': 's2', 'method': 'getNetwork'}, id: 'ev12');
      await settle();
      expect(answers().last, {'id': 's2', 'result': {'ok': 'getNetwork'}});
      release.complete({'pset': 'y'});
      await settle();
      expect(answers().last, {'id': 's1', 'result': {'pset': 'y'}});
    });
  });

  group('a request is served and answered only in the session it arrived in', () {
    final repo = WalletRepository.instance;
    late bool wasUnlocked;
    late int wasGeneration;
    late Map<String, FakeSocket> sockets;
    late List<FakeSocket> opened;
    late SiteLink link;
    late MemStore store;
    late List<String> served;
    late Completer<void> gate;
    late List<String> broadcasts;
    late Completer<void> phraseGate;
    late Completer<void> sendGate;
    late List<Object> results;
    var clock = 1761800000;
    var ev = 0;

    // As the app checks a request's session (AmbraSites._check).
    void check(SiteSession s) {
      if (!repo.unlocked) throw StateError(SitePsetWords.locked);
      if (!link.holds(s.site)) throw StateError(SitePsetWords.gone);
      if (!s.current) throw StateError(SitePsetWords.changed);
    }

    late SiteReads reads;

    setUp(() async {
      wasUnlocked = repo.unlocked;
      wasGeneration = walletGeneration;
      repo.unlocked = true;
      sockets = {};
      opened = [];
      served = [];
      broadcasts = [];
      results = [];
      store = MemStore();
      gate = Completer<void>();
      phraseGate = Completer<void>()..complete();
      sendGate = Completer<void>()..complete();
      reads = SiteReads(
        check: check,
        mnemonic: () async {
          await phraseGate.future;
          return 'one';
        },
        address: (m, confidential) async {
          await gate.future;
          return (address: 'tex1qfirst', index: 0);
        },
        utxos: (m) async {
          await gate.future;
          return [
            {'txid': 't1', 'asset': 'aa' * 32, 'value': '5'},
          ];
        },
        broadcast: (m, b) async {
          broadcasts.add(b.hex ?? b.pset!);
          await sendGate.future;
          return 'tx1';
        },
      );
      link = SiteLink(
        crypto: FakeCrypto(),
        connect: (url) async {
          final s = FakeSocket();
          if (url == relay1) opened.add(s);
          return sockets[url] = s;
        },
        store: store,
        serve: (session, method, params) async {
          served.add(method);
          try {
            final Object out = switch (method) {
              'getAddress' => await reads.getAddress(session, params),
              'getUtxos' => await reads.getUtxos(session, params),
              'broadcast' => await reads.send(session, params),
              _ => {'network': 'sequentia-testnet'},
            };
            results.add(out);
            return out;
          } catch (e) {
            results.add(e);
            rethrow;
          }
        },
        now: () => clock,
        wallet: () => (generation: walletGeneration, unlock: repo.unlockSession),
      );
      await link.start();
      await link.pair(parsePairingUri(code()));
      await settle();
    });

    tearDown(() {
      repo.unlocked = wasUnlocked;
      walletGeneration = wasGeneration;
      if (!gate.isCompleted) gate.complete();
      if (!phraseGate.isCompleted) phraseGate.complete();
      if (!sendGate.isCompleted) sendGate.complete();
    });

    void ask(String id, String method, [Map<String, dynamic> params = const {}]) {
      sockets[relay1]!.ctl.add(jsonEncode([
        'EVENT',
        'sub',
        {
          'id': 'ev${ev++}',
          'pubkey': client,
          'created_at': clock,
          'kind': kConnectKind,
          'tags': [
            ['p', 'cd' * 32]
          ],
          'content': jsonEncode({'id': id, 'method': method, 'params': params}),
        }
      ]));
    }

    // Every answer to [id] sent on the first relay, on each socket the link opened to it (before a restart too).
    List<Map> answersTo(String id) => [
          for (final s in opened)
            for (final e in s.events())
              if ((jsonDecode('${e['content']}') as Map)['id'] == id) jsonDecode('${e['content']}') as Map,
        ];

    void lockAndUnlock() {
      repo.unlocked = false;
      repo.unlocked = true;
    }

    test('answered while the session lasts', () async {
      gate.complete();
      ask('a1', 'getAddress');
      ask('u1', 'getUtxos');
      await settle();
      expect(answersTo('a1'), [
        {'id': 'a1', 'result': {'address': 'tex1qfirst', 'index': 0}},
      ]);
      expect(answersTo('u1').single['result'], {
        'utxos': [
          {'txid': 't1', 'asset': 'aa' * 32, 'value': '5'},
        ],
      });
    });

    test('getAddress read before a lock and an unlock is never sent, nor any error for it', () async {
      ask('a1', 'getAddress');
      await settle();
      expect(served, ['getAddress']);
      lockAndUnlock();
      gate.complete();
      await settle();
      expect(answersTo('a1'), isEmpty);
      // The session now current is answered as ever.
      ask('a2', 'getAddress');
      await settle();
      expect(answersTo('a2').single['result'], {'address': 'tex1qfirst', 'index': 0});
    });

    test('getUtxos read for one wallet is never sent once another opens', () async {
      ask('u1', 'getUtxos');
      await settle();
      walletGeneration++;
      gate.complete();
      await settle();
      expect(answersTo('u1'), isEmpty);
    });

    test('getUtxos read before the link restarted is never sent, even with the same site paired again', () async {
      ask('u1', 'getUtxos');
      await settle();
      await link.stop();
      await link.start();
      await settle();
      expect(link.sites.single.clientPubkey, client, reason: 'the same site, read again');
      gate.complete();
      await settle();
      expect(answersTo('u1'), isEmpty);
      ask('u2', 'getUtxos');
      await settle();
      expect(answersTo('u2'), hasLength(1));
    });

    test('getAddress read for a pairing forgotten and made again is never sent to the new one', () async {
      ask('a1', 'getAddress');
      await settle();
      await link.forget(link.sites.single);
      await link.pair(parsePairingUri(code()));
      await settle();
      gate.complete();
      await settle();
      expect(answersTo('a1'), isEmpty);
    });

    test('a request whose session ends before it is served is never served', () async {
      gate.complete();
      store.gate = Completer<void>();
      ask('n1', 'getNetwork');
      await settle();
      lockAndUnlock();
      store.gate!.complete();
      await settle();
      expect(served, isEmpty);
      expect(answersTo('n1'), isEmpty);
    });

    test('broadcast: the site forgotten while the phrase is read is refused, nothing broadcast', () async {
      phraseGate = Completer<void>();
      ask('b1', 'broadcast', {'hex': '00aa'});
      await settle();
      await link.forget(link.sites.single);
      phraseGate.complete();
      await settle();
      expect(broadcasts, isEmpty);
      expect((results.single as StateError).message, SitePsetWords.gone);
      expect(answersTo('b1'), isEmpty);
    });

    test('broadcast: locked while the phrase is read is refused, nothing broadcast', () async {
      phraseGate = Completer<void>();
      ask('b1', 'broadcast', {'hex': '00aa'});
      await settle();
      repo.unlocked = false;
      phraseGate.complete();
      await settle();
      expect(broadcasts, isEmpty);
      expect((results.single as StateError).message, SitePsetWords.locked);
      expect(answersTo('b1'), isEmpty);
    });

    test('broadcast: locked and unlocked while the phrase is read is refused, nothing broadcast', () async {
      phraseGate = Completer<void>();
      ask('b1', 'broadcast', {'hex': '00aa'});
      await settle();
      lockAndUnlock();
      phraseGate.complete();
      await settle();
      expect(broadcasts, isEmpty);
      expect((results.single as StateError).message, SitePsetWords.changed);
      expect(answersTo('b1'), isEmpty);
    });

    test('broadcast: a session that ends while it is sent never turns it into an error; nothing goes to the ended session', () async {
      sendGate = Completer<void>();
      ask('b1', 'broadcast', {'hex': '00aa'});
      await settle();
      expect(broadcasts, ['00aa']);
      lockAndUnlock();
      sendGate.complete();
      await settle();
      expect(results.single, {'txid': 'tx1'}, reason: 'sent is said as sent, never as refused');
      expect(answersTo('b1'), isEmpty);
      // In a session that lasts, its txid is the answer.
      ask('b2', 'broadcast', {'hex': '00bb'});
      await settle();
      expect(answersTo('b2'), [
        {'id': 'b2', 'result': {'txid': 'tx1'}},
      ]);
    });

    test('an answer waiting for its relay to open is dropped once its session ends; one still current goes out', () async {
      final open = Completer<void>();
      final socks = <String, FakeSocket>{};
      final l = SiteLink(
        crypto: FakeCrypto(),
        connect: (url) async {
          await open.future;
          return socks[url] = FakeSocket();
        },
        store: MemStore(),
        serve: (session, method, params) async => {'network': 'sequentia-testnet'},
        now: () => clock,
        wallet: () => (generation: walletGeneration, unlock: repo.unlockSession),
      );
      await l.start();
      await l.pair(parsePairingUri(code()));
      Map<String, dynamic> event(String eid, String id) => {
            'id': eid,
            'pubkey': client,
            'created_at': clock,
            'kind': kConnectKind,
            'tags': [
              ['p', 'cd' * 32]
            ],
            'content': jsonEncode({'id': id, 'method': 'getNetwork'}),
          };
      // Answered while no relay is open: it waits for one.
      await l.onEvent(event('q1', 'n1'));
      lockAndUnlock();
      await l.onEvent(event('q2', 'n2'));
      open.complete();
      await settle();
      final sent = [for (final e in socks[relay1]!.events()) (jsonDecode('${e['content']}') as Map)['id']];
      expect(sent, isNot(contains('n1')));
      expect(sent, contains('n2'));
      expect(sent, hasLength(2), reason: 'the pairing\'s own secret, and the answer still current');
      await l.stop();
    });

    test('a session: current while the wallet, its unlock session, the link\'s run and the pairing are those it arrived in', () async {
      final p = link.sites.single;
      final s = link.session(p);
      expect(s.current, isTrue);
      expect(s.wallet, (generation: walletGeneration, unlock: repo.unlockSession));
      lockAndUnlock();
      expect(s.current, isFalse);
      expect(link.session(p).current, isTrue);
      final t = link.session(p);
      walletGeneration++;
      expect(t.current, isFalse);
      final u = link.session(p);
      await link.stop();
      expect(u.current, isFalse);
    });
  });
}
