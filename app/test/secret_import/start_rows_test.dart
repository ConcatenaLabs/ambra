// The start rows (design §6) over every combination of the facts the start reads, and over every path of
// acts: a row's act changes the facts, and the start reads them again.

import 'package:ambra/src/data/secret_import/start_rows.dart';
import 'package:flutter_test/flutter_test.dart';

/// Every combination of the facts that can occur together.
Iterable<StartFacts> _all() sync* {
  const b = [false, true];
  for (final staging in b) {
    for (final secure in b) {
      for (final aside in b) {
        for (final other in Holds.values) {
          for (final plugin in PluginFiles.values) {
            for (final absorbed in b) {
              for (final fails in b) {
                for (final twoBoots in b) {
                  for (final store in StoreState.values) {
                    for (final phrase in PhraseState.values) {
                      for (final kept in b) {
                        for (final keptReads in b) {
                          for (final unread in b) {
                            for (final marker in b) {
                              for (final job in b) {
                                final committed = secure || aside;
                                if (keptReads && !kept) continue;
                                // Facts read from a store exist only where a store does.
                                if (!committed && (kept || unread || absorbed || other != Holds.nothing)) continue;
                                if (!secure && (phrase != PhraseState.absent || store != StoreState.opens)) continue;
                                if (absorbed && plugin == PluginFiles.none) continue;
                                if (committed && (twoBoots || fails)) continue;
                                yield StartFacts(
                                  staging: staging,
                                  secure: secure,
                                  aside: aside,
                                  otherHolds: other,
                                  plugin: plugin,
                                  pluginAbsorbed: absorbed,
                                  importFails: fails,
                                  failedTwoBoots: twoBoots,
                                  store: store,
                                  phrase: phrase,
                                  keptPhrase: kept,
                                  keptPhraseReads: keptReads,
                                  unread: unread,
                                  marker: marker,
                                  job: job,
                                );
                              }
                            }
                          }
                        }
                      }
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
  }
}

/// It is KNOWN that no phrase can be anywhere: judged from the facts themselves, not from the rows.
bool _noPhraseAnywhere(StartFacts f) =>
    !f.staging &&
    !(f.secure && f.phrase != PhraseState.absent) &&
    !(f.secure && f.store != StoreState.opens) &&
    f.otherHolds == Holds.nothing &&
    !f.keptPhrase &&
    !f.unread &&
    (f.plugin == PluginFiles.none || f.pluginAbsorbed);

String _why(StartRow row, StartFacts f) =>
    '$row for staging=${f.staging} secure=${f.secure} aside=${f.aside} other=${f.otherHolds} plugin=${f.plugin} '
    'absorbed=${f.pluginAbsorbed} fails=${f.importFails} store=${f.store} phrase=${f.phrase} kept=${f.keptPhrase} '
    'unread=${f.unread} marker=${f.marker} job=${f.job}';

/// The facts after a row's automatic act, for each outcome that act can have; empty when the row waits for
/// the person.
List<StartFacts> _after(StartFacts f, StartRow row) {
  StartFacts copy({
    bool? staging,
    bool? secure,
    PluginFiles? plugin,
    bool? absorbed,
    bool? fails,
    PhraseState? phrase,
    bool? unread,
  }) =>
      StartFacts(
        staging: staging ?? f.staging,
        secure: secure ?? f.secure,
        aside: f.aside,
        otherHolds: f.otherHolds,
        plugin: plugin ?? f.plugin,
        pluginAbsorbed: absorbed ?? f.pluginAbsorbed,
        importFails: fails ?? false,
        failedTwoBoots: false,
        store: f.store,
        phrase: phrase ?? f.phrase,
        keptPhrase: f.keptPhrase,
        keptPhraseReads: f.keptPhraseReads,
        unread: unread ?? f.unread,
        marker: f.marker,
        job: f.job,
      );
  if (row.acts.contains(Act.discardStaging)) return [copy(staging: false)];
  if (row.acts.contains(Act.import)) {
    // The import commits a store holding import.done, with what it brought, or it fails as a whole.
    return [
      for (final phrase in [PhraseState.reads, PhraseState.absent, PhraseState.twoToPick])
        for (final unread in [false, true]) copy(secure: true, absorbed: true, phrase: phrase, unread: unread),
      copy(fails: true),
    ];
  }
  if (row.acts.contains(Act.buildStore)) return [copy(secure: true, phrase: PhraseState.absent)];
  return const [];
}

void main() {
  test('every combination: one row, a way forward, plain Create only when no phrase can be anywhere', () {
    var n = 0;
    final rows = <int, int>{};
    for (final f in _all()) {
      final row = startRow(f);
      n++;
      rows[row.number] = (rows[row.number] ?? 0) + 1;
      final why = _why(row, f);
      expect(row.acts, isNotEmpty, reason: 'a dead end: $why');
      if (row.acts.contains(Act.create)) {
        expect(_noPhraseAnywhere(f), isTrue, reason: 'plain Create while a phrase may be kept: $why');
      }
      if (f.job) {
        expect(
            row.acts.intersection({Act.import, Act.buildStore, Act.create, Act.setUpAgain, Act.discardStaging}),
            isEmpty,
            reason: 'the background job changed something: $why');
      }
      if (row.acts.contains(Act.createBehindWarning)) expect(row.acts, contains(Act.restore), reason: why);
      if (row.number == 4) expect(row.acts.intersection({Act.create, Act.createBehindWarning}), isEmpty, reason: why);
      if (row.acts.contains(Act.useKeptPhrase)) expect(f.keptPhraseReads, isTrue, reason: 'offers a kept phrase that does not read: $why');
      if (f.phrase == PhraseState.twoToPick && f.secure && f.store == StoreState.opens && !f.staging && !f.job) {
        expect(row.acts, {Act.openEveryStore, Act.pickPhrase}, reason: 'two phrases: only the pick: $why');
      }
      if (!f.job && f.unread && (row.number == 9 || row.number == 13)) {
        expect(row.acts, contains(Act.retryUnread), reason: 'an unread part with no retry: $why');
      }
    }
    // ignore: avoid_print
    print('START ROWS: $n combinations; rows reached ${(rows.keys.toList()..sort()).map((k) => '$k:${rows[k]}').join(' ')}');
    expect(rows.keys.toSet(), {for (var i = 1; i <= 13; i++) i}, reason: 'every row is reachable');
  });

  test('every path of acts ends at a row that waits for the person, in few steps, never offering plain Create over a phrase', () {
    var paths = 0, longest = 0;
    for (final start in _all().where((f) => !f.job)) {
      var frontier = [(start, 0)];
      while (frontier.isNotEmpty) {
        final next = <(StartFacts, int)>[];
        for (final (f, depth) in frontier) {
          final row = startRow(f);
          if (row.acts.contains(Act.create)) {
            expect(_noPhraseAnywhere(f), isTrue, reason: 'plain Create on a path: ${_why(row, f)}');
          }
          final after = _after(f, row);
          if (after.isEmpty) {
            paths++;
            if (depth > longest) longest = depth;
            continue;
          }
          expect(depth, lessThan(4), reason: 'a loop of acts: ${_why(row, f)}');
          next.addAll([for (final a in after) (a, depth + 1)]);
        }
        frontier = next;
      }
    }
    // ignore: avoid_print
    print('START PATHS: $paths paths, the longest $longest automatic acts');
  });

  test('named states', () {
    // A finished-looking staging directory with no plugin file: discarded, never used, never plain Create.
    expect(startRow(const StartFacts(staging: true)).acts, {Act.discardStaging});
    // Continue without it, then an unread entry that is not a possible phrase: row 9, never plain Create.
    final r = startRow(const StartFacts(secure: true, plugin: PluginFiles.noneParses, pluginAbsorbed: true, unread: true));
    expect(r.number, 9);
    expect(r.acts, isNot(contains(Act.create)));
    // A lower secure.<n> holding a phrase beside an empty highest one is not "no phrase".
    expect(startRow(const StartFacts(secure: true, otherHolds: Holds.phraseOrMaybe)).number, 9);
    // A highest store that does not open is never "no phrase anywhere".
    expect(startRow(const StartFacts(secure: true, store: StoreState.unavailable)).number, 8);
    // A damaged phrase and nothing else: Restore (row 9), never the wallet.
    expect(startRow(const StartFacts(secure: true, phrase: PhraseState.damaged)).number, 9);
    // Plugin files a store has not absorbed: Show my recovery phrase is offered with Restore.
    expect(startRow(const StartFacts(secure: true, plugin: PluginFiles.parses)).acts, contains(Act.showPhraseFromOldStorage));
    // A file that does not parse: Restore and Try again, never an offer to show a phrase it cannot read.
    final r4 = startRow(const StartFacts(plugin: PluginFiles.noneParses));
    expect(r4.number, 4);
    expect(r4.acts, containsAll([Act.restore, Act.tryAgain]));
    expect(r4.acts, isNot(contains(Act.showPhraseFromOldStorage)));
  });
}
