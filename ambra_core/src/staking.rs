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
//! height, after which no block may include it (and, once the rule is active,
//! every node drops it). Coins at the staking key's `P2WPKH` are the wallet's like
//! any other: the kit's wallet is built with the staking key, counts them in the
//! balance and spends them in ordinary sends. A join ([`plan_join`]) uses the
//! smallest spendable one that makes a membership, whatever left it there; when
//! none does, it first pays the staking key the record and its creation's fee
//! ([`add_delegation_authorization`]).
//!
//! A join is decided once, for its review ([`JoinShape`]), and run exactly as
//! that at its Confirm, or refused ([`STEP_CHANGED`]) and reviewed again. Its
//! payment and its record are both built and signed before either is sent, and
//! sent one after the other in that one action ([`join_with_signed`],
//! [`join_from_coin`]). Nothing is kept to be signed or sent later: a record the
//! network never mines is dropped at its expiry, and the coin it spent is in the
//! balance again.
//!
//! # What a membership holds
//!
//! Each move takes its fee out of the record, and a record that cannot pay for
//! its next step is stuck. So, as the node wallet does, a record never holds
//! less than the dust floor and the fee of one move at the rate in force
//! ([`PoolCosts::least_record`]); a join makes it with ten moves more, or 0.001
//! tSEQ if that is more ([`PoolCosts::join_record`]); and a join or move that
//! would leave less is refused before the staking key signs. Every one of these
//! thresholds is priced from the sizes the web wallet uses too ([`CREATE_VB`],
//! [`MOVE_VB`], [`LEAVE_VB`]), so a phrase's membership is judged alike in both.
//!
//! A leave pays the wallet's rate when the record holds enough, and otherwise
//! all it holds above the dust floor that comes back, down to the network's
//! minimum ([`NETWORK_FLOOR_KVB`]). Only a record that cannot pay even that is
//! refused: the record's value is fixed and the network's fees are not, so no
//! rule can promise a leave at every rate.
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

/// The least a new record is made with: 0.001 tSEQ, unless the rate in force
/// asks for more ([`PoolCosts::join_record`]). All of it comes back when the
/// delegation is left.
pub const DELEGATION_RECORD_ATOMS: u64 = 100_000; // 0.001 tSEQ

/// Elements' default relay dust floor: refuse here rather than let the broadcast
/// fail with something the user cannot act on.
pub const DUST_FLOOR: u64 = 1_000;

/// How many moves a new record can pay for beyond the one it always keeps in
/// hand, as the node wallet sizes its own records (`DefaultDelegationRecordAmount`:
/// dust plus eleven spend fees at the rate in force).
pub const RECORD_MOVES: u64 = 10;

/// What marks a refusal the wallet explains in plain words: the app shows the
/// text after it as written, in either mode, and never as a connection fault.
pub const REFUSAL_MARK: &str = "[refusal] ";

/// A refusal in plain words ([`REFUSAL_MARK`]).
pub fn refusal(text: &str) -> anyhow::Error {
    anyhow!("{REFUSAL_MARK}{text}")
}

/// A move that would leave a membership unable to pay for one more move. It
/// promises nothing about leaving: a leave can be refused too, below the
/// network's minimum.
pub const MOVE_UNAFFORDABLE: &str = "Moving now would leave too little with this pool to pay for a move after it. \
Leave this pool, then join the other one.";

/// A leave the membership cannot pay for even at the network's minimum.
pub const LEAVE_UNAFFORDABLE: &str = "At today's network fees, leaving this pool costs more than the membership holds. \
Your stake is not affected and can still be taken back; the membership can be left once fees are lower.";

/// The rate the wallet pays every Sequentia transaction at, in reference atoms
/// per 1000 vbytes, as [`crate::api`] applies it to a payment it builds.
pub const WALLET_REFERENCE_RATE_KVB: u64 = 2_000;

/// The network's minimum, in reference atoms per 1000 vbytes: the node's default
/// relay floor (`DEFAULT_MIN_RELAY_TX_FEE`). A leave pays down to it when the
/// membership cannot pay the wallet's rate.
pub const NETWORK_FLOOR_KVB: u64 = 100;

/// The sizes every threshold is priced from, in vbytes: a record's creation
/// from a key coin (369 or 370 as its signature's length falls, about half each,
/// so 370), a move (the new record and its statement, whose expiry takes three
/// bytes at the testnet's heights) and a leave, as measured at the testnet's
/// heights. The web wallet carries the same three (its `VBYTES`), so a
/// phrase's membership is judged alike in both wallets. The fee a transaction
/// pays is still set from its own size once built ([`settle_fee`]).
pub const CREATE_VB: u64 = 370;
pub const MOVE_VB: u64 = 413;
pub const LEAVE_VB: u64 = 235;

/// The size the node counts a `P2WPKH` coin by when it judges it dust: the
/// explicit output (33 + 9 + 1 + 23 bytes) and the input that later spends it
/// (32 + 4 + 1 + 26 + 4), as `GetDustThreshold` counts a witness program.
pub const P2WPKH_DUST_VB: u64 = 133;

/// What a leave sends back to the wallet at the least: the dust floor, or the
/// node's dust threshold for that coin at the Sequence token's rate if that is
/// more (`DUST_RELAY_TX_FEE`, 100 reference atoms per 1000 bytes, the same as
/// the network's minimum, converted at the rate, rounded up). The threshold
/// passes 1,000 atoms only when the token's rate falls below about 1.4 million.
pub fn least_back(sequence_rate: u64) -> u64 {
    let dust = StakeFee {
        reference_kvb: NETWORK_FLOOR_KVB,
        sequence_rate,
    }
    .atoms(P2WPKH_DUST_VB);
    DUST_FLOOR.max(dust)
}

/// Added to a measured size before its fee is set: a rebuilt transaction's
/// signature can be a byte longer than the one measured.
pub const SIZE_MARGIN: u64 = 1;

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
            return Err(refusal(
                "The network is not taking tSEQ for fees right now, and joining, moving or leaving a pool, \
                 taking a stake back or returning it to your wallet pays its fee in tSEQ. Try again later.",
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

/// Build a transaction whose fee covers its own size at `fee`, starting as the
/// web wallet does (`feeAtMeasuredSize`): first at `first` atoms (the shared
/// size's fee, [`StakeFee::atoms`] of [`CREATE_VB`] and the like). What is built
/// is accepted when its fee covers its own measured size; otherwise it is built
/// again at the measured size and [`SIZE_MARGIN`] (the new signature can be a
/// byte longer), at most three builds in all.
fn settle_fee(
    fee: &StakeFee,
    first: u64,
    build: impl FnMut(u64) -> Result<(String, Txid)>,
) -> Result<(String, Txid)> {
    settle_fee_with(fee, first, vsize_of, build)
}

fn settle_fee_with(
    fee: &StakeFee,
    first: u64,
    measure: fn(&str) -> Result<u64>,
    mut build: impl FnMut(u64) -> Result<(String, Txid)>,
) -> Result<(String, Txid)> {
    let mut fee_atoms = first;
    for _ in 0..3 {
        let (raw, id) = build(fee_atoms)?;
        let vsize = measure(&raw)?;
        if fee_atoms >= fee.atoms(vsize) {
            return Ok((raw, id));
        }
        fee_atoms = fee.atoms(vsize + SIZE_MARGIN);
    }
    Err(anyhow!("could not settle this transaction's fee against its size"))
}

/// [`settle_fee`] starting from the fee of measuring the shape at no fee: for a
/// transaction no shared size is kept for (an unbond, a claim).
fn sized_to_fee(
    fee: &StakeFee,
    mut build: impl FnMut(u64) -> Result<(String, Txid)>,
) -> Result<(String, Txid)> {
    let (raw, _) = build(0)?;
    let first = fee.atoms(vsize_of(&raw)? + SIZE_MARGIN);
    settle_fee(fee, first, build)
}

/// The fee a raw transaction pays, in atoms of its explicit fee output.
pub fn fee_paid(raw_hex: &str) -> Result<u64> {
    let tx: Transaction = lwk_wollet::elements::encode::deserialize(
        &Vec::<u8>::from_hex(raw_hex).map_err(|e| anyhow!("{e:?}"))?,
    )
    .map_err(|e| anyhow!("{e:?}"))?;
    tx.output
        .iter()
        .find(|o| o.is_fee())
        .and_then(|o| o.value.explicit())
        .ok_or_else(|| anyhow!("no explicit fee output"))
}

/// What a membership's transactions cost at a rate, in atoms of the Sequence
/// token, priced from the shared sizes: the record's creation from a key coin
/// ([`CREATE_VB`]), a move ([`MOVE_VB`]) and a leave ([`LEAVE_VB`]), all at the
/// rate in force, and a leave at the network's minimum.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PoolCosts {
    pub create: u64,
    pub move_: u64,
    pub leave: u64,
    /// A leave at the network's minimum ([`NETWORK_FLOOR_KVB`]): the least a
    /// leave may pay.
    pub floor_leave: u64,
}

impl PoolCosts {
    /// The costs at `fee`, from the shared sizes.
    pub fn at(fee: &StakeFee) -> PoolCosts {
        let floor = StakeFee {
            reference_kvb: NETWORK_FLOOR_KVB,
            sequence_rate: fee.sequence_rate,
        };
        PoolCosts {
            create: fee.atoms(CREATE_VB),
            move_: fee.atoms(MOVE_VB),
            leave: fee.atoms(LEAVE_VB),
            floor_leave: floor.atoms(LEAVE_VB),
        }
    }

    /// The least a record may hold after a join or a move: the dust floor and
    /// the fee of one move, so that it can always pay for its next step at the
    /// rate it was made at (the node wallet's `MinDelegationRecordAmount`).
    pub fn least_record(&self) -> u64 {
        DUST_FLOOR + self.move_
    }

    /// What a new record is made with: the least it may hold and
    /// [`RECORD_MOVES`] moves more, or [`DELEGATION_RECORD_ATOMS`] if that is more.
    pub fn join_record(&self) -> u64 {
        (self.least_record() + RECORD_MOVES * self.move_).max(DELEGATION_RECORD_ATOMS)
    }

    /// The fee a join's own payment leaves for the record's creation: the
    /// shared size, which covers either length of its signature, so that the
    /// record it makes holds exactly [`PoolCosts::join_record`].
    pub fn join_create_fee(&self, _fee: &StakeFee) -> u64 {
        self.create
    }

    /// What a join pays the staking key: the record and the fee of creating it.
    pub fn join_payment(&self, fee: &StakeFee) -> u64 {
        self.join_record() + self.join_create_fee(fee)
    }

    /// The least a coin at the staking key must hold for a join to use it: a full join's amount
    /// and the fee of creating it ([`PoolCosts::join_payment`]), so a membership made from a coin
    /// already there holds what one made with a payment holds.
    pub fn least_join_coin(&self) -> u64 {
        self.join_record() + self.create
    }

    /// The most a coin at the staking key may hold for a join to use it: twice
    /// [`PoolCosts::least_join_coin`]. A record holds its whole coin, so a larger one, such as a
    /// pool's payout, is never locked into a membership.
    pub fn most_join_coin(&self) -> u64 {
        2 * self.least_join_coin()
    }
}

/// [`PoolCosts`] at `fee`.
pub fn pool_costs(fee: &StakeFee) -> PoolCosts {
    PoolCosts::at(fee)
}

/// The sizes of a membership's three transactions as built for the block after
/// `tip` with keys and coins of no one's, in vbytes: (create, move, leave). The
/// shared sizes must cover them (a unit test holds them to it).
pub fn measured_sizes(chain: &StakeChain, tip: u32) -> Result<(u64, u64, u64)> {
    let key = |b: u8| SecretKey::from_slice(&[b; 32]).expect("a valid key");
    let (controller, pool_a, pool_b) = (key(1), public_bytes(&key(2)), public_bytes(&key(3)));
    let big = 1_000_000_000u64;
    let f = 10_000u64;
    let txid = delegation_txid_from_hex(&"07".repeat(32)).map_err(|e| anyhow!("{e:?}"))?;
    let expiry_height = chain.statement_expiry(tip)?;
    let signing = chain.signing_after(tip)?;
    let (create_raw, _) = build_delegation_create_tx(&DelegationCreatePlan {
        coin_txid: txid,
        coin_vout: 0,
        coin_value: big,
        asset: chain.asset(),
        controller_secret: controller,
        signer: pool_a.clone(),
        record_value: big - f,
        change_spk: Script::new(),
        fee_atoms: f,
        dust_floor: DUST_FLOOR,
        locktime: tip,
        genesis_hash: chain.genesis(),
        expiry_height,
    })
    .map_err(|e| anyhow!("{e:?}"))?;
    let spend = |rotate_to: Option<Vec<u8>>| {
        build_delegation_spend_tx(&DelegationSpendPlan {
            record_txid: txid,
            record_vout: 0,
            record_value: big,
            asset: chain.asset(),
            current_signer: pool_a.clone(),
            controller_secret: controller,
            rotate_to,
            reclaim_spk: p2wpkh_script_pubkey(&pool_b),
            fee_atoms: f,
            dust_floor: DUST_FLOOR,
            locktime: tip,
            signing,
            genesis_hash: chain.genesis(),
            expiry_height,
        })
        .map_err(|e| anyhow!("{e:?}"))
    };
    let (move_raw, _) = spend(Some(pool_b.clone()))?;
    let (leave_raw, _) = spend(None)?;
    Ok((vsize_of(&create_raw)?, vsize_of(&move_raw)?, vsize_of(&leave_raw)?))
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
    /// The first block from which a record needs its key's statement and one whose statement
    /// expired is refused (the node's `pos_stake_auth_height`); 0: not on this chain.
    pub statements_from: u32,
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
            // The testnet's `pos_stake_auth_height` (chainparams.cpp): off until a release sets it.
            statements_from: crate::test_statements_from().unwrap_or(0),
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
            return Err(refusal(
                "Could not read the chain's current height, which this step is signed for. Try again in a moment.",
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
            return Err(refusal(
                "Could not read the chain's current height, which decides how this step is signed. Try again in a moment.",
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
        return Err(refusal("That is this wallet's own key, not a pool's."));
    }
    Ok(())
}

/// The first step of a join: the wallet pays the staking key's `P2WPKH`
/// `atoms`, the record's value and the fee of the transaction that will create
/// it ([`PoolCosts::join_payment`] at the rate in force).
pub fn add_delegation_authorization(builder: TxBuilder, controller: &[u8], atoms: u64) -> TxBuilder {
    builder.add_record_authorization(controller, atoms)
}

/// A coin of the staking key: an explicit Sequence token output at its `P2WPKH`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KeyCoin {
    pub txid: Txid,
    pub vout: u32,
    pub value: u64,
}

/// Whether `tx` is a step with a pool of `controller`'s: it creates a record or carries a record's
/// statement, or pays the staking address (a join's payment, whose coin a record may be spending).
/// No other part of the wallet may replace one.
pub fn is_pool_step(tx: &Transaction, controller: &[u8]) -> bool {
    let key = p2wpkh_script_pubkey(controller);
    tx.output.iter().any(|o| {
        o.script_pubkey == key
            || parse_delegation_script(&o.script_pubkey).is_some()
            || lwk_wollet::parse_record_statement(&o.script_pubkey).is_some()
    })
}

/// What a join says when the wallet holds enough tSEQ for it, but not yet in coins a block holds.
pub const COINS_ARRIVING: &str = "Some of the tSEQ this join needs is not in a block yet: try again once it is, in \
about a minute.";

/// What a join says when the wallet's tSEQ for it is held at a confidential address: a join pays
/// from transparent coins only.
pub const COINS_CONFIDENTIAL: &str = "Some of the tSEQ this join needs is in confidential coins, which a join cannot \
spend. Send all of your tSEQ to yourself, then try again once that payment is in a block.";

/// What a join says when the wallet does not hold enough tSEQ for it and its fee: at least
/// `atoms` short.
pub fn not_enough_for_join(atoms: u64) -> String {
    let whole = atoms / 100_000_000;
    let frac = format!("{:08}", atoms % 100_000_000);
    let frac = frac.trim_end_matches('0');
    let amount = if frac.is_empty() { whole.to_string() } else { format!("{whole}.{frac}") };
    format!("Not enough tSEQ for this join and its fee: at least {amount} tSEQ short.")
}

/// The fewest vbytes a join's payment can have (one input, the payment and its fee): its fee at
/// that size is a floor for what the payment costs beyond what it pays.
pub const LEAST_PAYMENT_VB: u64 = 100;

/// What the wallet holds of the stake's asset, as a join's payment sees it.
#[derive(Debug, Clone, Default)]
pub struct PaymentFunds {
    /// The coins the payment may spend ([`payment_coins`]), largest first.
    pub candidates: Vec<(lwk_wollet::elements::OutPoint, u64)>,
    /// Confirmed confidential coins of the asset: the wallet's, not a payment's.
    pub confidential: u64,
    /// Every spendable coin of the asset, confirmed or not.
    pub balance: u64,
}

impl PaymentFunds {
    /// Why a payment of `need` cannot be made from [`PaymentFunds::candidates`], in words, when
    /// the wallet holds it otherwise: confidential ([`COINS_CONFIDENTIAL`]), or not yet in a block
    /// ([`COINS_ARRIVING`]). `None`: the candidates may cover it, or the wallet does not hold it.
    pub fn short_because(&self, need: u64) -> Option<&'static str> {
        let explicit: u64 = self.candidates.iter().map(|(_, v)| *v).sum();
        if explicit >= need {
            None
        } else if explicit + self.confidential >= need {
            Some(COINS_CONFIDENTIAL)
        } else if self.balance >= need {
            Some(COINS_ARRIVING)
        } else {
            None
        }
    }
}

/// The coins a join's payment may spend, of `coins` (outpoint, asset, explicit, height, value):
/// confirmed, explicit coins of `asset` (the stake's), largest first: no other asset (the kit
/// spends every coin it is handed), no confidential coin, no unconfirmed coin.
pub fn payment_coins(
    coins: &[(lwk_wollet::elements::OutPoint, AssetId, bool, Option<u32>, u64)],
    asset: AssetId,
) -> Vec<(lwk_wollet::elements::OutPoint, u64)> {
    let mut out: Vec<_> = coins
        .iter()
        .filter(|(_, a, explicit, height, _)| *a == asset && *explicit && height.is_some())
        .map(|(o, _, _, _, v)| (*o, *v))
        .collect();
    out.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.txid.cmp(&b.0.txid)).then_with(|| a.0.vout.cmp(&b.0.vout)));
    out
}

/// Build a join's payment from the fewest of `candidates` ([`payment_coins`], largest first) that
/// cover it and its fee: `build` is tried with the first one, then the first two, and so on, and
/// the first that builds is the payment. No margin is added beforehand. None builds: `short` in
/// words when given (the wallet holds enough, in coins a payment may not spend:
/// [`PaymentFunds::short_because`]), else [`not_enough_for_join`] by at least what the coins lack
/// of `need` and `least_fee` (the payment's fee at [`LEAST_PAYMENT_VB`]).
pub fn pay_from_fewest<T>(
    candidates: &[(lwk_wollet::elements::OutPoint, u64)],
    short: Option<&'static str>,
    need: u64,
    least_fee: u64,
    build: impl FnMut(Vec<lwk_wollet::elements::OutPoint>) -> Result<T>,
) -> Result<T> {
    pay_with(&[], candidates, short, need, least_fee, build)
}

/// [`pay_from_fewest`], every coin of `forced` (a live family's) always spent, then the fewest of
/// `candidates` that cover the rest.
pub fn pay_with<T>(
    forced: &[(lwk_wollet::elements::OutPoint, u64)],
    candidates: &[(lwk_wollet::elements::OutPoint, u64)],
    short: Option<&'static str>,
    need: u64,
    least_fee: u64,
    mut build: impl FnMut(Vec<lwk_wollet::elements::OutPoint>) -> Result<T>,
) -> Result<T> {
    let mut last = None;
    let candidates: Vec<_> = candidates.iter().filter(|c| !forced.iter().any(|f| f.0 == c.0)).cloned().collect();
    let start = if forced.is_empty() { 1 } else { 0 };
    for k in start..=candidates.len() {
        let mut picked: Vec<_> = forced.iter().map(|(o, _)| *o).collect();
        picked.extend(candidates[..k].iter().map(|(o, _)| *o));
        match build(picked) {
            Ok(t) => return Ok(t),
            Err(e) => last = Some(e),
        }
    }
    if let Some(words) = short {
        return Err(refusal(words));
    }
    let held: u64 = candidates.iter().chain(forced.iter()).map(|(_, v)| *v).sum();
    let lacking = (need + least_fee).saturating_sub(held);
    if lacking > 0 {
        return Err(refusal(&not_enough_for_join(lacking)));
    }
    Err(last.unwrap_or_else(|| refusal(&not_enough_for_join(least_fee))))
}

/// What `wollet` holds of `asset` for a join's payment ([`PaymentFunds`]).
pub fn payment_utxos(wollet: &Wollet, asset: AssetId) -> Result<PaymentFunds> {
    let coins: Vec<_> = wollet
        .spendable_utxos()
        .map_err(|e| anyhow!("{e:?}"))?
        .into_iter()
        .map(|u| {
            let explicit = u.unblinded.asset_bf == lwk_wollet::elements::confidential::AssetBlindingFactor::zero()
                && u.unblinded.value_bf == lwk_wollet::elements::confidential::ValueBlindingFactor::zero();
            (u.outpoint, u.unblinded.asset, explicit, u.height, u.unblinded.value)
        })
        .collect();
    let balance = coins.iter().filter(|c| c.1 == asset).map(|c| c.4).sum();
    let confidential = coins.iter().filter(|c| c.1 == asset && !c.2 && c.3.is_some()).map(|c| c.4).sum();
    Ok(PaymentFunds { candidates: payment_coins(&coins, asset), confidential, balance })
}

