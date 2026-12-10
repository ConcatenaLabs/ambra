// The start rows (design §6) over every combination of the facts the start reads.

import 'package:ambra/src/data/secret_import/start_rows.dart';
import 'package:flutter_test/flutter_test.dart';

/// Every combination of the facts.
Iterable<StartFacts> _all() sync* {
  const b = [false, true];
  for (final secure in b) {
    for (final staging in b) {
      for (final aside in b) {
        for (final plugin in PluginFiles.values) {
          for (final importFails in b) {
            for (final twoBoots in b) {
              for (final store in StoreState.values) {
                for (final phrase in PhraseState.values) {
                  for (final kept in b) {
                    for (final keptReads in b) {
                      for (final unreadPhrase in b) {
                        for (final unread in b) {
                          for (final marker in b) {
                            for (final job in b) {
                              if (keptReads && !kept) continue;
                              if (unreadPhrase && !unread) continue;
                              if (twoBoots && !importFails) continue;
                              // A kept phrase and `import.unread` are files of the current store: no
                              // combination has them without a `secure.*` directory.
                              if (!secure && (kept || unread)) continue;
                              yield StartFacts(
                                secure: secure,
                                staging: staging,
                                aside: aside,
                                plugin: plugin,
                                importFails: importFails,
                                importFailedTwoBoots: twoBoots,
                                store: store,
                                phrase: phrase,
                                keptPhrase: kept,
                                keptPhraseReads: keptReads,
                                unreadMayBePhrase: unreadPhrase,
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

/// Where a phrase may be, from the primitive facts and not from the rows' own conditions: in the store
/// (its phrase reads or is damaged), kept beside, unread, in an aside directory, or in the plugin's
/// files while no store has committed (an import's staging directory included). After a commit the
/// plugin's files hold no phrase the store does not also hold, current, kept or unread (design §5.6,
/// §5.7, §5.10).
bool _phraseMayBe(StartFacts f) {
  final committed = f.secure || f.aside;
  return (f.secure && f.phrase != PhraseState.absent) ||
      f.keptPhrase ||
      f.unreadMayBePhrase ||
      f.aside ||
      (!committed && f.plugin != PluginFiles.none);
}

void main() {
  test('every combination: one row, a way forward, and plain Create only when no phrase can be anywhere', () {
    var n = 0;
    final rows = <int, int>{};
    for (final f in _all()) {
      final row = startRow(f);
      n++;
      rows[row.number] = (rows[row.number] ?? 0) + 1;
      final why = '$row for secure=${f.secure} staging=${f.staging} aside=${f.aside} plugin=${f.plugin} '
          'fails=${f.importFails} store=${f.store} phrase=${f.phrase} kept=${f.keptPhrase} '
          'unreadPhrase=${f.unreadMayBePhrase} marker=${f.marker} job=${f.job}';
      expect(row.acts, isNotEmpty, reason: 'a dead end: $why');
      if (row.acts.contains(Act.create)) {
        expect(_phraseMayBe(f), isFalse, reason: 'Create offered while a phrase may be kept: $why');
      }
      if (f.job) {
        expect(row.acts.intersection({Act.import, Act.buildStore, Act.create, Act.setUpAgain, Act.discardStagingAndImport}),
            isEmpty, reason: 'the background job changed something: $why');
      }
      if (_phraseMayBe(f) && !f.job && row.acts.contains(Act.createBehindWarning)) {
        expect(row.acts, contains(Act.restore), reason: 'Create behind a warning without Restore: $why');
      }
      if (row.number == 4) {
        expect(row.acts.contains(Act.create) || row.acts.contains(Act.createBehindWarning), isFalse, reason: why);
      }
      if (f.unread && !f.job && row.number >= 9) {
        expect(row.acts.contains(Act.tryAgain) || row.acts.contains(Act.partNotReadLine) || row.number == 12 || row.number == 10 || row.number == 11,
            isTrue,
            reason: 'an unread part with no retry: $why');
      }
    }
    // ignore: avoid_print
    print('START ROWS: $n combinations; rows reached ${(rows.keys.toList()..sort()).map((k) => '$k:${rows[k]}').join(' ')}');
    expect(rows.keys.toSet(), {for (var i = 1; i <= 13; i++) i}, reason: 'every row is reachable');
  });
}
