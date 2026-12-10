/// Where this wallet stands with pools, read from the chain and the mempool, never from its own
/// storage: in a pool; leaving one; a join or a move of this key waiting for the network; in no
/// pool; or could not read. Pool steps are offered only in "none" (Join) and "in a pool" with
/// nothing waiting (Move, Leave); taking a stake back and returning it stay available in every
/// state. A note is kept for each step this wallet sends, as a guard (a reading that does not show
/// it yet still waits) and for one sentence afterwards when the step ended without being mined.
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
  const PoolState(this.phase, {this.record, this.waiting, this.tip, this.notice = false, this.unsureUntil, this.wayOut = true});
  final PoolPhase phase;

  /// The step noted is past the last block it could be in, is not in a block, and the explorer does
  /// not show it: this wallet cannot tell whether the network still has it. Pool steps wait until
  /// this height at the latest (the kit's ceiling past the tip it was sent at). A move or a leave
  /// may then be done again: it spends the same membership, so at most one can be in a block.
  final int? unsureUntil;
  bool get unsure => unsureUntil != null;

  /// Whether the step noted names a coin whose spending is seen to end it (the coin its record
  /// spends, or for a join funded by its own payment, the coins that payment spends): only then is
  /// a way out offered for a join this wallet cannot tell the fate of.
  final bool wayOut;

  /// The membership in force (in a pool, or being left).
  final core.DelegationRecord? record;

  /// A record of this key waiting (the phase is waiting, or in a pool with another device's join waiting).
  final WaitingStep? waiting;
  final int? tip;

  /// A step this wallet sent ended without being mined: said once ([takeNotice]).
  final bool notice;

  bool get canJoin => phase == PoolPhase.none;
  bool get canMoveOrLeave =>
      record != null &&
      ((phase == PoolPhase.inPool && (waiting == null || (unsure && waiting!.moves && waiting!.unseen))) ||
          (phase == PoolPhase.leaving && unsure));

  /// A join this wallet cannot tell the fate of: it ends at once when the wallet's tSEQ is sent to
  /// itself, which spends the coin the join needs.
  bool get unsureJoin => unsure && wayOut && phase == PoolPhase.waiting && waiting != null && !waiting!.moves;
}

/// The notes: the steps (records, leaves) this wallet sent, and the notice that the network dropped
/// one. Each belongs to one staking key, kept beside it: another wallet's are ignored, and all are
/// cleared when the wallet is removed ([clearNotes]). A note the chain ended (its record in a block,
/// or its coin spent by another transaction in a block) is kept, marked with what ended it, until
/// the kit's ceiling, and is active again whenever a reading no longer finds that in a block.
const kPoolNotesKey = 'seq.staking.poolNotes';
const kPoolNoticeKey = 'seq.staking.poolNotice';

/// Where a single note was kept before notes were a list: read once into the list.
const kLastRecordKey = 'seq.staking.lastRecord';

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

/// The notes as stored, a note kept the earlier way included.
List<Map<String, dynamic>> _notesIn(NoteStore notes) {
  try {
    final raw = notes.get(kPoolNotesKey);
    if (raw != null) return [for (final n in jsonDecode(raw) as List) Map<String, dynamic>.from(n as Map)];
    final one = notes.get(kLastRecordKey);
    if (one != null) return [Map<String, dynamic>.from(jsonDecode(one) as Map)];
  } catch (_) {}
  return [];
}

Future<void> _writeNotes(NoteStore notes, List<Map<String, dynamic>> list) async {
  await notes.set(kPoolNotesKey, list.isEmpty ? null : jsonEncode(list));
  if (notes.get(kLastRecordKey) != null) await notes.set(kLastRecordKey, null);
}

bool _sent(Map<String, dynamic> n) => '${n['txid']}'.isNotEmpty && n['txid'] != null;

/// The newest note of [key] that the chain has not ended, by its place in [list].
int? _newestActive(List<Map<String, dynamic>> list, String key) {
  for (var i = list.length - 1; i >= 0; i--) {
    if (list[i]['key'] == key && list[i]['ended'] == null) return i;
  }
  return null;
}

