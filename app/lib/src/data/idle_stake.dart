// A stake that makes no blocks: no committee signing key and no pool. It holds no seat and earns
// nothing, so the wallet asks its owner once what to do with it (Sequentia issue #446): join a pool
// (the smallest producing pools first, so the question does not steer weight onto the largest), or
// take a stake back. It never does either by itself. A phone cannot sign blocks, so signing with the
// stake's own key is not offered here; every stake this wallet lists is one without a committee key
// (the core looks for the staking scripts that carry none).
//
// One flow ([IdleFlow]) serves both places the question is asked, the Stake screen and start-up:
// read everything (a failed lookup is an error, never "in no pool"), ask only while the wallet is
// unlocked and the asking screen is in front, and remember only a completed choice or "Not now".

import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../rust/api.dart' as core;
import 'config.dart';
import 'bounded_http.dart';
import 'pool_state.dart';
import 'stake_words.dart';
import 'stakes.dart';

/// The stakes whose question has been answered (or put off with "Not now"), as `txid:vout`.
const kIdleAnsweredKey = 'seq.staking.idleAnswered';

/// Where a stake's question is recorded: SharedPreferences in the app, a map in the tests.
abstract class IdleAnswers {
  List<String> read();
  Future<void> write(List<String> v);
}

class PrefsIdleAnswers implements IdleAnswers {
  PrefsIdleAnswers(this._p, [this._key = kIdleAnsweredKey]);
  final SharedPreferences _p;
  final String _key;
  static Future<PrefsIdleAnswers> open() async => PrefsIdleAnswers(await SharedPreferences.getInstance());

  /// The stakes set to be taken back when they unlock ([kTakeBackLaterKey]).
  static Future<PrefsIdleAnswers> reminders() async =>
      PrefsIdleAnswers(await SharedPreferences.getInstance(), kTakeBackLaterKey);
  @override
  List<String> read() => _p.getStringList(_key) ?? const [];
  @override
  Future<void> write(List<String> v) => _p.setStringList(_key, v);
}

/// The stakes their owner chose to take back once they unlock ("Take back when it unlocks"): each
/// as `txid:vout` while it is bonded, and as the unbond's txid once taken back, until it is
/// returned to the wallet. A reminder, never a scheduled signature: when the lock has passed, the
/// wallet shows that step's confirmation once per opening of the app, and the stake's line offers
/// it and "Keep staked".
const kTakeBackLaterKey = 'seq.staking.takeBackLater';

/// A step a reminder shows: take back [stake] (unbond), or return it to the wallet (claim).
class ReminderStep {
  const ReminderStep(this.stake, {required this.unbond});
  final core.StakeEntry stake;
  final bool unbond;
  String get key => '${stakeId(stake)}:${unbond ? 'unbond' : 'claim'}';
}

/// Whether [s] is one of the stakes [flagged] to be taken back.
bool isFlagged(core.StakeEntry s, Iterable<String> flagged) =>
    flagged.any((f) => f == stakeId(s) || f == s.txid);

/// The reminders due now: a flagged stake whose lock has passed (take it back) or whose coins can
/// return to the wallet (return them), not shown already in this opening ([shown]); and the flags
/// to drop: a stake still counting as stake while the wallet is in a pool again, whose reminder is
/// dropped without a word, as the web wallet does.
({List<ReminderStep> due, List<String> drop}) remindersDue({
  required List<core.StakeEntry> stakes,
  required Iterable<String> flagged,
  required bool delegated,
  Set<String> shown = const {},
}) {
  final due = <ReminderStep>[], drop = <String>[];
  for (final s in stakes) {
    if (!isFlagged(s, flagged)) continue;
    final counting = s.state == 'bonded' || s.state == 'unbondable';
    if (counting && delegated) {
      drop.add(stakeId(s));
      continue;
    }
    ReminderStep? step;
    if (s.state == 'unbondable') step = ReminderStep(s, unbond: true);
    if (s.state == 'claimable') step = ReminderStep(s, unbond: false);
    if (step != null && !shown.contains(step.key)) due.add(step);
  }
  return (due: due, drop: drop);
}

/// [store] with [s] flagged to be taken back when it unlocks.
Future<void> flagTakeBack(IdleAnswers store, core.StakeEntry s) async =>
    store.write({...store.read(), stakeId(s)}.toList());

