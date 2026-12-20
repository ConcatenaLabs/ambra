/// Where this wallet stands with pools, read from the chain and the mempool, and the notes of the
/// steps it sent. The rule is one text for the three Sequentia wallets (the staking rule "join again
/// from the same coins"): a note is written whole before anything is sent and kept until a block
/// ends it (R1, R2); notes that share a coin are one family, and a join made while its family is
/// live is built from the family's coins so that at most one of its records can ever be in a block
/// (R3); the screen shows the first row of R4 that fits what the wallet can read.
library;

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../rust/api.dart' as core;
import 'pool_refusal.dart';
import 'stake_words.dart';

/// [readPoolState]'s binding height when none is given: the one the core reads with the state
/// (`statementsFrom`, the chain's own; 0 there: not on this chain).
const int kBindFromReading = -1;

/// Where this device keeps the record it last read in force, per staking key: a hint the next
/// reading checks first, never an answer by itself.
const kInForceKey = 'seq.staking.inForce';

/// The record this device last read in force for [key] (`txid:vout`), if any.
String? knownRecordOf(NoteStore notes, String key) {
  try {
    final m = jsonDecode(notes.get(kInForceKey) ?? '{}');
    return m is Map && m[key] is String ? m[key] as String : null;
  } catch (_) {
    return null;
  }
}

/// Where the wallet stands, coarsely, for the parts of the app that need no more: the idle
/// question, and the balance's count of a record.
enum PoolPhase { inPool, leaving, waiting, none, unknown }

/// The rows of R4, in the order they are tried: the first that fits is shown.
enum PoolRow {
  /// 1. The reading failed.
  couldNotRead,

  /// 2. A move or a leave of this wallet is in the mempool.
  stepWaiting,

  /// 3. A move or a leave was noted, its note is live, and it can be read nowhere.
  stepUnseen,

  /// 4. A record of this wallet is in a block.
  inPool,

  /// 5. A join's record is in the mempool.
  joining,

  /// 6. A live family whose record can be read nowhere, where the statements rule binds and its
  /// last block has passed.
  notInTime,

  /// 7. A live family whose payment is in a block, its record nowhere.
  paymentInBlock,

  /// 8. A live family whose payment is in the mempool, its record nowhere.
  paymentWaiting,

  /// 9. A live family, nothing of it in the mempool or in a block.
  joinUnseen,

  /// 10. No live family, not in a pool.
  notInPool,
}

/// A record of this key waiting in the mempool, as the explorer shows it: its pool, its expiry,
/// whether it moves (else joins), and what it holds.
class WaitingStep {
  const WaitingStep({required this.signer, this.expiry, required this.moves, this.txid = '', this.vout = 0, this.value});
  final String txid;
  final int vout;
  final BigInt? value;
  final String signer;
  final int? expiry;
  final bool moves;
}

class PoolState {
  const PoolState(this.row,
      {this.record,
      this.waiting,
      this.tip,
      this.notice = false,
      this.pool,
      this.stepKind,
      this.family = const [],
      this.keptStep,
      this.incomplete = false,
      this.joinsCanGoThrough = const [],
      this.joins = const [],
      this.tooLong = false});

  /// The row of R4 shown.
  final PoolRow row;

  /// The membership in force (rows 3 and 4), or being left.
  final core.DelegationRecord? record;

  /// A record of this key in the mempool, as the explorer shows it.
  final WaitingStep? waiting;
  final int? tip;

  /// A family ended because its coins went to another transaction of this wallet: said once.
  final bool notice;

  /// The pool the row names.
  final String? pool;

  /// Rows 2 and 3: "move" or "leave".
  final String? stepKind;

  /// Rows 6 to 9: the live family's joins, as a join made again needs them (the newest last).
  final List<core.FamilyJoin> family;

  /// A move or a leave noted, live, read nowhere, that does not spend the record in force ("move" or
  /// "leave"): kept (only a block ends a note) and said in one line under the row, never as the row.
  final String? keptStep;

  /// Row 1 because a note this phone kept is not whole (it names no coin, and its transaction is
  /// known nowhere): said in its own words, with the way out.
  final bool incomplete;

  /// Every join of this key waiting in the mempool beside the record in force that could still be
  /// mined (not where the statements rule binds and its last block has passed, nor one without a
  /// statement there): once the record in force is left, each can go through. Said in the Leave
  /// confirmation only.
  final List<WaitingStep> joinsCanGoThrough;
  bool get joinCanGoThrough => joinsCanGoThrough.isNotEmpty;