/// Keep the note of a step of the staking key [key], written before it is sent: its transaction
/// (empty while not yet known), its expiry (null for a leave, or not yet known), its kind, the
/// coin it spends ([coin], `txid:vout`), the tip it was sent at ([at]), the earlier steps of
/// this wallet that spend the same coin ([prior], from [priorSteps]): whichever of them is in a
/// block ends the note, with no notice; and for a join funded by its own payment, that payment
/// ([pay]) and the coins it spends ([payIns]). It takes the place of the newest active note of [key]
/// when that one was not sent yet or spends the same coin (the step it does again); otherwise it
/// is kept beside the others.
Future<void> noteSent(NoteStore notes,
    {required String key,
    required String txid,
    int? expiry,
    required String kind,
    required String signer,
    String? coin,
    int? at,
    List<String> prior = const [],
    String? pay,
    List<String> payIns = const []}) async {
  final list = _notesIn(notes);
  final note = {
    'key': key,
    'txid': txid,
    'expiry': expiry,
    'kind': kind,
    'signer': signer,
    'coin': coin,
    'at': at,
    if (prior.isNotEmpty) 'prior': prior,
    'pay': ?pay,
    if (payIns.isNotEmpty) 'payIns': payIns,
  };
  final i = _newestActive(list, key);
  if (i != null && (!_sent(list[i]) || (coin != null && list[i]['coin'] == coin))) {
    list[i] = note;
  } else {
    list.add(note);
  }
  await _writeNotes(notes, list);
}

/// The note of a join built and signed, written whole before anything of it is sent ([built]): the
/// record's id, its expiry and the coin it spends, and for a join funded by its own payment, the
/// payment's id and the coins it spends. Whatever happens after, the chain's facts can end it.
Future<void> noteBuiltJoin(NoteStore notes,
        {required String key, required String signer, required int? at, required core.JoinBuilt built}) =>
    noteSent(notes,
        key: key,
        txid: built.record.txid,
        expiry: built.record.expiry,
        kind: 'join',
        signer: signer,
        coin: built.record.spends,
        at: at,
        pay: built.paymentTxid,
        payIns: built.paymentCoins);

/// The earlier steps of the staking key [key] that spend [coin], as the newest active note has
/// them: the step noted, and those it was itself done again for. Empty when it is another coin's.
List<String> priorSteps(NoteStore notes, {required String key, required String coin}) {
  final list = _notesIn(notes);
  final i = _newestActive(list, key);
  if (i == null || list[i]['coin'] != coin) return const [];
  final n = list[i];
  return [
    ...((n['prior'] as List?) ?? const []).map((e) => '$e'),
    if (_sent(n) && n['txid'] != 'null') '${n['txid']}',
  ];
}

/// The notes as stored now, wherever they are kept, for [restoreNote].
String? notesSnapshot(NoteStore notes) {
  final list = _notesIn(notes);
  return list.isEmpty ? null : jsonEncode(list);
}

/// The notes as they were before a step that the network refused ([notesSnapshot] then): the
/// earlier step they guarded still may be out, so its note stays.
Future<void> restoreNote(NoteStore notes, String? raw) async {
  await notes.set(kPoolNotesKey, raw);
  if (notes.get(kLastRecordKey) != null) await notes.set(kLastRecordKey, null);
}

/// A step's ending, said once: the network dropped it at its expiry ([dropped]), or another
/// transaction of this wallet spent the coin it needed ([spent]).
enum PoolNotice { dropped, spent }

/// The notice, said once: the first time after a step of the staking key [key] ended without being
/// mined, which ending; null when there is none to say. A notice that belongs to a note's ending
/// ([PoolNotice.spent]) is withdrawn when that ending is undone (see [readPoolState]).
Future<PoolNotice?> takeNotice(NoteStore notes, {required String key}) async {
  if (notes.get(kPoolNoticeKey) == key) {
    await notes.set(kPoolNoticeKey, null);
    return PoolNotice.dropped;
  }
  final list = _notesIn(notes);
  for (final n in list) {
    if (n['key'] == key && n['notice'] == 'spent' && n['told'] != true) {
      n['told'] = true;
      await _writeNotes(notes, list);
      return PoolNotice.spent;
    }
  }
  return null;
}

