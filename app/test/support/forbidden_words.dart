// forbidden_words.dart: default mode's forbidden words (DefaultWords.forbidden) as default_words_test reads
// them: a word, or its plural, and never a part of another word ("rail" in "trail" is not the word).

import 'package:ambra/src/data/default_words.dart';

/// Every forbidden word [s] says.
List<String> forbiddenIn(String s) => [
      for (final w in DefaultWords.forbidden)
        if (RegExp('(^|[^A-Za-z])${RegExp.escape(w)}(s|es)?(\$|[^A-Za-z])', caseSensitive: false).hasMatch(s)) w,
    ];
