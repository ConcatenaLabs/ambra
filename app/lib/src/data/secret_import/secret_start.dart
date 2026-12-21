// secret_start.dart: the screen's start on Android (design §6): settle staging, import the earlier storage
// once, build a store on a fresh phone, read the facts, and return the row the person sees. The rows
// themselves are decided by start_rows.dart; the values brought over by value_rule.dart.

import 'dart:convert';

import 'package:ambra_secret_store/ambra_secret_store.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../store_log.dart';
import 'phrase_acts.dart' show PhraseActs;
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
  static const seen = 'import.seen';

  /// Whether a value of this name may hold a phrase (a choice, a phrase kept beside).
  static bool mayHoldPhrase(String n) => n.startsWith(choicePrefix) || n.startsWith(keptPhrasePrefix);

  /// The names of the store's own book-keeping: never a record or a value of the app.
  static bool bookKeeping(String n) =>
      n.startsWith('import.') || n.startsWith(keptPrefix) || n.startsWith(foundPrefix) || n.startsWith(choicePrefix) || n.startsWith(absorbedPrefix);
}

/// Where the start's own notes live (the app's preferences); a test sets its own.
abstract final class StartPrefs {
  static Future<SharedPreferences> Function() get = SharedPreferences.getInstance;
}

/// The wallet marker (W): set when a phrase's write has returned; cleared only by Removing the wallet. It
/// lives in the app's preferences, outside the store, so a store that does not open cannot hide it.
abstract final class WalletMarker {
  static const _key = 'ambra.wallet.marker';
  /// A marker that cannot be read counts as set: "a wallet may have been here" is never taken for "none".
  static Future<bool> isSet() async {
    try {
      return (await StartPrefs.get()).getBool(_key) ?? false;
    } catch (_) {
      return true;
    }
  }
  static Future<void> set() async => (await StartPrefs.get()).setBool(_key, true);
  static Future<void> clear() async => (await StartPrefs.get()).remove(_key);
}

/// Failures that persist across starts, by name. A way out that cannot be undone (Continue without it, Set
/// up again) is offered only after failures in two different boots of this install: each failure is
/// marked with Android's boot count, which only a phone restart raises, and this install's time. When the
/// boot count or the ledger itself cannot be read, two boots cannot be told apart: the way out is offered,
/// never withheld (behind its own confirmation, and it deletes nothing).
abstract final class FailureLedger {
  static const _boot = MethodChannel('ambra/boot');

  /// This boot's mark; null when the boot count cannot be read (no channel, or a count of 0).
  static Future<String?> _mark() async {
    try {
      final m = await _boot.invokeMapMethod<String, Object?>('mark');
      final boots = m?['bootCount'], installed = m?['firstInstall'];
      if (boots is int && boots > 0 && installed is int && installed > 0) return 'i$installed:b$boots';
    } catch (_) {}
    return null;
  }

  static String _key(String name) => 'ambra.storage.failures.$name';

  /// Notes a failure of [name] at this start; returns whether the way out is to be offered: failures in two
  /// boots, or a ledger or boot count that cannot be read.
  static Future<bool> failed(String name) async {
    try {
      final now = await _mark();
      if (now == null) return true;
      final prefs = await StartPrefs.get();
      final marks = [...prefs.getStringList(_key(name)) ?? const <String>[], now];
      await prefs.setStringList(_key(name), marks.length > 10 ? marks.sublist(marks.length - 10) : marks);
      return _twoBoots(marks, now);
    } catch (_) {
      return true;
    }
  }

  static Future<bool> seenInTwoBoots(String name) async {
    try {
      final now = await _mark();
      if (now == null) return true;
      return _twoBoots((await StartPrefs.get()).getStringList(_key(name)) ?? const [], now);
    } catch (_) {
      return true;
    }
  }

