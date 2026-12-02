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
import 'stakes.dart';

/// The stakes whose question has been answered (or put off with "Not now"), as `txid:vout`.
const kIdleAnsweredKey = 'seq.staking.idleAnswered';

/// Where a stake's question is recorded: SharedPreferences in the app, a map in the tests.
abstract class IdleAnswers {
  List<String> read();
  Future<void> write(List<String> v);
}

class PrefsIdleAnswers implements IdleAnswers {
  PrefsIdleAnswers(this._p);
  final SharedPreferences _p;
  static Future<PrefsIdleAnswers> open() async => PrefsIdleAnswers(await SharedPreferences.getInstance());
  @override
  List<String> read() => _p.getStringList(kIdleAnsweredKey) ?? const [];
  @override
  Future<void> write(List<String> v) => _p.setStringList(kIdleAnsweredKey, v);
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
/// answered before, and only while the wallet is in no pool and no join of it is waiting to finish.
/// [delegated] must come from a read that succeeded: an unknown delegation is never "none".
List<core.StakeEntry> idleStakes(
  List<core.StakeEntry> stakes, {
  required bool delegated,
  required BigInt waitingJoin,
  required Iterable<String> answered,
}) {
  if (delegated || waitingJoin > BigInt.zero) return const [];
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
enum IdleAnswer { join, takeBack, notNow }

/// A completed choice: the pool to join, or the one stake to take back.
class IdleChoice {
  const IdleChoice.join(String this.pool)
      : answer = IdleAnswer.join,
        stake = null;
  const IdleChoice.takeBack(core.StakeEntry this.stake)
      : answer = IdleAnswer.takeBack,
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
  });
  final String signer;
  final BigInt weight;
  final double? reliability;
  final bool eligible;
  final bool declared;
  final String payout;
  final int delegators;
}

/// How many pools the question offers.
const kIdlePoolsOffered = 3;

/// The pools to offer, by one rule every Sequentia wallet uses: a pool whose payout policy is in
/// force (it declared one) and that is producing blocks; those producing their share (the board's
/// reliability of 0.9 or more) first, then the others producing at all; the smallest first within
/// each. At most [kIdlePoolsOffered].
List<PoolChoice> offeredPools(Iterable<PoolChoice> pools) {
  final open = [
    for (final p in pools)
      if (p.declared && p.eligible && (p.reliability ?? 0) > 0) p,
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
        ),
  ];
}

/// Everything the question needs, every part of it read.
class IdleReading {
  const IdleReading({
    required this.stakes,
    required this.delegated,
    required this.waitingJoin,
    required this.pools,
    required this.networkWeight,
    this.tip,
    this.blockSeconds = 60,
  });
  final List<core.StakeEntry> stakes;
  final bool delegated;
  final BigInt waitingJoin;
  final List<PoolChoice> pools;
  final BigInt networkWeight;
  final int? tip;
  final int blockSeconds;
}

/// A lookup the question needed did not answer.
class IdleUnread implements Exception {
  IdleUnread(this.what);
  final String what;
  @override
  String toString() => 'could not read $what';
}

/// Read what the question needs from its parts. Every part must answer: the board, the stakes,
/// the waiting join, and the delegation, which is probed under this device's signers and every
/// signer on the board (a membership moved by another device is found only by its signer). Any
/// part that throws makes the whole reading fail.
Future<IdleReading> readIdle({
  required Future<dynamic> Function() board,
  required Future<({List<core.StakeEntry> stakes, BigInt waitingJoin})> Function() holdings,
  required Future<List<String>> Function() hints,
  required Future<core.DelegationRecord?> Function(List<String> probes) delegation,
  Future<int?> Function()? tip,
}) async {
  final b = await board();
  final pools = poolChoicesFrom(b);
  final h = await holdings();
  final d = await delegation({...await hints(), for (final p in pools) p.signer}.toList());
  int? t;
  try {
    t = tip == null ? null : await tip();
  } catch (_) {
    t = null; // the tip only dates a height lock; without it the line says "Locked"
  }
  return IdleReading(
    stakes: h.stakes,
    delegated: d != null,
    waitingJoin: h.waitingJoin,
    pools: pools,
    networkWeight: b is Map ? BigInt.tryParse('${b['network_weight']}') ?? BigInt.zero : BigInt.zero,
    tip: t,
    blockSeconds: b is Map ? (b['block_seconds'] as num?)?.toInt() ?? 60 : 60,
  );
}