  /// Every join of this key waiting in the mempool, as the reading found them.
  final List<WaitingStep> joins;

  /// Row 1 because the reading stopped at its cap: said in its own words.
  final bool tooLong;

  PoolPhase get phase => switch (row) {
        PoolRow.couldNotRead => PoolPhase.unknown,
        PoolRow.stepWaiting => stepKind == 'leave' ? PoolPhase.leaving : PoolPhase.inPool,
        PoolRow.stepUnseen || PoolRow.inPool => PoolPhase.inPool,
        PoolRow.notInPool => PoolPhase.none,
        _ => PoolPhase.waiting,
      };

  /// Row 10: Join.
  bool get canJoin => row == PoolRow.notInPool;

  /// Rows 6 to 9: Join again, or another pool, from the family's coins.
  bool get canJoinAgain =>
      row == PoolRow.notInTime || row == PoolRow.paymentInBlock || row == PoolRow.paymentWaiting || row == PoolRow.joinUnseen;

  /// Rows 3 and 4: Move and Leave (row 3: again).
  bool get canMoveOrLeave => (row == PoolRow.inPool || row == PoolRow.stepUnseen) && record != null;
}

/// The notes: the steps (joins, moves, leaves) this wallet sent, and those of this key it found in
/// the mempool (R7). Each belongs to one staking key: another wallet's are ignored, and a removed
/// wallet's notes are cleared ([clearNotesForKey], or [clearNotes] on a single-wallet store). A note
/// is kept until a block ends it.
const kPoolNotesKey = 'seq.staking.poolNotes';
const kPoolNoticeKey = 'seq.staking.poolNotice';

/// Where a single note was kept before notes were a list: read once into the list.
const kLastRecordKey = 'seq.staking.lastRecord';

/// How long an ended family is kept after the block that ended its last note, in blocks.
const kEndedKeptBlocks = 10080;

/// Where the notes live: SharedPreferences in the app, a map in the tests. A write that fails
/// throws, so a step whose note was not written is not sent.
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
  Future<void> set(String key, String? value) => written(value == null ? _p.remove(key) : _p.setString(key, value));

  /// A write's answer: a write the store refused throws, so the step that needed it is not sent.
  static Future<void> written(Future<bool> write) async {
    if (!await write) throw StateError('the note of this step could not be written, so nothing was sent');
  }
}

class MapNoteStore implements NoteStore {
  final Map<String, String> v = {};

  /// Set to make every write fail, as a full or broken store does.
  bool failWrites = false;
  @override
  String? get(String key) => v[key];
  @override
  Future<void> set(String key, String? value) async {
    if (failWrites) throw StateError('the note of this step could not be written, so nothing was sent');
    value == null ? v.remove(key) : v[key] = value;
  }
}

/// Notes that are stored but cannot be read: never taken for none, and never written over.
class NotesUnreadable implements Exception {
  const NotesUnreadable();
  @override
  String toString() => 'the notes of this wallet\'s pool steps cannot be read, so no step with a pool is sent';
}

/// The notes as stored, a note kept the earlier way included. Stored notes that do not parse throw
/// [NotesUnreadable]: the reading is "could not read" and every note write, and so every step, is
/// refused until they read.
List<Map<String, dynamic>> _notesIn(NoteStore notes) {
  final raw = notes.get(kPoolNotesKey);
  final one = raw == null ? notes.get(kLastRecordKey) : null;
  final List<Map<String, dynamic>> list;
  try {
    if (raw != null) {
      list = [for (final n in jsonDecode(raw) as List) Map<String, dynamic>.from(n as Map)];
    } else if (one != null) {
      list = [Map<String, dynamic>.from(jsonDecode(one) as Map)];
    } else {
      return [];
    }
  } catch (_) {
    throw const NotesUnreadable();
  }
  if (!list.every(_wellTyped)) throw const NotesUnreadable();
  return list;
}

/// Whether every field of a stored note has the type the reading uses: a note that parses but holds
/// a field of another type is unreadable too, never half read.
bool _wellTyped(Map<String, dynamic> n) {
  bool str(Object? v) => v == null || v is String;
  bool integer(Object? v) => v == null || v is int;
  bool flag(Object? v) => v == null || v is bool;
  final ins = n['payIns'];
  final ended = n['ended'];
  return ['key', 'txid', 'kind', 'signer', 'coin', 'pay', 'notice'].every((k) => str(n[k])) &&
      integer(n['expiry']) &&
      integer(n['at']) &&
      flag(n['told']) &&
      flag(n['found']) &&
      (ins == null || (ins is List && ins.every((e) => e is String))) &&
      (ended == null ||
          (ended is Map &&
              ['by', 'coin', 'via'].every((k) => str(ended[k])) &&
              integer(ended['at']) &&
              flag(ended['other'])));
}

