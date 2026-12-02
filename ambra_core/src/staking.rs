//! Staking pools on any Sequentia chain: joining, finding, moving and leaving a
//! delegation record.
//!
//! [`crate::api`] wraps these for the app on the testnet. They take the chain
//! ([`StakeChain`]) and the explorer URL as arguments, so the same code can be
//! driven against a private chain by `tests/stake_records.rs`.
//!
//! Delegating lends this wallet's stake WEIGHT to a pool's signer. The staked
//! coins are never touched, and the pool can never spend them: its key appears
//! nowhere in the staking output's spending condition. What is lent lives in one
//! small bare output, the delegation record, which only this wallet's staking key
//! (m/2/0, the same key the stake is bonded to) can spend.
//!
//! # Joining
//!
//! The network accepts a record only from a transaction that spends a coin of
//! its controller, the staking key, and carries that key's **statement** over
//! the record: an `OP_RETURN` signed by the staking key over this chain's
//! genesis, the record's script, the transaction's first input and an expiry
//! height, after which no block may include it. The wallet's coins belong to its
//! descriptor keys, not to that key, so a join is two transactions, mined
//! together:
//!
//! 1. an ordinary wallet payment of [`DELEGATION_AUTHORIZATION_ATOMS`] to the
//!    staking key's `P2WPKH` ([`add_delegation_authorization`]), reviewed and
//!    signed like any other payment;
//! 2. the record and its statement, funded by that coin and nothing else
//!    ([`join_with_signed`]), signed with the staking key. It spends the coin
//!    unconfirmed.
//!
//! If the payment went out and the record did not, or the record was never
//! mined before its statement expired, the coin it left at the staking key
//! finishes the join instead of a new payment ([`join_with_key_coin`]), with a
//! statement signed afresh. No record transaction is ever kept to be sent later:
//! each is built from the chain as it stands, just before it is broadcast.
//!
//! # Fees
//!
//! These transactions spend only the staking key's Sequence token, so they pay
//! their fee in it. The fee is the transaction's own size at the rate the wallet
//! pays everywhere ([`StakeFee`]), valued at the node's rate for the Sequence
//! token, never a fixed number of atoms: a fixed count is worth less to a node
//! whenever the token's rate falls, until it no longer clears the relay floor.
//!
//! # Moving and leaving
//!
//! Both spend the record, signed the way the block after the explorer's tip
//! requires ([`StakeChain::signing_after`]): the legacy signature hash below the
//! chain's `pos_records_v2_height`, the segwit-v0 one committing to the amount
//! from it. A spend signed for one side is invalid on the other, so a tip the
//! wallet cannot read is a refusal, never a guess. A move creates a record, so
//! it carries the staking key's statement over the new one, signed for this
//! spend; leaving creates none.

use anyhow::{anyhow, Result};
use lwk_wollet::elements::confidential::Value;
use lwk_wollet::elements::hex::FromHex;
use lwk_wollet::elements::secp256k1_zkp::{PublicKey, Secp256k1, SecretKey};
use lwk_wollet::elements::{AssetId, BlockHash, Script, Transaction, Txid};
use lwk_wollet::sequentia_delegation::{delegation_txid_from_hex, p2wpkh_script_pubkey};
use lwk_wollet::sequentia_stake_records::find_key_coins;
use lwk_wollet::{
    build_delegation_create_tx, build_delegation_spend_tx, build_unbond_claim_tx, build_unbond_tx,
    parse_delegation_script, pos_records_v2_height, sequentia_delegation_script,
    sequentia_stake_script, sequentia_unbond_script, DelegationCreatePlan, DelegationSpendPlan,
    Network, StakeOutput, StakeRecordSigning, TxBuilder, UnbondClaimPlan, UnbondPlan,
    UnbondingOutput, Wollet, RECORD_STATEMENT_EXPIRY_BLOCKS, RECORD_STATEMENT_MAX_EXPIRY,
};

use crate::api::DelegationRecord;

/// The record's own value: enough to clear the dust floor and pay the fee for a
/// handful of moves between pools, since each move takes its fee out of the
/// record. All of it comes back when the delegation is reclaimed.
pub const DELEGATION_RECORD_ATOMS: u64 = 100_000; // 0.001 tSEQ

/// What the payment to the staking key holds beyond the record, toward the fee
/// of the transaction creating it. That fee is measured when the record is built
/// ([`StakeFee`]): what the reserve does not cover comes out of the record, and
/// what it leaves over goes into the record, from which leaving returns it.
pub const DELEGATION_FEE_RESERVE_ATOMS: u64 = 500;

/// Elements' default relay dust floor: refuse here rather than let the broadcast
/// fail with something the user cannot act on.
pub const DUST_FLOOR: u64 = 1_000;

/// What the wallet pays the staking key's `P2WPKH` to join: the record and the
/// reserve toward its fee. One fixed amount, because it is how a join's coin is
/// told apart from the other coins paid to that key (a split pool pays its
/// delegators there), including a coin an earlier join left waiting.
pub const DELEGATION_AUTHORIZATION_ATOMS: u64 =
    DELEGATION_RECORD_ATOMS + DELEGATION_FEE_RESERVE_ATOMS;

/// The rate the wallet pays every Sequentia transaction at, in reference atoms
/// per 1000 vbytes, as [`crate::api`] applies it to a payment it builds.
pub const WALLET_REFERENCE_RATE_KVB: u64 = 2_000;

/// What a staking transaction pays: its size at `reference_kvb` reference atoms
/// per 1000 vbytes, in atoms of the Sequence token at `sequence_rate`, the
/// node's rate for that token (a fee of `a` atoms is worth `a * rate / 1e8`
/// reference atoms to it). The relay floor is a rate in reference atoms, so a
/// fee priced this way clears it at any rate the token has.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StakeFee {
    pub reference_kvb: u64,
    pub sequence_rate: u64,
}

impl StakeFee {
    /// The wallet's own rate ([`WALLET_REFERENCE_RATE_KVB`]) at the node's rate
    /// for the Sequence token. A rate of 0 means the node takes no Sequence token
    /// for fees, and these transactions can pay in nothing else.
    pub fn at_node_rate(sequence_rate: u64) -> Result<StakeFee> {
        StakeFee::new(WALLET_REFERENCE_RATE_KVB, sequence_rate)
    }

    pub fn new(reference_kvb: u64, sequence_rate: u64) -> Result<StakeFee> {
        if sequence_rate == 0 {
            return Err(anyhow!(
                "the node takes no tSEQ for fees now, and a pool membership's own transactions can pay only in tSEQ"
            ));
        }
        if reference_kvb == 0 {
            return Err(anyhow!("a fee rate of 0 pays nothing"));
        }
        Ok(StakeFee {
            reference_kvb,
            sequence_rate,
        })
    }

    /// The fee, in atoms of the Sequence token, of a transaction of `vsize`
    /// vbytes: the reference amount rounded up, then its atoms rounded up, so
    /// that the node's own rounding never takes it below the rate.
    pub fn atoms(&self, vsize: u64) -> u64 {
        let reference = (vsize as u128 * self.reference_kvb as u128).div_ceil(1000);
        let atoms = (reference * 100_000_000u128).div_ceil(self.sequence_rate as u128);
        u64::try_from(atoms).unwrap_or(u64::MAX)
    }
}

