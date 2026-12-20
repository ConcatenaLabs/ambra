//! Where a staking key stands, read through a stand-in explorer that answers exactly as the
//! public one does, against a small model of the chain: blocks, a mempool, records of this key and
//! of another, their moves and leaves, payouts and dust at the staking address, blocks taken back.
//!
//! The oracle is the model's own chain, never the reading's rule restated: the record in force is
//! the record of this key created in a block and spent by no transaction in a block. After every
//! step of every history the wallet's reading (`staking::read_staking`) must name exactly that
//! record, show a move or a leave of it waiting in the mempool (row 2), and never say "in no pool"
//! while the model has one: a reading may instead stop at its cap ("could not read").
//!
//! The explorer stand-in serves, from the model: `GET /delegation/:controller` at the explorer
//! origin (never under `/api`), and under both `/` and `/api`: `/blocks/tip/height`,
//! `/blocks/tip/hash`, `/block-height/:h`, `/tx/:txid` (404 for a transaction neither in a block
//! nor in the mempool), `/tx/:txid/outspend/:vout` (a spender in a block before one in the
//! mempool), `/scripthash/:hash/utxo` (unspent in a block or the mempool, leaving out a coin a
//! mempool transaction spends), `/scripthash/:hash/txs` (the mempool's transactions, newest first,
//! then 25 in blocks, newest first) and `/scripthash/:hash/txs/chain/:last` (the next 25 in blocks
//! after `last`).

use ambra_core::staking;
use lwk_wollet::elements::hashes::{sha256, Hash};
use lwk_wollet::elements::hex::ToHex;
use lwk_wollet::elements::secp256k1_zkp::{PublicKey, Secp256k1, SecretKey};
use lwk_wollet::elements::{opcodes::all::OP_RETURN, script::Builder, Script};
use lwk_wollet::sequentia_delegation::{
    delegation_txid_from_hex, p2wpkh_script_pubkey, parse_delegation_script, sequentia_delegation_script,
};
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};
use std::net::TcpListener;
use std::sync::{Arc, Mutex};

fn key(n: u8) -> Vec<u8> {
    let sk = SecretKey::from_slice(&[n; 32]).unwrap();
    PublicKey::from_secret_key(&Secp256k1::new(), &sk).serialize().to_vec()
}

#[derive(Clone, Debug)]
struct Out {
    spk: Script,
    value: u64,
}

#[derive(Clone, Debug)]
struct Tx {
    txid: String,
    ins: Vec<(String, u32)>,
    outs: Vec<Out>,
}

#[derive(Clone, Debug)]
struct Block {
    hash: String,
    txs: Vec<Tx>,
}

#[derive(Clone, Debug, Default)]
enum DelegationMode {
    /// Serves `GET /delegation/<controller>` from confirmed chainstate, as `delegation.js` does.
    #[default]
    Enabled,
    /// Answers `code` (404 or 405) so the wallet falls back to its 4-step reading.
    Absent(u16),
    /// Answers a fixed HTTP status and body on `/delegation/<controller>`.
    Custom(u16, String),
}

/// The model: blocks (height = index + 1) and a mempool, newest last.
#[derive(Default)]
struct Chain {
    blocks: Vec<Block>,
    mempool: Vec<Tx>,
    next: u64,
    /// An explorer answering badly: "no spent" (an outspend without `spent`), "not a list" (a
    /// history or a coin list that is no list), "no status" (a transaction without a status).
    bad: Option<&'static str>,
    delegation: DelegationMode,
    /// Every request path the stand-in received since last cleared.
    requests: Vec<String>,
    /// Optional override for `/scripthash/:hash/utxo` body.
    custom_utxo: Option<String>,
    /// Optional outpoint `(txid, vout)` whose `/outspend` names a phantom 404 spender.
    phantom_spender_for: Option<(String, u32)>,
    /// Take back the tip block right when `/txs/chain/:last` is requested (page-boundary reorg).
    reorg_on_chain_page: bool,
    /// Keep confirmed transactions within a block in forward insertion order on `/scripthash/:h/txs`.
    forward_within_block: bool,
    /// Block hash served at `/block-height/0` (genesis).
    genesis_hash: String,
    /// Optional override `(scripthash, status, body)` for `/scripthash/:hash/txs`.
    custom_scripthash_txs: Option<(String, u16, String)>,
    /// Return HTTP 500 on `/blocks/tip/hash`.
    fail_tip_hash: bool,
    /// After serving page 1 of `/scripthash/:hash/txs`, replace the tip block at the same height
    /// with a new block hash (keeping earlier blocks / the 25th-tx anchor intact), optionally
    /// adding a confirmed Join `(controller, pool)` on the replacement chain.
    reorg_after_page1: Option<(Vec<u8>, Option<Vec<u8>>)>,
}

impl Chain {
    /// A chain past its first block, as every real one is.
    fn new() -> Chain {
        let mut c = Chain::default();
        c.genesis_hash = c.txid();
        let genesis_plus_one = c.txid();
        c.blocks.push(Block { hash: genesis_plus_one, txs: vec![] });
        c
    }

    fn with_delegation(mode: DelegationMode) -> Chain {
        let mut c = Chain::new();
        c.delegation = mode;
        c
    }

    fn txid(&mut self) -> String {
        self.next += 1;
        sha256::Hash::hash(&self.next.to_le_bytes()).to_byte_array().to_hex()
    }

    /// Every transaction with its height (`None`: in the mempool) and block hash.
    fn all_with_block(&self) -> Vec<(&Tx, Option<(u32, &str)>)> {
        let mut v = vec![];
        for (h, b) in self.blocks.iter().enumerate() {
            for t in &b.txs {
                v.push((t, Some((h as u32 + 1, b.hash.as_str()))));
            }
        }
        for t in &self.mempool {
            v.push((t, None));
        }
        v
    }

    /// Every transaction with its height (`None`: in the mempool).
    fn all(&self) -> Vec<(&Tx, Option<u32>)> {
        self.all_with_block().into_iter().map(|(t, b)| (t, b.map(|(h, _)| h))).collect()
    }

    fn find_with_block(&self, txid: &str) -> Option<(&Tx, Option<(u32, &str)>)> {
        self.all_with_block().into_iter().find(|(t, _)| t.txid == txid)
    }

    fn find(&self, txid: &str) -> Option<(&Tx, Option<u32>)> {
        self.all().into_iter().find(|(t, _)| t.txid == txid)
    }

    fn prevout(&self, txid: &str, vout: u32) -> Option<Out> {
        self.find(txid).and_then(|(t, _)| t.outs.get(vout as usize).cloned())
    }

    /// Who spends `txid:vout`: one in a block first, else one in the mempool.
    fn spender(&self, txid: &str, vout: u32) -> Option<(&Tx, Option<(u32, &str)>)> {
        let mut found: Vec<_> = self
            .all_with_block()
            .into_iter()
            .filter(|(t, _)| t.ins.iter().any(|i| i.0 == txid && i.1 == vout))
            .collect();
        found.sort_by_key(|(_, b)| b.is_none());
        found.into_iter().next()
    }

    /// The oracle: the record of `controller` created in a block and spent by nothing in a block,
    /// with its pool signer.
    fn in_force_with_signer(&self, controller: &[u8]) -> Option<((String, u32), Vec<u8>)> {
        let mut spent_in_blocks = std::collections::BTreeSet::new();
        for b in &self.blocks {
            for t in &b.txs {
                for i in &t.ins {
                    spent_in_blocks.insert(i.clone());
                }
            }
        }
        let mut live = vec![];
        for b in &self.blocks {
            for t in &b.txs {
                for (v, o) in t.outs.iter().enumerate() {
                    if let Some((c, signer)) = parse_delegation_script(&o.spk) {
                        if c == controller && !spent_in_blocks.contains(&(t.txid.clone(), v as u32)) {
                            live.push(((t.txid.clone(), v as u32), signer));
                        }
                    }
                }
            }
        }
        assert!(live.len() <= 1, "the model's chain holds two records of one key: {live:?}");
        live.pop()
    }

    fn in_force(&self, controller: &[u8]) -> Option<(String, u32)> {
        self.in_force_with_signer(controller).map(|(r, _)| r)
    }

    /// A transaction in the mempool spending the record in force (a move or a leave): its id.
    fn spend_waiting(&self, rec: &(String, u32)) -> Option<String> {
        self.mempool.iter().find(|t| t.ins.contains(rec)).map(|t| t.txid.clone())
    }

    /// The chain's own check on a block's transaction: every input unspent before it, and at most
    /// one record per key.
    fn valid_in_block(&self, tx: &Tx, block: &[Tx]) -> bool {
        let chain: Vec<&Tx> = self.blocks.iter().flat_map(|b| b.txs.iter()).chain(block.iter()).collect();
        for i in &tx.ins {
            let exists = chain.iter().any(|t| t.txid == i.0 && (i.1 as usize) < t.outs.len()) || i.0.starts_with("00");
            let spent = chain.iter().any(|t| t.ins.contains(i));
            if !exists || spent {
                return false;
            }
        }
        // One record per key: a new record of a key that holds one unspent after this transaction's
        // own spends is refused.
        for o in &tx.outs {
            let Some((c, _)) = parse_delegation_script(&o.spk) else { continue };
            let spent: Vec<(String, u32)> = chain.iter().flat_map(|t| t.ins.clone()).chain(tx.ins.clone()).collect();
            let holds = chain.iter().any(|t| {
                t.outs.iter().enumerate().any(|(v, o)| {
                    parse_delegation_script(&o.spk).is_some_and(|(c2, _)| c2 == c) && !spent.contains(&(t.txid.clone(), v as u32))
                })
            });
            if holds {
                return false;
            }
        }
        true
    }

    /// A block of whatever in the mempool the chain takes, in order; the rest stays.
    fn mine(&mut self) {
        let hash = self.txid();
        let pool = std::mem::take(&mut self.mempool);
        let mut block = vec![];
        let mut left = vec![];
        for t in pool {
            if self.valid_in_block(&t, &block) {
                block.push(t);
            } else {
                left.push(t);
            }
        }
        self.blocks.push(Block { hash, txs: block });
        self.mempool = left;
    }

    /// The last block taken back: its transactions return to the mempool, ahead of those there.
    fn take_back(&mut self) {
        if self.blocks.len() < 2 {
            return; // never the chain's first block
        }
        if let Some(b) = self.blocks.pop() {
            let mut back = b.txs;
            back.append(&mut self.mempool);
            self.mempool = back;
        }
    }

