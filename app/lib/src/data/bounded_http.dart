import 'package:http/http.dart' as http;

/// Release request resources on failure or deadline. An already running OS DNS
/// lookup cannot be cancelled by this deadline.
Future<T> boundedHttp<T>(
  Future<T> Function(http.Client) request, {
  Duration timeout = const Duration(seconds: 30),
  http.Client? client,
  http.Client Function()? clientFactory,
}) async {
  final owned = client ?? (clientFactory ?? http.Client.new)();
  try {
    return await request(owned).timeout(timeout);
  } finally {
    if (client == null) owned.close();
  }
}