/// [readIdle] from the node: the pool board, the stakes (read afresh), the delegation.
Future<IdleReading> readIdleLive(String mnemonic) => readIdle(
      board: () async {
        final r = await http.get(Uri.parse(Backend.pools)).timeout(const Duration(seconds: 20));
        if (r.statusCode != 200) throw IdleUnread('the pool board');
        return jsonDecode(r.body);
      },
      holdings: () async {
        final h = StakeHoldings.instance;
        await h.refresh(mnemonic, force: true, readDelegation: false);
        if (h.error != null || h.readAt == null) throw IdleUnread('your stakes');
        return (stakes: h.stakes, waitingJoin: h.waitingJoin);
      },
      hints: () async {
        final p = await SharedPreferences.getInstance();
        return p.getStringList(StakeHoldings.hintKey) ?? const <String>[];
      },
      delegation: (probes) =>
          core.findDelegation(mnemonic: mnemonic, esploraUrl: Backend.esplora, probeSigners: probes),
      tip: () async {
        final r = await http
            .get(Uri.parse('${Backend.esplora}/blocks/tip/height'), headers: Backend.authHeaders)
            .timeout(const Duration(seconds: 15));
        return r.statusCode == 200 ? int.tryParse(r.body.trim()) : null;
      },
    );

/// What a run of the question came to.
enum IdleOutcome { notAsked, unread, nothingIdle, dismissed, notDone, joined, tookBack, putOff }

/// The question about stakes in no pool, from reading to remembering. [canAsk] says whether the
/// wallet is unlocked and the asking screen is in front; it is checked before reading and again
/// before asking. [ask] returns null when the question is dismissed (a tap outside it, Back):
/// nothing is remembered and it may come back at the next opening. A join marks every idle stake
/// answered once it is sent; a take-back marks the one stake taken back; "Not now" marks them all.
class IdleFlow {
  IdleFlow({
    required this.read,
    required this.store,
    required this.canAsk,
    required this.ask,
    required this.join,
    required this.takeBack,
  });
  final Future<IdleReading> Function() read;
  final IdleAnswers store;
  final bool Function() canAsk;
  final Future<IdleChoice?> Function(List<core.StakeEntry> idle, List<PoolChoice> offered, IdleReading reading) ask;
  final Future<bool> Function(String pool) join;
  final Future<bool> Function(core.StakeEntry stake) takeBack;

  /// Run once. With [already], a choice made before (at start-up), it is carried out without
  /// asking again, once a fresh reading still shows the stakes idle.
  Future<IdleOutcome> run({IdleChoice? already}) async {
    if (!canAsk()) return IdleOutcome.notAsked;
    final IdleReading r;
    try {
      r = await read();
    } catch (_) {
      return IdleOutcome.unread;
    }
    final idle = idleStakes(r.stakes,
        delegated: r.delegated, waitingJoin: r.waitingJoin, answered: already != null ? const [] : store.read());
    if (idle.isEmpty) return IdleOutcome.nothingIdle;
    if (!canAsk()) return IdleOutcome.notAsked;
    final c = already ?? await ask(idle, offeredPools(r.pools), r);
    if (c == null) return IdleOutcome.dismissed;
    switch (c.answer) {
      case IdleAnswer.join:
        final pool = c.pool;
        if (pool == null || !await join(pool)) return IdleOutcome.notDone;
        await markAnswered(store, idle);
        return IdleOutcome.joined;
      case IdleAnswer.takeBack:
        final s = c.stake;
        if (s == null || s.state != 'unbondable' || !idle.any((x) => stakeId(x) == stakeId(s))) {
          return IdleOutcome.notDone;
        }
        if (!await takeBack(s)) return IdleOutcome.notDone;
        await markAnswered(store, [s]);
        return IdleOutcome.tookBack;
      case IdleAnswer.notNow:
        await markAnswered(store, idle);
        return IdleOutcome.putOff;
    }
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
