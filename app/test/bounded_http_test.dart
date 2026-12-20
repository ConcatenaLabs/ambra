import 'dart:async';
import 'package:ambra/src/data/bounded_http.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:http/http.dart' as http;

class TrackingClient extends MockClient {
  TrackingClient() : super((_) async => http.Response('', 200));
  bool closed = false;
  @override
  void close() {
    closed = true;
    super.close();
  }
}

void main() {
  test('success closes client', () async {
    final client = TrackingClient();
    expect(await boundedHttp((_) async => 42, client: client), 42);
    expect(client.closed, isTrue);
  });
  test('failure closes client', () async {
    final client = TrackingClient();
    await expectLater(
      boundedHttp((_) async => throw StateError('failed'), client: client),
      throwsStateError,
    );
    expect(client.closed, isTrue);
  });
  test('deadline closes client and late failure is handled', () async {
    final client = TrackingClient();
    final pending = Completer<int>();
    await expectLater(
      boundedHttp(
        (_) => pending.future,
        client: client,
        timeout: const Duration(milliseconds: 1),
      ),
      throwsA(isA<TimeoutException>()),
    );
    expect(client.closed, isTrue);
    pending.completeError(StateError('late'));
    await Future<void>.delayed(Duration.zero);
  });
}
