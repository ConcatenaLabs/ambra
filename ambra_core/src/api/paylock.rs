//! The payment lock (`crate::paylock`), for the app's twin of the web wallet's `paylock.js`
//! (`app/lib/src/data/paylock.dart`). Terms cross as the JSON both sides of a trade exchange, so
//! no side rebuilds them field by field.

use std::collections::HashSet;
use std::str::FromStr;

use anyhow::Result;
use lwk_wollet::btc::paylock as pl;
use lwk_wollet::elements::pset::PartiallySignedTransaction;
use lwk_wollet::elements::{Address, AssetId, Script};
use lwk_wollet::TxBuilder;

use super::{
    apply_fee_and_finish, btc_params, clear_scan_marks, err, finalize_signed, lock_not_final, mark_swap_lock, rerr,
    sign_pset, synced_now, with_synced_wollet, FeeAsset,
};
use crate::paylock as core;

/// One lock's public keys: x-only for the leaves, compressed for the receiving script.
pub struct PayLockKeys {
    pub buyer: String,
    pub seller: String,
    pub receive_key: String,
}

/// The keys of payment lock `index` (`m/7/<role>/<index>`). An index is used once.
pub fn paylock_keys(mnemonic: String, index: u32) -> Result<PayLockKeys> {
    let (buyer, seller, receive_key) = core::keys(&mnemonic, index).map_err(err)?;
    Ok(PayLockKeys { buyer, seller, receive_key })
}

/// The lock some terms make: its script, and where the Bitcoin payment goes.
pub struct PayLockScripts {
    pub script_pubkey: String,
    pub receive_address: String,
    pub receive_script_pubkey: String,
}

pub fn paylock_scripts(terms: String) -> Result<PayLockScripts> {
    let (script_pubkey, receive_address, receive_script_pubkey) =
        core::scripts(&terms, lwk_wollet::bitcoin::Network::Testnet).map_err(err)?;
    Ok(PayLockScripts { script_pubkey, receive_address, receive_script_pubkey })
}

/// The buyer's own checks on a mined lock: every reason it is not payable, empty when they pass.
pub fn paylock_check(terms: String, lock_tx: String, vout: u32, lock_anchor: u32, btc_tip: u32) -> Result<Vec<String>> {
    core::check(&terms, &lock_tx, vout, lock_anchor, btc_tip).map_err(err)
}

/// The top tier's fee of a signed claim, in atoms of the asset sold, `value` of which are locked.
pub fn paylock_top_fee(claim: String, value: u64) -> Result<u64> {
    core::top_fee(&claim, value).map_err(err)
}

/// The buyer's claim, signed before it pays: the asset to this wallet's own address, `fee` out of it.
pub fn paylock_sign_claim(mnemonic: String, index: u32, terms: String, lock_tx: String, vout: u32, fee: u64) -> Result<String> {
    core::sign_claim(&mnemonic, index, &terms, &lock_tx, vout, &own_script(&mnemonic)?, fee).map_err(err)
}

/// The seller's refund to this wallet's own address, `fee` out of the asset.
pub fn paylock_sign_refund(mnemonic: String, index: u32, terms: String, lock_tx: String, vout: u32, fee: u64) -> Result<String> {
    core::sign_refund(&mnemonic, index, &terms, &lock_tx, vout, &own_script(&mnemonic)?, fee).map_err(err)
}

/// Where a claim or a refund sends the asset: this wallet's first address, in the clear, which
/// every restore from the phrase reads.
fn own_script(mnemonic: &str) -> Result<String> {
    let a = super::receive_address_at(mnemonic.to_string(), 0, false)?.address;
    super::address_script_pubkey(a)
}

/// Completes a signed claim with the proof of a mined payment, as hex ready to broadcast.
/// `headers`: the payment block's, then those after it up to one a Sequentia block is anchored at.
#[allow(clippy::too_many_arguments)]
pub fn paylock_complete(terms: String, claim: String, height: u32, headers: Vec<String>, txids: Vec<String>, coinbase: String, payment: String, lock_anchor: u32) -> Result<String> {
    let proof = core::Proof { height, headers: &headers, txids: &txids, coinbase: &coinbase, payment: &payment, lock_anchor };
    core::complete(&terms, &claim, &proof).map_err(err)
}

/// The id of a Sequentia transaction.
#[flutter_rust_bridge::frb(sync)]
pub fn paylock_txid(tx_hex: String) -> Result<String> {
    core::txid(&tx_hex).map_err(err)
}

/// The id of a Bitcoin transaction.
#[flutter_rust_bridge::frb(sync)]
pub fn paylock_btc_txid(tx_hex: String) -> Result<String> {
    let t: lwk_wollet::bitcoin::Transaction = lwk_wollet::bitcoin::consensus::encode::deserialize_hex(&tx_hex).map_err(rerr)?;
    Ok(t.compute_txid().to_string())
}

// --- the Bitcoin side -----------------------------------------------------------------------

