//! The kit's BTC at the shared address, confirmed coins only: what a board of
//! the Bitcoin ark spends (#211). The kit's own Bitcoin wallet
//! (`lwk_wollet::btc::wallet`) counts and spends a coin still in the mempool as
//! any other, and a board funded from one is never valid if that coin's
//! transaction is replaced or dropped. The web wallet boards confirmed coins
//! only (`btcDrainUnsigned` filters `confirmed`), and so does the app.
//!
//! The keys, the scan window and the signing are the kit's, which keeps its own
//! private: BIP84 `m/84'/1'/0'/{0,1}/i`, P2WPKH, BIP143, every input
//! replaceable, change to the next change address. Only the coins differ: each
//! is read with its confirmation (esplora's `GET /address/:a/utxo`,
//! `status.confirmed`), and only those in a block are counted
//! ([`confirmed_sats`]) or spent ([`select`]).

use std::str::FromStr;

use lwk_wollet::bitcoin::bip32::{ChildNumber, DerivationPath, Xpriv};
use lwk_wollet::bitcoin::consensus::encode::serialize_hex;
use lwk_wollet::bitcoin::hashes::Hash;
use lwk_wollet::bitcoin::secp256k1::{All, Message, Secp256k1, SecretKey};
use lwk_wollet::bitcoin::sighash::SighashCache;
use lwk_wollet::bitcoin::{
    absolute::LockTime, transaction::Version, Address, Amount, CompressedPublicKey, EcdsaSighashType, OutPoint,
    ScriptBuf, Sequence, Transaction, TxIn, TxOut, Txid, Witness,
};
use lwk_wollet::btc::addr::ChainAddressParams;
use serde_json::Value;

/// P2WPKH dust (sats): change at or below it goes to the fee, as the kit does.
const DUST: u64 = 294;

/// Coin lists read at once, as the kit's own reads.
const CONCURRENCY: usize = 8;

/// One coin of the phrase's Bitcoin keys: where it is, what it holds, whether
/// its transaction is in a block, and the key that spends it (the change chain
/// or the receive chain, and its index).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Coin {
    pub outpoint: OutPoint,
    pub value: u64,
    pub confirmed: bool,
    pub internal: bool,
    pub index: u32,
}

/// The coins esplora lists for the address of key (`internal`, `index`)
/// (`GET /address/:a/utxo`), each with whether its transaction is in a block. A
/// coin with no `status.confirmed` of `true` is taken as unconfirmed; an entry
/// that does not read is left out, and so is never spent.
pub fn parse_utxos(list: &Value, internal: bool, index: u32) -> Vec<Coin> {
    list.as_array()
        .map(|a| a.as_slice())
        .unwrap_or_default()
        .iter()
        .filter_map(|u| {
            let txid = Txid::from_str(u.get("txid")?.as_str()?).ok()?;
            let vout = u32::try_from(u.get("vout")?.as_u64()?).ok()?;
            let value = u.get("value")?.as_u64()?;
            let confirmed = u.pointer("/status/confirmed").and_then(Value::as_bool) == Some(true);
            Some(Coin { outpoint: OutPoint { txid, vout }, value, confirmed, internal, index })
        })
        .collect()
}

/// What the confirmed coins hold, in sats: all a board may spend.
pub fn confirmed_sats(coins: &[Coin]) -> Result<u64, String> {
    coins
        .iter()
        .filter(|c| c.confirmed)
        .try_fold(0u64, |acc, c| acc.checked_add(c.value).ok_or_else(|| "confirmed BTC total overflow".into()))
}

/// What the coins still in the mempool hold, in sats.
pub fn unconfirmed_sats(coins: &[Coin]) -> Result<u64, String> {
    coins
        .iter()
        .filter(|c| !c.confirmed)
        .try_fold(0u64, |acc, c| acc.checked_add(c.value).ok_or_else(|| "unconfirmed BTC total overflow".into()))
}

/// vbytes of a transaction spending `nin` P2WPKH inputs to outputs whose
/// scripts are `outs` bytes long: 9 bytes of value and length besides each
/// script, so 31 for P2WPKH (the kit's figure) and 43 for P2TR (a board's
/// funding address), which the kit counted as 31.
fn vbytes(nin: usize, outs: &[usize]) -> u64 {
    let out: usize = outs.iter().map(|l| 9 + l).sum();
    (10.75 + 68.0 * nin as f64 + out as f64).ceil() as u64
}

fn fee_at(rate: f64, nin: usize, outs: &[usize]) -> u64 {
    (vbytes(nin, outs) as f64 * rate).ceil() as u64
}

/// The rate asked, or the kit's default for none.
fn rate_of(fee_rate: f64) -> f64 {
    if fee_rate > 0.0 {
        fee_rate
    } else {
        lwk_wollet::btc::DEFAULT_FEERATE
    }
}

/// The fee of spending `nin` P2WPKH coins whole to one output whose script is
/// `dest_len` bytes long, with no change, at `fee_rate` sat/vB: what a board's
/// funding pays to drain every confirmed coin, priced for as many inputs as
/// there are coins (the web wallet's `boardAmount` `chainFee`, `10.75 + 68 n +
/// 43` vB to a taproot output). Paying everything less this fee, [`select`]
/// spends every coin and takes exactly this fee.
pub fn drain_fee(nin: usize, fee_rate: f64, dest_len: usize) -> u64 {
    fee_at(rate_of(fee_rate), nin, &[dest_len])
}

