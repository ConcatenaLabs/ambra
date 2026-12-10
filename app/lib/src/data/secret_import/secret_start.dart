// secret_start.dart: the screen's start on Android (design §6): settle staging, import the earlier storage
// once, build a store on a fresh phone, read the facts, and return the row the person sees. The rows
// themselves are decided by start_rows.dart; the values brought over by value_rule.dart.

import 'dart:convert';

import 'package:ambra_secret_store/ambra_secret_store.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'phrase_check.dart';
import 'start_rows.dart';
import 'value_rule.dart';

/// Names the import writes into the store, beside the live values.
abstract final class ImportNames {
  static const done = 'import.done';
  static const unread = 'import.unread';
  static const choicePrefix = 'phrase.choice.';
  static const keptPrefix = 'kept.';
  static const foundPrefix = 'found.';
  static const keptPhrasePrefix = 'kept.phrase.';
  static const filePrefix = 'import.file.';
  static const notices = 'import.notices';
  static const absorbedPrefix = 'absorbed.';

  /// Whether a value of this name may hold a phrase (a choice, a phrase kept beside).
  static bool mayHoldPhrase(String n) => n.startsWith(choicePrefix) || n.startsWith(keptPhrasePrefix);

  /// The names of the store's own book-keeping: never a record or a value of the app.
  static bool bookKeeping(String n) =>
      n.startsWith('import.') || n.startsWith(keptPrefix) || n.startsWith(foundPrefix) || n.startsWith(choicePrefix) || n.startsWith(absorbedPrefix);
}

/// The wallet marker (W): set when a phrase's write has returned; cleared only by Removing the wallet. It
/// lives in the app's preferences, outside the store, so a store that does not open cannot hide it.
abstract final class WalletMarker {
  static const _key = 'ambra.wallet.marker';
  static Future<bool> isSet() async => (await SharedPreferences.getInstance()).getBool(_key) ?? false;
  static Future<void> set() async => (await SharedPreferences.getInstance()).setBool(_key, true);
  static Future<void> clear() async => (await SharedPreferences.getInstance()).remove(_key);
}

/// Failures that persist across starts, by name. A way out that cannot be undone (Continue without it, Set
/// up again) is offered only after failures in two different boots of this install: each failure is
/// marked with Android's boot count, which only a phone restart raises, and this install's time.
abstract final class FailureLedger {
  static const _boot = MethodChannel('ambra/boot');

  static Future<String?> _mark() async {
    try {
      final m = await _boot.invokeMapMethod<String, Object?>('mark');
      final boots = m?['bootCount'], installed = m?['firstInstall'];
      if (boots is int && boots > 0 && installed is int && installed > 0) return 'i$installed:b$boots';
    } catch (_) {}
    return null;
  }

  static String _key(String name) => 'ambra.storage.failures.$name';

  /// Notes a failure of [name] at this start; returns whether failures in two boots have been seen.
  static Future<bool> failed(String name) async {
    final prefs = await SharedPreferences.getInstance();
    final now = await _mark();
    final marks = [...prefs.getStringList(_key(name)) ?? const <String>[], ?now];
    await prefs.setStringList(_key(name), marks.length > 10 ? marks.sublist(marks.length - 10) : marks);
    return _twoBoots(marks, now);
  }

  static Future<bool> seenInTwoBoots(String name) async =>
      _twoBoots((await SharedPreferences.getInstance()).getStringList(_key(name)) ?? const [], await _mark());

  static bool _twoBoots(List<String> marks, String? now) {
    final here = RegExp(r'^i(\d+):b(\d+)$').firstMatch(now ?? '');
    if (here == null) return false;
    final boots = {
      for (final m in marks.map((x) => RegExp(r'^i(\d+):b(\d+)$').firstMatch(x)))
        if (m != null && m.group(1) == here.group(1) && int.parse(m.group(2)!) <= int.parse(here.group(2)!)) m.group(2),
    };
    return boots.length >= 2;
  }

  static Future<void> cleared(String name) async => (await SharedPreferences.getInstance()).remove(_key(name));
}

/// What the start found and decided.
class StartOutcome {
  StartOutcome(this.row, this.facts, {this.choices = const [], this.importError});
  final StartRow row;
  final StartFacts facts;