/// A buyer's payment, signed and not sent, with the transaction that takes it back.
pub struct PayLockPayment {
    pub hex: String,
    pub txid: String,
    pub fee_sats: u64,
    /// The coins it spends, `txid:vout`.
    pub inputs: Vec<String>,
    /// The same coins back to this wallet at three times the fee: it replaces the payment while
    /// that one waits. It never leaves the wallet before it is needed.
    pub cancel_hex: String,
    pub cancel_txid: String,
}

/// Whether the confirmed coins, less `held` (`txid:vout`), can make a payment of `sats` a lock
/// takes at `fee_rate`. Asked before the seller is asked for anything. An error says why not.
pub fn paylock_can_pay(mnemonic: String, t4_api: String, sats: u64, fee_rate: f64, held: Vec<String>) -> Result<()> {
    crate::btc_confirmed::swap_payment_coins(&btc_params(), &mnemonic, &t4_api, sats, fee_rate, &held).map(|_| ()).map_err(err)
}

/// A UTXO set aside for one lock (`txid:vout`), with its owner's signature.
pub struct PayLockAside {
    pub coin: String,
    pub sig: String,
}

/// Picks the UTXOs that will pay `terms` and signs that they are set aside for that lock and for
/// `maker`, the key the offer is signed with. Signing it moves no bitcoin.
pub fn paylock_set_aside(mnemonic: String, t4_api: String, terms: String, maker: String, fee_rate: f64, held: Vec<String>) -> Result<Vec<PayLockAside>> {
    let v: serde_json::Value = serde_json::from_str(&terms).map_err(rerr)?;
    let t = pl::PayLockTerms::from_json(&v).map_err(rerr)?;
    let got = crate::btc_confirmed::swap_set_aside(&btc_params(), &mnemonic, &t4_api, &t, &maker, fee_rate, &held).map_err(err)?;
    Ok(got.into_iter().map(|(coin, sig)| PayLockAside { coin, sig }).collect())
}

/// Builds and signs the payment the terms ask for, from the UTXOs set `aside` for it or, when they
/// no longer pay, from confirmed coins that are not `held`, its
/// `nLockTime` at the floor so that no reorganization mines it where it opens nothing. Checked
/// against the terms before it is returned.
pub fn paylock_pay(mnemonic: String, t4_api: String, terms: String, fee_rate: f64, held: Vec<String>, aside: Vec<String>) -> Result<PayLockPayment> {
    let v: serde_json::Value = serde_json::from_str(&terms).map_err(rerr)?;
    let t = pl::PayLockTerms::from_json(&v).map_err(rerr)?;
    let p = crate::btc_confirmed::swap_payment(&btc_params(), &mnemonic, &t4_api, &t, fee_rate, &held, &aside).map_err(err)?;
    core::check_payment(&terms, &p.hex).map_err(err)?;
    Ok(PayLockPayment { hex: p.hex, txid: p.txid, fee_sats: p.fee, inputs: p.inputs, cancel_hex: p.cancel_hex, cancel_txid: p.cancel_txid })
}

/// The seller's move of a confirmed payment to this wallet's own Bitcoin address, as hex.
#[allow(clippy::too_many_arguments)]
pub fn paylock_collect(mnemonic: String, t4_api: String, index: u32, terms: String, txid: String, vout: u32, sats: u64, fee_rate: f64) -> Result<String> {
    const VSIZE: f64 = 125.0;
    let to = crate::btc_confirmed::change_script(&btc_params(), &mnemonic, &t4_api).map_err(err)?;
    let fee = ((VSIZE * fee_rate.max(1.0)).ceil() as u64).min(sats / 2);
    core::collect(&mnemonic, index, &terms, &txid, vout, sats, to, fee).map(|(hex, _)| hex).map_err(err)
}

// --- the seller's lock ----------------------------------------------------------------------

/// The seller's lock transaction, signed, final and not sent.
pub struct PayLockLock {
    pub hex: String,
    pub txid: String,
    pub vout: u32,
    /// The transactions it spends coins of: a buyer refuses some (`/check-funding`).
    pub parents: Vec<String>,
}

/// Builds the lock of `terms` from this wallet's coins, less those of the transactions `refused`,
/// its fee in the first of `fees` the wallet can pay it in. An error that starts with
/// `refused-coins` says that only refused coins are left.
pub fn paylock_build_lock(mnemonic: String, esplora_url: String, terms: String, fees: Vec<FeeAsset>, refused: Vec<String>) -> Result<PayLockLock> {
    let v: serde_json::Value = serde_json::from_str(&terms).map_err(rerr)?;
    let t = pl::PayLockTerms::from_json(&v).map_err(rerr)?;
    let spk = t.tree().map_err(rerr)?.script_pubkey;
    let pset = synced_now(&mnemonic, &esplora_url, |w| {
        lock_pset(w, &spk, t.asset, t.atoms, &fees, &refused.iter().cloned().collect())
    })?;
    let tx = finalize_signed(&mnemonic, &sign_pset(mnemonic.clone(), pset)?)?;
    if let Some(why) = lock_not_final(&tx) {
        return Err(err(format!("this lock is not final ({why}), so it was not sent")));
    }
    let vout = tx.output.iter().position(|o| o.script_pubkey == spk).ok_or_else(|| err("the signed transaction does not hold the lock".into()))?;
    let mut parents: Vec<String> = tx.input.iter().map(|i| i.previous_output.txid.to_string()).collect();
    parents.sort();
    parents.dedup();
    Ok(PayLockLock {
        hex: pl::hex_encode(&lwk_wollet::elements::encode::serialize(&tx)),
        txid: tx.txid().to_string(),
        vout: vout as u32,
        parents,
    })
}