/// The transactions no other part of the wallet may replace or speed up, of those it holds
/// (`txs`: id, height, transaction): every step with a pool ([`is_pool_step`]), every
/// transaction spending a record (a move or a leave), and every unconfirmed transaction any of
/// them spends, back to the chain.
pub fn pool_step_txids(txs: &[(Txid, Option<u32>, Transaction)], controller: &[u8]) -> std::collections::HashSet<Txid> {
    let by_id: std::collections::HashMap<Txid, &(Txid, Option<u32>, Transaction)> = txs.iter().map(|t| (t.0, t)).collect();
    let spends_record = |tx: &Transaction| {
        tx.input.iter().any(|i| {
            by_id.get(&i.previous_output.txid).is_some_and(|(_, _, prev)| {
                prev.output
                    .get(i.previous_output.vout as usize)
                    .is_some_and(|o| parse_delegation_script(&o.script_pubkey).is_some())
            })
        })
    };
    let mut out = std::collections::HashSet::new();
    let mut todo: Vec<Txid> = txs
        .iter()
        .filter(|(_, _, tx)| is_pool_step(tx, controller) || spends_record(tx))
        .map(|t| t.0)
        .collect();
    while let Some(id) = todo.pop() {
        if !out.insert(id) {
            continue;
        }
        if let Some((_, _, tx)) = by_id.get(&id) {
            for i in &tx.input {
                if let Some((pid, None, _)) = by_id.get(&i.previous_output.txid) {
                    todo.push(*pid);
                }
            }
        }
    }
    out
}

/// [`pool_step_txids`] of the transactions `wollet` holds.
pub fn pool_steps_in(wollet: &Wollet, controller: &[u8]) -> Result<std::collections::HashSet<Txid>> {
    let held: Vec<_> =
        wollet.transactions().map_err(|e| anyhow!("{e:?}"))?.into_iter().map(|t| (t.txid, t.height, t.tx)).collect();
    Ok(pool_step_txids(&held, controller))
}

/// A step of this wallet's staking key that the reading finds in the mempool, that no note may name
/// (a second device, a reinstall): treated as a noted step (R7). `kind`: "join" (a record from a coin
/// at the staking address), "move", "leave", or "payment" (a payment to the staking address, whose
/// record is not known). `coin`: the coin its record spends, or for a payment the coin it makes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MempoolStep {
    pub kind: String,
    pub txid: String,
    pub signer: Option<String>,
    pub coin: Option<String>,
    pub pay_ins: Vec<String>,
}

/// The steps of `controller` among the wallet's transactions not in a block yet, each spending ONLY
/// this wallet's coins ([`MempoolStep`]). A payment to the staking address that spends anyone
/// else's coin is never one. `txs`: id, height, the transaction, and for each input whether it is
/// the wallet's.
pub fn mempool_steps(txs: &[(Txid, Option<u32>, Transaction, Vec<bool>)], controller: &[u8]) -> Vec<MempoolStep> {
    let key = p2wpkh_script_pubkey(controller);
    let by_id: std::collections::HashMap<Txid, &Transaction> = txs.iter().map(|t| (t.0, &t.2)).collect();
    let spends_record = |tx: &Transaction| -> Option<lwk_wollet::elements::OutPoint> {
        tx.input
            .iter()
            .find(|i| {
                by_id.get(&i.previous_output.txid).is_some_and(|prev| {
                    prev.output
                        .get(i.previous_output.vout as usize)
                        .is_some_and(|o| parse_delegation_script(&o.script_pubkey).is_some_and(|(c, _)| c == controller))
                })
            })
            .map(|i| i.previous_output)
    };
    let mut out = vec![];
    for (id, height, tx, own) in txs {
        if height.is_some() || own.is_empty() || !own.iter().all(|o| *o) {
            continue;
        }
        let point = |o: lwk_wollet::elements::OutPoint| format!("{}:{}", o.txid, o.vout);
        let new_record = tx.output.iter().find_map(|o| parse_delegation_script(&o.script_pubkey).filter(|(c, _)| c == controller));
        let from_record = spends_record(tx);
        let step = match (new_record, from_record) {
            (Some((_, signer)), Some(i)) => Some(("move", Some(signer), Some(point(i)), vec![])),
            (Some((_, signer)), None) => Some(("join", Some(signer), tx.input.first().map(|i| point(i.previous_output)), vec![])),
            (None, Some(i)) => Some(("leave", None, Some(point(i)), vec![])),
            (None, None) => tx.output.iter().position(|o| o.script_pubkey == key).map(|v| {
                let mut ins: Vec<String> = tx.input.iter().map(|i| point(i.previous_output)).collect();
                ins.sort();
                ("payment", None, Some(format!("{id}:{v}")), ins)
            }),
        };
        if let Some((kind, signer, coin, pay_ins)) = step {
            out.push(MempoolStep {
                kind: kind.to_string(),
                txid: id.to_string(),
                signer: signer.map(|s| tohex(&s)),
                coin,
                pay_ins,
            });
        }
    }
    out
}

/// Whether a child may speed up `tx` (a child spends one of its outputs): not when `tx` is a step
/// with a pool ([`is_pool_step`]). A leave, or anything a step stands on, may be sped up.
pub fn may_speed_up(tx: &Transaction, controller: &[u8]) -> bool {
    !is_pool_step(tx, controller)
}

/// What the wallet says when asked to replace or speed up a step with a pool by replacing it.
pub const POOL_STEP_NOT_REPLACED: &str = "This transaction is part of a step with a pool, so it cannot be replaced or \
sped up here. The network takes it or drops it by itself, and the Stake screen shows which.";

/// What a step that changed since its review says: the step is not sent, and its review is shown
/// again with today's figures.
pub const STEP_CHANGED: &str = "Something changed since this was shown, so nothing was sent.";

/// How a join is funded and what it makes, decided once for its review and carried unchanged to
/// its Confirm: the step runs exactly as its review showed, or not at all.
///
/// A coin at the staking address is the wallet's like any other coin (the kit's wallet counts and
/// spends it). A record is funded either by the coin this same join's own payment has just made, or
/// by a confirmed coin already there holding at least a full join's amount and its fee and at most
/// twice that ([`join_coins`]), the smallest such; the whole coin goes into the record (a record
/// returns no change). Only a confirmed coin there is used, and never a larger one, such as
/// a pool's payout: the join then pays an exact coin from the balance.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JoinShape {
    /// The coin at the staking address the record spends; `None`: the join's own payment makes it.
    pub coin: Option<KeyCoin>,
    /// What the payment pays the staking address (0 when a coin is used).
    pub payment: u64,
    /// What the membership holds once made.
    pub record: u64,
    /// The record transaction's fee.
    pub fee: u64,
}

/// A step's fee at its Confirm: the fee its review showed (`shown`, for `vsize` vbytes) is paid as
/// shown while it still clears the network's minimum at the rate now (`rate_now`); a rate that moved
/// either way changes nothing else. Below that minimum, nothing is sent ([`STEP_CHANGED`]) and the
/// review is shown again with today's figures.
pub fn fee_holds(shown: u64, vsize: u64, rate_now: u64) -> Result<()> {
    let floor = StakeFee::new(NETWORK_FLOOR_KVB, rate_now)?;
    if shown < floor.atoms(vsize) {
        return Err(refusal(STEP_CHANGED));
    }
    Ok(())
}

/// A join's payment at its Confirm against its review: the same coins (`txid:vout`, sorted), and a
/// fee no higher than the one shown.
pub fn payment_as_reviewed(shown_coins: &[String], shown_fee: u64, coins: &[String], fee: u64) -> bool {
    !shown_coins.is_empty() && shown_coins == coins && fee <= shown_fee
}

/// The network's minimum at `rate`, as a [`StakeFee`]: what a fee shown at review must still clear.
pub fn floor_at(rate: u64) -> Result<StakeFee> {
    StakeFee::new(NETWORK_FLOOR_KVB, rate)
}

/// What a join made again says when the wallet cannot plan it: none of its family's coins is free
/// to spend, because another payment of this wallet not yet in a block uses them. No node answered;
/// the row stays, and that payment's block ends the family.
pub const FAMILY_COINS_IN_USE: &str = "Another payment from this wallet is using the coins of this join. Once that \
payment is in a block, this join ends, and you can join again.";

/// What a step says when the network refused it because an earlier step of this wallet with the
/// pool, spending the same coin, is still waiting for the network.
pub const EARLIER_WAITS: &str = "The network is already holding an earlier step from this wallet that uses these \
coins. This screen shows where you stand once it reaches a block.";

/// What an explorer's refusal to relay a transaction (an HTTP 4xx) says of it, from the node's RPC
/// code in its body (the explorer writes "sendrawtransaction RPC error <code>: <message>"; an
/// explorer may also pass the node's JSON error on):
/// - [`StepOutcome::Refused`]: the node's own rejection of a transaction it did not take: -26
///   (rejected by the mempool: a conflict, a fee too low, an invalid transaction), -25 (its inputs
///   missing or spent, a fee above the node's maximum, a mempool error) or -22 (it could not decode
///   it);
/// - [`StepOutcome::Accepted`]: -27 (already in the chain), or a message saying the node already has
///   it ("txn-already-in-mempool", "txn-already-known", "already in block chain");
/// - [`StepOutcome::Unknown`]: anything else (the explorer could not read the node's reply, lost its
///   connection, or answered something it made itself): the node may have taken it.
///
/// This network's public explorer passes on only the last line of the node's error, with no code
/// ("bad-txns-inputs-missingorspent", "insufficient fee, rejecting replacement …"): with no code,
/// that line is the node's refusal when it is in the node's own words ([`NODE_WORDS`]). The class
/// only ever chooses the one sentence said after a send; it never changes a note.
pub fn answer_class(body: &str) -> StepOutcome {
    let lower = body.to_lowercase();
    if ["txn-already-in-mempool", "txn-already-known", "already in block chain", "already in the block chain",
        "already in utxo set", "txn-same-nonwitness-data-in-mempool"]
        .iter()
        .any(|t| lower.contains(t))
    {
        return StepOutcome::Accepted;
    }
    match rpc_code(body) {
        Some(-27) => StepOutcome::Accepted,
        Some(-26) | Some(-25) | Some(-22) => StepOutcome::Refused,
        Some(_) => StepOutcome::Unknown,
        None if NODE_WORDS.iter().any(|w| last_line(body).to_lowercase().starts_with(w)) => StepOutcome::Refused,
        None => StepOutcome::Unknown,
    }
}

/// How the node's own refusals begin (lower case), as an explorer passes them on without a code.
const NODE_WORDS: &[&str] = &[
    "bad-", "txn-", "non-mandatory-", "mandatory-", "min relay fee", "mempool min fee", "insufficient fee",
    "rejecting replacement", "not enough additional fees", "replacement-adds-unconfirmed",
    "too many potential replacements", "too-long-mempool-chain", "non-final", "non-bip68-final", "dust", "tx-size",
    "version", "scriptpubkey", "scriptsig", "multi-op-return", "tx decode failed", "missing-inputs",
    "absurdly-high-fee", "max-fee-exceeded", "fee exceeds maximum",
];

/// The last line of an answer, trimmed: what an explorer passes on of the node's error.
fn last_line(body: &str) -> &str {
    body.trim().lines().last().unwrap_or("").trim()
}

/// The node's RPC error code in an explorer's answer: "RPC error <code>:" or `"code":<code>`.
fn rpc_code(body: &str) -> Option<i64> {
    let after = |marker: &str| -> Option<i64> {
        let i = body.find(marker)? + marker.len();
        let rest = body[i..].trim_start();
        let end = rest.find(|c: char| !(c == '-' || c.is_ascii_digit())).unwrap_or(rest.len());
        rest[..end].parse().ok()
    };
    after("RPC error ").or_else(|| after("\"code\":"))
}

/// What the wallet says when the network refused a step ([`Sending::Refused`]): that an earlier step
/// on the same coin still waits ([`EARLIER_WAITS`]), or the network's own reason.
pub fn step_refused(why: &str) -> anyhow::Error {
    if refused_for_conflict(why) {
        return refusal(EARLIER_WAITS);
    }
    anyhow!("the network refused it: {}", why.trim())
}

/// The node's words for a transaction it refused because it holds another spending the same coin
/// (or this one pays too little to replace it): the replacement forms only. A bare "insufficient
/// fee" is also how a plain fee refusal reads, so it is not one of them. The one list: the Stake
/// screen and the Send tab both read it ([`refused_for_conflict`]).
pub const CONFLICT_WORDS: &[&str] = &[
    "txn-mempool-conflict",
    "rejecting replacement",
    "not enough additional fees",
    "replacement-adds-unconfirmed",
    "too many potential replacements",
];

/// Whether the network's refusal of a step is the conflict with an earlier step spending the same
/// coin, still waiting ([`EARLIER_WAITS`]).
pub fn refused_for_conflict(why: &str) -> bool {
    let w = why.to_lowercase();
    CONFLICT_WORDS.iter().any(|c| w.contains(c))
}

/// A join at its Confirm: the plan made again from the coins at the staking address now
/// ([`plan_join`]) must be the one its review showed, or nothing is sent ([`STEP_CHANGED`]). The
/// reviewed coin gone (spent by another device) or a coin arriving that spares the payment both
/// change it; a larger coin beside the reviewed one does not, as the smallest that serves is used.
pub fn join_as_reviewed(coins: &[KeyCoin], anchor: Option<&FamilyAnchor>, fee: &StakeFee, reviewed: &JoinShape) -> Result<()> {
    planned_as_reviewed(&plan_join_in(coins, anchor, fee)?, reviewed)
}

/// [`join_as_reviewed`] for a plan made already ([`plan_join_families`]).
pub fn planned_as_reviewed(planned: &JoinPlanned, reviewed: &JoinShape) -> Result<()> {
    if &planned.shape != reviewed {
        return Err(refusal(STEP_CHANGED));
    }
    Ok(())
}

/// The coins at the staking address a join may fund its record from, from the kit's list of the
/// key's coins: explicit Sequence token coins, spendable now and confirmed.
pub fn join_coins(coins: Vec<lwk_wollet::StakingKeyCoin>, asset: AssetId) -> Vec<KeyCoin> {
    coins
        .into_iter()
        .filter(|c| c.asset == asset && !c.confidential && c.spendable && c.height.is_some())
        .map(|c| KeyCoin { txid: c.outpoint.txid, vout: c.outpoint.vout, value: c.value })
        .collect()
}

/// One join of a family as its note names it: its record (its id, `None` while only its payment is
/// known), the coin the record spends (`txid:vout`), and for a join with a payment, the payment's id
/// and every coin it spends. Notes that share any coin are one family.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct FamilyJoin {
    pub record: Option<String>,
    pub record_coin: Option<String>,
    pub pay: Option<String>,
    pub pay_ins: Vec<String>,
}

/// Every coin a join spends and the transaction spending it: the record's coin by the record, the
/// payment's coins by the payment, and the same for each family payment whose output any of them
/// spends (an ancestor without which it cannot be mined).
fn spent_by(j: &FamilyJoin, family: &[FamilyJoin]) -> Vec<(String, String)> {
    let mut out = vec![];
    let mut seen = std::collections::HashSet::new();
    let mut todo: Vec<(String, String)> = vec![];
    if let Some(c) = &j.record_coin {
        let spender = j.record.clone().unwrap_or_else(|| format!("record of {}", j.pay.clone().unwrap_or_default()));
        todo.push((c.clone(), spender));
    }
    if let Some(p) = &j.pay {
        seen.insert(p.clone());
        for c in &j.pay_ins {
            todo.push((c.clone(), p.clone()));
        }
    }
    while let Some((coin, spender)) = todo.pop() {
        let parent = coin.split(':').next().unwrap_or_default().to_string();
        if !seen.contains(&parent) {
            if let Some(f) = family.iter().find(|f| f.pay.as_deref() == Some(parent.as_str())) {
                seen.insert(parent.clone());
                for c in &f.pay_ins {
                    todo.push((c.clone(), parent.clone()));
                }
            }
        }
        out.push((coin, spender));
    }
    out
}

/// Whether two joins can never both be mined: some coin is spent by a transaction of one and by a
/// different transaction of the other, ancestors among the family's payments included.
pub fn joins_conflict(a: &FamilyJoin, b: &FamilyJoin, family: &[FamilyJoin]) -> bool {
    let sa = spent_by(a, family);
    let sb = spent_by(b, family);
    sa.iter().any(|(c, x)| sb.iter().any(|(d, y)| c == d && x != y))
}

/// R3: a join made while its family is live must conflict with EVERY earlier join of the family, so
/// that at most one record of the family can ever be in a block. Checked on the signed bytes before
/// anything is sent; otherwise nothing is sent. A join built again byte for byte (the same coins,
/// pool and tip) is the earlier join itself, sent again: one transaction, never two records.
pub fn conflicts_with_every(new: &FamilyJoin, family: &[FamilyJoin]) -> Result<()> {
    let mut all = family.to_vec();
    all.push(new.clone());
    for e in family {
        let itself = new.record.is_some() && new.record == e.record;
        if !itself && !joins_conflict(new, e, &all) {
            return Err(refusal(STEP_CHANGED));
        }
    }
    Ok(())
}

/// A live family's newest join, as a join made again reads it: the coin its record spends, when
/// that coin can be read with its value; whether it had a payment, and whether that payment can be
/// read (in a block or in the mempool); and the coins that payment spends.
#[derive(Debug, Clone, Default)]
pub struct FamilyAnchor {
    pub record_coin: Option<KeyCoin>,
    pub has_pay: bool,
    pub pay_readable: bool,
    pub pay_ins: Vec<lwk_wollet::elements::OutPoint>,
}

/// A join as planned: its shape, and the coins its payment must spend (a live family's).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JoinPlanned {
    pub shape: JoinShape,
    pub forced: Vec<lwk_wollet::elements::OutPoint>,
}

/// R3, the join a review shows. With no live family: [`plan_join`] from the confirmed coins at the
/// staking address. With one, from the family's coins: its payment can be read, or it had none,
/// so the new record spends the family's record coin whole while that coin funds a record at
/// today's figures, and otherwise a new payment spends that coin with others and the record spends
/// the payment; its payment can be read nowhere, so the new payment spends the same coins (and
/// more, only if today's figures need more). The family's record coin gone: nothing is built.
pub fn plan_join_in(coins: &[KeyCoin], anchor: Option<&FamilyAnchor>, fee: &StakeFee) -> Result<JoinPlanned> {
    let Some(a) = anchor else {
        return Ok(JoinPlanned { shape: plan_join(coins, fee), forced: vec![] });
    };
    let costs = pool_costs(fee);
    let payment = JoinShape {
        coin: None,
        payment: costs.join_payment(fee),
        record: costs.join_record(),
        fee: costs.join_create_fee(fee),
    };
    if !a.has_pay || a.pay_readable {
        let k = a.record_coin.clone().ok_or_else(|| refusal(FAMILY_COINS_IN_USE))?;
        if k.value >= costs.least_record() + costs.create {
            return Ok(JoinPlanned {
                shape: JoinShape { coin: Some(k.clone()), payment: 0, record: k.value - costs.create, fee: costs.create },
                forced: vec![],
            });
        }
        return Ok(JoinPlanned { shape: payment, forced: vec![lwk_wollet::elements::OutPoint::new(k.txid, k.vout)] });
    }
    Ok(JoinPlanned { shape: payment, forced: a.pay_ins.clone() })
}

/// The last check before a join is signed, on a scan taken after the last pause a person can hold
/// open (the prompt for the PIN or fingerprint): every step of this key the scan finds not yet in a
/// block ([`mempool_steps`]) must be one the family the join was planned from names, by its record
/// or by its payment. A step that arrived since (another device's payment or record) changes the
/// join: nothing is built ([`STEP_CHANGED`]), and the review is shown again with it. What follows
/// this check (signing, the note, the broadcast) has no person in it.
pub fn steps_all_named(steps: &[MempoolStep], family: &[FamilyJoin]) -> Result<()> {
    for s in steps {
        let named = family.iter().any(|f| f.record.as_deref() == Some(s.txid.as_str()) || f.pay.as_deref() == Some(s.txid.as_str()));
        if !named {
            return Err(refusal(STEP_CHANGED));
        }
    }
    Ok(())
}

/// The plan a join is signed from, made on the scan the build signs from (the last one before
/// signing): every step of this key not yet in a block named by the family ([`steps_all_named`]),
/// planned again from every live family ([`plan_join_families`]) and held to its review
/// ([`planned_as_reviewed`]). After this, only signing and the sends remain, with no person in them.
pub fn plan_for_signing(
    coins: &[KeyCoin],
    anchors: &[Vec<FamilyAnchor>],
    fee: &StakeFee,
    spendable: &dyn Fn(&lwk_wollet::elements::OutPoint) -> bool,
    steps: &[MempoolStep],
    family: &[FamilyJoin],
    reviewed: &JoinShape,
) -> Result<JoinPlanned> {
    steps_all_named(steps, family)?;
    let planned = plan_join_families(coins, anchors, fee, spendable)?;
    planned_as_reviewed(&planned, reviewed)?;
    Ok(planned)
}

/// The joins of `all` grouped into families: joins whose transactions conflict ([`joins_conflict`]),
/// directly or through another join. Each family keeps the order of `all` (the newest last).
pub fn families_of(all: &[FamilyJoin]) -> Vec<Vec<FamilyJoin>> {
    let mut parent: Vec<usize> = (0..all.len()).collect();
    fn find(p: &mut Vec<usize>, i: usize) -> usize {
        if p[i] != i {
            let r = find(p, p[i]);
            p[i] = r;
        }
        p[i]
    }
    for a in 0..all.len() {
        for b in a + 1..all.len() {
            if joins_conflict(&all[a], &all[b], all) {
                let (ra, rb) = (find(&mut parent, a), find(&mut parent, b));
                parent[ra] = rb;
            }
        }
    }
    let mut out: Vec<(usize, Vec<FamilyJoin>)> = vec![];
    for i in 0..all.len() {
        let r = find(&mut parent, i);
        match out.iter_mut().find(|(k, _)| *k == r) {
            Some((_, f)) => f.push(all[i].clone()),
            None => out.push((r, vec![all[i].clone()])),
        }
    }
    out.into_iter().map(|(_, f)| f).collect()
}

