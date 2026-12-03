// Everything Ambra keeps in its secure store and in its preferences: each key declared once, here. The
// start's check of whether the store opened, the stamping of owners, the owner filter of resumes and
// actions, the setting aside at "Set up again", and the tests all take their lists from this registry.
// The two writers, `secure_store.dart` and `prefs.dart`, refuse a key it does not name, and
// `test/stored_registry_guard_test.dart` checks that no other file touches either plugin.

/// What an entry is: one value, a list of records, or one record.
enum StoredKind { value, recordList, record }

/// Where it is kept: the secure store, or the app's preferences.
enum StoredIn { secure, prefs }

class StoredEntry {
  const StoredEntry(
    this.key,
    this.what, {
    this.kind = StoredKind.value,
    this.keptIn = StoredIn.secure,
    this.prefix = false,
    this.fileCopy = false,
    this.coins = false,
    this.legacy,
    this.store,
    this.states,
    this.owner,
    this.marked = false,
  });

  /// The key; with [prefix], the start of every key of this entry.
  final String key;
  final String what;
  final StoredKind kind;
  final StoredIn keptIn;
  final bool prefix;

  /// The list also has a file copy (`trade-mirror/`), set aside at "Set up again".
  final bool fileCopy;

  /// Losing it, or another wallet acting on it, can cost coins.
  final bool coins;

  /// The key an earlier version kept one record of this kind under.
  final String? legacy;

  /// The class that reads and writes it.
  final String? store;

  /// Its store keeps a marker outside the secure store that it holds something ([SecureMarkers]).
  final bool marked;

  /// The states its records are written in, and how their owner is proved (records only).
  final String? states;
  final String? owner;

  bool get isRecords => kind != StoredKind.value;
}

