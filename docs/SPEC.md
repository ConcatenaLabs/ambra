# Ambra product and design spec (current state, testnet, Android-first)

Ambra is a non-custodial dual-chain wallet for Bitcoin (testnet4) + Sequentia:
a Flutter UI over the `ambra_core` Rust crate via flutter_rust_bridge, built on the
SWK kit. The Sequentia web wallet is the design and feature model, re-shaped for a
phone. This document describes the app as implemented today; the short list of
not-yet-implemented items is at the end under "Roadmap".

## Custody contract

The seed never leaves the device. The 12-word mnemonic is stored in Android
Keystore-backed encrypted preferences (iOS Keychain once iOS ships),
re-read into the core only to derive/sign, and never persisted by the core.

The secure store is opened in one mode, from one constant (`app/lib/src/data/secure_store.dart`,
`kSecureStorage`). On Android the plugin keeps every entry in one preferences file, and a store
opened in another mode loses what it writes as soon as the encrypted one is used, so
`app/test/secure_store_test.dart` fails if anything else in the app, Dart or native, names the
plugin, its channel or its options. What the secure store holds:

- the recovery phrase and the app lock's setting;
- the leaf wallet's operator and node password, and site pairings (each with its secret key);
- the chosen node and its credentials, and the reference currency;
- developer mode's trade records: DEX receipts, placed covenant orders, pending channel moves,
  the cross-chain swap in progress, and the trade lists of sub-asset buys and sells, rail-crossing
  swaps, bridge transfers, Lightning takes and submarine swaps (their secrets and refund data).
  Each trade list, and the placed orders, are also written to a plain file under the app's documents
  directory.

What it does not hold: default mode's trade records, preimages included, are kept in
SharedPreferences (`app/lib/src/screens/user_composer.dart`), with the drafts and the settings
that are not secret (hints, display choices). The wallet's scanned state and the leaf wallet's
database live in the app's data directory.

**When the secure store does not open.** If its key cannot be used, the plugin falls back to its
plain store for the rest of the session: every encrypted entry reads as missing, and anything written
lands in the plain store, which the plugin later moves over the newer encrypted value. So the app
decides once, at start and before any write, whether the encrypted store is open
(`WalletRepository.load`). The decision holds for the whole session: if the phone's keystore fails
while Ambra is open, the plugin sends every later write of that session to its plain store, so those
values are kept unencrypted on the phone. A next start where the keystore still fails finds those
plain entries and treats the store as not proven; a next start where it works again finds them
already moved into the encrypted store by the plugin, before Ambra checks. Ambra does not close this
gap. A value read back proves it open exactly when the plugin's plain store holds no entry under that
value's key: the plugin answers a read from its encrypted store or, where that did not open, from its
plain store, and there only under a key with a plain entry. The plain entries' names are in the
plugin's own file, which is read in one place (`StoreFile.read`) with its backup copy: Android writes
the file by first moving the old one to `.bak` and restores from that backup at its next load, so the
backup always counts, and one that cannot be read leaves the file unread. A value whose key has a
plain entry proves nothing. The plugin never goes back from its plain store within a session, so once
a read proves the store open, every read before it, the phrase first, was answered by the encrypted
store too. Where the file cannot be read, no value proves anything; both stores live in that file, so
a value that reads means it is there. A start without a readable file writes nothing. Where no file is
there at all (neither the main file nor its backup, or the path is unknown), it never counts toward
"Set up again", which renames those files aside and would have nothing to move: the screen asks for a
restart and says to restore the wallet from its recovery phrase on another phone if this continues.
Where a file is there but cannot be read, the start is an ordinary failed start: after failures in two
boots, "Set up again" renames the main file and its backup aside.

- Proven open: a phrase that reads is the wallet. A refused phrase is offered a restore, warning that
  it replaces the wallet on this phone: the phrase the person enters is written over the one that
  could not be read, and every trade record stays where it is. No phrase means no wallet, and the
  welcome screen offers Create.
- Not proven, and nothing reads, no read is refused, and nothing says the store did not open (a
  check value confirmed at an earlier start that does not read now; encrypted entries in the
  plugin's file that the plugin did not return; or, where the file gives no verdict, a wallet that
  may be here, by a marker kept outside the secure store or, on an install from before the marker,
  the balances cache or a wallet scan store never synced): nothing is kept that a write could
  replace, and the welcome screen offers Create.
