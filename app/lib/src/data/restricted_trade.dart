/// Restricted order pricing and approval messages. Amounts stay integral throughout.
library;

import 'dart:convert';

BigInt restrictedBig(Object? v) => BigInt.tryParse('$v') ?? BigInt.zero;
dynamic restrictedField(Map m, String snake, String camel) =>
    m[snake] ?? m[camel];
String reverseAsset(String s) => RegExp(
  '..',
).allMatches(s).map((m) => m[0]!).toList().reversed.join().toLowerCase();

class RestrictedEntry {
  RestrictedEntry({
    required this.id,
    required this.kind,
    required this.raw,
    required this.rateNum,
    required this.rateDen,
    required this.minReceive,
    required this.maxReceive,
    required this.whole,
  });
  final String id, kind;
  final Map<String, dynamic> raw;
  final BigInt rateNum, rateDen, minReceive, maxReceive;
  final bool whole;
}

List<RestrictedEntry> restrictedEntries(
  List<Map<String, dynamic>> offers, {
  required String payAsset,
  required String receiveAsset,
  bool supportsGated = true,
}) {
  final out = <RestrictedEntry>[];
  for (final o in offers) {
    if (o['_verified'] != true) continue;
    final p = o['pair'] as Map? ?? o;
    final a = '${restrictedField(p, 'base_asset', 'baseAsset')}'.toLowerCase();
    final b = '${restrictedField(p, 'quote_asset', 'quoteAsset')}'
        .toLowerCase();
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(b)) continue;
    final value = restrictedBig(
      restrictedField(o, 'base_amount', 'baseAmount'),
    );
    if (o['restricted'] is Map) {
      final sell = '${restrictedField(o, 'trade_dir', 'tradeDir')}'.contains(
        'SELL',
      );
      final price = restrictedBig(
        sell
            ? restrictedField(o, 'want_amount', 'wantAmount')
            : restrictedField(o, 'offer_amount', 'offerAmount'),
      );
      if (value <= BigInt.zero || price <= BigInt.zero) continue;
      if (payAsset != (sell ? b : a) || receiveAsset != (sell ? a : b)) {
        continue;
      }
      out.add(
        RestrictedEntry(
          id: '${restrictedField(o, 'offer_id', 'offerId')}',
          kind: 'dvp',
          raw: o,
          rateNum: sell ? price : value,
          rateDen: sell ? value : price,
          minReceive: sell ? value : price,
          maxReceive: sell ? value : price,
          whole: true,
        ),
      );
    } else {
      if (!supportsGated) continue;
      final g = restrictedField(o, 'gated_order', 'gatedOrder');
      if (g is! Map ||
          reverseAsset('${restrictedField(g, 'asset_a', 'assetA')}') != a ||
          reverseAsset('${restrictedField(g, 'asset_b', 'assetB')}') != b ||
          payAsset != b ||
          receiveAsset != a) {
        continue;
      }
      final num = restrictedBig(restrictedField(g, 'rate_num', 'rateNum'));
      final den = restrictedBig(restrictedField(g, 'rate_den', 'rateDen'));
      final active = restrictedBig(
        (o['_status'] as Map?)?['active_amount'] ?? value,
      );
      final least = restrictedBig(restrictedField(g, 'min_lot', 'minLot'));
      if (num <= BigInt.zero || den <= BigInt.zero || active <= BigInt.zero) {
        continue;
      }
      out.add(
        RestrictedEntry(
          id: '${restrictedField(g, 'covenant_txid', 'covenantTxid')}:${restrictedField(g, 'covenant_vout', 'covenantVout') ?? 0}',
          kind: 'gated',
          raw: o,
          rateNum: num,
          rateDen: den,
          minReceive: least > BigInt.zero ? least : BigInt.one,
          maxReceive: active,
          whole: false,
        ),
      );
    }
  }
  return out;
}

