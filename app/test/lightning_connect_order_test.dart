// ambra#131: a freshly provisioned keyless node does not finish starting until its device signer
// is attached, so `connectNode` attaches the signer first and waits for the node after (the web
// wallet's `provisionAndConnect`).
import 'dart:convert';
import 'dart:typed_data';

import 'package:ambra/src/data/config.dart';
import 'package:ambra/src/data/lightning_service.dart';
import 'package:ambra/src/data/lsp_client.dart';
import 'package:ambra/src/data/seqln_signer.dart';
import 'package:ambra/src/rust/api/signer.dart' as rust;
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
// The store the mock preferences sit on, to hold a read of the close destinations.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/types.dart';

class _Core implements RustLibApi {
  @override
  dynamic noSuchMethod(Invocation i) {
    if (i.memberName == #crateApiSignerSeqlnDeriveAsset || i.memberName == #crateApiSignerSeqlnDeriveNode) {
      return rust.LnNodeKeys(transportPrivkey: Uint8List(32), signingSeed: 'seed');
    }
    if (i.memberName == #crateApiSignerDevicePubkey) return '02${'11' * 32}';
    throw StateError('Unexpected core call: ${i.memberName}');
  }
}

class _Signer implements SeqlnSigner {
  _Signer(this.events, {this.fails = false});
  final List<String> events;
  final bool fails;
  bool attached = false;
  Future<void> Function()? whileConnecting;

  @override
  void Function(SeqlnStatus status)? onStatus;
  @override
  SeqlnSigner setPolicy(SeqlnPolicy mode) => this;
  @override
  Future<void> connect({
    required String wsUrl,
    required List<int> hostStaticPubkey,
    required List<int> deviceStaticPrivkey,
    Duration openTimeout = const Duration(seconds: 15),
  }) async {
    events.add('connect');
    if (fails) throw StateError('no link');
    await whileConnecting?.call();
    attached = true;
  }

  @override
  Future<String> whenNodeId({Duration timeout = const Duration(seconds: 20)}) async => 'node';
  @override
  Future<void> disconnect() async {
    events.add('disconnect');
    attached = false;
  }