/// [store] with [s]'s flag dropped ("Keep staked", or back in a pool).
Future<void> unflag(IdleAnswers store, Iterable<String> ids) async {
  final drop = ids.toSet();
  await store.write([for (final f in store.read()) if (!drop.contains(f)) f]);
}

/// After [bond]'s reminded take-back went out as [unbondTxid]: its flag now follows the unbonding
/// coin, so that its return is shown when due.
Future<void> followUnbond(IdleAnswers store, core.StakeEntry bond, String unbondTxid) async {
  final rest = [for (final f in store.read()) if (f != stakeId(bond)) f];
  await store.write([...rest, unbondTxid]);
}

class MapIdleAnswers implements IdleAnswers {
  List<String> v = [];
  @override
  List<String> read() => v;
  @override
  Future<void> write(List<String> x) async => v = x;
}

String stakeId(core.StakeEntry s) => '${s.txid}:${s.vout}';

/// The stakes to ask about: bonded (under its lock, or past it and not yet taken back), not
/// answered before, and only while the wallet is in no pool and no record of it is waiting
/// ([delegated]: in a pool, leaving one, or a join or move waiting). [delegated] must come from a
/// read that succeeded: "could not read" is never "in no pool".
List<core.StakeEntry> idleStakes(
  List<core.StakeEntry> stakes, {
  required bool delegated,
  required Iterable<String> answered,
}) {
  if (delegated) return const [];
  final done = answered.toSet();
  return [
    for (final s in stakes)
      if ((s.state == 'bonded' || s.state == 'unbondable') && !done.contains(stakeId(s))) s,
  ];
}

/// Record [stakes] as answered, so their question does not come back.
Future<void> markAnswered(IdleAnswers store, Iterable<core.StakeEntry> stakes) async {
  final all = {...store.read(), for (final s in stakes) stakeId(s)}.toList();
  await store.write(all);
}

/// What the owner chose.
enum IdleAnswer { join, takeBack, takeBackLater, notNow }

/// A completed choice: the pool to join, or the one stake to take back.
class IdleChoice {
  const IdleChoice.join(String this.pool)
      : answer = IdleAnswer.join,
        stake = null;
  const IdleChoice.takeBack(core.StakeEntry this.stake)
      : answer = IdleAnswer.takeBack,
        pool = null;
  const IdleChoice.takeBackLater(core.StakeEntry this.stake)
      : answer = IdleAnswer.takeBackLater,
        pool = null;
  const IdleChoice.notNow()
      : answer = IdleAnswer.notNow,
        pool = null,
        stake = null;
  final IdleAnswer answer;
  final String? pool;
  final core.StakeEntry? stake;
}

/// A pool on the board, as the question shows it: as Ambra's own pool list does.
class PoolChoice {
  const PoolChoice({
    required this.signer,
    required this.weight,
    required this.reliability,
    required this.eligible,
    required this.declared,
    this.payout = '',
    this.delegators = 0,
    this.policyInForce,
    this.changePending = false,
  });
  final String signer;
  final BigInt weight;
  final double? reliability;
  final bool eligible;
  final bool declared;
  final String payout;
  final int delegators;

  /// The payout policy in force, as the board (the node's `listpools`) gives it: an object with
  /// its `mode` and `commission_bp`, absent while a policy is only announced or was never
  /// committed.
  final Map? policyInForce;

  /// Whether the pool has announced a change to its payout policy (the board's `policy_pending`
  /// is not empty): the question does not suggest a pool about to change its terms.
  final bool changePending;

  /// The commission of the policy in force, in basis points (null when the board gives none).
  int? get commissionBp => (policyInForce?['commission_bp'] as num?)?.toInt();

  /// Whether a payout policy is in force: the board's object, with its mode.
  bool get policyIsInForce => policyInForce?['mode'] is String;

  /// Whether the policy in force pays the pool's members on the chain: `split` (each member its
  /// share of every block) or `lottery` (one member per block, drawn by stake). A `direct` pool
  /// pays an address it chose and promises its members nothing, so the question never offers it.
  bool get paysMembers => kPaysMembersModes.contains(policyInForce?['mode']);

  /// What it pays, in plain words.
  String get payoutWords => poolPayoutWords(policyInForce, payout);
}

/// The payout modes in force that pay a pool's members on the chain (the node knows `direct`,
/// `lottery` and `split`).
const kPaysMembersModes = {'split', 'lottery'};