- In either of those two, where the wallet marker says a wallet was here, the welcome screen offers
  Restore first, then Create, under one sentence: "The wallet that was on this phone is no longer in
  its storage, and only its recovery phrase can bring it back."
- Otherwise not proven: nothing read counts as kept, nothing at all is written to the secure store,
  no resume runs, and the app shows "Ambra can't use its secure storage" and asks to close Ambra and
  open it again; it never offers to create a wallet.

**Saving a recovery phrase.** Create and Restore save the phrase the same way
(`WalletRepository.persistNewWallet`). On a store that no value proved open at this start (one that
keeps nothing), the first write is never the phrase: the check value is written first, and the store
is proven open as at a start once the check value reads back and the plugin's file, read with its
backup and its settle, shows a new encrypted entry, with no backup beside it, and no plain entry
under the check value's key. Only then is the phrase written. Otherwise the check value is removed,
nothing more is written, and the storage screen says: "In this session Ambra cannot confirm that its
secure storage opened, so it did not save your recovery phrase. Keep the phrase, close Ambra and
open it again." The wallet is reported saved, and the wallet marker set, only once the phrase's write
is durable. Android writes the file by renaming it to `.bak`, writing the new file, syncing it, and
only then deleting `.bak`, and at its next load a `.bak` that exists replaces the main file, so a
write cut off before that delete is lost. Ambra waits up to three seconds, measured by a stopwatch
in the app from the moment the plugin's write returns, for a whole main file with no backup beside it
that shows the new entry; otherwise the person is told: "This wallet is not saved on this phone yet.
Keep the recovery phrase you were shown, close Ambra and open it again.", and the marker is left as it
was. Ambra never deletes or rewrites the plugin's files to repair a write cut off this way.

A store whose key is gone (a lost keystore key, an install carried to another phone) never opens
again. The storage screen first asks the person to restart the phone; once that has still failed
in two different boots of this install (by Android's boot count, which closing the app cannot raise; a
failure history restored from another install never counts, and a phone that gives no boot count is
never offered it), it offers "Set up again from your recovery phrase". Two limits: a store whose
phrase is refused while nothing else in it reads has nothing to prove it open, and nor does one whose
only other values are the per-wallet site pairings, which the plugin will not list while a value is
refused; each is offered "Set up again", as a store that did not open is, and its records are set
aside with the store, never deleted.
Setting up again sets aside every trade record's file
copy, moves the plugin's file aside (renamed, not deleted), clears everything the secure layer keeps
outside the store, sets the wallet marker to say no wallet is here (so an earlier install's balances
cache or scan store is not read as one), and closes the app. The next start finds a new, empty store,
as on a fresh phone,
and the person restores their wallet from its phrase. Nothing set aside comes back by itself: each kept
record is listed on the Swap tab and resumed only by the person's tap, and only into the wallet it
belongs to. A trade record carries its wallet's fingerprint from the moment it is written; it keeps the
wallet's own Lightning node key as the LSP gave it, and the LSP is asked with exactly that string. A
node key is compared with the wallet's own as the public key it names, whatever the spelling (with or
without the prefix of its kind, in either case). Every piece of a record the owner rule reads (its
stamp, a key, a script, an address) proves the record the open wallet's when it is the wallet's own,
and another wallet's only when it is well formed and differs; absent, empty or malformed, it proves
nothing.
A record written before that is the wallet's when a key in it derives from the wallet's phrase, whether or not
a start has yet written that down; it is another wallet's only when its fingerprint or a key in it
shows a different wallet, and otherwise Ambra says it cannot tell whose it is. Ambra also cannot tell
when the fingerprint and the key disagree, or when deriving the key fails: a record that names the
open wallet but carries another wallet's key is not driven, and one that names another wallet but
carries the open wallet's key is not called another wallet's. A screen shows a record as the open
wallet's only when it is, and every record it does not show, live or set aside, is listed on the Swap
tab, where the person can remove it after a warning that coins can be lost. At the first
start with a wallet open, such a record is given the open wallet's fingerprint only when that is
proved; every other one is set aside the same way, so a wallet removed from the phone never hands its
trades to the next. A live record another wallet's owner is written in is set aside too, at every start
and when a wallet is restored, and listed as that wallet's, to resume once it is restored. No resume,
automatic or the person's, drives a record another wallet wrote, and no action on a stored record
(a drive, a claim, a refund, an abandon, a removal, a sweep) acts on one. The cross-chain swap is the
open wallet's when its Bitcoin refund key is; another wallet's is moved out of its slot, so it neither
blocks a new swap nor can be cleared from this wallet. A peg-in waiting for its SBTC is resumed only by
the wallet whose receive address it pays, and a tree payment waiting for a round only by the wallet that
wrote it down. A
record nothing in which tells whose it is (a sub-asset sale saved before its claim key was recorded)
is listed as such and resumed with no wallet. A cross-chain
swap in progress and a move into Lightning in progress have no copy and do not come back. Without the
recovery phrase, Ambra cannot open the old wallet again.

