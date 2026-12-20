// ---------------------------------------------------------------------------
// swap_lock_finality.dart — a buyer refuses the other side's swap lock unless it is FINAL (ambra#291,
// the same finding as seqdex#155; the web wallet's checkLockTxFinality in swap-lock-finality.js).
//
// A Sequentia block rests on a Bitcoin anchor. When Bitcoin reorganises that anchor block, the Sequentia
// block goes with it and its transactions return to the mempool. A lock that signals replacement (BIP125:
// any input with nSequence < 0xfffffffe) can then be replaced by its sender in every honest mempool, which
// drops the buyer's claim after the buyer has revealed the secret (or paid), and the sender keeps both
// coins. No colluding block producer is needed. A lock with a non-zero nLockTime can likewise be held out
// of the mempool after the reorganisation. So before this wallet reveals a swap secret or pays against the
// other side's lock, it reads that lock from its OWN explorer (`/tx/<txid>`) and refuses it unless:
//   - its `locktime` is 0, and
//   - it has at least one input, and every input's `sequence` is at least 0xfffffffe.
// Anything missing or unreadable fails CLOSED: never reveal or pay on a lock that could not be read whole.
// A txid commits to every nSequence and the nLockTime, so a verdict on a txid never changes.
//
// The wallet's own locks are sent final the same way (ambra_core build_swap_lock_tx).
// ---------------------------------------------------------------------------

/// The least nSequence that signals neither BIP125 replacement nor a relative lock.
const int kNonReplaceableSequence = 0xfffffffe;

const int _kMaxU32 = 0xffffffff;

/// What a buyer makes of the other side's lock: final ([ok]), refused for good ([unsafe]: it signals
/// replacement or carries a locktime), or [unreadable] (refused too, but a later read may settle it).
class LockFinality {
  const LockFinality.ok()
      : ok = true,
        unsafe = false,
        reason = '';
  const LockFinality.unsafe(this.reason)
      : ok = false,
        unsafe = true;
  const LockFinality.unreadable(this.reason)
      : ok = false,
        unsafe = false;

  final bool ok;
  final bool unsafe;

  /// Why the lock is refused, as a clause ("its input 0 signals replacement (sequence 4294967293)");
  /// empty when [ok].
  final String reason;

  bool get unreadable => !ok && !unsafe;

  @override
  String toString() => ok ? 'final' : (unsafe ? 'not final: $reason' : 'unreadable: $reason');
}

/// A 32-bit field of an explorer's transaction JSON: an integer in range, or a string of decimal
/// digits holding one. Null for anything else (missing, negative, too large, fractional, text).
int? _u32(Object? v) {
  int? n;
  if (v is int) {
    n = v;
  } else if (v is String && RegExp(r'^[0-9]{1,10}$').hasMatch(v)) {
    n = int.tryParse(v);
  }
  return (n != null && n >= 0 && n <= _kMaxU32) ? n : null;
}

/// Judge the other side's lock from the explorer's `/tx/<txid>` JSON ([tx]). When [txid] is given the
/// JSON must name that same transaction, so the verdict is about the lock being bound and nothing else.
LockFinality checkLockFinality(Object? tx, {String? txid}) {
  if (tx is! Map) return const LockFinality.unreadable('it could not be read');
  if (txid != null) {
    final got = '${tx['txid'] ?? ''}'.toLowerCase();
    if (got.isEmpty || got != txid.toLowerCase()) {
      return const LockFinality.unreadable('the explorer did not return the transaction asked for');
    }
  }
  final locktime = _u32(tx['locktime']);
  if (locktime == null) return const LockFinality.unreadable('its locktime could not be read');
  if (locktime != 0) return LockFinality.unsafe('it carries a locktime ($locktime)');
  final vin = tx['vin'];
  if (vin is! List || vin.isEmpty) return const LockFinality.unreadable('its inputs could not be read');
  for (var i = 0; i < vin.length; i++) {
    final input = vin[i];
    final sequence = input is Map ? _u32(input['sequence']) : null;
    if (sequence == null) return LockFinality.unreadable('the sequence of its input $i could not be read');
    if (sequence < kNonReplaceableSequence) {
      return LockFinality.unsafe('its input $i signals replacement (sequence $sequence)');
    }
  }
  return const LockFinality.ok();
}

/// The other side's lock refused for good: it signals replacement or carries a locktime. Nothing is
/// revealed or paid against it. The words read as a plain sentence, so the app's error text shows them
/// as they are; each swap adds what it means for the person's own coins.
class SwapLockRefused implements Exception {
  SwapLockRefused(this.reason, {this.outcome = ''});

  /// The clause of [LockFinality.reason].
  final String reason;

  /// What the refusal means for the person's own coins in this swap ("Your secret was not revealed,
  /// …"), or empty.
  final String outcome;

  String get message => 'The other side\'s lock is not final: $reason. It could be replaced or held back '
      'after a Bitcoin reorganisation, so this wallet refused it.${outcome.isEmpty ? '' : ' $outcome'}';

  @override
  String toString() => message;
}

/// A lock that could not be read whole, refused (fail closed); a later read may settle it.
class SwapLockUnreadable implements Exception {
  SwapLockUnreadable(this.reason);
  final String reason;

  String get message => 'Could not confirm the other side\'s lock is final: $reason.';

  @override
  String toString() => message;
}

/// [checkLockFinality], thrown: [SwapLockRefused] when the lock is not final, [SwapLockUnreadable] when
/// it could not be read whole. Returns only for a final lock.
void requireFinalLock(Object? tx, {required String txid}) {
  final v = checkLockFinality(tx, txid: txid);
  if (v.ok) return;
  if (v.unsafe) throw SwapLockRefused(v.reason);
  throw SwapLockUnreadable(v.reason);
}
