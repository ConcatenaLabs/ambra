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
//! The explorer stand-in serves, from the model: `/blocks/tip/height`; `/tx/:txid` (404 for a
//! transaction neither in a block nor in the mempool); `/tx/:txid/outspend/:vout` (a spender in a
//! block before one in the mempool); `/scripthash/:hash/utxo` (unspent in a block or the mempool,
//! leaving out a coin a mempool transaction spends); `/scripthash/:hash/txs` (the mempool's
//! transactions, newest first, then 25 in blocks, newest first) and `/scripthash/:hash/txs/chain/:last`
//! (the next 25 in blocks after `last`).

use ambra_core::staking;
use lwk_wollet::elements::hashes::{sha256, Hash};
use lwk_wollet::elements::hex::ToHex;
use lwk_wollet::elements::secp256k1_zkp::{PublicKey, Secp256k1, SecretKey};
use lwk_wollet::elements::Script;
use lwk_wollet::sequentia_delegation::{p2wpkh_script_pubkey, parse_delegation_script, sequentia_delegation_script};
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

/// The model: blocks (height = index + 1) and a mempool, newest last.
#[derive(Default)]
struct Chain {
    blocks: Vec<Vec<Tx>>,
    mempool: Vec<Tx>,
    next: u64,
    /// An explorer answering badly: "no spent" (an outspend without `spent`), "not a list" (a
    /// history or a coin list that is no list), "no status" (a transaction without a status).
    bad: Option<&'static str>,
}

impl Chain {
    /// A chain past its first block, as every real one is.
    fn new() -> Chain {
        Chain { blocks: vec![vec![]], ..Default::default() }
    }

    fn txid(&mut self) -> String {
        self.next += 1;
        sha256::Hash::hash(&self.next.to_le_bytes()).to_byte_array().to_hex()
    }

    /// Every transaction with its height (`None`: in the mempool).
    fn all(&self) -> Vec<(&Tx, Option<u32>)> {
        let mut v: Vec<(&Tx, Option<u32>)> = vec![];
        for (h, b) in self.blocks.iter().enumerate() {
            for t in b {
                v.push((t, Some(h as u32 + 1)));
            }
        }
        for t in &self.mempool {
            v.push((t, None));
        }
        v
    }

    fn find(&self, txid: &str) -> Option<(&Tx, Option<u32>)> {
        self.all().into_iter().find(|(t, _)| t.txid == txid)
    }

    fn prevout(&self, txid: &str, vout: u32) -> Option<Out> {
        self.find(txid).and_then(|(t, _)| t.outs.get(vout as usize).cloned())
    }

    /// Who spends `txid:vout`: one in a block first, else one in the mempool.
    fn spender(&self, txid: &str, vout: u32) -> Option<(&Tx, Option<u32>)> {
        let mut found: Vec<(&Tx, Option<u32>)> =
            self.all().into_iter().filter(|(t, _)| t.ins.iter().any(|i| i.0 == txid && i.1 == vout)).collect();
        found.sort_by_key(|(_, h)| h.is_none());
        found.into_iter().next()
    }

    /// The oracle: the record of `controller` created in a block and spent by nothing in a block.
    fn in_force(&self, controller: &[u8]) -> Option<(String, u32)> {
        let mut spent_in_blocks = std::collections::BTreeSet::new();
        for b in &self.blocks {
            for t in b {
                for i in &t.ins {
                    spent_in_blocks.insert(i.clone());
                }
            }
        }
        let mut live = vec![];
        for b in &self.blocks {
            for t in b {
                for (v, o) in t.outs.iter().enumerate() {
                    if parse_delegation_script(&o.spk).is_some_and(|(c, _)| c == controller)
                        && !spent_in_blocks.contains(&(t.txid.clone(), v as u32))
                    {
                        live.push((t.txid.clone(), v as u32));
                    }
                }
            }
        }
        assert!(live.len() <= 1, "the model's chain holds two records of one key: {live:?}");
        live.pop()
    }

    /// A transaction in the mempool spending the record in force (a move or a leave): its id.
    fn spend_waiting(&self, rec: &(String, u32)) -> Option<String> {
        self.mempool.iter().find(|t| t.ins.contains(rec)).map(|t| t.txid.clone())
    }