/// Whether a notice that a step's coin was spent ([PoolNotice.spent]) still stands for the staking
/// key [key], said or not: once its ending is undone it is withdrawn.
bool spentNoticeStands(NoteStore notes, {required String key}) =>
    _notesIn(notes).any((n) => n['key'] == key && n['notice'] == 'spent');

/// Whether a notice of the staking key [key] waits to be said.
bool _noticeWaits(NoteStore notes, String key) =>
    notes.get(kPoolNoticeKey) == key ||
    _notesIn(notes).any((n) => n['key'] == key && n['notice'] == 'spent' && n['told'] != true);

/// A step whose record is in no node (never sent, or refused): its note goes, as it never was.
Future<void> forgetUnsent(NoteStore notes, {required String key}) async {
  final list = _notesIn(notes);
  final i = _newestActive(list, key);
  if (i == null) return;
  list.removeAt(i);
  await _writeNotes(notes, list);
}

/// Whether a join's note is kept, by what became of its record ([record]): a record the network
/// refused, or one never handed to it, is in no node, so nothing is guarded and the note is
/// forgotten at once, whatever became of the payment (a payment that went out is an ordinary coin
/// of this wallet at its staking address, which the next join uses). A record taken, or one whose
/// answer was lost, may be mined: its note is kept, and ends only by the chain's facts.
bool joinNoteKept(core.StepOutcome record) =>
    record == core.StepOutcome.accepted || record == core.StepOutcome.unknown;

/// The wallet was removed: nothing of its pool steps stays.
Future<void> clearNotes(NoteStore notes) async {
  await notes.set(kPoolNotesKey, null);
  await notes.set(kLastRecordKey, null);
  await notes.set(kPoolNoticeKey, null);
}