/// The virtual size of a raw transaction, as the node measures it for its fee
/// rate: its weight over four, rounded up.
pub fn vsize_of(raw_hex: &str) -> Result<u64> {
    let tx: Transaction = lwk_wollet::elements::encode::deserialize(
        &Vec::<u8>::from_hex(raw_hex).map_err(|e| anyhow!("{e:?}"))?,
    )
    .map_err(|e| anyhow!("{e:?}"))?;
    Ok(tx.vsize() as u64)
}

/// Build a transaction whose fee is its own size at `fee`: once to measure it,
/// then again at the fee that size needs, with one vbyte to spare because a
/// signature over different bytes can be a byte longer. Checked against the
/// size of what is returned.
fn sized_to_fee(
    fee: &StakeFee,
    mut build: impl FnMut(u64) -> Result<(String, Txid)>,
) -> Result<(String, Txid)> {
    let (mut raw, mut id) = build(fee.atoms(400))?;
    for _ in 0..3 {
        let fee_atoms = fee.atoms(vsize_of(&raw)? + 1);
        (raw, id) = build(fee_atoms)?;
        if fee_atoms >= fee.atoms(vsize_of(&raw)?) {
            return Ok((raw, id));
        }
    }
    Err(anyhow!("could not settle this transaction's fee against its size"))
}

/// The chain a staking operation is for.
#[derive(Debug, Clone)]
pub struct StakeChain {
    /// The network: its Sequence token and its genesis.
    pub network: Network,
    /// The first block whose record spends carry the second-generation
    /// signature (`pos_records_v2_height`).
    pub records_v2_height: u32,
    /// The relative locks a stake of this wallet's key may carry, each looked
    /// for when the wallet lists its stakes: the height lock the web wallet
    /// and the extension bond with, and the time lock Ambra bonds with.
    pub stake_csvs: Vec<u32>,
    /// Parent-chain blocks an unbonding output waits, counted from the anchor
    /// of the block that created it (Sequentia blocks on a chain without
    /// anchors, as the node counts them).
    pub unbond_depth: u32,
    /// Blocks past the tip a record's statement stays valid for: the node
    /// wallet's own `-posauthexpiry` (144) on every real chain.
    pub statement_blocks: u32,
}

impl StakeChain {
    /// The Sequentia testnet, switching at the height the kit carries for it.
    pub fn testnet() -> Self {
        let network = crate::sequentia_testnet();
        let records_v2_height = pos_records_v2_height(&network);
        StakeChain {
            network,
            records_v2_height,
            stake_csvs: vec![HEIGHT_CSV, TIME_CSV],
            unbond_depth: UNBOND_ANCHOR_DEPTH,
            statement_blocks: RECORD_STATEMENT_EXPIRY_BLOCKS,
        }
    }

    /// The chain's genesis, which every statement signs so that it is valid on
    /// this chain alone.
    pub fn genesis(&self) -> BlockHash {
        self.network.genesis_hash()
    }

    /// The last height a statement signed after `tip` may be mined at: valid in
    /// the next [`StakeChain::statement_blocks`] blocks and refused after them.
    /// A tip of 0 is what [`tip_height`] answers when it could not read the
    /// chain; a statement signed for it would already have expired, so it is
    /// refused.
    pub fn statement_expiry(&self, tip: u32) -> Result<u32> {
        if tip == 0 {
            return Err(anyhow!(
                "could not read the chain's height, which a pool membership's signature names; try again"
            ));
        }
        Ok(tip
            .saturating_add(self.statement_blocks.max(1))
            .min(RECORD_STATEMENT_MAX_EXPIRY))
    }

    /// The Sequence token's asset id.
    pub fn asset(&self) -> AssetId {
        *self.network.policy_asset()
    }

    /// The signature a record spend needs to enter the block after `tip`.
    ///
    /// A tip of 0 is what [`tip_height`] answers when it could not read the
    /// chain, and a record spend signed for the wrong side of the fork height is
    /// invalid, so 0 is refused rather than signed for.
    pub fn signing_after(&self, tip: u32) -> Result<StakeRecordSigning> {
        if tip == 0 {
            return Err(anyhow!(
                "could not read the chain's height, which decides how this is signed; try again"
            ));
        }
        Ok(StakeRecordSigning::for_next_block(
            tip,
            self.records_v2_height,
        ))
    }
}

/// The staking key's secret: m/2/0. It alone can spend a delegation record and
/// the coin that authorises one.
pub fn staker_secret(mnemonic: &str) -> Result<SecretKey> {
    use lwk_wollet::bitcoin::bip32::{ChildNumber, DerivationPath};
    let signer = lwk_signer::SwSigner::new(mnemonic, false).map_err(|e| anyhow!("{e:?}"))?;
    let path = DerivationPath::from(vec![
        ChildNumber::Normal { index: 2 },
        ChildNumber::Normal { index: 0 },
    ]);
    let xprv = signer.derive_xprv(&path).map_err(|e| anyhow!("{e:?}"))?;
    SecretKey::from_slice(&xprv.private_key.secret_bytes()).map_err(|e| anyhow!("{e:?}"))
}

/// The 33-byte compressed public key of `secret`.
pub fn public_bytes(secret: &SecretKey) -> Vec<u8> {
    PublicKey::from_secret_key(&Secp256k1::signing_only(), secret)
        .serialize()
        .to_vec()
}

/// Refuse a pool signer that is the staking key itself: the network refuses
/// such a record, and it would mean nothing anyway.
pub fn check_signer(controller: &[u8], signer: &[u8]) -> Result<()> {
    if controller == signer {
        return Err(anyhow!(
            "that is this wallet's own staking key; delegating to yourself is what already happens with no pool at all"
        ));
    }
    Ok(())
}

/// The first step of a join: the wallet pays the staking key's `P2WPKH` the
/// record's value and the fee of the transaction that will create it.
pub fn add_delegation_authorization(builder: TxBuilder, controller: &[u8]) -> TxBuilder {
    builder.add_record_authorization(controller, DELEGATION_AUTHORIZATION_ATOMS)
}

/// A coin of the staking key: an explicit Sequence token output at its `P2WPKH`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KeyCoin {
    pub txid: Txid,
    pub vout: u32,
    pub value: u64,
}

/// Build and sign the transaction creating a record for `signer` from `coin`,
/// with the staking key's statement over it, valid for the
/// [`StakeChain::statement_blocks`] blocks after `tip`. Returns `(raw_hex, txid)`.
///
/// The fee is the transaction's size at `fee`. Whatever the coin holds beyond
/// the fee and [`DELEGATION_RECORD_ATOMS`] goes to `change_spk` when it can be
/// relayed on its own, and into the record otherwise, from which leaving returns
/// it; a fee beyond the reserve comes out of the record.
pub fn build_delegation_create(
    chain: &StakeChain,
    coin: &KeyCoin,
    controller_secret: &SecretKey,
    signer: &[u8],
    change_spk: Script,
    tip: u32,
    fee: &StakeFee,
) -> Result<(String, Txid)> {
    let controller = public_bytes(controller_secret);
    check_signer(&controller, signer)?;
    let expiry_height = chain.statement_expiry(tip)?;
    sized_to_fee(fee, |fee_atoms| {
        let spare = coin
            .value
            .checked_sub(fee_atoms)
            .filter(|spare| *spare >= DUST_FLOOR)
            .ok_or_else(|| {
                anyhow!(
                    "the staking key's coin holds {} atoms, and a record needs {} beyond its fee of {} atoms",
                    coin.value,
                    DUST_FLOOR,
                    fee_atoms
                )
            })?;
        let record_value = if spare >= DELEGATION_RECORD_ATOMS + DUST_FLOOR {
            DELEGATION_RECORD_ATOMS
        } else {
            spare
        };
        build_delegation_create_tx(&DelegationCreatePlan {
            coin_txid: coin.txid,
            coin_vout: coin.vout,
            coin_value: coin.value,
            asset: chain.asset(),
            controller_secret: *controller_secret,
            signer: signer.to_vec(),
            record_value,
            change_spk: change_spk.clone(),
            fee_atoms,
            dust_floor: DUST_FLOOR,
            locktime: tip,
            genesis_hash: chain.genesis(),
            expiry_height,
        })
        .map_err(|e| anyhow!("{e:?}"))
    })
}