/// R3 over every live family: in each, the newest join whose coins are still the wallet's
/// (`anchors`, one family each, the newest first; `spendable` says which coins the wallet can spend
/// now) gives the coins the join again must spend. One family: its plan ([`plan_join_in`]). Several:
/// one payment that spends a coin of each (the family's record coin, or the coins its payment spent),
/// whose output the record then spends. A family none of whose joins has its coins: nothing is
/// planned ([`EARLIER_WAITS`]); the way out stays offered.
pub fn plan_join_families(
    coins: &[KeyCoin],
    anchors: &[Vec<FamilyAnchor>],
    fee: &StakeFee,
    spendable: &dyn Fn(&lwk_wollet::elements::OutPoint) -> bool,
) -> Result<JoinPlanned> {
    if anchors.is_empty() {
        return plan_join_in(coins, None, fee);
    }
    let mut plans = vec![];
    for family in anchors {
        let p = family
            .iter()
            .filter_map(|a| plan_join_in(coins, Some(a), fee).ok())
            .find(|p| p.forced.iter().all(|o| spendable(o)))
            .ok_or_else(|| refusal(FAMILY_COINS_IN_USE))?;
        plans.push(p);
    }
    if plans.len() == 1 {
        return Ok(plans.remove(0));
    }
    let costs = pool_costs(fee);
    let mut forced: Vec<lwk_wollet::elements::OutPoint> = vec![];
    for p in plans {
        let need = match &p.shape.coin {
            Some(k) => vec![lwk_wollet::elements::OutPoint::new(k.txid, k.vout)],
            None => p.forced,
        };
        for o in need {
            if !forced.contains(&o) {
                forced.push(o);
            }
        }
    }
    Ok(JoinPlanned {
        shape: JoinShape { coin: None, payment: costs.join_payment(fee), record: costs.join_record(), fee: costs.join_create_fee(fee) },
        forced,
    })
}

/// The join a review shows, from the confirmed coins at the staking address ([`join_coins`]) at
/// `fee`, by the rule all three Sequentia wallets share:
/// - the smallest coin of at least [`PoolCosts::least_join_coin`] (a full join's amount and its
///   fee) and at most [`PoolCosts::most_join_coin`] (twice that): the whole coin, less the
///   creation's fee, is the membership;
/// - none: a payment of exactly the record and the creation's fee ([`PoolCosts::join_payment`]),
///   whose own coin the record then spends.
pub fn plan_join(coins: &[KeyCoin], fee: &StakeFee) -> JoinShape {
    let costs = pool_costs(fee);
    let mut usable: Vec<&KeyCoin> = coins
        .iter()
        .filter(|c| c.value >= costs.least_join_coin() && c.value <= costs.most_join_coin())
        .collect();
    usable.sort_by(|a, b| {
        a.value
            .cmp(&b.value)
            .then_with(|| a.txid.cmp(&b.txid))
            .then_with(|| a.vout.cmp(&b.vout))
    });
    if let Some(c) = usable.first() {
        return JoinShape {
            coin: Some((*c).clone()),
            payment: 0,
            record: c.value - costs.create,
            fee: costs.create,
        };
    }
    JoinShape {
        coin: None,
        payment: costs.join_payment(fee),
        record: costs.join_record(),
        fee: costs.join_create_fee(fee),
    }
}

/// Build and sign the transaction creating a record for `signer` from `coin`, exactly as `shape`
/// says (the whole coin less the fee is the membership; no change), with the staking key's
/// statement over it, valid for the [`StakeChain::statement_blocks`] blocks after `tip`. Returns
/// `(raw_hex, txid)`. Refused ([`STEP_CHANGED`]) before anything is sent when the coin no longer
/// holds what the shape needs, or when the built transaction is larger than the fee shown pays for
/// at `fee`: the step then goes back to its review.
pub fn build_join_record(
    chain: &StakeChain,
    coin: &KeyCoin,
    controller_secret: &SecretKey,
    signer: &[u8],
    tip: u32,
    fee: &StakeFee,
    shape: &JoinShape,
) -> Result<(String, Txid)> {
    let controller = public_bytes(controller_secret);
    check_signer(&controller, signer)?;
    let expiry_height = chain.statement_expiry(tip)?;
    if coin.value != shape.record + shape.fee || shape.record < pool_costs(fee).least_record() {
        return Err(refusal(STEP_CHANGED));
    }
    let (raw, id) = build_delegation_create_tx(&DelegationCreatePlan {
        coin_txid: coin.txid,
        coin_vout: coin.vout,
        coin_value: coin.value,
        asset: chain.asset(),
        controller_secret: *controller_secret,
        signer: signer.to_vec(),
        record_value: shape.record,
        change_spk: Script::new(),
        fee_atoms: shape.fee,
        dust_floor: DUST_FLOOR,
        locktime: tip,
        genesis_hash: chain.genesis(),
        expiry_height,
    })
    .map_err(|e| anyhow!("{e:?}"))?;
    if shape.fee < fee.atoms(vsize_of(&raw)?) {
        return Err(refusal(STEP_CHANGED));
    }
    Ok((raw, id))
}

/// The coin `authorization`, this wallet's own payment, paid the staking key:
/// its explicit Sequence token output at the key's `P2WPKH`, the largest if
/// there are several.
pub fn authorization_coin(
    chain: &StakeChain,
    authorization: &Transaction,
    controller: &[u8],
) -> Result<KeyCoin> {
    let coins = find_key_coins(authorization, controller, chain.asset());
    coins
        .into_iter()
        .max_by_key(|(_, v)| *v)
        .map(|(vout, value)| KeyCoin {
            txid: authorization.txid(),
            vout,
            value,
        })
        .ok_or_else(|| anyhow!("this payment does not pay the staking key for a record"))
}

/// What became of one transaction of a step: never handed to the network ([`NotAttempted`]), its
/// rejection answered ([`Refused`]: it is in no mempool it was given to), taken ([`Accepted`]), or no
/// answer, a timeout or a transport error ([`Unknown`]: it may be out).
///
/// [`NotAttempted`]: StepOutcome::NotAttempted
/// [`Refused`]: StepOutcome::Refused
/// [`Accepted`]: StepOutcome::Accepted
/// [`Unknown`]: StepOutcome::Unknown
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StepOutcome {
    NotAttempted,
    Refused,
    Accepted,
    Unknown,
}

impl From<&Sending> for StepOutcome {
    fn from(s: &Sending) -> Self {
        match s {
            Sending::Sent(_) => StepOutcome::Accepted,
            Sending::Refused(_) => StepOutcome::Refused,
            Sending::NotKnown(_) => StepOutcome::Unknown,
        }
    }
}

/// A join once something of it was built: its record (the transaction, the expiry signed into it,
/// the coin it spends), what became of the payment (P, [`StepOutcome::NotAttempted`] for a join
/// from a coin already at the staking address) and of the record (R), the payment's id and the
/// coins it spends, and what the wallet says when either was not taken. An error from the
/// functions that return it means nothing was handed to the network.
#[derive(Debug, Clone)]
pub struct JoinTry {
    pub record: String,
    pub expiry: Option<u32>,
    pub coin: KeyCoin,
    /// The node's own reason when it refused the payment or the record (only to say so once).
    pub reason: Option<String>,
    /// The refusal was a conflict with a transaction the node holds, or a replacement paying too
    /// little ([`EARLIER_WAITS`] is said).
    pub conflict: bool,
    pub payment: StepOutcome,
    pub record_outcome: StepOutcome,
    pub payment_txid: Option<String>,
    pub payment_coins: Vec<String>,
}

/// The node's reason in an explorer's refusal: the message after "RPC error <code>: ", or the JSON
/// error's message, else the answer as it is.
pub fn node_reason(why: &str) -> String {
    if let Some(i) = why.find("RPC error ") {
        if let Some(j) = why[i..].find(": ") {
            return why[i + j + 2..].trim().to_string();
        }
    }
    let json = why.find('{').map(|i| &why[i..]).unwrap_or(why).trim();
    if let Ok(v) = serde_json::from_str::<serde_json::Value>(json) {
        if let Some(m) = v.get("message").and_then(|m| m.as_str()) {
            return m.to_string();
        }
    }
    last_line(why).to_string()
}

/// A join built and signed, nothing of it sent: the record (its transaction, id, the expiry signed
/// into it, the coin it spends) and, for a join funded by its own payment, that payment (its
/// transaction, id and the coins it spends, sorted, `txid:vout`). The app writes its note whole
/// from this, and only then sends exactly these bytes ([`send_join`]).
#[derive(Debug, Clone)]
pub struct JoinBuilt {
    pub record_hex: String,
    pub record: String,
    pub expiry: Option<u32>,
    pub coin: KeyCoin,
    pub payment_hex: Option<String>,
    pub payment_txid: Option<String>,
    pub payment_coins: Vec<String>,
}

/// A join funded by its own payment, built and signed, nothing sent: the record from the coin the
/// signed `authorization` pays the staking address, exactly as `shape` says. An error means
/// nothing was built.
pub fn build_join_with_signed(
    chain: &StakeChain,
    esplora_url: &str,
    authorization: &Transaction,
    controller_secret: &SecretKey,
    signer: &[u8],
    fee: &StakeFee,
    shape: &JoinShape,
) -> Result<JoinBuilt> {
    let coin = authorization_coin(chain, authorization, &public_bytes(controller_secret))?;
    if shape.coin.is_some() || coin.value != shape.payment {
        return Err(refusal(STEP_CHANGED));
    }
    let (record_hex, record_id) = build_join_record(
        chain,
        &coin,
        controller_secret,
        signer,
        tip_height(esplora_url),
        fee,
        shape,
    )?;
    let mut payment_coins: Vec<String> =
        authorization.input.iter().map(|i| format!("{}:{}", i.previous_output.txid, i.previous_output.vout)).collect();
    payment_coins.sort();
    Ok(JoinBuilt {
        expiry: statement_expiry_in(&record_hex),
        record_hex,
        record: record_id.to_string(),
        coin,
        payment_hex: Some(lwk_wollet::elements::encode::serialize_hex(authorization)),
        payment_txid: Some(authorization.txid().to_string()),
        payment_coins,
    })
}

/// A join from a coin already at the staking address, built and signed, nothing sent: its record,
/// exactly as `shape` says. An error means nothing was built.
pub fn build_join_from_coin(
    chain: &StakeChain,
    esplora_url: &str,
    controller_secret: &SecretKey,
    signer: &[u8],
    fee: &StakeFee,
    shape: &JoinShape,
) -> Result<JoinBuilt> {
    let coin = shape.coin.clone().ok_or_else(|| refusal(STEP_CHANGED))?;
    let (record_hex, record_id) = build_join_record(
        chain,
        &coin,
        controller_secret,
        signer,
        tip_height(esplora_url),
        fee,
        shape,
    )?;
    Ok(JoinBuilt {
        expiry: statement_expiry_in(&record_hex),
        record_hex,
        record: record_id.to_string(),
        coin,
        payment_hex: None,
        payment_txid: None,
        payment_coins: vec![],
    })
}


/// Send a join exactly as it was built ([`JoinBuilt`]): its payment first, when it has one, then its
/// record. Each is checked to be the very transaction built and noted (its bytes give the id the
/// note keeps) before it is sent; anything else is an error and nothing is sent. A payment the
/// network refused is not followed by its record. The answer says what became of each.
pub fn send_join(esplora_url: &str, built: &JoinBuilt, family: &[FamilyJoin]) -> Result<JoinTry> {
    let record_tx = tx_of(&built.record_hex)?;
    if record_tx.txid().to_string() != built.record {
        return Err(anyhow!("the record to send is not the one built"));
    }
    // The coin the record spends, read from its bytes, is the one noted.
    let noted_coin = lwk_wollet::elements::OutPoint::new(built.coin.txid, built.coin.vout);
    if record_tx.input.len() != 1 || record_tx.input[0].previous_output != noted_coin {
        return Err(anyhow!("the record to send spends another coin than the one noted"));
    }
    let pay = match (&built.payment_hex, &built.payment_txid) {
        (Some(hex), Some(id)) => {
            let ptx = tx_of(hex)?;
            if ptx.txid().to_string() != *id {
                return Err(anyhow!("the payment to send is not the one built"));
            }
            // The coins the payment spends, read from its bytes, are the ones noted.
            let mut ins: Vec<String> =
                ptx.input.iter().map(|i| format!("{}:{}", i.previous_output.txid, i.previous_output.vout)).collect();
            ins.sort();
            let mut noted = built.payment_coins.clone();
            noted.sort();
            if ins != noted {
                return Err(anyhow!("the payment to send spends other coins than the ones noted"));
            }
            Some((hex, ptx.txid()))
        }
        (None, None) => None,
        _ => return Err(anyhow!("a payment without its id")),
    };
    // R3, on the signed bytes: the new join conflicts with every earlier join of its family.
    conflicts_with_every(&built.as_family_join(), family)?;
    let record_id = record_tx.txid();
    let tried = |payment: StepOutcome, record_outcome: StepOutcome, reason: Option<String>, conflict: bool| JoinTry {
        record: built.record.clone(),
        expiry: built.expiry,
        coin: built.coin.clone(),
        reason,
        conflict,
        payment,
        record_outcome,
        payment_txid: built.payment_txid.clone(),
        payment_coins: built.payment_coins.clone(),
    };
    let paid = match pay {
        Some((hex, pid)) => Some(send_step(esplora_url, hex, &pid)),
        None => None,
    };
    let payment = paid.as_ref().map(StepOutcome::from).unwrap_or(StepOutcome::NotAttempted);
    if let Some(Sending::Refused(why)) = &paid {
        return Ok(tried(payment, StepOutcome::NotAttempted, Some(node_reason(why)), refused_for_conflict(why)));
    }
    let sent = send_step(esplora_url, &built.record_hex, &record_id);
    let (reason, conflict) = match &sent {
        Sending::Refused(why) => (Some(node_reason(why)), refused_for_conflict(why)),
        _ => (None, false),
    };
    Ok(tried(payment, StepOutcome::from(&sent), reason, conflict))
}

fn tx_of(hex: &str) -> Result<Transaction> {
    lwk_wollet::elements::encode::deserialize(&Vec::<u8>::from_hex(hex).map_err(|e| anyhow!("{e:?}"))?)
        .map_err(|e| anyhow!("{e:?}"))
}

impl JoinBuilt {
    /// The join as its note names it ([`FamilyJoin`]).
    pub fn as_family_join(&self) -> FamilyJoin {
        FamilyJoin {
            record: Some(self.record.clone()),
            record_coin: Some(format!("{}:{}", self.coin.txid, self.coin.vout)),
            pay: self.payment_txid.clone(),
            pay_ins: self.payment_coins.clone(),
        }
    }
}

/// A join funded by its own payment, built ([`build_join_with_signed`]) and sent at once
/// ([`send_join`]): for callers that keep no note between the two.
pub fn try_join_with_signed(
    chain: &StakeChain,
    esplora_url: &str,
    authorization: &Transaction,
    controller_secret: &SecretKey,
    signer: &[u8],
    fee: &StakeFee,
    shape: &JoinShape,
) -> Result<JoinTry> {
    let built = build_join_with_signed(chain, esplora_url, authorization, controller_secret, signer, fee, shape)?;
    send_join(esplora_url, &built, &[])
}

/// [`try_join_with_signed`], a refusal after anything was sent returned as an error.
pub fn join_with_signed(
    chain: &StakeChain,
    esplora_url: &str,
    authorization: &Transaction,
    controller_secret: &SecretKey,
    signer: &[u8],
    fee: &StakeFee,
    shape: &JoinShape,
) -> Result<(String, Option<u32>)> {
    let t = try_join_with_signed(chain, esplora_url, authorization, controller_secret, signer, fee, shape)?;
    match t.reason {
        Some(_) if t.conflict => Err(refusal(EARLIER_WAITS)),
        Some(why) => Err(anyhow!("the network did not take this join: {why}")),
        None => Ok((t.record, t.expiry)),
    }
}

pub fn statement_expiry_in(raw_hex: &str) -> Option<u32> {
    let tx: Transaction =
        lwk_wollet::elements::encode::deserialize(&Vec::<u8>::from_hex(raw_hex).ok()?).ok()?;
    tx.output
        .iter()
        .find_map(|o| lwk_wollet::parse_record_statement(&o.script_pubkey).map(|(_, exp, _)| exp))
}

/// A join from a coin already at the staking address, built ([`build_join_from_coin`]) and sent at
/// once ([`send_join`]): for callers that keep no note between the two.
pub fn try_join_from_coin(
    chain: &StakeChain,
    esplora_url: &str,
    controller_secret: &SecretKey,
    signer: &[u8],
    fee: &StakeFee,
    shape: &JoinShape,
) -> Result<JoinTry> {
    let built = build_join_from_coin(chain, esplora_url, controller_secret, signer, fee, shape)?;
    send_join(esplora_url, &built, &[])
}