  /// Row 12: the phrases to pick from.
  final List<PhraseChoice> choices;

  /// Row 4: why the import did not run.
  final String? importError;
}

/// The values the import writes, from the rule's result.
Map<String, String> importValues(ImportResult r) {
  final out = <String, String>{...r.current};
  if (r.notices.isNotEmpty) out[ImportNames.notices] = jsonEncode([for (final n in r.notices) n.name]);
  for (final k in [...r.keptBeside, ...r.foundAgain]) {
    out[k.name] = jsonEncode({'store': k.store, 'id': k.id, 'from': k.from.name, 'value': k.value});
  }
  for (var i = 0; i < r.phraseChoices.length; i++) {
    final c = r.phraseChoices[i];
    out['${ImportNames.choicePrefix}${i + 1}'] = jsonEncode({'phrase': c.phrase, 'from': c.from.name, 'usedLast': c.usedLast});
  }
  if (r.unread.isNotEmpty) {
    out[ImportNames.unread] = jsonEncode([
      for (final u in r.unread) {'stored': u.storedName, 'raw': u.raw, 'mayBePhrase': u.mayBePhrase, 'why': u.reason},
    ]);
  }
  return out;
}

/// The rule's sources from what the plugin's reader returned.
ImportSources sourcesFrom(Map<String, Object?> read) {
  final e = <String, String>{}, r = <String, String>{};
  for (final v in (read['values'] as List? ?? const [])) {
    final m = (v as Map).cast<String, Object?>();
    ((m['esp'] == true) ? e : r)['${m['name']}'] = '${m['value']}';
  }
  return ImportSources(
    espOpens: read['espOpens'] != false,
    e: e,
    r: r,
    m: {for (final x in ((read['mirrors'] as Map?) ?? const {}).entries) '${x.key}': '${x.value}'},
    unread: [
      for (final u in (read['unread'] as List? ?? const []))
        UnreadEntry('${(u as Map)['stored']}', '${u['raw']}', mayBePhrase: u['mayBePhrase'] == true, reason: '${u['why']}'),
    ],
  );
}

abstract final class SecretStart {
  /// The screen's start, never throwing: a start that throws is row 8, counted in the failure ledger like a
  /// store that does not open, so a failure that repeats after a phone restart offers Set up again.
  static Future<StartOutcome> runSafely({bool continueWithout = false}) async {
    try {
      return await run(continueWithout: continueWithout);
    } catch (e) {
      debugPrint('[store] the start failed: $e');
      final two = await _ledger('store');
      return StartOutcome(
        StartRow(8, {Act.restart, if (two) Act.setUpAgain}),
        const StartFacts(secure: true, store: StoreState.unavailable),
        importError: '$e',
      );
    }
  }

  static Future<bool> _ledger(String name) async {
    try {
      return await FailureLedger.failed(name);
    } catch (_) {
      return false;
    }
  }

