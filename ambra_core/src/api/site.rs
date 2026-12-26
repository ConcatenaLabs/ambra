//! A paired site's own transactions (the provider protocol's `getNetwork`, `getUtxos`, `signPset`
//! and `broadcast`; the extension's `doc/PROVIDER.md`), for a site such as Pignus that composes a
//! loan's transaction from the wallet's coins and has the wallet sign its part.
//!
//! What the approval shows is what is signed. The kit reads the PSET (`Wollet::signing_scope`)
//! from two things only: the transaction its signer will sign, witnesses aside, and the wallet's
//! own records (its unspent coins by outpoint, its scripts). Every key origin a site wrote is taken
//! off first, so nothing a site writes beside the transaction is read as a fact. [`site_sign_pset`]
//! reads the PSET again, signs nothing unless it gives the digest the approval showed, adds the
//! wallet's own key origins for the coins it signs, signs exactly those coins with the hash types
//! the reading allowed, and takes every origin off again before the PSET goes back. This is the
//! web wallet's page channel and the extension's `signSitePset` (the kit's `Wollet.signingScope`
//! and `Signer.signScoped`), natively.
//!
//! A refusal is an answer, not an error: `{ "refusal": { code, input, sighash, sighashName, name,
//! message } }`, its `code` the kit's, for the app to word (`pset_scope.dart`, the extension's
//! `src/psetscope.js`).

use std::str::FromStr;

use anyhow::Result;
use lwk_signer::SwSigner;
use lwk_wollet::bitcoin::hex::FromHex;
use lwk_wollet::clients::blocking::BlockchainBackend;
use lwk_wollet::elements::pset::PartiallySignedTransaction;
use lwk_wollet::elements::{Address, Script, Transaction};
use serde_json::{json, Value};

use super::{clear_scan_marks, err, esplora_client, finalize_signed, rerr, with_synced_wollet};

/// The longest PSET a site may hand over, in base64 characters: a loan's transaction is a few
/// kilobytes; anything near this is refused unread.
pub const SITE_PSET_MAX: usize = 1_000_000;

/// The network a site's contract instance names as its chain (`getNetwork`).
pub struct SiteNetwork {
    /// The network's name (`sequentia-testnet`)
    pub network: String,
    /// Its genesis block hash, display hex
    pub genesis: String,
}

/// `getNetwork`: the network's name and its genesis block hash.
#[flutter_rust_bridge::frb(sync)]
pub fn site_network() -> SiteNetwork {
    let n = crate::sequentia_testnet();
    SiteNetwork { network: n.as_str().to_string(), genesis: n.genesis_hash().to_string() }
}

/// One of the wallet's coins on the chain in the clear, as `getUtxos` answers it.
pub struct SiteUtxo {
    pub txid: String,
    pub vout: u32,
    /// The asset id, display hex
    pub asset: String,
    /// Atoms, as a string
    pub value: String,
    /// The coin's script, hex
    pub script_pubkey: String,
    /// The coin's address in the clear (`tb1…`)
    pub address: String,
    /// The block that holds it, or none while it waits
    pub height: Option<u32>,
}

/// `getUtxos`: the coins a site's transaction can have this wallet sign — every coin the wallet
/// holds unspent and could spend (its staking key's included, a reward the next block may not
/// spend left out: the same coins [`site_pset_scope`] signs), whose asset and amount are in the
/// clear. A blinded coin is left out: a transaction a site composes in the clear cannot spend it.
pub fn site_utxos(mnemonic: String, esplora_url: String) -> Result<Vec<SiteUtxo>> {
    with_synced_wollet(&mnemonic, &esplora_url, utxos_of)
}

/// What [`site_pset_scope`] reads of `pset` against the wallet's records, or why it signs nothing,
/// as JSON: `{ refusal: null, signedTxid, lockTime, lockTimeBinds, digest, signed: [...], outputs:
/// [{ index, script, address, mine, hiddenToWallet, fee, asset, value }], covered, balance,
/// coversAllOutputs, fees: [{ asset, value }], coversAllInputs, issuances: [...] }` (the kit's
/// `Wollet.signingScope`, with each output's address in the clear when its script has one), or `{
/// refusal: { code, ... } }`. `allow_sighash` lists the hash types besides `all` the site declared,
/// by the kit's names. `digest` carries a canonical encoding of the complete reading, including
/// the kit digest, for approval. The wallet is synced first, so its records are the chain's now.
pub fn site_pset_scope(mnemonic: String, esplora_url: String, pset: String, allow_sighash: Vec<String>) -> Result<String> {
    with_synced_wollet(&mnemonic, &esplora_url, |w| Ok(scope_answer(w, &pset, &allow_sighash).to_string()))
}

/// Signs `pset` as [`site_pset_scope`] read it: the reading is made again, with every key origin
/// taken off, and nothing is signed unless its complete reading gives the approval token
/// `shown_digest` (including the kit digest). Answers `{ "pset": base64 }`,
/// signed for exactly the coins the reading named, with no key origin on it, neither finalized nor
/// broadcast; or `{ "refusal": { code, ... } }` (the kit's codes, and `digest-mismatch`,
/// `not-all-signed`), with nothing signed.
pub fn site_sign_pset(
    mnemonic: String,
    esplora_url: String,
    pset: String,
    allow_sighash: Vec<String>,
    shown_digest: String,
) -> Result<String> {
    let signer = SwSigner::new(&mnemonic, false).map_err(rerr)?;
    with_synced_wollet(&mnemonic, &esplora_url, |w| {
        Ok(sign_answer(w, &signer, &pset, &allow_sighash, &shown_digest).to_string())
    })
}

/// `broadcast`: relays a transaction a site already had signed, a PSET (finalized by this wallet:
/// each signature it carries becomes its input's witness; an input the site witnessed itself stays
/// as it is) or a raw transaction. Returns the txid. Nothing is signed here.
pub fn site_broadcast(mnemonic: String, esplora_url: String, pset: Option<String>, hex: Option<String>) -> Result<String> {
    let tx = broadcast_tx(&mnemonic, pset.as_deref(), hex.as_deref())?;
    let client = esplora_client(&esplora_url).map_err(rerr)?;
    let txid = client.broadcast(&tx).map_err(rerr)?;
    clear_scan_marks();
    Ok(txid.to_string())
}