/// The coin `authorization` paid the staking key for a record: exactly
/// [`DELEGATION_AUTHORIZATION_ATOMS`] of the Sequence token at its `P2WPKH`.
pub fn authorization_coin(
    chain: &StakeChain,
    authorization: &Transaction,
    controller: &[u8],
) -> Result<KeyCoin> {
    let coins = find_key_coins(authorization, controller, chain.asset());
    coins
        .into_iter()
        .find(|(_, v)| *v == DELEGATION_AUTHORIZATION_ATOMS)
        .map(|(vout, value)| KeyCoin {
            txid: authorization.txid(),
            vout,
            value,
        })
        .ok_or_else(|| anyhow!("this payment does not pay the staking key for a record"))
}

/// Finish a join: build the record from the coin the signed `authorization`
/// pays the staking key, then broadcast the payment and the record, in that
/// order. Returns the record transaction's id.
///
/// The record is built before anything is broadcast, so a join that cannot be
/// finished sends nothing. If the payment goes out and the record does not, the
/// coin waits at the staking key and [`join_with_key_coin`] finishes the join.
pub fn join_with_signed(
    chain: &StakeChain,
    esplora_url: &str,
    authorization: &Transaction,
    controller_secret: &SecretKey,
    signer: &[u8],
    change_spk: Script,
    fee: &StakeFee,
) -> Result<String> {
    let coin = authorization_coin(chain, authorization, &public_bytes(controller_secret))?;
    let (create_hex, create_id) = build_delegation_create(
        chain,
        &coin,
        controller_secret,
        signer,
        change_spk,
        tip_height(esplora_url),
        fee,
    )?;
    let auth_hex = lwk_wollet::elements::encode::serialize_hex(authorization);
    broadcast(esplora_url, &auth_hex)?;
    let sent = broadcast(esplora_url, &create_hex)?;
    if sent != create_id.to_string() {
        return Err(anyhow!(
            "the explorer accepted {sent}, not the record {create_id}"
        ));
    }
    Ok(sent)
}

/// Finish a join whose record never went out, or was never mined before its
/// statement expired: create the record from the coin that join paid the
/// staking key, exactly [`DELEGATION_AUTHORIZATION_ATOMS`] at its `P2WPKH`, with
/// a statement signed now. Returns the record transaction's id, or `None` when
/// there is no such coin and the join starts with a payment.
///
/// Other coins at that key (a split pool pays its delegators there) are left
/// alone: they are not what the user asked to spend, and a payout can still be
/// waiting out its maturity.
pub fn join_with_key_coin(
    chain: &StakeChain,
    esplora_url: &str,
    controller_secret: &SecretKey,
    signer: &[u8],
    change_spk: Script,
    fee: &StakeFee,
) -> Result<Option<String>> {
    let controller = public_bytes(controller_secret);
    check_signer(&controller, signer)?;
    let coin = match join_coins(chain, esplora_url, &controller)?.first() {
        Some(c) => c.clone(),
        None => return Ok(None),
    };
    let (hex, _) = build_delegation_create(
        chain,
        &coin,
        controller_secret,
        signer,
        change_spk,
        tip_height(esplora_url),
        fee,
    )?;
    Ok(Some(broadcast(esplora_url, &hex)?))
}

/// The coins a join paid the staking key and no record has spent yet:
/// [`DELEGATION_AUTHORIZATION_ATOMS`] each at its `P2WPKH`. The wallet's own
/// descriptor never sees that key, so these are what the wallet must count and
/// offer to finish; a coin a record spends in the mempool is not among them.
pub fn join_coins(chain: &StakeChain, esplora_url: &str, controller: &[u8]) -> Result<Vec<KeyCoin>> {
    let mut coins = key_coins(chain, esplora_url, controller)?;
    coins.retain(|c| c.value == DELEGATION_AUTHORIZATION_ATOMS);
    Ok(coins)
}

/// The unspent coins of the staking key at its `P2WPKH`, per the explorer.
pub fn key_coins(chain: &StakeChain, esplora_url: &str, controller: &[u8]) -> Result<Vec<KeyCoin>> {
    let script = p2wpkh_script_pubkey(controller);
    let list = get_json(
        esplora_url,
        &format!("scripthash/{}/utxo", scripthash(&script)),
    )?;
    let asset = chain.asset().to_string();
    let mut out = Vec::new();
    for u in list.as_array().cloned().unwrap_or_default() {
        // A blinded coin has no readable value or asset; the record could not
        // be built from it anyway.
        if u.get("asset").and_then(|a| a.as_str()) != Some(asset.as_str()) {
            continue;
        }
        let (Some(txid), Some(vout), Some(value)) = (
            u.get("txid").and_then(|v| v.as_str()),
            u.get("vout").and_then(|v| v.as_u64()),
            u.get("value").and_then(|v| v.as_u64()),
        ) else {
            continue;
        };
        out.push(KeyCoin {
            txid: delegation_txid_from_hex(txid).map_err(|e| anyhow!("{e:?}"))?,
            vout: vout as u32,
            value,
        });
    }
    Ok(out)
}

/// The records of `controller` among the wallet's own transactions: those it
/// funded from its own coins, which is how a record was created before the
/// network required a coin of the controller.
pub fn records_in_wallet_history(
    wollet: &Wollet,
    controller: &[u8],
) -> Result<Vec<(Option<u32>, DelegationRecord)>> {
    let mut found = Vec::new();
    for wtx in wollet.transactions().map_err(|e| anyhow!("{e:?}"))? {
        for (vout, out) in wtx.tx.output.iter().enumerate() {
            let Some((c, signer)) = parse_delegation_script(&out.script_pubkey) else {
                continue;
            };
            if c != controller {
                continue;
            }
            let Value::Explicit(value) = out.value else {
                continue; // a blinded record carries no readable value
            };
            found.push((
                wtx.height,
                DelegationRecord {
                    txid: wtx.txid.to_string(),
                    vout: vout as u32,
                    value,
                    signer: tohex(&signer),
                    confirmed: wtx.height.is_some(),
                },
            ));
        }
    }
    Ok(found)
}