const kStored = <StoredEntry>[
  // --- values in the secure store ---
  StoredEntry('ambra.mnemonic', 'the recovery phrase', coins: true),
  StoredEntry('ambra.lock.enabled', 'whether the app lock is on'),
  StoredEntry('ambra.storage.oneModeCheck', 'the check value the one-mode upgrade writes last'),
  StoredEntry('ambra.node.origin', 'the node this app talks to'),
  StoredEntry('ambra.node.token', 'the node\'s access token'),
  StoredEntry('ambra.node.user', 'the node\'s user name'),
  StoredEntry('ambra.node.pass', 'the node\'s password'),
  StoredEntry('ambra.refccy', 'the reference currency'),
  StoredEntry('ambra.leaves.operator', 'the tree wallet\'s operator'),
  StoredEntry('ambra.leaves.node_password', 'the tree wallet\'s node password'),
  StoredEntry('ambra.sites.', 'the sites paired with this wallet', prefix: true, store: 'SecureSiteStore'),
  StoredEntry('ambra.dex.receipts', 'the trades shown in History', store: 'TradeReceipts', marked: true),
  // Earlier versions' single records, read once and set aside or adopted.
  StoredEntry('ambra.xchain.reverse.active', 'an earlier version\'s reverse cross-chain record', coins: true),
  StoredEntry('ambra.xchain.reverse.orphaned', 'an earlier version\'s orphaned reverse cross-chain record', coins: true),

  // --- lists of records in the secure store, with a file copy ---
  StoredEntry('ambra.subasset.buys', 'assets bought with on-chain Bitcoin',
      kind: StoredKind.recordList, fileCopy: true, coins: true, legacy: 'ambra.subasset.buy.active', store: 'SubBuyStore',
      states: 'secretReady, funding, funded, holding, settled, refunded, failed',
      owner: 'nodeKey is the own node, or refundPub the own refund key, from the first write'),
  StoredEntry('ambra.subasset.sells', 'assets sold for on-chain Bitcoin',
      kind: StoredKind.recordList, fileCopy: true, coins: true, legacy: 'ambra.subasset.sell.active', store: 'SubSellStore',
      states: 'paying, failed | claiming, done',
      owner: 'btcClaimPub; from claiming on, also the claim key in btcLeg'),
  StoredEntry('ambra.xrswaps', 'assets sold for Bitcoin, both legs on-chain',
      kind: StoredKind.recordList, fileCopy: true, coins: true, legacy: 'ambra.xrswap.active', store: 'XrSwapStore',
      states: 'btcLocked, btcConfirmed, seqFunding, seqFunded, secretRevealed, btcClaimed, refunded, failed',
      owner: 'takerBtcClaimPub and takerSeqRefundPub, both required'),
  StoredEntry('ambra.bridges', 'assets bought with Bitcoin over Lightning',
      kind: StoredKind.recordList, fileCopy: true, coins: true, legacy: 'ambra.bridge.active', store: 'LspBridgeStore',
      states: 'starting | confirming, held, claiming, settled, failed, unknown',
      owner: 'btc_node_key, saved before the hold is paid; leg_redeem holds the claim key; '
          'none before the node is recorded, when nothing is paid'),
  StoredEntry('ambra.ln.takes', 'Lightning trades', kind: StoredKind.recordList, fileCopy: true,
      legacy: 'ambra.ln.active', store: 'LnTakeStore', states: 'every state',
      owner: 'none: a Lightning trade locks nothing on the phone (Remove only)'),
  StoredEntry('ambra.subswaps', 'swaps between Lightning and the chain',
      kind: StoredKind.recordList, fileCopy: true, coins: true, legacy: 'ambra.subswap.active', store: 'SubswapStore',
      states: 'buy: starting, verifying | verified, paying, claiming, settled, failed, unknown; '
          'sell: starting | funding, settling, settled, refunded, failed',
      owner: 'legRedeem holds the claim (buy) or refund (sell) key, or btcNodeKey is the own node; '
          'none before the lock, when nothing is paid or funded'),
  StoredEntry('ambra.dex.placed', 'resting orders', kind: StoredKind.recordList, fileCopy: true, coins: true,
      legacy: 'ambra.dex.placed.single', store: 'PlacedOrders', marked: true, states: 'unfunded, funded, posted',
      owner: 'the recipe\'s maker_recv_address is the own maker address'),

  // --- records in the secure store with no file copy ---
  StoredEntry('ambra.ln.channelMoves', 'moves of coins into a Lightning channel', kind: StoredKind.recordList,
      coins: true, store: 'ChannelMoveStore', marked: true, states: 'not sent, sent', owner: 'nodeKey is the own node, required'),
  StoredEntry('ambra.xchain.active', 'the cross-chain swap in progress (one at a time)', kind: StoredKind.record,
      coins: true, store: 'XchainStore', marked: true, states: 'every step', owner: 'btcRefundPub is the own Bitcoin refund key, '
          'from the first write'),

  // --- lists of records kept in the preferences ---
  StoredEntry('ambra.sbtc.pegpending', 'peg-ins waiting for their SBTC', kind: StoredKind.recordList,
      keptIn: StoredIn.prefs, coins: true, store: 'PegPendingStore', states: 'depositing, minting',
      owner: 'seqAddr is the own receive address'),
  StoredEntry('ambra.leaves.pendingSends.', 'tree payments waiting for a round', kind: StoredKind.recordList,
      keptIn: StoredIn.prefs, prefix: true, coins: true, store: 'PendingStore', states: 'asking, waiting',
      owner: 'the wallet\'s fingerprint is the key\'s tag (DevMode.tag)'),
  StoredEntry('ambra.leaves.pendingEnds.', 'tree payments that ended, said once', kind: StoredKind.recordList,
      keptIn: StoredIn.prefs, prefix: true, store: 'PendingStore', states: 'ended',
      owner: 'the wallet\'s fingerprint is the key\'s tag (DevMode.tag)'),
  StoredEntry('ambra.usertrade.', 'the tree wallet\'s trades in progress', kind: StoredKind.recordList,
      keptIn: StoredIn.prefs, prefix: true, coins: true, store: 'UserTradeEngine', states: 'every state',
      owner: 'the wallet\'s fingerprint is the key\'s tag'),
  StoredEntry('ambra.btcln.holds.', 'Lightning payments held for the tree wallet', kind: StoredKind.recordList,
      keptIn: StoredIn.prefs, prefix: true, coins: true, store: 'HostedBtcLightning', states: 'every state',
      owner: 'the wallet\'s fingerprint is the key\'s tag'),
  StoredEntry('ambra.siteorders.', 'orders placed from a paired site', kind: StoredKind.recordList,
      keptIn: StoredIn.prefs, prefix: true, coins: true, store: 'SiteOrders', states: 'every state',
      owner: 'the wallet\'s fingerprint is the key\'s tag'),

  // --- values kept in the preferences (settings, caches, and the secure layer's own state) ---
  StoredEntry('ambra.storage.', 'the secure layer\'s own state: the failure ledger, the upgrade\'s flags, '
      'the wallet marker', keptIn: StoredIn.prefs, prefix: true),
  StoredEntry('ambra.secureHas.', 'markers that a secure value holds something', keptIn: StoredIn.prefs, prefix: true),
  StoredEntry('ambra.cache.', 'caches of what the node and the library report', keptIn: StoredIn.prefs, prefix: true),
  StoredEntry('ambra.developer_mode', 'an earlier version\'s developer-mode flag, read once', keptIn: StoredIn.prefs),
  StoredEntry('ambra.mode.', 'user or developer mode, per wallet', keptIn: StoredIn.prefs, prefix: true),
  StoredEntry('ambra.dex.book', 'which order book to use: public or confidential', keptIn: StoredIn.prefs),
  StoredEntry('ambra.hidden.', 'assets the person hid, per wallet', keptIn: StoredIn.prefs, prefix: true),
  StoredEntry('ambra.leaves.boardTxids', 'the tree wallet\'s boarding transactions', keptIn: StoredIn.prefs),
  StoredEntry('ambra.leaves.care_at', 'when the tree wallet next looks after its coins', keptIn: StoredIn.prefs),
  StoredEntry('ambra.leaves.catchUp', 'the tree wallet\'s schedule and its job', keptIn: StoredIn.prefs, prefix: true),
  StoredEntry('ambra.leaves.claims', 'the tree wallet\'s last claim check', keptIn: StoredIn.prefs),
  StoredEntry('ambra.leaves.home', 'the tree wallet\'s home coins, read back from the library', keptIn: StoredIn.prefs),
  StoredEntry('ambra.leaves.restored', 'whether the tree wallet was restored', keptIn: StoredIn.prefs),
  StoredEntry('ambra.leaves.scan_next', 'when the tree wallet next scans', keptIn: StoredIn.prefs),
  StoredEntry('ambra.leaves.window', 'the tree wallet\'s round window', keptIn: StoredIn.prefs),
  StoredEntry('ambra.lnaddr.', 'the wallet\'s Lightning address name, its pins and its stock', keptIn: StoredIn.prefs, prefix: true),
  StoredEntry('ambra.ln.closeTo.v1', 'addresses the wallet approved to close channels to', keptIn: StoredIn.prefs),
  StoredEntry('ambra.ln.daily_limit_ref', 'the daily payment limit', keptIn: StoredIn.prefs),
  StoredEntry('ambra.ln.history', 'a cache of Lightning history', keptIn: StoredIn.prefs),
  StoredEntry('ambra.lnToArk.', 'Lightning moves into the tree wallet already made', keptIn: StoredIn.prefs, prefix: true),
  StoredEntry('ambra.oamp.transfers', 'a cache of transfers shown in History', keptIn: StoredIn.prefs),
  StoredEntry('ambra.rewardConversions.', 'the reward conversions made, per wallet', keptIn: StoredIn.prefs, prefix: true),
  StoredEntry('ambra.rewardConvert.', 'the reward conversion setting, per wallet', keptIn: StoredIn.prefs, prefix: true),
  StoredEntry('ambra.shell.tab', 'the tab last open', keptIn: StoredIn.prefs),
  StoredEntry('ambra.sped.', 'transactions sped up, shown in History', keptIn: StoredIn.prefs, prefix: true),
  StoredEntry('seq.staking.signerHints', 'the signers the stake screen has seen', keptIn: StoredIn.prefs),
  StoredEntry('ambra.usercomposer.draft.', 'an unsent draft of the trade form, per wallet', keptIn: StoredIn.prefs, prefix: true),
];