    /// Into the mempool, as a node takes it: refused when an input is spent already in a block or
    /// in the mempool.
    fn push(&mut self, tx: Tx) -> bool {
        let taken = self.all().into_iter().any(|(t, _)| t.ins.iter().any(|i| tx.ins.contains(i)));
        if taken {
            return false;
        }
        self.mempool.push(tx);
        true
    }

    /// The wallet's own view of its records: every record of `controller` made by a join (its
    /// record spends a coin of the staking address), with its height.
    fn wallet_history(&self, controller: &[u8]) -> Vec<(Option<u32>, ambra_core::api::DelegationRecord)> {
        let key_spk = p2wpkh_script_pubkey(controller);
        let mut out = vec![];
        for (t, h) in self.all() {
            let joins = t.ins.iter().any(|(id, v)| self.prevout(id, *v).is_some_and(|o| o.spk == key_spk));
            if !joins {
                continue;
            }
            for (v, o) in t.outs.iter().enumerate() {
                if let Some((c, signer)) = parse_delegation_script(&o.spk).filter(|(c, _)| c == controller) {
                    let _ = c;
                    out.push((h, ambra_core::api::DelegationRecord { txid: t.txid.clone(), vout: v as u32, value: o.value, signer: signer.to_hex(), confirmed: h.is_some() }));
                }
            }
        }
        out
    }

    fn outside_coin(&mut self) -> (String, u32) {
        // A coin from outside the model: its transaction id starts "00" so the chain accepts it.
        let mut id = self.txid();
        id.replace_range(0..2, "00");
        (id, 0)
    }

    /// A join of `controller` to `signer`: its payment to the staking address and its record.
    fn join(&mut self, controller: &[u8], signer: &[u8]) -> (String, u32) {
        let coin = self.outside_coin();
        let pay = Tx { txid: self.txid(), ins: vec![coin], outs: vec![Out { spk: p2wpkh_script_pubkey(controller), value: 100_000 }] };
        let rec = Tx {
            txid: self.txid(),
            ins: vec![(pay.txid.clone(), 0)],
            outs: vec![Out { spk: sequentia_delegation_script(controller, signer), value: 99_000 }],
        };
        let at = (rec.txid.clone(), 0);
        self.push(pay);
        self.push(rec);
        at
    }

    /// A move of `rec` to `signer`.
    fn move_(&mut self, rec: &(String, u32), controller: &[u8], signer: &[u8]) -> (String, u32) {
        let value = self.prevout(&rec.0, rec.1).map(|o| o.value).unwrap_or(99_000).saturating_sub(500);
        let tx = Tx { txid: self.txid(), ins: vec![rec.clone()], outs: vec![Out { spk: sequentia_delegation_script(controller, signer), value }] };
        let at = (tx.txid.clone(), 0);
        self.push(tx);
        at
    }

    /// A leave of `rec`, its coins to the wallet's own address.
    fn leave(&mut self, rec: &(String, u32)) -> String {
        let tx = Tx { txid: self.txid(), ins: vec![rec.clone()], outs: vec![Out { spk: Script::from(vec![0x00, 0x14, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7]), value: 98_000 }] };
        let id = tx.txid.clone();
        self.push(tx);
        id
    }

    /// A payout, or dust, to the staking address.
    fn payout(&mut self, controller: &[u8]) {
        let coin = self.outside_coin();
        let tx = Tx { txid: self.txid(), ins: vec![coin], outs: vec![Out { spk: p2wpkh_script_pubkey(controller), value: 600 }] };
        self.push(tx);
    }

    // --- The explorer, as the public one answers ---------------------------------------------

    fn status(b: Option<(u32, &str)>) -> Value {
        match b {
            Some((h, hash)) => json!({ "confirmed": true, "block_height": h, "block_hash": hash }),
            None => json!({ "confirmed": false }),
        }
    }

    fn tx_json(&self, t: &Tx, b: Option<(u32, &str)>) -> Value {
        json!({
            "txid": t.txid,
            "vin": t.ins.iter().map(|(id, v)| {
                let prev = self.prevout(id, *v);
                json!({
                    "txid": id, "vout": v,
                    "prevout": prev.map(|o| json!({ "scriptpubkey": o.spk.as_bytes().to_hex(), "value": o.value })),
                })
            }).collect::<Vec<_>>(),
            "vout": t.outs.iter().map(|o| json!({ "scriptpubkey": o.spk.as_bytes().to_hex(), "value": o.value })).collect::<Vec<_>>(),
            "status": Self::status(b),
        })
    }

    fn touches(&self, t: &Tx, hash: &str) -> bool {
        t.outs.iter().any(|o| staking::scripthash(&o.spk) == hash)
            || t.ins.iter().any(|(id, v)| self.prevout(id, *v).is_some_and(|o| staking::scripthash(&o.spk) == hash))
    }

    fn answer(&mut self, path: &str) -> (u16, String) {
        self.requests.push(path.to_string());
        let raw_parts: Vec<&str> = path.trim_start_matches('/').split('/').collect();
        // `/delegation/<controller>` is mounted ONLY at the explorer origin, never under `/api`.
        if let ["delegation", controller_hex] = raw_parts.as_slice() {
            return match &self.delegation {
                DelegationMode::Absent(code) => (*code, "Not Found".into()),
                DelegationMode::Custom(code, body) => (*code, body.clone()),
                DelegationMode::Enabled => {
                    let valid = controller_hex.len() == 66
                        && (controller_hex.starts_with("02") || controller_hex.starts_with("03"))
                        && controller_hex.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'));
                    if !valid {
                        return (400, json!({"error": "bad controller"}).to_string());
                    }
                    let bytes: Vec<u8> = (0..66)
                        .step_by(2)
                        .map(|i| u8::from_str_radix(&controller_hex[i..i + 2], 16).unwrap())
                        .collect();
                    let signer = self.in_force_with_signer(&bytes).map(|(_, s)| s.to_hex());
                    let height = self.blocks.len() as u32;
                    let hash = self.blocks.last().unwrap().hash.clone();
                    (
                        200,
                        json!({
                            "controller": controller_hex,
                            "signer": signer,
                            "tip": { "height": height, "hash": hash },
                            "age_s": 0,
                        })
                        .to_string(),
                    )
                }
            };
        }
        if raw_parts.as_slice().starts_with(&["api", "delegation"]) {
            return (404, "Not Found".into());
        }
        let esplora_parts: Vec<&str> = raw_parts
            .strip_prefix(&["api"])
            .unwrap_or(raw_parts.as_slice())
            .to_vec();
        if self.reorg_on_chain_page && matches!(esplora_parts.as_slice(), ["scripthash", _, "txs", "chain", _]) {
            self.reorg_on_chain_page = false;
            self.take_back();
        }
        if let ["scripthash", hash, "txs"] = esplora_parts.as_slice() {
            if let Some((target, code, body)) = &self.custom_scripthash_txs {
                if *hash == target.as_str() {
                    return (*code, body.clone());
                }
            }
        }
        let (code, body) = self.answer_well(&esplora_parts);
        if matches!(esplora_parts.as_slice(), ["scripthash", _, "txs"]) {
            if let Some((controller, pool)) = self.reorg_after_page1.take() {
                // Replace the tip block at the same height with a new block hash while keeping
                // earlier blocks (and any 25th-tx anchor in them) untouched.
                self.blocks.pop();
                let new_hash = self.txid();
                let mut txs = vec![];
                if let Some(p) = pool {
                    let coin = self.outside_coin();
                    let pay = Tx {
                        txid: self.txid(),
                        ins: vec![coin],
                        outs: vec![Out { spk: p2wpkh_script_pubkey(&controller), value: 100_000 }],
                    };
                    let rec = Tx {
                        txid: self.txid(),
                        ins: vec![(pay.txid.clone(), 0)],
                        outs: vec![Out { spk: sequentia_delegation_script(&controller, &p), value: 99_000 }],
                    };
                    txs.push(pay);
                    txs.push(rec);
                } else {
                    let coin = self.outside_coin();
                    txs.push(Tx {
                        txid: self.txid(),
                        ins: vec![coin],
                        outs: vec![Out { spk: p2wpkh_script_pubkey(&controller), value: 600 }],
                    });
                }
                self.blocks.push(Block { hash: new_hash, txs });
            }
        }
        match (self.bad, esplora_parts.as_slice()) {
            (Some("no spent"), ["tx", _, "outspend", _]) => (200, json!({ "txid": "00" }).to_string()),
            (Some("not a list"), ["scripthash", _, ..]) => (200, json!({ "error": "busy" }).to_string()),
            (Some("no status"), ["tx", _]) if code == 200 => {
                let mut v: Value = serde_json::from_str(&body).unwrap();
                v.as_object_mut().unwrap().remove("status");
                (200, v.to_string())
            }
            // Only a step of a membership (a transaction that spends a record) answered without its
            // status: a leave in a block must not read as one still waiting.
            (Some("a step without status"), ["tx", id]) if code == 200 => {
                let step = self.find(id).is_some_and(|(t, _)| {
                    t.ins.iter().any(|(i, v)| self.prevout(i, *v).is_some_and(|o| parse_delegation_script(&o.spk).is_some()))
                });
                let mut v: Value = serde_json::from_str(&body).unwrap();
                if step {
                    v.as_object_mut().unwrap().remove("status");
                }
                (200, v.to_string())
            }
            _ => (code, body),
        }
    }