  @override
  dynamic noSuchMethod(Invocation i) => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.initMock(api: _Core()));
  final asset = 'ab' * 32;
  final service = LightningService.instance;
  late List<String> events;
  late List<_Signer> signers;
  late String key;
  var ready = true;
  // Run while the node is being provisioned, or asked whether it is ready.
  Future<void> Function()? onProvision, onGetinfo;
  var n = 0;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    events = [];
    signers = [];
    ready = true;
    onProvision = onGetinfo = null;
    key = 'seq:node-${n++}';
    final ws = Backend.lnWsUrl, host = Backend.lnHostPubkey, client = LspClient.client;
    Backend.lnWsUrl = 'wss://lsp.invalid';
    Backend.lnHostPubkey = '02${'22' * 32}';
    service.debugSigner = (_) {
      final s = _Signer(events);
      signers.add(s);
      return s;
    };
    LspClient.client = MockClient((request) async {
      if (request.url.path.endsWith('/node/provision')) {
        await onProvision?.call();
        return http.Response(
            jsonEncode({'ok': true, 'key': key, 'host_pubkey': '02${'33' * 32}', 'public_ws_path': '/n'}), 200);
      }
      events.add('getinfo');
      await onGetinfo?.call();
      // A keyless node answers ready only once its signer is attached.
      return http.Response(jsonEncode({'ok': true, 'ready': ready && signers.any((s) => s.attached)}), 200);
    });
    addTearDown(() async {
      await service.stop();
      service.debugSigner = null;
      service.debugReadyTimeout = null;
      LspClient.client = client;
      Backend.lnWsUrl = ws;
      Backend.lnHostPubkey = host;
    });
  });

  /// The payment limit reads the fee rates over HTTP: answered here, never from the network.
  Future<T> offline<T>(Future<T> Function() act) =>
      http.runWithClient(act, () => MockClient((_) async => http.Response('{}', 200)));
  Future<String> connect({void Function()? checkWallet}) =>
      offline(() => service.connectNode('words', asset: asset, checkWallet: checkWallet));

  test('the signer is attached before the node is waited for, and a keyless node is ready at once', () async {
    final watch = Stopwatch()..start();
    expect(await connect(), key);
    expect(events, ['connect', 'getinfo']);
    expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
    expect(service.ownConnected(key), isTrue);
  });

  test('two calls at once make one signer', () async {
    expect(await Future.wait([connect(), connect()]), [key, key]);
    expect(signers, hasLength(1));
    expect(events.where((e) => e == 'connect'), hasLength(1));
  });

  test('a signer that cannot connect is dropped without the wait, and a retry makes another', () async {
    service.debugSigner = (_) => _Signer(events, fails: true);
    await expectLater(connect(), throwsA(predicate((e) => '$e'.contains('Could not bring your device signer online'))));
    expect(events, ['connect', 'disconnect']);
    expect(service.ownConnected(key), isFalse);
    service.debugSigner = (_) {
      final s = _Signer(events);
      signers.add(s);
      return s;
    };
    expect(await connect(), key);
    expect(service.ownConnected(key), isTrue);
  });

  test('a wallet exchanged while the node starts ends the wait and detaches its signer', () async {
    ready = false;
    final changed = StateError('wallet changed');
    final work = connect(checkWallet: () {
      if (events.contains('getinfo')) throw changed;
    });
    await expectLater(work, throwsA(same(changed)));
    expect(events, ['connect', 'getinfo', 'disconnect']);
    expect(signers.single.attached, isFalse);
    expect(service.ownConnected(key), isFalse);
  });

  test("one caller's wallet refusal is not the next caller's", () async {
    var calls = 0;
    final first = connect(checkWallet: () {
      // Refused after the signer is attached.
      if (events.contains('connect') && calls++ == 0) throw StateError('first only');
    });
    final refused = expectLater(first, throwsStateError);
    final second = connect();
    await refused;
    expect(await second, key);
    expect(service.ownConnected(key), isTrue);
    expect(signers, hasLength(2));
    expect(signers.first.attached, isFalse);
  });

  Future<void> nothingIsLeft() async {
    expect(service.ownConnected(key), isFalse);
    expect(signers.where((s) => s.attached), isEmpty);
    await expectLater(service.approveCloseDestination(key, '00'), throwsA(predicate((e) => '$e'.contains('not running'))));
  }

  test('a node that never gets ready fails the connect and leaves no signer to reuse', () async {
    ready = false;
    service.debugReadyTimeout = const Duration(seconds: -1);
    await expectLater(connect(), throwsA(predicate((e) => '$e'.contains('still preparing'))));
    expect(events, ['connect', 'getinfo', 'disconnect']);
    await nothingIsLeft();
    // A second caller waiting on a failing attempt makes its own, and fails in its own right.
    final both = [connect(), connect()].map((f) => expectLater(f, throwsException)).toList();
    await Future.wait(both);
    expect(signers, hasLength(3));
    await nothingIsLeft();
    ready = true;
    expect(await connect(), key);
    expect(signers, hasLength(4));
    expect(service.ownConnected(key), isTrue);
  });

  final stopped = throwsA(predicate((e) => '$e'.contains('Lightning was stopped')));

  test('stop() while the node is provisioned makes no signer', () async {
    onProvision = service.stop;
    await expectLater(connect(), stopped);
    expect(signers, isEmpty);
    await nothingIsLeft();
  });

  test('stop() while the payment limit is applied connects nothing', () async {
    final work = http.runWithClient(
        () => service.connectNode('words', asset: asset),
        () => MockClient((_) async {
              await service.stop();
              return http.Response('{}', 200);
            }));
    await expectLater(work, stopped);
    expect(events, isNot(contains('connect')));
    await nothingIsLeft();
  });

  test('stop() while the close destinations are read connects nothing', () async {
    // The payment limit is read once and kept: the store read below is the close destinations'.
    await connect();
    await service.stop();
    events.clear();
    SharedPreferences.resetStatic();
    var held = false;
    SharedPreferencesStorePlatform.instance = _HeldStore(() async {
      held = true;
      await service.stop();
    });
    addTearDown(() => SharedPreferences.setMockInitialValues({}));
    await expectLater(connect(), stopped);
    expect(held, isTrue);
    expect(events, isNot(contains('connect')));
    await nothingIsLeft();
  });

  test('stop() while the signer connects detaches it, though it attached afterwards', () async {
    service.debugSigner = (_) {
      final s = _Signer(events)..whileConnecting = service.stop;
      signers.add(s);
      return s;
    };
    await expectLater(connect(), stopped);
    expect(events, isNot(contains('getinfo')));
    await nothingIsLeft();
  });

  for (final answer in [false, true]) {
    test('stop() while the node is waited for (ready: $answer) registers nothing', () async {
      ready = answer;
      onGetinfo = service.stop;
      await expectLater(connect(), stopped);
      await nothingIsLeft();
    });
  }

  test('stop() ends a caller queued behind an attempt too, and a later call connects', () async {
    ready = false;
    onGetinfo = service.stop;
    final both = [connect(), connect()].map((f) => expectLater(f, stopped)).toList();
    await Future.wait(both);
    await nothingIsLeft();
    ready = true;
    onGetinfo = null;
    expect(await connect(), key);
    expect(service.ownConnected(key), isTrue);
  });

  test('stop() while the shared hub signer is prepared leaves the hub off', () async {
    await http.runWithClient(
        () => service.start('words'),
        () => MockClient((_) async {
              await service.stop();
              return http.Response('{}', 200);
            }));
    expect(events, isNot(contains('connect')));
    expect(service.connected, isFalse);
    expect(service.phase, 'idle');
  });
}

/// A preferences store that runs [onRead] before it first answers.
class _HeldStore extends InMemorySharedPreferencesStore {
  _HeldStore(this.onRead) : super.empty();
  Future<void> Function()? onRead;

  @override
  Future<Map<String, Object>> getAllWithParameters(GetAllParameters parameters) async {
    final run = onRead;
    onRead = null;
    await run?.call();
    return super.getAllWithParameters(parameters);
  }
}
