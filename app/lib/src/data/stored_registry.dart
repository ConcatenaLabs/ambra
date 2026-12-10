// Everything Ambra keeps in its secure store and in its preferences: each key declared once, here. The
// start's check of whether the store opened, the stamping of owners, the owner filter of resumes and
// actions, the setting aside at "Set up again", and the tests all take their lists from this registry.
//
// A stored key is a value only this file can make. The two writers, `secure_store.dart` and
// `prefs.dart`, take a [SecureKey] or a [PrefKey], never a string: an exact key is a constant here, and
// a family of keys ([SecureKeys], [PrefKeys]) gives a key only through [SecureKeys.of] with the part
// that varies (a wallet's fingerprint, a tag). So a key the registry does not name cannot be written,
// and an exact key cannot be given a suffix: the compiler refuses both.
// `test/stored_registry_guard_test.dart` checks what the compiler cannot: that no other file imports
// either plugin, and that every key here is used by code.

/// One key of the secure store.
final class SecureKey {
  const SecureKey._(this.name);
  final String name;
  @override
  bool operator ==(Object other) => other is SecureKey && other.name == name;
  @override
  int get hashCode => name.hashCode;
  @override
  String toString() => name;
}

/// A key of the secure store that holds trade records: only these have a found-again list beside them
/// ([foundAgainOf]).
final class RecordsKey extends SecureKey {
  const RecordsKey._(super.name) : super._();
}

/// A family of secure-store keys: a fixed start and the part that varies.
final class SecureKeys {
  const SecureKeys._(this.start);
  final String start;
  SecureKey of(String suffix) => SecureKey._('$start$suffix');
}

/// One key of the preferences.
final class PrefKey {
  const PrefKey._(this.name);
  final String name;
  @override
  bool operator ==(Object other) => other is PrefKey && other.name == name;
  @override
  int get hashCode => name.hashCode;
  @override
  String toString() => name;
}

/// A family of preference keys: a fixed start and the part that varies.
final class PrefKeys {
  const PrefKeys._(this.start);
  final String start;
  PrefKey of(String suffix) => PrefKey._('$start$suffix');
}

// --- the secure store: values ---
const kMnemonicKey = SecureKey._('ambra.mnemonic');
const kLockEnabledKey = SecureKey._('ambra.lock.enabled');
const kOneModeCheckKey = SecureKey._('ambra.storage.oneModeCheck');
const kNodeOriginKey = SecureKey._('ambra.node.origin');
const kNodeTokenKey = SecureKey._('ambra.node.token');
const kNodeUserKey = SecureKey._('ambra.node.user');
const kNodePassKey = SecureKey._('ambra.node.pass');
const kRefCurrencyKey = SecureKey._('ambra.refccy');
const kLeavesOperatorKey = SecureKey._('ambra.leaves.operator');
const kLeavesNodePasswordKey = SecureKey._('ambra.leaves.node_password');
const kSitesKeys = SecureKeys._('ambra.sites.');
const kReceiptsKey = SecureKey._('ambra.dex.receipts');
const kReverseActiveKey = SecureKey._('ambra.xchain.reverse.active');
const kReverseOrphanedKey = SecureKey._('ambra.xchain.reverse.orphaned');

// --- the secure store: records ---
const kSubBuysKey = RecordsKey._('ambra.subasset.buys');
const kSubSellsKey = RecordsKey._('ambra.subasset.sells');
const kXrSwapsKey = RecordsKey._('ambra.xrswaps');
const kBridgesKey = RecordsKey._('ambra.bridges');
const kLnTakesKey = RecordsKey._('ambra.ln.takes');
const kSubswapsKey = RecordsKey._('ambra.subswaps');
const kPlacedOrdersKey = RecordsKey._('ambra.dex.placed');
const kChannelMovesKey = RecordsKey._('ambra.ln.channelMoves');
const kCrossChainKey = RecordsKey._('ambra.xchain.active');
// Earlier versions' single records.
const kSubBuyOldKey = SecureKey._('ambra.subasset.buy.active');
const kSubSellOldKey = SecureKey._('ambra.subasset.sell.active');
const kXrSwapOldKey = SecureKey._('ambra.xrswap.active');
const kBridgeOldKey = SecureKey._('ambra.bridge.active');
const kLnTakeOldKey = SecureKey._('ambra.ln.active');
const kSubswapOldKey = SecureKey._('ambra.subswap.active');
const kPlacedOrderOldKey = SecureKey._('ambra.dex.placed.single');