  static bool _twoBoots(List<String> marks, String now) {
    final here = RegExp(r'^i(\d+):b(\d+)$').firstMatch(now);
    if (here == null) return true;
    final boots = {
      for (final m in marks.map((x) => RegExp(r'^i(\d+):b(\d+)$').firstMatch(x)))
        if (m != null && m.group(1) == here.group(1) && int.parse(m.group(2)!) <= int.parse(here.group(2)!)) m.group(2),
    };
    return boots.length >= 2;
  }

  /// Clears [name]'s failures; a ledger that cannot be written is left as it is.
  static Future<void> cleared(String name) async {
    try {
      await (await StartPrefs.get()).remove(_key(name));
    } catch (_) {}
  }
}

/// What the start found and decided.
class StartOutcome {
  StartOutcome(
    this.row,
    this.facts, {
    this.choices = const [],
    this.importError,
    this.newStoreFailed = false,
  });

  /// Row 4: the new store could not be written (the earlier storage was read).
  final bool newStoreFailed;
  final StartRow row;
  final StartFacts facts;

  /// Row 12: the phrases to pick from.
  final List<PhraseChoice> choices;

  /// Row 4: why the import did not run.
  final String? importError;
}

String? _unreadStoreField(String storedName, Set<String> unreadStores) {
  final st = StoreNames.recordStoreForStoredName(storedName);
  return st != null && unreadStores.contains(st) ? st : null;
}

List<Map<String, dynamic>>? _tryDecodeRecords(String raw, {bool rejectNonObjects = false}) {
  try {
    final d = jsonDecode(raw);
    if (d is List) {
      if (rejectNonObjects && d.any((x) => x is! Map)) return null;
      return [for (final x in d) if (x is Map) x.cast<String, dynamic>()];
    }
    if (d is Map) return [d.cast<String, dynamic>()];
  } catch (_) {}
  return null;
}

/// The values the import writes, from the rule's result.
Map<String, String> importValues(ImportResult r) {
  final out = <String, String>{...r.current};
  if (r.notices.isNotEmpty) out[ImportNames.notices] = jsonEncode([for (final n in r.notices) n.name]);
  for (final k in [...r.keptBeside, ...r.foundAgain]) {
    out[k.name] = jsonEncode({'store': k.store, 'id': k.id, 'from': k.from.name, 'value': k.value, if (k.earlier) 'earlier': true});
  }
  for (var i = 0; i < r.phraseChoices.length; i++) {
    final c = r.phraseChoices[i];
    out['${ImportNames.choicePrefix}${i + 1}'] = jsonEncode({'phrase': c.phrase, 'from': c.from.name, 'usedLast': c.usedLast});
  }
  if (r.unread.isNotEmpty) {
    out[ImportNames.unread] = jsonEncode([
      for (final u in r.unread)
        {
          'stored': u.storedName,
          'raw': u.raw,
          'mayBePhrase': u.mayBePhrase,
          'why': u.reason,
          'store': _unreadStoreField(u.storedName, r.unreadStores),
        },
    ]);
  }
  return out;
}

/// The rule's sources from what the plugin's reader returned.
ImportSources sourcesFrom(Map<String, Object?> read) {
  final rawValues = read['values'];
  final rawUnread = read['unread'];
  final rawMirrors = read['mirrors'];
  if (rawValues is! List || rawUnread is! List || rawMirrors is! Map) {
    throw const FormatException('incomplete plugin read');
  }
  final e = <String, String>{}, r = <String, String>{};
  final notMoved = <String>{}, rUnread = <String>{};
  for (final v in rawValues) {
    if (v is! Map) throw const FormatException('invalid plugin value');
    final name = v['name'], value = v['value'];
    if (name is! String || value is! String) throw const FormatException('invalid plugin value');
    ((v['esp'] == true) ? e : r)[name] = value;
    if (v['esp'] != true && v['moved'] == false) notMoved.add(name);
  }
  final unreadEntries = <UnreadEntry>[];
  for (final u in rawUnread) {
    if (u is! Map) throw const FormatException('invalid unread entry');
    final stored = u['stored'], raw = u['raw'], why = u['why'];
    if (stored is! String || raw is! String || why is! String) throw const FormatException('invalid unread entry');
    if (u['esp'] != true) {
      final name = u['name'];
      if (name is! String) throw const FormatException('invalid unread entry');
      rUnread.add(name);
      if (u['moved'] == false) notMoved.add(name);
    }
    unreadEntries.add(UnreadEntry(stored, raw, mayBePhrase: u['mayBePhrase'] == true, reason: why));
  }
  final mirrors = <String, String>{};
  for (final x in rawMirrors.entries) {
    if (x.key is! String || x.value is! String) throw const FormatException('invalid mirror entry');
    mirrors[x.key as String] = x.value as String;
  }
  return ImportSources(
    rNotMoved: notMoved,
    rUnread: rUnread,
    espOpens: read['espOpens'] != false,
    e: e,
    r: r,
    m: mirrors,
    unread: unreadEntries,
  );
}

