import 'restricted_trade.dart';
import 'user_trade.dart';
import 'user_trade_btc.dart' show refusalFields;

/// Wallet boundary: quotes are read-only; ensure/take are called only after confirmation.
abstract class RestrictedHost {
  bool get supportsGated => true;
  int walletGeneration() => 0;
  Future<bool> available();
  Future<List<String>> offered(String pay) async => [];
  bool isRestricted(String asset);
  String name(String asset);
  Future<List<Map<String, dynamic>>> book(String pay, String receive);
  Future<List<String>> sellers(String asset, {required bool sell});
  Future<RestrictedCard?> eligible(String asset, BigInt atoms);
  Future<BigInt> held(String asset);
  Future<BigInt> onItsWay(String asset) async => BigInt.zero;
  Future<String?> feeAsset(String pay, String receive);
  Future<BigInt> fee(String asset);
  Future<Map<String, dynamic>?> moveQuote(
    List<Map<String, dynamic>> needs,
  ) async => null;
  Future<void> ensure(
    List<Map<String, dynamic>> needs, {
    int? walletGeneration,
  });
  Future<String> take(
    RestrictedChoice choice,
    Future<void> Function(String, List<Map<String, dynamic>>) onTxid, {
    int? walletGeneration,
  });
  Future<String> status(String txid);
  Future<bool> cancelled(String txid, Map rec) async => false;
  Future<bool> moving() async => false;
  Future<bool> movingFor(Map rec) async => false;
  Future<String> address();
  Future<bool> unspent(Map outpoint);
}

class RestrictedChoice {
  RestrictedChoice(
    this.entry,
    this.give,
    this.receive,
    this.feeAsset,
    this.fee,
  );
  final RestrictedEntry entry;
  final BigInt give, receive, fee;
  final String feeAsset;
  List<Map<String, dynamic>>? only;
}