/// The records of `controller` created from a coin of the staking key, found
/// through the history of its `P2WPKH`, newest first.
///
/// At most one record per controller is live, and a record created while
/// another is live is invalid, so only the newest such record can still be
/// unspent. The history is read a page at a time until a page holds one.
fn records_in_key_history(
    esplora_url: &str,
    controller: &[u8],
) -> Result<Vec<(Option<u32>, DelegationRecord)>> {
    const PAGE: usize = 25; // confirmed transactions per page, Esplora's own
    const MAX_PAGES: usize = 40;
    let hash = scripthash(&p2wpkh_script_pubkey(controller));
    let mut path = format!("scripthash/{hash}/txs");
    let mut found = Vec::new();
    for _ in 0..MAX_PAGES {
        let page = get_json(esplora_url, &path)?;
        let txs = page.as_array().cloned().unwrap_or_default();
        let mut last_confirmed = None;
        let mut confirmed = 0usize;
        for tx in &txs {
            let Some(txid) = tx.get("txid").and_then(|v| v.as_str()) else {
                continue;
            };
            let height = if tx.pointer("/status/confirmed").and_then(|v| v.as_bool()) == Some(true)
            {
                confirmed += 1;
                last_confirmed = Some(txid.to_string());
                tx.pointer("/status/block_height")
                    .and_then(|v| v.as_u64())
                    .map(|h| h as u32)
            } else {
                None
            };
            for (vout, out) in tx
                .get("vout")
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default()
                .iter()
                .enumerate()
            {
                let Some(spk) = out.get("scriptpubkey").and_then(|v| v.as_str()) else {
                    continue;
                };
                let Ok(bytes) = Vec::<u8>::from_hex(spk) else {
                    continue;
                };
                let Some((c, signer)) = parse_delegation_script(&Script::from(bytes)) else {
                    continue;
                };
                let Some(value) = out.get("value").and_then(|v| v.as_u64()) else {
                    continue; // a blinded record carries no readable value
                };
                if c != controller {
                    continue;
                }
                found.push((
                    height,
                    DelegationRecord {
                        txid: txid.to_string(),
                        vout: vout as u32,
                        value,
                        signer: tohex(&signer),
                        confirmed: height.is_some(),
                    },
                ));
            }
        }
        if !found.is_empty() || confirmed < PAGE {
            break;
        }
        match last_confirmed {
            Some(last) => path = format!("scripthash/{hash}/txs/chain/{last}"),
            None => break,
        }
    }
    Ok(found)
}

/// This wallet's live delegation, or `None`.
///
/// Three ways of looking, because none alone is enough:
///
///  * `history`, the records in the wallet's own transactions
///    ([`records_in_wallet_history`]): those it funded from its own coins.
///  * the history of the staking key's `P2WPKH`: the record a join creates
///    spends the coin paid there, so nothing in that transaction is the
///    wallet's and no wallet scan downloads it.
///  * asking the explorer for unspent outputs at the record script, for each
///    signer worth trying, finds it whatever created it, including a MOVE,
///    which spends only the old record and pays only the new one, and survives
///    a restore onto a device that has never seen any of this.
///
/// `probe_signers` is what to try in the last pass: the pool board's signers,
/// plus any this device has used before. They are a HINT, never a source of
/// truth: a pool with no weight and no announced policy is not on the board at
/// all.
pub fn find_delegation_from(
    esplora_url: &str,
    controller: &[u8],
    history: Vec<(Option<u32>, DelegationRecord)>,
    probe_signers: Vec<String>,
) -> Result<Option<DelegationRecord>> {
    // (txid, vout) -> (height, record, already known unspent)
    let mut by_outpoint: std::collections::BTreeMap<
        (String, u32),
        (Option<u32>, DelegationRecord, bool),
    > = Default::default();
    for (h, rec) in history
        .into_iter()
        .chain(records_in_key_history(esplora_url, controller)?)
    {
        by_outpoint.insert((rec.txid.clone(), rec.vout), (h, rec, false));
    }

    //    `probe_signers` is tried in ORDER and the sweep stops as soon as
    //    anything is found, so the caller can put the handful of signers this
    //    device has actually used first. The ordinary case then costs one
    //    request instead of one per pool on every refresh, while a seed restored
    //    onto a device that remembers nothing still sweeps the whole board.
    let mut probed = 0usize;
    for signer_hex in probe_signers {
        // Stop on what an EARLIER PROBE found, never on the history passes:
        // they find the record this wallet created, which a later move has
        // spent, and skipping the probe would report "not delegating" for a
        // delegation that is very much alive.
        if probed > 0 {
            break;
        }
        let signer = match lwk_wollet::sequentia_delegation::delegation_pubkey_from_hex(
            &signer_hex,
            "signer",
        ) {
            Ok(s) => s,
            Err(_) => continue,
        };
        let script = sequentia_delegation_script(controller, &signer);
        let utxos = match scripthash_utxos(esplora_url, &scripthash(&script)) {
            Ok(u) => u,
            Err(_) => continue, // transient: the other signers still get their turn
        };
        for (txid, vout, value, height) in utxos {
            let rec = DelegationRecord {
                txid: txid.clone(),
                vout,
                value,
                signer: signer_hex.clone(),
                confirmed: height.is_some(),
            };
            by_outpoint.insert((txid, vout), (height, rec, true));
            probed += 1;
        }
    }

    if by_outpoint.is_empty() {
        return Ok(None);
    }
    let mut candidates: Vec<(Option<u32>, DelegationRecord, bool)> =
        by_outpoint.into_values().collect();
    // Unconfirmed first (it is the most recent thing that happened), then by
    // height descending: a move spends the old record and creates a new one, so
    // the most recent unspent record is the one in force.
    candidates.sort_by_key(|(h, _, _)| std::cmp::Reverse(h.unwrap_or(u32::MAX)));
    for (_, rec, known_unspent) in candidates {
        if known_unspent || !outpoint_is_spent(esplora_url, &rec.txid, rec.vout)? {
            return Ok(Some(rec));
        }
    }
    Ok(None)
}

/// Spend the delegation record `rec`: move to `rotate_to`, or leave (`None`),
/// paying the record's coins to `reclaim_spk`. Signed for the block after the
/// explorer's tip; a move carries the staking key's statement over its new
/// record, valid for the [`StakeChain::statement_blocks`] blocks after that tip.
/// The fee, the transaction's size at `fee`, comes out of the record. Returns
/// `(raw_hex, txid)`.
pub fn spend_delegation(
    chain: &StakeChain,
    esplora_url: &str,
    rec: &DelegationRecord,
    controller_secret: &SecretKey,
    rotate_to: Option<Vec<u8>>,
    reclaim_spk: Script,
    fee: &StakeFee,
) -> Result<(String, Txid)> {
    build_delegation_spend(
        chain,
        rec,
        controller_secret,
        rotate_to,
        reclaim_spk,
        tip_height(esplora_url),
        fee,
    )
}

/// [`spend_delegation`] for the block after `tip`.
pub fn build_delegation_spend(
    chain: &StakeChain,
    rec: &DelegationRecord,
    controller_secret: &SecretKey,
    rotate_to: Option<Vec<u8>>,
    reclaim_spk: Script,
    tip: u32,
    fee: &StakeFee,
) -> Result<(String, Txid)> {
    if !rec.confirmed {
        return Err(anyhow!(
            "the last delegation change has not confirmed yet; wait for it"
        ));
    }
    let current_signer =
        lwk_wollet::sequentia_delegation::delegation_pubkey_from_hex(&rec.signer, "current signer")
            .map_err(|e| anyhow!("{e:?}"))?;
    let signing = chain.signing_after(tip)?;
    let expiry_height = chain.statement_expiry(tip)?;
    let record_txid = delegation_txid_from_hex(&rec.txid).map_err(|e| anyhow!("{e:?}"))?;
    sized_to_fee(fee, |fee_atoms| {
        build_delegation_spend_tx(&DelegationSpendPlan {
            record_txid,
            record_vout: rec.vout,
            record_value: rec.value,
            asset: chain.asset(),
            current_signer: current_signer.clone(),
            controller_secret: *controller_secret,
            rotate_to: rotate_to.clone(),
            reclaim_spk: reclaim_spk.clone(),
            fee_atoms,
            dust_floor: DUST_FLOOR,
            locktime: tip,
            signing,
            genesis_hash: chain.genesis(),
            expiry_height,
        })
        .map_err(|e| anyhow!("{e:?}"))
    })
}

