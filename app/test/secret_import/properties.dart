// properties.dart: what the value rule is judged by, for every state the model of the released app leaves.
//
// THE ORACLE: the import's live set equals what the released app's own next start would make live
// (ReleasedPhone.nextStart, healthy or fallback as that phone's start is), store by store: node settings, the
// phrase, the app lock, the leaf values, the site keys, the reference currency, every trade list's records,
// and every other record store's records. The one exception: two different valid phrases wait for the
// person's pick, the readable one marked as the one used last. The store names are the model's own
// (Released, spelled from the released code), never the rule's.
//
// And beside it:
// 1. Nothing the phone still held is lost: every record and value in E, R or a plain file is in the
//    result, live, found again, kept beside, or unread.
// 2. Nothing found again occupies a slot: no found-again record has a live id.
// 3. The phrase is never dropped: every phrase in E or R is live, to be picked, kept beside, or unread.

import 'dart:convert';

import 'package:ambra/src/data/secret_import/phrase_check.dart';
import 'package:ambra/src/data/secret_import/value_rule.dart';

import 'released_phone.dart';

/// The stores that hold records, each with the names its records can come from.
final recordStores = <String, List<String>>{
  for (final e in Released.lists.entries) e.key: [e.key, e.value],
  for (final s in Released.recordStores) s: [s],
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

/// The failures of [out] for [phone]; empty when the oracle and every property hold.
List<String> propertyFailures(ReleasedPhone phone, ImportResult out) {
  final fails = <String>[];
  final start = phone.nextStart();

  // ---- the oracle ---------------------------------------------------------------------------------
  // THE STATED DEPARTURES from the released start, where a readable entry is there and does not decrypt:
  // the phrase does not open, the app lock stays on, the node settings make no node live (a marker says
  // so), a leaf value or a site key is not made live. Nothing older and no default over it.
  final bad = phone.r.bad;
  final nodeBad = Released.node.any(bad.contains);
  final wantNode = nodeBad ? <String, String>{} : start.node;
  final node = {for (final n in Released.node) if (out.current[n] != null) n: out.current[n]!};
  if (jsonEncode(node) != jsonEncode(wantNode)) fails.add('O node settings ${jsonEncode(node)} != ${jsonEncode(wantNode)}');
  if (nodeBad != (out.current['ambra.node.unread'] == '1')) fails.add('O the node marker ${out.current['ambra.node.unread']} where a node entry is${nodeBad ? '' : ' not'} unreadable');

  final e = phone.broken ? null : phone.e[Released.phrase];
  final r = bad.contains(Released.phrase) ? null : phone.r[Released.phrase];
  final validE = e != null && isValidPhrase(e) ? e.trim() : null, validR = r != null && isValidPhrase(r) ? r.trim() : null;
  if (bad.contains(Released.phrase)) {
    if (out.current[Released.phrase] != null || out.phraseChoices.isNotEmpty) fails.add('O a phrase opens while the readable one does not decrypt');
  } else if (validE != null && validR != null && validE != validR) {
    if (out.current[Released.phrase] != null) fails.add('O a phrase opened while two wait for the pick');
    final opened = start.espValues[Released.phrase]?.trim();
    final last = out.phraseChoices.where((c) => c.usedLast).map((c) => c.phrase).toList();
    if (out.phraseChoices.length != 2 || last.length != 1 || last.single != opened) fails.add('O the pick does not offer both, the one the released start opens as used last');
  } else {
    final want = start.espValues[Released.phrase];
    final wantValid = want != null && isValidPhrase(want) ? want.trim() : null;
    if (out.current[Released.phrase] != wantValid) fails.add('O phrase ${out.current[Released.phrase]} != the released start\'s $wantValid');
  }

  final espNames = {
    ...Released.espSingles.where((n) => n != Released.phrase),
    ...{...phone.e.keys, ...phone.r.keys}.where((k) => k.startsWith(Released.sitesPrefix)),
  };
  for (final n in {...espNames, ...bad.where((k) => k.startsWith(Released.sitesPrefix) || Released.espSingles.contains(k))}) {
    if (n == Released.phrase) continue;
    final want = bad.contains(n) ? (n == Released.lock ? '1' : null) : start.espValues[n];
    if (out.current[n] != want) fails.add('O $n ${out.current[n]} != $want');
  }
  if (out.current[Released.refCurrency] != start.refCurrency) {
    fails.add('O reference currency ${out.current[Released.refCurrency]} != the released start\'s ${start.refCurrency}');
  }

  for (final store in recordStores.keys) {
    final live = {for (final x in out.liveRecords(store)) _canon(x)};
    final want = start.lists[store] ?? start.records[store] ?? const <String>{};
    for (final x in live.difference(want)) {
      fails.add('O live but not by the released start: $store ${recordId(store, jsonDecode(x) as Map<String, dynamic>)}');
    }
    for (final x in want.difference(live)) {
      fails.add('O the released start resumes it, the import does not: $store ${recordId(store, jsonDecode(x) as Map<String, dynamic>)}');
    }
  }

  // ---- 1. nothing lost ----------------------------------------------------------------------------
  final held = <(String, String, Source)>[];
  phone.e.forEach((k, v) => held.add((k, v, Source.encrypted)));
  phone.r.forEach((k, v) => held.add((k, v, Source.readable)));
  phone.m.forEach((k, v) => held.add((k, v, Source.plainFile)));
  final everyValue = {
    ...out.current.values,
    for (final k in out.keptBeside) k.value,
    for (final c in out.phraseChoices) c.phrase,
    for (final u in out.unread) u.raw,
  };
  for (final (name, value, src) in held) {
    if (src == Source.readable && bad.contains(name)) {
      if (!out.unread.any((u) => u.raw == 'enc:$value')) fails.add('1 lost: $name, which does not decrypt');
      continue;
    }
    if (phone.broken && src == Source.encrypted) {
      if (!out.unread.any((u) => u.raw == value)) fails.add('1 lost: $name from the encrypted part, which does not open');
      continue;
    }
    final store = recordStores.entries.where((e) => e.value.contains(name)).map((e) => e.key).firstOrNull;
    if (store != null && _decodes(value)) {
      final kept = {
        for (final x in out.liveRecords(store)) _canon(x),
        for (final k in [...out.foundAgain, ...out.keptBeside])
          if (k.store == store) k.value,
      };
      for (final x in decodeRecords(value)) {
        if (!kept.contains(_canon(x))) fails.add('1 lost: $store record ${recordId(store, x)} from ${src.name}');
      }
    } else if (!everyValue.contains(value) && !everyValue.contains(value.trim())) {
      fails.add('1 lost: $name from ${src.name}');
    }
  }

  // ---- 2. found again never occupies a slot -------------------------------------------------------
  for (final store in recordStores.keys) {
    final live = out.liveIds(store);
    for (final f in out.foundAgain.where((f) => f.store == store)) {
      if (live.contains(f.id)) fails.add('2 found again but live: $store ${f.id}');
    }
  }

  // ---- 3. the phrase is never dropped -------------------------------------------------------------
  for (final p in [if (phone.broken) phone.e[Released.phrase] else e, phone.r[Released.phrase]]) {
    if (p == null || p.isEmpty) continue;
    if (!out.phrases.contains(p.trim()) && !out.unread.any((u) => u.raw == p || u.raw == 'enc:$p')) fails.add('3 a phrase was dropped');
  }

  // Every kept value has a name of its own.
  final names = [for (final k in [...out.foundAgain, ...out.keptBeside]) k.name];
  if (names.toSet().length != names.length) fails.add('names: two kept values share a name');

  return fails;
}
