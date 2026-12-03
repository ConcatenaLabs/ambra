/// Where this wallet stands with pools, read from the chain and the mempool, never from its own
/// storage: in a pool; leaving one; a join or a move of this key waiting for the network; in no
/// pool; or could not read. Pool steps are offered only in "none" (Join) and "in a pool" with
/// nothing waiting (Move, Leave); taking a stake back and returning it stay available in every
/// state. One note is kept: the last record this wallet sent, as a guard (a reading that does not
/// show it yet still waits) and for one sentence afterwards when the network dropped it.
library;

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../rust/api.dart' as core;

/// The height from which this network's nodes drop a record whose statement expired. Unknown
/// (null) for the testnet until the release sets it: then no time is ever promised for a waiting
/// record. A chain with the rule from its first block would carry 1.
const int? kStatementsBindHeight = null;

enum PoolPhase { inPool, leaving, waiting, none, unknown }

/// A record of this key waiting for the network: its pool, its expiry (from its own statement),
/// whether it moves (else joins), and whether the explorer shows it yet (false: only the note).
class WaitingStep {
  const WaitingStep(
      {required this.signer, this.expiry, required this.moves, this.unseen = false, this.txid = '', this.vout = 0, this.value});
  final String txid;
  final int vout;

  /// What the record holds, as the explorer shows it (null when only the note knows it).
  final BigInt? value;
  final String signer;
  final int? expiry;
  final bool moves;
  final bool unseen;
}

class PoolState {
  const PoolState(this.phase, {this.record, this.waiting, this.tip, this.notice = false, this.unsureUntil});
  final PoolPhase phase;

  /// The step noted is past the last block it could be in, is not in a block, and the explorer does
  /// not show it: this wallet cannot tell whether the network still has it. Pool steps wait until
  /// this height at the latest (the kit's ceiling past the tip it was sent at). A move or a leave
  /// may then be done again: it spends the same membership, so at most one can be in a block.
  final int? unsureUntil;
  bool get unsure => unsureUntil != null;

  /// The membership in force (in a pool, or being left).
  final core.DelegationRecord? record;

  /// A record of this key waiting (the phase is waiting, or in a pool with another device's join waiting).
  final WaitingStep? waiting;
  final int? tip;

  /// The network dropped a step this wallet sent: said once ([takeNotice]).
  final bool notice;

  bool get canJoin => phase == PoolPhase.none;
  bool get canMoveOrLeave =>
      record != null &&
      ((phase == PoolPhase.inPool && (waiting == null || (unsure && waiting!.moves && waiting!.unseen))) ||
          (phase == PoolPhase.leaving && unsure));

  /// A join this wallet cannot tell the fate of: it ends at once when the wallet's tSEQ is sent to
  /// itself, which spends the coin the join needs.
  bool get unsureJoin => unsure && phase == PoolPhase.waiting && waiting != null && !waiting!.moves;
}

/// The note: the last record (or leave) this wallet sent, and the notice that the network dropped
/// one. Both belong to one staking key, kept beside them: another wallet's are ignored, and both are
/// cleared when the wallet is removed ([clearNotes]).
const kLastRecordKey = 'seq.staking.lastRecord';
const kPoolNoticeKey = 'seq.staking.poolNotice';

/// The furthest past the tip a record's expiry can be (the kit's ceiling,
/// `RECORD_STATEMENT_MAX_EXPIRY_BLOCKS`): a note claiming more is taken as passed.
const kMaxExpiryBlocks = 10080;

/// Where the note lives: SharedPreferences in the app, a map in the tests.
abstract class NoteStore {
  String? get(String key);
  Future<void> set(String key, String? value);
}

class PrefsNoteStore implements NoteStore {
  PrefsNoteStore(this._p);
  final SharedPreferences _p;
  static Future<PrefsNoteStore> open() async => PrefsNoteStore(await SharedPreferences.getInstance());
  @override
  String? get(String key) => _p.getString(key);
  @override
  Future<void> set(String key, String? value) => value == null ? _p.remove(key) : _p.setString(key, value);
}