A value the plugin cannot read is never written over or deleted in that session, and its trade list is
not driven, by the person or by anything automatic; the person is told to close and reopen Ambra.
Lists that read are unaffected. When a list still cannot be read after a phone restart, the person can
use its saved copy: the unreadable value is moved aside (copies of the plugin's backup and then of its
file are kept first, and nothing is removed if either that exists cannot be copied) and the
list's file copy is set aside, as above. Where the one-time upgrade below failed, the app does not pick
trades up by itself in that session and says so once; the person's own Resume drives only the trade
they opened. Nothing of the app's data leaves the phone by cloud backup or by a transfer to another
phone, Android or iPhone (`allowBackup="false"`, and `dataExtractionRules` / `fullBackupContent`
excluding every domain from every mode): a wallet moves to another phone by its recovery phrase only.

A placed covenant order is recorded before its coins move: the order is stored, and read back from
both of its copies, before the covenant is funded, and the funding is refused if that fails. A record
whose funding never reaches the chain clears itself after an hour. What reads back must be the open
wallet's: with no wallet open, or under another wallet's owner, nothing is funded. A Move to Lightning is recorded
the same way before its deposit is sent, refused in a session that could not read part of its store,
and keeps its deposit's transaction id (from signing for Bitcoin, from the broadcast for a Sequentia
asset); the record clears only when that transaction is unknown to the network a day later.

Every trade record carries a revision that grows at each write. Where the two copies of a list hold two
versions of one record, the higher revision is the live one and the lower is dropped. Without
revisions (records written before them), the fuller version is kept. Most trade records only gain
values as they move on; a sub-asset buy clears a dead Lightning job's id and its count of empty scans,
and a submarine sell clears its broadcast marks before broadcasting again; keeping the fuller, older
version of either is harmless, since its resume clears or repeats those again.

**Records an earlier version left.** An app that ran with two modes left entries in the encrypted
copy under their old names, including some it had finished or deleted, since its deletes reached only
the other copy. At the first start of an app with one mode, `oneModeUpgrade`
(`app/lib/src/data/trade_slots.dart`) sorts them out:

- each trade list is kept as its file copy holds it, and every other record of that list (only in the
  encrypted copy, a different version of a kept record, an old single-record key, or every record
  when the file copy is missing or unreadable) is set aside as found again;
- every pending channel move is set aside too, since the app drives those by itself;
- placed orders and a cross-chain swap, which only show until the person acts, stay, marked as come
  back with the update;
- a node choice is dropped with its credentials.

It runs only where the session may write the secure store (above) and, where a read was refused, only
with a wallet open, so a store whose phrase is refused keeps every record where it is until the
restore. A value it does not sort that cannot be read (the app lock's setting, another wallet's site
pairings) does not stop it.

At every later start the two copies of each trade list are compared record by record: the newer
version of a record both hold is live, and a record only the file copy holds is set aside. Nothing set
aside is resumed by itself: the Swap tab lists each record that no live record shares an id with, in
either mode, with Resume (use it only for a trade that may still be in progress; it never replaces a
live record) and Dismiss (which warns that coins can be lost), and More's node row says that the custom
node setting was reset once the More tab has been in front of the person.

