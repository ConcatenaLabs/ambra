// start_rows.dart: what the app does at start, from the facts it reads (design §6). Pure, so every
// combination of the facts, and every path of acts, can be run through it in a test. The rows are tried in
// order and the first that matches wins; after a row's act the start reads the facts again.
//
// Plain Create is offered only when it is KNOWN that no phrase can be anywhere: no staging directory, no
// phrase in any store directory, no unread entry, no plugin file not absorbed, every store opening.
// "Could not read" is never "nothing there".

/// The plugin's files.
enum PluginFiles { none, parses, noneParses }

/// The highest `secure.*` directory.
enum StoreState { opens, unavailable, unavailableTwoBoots }

/// Its phrase.
enum PhraseState { reads, absent, damaged, twoToPick }

/// What the other directories (lower `secure.*`, `aside.*`) hold, once the start has tried to open them.
enum Holds { nothing, phraseOrMaybe }

/// What the start can offer or do.
enum Act {
  notReady,
  readOnly,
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
  pickPhrase,
  openWallet,
  openEveryStore,
  retryUnread,
  partNotReadLine,
}

class StartFacts {
  const StartFacts({
    this.staging = false,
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
    this.oldPhrase = false,
  });

  /// The earlier storage's files (or the copies the store keeps of them) hold a phrase that reads, where the
  /// store's own does not: Show my recovery phrase is offered.
  final bool oldPhrase;

  /// S: some `staging.*` directory exists.
  final bool staging;

  /// A: some `secure.*` / `aside.*` directory exists.
  final bool secure, aside;

  /// What the lower `secure.*` and the `aside.*` directories hold: a phrase, or something that may be one
  /// (a kept or damaged phrase, an unread entry, or a directory that does not open).
  final Holds otherHolds;

  /// B: the plugin's files, and whether a store that opens holds the import's record of them.
  final PluginFiles plugin;
  final bool pluginAbsorbed;

  /// The import fails as a whole; failures in two boots running (the import's, or the store's).
  final bool importFails, failedTwoBoots;

  /// C, D: the highest `secure.*` and its phrase.
  final StoreState store;
  final PhraseState phrase;

  /// In the current store: a phrase kept beside or set aside (and whether one reads), `import.unread`.
  final bool keptPhrase, keptPhraseReads, unread;

  /// W: the wallet marker. J: the caller is the background job.
  final bool marker, job;

  /// K: something that may be a phrase is kept somewhere other than a current phrase that reads.
  bool get k =>
      keptPhrase ||
      unread ||
      phrase == PhraseState.damaged ||
      otherHolds == Holds.phraseOrMaybe ||
      (plugin != PluginFiles.none && !pluginAbsorbed) ||
      (secure && store != StoreState.opens);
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
  // 1. The background job only reads, and never imports, builds, discards or sets aside.
  if (f.job) {
    final opens = !f.staging && f.secure && f.store == StoreState.opens && f.phrase == PhraseState.reads;
    return StartRow(1, {opens ? Act.readOnly : Act.notReady});
  }
  // 2. A staging directory: never used; discarded (an import starts again from the plugin's files).
  if (f.staging) return const StartRow(2, {Act.discardStaging});
  if (!committed) {
    // 3. The plugin's files read: the import.
    if (f.plugin == PluginFiles.parses && !f.importFails) return const StartRow(3, {Act.import});
    // 4. They are present and none parses, or the import failed as a whole. Restore keeps the files' bytes in
    // a new store first (as Continue without it does), so it loses nothing.
    if (f.plugin != PluginFiles.none) {
      // Show my recovery phrase only when the files parse (the import failed for another reason): a file
      // that does not parse has nothing to show.
      return StartRow(4, {
        Act.tryAgain,
        if (f.plugin == PluginFiles.parses) Act.showPhraseFromOldStorage,
        Act.restore,
        if (f.failedTwoBoots) Act.continueWithout,
      });
    }
    // 5, 6. Neither plugin file exists: a store is built.
    if (f.marker) return const StartRow(5, {Act.buildStore});
    return const StartRow(6, {Act.buildStore, Act.create, Act.restore});
  }
  // 7. Only `aside.*`: Set up again was cut off before its new store was made.
  if (!f.secure) return const StartRow(7, {Act.buildStore});
  // 8. The highest store does not open.
  if (f.store != StoreState.opens) {
    return StartRow(8, {Act.restart, if (f.store == StoreState.unavailableTwoBoots) Act.setUpAgain});
  }
  // 12. Two phrases wait for the person's pick; nothing else opens.
  if (f.phrase == PhraseState.twoToPick) return const StartRow(12, {Act.openEveryStore, Act.pickPhrase});
  // 9. No phrase that reads, and something that may be a phrase is kept (a damaged phrase included).
  if (f.phrase != PhraseState.reads && f.k) {
    return StartRow(9, {
      Act.openEveryStore,
      Act.restore,
      if (f.keptPhraseReads) Act.useKeptPhrase,
      if (f.unread) Act.retryUnread,
      if (f.oldPhrase || (f.plugin != PluginFiles.none && !f.pluginAbsorbed)) Act.showPhraseFromOldStorage,
      Act.createBehindWarning,
    });
  }
  // 10, 11. No phrase and nothing kept.
  if (f.phrase == PhraseState.absent && f.marker) return const StartRow(10, {Act.openEveryStore, Act.restore, Act.createBehindWarning});
  if (f.phrase == PhraseState.absent) return const StartRow(11, {Act.openEveryStore, Act.create, Act.restore});
  // 13. The rest: the phrase reads.
  return StartRow(13, {Act.openEveryStore, Act.openWallet, if (f.unread) ...{Act.retryUnread, Act.partNotReadLine}});
}