class MapNoteStore implements NoteStore {
  final Map<String, String> v = {};
  @override
  String? get(String key) => v[key];
  @override
  Future<void> set(String key, String? value) async => value == null ? v.remove(key) : v[key] = value;
}

/// Keep the note of a step of the staking key [key], written before it is sent: its transaction
/// (empty while not yet known), its expiry (null for a leave, or not yet known), its kind, the
/// coin it spends ([coin], `txid:vout`), the tip it was sent at ([at]), and the earlier steps of
/// this wallet that spend the same coin ([prior], from [priorSteps]): whichever of them is in a
/// block ends the note, with no notice.
Future<void> noteSent(NoteStore notes,
        {required String key,
        required String txid,
        int? expiry,
        required String kind,
        required String signer,
        String? coin,
        int? at,
        List<String> prior = const []}) =>
    notes.set(
        kLastRecordKey,
        jsonEncode({
          'key': key,
          'txid': txid,
          'expiry': expiry,
          'kind': kind,
          'signer': signer,
          'coin': coin,
          'at': at,
          if (prior.isNotEmpty) 'prior': prior,
        }));

/// The earlier steps of the staking key [key] that spend [coin], as the note has them: the step
/// noted, and those it was itself done again for. Empty when the note is another coin's.
List<String> priorSteps(NoteStore notes, {required String key, required String coin}) {
  try {
    final raw = notes.get(kLastRecordKey);
    if (raw == null) return const [];
    final n = jsonDecode(raw) as Map<String, dynamic>;
    if (n['key'] != key || n['coin'] != coin) return const [];
    final txid = '${n['txid']}';
    return [
      ...((n['prior'] as List?) ?? const []).map((e) => '$e'),
      if (txid.isNotEmpty && txid != 'null') txid,
    ];
  } catch (_) {
    return const [];
  }
}

/// The note as it was before a step that the network refused: the earlier step it guarded still
/// may be out, so its note stays.
Future<void> restoreNote(NoteStore notes, String? raw) => notes.set(kLastRecordKey, raw);

/// The notice, said once: true the first time after the network dropped a step the staking key
/// [key] sent.
Future<bool> takeNotice(NoteStore notes, {required String key}) async {
  final n = notes.get(kPoolNoticeKey) == key;
  if (n) await notes.set(kPoolNoticeKey, null);
  return n;
}

/// A step that was not sent, or that the network refused: its note goes, as it never was.
Future<void> forgetUnsent(NoteStore notes, {required String key}) async {
  final raw = notes.get(kLastRecordKey);
  if (raw == null) return;
  try {
    final note = jsonDecode(raw) as Map<String, dynamic>;
    if (note['key'] == key) await notes.set(kLastRecordKey, null);
  } catch (_) {
    await notes.set(kLastRecordKey, null);
  }
}

/// The wallet was removed: nothing of its pool steps stays.
Future<void> clearNotes(NoteStore notes) async {
  await notes.set(kLastRecordKey, null);
  await notes.set(kPoolNoticeKey, null);
}