/// Whether the registry names [key] as kept [where]: an entry's key, a key under an entry named as a
/// start, an earlier version's single-record key, or a found-again list. The two writers
/// (`secure_store.dart` for the secure store, `prefs.dart` for the preferences) refuse any other.
bool storedNames(String key, StoredIn where) => kStored.any((e) =>
    e.keptIn == where &&
    ((e.prefix ? key.startsWith(e.key) : key == e.key) ||
        (where == StoredIn.secure && (e.legacy == key || key == foundAgainKeyOf(e.key)))));

/// The found-again list beside a list of records: what was set aside from it.
String foundAgainKeyOf(String key) => '$key.foundAgain';

/// The record stores in the secure store whose records carry an owner (the Lightning trades lock
/// nothing, and are owned by their wallet like the rest).
Iterable<StoredEntry> get kSecureRecords =>
    kStored.where((e) => e.isRecords && e.keptIn == StoredIn.secure);

/// The lists of trades with a file copy and an earlier version's single-record key.
List<({String list, String legacy})> get kTradeLists => [
      for (final e in kStored)
        if (e.fileCopy && e.key != 'ambra.dex.placed') (list: e.key, legacy: e.legacy!),
    ];

/// The stores whose markers the one-mode upgrade sets.
List<String> get kMarkedStoreKeys => [for (final e in kStored) if (e.marked) e.key];

/// The lists with a file copy.
List<String> get kCopiedLists => [for (final e in kStored) if (e.fileCopy) e.key];

/// Every exact key of the secure store other than the phrase, with the found-again lists and the keys
/// earlier versions used.
List<String> get kSecureKeysBesidesPhrase => [
      for (final e in kStored)
        if (e.keptIn == StoredIn.secure && !e.prefix && e.key != 'ambra.mnemonic') e.key,
      for (final e in kSecureRecords) foundAgainKeyOf(e.key),
      for (final e in kStored)
        if (e.legacy != null) e.legacy!,
      'ambra.sites.default',
    ];
