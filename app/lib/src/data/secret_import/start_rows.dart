// start_rows.dart: what the app does at start, from the facts it reads (design §6). Pure, so every
// combination of the facts can be run through it in a test. The rows are tried in order and the first
// that matches wins, so every combination falls to exactly one row; the last row is the rest.
//
// Plain Create is offered only when it is KNOWN that no phrase can be anywhere: no phrase in any store
// directory, no unread entry, no plugin file the store has not absorbed. "Could not read" is never
// "nothing there".

/// The plugin's files.
enum PluginFiles { none, parses, noneParses }

/// A `staging.*` directory: none, finished (its check value opens and, when it is an import's, the
/// import's last value is written), or half-built (anything else).
enum Staging { none, finished, halfBuilt }

/// The highest `secure.*` directory.
enum StoreState { opens, unavailable, unavailableTwoBoots }

/// Its phrase.
enum PhraseState { reads, absent, damaged }

/// What any other directory (a lower `secure.*`, an `aside.*`) holds, once the start has tried to open it.
enum Holds { nothing, phraseOrMaybe }

/// What the start can offer or do.
enum Act {
  notReady,
  readOnly,
  commitStaging,
  discardStaging,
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
  openEveryStore,
  retryUnread,
  partNotReadLine,
}

class StartFacts {
  const StartFacts({
    this.staging = Staging.none,
    this.secure = false,
    this.aside = false,
    this.otherHolds = Holds.nothing,
    this.plugin = PluginFiles.none,
    this.pluginAbsorbed = false,
    this.importFails = false,
    this.failedTwoBoots = false,
    this.store = StoreState.opens,
    this.phrase = PhraseState.absent,
    this.keptPhrase = false,
    this.keptPhraseReads = false,
    this.unread = false,
    this.marker = false,
    this.job = false,
  });

  final Staging staging;

  /// Some `secure.*` / `aside.*` directory exists.
  final bool secure, aside;

  /// What the lower `secure.*` and the `aside.*` directories hold: a phrase, or something that may be one
  /// (a kept or damaged phrase, an unread entry, or a directory that does not open).
  final Holds otherHolds;

  /// The plugin's files, and whether a store holds the import's record of them (the import's last value).
  final PluginFiles plugin;
  final bool pluginAbsorbed;

  /// The import fails as a whole; and it, or the store, failed in two boots running.
  final bool importFails, failedTwoBoots;

  /// The highest `secure.*` and its phrase.
  final StoreState store;
  final PhraseState phrase;

  /// In any store that opens: a phrase kept beside or a damaged phrase set aside (and whether one reads);
  /// `import.unread` (any entry or file the import could not read: each may be a phrase).
  final bool keptPhrase, keptPhraseReads, unread;

  /// W: the wallet marker. J: the caller is the background job.
  final bool marker, job;

  /// K: something that may be a phrase is kept somewhere other than the current phrase.
  bool get k =>
      keptPhrase || unread || otherHolds == Holds.phraseOrMaybe || (plugin != PluginFiles.none && !pluginAbsorbed);
}

class StartRow {
  const StartRow(this.number, this.acts);
  final int number;
  final Set<Act> acts;
  @override
  String toString() => 'row $number $acts';
}

/// The start's decision: the first row that matches. Rows 2 and 3 settle a staging directory, after which
/// the start reads its facts again.
StartRow startRow(StartFacts f) {
  final committed = f.secure || f.aside;
  // 1. The background job only reads, and never imports, builds, renames or sets aside.
  if (f.job) {
    final opens = f.staging == Staging.none && f.secure && f.store == StoreState.opens && f.phrase == PhraseState.reads;
    return StartRow(1, {opens ? Act.readOnly : Act.notReady});
  }
  // 2, 3. A staging directory: a finished one is renamed and used; a half-built one is discarded (an
  //    import starts again from the plugin's files).
  if (f.staging == Staging.finished) return const StartRow(2, {Act.commitStaging});
  if (f.staging == Staging.halfBuilt) return const StartRow(3, {Act.discardStaging});
  if (!committed) {
    // 4. The plugin's files read: the import.
    if (f.plugin == PluginFiles.parses && !f.importFails) return const StartRow(4, {Act.import});
    // 5. They are present and do not read, or the import failed as a whole.
    if (f.plugin != PluginFiles.none) {
      return StartRow(5, {Act.tryAgain, Act.showPhraseFromOldStorage, if (f.failedTwoBoots) Act.continueWithout});
    }
    // 6, 7. Neither plugin file exists: a store is built.
    if (f.marker) return const StartRow(6, {Act.buildStore, Act.restore, Act.createBehindWarning});
    return const StartRow(7, {Act.buildStore, Act.create, Act.restore});
  }
  // 8. Only `aside.*`: Set up again was cut off before its new store was made.
  if (!f.secure) {
    return StartRow(8, {Act.buildStore, Act.openEveryStore, Act.restore, if (f.keptPhraseReads) Act.useKeptPhrase, Act.createBehindWarning});
  }
  // 9. The highest store does not open.
  if (f.store != StoreState.opens) {
    return StartRow(9, {Act.restart, if (f.store == StoreState.unavailableTwoBoots) Act.setUpAgain});
  }
  // 10. No phrase that reads, and something that may be a phrase is kept.
  if (f.phrase != PhraseState.reads && f.k) {
    return StartRow(10, {
      Act.openEveryStore,
      Act.restore,
      if (f.keptPhraseReads) Act.useKeptPhrase,
      if (f.unread) Act.retryUnread,
      Act.createBehindWarning,
    });
  }
  // 11, 12. No phrase and nothing kept.
  if (f.phrase == PhraseState.absent && f.marker) return const StartRow(11, {Act.openEveryStore, Act.restore, Act.createBehindWarning});
  if (f.phrase == PhraseState.absent) return const StartRow(12, {Act.openEveryStore, Act.create, Act.restore});
  // 13. The phrase is damaged and nothing else is kept.
  if (f.phrase == PhraseState.damaged) return const StartRow(13, {Act.openEveryStore, Act.restore});
  // 14. The rest: the phrase reads.
  return StartRow(14, {Act.openEveryStore, Act.openWallet, if (f.unread) ...{Act.retryUnread, Act.partNotReadLine}});
}