    /// The chain's own check on a block's transaction: every input unspent before it, and at most
    /// one record per key.
    fn valid_in_block(&self, tx: &Tx, block: &[Tx]) -> bool {
        let chain: Vec<&Tx> = self.blocks.iter().flatten().chain(block.iter()).collect();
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
        self.blocks.push(block);
        self.mempool = left;
    }

    /// The last block taken back: its transactions return to the mempool, ahead of those there.
    fn take_back(&mut self) {
        if self.blocks.len() < 2 {
            return; // never the chain's first block
        }
        if let Some(b) = self.blocks.pop() {
            let mut back = b;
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

    fn status(h: Option<u32>) -> Value {
        match h {
            Some(h) => json!({ "confirmed": true, "block_height": h, "block_hash": format!("{h:064x}") }),
            None => json!({ "confirmed": false }),
        }
    }

    fn tx_json(&self, t: &Tx, h: Option<u32>) -> Value {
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
            "status": Self::status(h),
        })
    }

    fn touches(&self, t: &Tx, hash: &str) -> bool {
        t.outs.iter().any(|o| staking::scripthash(&o.spk) == hash)
            || t.ins.iter().any(|(id, v)| self.prevout(id, *v).is_some_and(|o| staking::scripthash(&o.spk) == hash))
    }