The app lock (biometric or device PIN, `local_auth`) is opt-in (More > Security).
When enabled it gates opening the app on cold start and re-engages whenever the app
is backgrounded, popping any sheet above the lock so nothing sensitive survives it.
Independently of the lock, Reveal recovery phrase always requires authentication,
and enabling/disabling the lock itself requires authentication.

## Finality UX (consensus law, never contradict)

Bitcoin anchoring is supreme: Sequentia reorganizes whenever Bitcoin reorganizes
away a block's anchor, overriding checkpoints and immediate finality. A transaction
is settled when it lands in a certified block (~60 s slot), subject always to a
Bitcoin reorg of its anchor. There is no confirmation-count bar and no anchor-depth
gating in the general UI: a light wallet cannot watch Bitcoin itself and mirrors
backend chain state; if a sync reports a (rare, Bitcoin-reorg-driven) disconnect,
the affected transaction un-settles. The two places anchoring surfaces explicitly:

- Swap review sheets state "Anchor-bound to Bitcoin (reverts only if Bitcoin
  reverts)"; nothing on-chain is ever labeled "final".
- The cross-chain (BTC->asset) swap hard-gates its preimage reveal on verifying the
  Sequentia leg's anchor evidence, because there real BTC is at stake on the answer.
- Only the pure-Lightning rail, where nothing settles on-chain, is labeled instant
  and final.

Staked tSEQ is shown LOCKED and excluded from spendable.

### Rail-crossing sell abandon (fund-safety, clock-free)

A rail-crossing SELL that signalled its broadcast intent but never landed the
asset-HTLC funding tx (a hard-kill in the millisecond gap before broadcast, or a
definitive broadcast rejection) cannot be auto-cleared, so the swap rail can wedge
on "swap in progress" with no funds actually at stake. The manual Abandon escape
frees it, but only behind layered fund-safety gates so it can never clear over a
funded HTLC. The whole decision is now FULLY CLOCK-FREE — no DateTime.now() anywhere
on the fund-safety path. The gates are: not-driving, a fresh on-disk reload of the
same swap, swap identity, the seqFundTxid guard (a recorded fund txid is never
abandonable), an explicit human warning, and — carrying the entire staleness AND
anchor-reorg margin — a CLOCK-FREE height proof. The height proof trusts an empty
on-chain HTLC scan only when the backend's current tip HEIGHT has advanced at least
~240 Sequentia blocks (≈4 h at 60-s slots) past the height recorded at broadcast.
That single depth is deliberately deep because it is the SOLE margin: it is well
past any funding-confirmation depth AND past any realistic Bitcoin-anchored reorg
depth (Sequentia reorgs whenever Bitcoin reorgs, so heights are monotonic only
modulo anchor reorgs; and a reorg deep enough to revert past the broadcast height
would also unconfirm the funding tx, so an empty scan then is correct). Heights are
monotonic and independent of any wall clock, so a slow or fast device clock —
including a forward jump — cannot make a stale backend read as fresh (the flaw the
earlier wall-clock age gate and block-time check both had, now removed).

Honest residual (the ONLY one, now that the decision is clock-free): the "nothing
was funded" authority rests on ONE esplora oracle. There is no independent second
Sequentia-UTXO source in the client, so a single backend behind a load balancer
could in principle route the utxo read to a lagging replica while the tip-height
read hits a fresh one — a single-oracle replica split that false-empties a funded
HTLC. This irreducible trust root is mitigated by reading the tip height first (a
same/catching-up replica that passes the height gate has already indexed the funding
block) plus the seqFundTxid guard, a fresh reload, the not-driving guard, swap
identity, and the explicit human warning, and is strictly safer than the web
wallet's auto-clear (which has no gates and no confirmation). It is a bounded
best-effort escape, not an unconditional guarantee; a truly independent second UTXO
oracle would be the only full fix (out of scope, shared with the web).

## Balance model (no privileged asset)

The Balance headline is the total portfolio value across every held asset and
everything held of it (on-chain, leaves, Lightning and staked), in both modes, hidden
assets included, valued in a
user-chosen reference currency (USD default; picker in the top bar, price-server
fed). Every asset counts equally toward the total: BTC (parent chain), tSEQ, issued
assets, and OpenAMP restricted assets. When prices are unavailable the headline
shows a dash and the per-asset rows carry the amounts. Below the headline, one equal
row per held asset; zero balances are hidden for every asset alike, tSEQ included.
There is no "native asset" label anywhere: the Sequence token (tSEQ) is one row among
equals, and its only special role is staking.

