// properties.dart: what the value rule is judged by, for every state the model of the released app leaves.
//
// THE ORACLE: the import's live set equals what the released app's own next start would make live
// (ReleasedPhone.nextStart, healthy or fallback as that phone's start is), store by store: node settings, the
// phrase, the app lock, the leaf values, the site keys, the reference currency, every trade list's records,
// and every other record store's records. The one exception: two different valid phrases wait for the
// person's pick, the readable one marked as the one used last. The store names are the model's own
// (Released, spelled from the released code), never the rule's.
//
// And one stated departure (ambra#300): a value held twice. Where E opens and E and R both hold a copy of a
// setting or a record list that reads (the node settings, the app lock, the leaf values, the site keys, the
// reference currency, every trade list and its earlier single record, every other record store), and the two
// differ, E's copy is what every read of the released start takes, before the move or after it, as if the
// move had never reached R's (ReleasedPhone.nextStart's `reading`). The node settings go as one group: one of
// them held twice, every one of them reads E's. The app lock is on where the two copies differ and either says
// on. The phrase is not in it: two different phrases wait for the pick.
//
// And beside it:
// 1. Nothing the phone still held is lost: every record and value in E, R or a plain file is in the
//    result, live, found again, kept beside, or unread.
// 2. Nothing found again occupies a slot: no found-again record has a live id.
// 3. The phrase is never dropped: every phrase in E or R is live, to be picked, kept beside, or unread.
// 4. The person is told an earlier entry was found (Notice.earlierEntryKept) exactly when a value is held
//    twice; the copy of each that is not live (R's; the app lock's that does not say on) is kept whole as an
//    earlier entry, under its store's name (a trade list's earlier single record under its list's), and no
//    other kept value is one.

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

/// The settings and record lists the departure holds for: all of them but the phrase. Spelled as the released
/// code spells them (Released), never as the rule does.
bool _encryptedFirst(String n) =>
    Released.node.contains(n) ||
    (Released.espSingles.contains(n) && n != Released.phrase) ||
    n.startsWith(Released.sitesPrefix) ||
    n == Released.refCurrency ||
    recordStores.values.any((names) => names.contains(n));

/// The store a name's copy is kept under: a record list's for its records and its earlier single record.
String _storeOf(String n) => recordStores.entries.where((x) => x.value.contains(n)).map((x) => x.key).firstOrNull ?? n;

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
  final bad = phone.r.bad;
  final nodeBad = Released.node.any(bad.contains);
  // ambra#300: the values held twice, and the released start reading E's copy of each wherever it reads it.
  final twice = {
    if (!phone.broken)
      for (final n in phone.e.keys)
        if (_encryptedFirst(n) && phone.r[n] != null && !bad.contains(n) && phone.r[n] != phone.e[n]) n,
  };
  final start = phone.nextStart(reading: {
    for (final n in twice) n: phone.e[n],
    if (!nodeBad && Released.node.any(twice.contains))
      for (final n in Released.node) n: phone.e[n],
  });

  // ---- the oracle ---------------------------------------------------------------------------------
  // THE THREE STATED DEPARTURES from the released start (§1.6, §8.13), where a readable entry is there and
  // does not decrypt: the phrase does not open, the app lock stays on, and the node settings make no node
  // live (a marker says so). Nothing older and no default over those three.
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
    final onTwice = twice.contains(n) && (phone.e[n] == '1' || phone.r[n] == '1');
    final want = n == Released.lock && (bad.contains(n) || onTwice) ? '1' : start.espValues[n];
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

  // ---- 4. a value held twice: its other copy kept whole as an earlier entry, and the person told ---
  for (final n in twice) {
    final aside = n == Released.lock && phone.r[n] == '1' ? phone.e[n]! : phone.r[n]!;
    if (!out.keptBeside.any((k) => k.earlier && k.store == _storeOf(n) && k.value == aside && k.id == null)) {
      fails.add('4 $n is held twice: its copy not live is not kept as an earlier entry');
    }
  }
  final wantEarlier = {for (final n in twice) _storeOf(n)};
  if (out.earlierEntries.length != wantEarlier.length || !out.earlierEntries.containsAll(wantEarlier)) {
    fails.add('4 earlier entries ${out.earlierEntries} != the values held twice $wantEarlier');
  }
  if (twice.isNotEmpty != out.notices.contains(Notice.earlierEntryKept)) {
    fails.add('4 the earlier-entry notice ${out.notices.contains(Notice.earlierEntryKept) ? 'given' : 'missing'} where '
        '${twice.isNotEmpty ? 'a value is held twice' : 'no value is held twice'}');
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