/// The found-again list beside a list of records: what was set aside from it. Only a [RecordsKey] has one.
SecureKey foundAgainOf(RecordsKey list) => SecureKey._('${list.name}.foundAgain');

// --- the preferences: the secure layer's own state ---
const kWalletPresentKey = PrefKey._('ambra.storage.walletPresent');
const kOneModeUpgradedKey = PrefKey._('ambra.storage.oneModeDone');
const kOneModeFromStartKey = PrefKey._('ambra.storage.oneModeFromStart');
const kNodeResetByUpdateKey = PrefKey._('ambra.storage.nodeResetByUpdate');
const kFailureKeys = PrefKeys._('ambra.storage.failures.');
const kSecureHasKeys = PrefKeys._('ambra.secureHas.');

// --- the preferences: records ---
const kPegPendingKey = PrefKey._('ambra.sbtc.pegpending');
const kPendingSendsKeys = PrefKeys._('ambra.leaves.pendingSends.');
const kPendingEndsKeys = PrefKeys._('ambra.leaves.pendingEnds.');
const kUserTradeKeys = PrefKeys._('ambra.usertrade.');
const kBtcLnHoldsKeys = PrefKeys._('ambra.btcln.holds.');
const kSiteOrdersKeys = PrefKeys._('ambra.siteorders.');

// --- the preferences: settings and caches ---
const kCacheBalancesKey = PrefKey._('ambra.cache.balances');
const kCacheTxsKey = PrefKey._('ambra.cache.txs');
const kCacheBtcKey = PrefKey._('ambra.cache.btcsats');
const kCacheReceiveCodeKey = PrefKey._('ambra.cache.receivecode');
const kCacheRegistryKey = PrefKey._('ambra.cache.registry');
const kDeveloperModeOldKey = PrefKey._('ambra.developer_mode');
const kModeKeys = PrefKeys._('ambra.mode.');
const kDexBookKey = PrefKey._('ambra.dex.book');
const kHiddenKeys = PrefKeys._('ambra.hidden.');
const kBoardTxidsKey = PrefKey._('ambra.leaves.boardTxids');
const kCareAtKey = PrefKey._('ambra.leaves.care_at');
const kCatchUpKey = PrefKey._('ambra.leaves.catchUp');
const kAppAliveKey = PrefKey._('ambra.leaves.catchUp.appAlive');
const kJobEntryKeys = PrefKeys._('ambra.leaves.catchUp.job.');
const kClaimsKey = PrefKey._('ambra.leaves.claims');
const kHomeKey = PrefKey._('ambra.leaves.home');
const kRestoredKeys = PrefKeys._('ambra.leaves.restored.');
const kScanNextKey = PrefKey._('ambra.leaves.scan_next');
const kWindowKeys = PrefKeys._('ambra.leaves.window.');
const kPayNameKeys = PrefKeys._('ambra.lnaddr.name.');
const kPayNamePinsKeys = PrefKeys._('ambra.lnaddr.pins.');
const kPayNameRemovedKeys = PrefKeys._('ambra.lnaddr.removed.');
const kPayNameStockKeys = PrefKeys._('ambra.lnaddr.stock.');
const kCloseToKey = PrefKey._('ambra.ln.closeTo.v1');
const kDailyLimitKey = PrefKey._('ambra.ln.daily_limit_ref');
const kLnHistoryKey = PrefKey._('ambra.ln.history');
const kLnToArkPaidKey = PrefKey._('ambra.lnToArk.paid');
const kLnToArkClosedKey = PrefKey._('ambra.lnToArk.closed');
const kLnToArkInvoicesKey = PrefKey._('ambra.lnToArk.invoices');
const kLnToArkGivenUpKey = PrefKey._('ambra.lnToArk.givenUp');
const kOampTransfersKey = PrefKey._('ambra.oamp.transfers');
const kRewardConversionsKeys = PrefKeys._('ambra.rewardConversions.');
const kRewardConvertKeys = PrefKeys._('ambra.rewardConvert.');
const kShellTabKey = PrefKey._('ambra.shell.tab');
const kSpedBookKey = PrefKey._('ambra.sped.book');
const kSpedChildrenKey = PrefKey._('ambra.sped.children');
const kSignerHintsKey = PrefKey._('seq.staking.signerHints');
const kComposerDraftKeys = PrefKeys._('ambra.usercomposer.draft.');

/// What an entry is: one value, a list of records, or one record.
enum StoredKind { value, recordList, record }

/// Where it is kept: the secure store, or the app's preferences.
enum StoredIn { secure, prefs }

