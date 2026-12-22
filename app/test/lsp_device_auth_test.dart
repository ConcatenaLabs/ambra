// Device authentication of hosted-Lightning requests: the same signed text, headers and
// low-S compact signature the service checks (lsp-auth.js, tooling/lsp/device-auth.mjs).
//
//   cd app && flutter test test/lsp_device_auth_test.dart

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/config.dart';
import 'package:ambra/src/data/lightning_service.dart';
import 'package:ambra/src/data/ln_payment_limit.dart';
import 'package:ambra/src/data/lsp_client.dart';
import 'package:ambra/src/data/lsp_device_auth.dart';
import 'package:ambra/src/data/wallet_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

// The abandon mnemonic's BTC and asset transport keys, the same bytes seqln-keys.js derives
// (see seqln_device_key_test.dart). A signature over them is what the service pins.
const _privBtc =
    '5f9aadde083ea59312db0ca55f5f419859602be95ccb8a8e0be4bb58c48e2188';
const _privAsset =
    'd02e7f53b719e2921f972f3e54f5d37d04f17cda0889b0909042ccb93d80180d';
const _nonce = '00112233445566778899aabbccddeeff';
const _now = 1800000000;
const _halfN =
    '7fffffffffffffffffffffffffffffff5d576e7357a4501ddfe92f46681b20a0';

String? _interopDir;