/// One value as the start reads it: fine (with its text), absent, damaged, or unreadable. Never a throw.
class StoreRead {
  const StoreRead._(this.value, this.state);
  final String? value;
  final ReadState state;
  bool get fine => state == ReadState.fine;

  static Future<StoreRead> of(String name) async {
    try {
      final v = await SecretStore.read(name);
      return v == null ? const StoreRead._(null, ReadState.absent) : StoreRead._(v, ReadState.fine);
    } on SecretStoreException catch (e) {
      return StoreRead._(null, e.error == SecretStoreError.damaged ? ReadState.damaged : ReadState.unreadable);
    } catch (_) {
      return const StoreRead._(null, ReadState.unreadable);
    }
  }
}

enum ReadState { fine, absent, damaged, unreadable }

abstract final class SecretStart {
  /// The screen's start, never throwing: a start that throws is row 8, counted in the failure ledger like a
  /// store that does not open, so a failure that repeats after a phone restart offers Set up again.
  static Future<StartOutcome> runSafely({bool continueWithout = false, bool clearStoreLedger = true}) async {
    try {
      return await run(continueWithout: continueWithout, clearStoreLedger: clearStoreLedger);
    } catch (e) {
      debugPrint('[store] the start failed: $e');
      final two = await FailureLedger.failed('store');
      var opens = false;
      try {
        opens = await PhraseActs.storeOpens();
      } catch (_) {}
      return StartOutcome(
        StartRow(8, {Act.restart, if (opens) Act.tryAgain, if (two && !opens) Act.setUpAgain}),
        StartFacts(secure: true, store: two ? StoreState.unavailableTwoBoots : StoreState.unavailable),
        importError: '$e',
      );
    }
  }