    fn answer_well(&self, parts: &[&str]) -> (u16, String) {
        match parts {
            ["blocks", "tip", "height"] => (200, self.blocks.len().to_string()),
            ["blocks", "tip", "hash"] => {
                if self.fail_tip_hash {
                    (500, "Internal Server Error".into())
                } else {
                    (200, self.blocks.last().unwrap().hash.clone())
                }
            }
            ["block-height", h] => {
                let Ok(h) = h.parse::<usize>() else { return (404, "Not Found".into()) };
                if h == 0 {
                    return (200, self.genesis_hash.clone());
                }
                match h.checked_sub(1).and_then(|i| self.blocks.get(i)) {
                    Some(b) => (200, b.hash.clone()),
                    None => (404, "Block not found".into()),
                }
            }
            ["tx", id] => match self.find_with_block(id) {
                Some((t, b)) => (200, self.tx_json(t, b).to_string()),
                None => (404, "Transaction not found".into()),
            },
            ["tx", id, "outspend", v] => {
                let v: u32 = v.parse().unwrap();
                if self.phantom_spender_for.as_ref().is_some_and(|(tid, vo)| tid == id && *vo == v) {
                    return (200, json!({ "spent": true, "txid": "ff".repeat(32), "vin": 0 }).to_string());
                }
                match self.spender(id, v) {
                    Some((t, b)) => {
                        let vin = t.ins.iter().position(|i| i.0 == *id && i.1 == v).unwrap();
                        (200, json!({ "spent": true, "txid": t.txid, "vin": vin, "status": Self::status(b) }).to_string())
                    }
                    None => (200, json!({ "spent": false }).to_string()),
                }
            }
            ["scripthash", hash, "utxo"] => {
                if let Some(body) = &self.custom_utxo {
                    return (200, body.clone());
                }
                let mut out = vec![];
                for (t, b) in self.all_with_block() {
                    for (v, o) in t.outs.iter().enumerate() {
                        if staking::scripthash(&o.spk) == *hash && self.spender(&t.txid, v as u32).is_none() {
                            out.push(json!({ "txid": t.txid, "vout": v, "value": o.value, "status": Self::status(b) }));
                        }
                    }
                }
                (200, Value::from(out).to_string())
            }
            ["scripthash", hash, "txs", rest @ ..] => {
                let mut confirmed: Vec<(&Tx, Option<(u32, &str)>)> = vec![];
                for (idx, b) in self.blocks.iter().enumerate().rev() {
                    let h = idx as u32 + 1;
                    let iter: Box<dyn Iterator<Item = &Tx>> = if self.forward_within_block {
                        Box::new(b.txs.iter())
                    } else {
                        Box::new(b.txs.iter().rev())
                    };
                    for t in iter {
                        if self.touches(t, hash) {
                            confirmed.push((t, Some((h, b.hash.as_str()))));
                        }
                    }
                }
                let mempool: Vec<(&Tx, Option<(u32, &str)>)> = self
                    .mempool
                    .iter()
                    .rev()
                    .filter(|t| self.touches(t, hash))
                    .map(|t| (t, None))
                    .collect();
                let mut page = vec![];
                match rest {
                    [] => {
                        for (t, b) in mempool.iter().take(50) {
                            page.push(self.tx_json(t, *b));
                        }
                        for (t, b) in confirmed.iter().take(25) {
                            page.push(self.tx_json(t, *b));
                        }
                    }
                    ["chain", last] => {
                        let from = confirmed.iter().position(|(t, _)| t.txid == *last).map(|i| i + 1).unwrap_or(confirmed.len());
                        for (t, b) in confirmed.iter().skip(from).take(25) {
                            page.push(self.tx_json(t, *b));
                        }
                    }
                    _ => return (404, "no such path".into()),
                }
                (200, Value::from(page).to_string())
            }
            _ => (404, "no such path".into()),
        }
    }
}

/// The stand-in explorer over `chain`, and its address.
fn serve(chain: Arc<Mutex<Chain>>) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let chain = chain.clone();
            std::thread::spawn(move || {
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut line = String::new();
                if reader.read_line(&mut line).is_err() {
                    return;
                }
                loop {
                    let mut h = String::new();
                    if reader.read_line(&mut h).is_err() || h == "\r\n" || h.is_empty() {
                        break;
                    }
                }
                let path = line.split_whitespace().nth(1).unwrap_or("/").to_string();
                let (code, body) = chain.lock().unwrap().answer(&path);
                let reason = match code {
                    200 => "OK",
                    400 => "Bad Request",
                    404 => "Not Found",
                    405 => "Method Not Allowed",
                    502 => "Bad Gateway",
                    _ => "Internal Server Error",
                };
                let _ = write!(
                    stream,
                    "HTTP/1.1 {code} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
            });
        }
    });
    url
}

/// What a reading said, by record: the record in force, a move or a leave of it waiting, every
/// join waiting; or that it stopped at its cap; or that it could not read.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Reading {
    Stands { live: Option<(String, u32)>, step_waiting: bool, joins: usize },
    TooLong,
    Failed(String),
}

// READ-ADAPTER-BEGIN
fn read(
    url: &str,
    controller: &[u8],
    known: Option<(String, u32)>,
    history: Vec<(Option<u32>, ambra_core::api::DelegationRecord)>,
    probes: &[Vec<u8>],
) -> Reading {
    match staking::read_staking(url, controller, known, history, probes.iter().map(|p| p.to_hex()).collect()) {
        Ok(r) => Reading::Stands {
            live: r.live.map(|l| (l.txid, l.vout)),
            step_waiting: r.leaving.is_some() || r.waiting.as_ref().is_some_and(|w| w.moves),
            joins: r.joins.len(),
        },
        Err(e) if e.to_string().contains(staking::HISTORY_TOO_LONG) => Reading::TooLong,
        Err(e) => Reading::Failed(e.to_string()),
    }
}
// READ-ADAPTER-END

/// One device's reading against the model, held to the oracle. `known` is what the device last
/// read in force (updated); `own`: whether the device holds the wallet's own history of its joins
/// (another device's joins are in it too, as the staking address is the wallet's). Returns the
/// reading.
fn check_with(
    chain: &Arc<Mutex<Chain>>,
    url: &str,
    k: &[u8],
    known: &mut Option<(String, u32)>,
    own: bool,
    probes: &[Vec<u8>],
    at: &str,
) -> Reading {
    let (want, waiting, history, crowded_may_fail) = {
        let c = chain.lock().unwrap();
        let w = c.in_force(k);
        let s = w.as_ref().and_then(|r| c.spend_waiting(r));
        // The explorer lists 50 of the staking address's transactions waiting at most: once a live
        // record is found (via `/delegation/<controller>`, hints/probes/history, or the fallback
        // history scan), >= 50 waiting transactions never block reading; only `live == None` fails.
        let hash = staking::scripthash(&p2wpkh_script_pubkey(k));
        let crowded = c.mempool.iter().filter(|t| c.touches(t, &hash)).count() >= 50;
        let may_fail = crowded && w.is_none();
        (w, s, if own { c.wallet_history(k) } else { vec![] }, may_fail)
    };
    let got = read(url, k, known.clone(), history, probes);
    match &got {
        Reading::Stands { live, step_waiting, .. } => {
            assert_eq!(live, &want, "{at}: the record in force");
            // Row 2 for a move or a leave of the record in force waiting. With no record in force, a
            // move waiting (its join waiting too, a block taken back) may also be row 2.
            if want.is_some() {
                assert_eq!(*step_waiting, waiting.is_some(), "{at}: a move or a leave of it waiting (row 2)");
            }
            if live.is_some() {
                *known = live.clone();
            }
        }
        Reading::TooLong => assert!(known.is_none(), "{at}: a device that remembers its record never stops at the cap"),
        Reading::Failed(e) if crowded_may_fail && e.contains("too many transactions waiting") => {}
        Reading::Failed(e) => panic!("{at}: the reading failed: {e}"),
    }
    got
}

fn check(
    chain: &Arc<Mutex<Chain>>,
    url: &str,
    k: &[u8],
    known: &mut Option<(String, u32)>,
    probes: &[Vec<u8>],
    at: &str,
) -> Reading {
    check_with(chain, url, k, known, true, probes, at)
}

/// A small deterministic generator.
struct Rng(u64);
impl Rng {
    fn next(&mut self, n: u64) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0 % n
    }
}

/// Generated histories: joins, moves, leaves of this key (from the record in force, as a wallet
/// makes them; another device's join beside them), payouts and dust,
/// another key's records, blocks, blocks taken back. Two devices read after every step: one that
/// remembers its record, one restored (remembers nothing), each with the board's pools as probes,
/// some pools off the board. Covers both `/delegation/<controller>` (with `/api` Esplora URLs) and
/// `404` / `405` fallback explorers.
#[test]
fn every_generated_history_reads_as_the_chain_stands() {
    let k = key(1);
    let other = key(2);
    let pools: Vec<Vec<u8>> = (10..18).map(key).collect();
    let board: Vec<Vec<u8>> = pools[..5].to_vec(); // three pools are not on the board
    let mut readings = 0usize;
    for seed in 1..=40u64 {
        let mode = match seed % 4 {
            0 => DelegationMode::Absent(404),
            1 => DelegationMode::Absent(405),
            _ => DelegationMode::Enabled,
        };
        let chain = Arc::new(Mutex::new(Chain::with_delegation(mode)));
        let base = serve(chain.clone());
        let url = if seed % 2 == 0 { format!("{base}/api") } else { base };
        let mut rng = Rng(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15));
        let (mut a, mut b): (Option<(String, u32)>, Option<(String, u32)>) = (None, None);
        for step in 0..60 {
            let what = {
                let mut c = chain.lock().unwrap();
                let pool = pools[rng.next(pools.len() as u64) as usize].clone();
                let live = c.in_force(&k);
                match rng.next(10) {
                    0 | 1 if live.is_none() => {
                        c.join(&k, &pool);
                        "join"
                    }
                    0 | 1 | 2 if live.is_some() => {
                        c.move_(live.as_ref().unwrap(), &k, &pool);
                        "move"
                    }
                    3 if live.is_some() => {
                        c.leave(live.as_ref().unwrap());
                        "leave"
                    }
                    4 => {
                        // Another device's join while one may be in force: it waits, or is refused.
                        c.join(&k, &pool);
                        "join (another device)"
                    }
                    5 => {
                        for _ in 0..rng.next(30) {
                            c.payout(&k);
                        }
                        c.mine();
                        "payouts, in a block"
                    }
                    6 => {
                        c.join(&other, &pool);
                        "another key's join"
                    }
                    7 => {
                        c.take_back();
                        "a block taken back"
                    }
                    _ => {
                        c.mine();
                        "a block"
                    }
                }
            };
            for (name, known, own) in [("remembers", &mut a, true), ("restored", &mut b, false)] {
                check_with(&chain, &url, &k, known, own, &board, &format!("seed {seed} step {step} ({what}), {name}"));
                readings += 1;
            }
            b = None; // the restored device remembers nothing, every time
        }
    }
    println!("generated histories: {readings} readings, each as the chain stands");
}

/// One membership of 200 moves, read by a device restored with no record remembered and none of
/// its pools on the board: resolved at once with `/delegation/<controller>`, and in 200 steps from
/// its join on a `404` fallback explorer.
#[test]
fn a_membership_of_200_moves_reads_from_its_join() {
    for mode in [DelegationMode::Enabled, DelegationMode::Absent(404)] {
        let k = key(1);
        let chain = Arc::new(Mutex::new(Chain::with_delegation(mode.clone())));
        let url = format!("{}/api", serve(chain.clone()));
        let pools: Vec<Vec<u8>> = (10..18).map(key).collect();
        let mut rec = chain.lock().unwrap().join(&k, &pools[0]);
        chain.lock().unwrap().mine();
        for i in 0..200 {
            let mut c = chain.lock().unwrap();
            rec = c.move_(&rec, &k, &pools[1 + i % 7]);
            c.mine();
        }
        let got = check_with(&chain, &url, &k, &mut None, false, &[], &format!("200 moves, {mode:?}"));
        assert!(matches!(got, Reading::Stands { live: Some(_), .. }));
        let live = chain.lock().unwrap().in_force(&k).unwrap();
        chain.lock().unwrap().leave(&live);
        check_with(&chain, &url, &k, &mut None, false, &[], &format!("200 moves, a leave waiting, {mode:?}"));
    }
}

