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

  /// Whether a value of this name may hold a phrase (a choice, a phrase kept beside).
  static bool mayHoldPhrase(String n) => n.startsWith(choicePrefix) || n.startsWith(keptPhrasePrefix);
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
  /// The screen's start. [continueWithout]: the person chose Continue without it on row 4.
  static Future<StartOutcome> run({bool continueWithout = false}) async {
    await SecretStore.recoverAtStart();
    String? importError;
    var importFailed = false;
    var retried = false;
    for (var pass = 0; pass < 6; pass++) {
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
      // Rows 9 and 13: the unread part is tried again, and plugin files no store has absorbed are read
      // again; what now reads comes in as from a second phone (design §5.1, §5.10).
      if ((row.number == 9 || row.number == 13) && !retried && (read.facts.unread || (read.facts.plugin != PluginFiles.none && !read.facts.pluginAbsorbed))) {
        retried = true;
        if (await _absorbLate(unread: read.facts.unread)) continue;
      }
      if (row.number == 4 && await FailureLedger.seenInTwoBoots('import')) {
        return StartOutcome(startRow(_with(read.facts, failedTwoBoots: true)), read.facts, importError: importError);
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

  /// Brings in what the earlier storage holds as from a second phone: every value found again or kept
  /// beside, a phrase kept beside, nothing live. Returns whether anything changed.
  static Future<bool> _absorbLate({required bool unread}) async {
    final Map<String, Object?> plugin;
    try {
      plugin = await SecretStore.readPluginFiles();
    } on SecretStoreException {
      return false; // still does not read: kept unread, tried again at the next start
    }
    if (plugin['present'] != true) return false;
    final result = applyValueRule(sourcesFrom(plugin));
    if (unread && result.unread.isNotEmpty) return false; // a part still does not read
    final stamp = DateTime.now().toUtc().millisecondsSinceEpoch;
    final names = await SecretStore.names();
    String fresh(String n) => names.contains(n) ? 'late.$stamp.$n' : n;
    for (final e in importValues(result).entries) {
      if (e.key == StoreNames.phrase || e.key.startsWith(ImportNames.choicePrefix)) continue;
      if (result.current.containsKey(e.key)) {
        // A value the first import would have made live: kept beside here.
        await SecretStore.write('kept.late.$stamp.${e.key}', jsonEncode({'store': e.key, 'value': e.value, 'from': 'late'}));
      } else {
        await SecretStore.write(fresh(e.key), e.value);
      }
    }
    var n = 1;
    for (final p in result.phrases) {
      await SecretStore.write('${ImportNames.keptPhrasePrefix}late.$stamp.${n++}', jsonEncode({'store': StoreNames.phrase, 'value': p, 'from': 'late'}));
    }
    if (unread) await SecretStore.delete(ImportNames.unread);
    if (!names.contains(ImportNames.done)) await SecretStore.write(ImportNames.done, jsonEncode({'files': plugin['files'], 'late': true}));
    return true;
  }

  /// Continue without it: a store with the plugin's files recorded as unread, whole.
  static Future<void> _commitUnread(Map<String, Object?>? plugin) async {
    await SecretStore.importCommit(
      {
        ImportNames.unread: jsonEncode([
          {'stored': 'FlutterSecureStorage.xml', 'raw': '', 'mayBePhrase': true, 'why': 'the file does not parse'},
        ]),
      },
      jsonEncode({'files': plugin?['files'], 'unread': true}),
    );
  }

  static Future<({StartFacts facts, Map<String, Object?>? plugin, List<PhraseChoice> choices})> _facts({required bool importFailed}) async {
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
        keptReads = keptNames.isNotEmpty;
      }
    }
    final facts = StartFacts(
      staging: s['staging'] == true,
      secure: s['secure'] == true,
      aside: s['aside'] == true,
      otherHolds: others.any((o) => o['opens'] != true || holdsPhrase(o)) ? Holds.phraseOrMaybe : Holds.nothing,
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
    return (facts: facts, plugin: committed ? null : plugin, choices: choices);
  }
}
