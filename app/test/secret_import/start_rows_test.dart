// The start rows (design §6) over every combination of the facts the start reads.

import 'package:ambra/src/data/secret_import/start_rows.dart';
import 'package:flutter_test/flutter_test.dart';

/// Every combination of the facts that can occur together.
Iterable<StartFacts> _all() sync* {
  const b = [false, true];
  for (final staging in Staging.values) {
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
                                if (committed && (twoBoots || fails)) continue;
                                // Facts read from a store exist only where a store does; the import's
                                // record of the plugin's files lives in a store.
                                if (!committed && (kept || unread || absorbed || other != Holds.nothing)) continue;
                                if (absorbed && plugin == PluginFiles.none) continue;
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
    f.staging == Staging.none &&
    !(f.secure && f.phrase != PhraseState.absent) &&
    f.otherHolds == Holds.nothing &&
    !f.keptPhrase &&
    !f.unread &&
    (f.plugin == PluginFiles.none || f.pluginAbsorbed);

String _why(StartRow row, StartFacts f) =>
    '$row for staging=${f.staging} secure=${f.secure} aside=${f.aside} other=${f.otherHolds} plugin=${f.plugin} '
    'absorbed=${f.pluginAbsorbed} fails=${f.importFails} store=${f.store} phrase=${f.phrase} kept=${f.keptPhrase} '
    'unread=${f.unread} marker=${f.marker} job=${f.job}';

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
            row.acts.intersection({Act.import, Act.buildStore, Act.create, Act.setUpAgain, Act.commitStaging, Act.discardStaging}),
            isEmpty,
            reason: 'the background job changed something: $why');
      }
      if (row.acts.contains(Act.createBehindWarning)) expect(row.acts, contains(Act.restore), reason: why);
      if (row.number == 5) expect(row.acts.intersection({Act.create, Act.createBehindWarning}), isEmpty, reason: why);
      if (row.acts.contains(Act.useKeptPhrase)) expect(f.keptPhraseReads, isTrue, reason: 'offers a kept phrase that does not read: $why');
      if (!f.job && (f.secure || f.aside) && f.staging == Staging.none && row.number != 9) {
        expect(row.acts, contains(Act.openEveryStore), reason: 'the other stores are not opened: $why');
      }
      if (!f.job && f.unread && row.number >= 10) {
        expect(row.acts, contains(Act.retryUnread), reason: 'an unread part with no retry: $why');
      }
    }
    // ignore: avoid_print
    print('START ROWS: $n combinations; rows reached ${(rows.keys.toList()..sort()).map((k) => '$k:${rows[k]}').join(' ')}');
    expect(rows.keys.toSet(), {for (var i = 1; i <= 14; i++) i}, reason: 'every row is reachable');
  });

  test('a staging directory is settled first, and then the start reads again', () {
    // A finished import's staging with the plugin's files present: renamed, then the wallet opens.
    expect(startRow(const StartFacts(staging: Staging.finished, plugin: PluginFiles.parses)).acts, {Act.commitStaging});
    // A half-built one with no plugin file: discarded; never plain Create while it is there.
    expect(startRow(const StartFacts(staging: Staging.halfBuilt)).acts, {Act.discardStaging});
    // Continue without it, then an unread entry that is not a possible phrase: still row 10, never plain Create.
    final r = startRow(const StartFacts(secure: true, plugin: PluginFiles.noneParses, pluginAbsorbed: true, unread: true));
    expect(r.number, 10);
    expect(r.acts, isNot(contains(Act.create)));
    // A lower secure.<n> holding a phrase beside an empty highest one is not "no phrase".
    expect(startRow(const StartFacts(secure: true, otherHolds: Holds.phraseOrMaybe)).number, 10);
  });
}
