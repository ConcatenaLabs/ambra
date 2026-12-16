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
returned, the delegation record, and a coin this wallet paid the staking key for a join
that no record has spent yet; `app/lib/src/data/stakes.dart`, read from the explorer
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
  `sign_pset`, `finalize_and_broadcast`, `pset_fee`. Max, for tSEQ (`ambra_core/src/send_max.rs`):
  `send_ready` (the figure: coins in a block, and the wallet's own change, a coin of a
  transaction whose every input is the wallet's down to a block; and what is arriving from
  others) and `build_drain_tx` (exactly those coins drained to one address in the clear, with
  no change, the amount and the fee read from the built transaction and together exactly the
  figure; a drain of a coin whose blinding does not cancel may carry the kit's one bare
  `OP_RETURN` with a confidential value, `send_max::is_carrier`, which pays no one).
- Rescue: `build_rbf_bump_tx`, `build_rbf_replace_tx` (both refuse a step with a pool:
  `staking::is_pool_step`, a transaction that creates a record, carries a statement or pays
  the staking address), `build_cpfp_tx` (with `max_fee`, a child that would pay more is not
  built: the speed-up keeps a leave within the most its review showed), `cpfp_suggested_feerate`.
- Assets/staking: `build_issue_tx`, `build_reissue_tx`, `build_burn_tx`,
  `staker_public_key`, `build_stake_tx` (enforces the 40,000 tSEQ minimum and a
  time-based CSV of ~15 days).