({BigInt filled, BigInt required, BigInt remainder}) gatedFill(
  Map terms,
  BigInt locked,
  BigInt filled,
) {
  final num = restrictedBig(restrictedField(terms, 'rate_num', 'rateNum'));
  final den = restrictedBig(restrictedField(terms, 'rate_den', 'rateDen'));
  final min = restrictedBig(restrictedField(terms, 'min_lot', 'minLot'));
  final rest = locked - filled;
  if (num <= BigInt.zero ||
      den <= BigInt.zero ||
      filled <= BigInt.zero ||
      filled > locked ||
      filled < min ||
      (rest != BigInt.zero && rest < min)) {
    throw StateError(
      'refused: invalid fill or remainder below the order’s least lot',
    );
  }
  return (
    filled: filled,
    required: (filled * num + den - BigInt.one) ~/ den,
    remainder: rest,
  );
}

class RestrictedCard {
  const RestrictedCard(
    this.text, {
    this.reason,
    this.code,
    this.url,
    this.linkText,
    this.choices = const [],
    this.side = 'pay',
  });
  final String text;
  final String? reason, code, url, linkText;
  final List<String> choices;
  final String side;
}

RestrictedCard approvalCard(
  Map eligibility,
  Map asset,
  String? code, {
  int blockSeconds = 60,
  int Function()? now,
}) {
  final ticker = '${asset['ticker']}';
  final why = '${eligibility['code'] ?? ''}';
  const reasons = {
    'frozen': 'This wallet is paused for this asset by its issuer.',
    'category': 'This wallet is not yet approved for this asset.',
    'category_denied':
        'This wallet is not approved for this asset at the moment.',
    'unregistered': 'This wallet is not yet known to this asset’s issuer.',
    'not_whitelisted': 'This wallet is not yet approved for this asset.',
  };
  if (why.isNotEmpty && !reasons.containsKey(why)) {
    String? date;
    final until = RegExp(
      r'(?:until|from) height (\d+)',
    ).firstMatch('${eligibility['reason'] ?? ''}');
    final height = restrictedBig(eligibility['height']).toInt();
    if (until != null && height > 0 && int.parse(until[1]!) > height) {
      final at = DateTime.fromMillisecondsSinceEpoch(
        (now?.call() ?? DateTime.now().millisecondsSinceEpoch) +
            (int.parse(until[1]!) - height) * blockSeconds * 1000,
        isUtc: true,
      );
      const months = [
        'Jan',
        'Feb',
        'Mar',
        'Apr',
        'May',
        'Jun',
        'Jul',
        'Aug',
        'Sep',
        'Oct',
        'Nov',
        'Dec',
      ];
      date =
          '${at.day.toString().padLeft(2, '0')} ${months[at.month - 1]} ${at.year}';
    }
    return RestrictedCard(
      why.startsWith('sender_')
          ? 'The seller cannot sell this asset right now. Try another offer, or come back later.'
          : switch (why) {
              'lockin' =>
                date != null
                    ? '$ticker can change hands from about $date, as its issuer set.'
                    : '$ticker cannot change hands yet: its issuer set a date from which it can.',
              'vesting' =>
                date != null
                    ? 'Part of this $ticker is still vesting, until about $date. Try a smaller amount, or come back then.'
                    : 'Part of this $ticker is still vesting. Try a smaller amount, or come back later.',
              'holder_cap' =>
                '$ticker has as many holders as its issuer allows right now. Come back later.',
              'receive_window' =>
                date != null
                    ? 'This wallet can receive $ticker from about $date, as its issuer set.'
                    : 'This wallet can receive $ticker from a later date, as its issuer set.',
              'limit' =>
                'That is more than this asset allows in one trade: try a smaller amount.',
              'velocity' =>
                'That is more of this asset than can change hands today: try a smaller amount, or come back later.',
              _ =>
                '$ticker’s issuer does not allow this trade right now. Come back later.',
            },
    );
  }
  String? url(Object? u) {
    final uri = Uri.tryParse('$u');
    return uri != null &&
            uri.scheme == 'https' &&
            uri.host.isNotEmpty &&
            uri.userInfo.isEmpty
        ? '$u'
        : null;
  }

  Map? issuer;
  final own = eligibility['onboarding'];
  final entity = asset['entity'];
  final operator = eligibility['operator_onboarding'];
  final domain = '${asset['domain'] ?? ''}';
  if (own is Map && url(own['url']) != null) {
    issuer = own;
  } else if (RegExp(r'^[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$').hasMatch(domain)) {
    issuer = {
      'name': entity is Map ? entity['name'] : null,
      'url': 'https://$domain',
    };
  } else if (entity is Map) {
    issuer = entity;
  } else if (operator is Map && url(operator['url']) != null) {
    issuer = operator;
  }
  final name = '${issuer?['name'] ?? ''}'.trim();
  return RestrictedCard(
    name.isNotEmpty
        ? 'Only holders approved by $name can hold $ticker. Ask them to approve this wallet, then come back to buy.'
        : 'Only approved holders can hold $ticker. Ask its issuer to approve this wallet and give them your approval code.',
    code: code,
    reason: reasons[why],
    url: url(issuer?['url']),
    linkText: 'Open ${name.isEmpty ? '$ticker issuer' : name}’s page',
  );
}