Each row's figure is everything held of the asset (`app/lib/src/data/portfolio.dart`):
on-chain; leaves; Lightning, the wallet's own channels (`node_key` present, state
`CHANNELD_*`) at `balance_units` (its share, the reserve included), falling back to
`spendable_units`; and, for the Sequence token, what is staked at the staking key m/2/0
(bonded stakes under the time lock and the height lock, unbonding outputs not yet
returned, the delegation record; `app/lib/src/data/stakes.dart`, read from the explorer
at most every five minutes and at once on the stake screen). What a payment may use is
still `spendable_units`. More > Mode is one setting, kept for each wallet
(`ambra.mode.<fingerprint>`), user mode by default. User mode shows one figure per row
and no rail and no Lightning control; a tap on a row shows what is staked, if any. What is not
final yet is in the figure, and developer mode alone shows it under the figure as "<amount>
<TICKER> arriving". What cannot move before a date (a vesting allocation) shows under the
figure as "<amount> <TICKER> vests on <date>", counted in the figure and never in what can be
spent. Developer mode shows the
split beneath each row, "X on-chain · Y in leaves · Z on Lightning · W staked", with the
Move to Lightning / Move to chain card. BTC's line says it has no leaves (a tree on
Sequentia holds no BTC). User mode joins the default node's operator by itself (its key
pinned), shows a receive code first on Receive, pays a receive code from leaves, boards
on-chain arrivals, and counts what is not final yet in the figure (README, "The mode, and
leaves"). A wallet that joined a leaf operator keeps
its leaf wallet syncing in either mode, and its leaves count in the figures and the
headline in both. More > Leaves shows the leaf wallet's own view: per asset, each state
the library names (`live`, `operator-confirmed`, `pending`, …), and the leaf wallet's
on-chain coins used for boards and exit fees.

## Navigation

- Onboarding Navigator stack (no bottom bar): Boot > Welcome > {Create: word-grid >
  verify-words > backed-up} | {Import} > pushReplacement > Shell. (The app lock is
  configured later, in More > Security, not during onboarding.)
- Shell = bottom tab bar over an IndexedStack (state kept per tab):
  **Balance · Send · Receive · Swap · History · More**. Android back returns to
  Balance from any tab and only exits from Balance.
- Swap tab: in user mode, the user composer: the pair's market (price, 24h, chart, best bid and
  ask, recent trades), You pay and You receive (each a searchable asset chooser and an amount,
  the two tethered), Review, then the ticket's three lines and Trade; the trades below it, Open
  then Past, as Sent, Settled or Returned, and each also one row in History. In
  developer mode, the same-chain SeqDEX composer, plus entries to "Buy with Bitcoin
  (cross-chain)" and, when a hosted LSP is configured, "Instant (Lightning)".
- More hub: Node (view/change backend), Sites (connect to a site by its code, the sites
  connected, Forget), Testnet faucet, Help (Report a problem), Mode (user or developer mode,
  and in developer mode Leaves and Contracts), Security (app lock),
  Wallet (reveal phrase / remove wallet), Assets & staking (issue/manage assets,
  stake tSEQ).
- Modals = bottom sheets: review-&-sign, reference-currency picker, fee-asset
  picker, rescue (RBF-bump / RBF-replace / CPFP), QR scanner (full-screen route),
  recovery-phrase reveal.

## Fees (open fee market)

Every Sequentia transaction Ambra builds takes its fee asset from one rule: the asset
being moved when the node accepts it (it publishes a rate for it in `/feerates`), else
the accepted asset whose largest coin covers the most fees (largest coin × rate). The
Sequence token is chosen only by that rule, never as a default or a fallback, and a
wallet holding nothing the node accepts is told so rather than sent to it. Every fee is
valued at the node's rate, the Sequence token's included. A fee-asset picker offers
every held asset the network publishes an exchange rate for. A manual
fee-rate override is always denominated in the chosen fee asset's own units per
vByte, never "sat/vB" (sats are Bitcoin-only). Parent-chain BTC sends pay their own
fee in BTC at sat/vB, with no fee-asset market (that is Bitcoin, not Sequentia).