/// [`drain_fee`] of `nin` coins to the address `dest_addr`, read on the kit's
/// network.
pub fn drain_fee_to(params: &ChainAddressParams, dest_addr: &str, nin: u32, fee_rate: f64) -> Result<u64, String> {
    if nin == 0 {
        return Err("no confirmed BTC to move".into());
    }
    let dest = destination(params, dest_addr)?;
    Ok(drain_fee(nin as usize, fee_rate, dest.script_pubkey().len()))
}

/// The coins a payment spends, its fee, and its change (0 for none).
#[derive(Debug, PartialEq, Eq)]
pub struct Selection {
    pub coins: Vec<Coin>,
    pub fee: u64,
    pub change: u64,
}

/// The kit's selection, over the confirmed coins alone: the largest first
/// until they cover `amount` and the fee at `fee_rate` sat/vB with a change
/// output; change at or below dust goes to the fee. When every coin is taken
/// and does not cover a change output's fee besides (a drain: everything less
/// [`drain_fee`]), the payment has no change and what is left over goes to the
/// fee. `dest_len` and `change_len` are the lengths of the destination's and
/// the change's scripts. A coin still in the mempool is never taken, however
/// large.
pub fn select(coins: &[Coin], amount: u64, fee_rate: f64, dest_len: usize, change_len: usize) -> Result<Selection, String> {
    if amount == 0 {
        return Err("enter an amount greater than zero".into());
    }
    let rate = rate_of(fee_rate);
    let mut pool: Vec<&Coin> = coins.iter().filter(|c| c.confirmed).collect();
    if pool.is_empty() {
        return Err("no confirmed BTC to move".into());
    }
    // Largest first; equal coins in a fixed order, so the same coins build the same transaction.
    pool.sort_by(|a, b| {
        b.value.cmp(&a.value).then_with(|| (a.outpoint.txid, a.outpoint.vout).cmp(&(b.outpoint.txid, b.outpoint.vout)))
    });
    let with_change = [dest_len, change_len];
    let mut sel: Vec<Coin> = Vec::new();
    let mut sum: u64 = 0;
    for c in pool {
        sel.push(c.clone());
        sum = sum.checked_add(c.value).ok_or_else(|| "confirmed BTC total overflow".to_string())?;
        let need = amount
            .checked_add(fee_at(rate, sel.len(), &with_change))
            .ok_or_else(|| "amount + fee overflow".to_string())?;
        if sum >= need {
            break;
        }
    }
    let fee = fee_at(rate, sel.len(), &with_change);
    if let Some(need) = amount.checked_add(fee) {
        if sum >= need && sum - need > DUST {
            return Ok(Selection { coins: sel, fee, change: sum - need });
        }
    }
    // No change output: what it would hold is dust, or less than the output itself costs (a
    // drain of every coin, priced without one). It goes to the fee.
    let min_need = amount
        .checked_add(fee_at(rate, sel.len(), &[dest_len]))
        .ok_or_else(|| "amount + fee overflow".to_string())?;
    if sum < min_need {
        return Err("insufficient confirmed BTC for amount + fee".into());
    }
    Ok(Selection { coins: sel, fee: sum - amount, change: 0 })
}

/// The phrase's BIP84 account on the Bitcoin side, `m/84'/{coin_type}'/0'`:
/// the kit's keys (its master is SwSigner's, byte for byte).
fn account(mnemonic: &str, params: &ChainAddressParams) -> Result<Xpriv, String> {
    let signer = lwk_signer::SwSigner::new(mnemonic, params.coin_type == 0).map_err(|e| format!("{e:?}"))?;
    let path = DerivationPath::from_str(&format!("m/84h/{}h/0h", params.coin_type)).map_err(|e| e.to_string())?;
    signer.derive_xprv(&path).map_err(|e| format!("{e:?}"))
}

struct Key {
    sk: SecretKey,
    pk: CompressedPublicKey,
    address: Address,
}

fn key(secp: &Secp256k1<All>, account: &Xpriv, params: &ChainAddressParams, internal: bool, index: u32) -> Result<Key, String> {
    let path = [ChildNumber::Normal { index: internal as u32 }, ChildNumber::Normal { index }];
    let sk = account.derive_priv(secp, &path).map_err(|e| e.to_string())?.private_key;
    let pk = CompressedPublicKey(sk.public_key(secp));
    Ok(Key { sk, pk, address: Address::p2wpkh(&pk, params.hrp) })
}

/// Builds and signs the payment of `amount` to `dest` from the coins of `sel`,
/// its change to the change key `change_index`: the kit's transaction (version
/// 2, no lock time, every input replaceable), from confirmed coins only.
#[allow(clippy::too_many_arguments)]
fn build_signed(
    secp: &Secp256k1<All>,
    account: &Xpriv,
    params: &ChainAddressParams,
    dest: &Address,
    amount: u64,
    sel: &Selection,
    change_index: u32,
) -> Result<Transaction, String> {
    let mut output = vec![TxOut { value: Amount::from_sat(amount), script_pubkey: dest.script_pubkey() }];
    if sel.change > 0 {
        let change = key(secp, account, params, true, change_index)?;
        output.push(TxOut { value: Amount::from_sat(sel.change), script_pubkey: change.address.script_pubkey() });
    }
    signed(secp, account, params, &sel.coins, output, LockTime::ZERO)
}