/// The trade checker operates on decoded effects, independently of the signer.
String? checkTrade(Map tx, List<Map> coins, Map side) {
  final ins = (tx['inputs'] as List).cast<Map>();
  final outs = (tx['outputs'] as List).cast<Map>();
  String key(Map c) => '${'${c['txid']}'.toLowerCase()}:${c['vout']}';
  bool ours(Object? s) =>
      s != null &&
      '$s'.isNotEmpty &&
      (side['ours'] as List).any(
        (o) => '$o'.toLowerCase() == '$s'.toLowerCase(),
      );
  if (tx['locktime'] != 0) return 'the trade has a lock time';
  if (ins.length != coins.length) return 'the input coins do not match';
  final offered = {
    for (final c in (side['offered'] as List).cast<Map>()) key(c),
  };
  final into = <String, BigInt>{},
      back = <String, BigInt>{},
      owed = <String, BigInt>{},
      fees = <String, BigInt>{};
  void add(Map<String, BigInt> m, Map c) {
    final a = '${c['asset']}';
    m[a] = (m[a] ?? BigInt.zero) + restrictedBig(c['value']);
  }

  for (final c in (side['offered'] as List).cast<Map>()) {
    add(into, c);
  }
  final seenInputs = <String>{};
  for (var i = 0; i < ins.length; i++) {
    final ti = ins[i];
    if (!seenInputs.add(key(ti))) return 'duplicate input';
    if (ti['sequence'] != 0xffffffff && ti['sequence'] != 0xfffffffe) {
      return 'an input signals replacement or a relative lock';
    }
    if (ti['issuance'] == true ||
        ti['pegin'] == true ||
        key(ti) != key(coins[i])) {
      return 'unexpected input';
    }
    if (offered.remove(key(ti))) continue;
    if ((side['walletOwns'] as Set).contains(key(ti)) ||
        ours(coins[i]['script'])) {
      return 'a coin of ours was not offered';
    }
  }
  if (offered.isNotEmpty) return 'the trade leaves out coins we offered';
  for (final o in outs) {
    if (o['asset'] == null ||
        o['value'] == null ||
        (o['nonce'] != null && o['nonce'] != '')) {
      return 'the trade carries a confidential output';
    }
    if (restrictedBig(o['value']) < BigInt.zero) return 'negative output';
    if (o['script'] == '') {
      add(fees, o);
    } else if (ours(o['script'])) {
      add(back, o);
    }
  }
  final used = <int>{};
  for (final g in (side['gets'] as List).cast<Map>()) {
    if (!ours(g['script'])) return 'the receive script is not ours';
    final i = outs.indexWhere(
      (o) =>
          !used.contains(outs.indexOf(o)) &&
          o['asset'] == g['asset'] &&
          o['script'] == g['script'] &&
          restrictedBig(o['value']) >= restrictedBig(g['value']),
    );
    if (i < 0) return 'the trade does not pay what was agreed';
    used.add(i);
    add(owed, g);
  }
  for (final a in {...into.keys, ...owed.keys}) {
    if ((back[a] ?? BigInt.zero) + restrictedBig((side['gives'] as Map)[a]) <
        (into[a] ?? BigInt.zero) + (owed[a] ?? BigInt.zero)) {
      return 'the trade takes more than agreed';
    }
  }
  if (fees.length != 1) return 'the fee must be in one asset';
  return null;
}