// --- Stakes -------------------------------------------------------------------

/// The height lock the web wallet and the extension bond with: the network's
/// minimum unbonding period, 43,200 blocks.
pub const HEIGHT_CSV: u32 = 43_200;

/// The time lock Ambra bonds with: BIP68's time flag and 2,532 units of 512
/// seconds, ceil(43,200 × 30 / 512), the same minimum period in wall-clock time.
pub const TIME_CSV: u32 = (1 << 22) | 2532;

/// BIP68's flag for a time-based relative lock, and the mask of its value.
const CSV_TIME_FLAG: u32 = 1 << 22;
const CSV_MASK: u32 = 0xffff;

/// Bitcoin blocks an unbonding output waits before it can be claimed, counted
/// from the anchor of the block that created it.
pub const UNBOND_ANCHOR_DEPTH: u32 = 2016;

/// The fee of an unbond (one stake in, the unbonding output and the fee out:
/// 258 vB measured), taken out of the stake, in the Sequence token the stake
/// holds. Capped by the chain at 1% of the stake.
pub const UNBOND_FEE_ATOMS: u64 = 600;

/// The fee of a claim (one unbonding output in, one wallet output: 235 vB
/// measured), taken out of the coins claimed.
pub const CLAIM_FEE_ATOMS: u64 = 500;

/// Whether `csv` is a time-based relative lock.
pub fn is_time_csv(csv: u32) -> bool {
    csv & CSV_TIME_FLAG != 0
}

/// What a time-based relative lock waits, in seconds.
pub fn csv_seconds(csv: u32) -> u64 {
    u64::from(csv & CSV_MASK) * 512
}

/// Where a coin of the staking key stands.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StakePhase {
    /// A bond not yet in a block.
    Pending,
    /// Bonded, its lock not yet passed.
    Bonded,
    /// Bonded, its lock passed: it can be unbonded.
    Unbondable,
    /// Unbonded, waiting out the unbonding depth (or unconfirmed).
    Unbonding,
    /// Unbonded and past the depth: it can be claimed back into the wallet.
    Claimable,
}

impl StakePhase {
    /// The phase's name across the FFI.
    pub fn name(self) -> &'static str {
        match self {
            StakePhase::Pending => "pending",
            StakePhase::Bonded => "bonded",
            StakePhase::Unbondable => "unbondable",
            StakePhase::Unbonding => "unbonding",
            StakePhase::Claimable => "claimable",
        }
    }
}

/// A coin of the staking key that is still the holder's Sequence token: a
/// bonded stake under either lock, or an unbonding output not yet claimed.
#[derive(Debug, Clone)]
pub struct Stake {
    /// The coin: the bond's staking output, or the unbonding output.
    pub txid: Txid,
    pub vout: u32,
    /// Its value in atoms of the Sequence token.
    pub value: u64,
    /// Its script: the staking script, or the unbonding script.
    pub script: Script,
    /// The bond's relative lock; `None` for an unbonding output.
    pub csv: Option<u32>,
    pub phase: StakePhase,
    /// The block the coin is in, `None` while unconfirmed.
    pub height: Option<u32>,
    /// Height lock: the first block a spend of the bond may enter.
    pub matures_at_height: Option<u32>,
    /// Time lock: the median time the chain tip must reach first.
    pub matures_at_time: Option<u64>,
    /// The tip's median time, read for a time lock.
    pub tip_time: Option<u64>,
    /// Unbonding: the anchor the tip must reach before the claim.
    pub claimable_at_anchor: Option<u32>,
    /// Unbonding: the tip's anchor when this was read.
    pub tip_anchor: Option<u32>,
}

/// An unspent output at a scripthash, as the explorer lists it.
struct ExplorerUtxo {
    txid: String,
    vout: u32,
    value: Option<u64>,
    asset: Option<String>,
    height: Option<u32>,
    block_hash: Option<String>,
}

/// Unspent outputs at `script`. Unlike a probe, a lookup that fails is an
/// error: an empty list would read as "nothing staked".
fn utxos_at(esplora_url: &str, script: &Script) -> Result<Vec<ExplorerUtxo>> {
    let list = get_json(esplora_url, &format!("scripthash/{}/utxo", scripthash(script)))?;
    let mut out = Vec::new();
    for u in list.as_array().cloned().unwrap_or_default() {
        let (Some(txid), Some(vout)) = (
            u.get("txid").and_then(|v| v.as_str()),
            u.get("vout").and_then(|v| v.as_u64()),
        ) else {
            continue;
        };
        let confirmed = u
            .pointer("/status/confirmed")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        out.push(ExplorerUtxo {
            txid: txid.to_string(),
            vout: vout as u32,
            value: u.get("value").and_then(|v| v.as_u64()),
            asset: u.get("asset").and_then(|v| v.as_str()).map(str::to_string),
            height: if confirmed {
                u.pointer("/status/block_height")
                    .and_then(|v| v.as_u64())
                    .map(|h| h as u32)
            } else {
                None
            },
            block_hash: u
                .pointer("/status/block_hash")
                .and_then(|v| v.as_str())
                .map(str::to_string),
        });
    }
    Ok(out)
}

fn get_text(esplora_url: &str, path: &str) -> Result<String> {
    let resp = get(esplora_url, path, 30)?;
    if !resp.status().is_success() {
        return Err(anyhow!("esplora /{path} returned {}", resp.status()));
    }
    Ok(resp.text().map_err(|e| anyhow!("{e:?}"))?.trim().to_string())
}

/// The hash of the block at `height` on the explorer's chain.
fn block_hash_at(esplora_url: &str, height: u32) -> Result<String> {
    get_text(esplora_url, &format!("block-height/{height}"))
}

/// A block's median time and its parent, per the explorer.
fn block_times(esplora_url: &str, hash: &str) -> Result<(u64, Option<String>)> {
    let b = get_json(esplora_url, &format!("block/{hash}"))?;
    let mtp = b
        .get("mediantime")
        .and_then(|v| v.as_u64())
        .ok_or_else(|| anyhow!("the explorer gives no median time for block {hash}"))?;
    let prev = b
        .get("previousblockhash")
        .and_then(|v| v.as_str())
        .map(str::to_string);
    Ok((mtp, prev))
}

/// The Bitcoin height a Sequentia block anchors to, from the node's anchor
/// service (`<anchor_url>/<block hash>`, answering `{"anchorheight": n}`).
pub fn anchor_height(anchor_url: &str, block_hash: &str) -> Result<u32> {
    let v = get_json(anchor_url, block_hash)?;
    v.get("anchorheight")
        .or_else(|| v.get("anchor_height"))
        .and_then(|h| h.as_u64())
        .map(|h| h as u32)
        .ok_or_else(|| anyhow!("no anchor height for block {block_hash}"))
}