  /// The screen's start. [continueWithout]: the person chose Continue without it (or Restore) on row 4.
  static Future<StartOutcome> run({bool continueWithout = false}) async {
    await SecretStore.recoverAtStart();
    String? importError;
    var importFailed = false;
    var retried = false;
    var absorbedOthers = false;
    var row4Noted = false;
    for (var pass = 0; pass < 8; pass++) {
      final read = await _facts(importFailed: importFailed);
      final row = startRow(read.facts);
      debugPrint('[store] pass $pass: row ${row.number}');
      if (row.acts.contains(Act.discardStaging)) {
        await SecretStore.recoverAtStart();
        continue;
      }
      if (row.acts.contains(Act.import)) {
        try {
          await _import(read.plugin!);
          await FailureLedger.cleared('import');
        } catch (e) {
          importFailed = true;
          importError = '$e';
          await FailureLedger.failed('import');
        }
        continue;
      }
      if (row.number == 4 && continueWithout) {
        await _commitUnread(read.plugin);
        continue;
      }
      if (row.acts.contains(Act.buildStore)) {
        await SecretStore.build();
        continue;
      }
      if (row.number == 8 && await FailureLedger.failed('store')) {
        return StartOutcome(startRow(_with(read.facts, store: StoreState.unavailableTwoBoots)), read.facts);
      }
      if (row.number != 8) await FailureLedger.cleared('store');
      // Another store that opens (a lower secure.* or an aside.*) and holds what the current one lacks: its
      // phrases kept, its records found again, its values kept beside; nothing of it deleted (design §5.1).
      if (!absorbedOthers && read.current != null && row.number != 12) {
        absorbedOthers = true;
        if (await _absorbOthers(read.others)) continue;
      }
      // Rows 9 and 13: the unread part is tried again, and plugin files no store has absorbed are read
      // again; what now reads comes in as from a second phone (design §5.1, §5.10).
      if ((row.number == 9 || row.number == 13) && !retried && (read.facts.unread || (read.facts.plugin != PluginFiles.none && !read.facts.pluginAbsorbed))) {
        retried = true;
        if (await _absorbLate(unread: read.facts.unread)) continue;
      }
      // Row 4: a file that does not parse is a failure of the import as much as one that throws.
      if (row.number == 4) {
        var two = await FailureLedger.seenInTwoBoots('import');
        if (!row4Noted && !importFailed) {
          row4Noted = true;
          two = await _ledger('import') || two;
        }
        if (two) return StartOutcome(startRow(_with(read.facts, failedTwoBoots: true)), read.facts, importError: importError ?? 'the earlier storage does not parse');
        return StartOutcome(row, read.facts, importError: importError ?? 'the earlier storage does not parse');
      }
      return StartOutcome(row, read.facts, choices: read.choices, importError: importError);
    }
    throw StateError('the start did not settle');
  }

  static StartFacts _with(StartFacts f, {StoreState? store, bool? failedTwoBoots}) => StartFacts(
        staging: f.staging,
        secure: f.secure,
        aside: f.aside,
        otherHolds: f.otherHolds,
        plugin: f.plugin,
        pluginAbsorbed: f.pluginAbsorbed,
        importFails: f.importFails,
        failedTwoBoots: failedTwoBoots ?? f.failedTwoBoots,
        store: store ?? f.store,
        phrase: f.phrase,
        keptPhrase: f.keptPhrase,
        keptPhraseReads: f.keptPhraseReads,
        unread: f.unread,
        marker: f.marker,
        job: f.job,
      );

  /// The import: what the released start would make live, everything else kept (value_rule.dart).
  static Future<void> _import(Map<String, Object?> plugin) async {
    final result = applyValueRule(sourcesFrom(plugin));
    await SecretStore.importCommit(importValues(result), jsonEncode({'files': plugin['files']}));
    if (result.phraseCurrent) await WalletMarker.set();
  }

