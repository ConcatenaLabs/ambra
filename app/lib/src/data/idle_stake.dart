// A stake that makes no blocks: no committee signing key and no pool. It holds no seat and earns
// nothing, so the wallet asks its owner once what to do with it (Sequentia issue #446): join a pool
// (the smallest producing pools first, so the question does not steer weight onto the largest), or
// take it back. It never does either by itself. A phone cannot sign blocks, so signing with the
// stake's own key is not offered here; every stake this wallet lists is one without a committee key
// (the core looks for the staking scripts that carry none).

import 'package:shared_preferences/shared_preferences.dart';

import '../rust/api.dart' as core;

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

/// A pool on the board, as far as the question needs it.
class PoolChoice {
  const PoolChoice({
    required this.signer,
    required this.weight,
    required this.reliability,
    required this.eligible,
    required this.declared,
  });
  final String signer;
  final BigInt weight;
  final double? reliability;
  final bool eligible;
  final bool declared;
}

/// The pools to offer, smallest first among those producing their share (the board's 90%), then
/// the smallest among those producing at all. A pool that makes no blocks, cannot yet, or never
/// declared itself a pool is not offered.
List<PoolChoice> smallestProducingFirst(Iterable<PoolChoice> pools) {
  final open = [
    for (final p in pools)
      if (p.declared && p.eligible && (p.reliability ?? 0) > 0) p,
  ];
  int bySize(PoolChoice a, PoolChoice b) => a.weight.compareTo(b.weight);
  final full = open.where((p) => p.reliability! >= 0.9).toList()..sort(bySize);
  final some = open.where((p) => p.reliability! < 0.9).toList()..sort(bySize);
  return [...full, ...some];
}

/// The pools of the pool board's answer (`/pools`), as the question weighs them.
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
        ),
  ];
}