/// Every coin of `staker` that is still its Sequence token: each bonded stake
/// under any of the chain's locks ([`StakeChain::stake_csvs`]) and each
/// unbonding output not yet claimed, each with where it stands. A stake
/// claimed back is in the wallet again and is not listed.
///
/// Maturity is read from the chain each time, never stored, so a reorg (a
/// Bitcoin one included) moves it back:
/// - height lock: a spend enters a block at least `csv` blocks after the
///   bond's, so the bond is unbondable once `height + csv <= tip + 1`;
/// - time lock (BIP68): once the tip's median time reaches the median time of
///   the block before the bond's, plus the lock;
/// - unbonding: claimable once the tip's anchor reaches the unbond's anchor
///   plus [`StakeChain::unbond_depth`]. The node judges a claim in its mempool
///   against the tip's anchor, so that is the one waited for.
pub fn find_stakes(
    chain: &StakeChain,
    esplora_url: &str,
    anchor_url: &str,
    staker: &[u8],
) -> Result<Vec<Stake>> {
    let tip = tip_height(esplora_url);
    if tip == 0 {
        return Err(anyhow!(
            "could not read the chain's height, which decides when a stake unlocks; try again"
        ));
    }
    let tip_hash = get_text(esplora_url, "blocks/tip/hash")?;
    let asset = chain.asset().to_string();
    let mut tip_time: Option<u64> = None;
    let mut out = Vec::new();
    for &csv in &chain.stake_csvs {
        let script = sequentia_stake_script(staker, csv);
        for u in utxos_at(esplora_url, &script)? {
            if u.asset.as_deref().is_some_and(|a| a != asset) {
                continue;
            }
            let Some(value) = u.value else { continue };
            let txid = delegation_txid_from_hex(&u.txid).map_err(|e| anyhow!("{e:?}"))?;
            let mut stake = Stake {
                txid,
                vout: u.vout,
                value,
                script: script.clone(),
                csv: Some(csv),
                phase: StakePhase::Pending,
                height: u.height,
                matures_at_height: None,
                matures_at_time: None,
                tip_time: None,
                claimable_at_anchor: None,
                tip_anchor: None,
            };
            if let Some(h) = u.height {
                if is_time_csv(csv) {
                    let bond_hash = match u.block_hash {
                        Some(b) => b,
                        None => block_hash_at(esplora_url, h)?,
                    };
                    let (_, before) = block_times(esplora_url, &bond_hash)?;
                    let before = before
                        .ok_or_else(|| anyhow!("the explorer gives no parent for block {bond_hash}"))?;
                    let (before_mtp, _) = block_times(esplora_url, &before)?;
                    let now = match tip_time {
                        Some(t) => t,
                        None => {
                            let t = block_times(esplora_url, &tip_hash)?.0;
                            tip_time = Some(t);
                            t
                        }
                    };
                    let at = before_mtp + csv_seconds(csv);
                    stake.matures_at_time = Some(at);
                    stake.tip_time = Some(now);
                    stake.phase = if now >= at {
                        StakePhase::Unbondable
                    } else {
                        StakePhase::Bonded
                    };
                } else {
                    let at = h + (csv & CSV_MASK);
                    stake.matures_at_height = Some(at);
                    stake.phase = if tip + 1 >= at {
                        StakePhase::Unbondable
                    } else {
                        StakePhase::Bonded
                    };
                }
            }
            out.push(stake);
        }
    }
    let unbond = sequentia_unbond_script(staker);
    let mut tip_anchor: Option<u32> = None;
    for u in utxos_at(esplora_url, &unbond)? {
        if u.asset.as_deref().is_some_and(|a| a != asset) {
            continue;
        }
        let Some(value) = u.value else { continue };
        let mut stake = Stake {
            txid: delegation_txid_from_hex(&u.txid).map_err(|e| anyhow!("{e:?}"))?,
            vout: u.vout,
            value,
            script: unbond.clone(),
            csv: None,
            phase: StakePhase::Unbonding,
            height: u.height,
            matures_at_height: None,
            matures_at_time: None,
            tip_time: None,
            claimable_at_anchor: None,
            tip_anchor: None,
        };
        if let Some(h) = u.height {
            let hash = match u.block_hash {
                Some(b) => b,
                None => block_hash_at(esplora_url, h)?,
            };
            // An anchor that cannot be read leaves the claim waiting: it is
            // never offered on a guess.
            if let Ok(created) = anchor_height(anchor_url, &hash) {
                let now = match tip_anchor {
                    Some(a) => Some(a),
                    None => {
                        tip_anchor = anchor_height(anchor_url, &tip_hash).ok();
                        tip_anchor
                    }
                };
                let at = created + chain.unbond_depth;
                stake.claimable_at_anchor = Some(at);
                stake.tip_anchor = now;
                if now.is_some_and(|n| n >= at) {
                    stake.phase = StakePhase::Claimable;
                }
            }
        }
        out.push(stake);
    }
    Ok(out)
}

/// The Sequence token held at the staking key across `stakes`: every bonded
/// stake and every unbonding output, in atoms.
pub fn staked_total(stakes: &[Stake]) -> u64 {
    stakes.iter().map(|s| s.value).sum()
}

/// Build a staking-key spend for the block after the explorer's tip, and check
/// that the tip has not crossed the height where the signature changes while it
/// was built; build again if it has.
fn signed_for_next_block(
    chain: &StakeChain,
    esplora_url: &str,
    build: impl Fn(u32, StakeRecordSigning) -> Result<(String, Txid)>,
) -> Result<(String, Txid)> {
    for _ in 0..3 {
        let tip = tip_height(esplora_url);
        let signing = chain.signing_after(tip)?;
        let built = build(tip, signing)?;
        if chain.signing_after(tip_height(esplora_url))? == signing {
            return Ok(built);
        }
    }
    Err(anyhow!(
        "the chain is crossing the height where staking signatures change; try again in a minute"
    ))
}

/// Unbonding, step one: the bond `stake` into the unbonding output of the same
/// key, less the fee, signed for the next block. Refused while the stake's lock
/// has not passed. Returns `(raw_hex, txid)`.
pub fn build_unbond(
    chain: &StakeChain,
    esplora_url: &str,
    staker_secret: &SecretKey,
    stake: &Stake,
) -> Result<(String, Txid)> {
    if stake.phase != StakePhase::Unbondable {
        return Err(anyhow!("this stake cannot be unbonded yet"));
    }
    let fee = UNBOND_FEE_ATOMS.min(lwk_wollet::sequentia_stake_records::unbond_fee_cap(stake.value));
    signed_for_next_block(chain, esplora_url, |tip, signing| {
        build_unbond_tx(&UnbondPlan {
            stakes: vec![StakeOutput {
                txid: stake.txid,
                vout: stake.vout,
                value: stake.value,
                script_pubkey: stake.script.clone(),
            }],
            asset: chain.asset(),
            staker_secret: *staker_secret,
            fee_atoms: fee,
            locktime: tip,
            signing,
        })
        .map_err(|e| anyhow!("{e:?}"))
    })
}

/// Unbonding, step two: the unbonding output `unbonding` to `destination`, an
/// unblinded script of the wallet, less the fee, signed for the next block.
/// Refused before the unbonding depth. Returns `(raw_hex, txid)`.
pub fn build_claim(
    chain: &StakeChain,
    esplora_url: &str,
    staker_secret: &SecretKey,
    unbonding: &Stake,
    destination: Script,
) -> Result<(String, Txid)> {
    if unbonding.phase != StakePhase::Claimable {
        return Err(anyhow!("this stake cannot be claimed yet"));
    }
    signed_for_next_block(chain, esplora_url, |tip, signing| {
        build_unbond_claim_tx(&UnbondClaimPlan {
            unbonding: vec![UnbondingOutput {
                txid: unbonding.txid,
                vout: unbonding.vout,
                value: unbonding.value,
            }],
            asset: chain.asset(),
            staker_secret: *staker_secret,
            destination: destination.clone(),
            fee_atoms: CLAIM_FEE_ATOMS,
            dust_floor: DUST_FLOOR,
            locktime: tip,
            signing,
        })
        .map_err(|e| anyhow!("{e:?}"))
    })
}