class StoredEntry {
  const StoredEntry(
    this.handle,
    this.what, {
    this.kind = StoredKind.value,
    this.fileCopy = false,
    this.coins = false,
    this.legacy,
    this.store,
    this.states,
    this.owner,
    this.marked = false,
  });

  /// The key: a [SecureKey] or [PrefKey], or a family of them ([SecureKeys], [PrefKeys]).
  final Object handle;
  final String what;
  final StoredKind kind;

  /// The list also has a file copy (`trade-mirror/`), set aside at "Set up again".
  final bool fileCopy;

  /// Losing it, or another wallet acting on it, can cost coins.
  final bool coins;

  /// The key an earlier version kept one record of this kind under.
  final SecureKey? legacy;

  /// The class that reads and writes it.
  final String? store;

  /// Its store keeps a marker outside the secure store that it holds something ([SecureMarkers]).
  final bool marked;

  /// The states its records are written in, and how their owner is proved (records only).
  final String? states;
  final String? owner;

  /// The key's name; for a family, the start of every key in it.
  String get key => switch (handle) {
        SecureKey k => k.name,
        SecureKeys k => k.start,
        PrefKey k => k.name,
        PrefKeys k => k.start,
        _ => throw StateError('not a stored key: $handle'),
      };
  bool get prefix => handle is SecureKeys || handle is PrefKeys;
  StoredIn get keptIn => handle is SecureKey || handle is SecureKeys ? StoredIn.secure : StoredIn.prefs;

  /// The exact secure-store key of this entry.
  SecureKey get secure => handle as SecureKey;

  /// The key of this entry's records.
  RecordsKey get records => handle as RecordsKey;

  bool get isRecords => kind != StoredKind.value;
}

