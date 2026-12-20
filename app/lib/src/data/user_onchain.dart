/// Read-only routing and bounded bring-in execution for default-mode payments.
/// Amounts are integer atoms throughout; the wallet library owns fee calculation.
library;

class ChainMoney {
  const ChainMoney({
    required this.atoms,
    required this.movable,
    required this.margin,
    this.minutes = 5,
    this.blocks,
    this.minimum,
    this.stays,
  });
  final BigInt atoms, movable, margin;
  final BigInt? minimum;
  final int minutes;
  final int? blocks;
  final String? stays;
}

class BringPlan {
  const BringPlan({
    required this.want,
    required this.margin,
    required this.minutes,
  });
  final BigInt want, margin;
  final int minutes;
}

BringPlan? bringPlan({
  required BigInt amount,
  required BigInt tree,
  required ChainMoney chain,
}) {
  if (amount <= BigInt.zero ||
      tree >= amount ||
      chain.stays != null ||
      chain.margin < BigInt.zero ||
      tree + chain.movable < amount + chain.margin) {
    return null;
  }
  final missing = amount + chain.margin - tree;
  final minimum = (chain.minimum ?? BigInt.zero) + chain.margin;
  final want = missing > minimum ? missing : minimum;
  if (want > chain.movable) return null;
  return BringPlan(want: want, margin: chain.margin, minutes: chain.minutes);
}

String codeRoute({
  required BigInt amount,
  required BigInt tree,
  required BigInt chain,
  required BigInt movable,
  required BigInt margin,
  BigInt? moveMargin,
  BigInt? minimum,
  BigInt? onItsWay,
  bool address = false,
}) {
  final available = tree + (onItsWay ?? BigInt.zero);
  if (available >= amount) return 'tree';
  if (address && chain >= amount + margin) return 'chain';
  if (bringPlan(amount: amount, tree: available, chain: ChainMoney(
      atoms: chain, movable: movable, margin: moveMargin ?? margin, minimum: minimum)) != null) {
    return 'bring-in';
  }
  return 'tree';
}

/// The same available sources as codeRoute, with their fee reserves deducted.
BigInt codeMost({
  required BigInt tree,
  required BigInt chain,
  required BigInt movable,
  required BigInt margin,
  BigInt? moveMargin,
  BigInt? minimum,
  BigInt? onItsWay,
  bool address = false,
}) {
  final inTree = tree + (onItsWay ?? BigInt.zero);
  final fromChain = address ? chain - margin : BigInt.zero;
  final together = movable > BigInt.zero && movable >= (minimum ?? BigInt.zero) + (moveMargin ?? margin) ? inTree + movable - (moveMargin ?? margin) : BigInt.zero;
  return [BigInt.zero, inTree, fromChain, together].reduce((a, b) => a > b ? a : b);
}

class BringRefusal implements Exception {
  const BringRefusal(this.reason);
  final String reason;
  @override
  String toString() => reason;
}

class BringLate extends BringRefusal {
  const BringLate() : super('late');
}

class BringFeeMoved extends BringRefusal {
  const BringFeeMoved(this.fee) : super('fee-moved');
  final BigInt fee;
}

/// Quotes the exact move before signing, checkpoints its fee, then submits once.
/// A changed wallet is checked after every await and immediately before submission.
Future<BigInt> bringIn({
  required String asset,
  required BigInt amount,
  required BigInt bound,
  BigInt? minimum,
  required Future<dynamic> Function(String, Map<String, dynamic>) run,
  required bool Function() current,
  required Future<void> Function(BigInt) prepared,
}) async {
  void check() {
    if (!current()) throw const BringRefusal('wallet-changed');
  }

  check();
  if (amount <= BigInt.zero || bound < BigInt.zero) {
    throw const BringRefusal('too-small');
  }
  final args = <String, dynamic>{
    'asset': asset,
    'amount': '$amount',
    'fee_asset': asset,
  };
  final initial = await run('board_quote', {...args, 'amount': '${minimum ?? BigInt.one}'});
  check();
  final initialFee = initial is Map ? initial['fee'] : null;
  var reserve = initialFee is Map
      ? BigInt.tryParse('${initialFee['amount']}')
      : null;
  if (reserve == null ||
      reserve < BigInt.zero ||
      reserve > bound ||
      amount <= reserve) {
    throw const BringRefusal('fee-moved');
  }
  for (var attempt = 0; attempt < 4; attempt++) {
    final want = amount - reserve!;
    if (want <= BigInt.zero || want < (minimum ?? BigInt.one)) {
      throw const BringRefusal('too-small');
    }
    args['amount'] = '$want';
    dynamic q;
    try {
      q = await run('board_quote', args);
    } catch (e) {
      check();
      if (!'$e'.contains('needs')) rethrow;
      if (reserve >= bound) throw const BringRefusal('fee-moved');
      final next = reserve * BigInt.two + BigInt.one;
      reserve = next > bound ? bound : next;
      continue;
    }
    check();
    final fee = q is Map ? q['fee'] : null;
    final n = fee is Map ? BigInt.tryParse('${fee['amount']}') : null;
    if (fee is! Map || fee['asset'] != asset || n == null || n < BigInt.zero || n > bound) {
      throw const BringRefusal('fee-moved');
    }
    if (n > reserve) {
      reserve = n;
      continue;
    }
    await prepared(n);
    check();
    await run('board', {...args, 'shown': fee});
    check();
    return n;
  }
  throw const BringRefusal('fee-moved');
}