/// On an explorer without `/delegation/<controller>` (404), a device restored with no record
/// remembered and its pool off the board reads the staking address's history until the cap, then
/// "could not read" (row 1), never "in no pool".
#[test]
fn payouts_after_the_join_turn_the_reading_to_the_cap_never_to_none() {
    let k = key(1);
    let pool = key(10);
    let mut turned = None;
    for payouts in [0usize, 500, 998, 999, 1000, 1001, 3000] {
        let chain = Arc::new(Mutex::new(Chain::with_delegation(DelegationMode::Absent(404))));
        let url = serve(chain.clone());
        {
            let mut c = chain.lock().unwrap();
            c.join(&k, &pool);
            c.mine();
            for _ in 0..payouts {
                c.payout(&k);
            }
            c.mine();
        }
        let got = check_with(&chain, &url, &k, &mut None, false, &[], &format!("{payouts} payouts after the join"));
        println!("{payouts} payouts after the join (404 fallback): {got:?}");
        if got == Reading::TooLong && turned.is_none() {
            turned = Some(payouts);
        }
        let mut known = chain.lock().unwrap().in_force(&k);
        check(&chain, &url, &k, &mut known, &[], &format!("{payouts} payouts, remembered"));
    }
    println!("the fallback reading turns to the cap at {turned:?} payouts after the join (pages of 25)");
    assert!(turned.is_some(), "3,000 payouts reach the fallback cap");
}

/// Two devices, a block taken back at each step of a membership: the device that remembers a
/// record a replaced block held finds the membership again from the chain.
#[test]
fn a_block_taken_back_at_each_step_of_a_membership() {
    for mode in [DelegationMode::Enabled, DelegationMode::Absent(404)] {
        let k = key(1);
        let pools: Vec<Vec<u8>> = (10..18).map(key).collect();
        let chain = Arc::new(Mutex::new(Chain::with_delegation(mode.clone())));
        let url = serve(chain.clone());
        let mut rec = chain.lock().unwrap().join(&k, &pools[0]);
        chain.lock().unwrap().mine();
        for i in 1..6 {
            let mut c = chain.lock().unwrap();
            rec = c.move_(&rec, &k, &pools[i]);
            c.mine();
        }
        let mut a = chain.lock().unwrap().in_force(&k);
        for depth in 0..6 {
            chain.lock().unwrap().take_back();
            check(&chain, &url, &k, &mut a.clone(), &pools, &format!("{mode:?} {} blocks taken back, remembers the newest", depth + 1));
            check(&chain, &url, &k, &mut a, &pools[..1], &format!("{mode:?} {} blocks taken back, its own reading", depth + 1));
            check_with(&chain, &url, &k, &mut None, false, &[], &format!("{mode:?} {} blocks taken back, restored", depth + 1));
        }
    }
}

/// One review's sequence: a restored phone after 65 joins and leaves, its membership a move, the
/// other phone's leave waiting in the mempool, its pool not on the board.
#[test]
fn a_restored_phone_after_65_joins_its_membership_a_move_and_a_leave_waiting() {
    for mode in [DelegationMode::Enabled, DelegationMode::Absent(404)] {
        let k = key(1);
        let pools: Vec<Vec<u8>> = (10..18).map(key).collect();
        let chain = Arc::new(Mutex::new(Chain::with_delegation(mode.clone())));
        let url = serve(chain.clone());
        {
            let mut c = chain.lock().unwrap();
            for i in 0..65 {
                let r = c.join(&k, &pools[i % 8]);
                c.mine();
                c.leave(&r);
                c.mine();
            }
            let r = c.join(&k, &pools[0]);
            c.mine();
            let m = c.move_(&r, &k, &pools[7]);
            c.mine();
            c.leave(&m);
        }
        let got = check(&chain, &url, &k, &mut None, &pools[..3], &format!("65 joins, a move, a leave waiting, {mode:?}"));
        assert!(matches!(got, Reading::Stands { live: Some(_), step_waiting: true, .. }), "{got:?}");
    }
}

/// The other review's sequence: in force long ago, 30 payouts at the staking address since, another
/// device's join waiting.
#[test]
fn in_force_long_ago_30_payouts_since_and_a_join_waiting() {
    for mode in [DelegationMode::Enabled, DelegationMode::Absent(404)] {
        let k = key(1);
        let pools: Vec<Vec<u8>> = (10..18).map(key).collect();
        let chain = Arc::new(Mutex::new(Chain::with_delegation(mode.clone())));
        let url = serve(chain.clone());
        {
            let mut c = chain.lock().unwrap();
            c.join(&k, &pools[6]);
            c.mine();
            for _ in 0..30 {
                c.payout(&k);
            }
            c.mine();
            c.join(&k, &pools[2]);
        }
        let got = check_with(&chain, &url, &k, &mut None, false, &pools[..3], &format!("in force, 30 payouts, a join waiting, {mode:?}"));
        assert!(matches!(got, Reading::Stands { live: Some(_), joins: 1, .. }), "{got:?}");
    }
}

/// A mined record, a join waiting and another device's move waiting: the move first (row 2).
#[test]
fn a_record_a_join_and_a_move_waiting_the_move_first() {
    for mode in [DelegationMode::Enabled, DelegationMode::Absent(404)] {
        let k = key(1);
        let pools: Vec<Vec<u8>> = (10..18).map(key).collect();
        let chain = Arc::new(Mutex::new(Chain::with_delegation(mode.clone())));
        let url = serve(chain.clone());
        {
            let mut c = chain.lock().unwrap();
            let r = c.join(&k, &pools[0]);
            c.mine();
            c.join(&k, &pools[1]);
            c.move_(&r, &k, &pools[2]);
        }
        let got = check(&chain, &url, &k, &mut None, &pools, &format!("a record, a join and a move waiting, {mode:?}"));
        assert!(matches!(got, Reading::Stands { live: Some(_), step_waiting: true, joins: 1 }), "{got:?}");
    }
}

/// A record whose block is taken back, read by a device that remembers it: not in a block now, and
/// the reading says so.
#[test]
fn a_remembered_record_whose_block_was_taken_back() {
    for mode in [DelegationMode::Enabled, DelegationMode::Absent(404)] {
        let k = key(1);
        let pools: Vec<Vec<u8>> = (10..18).map(key).collect();
        let chain = Arc::new(Mutex::new(Chain::with_delegation(mode.clone())));
        let url = serve(chain.clone());
        chain.lock().unwrap().join(&k, &pools[0]);
        chain.lock().unwrap().mine();
        let mut known = chain.lock().unwrap().in_force(&k);
        chain.lock().unwrap().take_back();
        let got = check(&chain, &url, &k, &mut known, &pools, &format!("a remembered record whose block was taken back, {mode:?}"));
        assert!(matches!(got, Reading::Stands { live: None, .. }), "{got:?}");
    }
}

/// An explorer answer that cannot be read is never "in no pool": a missing `spent`, a list that is
/// no list, a transaction without a status each make the reading fail (row 1), whether or not the
/// device remembers its record.
#[test]
fn an_answer_that_cannot_be_read_is_never_none() {
    let k = key(1);
    let pools: Vec<Vec<u8>> = (10..18).map(key).collect();
    for mode in [DelegationMode::Enabled, DelegationMode::Absent(404)] {
        for bad in ["no spent", "not a list", "no status", "a step without status"] {
            let chain = Arc::new(Mutex::new(Chain::with_delegation(mode.clone())));
            let url = serve(chain.clone());
            let r = chain.lock().unwrap().join(&k, &pools[0]);
            chain.lock().unwrap().mine();
            let m = chain.lock().unwrap().move_(&r, &k, &pools[1]);
            chain.lock().unwrap().mine();
            let known = chain.lock().unwrap().in_force(&k);
            if bad == "a step without status" {
                chain.lock().unwrap().leave(&m);
                if matches!(mode, DelegationMode::Absent(_)) {
                    chain.lock().unwrap().mine();
                }
            }
            chain.lock().unwrap().bad = Some(bad);
            for (name, known) in [("remembers", known), ("restored", None)] {
                let got = read(&url, &k, known.clone(), vec![], &pools[..1]);
                println!("{mode:?}, {bad}, {name}: {got:?}");
                if matches!(mode, DelegationMode::Absent(_)) && bad == "not a list" && name == "remembers" {
                    // With `known` verified live via valid `/tx` + `/outspend`, only the best-effort
                    // P2WPKH mempool page hits `/scripthash`, so the verified live record is returned.
                    assert!(
                        matches!(got, Reading::Stands { live: Some(ref l), .. } if Some(l.clone()) == known),
                        "{mode:?}, {bad}, {name}: verified live record must survive best-effort P2WPKH failure: {got:?}"
                    );
                } else {
                    assert!(matches!(got, Reading::Failed(_)), "{mode:?}, {bad}, {name}: could not read, never an answer: {got:?}");
                }
            }
        }
    }
}

// --- Primary /delegation/<controller> route and fallback invariants ------------------------------