/// The transaction [`site_broadcast`] sends: exactly one of a PSET (base64) or a raw transaction (hex).
fn broadcast_tx(mnemonic: &str, pset: Option<&str>, hex: Option<&str>) -> Result<Transaction> {
    match (pset.map(str::trim).filter(|s| !s.is_empty()), hex.map(str::trim).filter(|s| !s.is_empty())) {
        (Some(p), None) => {
            if p.len() > SITE_PSET_MAX {
                return Err(err("the transaction is too large".into()));
            }
            finalize_signed(mnemonic, p)
        }
        (None, Some(h)) => {
            if h.len() > 2 * SITE_PSET_MAX || h.len() % 2 != 0 || !h.bytes().all(|b| b.is_ascii_hexdigit()) {
                return Err(err("hex must be a transaction in hex".into()));
            }
            let bytes = Vec::<u8>::from_hex(h).map_err(rerr)?;
            lwk_wollet::elements::encode::deserialize(&bytes).map_err(|e| err(format!("hex is not a transaction: {e}")))
        }
        (Some(_), Some(_)) => Err(err("give pset or hex, not both".into())),
        (None, None) => Err(err("pset or hex is required".into())),
    }
}

fn utxos_of(w: &lwk_wollet::Wollet) -> Result<Vec<SiteUtxo>> {
    use lwk_wollet::elements::confidential::{AssetBlindingFactor, ValueBlindingFactor};
    let params = crate::sequentia_testnet().address_params();
    let mut out = vec![];
    for u in w.spendable_utxos().map_err(rerr)? {
        let s = &u.unblinded;
        if s.asset_bf != AssetBlindingFactor::zero() || s.value_bf != ValueBlindingFactor::zero() {
            continue;
        }
        let address = Address::from_script(&u.script_pubkey, None, params)
            .map(|a| a.to_string())
            .unwrap_or_else(|| u.address.to_unconfidential().to_string());
        out.push(SiteUtxo {
            txid: u.outpoint.txid.to_string(),
            vout: u.outpoint.vout,
            asset: s.asset.to_string(),
            value: s.value.to_string(),
            script_pubkey: lwk_wollet::elements::hex::ToHex::to_hex(u.script_pubkey.as_bytes()),
            address,
            height: u.height,
        });
    }
    // Largest first, then by outpoint: the same list for the same coins.
    out.sort_by(|a, b| {
        let (va, vb) = (a.value.parse::<u64>().unwrap_or(0), b.value.parse::<u64>().unwrap_or(0));
        vb.cmp(&va).then_with(|| a.txid.cmp(&b.txid)).then_with(|| a.vout.cmp(&b.vout))
    });
    Ok(out)
}

/// A refusal as the app reads it: a stable code to word, and a neutral sentence.
fn refusal_json(code: &str, input: Option<usize>, sighash: Option<u32>, name: Option<&str>, message: String) -> Value {
    json!({
        "code": code,
        "input": input,
        "sighash": sighash,
        "sighashName": sighash.map(lwk_common::sighash_type_name),
        "name": name,
        "message": message,
    })
}

fn refused(r: Value) -> Value {
    json!({ "refusal": r })
}

fn scope_refusal(r: &lwk_wollet::ScopeRefusal) -> Value {
    refused(refusal_json(r.code(), r.input(), r.sighash(), None, r.to_string()))
}

fn unreadable() -> Value {
    refused(refusal_json("unreadable", None, None, None, "the PSET gives no transaction".into()))
}

/// The values of the hash types a site declared besides `all`, or the refusal of a name.
fn allowed_sighash(names: &[String]) -> std::result::Result<Vec<u32>, Value> {
    names
        .iter()
        .map(|n| {
            lwk_common::allowed_sighash_from_name(n)
                .map_err(|r| refused(refusal_json(r.code(), None, None, Some(r.name()), r.to_string())))
        })
        .collect()
}

/// The site's PSET with every key origin taken off, or none when it is not one.
fn read_pset(b64: &str) -> Option<PartiallySignedTransaction> {
    let t = b64.trim();
    if t.is_empty() || t.len() > SITE_PSET_MAX {
        return None;
    }
    let mut p = PartiallySignedTransaction::from_str(t).ok()?;
    lwk_wollet::strip_key_origins(&mut p);
    Some(p)
}

/// The address of an output's script, in the clear, or null when it has none (a data record, a
/// fee).
fn script_address(script_hex: &str) -> Value {
    let Ok(bytes) = Vec::<u8>::from_hex(script_hex) else { return Value::Null };
    if bytes.is_empty() {
        return Value::Null;
    }
    match Address::from_script(&Script::from(bytes), None, crate::sequentia_testnet().address_params()) {
        Some(a) => Value::String(a.to_string()),
        None => Value::Null,
    }
}