/// Broadcast a raw transaction through the explorer. Returns its txid.
pub fn broadcast(esplora_url: &str, tx_hex: &str) -> Result<String> {
    lwk_wollet::btc::xchain::blocking::seq_broadcast(esplora_url, tx_hex)
        .map_err(|e| anyhow!("{e:?}"))
}

/// The Electrum-style scripthash this explorer indexes by: the FORWARD sha256 of
/// the scriptPubKey.
///
/// Verified against the deployed esplora rather than assumed. The reversed form
/// is the more common convention and returns an empty list here, which would
/// look exactly like "you are not delegating" -- the worst possible wrong answer
/// for a feature whose whole promise is that you can always leave.
pub fn scripthash(script: &Script) -> String {
    use lwk_wollet::elements::hashes::{sha256, Hash};
    tohex(sha256::Hash::hash(script.as_bytes()).as_byte_array())
}

fn client(timeout_secs: u64) -> Result<reqwest::blocking::Client> {
    reqwest::blocking::Client::builder()
        .timeout(std::time::Duration::from_secs(timeout_secs))
        .build()
        .map_err(|e| anyhow!("{e:?}"))
}

fn get(esplora_url: &str, path: &str, timeout_secs: u64) -> Result<reqwest::blocking::Response> {
    let url = format!("{}/{}", esplora_url.trim_end_matches('/'), path);
    let mut req = client(timeout_secs)?.get(&url);
    if let Some(auth) = crate::auth_header() {
        req = req.header("Authorization", auth);
    }
    req.send().map_err(|e| anyhow!("{e:?}"))
}

fn get_json(esplora_url: &str, path: &str) -> Result<serde_json::Value> {
    let resp = get(esplora_url, path, 30)?;
    if !resp.status().is_success() {
        return Err(anyhow!("esplora /{path} returned {}", resp.status()));
    }
    resp.json().map_err(|e| anyhow!("{e:?}"))
}

/// An unspent output as the explorer lists it: (txid, vout, value, height).
type Utxo = (String, u32, u64, Option<u32>);

/// Unspent outputs at a scripthash.
fn scripthash_utxos(esplora_url: &str, scripthash: &str) -> Result<Vec<Utxo>> {
    let resp = get(esplora_url, &format!("scripthash/{scripthash}/utxo"), 30)?;
    if !resp.status().is_success() {
        return Ok(Vec::new()); // an unavailable probe is not a failed lookup
    }
    let list: serde_json::Value = resp.json().map_err(|e| anyhow!("{e:?}"))?;
    let mut out = Vec::new();
    for u in list.as_array().cloned().unwrap_or_default() {
        let txid = match u.get("txid").and_then(|v| v.as_str()) {
            Some(t) => t.to_string(),
            None => continue,
        };
        let vout = match u.get("vout").and_then(|v| v.as_u64()) {
            Some(v) => v as u32,
            None => continue,
        };
        let value = u.get("value").and_then(|v| v.as_u64()).unwrap_or(0);
        let confirmed = u
            .pointer("/status/confirmed")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let height = if confirmed {
            u.pointer("/status/block_height")
                .and_then(|v| v.as_u64())
                .map(|h| h as u32)
        } else {
            None
        };
        out.push((txid, vout, value, height));
    }
    Ok(out)
}

/// Whether an outpoint has been spent, per the explorer.
fn outpoint_is_spent(esplora_url: &str, txid: &str, vout: u32) -> Result<bool> {
    let v = get_json(esplora_url, &format!("tx/{txid}/outspend/{vout}"))?;
    Ok(v.get("spent").and_then(|s| s.as_bool()).unwrap_or(false))
}

/// The explorer's chain tip, or 0 when it cannot be read. 0 is a valid
/// nLockTime, but it says nothing about which side of the record fork height
/// the next block is on, so [`StakeChain::signing_after`] refuses it.
pub fn tip_height(esplora_url: &str) -> u32 {
    match get(esplora_url, "blocks/tip/height", 15)
        .ok()
        .and_then(|r| r.text().ok())
    {
        Some(t) => t.trim().parse().unwrap_or(0),
        None => 0,
    }
}