/// [PoolState] from the core's reading ([read]: `core.stakingState`) and the notes of the staking
/// key [key], checked against the explorer ([status]: `core.txStatus`, (known, mined); [spender]:
/// `core.coinSpender`, who spends a coin; [spentInBlock]: `core.spenderInBlock`, whether that
/// spender, read and found to spend the coin, names a block; [firstInput]: `core.firstInput`, the
/// coin a transaction spends first). Any lookup that fails: unknown.
///
/// A note is written before a step is sent, so it covers a step that may be out. It keeps the
/// record waiting, so no fresh pool step is offered, until a reading shows how it ended: its record
/// in a block; or its coin spent by another transaction that is in a block (read on every reading,
/// the spender corroborated); or, where this network's nodes drop a record at its expiry
/// ([bindHeight] known and reached), the expiry reached; at the latest, the kit's ceiling past the
/// tip it was sent at. An ending by a block is kept and read again on every reading: a block can
/// be replaced (every block follows a Bitcoin block), and then the note is active again exactly as
/// it was. A leave the explorer holds reads as leaving. A record the network dropped at its expiry
/// is said once, by the reading that removes its note. Where several notes are active, the newest
/// one's state shows and each guards.
Future<PoolState> readPoolState({
  required String key,
  required Future<core.StakingStateRead> Function() read,
  required Future<(bool, bool)> Function(String txid) status,
  required Future<String?> Function(String txid, int vout) spender,
  required Future<bool> Function(String spender, String coinTxid, int vout) spentInBlock,
  Future<String?> Function(String txid)? firstInput,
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
  final raw = notes.get(kPoolNotesKey) ?? notes.get(kLastRecordKey);
  final list = _notesIn(notes);
  if (raw != null && list.isEmpty) await _writeNotes(notes, list);
  final drop = <int>{};
  var changed = false;
  var dropped = false;
  // The newest active note's waiting step, and every active note's transaction: where the reading
  // shows an older step of this wallet waiting, the newer one's state is shown.
  WaitingStep? newest;
  final active = <String>{};
  for (var i = list.length - 1; i >= 0; i--) {
    final note = list[i];
    if (note['key'] != key) continue;
    final txid = '${note['txid']}';
    final sent = txid.isNotEmpty && txid != 'null';
    final kind = '${note['kind']}';
    final expiry = (note['expiry'] as num?)?.toInt();
    final at = (note['at'] as num?)?.toInt() ?? (expiry == null ? null : expiry - 144);
    // Past the kit's ceiling for an expiry, counted from the tip it was sent at, or claiming an
    // expiry beyond that ceiling: it guards nothing, and an ending kept that long goes too.
    final pastCeiling =
        at == null || r.tip > at + kMaxExpiryBlocks || (expiry != null && expiry > at + kMaxExpiryBlocks);
    if (pastCeiling) {
      drop.add(i);
      continue;
    }
    // A note written before its coin was named: the coin its own transaction spends first.
    if (note['coin'] is! String && sent && firstInput != null) {
      try {
        final c = await firstInput(txid);
        if (c != null) {
          note['coin'] = c;
          changed = true;
        }
      } catch (_) {/* the coin stays unknown this reading */}
    }
    final coin = note['coin'] is String ? (note['coin'] as String).split(':') : null;
    final hasCoin = coin != null && coin.length == 2;
    // An ending by a block, read again: still in a block, it stands; otherwise the note is active
    // again exactly as it was.
    final ended = note['ended'];
    if (ended is Map) {
      final by = '${ended['by']}';
      // The coin its spender spent: the note's own, or one its payment spends.
      final spent = ended['coin'] is String ? (ended['coin'] as String).split(':') : coin;
      final bool stands;
      try {
        stands = by == txid
            ? (await status(txid)).$2
            : spent != null && spent.length == 2 && await spentInBlock(by, spent[0], int.tryParse(spent[1]) ?? 0);
      } catch (_) {
        return const PoolState(PoolPhase.unknown);
      }
      if (stands) continue;
      // Undone: the note is active again, and the notice its ending gave is withdrawn.
      note
        ..remove('ended')
        ..remove('notice')
        ..remove('told');
      changed = true;
    }
    var st = (false, false);
    if (sent) {
      try {
        st = await status(txid);
      } catch (_) {
        return const PoolState(PoolPhase.unknown);
      }
    }
    final (known, mined) = st;
    // A join funded by its own payment: the payment and the coins it spends. While the explorer
    // does not hold the payment, the record's coin (the payment's output) does not exist to read.
    final pay = note['pay'] is String && (note['pay'] as String).isNotEmpty ? note['pay'] as String : null;
    final payIns = ((note['payIns'] as List?) ?? const []).map((e) => '$e').toList();
    var payKnown = true;
    var payMined = false;
    if (pay != null && !mined) {
      try {
        (payKnown, payMined) = await status(pay);
      } catch (_) {
        return const PoolState(PoolPhase.unknown);
      }
    }
    final binds = bindHeight != null && r.tip + 1 >= bindHeight && expiry != null;
    final prior = ((note['prior'] as List?) ?? const []).map((e) => '$e').toSet();
    // The coin it spends, read on every reading: once another transaction that spends it is in a
    // block (read, and found to spend it), this step can no longer go through. An explorer that
    // does not show the step, or shows the coin unspent, may lag, so only that ends it before
    // records expire.
    String? by;
    String? endedCoin;
    var otherMined = false;
    if (!mined && hasCoin && payKnown) {
      try {
        by = await spender(coin[0], int.tryParse(coin[1]) ?? 0);
        if (by != null && by != txid) otherMined = await spentInBlock(by, coin[0], int.tryParse(coin[1]) ?? 0);
      } catch (_) {
        return const PoolState(PoolPhase.unknown);
      }
    }
    // A join's record can never be mined once a coin its payment spends is spent by another
    // transaction in a block while the payment itself is in no block: the payment, and so the
    // record, cannot exist. Read on every reading, the spender corroborated.
    if (!mined && !otherMined && !payMined && payIns.isNotEmpty) {
      try {
        for (final c in payIns) {
          final parts = c.split(':');
          if (parts.length != 2) continue;
          final b = await spender(parts[0], int.tryParse(parts[1]) ?? 0);
          if (b != null && b != pay && await spentInBlock(b, parts[0], int.tryParse(parts[1]) ?? 0)) {
            otherMined = true;
            by = b;
            endedCoin = c;
            break;
          }
        }
      } catch (_) {
        return const PoolState(PoolPhase.unknown);
      }
    }
    // The last block it could be in: its expiry, or for a leave (which has none) a day past the tip
    // it was sent at.
    final last = expiry ?? at + 144;
    bool? waits;
    int? unsureUntil;
    if (mined) {
      // Mined. (A notice an earlier ending gave was withdrawn when that ending was undone.)
      note['ended'] = {'by': txid};
      changed = true;
    } else if (otherMined) {
      // Another transaction of this wallet spent its coin: an earlier step done again went through
      // (nothing to say), or anything else (said once: this wallet spent the coin it needed).
      note['ended'] = {'by': by, 'coin': ?endedCoin};
      if (!prior.contains(by) && kind != 'leave') {
        note
          ..['notice'] = 'spent'
          ..['told'] = false;
      }
      changed = true;
    } else if (binds) {
      if (r.tip < expiry) {
        waits = true;
      } else {
        drop.add(i);
        if (!known && kind != 'leave') dropped = true;
      }
    } else {
      waits = true;
      if (!known && r.tip >= last) unsureUntil = at + kMaxExpiryBlocks;
    }
    if (waits == true) {
      active.add(txid);
      if (kind != 'leave' && newest == null && active.length == 1) {
        newest = WaitingStep(txid: txid, signer: '${note['signer']}', expiry: expiry, moves: kind == 'move', unseen: !known);
      }
      if (kind == 'leave') {
        // Leaving only while a membership is in force, or the leave itself is in the mempool
        // (where it hides the membership from the lookups); a leave with neither says nothing.
        if ((state.phase == PoolPhase.none && known) || state.phase == PoolPhase.inPool) {
          state = PoolState(PoolPhase.leaving, record: state.record, tip: r.tip, unsureUntil: unsureUntil, wayOut: hasCoin);
        }
      } else {
        final w = WaitingStep(txid: txid, signer: '${note['signer']}', expiry: expiry, moves: kind == 'move', unseen: !known);
        if (state.phase == PoolPhase.none) {
          state = PoolState(PoolPhase.waiting,
              waiting: w, tip: r.tip, unsureUntil: unsureUntil, wayOut: hasCoin || payIns.isNotEmpty);
        }
        if (state.phase == PoolPhase.inPool && state.waiting == null) {
          state = PoolState(PoolPhase.inPool,
              record: state.record, waiting: w, tip: r.tip, unsureUntil: unsureUntil, wayOut: hasCoin);
        }
      }
    }
  }
  final shown = state.waiting;
  final n = newest;
  if (state.phase == PoolPhase.waiting && n != null && shown != null && shown.txid != n.txid && active.contains(shown.txid)) {
    state = PoolState(PoolPhase.waiting,
        waiting: WaitingStep(
            txid: n.txid, signer: n.signer, expiry: n.expiry, moves: n.moves, unseen: n.unseen, vout: shown.vout, value: shown.value),
        tip: state.tip,
        unsureUntil: state.unsureUntil,
        wayOut: state.wayOut);
  }
  // Written only by the reading that still finds the notes as it read them: one notice, never two.
  if ((changed || drop.isNotEmpty) && (notes.get(kPoolNotesKey) ?? notes.get(kLastRecordKey)) == raw) {
    await _writeNotes(notes, [for (var i = 0; i < list.length; i++) if (!drop.contains(i)) list[i]]);
    if (dropped) await notes.set(kPoolNoticeKey, key);
  }
  final notice = _noticeWaits(notes, key);
  return PoolState(state.phase,
      record: state.record,
      waiting: state.waiting,
      tip: state.tip,
      notice: notice,
      unsureUntil: state.unsureUntil,
      wayOut: state.wayOut);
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