/// The kit's reading as JSON (the wasm `Wollet.signingScope`'s shape), each output with its
/// address.
fn scope_json(s: &lwk_wollet::SigningScope) -> Value {
    json!({
        "refusal": null,
        "signedTxid": s.signed_txid.to_string(),
        "lockTime": s.lock_time,
        "lockTimeBinds": s.lock_time_binds,
        "digest": s.digest,
        "signed": s.signed.iter().map(|c| json!({
            "index": c.index,
            "outpoint": c.outpoint.to_string(),
            "asset": c.asset.to_string(),
            "value": c.value.to_string(),
            "sighash": c.sighash,
            "sighashName": c.sighash_name,
            "output": c.output,
            "thisInputOnly": c.this_input_only,
            "sequence": c.sequence,
            "relativeLock": c.relative_lock.map(|l| match l {
                lwk_wollet::RelativeLock::Blocks(n) => json!({ "blocks": n }),
                lwk_wollet::RelativeLock::Seconds(n) => json!({ "seconds": n }),
            }),
        })).collect::<Vec<_>>(),
        "outputs": s.outputs.iter().map(|o| json!({
            "index": o.index,
            "script": o.script,
            "address": if o.fee { Value::Null } else { script_address(&o.script) },
            "mine": o.mine,
            "hiddenToWallet": o.hidden_to_wallet,
            "fee": o.fee,
            "asset": o.asset.map(|a| a.to_string()),
            "value": o.value.map(|v| v.to_string()),
        })).collect::<Vec<_>>(),
        "covered": s.covered,
        "balance": s.balance.iter().map(|(a, v)| (a.to_string(), json!(v.to_string()))).collect::<serde_json::Map<_, _>>(),
        "coversAllOutputs": s.covers_all_outputs,
        "fees": s.fees.iter().map(|(a, v)| json!({ "asset": a.to_string(), "value": v.to_string() })).collect::<Vec<_>>(),
        "coversAllInputs": s.covers_all_inputs,
        "issuances": s.issuances.iter().map(|i| json!({
            "index": i.index,
            "asset": i.asset.to_string(),
            "amount": i.amount.map(|v| v.to_string()),
            "token": i.token.to_string(),
            "tokenAmount": i.token_amount.map(|v| v.to_string()),
            "reissuance": i.reissuance,
        })).collect::<Vec<_>>(),
    })
}

/// Bound every clear amount before the kit performs signed balance arithmetic.
fn checked_amounts(p: &PartiallySignedTransaction) -> Result<()> {
    use lwk_wollet::elements::{confidential, AssetId, TxOut};
    use std::collections::BTreeMap;
    fn add(sum: &mut u64, value: u64) -> Result<()> {
        *sum = sum
            .checked_add(value)
            .filter(|v| *v <= i64::MAX as u64)
            .ok_or_else(|| {
                err("The transaction contains an amount or total that is too large.".into())
            })?;
        Ok(())
    }
    fn amount(
        sums: &mut BTreeMap<Option<AssetId>, u64>,
        asset: Option<AssetId>,
        value: Option<u64>,
    ) -> Result<()> {
        if let Some(v) = value {
            add(sums.entry(asset).or_default(), v)?;
        }
        Ok(())
    }
    fn output(sums: &mut BTreeMap<Option<AssetId>, u64>, o: &TxOut) -> Result<()> {
        let asset = match o.asset {
            confidential::Asset::Explicit(a) => Some(a),
            _ => None,
        };
        let value = match o.value {
            confidential::Value::Explicit(v) => Some(v),
            _ => None,
        };
        amount(sums, asset, value)
    }
    let mut witnesses = BTreeMap::new();
    let mut previous = BTreeMap::new();
    let mut metadata = BTreeMap::new();
    for i in p.inputs() {
        if let Some(o) = &i.witness_utxo {
            output(&mut witnesses, o)?;
        }
        if let Some(tx) = &i.non_witness_utxo {
            // Validate all supplied amounts, and sum the referenced coins separately.
            for o in &tx.output {
                output(&mut BTreeMap::new(), o)?;
            }
            if let Some(o) = tx.output.get(i.previous_output_index as usize) {
                output(&mut previous, o)?;
            }
        }
        amount(&mut metadata, i.asset, i.amount)?;
        for v in [
            i.issuance_value_amount,
            i.issuance_inflation_keys,
            i.pegin_value,
        ]
        .into_iter()
        .flatten()
        {
            add(&mut 0, v)?;
        }
    }
    // A mixture of witness and non-witness coins must also fit together.
    let mut inputs = BTreeMap::new();
    for i in p.inputs() {
        let o = i.witness_utxo.as_ref().or_else(|| {
            i.non_witness_utxo
                .as_ref()
                .and_then(|tx| tx.output.get(i.previous_output_index as usize))
        });
        if let Some(o) = o {
            output(&mut inputs, o)?;
        }
    }
    let mut outputs = BTreeMap::new();
    let mut fees = 0;
    for o in p.outputs() {
        amount(&mut outputs, o.asset, o.amount)?;
        if o.script_pubkey.is_empty() {
            if let Some(v) = o.amount {
                add(&mut fees, v)?;
            }
        }
    }
    Ok(())
}

fn amount_refusal(e: anyhow::Error) -> Value {
    refused(refusal_json(
        "amount-too-large",
        None,
        None,
        None,
        e.to_string(),
    ))
}

/// The token contains the complete reading, including the kit's original digest.
/// Object keys are sorted recursively, independent of serde feature unification.
fn canonical_reading(v: &Value) -> String {
    fn sorted(v: &Value) -> Value {
        match v {
            Value::Object(m) => {
                let ordered: std::collections::BTreeMap<_, _> = m.iter().collect();
                Value::Object(
                    ordered
                        .into_iter()
                        .map(|(k, v)| (k.clone(), sorted(v)))
                        .collect(),
                )
            }
            Value::Array(a) => Value::Array(a.iter().map(sorted).collect()),
            _ => v.clone(),
        }
    }
    sorted(v).to_string()
}

fn approval_json(scope: &lwk_wollet::SigningScope) -> Value {
    let mut reading = scope_json(scope);
    let token = canonical_reading(&reading);
    reading["digest"] = json!(token);
    reading
}

/// [`site_pset_scope`] against a wallet as it is.
fn scope_answer(w: &lwk_wollet::Wollet, pset: &str, allow_sighash: &[String]) -> Value {
    let allowed = match allowed_sighash(allow_sighash) {
        Ok(a) => a,
        Err(r) => return r,
    };
    let Some(p) = read_pset(pset) else { return unreadable() };
    if let Err(e) = checked_amounts(&p) { return amount_refusal(e); }
    match w.signing_scope(&p, &allowed) {
        Ok(scope) => approval_json(&scope),
        Err(r) => scope_refusal(&r),
    }
}