fn lock_pset(w: &lwk_wollet::Wollet, spk: &Script, asset: AssetId, atoms: u64, fees: &[FeeAsset], refused: &HashSet<String>) -> Result<String> {
    let network = crate::sequentia_testnet();
    let to = Address::from_script(spk, None, network.address_params()).ok_or_else(|| err("the lock has no address".into()))?;
    let coins: Vec<_> =
        w.spendable_utxos().map_err(rerr)?.into_iter().map(|u| u.outpoint).filter(|o| !refused.contains(&o.txid.to_string())).collect();
    let mut first = None;
    for fee in fees {
        let built = (|| -> Result<String> {
            let b = TxBuilder::new(network)
                .enable_rbf(false)
                .add_explicit_recipient(&to, atoms, asset)
                .map_err(rerr)?
                .set_wallet_utxos(coins.clone());
            let mut p = PartiallySignedTransaction::from_str(&apply_fee_and_finish(b, w, None, Some(fee))?).map_err(rerr)?;
            mark_swap_lock(&mut p);
            Ok(p.to_string())
        })();
        match built {
            Ok(p) => return Ok(p),
            Err(x) => first = first.or(Some(x)),
        }
    }
    let why = first.unwrap_or_else(|| err("no accepted asset pays this lock's fee".into()));
    Err(if refused.is_empty() { why } else { err(format!("refused-coins: {why}")) })
}

/// Sends a transaction of a payment-lock swap. One the network already has counts as sent.
pub fn paylock_send(esplora_url: String, tx_hex: String) -> Result<()> {
    use lwk_wollet::clients::blocking::BlockchainBackend;
    let tx = lwk_wollet::elements::encode::deserialize(&pl::hex_decode(&tx_hex).map_err(rerr)?).map_err(rerr)?;
    let sent = super::esplora_client(&esplora_url).map_err(rerr)?.broadcast(&tx);
    clear_scan_marks();
    match sent {
        Ok(_) => Ok(()),
        Err(x) => {
            let s = format!("{x:?}");
            let known = ["already in mempool", "already-in-mempool", "txn-already", "already known", "already in block", "outputs already in utxo set"];
            if known.iter().any(|k| s.to_lowercase().contains(k)) { Ok(()) } else { Err(err(s)) }
        }
    }
}

// --- a sale found again from the phrase -----------------------------------------------------

/// Seals `note` to this wallet, bound to the lock `txid:vout`: what the completion services keep.
pub fn paylock_seal_note(mnemonic: String, lock: String, note: String) -> Result<String> {
    core::seal_note(&mnemonic, &lock, &note).map_err(err)
}

/// Opens a note [`paylock_seal_note`] sealed, or `None` when it is not this wallet's.
pub fn paylock_open_note(mnemonic: String, lock: String, sealed: String) -> Result<Option<String>> {
    core::open_note(&mnemonic, &lock, &sealed).map_err(err)
}

/// An output this wallet paid in the clear to a taproot script: it may be a lock of its own.
pub struct PayLockCandidate {
    pub txid: String,
    pub vout: u32,
    pub asset: String,
    pub atoms: u64,
    pub script: String,
    pub tx_hex: String,
}

/// Every such output of the transactions that spent this wallet's coins, but for the transactions
/// `checked`, which need no other look.
pub fn paylock_candidates(mnemonic: String, esplora_url: String, checked: Vec<String>) -> Result<Vec<PayLockCandidate>> {
    let checked: HashSet<String> = checked.into_iter().collect();
    with_synced_wollet(&mnemonic, &esplora_url, |w| {
        Ok(w.transactions()
            .map_err(rerr)?
            .iter()
            .filter(|t| t.balance.iter().any(|(_, v)| *v < 0) && !checked.contains(&t.txid.to_string()))
            .flat_map(|t| core::taproot_outputs(&t.tx))
            .map(|o| PayLockCandidate { txid: o.txid, vout: o.vout, asset: o.asset, atoms: o.atoms, script: o.script, tx_hex: o.tx_hex })
            .collect())
    })
}

/// A sale of this wallet's: the index of its keys, and its terms.
pub struct PayLockSale {
    pub index: u32,
    pub terms: String,
}

/// The sale a buyer's claim ended, from the chain and the phrase alone. `block_time`: of the
/// lock's block.
pub fn paylock_sale_of_claim(mnemonic: String, claim_tx: String, lock_script: String, asset: String, atoms: u64, block_time: u32) -> Result<Option<PayLockSale>> {
    let found = core::sale_of_claim(&mnemonic, &claim_tx, &lock_script, &asset, atoms, block_time).map_err(err)?;
    Ok(found.map(|(index, terms)| PayLockSale { index, terms }))
}