## Design tokens (ported 1:1 from the web wallet)

Colors (`app/lib/src/theme/theme.dart`): bg `#0d1014`, glowTop `#1a212b`, panel
`#161b22`, panelDeep `#0b0e12`, line `#262d36`, txt `#e6edf3`, dim `#8b949e`, amber
`#f0a500`, amber2 `#ffb733`, green `#27ae60`, red `#e0564b`, blue `#4aa3df`,
buttonSurface `#1d242d`, primaryOnGold `#1a1200`, warnFill `#2a1d0a`, warnBorder
`#6b4e12`, warnText `#ffcf7a`, monoText `#c9d4df`, dangerBorder `#5a2a26`, qrWhite
`#ffffff`. Canvas = radial gradient (`#1a212b` > `#0d1014`) behind the header.
Single-accent discipline: gold is the only brand accent and the only gradient;
green/red/blue are semantic status only. Never `#000`/`#fff` for surfaces; the QR
card is the one pure white.

Type: system sans (SF Pro / Roboto) for all prose/UI; monospace for ALL
machine-precise values (addresses, 64-hex asset ids, txids, atom amounts). The
sans/mono split is the load-bearing trust signal. Hero balance 42/w800 + amber2
unit suffix; micro-label 12/dim/uppercase; bold reserved for numbers, identifiers,
and actions.

Rounding: cards 16, controls/buttons 10-12, inputs 10, chips 8, pills capsule.

Components (`app/lib/src/widgets/widgets.dart`): AmbraCard (panel fill, 1px line,
r16, no shadow), PrimaryButton (the one gold gradient CTA per screen, `#1a1200`
text), SecondaryButton, DangerButton (red text, no fill), bottom bar with
nested-pill active state, panelDeep inset inputs with mono variant, KvRow, history
rows (semantic pill + mono txid + signed amount), WarnCallout, MnemonicWordGrid,
white QR card. Signature interactions: the any-asset fee picker and the tethered
reference dual-field ("You'll send X TICKER").

Brand: circular near-black coin with the two-stroke gold **S** (the app icon,
`assets/icon/sequentia-s.png`). Voice: self-custodial, any-asset fees with no
privileged asset, review-before-sign, Bitcoin a first-class sibling with explicit
chain badges. Resist Material defaults (colored surfaces, secondary accents, heavy
shadows).

## ambra_core API surface (implemented)

Generated bindings live in `app/lib/src/rust/`; the Rust source of truth is
`ambra_core/src/api/mod.rs` and the modules beside it in `ambra_core/src/api/`.

- Keys/addresses: `network_name`, `generate_mnemonic`, `validate_mnemonic`,
  `descriptor_from_mnemonic`, `receive_address`, `confidential_receive_address`,
  `receive_address_at`, `validate_address`.
- Sync/state: `set_data_dir` (on-disk wallet persistence), `set_auth_header`,
  `sync_wallet`, `wallet_transactions`, `clear_wallet_cache`.
- Send: `build_send_tx` (multi-recipient, any-asset fee, optional fee rate),
  `sign_pset`, `finalize_and_broadcast`, `pset_fee`.
- Rescue: `build_rbf_bump_tx`, `build_rbf_replace_tx`, `build_cpfp_tx`,
  `cpfp_suggested_feerate`.
- Assets/staking: `build_issue_tx`, `build_reissue_tx`, `build_burn_tx`,
  `staker_public_key`, `build_stake_tx` (enforces the 40,000 tSEQ minimum and a
  time-based CSV of ~15 days).
- Staking pools (chain-independent logic in `ambra_core/src/staking.rs`):
  `build_delegate_tx` (the wallet pays its staking key m/2/0 a record's value
  and fee) then `broadcast_delegation` (creates the record from that coin and
  broadcasts both), `delegate_with_key_coin` (finishes a join whose record never
  went out, from the coin its payment left at the staking key), `find_delegation`, `build_delegation_spend` (move or leave,
  signed the way the next block's height requires; refuses when the chain tip
  cannot be read).