/// [`site_sign_pset`] against a wallet as it is (the kit's `sign_scoped_with`).
fn sign_answer(w: &lwk_wollet::Wollet, signer: &SwSigner, pset: &str, allow_sighash: &[String], shown_digest: &str) -> Value {
    let allowed = match allowed_sighash(allow_sighash) {
        Ok(a) => a,
        Err(r) => return r,
    };
    let Some(mut p) = read_pset(pset) else { return unreadable() };
    if let Err(e) = checked_amounts(&p) { return amount_refusal(e); }
    let scope = match w.signing_scope(&p, &allowed) {
        Ok(s) => s,
        Err(r) => return scope_refusal(&r),
    };
    if shown_digest.is_empty() || canonical_reading(&scope_json(&scope)) != shown_digest {
        return refused(refusal_json(
            "digest-mismatch",
            None,
            None,
            None,
            "the PSET does not give the reading shown; nothing is signed".into(),
        ));
    }
    if let Err(e) = w.add_details(&mut p) {
        return refused(refusal_json("unreadable", None, None, None, format!("{e}")));
    }
    let only: Vec<usize> = scope.signed.iter().map(|c| c.index).collect();
    let added = match signer.sign_filtered(&mut p, Some(&only), Some(&allowed)) {
        Ok(n) => n,
        Err(lwk_signer::SignError::SighashRefused(r)) => {
            return refused(refusal_json(r.code(), Some(r.input()), Some(r.sighash()), None, r.to_string()))
        }
        Err(e) => return refused(refusal_json("not-all-signed", None, None, None, format!("{e}"))),
    };
    if added as usize != only.len() {
        return refused(refusal_json(
            "not-all-signed",
            None,
            None,
            None,
            "not every coin of the reading could be signed; nothing is returned".into(),
        ));
    }
    lwk_wollet::strip_key_origins(&mut p);
    json!({ "pset": p.to_string() })
}

#[cfg(test)]
mod tests {
    //! The site's PSET read and signed against a wallet as the app builds it, offline: its coins
    //! applied as transactions no block has taken yet.
    use super::*;
    use lwk_wollet::elements::confidential::{self, AssetBlindingFactor, ValueBlindingFactor};
    use lwk_wollet::elements::hashes::Hash;
    use lwk_wollet::elements::pset::PsbtSighashType;
    use lwk_wollet::elements::{AssetId, LockTime, OutPoint, Sequence, TxIn, TxOut, TxOutSecrets, TxOutWitness, Txid};

    const WORDS: &str = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about";
    const OTHER_WORDS: &str = "legal winner thank year wave sausage worth useful legal winner thank yellow";
    const COIN: u64 = 6_000_000;
    const GOLD: [u8; 32] = [0x11; 32];
    /// Another party's script (P2WPKH of 0x77…).
    const THEIRS: [u8; 22] = [
        0x00, 0x14, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77,
        0x77, 0x77, 0x77, 0x77,
    ];

    fn policy() -> AssetId {
        *crate::sequentia_testnet().policy_asset()
    }
    fn gold() -> AssetId {
        AssetId::from_slice(&GOLD).unwrap()
    }
    fn theirs() -> Script {
        Script::from(THEIRS.to_vec())
    }
    fn explicit(script: Script, asset: AssetId, value: u64) -> TxOut {
        TxOut {
            asset: confidential::Asset::Explicit(asset),
            value: confidential::Value::Explicit(value),
            nonce: confidential::Nonce::Null,
            script_pubkey: script,
            witness: TxOutWitness::default(),
        }
    }

    /// The wallet of `words` as the app builds it, with its first receive address known, holding
    /// one explicit coin of [`COIN`] tSEQ and one of [`COIN`] GOLD there, and one blinded tSEQ
    /// coin. Returns the wallet and its three coins' outpoints (tSEQ, GOLD, blinded).
    fn wallet(words: &str) -> (lwk_wollet::Wollet, [OutPoint; 3]) {
        let descriptor = crate::descriptor_from_mnemonic(words).unwrap();
        let mut w = super::super::checked_wollet(words, &descriptor).unwrap();
        let first = w.address(Some(0)).unwrap().address().script_pubkey();
        let n = lwk_wollet::bitcoin::bip32::ChildNumber::from_normal_idx(0).unwrap();
        w.apply_update(lwk_wollet::Update {
            version: 4,
            wollet_status: w.status(),
            new_txs: lwk_wollet::DownloadTxResult::default(),
            txid_height_new: vec![],
            txid_height_delete: vec![],
            timestamps: vec![],
            scripts_with_blinding_pubkey: vec![(lwk_wollet::Chain::External, n, first.clone(), None)],
            tip: lwk_wollet::elements::BlockHeader {
                version: 0,
                prev_blockhash: lwk_wollet::elements::BlockHash::all_zeros(),
                merkle_root: lwk_wollet::elements::TxMerkleNode::all_zeros(),
                time: 0,
                height: 0,
                ext: lwk_wollet::elements::BlockExtData::default(),
                bitcoin_anchor: Some((0, lwk_wollet::elements::BlockHash::all_zeros())),
                pos_witness: Default::default(),
            },
            unspent: vec![],
            last_unused: lwk_wollet::clients::LastUnused::default(),
        })
        .unwrap();
        let mut ops = vec![];
        for (k, asset) in [policy(), gold()].into_iter().enumerate() {
            let from = OutPoint::new(Txid::all_zeros(), 100 + k as u32);
            let tx = Transaction {
                version: 2,
                lock_time: LockTime::ZERO,
                input: vec![TxIn { previous_output: from, ..Default::default() }],
                output: vec![explicit(first.clone(), asset, COIN)],
            };
            ops.push(OutPoint::new(tx.txid(), 0));
            w.apply_transaction(tx).unwrap();
        }
        // A blinded coin to the wallet's own confidential address.
        let blinded = blinded_to(&w, COIN);
        let tx = Transaction {
            version: 2,
            lock_time: LockTime::ZERO,
            input: vec![TxIn { previous_output: OutPoint::new(Txid::all_zeros(), 200), ..Default::default() }],
            output: vec![blinded],
        };
        ops.push(OutPoint::new(tx.txid(), 0));
        w.apply_transaction(tx).unwrap();
        (w, [ops[0], ops[1], ops[2]])
    }