/// A commission of 100%: a pool that keeps everything its blocks earn pays its members nothing.
const kFullCommissionBp = 10000;

/// How many pools the question offers.
const kIdlePoolsOffered = 3;

/// Every pool with the share of all stake it would hold once this key's [stake] is with it
/// ([shareWith]; [fromSigner]: the pool this key is in, for a move), in the one order the Stake
/// screen's list and the question share (the web wallet's `rankPools`): those that stay under a
/// third of all stake first; within each, those producing their share (0.9 or more) first; the
/// smallest first within each. [networkWeight]: all stake now (else the pools' own sum);
/// [minStake]: the network's minimum (else every weight counts).
List<(PoolChoice, PoolShare)> rankPools(Iterable<PoolChoice> pools,
    {BigInt? networkWeight, BigInt? minStake, BigInt? stake, String? fromSigner}) {
  final all = pools.toList();
  final total = (networkWeight != null && networkWeight > BigInt.zero)
      ? networkWeight
      : all.fold(BigInt.zero, (t, p) => t + p.weight);
  final from = fromSigner == null ? null : all.where((p) => p.signer == fromSigner).firstOrNull;
  final m = stake ?? BigInt.zero;
  final ranked = [
    for (final p in all)
      (
        p,
        shareWith(
          poolWeight: p.weight,
          total0: total,
          minStake: minStake ?? BigInt.one,
          stake: m,
          fromWeight: fromSigner == null ? null : (from?.weight ?? m),
          inPoolAlready: fromSigner != null && p.signer == fromSigner,
        )
      ),
  ];
  int tier(PoolChoice p) => (p.reliability ?? 0) >= 0.9 ? 0 : 1;
  ranked.sort((a, b) {
    final o = (a.$2.overThird ? 1 : 0) - (b.$2.overThird ? 1 : 0);
    if (o != 0) return o;
    final t = tier(a.$1) - tier(b.$1);
    if (t != 0) return t;
    return a.$1.weight.compareTo(b.$1.weight);
  });
  return ranked;
}

/// The pools to offer, by one rule every Sequentia wallet uses (the web wallet's `poolsToOffer`):
/// declared, eligible, a payout policy in force that pays its members on the chain (split or
/// lottery; never direct) at a commission below 100% and with no change announced, producing
/// (rated above 0 by the board), under a third of all stake once this key's [stake] joins it
/// ([shareWith], the pool re-counted at the network's minimum), and
/// holding less than a third of all stake ([networkWeight], or the pools' own sum when the board
/// gives none); those producing their share (the board's reliability of 0.9 or more) first, then
/// the others; the smallest first within each. At most [kIdlePoolsOffered].
List<PoolChoice> offeredPools(Iterable<PoolChoice> pools,
    {BigInt? networkWeight, BigInt? minStake, BigInt? stake}) {
  final ranked = rankPools(pools, networkWeight: networkWeight, minStake: minStake, stake: stake);
  final open = [
    for (final (p, share) in ranked)
      if (p.declared &&
          p.eligible &&
          p.paysMembers &&
          !p.changePending &&
          (p.commissionBp ?? kFullCommissionBp) < kFullCommissionBp &&
          (p.reliability ?? 0) > 0 &&
          !share.overThird)
        p,
  ];
  int bySize(PoolChoice a, PoolChoice b) => a.weight.compareTo(b.weight);
  final full = open.where((p) => p.reliability! >= 0.9).toList()..sort(bySize);
  final some = open.where((p) => p.reliability! < 0.9).toList()..sort(bySize);
  return [...full, ...some].take(kIdlePoolsOffered).toList();
}

/// The pools of the pool board's answer (`/pools`), as the question weighs and shows them.
List<PoolChoice> poolChoicesFrom(dynamic board) {
  final list = board is Map ? (board['pools'] as List?) ?? const [] : const [];
  return [
    for (final j in list)
      if (j is Map && j['signer'] is String)
        PoolChoice(
          signer: j['signer'] as String,
          weight: BigInt.tryParse('${j['weight']}') ?? BigInt.zero,
          reliability: (j['reliability'] as num?)?.toDouble(),
          eligible: j['eligible'] != false,
          declared: j['declared'] != false,
          payout: (j['payout'] as String?) ?? '',
          delegators: (j['delegators'] as num?)?.toInt() ?? 0,
          policyInForce: j['policy_in_force'] is Map ? j['policy_in_force'] as Map : null,
          changePending: j['policy_pending'] is List && (j['policy_pending'] as List).isNotEmpty,
        ),
  ];
}