/// [PoolState] from the core's reading ([read]: `core.stakingState`) and the note of the staking
/// key [key], checked against the explorer ([status]: `core.txStatus`, (known, mined); [spender]:
/// `core.coinSpender`, who spends a coin). Any lookup that fails: unknown.
///
/// The note is written before a step is sent, so it covers a step that may be out. It keeps the
/// record waiting, so no fresh pool step is offered, until a reading shows how it ended: mined;
/// or, where this network's nodes drop a record at its expiry ([bindHeight] known and reached),
/// the expiry reached; or, before that, the coin it spends spent by another transaction that is in
/// a block. A note without its transaction or its coin, or one whose end is never read, ends at
/// the kit's ceiling past the tip it was sent at. A leave the explorer holds reads as leaving.
/// When a record ends without being mined, the notice is written once, by the reading that
/// removes the note.
Future<PoolState> readPoolState({
  required String key,
  required Future<core.StakingStateRead> Function() read,
  required Future<(bool, bool)> Function(String txid) status,
  required Future<String?> Function(String txid, int vout) spender,
  required NoteStore notes,
  int? bindHeight = kStatementsBindHeight,
}) async {
  final core.StakingStateRead r;
  try {
    r = await read();
  } catch (_) {
    return const PoolState(PoolPhase.unknown);
  }
  WaitingStep? waitingOf(core.WaitingRecordInfo? w) =>
      w == null
          ? null
          : WaitingStep(txid: w.txid, signer: w.signer, expiry: w.expiry, moves: w.moves, vout: w.vout, value: w.value);
  var state = r.live != null
      ? PoolState(PoolPhase.inPool, record: r.live, waiting: waitingOf(r.waiting), tip: r.tip)
      : r.waiting != null
          ? PoolState(PoolPhase.waiting, waiting: waitingOf(r.waiting), tip: r.tip)
          : PoolState(PoolPhase.none, tip: r.tip);
  final raw = notes.get(kLastRecordKey);
  Map<String, dynamic>? note;
  try {
    note = raw == null ? null : jsonDecode(raw) as Map<String, dynamic>;
  } catch (_) {
    note = null;
  }
  if (raw != null && note == null) await notes.set(kLastRecordKey, null);
  if (note != null && note['key'] == key) {
    final txid = '${note['txid']}';
    final kind = '${note['kind']}';
    final expiry = (note['expiry'] as num?)?.toInt();
    final at = (note['at'] as num?)?.toInt() ?? (expiry == null ? null : expiry - 144);
    final coin = note['coin'] is String ? (note['coin'] as String).split(':') : null;
    // Removed only by the reading that still finds this same note: one notice, never two.
    Future<bool> remove() async {
      if (notes.get(kLastRecordKey) != raw) return false;
      await notes.set(kLastRecordKey, null);
      return true;
    }

    Future<void> dropped() async {
      if (await remove() && kind != 'leave') await notes.set(kPoolNoticeKey, key);
    }

    var st = (false, false);
    if (txid.isNotEmpty && txid != 'null') {
      try {
        st = await status(txid);
      } catch (_) {
        return const PoolState(PoolPhase.unknown);
      }
    }
    final (known, mined) = st;
    // Past the kit's ceiling for an expiry, counted from the tip it was sent at, or claiming an
    // expiry beyond that ceiling: it guards nothing.
    final pastCeiling =
        at == null || r.tip > at + kMaxExpiryBlocks || (expiry != null && expiry > at + kMaxExpiryBlocks);
    final binds = bindHeight != null && r.tip + 1 >= bindHeight && expiry != null;
    final prior = ((note['prior'] as List?) ?? const []).map((e) => '$e').toSet();
    // The coin it spends, read on every reading: once another transaction that spends it is in a
    // block, this step can no longer go through. An explorer that does not show the step, or shows
    // the coin unspent, may lag, so only that ends it before records expire.
    String? by;
    var otherMined = false;
    if (!mined && !pastCeiling && coin != null && coin.length == 2) {
      try {
        by = await spender(coin[0], int.tryParse(coin[1]) ?? 0);
        if (by != null && by != txid) otherMined = (await status(by)).$2;
      } catch (_) {
        return const PoolState(PoolPhase.unknown);
      }
    }
    // The last block it could be in: its expiry, or for a leave (which has none) a day past the tip
    // it was sent at.
    final last = expiry ?? (at == null ? null : at + 144);
    // The note's record: still possible ("waits"), or ended ("gone"), or not yet read.
    bool? waits;
    int? unsureUntil;
    if (mined) {
      await remove();
    } else if (pastCeiling) {
      await remove();
    } else if (otherMined) {
      // An earlier step of this wallet on the same coin went through: nothing was dropped.
      if (prior.contains(by)) {
        await remove();
      } else {
        await dropped();
      }
    } else if (binds) {
      if (r.tip < expiry) {
        waits = true;
      } else if (known) {
        await remove();
      } else {
        await dropped();
      }
    } else {
      waits = true;
      if (!known && last != null && r.tip >= last) unsureUntil = at + kMaxExpiryBlocks;
    }
    if (waits == true) {
      if (kind == 'leave') {
        if (state.phase == PoolPhase.none || state.phase == PoolPhase.inPool) {
          state = PoolState(PoolPhase.leaving, record: state.record, tip: r.tip, unsureUntil: unsureUntil);
        }
      } else {
        final w = WaitingStep(txid: txid, signer: '${note['signer']}', expiry: expiry, moves: kind == 'move', unseen: !known);
        if (state.phase == PoolPhase.none) {
          state = PoolState(PoolPhase.waiting, waiting: w, tip: r.tip, unsureUntil: unsureUntil);
        }
        if (state.phase == PoolPhase.inPool && state.waiting == null) {
          state = PoolState(PoolPhase.inPool, record: state.record, waiting: w, tip: r.tip, unsureUntil: unsureUntil);
        }
      }
    }
  }
  final notice = notes.get(kPoolNoticeKey) == key;
  return PoolState(state.phase,
      record: state.record, waiting: state.waiting, tip: state.tip, notice: notice, unsureUntil: state.unsureUntil);
}

