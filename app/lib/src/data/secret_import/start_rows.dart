// start_rows.dart: what the app does at start, from the facts it reads (design §6). Pure, so every
// combination of the facts can be run through it in a test. The rows are tried in order and the first
// that matches wins, so every combination falls to exactly one row; the last row is the rest.

/// The plugin's files, read only when no store has committed.
enum PluginFiles { none, parses, noneParses }

/// The current store.
enum StoreState { opens, unavailable, unavailableTwoBoots }

/// Its phrase.
enum PhraseState { reads, absent, damaged }

/// What the start can offer or do.
enum Act {
  notReady,
  readOnly,
  discardStagingAndImport,
  import,
  tryAgain,
  showPhraseFromOldStorage,
  continueWithout,
  buildStore,
  create,
  createBehindWarning,
  restore,
  useKeptPhrase,
  restart,
  setUpAgain,
  openWallet,
  partNotReadLine,
}

class StartFacts {
  const StartFacts({
    this.secure = false,
    this.staging = false,
    this.aside = false,
    this.plugin = PluginFiles.none,
    this.importFails = false,
    this.importFailedTwoBoots = false,
    this.store = StoreState.opens,
    this.phrase = PhraseState.absent,
    this.keptPhrase = false,
    this.keptPhraseReads = false,
    this.unreadMayBePhrase = false,
    this.unread = false,
    this.marker = false,
    this.job = false,
  });

  /// A: the directories.
  final bool secure, staging, aside;

  /// B: the plugin's files (read only when neither `secure.*` nor `aside.*` exists).
  final PluginFiles plugin;

  /// The import fails as a whole (design §5.8), in this boot / in two boots running.
  final bool importFails, importFailedTwoBoots;

  /// C, D: the current store and its phrase (only when `secure.*` exists).
  final StoreState store;
  final PhraseState phrase;

  /// K: a phrase kept beside or a damaged phrase set aside (and whether one reads), an unread entry
  /// that may be a phrase, an `aside.*` directory.
  final bool keptPhrase, keptPhraseReads, unreadMayBePhrase;

  /// `import.unread` exists.
  final bool unread;

  /// W: the wallet marker. J: the caller is the background job.
  final bool marker, job;

  bool get k => keptPhrase || unreadMayBePhrase || aside;
}

class StartRow {
  const StartRow(this.number, this.acts);
  final int number;
  final Set<Act> acts;
  @override
  String toString() => 'row $number $acts';
}

/// The start's decision: the first row that matches.
StartRow startRow(StartFacts f) {
  final committed = f.secure || f.aside;
  // 1. The background job only reads, and never imports, builds or sets aside.
  if (f.job) {
    final opens = f.secure && f.store == StoreState.opens && f.phrase == PhraseState.reads;
    return StartRow(1, {opens ? Act.readOnly : Act.notReady});
  }
  if (!committed) {
    // 2. An unfinished import: discarded, and the import runs again from the plugin's files.
    if (f.staging && f.plugin != PluginFiles.none) return const StartRow(2, {Act.discardStagingAndImport});
    // 3. The plugin's files read: the import.
    if (f.plugin == PluginFiles.parses && !f.importFails) return const StartRow(3, {Act.import});
    // 4. They are present and do not read, or the import failed as a whole.
    if (f.plugin != PluginFiles.none) {
      return StartRow(4, {
        Act.tryAgain,
        Act.showPhraseFromOldStorage,
        if (f.importFailedTwoBoots) Act.continueWithout,
      });
    }
    // 5, 6. Neither plugin file exists: a store is built.
    if (f.marker) return const StartRow(5, {Act.buildStore, Act.restore, Act.createBehindWarning});
    return const StartRow(6, {Act.buildStore, Act.create, Act.restore});
  }
  // 7. Only `aside.*`: Set up again was cut off before its new store was made.
  if (!f.secure) return const StartRow(7, {Act.buildStore, Act.restore, Act.useKeptPhrase, Act.createBehindWarning});
  // 8. The store does not open.
  if (f.store != StoreState.opens) {
    return StartRow(8, {Act.restart, if (f.store == StoreState.unavailableTwoBoots) Act.setUpAgain});
  }
  // 9. No phrase that reads, and something that may be a phrase is kept.
  if (f.phrase != PhraseState.reads && f.k) {
    return StartRow(9, {
      Act.restore,
      if (f.keptPhraseReads) Act.useKeptPhrase,
      if (f.unread) Act.tryAgain,
      Act.createBehindWarning,
    });
  }
  // 10, 11. No phrase and nothing kept.
  if (f.phrase == PhraseState.absent && f.marker) return const StartRow(10, {Act.restore, Act.createBehindWarning});
  if (f.phrase == PhraseState.absent) return const StartRow(11, {Act.create, Act.restore});
  // 12. The phrase is damaged and nothing else is kept.
  if (f.phrase == PhraseState.damaged) return const StartRow(12, {Act.restore});
  // 13. The rest: the phrase reads.
  return StartRow(13, {Act.openWallet, if (f.unread) Act.partNotReadLine});
}
