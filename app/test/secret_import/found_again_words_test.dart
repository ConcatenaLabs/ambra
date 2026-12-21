// found_again_words_test.dart: Found on this phone is reachable in default mode, so every title it makes says
// none of default mode's forbidden words (DefaultWords.forbidden): an earlier entry's, for every setting and
// record list the import can keep one of, and a record's, for every record list. The screen as it is shown,
// sentences included, is read word by word in earlier_entry_test.

import 'package:ambra/src/data/secret_import/value_rule.dart';
import 'package:ambra/src/screens/found_again_screen.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/forbidden_words.dart';

/// Every store an earlier entry can be kept under: each setting and each record list (a trade list's earlier
/// single record is kept under its list), and a name the screen does not know.
final _earlierStores = <String>{
  ...StoreNames.nodeGroup,
  ...StoreNames.afterMoveValues,
  '${StoreNames.sitesPrefix}w1',
  StoreNames.refCurrency,
  ...StoreNames.recordStoreKeys,
  for (final legacy in StoreNames.tradeLists.values) StoreNames.recordStoreForKey(legacy)!,
  'ambra.something.else',
};

void main() {
  test('the reading catches the words the earlier titles said', () {
    expect(forbiddenIn('An earlier leaf wallet operator'), containsAll(['leaf', 'operator']));
    expect(forbiddenIn('An earlier leaf node password'), containsAll(['leaf', 'node']));
    expect(forbiddenIn('A Lightning transfer'), ['Lightning']);
    expect(forbiddenIn('A channel move'), ['channel']);
    expect(forbiddenIn('An earlier wallet connection setting'), isEmpty);
  });

  test('every store the import can keep an earlier entry of has a title', () {
    for (final n in [...StoreNames.nodeGroup, ...StoreNames.afterMoveValues, '${StoreNames.sitesPrefix}w1', StoreNames.refCurrency, ...StoreNames.recordStoreKeys]) {
      expect(StoreNames.encryptedFirst(n), isTrue, reason: n);
      expect(earlierEntryTitle(n), isNot('An earlier setting'), reason: '$n has a title of its own');
    }
    expect(recordKinds.keys.toSet(), StoreNames.recordStoreKeys, reason: 'every record list has its kind in words');
  });

  test('every earlier entry\'s title says no forbidden word, and never a storage name', () {
    for (final store in _earlierStores) {
      final title = earlierEntryTitle(store);
      expect(forbiddenIn(title), isEmpty, reason: '"$title" ($store)');
      expect(title, isNot(contains('ambra.')), reason: title);
    }
  });

  test('every record\'s title says no forbidden word, and never a storage name', () {
    for (final store in [...StoreNames.recordStoreKeys, 'ambra.something.else']) {
      for (final id in ['a', 'b:0', '0123456789abcdef0123456789abcdef']) {
        final title = recordTitle(store, id);
        expect(forbiddenIn(title), isEmpty, reason: '"$title" ($store)');
        expect(title, isNot(contains('ambra.')), reason: title);
      }
    }
  });

  test('the settings\' titles tell each kind apart', () {
    final settings = [...StoreNames.nodeGroup, ...StoreNames.afterMoveValues, StoreNames.refCurrency, '${StoreNames.sitesPrefix}w1'];
    expect({for (final n in settings) earlierEntryTitle(n)}, hasLength(settings.length));
  });
}