  /// Brings in what the earlier storage holds as from a second phone, in ONE commit: a record of a store
  /// with no live copy of it is found again (listed, Resume and Hide); another version of a live record is
  /// kept beside; a leaf value with no live copy becomes live; a phrase is kept (Use the kept phrase, or the
  /// list of kept phrases); every other value is kept beside. Returns whether anything changed. [unread]: the
  /// part that did not read is tried again, from the copies of the files the store keeps.
  static Future<bool> _absorbLate({required bool unread}) async {
    final Map<String, Object?> plugin;
    try {
      final onPhone = await SecretStore.pluginFileCount() > 0;
      final names = await SecretStore.names();
      final kept = names.any((n) => n.startsWith(ImportNames.filePrefix));
      plugin = await SecretStore.readPluginFiles(fromStore: kept && (unread || !onPhone));
    } on SecretStoreException {
      return false; // still does not read: kept, tried again at the next start
    }
    if (plugin['present'] != true) return false;
    final result = applyValueRule(sourcesFrom(plugin));
    if (unread && result.unread.isNotEmpty) return false; // a part still does not read
    final names = (await SecretStore.names()).toSet();
    final stamp = DateTime.now().toUtc().millisecondsSinceEpoch;
    final writes = <String, String>{};
    final present = <String, String?>{};
    Future<String?> live(String n) async => present.containsKey(n) ? present[n] : (present[n] = await SecretStore.read(n));
    var i = 0;
    String fresh(String kind, String store) => '$kind.late$stamp.${++i}.$store';

    // The phrases: every one kept, unless it is the current phrase or one already kept.
    final current = await live(StoreNames.phrase);
    final known = <String>{if (current != null) current.trim()};
    for (final n in names.where((n) => n.startsWith(ImportNames.keptPhrasePrefix))) {
      try {
        known.add('${(jsonDecode((await live(n))!) as Map)['value']}'.trim());
      } catch (_) {}
    }
    for (final p in result.phrases) {
      if (known.add(p.trim())) {
        writes['${ImportNames.keptPhrasePrefix}late$stamp.${++i}'] = jsonEncode({'store': StoreNames.phrase, 'value': p, 'from': 'late', 'at': DateTime.now().toUtc().toIso8601String()});
      }
    }
    // Every record the rule found, live or not: found again, or kept beside a live copy that differs.
    final records = <(String, Map<String, dynamic>, String)>[];
    for (final store in [...StoreNames.tradeLists.keys, ...StoreNames.unseenRecordStores]) {
      for (final rec in result.liveRecords(store)) {
        records.add((store, rec, 'late'));
      }
    }
    for (final k in [...result.foundAgain, ...result.keptBeside]) {
      if (k.id == null) continue;
      try {
        records.add((k.store, (jsonDecode(k.value) as Map).cast<String, dynamic>(), k.from.name));
      } catch (_) {}
    }
    final liveNow = <String, Map<String, String>>{};
    for (final store in {for (final (st, _, _) in records) st}) {
      final raw = await live(store);
      liveNow[store] = {for (final x in raw == null ? const <Map<String, dynamic>>[] : decodeRecords(raw)) recordId(store, x): jsonEncode(x)};
    }
    final seen = <String>{};
    for (final (store, rec, from) in records) {
      final v = jsonEncode(rec);
      if (!seen.add('$store|$v')) continue;
      final id = recordId(store, rec);
      final l = liveNow[store]![id];
      if (l == v) continue;
      final kind = l == null ? ImportNames.foundPrefix.replaceAll('.', '') : 'kept';
      writes[fresh(kind, store)] = jsonEncode({'store': store, 'id': id, 'from': from, 'value': v});
    }
    // The single values: a leaf value with no live copy becomes live; every other value kept beside.
    for (final e in result.current.entries) {
      final n = e.key;
      if (n == StoreNames.phrase || StoreNames.tradeLists.containsKey(n) || StoreNames.unseenRecordStores.contains(n)) continue;
      final now = await live(n);
      if (now == e.value) continue;
      if (now == null && (n == StoreNames.leafOperator || n == StoreNames.leafPassword)) {
        writes[n] = e.value;
      } else {
        writes[fresh('kept', n)] = jsonEncode({'store': n, 'from': 'late', 'value': e.value});
      }
    }
    for (final k in result.keptBeside.where((k) => k.id == null && k.store != StoreNames.phrase)) {
      writes[fresh('kept', k.store)] = jsonEncode({'store': k.store, 'from': k.from.name, 'value': k.value});
    }
    if (result.unread.isNotEmpty) {
      writes[ImportNames.unread] = jsonEncode([
        for (final u in result.unread) {'stored': u.storedName, 'raw': u.raw, 'mayBePhrase': u.mayBePhrase, 'why': u.reason},
      ]);
    }
    if (!names.contains(ImportNames.done)) writes[ImportNames.done] = jsonEncode({'files': plugin['files'], 'late': true});
    final deletes = [if (unread && result.unread.isEmpty && names.contains(ImportNames.unread)) ImportNames.unread];
    if (writes.isEmpty && deletes.isEmpty) return false;
    await SecretStore.commit(writes: writes, deletes: deletes);
    debugPrint('[store] read later: ${writes.length} value(s) brought in');
    return true;
  }