/// Live anchor evidence; an explicit negative verdict always wins.
bool restrictedAnchorFinal(Map evidence, int? depth) {
  final pos = evidence['posfinal'] == null
      ? evidence['poscertified'] == true
      : evidence['posfinal'] == true &&
            (evidence.containsKey('pos_anchor_status')
                    ? evidence['pos_anchor_status']
                    : evidence['anchorstatus']) ==
                'standing' &&
            evidence['unresolvedconflict'] == false &&
            evidence['chain_operational'] == true &&
            (evidence['anchordepth'] == null ||
                evidence['anchordepth'] is int &&
                    (evidence['anchordepth'] as int) >= 0);
  return evidence['ok'] == true &&
      evidence['on_active_chain'] != false &&
      evidence['anchor_height'] != null &&
      evidence['anchor_status'] == 'ok' &&
      pos &&
      (depth == null
          ? evidence['posfinal'] == true
          : depth >= 0 &&
                (depth == 0 ||
                    evidence['anchordepth'] is int &&
                        (evidence['anchordepth'] as int) >= depth));
}

class RestrictedWords {
  static const copyCode = 'Copy your approval code';
  static String choice(String side, String ticker) =>
      '${side == 'pay' ? 'Pay with' : 'Get'} $ticker';
  static String keep(String amount) => 'You also get $amount.';
  static String takes(int minutes) =>
      'Takes about $minutes minutes, as what you pay is first moved to where this trade is made. Keep this page open.';
}

/// Normalize protobuf byte fields before the existing offer verifier sees them.
Map<String, dynamic> normalizeRestrictedOffer(Map<String, dynamic> offer) {
  String hex(Object? v) {
    final text = '$v';
    if (RegExp(r'^[0-9a-fA-F]*$').hasMatch(text) && text.length.isEven) {
      return text.toLowerCase();
    }
    return base64Decode(
      text,
    ).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  final out = Map<String, dynamic>.from(offer);
  for (final name in ['restricted', 'gated_order', 'gatedOrder']) {
    final raw = out[name];
    if (raw is! Map) continue;
    final terms = Map<String, dynamic>.from(raw);
    for (final field in [
      'policy_x',
      'policyX',
      if (name != 'restricted') ...[
        'maker_prog',
        'makerProg',
        'issuer_x',
        'issuerX',
        'maker_enclave_prog',
        'makerEnclaveProg',
      ],
    ]) {
      if (terms[field] != null) terms[field] = hex(terms[field]);
    }
    out[name] = terms;
  }
  return out;
}

/// Verify each relay row independently; a malformed row cannot hide its neighbours.
Future<List<Map<String, dynamic>>> verifiedRestrictedOffers(
  List offers,
  List statuses,
  Future<bool> Function(Map<String, dynamic>) verify,
) async {
  final out = <Map<String, dynamic>>[];
  for (var i = 0; i < offers.length; i++) {
    try {
      final raw = Map<String, dynamic>.from(offers[i] as Map);
      final offer = normalizeRestrictedOffer(raw);
      if (!await verify(offer)) continue;
      out.add({
        ...offer,
        '_relayJson': raw,
        '_verified': true,
        '_status': i < statuses.length ? statuses[i] : null,
      });
    } catch (_) {
      /* An invalid offer is skipped on its own. */
    }
  }
  return out;
}
