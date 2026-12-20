import 'package:ambra/src/data/default_words.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('preparing funds names their purpose, time, and the screen to keep open', () {
    expect(DefaultWords.forbidden, contains('Ark'));
    for (final purpose in ['staked', 'sent confidentially', 'sent', 'mixed']) {
      for (final minutes in <int?>[null, 1, 14]) {
        final words = DefaultWords.movingOut('40,000 tSEQ', purpose, minutes);
        expect(words, startsWith('Getting 40,000 tSEQ ready to be $purpose.'));
        expect(words, endsWith('Keep this screen open.'));
        expect(words, contains(minutes == null ? 'Ready shortly.' :
            'Ready within $minutes minute${minutes == 1 ? '' : 's'}.'));
      }
      expect(DefaultWords.movingWaits('40,000 tSEQ', purpose),
          startsWith('40,000 tSEQ is not ready to be $purpose yet:'));
    }
    for (final words in DefaultWords.all()) {
      expect(RegExp(r'\bark\b', caseSensitive: false).hasMatch(words), isFalse);
    }
  });

  test('default mode\'s sentences say none of the contract\'s forbidden words', () {
    for (final s in DefaultWords.all()) {
      for (final w in DefaultWords.forbidden) {
        // A word, not a part of one ("rail" in "trail" is not the word).
        final hit = RegExp('(^|[^A-Za-z])${RegExp.escape(w)}(s|es)?(\$|[^A-Za-z])', caseSensitive: false).hasMatch(s);
        expect(hit, isFalse, reason: '"$s" says "$w"');
      }
    }
  });
}