    fn answer(&self, path: &str) -> (u16, String) {
        let (code, body) = self.answer_well(path);
        let parts: Vec<&str> = path.trim_start_matches('/').split('/').collect();
        match (self.bad, parts.as_slice()) {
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

    fn answer_well(&self, path: &str) -> (u16, String) {
        let parts: Vec<&str> = path.trim_start_matches('/').split('/').collect();
        match parts.as_slice() {
            ["blocks", "tip", "height"] => (200, self.blocks.len().to_string()),
            ["tx", id] => match self.find(id) {
                Some((t, h)) => (200, self.tx_json(t, h).to_string()),
                None => (404, "Transaction not found".into()),
            },
            ["tx", id, "outspend", v] => {
                let v: u32 = v.parse().unwrap();
                match self.spender(id, v) {
                    Some((t, h)) => {
                        let vin = t.ins.iter().position(|i| i.0 == *id && i.1 == v).unwrap();
                        (200, json!({ "spent": true, "txid": t.txid, "vin": vin, "status": Self::status(h) }).to_string())
                    }
                    None => (200, json!({ "spent": false }).to_string()),
                }
            }
            ["scripthash", hash, "utxo"] => {
                let mut out = vec![];
                for (t, h) in self.all() {
                    for (v, o) in t.outs.iter().enumerate() {
                        if staking::scripthash(&o.spk) == *hash && self.spender(&t.txid, v as u32).is_none() {
                            out.push(json!({ "txid": t.txid, "vout": v, "value": o.value, "status": Self::status(h) }));
                        }
                    }
                }
                (200, Value::from(out).to_string())
            }
            ["scripthash", hash, "txs", rest @ ..] => {
                let mut confirmed: Vec<(&Tx, Option<u32>)> =
                    self.all().into_iter().filter(|(t, h)| h.is_some() && self.touches(t, hash)).collect();
                confirmed.reverse(); // newest first
                let mempool: Vec<(&Tx, Option<u32>)> =
                    self.all().into_iter().filter(|(t, h)| h.is_none() && self.touches(t, hash)).rev().collect();
                let mut page = vec![];
                match rest {
                    [] => {
                        for (t, h) in mempool.iter().take(50) {
                            page.push(self.tx_json(t, *h));
                        }
                        for (t, h) in confirmed.iter().take(25) {
                            page.push(self.tx_json(t, *h));
                        }
                    }
                    ["chain", last] => {
                        let from = confirmed.iter().position(|(t, _)| t.txid == *last).map(|i| i + 1).unwrap_or(confirmed.len());
                        for (t, h) in confirmed.iter().skip(from).take(25) {
                            page.push(self.tx_json(t, *h));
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
                let reason = if code == 200 { "OK" } else { "Not Found" };
                let _ = write!(stream, "HTTP/1.1 {code} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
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
fn read(url: &str, controller: &[u8], known: Option<(String, u32)>, history: Vec<(Option<u32>, ambra_core::api::DelegationRecord)>, probes: &[Vec<u8>]) -> Reading {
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
fn check_with(chain: &Arc<Mutex<Chain>>, url: &str, k: &[u8], known: &mut Option<(String, u32)>, own: bool, probes: &[Vec<u8>], at: &str) -> Reading {
    let (want, waiting, history, crowded) = {
        let c = chain.lock().unwrap();
        let w = c.in_force(k);
        let s = w.as_ref().and_then(|r| c.spend_waiting(r));
        // The explorer lists 50 of the staking address's transactions waiting at most: with more,
        // the reading cannot know every join waiting, and says it could not read.
        let hash = staking::scripthash(&p2wpkh_script_pubkey(k));
        let crowded = c.mempool.iter().filter(|t| c.touches(t, &hash)).count() >= 50;
        (w, s, if own { c.wallet_history(k) } else { vec![] }, crowded)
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
        Reading::Failed(e) if crowded && e.contains("too many transactions waiting") => {}
        Reading::Failed(e) => panic!("{at}: the reading failed: {e}"),
    }
    got
}

fn check(chain: &Arc<Mutex<Chain>>, url: &str, k: &[u8], known: &mut Option<(String, u32)>, probes: &[Vec<u8>], at: &str) -> Reading {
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
/// some pools off the board.
#[test]
fn every_generated_history_reads_as_the_chain_stands() {
    let k = key(1);
    let other = key(2);
    let pools: Vec<Vec<u8>> = (10..18).map(key).collect();
    let board: Vec<Vec<u8>> = pools[..5].to_vec(); // three pools are not on the board
    let mut readings = 0usize;
    for seed in 1..=40u64 {
        let chain = Arc::new(Mutex::new(Chain::new()));
        let url = serve(chain.clone());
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
/// its pools on the board: the newest join, then the membership forward, 200 steps.
#[test]
fn a_membership_of_200_moves_reads_from_its_join() {
    let k = key(1);
    let chain = Arc::new(Mutex::new(Chain::new()));
    let url = serve(chain.clone());
    let pools: Vec<Vec<u8>> = (10..18).map(key).collect();
    let mut rec = chain.lock().unwrap().join(&k, &pools[0]);
    chain.lock().unwrap().mine();
    for i in 0..200 {
        let mut c = chain.lock().unwrap();
        rec = c.move_(&rec, &k, &pools[1 + i % 7]);
        c.mine();
    }
    let got = check_with(&chain, &url, &k, &mut None, false, &[], "200 moves, restored, off the board");
    assert!(matches!(got, Reading::Stands { live: Some(_), .. }));
    // A leave of it waiting, from another device: still in force, row 2.
    let live = chain.lock().unwrap().in_force(&k).unwrap();
    chain.lock().unwrap().leave(&live);
    check_with(&chain, &url, &k, &mut None, false, &[], "200 moves, a leave waiting");
}

/// A device restored with no record remembered, whose pool is not on the board, with payouts at
/// the staking address after its join: read from the staking address's history until the cap,
/// then "could not read" (row 1), never "in no pool"; this finds where it turns.
#[test]
fn payouts_after_the_join_turn_the_reading_to_the_cap_never_to_none() {
    let k = key(1);
    let pool = key(10);
    let mut turned = None;
    for payouts in [0usize, 500, 998, 999, 1000, 1001, 3000] {
        let chain = Arc::new(Mutex::new(Chain::new()));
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
        println!("{payouts} payouts after the join: {got:?}");
        if got == Reading::TooLong && turned.is_none() {
            turned = Some(payouts);
        }
        // Remembered, the same membership reads at once whatever the history.
        let mut known = chain.lock().unwrap().in_force(&k);
        check(&chain, &url, &k, &mut known, &[], &format!("{payouts} payouts, remembered"));
    }
    println!("the reading turns to the cap at {turned:?} payouts after the join (pages of 25)");
    assert!(turned.is_some(), "3,000 payouts reach the cap");
}

/// Two devices, a block taken back at each step of a membership: the device that remembers a
/// record a replaced block held finds the membership again from the chain.
#[test]
fn a_block_taken_back_at_each_step_of_a_membership() {
    let k = key(1);
    let pools: Vec<Vec<u8>> = (10..18).map(key).collect();
    let chain = Arc::new(Mutex::new(Chain::new()));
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
        check(&chain, &url, &k, &mut a.clone(), &pools, &format!("{} blocks taken back, remembers the newest", depth + 1));
        check(&chain, &url, &k, &mut a, &pools[..1], &format!("{} blocks taken back, its own reading", depth + 1));
        check_with(&chain, &url, &k, &mut None, false, &[], &format!("{} blocks taken back, restored", depth + 1));
    }
}

/// One review's sequence: a restored phone after 65 joins and leaves, its membership a move, the
/// other phone's leave waiting in the mempool, its pool not on the board.
#[test]
fn a_restored_phone_after_65_joins_its_membership_a_move_and_a_leave_waiting() {
    let k = key(1);
    let pools: Vec<Vec<u8>> = (10..18).map(key).collect();
    {
        let chain = Arc::new(Mutex::new(Chain::new()));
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
        let got = check(&chain, &url, &k, &mut None, &pools[..3], "65 joins, a move, a leave waiting, restored");
        assert!(matches!(got, Reading::Stands { live: Some(_), step_waiting: true, .. }), "{got:?}");
    }
}

/// The other review's sequence: in force long ago, 30 payouts at the staking address since, another
/// device's join waiting.
#[test]
fn in_force_long_ago_30_payouts_since_and_a_join_waiting() {
    let k = key(1);
    let pools: Vec<Vec<u8>> = (10..18).map(key).collect();
    {
        let chain = Arc::new(Mutex::new(Chain::new()));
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
        let got = check_with(&chain, &url, &k, &mut None, false, &pools[..3], "in force, 30 payouts, a join waiting");
        assert!(matches!(got, Reading::Stands { live: Some(_), joins: 1, .. }), "{got:?}");
    }
}

/// A mined record, a join waiting and another device's move waiting: the move first (row 2).
#[test]
fn a_record_a_join_and_a_move_waiting_the_move_first() {
    let k = key(1);
    let pools: Vec<Vec<u8>> = (10..18).map(key).collect();
    {
        let chain = Arc::new(Mutex::new(Chain::new()));
        let url = serve(chain.clone());
        {
            let mut c = chain.lock().unwrap();
            let r = c.join(&k, &pools[0]);
            c.mine();
            c.join(&k, &pools[1]);
            c.move_(&r, &k, &pools[2]);
        }
        let got = check(&chain, &url, &k, &mut None, &pools, "a record, a join and a move waiting");
        assert!(matches!(got, Reading::Stands { live: Some(_), step_waiting: true, joins: 1 }), "{got:?}");
    }
}

/// A record whose block is taken back, read by a device that remembers it: not in a block now, and
/// the reading says so.
#[test]
fn a_remembered_record_whose_block_was_taken_back() {
    let k = key(1);
    let pools: Vec<Vec<u8>> = (10..18).map(key).collect();
    {
        let chain = Arc::new(Mutex::new(Chain::new()));
        let url = serve(chain.clone());
        chain.lock().unwrap().join(&k, &pools[0]);
        chain.lock().unwrap().mine();
        let mut known = chain.lock().unwrap().in_force(&k);
        chain.lock().unwrap().take_back();
        let got = check(&chain, &url, &k, &mut known, &pools, "a remembered record whose block was taken back");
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
    for bad in ["no spent", "not a list", "no status", "a step without status"] {
        let chain = Arc::new(Mutex::new(Chain::new()));
        let url = serve(chain.clone());
        let r = chain.lock().unwrap().join(&k, &pools[0]);
        chain.lock().unwrap().mine();
        let m = chain.lock().unwrap().move_(&r, &k, &pools[1]);
        chain.lock().unwrap().mine();
        if bad == "a step without status" {
            // Left, in a block: the membership ended; its steps' statuses cannot be read.
            chain.lock().unwrap().leave(&m);
            chain.lock().unwrap().mine();
        }
        let known = chain.lock().unwrap().in_force(&k);
        chain.lock().unwrap().bad = Some(bad);
        for (name, known) in [("remembers", known), ("restored", None)] {
            let got = read(&url, &k, known, vec![], &pools[..1]);
            println!("{bad}, {name}: {got:?}");
            assert!(matches!(got, Reading::Failed(_)), "{bad}, {name}: could not read, never an answer: {got:?}");
        }
    }
}
