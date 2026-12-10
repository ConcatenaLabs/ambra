// phrase_acts.dart: what the person does with recovery phrases on Android (design §5.9): pick one of two,
// open a kept phrase instead of the current one, use a kept phrase when none is current, delete one kept
// phrase, remove the wallet. Each change of phrases is ONE commit of the store, so a kill leaves all of it
// or none. Nothing here deletes a phrase the person has not been shown: Remove takes the current phrase
// only; a kept phrase goes only by its own Delete.

import 'dart:convert';

import 'package:ambra_secret_store/ambra_secret_store.dart';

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

/// Records with funds are in flight: the phrase that drives them is not exchanged for another.
class FundsInFlight implements Exception {
  const FundsInFlight(this.records);
  final List<String> records;
  @override
  String toString() => 'FundsInFlight(${records.length})';
}

abstract final class PhraseActs {
  /// The records with funds in flight (each store's own rule); a test sets its own.
  static Future<List<String>> Function() inFlight = funds.fundsInFlight;

  static String _stamp() => DateTime.now().toUtc().toIso8601String();

  static String _keptName(int i) => '${ImportNames.keptPhrasePrefix}${DateTime.now().toUtc().microsecondsSinceEpoch}.$i';

  static String _keptValue(String phrase, String from) =>
      jsonEncode({'store': StoreNames.phrase, 'value': phrase, 'from': from, 'at': _stamp()});

  /// Every valid phrase kept in the current store, the oldest first.
  static Future<List<KeptPhrase>> kept() async {
    final out = <KeptPhrase>[];
    for (final n in (await SecretStore.names()).where((n) => n.startsWith(ImportNames.keptPhrasePrefix))) {
      final raw = await SecretStore.read(n);
      if (raw == null) continue;
      try {
        final m = jsonDecode(raw) as Map;
        final p = '${m['value']}'.trim();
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
    if (!chosen.usedLast) {
      final f = await inFlight();
      if (f.isNotEmpty) throw FundsInFlight(f);
    }
    final names = await SecretStore.names();
    var i = 0;
    await SecretStore.commit(
      writes: {
        StoreNames.phrase: chosen.phrase,
        for (final c in all.where((c) => c.phrase != chosen.phrase)) _keptName(++i): _keptValue(c.phrase, c.from.name),
      },
      deletes: [for (final n in names) if (n.startsWith(ImportNames.choicePrefix)) n],
    );
    await WalletMarker.set();
  }

  /// Open a kept phrase instead of the current one, as one commit: the current phrase becomes a kept one.
  /// Refused while records with funds are in flight ([FundsInFlight] says which).
  static Future<void> openInstead(KeptPhrase k) async {
    final f = await inFlight();
    if (f.isNotEmpty) throw FundsInFlight(f);
    final current = await SecretStore.read(StoreNames.phrase);
    await SecretStore.commit(
      writes: {
        StoreNames.phrase: k.phrase,
        if (current != null && current.trim() != k.phrase) _keptName(1): _keptValue(current.trim(), 'opened before'),
      },
      deletes: [k.name],
    );
    await WalletMarker.set();
  }

  /// No current phrase (row 9): a kept phrase becomes the current one, as one commit.
  static Future<void> useKept(KeptPhrase k) async {
    await SecretStore.commit(writes: {StoreNames.phrase: k.phrase}, deletes: [k.name]);
    await WalletMarker.set();
  }

  /// One kept phrase deleted: only after it has been shown and the person confirmed (the screen's rule).
  static Future<void> deleteKept(KeptPhrase k) => SecretStore.delete(k.name);

  /// Removing the wallet: the current phrase and its lock setting only (the plugin's removeWallet); kept
  /// phrases stay, and the next start shows them.
  static Future<void> removeWallet() async {
    await SecretStore.removeWallet();
    await WalletMarker.clear();
  }
}