const kStored = <StoredEntry>[
  // --- values in the secure store ---
  StoredEntry(kMnemonicKey, 'the recovery phrase', coins: true),
  StoredEntry(kLockEnabledKey, 'whether the app lock is on'),
  StoredEntry(kOneModeCheckKey, 'the check value the one-mode upgrade writes last'),
  StoredEntry(kNodeOriginKey, 'the node this app talks to'),
  StoredEntry(kNodeTokenKey, 'the node\'s access token'),
  StoredEntry(kNodeUserKey, 'the node\'s user name'),
  StoredEntry(kNodePassKey, 'the node\'s password'),
  StoredEntry(kRefCurrencyKey, 'the reference currency'),
  StoredEntry(kLeavesOperatorKey, 'the tree wallet\'s operator'),
  StoredEntry(kLeavesNodePasswordKey, 'the tree wallet\'s node password'),
  StoredEntry(kSitesKeys, 'the sites paired with this wallet, per wallet', store: 'SecureSiteStore'),
  StoredEntry(kReceiptsKey, 'the trades shown in History', store: 'TradeReceipts', marked: true),
  // Earlier versions' single records, read once and set aside or adopted.
  StoredEntry(kReverseActiveKey, 'an earlier version\'s reverse cross-chain record', coins: true),
  StoredEntry(kReverseOrphanedKey, 'an earlier version\'s orphaned reverse cross-chain record', coins: true),

  // --- lists of records in the secure store, with a file copy ---
  StoredEntry(kSubBuysKey, 'assets bought with on-chain Bitcoin',
      kind: StoredKind.recordList, fileCopy: true, coins: true, legacy: kSubBuyOldKey, store: 'SubBuyStore',
      states: 'secretReady, funding, funded, holding, settled, refunded, failed',
      owner: 'nodeKey is the own node, or refundPub the own refund key, from the first write'),
  StoredEntry(kSubSellsKey, 'assets sold for on-chain Bitcoin',
      kind: StoredKind.recordList, fileCopy: true, coins: true, legacy: kSubSellOldKey, store: 'SubSellStore',
      states: 'paying, failed | claiming, done',
      owner: 'btcClaimPub; from claiming on, also the claim key in btcLeg'),
  StoredEntry(kXrSwapsKey, 'assets sold for Bitcoin, both legs on-chain',
      kind: StoredKind.recordList, fileCopy: true, coins: true, legacy: kXrSwapOldKey, store: 'XrSwapStore',
      states: 'btcLocked, btcConfirmed, seqFunding, seqFunded, secretRevealed, btcClaimed, refunded, failed',
      owner: 'takerBtcClaimPub and takerSeqRefundPub, both required'),
  StoredEntry(kBridgesKey, 'assets bought with Bitcoin over Lightning',
      kind: StoredKind.recordList, fileCopy: true, coins: true, legacy: kBridgeOldKey, store: 'LspBridgeStore',
      states: 'starting | confirming, held, claiming, settled, failed, unknown',
      owner: 'btc_node_key, saved before the hold is paid; leg_redeem holds the claim key; '
          'none before the node is recorded, when nothing is paid'),
  StoredEntry(kLnTakesKey, 'Lightning trades', kind: StoredKind.recordList, fileCopy: true,
      legacy: kLnTakeOldKey, store: 'LnTakeStore', states: 'every state',
      owner: 'none: a Lightning trade locks nothing on the phone (Remove only)'),
  StoredEntry(kSubswapsKey, 'swaps between Lightning and the chain',
      kind: StoredKind.recordList, fileCopy: true, coins: true, legacy: kSubswapOldKey, store: 'SubswapStore',
      states: 'buy: starting, verifying | verified, paying, claiming, settled, failed, unknown; '
          'sell: starting | funding, settling, settled, refunded, failed',
      owner: 'legRedeem holds the claim (buy) or refund (sell) key, or btcNodeKey is the own node; '
          'none before the lock, when nothing is paid or funded'),
  StoredEntry(kPlacedOrdersKey, 'resting orders', kind: StoredKind.recordList, fileCopy: true, coins: true,
      legacy: kPlacedOrderOldKey, store: 'PlacedOrders', marked: true, states: 'unfunded, funded, posted',
      owner: 'the recipe\'s maker_recv_address is the own maker address'),

  // --- records in the secure store with no file copy ---
  StoredEntry(kChannelMovesKey, 'moves of coins into a Lightning channel', kind: StoredKind.recordList,
      coins: true, store: 'ChannelMoveStore', marked: true, states: 'not sent, sent', owner: 'nodeKey is the own node, required'),
  StoredEntry(kCrossChainKey, 'the cross-chain swap in progress (one at a time)', kind: StoredKind.record,
      coins: true, store: 'XchainStore', marked: true, states: 'every step', owner: 'btcRefundPub is the own Bitcoin refund key, '
          'from the first write'),

  // --- lists of records kept in the preferences ---
  StoredEntry(kPegPendingKey, 'peg-ins waiting for their SBTC', kind: StoredKind.recordList,
      coins: true, store: 'PegPendingStore', states: 'depositing, minting',
      owner: 'seqAddr is the own receive address'),
  StoredEntry(kPendingSendsKeys, 'tree payments waiting for a round', kind: StoredKind.recordList,
      coins: true, store: 'PendingStore', states: 'asking, waiting',
      owner: 'the wallet\'s fingerprint is the key\'s tag (DevMode.tag)'),
  StoredEntry(kPendingEndsKeys, 'tree payments that ended, said once', kind: StoredKind.recordList,
      store: 'PendingStore', states: 'ended',
      owner: 'the wallet\'s fingerprint is the key\'s tag (DevMode.tag)'),
  StoredEntry(kUserTradeKeys, 'the tree wallet\'s trades in progress', kind: StoredKind.recordList,
      coins: true, store: 'UserTradeEngine', states: 'every state',
      owner: 'the wallet\'s fingerprint is the key\'s tag'),
  StoredEntry(kBtcLnHoldsKeys, 'Lightning payments held for the tree wallet', kind: StoredKind.recordList,
      coins: true, store: 'HostedBtcLightning', states: 'every state',
      owner: 'the wallet\'s fingerprint is the key\'s tag'),
  StoredEntry(kSiteOrdersKeys, 'orders placed from a paired site', kind: StoredKind.recordList,
      coins: true, store: 'SiteOrders', states: 'every state',
      owner: 'the wallet\'s fingerprint is the key\'s tag'),

  // --- values kept in the preferences: the secure layer's own state ---
  StoredEntry(kWalletPresentKey, 'that a wallet was set up on this phone'),
  StoredEntry(kOneModeUpgradedKey, 'that the one-mode upgrade is done'),
  StoredEntry(kOneModeFromStartKey, 'that this install began with nothing kept'),
  StoredEntry(kNodeResetByUpdateKey, 'that the upgrade dropped a node choice, for its notice'),
  StoredEntry(kFailureKeys, 'the boots in which the store failed to open, per check'),
  StoredEntry(kSecureHasKeys, 'markers that a secure value holds something, per secure key'),

  // --- values kept in the preferences: settings and caches ---
  StoredEntry(kCacheBalancesKey, 'a cache of the balances'),
  StoredEntry(kCacheTxsKey, 'a cache of the transactions'),
  StoredEntry(kCacheBtcKey, 'a cache of the Bitcoin balance'),
  StoredEntry(kCacheReceiveCodeKey, 'a cache of the receive code'),
  StoredEntry(kCacheRegistryKey, 'a cache of the asset registry'),
  StoredEntry(kDeveloperModeOldKey, 'an earlier version\'s developer-mode flag, read once'),
  StoredEntry(kModeKeys, 'user or developer mode, per wallet'),
  StoredEntry(kDexBookKey, 'which order book to use: public or confidential'),
  StoredEntry(kHiddenKeys, 'assets the person hid, per wallet'),
  StoredEntry(kBoardTxidsKey, 'the tree wallet\'s boarding transactions'),
  StoredEntry(kCareAtKey, 'when the tree wallet next looks after its coins'),
  StoredEntry(kCatchUpKey, 'the tree wallet\'s schedule'),
  StoredEntry(kAppAliveKey, 'when the app was last open, for the closed-app job'),
  StoredEntry(kJobEntryKeys, 'the closed-app job\'s entries'),
  StoredEntry(kClaimsKey, 'the tree wallet\'s last claim check'),
  StoredEntry(kHomeKey, 'the tree wallet\'s home coins, read back from the library'),
  StoredEntry(kRestoredKeys, 'when the tree wallet was restored, per wallet'),
  StoredEntry(kScanNextKey, 'when the tree wallet next scans'),
  StoredEntry(kWindowKeys, 'how many receive keys the tree wallet has handed out, per wallet'),
  StoredEntry(kPayNameKeys, 'the wallet\'s Lightning address name, per wallet'),
  StoredEntry(kPayNamePinsKeys, 'the Lightning address names pinned, per wallet'),
  StoredEntry(kPayNameRemovedKeys, 'that the Lightning address name was removed, per wallet'),
  StoredEntry(kPayNameStockKeys, 'the Lightning address stock, per wallet'),
  StoredEntry(kCloseToKey, 'addresses the wallet approved to close channels to'),
  StoredEntry(kDailyLimitKey, 'the daily payment limit'),
  StoredEntry(kLnHistoryKey, 'a cache of Lightning history'),
  StoredEntry(kLnToArkPaidKey, 'Lightning moves into the tree wallet already paid'),
  StoredEntry(kLnToArkClosedKey, 'Lightning moves into the tree wallet already closed'),
  StoredEntry(kLnToArkInvoicesKey, 'the tree wallet\'s own invoices'),
  StoredEntry(kLnToArkGivenUpKey, 'Lightning moves into the tree wallet given up'),
  StoredEntry(kOampTransfersKey, 'a cache of transfers shown in History'),
  StoredEntry(kRewardConversionsKeys, 'the reward conversions made, per wallet'),
  StoredEntry(kRewardConvertKeys, 'the reward conversion setting, per wallet'),
  StoredEntry(kShellTabKey, 'the tab last open'),
  StoredEntry(kSpedBookKey, 'transactions sped up, shown in History'),
  StoredEntry(kSpedChildrenKey, 'the transactions that sped others up'),
  StoredEntry(kSignerHintsKey, 'the signers the stake screen has seen'),
  StoredEntry(kComposerDraftKeys, 'an unsent draft of the trade form, per wallet'),
];