/// What the question says when it offers no pool: that none can be suggested when pools are making
/// blocks but none meets the rule, whichever part of it left each out; that none
/// is making blocks only when none is.
String noPoolOffered(Iterable<PoolChoice> pools) =>
    pools.any((p) => (p.reliability ?? 0) > 0) ? StakeWords.idleNoPoolOffered : StakeWords.idleNoPool;

/// Everything the question needs, every part of it read.
class IdleReading {
  const IdleReading({
    required this.stakes,
    required this.delegated,
    required this.pools,
    required this.networkWeight,
    this.minStake,
    this.tip,
    this.blockSeconds = 60,
  });
  final List<core.StakeEntry> stakes;

  /// In a pool, leaving one, or a join or move of this key waiting: no question about pools.
  final bool delegated;
  final List<PoolChoice> pools;
  final BigInt networkWeight;

  /// The network's minimum stake, as the board gives it (`min_stake`).
  final BigInt? minStake;
  final int? tip;
  final int blockSeconds;

  /// This key's stake that counts: every stake bonded, locked or not.
  BigInt get stakeWeight => stakes
      .where((s) => s.state == 'bonded' || s.state == 'unbondable')
      .fold(BigInt.zero, (t, s) => t + s.value);
}

/// A lookup the question needed did not answer.
class IdleUnread implements Exception {
  IdleUnread(this.what);
  final String what;
  @override
  String toString() => 'could not read $what';
}

/// Read what the question needs from its parts. Every part must answer: the board, the stakes, and
/// where this wallet stands with pools ([poolState]: true when in a pool, leaving, or a record
/// waiting), probed under this device's signers and every signer on the board (a membership moved
/// by another device is found only by its signer). Any part that throws makes the whole reading
/// fail.
Future<IdleReading> readIdle({
  required Future<dynamic> Function() board,
  required Future<List<core.StakeEntry>> Function() holdings,
  required Future<List<String>> Function() hints,
  required Future<bool> Function(List<String> probes) poolState,
  Future<int?> Function()? tip,
}) async {
  final b = await board();
  final pools = poolChoicesFrom(b);
  final stakes = await holdings();
  final busy = await poolState({...await hints(), for (final p in pools) p.signer}.toList());
  int? t;
  try {
    t = tip == null ? null : await tip();
  } catch (_) {
    t = null; // the tip only dates a height lock; without it the line says "Locked"
  }
  return IdleReading(
    stakes: stakes,
    delegated: busy,
    pools: pools,
    networkWeight: b is Map ? BigInt.tryParse('${b['network_weight']}') ?? BigInt.zero : BigInt.zero,
    minStake: b is Map ? BigInt.tryParse('${b['min_stake']}') : null,
    tip: t,
    blockSeconds: b is Map ? (b['block_seconds'] as num?)?.toInt() ?? 60 : 60,
  );
}

/// The pool board's answer, from its response: anything but 200 is a board that did not answer,
/// never an empty board.
dynamic boardFrom(http.Response r) {
  if (r.statusCode != 200) throw IdleUnread('the pool board');
  return jsonDecode(r.body);
}

/// The stakes, from a reading of [h] that succeeded: a reading that failed (or never happened) is
/// an error, never "no stakes".
List<core.StakeEntry> holdingsFrom(StakeHoldings h) {
  if (h.error != null || h.readAt == null) throw IdleUnread('your stakes');
  return h.stakes;
}

/// Whether this wallet is anywhere but in no pool, from a [PoolState]: "could not read" is an
/// error, never "in no pool".
bool busyFrom(PoolState s) {
  if (s.phase == PoolPhase.unknown) throw IdleUnread('your pool membership');
  return s.phase != PoolPhase.none;
}