/// The transaction of `coins` to `output`, signed: version 2, every input replaceable.
fn signed(
    secp: &Secp256k1<All>,
    account: &Xpriv,
    params: &ChainAddressParams,
    coins: &[Coin],
    output: Vec<TxOut>,
    lock_time: LockTime,
) -> Result<Transaction, String> {
    let keys = coins.iter().map(|c| key(secp, account, params, c.internal, c.index)).collect::<Result<Vec<_>, _>>()?;
    let input = coins
        .iter()
        .map(|c| TxIn {
            previous_output: c.outpoint,
            script_sig: ScriptBuf::new(),
            sequence: Sequence(0xffff_fffd),
            witness: Witness::new(),
        })
        .collect();
    let mut tx = Transaction { version: Version::TWO, lock_time, input, output };
    let mut witnesses = Vec::with_capacity(keys.len());
    {
        let mut cache = SighashCache::new(&tx);
        for (i, (c, k)) in coins.iter().zip(keys.iter()).enumerate() {
            let hash = cache
                .p2wpkh_signature_hash(i, &k.address.script_pubkey(), Amount::from_sat(c.value), EcdsaSighashType::All)
                .map_err(|e| e.to_string())?;
            let sig = secp.sign_ecdsa(&Message::from_digest(hash.to_byte_array()), &k.sk);
            let sig = lwk_wollet::bitcoin::ecdsa::Signature { signature: sig, sighash_type: EcdsaSighashType::All };
            witnesses.push(Witness::p2wpkh(&sig, &k.pk.0));
        }
    }
    for (txin, w) in tx.input.iter_mut().zip(witnesses) {
        txin.witness = w;
    }
    Ok(tx)
}

/// The phrase's Bitcoin coins as they stand, and the next change index: the
/// kit's gap scan says how far the keys reach, and every address in that
/// window is read for its coins. A list that cannot be read fails the whole
/// read, so a figure is never made of part of the coins.
pub struct Coins {
    pub coins: Vec<Coin>,
    pub change_next: u32,
}

fn fetch_list(client: &reqwest::blocking::Client, base: &str, addr: &str) -> Result<Value, String> {
    let r = client.get(format!("{base}/address/{addr}/utxo")).send().map_err(|e| format!("the UTXOs at {addr}: {e}"))?;
    if !r.status().is_success() {
        return Err(format!("the UTXOs at {addr}: HTTP {}", r.status()));
    }
    r.json::<Value>().map_err(|e| format!("the UTXOs at {addr}: {e}"))
}

pub fn gather(params: &ChainAddressParams, mnemonic: &str, t4_api: &str) -> Result<Coins, String> {
    gather_with(&Secp256k1::new(), &account(mnemonic, params)?, params, mnemonic, t4_api)
}

fn gather_with(secp: &Secp256k1<All>, account: &Xpriv, params: &ChainAddressParams, mnemonic: &str, t4_api: &str) -> Result<Coins, String> {
    let base = t4_api.trim_end_matches('/');
    let scan = lwk_wollet::btc::wallet::scan(params, mnemonic, base).map_err(|e| format!("{e:?}"))?;
    let lim = scan.scan_limit.max(scan.change_next + 1);
    let mut slots = Vec::with_capacity(lim as usize * 2);
    for internal in [false, true] {
        for i in 0..lim {
            slots.push((internal, i, key(secp, account, params, internal, i)?.address.to_string()));
        }
    }
    let client = reqwest::blocking::Client::builder()
        .timeout(std::time::Duration::from_secs(30))
        .build()
        .map_err(|e| e.to_string())?;
    let mut coins = Vec::new();
    for chunk in slots.chunks(CONCURRENCY) {
        let lists: Vec<Result<Value, String>> = std::thread::scope(|s| {
            let client = &client;
            let handles: Vec<_> = chunk.iter().map(|(_, _, a)| s.spawn(move || fetch_list(client, base, a))).collect();
            handles.into_iter().map(|h| h.join().unwrap_or_else(|_| Err("a UTXO list read failed".into()))).collect()
        });
        for ((internal, i, _), list) in chunk.iter().zip(lists) {
            coins.extend(parse_utxos(&list?, *internal, *i));
        }
    }
    Ok(Coins { coins, change_next: scan.change_next })
}

/// A payment of `amount_sats` to `dest_addr` at `fee_rate` sat/vB, built and
/// signed (not broadcast) from confirmed coins only: the kit's `prepare`, its
/// coins those [`gather`] reads as confirmed. `(transaction, fee)`.
pub fn prepare(
    params: &ChainAddressParams,
    mnemonic: &str,
    t4_api: &str,
    dest_addr: &str,
    amount_sats: u64,
    fee_rate: f64,
) -> Result<(Transaction, u64), String> {
    let dest = destination(params, dest_addr)?;
    let secp = Secp256k1::new();
    let account = account(mnemonic, params)?;
    let got = gather_with(&secp, &account, params, mnemonic, t4_api)?;
    let change_len = key(&secp, &account, params, true, got.change_next)?.address.script_pubkey().len();
    let sel = select(&got.coins, amount_sats, fee_rate, dest.script_pubkey().len(), change_len)?;
    let tx = build_signed(&secp, &account, params, &dest, amount_sats, &sel, got.change_next)?;
    Ok((tx, sel.fee))
}

fn destination(params: &ChainAddressParams, addr: &str) -> Result<Address, String> {
    Address::from_str(addr.trim())
        .map_err(|_| "invalid Bitcoin address".to_string())?
        .require_network(params.network)
        .map_err(|_| "address is not a Bitcoin testnet (tb1) address".to_string())
}

/// The transaction's hex and txid, as the kit answers them.
pub fn hex_and_txid(tx: &Transaction) -> (String, String) {
    (serialize_hex(tx), tx.compute_txid().to_string())
}

