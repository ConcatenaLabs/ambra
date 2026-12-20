// phrase_acts.dart: what the person does with recovery phrases on Android (design §5.9): pick one of two,
// open a kept phrase instead of the current one, use a kept phrase when none is current, delete one kept
// phrase, remove the wallet. Each change of phrases is ONE commit of the store, so a kill leaves all of it
// or none. Nothing here deletes a phrase the person has not been shown: Remove takes the current phrase
// only; a kept phrase goes only by its own Delete.

import 'dart:convert';

import 'package:ambra_secret_store/ambra_secret_store.dart';

import '../app_store.dart' show StoreUnreadable;
import '../funds_in_flight.dart' as funds;
import 'phrase_check.dart';
import 'secret_start.dart';
import 'value_rule.dart';

/// A valid phrase kept beside the current one, under its own name.
class KeptPhrase {
  const KeptPhrase({required this.name, required this.phrase, required this.from, this.at});
  final String name;
  final String phrase;

  /// Where it came from: `readable` / `encrypted` (the two phrases of the earlier storage), `opened before`
  /// (the wallet that was open before another), `late` (read later from the earlier storage), `aside.<n>`.
  final String from;

  /// When it was set aside (UTC), when known.
  final DateTime? at;
}

/// Records with funds are in flight (or a store that may hold them cannot be read): the phrase that drives
/// them is not changed, removed or replaced.
class FundsInFlight implements Exception {
  const FundsInFlight(this.records);
  final List<String> records;

  /// The one sentence every refused act shows.
  String get sentence => 'Not while trades are in progress. They continue with the wallet they were started with, and '
      'no other wallet is opened, removed or replaced until they are finished.\n\n${records.join('\n')}';
  @override
  String toString() => 'FundsInFlight(${records.length})';
}

/// Every act that changes, removes or replaces the phrase that drives the records.
enum PhraseAct { pick, openInstead, useKept, remove, newPhrase, setUpAgain }

abstract final class PhraseActs {
  /// The records with funds in flight (each store's own rule); a store that cannot be read is a line too.
  /// A test sets its own.
  static Future<List<String>> Function() inFlight = funds.fundsInFlight;

  /// The phrase the released app's next start would open on this phone, when it can be told: the choice
  /// marked used last, else the phrase the earlier storage's files (or the store's copies of them) make live.
  /// A test sets its own.
  static Future<String?> Function() releasedPhrase = _releasedPhrase;

  /// Whether the current store opens (Set up again is offered only where it does not). A test sets its own.
  static Future<bool> Function() storeOpens = _storeOpens;

  /// THE GATE: whether [act] may change the phrase now ([target]: the phrase it would open). Records carry no
  /// owner, so the wallet that is open drives every record in flight: while any is (or a store that may hold
  /// one cannot be read: "cannot tell"), the only change allowed is opening the phrase the released start
  /// would open. Set up again is allowed where the store does not open: nothing in it is driven by any phrase
  /// then, and it deletes nothing (its records come back found again when it opens). Throws [FundsInFlight].
  static Future<void> gate(PhraseAct act, {String? target}) async {
    if (act == PhraseAct.setUpAgain && !await storeOpens()) return;
    final List<String> f;
    try {
      f = await inFlight();
    } catch (_) {
      throw const FundsInFlight(['Trades in progress could not be read']);
    }
    if (f.isEmpty) return;
    if (target != null && act != PhraseAct.remove && act != PhraseAct.setUpAgain) {
      String? p;
      try {
        p = await releasedPhrase();
      } catch (_) {}
      if (p != null && p.trim() == target.trim()) return;
      // No phrase on this phone can be told to be the one the released start would open (its own files and
      // the copies of them do not read, no pick waits): the person's own words are the only way to a wallet,
      // so Restore and Create are not refused then (a stated limit); nothing kept is opened over the trades.
      if (p == null && act == PhraseAct.newPhrase) return;
    }
    throw FundsInFlight(f);
  }

  /// The wallet marker after a phrase is committed: a marker that cannot be written does not undo the act.
  static Future<void> _marker() async {
    try {
      await WalletMarker.set();
    } catch (_) {}
  }

  static Future<bool> _storeOpens() async {
    try {
      await SecretStore.open();
      final facts = await SecretStore.startFacts();
      final current = facts['current'];
      if (current is! Map || current['opens'] != true) return false;
      return (await StoreRead.of(StoreNames.phrase)).state != ReadState.unreadable;
    } catch (_) {
      return false;
    }
  }

  /// Whether [error] happened after a journal commit was already written to disk (an apply step failed).
  static bool isCommitPending(Object error) =>
      (error is SecretStoreException && error.error == SecretStoreError.commitPending) ||
      (error is StoreUnreadable && error.why.startsWith('commitPending:'));

  /// What an act's error handler tells the person: never "Nothing was changed" once a commit is on disk.
  static String actErrorMessage(Object error, {String prefix = 'That did not finish.'}) => isCommitPending(error)
      ? '$prefix The action may have completed; restart Ambra to check.'
      : '$prefix Nothing was changed; try again.';

