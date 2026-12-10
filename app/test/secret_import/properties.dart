// properties.dart: the properties that rank a finding against the value rule, judged against what the
// released app meant (ReleasedPhone's truth) and what its files held.
//
// 1. Nothing the phone still held is lost: every record, phrase and value in E, R or a plain file is in
//    the result, current, found again or kept beside. (The app-lock flag is a setting decided by its
//    own property, 6.)
// 2. Nothing the app had deleted is live. (The phrase is judged by 4 instead: a removal of the wallet
//    in a session that could not open the encrypted entries leaves the encrypted phrase, and the
//    released app itself brings it back at its next healthy start; that cannot be told from a phone
//    that simply has its phrase there.)
// 3. Nothing found again occupies a slot or blocks a new trade: no found-again record has a live id,
//    and the cross-chain slot holds only the readable record.
// 4. The phrase is never dropped.
// 5. Live is exactly what the phone says is current: for a trade list, the records its readable entry
//    and its plain file hold alike; for every other record store, the records of its readable entry.
//    Nothing else is live, so nothing else resumes.
// 6. The app lock is on whenever the person's last choice was on.
// 7. No node credential is current unless it was written with the current origin.

import 'dart:convert';

import 'package:ambra/src/data/secret_import/value_rule.dart';

import 'released_phone.dart';

/// The stores that hold records, each with the names its records can come from.
final recordStores = <String, List<String>>{
  for (final e in StoreNames.tradeLists.entries) e.key: [e.key, e.value],
  StoreNames.placedOrders: [StoreNames.placedOrders],
  StoreNames.channelMoves: [StoreNames.channelMoves],
  StoreNames.receipts: [StoreNames.receipts],
  StoreNames.crossChain: [StoreNames.crossChain],
  StoreNames.reverseActive: [StoreNames.reverseActive],
  StoreNames.reverseOrphaned: [StoreNames.reverseOrphaned],
};

String _canon(Map<String, dynamic> r) => jsonEncode(r);

bool _decodes(String raw) {
  try {
    final d = jsonDecode(raw);
    return d is List || d is Map;
  } catch (_) {
    return false;
  }
}

/// The property failures of [out] for [phone]; empty when every property holds.
List<String> propertyFailures(ReleasedPhone phone, ImportResult out) {
  final fails = <String>[];
  final held = <(String, String, Source)>[]; // (name, value, source)
  phone.e.forEach((k, v) => held.add((k, v, Source.encrypted)));
  phone.r.forEach((k, v) => held.add((k, v, Source.readable)));
  phone.m.forEach((k, v) => held.add((k, v, Source.plainFile)));

  // 1. Nothing lost.
  for (final (name, value, src) in held) {
    final store = recordStores.entries.where((e) => e.value.contains(name)).map((e) => e.key).firstOrNull;
    if (store != null) {
      if (!_decodes(value)) {
        if (!out.keptBeside.any((k) => k.value == value) && !out.current.containsValue(value)) {
          fails.add('1 lost: an undecodable $name from ${src.name}');
        }
        continue;
      }
      final kept = {
        for (final r in out.liveRecords(store)) _canon(r),
        for (final k in [...out.foundAgain, ...out.keptBeside])
          if (k.store == store) k.value,
      };
      for (final r in decodeRecords(value)) {
        if (!kept.contains(_canon(r))) fails.add('1 lost: $store record ${recordId(store, r)} from ${src.name}');
      }
    } else if (name == StoreNames.lock) {
      continue;
    } else if (!out.current.containsValue(value) && !out.keptBeside.any((k) => k.value == value)) {
      fails.add('1 lost: $name from ${src.name}');
    }
  }

  // 2. Nothing deleted is live.
  for (final store in recordStores.keys) {
    final gone = phone.deleted[store] ?? const <String>{};
    final live = out.liveIds(store);
    for (final id in gone.intersection(live)) {
      fails.add('2 deleted but live: $store $id');
    }
  }
  if (phone.nodeReset && StoreNames.nodeGroup.any(out.current.containsKey)) {
    fails.add('2 deleted but live: the node settings after a reset');
  }

  // 3. Found again never occupies a slot.
  for (final store in recordStores.keys) {
    final live = out.liveIds(store);
    for (final f in out.foundAgain.where((f) => f.store == store)) {
      if (live.contains(f.id)) fails.add('3 found again but live: $store ${f.id}');
    }
  }
  if (out.current[StoreNames.crossChain] != phone.r[StoreNames.crossChain]) {
    fails.add('3 the cross-chain slot holds a record that is not the readable one');
  }

  // 4. The phrase is never dropped.
  for (final p in [phone.e[StoreNames.phrase], phone.r[StoreNames.phrase]]) {
    if (p != null && p.isNotEmpty && !out.phrases.contains(p)) fails.add('4 a phrase was dropped');
  }

  // 5. Live is exactly what the phone says is current.
  for (final store in recordStores.keys) {
    final inR = {for (final r in decodeRecords(phone.r[store] ?? 'null')) _canon(r)};
    final says = StoreNames.tradeLists.containsKey(store)
        ? inR.intersection({for (final r in decodeRecords(phone.m[store] ?? 'null')) _canon(r)})
        : inR;
    final live = {for (final r in out.liveRecords(store)) _canon(r)};
    for (final x in live.difference(says)) {
      fails.add('5 live without the phone saying so: $store ${recordId(store, jsonDecode(x) as Map<String, dynamic>)}');
    }
    for (final x in says.difference(live)) {
      fails.add('5 current on the phone but not live: $store ${recordId(store, jsonDecode(x) as Map<String, dynamic>)}');
    }
  }

  // 6. The app lock.
  if (phone.lockChoice == true && out.current[StoreNames.lock] != '1') fails.add('6 the app lock is off after the person chose on');

  // 7. Node credentials.
  final origin = out.current[StoreNames.nodeOrigin];
  for (final n in [StoreNames.nodeToken, StoreNames.nodeUser, StoreNames.nodePass]) {
    final v = out.current[n];
    if (v != null && v != '$n-for-$origin') fails.add('7 a node credential current for another origin: $v with $origin');
  }

  return fails;
}

/// An older version made current while the latest version the app wrote is still on the phone: not one
/// of the ranking properties, counted to show the stated limit (design §8.3).
List<String> olderMadeCurrent(ReleasedPhone phone, ImportResult out, String store) {
  final latest = <String, Map<String, dynamic>>{};
  for (final raw in [phone.e[store], phone.r[store], phone.m[store]]) {
    for (final r in decodeRecords(raw ?? 'null')) {
      final id = recordId(store, r);
      final v = (r['v'] as num?)?.toInt() ?? 0;
      if (((latest[id]?['v'] as num?)?.toInt() ?? -1) < v) latest[id] = r;
    }
  }
  return [
    for (final r in out.liveRecords(store))
      if (latest[recordId(store, r)] != null && _canon(latest[recordId(store, r)]!) != _canon(r)) recordId(store, r),
  ];
}