Future<QuoteResult?> restrictedQuote(
  RestrictedHost? host, {
  required String pay,
  required String receive,
  required BigInt amount,
  BigInt? arriving,
  bool priceMove = false,
}) async {
  if (host == null ||
      (!host.isRestricted(pay) && !host.isRestricted(receive))) {
    return null;
  }
  if (!await host.available()) {
    return QuoteResult.no(
      'unavailable',
      card: const RestrictedCard(
        'Trading is unavailable right now. Try again later.',
      ),
    );
  }
  if (amount <= BigInt.zero) return QuoteResult.no('too-small');
  final rPay = host.isRestricted(pay), rGet = host.isRestricted(receive);
  if (rGet) {
    final card = await host.eligible(receive, BigInt.one);
    if (card != null) return QuoteResult.no('approval', card: card);
  }
  if (pay == kUserBtc || receive == kUserBtc) {
    final asset = rGet ? receive : pay;
    final vias = await host.sellers(asset, sell: !rGet);
    return QuoteResult.no(
      'btc-route',
      card: RestrictedCard(
        vias.isEmpty
            ? 'No one is ${rGet ? 'selling' : 'buying'} ${host.name(asset)} right now. Check back later.'
            : '${host.name(asset)} is ${rGet ? 'bought with' : 'sold for'} ${vias.map(host.name).join(' or ')}. Choose ${rGet ? 'one to pay with' : 'what to get'}.',
        choices: vias,
        side: rGet ? 'pay' : 'get',
      ),
    );
  }
  final entries = restrictedEntries(
    await host.book(pay, receive),
    payAsset: pay,
    receiveAsset: receive,
    supportsGated: host.supportsGated,
  );
  if (entries.isEmpty) {
    return QuoteResult.no(
      'not-offered',
      card: RestrictedCard(
        'No one is ${rGet ? 'selling ${host.name(receive)}' : 'buying ${host.name(pay)}'} right now. Check back later.',
      ),
    );
  }
  final sized = <({RestrictedEntry e, BigInt give, BigInt get})>[];
  for (final e in entries) {
    if (e.whole) {
      if (e.rateNum <= amount) {
        sized.add((e: e, give: e.rateNum, get: e.rateDen));
      }
    } else {
      var get = amount * e.rateDen ~/ e.rateNum;
      if (get > e.maxReceive) get = e.maxReceive;
      if (get < e.maxReceive && e.maxReceive - get < e.minReceive) {
        get = e.maxReceive - e.minReceive;
      }
      if (get >= e.minReceive) {
        sized.add((
          e: e,
          give: (get * e.rateNum + e.rateDen - BigInt.one) ~/ e.rateDen,
          get: get,
        ));
      }
    }
  }
  if (sized.isEmpty) return QuoteResult.no('too-small');
  sized.sort((a, b) => (b.get * a.give).compareTo(a.get * b.give));
  final best = sized.first;
  final fa = await host.feeAsset(pay, receive);
  if (fa == null || host.isRestricted(fa)) return QuoteResult.no('no-funds');
  final fee = await host.fee(fa);
  if (fee < BigInt.zero) return QuoteResult.no('unavailable');
  final need = best.give + (fa == pay ? fee : BigInt.zero);
  Future<QuoteResult?> short(String a, BigInt n) async {
    final held =
        await host.held(a) + (a == pay ? arriving ?? BigInt.zero : BigInt.zero);
    if (held >= n) return null;
    return QuoteResult.no(
      held + await host.onItsWay(a) >= n ? 'settle-first' : 'no-funds',
    );
  }

  final s1 = await short(pay, need);
  if (s1 != null) return s1;
  if (fa != pay) {
    final s = await short(fa, fee);
    if (s != null) return s;
  }
  if (rGet) {
    final card = await host.eligible(receive, best.get);
    if (card != null) return QuoteResult.no('approval', card: card);
  }
  final needs = <Map<String, dynamic>>[
    if (!rPay) {'hex': pay, 'atoms': '$need'},
    if (fa != pay) {'hex': fa, 'atoms': '$fee'},
  ];
  Map<String, dynamic>? move;
  if (((arriving ?? BigInt.zero) == BigInt.zero || priceMove) &&
      needs.isNotEmpty) {
    try {
      move = await host.moveQuote([
        for (final n in needs) {...n, if (priceMove) 'quoteOnly': true},
      ]);
    } catch (e) {
      final fields = refusalFields(e);
      return QuoteResult.no(
        fields['kind'] == 'settle_first' ? 'settle-first' : 'no-funds',
        coins: [for (final c in fields['coins'] as List? ?? []) '$c'],
      );
    }
  }
  final fees = <Map<String, dynamic>>[
    {'asset': fa, 'atoms': '$fee'},
  ];
  for (final f in (move?['fees'] as List? ?? []).whereType<Map>()) {
    final n = restrictedBig(f['atoms']);
    if (n <= BigInt.zero) continue;
    final a = '${f['asset']}';
    final s = await short(
      a,
      n +
          (a == pay
              ? need
              : a == fa
              ? fee
              : BigInt.zero),
    );
    if (s != null) return s;
    fees.add({'asset': a, 'atoms': '$n'});
  }
  final rc = RestrictedChoice(best.e, best.give, best.get, fa, fee);
  return QuoteResult.ok(
    Ticket(
      payAsset: pay,
      receiveAsset: receive,
      amountIn: best.give,
      amountOut: best.get,
      fees: fees,
      source: 'restricted',
      minutes: move == null ? null : (move['minutes'] as num).toInt() + 2,
    ),
    Candidate(
      source: 'restricted',
      id: best.e.id,
      entry: BookEntry(
        source: 'restricted',
        id: best.e.id,
        rateNum: best.e.rateNum,
        rateDen: best.e.rateDen,
        minReceive: best.e.minReceive,
        maxReceive: best.e.maxReceive,
        lot: BigInt.one,
        raw: best.e.raw,
      ),
      give: best.give,
      receive: best.get,
      fees: fees,
      restricted: rc,
    ),
  );
}