/// The record whose Sequence token counts at the staking key in the balance: the one in force, or
/// else a join waiting for the network (its coin is spent in the mempool, so the record holds that
/// value until the network takes or drops it). A move waiting counts once, as the record in force;
/// a leave waiting not at all, as the coin it returns is counted in the balance.
core.DelegationRecord? countedRecord(PoolState s) {
  if (s.phase == PoolPhase.leaving) return null;
  if (s.record != null) return s.record;
  final w = s.waiting;
  if (s.phase != PoolPhase.waiting || w == null || w.value == null) return null;
  return core.DelegationRecord(txid: w.txid, vout: w.vout, value: w.value!, signer: w.signer, confirmed: false);
}

/// Blocks until the network drops a waiting record, or null when that is not known to be true:
/// only where this network's nodes drop records at their expiry ([bindHeight] known and reached),
/// and from the expiry signed into the record itself, never an assumed window.
int? blocksUntilDropped({required int? bindHeight, required int? expiry, required int? tip}) {
  if (bindHeight == null || expiry == null || tip == null) return null;
  if (tip + 1 < bindHeight) return null;
  // The network drops it as it connects the block of its expiry: in the mempool at the tip before,
  // gone at that tip.
  final left = expiry - tip;
  return left < 0 ? 0 : left;
}

/// A pool's share of all stake once this key's stake ([stake]) is with it, as the node counts
/// weight: a signer counts only at the minimum stake or more, and delegation moves a key's weight
/// to its pool. With `min` the minimum, `total0` all stake now and [x] = 1 if x holds:
///   a join of m to pool P (weight p): total0 − [m≥min]m − [p≥min]p + [p+m≥min](p+m)
///   a move of m from pool F (weight f, [fromWeight]) to P:
///     total0 − [f≥min]f + [f−m≥min](f−m) − [p≥min]p + [p+m≥min](p+m)
/// In the pool already ([inPoolAlready]): as it is.
class PoolShare {
  const PoolShare({required this.after, required this.all, required this.min});
  final BigInt after;
  final BigInt all;
  final BigInt min;
  bool get overThird => all <= BigInt.zero || after * BigInt.from(3) >= all;
  bool get eligible => after >= min;
  String get pct {
    if (all <= BigInt.zero) return '100.0%';
    final bp = (after * BigInt.from(10000) ~/ all).toInt();
    return '${(bp / 100).toStringAsFixed(1)}%';
  }
}

PoolShare shareWith({
  required BigInt poolWeight,
  required BigInt total0,
  required BigInt minStake,
  required BigInt stake,
  BigInt? fromWeight,
  bool inPoolAlready = false,
}) {
  final min = minStake > BigInt.one ? minStake : BigInt.one;
  BigInt counted(BigInt x) => x >= min ? x : BigInt.zero;
  final p = poolWeight, m = stake;
  if (inPoolAlready) return PoolShare(after: p, all: total0, min: min);
  final after = p + m;
  if (fromWeight != null) {
    final f = fromWeight;
    final rest = f - m > BigInt.zero ? f - m : BigInt.zero;
    return PoolShare(after: after, all: total0 - counted(f) + counted(rest) - counted(p) + counted(after), min: min);
  }
  return PoolShare(after: after, all: total0 - counted(m) - counted(p) + counted(after), min: min);
}