- Stakes (same module): `list_stakes` (every coin of the staking key that is still the
  holder's Sequence token: bonds under the time lock `(1<<22)|2532` and the height lock
  43,200, and unbonding outputs, each with its state: pending, bonded, unbondable,
  unbonding or claimable), `build_unbond` (a bond whose lock has passed into the
  unbonding output; height lock: bond height + 43,200 <= tip + 1; time lock: the tip's
  median time >= the median time of the block before the bond's + 2,532 x 512 s),
  `build_unbond_claim` (an unbonding output to a fresh wallet address once the tip's
  Bitcoin anchor is at least the unbond block's anchor + 2,016), `broadcast_stake_step`.
  Both are signed for the next block's height, as record spends are.
- Bitcoin (testnet4) wallet: `btc_sync`, `btc_prepare`, `btc_broadcast`.
- SeqDEX same-chain swap: `seqdex_build_swap_request`, `seqdex_sign_accept`.
- Cross-chain BTC->asset HTLC: `xchain_new_secret`, `xchain_seq_claim_pubkey`,
  `xchain_btc_refund_pubkey`, `xchain_btc_htlc`, `xchain_seq_redeem_script`,
  `xchain_find_btc_funding`, `xchain_verify_seq_leg_safe` (the anchor gate),
  `xchain_seq_claim`, `xchain_seq_broadcast`, `xchain_btc_refund`.
- OpenAMP: `openamp_xonly_pubkey`, `openamp_sign_sighash` (on-device Schnorr signer
  for the enclave's transfer approvals).
- Leaves (`api/leaves.rs`, logic in `ambra_core/src/leaves.rs`, over the operator's
  wallet library `bark::arca`): `leaves_exists`, `leaves_join` (create against an
  operator and node, then restore), `leaves_open`, `leaves_run` (any of the library's
  commands by name, `bark::arca::command`), `leaves_close`, `leaves_is_open`,
  `leaves_job` (the scheduled pass: sync, `care` when the app says it is due, what
  arrived, when to wake), and
  `leaves_wake_in`. Answers are the library's JSON; a refusal is its
  `{"error": {"kind", "message"}}`.
- Contract spends (`api/contracts.rs`, logic in `ambra_core/src/contracts.rs`, over the
  kit's contract engine `lwk_contracts`): `contract_known_templates`, `contract_prepare`
  (the engine's summary of a spend asked as `{templateHash, instance, request | drip,
  fund?}`, kept under its digest), `contract_sign` (signs and broadcasts only the spend
  prepared under the digest the screen showed, once) and `contract_discard`.
- Site pairing (`api/nostr.rs`, logic in `ambra_core/src/nostr.rs`): `pairing_new_keys`
  (a key pair for one pairing, not derived from the phrase), `pairing_seal` (a signed
  kind-24133 event, its content NIP-44 v2 encrypted to the site's key) and `pairing_open`
  (an event's id, signature, kind and `p` tag checked, its content decrypted).
- Lightning device signer (`api/signer.rs`): `SeqlnSigner` (from mnemonic or
  hsm_secret, `process_frame`, enforce/permissive policy), `NoiseSession`
  (Noise_XK initiator: handshake, encrypt/decrypt), `device_pubkey`,
  `seqln_device_transport_privkey` (BIP32 m/1017'/0'/0').

## Defaults

Single wallet (mirrors the web wallet); opt-in device biometric/passcode lock;
foreground + on-resume + pull-to-refresh sync (no push), and for leaves a sync on the
library's schedule while the app runs, once when it opens or comes back, plus a scheduled job while it is closed,
and the library's `care` (claims taken up, every leaf of a round planned) at the first sync and then at most every ten
minutes; testnet/faucet cues kept;
reference currency defaults to USD. Backend defaults to the public testnet node
`https://sequentiatestnet.com` and is user-configurable (More > Node, optional HTTP auth);
endpoints: `/api`, `/testnet4/api`, `/dex`, `/feerates`, `/prices`,
`/registry/index.minimal.json`, `/faucet`, `/openamp`, `/lsp`, `/anchor`.

## Roadmap (not yet implemented)

- iOS bring-up (scaffold exists; needs a macOS/Xcode machine).
- Push/background sync for the on-chain wallet (leaves have their scheduled job).