  static Future<String?> _releasedPhrase() async {
    for (final n in (await SecretStore.names()).where((n) => n.startsWith(ImportNames.choicePrefix))) {
      try {
        final m = jsonDecode((await SecretStore.read(n))!);
        if (m is Map && m['usedLast'] == true && isValidPhrase('${m['phrase'] ?? ''}')) {
          return '${m['phrase']}'.trim();
        }
      } catch (_) {}
    }
    final copies = (await SecretStore.names()).any((n) => n.startsWith(ImportNames.filePrefix));
    Map<String, Object?>? read;
    if (copies) {
      try {
        final fromStore = await SecretStore.readPluginFiles(fromStore: true);
        if (fromStore['present'] == true) read = fromStore;
      } catch (_) {}
    }
    if (read == null) {
      final onPhone = await SecretStore.readPluginFiles(fromStore: false);
      if (onPhone['present'] == true) read = onPhone;
    }
    if (read == null) return null;
    final s = sourcesFrom(read);
    final r = applyValueRule(s);
    final live = r.current[StoreNames.phrase];
    if (live != null) return live.trim();
    for (final c in r.phraseChoices) {
      if (c.usedLast) return c.phrase.trim();
    }
    if (s.rUnread.contains(StoreNames.phrase)) {
      final espPhrase = !s.espOpens
          ? s.r[StoreNames.phrase]
          : (s.r.containsKey(StoreNames.phrase) && !s.rNotMoved.contains(StoreNames.phrase)
              ? s.r[StoreNames.phrase]
              : s.e[StoreNames.phrase]);
      if (espPhrase != null && isValidPhrase(espPhrase)) return espPhrase.trim();
    }
    return null;
  }

  static String _stamp() => DateTime.now().toUtc().toIso8601String();

  static String _keptName(int i) => '${ImportNames.keptPhrasePrefix}${DateTime.now().toUtc().microsecondsSinceEpoch}.$i';

  static String _keptValue(String phrase, String from) =>
      jsonEncode({'store': StoreNames.phrase, 'value': phrase, 'from': from, 'at': _stamp()});

  /// Every valid phrase kept in the current store, the oldest first.
  static Future<List<KeptPhrase>> kept() async {
    final out = <KeptPhrase>[];
    final names = await SecretStore.names();
    // A choice is listed only when its partner does not read (no pick can be shown): then it is a phrase
    // kept on this phone like any other.
    final choices = names.where((n) => n.startsWith(ImportNames.choicePrefix)).toList();
    final validChoices = <KeptPhrase>[];
    for (final n in choices) {
      try {
        final raw = await SecretStore.read(n);
        if (raw == null) continue;
        final m = jsonDecode(raw);
        if (m is! Map) continue;
        final p = '${m['phrase'] ?? ''}'.trim();
        if (!isValidPhrase(p)) continue;
        validChoices.add(KeptPhrase(name: n, phrase: p, from: '${m['from'] ?? ''}', at: DateTime.tryParse('${m['at'] ?? ''}')));
      } catch (_) {}
    }
    if (validChoices.length == 1) out.add(validChoices.single);
    for (final n in names.where((n) => n.startsWith(ImportNames.keptPhrasePrefix))) {
      String? raw;
      try {
        raw = await SecretStore.read(n);
      } catch (_) {
        continue; // a kept phrase that does not read is not offered, and stays (row 9 says one may be kept)
      }
      if (raw == null) continue;
      try {
        final m = jsonDecode(raw) as Map;
        final p = '${m['value'] ?? m['phrase']}'.trim();
        if (!isValidPhrase(p)) continue;
        out.add(KeptPhrase(name: n, phrase: p, from: '${m['from'] ?? ''}', at: DateTime.tryParse('${m['at'] ?? ''}')));
      } catch (_) {}
    }
    out.sort((a, b) => (a.at ?? DateTime(0)).compareTo(b.at ?? DateTime(0)));
    return out;
  }

  /// The pick between two phrases (row 12), as one commit: the chosen phrase written, every other kept, the
  /// choices gone. While records with funds are in flight only the phrase used last can be chosen: the
  /// released app's next start would open that one and drive every record with it.
  static Future<void> pick(PhraseChoice chosen, List<PhraseChoice> all) async {
    await gate(PhraseAct.pick, target: chosen.usedLast ? chosen.phrase : '');
    final names = await SecretStore.names();
    var i = 0;
    await SecretStore.commit(
      writes: {
        StoreNames.phrase: chosen.phrase,
        for (final c in all.where((c) => c.phrase != chosen.phrase)) _keptName(++i): _keptValue(c.phrase, c.from.name),
      },
      deletes: [for (final n in names) if (n.startsWith(ImportNames.choicePrefix)) n],
    );
    await _marker();
  }

  /// Open a kept phrase instead of the current one, as one commit: the current phrase becomes a kept one.
  /// Refused while records with funds are in flight ([FundsInFlight] says which).
  static Future<void> openInstead(KeptPhrase k) async {
    await gate(PhraseAct.openInstead, target: k.phrase);
    final current = await SecretStore.read(StoreNames.phrase);
    await SecretStore.commit(
      writes: {
        StoreNames.phrase: k.phrase,
        if (current != null && current.trim() != k.phrase) _keptName(1): _keptValue(current.trim(), 'opened before'),
      },
      deletes: [k.name],
    );
    await _marker();
  }

  /// No current phrase (row 9): a kept phrase becomes the current one, as one commit.
  static Future<void> useKept(KeptPhrase k) async {
    await gate(PhraseAct.useKept, target: k.phrase);
    await SecretStore.commit(writes: {StoreNames.phrase: k.phrase}, deletes: [k.name]);
    await _marker();
  }

  /// One kept phrase deleted: only after it has been shown and the person confirmed (the screen's rule).
  static Future<void> deleteKept(KeptPhrase k) => SecretStore.delete(k.name);

  /// Removing the wallet: the current phrase and its lock setting only (the plugin's removeWallet); kept
  /// phrases stay, and the next start shows them.
  static Future<void> removeWallet() async {
    await gate(PhraseAct.remove);
    await SecretStore.removeWallet();
    try {
      await WalletMarker.clear();
    } catch (_) {
      // The phrase removal is committed; a marker that cannot be cleared does not undo it.
    }
  }
}