/// Every Bitcoin UTXO of the phrase with its address, largest first.
pub fn listed(params: &ChainAddressParams, mnemonic: &str, t4_api: &str) -> Result<Vec<(Coin, String)>, String> {
    let (secp, account) = (Secp256k1::new(), account(mnemonic, params)?);
    let mut coins = gather_with(&secp, &account, params, mnemonic, t4_api)?.coins;
    coins.sort_by(|a, b| b.value.cmp(&a.value).then_with(|| a.outpoint.cmp(&b.outpoint)));
    coins
        .into_iter()
        .map(|c| key(&secp, &account, params, c.internal, c.index).map(|k| (c, k.address.to_string())))
        .collect()
}

/// The most UTXOs one consolidation spends: about 27 kvB, well under the 100 kvB nodes relay.
pub const MOST_JOINED: usize = 400;

/// Which UTXOs a consolidation spends, and what it leaves: the web wallet's `planConsolidation`.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct ConsolidationPlan {
    /// "one": fewer than two are confirmed. "small": they are worth less than the fee to join them.
    pub refused: Option<&'static str>,
    pub join: Vec<Coin>,
    pub fee: u64,
    pub out: u64,
    pub waiting: u32,
    pub small: u32,
    pub more: u32,
}

pub fn plan_consolidation(coins: &[Coin], fee_rate: f64) -> ConsolidationPlan {
    const OWN: usize = 22; // the wallet's own P2WPKH script
    let sure: Vec<&Coin> = coins.iter().filter(|c| c.confirmed).collect();
    let each = ((vbytes(2, &[OWN]) - vbytes(1, &[OWN])) as f64 * rate_of(fee_rate)).ceil() as u64;
    let mut worth: Vec<Coin> = sure.iter().filter(|c| c.value > each).map(|c| (*c).clone()).collect();
    worth.sort_by(|a, b| b.value.cmp(&a.value).then_with(|| a.outpoint.cmp(&b.outpoint)));
    let mut plan = ConsolidationPlan {
        waiting: (coins.len() - sure.len()) as u32,
        small: (sure.len() - worth.len()) as u32,
        more: worth.len().saturating_sub(MOST_JOINED) as u32,
        ..Default::default()
    };
    worth.truncate(MOST_JOINED);
    let (fee, total) = (drain_fee(worth.len(), fee_rate, OWN), worth.iter().map(|c| c.value).sum::<u64>());
    if sure.len() < 2 {
        plan.refused = Some("one");
    } else if worth.len() < 2 || total <= fee + DUST {
        plan.refused = Some("small");
    } else {
        (plan.join, plan.fee, plan.out) = (worth, fee, total - fee);
    }
    plan
}

/// The plan of the wallet's UTXOs as they stand and, unless refused, its signed transaction to the
/// next change address, with that address.
pub fn consolidate(
    params: &ChainAddressParams,
    mnemonic: &str,
    t4_api: &str,
    fee_rate: f64,
) -> Result<(ConsolidationPlan, Option<(Transaction, String)>), String> {
    let (secp, account) = (Secp256k1::new(), account(mnemonic, params)?);
    let got = gather_with(&secp, &account, params, mnemonic, t4_api)?;
    let plan = plan_consolidation(&got.coins, fee_rate);
    let made = match plan.refused {
        Some(_) => None,
        None => Some(signed_consolidation(&secp, &account, params, &plan, got.change_next)?),
    };
    Ok((plan, made))
}

fn signed_consolidation(
    secp: &Secp256k1<All>,
    account: &Xpriv,
    params: &ChainAddressParams,
    plan: &ConsolidationPlan,
    change_next: u32,
) -> Result<(Transaction, String), String> {
    let to = key(secp, account, params, true, change_next)?.address;
    let out = vec![TxOut { value: Amount::from_sat(plan.out), script_pubkey: to.script_pubkey() }];
    Ok((signed(secp, account, params, &plan.join, out, LockTime::ZERO)?, to.to_string()))
}

/// What a payment-lock swap's payment may weigh without its witness: the claim's fees are priced
/// for no more (`pl::check_own_payment`). With a change output that is seven coins.
fn swap_inputs_most() -> usize {
    // version, counts, lock time: 10. A P2WSH output 43, a P2WPKH change 31, an input 41.
    (lwk_wollet::btc::paylock::MAX_OWN_PAYMENT_BYTES - 10 - 43 - 31) / 41
}

/// The coins that pay `sats` to a payment lock's receiving address (P2WSH) at `fee_rate`: confirmed
/// ones that are not `held` (`txid:vout`, of a payment signed and not sent), few enough that the
/// claim proves the payment within its fees.
fn swap_select(coins: &[Coin], sats: u64, fee_rate: f64, held: &[String]) -> Result<Selection, String> {
    let free: Vec<Coin> = coins.iter().filter(|c| !held.contains(&c.outpoint.to_string())).cloned().collect();
    let short = "Your confirmed BTC does not cover this amount and the network fee. Bitcoin you received a moment ago can be used after its first confirmation.";
    let sel = select(&free, sats, fee_rate, 34, 22).map_err(|_| short.to_string())?;
    if sel.coins.len() > swap_inputs_most() {
        return Err("Your BTC is split into too many pieces (UTXOs) for one swap. Swap a smaller amount, or join them first: open More, Your UTXOs, and press Consolidate UTXOs. You can swap after one Bitcoin confirmation.".into());
    }
    Ok(sel)
}

pub fn swap_payment_coins(params: &ChainAddressParams, mnemonic: &str, t4_api: &str, sats: u64, fee_rate: f64, held: &[String]) -> Result<Selection, String> {
    swap_select(&gather(params, mnemonic, t4_api)?.coins, sats, fee_rate, held)
}