    fn mine(w: &lwk_wollet::Wollet) -> Script {
        w.address(Some(0)).unwrap().address().script_pubkey()
    }

    /// A PSET a site built: the wallet's tSEQ coin in, 4_000_000 to another party, 1_990_000 back
    /// to the wallet, 10_000 fee. Only `PSBT_IN_WITNESS_UTXO` on the input, as a site writes it.
    fn site_pset(w: &lwk_wollet::Wollet, op: OutPoint) -> PartiallySignedTransaction {
        let tx = Transaction {
            version: 2,
            lock_time: LockTime::ZERO,
            input: vec![TxIn { previous_output: op, sequence: Sequence::MAX, ..Default::default() }],
            output: vec![
                explicit(theirs(), policy(), 4_000_000),
                explicit(mine(w), policy(), 1_990_000),
                TxOut::new_fee(10_000, policy()),
            ],
        };
        let mut p = PartiallySignedTransaction::from_tx(tx);
        p.inputs_mut()[0].witness_utxo = Some(explicit(mine(w), policy(), COIN));
        p
    }

    fn code(v: &Value) -> String {
        v["refusal"]["code"].as_str().unwrap_or("").to_string()
    }
    fn signer() -> SwSigner {
        SwSigner::new(WORDS, false).unwrap()
    }

    #[test]
    fn oversized_amounts_and_sums_are_refused_before_scope() {
        let (w, [op, _, _]) = wallet(WORDS);
        for kind in 0..5 {
            let mut p = site_pset(&w, op);
            match kind {
                0 => p.outputs_mut()[0].amount = Some(i64::MAX as u64 + 1),
                1 => {
                    p.outputs_mut()[0].amount = Some(i64::MAX as u64);
                    p.outputs_mut()[1].amount = Some(1);
                }
                2 => {
                    p.inputs_mut()[0].witness_utxo.as_mut().unwrap().value =
                        confidential::Value::Explicit(u64::MAX)
                }
                3 => {
                    let mut i = p.inputs()[0].clone();
                    i.witness_utxo.as_mut().unwrap().value =
                        confidential::Value::Explicit(i64::MAX as u64);
                    p.add_input(i);
                }
                _ => {
                    p.outputs_mut()[0].script_pubkey = Script::new();
                    p.outputs_mut()[0].asset = Some(gold());
                    p.outputs_mut()[0].amount = Some(i64::MAX as u64);
                }
            }
            assert!(checked_amounts(&p).is_err());
            assert_eq!(
                code(&scope_answer(&w, &p.to_string(), &[])),
                "amount-too-large"
            );
            assert_eq!(
                code(&sign_answer(&w, &signer(), &p.to_string(), &[], "old")),
                "amount-too-large"
            );
        }
    }

    #[test]
    fn refreshed_output_ownership_refuses_the_original_approval() {
        let (mut w, [op, _, _]) = wallet(WORDS);
        let n = lwk_wollet::bitcoin::bip32::ChildNumber::from_normal_idx(20).unwrap();
        let fresh = w.address(Some(20)).unwrap().address().script_pubkey();
        let mut p = site_pset(&w, op);
        p.outputs_mut()[0].script_pubkey = fresh.clone();
        let bytes = p.to_string();
        let before = w.signing_scope(&p, &[]).unwrap();
        assert!(!before.outputs[0].mine);
        let shown = scope_answer(&w, &bytes, &[]);
        w.apply_update(lwk_wollet::Update {
            version: 4,
            wollet_status: w.status(),
            new_txs: lwk_wollet::DownloadTxResult::default(),
            txid_height_new: vec![],
            txid_height_delete: vec![],
            timestamps: vec![],
            scripts_with_blinding_pubkey: vec![(
                lwk_wollet::Chain::External,
                n,
                fresh.clone(),
                None,
            )],
            tip: lwk_wollet::elements::BlockHeader {
                version: 0,
                prev_blockhash: lwk_wollet::elements::BlockHash::all_zeros(),
                merkle_root: lwk_wollet::elements::TxMerkleNode::all_zeros(),
                time: 0,
                height: 0,
                ext: lwk_wollet::elements::BlockExtData::default(),
                bitcoin_anchor: Some((0, lwk_wollet::elements::BlockHash::all_zeros())),
                pos_witness: Default::default(),
            },
            unspent: vec![],
            last_unused: lwk_wollet::clients::LastUnused::default(),
        })
        .unwrap();
        let after = w.signing_scope(&p, &[]).unwrap();
        assert!(after.outputs[0].mine);
        assert_ne!(before.balance, after.balance);
        assert_eq!(before.digest, after.digest);
        assert_eq!(bytes, p.to_string());
        assert_eq!(
            code(&sign_answer(
                &w,
                &signer(),
                &bytes,
                &[],
                shown["digest"].as_str().unwrap()
            )),
            "digest-mismatch"
        );
    }

    #[test]
    fn every_displayed_wallet_field_is_bound_to_approval() {
        let (w, [op, _, _]) = wallet(WORDS);
        let p = site_pset(&w, op).to_string();
        let shown = scope_answer(&w, &p, &[]);
        let original: Value = serde_json::from_str(shown["digest"].as_str().unwrap()).unwrap();
        for field in ["mine", "hiddenToWallet", "balance", "address"] {
            let mut changed = original.clone();
            match field {
                "balance" => changed["balance"] = json!({ policy().to_string(): "123" }),
                "address" => changed["outputs"][1][field] = json!("different address"),
                _ => {
                    changed["outputs"][1][field] =
                        json!(!original["outputs"][1][field].as_bool().unwrap())
                }
            }
            assert_eq!(changed["digest"], original["digest"]);
            assert_eq!(
                code(&sign_answer(
                    &w,
                    &signer(),
                    &p,
                    &[],
                    &canonical_reading(&changed)
                )),
                "digest-mismatch"
            );
        }
    }