  /// The screen's start. [continueWithout]: the person chose Continue without it (or Restore) on row 4.
  ///
  /// Total: whatever it reads may be fine, absent, damaged or unreadable, and it returns a row with a way on.
  /// The failure ledger is cleared only when it returns a row other than 8; what brings other stores and the
  /// earlier files in is best-effort and never decides the row by throwing.
  static Future<StartOutcome> run({bool continueWithout = false, bool clearStoreLedger = true}) async {
    await SecretStore.recoverAtStart();
    String? importError;
    var importFailed = false;
    var newStoreFailed = false;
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
          final result = applyValueRule(sourcesFrom(read.plugin!));
          final values = importValues(result);
          try {
            await SecretStore.importCommit(values, jsonEncode({'files': read.plugin!['files']}));
          } catch (e) {
            newStoreFailed = true;
            rethrow;
          }
          // ambra#300: a setting or a record list the earlier storage held twice (encrypted, and in its fallback
          // store) is live once, from its encrypted copy, and its other copy kept beside; Found on this phone
          // lists it. Names only: never a value.
          final earlier = result.earlierEntries;
          if (earlier.isNotEmpty) {
            storeLog('import: ${earlier.length} value${earlier.length == 1 ? '' : 's'} held twice in the earlier storage, '
                'the encrypted copy live and the other kept beside: ${(earlier.toList()..sort()).join(', ')}');
          }
          if (values.containsKey(StoreNames.phrase)) await _marker();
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
      if (row.number == 8) {
        final two = await FailureLedger.failed('store');
        return StartOutcome(two ? startRow(_with(read.facts, store: StoreState.unavailableTwoBoots)) : row, read.facts);
      }
      // Another store that opens (a lower secure.* or an aside.*) and holds what the current one lacks: its
      // phrases kept, its records found again, its values kept beside; nothing of it deleted (design §5.8).
      if (!absorbedOthers && read.current != null && row.number != 12) {
        absorbedOthers = true;
        if (await _guarded(() => _absorbOthers(read.others))) continue;
      }
      // Rows 9 and 13: the unread part is tried again, plugin files no store has absorbed are read, and
      // files changed since they were absorbed are read again; what reads comes in as from a second phone.
      if ((row.number == 9 || row.number == 13) && !retried && (read.facts.unread || read.pluginChanged || (read.facts.plugin != PluginFiles.none && !read.facts.pluginAbsorbed))) {
        retried = true;
        if (await _guarded(() => _absorbLate(unread: read.facts.unread, changed: read.pluginChanged))) continue;
      }
      // Row 4: a file that does not parse is a failure of the import as much as one that throws.
      if (row.number == 4) {
        var two = await FailureLedger.seenInTwoBoots('import');
        if (!row4Noted && !importFailed) {
          row4Noted = true;
          two = await FailureLedger.failed('import') || two;
        }
        if (clearStoreLedger) await FailureLedger.cleared('store');
        final f = two ? _with(read.facts, failedTwoBoots: true) : read.facts;
        return StartOutcome(startRow(f), f, importError: importError ?? 'the earlier storage does not parse', newStoreFailed: newStoreFailed);
      }
      if (clearStoreLedger) await FailureLedger.cleared('store');
      return StartOutcome(row, read.facts, choices: read.choices, importError: importError);
    }
    throw StateError('the start did not settle');
  }

  /// A step that only brings things in: a failure is logged and changes nothing about the row.
  static Future<bool> _guarded(Future<bool> Function() step) async {
    try {
      return await step();
    } catch (e) {
      debugPrint('[store] bringing in what the phone holds did not finish: $e');
      return false;
    }
  }

  /// A name may be written only when its read says absent or fine: never over a value that is there and does
  /// not read (the store's name list leaves damaged files out, so absence from it proves nothing).
  static Future<bool> _writable(String name) async {
    final r = await StoreRead.of(name);
    return r.state == ReadState.absent || r.fine;
  }

  static Future<void> _marker() async {
    try {
      await WalletMarker.set();
    } catch (_) {}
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
        oldPhrase: f.oldPhrase,
      );

  /// Every (store, value) already kept or found in the current store, to bring nothing in twice.
  static Future<Set<String>> _alreadyKept(Iterable<String> names) async {
    final out = <String>{};
    for (final n in names.where((n) => (n.startsWith(ImportNames.foundPrefix) || n.startsWith(ImportNames.keptPrefix)) && n != 'found.dismissed')) {
      final r = await StoreRead.of(n);
      if (!r.fine) continue;
      try {
        final m = jsonDecode(r.value!) as Map;
        out.add('${m['store']}|${m['value']}');
      } catch (_) {}
    }
    return out;
  }

  /// Every phrase the current store holds: current, kept, or to be picked.
  static Future<Set<String>> _phrasesHeld(Iterable<String> names) async {
    final out = <String>{};
    final cur = await StoreRead.of(StoreNames.phrase);
    if (cur.fine) out.add(cur.value!.trim());
    for (final n in names.where(ImportNames.mayHoldPhrase)) {
      final r = await StoreRead.of(n);
      if (!r.fine) continue;
      try {
        final m = jsonDecode(r.value!) as Map;
        out.add('${m['value'] ?? m['phrase']}'.trim());
      } catch (_) {}
    }
    return out;
  }

  /// Brings in what the earlier storage holds as from a second phone, in ONE commit: a record of a store
  /// with no live copy of it is found again (listed, Resume and Hide); another version of a live record is
  /// kept beside; a leaf value with no live copy becomes live; a phrase is kept; every other value is kept
  /// beside. What still does not read stays in `import.unread`, and what now reads comes in. Nothing is
  /// brought in twice. Returns whether anything changed. [unread]: the part that did not read is tried
  /// again, from the copies of the files the store keeps. [changed]: the files on the phone changed since
  /// they were brought in, and are read again.
  static Future<bool> _absorbLate({required bool unread, required bool changed}) async {
    final Map<String, Object?> plugin;
    try {
      final onPhone = await SecretStore.pluginFileCount() > 0;
      final names = await SecretStore.names();
      final kept = names.any((n) => n.startsWith(ImportNames.filePrefix));
      plugin = await SecretStore.readPluginFiles(fromStore: kept && !changed && (unread || !onPhone));
    } on SecretStoreException {
      return false; // still does not read: kept, tried again at the next start
    }
    if (plugin['present'] != true) return false;
    final result = applyValueRule(sourcesFrom(plugin));
    final names = (await SecretStore.names()).toSet();
    final already = await _alreadyKept(names);
    final known = await _phrasesHeld(names);
    final stamp = DateTime.now().toUtc().millisecondsSinceEpoch;
    final writes = <String, String>{};
    var i = 0;
    String fresh(String kind, String store) => '$kind.late$stamp.${++i}.$store';
    void keep(String kind, String store, Map<String, Object?> body) {
      if (already.add('$store|${body['value']}')) writes[fresh(kind, store)] = jsonEncode({'store': store, ...body});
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
    final liveNow = <String, Map<String, String>?>{};
    for (final store in {for (final (st, _, _) in records) st}) {
      final r = await StoreRead.of(store);
      // A live list that does not read is not known to lack a record: what the files hold of it is kept
      // beside, never found again as if nothing were live.
      final decoded = r.fine ? _tryDecodeRecords(r.value!) : null;
      liveNow[store] = decoded != null
          ? {for (final x in decoded) recordId(store, x): jsonEncode(x)}
          : (r.state == ReadState.absent ? const {} : null);
    }
    for (final (store, rec, from) in records) {
      final v = jsonEncode(rec);
      final id = recordId(store, rec);
      final live = liveNow[store];
      if (live != null && live[id] == v) continue;
      keep(live == null || live[id] != null ? 'kept' : 'found', store, {'id': id, 'from': from, 'value': v});
    }
    // The single values: a leaf value with no live copy becomes live; every other value kept beside.
    for (final e in result.current.entries) {
      final n = e.key;
      if (n == StoreNames.phrase || StoreNames.tradeLists.containsKey(n) || StoreNames.unseenRecordStores.contains(n)) continue;
      final now = await StoreRead.of(n);
      if (now.fine && now.value == e.value) continue;
      if (now.state == ReadState.absent && (n == StoreNames.leafOperator || n == StoreNames.leafPassword)) {
        writes[n] = e.value;
      } else {
        keep('kept', n, {'from': 'late', 'value': e.value});
      }
    }
    for (final k in result.keptBeside.where((k) => k.id == null && k.store != StoreNames.phrase)) {
      keep('kept', k.store, {'from': k.from.name, 'value': k.value});
    }
    // What still does not read stays (and only that); a part that now reads leaves import.unread.
    final deletes = <String>[];
    if (unread || result.unread.isNotEmpty) {
      if (result.unread.isEmpty) {
        if (names.contains(ImportNames.unread)) deletes.add(ImportNames.unread);
      } else {
        final v = jsonEncode([
          for (final u in result.unread)
            {
              'stored': u.storedName,
              'raw': u.raw,
              'mayBePhrase': u.mayBePhrase,
              'why': u.reason,
              'store': _unreadStoreField(u.storedName, result.unreadStores),
            },
        ]);
        final cur = await StoreRead.of(ImportNames.unread);
        if (cur.state == ReadState.absent || (cur.fine && cur.value != v)) writes[ImportNames.unread] = v;
      }
    }
    // The done mark is written only where there is none: never over one that is there and does not read.
    if ((await StoreRead.of(ImportNames.done)).state == ReadState.absent) writes[ImportNames.done] = jsonEncode({'files': plugin['files'], 'late': true});
    if (changed && await _writable(ImportNames.seen)) writes[ImportNames.seen] = jsonEncode(plugin['files']);
    if (writes.isEmpty && deletes.isEmpty) return false;
    await SecretStore.commit(writes: writes, deletes: deletes);
    debugPrint('[store] read later: ${writes.length} value(s) brought in');
    return true;
  }

  /// Other stores that open (a lower `secure.*`, an `aside.*`) are brought into the current one, in ONE
  /// commit: their phrases kept, their records found again (or kept beside a live copy), every other value
  /// kept beside; nothing in them is deleted, and nothing is brought in twice. `absorbed.<dir>` says it is
  /// done only when every value of that store was read; a value that does not read keeps it among the
  /// things that may hold a phrase. Returns whether anything changed.
  static Future<bool> _absorbOthers(List<Map<String, Object?>> others) async {
    final names = (await SecretStore.names()).toSet();
    final already = await _alreadyKept(names);
    final known = await _phrasesHeld(names);
    final writes = <String, String>{};
    var i = 0;
    for (final o in others.where((o) => o['opens'] == true)) {
      final dir = '${o['dir']}';
      final mark = '${ImportNames.absorbedPrefix}$dir';
      final markRead = await StoreRead.of(mark);
      if (markRead.fine) {
        try {
          final decoded = jsonDecode(markRead.value!);
          if (decoded is Map && decoded['complete'] == true) continue;
        } catch (_) {
          // Malformed mark: never taken as complete; bring the other store in again and rewrite the mark.
        }
      }
      final got = await SecretStore.readOtherStore(dir);
      if (got == null) continue;
      final values = got.values;
      String fresh(String kind, String store) => '$kind.$dir.${++i}.$store';
      void keep(String kind, String store, Map<String, Object?> body) {
        if (already.add('$store|${body['value']}')) writes[fresh(kind, store)] = jsonEncode({'store': store, ...body});
      }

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
          if (isValidPhrase(phrase)) {
            if (known.add(phrase.trim())) {
              writes['${ImportNames.keptPhrasePrefix}$dir.${++i}'] = jsonEncode({'store': StoreNames.phrase, 'value': phrase.trim(), 'from': dir, 'at': DateTime.now().toUtc().toIso8601String()});
            }
          } else {
            keep('kept', n, {'from': dir, 'value': v});
          }
          continue;
        }
        if ((n == ImportNames.unread || n.startsWith(ImportNames.filePrefix)) && (await StoreRead.of(n)).state == ReadState.absent) {
          writes[n] = v; // the part that did not read, and the earlier files' copies: still tried again here
          continue;
        }
        if ((n.startsWith(ImportNames.foundPrefix) && n != 'found.dismissed') || (n.startsWith(ImportNames.keptPrefix) && !n.startsWith(ImportNames.keptPhrasePrefix))) {
          try {
            final m = jsonDecode(v) as Map;
            if (already.add('${m['store']}|${m['value']}')) writes['${n.startsWith(ImportNames.foundPrefix) ? 'found' : 'kept'}.$dir.${++i}.${n.split('.').last}'] = v;
          } catch (_) {
            keep('kept', n, {'from': dir, 'value': v});
          }
          continue;
        }
        if (ImportNames.bookKeeping(n)) {
          keep('kept', n, {'from': dir, 'value': v});
          continue;
        }
        if (StoreNames.tradeLists.containsKey(n) || StoreNames.unseenRecordStores.contains(n)) {
          final otherRecs = _tryDecodeRecords(v, rejectNonObjects: true);
          if (otherRecs == null) {
            keep('kept', n, {'from': dir, 'value': v});
            continue;
          }
          final now = await StoreRead.of(n);
          final nowRecs = now.fine ? _tryDecodeRecords(now.value!) : null;
          final liveIds = nowRecs != null
              ? {for (final x in nowRecs) recordId(n, x): jsonEncode(x)}
              : (now.state == ReadState.absent ? <String, String>{} : null);
          for (final rec in otherRecs) {
            final id = recordId(n, rec), j = jsonEncode(rec);
            if (liveIds != null && liveIds[id] == j) continue;
            keep(liveIds == null || liveIds[id] != null ? 'kept' : 'found', n, {'id': id, 'from': dir, 'value': j});
          }
          continue;
        }
        final now = await StoreRead.of(n);
        if (!(now.fine && now.value == v)) keep('kept', n, {'from': dir, 'value': v});
      }
      final complete = got.unread.isEmpty;
      final markValue = jsonEncode({'complete': complete, 'unread': got.unread});
      if (markRead.state == ReadState.absent || (markRead.fine && markRead.value != markValue)) writes[mark] = markValue;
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

  /// Whether the copies of the earlier files the store keeps (or, before they are absorbed, the files
  /// themselves) hold a valid phrase: Show my recovery phrase is then offered on row 9.
  static Future<bool> _oldFilesHoldPhrase({required bool fromStore}) async {
    try {
      final read = await SecretStore.readPluginFiles(fromStore: fromStore);
      final rawValues = read['values'];
      if (rawValues is! List) return true;
      var found = false;
      for (final v in rawValues) {
        if (v is! Map) return true;
        final name = v['name'], value = v['value'];
        if (name is! String || value is! String) return true;
        if (name == StoreNames.phrase && isValidPhrase(value)) found = true;
      }
      return found;
    } on SecretStoreException catch (e) {
      return e.error != SecretStoreError.importFailed;
    } catch (_) {
      return true;
    }
  }

  static Future<({StartFacts facts, Map<String, Object?>? plugin, List<PhraseChoice> choices, Map<String, Object?>? current, List<Map<String, Object?>> others, bool pluginChanged})> _facts({required bool importFailed}) async {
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
    final curNames = [for (final n in (current?['names'] as List? ?? const [])) '$n'];

    // Another store brought into the current one, whole (every value read), holds nothing the current lacks.
    final brought = <String>{};
    for (final o in others.where((o) => o['opens'] == true)) {
      final mark = '${ImportNames.absorbedPrefix}${o['dir']}';
      if (!curNames.contains(mark)) continue;
      final r = await StoreRead.of(mark);
      if (!r.fine) continue;
      try {
        final decoded = jsonDecode(r.value!);
        if (decoded is Map && decoded['complete'] == true) brought.add('${o['dir']}');
      } catch (_) {
        // Malformed mark: never complete; the store still counts in K and is retried.
      }
    }

    // B: the plugin's files, read only when they could matter (no store yet, or not absorbed). A file that
    // cannot be read at all counts as one that does not parse: "could not read", never "nothing there".
    Map<String, Object?>? plugin;
    var b = PluginFiles.none;
    if (!absorbed) {
      try {
        plugin = await SecretStore.readPluginFiles();
        if (plugin['present'] == true) b = PluginFiles.parses;
      } catch (_) {
        b = PluginFiles.noneParses;
      }
    }

    // The files on the phone changed since they were absorbed: they are read again (as from a second phone).
    var pluginChanged = false;
    if (absorbed && current != null && current['opens'] == true) {
      try {
        final now = await SecretStore.pluginFingerprints();
        if (now.isNotEmpty) {
          final seen = await StoreRead.of(ImportNames.seen);
          final done = await StoreRead.of(ImportNames.done);
          final was = seen.fine ? seen.value : (done.fine ? jsonEncode((jsonDecode(done.value!) as Map)['files']) : null);
          final prior = was == null ? null : (jsonDecode(was) as Map?)?.map((k, v) => MapEntry('$k', '$v'));
          if (prior != null) {
            pluginChanged = now.entries.any((e) => e.value != 'absent' && prior[e.key] != e.value);
          }
        }
      } catch (_) {}
    }

    // C, D: the current store and its phrase. Each read is fine, absent, damaged or unreadable; a value
    // that cannot be read is a thing that may be a phrase (K), never an absent one.
    var store = StoreState.opens;
    var phrase = PhraseState.absent;
    var choices = <PhraseChoice>[];
    var kept = false, keptReads = false, unread = false, oldPhrase = false;
    if (current != null) {
      if (current['opens'] != true) {
        store = StoreState.unavailable;
      } else {
        unread = curNames.contains(ImportNames.unread);
        final damagedFiles = (current['damaged'] as List? ?? const []).isNotEmpty;
        var choiceLost = false;
        for (final n in curNames.where((n) => n.startsWith(ImportNames.choicePrefix))) {
          final r = await StoreRead.of(n);
          try {
            if (!r.fine) throw StateError('does not read');
            final m = jsonDecode(r.value!) as Map;
            if (!isValidPhrase('${m['phrase']}')) throw StateError('not a phrase');
            choices.add(PhraseChoice('${m['phrase']}', m['from'] == 'readable' ? Source.readable : Source.encrypted, usedLast: m['usedLast'] == true));
          } catch (_) {
            choiceLost = true;
          }
        }
        if (choices.length > 1) {
          phrase = PhraseState.twoToPick;
        } else {
          final p = await StoreRead.of(StoreNames.phrase);
          switch (p.state) {
            case ReadState.fine:
              phrase = isValidPhrase(p.value!) ? PhraseState.reads : PhraseState.damaged;
            case ReadState.absent:
              phrase = PhraseState.absent;
            case ReadState.damaged:
              phrase = PhraseState.damaged;
            case ReadState.unreadable:
              store = StoreState.unavailable; // an I/O error: as a store that does not open, tried again
          }
        }
        final keptNames = curNames.where((n) => n.startsWith(ImportNames.keptPhrasePrefix)).toList();
        final asides = [for (final n in (current['asides'] as List? ?? const [])) '$n'];
        // A lone choice whose partner does not read is a phrase kept on this phone (Use a phrase kept…).
        kept = keptNames.isNotEmpty || asides.contains(StoreNames.phrase) || damagedFiles || choiceLost || choices.length == 1;
        keptReads = choices.length == 1;
        for (final n in keptNames) {
          final r = await StoreRead.of(n);
          if (!r.fine) {
            kept = true;
            continue;
          }
          try {
            if (isValidPhrase('${(jsonDecode(r.value!) as Map)['value']}')) keptReads = true;
          } catch (_) {}
        }
        // A phrase that does not read here may still read in the earlier files (or their kept copies).
        if (store == StoreState.opens && (phrase == PhraseState.damaged || choiceLost || (phrase == PhraseState.absent && kept))) {
          final copies = curNames.any((n) => n.startsWith(ImportNames.filePrefix));
          oldPhrase = (copies && await _oldFilesHoldPhrase(fromStore: true)) || await _oldFilesHoldPhrase(fromStore: false);
        }
      }
    }
    final facts = StartFacts(
      staging: s['staging'] == true,
      secure: s['secure'] == true,
      aside: s['aside'] == true,
      otherHolds: others.any((o) => o['opens'] != true || (holdsPhrase(o) && !brought.contains('${o['dir']}'))) ? Holds.phraseOrMaybe : Holds.nothing,
      plugin: b,
      pluginAbsorbed: absorbed,
      importFails: importFailed,
      store: store,
      phrase: phrase,
      keptPhrase: kept,
      keptPhraseReads: keptReads,
      unread: unread,
      marker: await WalletMarker.isSet(),
      oldPhrase: oldPhrase,
    );
    return (facts: facts, plugin: committed ? null : plugin, choices: choices, current: current, others: others, pluginChanged: pluginChanged);
  }
}
