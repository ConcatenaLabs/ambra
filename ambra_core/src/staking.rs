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
//! 1. an ordinary wallet payment to the staking key's `P2WPKH`
//!    ([`add_delegation_authorization`]) of the record's value and the fee of
//!    creating it, both sized at the rate in force ([`PoolCosts`]), reviewed and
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

/// Coins set aside for a join that no longer cover a membership.
pub const JOIN_COIN_SHORT: &str = "The coins set aside for joining a pool do not cover a membership at today's network fees. \
Nothing was sent; try again once fees are lower.";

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
    mut build: impl FnMut(u64) -> Result<(String, Txid)>,
) -> Result<(String, Txid)> {
    let mut fee_atoms = first;
    for _ in 0..3 {
        let (raw, id) = build(fee_atoms)?;
        let vsize = vsize_of(&raw)?;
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

    /// The least a coin at the staking key must hold to make a record from it.
    pub fn least_join_coin(&self) -> u64 {
        self.least_record() + self.create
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

/// Build and sign the transaction creating a record for `signer` from `coin`,
/// with the staking key's statement over it, valid for the
/// [`StakeChain::statement_blocks`] blocks after `tip`. Returns `(raw_hex, txid)`.
///
/// The whole coin goes into the record, less the fee: the transaction has no
/// change. The fee starts at `first` atoms (the join's own payment leaves
/// [`PoolCosts::join_create_fee`] for it; a coin left by an earlier join starts
/// at the shared size's fee, [`PoolCosts::create`]) and covers the built
/// transaction's own size at `fee` ([`settle_fee`]). A coin that would leave the
/// record less than [`PoolCosts::least_record`] is refused before anything is
/// signed with the staking key.
pub fn build_delegation_create(
    chain: &StakeChain,
    coin: &KeyCoin,
    controller_secret: &SecretKey,
    signer: &[u8],
    tip: u32,
    fee: &StakeFee,
    first: u64,
) -> Result<(String, Txid)> {
    let controller = public_bytes(controller_secret);
    check_signer(&controller, signer)?;
    let expiry_height = chain.statement_expiry(tip)?;
    let costs = pool_costs(fee);
    if coin.value < costs.least_join_coin() {
        return Err(refusal(JOIN_COIN_SHORT));
    }
    settle_fee(fee, first, |fee_atoms| {
        let record_value = coin
            .value
            .checked_sub(fee_atoms)
            .filter(|r| *r >= costs.least_record())
            .ok_or_else(|| refusal(JOIN_COIN_SHORT))?;
        build_delegation_create_tx(&DelegationCreatePlan {
            coin_txid: coin.txid,
            coin_vout: coin.vout,
            coin_value: coin.value,
            asset: chain.asset(),
            controller_secret: *controller_secret,
            signer: signer.to_vec(),
            record_value,
            change_spk: Script::new(),
            fee_atoms,
            dust_floor: DUST_FLOOR,
            locktime: tip,
            genesis_hash: chain.genesis(),
            expiry_height,
        })
        .map_err(|e| anyhow!("{e:?}"))
    })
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
    fee: &StakeFee,
) -> Result<String> {
    let coin = authorization_coin(chain, authorization, &public_bytes(controller_secret))?;
    let costs = pool_costs(fee);
    // The payment left the record's creation its fee: start there, so that the
    // record holds what the join's confirmation said. A payment made at another
    // rate starts within the shared size's bounds and settles as usual.
    let first = coin
        .value
        .saturating_sub(costs.join_record())
        .clamp(costs.create, costs.join_create_fee(fee));
    let (create_hex, create_id) = build_delegation_create(
        chain,
        &coin,
        controller_secret,
        signer,
        tip_height(esplora_url),
        fee,
        first,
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

/// The coin a join finishes from, among `coins` (this wallet's [`join_coins`]):
/// the largest holding at least [`PoolCosts::least_join_coin`] at the rate in
/// force, or `None` when none does and the join pays afresh. The app reads the
/// same rule ([`crate::api::join_plan`]), so what it says a join uses is what
/// the join uses.
pub fn join_coin_to_use(coins: &[KeyCoin], costs: &PoolCosts) -> Option<KeyCoin> {
    coins
        .iter()
        .filter(|c| c.value >= costs.least_join_coin())
        .max_by_key(|c| c.value)
        .cloned()
}

/// Finish a join whose record never went out, or was never mined before its
/// statement expired: create the record from the coin [`join_coin_to_use`]
/// picks among the coins that join paid the staking key ([`join_coins`]), the
/// whole coin less the fee, with a statement signed now. Returns the record
/// transaction's id, or `None` when there is no such coin and the join starts
/// with a payment.
///
/// `sent` names the transactions this wallet sent. Other coins at that key (a
/// split pool's payouts, a block's reward, anyone's payment) are left alone:
/// they are not what the user asked to spend, and a reward can still be
/// waiting out its maturity. A coin of this wallet's too small at today's fees
/// is left where it is, still the wallet's and still counted.
pub fn join_with_key_coin(
    chain: &StakeChain,
    esplora_url: &str,
    controller_secret: &SecretKey,
    signer: &[u8],
    fee: &StakeFee,
    sent: &std::collections::HashSet<Txid>,
) -> Result<Option<String>> {
    let controller = public_bytes(controller_secret);
    check_signer(&controller, signer)?;
    let tip = tip_height(esplora_url);
    let costs = pool_costs(fee);
    let Some(coin) = join_coin_to_use(&join_coins(chain, esplora_url, &controller, sent)?, &costs)
    else {
        return Ok(None);
    };
    let (hex, _) = build_delegation_create(
        chain,
        &coin,
        controller_secret,
        signer,
        tip,
        fee,
        costs.create,
    )?;
    Ok(Some(broadcast(esplora_url, &hex)?))
}

/// The coins a join paid the staking key and no record has spent yet: the
/// explicit Sequence token coins at its `P2WPKH` that a transaction this wallet
/// sent paid (`sent`, the wallet's own transactions that spend a coin of its
/// own, never a block's reward). That is what makes a coin a join's, whatever
/// its amount and whichever wallet of this phrase made the join. The wallet's
/// own descriptor never sees that key, so these are what the wallet counts and
/// finishes; a coin a record spends in the mempool is not among them.
pub fn join_coins(
    chain: &StakeChain,
    esplora_url: &str,
    controller: &[u8],
    sent: &std::collections::HashSet<Txid>,
) -> Result<Vec<KeyCoin>> {
    let mut coins = key_coins(chain, esplora_url, controller)?;
    coins.retain(|c| sent.contains(&c.txid));
    Ok(coins)
}

/// The transactions this wallet sent: those spending at least one of its own
/// coins. A block's reward spends none, so it is never among them.
pub fn sent_by_wallet(wollet: &Wollet) -> Result<std::collections::HashSet<Txid>> {
    Ok(wollet
        .transactions()
        .map_err(|e| anyhow!("{e:?}"))?
        .into_iter()
        .filter(|t| !t.tx.is_coinbase() && t.inputs.iter().any(|i| i.is_some()))
        .map(|t| t.txid)
        .collect())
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
        // A probe that fails is a failed lookup, never "no record": the caller
        // must not tell anyone they are in no pool from a reading it did not get.
        let utxos = scripthash_utxos(esplora_url, &scripthash(&script))?;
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
    if rotate_to.is_some() {
        if rec.value < costs.move_ + costs.least_record() {
            return Err(refusal(MOVE_UNAFFORDABLE));
        }
        return settle_fee(fee, costs.move_, |fee_atoms| {
            if rec.value.saturating_sub(fee_atoms) < costs.least_record() {
                return Err(refusal(MOVE_UNAFFORDABLE));
            }
            plan(fee_atoms)
        });
    }
    leave_settled(rec.value, fee, &costs, plan)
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
        let vsize = vsize_of(&raw)?;
        if fee_atoms < floor.atoms(vsize) {
            return Err(refusal(LEAVE_UNAFFORDABLE));
        }
        if fee_atoms >= fee.atoms(vsize).min(cap) {
            return Ok((raw, id));
        }
        fee_atoms = fee.atoms(vsize + SIZE_MARGIN).min(cap);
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
        return Err(anyhow!(
            "could not read your pool membership (the explorer answered {})",
            resp.status()
        ));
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
                let join = build_delegation_create(&chain, &coin, &sk, &pool, tip, &fee, costs.join_create_fee(&fee));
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
            let (raw, _) = build_delegation_create(&chain, &coin, &sk, &pool, 9, &fee, costs.join_create_fee(&fee))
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

    /// A coin an earlier join left at the staking key, whatever it holds above
    /// the least a join needs, goes wholly into the record: never a change
    /// output, so never change below what the network relays (RV155 R2). Every
    /// excess in the band that used to leave sub-dust change is built.
    #[test]
    fn a_waiting_coin_goes_wholly_into_the_record() {
        let chain = StakeChain::testnet();
        let sk = SecretKey::from_slice(&[7u8; 32]).unwrap();
        let pool = public_bytes(&SecretKey::from_slice(&[8u8; 32]).unwrap());
        for rate in [13_000_000, 10_000_000, 17_469_477] {
            let fee = StakeFee::at_node_rate(rate).unwrap();
            let costs = pool_costs(&fee);
            let base = costs.join_record() + costs.create;
            for extra in [0, 1, 999, 2_000, 2_500, 3_000, 50_000] {
                let coin = KeyCoin {
                    txid: Txid::from_slice(&[3u8; 32]).unwrap(),
                    vout: 1,
                    value: base + extra,
                };
                let (raw, _) = build_delegation_create(&chain, &coin, &sk, &pool, 9, &fee, costs.create)
                    .unwrap_or_else(|e| panic!("rate {rate}, {extra} over: {e}"));
                let tx: Transaction = lwk_wollet::elements::encode::deserialize(
                    &Vec::<u8>::from_hex(&raw).unwrap(),
                )
                .unwrap();
                assert_eq!(tx.output.len(), 3, "rate {rate}, {extra} over: no change");
                assert_eq!(value_out(&raw) + fee_of(&raw), coin.value);
                assert!(fee_of(&raw) >= fee.atoms(vsize_of(&raw).unwrap()));
            }
        }
    }

    /// The coin a join finishes from: the largest that makes a membership at
    /// today's fees; a coin too small is never used, so the join pays afresh.
    #[test]
    fn a_join_uses_the_largest_coin_that_makes_a_membership() {
        let costs = pool_costs(&StakeFee::new(2_000, 100_000_000).unwrap());
        let c = |n: u8, value: u64| KeyCoin { txid: Txid::from_slice(&[n; 32]).unwrap(), vout: 0, value };
        let least = costs.least_join_coin();
        assert_eq!(join_coin_to_use(&[c(1, least - 1)], &costs), None);
        assert_eq!(join_coin_to_use(&[c(1, least)], &costs), Some(c(1, least)));
        assert_eq!(
            join_coin_to_use(&[c(1, least - 1), c(2, 5_000), c(3, 100_740)], &costs),
            Some(c(3, 100_740))
        );
        assert_eq!(join_coin_to_use(&[], &costs), None);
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
        assert_eq!(par.least_join_coin(), 2_566, "the least coin a join finishes from");
        assert_eq!(par.floor_leave, 24, "a leave at the network's minimum");
        let fee = StakeFee::at_node_rate(17_469_477).unwrap();
        let today = pool_costs(&fee);
        assert_eq!(
            (today.create, today.move_, today.leave, today.floor_leave),
            (4_236, 4_729, 2_691, 138)
        );
        assert_eq!(
            (today.least_record(), today.join_record(), today.least_join_coin(), today.join_payment(&fee)),
            (5_729, 100_000, 9_965, 104_236)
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
            let (raw, _) = build_delegation_create(&chain, &coin, &sk, &pools[0], tip, &fee, costs.join_create_fee(&fee))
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
    /// before anything is sent (KR218 F1, RV155 R6). A move from such a record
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
            // A rate rise of KR218's size (halving the token's rate) on a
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

    /// A coin too small to leave a record able to pay for a move is refused
    /// with the plain refusal, before anything is signed.
    #[test]
    fn a_join_coin_short_of_the_reserve_is_refused() {
        let chain = StakeChain::testnet();
        let sk = SecretKey::from_slice(&[7u8; 32]).unwrap();
        let pool = public_bytes(&SecretKey::from_slice(&[8u8; 32]).unwrap());
        for rate in D1_RATES {
            let fee = StakeFee::at_node_rate(rate).unwrap();
            let costs = pool_costs(&fee);
            let coin = KeyCoin {
                txid: Txid::from_slice(&[3u8; 32]).unwrap(),
                vout: 1,
                value: costs.least_join_coin() - 1,
            };
            let e = build_delegation_create(&chain, &coin, &sk, &pool, 200_000, &fee, costs.create)
                .unwrap_err()
                .to_string();
            assert_eq!(e, format!("{REFUSAL_MARK}{JOIN_COIN_SHORT}"));
        }
    }

    /// Plain words: no refusal the wallet writes names atoms, a record or the
    /// staking key's coin.
    #[test]
    fn refusals_are_in_plain_words() {
        for t in [MOVE_UNAFFORDABLE, LEAVE_UNAFFORDABLE, JOIN_COIN_SHORT] {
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
        let e = build_delegation_create(&StakeChain::testnet(), &coin, &sk, &me, 5, &fee, 738)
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
        // 2,000 reference atoms per 1000 vbytes at 1:1: about 740 atoms for a
        // join, leaving less than the dust floor for the record.
        let fee = StakeFee::at_node_rate(100_000_000).unwrap();
        let e =
            build_delegation_create(&StakeChain::testnet(), &coin, &sk, &pool, 5, &fee, 738)
                .unwrap_err()
                .to_string();
        assert_eq!(e, format!("{REFUSAL_MARK}{JOIN_COIN_SHORT}"));
    }
}