  /// Other stores that open (a lower `secure.*`, an `aside.*`) are brought into the current one once, in ONE
  /// commit: their phrases kept, their records found again (or kept beside a live copy), every other value
  /// kept beside; `absorbed.<dir>` marks it done. Nothing in them is deleted. Returns whether anything changed.
  static Future<bool> _absorbOthers(List<Map<String, Object?>> others) async {
    final names = (await SecretStore.names()).toSet();
    final writes = <String, String>{};
    var i = 0;
    final current = await SecretStore.read(StoreNames.phrase);
    final known = <String>{if (current != null) current.trim()};
    for (final n in names.where((n) => n.startsWith(ImportNames.keptPhrasePrefix))) {
      try {
        known.add('${(jsonDecode((await SecretStore.read(n))!) as Map)['value']}'.trim());
      } catch (_) {}
    }
    for (final o in others.where((o) => o['opens'] == true)) {
      final dir = '${o['dir']}';
      final mark = '${ImportNames.absorbedPrefix}$dir';
      if (names.contains(mark)) continue;
      final values = await SecretStore.readOtherStore(dir);
      if (values == null) continue;
      String fresh(String kind, String store) => '$kind.$dir.${++i}.$store';
      for (final e in values.entries) {
        final n = e.key, v = e.value;
        String? phrase;
        if (n == StoreNames.phrase) {
          phrase = v;
        } else if (n.startsWith(ImportNames.keptPhrasePrefix) || n.startsWith(ImportNames.choicePrefix)) {
          try {
            final m = jsonDecode(v) as Map;
            phrase = '${m['value'] ?? m['phrase']}';
          } catch (_) {}
        }
        if (phrase != null) {
          if (isValidPhrase(phrase) && known.add(phrase.trim())) {
            writes['${ImportNames.keptPhrasePrefix}$dir.${++i}'] = jsonEncode({'store': StoreNames.phrase, 'value': phrase.trim(), 'from': dir, 'at': DateTime.now().toUtc().toIso8601String()});
          } else if (!isValidPhrase(phrase)) {
            writes[fresh('kept', n)] = jsonEncode({'store': n, 'from': dir, 'value': v});
          }
          continue;
        }
        if ((n == ImportNames.unread || n.startsWith(ImportNames.filePrefix)) && !names.contains(n)) {
          writes[n] = v; // the part that did not read, and the earlier files' copies: still tried again here
          continue;
        }
        if ((n.startsWith(ImportNames.foundPrefix) && n != 'found.dismissed') || n.startsWith(ImportNames.keptPrefix)) {
          writes['${n.startsWith(ImportNames.foundPrefix) ? 'found' : 'kept'}.$dir.${++i}.${n.split('.').last}'] = v;
          continue;
        }
        if (ImportNames.bookKeeping(n)) {
          writes['kept.$dir.${++i}.$n'] = jsonEncode({'store': n, 'from': dir, 'value': v});
          continue;
        }
        if (StoreNames.tradeLists.containsKey(n) || StoreNames.unseenRecordStores.contains(n)) {
          final now = await SecretStore.read(n);
          final liveIds = {for (final x in now == null ? const <Map<String, dynamic>>[] : decodeRecords(now)) recordId(n, x): jsonEncode(x)};
          for (final rec in decodeRecords(v)) {
            final id = recordId(n, rec), j = jsonEncode(rec);
            if (liveIds[id] == j) continue;
            writes[fresh(liveIds[id] == null ? 'found' : 'kept', n)] = jsonEncode({'store': n, 'id': id, 'from': dir, 'value': j});
          }
          continue;
        }
        if (await SecretStore.read(n) != v) writes[fresh('kept', n)] = jsonEncode({'store': n, 'from': dir, 'value': v});
      }
      writes[mark] = DateTime.now().toUtc().toIso8601String();
    }
    if (writes.isEmpty) return false;
    await SecretStore.commit(writes: writes);
    debugPrint('[store] another store brought in: ${writes.length} value(s)');
    return true;
  }

  /// Continue without it (and Restore, on row 4): a store holding the earlier storage's files whole, every
  /// one of them (the import keeps their bytes as `import.file.*`), recorded as unread; tried again at every
  /// start from those copies, so nothing they hold is lost even when the files themselves go.
  static Future<void> _commitUnread(Map<String, Object?>? plugin) async {
    await SecretStore.importCommit(
      {
        ImportNames.unread: jsonEncode([
          {'stored': 'the earlier storage\'s files', 'raw': '', 'kept': '${ImportNames.filePrefix}*', 'mayBePhrase': true, 'why': 'the file does not parse'},
        ]),
        ImportNames.notices: jsonEncode([Notice.partNotRead.name]),
      },
      jsonEncode({'files': plugin?['files'], 'unread': true}),
    );
  }