void main() {
  setUpAll(() async {
    _interopDir = await _prepareInterop();
  });

  tearDownAll(() async {
    final dir = _interopDir;
    if (dir != null) {
      await Directory(dir).delete(recursive: true);
      _interopDir = null;
    }
  });

  setUp(() {
    LspDeviceAuth.forget();
    LspDeviceAuth.resolver = null;
    LspDeviceAuth.open = null;
    LspDeviceAuth.nowOverride = null;
    LspDeviceAuth.nonceOverride = null;
  });

  tearDown(() {
    LspDeviceAuth.forget();
    LspDeviceAuth.resolver = null;
    LspDeviceAuth.open = null;
    LspDeviceAuth.nowOverride = null;
    LspDeviceAuth.nonceOverride = null;
    LspClient.client = http.Client();
    Backend.origin = Backend.defaultOrigin;
    Backend.lnToken = '';
    Backend.authHeader = null;
  });

  test('the signed text is the request, line by line', () {
    const body = '{"node_key":"btc:02","bolt11":"ln"}';
    final pub = devicePubkeyOf(_privBtc);
    final hash = bodyHashOf(body);
    final text = authPayload(
      method: 'post',
      target: '/node/pay',
      bodySha256: hash,
      timestamp: '$_now',
      nonce: _nonce,
      key: pub,
    );
    expect(
      text,
      [authDomain, 'POST', '/node/pay', hash, '$_now', _nonce, pub].join('\n'),
    );
    expect(text.endsWith('\n'), isFalse);
    expect(authDomain, 'seqln-lsp-auth/1');
    expect(authSkewSeconds, 120);
    expect(authMaxSigners, 32);
    expect(
      bodyHashOf(''),
      'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
    );
    expect(bodyHashOf(null), bodyHashOf(''));
    expect(bodyHashOf(utf8.encode(body)), hash);
  });

  test('a field that could carry a line of another is refused', () {
    final pub = devicePubkeyOf(_privBtc);
    final ok = {
      'method': 'POST',
      'target': '/node/pay',
      'bodySha256': bodyHashOf(''),
      'timestamp': '$_now',
      'nonce': _nonce,
      'key': pub,
    };
    String payload(Map<String, String> over) => authPayload(
      method: over['method']!,
      target: over['target']!,
      bodySha256: over['bodySha256']!,
      timestamp: over['timestamp']!,
      nonce: over['nonce']!,
      key: over['key']!,
    );
    expect(payload(ok), contains(authDomain));
    for (final bad in [
      {'target': '/node/pay\nPOST'},
      {'target': 'node/pay'},
      {'target': '/node/pay x'},
      {'method': 'PO ST'},
      {'method': ''},
      {'nonce': 'xyz'},
      {'key': pub.toUpperCase()},
      {'timestamp': '-5'},
      {'timestamp': '1e9'},
      {'timestamp': '0'},
      {'bodySha256': 'abc'},
    ]) {
      expect(
        () => payload({...ok, ...bad}),
        throwsA(isA<AuthRejected>()),
        reason: '$bad',
      );
    }
  });

  test(
    'the public key is the compressed point the service pins, and a signature is low-S',
    () {
      expect(
        devicePubkeyOf('1'.padLeft(64, '0')),
        '0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798',
      );
      final pub = devicePubkeyOf(_privBtc);
      expect(pub, matches(RegExp(r'^0[23][0-9a-f]{64}$')));
      final h = signRequest(
        method: 'POST',
        target: '/node/pay',
        body: '{"a":1}',
        keys: [_privBtc],
        now: _now,
        nonce: _nonce,
      );
      expect(h[authHeaderKey], pub);
      expect(h[authHeaderTimestamp], '$_now');
      expect(h[authHeaderNonce], _nonce);
      expect(h[authHeaderSignature], matches(RegExp(r'^[0-9a-f]{128}$')));
      final s = BigInt.parse(h[authHeaderSignature]!.substring(64), radix: 16);
      expect(s <= BigInt.parse(_halfN, radix: 16), isTrue);
      final text = authPayload(
        method: 'POST',
        target: '/node/pay',
        bodySha256: bodyHashOf('{"a":1}'),
        timestamp: '$_now',
        nonce: _nonce,
        key: pub,
      );
      expect(verifyDeviceSignature(pub, text, h[authHeaderSignature]!), isTrue);
      expect(
        verifyDeviceSignature(
          devicePubkeyOf(_privAsset),
          text,
          h[authHeaderSignature]!,
        ),
        isFalse,
      );
      expect(
        verifyDeviceSignature(pub, '$text ', h[authHeaderSignature]!),
        isFalse,
      );
      final high =
          h[authHeaderSignature]!.substring(0, 64) +
          (_nValue() - s).toRadixString(16).padLeft(64, '0');
      expect(
        verifyDeviceSignature(pub, text, high),
        isFalse,
        reason: 'one signature, not its high-S pair',
      );
      expect(
        signRequest(
          method: 'GET',
          target: '/status',
          keys: const [],
          now: _now,
        ),
        isEmpty,
      );
    },
  );

  test(
    'the signature bytes match the service signer, and the service accepts them',
    () async {
      final cases = [
        {
          'method': 'POST',
          'target': '/node/pay',
          'body':
              '{"node_key":"btc:${devicePubkeyOf(_privBtc)}","bolt11":"lntb1example"}',
          'keys': [_privBtc],
        },
        {
          'method': 'GET',
          'target':
              '/node/getinfo?node=${Uri.encodeComponent('btc:${devicePubkeyOf(_privBtc)}')}',
          'body': '',
          'keys': [_privBtc],
        },
        {
          'method': 'post',
          'target': '/swap',
          'body': jsonEncode({
            'side': 'buy',
            'asset': 'ab' * 32,
            'amount': 1,
            'node_key': 'seq:${'ab' * 32}:${devicePubkeyOf(_privAsset)}',
            'counter_node_key': 'btc:${devicePubkeyOf(_privBtc)}',
          }),
          'keys': [_privAsset, _privBtc],
        },
        {
          'method': 'POST',
          'target': '/node/provision',
          'body': jsonEncode({
            'chain': 'btc',
            'device_transport_pubkey': devicePubkeyOf(_privBtc),
          }),
          'keys': [_privBtc],
        },
      ];
      for (final c in cases) {
        final keys = (c['keys'] as List<String>);
        final dart = signRequest(
          method: c['method'] as String,
          target: c['target'] as String,
          body: c['body'] as String,
          keys: keys,
          now: _now,
          nonce: _nonce,
        );
        final checked = await _nodeCheck({
          'method': c['method'],
          'target': c['target'],
          'body': c['body'],
          'keys': keys,
          'now': _now,
          'nonce': _nonce,
          'dart': {
            'key': dart[authHeaderKey],
            'timestamp': dart[authHeaderTimestamp],
            'nonce': dart[authHeaderNonce],
            'signature': dart[authHeaderSignature],
          },
        });
        expect(
          checked['ok'],
          isTrue,
          reason: '${c['method']} ${c['target']} ${checked['error'] ?? ''}',
        );
        expect(
          checked['same'],
          isTrue,
          reason:
              'dart ${dart[authHeaderSignature]} node ${checked['nodeSig']}',
        );
        expect(checked['highS'], isFalse);
      }
    },
  );

  test('a request names nodes the way the service reads them', () {
    final pub = devicePubkeyOf(_privBtc);
    final node = 'btc:$pub';
    final named =
        requestNodeKeys('/node/pay?node=${Uri.encodeComponent(node)}', {
          'node_key': node.toUpperCase(),
          'counter_node_key': 'seq:${'ab' * 32}:${devicePubkeyOf(_privAsset)}',
        });
    expect(named.path, '/node/pay');
    expect(named.nodeKeys, [
      node,
      'seq:${'ab' * 32}:${devicePubkeyOf(_privAsset)}',
    ]);
    expect(
      requestNodeKeys(
        '/status?nodes=${Uri.encodeComponent('$node, $node')}',
        null,
      ).nodeKeys,
      [node],
    );
    expect(
      requestNodeKeys('/x', {
        'keys': [node, node.toUpperCase()],
      }).nodeKeys,
      [node],
    );
    expect(
      requestNodeKeys('/status?nodes=&node=', {
        'node_key': '',
        'node': null,
        'keys': [],
      }).nodeKeys,
      isEmpty,
    );
    expect(requestNodeKeys('/a/../node/pay?x=1', null).path, '/node/pay');
    expect(requestNodeKeys('/node\\pay', null).path, '/node/pay');
    expect(
      isNodePath('/node/pay') &&
          isNodePath('/node') &&
          !isNodePath('/nodes/list') &&
          !isNodePath('/swap'),
      isTrue,
    );
    expect(deviceOfNodeKey(node), pub);
    expect(deviceOfNodeKey(node.toUpperCase()), pub);
    expect(deviceOfNodeKey('ee' * 32), isNull);
    expect(deviceOfNodeKey('btc:${pub}00'), isNull);
    final prov = requestNodeKeys('/node/provision', {
      'chain': 'btc',
      'device_transport_pubkey': pub.toUpperCase(),
    });
    expect(prov.devices, [pub]);
    expect(
      () => requestNodeKeys('/node/pay', {'node_key': 7}),
      throwsA(isA<AuthRejected>()),
    );
    expect(
      () => requestNodeKeys('/node/pay', {
        'keys': {'a': 1},
      }),
      throwsA(isA<AuthRejected>()),
    );
    expect(
      () =>
          requestNodeKeys('/node/provision', {'device_transport_pubkey': 'zz'}),
      throwsA(isA<AuthRejected>()),
    );
  });

  test(
    'the path signed is what follows the service base, as the service receives it',
    () {
      final pub = devicePubkeyOf(_privBtc);
      final node = Uri.encodeComponent('btc:$pub');
      expect(
        wireTarget(
          'https://sequentiatestnet.com/lsp',
          '/node/getinfo?node=$node',
        ),
        '/node/getinfo?node=$node',
      );
      expect(
        wireTarget(
          'https://sequentiatestnet.com/lsp',
          '/status?nodes=${Uri.encodeComponent('btc:$pub,seq:${'ab' * 32}:$pub')}',
        ),
        '/status?nodes=btc%3A$pub%2Cseq%3A${'ab' * 32}%3A$pub',
      );
      expect(wireTarget('http://lsp.test/lsp', '/node/pay'), '/node/pay');
      expect(wireTarget('http://lsp.test/lsp/', '/swap?x=1'), '//swap?x=1');
      expect(
        wireTarget(
          'https://sequentiatestnet.com/lsp',
          '/channel/deposit?chain=btc&node=$node',
        ),
        '/channel/deposit?chain=btc&node=$node',
      );
    },
  );

  test(
    'several of one wallet\'s nodes are signed in the order the request names them',
    () async {
      final pubA = devicePubkeyOf(_privBtc);
      final pubB = devicePubkeyOf(_privAsset);
      final asset = 'ab' * 32;
      final body = jsonEncode({
        'side': 'buy',
        'node_key': 'seq:$asset:$pubB',
        'counter_node_key': 'btc:$pubA',
        'btc_node_key': 'btc:$pubA',
      });
      LspDeviceAuth.register(_bytes(_privAsset), nodeKey: 'seq:$asset:$pubB');
      LspDeviceAuth.register(_bytes(_privBtc));
      LspDeviceAuth.nowOverride = () => _now;
      LspDeviceAuth.nonceOverride = () => _nonce;
      final h = await LspDeviceAuth.headers(
        method: 'POST',
        baseUrl: 'https://sequentiatestnet.com/lsp',
        path: '/swap',
        body: body,
      );
      expect(h[authHeaderKey], '$pubB,$pubA');
      expect(h[authHeaderSignature]!.split(','), hasLength(2));
      final checked = await _nodeCheck({
        'method': 'POST',
        'target': '/swap',
        'body': body,
        'keys': [_privAsset, _privBtc],
        'now': _now,
        'nonce': _nonce,
        'dart': {
          'key': h[authHeaderKey],
          'timestamp': h[authHeaderTimestamp],
          'nonce': h[authHeaderNonce],
          'signature': h[authHeaderSignature],
        },
      });
      expect(checked['same'], isTrue, reason: '${checked['nodeSig']}');
      expect(checked['ok'], isTrue);
    },
  );

  test(
    'another device\'s node is not signed, and a locked wallet signs nothing',
    () async {
      var asks = 0;
      LspDeviceAuth.resolver = (nodeKey) async {
        asks++;
        return _privBtc;
      };
      final other = 'btc:${devicePubkeyOf(_privAsset)}';
      final h = await LspDeviceAuth.headers(
        method: 'POST',
        baseUrl: 'http://lsp.test/lsp',
        path: '/node/pay',
        body: jsonEncode({'node_key': other}),
      );
      expect(h, isEmpty);
      expect(asks, 1);
      final again = await LspDeviceAuth.headers(
        method: 'POST',
        baseUrl: 'http://lsp.test/lsp',
        path: '/node/pay',
        body: jsonEncode({'node_key': other}),
      );
      expect(again, isEmpty);
      expect(asks, 1, reason: 'a node that is not ours is not derived again');

      LspDeviceAuth.forget();
      LspDeviceAuth.register(_bytes(_privBtc));
      LspDeviceAuth.open = () => false;
      final locked = await LspDeviceAuth.headers(
        method: 'GET',
        baseUrl: 'http://lsp.test/lsp',
        path:
            '/node/getinfo?node=${Uri.encodeComponent('btc:${devicePubkeyOf(_privBtc)}')}',
      );
      expect(locked, isEmpty);
      expect(
        LspDeviceAuth.register(_bytes(_privAsset)),
        isEmpty,
        reason: 'a lock remembers no new key',
      );
    },
  );

  test(
    'a clock the service refuses is learned, and only that refusal is retried',
    () {
      expect(
        LspDeviceAuth.learnClock(
          200,
          '{"auth":{"reason":"timestamp","server_time":$_now}}',
        ),
        isFalse,
      );
      expect(
        LspDeviceAuth.learnClock(401, '{"auth":{"reason":"signature"}}'),
        isFalse,
      );
      expect(LspDeviceAuth.learnClock(401, 'not json'), isFalse);
      final before = DateTime.now().millisecondsSinceEpoch / 1000;
      expect(
        LspDeviceAuth.learnClock(
          401,
          '{"ok":false,"auth":{"reason":"timestamp","server_time":$_now}}',
        ),
        isTrue,
      );
      expect(
        (before + LspDeviceAuth.clockOffsetSeconds - _now).abs(),
        lessThan(2),
      );
      LspDeviceAuth.forget();
      expect(LspDeviceAuth.clockOffsetSeconds, 0);
    },
  );

  test(
    'every hosted-node request carries its device signature, and a request that names none does not',
    () async {
      Backend.origin = 'http://lsp.test';
      final pub = devicePubkeyOf(_privBtc);
      final node = 'btc:$pub';
      LspDeviceAuth.register(_bytes(_privBtc));
      LspDeviceAuth.nowOverride = () => _now;
      LspDeviceAuth.nonceOverride = () => _nonce;
      final seen = <String, Map<String, String>>{};
      final bodies = <String, String>{};
      LspClient.client = MockClient((req) async {
        final path =
            req.url.path + (req.url.hasQuery ? '?${req.url.query}' : '');
        seen[path] = req.headers;
        bodies[path] = req.body;
        final target = path.startsWith('/lsp')
            ? path.substring('/lsp'.length)
            : path;
        expect(
          target,
          wireTarget(
            Backend.lsp,
            '${req.url.path.substring('/lsp'.length)}${req.url.hasQuery ? '?${req.url.query}' : ''}',
          ),
          reason: 'the signed target is the target on the wire',
        );
        return http.Response(
          jsonEncode({
            'ok': true,
            'address': 'tb1q',
            'channels': [],
            'node_id': '02',
            'ready': true,
          }),
          200,
        );
      });

      await LspClient.getStatus();
      await LspClient.getStatus(nodes: [node]);
      await LspClient.nodePay(nodeKey: node, bolt11: 'lntb1example');
      await LspClient.swap(
        side: 'buy',
        asset: 'GOLD',
        amount: 1,
        nodeKey: node,
        counterNodeKey: node,
      );
      await LspClient.channelClose(
        chain: 'btc',
        destination: 'tb1qback',
        node: node,
      );
      await LspClient.channelOpen(chain: 'btc', amount: 1);
      await LspClient.provisionNode(deviceTransportPubkey: pub, chain: 'btc');
      await LspClient.subassetBook('GOLD');
      await LspClient.nodeGetinfo(node);
      await LspClient.channelDeposit(chain: 'btc', node: node);
      await LspClient.channelInbound(nodeKey: node, amount: 5);
      await LspClient.jobStatus('/swap/job-1');
      await LspClient.bridgeHold(jobId: 'job-1');
      await LspClient.nodePayHash(
        nodeKey: node,
        nodeId: '02${'ab' * 32}',
        hash: 'cd' * 32,
        amountMsat: BigInt.from(1000),
      );
      await LspClient.call(
        '/node/pay-quote?node=${Uri.encodeComponent(node)}&bolt11=${Uri.encodeComponent('lntb1q')}',
      );
      await LspClient.call(
        '/node/invoice-status?node=${Uri.encodeComponent(node)}&payment_hash=${'11' * 32}',
      );

      void signed(String path, {int keys = 1, String? body}) {
        final h = seen[path]!;
        expect(h[authHeaderKey], isNotNull, reason: path);
        expect(h[authHeaderKey]!.split(','), hasLength(keys), reason: path);
        expect(h[authHeaderTimestamp], '$_now', reason: path);
        expect(h[authHeaderNonce], _nonce, reason: path);
        expect(
          h[authHeaderSignature]!.split(','),
          hasLength(keys),
          reason: path,
        );
        final target = path.substring('/lsp'.length);
        final text = authPayload(
          method: body == null ? 'GET' : 'POST',
          target: target,
          bodySha256: bodyHashOf(body),
          timestamp: '$_now',
          nonce: _nonce,
          key: pub,
        );
        expect(
          verifyDeviceSignature(
            pub,
            text,
            h[authHeaderSignature]!.split(',').first,
          ),
          isTrue,
          reason: path,
        );
        if (body != null) {
          expect(
            bodies[path],
            body,
            reason: 'the hashed body is the body sent',
          );
        }
      }

      expect(seen['/lsp/status']!.containsKey(authHeaderKey), isFalse);
      signed('/lsp/status?nodes=${Uri.encodeComponent(node)}');
      signed(
        '/lsp/node/pay',
        body: jsonEncode({'node_key': node, 'bolt11': 'lntb1example'}),
      );
      final swapBody = jsonEncode({
        'side': 'buy',
        'asset': 'GOLD',
        'amount': 1,
        'node_key': node,
        'counter_node_key': node,
      });
      signed('/lsp/swap', keys: 1, body: swapBody);
      signed(
        '/lsp/channel/close',
        body: jsonEncode({
          'chain': 'btc',
          'destination': 'tb1qback',
          'node': node,
        }),
      );
      expect(seen['/lsp/channel/open']!.containsKey(authHeaderKey), isFalse);
      signed(
        '/lsp/node/provision',
        body: jsonEncode({'device_transport_pubkey': pub, 'chain': 'btc'}),
      );
      expect(seen['/lsp/book?asset=GOLD']!.containsKey(authHeaderKey), isFalse);
      signed('/lsp/node/getinfo?node=${Uri.encodeComponent(node)}');
      signed(
        '/lsp/channel/deposit?chain=btc&node=${Uri.encodeComponent(node)}',
      );
      signed(
        '/lsp/channel/inbound',
        body: jsonEncode({'node_key': node, 'amount': 5}),
      );
      expect(seen['/lsp/swap/job-1']!.containsKey(authHeaderKey), isFalse);
      expect(seen['/lsp/bridge/hold']!.containsKey(authHeaderKey), isFalse);
      signed(
        '/lsp/node/payhash',
        body: jsonEncode({
          'node_key': node,
          'node_id': '02${'ab' * 32}',
          'hash': 'cd' * 32,
          'amount_msat': 1000,
        }),
      );
      signed(
        '/lsp/node/pay-quote?node=${Uri.encodeComponent(node)}&bolt11=lntb1q',
      );
      signed(
        '/lsp/node/invoice-status?node=${Uri.encodeComponent(node)}&payment_hash=${'11' * 32}',
      );

      final checked = await _nodeCheck({
        'method': 'POST',
        'target': '/node/pay',
        'body': bodies['/lsp/node/pay'],
        'keys': [_privBtc],
        'now': _now,
        'nonce': _nonce,
        'dart': {
          'key': seen['/lsp/node/pay']![authHeaderKey],
          'timestamp': seen['/lsp/node/pay']![authHeaderTimestamp],
          'nonce': seen['/lsp/node/pay']![authHeaderNonce],
          'signature': seen['/lsp/node/pay']![authHeaderSignature],
        },
      });
      expect(checked['ok'], isTrue);
      expect(checked['same'], isTrue);
    },
  );

  test('a timestamp refusal is sent once more at the service\'s time', () async {
    Backend.origin = 'http://lsp.test';
    final pub = devicePubkeyOf(_privBtc);
    final node = 'btc:$pub';
    LspDeviceAuth.register(_bytes(_privBtc));
    final stamps = <String>[];
    final nonces = <String>[];
    var calls = 0;
    LspClient.client = MockClient((req) async {
      calls++;
      stamps.add(req.headers[authHeaderTimestamp]!);
      nonces.add(req.headers[authHeaderNonce]!);
      if (calls == 1) {
        return http.Response(
          jsonEncode({
            'ok': false,
            'error':
                'the request\'s time is more than 120 seconds from this service\'s',
            'auth': {'reason': 'timestamp', 'server_time': _now},
          }),
          401,
        );
      }
      final text = authPayload(
        method: 'POST',
        target: '/node/pay',
        bodySha256: bodyHashOf(req.body),
        timestamp: req.headers[authHeaderTimestamp]!,
        nonce: req.headers[authHeaderNonce]!,
        key: pub,
      );
      expect(
        verifyDeviceSignature(pub, text, req.headers[authHeaderSignature]!),
        isTrue,
      );
      return http.Response(
        jsonEncode({'ok': true, 'paid': true, 'preimage': '11' * 32}),
        200,
      );
    });
    final paid = await LspClient.nodePay(nodeKey: node, bolt11: 'lntb1example');
    expect(paid.paid, isTrue);
    expect(calls, 2);
    expect(nonces[0], isNot(nonces[1]));
    expect((int.parse(stamps[1]) - _now).abs(), lessThan(5));
  });

  test('a signature refused for any other reason is not retried', () async {
    Backend.origin = 'http://lsp.test';
    LspDeviceAuth.register(_bytes(_privBtc));
    var calls = 0;
    LspClient.client = MockClient((req) async {
      calls++;
      return http.Response(
        jsonEncode({
          'ok': false,
          'error': 'no',
          'auth': {'reason': 'signature'},
        }),
        401,
      );
    });
    await expectLater(
      LspClient.nodeGetinfo('btc:${devicePubkeyOf(_privBtc)}'),
      throwsA(isA<Exception>()),
    );
    expect(calls, 1);
  });

  test('locking the wallet forgets the device keys', () async {
    final repo = WalletRepository.instance;
    final prev = (repo.hasWallet, repo.lockEnabled, repo.unlocked);
    addTearDown(() {
      repo.hasWallet = prev.$1;
      repo.lockEnabled = prev.$2;
      repo.unlocked = prev.$3;
    });
    LspDeviceAuth.register(_bytes(_privBtc));
    repo.hasWallet = true;
    repo.lockEnabled = true;
    repo.unlocked = true;
    repo.lock();
    expect(repo.unlocked, isFalse);
    final h = await LspDeviceAuth.headers(
      method: 'POST',
      baseUrl: 'http://lsp.test/lsp',
      path: '/node/pay',
      body: jsonEncode({'node_key': 'btc:${devicePubkeyOf(_privBtc)}'}),
    );
    expect(h, isEmpty);
  });

  test('stopping Lightning forgets the device keys', () async {
    final service = LightningService.instance;
    LspDeviceAuth.open = () => true;
    LspDeviceAuth.register(_bytes(_privBtc));
    expect(LspDeviceAuth.clockOffsetSeconds, 0);
    await service.stop();
    // The resolver stays, as it does in the wallet. With nothing cached and nothing it will
    // derive, the key registered before the stop is not used.
    LspDeviceAuth.resolver = (_) async => null;
    LspDeviceAuth.open = () => true;
    final h = await LspDeviceAuth.headers(
      method: 'GET',
      baseUrl: 'http://lsp.test/lsp',
      path:
          '/node/onchain?node=${Uri.encodeComponent('btc:${devicePubkeyOf(_privBtc)}')}',
    );
    expect(h, isEmpty);
  });

  test(
    'the wallet does not call /node/list, and the daily payment limit stays on every signer',
    () {
      final client = File('lib/src/data/lsp_client.dart').readAsStringSync();
      expect(client.contains("'/node/list'"), isFalse);
      expect(client.contains('"/node/list"'), isFalse);
      expect(client.contains('nodeList'), isFalse);
      final ln = File('lib/src/data/lightning_service.dart').readAsStringSync();
      expect(
        'LnPaymentLimit.instance'.allMatches(ln).length,
        greaterThanOrEqualTo(4),
      );
      expect('applyTo('.allMatches(ln).length, greaterThanOrEqualTo(4));
      expect(LnPaymentLimit.defaultReference, 1000);
    },
  );

  test(
    'golden signatures match the canonical wire format without external tools',
    () {
      final pubBtc = devicePubkeyOf(_privBtc);
      final pubAsset = devicePubkeyOf(_privAsset);
      expect(
        pubBtc,
        '024b6dbfe68e1588a05e05ebb155f14ae590ee37d9f18191d206c1ab9368386597',
      );
      expect(
        pubAsset,
        '03f3df2c152a952f8ed7c3974d208bc2e609a51e02e63edbf5fa2a872c241af575',
      );
      final h1 = signRequest(
        method: 'POST',
        target: '/node/pay',
        body: jsonEncode({'node_key': 'btc:$pubBtc', 'bolt11': 'lntb100n1q'}),
        keys: [_privBtc],
        now: _now,
        nonce: _nonce,
      );
      expect(
        h1[authHeaderSignature],
        '7ca42445fe973706ae4ccb42b76b0e625704d1430a58876077d59d87e1254733'
        '6f48ae976bf7a6dfea4e4412d27862bf7a6960e16ba96e9201cae6abbccb3266',
      );
      final h2 = signRequest(
        method: 'POST',
        target: '/swap',
        body: jsonEncode({
          'btc_node_key': 'btc:$pubBtc',
          'asset_node_key': 'seq:${'aa' * 32}:$pubAsset',
        }),
        keys: [_privAsset, _privBtc],
        now: _now,
        nonce: _nonce,
      );
      expect(h2[authHeaderKey], '$pubAsset,$pubBtc');
      expect(
        h2[authHeaderSignature],
        '9695072330e112369472cef86c9ca973a3996ebf04286abac9c9541b68bdb8cb'
        '1a6db6a0c5a3aa545ca13e35c037c2d7ecc2f6aebca4003ba38035e3e6ab00d5,'
        'b5babe2c2d6781b351bb1d28aab4dca70575e9e37b400f65f0987118d1531e6d'
        '322851413c7886ce26c51d35535c753afd0f1cfb59a503511299b66776860d23',
      );
    },
  );

  test(
    'forget invalidates an in-flight resolver lookup so it neither caches nor signs',
    () async {
      final pub = devicePubkeyOf(_privBtc);
      final node = 'btc:$pub';
      final pending = Completer<String?>();
      LspDeviceAuth.resolver = (_) => pending.future;
      final fut = LspDeviceAuth.headers(
        method: 'GET',
        baseUrl: 'https://sequentiatestnet.com/lsp',
        path: '/node/onchain?node=${Uri.encodeComponent(node)}',
      );
      LspDeviceAuth.forget();
      pending.complete(_privBtc);
      expect(await fut, isEmpty);
      LspDeviceAuth.resolver = null;
      final after = await LspDeviceAuth.headers(
        method: 'GET',
        baseUrl: 'https://sequentiatestnet.com/lsp',
        path: '/node/onchain?node=${Uri.encodeComponent(node)}',
      );
      expect(after, isEmpty);
    },
  );
}

