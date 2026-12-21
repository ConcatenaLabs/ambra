// `SeqlnSigner.disconnect()` ends while a read is waiting on a link that says nothing: cancelling
// the socket's subscription alone never wakes that read.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:ambra/src/data/seqln_signer.dart';
import 'package:ambra/src/rust/api/signer.dart' as rust;
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

class _Core implements RustLibApi {
  @override
  dynamic noSuchMethod(Invocation i) {
    if (i.memberName == #crateApiSignerSeqlnSignerFromMnemonic) return _Inner();
    if (i.memberName == #crateApiSignerDevicePubkey) return '02${'11' * 32}';
    if (i.memberName == #crateApiSignerNoiseSessionNewInitiator) return _Noise();
    throw StateError('Unexpected core call: ${i.memberName}');
  }
}

class _Inner implements rust.SeqlnSigner {
  @override
  dynamic noSuchMethod(Invocation i) => null;
}

class _Noise implements rust.NoiseSession {
  @override
  Uint8List writeActOne() => Uint8List(50);
  @override
  Uint8List readActTwo({required List<int> act2}) => Uint8List(66);
  @override
  dynamic noSuchMethod(Invocation i) => throw StateError('nothing is sent on this link');
}

void main() {
  setUpAll(() => RustLib.initMock(api: _Core()));
  const prompt = Duration(seconds: 1);
  final key = Uint8List(32);

  test('disconnect() ends a serving TCP signer whose link is idle', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = <Socket>[];
    server.listen((s) {
      accepted.add(s);
      s.listen((_) {}, onError: (_) {});
      s.add(Uint8List(50)); // act two, then silence
    });
    addTearDown(() async {
      for (final s in accepted) {
        s.destroy();
      }
      await server.close();
    });
    final signer = SeqlnSigner.fromMnemonic('words');
    await signer.connectTcp(host: '127.0.0.1', port: server.port, hostStaticPubkey: key, deviceStaticPrivkey: key);
    await signer.disconnect().timeout(prompt);
    expect(signer.state(), 'closed');
  });

  test('disconnect() ends a serving WebSocket signer whose link is idle', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = <WebSocket>[];
    server.listen((request) async {
      final ws = await WebSocketTransformer.upgrade(request);
      accepted.add(ws);
      ws.listen((_) {}, onError: (_) {});
      ws.add(Uint8List(50));
    });
    addTearDown(() async {
      for (final ws in accepted) {
        unawaited(ws.close());
      }
      await server.close(force: true);
    });
    final signer = SeqlnSigner.fromMnemonic('words');
    await signer.connect(wsUrl: 'ws://127.0.0.1:${server.port}', hostStaticPubkey: key, deviceStaticPrivkey: key);
    await signer.disconnect().timeout(prompt);
    expect(signer.state(), 'closed');
  });

  test('disconnect() during the handshake fails the connect still waiting for act two', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final heard = Completer<void>();
    final accepted = <Socket>[];
    server.listen((s) {
      accepted.add(s);
      s.listen((_) {
        if (!heard.isCompleted) heard.complete();
      }, onError: (_) {});
    });
    addTearDown(() async {
      for (final s in accepted) {
        s.destroy();
      }
      await server.close();
    });
    final signer = SeqlnSigner.fromMnemonic('words');
    final connecting = expectLater(
        signer
            .connectTcp(host: '127.0.0.1', port: server.port, hostStaticPubkey: key, deviceStaticPrivkey: key)
            .timeout(prompt),
        throwsStateError);
    await heard.future;
    await signer.disconnect().timeout(prompt);
    await connecting;
  });

  test('disconnect() while WebSocket upgrade is pending closes the socket immediately instead of hanging', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final reqArrived = Completer<HttpRequest>();
    final accepted = <WebSocket>[];
    server.listen((request) {
      if (!reqArrived.isCompleted) reqArrived.complete(request);
    });
    addTearDown(() async {
      for (final ws in accepted) {
        unawaited(ws.close());
      }
      await server.close(force: true);
    });
    final signer = SeqlnSigner.fromMnemonic('words');
    final connecting = expectLater(
        signer
            .connect(wsUrl: 'ws://127.0.0.1:${server.port}', hostStaticPubkey: key, deviceStaticPrivkey: key)
            .timeout(prompt),
        throwsStateError);
    final req = await reqArrived.future;
    await signer.disconnect().timeout(prompt);
    final ws = await WebSocketTransformer.upgrade(req);
    accepted.add(ws);
    await connecting;
  });
}
