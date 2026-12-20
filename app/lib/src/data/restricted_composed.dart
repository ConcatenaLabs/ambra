import 'restricted_engine.dart';
import 'restricted_trade.dart';
import 'user_trade.dart';
import 'user_trade_btc.dart' show refusalFields;

const composedSecondMs = 24 * 3600000;
const composedRetryMs = 60000;
const movePollMs = 10000;

class ComposedChoice {
  ComposedChoice(
    this.first,
    this.firstTicket,
    this.via,
    this.viaAtoms,
    this.moveFee,
    this.secondFee,
    this.secondFeeAsset,
  );
  final Candidate first;
  final Ticket firstTicket;
  final String via, secondFeeAsset;
  final BigInt viaAtoms, moveFee, secondFee;
}

Future<QuoteResult?> composedQuote(
  RestrictedHost host, {
  required String receive,
  required List<String> vias,
  required Future<QuoteResult> Function(String) quoteFirst,
  required void Function(Candidate?) drop,
  required Future<dynamic> Function(String, Map<String, dynamic>) run,
  required int now,
}) async {
  QuoteResult? failure;
  final address = await host.address();
  for (final via in vias) {
    final first = await quoteFirst(via);
    if (!first.ok) {
      failure = first;
      continue;
    }
    var keep = false;
    try {
      final got = first.ticket!.amountOut;
      final mq =
          await run('offboard_quote', {
                'asset': via,
                'value': '$got',
                'expiry': now ~/ 1000 + 400 * 86400,
                'address': address,
              })
              as Map;
      final moved = restrictedBig(mq['amount']);
      if (moved <= BigInt.zero || moved > got) continue;
      final fa = await host.feeAsset(via, receive);
      final fee = fa == via ? await host.fee(via) : BigInt.zero;
      if (moved <= fee) continue;
      final second = await restrictedQuote(
        host,
        pay: via,
        receive: receive,
        amount: moved - fee,
        arriving: moved,
      );
      if (second == null || !second.ok) {
        failure = second ?? failure;
        continue;
      }
      final rc = second.choice!.restricted!;
      final c = ComposedChoice(
        first.choice!,
        first.ticket!,
        via,
        got,
        got - moved,
        rc.fee,
        rc.feeAsset,
      );
      final fees = [
        ...first.ticket!.fees,
        {'asset': via, 'atoms': '${got - moved}'},
        ...second.ticket!.fees,
      ];
      keep = true;
      return QuoteResult.ok(
        Ticket(
          payAsset: kUserBtc,
          receiveAsset: receive,
          amountIn: first.ticket!.amountIn,
          amountOut: second.ticket!.amountOut,
          fees: fees,
          source: 'composed',
          via: via,
          keep: moved - rc.give - (rc.feeAsset == via ? rc.fee : BigInt.zero),
        ),
        Candidate(
          source: 'composed',
          id: first.choice!.id,
          entry: first.choice!.entry,
          give: first.ticket!.amountIn,
          receive: second.ticket!.amountOut,
          fees: fees,
          composed: c,
        ),
      );
    } catch (_) {
      /* Another route may still price every step. */
    } finally {
      if (!keep) drop(first.choice);
    }
  }
  return failure;
}

/// Every open purchase keeps its child records, including an already settled first step.
Set<String> openComposedIds(List<Map<String, dynamic>> records) {
  final open = {
    for (final r in records)
      if (r['source'] == 'composed' && !kEndedStates.contains(r['state']))
        r['id'],
  };
  return {
    for (final r in records)
      if (open.contains(r['id']) || open.contains(r['partOf'])) '${r['id']}',
  };
}

class ComposedEngine {
  ComposedEngine({
    required this.records,
    required this.put,
    required this.run,
    required this.confirm,
    required this.stepCoin,
    required this.now,
  });
  final Future<List<Map<String, dynamic>>> Function() records;
  final Future<Map<String, dynamic>> Function(Map<String, dynamic>) put;
  final Future<dynamic> Function(String, Map<String, dynamic>) run;
  final Future<Map<String, dynamic>> Function(
    Candidate,
    Ticket,
    Map<String, dynamic>,
  )
  confirm;
  final Future<Map<String, dynamic>> Function(Map<String, dynamic>) stepCoin;
  final int Function() now;
}