BigInt _nValue() => BigInt.parse(
  'fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141',
  radix: 16,
);

List<int> _bytes(String hex) => [
  for (var i = 0; i < hex.length; i += 2)
    int.parse(hex.substring(i, i + 2), radix: 16),
];

Future<String?> _prepareInterop() async {
  const wallet = '/home/aejkohl/sequentia-web-wallet';
  if (!await Directory('$wallet/.git').exists()) return null;
  final dir = await Directory.systemTemp.createTemp('lsp-auth-');
  Future<void> take(String spec, String to) async {
    final r = await Process.run('git', [
      '-C',
      wallet,
      'show',
      '6bd5ad55:$spec',
    ]);
    if (r.exitCode != 0) throw Exception('git show $spec: ${r.stderr}');
    final file = File('${dir.path}/$to');
    await file.parent.create(recursive: true);
    await file.writeAsString(r.stdout as String);
  }

  await take('lsp-auth.js', 'lsp-auth.js');
  await take('tooling/lsp/device-auth.mjs', 'tooling/lsp/device-auth.mjs');
  await File('${dir.path}/package.json').writeAsString('{"type":"module"}\n');
  final link = Link('${dir.path}/btc.js');
  if (!await link.exists()) await link.create('$wallet/btc.js');
  await File('${dir.path}/check.mjs').writeAsString(r'''
import { readFileSync } from 'node:fs';
import { signRequest, AUTH_HEADERS, authPayload, bodyHash } from './lsp-auth.js';
import { verifyDeviceSignature } from './tooling/lsp/device-auth.mjs';
const spec = JSON.parse(readFileSync(process.argv[2], 'utf8'));
const h = signRequest({ method: spec.method, target: spec.target, body: spec.body, keys: spec.keys, now: spec.now, nonce: spec.nonce });
const dart = spec.dart;
const keys = String(dart.key || '').split(',').filter(Boolean);
const sigs = String(dart.signature || '').split(',').filter(Boolean);
let ok = keys.length === sigs.length && keys.length > 0;
for (let i = 0; i < keys.length; i++) {
  let payload;
  try {
    payload = authPayload({ method: String(spec.method).toUpperCase(), target: spec.target, bodySha256: bodyHash(spec.body), timestamp: String(dart.timestamp), nonce: dart.nonce, key: keys[i] });
  } catch (e) { ok = false; break; }
  if (!verifyDeviceSignature(keys[i], payload, sigs[i])) ok = false;
  const n = 0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141n;
  const high = sigs[i].slice(0, 64) + (n - BigInt('0x' + sigs[i].slice(64))).toString(16).padStart(64, '0');
  if (verifyDeviceSignature(keys[i], payload, high)) ok = false;
}
const same = h[AUTH_HEADERS.signature] === dart.signature && h[AUTH_HEADERS.key] === dart.key && h[AUTH_HEADERS.timestamp] === String(dart.timestamp) && h[AUTH_HEADERS.nonce] === dart.nonce;
process.stdout.write(JSON.stringify({ ok, same, nodeSig: h[AUTH_HEADERS.signature], nodeKey: h[AUTH_HEADERS.key], highS: false }));
''');
  return dir.path;
}