/// [`try_join_from_coin`], a refusal returned as an error.
pub fn join_from_coin(
    chain: &StakeChain,
    esplora_url: &str,
    controller_secret: &SecretKey,
    signer: &[u8],
    fee: &StakeFee,
    shape: &JoinShape,
) -> Result<(String, Option<u32>)> {
    let t = try_join_from_coin(chain, esplora_url, controller_secret, signer, fee, shape)?;
    match t.reason {
        Some(_) if t.conflict => Err(refusal(EARLIER_WAITS)),
        Some(why) => Err(anyhow!("the network did not take this join: {why}")),
        None => Ok((t.record, t.expiry)),
    }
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

/// Pages of the staking address's history read at most before a reading gives up (25 transactions
/// in a block each, the explorer's own page): 40 pages, 1,000 transactions. Each page is one request,
/// so a restored phone's first reading stays within some forty requests; it is read only when no
/// remembered record, no probe and no join in the wallet's own history finds the membership.
/// Reaching it is "could not read" ([`HISTORY_TOO_LONG`]), never "in no pool".
pub const KEY_HISTORY_PAGES: usize = 40;

/// Steps followed along one membership at most (a join, then each move): far above any real one.
/// Reaching it is "could not read" ([`HISTORY_TOO_LONG`]), never "in no pool".
pub const MEMBERSHIP_HOPS: usize = 1000;

/// What a reading says when it stopped at one of its caps ([`KEY_HISTORY_PAGES`],
/// [`MEMBERSHIP_HOPS`]) without finding where this wallet stands.
pub const HISTORY_TOO_LONG: &str = "This wallet's staking history is too long to read here.";

/// The records of `controller` in the explorer's answer `tx` for one transaction, with its height
/// (`None`: not in a block). A blinded record carries no readable value and is left out.
fn records_in_tx(tx: &serde_json::Value, controller: &[u8]) -> Vec<(Option<u32>, DelegationRecord)> {
    let Some(txid) = tx.get("txid").and_then(|v| v.as_str()) else {
        return vec![];
    };
    let height = if tx.pointer("/status/confirmed").and_then(|v| v.as_bool()) == Some(true) {
        tx.pointer("/status/block_height").and_then(|v| v.as_u64()).map(|h| h as u32)
    } else {
        None
    };
    let mut found = vec![];
    for (vout, out) in tx.get("vout").and_then(|v| v.as_array()).into_iter().flatten().enumerate() {
        let Some(bytes) = out.get("scriptpubkey").and_then(|v| v.as_str()).and_then(|h| Vec::<u8>::from_hex(h).ok()) else {
            continue;
        };
        let Some((c, signer)) = parse_delegation_script(&Script::from(bytes)) else {
            continue;
        };
        let Some(value) = out.get("value").and_then(|v| v.as_u64()) else {
            continue;
        };
        if c != controller {
            continue;
        }
        found.push((
            height,
            DelegationRecord { txid: txid.to_string(), vout: vout as u32, value, signer: tohex(&signer), confirmed: height.is_some() },
        ));
    }
    found
}

/// The explorer's answer for a transaction, or `None` when it holds none (404).
fn tx_json(esplora_url: &str, txid: &str) -> Result<Option<serde_json::Value>> {
    let resp = get(esplora_url, &format!("tx/{txid}"), 30)?;
    if resp.status().as_u16() == 404 {
        return Ok(None);
    }
    if !resp.status().is_success() {
        return Err(anyhow!("esplora /tx/{txid} returned {}", resp.status()));
    }
    let v: serde_json::Value = resp.json().map_err(|e| anyhow!("{e:?}"))?;
    if v.get("txid").and_then(|t| t.as_str()) != Some(txid) {
        return Err(anyhow!("the explorer's answer for {txid} is not that transaction"));
    }
    Ok(Some(v))
}

/// The height of the block an explorer answer `tx` names, `None` when it names none. An answer
/// without a readable status is an error (could not read), never "not in a block".
fn block_height_of(tx: &serde_json::Value) -> Result<Option<u32>> {
    match tx.pointer("/status/confirmed").and_then(|c| c.as_bool()) {
        Some(true) => tx
            .pointer("/status/block_height")
            .and_then(|h| h.as_u64())
            .map(|h| Some(h as u32))
            .ok_or_else(|| anyhow!("a transaction in a block with no height")),
        Some(false) => Ok(None),
        None => Err(anyhow!("a transaction with no readable status")),
    }
}

/// Who spends `txid:vout`, as the explorer says: `None` when nothing does. An answer without a
/// readable `spent`, or one that is spent and names no spender, is an error.
fn spender_of(esplora_url: &str, txid: &str, vout: u32) -> Result<Option<String>> {
    let v = get_json(esplora_url, &format!("tx/{txid}/outspend/{vout}"))?;
    match v.get("spent").and_then(|s| s.as_bool()) {
        Some(false) => Ok(None),
        Some(true) => v
            .get("txid")
            .and_then(|t| t.as_str())
            .map(|t| Some(t.to_string()))
            .ok_or_else(|| anyhow!("the explorer names no spender of {txid}:{vout}")),
        None => Err(anyhow!("the explorer's answer for {txid}:{vout} says nothing of its spender")),
    }
}

/// Whether the explorer answer `tx` spends `txid:vout`.
fn spends(tx: &serde_json::Value, txid: &str, vout: u32) -> bool {
    tx.get("vin").and_then(|i| i.as_array()).is_some_and(|ins| {
        ins.iter().any(|i| i.get("txid").and_then(|t| t.as_str()) == Some(txid) && i.get("vout").and_then(|o| o.as_u64()) == Some(vout as u64))
    })
}

/// The records of `controller` that `tx` spends, read from its inputs' previous outputs.
fn records_spent_by(tx: &serde_json::Value, controller: &[u8]) -> Vec<DelegationRecord> {
    let mut out = vec![];
    for i in tx.get("vin").and_then(|v| v.as_array()).into_iter().flatten() {
        let (Some(txid), Some(vout)) = (i.get("txid").and_then(|t| t.as_str()), i.get("vout").and_then(|o| o.as_u64())) else {
            continue;
        };
        let Some(prev) = i.get("prevout") else { continue };
        let Some(bytes) = prev.get("scriptpubkey").and_then(|v| v.as_str()).and_then(|h| Vec::<u8>::from_hex(h).ok()) else {
            continue;
        };
        let Some((c, signer)) = parse_delegation_script(&Script::from(bytes)) else { continue };
        if c != controller {
            continue;
        }
        let Some(value) = prev.get("value").and_then(|v| v.as_u64()) else { continue };
        out.push(DelegationRecord { txid: txid.to_string(), vout: vout as u32, value, signer: tohex(&signer), confirmed: false });
    }
    out
}

/// A move or a leave of the record in force waiting in the mempool: its transaction, and the record
/// it makes (a move) or none (a leave).
#[derive(Debug, Clone)]
pub struct MempoolSpend {
    pub txid: String,
    pub record: Option<DelegationRecord>,
}

/// Where one membership, followed forward from one of its records, stands now.
#[derive(Debug, Clone)]
enum Membership {
    /// Its record in force (in a block, no block spending it), and a move or a leave of it waiting.
    InForce(DelegationRecord, Option<MempoolSpend>),
    /// A leave in a block at this height ended it.
    Ended(u32),
    /// The record it was followed from is not a record of this key in a block now.
    NotInABlock,
}

/// One membership followed forward from `start`: the record's spender; when that spender makes a
/// record of `controller`, on from that record; when it makes none, a leave. Unconfirmed spends are
/// followed along the mempool chain to its tip while leaving the confirmed record in force. Only
/// this membership's own steps are read, at most [`MEMBERSHIP_HOPS`] of them.
fn membership_from(esplora_url: &str, controller: &[u8], start: &DelegationRecord) -> Result<Membership> {
    let Some(tx) = tx_json(esplora_url, &start.txid)? else {
        return Ok(Membership::NotInABlock);
    };
    if block_height_of(&tx)?.is_none() {
        return Ok(Membership::NotInABlock);
    }
    let Some((_, mut rec)) = records_in_tx(&tx, controller).into_iter().find(|(_, r)| r.vout == start.vout) else {
        return Ok(Membership::NotInABlock);
    };
    rec.confirmed = true;
    let mut visited = std::collections::HashSet::new();
    visited.insert((rec.txid.clone(), rec.vout));
    let mut mempool_cur: Option<DelegationRecord> = None;
    let mut mempool_spend: Option<MempoolSpend> = None;
    for _ in 0..MEMBERSHIP_HOPS {
        let (cur_txid, cur_vout) = match &mempool_cur {
            Some(u) => (u.txid.clone(), u.vout),
            None => (rec.txid.clone(), rec.vout),
        };
        let Some(spender) = spender_of(esplora_url, &cur_txid, cur_vout)? else {
            return Ok(Membership::InForce(rec, mempool_spend));
        };
        let Some(stx) = tx_json(esplora_url, &spender)? else {
            return Err(anyhow!(
                "the explorer named spender {spender} for {cur_txid}:{cur_vout} but cannot serve it"
            ));
        };
        if !spends(&stx, &cur_txid, cur_vout) {
            return Err(anyhow!(
                "the transaction named as the spender does not spend {cur_txid}:{cur_vout}"
            ));
        }
        let next = records_in_tx(&stx, controller).into_iter().map(|(_, r)| r).next();
        match block_height_of(&stx)? {
            None => match next {
                Some(n) => {
                    if !visited.insert((n.txid.clone(), n.vout)) {
                        return Err(anyhow!("the explorer's spend chain loops at {}:{}", n.txid, n.vout));
                    }
                    mempool_spend = Some(MempoolSpend { txid: spender, record: Some(n.clone()) });
                    mempool_cur = Some(n);
                }
                None => {
                    return Ok(Membership::InForce(
                        rec,
                        Some(MempoolSpend { txid: spender, record: None }),
                    ));
                }
            },
            Some(h) => {
                mempool_cur = None;
                mempool_spend = None;
                match next {
                    Some(mut n) => {
                        if !visited.insert((n.txid.clone(), n.vout)) {
                            return Err(anyhow!("the explorer's spend chain loops at {}:{}", n.txid, n.vout));
                        }
                        n.confirmed = true;
                        rec = n;
                    }
                    None => return Ok(Membership::Ended(h)),
                }
            }
        }
    }
    Err(refusal(HISTORY_TOO_LONG))
}

/// One history page from the explorer (`scripthash/.../txs[/chain/...]`), with how many entries on
/// it are not yet in a block. An answer that is not a list, or an entry without a `txid` or
/// readable status, is an error.
fn raw_history_page(esplora_url: &str, path: &str) -> Result<(Vec<serde_json::Value>, usize)> {
    let page = get_json(esplora_url, path)?;
    let txs = page.as_array().cloned().ok_or_else(|| anyhow!("the explorer's history is not a list"))?;
    let mut unconfirmed = 0usize;
    for tx in &txs {
        if tx.get("txid").and_then(|t| t.as_str()).is_none() {
            return Err(anyhow!("a transaction in the history with no id"));
        }
        if block_height_of(tx)?.is_none() {
            unconfirmed += 1;
        }
    }
    Ok((txs, unconfirmed))
}

/// The explorer's origin from its Esplora API base: trailing slashes and a trailing `/api` path
/// segment stripped (`https://sequentiatestnet.com/api` -> `https://sequentiatestnet.com`).
pub fn explorer_origin(esplora_url: &str) -> &str {
    let trimmed = esplora_url.trim_end_matches('/');
    trimmed.strip_suffix("/api").unwrap_or(trimmed).trim_end_matches('/')
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct DelegationAnswer {
    signer: Option<Vec<u8>>,
    tip_height: u32,
    tip_hash: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum DelegationRoute {
    Answered(DelegationAnswer),
    /// The explorer does not serve `/delegation/<controller>` (404 or 405).
    Absent,
}

fn is_lower_hex64(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn chain_tip_snapshot(esplora_url: &str) -> Result<(String, u32)> {
    let tip_hash = get_text(esplora_url, "blocks/tip/hash")?;
    if !is_lower_hex64(&tip_hash) {
        return Err(anyhow!("the explorer's tip hash is invalid"));
    }
    let tip_height = get_text(esplora_url, "blocks/tip/height")?
        .parse::<u32>()
        .map_err(|_| anyhow!("the explorer's tip height is not a number"))?;
    Ok((tip_hash, tip_height))
}

fn parse_delegation_answer(v: &serde_json::Value, controller_hex: &str) -> Result<DelegationAnswer> {
    let obj = v.as_object().ok_or_else(|| anyhow!("the explorer's delegation answer is not an object"))?;
    if obj.get("controller").and_then(|c| c.as_str()) != Some(controller_hex) {
        return Err(anyhow!("the explorer's delegation answer is not for {controller_hex}"));
    }
    let tip = obj
        .get("tip")
        .and_then(|t| t.as_object())
        .ok_or_else(|| anyhow!("the explorer's delegation answer has no tip"))?;
    let tip_height = tip
        .get("height")
        .and_then(|h| h.as_u64())
        .and_then(|h| u32::try_from(h).ok())
        .ok_or_else(|| anyhow!("the explorer's delegation answer has no tip height"))?;
    let tip_hash = tip
        .get("hash")
        .and_then(|h| h.as_str())
        .filter(|h| is_lower_hex64(h))
        .ok_or_else(|| anyhow!("the explorer's delegation answer has no tip hash"))?
        .to_string();
    if let Some(age) = obj.get("age_s") {
        if age.as_u64().is_none() {
            return Err(anyhow!("the explorer's delegation answer has an unreadable age"));
        }
    }
    let signer = match obj.get("signer") {
        Some(serde_json::Value::Null) => None,
        Some(serde_json::Value::String(s)) => {
            if s.len() != 66
                || !(s.starts_with("02") || s.starts_with("03"))
                || !s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
            {
                return Err(anyhow!("the explorer's delegation answer has an invalid signer key"));
            }
            let bytes = lwk_wollet::sequentia_delegation::delegation_pubkey_from_hex(s, "signer")
                .map_err(|e| anyhow!("{e:?}"))?;
            Some(bytes)
        }
        _ => return Err(anyhow!("the explorer's delegation answer has no signer field")),
    };
    Ok(DelegationAnswer { signer, tip_height, tip_hash })
}

fn delegation_at_origin(esplora_url: &str, controller: &[u8]) -> Result<DelegationRoute> {
    if controller.len() != 33 || (controller[0] != 0x02 && controller[0] != 0x03) {
        return Err(anyhow!("controller must be a 33-byte compressed public key"));
    }
    let controller_hex = tohex(controller);
    let url = format!("{}/delegation/{controller_hex}", explorer_origin(esplora_url));
    let mut req = client(30)?.get(&url);
    if let Some(auth) = crate::auth_header() {
        req = req.header("Authorization", auth);
    }
    let resp = req.send().map_err(|e| anyhow!("{e:?}"))?;
    match resp.status().as_u16() {
        404 | 405 => Ok(DelegationRoute::Absent),
        200 => {
            let v: serde_json::Value = resp.json().map_err(|e| anyhow!("{e:?}"))?;
            Ok(DelegationRoute::Answered(parse_delegation_answer(&v, &controller_hex)?))
        }
        code => Err(anyhow!("explorer /delegation returned {code}")),
    }
}

/// Follow a waiting record forward along any unconfirmed moves spending it in the mempool: returns
/// the unspent waiting record at the tip of that chain, or `None` when a block or an unconfirmed
/// leave has spent it.
fn unspent_waiting_tip(
    esplora_url: &str,
    controller: &[u8],
    start: DelegationRecord,
) -> Result<Option<DelegationRecord>> {
    let mut cur = start;
    let mut visited = std::collections::HashSet::new();
    visited.insert((cur.txid.clone(), cur.vout));
    for _ in 0..MEMBERSHIP_HOPS {
        let Some(spender) = spender_of(esplora_url, &cur.txid, cur.vout)? else {
            return Ok(Some(cur));
        };
        let Some(stx) = tx_json(esplora_url, &spender)? else {
            return Err(anyhow!(
                "the explorer named spender {spender} for {}:{} but cannot serve it",
                cur.txid,
                cur.vout
            ));
        };
        if !spends(&stx, &cur.txid, cur.vout) {
            return Err(anyhow!(
                "the transaction named as the spender does not spend {}:{}",
                cur.txid,
                cur.vout
            ));
        }
        if block_height_of(&stx)?.is_some() {
            return Ok(None);
        }
        match records_in_tx(&stx, controller).into_iter().map(|(_, r)| r).next() {
            Some(next) => {
                if !visited.insert((next.txid.clone(), next.vout)) {
                    return Err(anyhow!("the explorer's spend chain loops at {}:{}", next.txid, next.vout));
                }
                cur = next;
            }
            None => return Ok(None),
        }
    }
    Err(refusal(HISTORY_TOO_LONG))
}

/// Scan the staking address's confirmed history newest first down to `min_height` (inclusive;
/// `None`: the whole history), checking every join at the same block height before stopping on an
/// ended membership, and corroborating page anchors and the pre-page-1 chain tip snapshot across
/// page boundaries before every multi-page return.
fn scan_key_history_for_live(
    esplora_url: &str,
    controller: &[u8],
    hash: &str,
    first_page: Vec<serde_json::Value>,
    min_height: Option<u32>,
    tip_before: (String, u32),
) -> Result<Option<(DelegationRecord, Option<MempoolSpend>)>> {
    let mut page = first_page;
    let mut pages = 1usize;
    let mut ended_height: Option<u32> = None;
    let mut prev_anchor: Option<(String, u32, Option<String>)> = None;

    let verify_paging = |prev_anchor: &Option<(String, u32, Option<String>)>| -> Result<()> {
        if let Some((anchor_txid, anchor_h, anchor_hash)) = prev_anchor {
            let ltx = tx_json(esplora_url, anchor_txid)?
                .ok_or_else(|| anyhow!("history page anchor {anchor_txid} vanished"))?;
            if block_height_of(&ltx)? != Some(*anchor_h) {
                return Err(anyhow!("history page anchor {anchor_txid} moved out of its block"));
            }
            if let Some(expected_hash) = anchor_hash.as_deref() {
                if ltx.pointer("/status/block_hash").and_then(|h| h.as_str()) != Some(expected_hash) {
                    return Err(anyhow!("history page anchor {anchor_txid} changed block"));
                }
            }
        }
        let (hash_now, height_now) = chain_tip_snapshot(esplora_url)?;
        if hash_now != tip_before.0 || height_now != tip_before.1 {
            return Err(anyhow!("the chain tip changed across history pages"));
        }
        Ok(())
    };

    loop {
        let mut last_confirmed: Option<(String, u32, Option<String>)> = None;
        let mut confirmed = 0usize;
        let mut stop_cleanly = false;
        for tx in &page {
            let Some(tx_h) = block_height_of(tx)? else {
                continue;
            };
            confirmed += 1;
            let tid = tx.get("txid").and_then(|t| t.as_str()).map(str::to_string).unwrap_or_default();
            let bhash = tx.pointer("/status/block_hash").and_then(|h| h.as_str()).map(str::to_string);
            last_confirmed = Some((tid, tx_h, bhash));
            if min_height.is_some_and(|mh| tx_h < mh) || ended_height.is_some_and(|eh| tx_h < eh) {
                stop_cleanly = true;
                break;
            }
            for (_, join) in records_in_tx(tx, controller) {
                match membership_from(esplora_url, controller, &join)? {
                    Membership::InForce(r, s) => {
                        if pages > 1 {
                            verify_paging(&prev_anchor)?;
                        }
                        return Ok(Some((r, s)));
                    }
                    Membership::Ended(_) => {
                        ended_height = Some(ended_height.map_or(tx_h, |eh| eh.max(tx_h)));
                    }
                    Membership::NotInABlock => {
                        return Err(anyhow!("the explorer's history and its transaction disagree"));
                    }
                }
            }
        }
        if stop_cleanly || confirmed < 25 {
            if pages > 1 {
                verify_paging(&prev_anchor)?;
            }
            return Ok(None);
        }
        if pages >= KEY_HISTORY_PAGES {
            return Err(refusal(HISTORY_TOO_LONG));
        }
        let anchor = last_confirmed.ok_or_else(|| anyhow!("a history page with no transaction in a block"))?;
        let (next_page, _) = raw_history_page(esplora_url, &format!("scripthash/{hash}/txs/chain/{}", anchor.0))?;
        prev_anchor = Some(anchor);
        page = next_page;
        pages += 1;
    }
}

/// What was found of `controller`: the record in force and a move or a leave of it waiting; every
/// record of this key waiting in the mempool, as the explorer lists them.
struct Found {
    live: Option<(DelegationRecord, Option<MempoolSpend>)>,
    waiting: Vec<DelegationRecord>,
}

/// Where `controller` stands:
///
/// - **Primary lookup (`GET /delegation/<controller>` at [`explorer_origin`]):** asks the explorer
///   which signer holds `controller`'s confirmed delegation record, then verifies that record on
///   the chain at `sequentia_delegation_script(controller, signer)` via `/scripthash/:h/utxo` (and
///   `/scripthash/:h/txs` when an unconfirmed move or leave hides the confirmed UTXO or the
///   delegation snapshot lags a recent block), followed forward along [`membership_from`].
///   Stranger dust or long payout history at the staking address never blocks reading or leaving a
///   live membership.
/// - **Fallback (`404` / `405`):** when the explorer does not serve `/delegation/<controller>`,
///   checks `known`, `probe_signers`, `history`, and finally the staking address's confirmed
///   history newest first (capped at [`KEY_HISTORY_PAGES`]).
///
/// Any `5xx`, malformed answer, disagreement between explorer endpoints, or cap reached is an
/// error, never "in no pool".
fn find_where_it_stands(
    esplora_url: &str,
    controller: &[u8],
    known: Option<(String, u32)>,
    history: Vec<(Option<u32>, DelegationRecord)>,
    probe_signers: Vec<String>,
    need_waiting: bool,
) -> Result<Found> {
    let mut waiting: Vec<DelegationRecord> = vec![];
    let note_waiting = |r: DelegationRecord, waiting: &mut Vec<DelegationRecord>| {
        if !waiting.iter().any(|w| w.txid == r.txid && w.vout == r.vout) {
            waiting.push(r);
        }
    };
    let mut own: Vec<(u32, DelegationRecord)> = vec![];
    for (h, r) in history {
        match h {
            Some(h) => own.push((h, r)),
            None => note_waiting(r, &mut waiting),
        }
    }
    own.sort_by_key(|(h, _)| std::cmp::Reverse(*h));

    let mut live: Option<(DelegationRecord, Option<MempoolSpend>)> = None;
    let mut tried: Vec<(String, u32)> = vec![];
    let follow = |start: &DelegationRecord, tried: &mut Vec<(String, u32)>| -> Result<Option<Membership>> {
        let key = (start.txid.clone(), start.vout);
        if tried.contains(&key) {
            return Ok(None);
        }
        tried.push(key);
        membership_from(esplora_url, controller, start).map(Some)
    };

    let p2wpkh_hash = scripthash(&p2wpkh_script_pubkey(controller));
    let mut p2wpkh_page: Option<(Vec<serde_json::Value>, usize)> = None;
    let load_p2wpkh_first = |cache: &mut Option<(Vec<serde_json::Value>, usize)>,
                             waiting: &mut Vec<DelegationRecord>|
     -> Result<(Vec<serde_json::Value>, usize)> {
        if let Some(cached) = cache.clone() {
            return Ok(cached);
        }
        let fetched = raw_history_page(esplora_url, &format!("scripthash/{p2wpkh_hash}/txs"))?;
        for tx in &fetched.0 {
            if block_height_of(tx)?.is_none() {
                for (_, r) in records_in_tx(tx, controller) {
                    note_waiting(r, waiting);
                }
            }
        }
        *cache = Some(fetched.clone());
        Ok(fetched)
    };

    match delegation_at_origin(esplora_url, controller)? {
        DelegationRoute::Answered(ans) => match ans.signer {
            Some(signer) => {
                let signer_hex = tohex(&signer);
                let script = sequentia_delegation_script(controller, &signer);
                let sh = scripthash(&script);
                let mut ended_at: Option<u32> = None;
                for (txid, vout, value, height) in scripthash_utxos(esplora_url, &sh)? {
                    let rec = DelegationRecord {
                        txid: txid.clone(),
                        vout,
                        value,
                        signer: signer_hex.clone(),
                        confirmed: height.is_some(),
                    };
                    if height.is_some() {
                        match follow(&rec, &mut tried)? {
                            Some(Membership::InForce(r, s)) => {
                                live = Some((r, s));
                                break;
                            }
                            Some(Membership::Ended(eh)) => {
                                ended_at = Some(ended_at.map_or(eh, |prev| prev.max(eh)));
                            }
                            Some(Membership::NotInABlock) => {
                                return Err(anyhow!("the explorer's coin list and its transaction disagree"));
                            }
                            None => {}
                        }
                    } else {
                        note_waiting(rec, &mut waiting);
                    }
                }
                if live.is_none() && ended_at.is_none() {
                    let (txs, _) = raw_history_page(esplora_url, &format!("scripthash/{sh}/txs"))?;
                    let mut top_ended_h: Option<u32> = None;
                    'script_txs: for tx in &txs {
                        match block_height_of(tx)? {
                            None => {
                                for (_, r) in records_in_tx(tx, controller) {
                                    note_waiting(r, &mut waiting);
                                }
                            }
                            Some(tx_h) => {
                                if top_ended_h.is_some_and(|th| tx_h < th) {
                                    break 'script_txs;
                                }
                                for (_, r) in records_in_tx(tx, controller) {
                                    match follow(&r, &mut tried)? {
                                        Some(Membership::InForce(rec, sp)) => {
                                            live = Some((rec, sp));
                                            break 'script_txs;
                                        }
                                        Some(Membership::Ended(eh)) => {
                                            ended_at = Some(ended_at.map_or(eh, |prev| prev.max(eh)));
                                            top_ended_h = Some(top_ended_h.map_or(tx_h, |th| th.max(tx_h)));
                                        }
                                        Some(Membership::NotInABlock) => {
                                            return Err(anyhow!("the explorer's history and its transaction disagree"));
                                        }
                                        None => {}
                                    }
                                }
                            }
                        }
                    }
                }
                if live.is_none() {
                    // Only valid when the membership genuinely confirmed-ended after `ans.tip_height`
                    // (a Leave mined in the `/delegation` cache window) on the same chain.
                    let Some(eh) = ended_at.filter(|eh| *eh > ans.tip_height) else {
                        return Err(anyhow!(
                            "the explorer's delegation map and its index disagree at block {}",
                            ans.tip_height
                        ));
                    };
                    if block_hash_at(esplora_url, ans.tip_height).ok().as_deref() != Some(ans.tip_hash.as_str()) {
                        return Err(anyhow!("the explorer's delegation map names a replaced block"));
                    }
                    if let Some((txid, vout)) = known {
                        let hint = DelegationRecord { txid, vout, value: 0, signer: String::new(), confirmed: false };
                        if let Some(Membership::InForce(r, s)) = follow(&hint, &mut tried)? {
                            live = Some((r, s));
                        }
                    }
                    if live.is_none() {
                        for (h, candidate) in &own {
                            if *h < eh {
                                break;
                            }
                            if let Some(Membership::InForce(r, s)) = follow(candidate, &mut tried)? {
                                live = Some((r, s));
                                break;
                            }
                        }
                    }
                    if live.is_none() {
                        let tip_before = chain_tip_snapshot(esplora_url)?;
                        let (first_txs, unconfirmed) = load_p2wpkh_first(&mut p2wpkh_page, &mut waiting)?;
                        live = scan_key_history_for_live(
                            esplora_url,
                            controller,
                            &p2wpkh_hash,
                            first_txs,
                            Some(eh),
                            tip_before,
                        )?;
                        if live.is_none() && unconfirmed >= 50 {
                            return Err(anyhow!("the staking address has too many transactions waiting to read them all"));
                        }
                    } else if need_waiting {
                        let _ = load_p2wpkh_first(&mut p2wpkh_page, &mut waiting);
                    }
                } else if need_waiting {
                    // Live record verified: read waiting joins on a best-effort basis without
                    // letting an unavailable/malformed page or 50+ unconfirmed dust txs block Move or Leave.
                    let _ = load_p2wpkh_first(&mut p2wpkh_page, &mut waiting);
                }
            }
            None => {
                if block_hash_at(esplora_url, ans.tip_height).ok().as_deref() != Some(ans.tip_hash.as_str()) {
                    return Err(anyhow!("the explorer's delegation map names a replaced block"));
                }
                if let Some((txid, vout)) = known {
                    let hint = DelegationRecord { txid, vout, value: 0, signer: String::new(), confirmed: false };
                    if let Some(Membership::InForce(r, s)) = follow(&hint, &mut tried)? {
                        live = Some((r, s));
                    }
                }
                if live.is_none() {
                    for (h, candidate) in &own {
                        if *h <= ans.tip_height {
                            break;
                        }
                        if let Some(Membership::InForce(r, s)) = follow(candidate, &mut tried)? {
                            live = Some((r, s));
                            break;
                        }
                    }
                }
                if live.is_none() {
                    let tip_before = chain_tip_snapshot(esplora_url)?;
                    let (first_txs, unconfirmed) = load_p2wpkh_first(&mut p2wpkh_page, &mut waiting)?;
                    live = scan_key_history_for_live(
                        esplora_url,
                        controller,
                        &p2wpkh_hash,
                        first_txs,
                        Some(ans.tip_height.saturating_add(1)),
                        tip_before,
                    )?;
                    if live.is_none() && unconfirmed >= 50 {
                        return Err(anyhow!("the staking address has too many transactions waiting to read them all"));
                    }
                } else if need_waiting {
                    let _ = load_p2wpkh_first(&mut p2wpkh_page, &mut waiting);
                }
            }
        },
        DelegationRoute::Absent => {
            // 1. The record this device last read in force.
            if let Some((txid, vout)) = known {
                let hint = DelegationRecord { txid, vout, value: 0, signer: String::new(), confirmed: false };
                if let Some(Membership::InForce(r, s)) = follow(&hint, &mut tried)? {
                    live = Some((r, s));
                }
            }
            // 2. The probes.
            if live.is_none() {
                'probes: for signer_hex in &probe_signers {
                    let Ok(signer) = lwk_wollet::sequentia_delegation::delegation_pubkey_from_hex(signer_hex, "signer") else {
                        continue;
                    };
                    let script = sequentia_delegation_script(controller, &signer);
                    for (txid, vout, value, height) in scripthash_utxos(esplora_url, &scripthash(&script))? {
                        let rec = DelegationRecord {
                            txid: txid.clone(),
                            vout,
                            value,
                            signer: signer_hex.clone(),
                            confirmed: height.is_some(),
                        };
                        let starts = if height.is_some() {
                            vec![rec]
                        } else {
                            let tx = tx_json(esplora_url, &txid)?
                                .ok_or_else(|| anyhow!("a waiting record the explorer does not hold"))?;
                            note_waiting(rec, &mut waiting);
                            records_spent_by(&tx, controller)
                        };
                        for start in starts {
                            if let Some(Membership::InForce(r, s)) = follow(&start, &mut tried)? {
                                live = Some((r, s));
                                break 'probes;
                            }
                        }
                    }
                }
            }
            // 3. The newest record(s) in a block in the wallet's own transactions.
            if live.is_none() {
                if let Some((top_h, _)) = own.first() {
                    let top_h = *top_h;
                    for (h, candidate) in &own {
                        if *h < top_h {
                            break;
                        }
                        if let Some(Membership::InForce(r, s)) = follow(candidate, &mut tried)? {
                            live = Some((r, s));
                            break;
                        }
                    }
                }
            }
            // 4. The staking address's history: first page for waiting joins, and when `live` is
            // still unknown, the full confirmed history newest first.
            if live.is_none() {
                let tip_before = chain_tip_snapshot(esplora_url)?;
                let (first_txs, unconfirmed) = load_p2wpkh_first(&mut p2wpkh_page, &mut waiting)?;
                live = scan_key_history_for_live(
                    esplora_url,
                    controller,
                    &p2wpkh_hash,
                    first_txs,
                    None,
                    tip_before,
                )?;
                if live.is_none() && unconfirmed >= 50 {
                    return Err(anyhow!("the staking address has too many transactions waiting to read them all"));
                }
            } else if need_waiting {
                let _ = load_p2wpkh_first(&mut p2wpkh_page, &mut waiting);
            }
        }
    }

    if !need_waiting {
        return Ok(Found { live, waiting: vec![] });
    }
    // A record waiting is still waiting only while nothing spends it (following unconfirmed moves).
    let mut still: Vec<DelegationRecord> = vec![];
    for r in waiting {
        if live.as_ref().is_some_and(|(l, _)| l.txid == r.txid && l.vout == r.vout) {
            continue;
        }
        if let Some(tip_rec) = unspent_waiting_tip(esplora_url, controller, r)? {
            if !live.as_ref().is_some_and(|(l, _)| l.txid == tip_rec.txid && l.vout == tip_rec.vout)
                && !still.iter().any(|w| w.txid == tip_rec.txid && w.vout == tip_rec.vout)
            {
                still.push(tip_rec);
            }
        }
    }
    Ok(Found { live, waiting: still })
}

/// This wallet's record in force, or `None`: the record of this key that is in a block and whose
/// coin no block has spent (the chain allows one), read as [`find_where_it_stands`] says. A record
/// in the mempool is never in force and never the one a move or a leave spends; a record in force
/// whose coin a move or a leave spends in the mempool is still in force (row 2).
pub fn find_delegation_from(
    esplora_url: &str,
    controller: &[u8],
    history: Vec<(Option<u32>, DelegationRecord)>,
    probe_signers: Vec<String>,
) -> Result<Option<DelegationRecord>> {
    record_in_force(esplora_url, controller, None, history, probe_signers)
}

/// [`find_delegation_from`] with `known`, the record this device last read in force, as a hint.
pub fn record_in_force(
    esplora_url: &str,
    controller: &[u8],
    known: Option<(String, u32)>,
    history: Vec<(Option<u32>, DelegationRecord)>,
    probe_signers: Vec<String>,
) -> Result<Option<DelegationRecord>> {
    Ok(find_where_it_stands(esplora_url, controller, known, history, probe_signers, false)?
        .live
        .map(|(r, _)| r))
}

/// A record of this key waiting for the network: its transaction, its pool, the expiry signed
/// into its statement (`None`: it carries none, as a record made by an earlier wallet version),
/// and whether it moves an existing membership (it spends a record) or joins (it spends a coin of
/// the staking address).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WaitingRecord {
    pub txid: String,
    pub signer: String,
    pub expiry: Option<u32>,
    pub moves: bool,
    /// What the record holds: the Sequence token counted at the staking key while it waits.
    pub vout: u32,
    pub value: u64,
}

/// Where this key stands with pools, read from the chain and the mempool, never from storage:
/// `live`, the mined record in force (in a pool); `waiting`, the step shown as waiting (a move of
/// the record in force before anything else, else the newest join waiting); `joins`, every join of
/// this key waiting in the mempool; `leaving`, a leave of the record in force waiting; the
/// explorer's tip. A lookup that does not answer is an error, never "in no pool".
#[derive(Debug, Clone)]
pub struct StakingRead {
    pub live: Option<DelegationRecord>,
    pub waiting: Option<WaitingRecord>,
    pub joins: Vec<WaitingRecord>,
    pub leaving: Option<String>,
    pub tip: u32,
}

/// [`StakingRead`] for `controller` ([`find_where_it_stands`]), `known` the record this device last
/// read in force.
pub fn read_staking(
    esplora_url: &str,
    controller: &[u8],
    known: Option<(String, u32)>,
    history: Vec<(Option<u32>, DelegationRecord)>,
    probe_signers: Vec<String>,
) -> Result<StakingRead> {
    let tip = tip_height(esplora_url);
    if tip == 0 {
        return Err(anyhow!("could not read the chain's tip"));
    }
    let found = find_where_it_stands(esplora_url, controller, known, history, probe_signers, true)?;
    let (live, spend) = match found.live {
        Some((r, s)) => (Some(r), s),
        None => (None, None),
    };
    // A move or a leave of the record in force, waiting, is found first (row 2), never dropped.
    let mut waiting = None;
    let mut leaving = None;
    if let Some(s) = &spend {
        match &s.record {
            Some(r) => waiting = Some(waiting_of(esplora_url, controller, r)?),
            None => leaving = Some(s.txid.clone()),
        }
    }
    let mut joins = vec![];
    for r in &found.waiting {
        if spend.as_ref().is_some_and(|s| s.txid == r.txid) {
            continue;
        }
        let w = waiting_of(esplora_url, controller, r)?;
        if !w.moves {
            joins.push(w);
        } else if waiting.is_none() && leaving.is_none() && live.is_none() {
            // A move of a record this reading does not hold in force (another device's, on a record
            // a block has since replaced): still a step of this key waiting when no record is in force.
            waiting = Some(w);
        }
    }
    if waiting.is_none() && leaving.is_none() {
        waiting = joins.first().cloned();
    }
    Ok(StakingRead { live, waiting, joins, leaving, tip })
}

/// A waiting record as the wallet shows it, read from its own transaction, which must hold this
/// key's record at that output.
fn waiting_of(esplora_url: &str, controller: &[u8], r: &DelegationRecord) -> Result<WaitingRecord> {
    let tx = tx_json(esplora_url, &r.txid)?.ok_or_else(|| anyhow!("a waiting record the explorer does not hold"))?;
    if !records_in_tx(&tx, controller).iter().any(|(_, x)| x.vout == r.vout) {
        return Err(anyhow!("{}:{} is not a record of this key", r.txid, r.vout));
    }
    let script_at = |o: &serde_json::Value| {
        o.get("scriptpubkey")
            .and_then(|v| v.as_str())
            .and_then(|h| Vec::<u8>::from_hex(h).ok())
            .map(Script::from)
    };
    let expiry = tx
        .get("vout")
        .and_then(|v| v.as_array())
        .into_iter()
        .flatten()
        .filter_map(script_at)
        .find_map(|spk| {
            lwk_wollet::parse_record_statement(&spk)
                .and_then(|(vout, exp, _)| (vout == r.vout).then_some(exp))
        });
    // Whether it spends a record: every input's previous output must be readable to say.
    let ins = tx.get("vin").and_then(|v| v.as_array()).ok_or_else(|| anyhow!("a transaction with no inputs listed"))?;
    let mut moves = false;
    for i in ins {
        let spk = i.get("prevout").and_then(script_at).ok_or_else(|| anyhow!("an input of {} with no previous output", r.txid))?;
        moves |= parse_delegation_script(&spk).is_some_and(|(c, _)| c == controller);
    }
    Ok(WaitingRecord {
        txid: r.txid.clone(),
        signer: r.signer.clone(),
        expiry,
        moves,
        vout: r.vout,
        value: r.value,
    })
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

/// Maximum byte length of `input[0].script_sig` in a delegation record spend: 1 push-length byte,
/// at most 71 bytes of low-S DER ECDSA signature, and 1 sighash-type byte.
const MAX_RECORD_SIG_SCRIPT: usize = 73;

/// Virtual size of a delegation record spend padded to [`MAX_RECORD_SIG_SCRIPT`], so a quote
/// signed with a throwaway key covers a real ECDSA signature 1-2 bytes longer.
fn quoted_spend_vsize(raw_hex: &str) -> Result<u64> {
    let tx = tx_of(raw_hex)?;
    let shortfall = tx
        .input
        .first()
        .map(|i| MAX_RECORD_SIG_SCRIPT.saturating_sub(i.script_sig.len()) as u64)
        .unwrap_or(2 * SIZE_MARGIN);
    Ok(tx.vsize() as u64 + shortfall)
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
    spend_built(chain, rec, controller_secret, rotate_to, reclaim_spk, tip, fee, None, vsize_of)
}

/// What a move (`rotate_to` set) or a leave of `rec` pays, measured on the spend built and signed
/// with a throwaway key, never this wallet's: the figure its review shows. Nothing is signed by the
/// staking key until Confirm ([`build_delegation_spend_paying`]).
pub fn quote_delegation_spend(
    chain: &StakeChain,
    rec: &DelegationRecord,
    rotate_to: Option<Vec<u8>>,
    reclaim_spk: Script,
    tip: u32,
    fee: &StakeFee,
) -> Result<u64> {
    // A fixed key no wallet holds: the spend's shape is the same, its signature length padded to
    // the maximum a real key can produce.
    let throwaway = SecretKey::from_slice(&[0x11; 32]).map_err(|e| anyhow!("{e:?}"))?;
    let (raw, _) = spend_built(chain, rec, &throwaway, rotate_to, reclaim_spk, tip, fee, None, quoted_spend_vsize)?;
    fee_paid(&raw)
}

/// The spend of `rec` signed after Confirm, paying exactly `fee_atoms`, the fee its review showed
/// ([`quote_delegation_spend`]). Refused ([`STEP_CHANGED`]) when that fee no longer clears the
/// network's minimum at `fee`'s rate (the rate now) for the spend's own size, so the review is
/// shown again.
#[allow(clippy::too_many_arguments)]
pub fn build_delegation_spend_paying(
    chain: &StakeChain,
    rec: &DelegationRecord,
    controller_secret: &SecretKey,
    rotate_to: Option<Vec<u8>>,
    reclaim_spk: Script,
    tip: u32,
    fee: &StakeFee,
    fee_atoms: u64,
) -> Result<(String, Txid)> {
    spend_built(chain, rec, controller_secret, rotate_to, reclaim_spk, tip, fee, Some(fee_atoms), vsize_of)
}

#[allow(clippy::too_many_arguments)]
fn spend_built(
    chain: &StakeChain,
    rec: &DelegationRecord,
    controller_secret: &SecretKey,
    rotate_to: Option<Vec<u8>>,
    reclaim_spk: Script,
    tip: u32,
    fee: &StakeFee,
    paying: Option<u64>,
    measure: fn(&str) -> Result<u64>,
) -> Result<(String, Txid)> {
    if !rec.confirmed {
        return Err(refusal(
            "Your last pool change has not been confirmed yet. Try again once it has.",
        ));
    }
    let current_signer =
        lwk_wollet::sequentia_delegation::delegation_pubkey_from_hex(&rec.signer, "current signer")
            .map_err(|e| anyhow!("{e:?}"))?;
    let signing = chain.signing_after(tip)?;
    let expiry_height = chain.statement_expiry(tip)?;
    let record_txid = delegation_txid_from_hex(&rec.txid).map_err(|e| anyhow!("{e:?}"))?;
    // Checked before the staking key signs anything, against the shared sizes:
    // a move must leave a record that can pay for its own next step; a leave
    // must leave the dust floor and pay at least the network's minimum.
    let costs = pool_costs(fee);
    let plan = |fee_atoms: u64| {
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
    };
    if let Some(fee_atoms) = paying {
        // The fee its review showed, exactly: affordable as before, and still clearing the rate now.
        if rotate_to.is_some() {
            if rec.value.saturating_sub(fee_atoms) < costs.least_record() {
                return Err(refusal(MOVE_UNAFFORDABLE));
            }
        } else if rec.value.saturating_sub(least_back(fee.sequence_rate)) < fee_atoms {
            return Err(refusal(LEAVE_UNAFFORDABLE));
        }
        let (raw, id) = plan(fee_atoms)?;
        // Below the network's minimum at the rate now: the review is shown again. A rate that
        // moved within that changes nothing.
        fee_holds(fee_atoms, vsize_of(&raw)?, fee.sequence_rate)?;
        return Ok((raw, id));
    }
    if rotate_to.is_some() {
        if rec.value < costs.move_ + costs.least_record() {
            return Err(refusal(MOVE_UNAFFORDABLE));
        }
        return settle_fee_with(fee, costs.move_, measure, |fee_atoms| {
            if rec.value.saturating_sub(fee_atoms) < costs.least_record() {
                return Err(refusal(MOVE_UNAFFORDABLE));
            }
            plan(fee_atoms)
        });
    }
    leave_settled(rec.value, fee, &costs, measure, plan)
}

/// A leave's fee: the wallet's rate on the leave's own size when the record
/// holds that and what must come back besides ([`least_back`]); otherwise all
/// it holds above that, as long as that pays the network's minimum on the
/// leave's own size.
/// Refused before anything is built below the minimum at the shared size, and
/// after building when the built leave is larger than that.
fn leave_settled(
    record: u64,
    fee: &StakeFee,
    costs: &PoolCosts,
    measure: fn(&str) -> Result<u64>,
    mut build: impl FnMut(u64) -> Result<(String, Txid)>,
) -> Result<(String, Txid)> {
    let floor = StakeFee {
        reference_kvb: NETWORK_FLOOR_KVB,
        sequence_rate: fee.sequence_rate,
    };
    // The most the fee may take: what comes back must still be relayable.
    let cap = record.saturating_sub(least_back(fee.sequence_rate));
    if cap < costs.floor_leave {
        return Err(refusal(LEAVE_UNAFFORDABLE));
    }
    let mut fee_atoms = costs.leave.min(cap);
    for _ in 0..3 {
        let (raw, id) = build(fee_atoms)?;
        let vsize = measure(&raw)?;
        if cap < floor.atoms(vsize) {
            return Err(refusal(LEAVE_UNAFFORDABLE));
        }
        let target = fee.atoms(vsize).min(cap).max(floor.atoms(vsize));
        if fee_atoms >= target {
            return Ok((raw, id));
        }
        fee_atoms = fee.atoms(vsize + SIZE_MARGIN).min(cap).max(floor.atoms(vsize));
    }
    Err(anyhow!("could not settle this transaction's fee against its size"))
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
    mut build: impl FnMut(u32, StakeRecordSigning) -> Result<(String, Txid)>,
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
    fee: &StakeFee,
) -> Result<(String, Txid)> {
    if stake.phase != StakePhase::Unbondable {
        return Err(refusal("This stake cannot be taken back yet."));
    }
    let cap = lwk_wollet::sequentia_stake_records::unbond_fee_cap(stake.value);
    signed_for_next_block(chain, esplora_url, |tip, signing| {
        sized_to_fee(fee, |fee_atoms| {
            if fee_atoms > cap {
                return Err(refusal(
                    "At today's network fees, taking this stake back would cost more than the network allows \
                     (1% of the stake). Try again once fees are lower.",
                ));
            }
            build_unbond_tx(&UnbondPlan {
                stakes: vec![StakeOutput {
                    txid: stake.txid,
                    vout: stake.vout,
                    value: stake.value,
                    script_pubkey: stake.script.clone(),
                }],
                asset: chain.asset(),
                staker_secret: *staker_secret,
                fee_atoms,
                locktime: tip,
                signing,
            })
            .map_err(|e| anyhow!("{e:?}"))
        })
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
    fee: &StakeFee,
) -> Result<(String, Txid)> {
    if unbonding.phase != StakePhase::Claimable {
        return Err(refusal("This stake is not ready to return to your wallet yet."));
    }
    signed_for_next_block(chain, esplora_url, |tip, signing| {
        sized_to_fee(fee, |fee_atoms| build_unbond_claim_tx(&UnbondClaimPlan {
            unbonding: vec![UnbondingOutput {
                txid: unbonding.txid,
                vout: unbonding.vout,
                value: unbonding.value,
            }],
            asset: chain.asset(),
            staker_secret: *staker_secret,
            destination: destination.clone(),
            fee_atoms,
            dust_floor: DUST_FLOOR,
            locktime: tip,
            signing,
        })
        .map_err(|e| anyhow!("{e:?}")))
    })
}

/// Broadcast a raw transaction through the explorer. Returns its txid.
/// How a step's transaction fared when sent: taken (its id), refused by the network in its own
/// words (nothing of it is out), or not known (the answer was lost: it may be out).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Sending {
    Sent(String),
    Refused(String),
    NotKnown(String),
}

/// Send a step's transaction through the explorer, telling a refusal (the explorer answered, not
/// 2xx, with the node's reason, a 4xx) from an answer that never came or a 5xx, after which the
/// transaction may be out. A transaction the explorer then holds is taken.
pub fn send_step(esplora_url: &str, tx_hex: &str, txid: &Txid) -> Sending {
    let url = format!("{}/tx", esplora_url.trim_end_matches('/'));
    let answer = client(30).and_then(|c| {
        let mut req = c.post(&url).body(tx_hex.to_string());
        if let Some(auth) = crate::auth_header() {
            req = req.header("Authorization", auth);
        }
        req.send().map_err(|e| anyhow!("{e:?}"))
    });
    let held = || matches!(tx_status(esplora_url, &txid.to_string()), Ok((true, _)));
    match answer {
        Ok(r) if r.status().is_success() => {
            let id = r.text().unwrap_or_default().trim().to_string();
            if id == txid.to_string() || held() {
                Sending::Sent(txid.to_string())
            } else {
                Sending::NotKnown(format!("the explorer answered {id}"))
            }
        }
        Ok(r) if r.status().is_client_error() => {
            let why = r.text().unwrap_or_default();
            if held() {
                return Sending::Sent(txid.to_string());
            }
            match answer_class(&why) {
                StepOutcome::Accepted => Sending::Sent(txid.to_string()),
                StepOutcome::Refused => Sending::Refused(why),
                _ => Sending::NotKnown(format!("the explorer answered: {}", why.trim())),
            }
        }
        Ok(r) => {
            if held() { Sending::Sent(txid.to_string()) } else { Sending::NotKnown(format!("the explorer answered {}", r.status())) }
        }
        Err(e) => {
            if held() { Sending::Sent(txid.to_string()) } else { Sending::NotKnown(e.to_string()) }
        }
    }
}

pub fn broadcast(esplora_url: &str, tx_hex: &str) -> Result<String> {
    lwk_wollet::btc::xchain::blocking::seq_broadcast(esplora_url, tx_hex)
        .map_err(|e| anyhow!("{e:?}"))
}

/// Whether the explorer knows transaction `txid` (in a block or its mempool), and if so whether it
/// is mined: (known, mined). Read from `/tx/:txid`, which answers 404 for a transaction it does
/// not hold; `/tx/:txid/status` cannot tell, as it answers "unconfirmed" for any txid at all. Any
/// answer but 200 or 404 is an error.
pub fn tx_status(esplora_url: &str, txid: &str) -> Result<(bool, bool)> {
    let resp = get(esplora_url, &format!("tx/{txid}"), 30)?;
    if resp.status().as_u16() == 404 {
        return Ok((false, false));
    }
    if !resp.status().is_success() {
        return Err(anyhow!("esplora /tx/{txid} returned {}", resp.status()));
    }
    let v: serde_json::Value = resp.json().map_err(|e| anyhow!("{e:?}"))?;
    let confirmed = v
        .get("status")
        .and_then(|s| s.get("confirmed"))
        .and_then(|c| c.as_bool())
        .ok_or_else(|| anyhow!("esplora /tx/{txid} gave no status"))?;
    Ok((true, confirmed))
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

fn parse_scripthash_utxos(list: &serde_json::Value) -> Result<Vec<Utxo>> {
    let arr = list
        .as_array()
        .ok_or_else(|| anyhow!("the explorer's coin list is not a list"))?;
    let mut out = Vec::with_capacity(arr.len());
    for u in arr {
        let txid = u
            .get("txid")
            .and_then(|v| v.as_str())
            .filter(|t| is_lower_hex64(t))
            .ok_or_else(|| anyhow!("a coin in the explorer's list has an invalid txid"))?
            .to_string();
        let vout = u
            .get("vout")
            .and_then(|v| v.as_u64())
            .and_then(|v| u32::try_from(v).ok())
            .ok_or_else(|| anyhow!("a coin in the explorer's list has no vout"))?;
        let value = u
            .get("value")
            .and_then(|v| v.as_u64())
            .ok_or_else(|| anyhow!("a coin in the explorer's list has no value"))?;
        let confirmed = u
            .pointer("/status/confirmed")
            .and_then(|v| v.as_bool())
            .ok_or_else(|| anyhow!("a coin in the explorer's list has no confirmed status"))?;
        let height = if confirmed {
            Some(
                u.pointer("/status/block_height")
                    .and_then(|v| v.as_u64())
                    .and_then(|h| u32::try_from(h).ok())
                    .ok_or_else(|| anyhow!("a confirmed coin in the explorer's list has no block height"))?,
            )
        } else {
            None
        };
        out.push((txid, vout, value, height));
    }
    Ok(out)
}

/// Unspent outputs at a scripthash.
fn scripthash_utxos(esplora_url: &str, scripthash: &str) -> Result<Vec<Utxo>> {
    let resp = get(esplora_url, &format!("scripthash/{scripthash}/utxo"), 30)?;
    if !resp.status().is_success() {
        return Err(anyhow!(
            "could not read your pool membership (the explorer answered {})",
            resp.status()
        ));
    }
    let list: serde_json::Value = resp.json().map_err(|e| anyhow!("{e:?}"))?;
    parse_scripthash_utxos(&list)
}

/// Whether an outpoint has been spent, per the explorer.
/// Who spends the coin `txid:vout`, as the explorer has it (in a block or its mempool): `None`
/// while it is unspent, else the spending transaction's id. An answer it cannot read is an error.
pub fn coin_spender(esplora_url: &str, txid: &str, vout: u32) -> Result<Option<String>> {
    let v = get_json(esplora_url, &format!("tx/{txid}/outspend/{vout}"))?;
    match v.get("spent").and_then(|s| s.as_bool()) {
        Some(false) => Ok(None),
        Some(true) => v
            .get("txid")
            .and_then(|t| t.as_str())
            .map(|t| Some(t.to_string()))
            .ok_or_else(|| anyhow!("esplora outspend gave no spender")),
        None => Err(anyhow!("esplora outspend gave no answer")),
    }
}

/// Whether `spender`, the explorer's answer for who spends the coin `coin_txid:vout`, is in a
/// block: its transaction is read, one of its inputs must be that coin, and its status must name a
/// block. `Ok(false)`: it spends the coin and is not in a block, or the explorer no longer holds it.
/// Any other answer failing these is an error (could not read), never an ending.
pub fn spender_in_block(esplora_url: &str, spender: &str, coin_txid: &str, vout: u32) -> Result<bool> {
    let resp = get(esplora_url, &format!("tx/{spender}"), 30)?;
    // An explorer that no longer holds the spender (its block replaced, and it forgot it): in no
    // block.
    if resp.status().as_u16() == 404 {
        return Ok(false);
    }
    if !resp.status().is_success() {
        return Err(anyhow!("esplora /tx/{spender} returned {}", resp.status()));
    }
    let v: serde_json::Value = resp.json().map_err(|e| anyhow!("{e:?}"))?;
    spender_answer_in_block(&v, coin_txid, vout)
}

/// [`spender_in_block`] from the explorer's answer for the spender's transaction.
pub fn spender_answer_in_block(v: &serde_json::Value, coin_txid: &str, vout: u32) -> Result<bool> {
    let spends = v
        .get("vin")
        .and_then(|i| i.as_array())
        .map(|ins| {
            ins.iter().any(|i| {
                i.get("txid").and_then(|t| t.as_str()) == Some(coin_txid)
                    && i.get("vout").and_then(|o| o.as_u64()) == Some(vout as u64)
            })
        })
        .unwrap_or(false);
    if !spends {
        return Err(anyhow!("the transaction named as the spender does not spend {coin_txid}:{vout}"));
    }
    let status = v.get("status").ok_or_else(|| anyhow!("no status"))?;
    match status.get("confirmed").and_then(|c| c.as_bool()) {
        Some(false) => Ok(false),
        Some(true) => {
            let height = status.get("block_height").and_then(|h| h.as_u64());
            let hash = status.get("block_hash").and_then(|h| h.as_str()).filter(|h| h.len() == 64);
            match (height, hash) {
                (Some(_), Some(_)) => Ok(true),
                _ => Err(anyhow!("confirmed, but no block named")),
            }
        }
        None => Err(anyhow!("no status")),
    }
}

/// The coin a transaction spends first (`txid:vout`), as the explorer holds it, or `None` when it
/// does not hold it.
pub fn first_input(esplora_url: &str, txid: &str) -> Result<Option<String>> {
    let Some(hex) = tx_hex(esplora_url, txid)? else { return Ok(None) };
    let tx: Transaction = lwk_wollet::elements::encode::deserialize(&Vec::<u8>::from_hex(&hex).map_err(|e| anyhow!("{e:?}"))?)
        .map_err(|e| anyhow!("{e:?}"))?;
    Ok(tx.input.first().map(|i| format!("{}:{}", i.previous_output.txid, i.previous_output.vout)))
}

/// The most the wallet's speed-up may add to a leave that paid `paid` atoms of the Sequence token,
/// at the node's rate for it (`rate`): the leave ([`LEAVE_VB`]) and a child of
/// [`SPEED_UP_CHILD_VB`] at the speed-up's last rate ([`SPEED_UP_TOP_KVB`] reference atoms per 1000
/// vbytes), less what the leave paid. The leave's review shows it, and the speed-up never pays more.
pub fn leave_speed_up_most(rate: u64, paid: u64) -> u64 {
    if rate == 0 {
        return 0;
    }
    let reference = ((LEAVE_VB + SPEED_UP_CHILD_VB) as u128 * SPEED_UP_TOP_KVB as u128).div_ceil(1000);
    let atoms = (reference * 100_000_000).div_ceil(rate as u128);
    u64::try_from(atoms).unwrap_or(u64::MAX).saturating_sub(paid)
}

/// The size a speed-up child of a leave is priced at, in vbytes.
pub const SPEED_UP_CHILD_VB: u64 = 150;
/// The speed-up's last rate: 2,000 reference atoms per 1000 vbytes, doubled six times.
pub const SPEED_UP_TOP_KVB: u64 = 2_000 << 6;

/// A transaction as the explorer holds it, in hex, or `None` when it does not hold it.
pub fn tx_hex(esplora_url: &str, txid: &str) -> Result<Option<String>> {
    let resp = get(esplora_url, &format!("tx/{txid}/hex"), 30)?;
    if resp.status().as_u16() == 404 {
        return Ok(None);
    }
    if !resp.status().is_success() {
        return Err(anyhow!("esplora /tx/{txid}/hex returned {}", resp.status()));
    }
    Ok(Some(resp.text().map_err(|e| anyhow!("{e:?}"))?.trim().to_string()))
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
        assert!(e.contains("Could not read the chain's current height"), "{e}");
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
        let tip = 200_000;
        let mut old_fee_fails = false;
        for rate in SEQUENCE_RATES {
            for reference in [RELAY_FLOOR_KVB, WALLET_REFERENCE_RATE_KVB] {
                let fee = StakeFee::new(reference, rate).unwrap();
                let costs = pool_costs(&fee);
                let coin = KeyCoin {
                    txid: Txid::from_slice(&[3u8; 32]).unwrap(),
                    vout: 1,
                    value: costs.join_payment(&fee),
                };
                let join = build_join_record(&chain, &coin, &sk, &pool, tip, &fee, &plan_join(&[], &fee));
                let mv = build_delegation_spend(
                    &chain,
                    &record(costs.join_record(), &pool),
                    &sk,
                    Some(other.clone()),
                    Script::new(),
                    tip,
                    &fee,
                );
                for (what, built) in [("join", join), ("move", mv)] {
                    let (raw, _) = built.unwrap_or_else(|e| {
                        panic!("{what} at rate {rate}, {reference}/kvB: {e}")
                    });
                    let vsize = vsize_of(&raw).unwrap();
                    let paid = fee_of(&raw);
                    assert!(
                        clears_floor(paid, rate, vsize),
                        "{what}: {paid} atoms for {vsize} vB at rate {rate} is below the floor"
                    );
                    assert!(paid >= fee.atoms(vsize), "{what}: {paid} below its own rate");
                    // The fee starts at the shared size (a join's at one vbyte
                    // more) and is raised to the measured size plus a vbyte.
                    assert!(
                        paid <= fee.atoms(vsize.max(CREATE_VB) + 2),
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
        for rate in [17_469_477, 100_000_000, 100_000_000_000] {
            let fee = StakeFee::at_node_rate(rate).unwrap();
            let costs = pool_costs(&fee);
            // The join's own payment: the record is exactly what its
            // confirmation said, whichever byte the signature ends on.
            let coin = KeyCoin {
                txid: Txid::from_slice(&[3u8; 32]).unwrap(),
                vout: 1,
                value: costs.join_payment(&fee),
            };
            let (raw, _) = build_join_record(&chain, &coin, &sk, &pool, 9, &fee, &plan_join(&[], &fee))
                .unwrap();
            let tx: Transaction = lwk_wollet::elements::encode::deserialize(
                &Vec::<u8>::from_hex(&raw).unwrap(),
            )
            .unwrap();
            assert_eq!(tx.output.len(), 3, "record, statement, fee: no change");
            let record = tx.output[0].value.explicit().unwrap();
            assert_eq!(record + fee_of(&raw), coin.value, "rate {rate}");
            assert_eq!(record, costs.join_record(), "rate {rate}");
        }
    }

    /// A coin at the staking address funds a join, wholly: the record takes the coin less the
    /// creation's fee and nothing returns as change. The record and the fee are what the plan
    /// said, and the fee covers the built size, from the least coin a join takes to the most.
    #[test]
    fn a_coin_at_the_staking_address_funds_a_join_as_planned() {
        let chain = StakeChain::testnet();
        let sk = SecretKey::from_slice(&[7u8; 32]).unwrap();
        let pool = public_bytes(&SecretKey::from_slice(&[8u8; 32]).unwrap());
        for rate in [13_000_000, 10_000_000, 17_469_477, 100_000_000] {
            let fee = StakeFee::at_node_rate(rate).unwrap();
            let costs = pool_costs(&fee);
            let (least, most) = (costs.least_join_coin(), costs.most_join_coin());
            for value in [least, least + 1, least + 999, costs.join_payment(&fee), most - 1, most] {
                let coin = KeyCoin { txid: Txid::from_slice(&[3u8; 32]).unwrap(), vout: 1, value };
                let shape = plan_join(&[coin.clone()], &fee);
                assert_eq!(shape.coin.as_ref(), Some(&coin), "rate {rate}, coin {value}: the coin is used");
                assert_eq!(shape.payment, 0);
                let (raw, _) = build_join_record(&chain, &coin, &sk, &pool, 9, &fee, &shape)
                    .unwrap_or_else(|e| panic!("rate {rate}, coin {value}: {e}"));
                let tx: Transaction = lwk_wollet::elements::encode::deserialize(&Vec::<u8>::from_hex(&raw).unwrap()).unwrap();
                assert_eq!(tx.output.len(), 3, "rate {rate}, coin {value}: record, statement, fee; no change");
                assert_eq!(value_out(&raw), shape.record);
                assert_eq!(shape.record + shape.fee, coin.value, "the whole coin");
                assert_eq!(fee_of(&raw), shape.fee);
                assert!(fee_of(&raw) >= fee.atoms(vsize_of(&raw).unwrap()), "the fee shown covers the built size");
            }
        }
    }

    /// The join a review shows, by the rule the three wallets share: the smallest coin at the
    /// staking address that makes a membership and is at most twice what a join puts in (plus the
    /// creation's fee), whatever left it there; a payment of exactly a join's amount when none fits,
    /// so a large coin such as a pool's payout is never locked into a record.
    #[test]
    fn a_join_uses_the_smallest_coin_that_makes_a_membership() {
        let fee = StakeFee::new(2_000, 100_000_000).unwrap();
        let costs = pool_costs(&fee);
        let c = |n: u8, value: u64| KeyCoin { txid: Txid::from_slice(&[n; 32]).unwrap(), vout: 0, value };
        let least = costs.least_join_coin();
        let most = costs.most_join_coin();
        assert_eq!((least, most), (100_740, 201_480), "at par: a full join and its fee, and twice that");
        assert_eq!(plan_join(&[c(1, least - 1)], &fee).coin, None, "too small: a payment");
        assert_eq!(plan_join(&[c(1, least - 1)], &fee).payment, costs.join_payment(&fee));
        assert_eq!(plan_join(&[c(1, least)], &fee).coin, Some(c(1, least)));
        assert_eq!(plan_join(&[c(1, most)], &fee).coin, Some(c(1, most)), "at the cap");
        let payout = plan_join(&[c(1, most + 1)], &fee);
        assert_eq!((payout.coin, payout.payment), (None, costs.join_payment(&fee)), "above the cap: never locked in");
        assert_eq!(plan_join(&[c(1, least - 1), c(2, 500_000), c(3, 100_740)], &fee).coin, Some(c(3, 100_740)));
        assert_eq!(plan_join(&[c(2, 5_000_000), c(3, 150_000), c(4, 120_000)], &fee).coin, Some(c(4, 120_000)));
        assert_eq!(plan_join(&[], &fee).coin, None);
    }

    /// A step runs exactly as its review showed or not at all: a coin that no longer holds what
    /// the plan says, or a rate that rose so the fee shown no longer covers the built size, is
    /// refused with nothing built to send.
    #[test]
    fn a_join_runs_as_planned_or_not_at_all() {
        let chain = StakeChain::testnet();
        let sk = SecretKey::from_slice(&[7u8; 32]).unwrap();
        let pool = public_bytes(&SecretKey::from_slice(&[8u8; 32]).unwrap());
        let fee = StakeFee::at_node_rate(17_469_477).unwrap();
        let shape = plan_join(&[], &fee);
        let coin = |value: u64| KeyCoin { txid: Txid::from_slice(&[3u8; 32]).unwrap(), vout: 1, value };
        let changed = format!("{REFUSAL_MARK}{STEP_CHANGED}");
        let e = build_join_record(&chain, &coin(shape.payment - 1), &sk, &pool, 9, &fee, &shape).unwrap_err();
        assert_eq!(e.to_string(), changed, "a coin smaller than the plan");
        let dearer = StakeFee::at_node_rate(17_469_477 / 2).unwrap();
        let e = build_join_record(&chain, &coin(shape.payment), &sk, &pool, 9, &dearer, &shape).unwrap_err();
        assert_eq!(e.to_string(), changed, "the rate rose: the fee shown no longer covers the size");
        build_join_record(&chain, &coin(shape.payment), &sk, &pool, 9, &fee, &shape).unwrap();
    }

    /// A join is sent as its review showed or not at all: the reviewed coin spent by another
    /// device, and a coin arriving that spares the reviewed payment each refuse; a larger coin added
    /// beside the reviewed one does not change the plan, which still uses the smallest coin that
    /// serves. The fee shown is paid as shown while it clears the network's minimum at the rate
    /// now: a rate that moves either way within that changes nothing; past it, nothing is sent.
    #[test]
    fn a_join_is_bound_to_its_review() {
        let changed = format!("{REFUSAL_MARK}{STEP_CHANGED}");
        let rate = 17_469_477u64;
        let shown = StakeFee::at_node_rate(rate).unwrap().atoms(CREATE_VB);
        fee_holds(shown, CREATE_VB, rate).unwrap();
        fee_holds(shown, CREATE_VB, rate * 2).unwrap(); // the token worth more: the fee shown clears
        fee_holds(shown, CREATE_VB, rate / 2).unwrap(); // worth half: still twenty times the minimum
        assert_eq!(fee_holds(shown, CREATE_VB, rate / 40).unwrap_err().to_string(), changed, "below the minimum now");

        let fee = StakeFee::at_node_rate(rate).unwrap();
        let coin = |n: u8, value: u64| KeyCoin { txid: Txid::from_slice(&[n; 32]).unwrap(), vout: 0, value };
        let reviewed_coin = coin(1, 120_000);
        let reviewed = plan_join(&[reviewed_coin.clone()], &fee);
        assert_eq!(reviewed.coin.as_ref(), Some(&reviewed_coin));
        join_as_reviewed(&[reviewed_coin.clone()], None, &fee, &reviewed).unwrap();

        // Spent meanwhile by another device: refused.
        assert_eq!(join_as_reviewed(&[], None, &fee, &reviewed).unwrap_err().to_string(), changed, "coin spent");
        // A larger coin added by another device: the reviewed coin is still the one used.
        join_as_reviewed(&[coin(2, 150_000), reviewed_coin.clone()], None, &fee, &reviewed).unwrap();
        // So is a payout too large to be locked into a record.
        join_as_reviewed(&[coin(5, 5_000_000), reviewed_coin.clone()], None, &fee, &reviewed).unwrap();
        // The same plan priced at another rate is not the reviewed one.
        let dearer = StakeFee::at_node_rate(rate / 2).unwrap();
        assert_eq!(
            join_as_reviewed(&[reviewed_coin.clone()], None, &dearer, &reviewed).unwrap_err().to_string(),
            changed,
            "the rate moved: the plan's fee and record differ"
        );

        // A payment reviewed, and a coin that makes a membership arrives: refused, so it is not
        // paid twice; a coin too small to make one changes nothing.
        let pay = plan_join(&[], &fee);
        assert!(pay.coin.is_none() && pay.payment > 0);
        assert_eq!(join_as_reviewed(&[coin(3, 200_000)], None, &fee, &pay).unwrap_err().to_string(), changed);
        join_as_reviewed(&[coin(4, 100)], None, &fee, &pay).unwrap();
    }

    /// The thresholds, priced from the sizes the web wallet carries (create 370,
    /// move 413, leave 235 vB): at 2,000 per 1000 vB and tSEQ at par, the web
    /// wallet's own pinned numbers; at the testnet's rate, today's.
    #[test]
    fn thresholds_come_from_the_shared_sizes() {
        assert_eq!((CREATE_VB, MOVE_VB, LEAVE_VB), (370, 413, 235));
        let par = pool_costs(&StakeFee::new(2_000, 100_000_000).unwrap());
        assert_eq!(par.move_, 826, "a move");
        assert_eq!(par.least_record(), 1_826, "the least a membership keeps");
        assert_eq!(par.join_record(), 100_000, "what a join puts in");
        assert_eq!(par.least_join_coin(), 100_740, "the least coin a join takes: a full join and its fee");
        assert_eq!(par.floor_leave, 24, "a leave at the network's minimum");
        let fee = StakeFee::at_node_rate(17_469_477).unwrap();
        let today = pool_costs(&fee);
        assert_eq!(
            (today.create, today.move_, today.leave, today.floor_leave),
            (4_236, 4_729, 2_691, 138)
        );
        assert_eq!(
            (today.least_record(), today.join_record(), today.least_join_coin(), today.join_payment(&fee)),
            (5_729, 100_000, 104_236, 104_236)
        );
    }

    /// The shared sizes cover the shapes this wallet builds at the testnet's
    /// heights, to within the two vbytes a signature's length moves them by.
    #[test]
    fn the_shared_sizes_are_the_measured_ones() {
        let chain = StakeChain::testnet();
        for tip in [200_000, 1_000_000] {
            let (create, mv, leave) = measured_sizes(&chain, tip).unwrap();
            for (what, got, shared) in [("create", create, CREATE_VB), ("move", mv, MOVE_VB), ("leave", leave, LEAVE_VB)] {
                assert!(got <= shared && got + 2 >= shared, "{what}: measured {got}, shared {shared}");
            }
        }
    }

    /// The rates D1 is tested at: the testnet's when this was written, and 4
    /// and 12 times lower.
    const D1_RATES: [u64; 3] = [17_469_477, 17_469_477 / 4, 17_469_477 / 12];

    fn value_out(raw: &str) -> u64 {
        let tx: Transaction = lwk_wollet::elements::encode::deserialize(
            &Vec::<u8>::from_hex(raw).unwrap(),
        )
        .unwrap();
        tx.output[0].value.explicit().unwrap()
    }

    /// A record made by a join, moved until a move is refused, can still be
    /// left; every move that is built leaves enough for one more step; the
    /// refusal is the plain one, given before anything is signed.
    #[test]
    fn a_record_can_always_pay_for_its_next_step() {
        let chain = StakeChain::testnet();
        let sk = SecretKey::from_slice(&[7u8; 32]).unwrap();
        let pools: Vec<Vec<u8>> =
            (8u8..10).map(|b| public_bytes(&SecretKey::from_slice(&[b; 32]).unwrap())).collect();
        let tip = 200_000;
        for rate in D1_RATES {
            let fee = StakeFee::at_node_rate(rate).unwrap();
            let costs = pool_costs(&fee);
            assert!(costs.leave < costs.move_, "a leave costs less than a move");
            assert!(costs.join_record() >= DUST_FLOOR + 11 * costs.move_);
            assert!(costs.join_record() >= DELEGATION_RECORD_ATOMS);
            let coin = KeyCoin {
                txid: Txid::from_slice(&[3u8; 32]).unwrap(),
                vout: 1,
                value: costs.join_payment(&fee),
            };
            let (raw, _) = build_join_record(&chain, &coin, &sk, &pools[0], tip, &fee, &plan_join(&[], &fee))
                .unwrap();
            let mut value = value_out(&raw);
            assert!(value >= costs.least_record(), "rate {rate}: joined with {value}");
            let mut moves = 0;
            loop {
                let at = &pools[moves % 2];
                let to = pools[(moves + 1) % 2].clone();
                match build_delegation_spend(&chain, &record(value, at), &sk, Some(to), Script::new(), tip, &fee) {
                    Ok((raw, _)) => {
                        value = value_out(&raw);
                        assert!(value >= costs.least_record(), "rate {rate}: move {moves} left {value}");
                        moves += 1;
                    }
                    Err(e) => {
                        assert_eq!(e.to_string(), format!("{REFUSAL_MARK}{MOVE_UNAFFORDABLE}"));
                        break;
                    }
                }
                assert!(moves < 10_000);
            }
            // Ten moves beyond the one kept in hand, as the node wallet sizes it:
            // each pays the shared size, which covers the measured one.
            assert!(moves >= RECORD_MOVES as usize, "rate {rate}: only {moves} moves");
            let at = &pools[moves % 2];
            let (raw, _) = build_delegation_spend(
                &chain,
                &record(value, at),
                &sk,
                None,
                p2wpkh_script_pubkey(&pools[1]),
                tip,
                &fee,
            )
            .unwrap_or_else(|e| panic!("rate {rate}: the leave after {moves} moves: {e}"));
            assert!(value_out(&raw) >= DUST_FLOOR);
            println!("rate {rate}: costs {costs:?}, join record {}, {moves} moves, then left with {value}", costs.join_record());
        }
    }

    /// A leave pays the wallet's rate when the membership holds it; otherwise
    /// all it holds above the dust floor that comes back, down to the network's
    /// minimum on its own size; only below that is it refused, in plain words,
    /// before anything is sent. A move from such a record
    /// is refused.
    #[test]
    fn a_leave_pays_down_to_the_network_minimum() {
        let chain = StakeChain::testnet();
        let sk = SecretKey::from_slice(&[7u8; 32]).unwrap();
        let pool = public_bytes(&SecretKey::from_slice(&[8u8; 32]).unwrap());
        let other = public_bytes(&SecretKey::from_slice(&[9u8; 32]).unwrap());
        let leave = |value: u64, fee: &StakeFee| {
            build_delegation_spend(&chain, &record(value, &pool), &sk, None, p2wpkh_script_pubkey(&pool), 200_000, fee)
        };
        for rate in D1_RATES {
            let fee = StakeFee::at_node_rate(rate).unwrap();
            let floor = StakeFee::new(NETWORK_FLOOR_KVB, rate).unwrap();
            let costs = pool_costs(&fee);
            // Enough for the wallet's rate: it pays that, on its own size.
            let (raw, _) = leave(DUST_FLOOR + costs.leave + fee.atoms(3), &fee).unwrap();
            let v = vsize_of(&raw).unwrap();
            assert!(fee_of(&raw) >= fee.atoms(v) && fee_of(&raw) <= fee.atoms(v + 2), "rate {rate}: the wallet's rate");
            // Less than the wallet's rate: all above the dust floor, at least the minimum.
            for value in [DUST_FLOOR + costs.leave - 1, DUST_FLOOR + (costs.leave + costs.floor_leave) / 2, DUST_FLOOR + costs.floor_leave + floor.atoms(1)] {
                let (raw, _) = leave(value, &fee).unwrap_or_else(|e| panic!("rate {rate}, {value}: {e}"));
                let v = vsize_of(&raw).unwrap();
                assert_eq!(value_out(&raw), DUST_FLOOR, "rate {rate}, {value}: all above the floor is the fee");
                assert!(fee_of(&raw) >= floor.atoms(v), "rate {rate}: at least the network's minimum");
                assert!(clears_floor(fee_of(&raw), rate, v), "rate {rate}: the node takes it");
            }
            // Below the minimum: refused, nothing built.
            let e = leave(DUST_FLOOR + costs.floor_leave - 1, &fee).unwrap_err().to_string();
            assert_eq!(e, format!("{REFUSAL_MARK}{LEAVE_UNAFFORDABLE}"), "rate {rate}");
            assert_eq!(least_back(rate), DUST_FLOOR, "rate {rate}: 1,000 atoms are not dust");
            // A rate rise of that size (halving the token's rate) on a
            // record that could no longer pay the wallet's rate: still left.
            let low = StakeFee::at_node_rate(rate / 2).unwrap();
            let value = DUST_FLOOR + pool_costs(&low).leave - 1;
            leave(value, &low).unwrap_or_else(|e| panic!("rate {}: {e}", rate / 2));
            let e = build_delegation_spend(&chain, &record(value, &pool), &sk, Some(other.clone()), Script::new(), 200_000, &fee)
                .unwrap_err()
                .to_string();
            assert_eq!(e, format!("{REFUSAL_MARK}{MOVE_UNAFFORDABLE}"), "a move from it is refused");
        }
    }

    /// Far below today's rate, 1,000 atoms are dust to the node: what a leave
    /// sends back is then the node's own dust threshold for that coin, so the
    /// leave it builds is one the node relays.
    #[test]
    fn what_comes_back_is_never_dust() {
        assert_eq!(least_back(17_469_477), DUST_FLOOR);
        assert_eq!(least_back(1_400_000), DUST_FLOOR);
        assert_eq!(least_back(100_000), 14_000, "14 reference atoms at 0.001");
        let chain = StakeChain::testnet();
        let sk = SecretKey::from_slice(&[7u8; 32]).unwrap();
        let pool = public_bytes(&SecretKey::from_slice(&[8u8; 32]).unwrap());
        let fee = StakeFee::at_node_rate(100_000).unwrap();
        let (raw, _) = build_delegation_spend(&chain, &record(100_000, &pool), &sk, None, p2wpkh_script_pubkey(&pool), 200_000, &fee)
            .unwrap();
        assert_eq!(value_out(&raw), 14_000);
        assert!(clears_floor(fee_of(&raw), 100_000, vsize_of(&raw).unwrap()));
        let e = build_delegation_spend(&chain, &record(37_000, &pool), &sk, None, p2wpkh_script_pubkey(&pool), 200_000, &fee)
            .unwrap_err()
            .to_string();
        assert_eq!(e, format!("{REFUSAL_MARK}{LEAVE_UNAFFORDABLE}"), "23,000 above the dust: under the 24,000 minimum");
    }

    /// A coin too small to make a membership is never planned for: the join pays afresh, and the
    /// coin stays in the balance.
    #[test]
    fn a_coin_short_of_a_membership_is_not_used() {
        for rate in D1_RATES {
            let fee = StakeFee::at_node_rate(rate).unwrap();
            let costs = pool_costs(&fee);
            let coin = KeyCoin { txid: Txid::from_slice(&[3u8; 32]).unwrap(), vout: 1, value: costs.least_join_coin() - 1 };
            let shape = plan_join(&[coin], &fee);
            assert_eq!(shape.coin, None, "rate {rate}");
            assert_eq!(shape.payment, costs.join_payment(&fee));
        }
    }

    /// A join takes a coin at the staking address only when it is confirmed. Only the
    /// Sequence token, explicit, spendable now.
    #[test]
    fn a_join_uses_only_a_confirmed_coin() {
        let asset = StakeChain::testnet().asset();
        let other = AssetId::from_slice(&[9u8; 32]).unwrap();
        let k = |n: u8, height: Option<u32>, asset: AssetId, confidential: bool, spendable: bool| lwk_wollet::StakingKeyCoin {
            outpoint: lwk_wollet::elements::OutPoint::new(Txid::from_slice(&[n; 32]).unwrap(), 0),
            asset,
            value: 120_000,
            height,
            confidential,
            coinbase: false,
            blocks_to_spend: if spendable { 0 } else { 5 },
            spendable,
        };
        let coins = join_coins(
            vec![
                k(1, None, asset, false, true),          // a stranger's payment, unconfirmed
                k(2, Some(9), other, false, true),       // another asset
                k(3, Some(9), asset, true, true),        // confidential
                k(4, Some(9), asset, false, false),      // a reward not yet spendable
                k(5, Some(9), asset, false, true),       // the one a join may use
            ],
            asset,
        );
        assert_eq!(coins.iter().map(|c| c.txid).collect::<Vec<_>>(), vec![Txid::from_slice(&[5u8; 32]).unwrap()]);
        let fee = StakeFee::new(2_000, 100_000_000).unwrap();
        assert_eq!(plan_join(&join_coins(vec![k(1, None, asset, false, true)], asset), &fee).coin, None, "unconfirmed: a payment");
    }

    /// A step with a pool is never replaced by another part of the wallet: a record, its
    /// statement and a payment to the staking address mark one; an ordinary send does not.
    #[test]
    fn a_pool_step_is_known_by_its_outputs() {
        let me = public_bytes(&SecretKey::from_slice(&[7u8; 32]).unwrap());
        let pool = public_bytes(&SecretKey::from_slice(&[8u8; 32]).unwrap());
        let asset = StakeChain::testnet().asset();
        let out = |spk: Script| lwk_wollet::elements::TxOut {
            asset: lwk_wollet::elements::confidential::Asset::Explicit(asset),
            value: Value::Explicit(1_000),
            nonce: lwk_wollet::elements::confidential::Nonce::Null,
            script_pubkey: spk,
            witness: Default::default(),
        };
        let tx = |outs: Vec<lwk_wollet::elements::TxOut>| Transaction {
            version: 2,
            lock_time: lwk_wollet::elements::LockTime::ZERO,
            input: vec![],
            output: outs,
        };
        assert!(is_pool_step(&tx(vec![out(sequentia_delegation_script(&me, &pool))]), &me), "a record");
        assert!(is_pool_step(&tx(vec![out(p2wpkh_script_pubkey(&me))]), &me), "a payment to the staking address");
        assert!(!is_pool_step(&tx(vec![out(p2wpkh_script_pubkey(&pool))]), &me), "an ordinary send");
    }

    /// A join's payment spends only confirmed, explicit coins of the stake's asset, largest first:
    /// no other asset, no confidential coin, no unconfirmed coin, whoever made it.
    #[test]
    fn a_payment_spends_only_confirmed_explicit_coins_of_the_stake() {
        use lwk_wollet::elements::OutPoint;
        let stake = StakeChain::testnet().asset();
        let other = AssetId::from_slice(&[9u8; 32]).unwrap();
        let o = |n: u8| OutPoint::new(Txid::from_slice(&[n; 32]).unwrap(), 0);
        let coins = vec![
            (o(1), stake, true, Some(10), 50_000),
            (o(2), stake, true, Some(11), 900_000),
            (o(3), stake, true, None, 5_000_000),   // unconfirmed, even the wallet's own
            (o(4), stake, false, Some(12), 7_000_000), // confidential
            (o(5), other, true, Some(12), 8_000_000),  // another asset
            (o(6), stake, true, Some(13), 200_000),
        ];
        assert_eq!(payment_coins(&coins, stake), vec![(o(2), 900_000), (o(6), 200_000), (o(1), 50_000)]);
    }

    /// The payment takes the fewest coins that cover it: the first one, then the first two, and so
    /// on; when none do but the balance would, the words say the coins are still arriving.
    #[test]
    fn a_payment_takes_the_fewest_coins_that_cover_it() {
        use lwk_wollet::elements::OutPoint;
        let o = |n: u8| OutPoint::new(Txid::from_slice(&[n; 32]).unwrap(), 0);
        let candidates = vec![(o(1), 60_000), (o(2), 50_000), (o(3), 40_000)];
        let need = 105_000;
        let build = |picked: Vec<OutPoint>| {
            let sum: u64 = candidates.iter().filter(|(p, _)| picked.contains(p)).map(|(_, v)| *v).sum();
            if sum >= need { Ok(picked) } else { Err(anyhow!("insufficient funds")) }
        };
        assert_eq!(pay_from_fewest(&candidates, None, need, 200, build).unwrap(), vec![o(1), o(2)]);
        let none = |_: Vec<OutPoint>| -> Result<()> { Err(anyhow!("insufficient funds")) };
        assert_eq!(
            pay_from_fewest(&candidates, Some(COINS_ARRIVING), need, 200, none).unwrap_err().to_string(),
            format!("{REFUSAL_MARK}{COINS_ARRIVING}")
        );
        // 150,000 held, 160,000 needed and at least 200 of fee: at least 10,200 atoms short.
        assert_eq!(
            pay_from_fewest(&candidates, None, 160_000, 200, none).unwrap_err().to_string(),
            format!("{REFUSAL_MARK}Not enough tSEQ for this join and its fee: at least 0.000102 tSEQ short.")
        );
        assert_eq!(not_enough_for_join(100_000_000), "Not enough tSEQ for this join and its fee: at least 1 tSEQ short.");
        // Why the coins a payment may spend fall short, when the wallet holds enough otherwise.
        let f = |explicit: u64, confidential: u64, balance: u64| PaymentFunds {
            candidates: vec![(o(1), explicit)],
            confidential,
            balance,
        };
        assert_eq!(f(200_000, 0, 200_000).short_because(150_000), None, "covered");
        assert_eq!(f(10_000, 500_000, 510_000).short_because(150_000), Some(COINS_CONFIDENTIAL));
        assert_eq!(f(10_000, 0, 510_000).short_because(150_000), Some(COINS_ARRIVING), "unconfirmed");
        assert_eq!(f(10_000, 0, 20_000).short_because(150_000), None, "not held: the builder says so");
    }

    /// Rescue and the automatic speed-up leave alone every step with a pool, a move or leave
    /// spending a record, and every unconfirmed transaction any of them spends; not an ordinary
    /// send, nor a confirmed ancestor.
    #[test]
    fn pool_steps_and_what_they_stand_on_are_never_replaced() {
        use lwk_wollet::elements::{confidential, OutPoint, TxIn, TxOut};
        let me = public_bytes(&SecretKey::from_slice(&[7u8; 32]).unwrap());
        let pool = public_bytes(&SecretKey::from_slice(&[8u8; 32]).unwrap());
        let asset = StakeChain::testnet().asset();
        let out = |spk: Script| TxOut {
            asset: confidential::Asset::Explicit(asset),
            value: Value::Explicit(1_000),
            nonce: confidential::Nonce::Null,
            script_pubkey: spk,
            witness: Default::default(),
        };
        let input = |t: Txid| TxIn { previous_output: OutPoint::new(t, 0), ..Default::default() };
        let tx = |ins: Vec<TxIn>, outs: Vec<TxOut>| Transaction {
            version: 2,
            lock_time: lwk_wollet::elements::LockTime::ZERO,
            input: ins,
            output: outs,
        };
        let other = p2wpkh_script_pubkey(&pool);
        let base = tx(vec![], vec![out(other.clone())]); // confirmed
        let parent = tx(vec![input(base.txid())], vec![out(other.clone())]); // unconfirmed, under the payment
        let payment = tx(vec![input(parent.txid())], vec![out(p2wpkh_script_pubkey(&me))]);
        let record = tx(vec![input(payment.txid())], vec![out(sequentia_delegation_script(&me, &pool))]);
        let leave = tx(vec![input(record.txid())], vec![out(other.clone())]);
        let elsewhere = p2wpkh_script_pubkey(&public_bytes(&SecretKey::from_slice(&[9u8; 32]).unwrap()));
        let send = tx(vec![input(base.txid())], vec![out(elsewhere)]);
        let held = vec![
            (base.txid(), Some(5), base.clone()),
            (parent.txid(), None, parent.clone()),
            (payment.txid(), None, payment.clone()),
            (record.txid(), Some(9), record.clone()),
            (leave.txid(), None, leave.clone()),
            (send.txid(), None, send.clone()),
        ];
        let steps = pool_step_txids(&held, &me);
        for (t, what) in [(&payment, "the payment"), (&record, "the record"), (&leave, "the leave"), (&parent, "what the payment stands on")] {
            assert!(steps.contains(&t.txid()), "{what}");
        }
        assert!(!steps.contains(&send.txid()), "an ordinary send");
        assert!(!steps.contains(&base.txid()), "a confirmed ancestor");
    }

    /// A spender ends a note only when its own transaction, read, spends the note's coin and names
    /// a block; any other answer is could not read.
    #[test]
    fn a_spender_is_corroborated() {
        let coin = "aa".repeat(32);
        let tx = |vin_txid: &str, status: serde_json::Value| {
            serde_json::json!({ "vin": [{ "txid": vin_txid, "vout": 1 }], "status": status })
        };
        let block = serde_json::json!({ "confirmed": true, "block_height": 7, "block_hash": "bb".repeat(32) });
        assert!(spender_answer_in_block(&tx(&coin, block.clone()), &coin, 1).unwrap());
        assert!(!spender_answer_in_block(&tx(&coin, serde_json::json!({ "confirmed": false })), &coin, 1).unwrap());
        assert!(spender_answer_in_block(&tx(&"cc".repeat(32), block.clone()), &coin, 1).is_err(), "another coin");
        assert!(spender_answer_in_block(&tx(&coin, block), &coin, 0).is_err(), "another output");
        assert!(spender_answer_in_block(&tx(&coin, serde_json::json!({ "confirmed": true })), &coin, 1).is_err(), "no block");
        assert!(spender_answer_in_block(&serde_json::json!({}), &coin, 1).is_err(), "nothing");
    }

    /// The most a leave's speed-up may add: the pair at the last rate, less what the leave paid, in
    /// the token's atoms at its rate (the same figures the app's review shows).
    #[test]
    fn the_most_a_speed_up_adds() {
        assert_eq!(leave_speed_up_most(100_000_000, 470), 49_280 - 470);
        assert_eq!(leave_speed_up_most(200_000_000, 0), 24_640);
        assert_eq!(leave_speed_up_most(100_000_000, 60_000), 0);
        assert_eq!(leave_speed_up_most(0, 1), 0);
    }

    /// A join's payment is sent as reviewed: the same coins, a fee no higher than shown; another
    /// coin, one coin fewer or more, or a higher fee refuse it.
    #[test]
    fn a_payment_is_sent_as_reviewed() {
        let shown = vec!["a:0".to_string(), "b:1".to_string()];
        assert!(payment_as_reviewed(&shown, 500, &shown, 500));
        assert!(payment_as_reviewed(&shown, 500, &shown, 400), "a lower fee");
        assert!(!payment_as_reviewed(&shown, 500, &shown, 501), "a higher fee");
        assert!(!payment_as_reviewed(&shown, 500, &shown[..1], 500), "one coin fewer");
        assert!(!payment_as_reviewed(&shown, 500, &["a:0".into(), "c:0".into()], 500), "another coin");
        assert!(!payment_as_reviewed(&[], 0, &[], 0), "none reviewed");
    }

    /// A join is sent only as it was built: bytes whose id is not the one built and noted are not
    /// sent, for the record or the payment.
    #[test]
    fn a_join_is_sent_only_as_built() {
        let coin = KeyCoin { txid: Txid::from_slice(&[1; 32]).unwrap(), vout: 0, value: 5 };
        let input = lwk_wollet::elements::TxIn {
            previous_output: lwk_wollet::elements::OutPoint::new(coin.txid, coin.vout),
            is_pegin: false,
            script_sig: Script::new(),
            sequence: lwk_wollet::elements::Sequence::MAX,
            asset_issuance: Default::default(),
            witness: Default::default(),
        };
        let tx = Transaction { version: 2, lock_time: lwk_wollet::elements::LockTime::ZERO, input: vec![input], output: vec![] };
        let hex = lwk_wollet::elements::encode::serialize_hex(&tx);
        let built = |record: String, payment_txid: Option<String>| JoinBuilt {
            record_hex: hex.clone(),
            record,
            expiry: None,
            coin: coin.clone(),
            payment_hex: payment_txid.as_ref().map(|_| hex.clone()),
            payment_txid,
            payment_coins: vec![],
        };
        // No explorer is reached: each is refused before anything is sent.
        let nowhere = "http://127.0.0.1:9";
        let other = "aa".repeat(32);
        assert!(send_join(nowhere, &built(other.clone(), None), &[]).unwrap_err().to_string().contains("not the one built"));
        assert!(send_join(nowhere, &built(tx.txid().to_string(), Some(other)), &[]).unwrap_err().to_string().contains("not the one built"));
    }

    /// An explorer's 4xx is a refusal only for the node's own reject codes; the node already having
    /// it is acceptance; anything else is not known.
    #[test]
    fn an_explorer_answer_is_classed_by_the_node_code() {
        use StepOutcome::*;
        let electrs = |code: i64, msg: &str| format!("sendrawtransaction RPC error {code}: {msg}");
        assert_eq!(answer_class(&electrs(-26, "txn-mempool-conflict")), Refused);
        assert_eq!(answer_class(&electrs(-26, "min relay fee not met, 10 < 47")), Refused);
        assert_eq!(answer_class(&electrs(-25, "bad-txns-inputs-missingorspent")), Refused);
        assert_eq!(answer_class(&electrs(-25, "Fee exceeds maximum configured by user (e.g. -maxtxfee, maxfeerate)")), Refused);
        assert_eq!(answer_class(&electrs(-22, "TX decode failed")), Refused);
        assert_eq!(answer_class(&electrs(-27, "Transaction already in block chain")), Accepted);
        assert_eq!(answer_class(&electrs(-27, "Transaction outputs already in utxo set")), Accepted, "by its code");
        assert_eq!(answer_class(&electrs(-26, "txn-already-in-mempool")), Accepted);
        assert_eq!(answer_class(&electrs(-26, "txn-already-known")), Accepted);
        assert_eq!(answer_class("{\"code\":-26,\"message\":\"insufficient fee\"}"), Refused);
        assert_eq!(answer_class("{\"code\":-27,\"message\":\"Transaction already in block chain\"}"), Accepted);
        // The explorer's own failures.
        assert_eq!(answer_class("wrong sendrawtransaction response id 7, expected 8"), Unknown);
        assert_eq!(answer_class("expected value at line 1 column 1"), Unknown);
        assert_eq!(answer_class("Missing tx"), Unknown);
        assert_eq!(answer_class(&electrs(-1, "something odd")), Unknown);
        assert_eq!(answer_class(""), Unknown);
        // This network's public explorer: the node's last line, no code.
        for words in [
            "bad-txns-inputs-missingorspent",
            "insufficient fee, rejecting replacement ab; new feerate 0.00002005 RFU/kvB <= old feerate 0.00002005 RFU/kvB",
            "min relay fee not met, 10 < 37",
            "TX decode failed. Make sure the tx has at least one input.",
            "bad-delegation-exists",
        ] {
            assert_eq!(answer_class(words), Refused, "{words}");
            assert_eq!(node_reason(words), words);
        }
        assert!(refused_for_conflict("insufficient fee, rejecting replacement ab; new feerate 0.00002005 RFU/kvB <= old feerate 0.00002005 RFU/kvB"));
        assert!(!refused_for_conflict("insufficient fee"), "a plain fee refusal is no conflict");
        assert!(!refused_for_conflict("min relay fee not met, 10 < 37"));
        assert_eq!(answer_class("invalid transaction hex"), Unknown, "the explorer's own check: the node never saw it");
        assert_eq!(answer_class("Transaction already in block chain"), Accepted);
    }

    fn fj(record: &str, coin: &str, pay: Option<&str>, ins: &[&str]) -> FamilyJoin {
        FamilyJoin {
            record: Some(record.to_string()),
            record_coin: Some(coin.to_string()),
            pay: pay.map(str::to_string),
            pay_ins: ins.iter().map(|s| s.to_string()).collect(),
        }
    }

    #[test]
    fn a_join_again_must_conflict_with_every_earlier_join_of_its_family() {
        // Two joins of a family, the second adding coin C to the first's coin A.
        let j1 = fj("r1", "p1:0", Some("p1"), &["a:0"]);
        let j2 = fj("r2", "p2:0", Some("p2"), &["a:0", "c:0"]);
        let family = vec![j1.clone(), j2.clone()];
        // A join spending A again conflicts with both.
        assert!(conflicts_with_every(&fj("r3", "p3:0", Some("p3"), &["a:0", "d:0"]), &family).is_ok());
        // One spending C only conflicts with the newest, never with the first: refused.
        let c_only = fj("r3", "p3:0", Some("p3"), &["c:0", "d:0"]);
        assert!(joins_conflict(&c_only, &j2, &family) && !joins_conflict(&c_only, &j1, &family));
        assert!(conflicts_with_every(&c_only, &family).is_err());
        // From other coins altogether: refused.
        assert!(conflicts_with_every(&fj("r3", "p3:0", Some("p3"), &["e:0"]), &family).is_err());
        // A record spending the first's record coin (its payment's output) conflicts with the first
        // by that coin, and with the second through the first's payment, its ancestor.
        let from_coin = FamilyJoin { record: Some("r3".into()), record_coin: Some("p1:0".into()), pay: None, pay_ins: vec![] };
        assert!(conflicts_with_every(&from_coin, &family).is_ok());
        // The same transaction twice is no conflict, and sending it again is no second record.
        assert!(!joins_conflict(&j1, &j1, &family));
        assert!(conflicts_with_every(&j1, &[j1.clone()]).is_ok());
        assert!(conflicts_with_every(&j2, &[j1.clone(), j2.clone()]).is_ok());
        // A note found in the mempool with no record yet (R7): a record from its coin conflicts with
        // any other record from it.
        let found = FamilyJoin { record: None, record_coin: Some("p1:0".into()), pay: Some("p1".into()), pay_ins: vec!["a:0".into()] };
        assert!(conflicts_with_every(&from_coin, &[found]).is_ok());
    }

    /// R7: a transaction of this key not in a block is a step only when every coin it spends is the
    /// wallet's: a payment to the staking address that mixes in anyone else's coin is none.
    #[test]
    fn a_payment_mixing_a_strangers_coin_is_no_step() {
        use lwk_wollet::elements::{confidential, AssetId, OutPoint, Script, Transaction, TxIn, TxOut};
        let controller = public_bytes(&staker_secret("abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about").unwrap());
        let key = p2wpkh_script_pubkey(&controller);
        let asset = AssetId::from_slice(&[7; 32]).unwrap();
        let payment = |ins: u8| Transaction {
            version: 2,
            lock_time: lwk_wollet::elements::LockTime::ZERO,
            input: (0..ins)
                .map(|i| TxIn { previous_output: OutPoint::new(Txid::from_slice(&[i + 1; 32]).unwrap(), 0), ..Default::default() })
                .collect(),
            output: vec![
                TxOut {
                    asset: confidential::Asset::Explicit(asset),
                    value: confidential::Value::Explicit(100_000),
                    nonce: confidential::Nonce::Null,
                    script_pubkey: key.clone(),
                    witness: Default::default(),
                },
                TxOut::new_fee(500, asset),
            ],
        };
        let _ = Script::new();
        let tx = payment(2);
        let id = tx.txid();
        let own = mempool_steps(&[(id, None, tx.clone(), vec![true, true])], &controller);
        assert_eq!(own.len(), 1, "every coin the wallet's: a step");
        assert_eq!((own[0].kind.as_str(), own[0].pay_ins.len()), ("payment", 2));
        assert!(mempool_steps(&[(id, None, tx.clone(), vec![true, false])], &controller).is_empty(), "one stranger's coin: none");
        assert!(mempool_steps(&[(id, None, tx.clone(), vec![false, false])], &controller).is_empty());
        assert!(mempool_steps(&[(id, Some(9), tx, vec![true, true])], &controller).is_empty(), "in a block: none");
    }

    #[test]
    fn a_step_that_arrived_since_the_review_stops_the_join() {
        let step = |kind: &str, txid: &str| MempoolStep { kind: kind.into(), txid: txid.into(), signer: None, coin: None, pay_ins: vec![] };
        let family = vec![fj("r1", "p1:0", Some("p1"), &["a:0"])];
        assert!(steps_all_named(&[], &[]).is_ok(), "nothing held, no family: a first join");
        assert!(steps_all_named(&[step("payment", "p1"), step("join", "r1")], &family).is_ok(), "the family's own steps");
        assert!(steps_all_named(&[step("payment", "p9")], &[]).is_err(), "another device's payment, a first join reviewed");
        assert!(steps_all_named(&[step("payment", "p1"), step("payment", "p9")], &family).is_err(), "one the family does not name");
        assert!(steps_all_named(&[step("join", "r9")], &family).is_err(), "a record that arrived");
    }

    #[test]
    fn the_plan_signed_from_refuses_a_step_it_does_not_name_even_when_the_plan_is_unchanged() {
        let fee = StakeFee::at_node_rate(100_000_000).unwrap();
        let k = KeyCoin { txid: Txid::from_slice(&[1; 32]).unwrap(), vout: 0, value: pool_costs(&fee).join_payment(&fee) };
        let reviewed = plan_join_families(&[k.clone()], &[], &fee, &|_| true).unwrap().shape;
        let step = MempoolStep { kind: "payment".into(), txid: "p9".into(), signer: None, coin: Some("p9:0".into()), pay_ins: vec!["x:0".into()] };
        // The same coins and the same plan: only the step another device sent differs.
        assert!(plan_for_signing(&[k.clone()], &[], &fee, &|_| true, &[], &[], &reviewed).is_ok());
        let e = plan_for_signing(&[k], &[], &fee, &|_| true, &[step], &[], &reviewed).unwrap_err().to_string();
        assert!(e.contains(STEP_CHANGED), "{e}");
    }

    #[test]
    fn joins_are_grouped_into_families_by_conflict() {
        let j1 = fj("r1", "p1:0", Some("p1"), &["a:0"]);
        let j2 = fj("r2", "p2:0", Some("p2"), &["a:0", "c:0"]);
        let other = fj("r3", "p3:0", Some("p3"), &["e:0"]);
        let from_coin = FamilyJoin { record: Some("r4".into()), record_coin: Some("p3:0".into()), pay: None, pay_ins: vec![] };
        let groups = families_of(&[j1.clone(), other.clone(), j2.clone(), from_coin.clone()]);
        assert_eq!(groups, vec![vec![j1, j2], vec![other, from_coin]]);
        // One payment's coin reached by two records from two of its outputs: no conflict.
        let a = fj("r5", "p5:0", Some("p5"), &["x:0"]);
        let b = fj("r6", "p5:1", Some("p5"), &["x:0"]);
        assert_eq!(families_of(&[a, b]).len(), 2);
    }

    #[test]
    fn a_join_again_spends_a_coin_of_every_live_family() {
        let fee = StakeFee::at_node_rate(100_000_000).unwrap();
        let costs = pool_costs(&fee);
        let txid = |b: u8| Txid::from_slice(&[b; 32]).unwrap();
        let op = |b: u8, v: u32| lwk_wollet::elements::OutPoint::new(txid(b), v);
        let k = KeyCoin { txid: txid(1), vout: 0, value: costs.join_payment(&fee) };
        // Family one: its payment readable, its record coin held. Family two: its payment read nowhere.
        let one = vec![FamilyAnchor { record_coin: Some(k.clone()), has_pay: true, pay_readable: true, pay_ins: vec![op(3, 0)] }];
        let two = vec![FamilyAnchor { record_coin: None, has_pay: true, pay_readable: false, pay_ins: vec![op(4, 1)] }];
        let all = |_: &lwk_wollet::elements::OutPoint| true;
        let alone = plan_join_families(&[], &[one.clone()], &fee, &all).unwrap();
        assert_eq!((alone.shape.coin, alone.forced.len()), (Some(k.clone()), 0), "one family: its record coin whole");
        let both = plan_join_families(&[], &[one.clone(), two.clone()], &fee, &all).unwrap();
        assert_eq!(both.shape.coin, None, "two families: one payment");
        assert_eq!(both.forced, vec![op(1, 0), op(4, 1)], "a coin of each");
        // A family whose newest join's coins are gone: its next newest, whose coins are the wallet's.
        let gone = vec![
            FamilyAnchor { record_coin: None, has_pay: true, pay_readable: false, pay_ins: vec![op(5, 0)] },
            FamilyAnchor { record_coin: None, has_pay: true, pay_readable: false, pay_ins: vec![op(6, 0)] },
        ];
        let not5 = |o: &lwk_wollet::elements::OutPoint| *o != op(5, 0);
        assert_eq!(plan_join_families(&[], &[gone.clone()], &fee, &not5).unwrap().forced, vec![op(6, 0)]);
        // None of a family's joins has its coins: nothing is planned.
        let none = |_: &lwk_wollet::elements::OutPoint| false;
        // Refused here, with no node's answer: its own words, never R5's.
        let refused = plan_join_families(&[], &[gone], &fee, &none).unwrap_err().to_string();
        assert_eq!(refused, format!("{REFUSAL_MARK}{FAMILY_COINS_IN_USE}"));
        assert!(plan_join_families(&[], &[one, two], &fee, &none).is_err());
    }

    #[test]
    fn a_join_again_is_planned_from_its_family_s_coins() {
        let fee = StakeFee::at_node_rate(100_000_000).unwrap();
        let costs = pool_costs(&fee);
        let txid = |b: u8| Txid::from_slice(&[b; 32]).unwrap();
        let k = KeyCoin { txid: txid(1), vout: 0, value: costs.join_payment(&fee) };
        let payout = KeyCoin { txid: txid(2), vout: 0, value: costs.least_join_coin() };
        let ins = vec![lwk_wollet::elements::OutPoint::new(txid(3), 1)];
        // No family: a first join may use a coin at the staking address.
        assert_eq!(plan_join_in(&[payout.clone()], None, &fee).unwrap().shape.coin, Some(payout.clone()));
        // The family's payment readable: its record coin, whole; never the payout.
        let readable = FamilyAnchor { record_coin: Some(k.clone()), has_pay: true, pay_readable: true, pay_ins: ins.clone() };
        let p = plan_join_in(&[payout.clone()], Some(&readable), &fee).unwrap();
        assert_eq!((p.shape.coin, p.shape.payment, p.forced.len()), (Some(k.clone()), 0, 0));
        // Its record coin too small at today's figures: a payment that spends it.
        let small = KeyCoin { value: costs.least_record(), ..k.clone() };
        let p = plan_join_in(&[payout.clone()], Some(&FamilyAnchor { record_coin: Some(small), ..readable.clone() }), &fee).unwrap();
        assert_eq!((p.shape.coin, p.forced), (None, vec![lwk_wollet::elements::OutPoint::new(k.txid, k.vout)]));
        // Its record coin cannot be read: nothing is planned.
        assert!(plan_join_in(&[], Some(&FamilyAnchor { record_coin: None, ..readable.clone() }), &fee).is_err());
        // The payment read nowhere: a payment spending the same coins.
        let lost = FamilyAnchor { pay_readable: false, ..readable };
        let p = plan_join_in(&[payout], Some(&lost), &fee).unwrap();
        assert_eq!((p.shape.coin, p.forced), (None, ins));
    }

    /// A step the network refused because an earlier one spending the same coin still waits is
    /// told apart from any other refusal.
    #[test]
    fn a_conflict_with_an_earlier_step_is_known() {
        assert!(refused_for_conflict("sendrawtransaction RPC error: {\"code\":-26,\"message\":\"txn-mempool-conflict\"}"));
        assert!(refused_for_conflict("insufficient fee, rejecting replacement"));
        assert!(!refused_for_conflict("bad-txns-inputs-missingorspent"));
        assert!(!refused_for_conflict("min relay fee not met"));
        let said = format!("{REFUSAL_MARK}{EARLIER_WAITS}");
        assert_eq!(step_refused("insufficient fee, rejecting replacement abc").to_string(), said);
        assert!(step_refused("bad-txns-inputs-missingorspent").to_string().contains("missingorspent"));
    }

    /// Plain words: no refusal the wallet writes names atoms, a record or the
    /// staking key's coin.
    #[test]
    fn refusals_are_in_plain_words() {
        for t in [MOVE_UNAFFORDABLE, LEAVE_UNAFFORDABLE, STEP_CHANGED, POOL_STEP_NOT_REPLACED, COINS_ARRIVING, COINS_CONFIDENTIAL, EARLIER_WAITS, FAMILY_COINS_IN_USE] {
            for w in ["atom", "record", "staking key"] {
                assert!(!t.to_lowercase().contains(w), "{t:?} says {w}");
            }
        }
    }

    #[test]
    fn a_statement_needs_a_read_tip_and_names_the_block_horizon() {
        let mut chain = StakeChain::testnet();
        assert_eq!(chain.statement_expiry(1_000).unwrap(), 1_144);
        let e = chain.statement_expiry(0).unwrap_err().to_string();
        assert!(e.contains("Could not read the chain's current height"), "{e}");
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
        assert!(e.contains("is not taking tSEQ for fees"), "{e}");
    }

    #[test]
    fn a_record_for_the_staking_key_itself_is_refused() {
        let sk = SecretKey::from_slice(&[7u8; 32]).unwrap();
        let me = public_bytes(&sk);
        let coin = KeyCoin {
            txid: Txid::all_zeros(),
            vout: 0,
            value: 1_000_000,
        };
        let fee = StakeFee::at_node_rate(100_000_000).unwrap();
        let e = build_join_record(&StakeChain::testnet(), &coin, &sk, &me, 5, &fee, &plan_join(&[coin.clone()], &fee))
            .unwrap_err()
            .to_string();
        assert!(e.contains("this wallet's own key"), "{e}");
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
        // A stale plan for a payment, against a coin of 1,200: refused, nothing built.
        let fee = StakeFee::at_node_rate(100_000_000).unwrap();
        let e = build_join_record(&StakeChain::testnet(), &coin, &sk, &pool, 5, &fee, &plan_join(&[], &fee))
            .unwrap_err()
            .to_string();
        assert_eq!(e, format!("{REFUSAL_MARK}{STEP_CHANGED}"));
    }

    #[test]
    fn explorer_origin_strips_trailing_slash_and_api_segment_only() {
        assert_eq!(explorer_origin("https://sequentiatestnet.com/api"), "https://sequentiatestnet.com");
        assert_eq!(explorer_origin("https://sequentiatestnet.com/api/"), "https://sequentiatestnet.com");
        assert_eq!(explorer_origin("https://sequentiatestnet.com/"), "https://sequentiatestnet.com");
        assert_eq!(explorer_origin("http://127.0.0.1:19500"), "http://127.0.0.1:19500");
        assert_eq!(explorer_origin("http://127.0.0.1:19500/sub/api/"), "http://127.0.0.1:19500/sub");
        assert_eq!(explorer_origin("https://myapi.example.com"), "https://myapi.example.com");
    }

    #[test]
    fn delegation_answer_and_utxo_list_validate_every_field() {
        let ctrl = tohex(&public_bytes(&SecretKey::from_slice(&[3u8; 32]).unwrap()));
        let sig = tohex(&public_bytes(&SecretKey::from_slice(&[4u8; 32]).unwrap()));
        let hash = "aa".repeat(32);

        let ok_some = parse_delegation_answer(
            &serde_json::json!({"controller": ctrl, "signer": sig, "tip": {"height": 42, "hash": hash}, "age_s": 2}),
            &ctrl,
        )
        .unwrap();
        assert_eq!(ok_some.signer.as_deref().map(tohex), Some(sig.clone()));
        assert_eq!(ok_some.tip_height, 42);

        let ok_none = parse_delegation_answer(
            &serde_json::json!({"controller": ctrl, "signer": null, "tip": {"height": 0, "hash": hash}}),
            &ctrl,
        )
        .unwrap();
        assert!(ok_none.signer.is_none());

        let upper_hash = "AA".repeat(32);
        let short_hash = "aa".repeat(31);
        let long_hash = "aa".repeat(33);
        for bad in [
            serde_json::json!([]),
            serde_json::json!({"controller": sig, "signer": null, "tip": {"height": 1, "hash": hash}}),
            serde_json::json!({"controller": ctrl, "tip": {"height": 1, "hash": hash}}),
            serde_json::json!({"controller": ctrl, "signer": "0211", "tip": {"height": 1, "hash": hash}}),
            serde_json::json!({"controller": ctrl, "signer": null, "tip": {"height": 1, "hash": "12"}}),
            serde_json::json!({"controller": ctrl, "signer": null, "tip": {"height": 1, "hash": upper_hash}}),
            serde_json::json!({"controller": ctrl, "signer": null, "tip": {"height": 1, "hash": hash}, "age_s": -1}),
        ] {
            assert!(parse_delegation_answer(&bad, &ctrl).is_err(), "{bad}");
        }

        let good_utxos = parse_scripthash_utxos(&serde_json::json!([
            {"txid": hash, "vout": 0, "value": 99_000, "status": {"confirmed": true, "block_height": 10}},
            {"txid": hash, "vout": 1, "value": 98_000, "status": {"confirmed": false}},
        ]))
        .unwrap();
        assert_eq!(good_utxos.len(), 2);
        assert_eq!((good_utxos[0].3, good_utxos[1].3), (Some(10), None));

        for bad_utxos in [
            serde_json::json!({"error": "busy"}),
            serde_json::json!([{"vout": 0, "value": 1, "status": {"confirmed": false}}]),
            serde_json::json!([{"txid": hash, "value": 1, "status": {"confirmed": false}}]),
            serde_json::json!([{"txid": hash, "vout": 0, "status": {"confirmed": false}}]),
            serde_json::json!([{"txid": hash, "vout": 0, "value": 1}]),
            serde_json::json!([{"txid": hash, "vout": 0, "value": 1, "status": {"confirmed": true}}]),
            serde_json::json!([{"txid": "x", "vout": 0, "value": 1, "status": {"confirmed": true, "block_height": 10}}]),
            serde_json::json!([{"txid": "x", "vout": 0, "value": 1, "status": {"confirmed": false}}]),
            serde_json::json!([{"txid": "../foo", "vout": 0, "value": 1, "status": {"confirmed": true, "block_height": 10}}]),
            serde_json::json!([{"txid": "../foo", "vout": 0, "value": 1, "status": {"confirmed": false}}]),
            serde_json::json!([{"txid": upper_hash, "vout": 0, "value": 1, "status": {"confirmed": true, "block_height": 10}}]),
            serde_json::json!([{"txid": upper_hash, "vout": 0, "value": 1, "status": {"confirmed": false}}]),
            serde_json::json!([{"txid": short_hash, "vout": 0, "value": 1, "status": {"confirmed": true, "block_height": 10}}]),
            serde_json::json!([{"txid": short_hash, "vout": 0, "value": 1, "status": {"confirmed": false}}]),
            serde_json::json!([{"txid": long_hash, "vout": 0, "value": 1, "status": {"confirmed": true, "block_height": 10}}]),
            serde_json::json!([{"txid": long_hash, "vout": 0, "value": 1, "status": {"confirmed": false}}]),
        ] {
            assert!(parse_scripthash_utxos(&bad_utxos).is_err(), "{bad_utxos}");
        }
    }
}