    #[test]
    fn network_is_the_chains() {
        let n = site_network();
        assert_eq!(n.network, "sequentia-testnet");
        assert_eq!(n.genesis, "ddd11d54c87a2bd94400fd31ce05d8e1110bb4b78e7103f738342086fc4ea92e");
    }

    #[test]
    fn utxos_are_the_coins_in_the_clear() {
        let (w, [seq, gold_op, blinded]) = wallet(WORDS);
        let u = utxos_of(&w).unwrap();
        assert_eq!(u.len(), 2, "the blinded coin is left out");
        let ids: Vec<(String, u32)> = u.iter().map(|c| (c.txid.clone(), c.vout)).collect();
        assert!(ids.contains(&(seq.txid.to_string(), 0)));
        assert!(ids.contains(&(gold_op.txid.to_string(), 0)));
        assert!(!ids.contains(&(blinded.txid.to_string(), 0)));
        for c in &u {
            assert_eq!(c.value, COIN.to_string());
            assert!(c.address.starts_with("tb1q"), "{}", c.address);
            assert_eq!(c.script_pubkey, lwk_wollet::elements::hex::ToHex::to_hex(mine(&w).as_bytes()));
            assert_eq!(c.height, None);
        }
        assert!(u.iter().any(|c| c.asset == gold().to_string()));
        assert_eq!(u[0].address, crate::receive_address(&w, 0).unwrap(), "the shared tb1 address");
    }

    #[test]
    fn scope_reads_what_the_wallet_pays_and_receives_from_the_bytes() {
        let (w, [seq, ..]) = wallet(WORDS);
        let p = site_pset(&w, seq);
        let s = scope_answer(&w, &p.to_string(), &[]);
        assert!(s["refusal"].is_null(), "{s}");
        assert_eq!(s["signed"].as_array().unwrap().len(), 1);
        assert_eq!(s["signed"][0]["value"], COIN.to_string());
        assert_eq!(s["signed"][0]["sighashName"], "all");
        // You send 6_000_000 and receive 1_990_000 back: the balance is -4_010_000, the payment and
        // the fee.
        assert_eq!(s["balance"][policy().to_string()], "-4010000");
        assert_eq!(s["fees"][0]["value"], "10000");
        assert_eq!(s["coversAllOutputs"], true);
        assert_eq!(s["outputs"][0]["mine"], false);
        assert_eq!(s["outputs"][1]["mine"], true);
        assert_eq!(s["outputs"][2]["fee"], true);
        assert!(s["outputs"][2]["address"].is_null());
        let to = s["outputs"][0]["address"].as_str().unwrap();
        assert!(to.starts_with("tb1q"), "{to}");
        assert!(!s["digest"].as_str().unwrap().is_empty());
    }

    #[test]
    fn a_site_cannot_describe_the_wallets_coin_as_something_else() {
        let (w, [seq, ..]) = wallet(WORDS);
        // The witness utxo claims a bigger coin than the wallet holds.
        let mut p = site_pset(&w, seq);
        p.inputs_mut()[0].witness_utxo = Some(explicit(mine(&w), policy(), 60_000_000));
        assert_eq!(code(&scope_answer(&w, &p.to_string(), &[])), "witness-utxo-mismatch");
        // Or another asset.
        let mut p = site_pset(&w, seq);
        p.inputs_mut()[0].witness_utxo = Some(explicit(mine(&w), gold(), COIN));
        assert_eq!(code(&scope_answer(&w, &p.to_string(), &[])), "witness-utxo-mismatch");
    }

    /// An output blinded to the wallet's own confidential address: a commitment the wallet can open
    /// only through a range proof no signature covers.
    fn blinded_to(w: &lwk_wollet::Wollet, value: u64) -> TxOut {
        let addr = w.address(Some(0)).unwrap().address().clone();
        let spent = [TxOutSecrets::new(policy(), AssetBlindingFactor::zero(), COIN, ValueBlindingFactor::zero())];
        TxOut::new_not_last_confidential(&mut lwk_wollet::secp256k1::rand::thread_rng(), &lwk_wollet::EC, value, addr, policy(), &spent)
            .unwrap()
            .0
    }

    #[test]
    fn key_origins_a_site_writes_change_nothing() {
        let (w, [seq, ..]) = wallet(WORDS);
        let plain = scope_answer(&w, &site_pset(&w, seq).to_string(), &[]);
        // A key origin on the input naming another key, and one on the payment: the wallet takes
        // every origin off before it reads.
        let mut p = site_pset(&w, seq);
        let other = SwSigner::new(OTHER_WORDS, false).unwrap();
        let fp = lwk_common::Signer::fingerprint(&other).unwrap();
        let path: lwk_wollet::bitcoin::bip32::DerivationPath = "m/84h/1h/0h/0/0".parse().unwrap();
        let key = lwk_wollet::bitcoin::PublicKey::from_str("0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798").unwrap();
        p.inputs_mut()[0].bip32_derivation.insert(key, (fp, path.clone()));
        p.outputs_mut()[0].bip32_derivation.insert(key, (fp, path));
        let read = scope_answer(&w, &p.to_string(), &[]);
        assert_eq!(read["digest"], plain["digest"]);
        assert_eq!(read["balance"], plain["balance"]);
        assert_eq!(read["outputs"][0]["mine"], false, "an origin does not make a payment the wallet's");
    }

    #[test]
    fn a_blinded_payment_to_the_wallet_is_not_counted_whatever_amount_sits_beside_it() {
        let (w, [seq, ..]) = wallet(WORDS);
        let tx = Transaction {
            version: 2,
            lock_time: LockTime::ZERO,
            input: vec![TxIn { previous_output: seq, ..Default::default() }],
            output: vec![explicit(theirs(), policy(), 4_000_000), blinded_to(&w, 1_990_000), TxOut::new_fee(10_000, policy())],
        };
        let mut p = PartiallySignedTransaction::from_tx(tx);
        p.inputs_mut()[0].witness_utxo = Some(explicit(mine(&w), policy(), COIN));
        // The site writes an explicit amount beside the commitment, saying the wallet gets it all back.
        p.outputs_mut()[1].amount = Some(5_990_000);
        let s = scope_answer(&w, &p.to_string(), &[]);
        assert!(s["refusal"].is_null(), "{s}");
        assert_eq!(s["outputs"][1]["hiddenToWallet"], true);
        assert_eq!(s["outputs"][1]["mine"], false);
        assert!(s["outputs"][1]["value"].is_null(), "the commitment is read, not the amount beside it");
        assert_eq!(s["balance"][policy().to_string()], format!("-{COIN}"), "nothing hidden is counted as received");
    }