/// A payment-lock swap's payment and the transaction that takes it back, both signed.
pub struct SwapPayment {
    pub hex: String,
    pub txid: String,
    pub fee: u64,
    pub inputs: Vec<String>,
    pub cancel_hex: String,
    pub cancel_txid: String,
}

/// Builds and signs the payment of `terms`, its lock time at the floor, and its cancel at three
/// times its fee (so it is mined in the blocks left to it), to the change address after its own.
pub fn swap_payment(
    params: &ChainAddressParams,
    mnemonic: &str,
    t4_api: &str,
    terms: &lwk_wollet::btc::paylock::PayLockTerms,
    fee_rate: f64,
    held: &[String],
) -> Result<SwapPayment, String> {
    let secp = Secp256k1::new();
    let account = account(mnemonic, params)?;
    let got = gather_with(&secp, &account, params, mnemonic, t4_api)?;
    let sel = swap_select(&got.coins, terms.price_sat, fee_rate, held)?;
    signed_swap(&secp, &account, params, terms, &sel, got.change_next)
}

fn signed_swap(
    secp: &Secp256k1<All>,
    account: &Xpriv,
    params: &ChainAddressParams,
    terms: &lwk_wollet::btc::paylock::PayLockTerms,
    sel: &Selection,
    change_next: u32,
) -> Result<SwapPayment, String> {
    use lwk_wollet::btc::paylock as pl;
    let mut outs = vec![TxOut { value: Amount::from_sat(terms.price_sat), script_pubkey: terms.receive_script_pubkey() }];
    if sel.change > 0 {
        let change = key(secp, account, params, true, change_next)?.address.script_pubkey();
        outs.push(TxOut { value: Amount::from_sat(sel.change), script_pubkey: change });
    }
    let floor = LockTime::from_height(terms.floor).map_err(|e| e.to_string())?;
    let pay = signed(secp, account, params, &sel.coins, outs, floor)?;
    let values: Vec<u64> = sel.coins.iter().map(|c| c.value).collect();
    let raw = lwk_wollet::bitcoin::consensus::encode::serialize(&pay);
    let back = key(secp, account, params, true, change_next + 1)?.address.script_pubkey();
    let fee = (sel.fee * 3).max(pl::cancel_fee_floor(&raw, &values, back.clone()).map_err(|e| e.to_string())?);
    let undo = pl::cancel_template(&raw, &values, back, fee, terms.deadline).map_err(|e| e.to_string())?;
    let undo = signed(secp, account, params, &sel.coins, undo.output, undo.lock_time)?;
    let ((hex, txid), (cancel_hex, cancel_txid)) = (hex_and_txid(&pay), hex_and_txid(&undo));
    Ok(SwapPayment { hex, txid, fee: sel.fee, inputs: sel.coins.iter().map(|c| c.outpoint.to_string()).collect(), cancel_hex, cancel_txid })
}