/// Primary `GET /delegation/<controller>` resolves a live membership in constant requests even on a
/// restored phone (`known = None`, `history = []`, `probes = []`, pool off the board) with 3,000
/// confirmed payouts AND 60 unconfirmed dust payments flooding `P2WPKH(controller)`, while still
/// refusing to report "in no pool" when `signer` is `None` and `P2WPKH(controller)` has >= 50
/// unconfirmed transactions.
#[test]
fn primary_route_resolves_3000_payouts_and_60_unconfirmed_dust_in_constant_requests() {
    let k = key(1);
    let off_board_pool = key(99);
    let chain = Arc::new(Mutex::new(Chain::with_delegation(DelegationMode::Enabled)));
    let base = serve(chain.clone());
    let esplora_url = format!("{base}/api/");
    let joined = {
        let mut c = chain.lock().unwrap();
        let rec = c.join(&k, &off_board_pool);
        c.mine();
        let moved = c.move_(&rec, &k, &key(98));
        c.mine();
        for _ in 0..3_000 {
            c.payout(&k);
        }
        c.mine();
        // 60 unconfirmed stranger dust payments flooding the staking P2WPKH address.
        for _ in 0..60 {
            c.payout(&k);
        }
        c.requests.clear();
        moved
    };
    let in_force = staking::record_in_force(&esplora_url, &k, None, vec![], vec![])
        .expect("record_in_force succeeds despite 3,000 payouts and 60 unconfirmed dust txs")
        .expect("the live record is found");
    assert_eq!((in_force.txid.clone(), in_force.vout), joined);
    assert_eq!(in_force.signer, key(98).to_hex());
    let force_reqs = chain.lock().unwrap().requests.clone();
    assert!(
        force_reqs.first().is_some_and(|p| p == &format!("/delegation/{}", k.to_hex())),
        "requests began with origin /delegation/<controller> (stripped /api/): {force_reqs:?}"
    );
    let discovery_reqs = force_reqs
        .iter()
        .filter(|p| p.starts_with("/delegation/") || p.contains("/scripthash/"))
        .count();
    assert_eq!(discovery_reqs, 2, "2 discovery requests (/delegation + /scripthash/utxo): {force_reqs:?}");
    assert!(force_reqs.len() <= 5, "constant total requests for record_in_force: {force_reqs:?}");

    chain.lock().unwrap().requests.clear();
    let st = staking::read_staking(&esplora_url, &k, None, vec![], vec![])
        .expect("read_staking succeeds despite 3,000 payouts and 60 unconfirmed dust txs");
    assert_eq!(st.live.as_ref().map(|r| (r.txid.clone(), r.vout)), Some(joined.clone()));
    assert!(st.leaving.is_none() && st.waiting.is_none());
    let read_reqs = chain.lock().unwrap().requests.clone();
    assert!(read_reqs.len() <= 6, "constant total requests for read_staking: {read_reqs:?}");

    // Now leave and confirm, keeping 60 unconfirmed dust txs at P2WPKH(controller): when signer is
    // None and mempool at P2WPKH(controller) is truncated (>= 50), read_staking returns Err (row 1)
    // so a hidden waiting join on another phone is never misread as "not in a pool" (row 10).
    {
        let mut c = chain.lock().unwrap();
        c.mempool.clear();
        c.leave(&joined);
        c.mine();
        for _ in 0..60 {
            c.payout(&k);
        }
    }
    let err = staking::read_staking(&esplora_url, &k, None, vec![], vec![])
        .expect_err("signer: null with >= 50 unconfirmed P2WPKH txs must return Err (row 1)");
    assert!(err.to_string().contains("too many transactions waiting"), "{err}");
}

/// When the confirmed record at `(controller, P1)` is spent in the mempool by an unconfirmed Move
/// or Leave, `/delegation/<controller>` still names `P1` while Esplora's `/scripthash/{sh}/utxo`
/// omits the confirmed UTXO (`[]`): the primary lookup queries `/scripthash/{sh}/txs` and finds the
/// confirmed record in force along with its mempool Move or Leave in 3 discovery requests.
#[test]
fn confirmed_record_spent_by_unconfirmed_move_or_leave_with_empty_utxo() {
    let k = key(1);
    let (p1, p2) = (key(21), key(22));
    for is_leave in [false, true] {
        let chain = Arc::new(Mutex::new(Chain::with_delegation(DelegationMode::Enabled)));
        let esplora_url = format!("{}/api", serve(chain.clone()));
        let (r1, spend_id) = {
            let mut c = chain.lock().unwrap();
            let r1 = c.join(&k, &p1);
            c.mine();
            for _ in 0..3_000 {
                c.payout(&k);
            }
            c.mine();
            let sh = staking::scripthash(&sequentia_delegation_script(&k, &p1));
            let sp = if is_leave { c.leave(&r1) } else { c.move_(&r1, &k, &p2).0 };
            // Confirm Esplora's `/scripthash/{sh}/utxo` really is `[]` now.
            let (_, utxo_body) = c.answer_well(&["scripthash", &sh, "utxo"]);
            assert_eq!(utxo_body, "[]");
            c.requests.clear();
            (r1, sp)
        };
        let st = staking::read_staking(&esplora_url, &k, None, vec![], vec![])
            .expect("resolved via /delegation + /scripthash/utxo + /scripthash/txs");
        assert_eq!(st.live.as_ref().map(|r| (r.txid.clone(), r.vout)), Some(r1));
        if is_leave {
            assert_eq!(st.leaving.as_deref(), Some(spend_id.as_str()));
            assert!(st.waiting.is_none());
        } else {
            assert!(st.leaving.is_none());
            let w = st.waiting.expect("the unconfirmed move is reported");
            assert_eq!((w.txid, w.signer, w.moves), (spend_id, p2.to_hex(), true));
        }
        let reqs = chain.lock().unwrap().requests.clone();
        let discovery = reqs
            .iter()
            .filter(|p| p.starts_with("/delegation/") || p.contains(&staking::scripthash(&sequentia_delegation_script(&k, &p1))))
            .count();
        assert_eq!(discovery, 3, "3 discovery requests (/delegation + /utxo + /txs): {reqs:?}");
    }
}

/// Chained mempool spends (`R1 -> unconfirmed Move -> unconfirmed Leave` and `R1 -> Move1 -> Move2`)
/// report the actual mempool tip, and an unrelated mempool move never overrides an active `leaving`
/// or `live` record.
#[test]
fn unconfirmed_move_to_unconfirmed_leave_chain_and_unrelated_move_guard() {
    let k = key(1);
    let (p1, p2, p3) = (key(31), key(32), key(33));
    for mode in [DelegationMode::Enabled, DelegationMode::Absent(404)] {
        let chain = Arc::new(Mutex::new(Chain::with_delegation(mode.clone())));
        let url = serve(chain.clone());
        let (r1, m1, l1) = {
            let mut c = chain.lock().unwrap();
            let r1 = c.join(&k, &p1);
            c.mine();
            let m1 = c.move_(&r1, &k, &p2);
            let l1 = c.leave(&m1);
            (r1, m1, l1)
        };
        let st = staking::read_staking(&url, &k, None, vec![], vec![p1.to_hex(), p2.to_hex()])
            .unwrap_or_else(|e| panic!("{mode:?}: {e}"));
        assert_eq!(st.live.as_ref().map(|r| (r.txid.clone(), r.vout)), Some(r1.clone()), "{mode:?}");
        assert_eq!(st.leaving.as_deref(), Some(l1.as_str()), "{mode:?}: mempool tip is the Leave, not {m1:?}");
        assert!(st.waiting.is_none(), "{mode:?}: Move spent by Leave is no longer waiting: {:?}", st.waiting);

        // Also test Move1 -> Move2 chain, plus an unrelated mempool move in `history` while `live` is active.
        let chain2 = Arc::new(Mutex::new(Chain::with_delegation(mode.clone())));
        let url2 = serve(chain2.clone());
        let (r_live, m2, bogus_history) = {
            let mut c = chain2.lock().unwrap();
            let r_live = c.join(&k, &p1);
            c.mine();
            let m_first = c.move_(&r_live, &k, &p2);
            let m2 = c.move_(&m_first, &k, &p3);
            // An unspent mempool move spending a phantom/replaced outpoint (not `r_live`).
            let orphan_prev = Tx {
                txid: c.txid(),
                ins: vec![c.outside_coin()],
                outs: vec![Out { spk: sequentia_delegation_script(&k, &p1), value: 50_000 }],
            };
            let orphan_prev_id = orphan_prev.txid.clone();
            c.push(orphan_prev);
            let unrelated_move = c.move_(&(orphan_prev_id, 0), &k, &p2);
            let bogus = vec![(
                None,
                ambra_core::api::DelegationRecord {
                    txid: unrelated_move.0.clone(),
                    vout: 0,
                    value: 49_500,
                    signer: p2.to_hex(),
                    confirmed: false,
                },
            )];
            (r_live, m2, bogus)
        };
        let st2 = staking::read_staking(&url2, &k, None, bogus_history.clone(), vec![p1.to_hex()])
            .unwrap_or_else(|e| panic!("{mode:?} move->move: {e}"));
        assert_eq!(st2.live.as_ref().map(|r| (r.txid.clone(), r.vout)), Some(r_live.clone()));
        assert_eq!(st2.waiting.as_ref().map(|w| (w.txid.clone(), w.signer.clone())), Some((m2.0.clone(), p3.to_hex())));

        // Now spend m2 with a Leave so `leaving` is active, and verify `bogus_history`'s unrelated
        // mempool move NEVER overrides `leaving`!
        let leave_tip = chain2.lock().unwrap().leave(&m2);
        let st3 = staking::read_staking(&url2, &k, None, bogus_history, vec![p1.to_hex()])
            .unwrap_or_else(|e| panic!("{mode:?} move->move->leave + unrelated: {e}"));
        assert_eq!(st3.leaving.as_deref(), Some(leave_tip.as_str()), "{mode:?}: unrelated move must not override leaving");
        assert!(st3.waiting.is_none(), "{mode:?}: waiting must stay None when leaving: {:?}", st3.waiting);
    }
}

/// `GET /delegation/<controller>` returning 502/5xx/400, malformed JSON, wrong `controller`,
/// invalid `signer` hex, or malformed `tip` ALWAYS returns `Err` (row 1), never "not in a pool".
#[test]
fn delegation_502_and_malformed_answers_return_err_never_not_in_pool() {
    let k = key(1);
    let k_hex = k.to_hex();
    let other_hex = key(2).to_hex();
    let valid_hash = "ab".repeat(32);
    let bad_cases: Vec<(u16, String, &str)> = vec![
        (502, json!({"error": "node unreachable"}).to_string(), "502"),
        (500, "Internal Server Error".into(), "500"),
        (503, "".into(), "503"),
        (400, json!({"error": "bad key"}).to_string(), "400"),
        (200, "{not json".into(), "malformed json"),
        (200, "[]".into(), "array instead of object"),
        (
            200,
            json!({"controller": other_hex, "signer": null, "tip": {"height": 1, "hash": valid_hash}}).to_string(),
            "wrong controller",
        ),
        (
            200,
            json!({"controller": k_hex, "tip": {"height": 1, "hash": valid_hash}}).to_string(),
            "missing signer field",
        ),
        (
            200,
            json!({"controller": k_hex, "signer": "not_a_pubkey", "tip": {"height": 1, "hash": valid_hash}}).to_string(),
            "non-hex signer",
        ),
        (
            200,
            json!({"controller": k_hex, "signer": format!("04{}", "11".repeat(64)), "tip": {"height": 1, "hash": valid_hash}}).to_string(),
            "uncompressed 65-byte signer",
        ),
        (
            200,
            json!({"controller": k_hex, "signer": key(3).to_hex().to_uppercase(), "tip": {"height": 1, "hash": valid_hash}}).to_string(),
            "uppercase signer",
        ),
        (
            200,
            json!({"controller": k_hex, "signer": null, "tip": {"height": -1, "hash": valid_hash}}).to_string(),
            "negative tip.height",
        ),
        (
            200,
            json!({"controller": k_hex, "signer": null, "tip": {"height": 1, "hash": "1234"}}).to_string(),
            "short tip.hash",
        ),
        (
            200,
            json!({"controller": k_hex, "signer": null, "tip": {"height": 1, "hash": "zz".repeat(32)}}).to_string(),
            "non-hex tip.hash",
        ),
        (
            200,
            json!({"controller": k_hex, "signer": null, "tip": {"height": 1, "hash": valid_hash.to_uppercase()}}).to_string(),
            "uppercase tip.hash",
        ),
    ];
    for (code, body, label) in bad_cases {
        let chain = Arc::new(Mutex::new(Chain::with_delegation(DelegationMode::Custom(code, body))));
        let url = format!("{}/api", serve(chain));
        let res = staking::read_staking(&url, &k, None, vec![], vec![]);
        assert!(res.is_err(), "{label}: expected Err (row 1), got {res:?}");
    }
}