  static Future<({StartFacts facts, Map<String, Object?>? plugin, List<PhraseChoice> choices, Map<String, Object?>? current, List<Map<String, Object?>> others})> _facts({required bool importFailed}) async {
    final s = await SecretStore.startFacts();
    final current = (s['current'] as Map?)?.cast<String, Object?>();
    final others = [for (final o in (s['others'] as List? ?? const [])) (o as Map).cast<String, Object?>()];
    bool holdsPhrase(Map<String, Object?> m) {
      final names = [for (final n in (m['names'] as List? ?? const [])) '$n'];
      final asides = [for (final n in (m['asides'] as List? ?? const [])) '$n'];
      return names.contains(StoreNames.phrase) ||
          names.contains(ImportNames.unread) ||
          names.any(ImportNames.mayHoldPhrase) ||
          asides.contains(StoreNames.phrase) ||
          (m['damaged'] as List? ?? const []).isNotEmpty;
    }

    final committed = s['secure'] == true || s['aside'] == true;
    final absorbed = [?current, ...others].any((m) => (m['names'] as List? ?? const []).contains(ImportNames.done));
    // Another store already brought into the current one holds nothing the current one lacks.
    final curNames = [for (final n in (current?['names'] as List? ?? const [])) '$n'];
    bool broughtIn(Map<String, Object?> o) => o['opens'] == true && curNames.contains('${ImportNames.absorbedPrefix}${o['dir']}');

    // B: the plugin's files, read only when they could matter (no store yet, or not absorbed).
    Map<String, Object?>? plugin;
    var b = PluginFiles.none;
    if (!absorbed) {
      try {
        plugin = await SecretStore.readPluginFiles();
        if (plugin['present'] == true) b = PluginFiles.parses;
      } on SecretStoreException catch (e) {
        if (e.error == SecretStoreError.importFailed) b = PluginFiles.noneParses;
        if (e.error != SecretStoreError.importFailed) rethrow;
      }
    }

    // C, D: the current store and its phrase.
    var store = StoreState.opens;
    var phrase = PhraseState.absent;
    var choices = <PhraseChoice>[];
    var kept = false, keptReads = false, unread = false;
    if (current != null) {
      if (current['opens'] != true) {
        store = StoreState.unavailable;
      } else {
        final names = [for (final n in (current['names'] as List? ?? const [])) '$n'];
        unread = names.contains(ImportNames.unread);
        for (final n in names.where((n) => n.startsWith(ImportNames.choicePrefix))) {
          final m = jsonDecode((await SecretStore.read(n))!) as Map;
          choices.add(PhraseChoice('${m['phrase']}', m['from'] == 'readable' ? Source.readable : Source.encrypted, usedLast: m['usedLast'] == true));
        }
        if (choices.length > 1) {
          phrase = PhraseState.twoToPick;
        } else {
          try {
            final p = await SecretStore.read(StoreNames.phrase);
            phrase = p == null ? PhraseState.absent : (isValidPhrase(p) ? PhraseState.reads : PhraseState.damaged);
          } on SecretStoreException {
            phrase = PhraseState.damaged;
          }
        }
        final keptNames = names.where((n) => n.startsWith(ImportNames.keptPhrasePrefix)).toList();
        final asides = [for (final n in (current['asides'] as List? ?? const [])) '$n'];
        kept = keptNames.isNotEmpty || asides.contains(StoreNames.phrase);
        for (final n in keptNames) {
          try {
            final m = jsonDecode((await SecretStore.read(n))!) as Map;
            if (isValidPhrase('${m['value']}')) keptReads = true;
          } catch (_) {}
        }
      }
    }
    final facts = StartFacts(
      staging: s['staging'] == true,
      secure: s['secure'] == true,
      aside: s['aside'] == true,
      otherHolds: others.any((o) => o['opens'] != true || (holdsPhrase(o) && !broughtIn(o))) ? Holds.phraseOrMaybe : Holds.nothing,
      plugin: b,
      pluginAbsorbed: absorbed,
      importFails: importFailed,
      store: store,
      phrase: phrase,
      keptPhrase: kept,
      keptPhraseReads: keptReads,
      unread: unread,
      marker: await WalletMarker.isSet(),
    );
    return (facts: facts, plugin: committed ? null : plugin, choices: choices, current: current, others: others);
  }
}