Future<Map<String, dynamic>> composedAdvance(
  RestrictedHost host,
  Map<String, dynamic> rec,
  ComposedEngine e,
) async {
  final all = await e.records();
  Map<String, dynamic>? step(Object? id) =>
      all.where((r) => r['id'] == id).firstOrNull;
  Future<Map<String, dynamic>> wait(String why, [int ms = composedRetryMs]) {
    rec['viaHeld'] = true;
    rec['why'] = why;
    rec['waitUntil'] = e.now() + ms;
    return e.put(rec);
  }

  Future<Map<String, dynamic>> end(String why) {
    rec['state'] = 'settled';
    rec['settledAt'] = e.now();
    rec['viaHeld'] = true;
    rec['ended'] = 'via';
    rec['endWhy'] = why;
    return e.put(rec);
  }

  if (rec['first'] == null) {
    final one = all.where((r) => r['partOf'] == rec['id']).firstOrNull;
    if (one != null) {
      rec['first'] = one['id'];
    } else if (e.now() - (rec['at'] as int) >= 600000) {
      rec['state'] = 'failed';
    }
    return e.put(rec);
  }
  final one = step(rec['first']);
  if (rec['firstSettledAt'] == null) {
    if (one == null) {
      if (e.now() - (rec['at'] as int) >= composedSecondMs) {
        rec['state'] = 'failed';
        rec['error'] = 'The first step’s record is missing.';
      }
      return e.put(rec);
    }
    if (['returned', 'failed', 'undone'].contains(one['state'])) {
      rec['state'] = 'returned';
      rec['error'] = one['error'];
      return e.put(rec);
    }
    if (one['state'] != 'settled') {
      rec['state'] = one['state'];
      rec['waitBy'] = one['waitBy'];
      rec['waitFirstBy'] = one['waitFirstBy'];
      return e.put(rec);
    }
    rec['firstSettledAt'] = e.now();
    rec['state'] = 'sent';
  }
  final twoId = '${rec['id']}.2';
  final two = step(twoId);
  if (two != null) {
    if (two['state'] == 'settled') {
      rec['state'] = 'settled';
      rec['settledAt'] = e.now();
      rec['viaHeld'] = false;
      return e.put(rec);
    }
    if (!kEndedStates.contains(two['state'])) return e.put(rec);
    if (two['txid'] != null) {
      final tries = (rec['secondTries'] as List? ?? [])
          .whereType<Map>()
          .toList();
      if (!tries.any((t) => t['txid'] == two['txid'])) {
        rec['secondTries'] = [
          ...tries,
          {'txid': two['txid'], 'ticket': two['ticket']},
        ];
        rec['waitUntil'] = e.now() + composedRetryMs;
      }
    }
  }
  if ((rec['waitUntil'] as num? ?? 0) > e.now()) return e.put(rec);
  final past = e.now() - (rec['firstSettledAt'] as int) >= composedSecondMs;
  if (rec['viaOut'] == null) {
    if (rec['move'] == null) {
      if (past) return end('time');
      final found = await e.stepCoin(one ?? {'id': rec['first']});
      if (found['gone'] == true) return end('spent');
      if (found['merged'] == true) return end('merged');
      final coin = found['coin'] as Map?;
      if (coin == null) return wait('its coin is being prepared.');
      final address = await host.address();
      final args = <String, dynamic>{
        'asset': rec['via'],
        'coins': [coin['leaf_id']],
        'address': address,
      };
      Map q;
      try {
        q = await e.run('offboard_quote', args) as Map;
      } catch (err) {
        if (refusalFields(err)['kind'] == 'settle_first') {
          try {
            await e.run('settle_first', {
              'coins': [coin['leaf_id']],
            });
          } catch (_) {}
        }
        return wait('Preparing what the first step bought.');
      }
      if (restrictedBig((q['fee'] as Map?)?['amount']) >
          restrictedBig(rec['moveFee'])) {
        return wait('Moving it costs more than the ticket allowed.');
      }
      // Mark intent durably before moving: after a crash, reconcile by the named coin.
      rec['viaCoin'] = coin['leaf_id'];
      rec['move'] = {
        'coin': coin['leaf_id'],
        'shown': q,
        'amount': '${q['amount']}',
        'address': address,
        'at': e.now(),
      };
      await e.put(rec);
      try {
        final moved = await e.run('offboard', {...args, 'shown': q}) as Map;
        (rec['move'] as Map)['offboard'] = moved['offboard'];
      } catch (_) {
        return wait('Checking the move already requested.', movePollMs);
      }
      rec['waitUntil'] = e.now() + movePollMs;
      return e.put(rec);
    }
    final m = rec['move'] as Map;
    if (past) return end('time');
    try {
      await e.run('sync', {});
    } catch (_) {}
    List moves;
    try {
      moves = (await e.run('offboards', {}) as List?) ?? [];
    } catch (_) {
      return wait('Checking the move already requested.', movePollMs);
    }
    if (m['offboard'] == null) {
      try {
        final coins = (await e.run('coins', {}) as List).whereType<Map>();
        final coin = coins.where((c) => c['leaf_id'] == m['coin']).firstOrNull;
        for (final row in moves.whereType<Map>()) {
          final pid = row['offboard'];
          if (pid != null &&
              (coin?['note'] == 'offboard $pid' ||
                  coin?['spent_by'] == 'participation $pid')) {
            m['offboard'] = pid;
            break;
          }
        }
      } catch (_) {
        return wait('Checking the move already requested.', movePollMs);
      }
    }
    final o = moves
        .whereType<Map>()
        .where((x) => m['offboard'] != null && x['offboard'] == m['offboard'])
        .firstOrNull;
    if (o == null) {
      if (m['offboard'] == null) {
        try {
          final args = <String, dynamic>{
            'asset': rec['via'],
            'coins': [m['coin']],
            'address': m['address'],
          };
          final q =
              m['shown'] as Map? ?? await e.run('offboard_quote', args) as Map;
          if (restrictedBig((q['fee'] as Map?)?['amount']) >
              restrictedBig(rec['moveFee'])) {
            return wait('Moving it costs more than the ticket allowed.');
          }
          final moved = await e.run('offboard', {...args, 'shown': q}) as Map;
          m['offboard'] = moved['offboard'];
        } catch (_) {}
      }
      return wait('Checking the move already requested.', movePollMs);
    }
    m['offboard'] = o['offboard'];
    if (['not_made', 'reclaimed'].contains(o['state'])) {
      rec.remove('move');
      return wait('The move was not made.');
    }
    if (o['state'] != 'paid' || o['txid'] == null || o['vout'] == null) {
      return wait('Moving what the first step bought.', movePollMs);
    }
    rec['viaOut'] = {
      'txid': o['txid'],
      'vout': o['vout'],
      'value': o['amount'] ?? m['amount'],
    };
    await e.put(rec);
  }
  final out = rec['viaOut'] as Map;
  if (!await host.unspent(out)) {
    for (final t in (rec['secondTries'] as List? ?? []).whereType<Map>()) {
      String status;
      try {
        status = await host.status('${t['txid']}');
      } catch (_) {
        return wait('Checking a trade sent earlier.', movePollMs);
      }
      if (status == 'final' || status == 'confirmed') {
        if (two != null) {
          await e.put({
            ...two,
            'txid': t['txid'],
            'ticket': t['ticket'],
            'state': 'settled',
            'settledAt': e.now(),
          });
        }
        rec['state'] = 'settled';
        rec['settledAt'] = e.now();
        rec['viaHeld'] = false;
        rec['landedLate'] = t['txid'];
        return e.put(rec);
      }
      if (status != 'unknown') {
        return wait('A trade sent earlier is on its way.', movePollMs);
      }
    }
    return end('spent');
  }
  if (past) return end('time');
  final value = restrictedBig(out['value']);
  final fee = rec['secondFeeAsset'] == rec['via']
      ? restrictedBig(rec['secondFee'])
      : BigInt.zero;
  final q = await restrictedQuote(
    host,
    pay: '${rec['via']}',
    receive: '${(rec['ticket'] as Map)['receiveAsset']}',
    amount: value - fee,
    arriving: value,
  );
  if (q == null || !q.ok) {
    return wait(q?.card?.text ?? 'No offer at the ticket’s terms.');
  }
  final c = q.choice!.restricted!;
  if (q.ticket!.amountOut <
          restrictedBig((rec['ticket'] as Map)['amountOut']) ||
      c.feeAsset != rec['secondFeeAsset'] ||
      c.fee > restrictedBig(rec['secondFee'])) {
    return wait('No offer at the ticket’s terms.');
  }
  c.only = [
    {'txid': out['txid'], 'vout': out['vout'], 'asset': rec['via']},
  ];
  await e.confirm(q.choice!, q.ticket!, {'id': twoId, 'partOf': rec['id']});
  rec['second'] = twoId;
  rec['waitUntil'] = e.now() + composedRetryMs;
  return e.put(rec);
}

// Holds are removed in finally; no Future survives the operation or a test zone.
final _composedClaims = <String>{};
Future<T?> claimComposed<T>(String id, Future<T> Function() action) async {
  if (!_composedClaims.add(id)) return null;
  try {
    return await action();
  } finally {
    _composedClaims.remove(id);
  }
}