/// When `/delegation/<controller>` returns 404, the 4-step fallback handles:
/// (a) same-block `Join1 -> Leave1 -> Join2` even when `Join1` appears before `Join2` in the block;
/// (b) a page-boundary reorg between Page 1 (`confirmed == 25`) and `txs/chain/{last}` (`Err`,
///     never "in no pool");
/// (c) a genuine 25-transaction history on a steady chain (`Ok(live: None)`).
#[test]
fn fallback_404_handles_same_block_rejoin_and_page_boundary_reorg() {
    let k = key(1);
    let (p1, p2) = (key(41), key(42));

    // (a) Same-block Join1 -> Leave1 -> Join2 in forward block order (`Join1` listed before `Join2`).
    let chain = Arc::new(Mutex::new(Chain::with_delegation(DelegationMode::Absent(404))));
    chain.lock().unwrap().forward_within_block = true;
    let url = serve(chain.clone());
    let j2 = {
        let mut c = chain.lock().unwrap();
        let j1 = c.join(&k, &p1);
        c.leave(&j1);
        let j2 = c.join(&k, &p2);
        c.mine();
        j2
    };
    let st = staking::read_staking(&url, &k, None, vec![], vec![])
        .expect("same-block Join1 -> Leave1 -> Join2 read on restored phone");
    assert_eq!(
        st.live.as_ref().map(|r| (r.txid.clone(), r.vout, r.signer.clone())),
        Some((j2.0.clone(), j2.1, p2.to_hex())),
        "must not stop at Join1's Ended before scanning Join2 at the same block height"
    );

    // (b) Page-boundary reorg: Join1 in block 2, then 25 payouts in block 3 (`confirmed == 25` on
    // Page 1, ending at block 3), and when `txs/chain/{last}` is requested, block 3 is taken back
    // so `last` leaves confirmed history and `txs/chain/{last}` returns `[]` while Join1 is still
    // in force in block 2.
    let chain_reorg = Arc::new(Mutex::new(Chain::with_delegation(DelegationMode::Absent(404))));
    let url_reorg = serve(chain_reorg.clone());
    {
        let mut c = chain_reorg.lock().unwrap();
        c.join(&k, &p1);
        c.mine();
        for _ in 0..25 {
            c.payout(&k);
        }
        c.mine();
        c.reorg_on_chain_page = true;
    }
    let res = staking::read_staking(&url_reorg, &k, None, vec![], vec![]);
    assert!(
        res.is_err(),
        "page-boundary reorg during fallback walk must return Err (row 1), never 'in no pool': {res:?}"
    );

    // (c) Legitimate 25 confirmed payouts on a steady chain (no join, no reorg): cleanly `live: None`.
    let chain_steady = Arc::new(Mutex::new(Chain::with_delegation(DelegationMode::Absent(404))));
    let url_steady = serve(chain_steady.clone());
    {
        let mut c = chain_steady.lock().unwrap();
        for _ in 0..25 {
            c.payout(&k);
        }
        c.mine();
    }
    let st_steady = staking::read_staking(&url_steady, &k, None, vec![], vec![])
        .expect("steady 25-tx history without reorg succeeds");
    assert!(st_steady.live.is_none());
}

/// If `/tx/<id>/outspend/<vout>` names a spender and `/tx/<spender>` answers 404, `membership_from`
/// returns `Err` (row 1), NEVER `InForce`.
#[test]
fn spender_404_returns_err_never_in_force() {
    let k = key(1);
    let p1 = key(51);
    for mode in [DelegationMode::Enabled, DelegationMode::Absent(404)] {
        let chain = Arc::new(Mutex::new(Chain::with_delegation(mode.clone())));
        let url = serve(chain.clone());
        let r1 = {
            let mut c = chain.lock().unwrap();
            let r1 = c.join(&k, &p1);
            c.mine();
            c.phantom_spender_for = Some(r1.clone());
            r1
        };
        let res = staking::read_staking(&url, &k, Some(r1), vec![], vec![p1.to_hex()]);
        assert!(res.is_err(), "{mode:?}: 404 on named spender must return Err, got {res:?}");
    }
}

/// Stale `/delegation/<controller>` cache:
/// (a) `signer: null` at `tip.height = H` while a Join confirmed at `H + 1` (found via `known`, via
///     `history`, and on a restored phone);
/// (b) `signer: P1` at `tip.height = H` right after a Leave confirmed at `H + 1` (even with 3,000
///     old payouts before `H`), and when a new `Join2` also confirmed after the Leave;
/// (c) `signer: P1` at the CURRENT tip `H` when Esplora holds no record of `P1` -> `Err` (row 1).
#[test]
fn stale_delegation_cache_after_fresh_join_or_leave() {
    let k = key(1);
    let (p1, p2) = (key(61), key(62));

    // (a) Stale `signer: null` at H while Join confirmed at H + 1.
    let chain_a = Arc::new(Mutex::new(Chain::new()));
    let url_a = format!("{}/api", serve(chain_a.clone()));
    let (joined, history_a) = {
        let mut c = chain_a.lock().unwrap();
        let stale_h = c.blocks.len() as u32;
        let stale_hash = c.blocks.last().unwrap().hash.clone();
        c.delegation = DelegationMode::Custom(
            200,
            json!({
                "controller": k.to_hex(),
                "signer": null,
                "tip": { "height": stale_h, "hash": stale_hash },
                "age_s": 3,
            })
            .to_string(),
        );
        let j = c.join(&k, &p1);
        c.mine();
        (j, c.wallet_history(&k))
    };
    for (label, known, hist) in [
        ("via known", Some(joined.clone()), vec![]),
        ("via history", None, history_a),
        ("restored phone", None, vec![]),
    ] {
        let st = staking::read_staking(&url_a, &k, known, hist, vec![])
            .unwrap_or_else(|e| panic!("stale null ({label}): {e}"));
        assert_eq!(st.live.as_ref().map(|r| (r.txid.clone(), r.vout)), Some(joined.clone()), "{label}");
    }

    // (b) Stale `signer: P1` at H right after Leave confirmed at H + 1, with 3,000 old payouts!
    let chain_b = Arc::new(Mutex::new(Chain::new()));
    let url_b = format!("{}/api", serve(chain_b.clone()));
    {
        let mut c = chain_b.lock().unwrap();
        let r1 = c.join(&k, &p1);
        c.mine();
        for _ in 0..3_000 {
            c.payout(&k);
        }
        c.mine();
        let stale_h = c.blocks.len() as u32;
        let stale_hash = c.blocks.last().unwrap().hash.clone();
        c.delegation = DelegationMode::Custom(
            200,
            json!({
                "controller": k.to_hex(),
                "signer": p1.to_hex(),
                "tip": { "height": stale_h, "hash": stale_hash },
                "age_s": 2,
            })
            .to_string(),
        );
        c.leave(&r1);
        c.mine();
        c.requests.clear();
    }
    let st_b = staking::read_staking(&url_b, &k, None, vec![], vec![])
        .expect("stale P1 right after confirmed Leave resolves cleanly without hitting 3,000-payout cap");
    assert!(st_b.live.is_none(), "membership ended at H + 1: {:?}", st_b.live);
    assert!(chain_b.lock().unwrap().requests.len() <= 11, "resolved in constant requests");

    // If a new Join2 to P2 ALSO confirmed after Leave in the stale window, it is found!
    let j2 = {
        let mut c = chain_b.lock().unwrap();
        let j2 = c.join(&k, &p2);
        c.mine();
        j2
    };
    let st_rejoined = staking::read_staking(&url_b, &k, None, vec![], vec![])
        .expect("Join2 after Leave in stale window found");
    assert_eq!(st_rejoined.live.as_ref().map(|r| (r.txid.clone(), r.vout)), Some(j2));

    // (c) Inconsistent explorer: `/delegation` claims `signer: P1` at the CURRENT tip `(H, hash_H)`,
    // while Esplora holds zero records of `P1` -> must return `Err` (row 1), never `live: None`!
    let chain_c = Arc::new(Mutex::new(Chain::new()));
    let url_c = format!("{}/api", serve(chain_c.clone()));
    {
        let mut c = chain_c.lock().unwrap();
        let h = c.blocks.len() as u32;
        let hash = c.blocks.last().unwrap().hash.clone();
        c.delegation = DelegationMode::Custom(
            200,
            json!({
                "controller": k.to_hex(),
                "signer": p1.to_hex(),
                "tip": { "height": h, "hash": hash },
                "age_s": 0,
            })
            .to_string(),
        );
    }
    assert!(
        staking::read_staking(&url_c, &k, None, vec![], vec![]).is_err(),
        "disagreement between /delegation and Esplora at the same tip must return Err"
    );
}