/// The record stores in the secure store whose records carry an owner (the Lightning trades lock
/// nothing, and are owned by their wallet like the rest).
Iterable<StoredEntry> get kSecureRecords =>
    kStored.where((e) => e.isRecords && e.keptIn == StoredIn.secure);

/// The lists of trades with a file copy and an earlier version's single-record key.
List<({RecordsKey list, SecureKey legacy})> get kTradeLists => [
      for (final e in kStored)
        if (e.fileCopy && e.handle != kPlacedOrdersKey) (list: e.records, legacy: e.legacy!),
    ];

/// The stores whose markers the one-mode upgrade sets.
List<SecureKey> get kMarkedStoreKeys => [for (final e in kStored) if (e.marked) e.secure];

/// The lists with a file copy.
List<RecordsKey> get kCopiedLists => [for (final e in kStored) if (e.fileCopy) e.records];

/// Every exact key of the secure store other than the phrase, with the found-again lists and the keys
/// earlier versions used.
List<SecureKey> get kSecureKeysBesidesPhrase => [
      for (final e in kStored)
        if (e.handle is SecureKey && e.handle != kMnemonicKey) e.secure,
      for (final e in kSecureRecords) foundAgainOf(e.records),
      for (final e in kStored)
        if (e.legacy != null) e.legacy!,
      kSitesKeys.of('default'),
    ];