/// The script of the wallet's next change address: where a swap's bitcoin is moved to.
pub fn change_script(params: &ChainAddressParams, mnemonic: &str, t4_api: &str) -> Result<ScriptBuf, String> {
    let scan = lwk_wollet::btc::wallet::scan(params, mnemonic, t4_api.trim_end_matches('/')).map_err(|e| format!("{e:?}"))?;
    Ok(key(&Secp256k1::new(), &account(mnemonic, params)?, params, true, scan.change_next)?.address.script_pubkey())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const MNEMONIC: &str = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about";

    fn coin(n: u8, value: u64, confirmed: bool) -> Coin {
        Coin {
            outpoint: OutPoint { txid: Txid::from_str(&format!("{:02x}", n).repeat(32)).unwrap(), vout: n as u32 },
            value,
            confirmed,
            internal: n % 2 == 1,
            index: n as u32,
        }
    }

    #[test]
    fn a_swap_payment_takes_few_coins_and_none_that_is_held() {
        let coins: Vec<Coin> = (1..=12).map(|n| coin(n, 10_000, true)).collect();
        assert_eq!(swap_inputs_most(), 7);
        assert_eq!(swap_select(&coins, 50_000, 1.0, &[]).unwrap().coins.len(), 6);
        assert!(swap_select(&coins, 80_000, 1.0, &[]).unwrap_err().contains("too many pieces (UTXOs)"));
        assert!(swap_select(&coins, 200_000, 1.0, &[]).unwrap_err().contains("does not cover"));
        let held = [coins[0].outpoint.to_string()];
        assert!(swap_select(&coins[..1], 5_000, 1.0, &held).unwrap_err().contains("does not cover"));
    }

    #[test]
    fn a_swap_payment_is_locked_at_the_floor_and_its_cancel_replaces_it() {
        use lwk_wollet::bitcoin::consensus::encode::deserialize_hex;
        let params = ChainAddressParams::testnet();
        let (secp, account) = (Secp256k1::new(), account(MNEMONIC, &params).unwrap());
        let (buyer, _, _) = crate::paylock::keys(MNEMONIC, 1).unwrap();
        let (_, seller, receive_key) = crate::paylock::keys(MNEMONIC, 2).unwrap();
        let t = json!({"asset": "2a515539da5e6a60caa7766ecd65bac0c10d15717ddd2088844ba58f4d04b9de", "atoms": 5, "price_sat": 40_000,
            "buyer": buyer, "seller": seller, "receive_key": receive_key, "floor": 100, "deadline": 110, "refund_at": 110});
        let terms = lwk_wollet::btc::paylock::PayLockTerms::from_json(&t).unwrap();
        // Seven coins with change: the heaviest payment taken.
        let coins: Vec<Coin> = (1..=7).map(|n| coin(n, 6_500, true)).collect();
        let sel = swap_select(&coins, 40_000, 1.0, &[]).unwrap();
        assert_eq!(sel.coins.len(), 7);
        assert!(sel.change > 0);
        let p = signed_swap(&secp, &account, &params, &terms, &sel, 3).unwrap();
        crate::paylock::check_payment(&t.to_string(), &p.hex).unwrap();
        let (pay, back): (Transaction, Transaction) = (deserialize_hex(&p.hex).unwrap(), deserialize_hex(&p.cancel_hex).unwrap());
        assert_eq!((pay.lock_time.to_consensus_u32(), back.lock_time.to_consensus_u32()), (100, 108));
        assert!(pay.input.iter().chain(&back.input).all(|i| i.sequence == Sequence(0xffff_fffd) && i.witness.len() == 2));
        assert_eq!(pay.input.iter().map(|i| i.previous_output).collect::<Vec<_>>(), back.input.iter().map(|i| i.previous_output).collect::<Vec<_>>());
        assert_eq!(back.output.len(), 1);
        assert_eq!(back.output[0].script_pubkey, key(&secp, &account, &params, true, 4).unwrap().address.script_pubkey());
        assert!(45_500 - back.output[0].value.to_sat() >= 3 * p.fee);
    }

    #[test]
    fn a_consolidation_joins_what_is_worth_joining() {
        // The web wallet's cases (utxos.test.mjs).
        let many = |n: u8, v: u64| (1..=n).map(|i| coin(i, v, true)).collect::<Vec<_>>();
        let mut c = many(9, 10_000);
        c.push(coin(50, 7_000, false));
        let p = plan_consolidation(&c, 2.0);
        assert_eq!((p.refused, p.join.len(), p.fee, p.fee + p.out), (None, 9, 1308, 90_000));
        assert_eq!((p.waiting, p.small, p.more), (1, 0, 0));
        let mut c = many(3, 10_000);
        c.extend([coin(60, 136, true), coin(61, 137, true)]); // 68 vB at 2 sat/vB
        let p = plan_consolidation(&c, 2.0);
        assert_eq!((p.join.len(), p.small), (4, 1));
        for (c, why) in [
            (vec![], "one"),
            (many(1, 50_000), "one"),
            (vec![coin(1, 50_000, true), coin(2, 50_000, false)], "one"),
            (many(5, 100), "small"),
            (vec![coin(1, 50_000, true), coin(2, 100, true)], "small"),
            (many(2, 300), "small"),
        ] {
            let p = plan_consolidation(&c, 2.0);
            assert_eq!((p.refused, p.join.len()), (Some(why), 0));
        }
    }

    #[test]
    fn a_very_large_wallet_is_joined_a_part_at_a_time() {
        let mut c: Vec<Coin> = (0..MOST_JOINED as u32 + 30)
            .map(|i| Coin { outpoint: OutPoint { vout: i, ..coin(1, 0, true).outpoint }, ..coin(1, 5_000, true) })
            .collect();
        c.push(coin(9, 90_000, true));
        let p = plan_consolidation(&c, 1.0);
        assert_eq!((p.join.len(), p.join[0].value, p.more), (MOST_JOINED, 90_000, 31));
    }

    #[test]
    fn a_consolidation_pays_the_wallet_alone_at_the_rate_asked() {
        let params = ChainAddressParams::testnet();
        let (secp, account) = (Secp256k1::new(), account(MNEMONIC, &params).unwrap());
        for rate in [1.0, 2.0, 7.5] {
            let c: Vec<Coin> = (1..=40).map(|n| coin(n, 10_000, true)).collect();
            let p = plan_consolidation(&c, rate);
            let (tx, to) = signed_consolidation(&secp, &account, &params, &p, 3).unwrap();
            assert_eq!((tx.input.len(), tx.output.len(), tx.output[0].value.to_sat()), (40, 1, p.out));
            let own = key(&secp, &account, &params, true, 3).unwrap().address;
            assert_eq!((tx.output[0].script_pubkey.clone(), to), (own.script_pubkey(), own.to_string()));
            assert!(tx.input.iter().all(|i| i.sequence == Sequence(0xffff_fffd)));
            assert!(p.fee as f64 / tx.vsize() as f64 >= rate, "{} for {} at {rate}", p.fee, tx.vsize());
        }
    }

    /// A board's funding address is P2TR: 34 bytes of script.
    const P2TR: usize = 34;
    const P2WPKH: usize = 22;

    #[test]
    fn keys_are_the_kits() {
        let params = ChainAddressParams::testnet();
        let secp = Secp256k1::new();
        let account = account(MNEMONIC, &params).unwrap();
        for (internal, i) in [(false, 0), (false, 7), (true, 0), (true, 3)] {
            assert_eq!(
                key(&secp, &account, &params, internal, i).unwrap().address.to_string(),
                lwk_wollet::btc::address(&params, MNEMONIC, internal, i).unwrap(),
                "{internal} {i}"
            );
        }
    }

    #[test]
    fn reads_each_coins_confirmation() {
        let list = json!([
            {"txid": "11".repeat(32), "vout": 0, "value": 30_000, "status": {"confirmed": true, "block_height": 90}},
            {"txid": "22".repeat(32), "vout": 1, "value": 100_000, "status": {"confirmed": false}},
            {"txid": "33".repeat(32), "vout": 2, "value": 5_000},
            {"txid": "not a txid", "vout": 0, "value": 1},
            {"txid": "44".repeat(32), "value": 1},
        ]);
        let coins = parse_utxos(&list, true, 4);
        assert_eq!(coins.len(), 3);
        assert_eq!(coins.iter().map(|c| c.confirmed).collect::<Vec<_>>(), [true, false, false]);
        assert!(coins.iter().all(|c| c.internal && c.index == 4));
        assert_eq!(confirmed_sats(&coins).unwrap(), 30_000);
        assert_eq!(unconfirmed_sats(&coins).unwrap(), 105_000);
        assert!(parse_utxos(&json!({"error": "x"}), false, 0).is_empty());
    }

    #[test]
    fn only_unconfirmed_moves_nothing() {
        let coins = [coin(1, 100_000, false), coin(2, 50_000, false)];
        assert_eq!(confirmed_sats(&coins).unwrap(), 0);
        assert_eq!(select(&coins, 20_000, 2.0, P2TR, P2WPKH).unwrap_err(), "no confirmed BTC to move");
    }

    #[test]
    fn a_larger_unconfirmed_coin_is_never_taken() {
        // Largest first would take the unconfirmed 100 000 sat coin; only the confirmed are in.
        let coins = [coin(1, 100_000, false), coin(2, 30_000, true), coin(3, 20_000, true)];
        let s = select(&coins, 25_000, 2.0, P2TR, P2WPKH).unwrap();
        assert_eq!(s.coins, [coins[1].clone()]);
        assert!(s.coins.iter().all(|c| c.confirmed));
        assert_eq!(s.fee, fee_at(2.0, 1, &[P2TR, P2WPKH]));
        assert_eq!(s.change, 30_000 - 25_000 - s.fee);
        // Past one coin: the next confirmed one, never the unconfirmed.
        let s = select(&coins, 40_000, 2.0, P2TR, P2WPKH).unwrap();
        assert_eq!(s.coins, [coins[1].clone(), coins[2].clone()]);
    }

    #[test]
    fn what_only_unconfirmed_coins_would_cover_is_refused() {
        let coins = [coin(1, 100_000, false), coin(2, 30_000, true)];
        assert_eq!(select(&coins, 30_000, 2.0, P2TR, P2WPKH).unwrap_err(), "insufficient confirmed BTC for amount + fee");
        assert_eq!(select(&coins, 0, 2.0, P2TR, P2WPKH).unwrap_err(), "enter an amount greater than zero");
    }

    #[test]
    fn every_confirmed_coin_drained_leaves_the_unconfirmed_one_and_dust_goes_to_the_fee() {
        let coins = [coin(1, 100_000, false), coin(2, 30_000, true), coin(3, 20_000, true)];
        let fee = fee_at(2.0, 2, &[P2TR, P2WPKH]);
        let s = select(&coins, 50_000 - fee, 2.0, P2TR, P2WPKH).unwrap();
        assert_eq!(s.coins, [coins[1].clone(), coins[2].clone()]);
        assert_eq!((s.change, s.fee), (0, fee));
        // Change at or below dust goes to the fee.
        let s = select(&coins, 50_000 - fee - 200, 2.0, P2TR, P2WPKH).unwrap();
        assert_eq!((s.change, s.fee), (0, fee + 200));
        // Past what a change output's fee leaves, the payment has none: the drain's own fee.
        let drain = drain_fee(2, 2.0, P2TR);
        let s = select(&coins, 50_000 - drain, 2.0, P2TR, P2WPKH).unwrap();
        assert_eq!((s.coins.len(), s.change, s.fee), (2, 0, drain));
        // One sat more than the confirmed coins cover is refused, the unconfirmed coin left alone.
        assert_eq!(
            select(&coins, 50_000 - drain + 1, 2.0, P2TR, P2WPKH).unwrap_err(),
            "insufficient confirmed BTC for amount + fee"
        );
    }

    /// The board drains every confirmed coin, its fee priced for that many inputs: one, three or
    /// ten coins, the payment of everything less [`drain_fee`] is built, spends every coin and
    /// pays exactly that fee. Priced for one input and 200 sat more, as it was, the drain of three
    /// coins or more was refused at every pass.
    #[test]
    fn draining_every_confirmed_coin_pays_its_own_fee_however_many() {
        let old = fee_at(2.0, 1, &[P2TR, P2WPKH]) + 200;
        for n in [1u8, 2, 3, 4, 10] {
            let mut coins: Vec<Coin> = (1..=n).map(|i| coin(i, 9_000 + 1_000 * i as u64, true)).collect();
            coins.push(coin(n + 1, 500_000, false));
            let have = confirmed_sats(&coins).unwrap();
            let fee = drain_fee(n as usize, 2.0, P2TR);
            assert_eq!(fee, 2 * (10.75f64 + 68.0 * n as f64 + 43.0).ceil() as u64, "the web wallet's chainFee, {n} coins");
            let s = select(&coins, have - fee, 2.0, P2TR, P2WPKH).unwrap_or_else(|e| panic!("{n} coins: {e}"));
            assert_eq!(s.coins.len(), n as usize, "every confirmed coin, {n}");
            assert!(s.coins.iter().all(|c| c.confirmed));
            assert_eq!((s.change, s.fee), (0, fee), "{n} coins");
            assert!(select(&coins, have - fee + 1, 2.0, P2TR, P2WPKH).is_err(), "{n} coins, one sat more");
            // The old sizing fits one or two coins only.
            assert_eq!(select(&coins, have - old, 2.0, P2TR, P2WPKH).is_ok(), n < 3, "{n} coins at the old fee");
        }
    }

    /// Ten confirmed coins drained, built and signed: the fee priced for ten inputs pays at least
    /// the rate asked on the transaction as signed.
    #[test]
    fn a_drain_of_ten_coins_signed_pays_its_rate() {
        let params = ChainAddressParams::testnet();
        let secp = Secp256k1::new();
        let account = account(MNEMONIC, &params).unwrap();
        let dest = destination(&params, "tb1pqqqqp399et2xygdj5xreqhjjvcmzhxw4aywxecjdzew6hylgvsesf3hn0c").unwrap();
        let coins: Vec<Coin> = (1..=10).map(|i| coin(i, 3_000 * i as u64, true)).collect();
        let have = confirmed_sats(&coins).unwrap();
        let fee = drain_fee_to(&params, &dest.to_string(), 10, 2.0).unwrap();
        assert_eq!(fee, drain_fee(10, 2.0, P2TR));
        let sel = select(&coins, have - fee, 2.0, dest.script_pubkey().len(), P2WPKH).unwrap();
        let tx = build_signed(&secp, &account, &params, &dest, have - fee, &sel, 5).unwrap();
        assert_eq!((tx.input.len(), tx.output.len()), (10, 1));
        assert_eq!(tx.output[0].value, Amount::from_sat(have - fee));
        assert!(fee as f64 / tx.vsize() as f64 >= 2.0, "{} sat for {} vB", fee, tx.vsize());
    }

    #[test]
    fn the_drain_fee_reads_its_address() {
        let params = ChainAddressParams::testnet();
        let taproot = "tb1pqqqqp399et2xygdj5xreqhjjvcmzhxw4aywxecjdzew6hylgvsesf3hn0c";
        assert_eq!(drain_fee_to(&params, taproot, 3, 2.0), Ok(drain_fee(3, 2.0, P2TR)));
        assert_eq!(
            drain_fee_to(&params, "tb1qw508d6qejxtdg4y5r3zarvary0c5xw7kxpjzsx", 3, 2.0),
            Ok(drain_fee(3, 2.0, P2WPKH))
        );
        assert_eq!(drain_fee_to(&params, taproot, 0, 2.0).unwrap_err(), "no confirmed BTC to move");
        assert!(drain_fee_to(&params, "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4", 3, 2.0).is_err());
        assert!(drain_fee_to(&params, "hello", 3, 2.0).is_err());
    }

    #[test]
    fn a_board_funding_is_sized_for_its_taproot_output() {
        assert_eq!(vbytes(1, &[P2WPKH, P2WPKH]), 141);
        assert_eq!(vbytes(1, &[P2TR, P2WPKH]), 153);
        assert_eq!(vbytes(2, &[P2TR]), 190);
    }

    #[test]
    fn builds_and_signs_from_the_confirmed_coins_alone() {
        let params = ChainAddressParams::testnet();
        let secp = Secp256k1::new();
        let account = account(MNEMONIC, &params).unwrap();
        // A taproot destination, as a board's funding is.
        let dest = destination(&params, "tb1pqqqqp399et2xygdj5xreqhjjvcmzhxw4aywxecjdzew6hylgvsesf3hn0c").unwrap();
        let coins = [coin(1, 100_000, false), coin(2, 30_000, true), coin(4, 20_000, true)];
        let sel = select(&coins, 45_000, 2.0, dest.script_pubkey().len(), P2WPKH).unwrap();
        let tx = build_signed(&secp, &account, &params, &dest, 45_000, &sel, 5).unwrap();
        let spent: Vec<_> = tx.input.iter().map(|i| i.previous_output).collect();
        assert_eq!(spent, [coins[1].outpoint, coins[2].outpoint]);
        assert!(tx.input.iter().all(|i| i.sequence == Sequence(0xffff_fffd) && i.witness.len() == 2));
        assert_eq!(tx.output[0].value, Amount::from_sat(45_000));
        assert_eq!(tx.output[0].script_pubkey, dest.script_pubkey());
        assert_eq!(tx.output.len(), 2);
        assert_eq!(tx.output[1].script_pubkey, key(&secp, &account, &params, true, 5).unwrap().address.script_pubkey());
        assert_eq!(50_000 - 45_000 - tx.output[1].value.to_sat(), sel.fee);
        // Each input is signed by the key of its own coin.
        for (i, c) in tx.input.iter().zip(sel.coins.iter()) {
            let k = key(&secp, &account, &params, c.internal, c.index).unwrap();
            assert_eq!(i.witness.nth(1).unwrap(), &k.pk.0.serialize()[..]);
        }
        // Its fee rate is what was asked, the taproot output counted.
        assert!(sel.fee as f64 / tx.vsize() as f64 >= 2.0 - 0.05, "{} sat for {} vB", sel.fee, tx.vsize());
        // The same coins build the same transaction.
        let again = build_signed(&secp, &account, &params, &dest, 45_000, &sel, 5).unwrap();
        assert_eq!(hex_and_txid(&tx), hex_and_txid(&again));
    }

    #[test]
    fn refuses_an_address_of_another_chain() {
        let params = ChainAddressParams::testnet();
        assert!(destination(&params, "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4").is_err());
        assert!(destination(&params, "hello").is_err());
        assert!(destination(&params, " tb1qw508d6qejxtdg4y5r3zarvary0c5xw7kxpjzsx ").is_ok());
    }

    #[test]
    fn checked_totals_reject_overflowing_explorer_values() {
        let confirmed = vec![coin(0, u64::MAX, true), coin(1, 1, true)];
        assert!(confirmed_sats(&confirmed).is_err());
        assert!(select(&confirmed, u64::MAX, 2.0, 34, 22).is_err());
        let unconfirmed = vec![coin(0, u64::MAX, false), coin(1, 1, false)];
        assert!(unconfirmed_sats(&unconfirmed).is_err());
    }
}