/// [readIdle] from the node: the pool board, the stakes (read afresh), where this wallet stands
/// with pools. The parts a test replaces: the HTTP [client], how the stakes are read again
/// ([refreshHoldings]), and the pool state. When [expectedGen] is given and no longer matches
/// [StakeHoldings.generation], bails with [IdleUnread] without reading or mutating [StakeHoldings].
Future<IdleReading> readIdleLive(
  String mnemonic, {
  http.Client? client,
  Future<void> Function()? refreshHoldings,
  Future<PoolState> Function(List<String> probes)? poolState,
  int? expectedGen,
}) async {
  final h = StakeHoldings.instance;
  void checkGen() {
    if (expectedGen != null && h.generation != expectedGen) {
      throw IdleUnread('your stakes');
    }
  }
  checkGen();
  Future<http.Response> get(Uri u, [Map<String, String>? headers]) =>
      boundedHttp((c) => c.get(u, headers: headers), client: client,
          timeout: const Duration(seconds: 20));
  final reading = await readIdle(
    board: () async {
      checkGen();
      return boardFrom(await get(Uri.parse(Backend.pools)).timeout(const Duration(seconds: 20)));
    },
    holdings: () async {
      checkGen();
      await (refreshHoldings ??
          () => h.refresh(mnemonic, force: true, readDelegation: false, expectedGen: expectedGen))();
      checkGen();
      return holdingsFrom(h);
    },
    hints: () async {
      checkGen();
      final p = await SharedPreferences.getInstance();
      return p.getStringList(StakeHoldings.hintKey) ?? const <String>[];
    },
    poolState: (probes) async {
      checkGen();
      return busyFrom(await (poolState ?? (probes) => readPoolStateLive(mnemonic, probes))(probes));
    },
    tip: () async {
      checkGen();
      final r = await get(Uri.parse('${Backend.esplora}/blocks/tip/height'), Backend.authHeaders)
          .timeout(const Duration(seconds: 15));
      return r.statusCode == 200 ? int.tryParse(r.body.trim()) : null;
    },
  );
  checkGen();
  return reading;
}

/// [readPoolState] from the node and this device's note.
Future<PoolState> readPoolStateLive(String mnemonic, List<String> probes) async {
  final key = await core.stakerPublicKey(mnemonic: mnemonic);
  final notes = await PrefsNoteStore.open();
  return readPoolState(
      key: key,
      // The record this device last read in force goes first, as a hint the core checks.
      read: () => core.stakingState(
          mnemonic: mnemonic, esploraUrl: Backend.esplora, probeSigners: probes, knownRecord: knownRecordOf(notes, key)),
      status: (txid) => core.txStatus(esploraUrl: Backend.esplora, txid: txid),
      spender: (txid, vout) => core.coinSpender(esploraUrl: Backend.esplora, txid: txid, vout: vout),
      spentInBlock: (spender, coinTxid, vout) =>
          core.spenderInBlock(esploraUrl: Backend.esplora, spender: spender, coinTxid: coinTxid, vout: vout),
      firstInput: (txid) => core.firstInput(esploraUrl: Backend.esplora, txid: txid),
      notes: notes,
    );
}

/// What a run of the question came to. With a choice made at start-up: [inPool] (a join, but the
/// wallet is in a pool by now), [stale] (a take-back, but that stake can no longer be taken back),
/// [unread] and [notAsked] are each said on the Stake screen, never dropped silently.
enum IdleOutcome {
  notAsked,
  unread,
  nothingIdle,
  inPool,
  stale,
  dismissed,
  notDone,
  joined,
  tookBack,
  remindLater,
  putOff,
  reminded,
}

/// The question about stakes in no pool, from reading to remembering. [canAsk] says whether the
/// wallet is unlocked and the asking screen is in front; it is checked before reading and again
/// before asking. [ask] returns null when the question is dismissed (a tap outside it, Back):
/// nothing is remembered and it may come back at the next opening. A join marks every idle stake
/// answered once it is sent; a take-back marks the one stake taken back; "Take back when it
/// unlocks" marks that one stake and sets its reminder; "Not now" marks them all.
///
/// When nothing is to be asked, a reminder that is due ([remindersDue]) has its step's confirmation
/// shown, once per opening of the app ([remindedThisRun]), through [remind].
class IdleFlow {
  IdleFlow({
    required this.read,
    required this.store,
    required this.canAsk,
    required this.ask,
    required this.join,
    required this.takeBack,
    IdleAnswers? reminders,
    this.remind,
  }) : reminders = reminders ?? MapIdleAnswers();
  final Future<IdleReading> Function() read;
  final IdleAnswers store;
  final bool Function() canAsk;
  final Future<IdleChoice?> Function(List<core.StakeEntry> idle, List<PoolChoice> offered, IdleReading reading) ask;
  final Future<bool> Function(String pool) join;
  final Future<bool> Function(core.StakeEntry stake) takeBack;

