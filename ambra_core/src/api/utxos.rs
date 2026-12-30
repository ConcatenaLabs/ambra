//! The wallet's UTXOs, and joining the Bitcoin ones into one: the web wallet's `utxos.js`.

use anyhow::Result;

use super::{btc_params, err, rerr, with_synced_wollet};
use crate::btc_confirmed as core;

/// One UTXO of the wallet, on Bitcoin or on Sequentia.
pub struct WalletUtxo {
    pub txid: String,
    pub vout: u32,
    /// The asset id, display hex; empty for BTC
    pub asset: String,
    /// Atoms (sats), as a string
    pub value: String,
    pub address: String,
    pub confirmed: bool,
    /// At a blinded address (Sequentia)
    pub blinded: bool,
    /// On the change chain, and its index there (Bitcoin)
    pub change: bool,
    pub index: u32,
}

/// The Bitcoin UTXOs, largest first. An address that cannot be read fails the read.
pub fn utxos_btc(mnemonic: String, t4_api: String) -> Result<Vec<WalletUtxo>> {
    let got = core::listed(&btc_params(), &mnemonic, &t4_api).map_err(err)?;
    Ok(got
        .into_iter()
        .map(|(c, address)| WalletUtxo {
            txid: c.outpoint.txid.to_string(),
            vout: c.outpoint.vout,
            asset: String::new(),
            value: c.value.to_string(),
            address,
            confirmed: c.confirmed,
            blinded: false,
            change: c.internal,
            index: c.index,
        })
        .collect())
}

/// The Sequentia UTXOs, largest first.
pub fn utxos_sequentia(mnemonic: String, esplora_url: String) -> Result<Vec<WalletUtxo>> {
    use lwk_wollet::elements::confidential::{AssetBlindingFactor, ValueBlindingFactor};
    with_synced_wollet(&mnemonic, &esplora_url, |w| {
        let mut all = w.utxos().map_err(rerr)?;
        all.sort_by(|a, b| b.unblinded.value.cmp(&a.unblinded.value).then_with(|| a.outpoint.cmp(&b.outpoint)));
        Ok(all
            .into_iter()
            .map(|u| {
                let blinded = u.unblinded.asset_bf != AssetBlindingFactor::zero() || u.unblinded.value_bf != ValueBlindingFactor::zero();
                WalletUtxo {
                    txid: u.outpoint.txid.to_string(),
                    vout: u.outpoint.vout,
                    asset: u.unblinded.asset.to_string(),
                    value: u.unblinded.value.to_string(),
                    address: if blinded { u.address.to_string() } else { u.address.to_unconfidential().to_string() },
                    confirmed: u.height.is_some(),
                    blinded,
                    change: false,
                    index: 0,
                }
            })
            .collect())
    })
}

/// A consolidation, built and signed, not sent. Amounts in sats, as strings.
pub struct Consolidation {
    /// Why there is none: "one" (fewer than two confirmed) or "small" (worth less than the fee)
    pub refused: Option<String>,
    pub hex: String,
    pub txid: String,
    pub address: String,
    pub joined: u32,
    pub fee: String,
    pub out: String,
    /// Left out: not confirmed, worth less than their fee, over the most one transaction joins
    pub waiting: u32,
    pub small: u32,
    pub more: u32,
}

/// Joins every confirmed Bitcoin UTXO into one at a new address of the wallet, at `fee_rate` sat/vB.
pub fn utxos_consolidate(mnemonic: String, t4_api: String, fee_rate: f64) -> Result<Consolidation> {
    let (plan, made) = core::consolidate(&btc_params(), &mnemonic, &t4_api, fee_rate).map_err(err)?;
    let (tx, address) = match made {
        Some((tx, address)) => (Some(core::hex_and_txid(&tx)), address),
        None => (None, String::new()),
    };
    let (hex, txid) = tx.unwrap_or_default();
    Ok(Consolidation {
        refused: plan.refused.map(str::to_string),
        hex,
        txid,
        address,
        joined: plan.join.len() as u32,
        fee: plan.fee.to_string(),
        out: plan.out.to_string(),
        waiting: plan.waiting,
        small: plan.small,
        more: plan.more,
    })
}