Future<void> _writeNotes(NoteStore notes, List<Map<String, dynamic>> list) async {
  if (list.isEmpty) {
    if (notes.get(kLastRecordKey) != null) await notes.set(kLastRecordKey, null);
    await notes.set(kPoolNotesKey, null);
    return;
  }
  await notes.set(kPoolNotesKey, jsonEncode(list));
  if (notes.get(kLastRecordKey) != null) await notes.set(kLastRecordKey, null);
}

bool _sent(Map<String, dynamic> n) => '${n['txid']}'.isNotEmpty && n['txid'] != null && n['txid'] != 'null';

/// Every coin a note's step spends, with the transaction that spends it: the record's coin by the
/// record (one not yet known, by the note itself), the payment's coins by the payment.
Map<String, String> _spendsOf(Map<String, dynamic> n, int index) => {
      for (final c in ((n['payIns'] as List?) ?? const []).map((e) => '$e')) c: '${n['pay']}',
      if (n['coin'] is String) n['coin'] as String: _sent(n) ? '${n['txid']}' : 'note $index',
    };

/// Whether two notes' steps conflict: two different transactions, one of each, spend the same
/// coin. A coin reached through one and the same payment is no conflict.
bool _conflict(Map<String, String> a, Map<String, String> b) => a.entries.any((e) => b[e.key] != null && b[e.key] != e.value);

/// The families among [list]'s notes of [key]: groups of note indices whose steps conflict,
/// directly or through another note.
List<List<int>> _families(List<Map<String, dynamic>> list, String key) {
  final idx = [for (var i = 0; i < list.length; i++) if (list[i]['key'] == key) i];
  final parent = {for (final i in idx) i: i};
  int find(int i) => parent[i] == i ? i : (parent[i] = find(parent[i]!));
  final spends = {for (final i in idx) i: _spendsOf(list[i], i)};
  for (final a in idx) {
    for (final b in idx) {
      if (a < b && _conflict(spends[a]!, spends[b]!)) parent[find(a)] = find(b);
    }
  }
  final groups = <int, List<int>>{};
  for (final i in idx) {
    groups.putIfAbsent(find(i), () => []).add(i);
  }
  return groups.values.toList();
}

/// A join note as a join made again names it ([core.FamilyJoin]).
core.FamilyJoin familyJoinOf(Map<String, dynamic> n) => core.FamilyJoin(
      record: _sent(n) ? '${n['txid']}' : null,
      recordCoin: n['coin'] is String ? n['coin'] as String : null,
      pay: n['pay'] is String && (n['pay'] as String).isNotEmpty ? n['pay'] as String : null,
      payIns: ((n['payIns'] as List?) ?? const []).map((e) => '$e').toList(),
    );

/// Keep the note of a step of the staking key [key], written whole before anything is sent (R1):
/// its transaction, its last block ([expiry]; none for a leave), its kind, the coin it spends
/// ([coin], `txid:vout`), the tip it was sent at ([at]), and for a join with a payment, that
/// payment ([pay]) and the coins it spends ([payIns]). Each note is kept beside the others; a write
/// that fails throws, and then nothing is sent.
Future<void> noteSent(NoteStore notes,
    {required String key,
    required String txid,
    int? expiry,
    required String kind,
    required String signer,
    String? coin,
    int? at,
    String? pay,
    List<String> payIns = const []}) async {
  final list = _notesIn(notes);
  list.add({
    'key': key,
    'txid': txid,
    'expiry': expiry,
    'kind': kind,
    'signer': signer,
    'coin': coin,
    'at': at,
    'pay': ?pay,
    if (payIns.isNotEmpty) 'payIns': payIns,
  });
  await _writeNotes(notes, list);
}