    #[test]
    fn none_of_the_wallets_coins_signs_nothing() {
        let (w, _) = wallet(WORDS);
        let tx = Transaction {
            version: 2,
            lock_time: LockTime::ZERO,
            input: vec![TxIn { previous_output: OutPoint::new(Txid::from_byte_array([9; 32]), 0), ..Default::default() }],
            output: vec![explicit(theirs(), policy(), 1), TxOut::new_fee(1, policy())],
        };
        let mut p = PartiallySignedTransaction::from_tx(tx);
        p.inputs_mut()[0].witness_utxo = Some(explicit(theirs(), policy(), 2));
        assert_eq!(code(&scope_answer(&w, &p.to_string(), &[])), "no-own-input");
    }

    #[test]
    fn a_coin_the_wallet_does_not_hold_unspent_is_refused() {
        let (w, _) = wallet(WORDS);
        let tx = Transaction {
            version: 2,
            lock_time: LockTime::ZERO,
            input: vec![TxIn { previous_output: OutPoint::new(Txid::from_byte_array([8; 32]), 0), ..Default::default() }],
            output: vec![explicit(theirs(), policy(), 1), TxOut::new_fee(1, policy())],
        };
        let mut p = PartiallySignedTransaction::from_tx(tx);
        // It says it pays the wallet, but the wallet holds no such coin.
        p.inputs_mut()[0].witness_utxo = Some(explicit(mine(&w), policy(), 2));
        assert_eq!(code(&scope_answer(&w, &p.to_string(), &[])), "coin-not-held");
    }

    #[test]
    fn unreadable_and_oversized_psets_sign_nothing() {
        let (w, _) = wallet(WORDS);
        for bad in ["", "not base64", "cHNldP8A", &"A".repeat(SITE_PSET_MAX + 4)] {
            assert_eq!(code(&scope_answer(&w, bad, &[])), "unreadable", "{}", &bad[..bad.len().min(20)]);
            assert_eq!(code(&sign_answer(&w, &signer(), bad, &[], "x")), "unreadable");
        }
    }

    #[test]
    fn hash_types_follow_the_rule_and_the_declaration() {
        let (w, [seq, ..]) = wallet(WORDS);
        let with = |t: u32| {
            let mut p = site_pset(&w, seq);
            p.inputs_mut()[0].sighash_type = Some(PsbtSighashType::from_u32(t));
            p.to_string()
        };
        // none: never
        assert_eq!(code(&scope_answer(&w, &with(0x02), &[])), "sighash-covers-no-output");
        assert_eq!(code(&scope_answer(&w, &with(0x82), &["all|anyonecanpay".into()])), "sighash-covers-no-output");
        // undeclared single|anyonecanpay: refused, naming it
        let r = scope_answer(&w, &with(0x83), &[]);
        assert_eq!(code(&r), "sighash-not-allowed");
        assert_eq!(r["refusal"]["sighashName"], "single|anyonecanpay");
        // declared: read, the signature covering only its coin and output 0
        let s = scope_answer(&w, &with(0x83), &["single|anyonecanpay".into()]);
        assert!(s["refusal"].is_null(), "{s}");
        assert_eq!(s["signed"][0]["output"], 0);
        assert_eq!(s["signed"][0]["thisInputOnly"], true);
        assert_eq!(s["coversAllOutputs"], false);
        // the rangeproof flag, and a name that is none or unknown
        assert_eq!(code(&scope_answer(&w, &with(0x41), &[])), "sighash-rangeproof-flag");
        assert_eq!(code(&scope_answer(&w, &with(0x01), &["none".into()])), "sighash-name-covers-no-output");
        assert_eq!(code(&scope_answer(&w, &with(0x01), &["most".into()])), "sighash-name-unknown");
    }

    #[test]
    fn a_blinded_fee_signs_nothing() {
        let (w, [seq, ..]) = wallet(WORDS);
        // A fee output (no script) whose amount is a commitment: the wallet cannot say what it pays.
        let mut fee = blinded_to(&w, 10_000);
        fee.script_pubkey = Script::new();
        let tx = Transaction {
            version: 2,
            lock_time: LockTime::ZERO,
            input: vec![TxIn { previous_output: seq, ..Default::default() }],
            output: vec![explicit(theirs(), policy(), 4_000_000), explicit(mine(&w), policy(), 1_990_000), fee],
        };
        let mut p = PartiallySignedTransaction::from_tx(tx);
        p.inputs_mut()[0].witness_utxo = Some(explicit(mine(&w), policy(), COIN));
        let r = scope_answer(&w, &p.to_string(), &[]);
        assert_eq!(code(&r), "fee-not-explicit");
        assert_eq!(r["refusal"]["input"], 2);
    }

    #[test]
    fn an_issuance_or_peg_in_on_the_wallets_coin_is_refused() {
        let (w, [seq, ..]) = wallet(WORDS);
        let mut p = site_pset(&w, seq);
        let mut tx = p.extract_tx().unwrap();
        tx.input[0].asset_issuance = lwk_wollet::elements::AssetIssuance {
            asset_entropy: [5; 32],
            amount: confidential::Value::Explicit(50),
            ..lwk_wollet::elements::AssetIssuance::null()
        };
        let mut q = PartiallySignedTransaction::from_tx(tx);
        q.inputs_mut()[0].witness_utxo = p.inputs_mut()[0].witness_utxo.take();
        assert_eq!(code(&scope_answer(&w, &q.to_string(), &[])), "issuance-on-own-coin");
    }

