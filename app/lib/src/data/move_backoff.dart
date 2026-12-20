/// Retry state for automatic Ark moves only; reads and sync remain independent.
class MoveBackoff {
  Duration delay = Duration.zero;
  DateTime? _failedAt;

  bool ready(DateTime now) {
    final at = _failedAt;
    // A clock corrected backwards must not suspend moves indefinitely.
    return at == null || now.isBefore(at) || now.difference(at) >= delay;
  }

  void failed(DateTime now) {
    final minutes = delay.inMinutes == 0 ? 2 : delay.inMinutes * 2;
    delay = Duration(minutes: minutes > 60 ? 60 : minutes);
    _failedAt = now;
  }

  void reset() {
    delay = Duration.zero;
    _failedAt = null;
  }
}