/// The note of a join built and signed, written whole before anything of it is sent ([built]): the
/// record's id, its last block and the coin it spends, and the transaction that made that coin with
/// the coins it spends: its own payment, or, for a join made again from its [family]'s record coin,
/// the family payment that made that coin ([standsOn]).
Future<void> noteBuiltJoin(NoteStore notes,
    {required String key,
    required String signer,
    required int? at,
    required core.JoinBuilt built,
    List<core.FamilyJoin> family = const []}) {
  final made = built.paymentTxid != null ? null : standsOn(built.record.spends, family);
  return noteSent(notes,
      key: key,
      txid: built.record.txid,
      expiry: built.record.expiry,
      kind: 'join',
      signer: signer,
      coin: built.record.spends,
      at: at,
      pay: built.paymentTxid ?? made?.pay,
      payIns: built.paymentTxid != null ? built.paymentCoins : (made?.payIns ?? const []));
}

/// The family payment that made [coin] (`txid:vout`), with the coins it spends: what a join made
/// again from that coin stands on. A coin whose transaction no family join paid: none.
({String pay, List<String> payIns})? standsOn(String coin, List<core.FamilyJoin> family) {
  final made = coin.split(':').first;
  for (final f in family.reversed) {
    if (f.pay == made && f.payIns.isNotEmpty) return (pay: made, payIns: f.payIns);
  }
  return null;
}

/// Whether a live note of a step with a pool (any key's) stands on one of [coins] (`txid:vout`): a
/// send that conflicts over such a coin conflicts with a step the network holds.
bool stepStandsOn(NoteStore notes, List<String> coins) {
  final List<Map<String, dynamic>> list;
  try {
    list = _notesIn(notes);
  } on NotesUnreadable {
    return false;
  }
  final want = coins.toSet();
  for (var i = 0; i < list.length; i++) {
    if (list[i]['ended'] != null) continue;
    if (_spendsOf(list[i], i).keys.any(want.contains)) return true;
  }
  return false;
}

/// A family's end, said once: its coins went to another transaction of this wallet.
enum PoolNotice { spent }

/// The notice, said once: the first time after a join family of the staking key [key] ended because
/// its coins went to another transaction of this wallet; null when there is none to say. A notice
/// is withdrawn when its ending is undone (see [readPoolState]).
Future<PoolNotice?> takeNotice(NoteStore notes, {required String key}) async {
  final List<Map<String, dynamic>> list;
  try {
    list = _notesIn(notes);
  } on NotesUnreadable {
    return null;
  }
  for (final n in list) {
    if (n['key'] == key && n['notice'] == 'spent' && n['told'] != true) {
      n['told'] = true;
      await _writeNotes(notes, list);
      return PoolNotice.spent;
    }
  }
  return null;
}

/// Whether the notice of a family's end still stands for [key], said or not: once its ending is
/// undone it is withdrawn.
bool spentNoticeStands(NoteStore notes, {required String key}) {
  try {
    return _notesIn(notes).any((n) => n['key'] == key && n['notice'] == 'spent');
  } on NotesUnreadable {
    return false;
  }
}

bool _noticeWaits(NoteStore notes, String key) {
  try {
    return _notesIn(notes).any((n) => n['key'] == key && n['notice'] == 'spent' && n['told'] != true);
  } on NotesUnreadable {
    return false;
  }
}

/// The wallet was removed: nothing of its pool steps stays. Legacy keys are removed before
/// [kPoolNotesKey] so a partial failure cannot leave [kPoolNotesKey] absent beside a stale
/// [kLastRecordKey].
Future<void> clearNotes(NoteStore notes) async {
  await notes.set(kLastRecordKey, null);
  await notes.set(kPoolNoticeKey, null);
  await notes.set(kPoolNotesKey, null);
}

/// One wallet was removed while other phrases may remain kept on this phone: drop only the notes
/// and legacy entries belonging to staking key [key], leaving every other wallet's notes intact.
Future<void> clearNotesForKey(NoteStore notes, String key) async {
  final lastRaw = notes.get(kLastRecordKey);
  if (lastRaw != null) {
    Object? decoded;
    try {
      decoded = jsonDecode(lastRaw);
    } catch (_) {}
    if (decoded is Map && decoded['key'] == key) {
      await notes.set(kLastRecordKey, null);
    }
  }
  if (notes.get(kPoolNoticeKey) == key) {
    await notes.set(kPoolNoticeKey, null);
  }
  final raw = notes.get(kPoolNotesKey);
  if (raw == null) return;
  final List<Map<String, dynamic>> list;
  try {
    list = [for (final n in jsonDecode(raw) as List) Map<String, dynamic>.from(n as Map)];
  } catch (_) {
    throw const NotesUnreadable();
  }
  final kept = [for (final n in list) if (n['key'] != key) n];
  if (kept.length != list.length) {
    final value = kept.isNotEmpty
        ? jsonEncode(kept)
        : (notes.get(kLastRecordKey) != null ? '[]' : null);
    await notes.set(kPoolNotesKey, value);
  }
}