Future<Map<String, dynamic>> restrictedConfirm(
  RestrictedHost host,
  Candidate choice,
  Map<String, dynamic> rec,
  Future<Map<String, dynamic>> Function(Map<String, dynamic>) put,
  int Function() now,
) async {
  final generation = host.walletGeneration();
  final c = choice.restricted!;
  final t = rec['ticket'] as Map;
  final pay = '${t['payAsset']}';
  rec['entry'] = c.entry.id;
  rec['moveAssets'] = [pay, c.feeAsset];
  rec['movingSince'] = now();
  await put(rec);
  try {
    await host.ensure([
      if (!host.isRestricted(pay) && c.only == null)
        {
          'hex': pay,
          'maxMoveFee':
              '${(t['fees'] as List).whereType<Map>().skip(1).where((f) => f['asset'] == pay).fold<BigInt>(BigInt.zero, (s, f) => s + restrictedBig(f['atoms']))}',
          'atoms': '${c.give + (c.feeAsset == pay ? c.fee : BigInt.zero)}',
        },
      if (c.feeAsset != pay)
        {
          'hex': c.feeAsset,
          'atoms': '${c.fee}',
          'maxMoveFee':
              '${(t['fees'] as List).whereType<Map>().skip(1).where((f) => f['asset'] == c.feeAsset).fold<BigInt>(BigInt.zero, (s, f) => s + restrictedBig(f['atoms']))}',
        },
    ], walletGeneration: generation);
    rec.remove('movingSince');
    await put(rec);
    if (host.walletGeneration() != generation) {
      throw StateError('Wallet changed. Try this trade again.');
    }
    final txid = await host.take(c, (txid, inputs) async {
      rec['txid'] = txid;
      rec['ownInputs'] = inputs;
      rec['uncertain'] = true;
      await put(rec); // A failed durable write must prevent broadcast.
    }, walletGeneration: generation);
    rec['txid'] = txid;
    rec['state'] = 'sent';
    rec['sentAt'] = now();
  } catch (e) {
    rec['error'] = '$e';
    rec['state'] = rec['txid'] == null ? 'failed' : 'sent';
  } finally {
    rec.remove('movingSince');
  }
  return put(rec);
}

const restrictedMoveMostMs = 50 * 60 * 1000;

Future<Map<String, dynamic>> restrictedAdvance(
  RestrictedHost host,
  Map<String, dynamic> rec,
  Future<Map<String, dynamic>> Function(Map<String, dynamic>) put,
  int Function() now,
) async {
  if (rec['txid'] == null &&
      rec['movingSince'] is num &&
      now() - (rec['movingSince'] as num) < restrictedMoveMostMs) {
    try {
      if (await host.movingFor(rec)) return rec;
    } catch (_) {
      return rec;
    }
  }
  if (rec['txid'] == null) {
    rec['state'] = 'failed';
    rec['error'] = 'The trade was not sent.';
    return put(rec);
  }
  if ((rec['chainNextCheck'] as num? ?? 0) > now()) return rec;
  void backoff() {
    final tries = ((rec['chainRetries'] as num?)?.toInt() ?? 0) + 1;
    rec['chainRetries'] = tries;
    rec['chainNextCheck'] = now() + (tries > 6 ? 60000 : 1000 * (1 << tries));
  }

  String status;
  try {
    status = await host.status('${rec['txid']}');
  } catch (_) {
    backoff();
    return put(rec);
  }
  rec['chainState'] = status;
  if (status == 'final' || status == 'confirmed') {
    rec['state'] = 'settled';
    rec['settledAt'] = now();
    rec['chainFinal'] = true;
  } else if (status == 'unknown') {
    backoff();
    bool cancelled = false;
    try {
      cancelled = await host.cancelled('${rec['txid']}', rec);
    } catch (_) {}
    if (cancelled) {
      rec['state'] = 'returned';
      rec['returnedAt'] = now();
    }
  } else {
    rec.remove('chainNextCheck');
    rec.remove('chainRetries');
  }
  return put(rec);
}