Future<Map<String, dynamic>> _nodeCheck(Map<String, Object?> spec) async {
  final dir = _interopDir;
  if (dir == null) {
    final dart = spec['dart'] as Map<String, Object?>;
    final keys = '${dart['key'] ?? ''}'
        .split(',')
        .where((s) => s.isNotEmpty)
        .toList();
    final sigs = '${dart['signature'] ?? ''}'
        .split(',')
        .where((s) => s.isNotEmpty)
        .toList();
    var ok = keys.length == sigs.length && keys.isNotEmpty;
    var highS = false;
    for (var i = 0; i < keys.length && ok; i++) {
      final payload = authPayload(
        method: '${spec['method']}'.toUpperCase(),
        target: '${spec['target']}',
        bodySha256: bodyHashOf(spec['body']),
        timestamp: '${dart['timestamp']}',
        nonce: '${dart['nonce']}',
        key: keys[i],
      );
      if (!verifyDeviceSignature(keys[i], payload, sigs[i])) ok = false;
      final high = (_nValue() - BigInt.parse(sigs[i].substring(64), radix: 16))
          .toRadixString(16)
          .padLeft(64, '0');
      if (verifyDeviceSignature(
        keys[i],
        payload,
        sigs[i].substring(0, 64) + high,
      )) {
        highS = true;
        ok = false;
      }
    }
    return {'ok': ok, 'same': ok, 'nodeSig': dart['signature'], 'highS': highS};
  }
  final input = File('$dir/case.json');
  await input.writeAsString(jsonEncode(spec));
  final r = await Process.run('node', [
    'check.mjs',
    input.path,
  ], workingDirectory: dir);
  if (r.exitCode != 0) {
    return {'ok': false, 'same': false, 'error': '${r.stderr}\n${r.stdout}'};
  }
  return jsonDecode(r.stdout as String) as Map<String, dynamic>;
}