  /// The stakes set to be taken back when they unlock ([kTakeBackLaterKey]).
  final IdleAnswers reminders;

  /// Show a reminder's step for its confirmation. Whether it was sent.
  final Future<bool> Function(ReminderStep step)? remind;

  /// The reminders shown in this opening of the app, so each is shown once per opening.
  static final Set<String> remindedThisRun = {};

  /// Run once. With [already], a choice made before (at start-up), it is carried out without
  /// asking again, once a fresh reading still shows the stakes idle; when it no longer applies,
  /// the outcome says why.
  Future<IdleOutcome> run({IdleChoice? already}) async {
    if (!canAsk()) return IdleOutcome.notAsked;
    final IdleReading r;
    try {
      r = await read();
    } catch (_) {
      return IdleOutcome.unread;
    }
    if (!canAsk()) return IdleOutcome.notAsked;
    final idle = idleStakes(r.stakes,
        delegated: r.delegated, answered: already != null ? const [] : store.read());
    if (idle.isEmpty) {
      if (already != null) {
        return already.answer == IdleAnswer.join && r.delegated ? IdleOutcome.inPool : IdleOutcome.stale;
      }
      return await _remind(r) ?? IdleOutcome.nothingIdle;
    }
    if (!canAsk()) return IdleOutcome.notAsked;
    final c = already ??
        await ask(idle,
            offeredPools(r.pools, networkWeight: r.networkWeight, minStake: r.minStake, stake: r.stakeWeight), r);
    if (c == null) return IdleOutcome.dismissed;
    if (!canAsk()) return IdleOutcome.notAsked;
    switch (c.answer) {
      case IdleAnswer.join:
        final pool = c.pool;
        if (pool == null || !await join(pool)) return IdleOutcome.notDone;
        if (!canAsk()) return IdleOutcome.notAsked;
        await markAnswered(store, idle);
        return IdleOutcome.joined;
      case IdleAnswer.takeBack:
        final s = c.stake;
        if (s == null || !idle.any((x) => stakeId(x) == stakeId(s))) return IdleOutcome.stale;
        final now = idle.firstWhere((x) => stakeId(x) == stakeId(s));
        if (now.state != 'unbondable') return IdleOutcome.stale;
        if (!await takeBack(now)) return IdleOutcome.notDone;
        if (!canAsk()) return IdleOutcome.notAsked;
        await markAnswered(store, [now]);
        return IdleOutcome.tookBack;
      case IdleAnswer.takeBackLater:
        final s = c.stake;
        if (s == null || !idle.any((x) => stakeId(x) == stakeId(s))) return IdleOutcome.stale;
        await flagTakeBack(reminders, s);
        await markAnswered(store, [s]);
        return IdleOutcome.remindLater;
      case IdleAnswer.notNow:
        await markAnswered(store, idle);
        return IdleOutcome.putOff;
    }
  }

  /// The first reminder due, shown once per opening; flags dropped where the wallet is in a pool again.
  Future<IdleOutcome?> _remind(IdleReading r) async {
    final flagged = reminders.read();
    if (flagged.isEmpty) return null;
    final d = remindersDue(stakes: r.stakes, flagged: flagged, delegated: r.delegated, shown: remindedThisRun);
    if (d.drop.isNotEmpty) await unflag(reminders, d.drop);
    final show = remind;
    if (d.due.isEmpty || show == null || !canAsk()) return null;
    final step = d.due.first;
    remindedThisRun.add(step.key);
    await show(step);
    return IdleOutcome.reminded;
  }
}

/// When a locked stake can be taken back, from the chain's own numbers: a time lock's median
/// time, or a height lock's block counted at the chain's block spacing from [tip]. Null when the
/// chain has not said enough.
DateTime? takeBackFrom(core.StakeEntry s, {int? tip, int blockSeconds = 60, DateTime? now}) {
  if (s.state != 'bonded') return null;
  final t = s.maturesAtTime;
  if (s.lock == 'time' && t != null) return DateTime.fromMillisecondsSinceEpoch(t.toInt() * 1000);
  final h = s.maturesAtHeight;
  if (h != null && tip != null) {
    final blocks = h - 1 - tip;
    return (now ?? DateTime.now()).add(Duration(seconds: (blocks < 0 ? 0 : blocks) * blockSeconds));
  }
  return null;
}