- Staking pools (chain-independent logic in `ambra_core/src/staking.rs`):
  `join_cost` (what a join pays its staking key m/2/0 at the rate in force: a record
  of the dust floor plus eleven move fees, or 0.001 tSEQ if that is more, and the fee
  of creating it), `pool_thresholds` (every threshold at a rate, reading nothing),
  `join_plan` (what a join would do now, read from a fresh scan of the wallet, given the joins of
  every live family of the join's notes, if any (`FamilyJoin`: each join's record, record coin,
  the payment that made that coin and its coins, the newest last; grouped by conflict,
  `staking::families_of`): with families, from each family's newest join whose coins are still the
  wallet's, one payment spending a coin of each when there are several
  (`staking::plan_join_families`); within one family from its coins (`staking::plan_join_in`: the
  family's record coin whole while it funds a record at today's figures, else a payment that
  must spend it, `family_coins`; or, when the family's payment can be read nowhere, a payment
  that must spend that payment's coins); with none, the smallest
  confirmed coin at the staking address holding at least a full join's amount and its
  creation's fee and at most twice that (`staking::join_coins`, `PoolCosts::least_join_coin`,
  `most_join_coin`), wholly into the record with no change, or else an exact payment, with
  the coins that payment spends and its own fee, built then as it will be signed (or, when
  the chain cannot make it now, why: `payment_refused`); the node's rate it was priced at),
  `build_join_with_coin` (a join from that coin) or `build_delegate_tx` (the payment) then
  `build_join_with_payment` (the record made from it), which build and sign everything and send
  nothing (`JoinBuilt`: the record's id, expiry, coin and bytes; the payment's id, bytes and the
  coins it spends), so the app writes the join's note whole before anything is sent; each
  refuses with `staking::STEP_CHANGED` and builds nothing when the plan made again at that
  moment, at the rate the review was priced at, is not the one the confirmation showed, when
  the payment spends other coins or a higher fee than shown (`staking::payment_as_reviewed`),
  or when a fee shown no longer clears the network's minimum at the rate now
  (`staking::fee_holds`; a rate that moved within that changes nothing). `send_join` sends
  exactly what was built, the payment first, after checking on the signed bytes that each
  transaction is the one noted (its id, and the coins it spends) and that the join conflicts
  with every earlier join of its family (`staking::conflicts_with_every`, ancestors among the
  family's payments counted); an error means nothing was sent; otherwise the answer is a
  `JoinSent`: the record (its transaction, the expiry signed into its statement, the coin it
  spends), what became of the payment and of the record (`StepOutcome`), the payment's id and
  the coins it spends, and, when the node refused either, its reason and whether that refusal
  was a conflict with a step it holds (`staking::refused_for_conflict`). The answer only
  chooses one sentence; it never changes a note's life (`staking::answer_class` reads the
  node's code; "already known", -27 and `txn-same-nonwitness-data-in-mempool` mean the node
  holds it; with no code, as this network's public explorer passes on only the last line of the
  node's error, that line is the node's refusal when it is in the node's own words). A conflict is
  read from one list, `staking::CONFLICT_WORDS` (the replacement forms only), which the Send tab
  reads too (`is_conflict_refusal`). `build_join_with_coin` and `build_delegate_tx` take one scan
  after the prompt for the PIN or fingerprint, the one the record or the payment is signed from,
  and refuse on it (`staking::STEP_CHANGED`, `staking::plan_for_signing`) when it holds a step of
  this key not in a block that the family passed does not name (`staking::steps_all_named`), or
  when the join it plans is not the one reviewed. A join again with no free family coin is refused with
  `staking::FAMILY_COINS_IN_USE`, no node having answered. `staking_state` also gives every
  record of this key in the wallet's history (`records`). `spender_in_block` corroborates the explorer's spender of a coin (its
  transaction spends that coin and names a block; one the explorer no longer holds is in no
  block; any other answer is could not read), and `first_input` reads the coin a transaction
  spends first. `send_step` sends a move or a leave; a
  refusal because an earlier step on the same coin still waits is said as
  `staking::EARLIER_WAITS` (`staking::step_refused`). `pset_spends` lists the coins a PSET spends (`txid:vout`), so a refused send can be told apart by
  what it spent. `staking_state` reads where the key stands
  with pools (the record in force: the record of this key in a block that no block has spent,
  the only record a move or a leave spends, read by `staking::read_staking` from
  `<origin>/delegation/<controller>` first, stripping `/api` from `esplora_url`, corroborating
  the named `signer` against `sequentia_delegation_script(controller, signer)` on the chain via
  `/utxo` or `/txs` and checking any confirmed step past `tip.height` when `signer` is `null`,
  or, when the explorer answers `404` or `405` on that route, from the record the device last
  read in force (`known_record`, a hint checked every time), the probes at the board's pools,
  the newest record in the wallet's own history, and the staking address's history newest first
  (`staking::KEY_HISTORY_PAGES` pages at most, finishing all transactions of an ended record's
  block, snapshotting `blocks/tip/hash` and `blocks/tip/height` before page 1 and verifying both
  alongside page anchors before every multi-page return), each candidate followed forward
  along its own membership only (`staking::MEMBERSHIP_HOPS` steps at most, following unconfirmed
  spends to the mempool tip); on the `404`/`405` fallback the confirmed history scan runs before
  enforcing the 50-unconfirmed limit; once a live record is verified, neither 50 or more unconfirmed
  transactions nor an unavailable or malformed first mempool page at the staking `P2WPKH` address
  blocks reading, moving or leaving (waiting joins are discovered from the wallet's history and, on
  a best-effort basis, the staking address's first mempool page), whereas with no live record 50 or
  more unconfirmed transactions at the staking address, a `5xx` or malformed answer, a spender named
  by `/outspend` that `/tx` cannot serve, or `staking::KEY_HISTORY_PAGES` reached on the fallback
  scan is an error, could not read, never "in no pool"; a move or a leave of the live record waiting
  in the mempool (`leaving` for a leave); waiting joins of the key discovered from the wallet's
  history and, on a best-effort basis, the staking address's first mempool page (`joins`), never in
  force, each with its expiry; the statements
  rule's height (`statements_from`, 0 where the chain has none); the tip, and the steps of this key the wallet holds that are not
  in a block yet and spend only its coins, `staking::mempool_steps`; an error is "could not
  read"), `tx_status` whether
  the explorer knows a transaction and whether it is mined (read from `/tx/:txid`, since
  `/tx/:txid/status` answers "unconfirmed" for any txid), and `stake_tx_expiry` the expiry
  in a built record transaction. A join's payment (`build_delegate_tx`, from a scan made then)
  spends only confirmed, explicit tSEQ coins, the fewest that cover it, largest first
  (`staking::payment_coins`, `pay_from_fewest`), and pays its fee in tSEQ; when the wallet
  holds enough but not in such coins, the refusal says why (`COINS_ARRIVING`,
  `COINS_CONFIDENTIAL`). Every coin at the staking address is part of the wallet (the kit's
  `WolletBuilder::with_staking_key`, m/2/0, checked against the phrase's signer with
  `check_staking_key` once built): counted in the balance, spent by any send, and read by
  `join_plan` through the kit's `staking_key_coins`.
  `find_delegation` (an explorer answer it could not read is an error, never "no
  delegation"), `quote_delegation_spend` (what a move or a leave of the record a review shows
  pays, measured on the spend signed with a throwaway key padded to the 73-byte maximum
  bare-script signature, `staking::MAX_RECORD_SIG_SCRIPT`, never this wallet's key: nothing is
  signed for a review), `build_delegation_spend` (after Confirm: the move or leave of exactly
  that record, `txid:vout`, refused with `staking::STEP_CHANGED` unless it is still the record
  in force, paying exactly the fee quoted, refused the same way without returning or sending a
  transaction when `fee_holds` rejects the built transaction against the network's minimum at the
  rate now; on `STEP_CHANGED` the app re-reads and retries up to 3 times while the step remains
  allowed; signed the way the next block's height requires; refuses when the chain tip cannot
  be read, and refuses, before signing, a move that would leave the record less than the dust
  floor and one move's fee; a leave pays the wallet's rate when the record holds it, else all
  above the dust floor down to the network's minimum, 100 reference atoms per 1000 vbytes, and
  is refused only below that), `stake_tx_fee` (what a built staking transaction pays).
  Every threshold is priced from the sizes both Sequentia wallets share
  (`staking::CREATE_VB` 370, `MOVE_VB` 413, `LEAVE_VB` 235); each fee starts there and
  is then set from the built transaction's own size. A refusal the person can act on carries the mark
  `[refusal] ` and plain words, and the app shows it as written. Every transaction that creates a record (a join, a move) carries the
  staking key's statement over it: an `OP_RETURN` signed (BIP340) over the chain's
  genesis, the record's script, the transaction's first input and an expiry 144 blocks
  past the tip, which the chain requires of every new record from its
  stake-authorization height. No record transaction is kept to be sent later: each is
  built just before its broadcast, so a statement never expires on the phone. These
  transactions pay their fee in tSEQ, the coins they move: their own size at the
  wallet's rate (2,000 reference atoms per 1000 vbytes) at the node's rate for tSEQ,
  passed in as `fee` and refused when the node takes no tSEQ for fees. `build_unbond`
  and `build_unbond_claim` below pay the same way (an unbond at most 1% of the stake).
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