fn tohex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use lwk_wollet::elements::hashes::Hash as _;

    #[test]
    fn testnet_signing_is_the_kits_for_network() {
        let chain = StakeChain::testnet();
        assert_eq!(chain.records_v2_height, 163_000);
        for tip in [1, 162_998, 162_999, 163_000, 200_000] {
            assert_eq!(
                chain.signing_after(tip).unwrap(),
                StakeRecordSigning::for_network(&crate::sequentia_testnet(), tip),
                "tip {tip}"
            );
        }
        assert_eq!(
            chain.signing_after(162_998).unwrap(),
            StakeRecordSigning::Legacy
        );
        assert_eq!(
            chain.signing_after(162_999).unwrap(),
            StakeRecordSigning::SegwitV0
        );
    }

    #[test]
    fn an_unread_tip_is_refused() {
        let e = StakeChain::testnet()
            .signing_after(0)
            .unwrap_err()
            .to_string();
        assert!(e.contains("could not read the chain's height"), "{e}");
    }

    /// The rates a node may hold for the Sequence token, from far below the
    /// testnet's to far above it, the testnet's own among them (17,469,477 in
    /// its fee feed when this was written).
    const SEQUENCE_RATES: [u64; 7] = [
        10_000,
        1_000_000,
        8_000_000,
        17_469_477,
        100_000_000,
        1_000_000_000,
        100_000_000_000,
    ];

    /// The node's default relay floor (`DEFAULT_MIN_RELAY_TX_FEE`), reference
    /// atoms per 1000 vbytes.
    const RELAY_FLOOR_KVB: u64 = 100;

    /// Whether `fee_atoms` of the Sequence token, at the node's rate for it,
    /// clear the relay floor for a transaction of `vsize` vbytes, the way the
    /// node values them: the atoms' worth rounded down
    /// (`ExchangeRateMap::ConvertAmountToValue`) against the floor's fee for
    /// that size rounded up (`CFeeRate::GetFee`), at least one.
    fn clears_floor(fee_atoms: u64, sequence_rate: u64, vsize: u64) -> bool {
        let worth = fee_atoms as u128 * sequence_rate as u128 / 100_000_000;
        let floor = (RELAY_FLOOR_KVB as u128 * vsize as u128).div_ceil(1000).max(1);
        worth >= floor
    }

    fn fee_of(raw: &str) -> u64 {
        let tx: Transaction = lwk_wollet::elements::encode::deserialize(
            &Vec::<u8>::from_hex(raw).unwrap(),
        )
        .unwrap();
        tx.output
            .iter()
            .find(|o| o.is_fee())
            .and_then(|o| o.value.explicit())
            .expect("an explicit fee output")
    }

    /// The statement in `raw`'s output 1 names output 0, expires at `expiry`,
    /// and verifies under the controller's key over this chain, output 0's
    /// script and the first input.
    fn assert_statement(raw: &str, chain: &StakeChain, controller: &[u8], expiry: u32) {
        use lwk_wollet::elements::secp256k1_zkp::{schnorr, Message, XOnlyPublicKey};
        let tx: Transaction = lwk_wollet::elements::encode::deserialize(
            &Vec::<u8>::from_hex(raw).unwrap(),
        )
        .unwrap();
        let (vout, exp, sig) = lwk_wollet::parse_record_statement(&tx.output[1].script_pubkey)
            .expect("output 1 is the record's statement");
        assert_eq!((vout, exp), (0, expiry));
        let hash = lwk_wollet::record_statement_hash(
            chain.genesis(),
            &tx.output[0].script_pubkey,
            tx.input[0].previous_output,
            exp,
        );
        let key = XOnlyPublicKey::from_slice(&controller[1..]).unwrap();
        Secp256k1::verification_only()
            .verify_schnorr(
                &schnorr::Signature::from_slice(&sig).unwrap(),
                &Message::from_digest(hash),
                &key,
            )
            .expect("the statement verifies under the staking key");
    }

    fn record(value: u64, signer: &[u8]) -> DelegationRecord {
        DelegationRecord {
            txid: "11".repeat(32),
            vout: 0,
            value,
            signer: tohex(signer),
            confirmed: true,
        }
    }

    /// A join and a move pay at least the relay floor at every rate the node may
    /// hold for the Sequence token, and at the wallet's own rate pay that rate
    /// for their measured size. With the fixed 500 atoms Ambra paid before, the
    /// floor fails once the token's rate falls below about 8.3 million, which is
    /// what this test is there to catch.
    #[test]
    fn joins_and_moves_pay_at_least_the_floor() {
        let chain = StakeChain::testnet();
        let sk = SecretKey::from_slice(&[7u8; 32]).unwrap();
        let me = public_bytes(&sk);
        let pool = public_bytes(&SecretKey::from_slice(&[8u8; 32]).unwrap());
        let other = public_bytes(&SecretKey::from_slice(&[9u8; 32]).unwrap());
        let coin = KeyCoin {
            txid: Txid::from_slice(&[3u8; 32]).unwrap(),
            vout: 1,
            value: DELEGATION_AUTHORIZATION_ATOMS,
        };
        let tip = 200_000;
        let mut old_fee_fails = false;
        for rate in SEQUENCE_RATES {
            for reference in [RELAY_FLOOR_KVB, WALLET_REFERENCE_RATE_KVB] {
                let fee = StakeFee::new(reference, rate).unwrap();
                let join = build_delegation_create(&chain, &coin, &sk, &pool, Script::new(), tip, &fee);
                let mv = build_delegation_spend(
                    &chain,
                    &record(DELEGATION_RECORD_ATOMS, &pool),
                    &sk,
                    Some(other.clone()),
                    Script::new(),
                    tip,
                    &fee,
                );
                for (what, built) in [("join", join), ("move", mv)] {
                    let (raw, _) = match built {
                        Ok(b) => b,
                        // At a rate that makes the fee all of the record, a
                        // refusal is right; anything built must clear the floor.
                        Err(e) => {
                            assert!(
                                fee.atoms(300) + DUST_FLOOR > DELEGATION_RECORD_ATOMS,
                                "{what} at rate {rate}, {reference}/kvB: {e}"
                            );
                            continue;
                        }
                    };
                    let vsize = vsize_of(&raw).unwrap();
                    let paid = fee_of(&raw);
                    assert!(
                        clears_floor(paid, rate, vsize),
                        "{what}: {paid} atoms for {vsize} vB at rate {rate} is below the floor"
                    );
                    assert!(paid >= fee.atoms(vsize), "{what}: {paid} below its own rate");
                    // The fee is sized on the first build plus a vbyte, and the
                    // final signature can be a byte shorter than that build's.
                    assert!(
                        paid <= fee.atoms(vsize + 2),
                        "{what}: {paid} pays for more than two vbytes beyond its size"
                    );
                    assert_statement(&raw, &chain, &me, tip + RECORD_STATEMENT_EXPIRY_BLOCKS);
                    if !clears_floor(500, rate, vsize) {
                        old_fee_fails = true;
                    }
                }
            }
        }
        assert!(old_fee_fails, "the old fixed fee fails at a low rate");
    }

    #[test]
    fn the_join_coin_pays_the_fee_and_the_record_takes_the_rest() {
        let chain = StakeChain::testnet();
        let sk = SecretKey::from_slice(&[7u8; 32]).unwrap();
        let pool = public_bytes(&SecretKey::from_slice(&[8u8; 32]).unwrap());
        let coin = KeyCoin {
            txid: Txid::from_slice(&[3u8; 32]).unwrap(),
            vout: 1,
            value: DELEGATION_AUTHORIZATION_ATOMS,
        };
        for rate in [17_469_477, 100_000_000, 100_000_000_000] {
            let fee = StakeFee::at_node_rate(rate).unwrap();
            let (raw, _) =
                build_delegation_create(&chain, &coin, &sk, &pool, Script::new(), 9, &fee).unwrap();
            let tx: Transaction = lwk_wollet::elements::encode::deserialize(
                &Vec::<u8>::from_hex(&raw).unwrap(),
            )
            .unwrap();
            assert_eq!(tx.output.len(), 3, "record, statement, fee: no change");
            let record = tx.output[0].value.explicit().unwrap();
            assert_eq!(record + fee_of(&raw), DELEGATION_AUTHORIZATION_ATOMS, "rate {rate}");
        }
    }

    #[test]
    fn a_statement_needs_a_read_tip_and_names_the_block_horizon() {
        let mut chain = StakeChain::testnet();
        assert_eq!(chain.statement_expiry(1_000).unwrap(), 1_144);
        let e = chain.statement_expiry(0).unwrap_err().to_string();
        assert!(e.contains("could not read the chain's height"), "{e}");
        chain.statement_blocks = 2;
        assert_eq!(chain.statement_expiry(1_000).unwrap(), 1_002);
        assert_eq!(
            chain.statement_expiry(u32::MAX).unwrap(),
            RECORD_STATEMENT_MAX_EXPIRY
        );
        assert_eq!(
            chain.genesis().to_string(),
            "ddd11d54c87a2bd94400fd31ce05d8e1110bb4b78e7103f738342086fc4ea92e",
            "the testnet's genesis, as the node's chainparams asserts it"
        );
    }

    #[test]
    fn a_node_that_takes_no_sequence_token_for_fees_is_refused() {
        let e = StakeFee::at_node_rate(0).unwrap_err().to_string();
        assert!(e.contains("takes no tSEQ for fees"), "{e}");
    }

    #[test]
    fn a_record_for_the_staking_key_itself_is_refused() {
        let sk = SecretKey::from_slice(&[7u8; 32]).unwrap();
        let me = public_bytes(&sk);
        let coin = KeyCoin {
            txid: Txid::all_zeros(),
            vout: 0,
            value: DELEGATION_AUTHORIZATION_ATOMS,
        };
        let fee = StakeFee::at_node_rate(100_000_000).unwrap();
        let e = build_delegation_create(&StakeChain::testnet(), &coin, &sk, &me, Script::new(), 5, &fee)
            .unwrap_err()
            .to_string();
        assert!(e.contains("own staking key"), "{e}");
    }

    #[test]
    fn a_coin_too_small_for_a_record_is_refused() {
        let sk = SecretKey::from_slice(&[7u8; 32]).unwrap();
        let pool = public_bytes(&SecretKey::from_slice(&[8u8; 32]).unwrap());
        let coin = KeyCoin {
            txid: Txid::all_zeros(),
            vout: 0,
            value: 1_200,
        };
        // 2,000 reference atoms per 1000 vbytes at 1:1: about 740 atoms for a
        // join, leaving less than the dust floor for the record.
        let fee = StakeFee::at_node_rate(100_000_000).unwrap();
        let e =
            build_delegation_create(&StakeChain::testnet(), &coin, &sk, &pool, Script::new(), 5, &fee)
                .unwrap_err()
                .to_string();
        assert!(e.contains("a record needs 1000 beyond its fee"), "{e}");
    }
}