/// What one note's reading found.
class _Read {
  bool live = false;
  bool known = false;
  bool mined = false;
  bool payKnown = false;
  bool payMined = false;
}

/// [PoolState] from the core's reading ([read]: `core.stakingState`) and the notes of the staking
/// key [key], checked against the explorer ([status]: `core.txStatus`, (known, mined); [spender]:
/// `core.coinSpender`; [spentInBlock]: `core.spenderInBlock`, whether that spender, read and found
/// to spend the coin, names a block; [firstInput]: `core.firstInput`). Any lookup that fails: row 1.
///
/// R7: a step of this key that the reading finds in the mempool, spending only this wallet's coins
/// and named by no note, is written as a note. R2: a note is ended only by a block (its record in
/// one; the coin its record spends spent by another transaction in one; or, while its payment is in
/// none, one of the payment's coins spent so), and every ending is read again at every reading: when
/// its block is replaced, the note is live again. Nothing else ends a note. A family whose notes are
/// all ended is pruned [kEndedKeptBlocks] after the reading that saw its last ending. R4: the first
/// row that fits is returned.
Future<PoolState> readPoolState({
  required String key,
  required Future<core.StakingStateRead> Function() read,
  required Future<(bool, bool)> Function(String txid) status,
  required Future<String?> Function(String txid, int vout) spender,
  required Future<bool> Function(String spender, String coinTxid, int vout) spentInBlock,
  Future<String?> Function(String txid)? firstInput,
  required NoteStore notes,
  int? bindHeight = kBindFromReading,
}) async {
  final core.StakingStateRead r;
  try {
    r = await read();
  } catch (e) {
    return PoolState(PoolRow.couldNotRead, tooLong: refusalText(e) == StakeWords.historyTooLongCore);
  }
  if (bindHeight == kBindFromReading) bindHeight = r.statementsFrom > 0 ? r.statementsFrom : null;
  // The rule binds the next block: a record there needs its statement, and one past its last block
  // or without a statement is never mined.
  final bound = bindHeight != null && r.tip + 1 >= bindHeight;
  bool pastItsTime(int? expiry) => bound && (expiry == null || r.tip >= expiry);
  final raw = notes.get(kPoolNotesKey) ?? notes.get(kLastRecordKey);
  final List<Map<String, dynamic>> list;
  try {
    list = _notesIn(notes);
  } on NotesUnreadable {
    return const PoolState(PoolRow.couldNotRead);
  }
  var changed = false;
  // R7: steps of this key in the mempool, spending only this wallet's coins, that no note names.
  for (final s in r.steps) {
    final named = list.any((n) => n['key'] == key && (n['txid'] == s.txid || n['pay'] == s.txid));
    if (named) continue;
    final payment = s.kind == 'payment';
    list.add({
      'key': key,
      'txid': payment ? '' : s.txid,
      'expiry': null,
      'kind': payment ? 'join' : s.kind,
      'signer': s.signer ?? r.live?.signer ?? '',
      'coin': s.coin,
      'at': r.tip,
      if (payment) 'pay': s.txid,
      if (s.payIns.isNotEmpty) 'payIns': s.payIns,
      'found': true,
    });
    changed = true;
  }
  // A join made from a family payment's coin, noted without that payment (another device's record
  // found by R7, or a note written before notes named it): it stands on that payment's coins.
  for (final n in list) {
    if (n['key'] != key || n['kind'] != 'join' || n['pay'] is String || n['coin'] is! String) continue;
    final made = (n['coin'] as String).split(':').first;
    final payer = list.where((m) => m['key'] == key && m['pay'] == made && (m['payIns'] as List?)?.isNotEmpty == true);
    if (payer.isEmpty) continue;
    n
      ..['pay'] = made
      ..['payIns'] = List<String>.from(payer.first['payIns'] as List);
    changed = true;
  }
  // This key's own records, as this reading sees them: a note ended by one of them did not "go to
  // another payment".
  final ownRecords = {
    if (r.live != null) r.live!.txid,
    if (r.waiting != null) r.waiting!.txid,
    ...r.records,
    for (final s in r.steps)
      if (s.kind != 'payment') s.txid,
  };
  final families = _families(list, key);
  final familyOf = <int, List<int>>{for (final f in families) for (final i in f) i: f};
  final reads = <int, _Read>{};
  final derived = <int, Map<String, dynamic>>{};
  for (var i = list.length - 1; i >= 0; i--) {
    final note = list[i];
    if (note['key'] != key) continue;
    final txid = '${note['txid']}';
    final sent = _sent(note);
    final kind = '${note['kind']}';
    final fam = familyOf[i] ?? [i];
    final familyTxids = {
      for (final j in fam) ...[
        if (_sent(list[j])) '${list[j]['txid']}',
        if (list[j]['pay'] is String) list[j]['pay'] as String,
      ]
    };
    // A note written before its coin was named: the coin its own transaction spends first.
    if (note['coin'] is! String && sent && firstInput != null) {
      try {
        final c = await firstInput(txid);
        if (c != null) {
          note['coin'] = c;
          changed = true;
        }
      } catch (_) {
        return const PoolState(PoolRow.couldNotRead);
      }
    }
    // A note that names no coin, its transaction known nowhere, is not whole (R1): nothing can end
    // it and nothing can be planned from it. Where this wallet stands cannot be read; nothing is
    // written over it, and the way out still works.
    if (note['coin'] is! String && note['ended'] == null) return const PoolState(PoolRow.couldNotRead, incomplete: true);
    final coin = note['coin'] is String ? (note['coin'] as String).split(':') : null;
    final hasCoin = coin != null && coin.length == 2;
    // An ending by a block, read again: still in a block, it stands; otherwise the note is live
    // again exactly as it was, and the notice its ending gave is withdrawn.
    // A derived ending (below) is decided again at every reading: set aside, then made again.
    if (note['ended'] is Map && (note['ended'] as Map)['via'] != null) {
      derived[i] = Map<String, dynamic>.from(note.remove('ended') as Map);
    }
    final ended = note['ended'];
    if (ended is Map) {
      final by = '${ended['by']}';
      final spentCoin = ended['coin'] is String ? (ended['coin'] as String).split(':') : coin;
      final bool stands;
      try {
        stands = by == txid
            ? (await status(txid)).$2
            : spentCoin != null &&
                spentCoin.length == 2 &&
                await spentInBlock(by, spentCoin[0], int.tryParse(spentCoin[1]) ?? 0);
      } catch (_) {
        return const PoolState(PoolRow.couldNotRead);
      }
      if (stands) {
        if (ended['at'] == null) {
          ended['at'] = r.tip;
          changed = true;
        }
        continue;
      }
      note
        ..remove('ended')
        ..remove('notice')
        ..remove('told');
      changed = true;
    }
    final rd = _Read();
    try {
      if (sent) {
        final (k, m) = await status(txid);
        rd
          ..known = k
          ..mined = m;
      }
      final pay = note['pay'] is String && (note['pay'] as String).isNotEmpty ? note['pay'] as String : null;
      if (pay != null && !rd.mined) {
        final (k, m) = await status(pay);
        rd
          ..payKnown = k
          ..payMined = m;
      }
      final payIns = ((note['payIns'] as List?) ?? const []).map((e) => '$e').toList();
      String? by;
      String? endedCoin;
      var otherMined = false;
      // The coin the record spends (when its payment, if any, can be read): another transaction
      // that spends it in a block ends the note.
      if (!rd.mined && hasCoin && (pay == null || rd.payKnown)) {
        by = await spender(coin[0], int.tryParse(coin[1]) ?? 0);
        if (by != null && by != txid) otherMined = await spentInBlock(by, coin[0], int.tryParse(coin[1]) ?? 0);
      }
      // While the payment is in no block, one of its coins spent by another transaction in a block
      // ends it: the payment, and so the record, cannot exist.
      if (!rd.mined && !otherMined && !rd.payMined && payIns.isNotEmpty) {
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
      }
      if (rd.mined) {
        note['ended'] = {'by': txid, 'at': r.tip};
        changed = true;
      } else if (otherMined) {
        // Its coins went to a transaction outside its family: once the whole family has ended, a
        // join family says so once (below).
        note['ended'] = {
          'by': by,
          'coin': ?endedCoin,
          'at': r.tip,
          if (!familyTxids.contains(by) && !ownRecords.contains(by) && kind == 'join') 'other': true,
        };
        changed = true;
      } else {
        rd.live = true;
      }
    } catch (_) {
      return const PoolState(PoolRow.couldNotRead);
    }
    reads[i] = rd;
  }
  // A move or a leave stands on the record whose coin it spends: when a note of this wallet made that
  // record and that note ended by another transaction in a block, the record can never be, nor the
  // step on it. Read again at every reading, like the ending it follows.
  for (var again = true; again;) {
    again = false;
    for (var i = 0; i < list.length; i++) {
      final n = list[i];
      if (n['key'] != key || !(reads[i]?.live ?? false) || n['kind'] == 'join' || n['coin'] is! String) continue;
      final made = (n['coin'] as String).split(':').first;
      final j = list.indexWhere((m) => m['key'] == key && _sent(m) && m['txid'] == made);
      if (j < 0 || list[j]['ended'] is! Map) continue;
      final by = (list[j]['ended'] as Map)['by'];
      if (by == made) continue;
      final before = derived.remove(i);
      n['ended'] = {'by': by, 'via': made, 'at': before?['at'] ?? r.tip};
      reads[i]!.live = false;
      if (before == null || before['by'] != by) changed = true;
      again = true;
    }
  }
  // A derived ending that no longer holds: the step is live again.
  if (derived.isNotEmpty) changed = true;
  // A join family ended, every note of it, at least one by a transaction outside it: said once.
  for (final f in families) {
    if (f.any((i) => reads[i]?.live ?? false)) {
      // Live again (an ending undone): a notice its end gave is withdrawn.
      for (final i in f.where((i) => list[i]['notice'] != null)) {
        list[i]
          ..remove('notice')
          ..remove('told');
        changed = true;
      }
      continue;
    }
    if (f.any((i) => list[i]['notice'] != null)) continue;
    final other = f.where((i) => list[i]['ended'] is Map && (list[i]['ended'] as Map)['other'] == true);
    if (other.isNotEmpty) {
      list[other.first]
        ..['notice'] = 'spent'
        ..['told'] = false;
      changed = true;
    }
  }
  // An ended family is pruned well after the block that ended its last note.
  final drop = <int>{};
  for (final f in families) {
    if (f.any((i) => reads[i]?.live ?? false)) continue;
    final last = f.map((i) => (list[i]['ended'] is Map ? (list[i]['ended'] as Map)['at'] : null) as int? ?? r.tip).fold(0, (a, b) => a > b ? a : b);
    if (r.tip > last + kEndedKeptBlocks) drop.addAll(f);
  }
  if ((changed || drop.isNotEmpty) && (notes.get(kPoolNotesKey) ?? notes.get(kLastRecordKey)) == raw) {
    // A reading whose notes could not be written stands on nothing: row 1, and the next reading
    // tries again.
    try {
      await _writeNotes(notes, [for (var i = 0; i < list.length; i++) if (!drop.contains(i)) list[i]]);
    } catch (_) {
      return const PoolState(PoolRow.couldNotRead);
    }
  }
  final notice = _noticeWaits(notes, key);
  WaitingStep? waitingOf(core.WaitingRecordInfo? w) =>
      w == null ? null : WaitingStep(txid: w.txid, signer: w.signer, expiry: w.expiry, moves: w.moves, vout: w.vout, value: w.value);
  final waiting = waitingOf(r.waiting);
  final joins = [for (final j in r.joins) waitingOf(j)!];
  final live = [for (var i = list.length - 1; i >= 0; i--) if (reads[i]?.live ?? false) i];
  String? kept;
  final joinsCanGoThrough = r.live == null ? const <WaitingStep>[] : [for (final j in joins) if (!pastItsTime(j.expiry)) j];
  // The record read in force is kept as the next reading's first hint (only a record found; a hint
  // that cannot be kept costs nothing but a longer next reading).
  if (r.live != null && knownRecordOf(notes, key) != '${r.live!.txid}:${r.live!.vout}') {
    try {
      final m = jsonDecode(notes.get(kInForceKey) ?? '{}');
      await notes.set(kInForceKey, jsonEncode({if (m is Map) ...m, key: '${r.live!.txid}:${r.live!.vout}'}));
    } catch (_) {}
  }
  PoolState row(PoolRow row, {String? pool, String? stepKind, List<core.FamilyJoin> family = const []}) => PoolState(row,
      record: r.live,
      waiting: waiting,
      tip: r.tip,
      notice: notice,
      pool: pool,
      stepKind: stepKind,
      family: family,
      keptStep: row == PoolRow.stepUnseen ? null : kept,
      joinsCanGoThrough: joinsCanGoThrough,
      joins: joins);
  // 2. A move or a leave in the mempool: a move of this key, or a leave of the record in force.
  if (waiting != null && waiting.moves) return row(PoolRow.stepWaiting, pool: waiting.signer, stepKind: 'move');
  if (r.leaving != null && r.live != null) return row(PoolRow.stepWaiting, pool: r.live!.signer, stepKind: 'leave');
  for (final i in live) {
    final k = '${list[i]['kind']}';
    if ((k == 'move' || k == 'leave') && reads[i]!.known) {
      return row(PoolRow.stepWaiting, pool: '${list[i]['signer']}', stepKind: k);
    }
  }
  // 3. A move or a leave noted, its note live, read nowhere, that spends the record in force. One
  // that spends another record (undone, or never noted here) stays noted and is said under the row
  // the chain gives.
  final inForce = r.live == null ? null : '${r.live!.txid}:${r.live!.vout}';
  for (final i in live) {
    final k = '${list[i]['kind']}';
    if ((k == 'move' || k == 'leave') && !reads[i]!.known) {
      if (list[i]['coin'] == inForce) return row(PoolRow.stepUnseen, pool: '${list[i]['signer']}', stepKind: k);
      kept ??= k;
    }
  }
  // 4. A record of this wallet in a block, whatever else of this key waits in a mempool.
  if (r.live != null) return row(PoolRow.inPool, pool: r.live!.signer);
  // 5. A join's record in the mempool.
  if (waiting != null) return row(PoolRow.joining, pool: waiting.signer);
  for (final i in live) {
    if (list[i]['kind'] == 'join' && reads[i]!.known) return row(PoolRow.joining, pool: '${list[i]['signer']}');
  }
  // 6 to 9. A live join family, its record read nowhere, each from its newest live note: the first
  // row any family fits, the newest family first among those that fit it.
  final fits = <(int, PoolState)>[];
  final covered = <int>{};
  for (final i in live) {
    if (list[i]['kind'] != 'join' || covered.contains(i)) continue;
    covered.addAll(familyOf[i] ?? [i]);
    final n = list[i];
    final rd = reads[i]!;
    final fam = (familyOf[i] ?? [i]).where((j) => list[j]['kind'] == 'join').toList()..sort();
    // Every other live join family too: a join again must spend a coin of each (R3).
    final others = [
      for (final f in families)
        if (!f.contains(i) && f.any((j) => list[j]['kind'] == 'join' && (reads[j]?.live ?? false)))
          for (final j in [...f]..sort())
            if (list[j]['kind'] == 'join') familyJoinOf(list[j]),
    ];
    final family = [...others, for (final j in fam) if (j != i) familyJoinOf(list[j]), familyJoinOf(n)];
    final pool = '${n['signer']}';
    final expiry = (n['expiry'] as num?)?.toInt();
    // The family's payment: any live join of it whose payment can be read.
    final famLive = (familyOf[i] ?? [i]).where((j) => reads[j]?.live ?? false).map((j) => reads[j]!);
    // A note of a payment found in the mempool names no record yet: its missing expiry is unknown,
    // never "no statement".
    final recorded = '${n['txid']}'.isNotEmpty;
    final PoolRow fit = (recorded || expiry != null) && pastItsTime(expiry)
        ? PoolRow.notInTime
        : (rd.payMined || famLive.any((x) => x.payMined))
            ? PoolRow.paymentInBlock
            : (rd.payKnown || famLive.any((x) => x.payKnown))
                ? PoolRow.paymentWaiting
                : PoolRow.joinUnseen;
    fits.add((fit.index, row(fit, pool: pool, family: family)));
  }
  if (fits.isNotEmpty) return fits.reduce((a, b) => b.$1 < a.$1 ? b : a).$2;
  // 10. No live family, not in a pool.
  return row(PoolRow.notInPool);
}

/// The record whose Sequence token counts at the staking key in the balance: the one in force, or
/// else a join waiting for the network (its coin is spent in the mempool, so the record holds that
/// value until the network takes or drops it). A move waiting counts once, as the record in force;
/// a leave waiting not at all, as the coin it returns is counted in the balance.
core.DelegationRecord? countedRecord(PoolState s) {
  if (s.phase == PoolPhase.leaving) return null;
  if (s.record != null) return s.record;
  final w = s.waiting;
  if (s.row != PoolRow.joining || w == null || w.value == null) return null;
  return core.DelegationRecord(txid: w.txid, vout: w.vout, value: w.value!, signer: w.signer, confirmed: false);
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