    #[test]
    fn signs_only_what_was_shown_and_hands_back_no_key_origin() {
        let (w, [seq, ..]) = wallet(WORDS);
        let p = site_pset(&w, seq).to_string();
        let shown = scope_answer(&w, &p, &[]);
        let digest = shown["digest"].as_str().unwrap();
        let a = sign_answer(&w, &signer(), &p, &[], digest);
        assert!(a["refusal"].is_null(), "{a}");
        let signed = PartiallySignedTransaction::from_str(a["pset"].as_str().unwrap()).unwrap();
        assert_eq!(signed.inputs()[0].partial_sigs.len(), 1, "the wallet's coin is signed");
        assert!(signed.inputs()[0].bip32_derivation.is_empty(), "no key origin goes back");
        assert!(signed.global.xpub.is_empty());
        for o in signed.outputs() {
            assert!(o.bip32_derivation.is_empty());
        }
        // The same transaction, signed: the reading is unchanged.
        assert_eq!(signed.extract_tx().unwrap().txid(), PartiallySignedTransaction::from_str(&p).unwrap().extract_tx().unwrap().txid());
        // And it finalizes and verifies as a spend of the wallet's coin.
        let mut f = signed.clone();
        let tx = w.finalize(&mut f).unwrap();
        assert!(!tx.input[0].witness.script_witness.is_empty());
    }

    #[test]
    fn a_pset_changed_after_it_was_shown_signs_nothing() {
        let (w, [seq, ..]) = wallet(WORDS);
        let shown = scope_answer(&w, &site_pset(&w, seq).to_string(), &[]);
        let digest = shown["digest"].as_str().unwrap().to_string();
        // The site swaps the payment for a bigger one to itself.
        let p = site_pset(&w, seq);
        let mut tx = p.extract_tx().unwrap();
        tx.output[0] = explicit(theirs(), policy(), 5_990_000);
        tx.output[1] = explicit(mine(&w), policy(), 0);
        let mut q = PartiallySignedTransaction::from_tx(tx);
        q.inputs_mut()[0].witness_utxo = p.inputs()[0].witness_utxo.clone();
        let a = sign_answer(&w, &signer(), &q.to_string(), &[], &digest);
        assert_eq!(code(&a), "digest-mismatch");
        assert!(a["pset"].is_null());
        // No digest at all signs nothing either.
        assert_eq!(code(&sign_answer(&w, &signer(), &site_pset(&w, seq).to_string(), &[], "")), "digest-mismatch");
    }

    #[test]
    fn another_phrase_cannot_sign_the_reading() {
        let (w, [seq, ..]) = wallet(WORDS);
        let p = site_pset(&w, seq).to_string();
        let digest = scope_answer(&w, &p, &[])["digest"].as_str().unwrap().to_string();
        let other = SwSigner::new(OTHER_WORDS, false).unwrap();
        let a = sign_answer(&w, &other, &p, &[], &digest);
        assert_eq!(code(&a), "not-all-signed");
    }

    #[test]
    fn a_declared_resting_order_signs_its_one_coin_and_payment() {
        let (w, [seq, gold_op, _]) = wallet(WORDS);
        // A resting order: the wallet's GOLD coin at input 0, signed single|anyonecanpay for the
        // tSEQ it wants at output 0. The taker's coin is not there yet.
        let tx = Transaction {
            version: 2,
            lock_time: LockTime::ZERO,
            input: vec![TxIn { previous_output: gold_op, ..Default::default() }],
            output: vec![explicit(mine(&w), policy(), 3_000_000)],
        };
        let mut p = PartiallySignedTransaction::from_tx(tx);
        p.inputs_mut()[0].witness_utxo = Some(explicit(mine(&w), gold(), COIN));
        p.inputs_mut()[0].sighash_type = Some(PsbtSighashType::from_u32(0x83));
        let allow = vec!["single|anyonecanpay".to_string()];
        let s = scope_answer(&w, &p.to_string(), &allow);
        assert!(s["refusal"].is_null(), "{s}");
        assert_eq!(s["balance"][gold().to_string()], format!("-{COIN}"));
        assert_eq!(s["balance"][policy().to_string()], "3000000");
        let a = sign_answer(&w, &signer(), &p.to_string(), &allow, s["digest"].as_str().unwrap());
        assert!(a["refusal"].is_null(), "{a}");
        let _ = seq;
        // Without the declaration the same request signs nothing.
        assert_eq!(code(&sign_answer(&w, &signer(), &p.to_string(), &[], s["digest"].as_str().unwrap())), "sighash-not-allowed");
    }

    #[test]
    fn broadcast_takes_one_of_pset_or_hex() {
        assert!(broadcast_tx(WORDS, None, None).unwrap_err().to_string().contains("pset or hex is required"));
        assert!(broadcast_tx(WORDS, Some("x"), Some("00")).unwrap_err().to_string().contains("not both"));
        assert!(broadcast_tx(WORDS, None, Some("zz")).unwrap_err().to_string().contains("hex must be"));
        assert!(broadcast_tx(WORDS, None, Some("abc")).unwrap_err().to_string().contains("hex must be"));
        assert!(broadcast_tx(WORDS, None, Some("00")).unwrap_err().to_string().contains("not a transaction"));
        // A raw transaction reads back as itself.
        let (w, [seq, ..]) = wallet(WORDS);
        let tx = site_pset(&w, seq).extract_tx().unwrap();
        let hex = lwk_wollet::elements::encode::serialize_hex(&tx);
        assert_eq!(broadcast_tx(WORDS, None, Some(&hex)).unwrap().txid(), tx.txid());
        // A signed PSET is finalized by the wallet.
        let p = site_pset(&w, seq).to_string();
        let digest = scope_answer(&w, &p, &[])["digest"].as_str().unwrap().to_string();
        let signed = sign_answer(&w, &signer(), &p, &[], &digest)["pset"].as_str().unwrap().to_string();
        let f = broadcast_tx(WORDS, Some(&signed), None).unwrap();
        assert_eq!(f.txid(), tx.txid());
        assert!(!f.input[0].witness.script_witness.is_empty());
    }
}
