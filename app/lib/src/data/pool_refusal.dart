/// A refusal the wallet explains in plain words, shown as written in either mode and never taken
/// for a connection fault: the core marks its own (`staking::REFUSAL_MARK`), the app throws
/// [PoolRefusal] for its own.
library;

/// The core's mark before a refusal's text (`ambra_core::staking::REFUSAL_MARK`).
const kRefusalMark = '[refusal] ';

/// A refusal the app itself gives, in plain words.
class PoolRefusal implements Exception {
  PoolRefusal(this.message);
  final String message;
  @override
  String toString() => message;
}

/// The plain text of a refusal, or null when [e] is not one.
String? refusalText(Object e) {
  if (e is PoolRefusal) return e.message;
  final s = e.toString();
  final i = s.indexOf(kRefusalMark);
  if (i < 0) return null;
  var t = s.substring(i + kRefusalMark.length);
  // flutter_rust_bridge prints the core's text inside `AnyhowException(...)`.
  if (s.startsWith('AnyhowException(') && t.endsWith(')')) t = t.substring(0, t.length - 1);
  return t.trim();
}