/// Malformed `/scripthash/:h/utxo` answers (object instead of array, missing `txid`, `vout`,
/// `value`, `status.confirmed`, or confirmed without `block_height`) return `Err`, and `waiting_of`
/// only accepts a record statement whose `record_vout == r.vout`.
#[test]
fn strict_utxo_json_and_waiting_statement_vout() {
    let k = key(1);
    let p1 = key(71);
    let valid_txid = "aa".repeat(32);
    let upper_txid = "AA".repeat(32);
    let short_txid = "aa".repeat(31);
    let long_txid = "aa".repeat(33);
    let bad_utxos = [
        r#"{"error":"busy"}"#.to_string(),
        r#"[{}]"#.to_string(),
        format!(r#"[{{"txid":"{valid_txid}","vout":0,"status":{{"confirmed":false}}}}]"#),
        format!(r#"[{{"txid":"{valid_txid}","vout":0,"value":1000}}]"#),
        format!(r#"[{{"txid":"{valid_txid}","vout":0,"value":1000,"status":{{"confirmed":true}}}}]"#),
        r#"[{"txid":"x","vout":0,"value":1000,"status":{"confirmed":true,"block_height":1}}]"#.to_string(),
        r#"[{"txid":"x","vout":0,"value":1000,"status":{"confirmed":false}}]"#.to_string(),
        r#"[{"txid":"../foo","vout":0,"value":1000,"status":{"confirmed":true,"block_height":1}}]"#.to_string(),
        r#"[{"txid":"../foo","vout":0,"value":1000,"status":{"confirmed":false}}]"#.to_string(),
        format!(r#"[{{"txid":"{upper_txid}","vout":0,"value":1000,"status":{{"confirmed":true,"block_height":1}}}}]"#),
        format!(r#"[{{"txid":"{upper_txid}","vout":0,"value":1000,"status":{{"confirmed":false}}}}]"#),
        format!(r#"[{{"txid":"{short_txid}","vout":0,"value":1000,"status":{{"confirmed":true,"block_height":1}}}}]"#),
        format!(r#"[{{"txid":"{short_txid}","vout":0,"value":1000,"status":{{"confirmed":false}}}}]"#),
        format!(r#"[{{"txid":"{long_txid}","vout":0,"value":1000,"status":{{"confirmed":true,"block_height":1}}}}]"#),
        format!(r#"[{{"txid":"{long_txid}","vout":0,"value":1000,"status":{{"confirmed":false}}}}]"#),
    ];
    for bad_utxo in &bad_utxos {
        let chain = Arc::new(Mutex::new(Chain::with_delegation(DelegationMode::Absent(404))));
        chain.lock().unwrap().custom_utxo = Some(bad_utxo.clone());
        let url = serve(chain);
        let res = staking::read_staking(&url, &k, None, vec![], vec![p1.to_hex()]);
        assert!(res.is_err(), "bad /utxo {bad_utxo} must return Err, got {res:?}");
    }

    // `waiting_of`: statement naming vout 1 on a tx whose record is at vout 0 must NOT match!
    let rec_spk = sequentia_delegation_script(&k, &p1);
    let make_stmt = |record_vout: i64, expiry: i64| {
        let s = Builder::new()
            .push_opcode(OP_RETURN)
            .push_slice(b"SEQREC")
            .push_int(record_vout)
            .push_int(expiry)
            .push_slice(&[7u8; 64])
            .into_script();
        assert_eq!(
            lwk_wollet::parse_record_statement(&s).map(|(v, e, _)| (v, e)),
            Some((record_vout as u32, expiry as u32))
        );
        s
    };
    let wrong_stmt = make_stmt(1, 555);
    let right_stmt = make_stmt(0, 777);

    for (stmt, expected_expiry) in [(wrong_stmt, None), (right_stmt, Some(777))] {
        let chain = Arc::new(Mutex::new(Chain::new()));
        let url = serve(chain.clone());
        {
            let mut c = chain.lock().unwrap();
            let coin = c.outside_coin();
            let pay = Tx {
                txid: c.txid(),
                ins: vec![coin],
                outs: vec![Out { spk: p2wpkh_script_pubkey(&k), value: 100_000 }],
            };
            let rec = Tx {
                txid: c.txid(),
                ins: vec![(pay.txid.clone(), 0)],
                outs: vec![
                    Out { spk: rec_spk.clone(), value: 99_000 },
                    Out { spk: stmt, value: 0 },
                ],
            };
            c.push(pay);
            c.push(rec);
        }
        let st = staking::read_staking(&url, &k, None, vec![], vec![]).unwrap();
        assert_eq!(st.waiting.unwrap().expiry, expected_expiry);
    }
}

/// `quote_delegation_spend` includes signature-size margin so a real ECDSA signature 1-2 bytes
/// longer than the dummy `[0x11; 32]` key never fails `fee_holds` at the leave floor.
#[test]
fn leave_floor_signature_margin_holds_for_longer_real_signature() {
    let chain = staking::StakeChain::testnet();
    let pool = key(81);
    // 28-byte reclaim script: at 71-byte sig+sighash (`[0x11; 32]`), vsize = 240 (floor at par = 24);
    // at 72-byte sig+sighash (real key), vsize = 241 (floor at par = 25)!
    let reclaim_28 = Script::from(vec![0x51; 28]);
    let tip = 200_000u32;
    let throwaway = SecretKey::from_slice(&[0x11; 32]).unwrap();

    // Find a deterministic txid and real key where `[0x11; 32]` produces a <= 240 vB spend and
    // `real_sk` produces a 241 vB spend at `fee_atoms = 24`.
    let mut pair = None;
    'search: for tx_byte in 1u8..=60 {
        let txid_hex = format!("{tx_byte:02x}").repeat(32);
        let rec_txid = delegation_txid_from_hex(&txid_hex).unwrap();
        let build_with = |sk: &SecretKey, val: u64, fee_atoms: u64| {
            lwk_wollet::build_delegation_spend_tx(&lwk_wollet::DelegationSpendPlan {
                record_txid: rec_txid,
                record_vout: 0,
                record_value: val,
                asset: chain.asset(),
                current_signer: pool.clone(),
                controller_secret: *sk,
                rotate_to: None,
                reclaim_spk: reclaim_28.clone(),
                fee_atoms,
                dust_floor: staking::DUST_FLOOR,
                locktime: tip,
                signing: chain.signing_after(tip).unwrap(),
                genesis_hash: chain.genesis(),
                expiry_height: chain.statement_expiry(tip).unwrap(),
            })
            .unwrap()
            .0
        };
        let dummy_v = staking::vsize_of(&build_with(&throwaway, 1_024, 24)).unwrap();
        if dummy_v > 240 {
            continue;
        }
        for sk_byte in 2u8..=80 {
            let sk = SecretKey::from_slice(&[sk_byte; 32]).unwrap();
            let real_v = staking::vsize_of(&build_with(&sk, 1_024, 24)).unwrap();
            if real_v == 241 {
                pair = Some((txid_hex, sk));
                break 'search;
            }
        }
    }
    let (txid_hex, real_sk) = pair.expect("found a 240 vs 241 vB signature pair");
    let rec = |value: u64| ambra_core::api::DelegationRecord {
        txid: txid_hex.clone(),
        vout: 0,
        value,
        signer: pool.to_hex(),
        confirmed: true,
    };
    let wallet_fee = staking::StakeFee::at_node_rate(100_000_000).unwrap();

    // At 1,024 atoms (only 24 atoms above DUST_FLOOR = 1,000, 1 atom short of 241 vB's 25-atom floor):
    // quote_delegation_spend must refuse upfront with LEAVE_UNAFFORDABLE rather than quoting 24 and
    // letting Confirm fail fee_holds!
    let err = staking::quote_delegation_spend(&chain, &rec(1_024), None, reclaim_28.clone(), tip, &wallet_fee)
        .expect_err("1,024 cannot cover a 241 vB real signature at the floor");
    assert!(err.to_string().contains(staking::LEAVE_UNAFFORDABLE), "{err}");

    // At 1,025 atoms (25 atoms above DUST_FLOOR): quote_delegation_spend quotes 25 and Confirm succeeds!
    let quoted_floor = staking::quote_delegation_spend(&chain, &rec(1_025), None, reclaim_28.clone(), tip, &wallet_fee).unwrap();
    assert_eq!(quoted_floor, 25);
    let (raw_floor, _) = staking::build_delegation_spend_paying(
        &chain,
        &rec(1_025),
        &real_sk,
        None,
        reclaim_28.clone(),
        tip,
        &wallet_fee,
        quoted_floor,
    )
    .expect("Confirm with the real key succeeds at the quoted leave-floor fee");
    assert_eq!(staking::fee_paid(&raw_floor).unwrap(), 25);

    // At 100,000 atoms priced directly at NETWORK_FLOOR_KVB (100 ref/kvB): quotes 25 (covering 241 vB),
    // so Confirm with the real key also succeeds!
    let floor_rate = staking::floor_at(100_000_000).unwrap();
    let quoted_100 = staking::quote_delegation_spend(&chain, &rec(100_000), None, reclaim_28.clone(), tip, &floor_rate).unwrap();
    assert_eq!(quoted_100, 25);
    staking::build_delegation_spend_paying(&chain, &rec(100_000), &real_sk, None, reclaim_28, tip, &floor_rate, quoted_100)
        .expect("Confirm with the real key succeeds at NETWORK_FLOOR_KVB");
}

/// Once a live delegation record is verified, a failing or malformed best-effort
/// `scripthash/{p2wpkh}/txs` page must NEVER fail `read_staking` or block Move/Leave.
#[test]
fn best_effort_p2wpkh_mempool_page_never_fails_verified_live_record() {
    let k = key(1);
    let p1 = key(82);
    let p2wpkh_hash = staking::scripthash(&p2wpkh_script_pubkey(&k));
    for mode in [DelegationMode::Enabled, DelegationMode::Absent(404)] {
        for (code, body, label) in [
            (500u16, "Internal Server Error".to_string(), "HTTP 500"),
            (200u16, json!({"error": "busy"}).to_string(), "non-list JSON"),
        ] {
            let chain = Arc::new(Mutex::new(Chain::with_delegation(mode.clone())));
            let url = format!("{}/api", serve(chain.clone()));
            let joined = {
                let mut c = chain.lock().unwrap();
                let j = c.join(&k, &p1);
                c.mine();
                c.custom_scripthash_txs = Some((p2wpkh_hash.clone(), code, body));
                j
            };
            let known = if matches!(mode, DelegationMode::Absent(_)) { Some(joined.clone()) } else { None };
            let st = staking::read_staking(&url, &k, known, vec![], vec![])
                .unwrap_or_else(|e| panic!("{mode:?} ({label}): best-effort P2WPKH page must not fail verified live record: {e}"));
            assert_eq!(st.live.as_ref().map(|r| (r.txid.clone(), r.vout)), Some(joined));
            assert_eq!(st.live.unwrap().signer, p1.to_hex());
        }
    }
}

/// Multi-page fallback history scan snapshots `(blocks/tip/hash, blocks/tip/height)` BEFORE page 1,
/// fails strictly if `blocks/tip/hash` fails, and verifies tip + anchor before every page 2+ return
/// (both `Ok(None)` and `Ok(Some(_))`).
#[test]
fn fallback_multipage_reorg_after_page1_and_failed_tip_hash_return_err() {
    let k = key(1);
    let p1 = key(83);

    // (a) Same-height reorg right after page 1 that keeps the 25th-tx anchor intact in block 2
    // while replacing block 3 with a newer Join: must return Err, never Ok(live: None).
    let chain_reorg_join = Arc::new(Mutex::new(Chain::with_delegation(DelegationMode::Absent(404))));
    let url_a = serve(chain_reorg_join.clone());
    {
        let mut c = chain_reorg_join.lock().unwrap();
        c.payout(&k); // tx #25 (anchor), stays intact in block 2
        c.mine();
        for _ in 0..24 {
            c.payout(&k); // txs #1..24 in block 3
        }
        c.mine();
        c.reorg_after_page1 = Some((k.clone(), Some(p1.clone())));
    }
    let res_a = staking::read_staking(&url_a, &k, None, vec![], vec![]);
    assert!(
        res_a.is_err(),
        "reorg after page 1 adding a newer Join above intact anchor must return Err, got {res_a:?}"
    );

    // (b) Failed `blocks/tip/hash` (HTTP 500) during a multi-page scan must return Err.
    let chain_tip_500 = Arc::new(Mutex::new(Chain::with_delegation(DelegationMode::Absent(404))));
    let url_b = serve(chain_tip_500.clone());
    {
        let mut c = chain_tip_500.lock().unwrap();
        for _ in 0..25 {
            c.payout(&k);
        }
        c.mine();
        c.fail_tip_hash = true;
    }
    let res_b = staking::read_staking(&url_b, &k, None, vec![], vec![]);
    assert!(
        res_b.is_err(),
        "HTTP 500 on blocks/tip/hash during multi-page scan must return Err, got {res_b:?}"
    );

    // (c) Same-height reorg right after page 1 when page 2 finds an InForce record: verify_paging
    // runs before Ok(Some(_)) on page 2+ and returns Err.
    let chain_reorg_inforce = Arc::new(Mutex::new(Chain::with_delegation(DelegationMode::Absent(404))));
    let url_c = serve(chain_reorg_inforce.clone());
    {
        let mut c = chain_reorg_inforce.lock().unwrap();
        c.join(&k, &p1); // on page 2 (block 2)
        c.payout(&k);    // tx #25 anchor (block 2)
        c.mine();
        for _ in 0..24 {
            c.payout(&k); // txs #1..24 (block 3)
        }
        c.mine();
        c.reorg_after_page1 = Some((k.clone(), None));
    }
    let res_c = staking::read_staking(&url_c, &k, None, vec![], vec![]);
    assert!(
        res_c.is_err(),
        "reorg after page 1 must fail verify_paging even on page 2 InForce return, got {res_c:?}"
    );
}

/// On a `404`/`405` fallback explorer, confirmed P2WPKH history is scanned BEFORE checking the
/// 50-unconfirmed limit so a confirmed Join on page 1 still succeeds under 60 unconfirmed dust txs,
/// while no live record under 60 unconfirmed txs still fails with "too many transactions waiting".
#[test]
fn fallback_404_405_scans_confirmed_history_before_50_unconfirmed_refusal() {
    let k = key(1);
    let p1 = key(84);
    for code in [404u16, 405u16] {
        let chain = Arc::new(Mutex::new(Chain::with_delegation(DelegationMode::Absent(code))));
        let url = serve(chain.clone());
        let joined = {
            let mut c = chain.lock().unwrap();
            let j = c.join(&k, &p1);
            c.mine();
            for _ in 0..60 {
                c.payout(&k);
            }
            j
        };
        let st = staking::read_staking(&url, &k, None, vec![], vec![])
            .unwrap_or_else(|e| panic!("Absent({code}) with live join on page 1 + 60 unconfirmed dust must succeed: {e}"));
        assert_eq!(st.live.as_ref().map(|r| (r.txid.clone(), r.vout)), Some(joined.clone()));

        // After confirmed Leave (no live record), 60 unconfirmed dust txs still fail.
        {
            let mut c = chain.lock().unwrap();
            c.mempool.clear();
            c.leave(&joined);
            c.mine();
            for _ in 0..60 {
                c.payout(&k);
            }
        }
        let err = staking::read_staking(&url, &k, None, vec![], vec![])
            .expect_err("Absent fallback with live == None and >= 50 unconfirmed txs must return Err");
        assert!(err.to_string().contains("too many transactions waiting"), "{err}");
    }
}

/// `/delegation/<controller>` validates `tip.hash` against `/block-height/0` even at `height: 0`
/// (both `signer: null` and stale `signer: Some` after Leave) and requires lowercase 64-hex.
#[test]
fn delegation_tip_hash_validated_at_height_zero_and_lowercase_hex() {
    let k = key(1);
    let p1 = key(85);
    let wrong_hash = "cd".repeat(32);

    // (a) `signer: null` with `height: 0` and MATCHING genesis hash succeeds.
    let chain_ok = Arc::new(Mutex::new(Chain::new()));
    let url_ok = format!("{}/api", serve(chain_ok.clone()));
    let joined = {
        let mut c = chain_ok.lock().unwrap();
        let ghash = c.genesis_hash.clone();
        c.delegation = DelegationMode::Custom(
            200,
            json!({
                "controller": k.to_hex(),
                "signer": null,
                "tip": { "height": 0, "hash": ghash },
                "age_s": 0,
            })
            .to_string(),
        );
        let j = c.join(&k, &p1);
        c.mine();
        j
    };
    let st_ok = staking::read_staking(&url_ok, &k, None, vec![], vec![])
        .expect("matching genesis hash at height 0 succeeds");
    assert_eq!(st_ok.live.as_ref().map(|r| (r.txid.clone(), r.vout)), Some(joined));

    // (b) `signer: null` with `height: 0` and MISMATCHED genesis hash returns Err.
    let chain_bad_null = Arc::new(Mutex::new(Chain::new()));
    let url_bad_null = format!("{}/api", serve(chain_bad_null.clone()));
    chain_bad_null.lock().unwrap().delegation = DelegationMode::Custom(
        200,
        json!({
            "controller": k.to_hex(),
            "signer": null,
            "tip": { "height": 0, "hash": wrong_hash },
            "age_s": 0,
        })
        .to_string(),
    );
    assert!(
        staking::read_staking(&url_bad_null, &k, None, vec![], vec![]).is_err(),
        "mismatched genesis hash at height 0 (signer: null) must return Err"
    );

    // (c) Stale `signer: P1` with `height: 0` and MISMATCHED genesis hash after Leave returns Err.
    let chain_bad_some = Arc::new(Mutex::new(Chain::new()));
    let url_bad_some = format!("{}/api", serve(chain_bad_some.clone()));
    {
        let mut c = chain_bad_some.lock().unwrap();
        let r = c.join(&k, &p1);
        c.mine();
        c.leave(&r);
        c.mine();
        c.delegation = DelegationMode::Custom(
            200,
            json!({
                "controller": k.to_hex(),
                "signer": p1.to_hex(),
                "tip": { "height": 0, "hash": wrong_hash },
                "age_s": 0,
            })
            .to_string(),
        );
    }
    assert!(
        staking::read_staking(&url_bad_some, &k, None, vec![], vec![]).is_err(),
        "mismatched genesis hash at height 0 (stale signer: Some) must return Err"
    );

    // (d) Uppercase `tip.hash` with a live `signer: Some(p1)` (where `block_hash_at` is not called)
    // must still be rejected by `parse_delegation_answer`.
    let chain_upper = Arc::new(Mutex::new(Chain::new()));
    let url_upper = format!("{}/api", serve(chain_upper.clone()));
    {
        let mut c = chain_upper.lock().unwrap();
        c.join(&k, &p1);
        c.mine();
        let h = c.blocks.len() as u32;
        let upper_hash = c.blocks.last().unwrap().hash.to_uppercase();
        c.delegation = DelegationMode::Custom(
            200,
            json!({
                "controller": k.to_hex(),
                "signer": p1.to_hex(),
                "tip": { "height": h, "hash": upper_hash },
                "age_s": 0,
            })
            .to_string(),
        );
    }
    assert!(
        staking::read_staking(&url_upper, &k, None, vec![], vec![]).is_err(),
        "uppercase tip.hash must be rejected by parse_delegation_answer"
    );
}

#[test]
#[ignore = "read-only live check against sequentiatestnet.com"]
fn live_testnet_delegation_route_readonly() {
    use lwk_wollet::elements::hex::FromHex;
    let esplora = "https://sequentiatestnet.com/api";
    assert_eq!(staking::explorer_origin(esplora), "https://sequentiatestnet.com");

    // 1. Unknown controller: GET /delegation/<controller> returns signer: null, read_staking returns None.
    let unknown_hex = "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798";
    let unknown = Vec::<u8>::from_hex(unknown_hex).unwrap();
    let none = staking::record_in_force(esplora, &unknown, None, vec![], vec![])
        .expect("unknown controller parses cleanly from live /delegation");
    assert!(none.is_none(), "expected no delegation for unused key, got {none:?}");
    let read_none = staking::read_staking(esplora, &unknown, None, vec![], vec![])
        .expect("read_staking succeeds for unused key against live testnet");
    assert!(read_none.live.is_none());
    assert!(read_none.tip > 0);
    println!(
        "LIVE_TESTNET unknown controller={unknown_hex} live=None tip={}",
        read_none.tip
    );

    // 2. Active delegator controller on public testnet (with zero hints, zero history, zero probe_signers).
    let active_hex = std::env::var("LIVE_TESTNET_ACTIVE_CONTROLLER").unwrap_or_else(|_| {
        "039469314f6cc75fe0a5dd75e4d3585ded25bb0fda8f598f58759fab1007254494".to_string()
    });
    let active = Vec::<u8>::from_hex(&active_hex).unwrap();
    let rec = staking::record_in_force(esplora, &active, None, vec![], vec![])
        .expect("active controller parses and verifies on-chain against live testnet")
        .expect("active controller holds a verified live delegation record");
    assert!(rec.confirmed);
    assert!(rec.value > 0);
    let read_active = staking::read_staking(esplora, &active, None, vec![], vec![])
        .expect("read_staking succeeds for active delegator on live testnet");
    assert_eq!(read_active.live.as_ref().map(|r| (&r.txid, r.vout, &r.signer)), Some((&rec.txid, rec.vout, &rec.signer)));
    println!(
        "LIVE_TESTNET active controller={active_hex} record={}:{} value={} signer={} tip={}",
        rec.txid, rec.vout, rec.value, rec.signer, read_active.tip
    );
}
