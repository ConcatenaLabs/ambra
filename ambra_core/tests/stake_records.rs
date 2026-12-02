//! Ambra's staking pools against a real `sequentiad`: a join, a move and a
//! leave built by `ambra_core::staking`, each confirmed in a block.
//!
//! Each test starts a proof-of-stake `sequentiad` on a fresh `elementsregtest`
//! chain, funds a wallet with Ambra's own descriptor from the genesis output,
//! and puts the node back on its default relay policy, under which everything
//! Ambra builds must relay. Ambra talks to an explorer, not to a node, so the
//! test serves the handful of Esplora endpoints the staking code reads
//! (`/blocks/tip/height`, `/scripthash/:h/utxo`, `/scripthash/:h/txs[/chain/:t]`,
//! `/tx/:t/outspend/:n`, `POST /tx`), answered from the node's own RPC. Every
//! transaction Ambra broadcasts goes through that `POST /tx`, and the tip it
//! signs for is the one `/blocks/tip/height` reports.
//!
//! Every record Ambra creates, by a join or a move, carries the staking key's
//! statement over it at output 1, which each case checks (index, expiry, and the
//! signature under the staking key over this chain, the record's script and the
//! first input); each fee is checked against the node's own vsize. Ambra's fee
//! here is its usual rate (2,000 reference atoms per 1000 vbytes) at the node's
//! rate for the Sequence token, 1:1 on these chains.
//!
//! `records_from_block_one`, on a chain with the second generation of stake
//! records, the record hardening and (on a node that has it) the
//! stake-authorization rule from block 1 (every new chain):
//!
//! - the join the app made before (a record paid from wallet coins alone) is
//!   refused by the mempool and by a block (`bad-delegation-unauthorized`),
//!   which accepts Ambra's join: the wallet's payment to the staking key and
//!   the record created from that coin;
//! - the join, found again through the staking key's history alone;
//! - a move, signed for the next block; the same move signed the legacy way is
//!   refused by the mempool and a block, and so is the same move without its
//!   statement (`bad-record-auth`; a node without the rule takes it);
//! - a leave; then a join finished from a coin already at the staking key (the
//!   recovery path when a join's record never went out), the same record
//!   without its statement refused (`bad-record-auth`), and a second leave;
//! - a record spend with no readable tip is refused before anything is built.
//!
//! `records_across_the_fork_height`, on a chain switching at height 14, the way
//! the testnet switches at 163,000: the join and a move below it (the move
//! signed the legacy way; the second-generation one refused by a block), and a
//! leave in the first block at it (signed the second-generation way; the legacy
//! one refused by a block).
//!
//! `records_with_the_rule_far_off` (a node with the rule, its height at 1000):
//! the join and a move with their statements are mined, and a move without one
//! is still taken below the height.
//!
//! `a_join_finishes_after_its_statement_expired` (a node with the rule;
//! statements last two blocks here): a join's record kept out of blocks past
//! its expiry is dropped by the node and refused by the mempool and a block
//! (`bad-record-auth-expired`); its coin is back at the staking key, counted,
//! and the join finishes from it with a fresh statement.
//!
//! `records_at_the_floor_rate`: with the node holding the Sequence token at
//! the testnet's rate, a join, a move and a leave paying the relay floor are
//! relayed on the default policy and mined; the move one atom short of the
//! floor is refused (`min relay fee not met`).
//!
//! `records_at_a_low_rate`: the node holding the Sequence token at a twelfth
//! of the testnet's rate, a join makes a record that can pay for its moves;
//! every move mined leaves at least the dust floor and one move's fee; the move
//! that would leave less is refused in plain words with nothing sent; the leave
//! after it is mined.
//!
//! `join_coins_are_known_by_origin`: coins another wallet paid the staking key
//! (one of the amount the app used to pay) and the fees of blocks that key
//! produced (immature rewards) are neither counted as a join's nor used, and a
//! join still works; a web wallet's interrupted join of this phrase (its payment
//! of the web wallet's own amount, `web_wallet_join_coin`) is counted and
//! finished, wholly into the record.
//!
//! Every join pays what `pool_costs` gives at the rate in force (priced from the
//! sizes both Sequentia wallets share); unbonds and
//! claims pay their measured size at the wallet's rate.
//!
//! `waiting_coins_and_a_leave_at_the_network_minimum`: a membership lookup
//! answering 503 is an error, never "in no pool"; with the token's rate low
//! enough that a leave at the wallet's rate costs more than the membership
//! holds, the leave pays all above the dust floor, which clears the network's
//! minimum and is mined, while the same leave one atom under that minimum is
//! refused (`min relay fee not met`), and one sending back only 1,000 atoms,
//! dust at that rate, is refused (`dust`); lower still, the wallet refuses in plain
//! words and sends nothing; a coin an earlier join left that is too small to
//! make a membership is counted, left alone, and a join pays afresh; a large one
//! goes wholly into the next membership, with no change.
//!
//! `stakes_under_both_locks`: a stake under the height lock the web wallet and
//! the extension bond with and one under the time lock the app bonds with, both
//! found at the staking key through the explorer, each unbonded once its lock
//! passes and claimed once the unbonding depth passes, by `ambra_core::staking`.
//! An unbond before either lock is refused by the mempool (`non-BIP68-final`)
//! and by a block, and so is a claim before the depth (`bad-unbond-premature`);
//! the wallet refuses to build either first.
//!
//! Needs `SEQUENTIAD_EXEC` pointing at a `sequentiad`:
//!
//! ```text
//! SEQUENTIAD_EXEC=/path/to/sequentiad cargo test --test stake_records -- --nocapture
//! ```
//!
//! `TEST_RUNNER_PORT_MIN` keeps every port to the 2,000 above it, and
//! `STAKE_RECORDS_DATADIR` puts the nodes' data elsewhere (a memory disk).
//! Whether the node has the stake-authorization rule is read from its
//! `-help-debug`; the two cases that need it say SKIPPED on a node without it.
//!
//! Without it the tests fail and say what they need: a test that cannot run
//! must not pass.

use std::collections::{BTreeMap, BTreeSet};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::str::FromStr;
use std::time::{Duration, Instant};

use ambra_core::api::DelegationRecord;
use ambra_core::staking::{self, StakeChain, StakeFee, REFUSAL_MARK};
use lwk_common::{ElementsParamsBuilder, Network, Signer as _};
use lwk_signer::SwSigner;
use lwk_wollet::bitcoin::bip32::ChildNumber;
use lwk_wollet::clients::LastUnused;
use lwk_wollet::elements::confidential::{Asset, Nonce, Value};
use lwk_wollet::elements::encode::{deserialize, serialize};
use lwk_wollet::elements::hashes::{sha256, sha256d, Hash as _};
use lwk_wollet::elements::hex::{FromHex, ToHex};
use lwk_wollet::elements::secp256k1_zkp::{PublicKey, Secp256k1, SecretKey};
use lwk_wollet::elements::{
    AssetId, BlockExtData, BlockHash, BlockHeader, LockTime, OutPoint, Script, Sequence,
    Transaction, TxIn, TxInWitness, TxMerkleNode, TxOut, TxOutWitness, Txid,
};
use lwk_wollet::{
    build_delegation_create_tx, build_delegation_spend_tx, parse_delegation_script, parse_record_statement,
    record_statement_hash, sequentia_stake_script, sign_key_coin_input, sign_stake_record_input,
    Chain, DelegationCreatePlan, DelegationSpendPlan, DownloadTxResult, StakeRecordSigning, TxBuilder, Update, Wollet,
    WolletBuilder, WolletDescriptor, RECORD_STATEMENT_EXPIRY_BLOCKS,
};
use serde_json::{json, Value as Json};

const COIN: u64 = 100_000_000;
/// The PSET fee rate Ambra applies by default, atoms per 1000 vbytes.
const FEE_RATE: f32 = 2_000.0;
/// The node's rate for the Sequence token on these chains: a custom chain
/// lists it at 1:1 (`getfeeexchangerates`, checked in [`fund`]).
const SEQUENCE_RATE: u64 = 100_000_000;
/// The testnet's rate for it in its fee feed when these tests were written.
const TESTNET_SEQUENCE_RATE: u64 = 17_469_477;
/// The node's default relay floor (`DEFAULT_MIN_RELAY_TX_FEE`), reference
/// atoms per 1000 vbytes.
const RELAY_FLOOR_KVB: u64 = 100;
/// The rejection of a record without its key's statement, from the
/// stake-authorization height.
const NO_STATEMENT: &str = "bad-record-auth";
/// The rejection of a statement past its expiry.
const EXPIRED: &str = "bad-record-auth-expired";
/// The chain's unbonding period (blocks), hence the bond's relative lock.
const UNBONDING: u32 = 5;
/// Blocks an unbonding output waits before its claim (`-posunbonddepth`): on a
/// chain without Bitcoin anchors the node counts Sequentia blocks.
const UNBOND_DEPTH: u32 = 3;
/// A published test mnemonic: the wallet holds nothing outside these tests.
const MNEMONIC: &str =
    "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about";

/// The script error of a record spend signed the legacy way where the second
/// generation is in force.
const WRONG_HASH: &str = "(Signature must be zero for failed CHECK(MULTI)SIG operation)";
/// The script error of a record spend signed the second-generation way below
/// the fork height, in a block.
const FALSE_RESULT: &str =
    "(Script evaluated without error but finished with a false/empty top stack element)";

// --- the node ------------------------------------------------------------------

/// A port nothing listens on. With `TEST_RUNNER_PORT_MIN` set, taken from the
/// 2,000 ports above it, in turn, so that suites running beside each other on one
/// machine keep to their own ranges; without it, one the system assigns.
fn free_port() -> u16 {
    bind_free().local_addr().unwrap().port()
}

fn bind_free() -> TcpListener {
    use std::sync::atomic::{AtomicU16, Ordering};
    static NEXT: AtomicU16 = AtomicU16::new(0);
    let Some(min) = std::env::var("TEST_RUNNER_PORT_MIN")
        .ok()
        .and_then(|v| v.parse::<u16>().ok())
    else {
        return TcpListener::bind("127.0.0.1:0").unwrap();
    };
    for _ in 0..2_000 {
        let port = min + NEXT.fetch_add(1, Ordering::SeqCst) % 2_000;
        if let Ok(l) = TcpListener::bind(("127.0.0.1", port)) {
            return l;
        }
    }
    panic!("no free port in the 2,000 above {min}");
}

fn try_rpc(port: u16, method: &str, params: Json) -> Result<Json, String> {
    let body = json!({"jsonrpc": "1.0", "id": 1, "method": method, "params": params}).to_string();
    let mut s = TcpStream::connect(("127.0.0.1", port)).map_err(|e| e.to_string())?;
    // "u:p", the test node's own credentials.
    let req = format!(
        "POST / HTTP/1.0\r\nHost: 127.0.0.1\r\nAuthorization: Basic dTpw\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
        body.len(),
        body
    );
    s.write_all(req.as_bytes()).map_err(|e| e.to_string())?;
    let mut resp = String::new();
    s.read_to_string(&mut resp).map_err(|e| e.to_string())?;
    let body = resp.split("\r\n\r\n").nth(1).ok_or("no body")?;
    let v: Json = serde_json::from_str(body).map_err(|e| format!("{e}: {resp}"))?;
    if !v["error"].is_null() {
        return Err(v["error"].to_string());
    }
    Ok(v["result"].clone())
}

/// One `sequentiad` on a fresh proof-of-stake `elementsregtest` chain, stopped
/// and its data deleted on drop.
struct Node {
    exe: PathBuf,
    child: Child,
    port: u16,
    dir: PathBuf,
    chain_args: Vec<String>,
}

fn spawn(exe: &Path, dir: &Path, port: u16, args: &[String]) -> Child {
    Command::new(exe)
        .args([
            "-chain=elementsregtest".to_string(),
            format!("-datadir={}", dir.display()),
            format!("-rpcport={port}"),
            format!("-port={}", free_port()),
            "-listen=0".into(),
            "-connect=0".into(),
            "-server".into(),
            "-printtoconsole=0".into(),
            "-rpcuser=u".into(),
            "-rpcpassword=p".into(),
            "-disablewallet".into(),
            "-txindex=1".into(),
            // Scripts checked one by one, so a refusal names its script error.
            "-par=1".into(),
            "-persistmempool=0".into(),
        ])
        .args(args)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap()
}

/// Whether the node under test carries the stake-authorization rule (it then
/// takes `-posstakeauthheight`, which binds from block 1 on a custom chain).
fn node_has_the_rule() -> bool {
    let exe = std::env::var("SEQUENTIAD_EXEC")
        .expect("stake_records needs SEQUENTIAD_EXEC set to a sequentiad binary");
    let help = Command::new(exe)
        .arg("-help-debug")
        .output()
        .expect("sequentiad -help-debug");
    String::from_utf8_lossy(&help.stdout).contains("-posstakeauthheight=")
}

impl Node {
    fn start(name: &str, chain_args: Vec<String>) -> Node {
        let exe = std::env::var("SEQUENTIAD_EXEC")
            .expect("stake_records needs SEQUENTIAD_EXEC set to a sequentiad binary");
        let exe = PathBuf::from(exe);
        // `STAKE_RECORDS_DATADIR` puts the nodes' data elsewhere (a memory disk).
        let dir = std::env::var("STAKE_RECORDS_DATADIR")
            .map(PathBuf::from)
            .unwrap_or_else(|_| PathBuf::from(env!("CARGO_TARGET_TMPDIR")))
            .join(name);
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let port = free_port();
        let mut args = chain_args.clone();
        // Non-standard transactions accepted only until the genesis output is spent.
        args.push("-acceptnonstdtxn=1".into());
        let child = spawn(&exe, &dir, port, &args);
        let node = Node {
            exe,
            child,
            port,
            dir,
            chain_args,
        };
        node.wait_ready();
        node
    }

    fn restart_with_default_policy(&mut self) {
        self.stop();
        self.port = free_port();
        self.child = spawn(&self.exe, &self.dir, self.port, &self.chain_args);
        self.wait_ready();
    }

    fn wait_ready(&self) {
        let t0 = Instant::now();
        while try_rpc(self.port, "getblockcount", json!([])).is_err() {
            assert!(
                t0.elapsed() < Duration::from_secs(60),
                "sequentiad did not answer"
            );
            std::thread::sleep(Duration::from_millis(200));
        }
    }

    fn stop(&mut self) {
        let _ = try_rpc(self.port, "stop", json!([]));
        let t0 = Instant::now();
        while t0.elapsed() < Duration::from_secs(60) {
            if let Ok(Some(_)) = self.child.try_wait() {
                return;
            }
            std::thread::sleep(Duration::from_millis(200));
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
    }

    fn rpc(&self, method: &str, params: Json) -> Json {
        try_rpc(self.port, method, params).unwrap_or_else(|e| panic!("{method}: {e}"))
    }

    fn tip(&self) -> u32 {
        self.rpc("getblockcount", json!([])).as_u64().unwrap() as u32
    }

    /// `generateposblock` with the first of `wifs` (several joined by `|`) that
    /// leads a slot, slot after slot until one does.
    fn generate(&self, wifs: &str) -> Json {
        for _ in 0..30 {
            for w in wifs.split('|') {
                match try_rpc(self.port, "generateposblock", json!([w])) {
                    Ok(r) => return r,
                    Err(e) if e.contains("not a registered staker for the current slot") => {}
                    Err(e) => panic!("generateposblock: {e}"),
                }
            }
            std::thread::sleep(Duration::from_millis(500));
        }
        panic!("no key of {} leads a slot", wifs.split('|').count());
    }

    /// Produce one block as the chain's staker, from the mempool. Returns the
    /// ids of the transactions it carries.
    fn produce(&self, staker_wif: &str) -> Vec<Txid> {
        let r = self.generate(staker_wif);
        let hash = r["hash"].as_str().unwrap().to_string();
        self.rpc("getblock", json!([hash, 1]))["tx"]
            .as_array()
            .unwrap()
            .iter()
            .map(|t| Txid::from_str(t.as_str().unwrap()).unwrap())
            .collect()
    }

    fn send(&self, tx_hex: &str) -> Txid {
        Txid::from_str(
            self.rpc("sendrawtransaction", json!([tx_hex]))
                .as_str()
                .unwrap(),
        )
        .unwrap()
    }

    /// The reason the mempool refuses `tx_hex`; panics if it would accept it.
    fn refusal(&self, tx_hex: &str) -> String {
        let r = &self.rpc("testmempoolaccept", json!([[tx_hex]]))[0];
        assert_eq!(
            r["allowed"],
            json!(false),
            "the node accepts what it should refuse: {r}"
        );
        r["reject-reason"].as_str().unwrap().to_string()
    }

    /// The reason the mempool refuses `tx_hex`, or `None` when it accepts it.
    fn mempool_verdict(&self, tx_hex: &str) -> Option<String> {
        let r = &self.rpc("testmempoolaccept", json!([[tx_hex]]))[0];
        if r["allowed"] == json!(true) {
            None
        } else {
            Some(r["reject-reason"].as_str().unwrap_or("").to_string())
        }
    }

    /// The live delegation of `controller`, per the node.
    fn delegation_of(&self, controller: &[u8]) -> Option<String> {
        self.rpc("getdelegationinfo", json!([]))
            .get(controller.to_hex())
            .and_then(|v| v.as_str())
            .map(str::to_string)
    }

    fn vsize(&self, tx_hex: &str) -> u64 {
        self.rpc("decoderawtransaction", json!([tx_hex]))["vsize"]
            .as_u64()
            .unwrap()
    }

    /// What a block makes of each variant: the block this node produces next,
    /// taken back (`invalidateblock`), with the variant's transactions added
    /// and its merkle root and witness commitment recomputed, judged by
    /// `testproposedblock`. That runs every check a block must pass except the
    /// leader's signature over its hash, the one thing adding a transaction
    /// breaks. Every variant is judged at the same height; the node then
    /// returns to its block, so the chain advances by one.
    fn block_verdicts(
        &self,
        staker_wif: &str,
        variants: &[Vec<Transaction>],
    ) -> Vec<Result<(), String>> {
        let r = self.generate(staker_wif);
        let hash = r["hash"].as_str().unwrap().to_string();
        let block =
            Vec::<u8>::from_hex(self.rpc("getblock", json!([hash, 0])).as_str().unwrap()).unwrap();
        // The header as the node serialises it: this chain has no Bitcoin
        // anchor, so it is spliced as bytes rather than decoded.
        let header = Vec::<u8>::from_hex(
            self.rpc("getblockheader", json!([hash, false]))
                .as_str()
                .unwrap(),
        )
        .unwrap();
        assert_eq!(&block[..header.len()], header.as_slice());
        let txs: Vec<Transaction> = deserialize(&block[header.len()..]).unwrap();
        assert_eq!(txs.len(), 1, "the block carries only its coinbase");
        assert_eq!(
            &header[36..68],
            merkle_root(&txs).to_byte_array().as_slice()
        );
        self.rpc("invalidateblock", json!([hash]));
        let verdicts = variants
            .iter()
            .map(|extra| {
                let mut all = txs.clone();
                all.extend(extra.iter().cloned());
                commit_witnesses(&mut all);
                let mut proposal = header.clone();
                proposal[36..68].copy_from_slice(&merkle_root(&all).to_byte_array());
                proposal.extend(serialize(&all));
                try_rpc(self.port, "testproposedblock", json!([proposal.to_hex()])).map(|_| ())
            })
            .collect();
        self.rpc("reconsiderblock", json!([hash]));
        assert_eq!(self.rpc("getbestblockhash", json!([])), json!(hash));
        verdicts
    }
}

impl Drop for Node {
    fn drop(&mut self) {
        self.stop();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

/// `bad` is refused by the node's relay policy and by a block, for the reasons
/// given, and `good` (when given) is valid in that same block.
fn refused_everywhere(
    node: &Node,
    producer: &str,
    bad: &Transaction,
    good: &[Transaction],
    what: &str,
    policy: &str,
    block: &str,
) {
    let by_policy = node.refusal(&hex_of(bad));
    // With nothing to set beside it, the block that carries it is judged alone:
    // the same block without it is the one the node produces.
    let variants = if good.is_empty() {
        vec![vec![bad.clone()]]
    } else {
        vec![vec![bad.clone()], good.to_vec()]
    };
    let verdicts = node.block_verdicts(producer, &variants);
    let by_block = verdicts[0]
        .clone()
        .expect_err("a block carrying it must be invalid");
    println!("NEGATIVE {what}: mempool \"{by_policy}\"; block {by_block}");
    assert!(
        by_policy.contains(policy),
        "{what}: mempool said {by_policy}"
    );
    assert!(by_block.contains(block), "{what}: block said {by_block}");
    if good.is_empty() {
        return;
    }
    verdicts[1]
        .clone()
        .unwrap_or_else(|e| panic!("{what}: the same block carrying the right transaction: {e}"));
}

/// Rewrite the coinbase's witness commitment for the block's transactions, as
/// the node computes it in Elements mode.
fn commit_witnesses(txs: &mut [Transaction]) {
    fn hash<T: lwk_wollet::elements::encode::Encodable>(v: &T) -> [u8; 32] {
        sha256d::Hash::hash(&serialize(v)).to_byte_array()
    }
    fn root(leaves: &[[u8; 32]]) -> [u8; 32] {
        if leaves.is_empty() {
            return [0; 32];
        }
        lwk_wollet::elements::fast_merkle_root(leaves).to_byte_array()
    }
    let witness_only = |tx: &Transaction| {
        let ins: Vec<[u8; 32]> = tx
            .input
            .iter()
            .map(|i| {
                let w = if i.is_coinbase() {
                    TxInWitness::default()
                } else {
                    i.witness.clone()
                };
                root(&[
                    hash(&w.amount_rangeproof),
                    hash(&w.inflation_keys_rangeproof),
                    hash(&w.script_witness),
                    hash(&w.pegin_witness),
                ])
            })
            .collect();
        let outs: Vec<[u8; 32]> = tx
            .output
            .iter()
            .map(|o| {
                root(&[
                    hash(&o.witness.surjection_proof),
                    hash(&o.witness.rangeproof),
                ])
            })
            .collect();
        root(&[root(&ins), root(&outs)])
    };
    let leaves: Vec<[u8; 32]> = txs.iter().map(witness_only).collect();
    let mut committed = root(&leaves).to_vec();
    committed.extend_from_slice(&txs[0].input[0].witness.script_witness[0]);
    let commitment = sha256d::Hash::hash(&committed).to_byte_array();
    let index = txs[0]
        .output
        .iter()
        .rposition(|o| {
            let b = o.script_pubkey.as_bytes();
            b.len() >= 38 && b[..6] == [0x6a, 0x24, 0xaa, 0x21, 0xa9, 0xed]
        })
        .expect("the coinbase commits to the witnesses");
    let mut script = txs[0].output[index].script_pubkey.to_bytes();
    script[6..38].copy_from_slice(&commitment);
    txs[0].output[index].script_pubkey = Script::from(script);
}

fn merkle_root(txs: &[Transaction]) -> TxMerkleNode {
    let mut level: Vec<[u8; 32]> = txs.iter().map(|t| t.txid().to_byte_array()).collect();
    while level.len() > 1 {
        if level.len() % 2 == 1 {
            level.push(*level.last().unwrap());
        }
        level = level
            .chunks(2)
            .map(|pair| {
                let mut both = pair[0].to_vec();
                both.extend_from_slice(&pair[1]);
                sha256d::Hash::hash(&both).to_byte_array()
            })
            .collect();
    }
    TxMerkleNode::from_byte_array(level[0])
}

// --- the explorer ---------------------------------------------------------------

/// The Esplora endpoints Ambra's staking code reads, answered from the node.
/// Returns the base URL.
fn serve_explorer(rpc_port: u16) -> String {
    let listener = bind_free();
    let url = format!("http://{}", listener.local_addr().unwrap());
    std::thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            let _ = answer(rpc_port, stream);
        }
    });
    url
}

fn answer(rpc_port: u16, mut stream: TcpStream) -> std::io::Result<()> {
    let mut reader = BufReader::new(stream.try_clone()?);
    let mut line = String::new();
    reader.read_line(&mut line)?;
    let mut parts = line.split_whitespace();
    let method = parts.next().unwrap_or("").to_string();
    let path = parts.next().unwrap_or("").to_string();
    let mut length = 0usize;
    loop {
        let mut h = String::new();
        reader.read_line(&mut h)?;
        if h == "\r\n" || h.is_empty() {
            break;
        }
        if let Some((k, v)) = h.split_once(':') {
            if k.eq_ignore_ascii_case("content-length") {
                length = v.trim().parse().unwrap_or(0);
            }
        }
    }
    let mut body = vec![0u8; length];
    reader.read_exact(&mut body)?;
    let (status, text) = route(rpc_port, &method, &path, &String::from_utf8_lossy(&body));
    let reply = format!(
        "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{text}",
        text.len()
    );
    stream.write_all(reply.as_bytes())
}

/// Every transaction the node knows, confirmed (with its height) or in the
/// mempool, oldest first.
fn chain_txs(port: u16) -> Vec<(Json, Option<u32>)> {
    let tip = try_rpc(port, "getblockcount", json!([]))
        .unwrap()
        .as_u64()
        .unwrap();
    let mut out = vec![];
    for h in 0..=tip {
        let hash = try_rpc(port, "getblockhash", json!([h])).unwrap();
        let block = try_rpc(port, "getblock", json!([hash, 2])).unwrap();
        for tx in block["tx"].as_array().unwrap() {
            out.push((tx.clone(), Some(h as u32)));
        }
    }
    for txid in try_rpc(port, "getrawmempool", json!([]))
        .unwrap()
        .as_array()
        .unwrap()
    {
        if let Ok(tx) = try_rpc(port, "getrawtransaction", json!([txid, true])) {
            out.push((tx, None));
        }
    }
    out
}

fn atoms(v: &Json) -> Option<u64> {
    v.as_f64().map(|f| (f * COIN as f64).round() as u64)
}

fn script_hash_of(spk_hex: &str) -> String {
    sha256::Hash::hash(&Vec::<u8>::from_hex(spk_hex).unwrap())
        .to_byte_array()
        .to_hex()
}

fn status(height: Option<u32>) -> Json {
    match height {
        Some(h) => json!({"confirmed": true, "block_height": h}),
        None => json!({"confirmed": false}),
    }
}

/// A node transaction in Esplora's shape: the fields Ambra reads.
fn esplora_tx(tx: &Json, height: Option<u32>) -> Json {
    let vout: Vec<Json> = tx["vout"]
        .as_array()
        .unwrap()
        .iter()
        .map(|o| {
            let mut e = json!({"scriptpubkey": o["scriptPubKey"]["hex"]});
            if let Some(v) = atoms(&o["value"]) {
                e["value"] = json!(v);
            }
            if o["asset"].is_string() {
                e["asset"] = o["asset"].clone();
            }
            e
        })
        .collect();
    json!({"txid": tx["txid"], "vout": vout, "status": status(height)})
}

/// Script hashes whose `/utxo` lookup answers 503 on the explorer of the node at
/// a port: a lookup that fails, as an explorer briefly away answers.
fn failing_lookups() -> &'static std::sync::Mutex<BTreeMap<u16, BTreeSet<String>>> {
    static F: std::sync::OnceLock<std::sync::Mutex<BTreeMap<u16, BTreeSet<String>>>> =
        std::sync::OnceLock::new();
    F.get_or_init(Default::default)
}

fn route(port: u16, method: &str, path: &str, body: &str) -> (&'static str, String) {
    let parts: Vec<&str> = path.trim_start_matches('/').split('/').collect();
    if let ("GET", ["scripthash", hash, "utxo"]) = (method, parts.as_slice()) {
        let failing = failing_lookups().lock().unwrap();
        if failing.get(&port).is_some_and(|f| f.contains(*hash)) {
            return ("503 Service Unavailable", String::new());
        }
    }
    match (method, parts.as_slice()) {
        ("GET", ["blocks", "tip", "hash"]) => match try_rpc(port, "getbestblockhash", json!([])) {
            Ok(h) => ("200 OK", h.as_str().unwrap().to_string()),
            Err(e) => ("500 Internal Server Error", e),
        },
        ("GET", ["block-height", h]) => {
            match try_rpc(port, "getblockhash", json!([h.parse::<u64>().unwrap_or(u64::MAX)])) {
                Ok(h) => ("200 OK", h.as_str().unwrap().to_string()),
                Err(_) => ("404 Not Found", String::new()),
            }
        }
        ("GET", ["block", hash]) => match try_rpc(port, "getblockheader", json!([hash])) {
            Ok(h) => (
                "200 OK",
                json!({
                    "id": h["hash"],
                    "height": h["height"],
                    "mediantime": h["mediantime"],
                    "previousblockhash": h["previousblockhash"],
                })
                .to_string(),
            ),
            Err(_) => ("404 Not Found", String::new()),
        },
        // The node's anchor service. This chain has no Bitcoin anchor, and the
        // node then counts the unbonding depth in Sequentia blocks: a block's
        // "anchor" is its height.
        ("GET", ["anchor", hash]) => match try_rpc(port, "getblockheader", json!([hash])) {
            Ok(h) => ("200 OK", json!({"anchorheight": h["height"]}).to_string()),
            Err(_) => ("404 Not Found", String::new()),
        },
        ("GET", ["blocks", "tip", "height"]) => (
            "200 OK",
            try_rpc(port, "getblockcount", json!([]))
                .unwrap()
                .to_string(),
        ),
        ("POST", ["tx"]) => match try_rpc(port, "sendrawtransaction", json!([body.trim()])) {
            Ok(id) => ("200 OK", id.as_str().unwrap().to_string()),
            Err(e) => ("400 Bad Request", e),
        },
        ("GET", ["tx", txid, "outspend", vout]) => {
            let vout: u32 = vout.parse().unwrap();
            let spent = chain_txs(port).iter().any(|(tx, _)| {
                tx["vin"].as_array().unwrap().iter().any(|i| {
                    i["txid"].as_str() == Some(txid) && i["vout"].as_u64() == Some(vout as u64)
                })
            });
            ("200 OK", json!({"spent": spent}).to_string())
        }
        ("GET", ["scripthash", hash, rest @ ..]) => {
            let txs = chain_txs(port);
            // (txid, vout) -> (script hash, value, asset, height)
            type Output = (String, Json, Json, Option<u32>);
            let mut outputs: BTreeMap<(String, u64), Output> = BTreeMap::new();
            let mut spent: BTreeSet<(String, u64)> = BTreeSet::new();
            for (tx, h) in &txs {
                let txid = tx["txid"].as_str().unwrap().to_string();
                for o in tx["vout"].as_array().unwrap() {
                    let spk = o["scriptPubKey"]["hex"].as_str().unwrap_or("");
                    outputs.insert(
                        (txid.clone(), o["n"].as_u64().unwrap()),
                        (
                            script_hash_of(spk),
                            json!(atoms(&o["value"])),
                            o["asset"].clone(),
                            *h,
                        ),
                    );
                }
                for i in tx["vin"].as_array().unwrap() {
                    if let (Some(t), Some(n)) = (i["txid"].as_str(), i["vout"].as_u64()) {
                        spent.insert((t.to_string(), n));
                    }
                }
            }
            match rest {
                ["utxo"] => {
                    let list: Vec<Json> = outputs
                        .iter()
                        .filter(|(k, (sh, ..))| sh == hash && !spent.contains(*k))
                        .map(|((t, n), (_, v, a, h))| {
                            json!({"txid": t, "vout": n, "value": v, "asset": a, "status": status(*h)})
                        })
                        .collect();
                    ("200 OK", Json::Array(list).to_string())
                }
                ["txs"] | ["txs", "chain", _] => {
                    let touches = |tx: &Json| {
                        let txid = tx["txid"].as_str().unwrap();
                        tx["vout"].as_array().unwrap().iter().any(|o| {
                            outputs
                                .get(&(txid.to_string(), o["n"].as_u64().unwrap()))
                                .map(|x| &x.0)
                                == Some(&hash.to_string())
                        }) || tx["vin"].as_array().unwrap().iter().any(|i| {
                            match (i["txid"].as_str(), i["vout"].as_u64()) {
                                (Some(t), Some(n)) => {
                                    outputs.get(&(t.to_string(), n)).map(|x| &x.0)
                                        == Some(&hash.to_string())
                                }
                                _ => false,
                            }
                        })
                    };
                    let mut mempool: Vec<Json> = vec![];
                    let mut confirmed: Vec<Json> = vec![];
                    for (tx, h) in txs.iter().rev() {
                        if touches(tx) {
                            match h {
                                None => mempool.push(esplora_tx(tx, None)),
                                Some(_) => confirmed.push(esplora_tx(tx, *h)),
                            }
                        }
                    }
                    let page: Vec<Json> = match rest {
                        ["txs", "chain", last] => confirmed
                            .iter()
                            .skip_while(|t| t["txid"].as_str() != Some(last))
                            .skip(1)
                            .take(25)
                            .cloned()
                            .collect(),
                        _ => mempool
                            .into_iter()
                            .chain(confirmed.into_iter().take(25))
                            .collect(),
                    };
                    ("200 OK", Json::Array(page).to_string())
                }
                _ => ("404 Not Found", String::new()),
            }
        }
        _ => ("404 Not Found", String::new()),
    }
}

// --- the wallet -----------------------------------------------------------------

fn random_key() -> (SecretKey, Vec<u8>) {
    let mut bytes = [0u8; 32];
    getrandom::getrandom(&mut bytes).unwrap();
    let sk = SecretKey::from_slice(&bytes).unwrap();
    let pk = PublicKey::from_secret_key(&Secp256k1::new(), &sk);
    (sk, pk.serialize().to_vec())
}

fn wif(sk: &SecretKey) -> String {
    let inner = lwk_wollet::bitcoin::secp256k1::SecretKey::from_slice(&sk.secret_bytes()).unwrap();
    lwk_wollet::bitcoin::PrivateKey::new(inner, lwk_wollet::bitcoin::NetworkKind::Test).to_wif()
}

fn hex_of(tx: &Transaction) -> String {
    serialize(tx).to_hex()
}

fn decode(raw: &str) -> Transaction {
    deserialize(&Vec::<u8>::from_hex(raw).unwrap()).unwrap()
}

fn explicit(asset: AssetId, value: u64, spk: Script) -> TxOut {
    TxOut {
        asset: Asset::Explicit(asset),
        value: Value::Explicit(value),
        nonce: Nonce::Null,
        script_pubkey: spk,
        witness: TxOutWitness::default(),
    }
}

fn chain_args(producer_pub: &[u8], extra: &[String]) -> Vec<String> {
    let mut args: Vec<String> = [
        "-con_pos=1",
        "-posvrf=1",
        "-posslotinterval=1",
        "-signblockscript=51",
        "-initialfreecoins=2100000000000000",
        "-anyonecanspendaremine=0",
        "-con_blocksubsidy=0",
        "-con_connect_genesis_outputs=1",
        "-validatepegin=0",
        "-con_default_blinded_addresses=0",
    ]
    .iter()
    .map(|s| s.to_string())
    .collect();
    args.push(format!("-posunbonding={UNBONDING}"));
    args.push(format!("-posunbonddepth={UNBOND_DEPTH}"));
    args.push(format!("-staker={}:{}", producer_pub.to_hex(), COIN));
    args.extend(extra.iter().cloned());
    args
}

/// Ambra's wallet on the node's chain: its descriptor, its signer, its staking
/// key, and the explorer it talks to.
struct Ambra {
    chain: StakeChain,
    signer: SwSigner,
    wollet: Wollet,
    staker_secret: SecretKey,
    staker: Vec<u8>,
    esplora: String,
    /// What its staking transactions pay: the wallet's rate at the node's rate
    /// for the Sequence token.
    fee: StakeFee,
    /// The rate its payments pay, in the Sequence token's own atoms per 1000
    /// vbytes: the wallet's rate converted at the node's rate for the token.
    pset_rate: f32,
}

impl Ambra {
    fn new(node: &Node, records_v2_height: u32, esplora: String) -> Ambra {
        let asset = AssetId::from_str(
            node.rpc("getsidechaininfo", json!([]))["pegged_asset"]
                .as_str()
                .unwrap(),
        )
        .unwrap();
        let genesis =
            BlockHash::from_str(node.rpc("getblockhash", json!([0])).as_str().unwrap()).unwrap();
        let network = Network::CustomElements(
            ElementsParamsBuilder::new()
                .with_policy_asset(asset)
                .with_genesis_hash(genesis)
                .build()
                .unwrap(),
        );
        let desc = ambra_core::descriptor_from_mnemonic(MNEMONIC).unwrap();
        let mut wollet = WolletBuilder::new(network, WolletDescriptor::from_str(&desc).unwrap())
            .build()
            .unwrap();
        register_scripts(&mut wollet);
        let staker_secret = staking::staker_secret(MNEMONIC).unwrap();
        let staker = staking::public_bytes(&staker_secret);
        assert_eq!(
            staker.to_hex(),
            ambra_core::api::staker_public_key(MNEMONIC.to_string()).unwrap(),
            "the key the app shows is the key it signs with"
        );
        Ambra {
            chain: StakeChain {
                network,
                records_v2_height,
                // The height lock here is the chain's minimum, as 43,200 is
                // the testnet's; the time lock is the one the app bonds with.
                stake_csvs: vec![UNBONDING, staking::TIME_CSV],
                unbond_depth: UNBOND_DEPTH,
                statement_blocks: RECORD_STATEMENT_EXPIRY_BLOCKS,
            },
            signer: SwSigner::new(MNEMONIC, false).unwrap(),
            wollet,
            staker_secret,
            staker,
            esplora,
            fee: StakeFee::at_node_rate(SEQUENCE_RATE).unwrap(),
            pset_rate: FEE_RATE,
        }
    }

    /// The node's rate for the Sequence token becomes `rate`: the staking fee
    /// and the payments' rate follow it, as the app's do.
    fn set_sequence_rate(&mut self, node: &Node, rate: u64) {
        node.rpc("setfeeexchangerates", json!([{ self.asset().to_string(): rate }]));
        assert_eq!(sequence_rate(node, self.asset()), Some(rate));
        self.fee = StakeFee::at_node_rate(rate).unwrap();
        self.pset_rate = (FEE_RATE as f64 * 100_000_000f64 / rate as f64) as f32;
    }

    /// The transactions this wallet sent, by which a join's coin is known.
    fn sent(&self) -> std::collections::HashSet<Txid> {
        staking::sent_by_wallet(&self.wollet).unwrap()
    }

    /// What a join pays the staking key now, at the rate in force.
    fn join_payment(&self, _node: &Node) -> u64 {
        staking::pool_costs(&self.fee).join_payment(&self.fee)
    }

    /// The join's payment to the staking key, built and signed by the wallet.
    fn pay_for_join(&mut self, node: &Node) -> Transaction {
        let atoms = self.join_payment(node);
        let staker = self.staker.clone();
        self.pset_tx(staking::add_delegation_authorization(
            TxBuilder::new(self.chain.network),
            &staker,
            atoms,
        ))
    }

    fn asset(&self) -> AssetId {
        self.chain.asset()
    }

    fn address_spk(&self, index: u32) -> Script {
        self.wollet
            .address(Some(index))
            .unwrap()
            .address()
            .to_unconfidential()
            .script_pubkey()
    }

    /// Build, sign and finalize a wallet transaction on the PSET path, as the
    /// app's review-and-sign flow does.
    fn pset_tx(&mut self, builder: TxBuilder) -> Transaction {
        let mut pset = builder
            .fee_rate(Some(self.pset_rate))
            .finish(&self.wollet)
            .unwrap();
        self.signer.sign(&mut pset).unwrap();
        self.wollet.finalize(&mut pset).unwrap()
    }

    fn applied(&mut self, tx: &Transaction) {
        self.wollet.apply_transaction(tx.clone()).unwrap();
    }

    fn find(&self, probes: &[&[u8]]) -> Option<DelegationRecord> {
        let history = staking::records_in_wallet_history(&self.wollet, &self.staker).unwrap();
        staking::find_delegation_from(
            &self.esplora,
            &self.staker,
            history,
            probes.iter().map(|p| p.to_hex()).collect(),
        )
        .unwrap()
    }

    /// The same record spend Ambra builds (its statement included), signed with
    /// `signing` regardless of the height: the wrong-generation twin a negative
    /// case needs.
    fn spend_signed(
        &self,
        rec: &DelegationRecord,
        rotate_to: Option<Vec<u8>>,
        reclaim_spk: Script,
        signing: StakeRecordSigning,
        locktime: u32,
    ) -> Transaction {
        let (raw, _) = build_delegation_spend_tx(&DelegationSpendPlan {
            record_txid: Txid::from_str(&rec.txid).unwrap(),
            record_vout: rec.vout,
            record_value: rec.value,
            asset: self.asset(),
            current_signer: Vec::<u8>::from_hex(&rec.signer).unwrap(),
            controller_secret: self.staker_secret,
            rotate_to,
            reclaim_spk,
            fee_atoms: 1_000,
            dust_floor: staking::DUST_FLOOR,
            locktime,
            signing,
            genesis_hash: self.chain.genesis(),
            expiry_height: self.chain.statement_expiry(locktime).unwrap(),
        })
        .unwrap();
        decode(&raw)
    }

    /// `raw`, a record transaction Ambra built, with its statement taken out
    /// and its one input signed again: what the app built before the rule.
    fn without_statement(&self, raw: &str, spent: &SpentCoin) -> Transaction {
        let mut tx = decode(raw);
        assert!(
            parse_record_statement(&tx.output[1].script_pubkey).is_some(),
            "output 1 is the statement"
        );
        tx.output.remove(1);
        match spent {
            SpentCoin::KeyCoin(value) => {
                sign_key_coin_input(&mut tx, 0, *value, &self.staker_secret).unwrap()
            }
            SpentCoin::Record(script, value, signing) => sign_stake_record_input(
                &mut tx,
                0,
                script,
                Value::Explicit(*value),
                &self.staker_secret,
                *signing,
            )
            .unwrap(),
        }
        tx
    }
}

/// What a record transaction's one input spends, to sign it again.
enum SpentCoin {
    /// A coin of the staking key at its `P2WPKH`, of this value.
    KeyCoin(u64),
    /// A record, its script and value, signed this way.
    Record(Script, u64, StakeRecordSigning),
}

/// The fee a transaction pays, in atoms.
fn fee_paid(tx: &Transaction) -> u64 {
    tx.output
        .iter()
        .find(|o| o.is_fee())
        .and_then(|o| o.value.explicit())
        .unwrap()
}

/// `tx` creates a record at output 0 and carries, at output 1, its
/// controller's statement over it, for its first input, this chain, and
/// `expiry`. Returns the record's value.
fn assert_signed_record(tx: &Transaction, ambra: &Ambra, expiry: u32) -> u64 {
    use lwk_wollet::elements::secp256k1_zkp::{schnorr, Message, XOnlyPublicKey};
    let (controller, _) =
        parse_delegation_script(&tx.output[0].script_pubkey).expect("output 0 is a record");
    assert_eq!(controller, ambra.staker);
    let (vout, exp, sig) = parse_record_statement(&tx.output[1].script_pubkey)
        .expect("output 1 is the record's statement");
    assert_eq!((vout, exp), (0, expiry), "names the record and the expiry");
    let hash = record_statement_hash(
        ambra.chain.genesis(),
        &tx.output[0].script_pubkey,
        tx.input[0].previous_output,
        exp,
    );
    Secp256k1::verification_only()
        .verify_schnorr(
            &schnorr::Signature::from_slice(&sig).unwrap(),
            &Message::from_digest(hash),
            &XOnlyPublicKey::from_slice(&ambra.staker[1..]).unwrap(),
        )
        .expect("signed by the staking key");
    tx.output[0].value.explicit().unwrap()
}

/// Teach the wallet its first scripts, which a scan of a blockchain backend
/// would; the test then hands it each transaction it makes or receives.
fn register_scripts(wollet: &mut Wollet) {
    let mut scripts = vec![];
    for i in 0..20u32 {
        let n = ChildNumber::from_normal_idx(i).unwrap();
        let external = wollet.address(Some(i)).unwrap().address().script_pubkey();
        let internal = wollet.change(Some(i)).unwrap().address().script_pubkey();
        scripts.push((Chain::External, n, external, None));
        scripts.push((Chain::Internal, n, internal, None));
    }
    let update = Update {
        version: 4,
        wollet_status: wollet.status(),
        new_txs: DownloadTxResult::default(),
        txid_height_new: vec![],
        txid_height_delete: vec![],
        timestamps: vec![],
        scripts_with_blinding_pubkey: scripts,
        tip: BlockHeader {
            version: 0,
            prev_blockhash: BlockHash::all_zeros(),
            merkle_root: TxMerkleNode::all_zeros(),
            time: 0,
            height: 0,
            ext: BlockExtData::default(),
            bitcoin_anchor: Some((0, BlockHash::all_zeros())),
        },
        unspent: vec![],
        last_unused: LastUnused::default(),
    };
    wollet.apply_update(update).unwrap();
}

/// Fund the wallet from the genesis output, then put the node on its default
/// relay policy and point the explorer at it.
fn fund(node: &mut Node, ambra: &mut Ambra, producer_wif: &str) {
    fund_with(node, ambra, producer_wif, vec![]);
}

/// [`fund`], the same transaction also paying `others`: coins from a wallet that
/// is not Ambra's (the genesis output's).
fn fund_with(node: &mut Node, ambra: &mut Ambra, producer_wif: &str, others: Vec<TxOut>) {
    node.produce(producer_wif);
    let genesis = node.rpc("getblock", json!([node.rpc("getblockhash", json!([0])), 2]));
    let (txid, vout, value) = genesis["tx"]
        .as_array()
        .unwrap()
        .iter()
        .flat_map(|tx| {
            tx["vout"].as_array().unwrap().iter().map(move |o| {
                (
                    tx["txid"].as_str().unwrap().to_string(),
                    o["n"].as_u64().unwrap() as u32,
                    o["scriptPubKey"]["hex"].as_str().unwrap().to_string(),
                    atoms(&o["value"]).unwrap_or(0),
                )
            })
        })
        .find(|(_, _, spk, v)| spk == "51" && *v > 0)
        .map(|(t, n, _, v)| (Txid::from_str(&t).unwrap(), n, v))
        .expect("an OP_TRUE genesis output");
    let asset = ambra.asset();
    let fee = 100_000;
    let tx = Transaction {
        version: 2,
        lock_time: LockTime::ZERO,
        input: vec![TxIn {
            previous_output: OutPoint::new(txid, vout),
            is_pegin: false,
            script_sig: Script::new(),
            sequence: Sequence::from_consensus(0xffff_fffe),
            asset_issuance: Default::default(),
            witness: TxInWitness::default(),
        }],
        output: vec![
            explicit(asset, 200 * COIN, ambra.address_spk(0)),
            explicit(asset, 200 * COIN, ambra.address_spk(1)),
            explicit(
                asset,
                value - 400 * COIN - fee - others.iter().map(|o| o.value.explicit().unwrap()).sum::<u64>(),
                Script::from(vec![0x51]),
            ),
            TxOut::new_fee(fee, asset),
        ],
    };
    let mut tx = tx;
    let at = tx.output.len() - 1;
    for (i, o) in others.into_iter().enumerate() {
        tx.output.insert(at + i, o);
    }
    let id = node.send(&hex_of(&tx));
    assert!(node.produce(producer_wif).contains(&id));
    ambra.applied(&tx);
    node.restart_with_default_policy();
    ambra.esplora = serve_explorer(node.port);
    assert_eq!(
        sequence_rate(node, asset),
        Some(SEQUENCE_RATE),
        "the chain lists the Sequence token at 1:1"
    );
}

/// The node's rate for the Sequence token: `getfeeexchangerates` names an asset
/// by its label where it has one (`bitcoin` for the pegged asset).
fn sequence_rate(node: &Node, asset: AssetId) -> Option<u64> {
    let rates = node.rpc("getfeeexchangerates", json!([]));
    rates
        .get("bitcoin")
        .or_else(|| rates.get(asset.to_string()))
        .and_then(|r| r.as_u64())
}

/// Bond 50 coins to Ambra's staking key, through the wallet's PSET path.
fn bond(node: &Node, ambra: &mut Ambra, producer: &str) {
    let staker = ambra.staker.clone();
    let tx = ambra.pset_tx(TxBuilder::new(ambra.chain.network).add_stake_output(
        &staker,
        UNBONDING,
        50 * COIN,
    ));
    let id = node.send(&hex_of(&tx));
    assert!(node.produce(producer).contains(&id));
    ambra.applied(&tx);
    assert!(tx
        .output
        .iter()
        .any(|o| o.script_pubkey == sequentia_stake_script(&staker, UNBONDING)));
    println!("bond {id} in block {}", node.tip());
}

/// Ambra's join: the wallet pays the staking key, and the record is created
/// from that coin, both through the explorer. Returns (payment, record txid).
fn join(node: &Node, ambra: &mut Ambra, producer: &str, pool: &[u8]) -> (Transaction, Txid) {
    let staker = ambra.staker.clone();
    let costs = staking::pool_costs(&ambra.fee);
    let pay = ambra.pay_for_join(node);
    let paid = costs.join_payment(&ambra.fee);
    let tip = node.tip();
    let record = staking::join_with_signed(
        &ambra.chain,
        &ambra.esplora,
        &pay,
        &ambra.staker_secret,
        pool,
        &ambra.fee,
    )
    .unwrap();
    let record = Txid::from_str(&record).unwrap();
    let block = node.produce(producer);
    assert!(
        block.contains(&pay.txid()) && block.contains(&record),
        "mined together"
    );
    ambra.applied(&pay);
    assert_eq!(node.delegation_of(&staker), Some(pool.to_hex()));
    let raw = node
        .rpc("getrawtransaction", json!([record.to_string()]))
        .as_str()
        .unwrap()
        .to_string();
    let tx = decode(&raw);
    let value = assert_signed_record(&tx, ambra, tip + RECORD_STATEMENT_EXPIRY_BLOCKS);
    assert_eq!(node.vsize(&raw), staking::vsize_of(&raw).unwrap());
    assert!(fee_paid(&tx) >= ambra.fee.atoms(node.vsize(&raw)));
    assert_eq!(value + fee_paid(&tx), paid, "the record keeps the payment less its fee");
    assert_eq!(value, costs.join_record(), "the record holds what the join's confirmation says");
    assert!(value >= costs.least_record(), "a record that can pay for a move and stay relayable");
    println!(
        "join: payment {} and record {record} in block {} (record tx {} vB, fee {} atoms, record {value}, statement to {})",
        pay.txid(),
        node.tip(),
        node.vsize(&raw),
        fee_paid(&tx),
        tip + RECORD_STATEMENT_EXPIRY_BLOCKS
    );
    (pay, record)
}

/// Ambra's move or leave, built for the explorer's tip and broadcast through
/// it. Returns the txid and the signing it chose.
fn spend(
    node: &Node,
    ambra: &Ambra,
    producer: &str,
    rotate_to: Option<Vec<u8>>,
    what: &str,
) -> (Txid, StakeRecordSigning) {
    let rec = ambra
        .find(&[&current_signer(node, ambra)])
        .expect("delegating");
    let tip = node.tip();
    let signing = ambra.chain.signing_after(tip).unwrap();
    let moving = rotate_to.is_some();
    let (raw, id) = staking::spend_delegation(
        &ambra.chain,
        &ambra.esplora,
        &rec,
        &ambra.staker_secret,
        rotate_to,
        ambra.address_spk(7),
        &ambra.fee,
    )
    .unwrap();
    let tx = decode(&raw);
    if moving {
        assert_signed_record(&tx, ambra, tip + RECORD_STATEMENT_EXPIRY_BLOCKS);
    } else {
        assert_eq!(tx.output.len(), 2, "a leave creates no record: the coins and the fee");
    }
    assert_eq!(node.vsize(&raw), staking::vsize_of(&raw).unwrap());
    assert!(fee_paid(&tx) >= ambra.fee.atoms(node.vsize(&raw)));
    assert_eq!(
        staking::broadcast(&ambra.esplora, &raw).unwrap(),
        id.to_string()
    );
    assert!(node.produce(producer).contains(&id));
    println!(
        "{what} {id} in block {} signed {signing:?} ({} vB, fee {} atoms)",
        node.tip(),
        node.vsize(&raw),
        fee_paid(&tx)
    );
    (id, signing)
}

fn current_signer(node: &Node, ambra: &Ambra) -> Vec<u8> {
    node.delegation_of(&ambra.staker)
        .map(|s| Vec::<u8>::from_hex(&s).unwrap())
        .unwrap_or_default()
}

#[test]
fn records_from_block_one() {
    let (producer_sk, producer_pub) = random_key();
    let producer = wif(&producer_sk);
    let mut node = Node::start(
        "ambra_stake_records_block_one",
        chain_args(&producer_pub, &[]),
    );
    let mut ambra = Ambra::new(&node, 1, String::new());
    fund(&mut node, &mut ambra, &producer);
    bond(&node, &mut ambra, &producer);
    let staker = ambra.staker.clone();
    let (_, pool_p) = random_key();
    let (_, pool_q) = random_key();

    // The join the app built before: a record paid from wallet coins alone.
    let old_join = ambra.pset_tx(TxBuilder::new(ambra.chain.network).add_delegation_output(
        &staker,
        &pool_p,
        staking::DELEGATION_RECORD_ATOMS,
    ));
    let pay = ambra.pay_for_join(&node);
    let coin = staking::authorization_coin(&ambra.chain, &pay, &staker).unwrap();
    let (create_raw, _) = staking::build_delegation_create(
        &ambra.chain,
        &coin,
        &ambra.staker_secret,
        &pool_p,
        node.tip(),
        &ambra.fee,
        staking::pool_costs(&ambra.fee).join_create_fee(&ambra.fee),
    )
    .unwrap();
    refused_everywhere(
        &node,
        &producer,
        &old_join,
        &[pay.clone(), decode(&create_raw)],
        "record paid from wallet coins alone (the app's old join)",
        "bad-delegation-unauthorized",
        "bad-delegation-unauthorized",
    );
    // Neither was broadcast, and the wallet never applied them.

    // --- Join ----------------------------------------------------------------
    let (pay, record) = join(&node, &mut ambra, &producer, &pool_p);
    // Found with no hint at all: the record spends the coin at the staking
    // key, so its history holds it; the wallet's own history does not.
    assert!(staking::records_in_wallet_history(&ambra.wollet, &staker)
        .unwrap()
        .is_empty());
    let found = ambra
        .find(&[])
        .expect("the join is found through the staking key's history");
    assert_eq!(
        (found.txid.as_str(), found.signer.as_str(), found.confirmed),
        (record.to_string().as_str(), pool_p.to_hex().as_str(), true)
    );
    let record_tx = decode(
        node.rpc("getrawtransaction", json!([record.to_string()]))
            .as_str()
            .unwrap(),
    );
    assert_eq!(
        found.value + fee_paid(&record_tx),
        pay.output.iter().find(|o| o.script_pubkey == lwk_wollet::sequentia_delegation::p2wpkh_script_pubkey(&staker)).unwrap().value.explicit().unwrap(),
        "the record holds the join's coin less its fee"
    );
    println!(
        "found the join with no probe: {}:{} for {}",
        found.txid, found.vout, found.signer
    );
    let _ = pay;

    // --- Move ----------------------------------------------------------------
    let rec = ambra.find(&[]).unwrap();
    let tip = node.tip();
    let signing = ambra.chain.signing_after(tip).unwrap();
    assert_eq!(signing, StakeRecordSigning::SegwitV0);
    let legacy = ambra.spend_signed(
        &rec,
        Some(pool_q.clone()),
        Script::new(),
        StakeRecordSigning::Legacy,
        tip,
    );
    let (good_raw, _) = staking::spend_delegation(
        &ambra.chain,
        &ambra.esplora,
        &rec,
        &ambra.staker_secret,
        Some(pool_q.clone()),
        Script::new(),
        &ambra.fee,
    )
    .unwrap();
    refused_everywhere(
        &node,
        &producer,
        &legacy,
        &[decode(&good_raw)],
        "move signed the legacy way (v2 in force)",
        &format!("script-verify-flag-failed {WRONG_HASH}"),
        &format!("script-verify-flag-failed {WRONG_HASH}"),
    );
    // The same move without the staking key's statement over its new record.
    let unsigned = ambra.without_statement(
        &good_raw,
        &SpentCoin::Record(
            lwk_wollet::sequentia_delegation_script(&staker, &pool_p),
            rec.value,
            signing,
        ),
    );
    if node_has_the_rule() {
        refused_everywhere(
            &node,
            &producer,
            &unsigned,
            &[decode(&good_raw)],
            "move without the statement (rule from block 1)",
            NO_STATEMENT,
            NO_STATEMENT,
        );
    } else {
        assert_eq!(node.mempool_verdict(&hex_of(&unsigned)), None);
        println!("a node without the rule takes the move without its statement as well");
    }
    let (moved, _) = spend(&node, &ambra, &producer, Some(pool_q.clone()), "move");
    assert_eq!(node.delegation_of(&staker), Some(pool_q.to_hex()));
    // The move is found by probing its signer; without the hint the spent join
    // is all the histories hold, and it is spent.
    let found = ambra.find(&[&pool_q]).unwrap();
    assert_eq!(found.txid, moved.to_string());
    assert!(ambra.find(&[]).is_none());

    // --- Leave ---------------------------------------------------------------
    let (left, _) = spend(&node, &ambra, &producer, None, "leave");
    assert_eq!(node.delegation_of(&staker), None);
    assert!(ambra.find(&[&pool_p, &pool_q]).is_none());
    let _ = left;

    // --- A join finished from a coin already at the staking key ---------------
    assert_eq!(
        staking::join_with_key_coin(
            &ambra.chain,
            &ambra.esplora,
            &ambra.staker_secret,
            &pool_p,
            &ambra.fee,
            &ambra.sent(),
        )
        .unwrap(),
        None,
        "no coin at the staking key: the join starts with a payment"
    );
    let pay = ambra.pay_for_join(&node);
    staking::broadcast(&ambra.esplora, &hex_of(&pay)).unwrap();
    assert!(node.produce(&producer).contains(&pay.txid()));
    ambra.applied(&pay);
    let coins = staking::key_coins(&ambra.chain, &ambra.esplora, &staker).unwrap();
    assert_eq!(coins.len(), 1);
    assert_eq!(coins[0].txid, pay.txid());
    assert_eq!(
        staking::join_coins(&ambra.chain, &ambra.esplora, &staker, &ambra.sent()).unwrap(),
        coins,
        "the wallet counts the coin a join left waiting"
    );
    // Ambra's record from that coin, and the same without its statement.
    let (create_raw, _) = staking::build_delegation_create(
        &ambra.chain,
        &coins[0],
        &ambra.staker_secret,
        &pool_p,
        node.tip(),
        &ambra.fee,
        staking::pool_costs(&ambra.fee).create,
    )
    .unwrap();
    let unsigned =
        ambra.without_statement(&create_raw, &SpentCoin::KeyCoin(coins[0].value));
    if node_has_the_rule() {
        refused_everywhere(
            &node,
            &producer,
            &unsigned,
            &[decode(&create_raw)],
            "join without the statement (rule from block 1)",
            NO_STATEMENT,
            NO_STATEMENT,
        );
    } else {
        assert_eq!(node.mempool_verdict(&hex_of(&unsigned)), None);
        println!("a node without the rule takes the join without its statement as well");
    }
    let resumed = staking::join_with_key_coin(
        &ambra.chain,
        &ambra.esplora,
        &ambra.staker_secret,
        &pool_p,
        &ambra.fee,
        &ambra.sent(),
    )
    .unwrap()
    .expect("the coin at the staking key finishes the join");
    let resumed = Txid::from_str(&resumed).unwrap();
    assert!(node.produce(&producer).contains(&resumed));
    assert_eq!(node.delegation_of(&staker), Some(pool_p.to_hex()));
    println!(
        "payment {} alone in block {}, join finished from its coin {resumed} in block {}",
        pay.txid(),
        node.tip() - 1,
        node.tip()
    );
    assert_eq!(ambra.find(&[]).unwrap().txid, resumed.to_string());
    let _ = spend(&node, &ambra, &producer, None, "leave");
    assert_eq!(node.delegation_of(&staker), None);

    // --- No tip, no signature ------------------------------------------------
    let unreachable = format!("http://127.0.0.1:{}", free_port());
    let e = staking::spend_delegation(
        &ambra.chain,
        &unreachable,
        &found,
        &ambra.staker_secret,
        None,
        ambra.address_spk(9),
        &ambra.fee,
    )
    .unwrap_err()
    .to_string();
    println!("NEGATIVE spend with no readable tip: {e}");
    assert!(e.contains("Could not read the chain's current height"), "{e}");
}

#[test]
fn records_across_the_fork_height() {
    const FORK: u32 = 14;
    let (producer_sk, producer_pub) = random_key();
    let producer = wif(&producer_sk);
    let extra = [
        format!("-posrecordsv2height={FORK}"),
        format!("-poshardeningheight={FORK}"),
    ];
    let mut node = Node::start(
        "ambra_stake_records_fork",
        chain_args(&producer_pub, &extra),
    );
    let mut ambra = Ambra::new(&node, FORK, String::new());
    fund(&mut node, &mut ambra, &producer);
    bond(&node, &mut ambra, &producer);
    let staker = ambra.staker.clone();
    let (_, pool_p) = random_key();
    let (_, pool_q) = random_key();

    // The join works below the fork height as well as from it.
    join(&node, &mut ambra, &producer, &pool_p);
    assert!(
        node.tip() + 2 < FORK,
        "the move below is judged and mined below the fork"
    );

    // A move below it: legacy; the second-generation twin refused by a block.
    let rec = ambra.find(&[]).unwrap();
    let tip = node.tip();
    assert_eq!(
        ambra.chain.signing_after(tip).unwrap(),
        StakeRecordSigning::Legacy
    );
    let v2 = ambra.spend_signed(
        &rec,
        Some(pool_q.clone()),
        Script::new(),
        StakeRecordSigning::SegwitV0,
        tip,
    );
    let (good_raw, _) = staking::spend_delegation(
        &ambra.chain,
        &ambra.esplora,
        &rec,
        &ambra.staker_secret,
        Some(pool_q.clone()),
        Script::new(),
        &ambra.fee,
    )
    .unwrap();
    refused_everywhere(
        &node,
        &producer,
        &v2,
        &[decode(&good_raw)],
        "move signed the second-generation way below the fork",
        &format!("script-verify-flag-failed {WRONG_HASH}"),
        &format!("script-verify-flag-failed {FALSE_RESULT}"),
    );
    let (_, signing) = spend(
        &node,
        &ambra,
        &producer,
        Some(pool_q.clone()),
        "move below the fork",
    );
    assert_eq!(signing, StakeRecordSigning::Legacy);
    assert!(node.tip() < FORK);
    assert_eq!(node.delegation_of(&staker), Some(pool_q.to_hex()));

    // Up to the block before the fork height.
    while node.tip() + 2 < FORK {
        node.produce(&producer);
    }
    // At tip FORK-2 the next block is FORK-1, still legacy; judged there, the
    // chain then stands at FORK-1 and the leave is built for FORK.
    let rec = ambra.find(&[&pool_q]).unwrap();
    let tip = node.tip();
    assert_eq!(tip + 1, FORK - 1);
    let legacy_at_fork = ambra.spend_signed(
        &rec,
        None,
        ambra.address_spk(7),
        StakeRecordSigning::Legacy,
        tip,
    );
    node.produce(&producer);
    assert_eq!(node.tip() + 1, FORK);
    assert_eq!(
        ambra.chain.signing_after(node.tip()).unwrap(),
        StakeRecordSigning::SegwitV0
    );
    let (good_raw, _) = staking::spend_delegation(
        &ambra.chain,
        &ambra.esplora,
        &rec,
        &ambra.staker_secret,
        None,
        ambra.address_spk(7),
        &ambra.fee,
    )
    .unwrap();
    refused_everywhere(
        &node,
        &producer,
        &legacy_at_fork,
        &[decode(&good_raw)],
        "leave signed the legacy way in the first block at the fork",
        &format!("script-verify-flag-failed {WRONG_HASH}"),
        &format!("script-verify-flag-failed {WRONG_HASH}"),
    );
    let (_, signing) = spend(&node, &ambra, &producer, None, "leave from the fork");
    assert_eq!(signing, StakeRecordSigning::SegwitV0);
    assert!(node.tip() >= FORK);
    assert_eq!(node.delegation_of(&staker), None);
}

/// A chain whose stake-authorization height is far off, as the testnet's is
/// until its height: Ambra's join and move, statements and all, are mined, and
/// a move without a statement is still taken there. Needs a node with the rule.
#[test]
fn records_with_the_rule_far_off() {
    if !node_has_the_rule() {
        println!("SKIPPED: this sequentiad has no stake-authorization rule to set far off");
        return;
    }
    let (producer_sk, producer_pub) = random_key();
    let producer = wif(&producer_sk);
    let mut node = Node::start(
        "ambra_stake_records_rule_far_off",
        chain_args(&producer_pub, &["-posstakeauthheight=1000".to_string()]),
    );
    let mut ambra = Ambra::new(&node, 1, String::new());
    fund(&mut node, &mut ambra, &producer);
    bond(&node, &mut ambra, &producer);
    let staker = ambra.staker.clone();
    let (_, pool_p) = random_key();
    let (_, pool_q) = random_key();

    join(&node, &mut ambra, &producer, &pool_p);
    spend(&node, &ambra, &producer, Some(pool_q.clone()), "move");
    assert_eq!(node.delegation_of(&staker), Some(pool_q.to_hex()));

    // Below the height a statement is not read: one left out is taken too.
    let rec = ambra.find(&[&pool_q]).unwrap();
    let tip = node.tip();
    let signing = ambra.chain.signing_after(tip).unwrap();
    let (raw, _) = staking::build_delegation_spend(
        &ambra.chain,
        &rec,
        &ambra.staker_secret,
        Some(pool_p.clone()),
        Script::new(),
        tip,
        &ambra.fee,
    )
    .unwrap();
    let unsigned = ambra.without_statement(
        &raw,
        &SpentCoin::Record(
            lwk_wollet::sequentia_delegation_script(&staker, &pool_q),
            rec.value,
            signing,
        ),
    );
    let id = node.send(&hex_of(&unsigned));
    assert!(node.produce(&producer).contains(&id));
    assert_eq!(node.delegation_of(&staker), Some(pool_p.to_hex()));
    println!(
        "below the height (block {} of 1000): a move without its statement {id} mined",
        node.tip()
    );
    spend(&node, &ambra, &producer, None, "leave");
    assert_eq!(node.delegation_of(&staker), None);
}

/// A join whose record was sent and not mined before its statement expired
/// (held back here by a priority the producer gives it): the node drops it, a
/// block refuses it, the coin is back at the staking key and counted, and the
/// join finishes from it with a statement signed afresh. Statements here last
/// two blocks rather than 144. Needs a node with the rule.
#[test]
fn a_join_finishes_after_its_statement_expired() {
    if !node_has_the_rule() {
        println!("SKIPPED: this sequentiad does not read statements, so none expires");
        return;
    }
    let (producer_sk, producer_pub) = random_key();
    let producer = wif(&producer_sk);
    let mut node = Node::start(
        "ambra_stake_records_expiry",
        chain_args(&producer_pub, &[]),
    );
    let mut ambra = Ambra::new(&node, 1, String::new());
    ambra.chain.statement_blocks = 2;
    fund(&mut node, &mut ambra, &producer);
    bond(&node, &mut ambra, &producer);
    let staker = ambra.staker.clone();
    let (_, pool_p) = random_key();

    let pay = ambra.pay_for_join(&node);
    let tip = node.tip();
    let record = staking::join_with_signed(
        &ambra.chain,
        &ambra.esplora,
        &pay,
        &ambra.staker_secret,
        &pool_p,
        &ambra.fee,
    )
    .unwrap();
    ambra.applied(&pay);
    let record_raw = node
        .rpc("getrawtransaction", json!([record]))
        .as_str()
        .unwrap()
        .to_string();
    let record_tx = decode(&record_raw);
    assert_signed_record(&record_tx, &ambra, tip + 2);
    // Kept out of the next blocks, as a record paying too little would be.
    node.rpc("prioritisetransaction", json!([record, 0, -100_000_000]));
    assert!(node.produce(&producer).contains(&pay.txid()));
    let second = node.produce(&producer);
    assert!(!second.iter().any(|t| t.to_string() == record));
    assert_eq!(node.tip(), tip + 2, "the next block is past the statement's expiry");
    let mempool = node.rpc("getrawmempool", json!([]));
    assert!(
        !mempool.as_array().unwrap().iter().any(|t| t.as_str() == Some(&record)),
        "the node dropped the expired record: {mempool}"
    );
    println!("record {record} (statement to {}) dropped at block {}", tip + 2, node.tip());
    assert_eq!(node.delegation_of(&staker), None);
    // Sent again as it was, it is refused for good: by the mempool and a block.
    refused_everywhere(
        &node,
        &producer,
        &record_tx,
        &[],
        "the join's record sent again after its statement expired",
        EXPIRED,
        EXPIRED,
    );

    // The coin the payment left is back at the staking key: counted, and the
    // next join finishes from it with a fresh statement.
    let waiting = staking::join_coins(&ambra.chain, &ambra.esplora, &staker, &ambra.sent()).unwrap();
    assert_eq!(waiting.len(), 1);
    assert_eq!(waiting[0].txid, pay.txid());
    assert!(ambra.find(&[&pool_p]).is_none(), "no record: the wallet says it is not in a pool");
    let tip = node.tip();
    let resumed = staking::join_with_key_coin(
        &ambra.chain,
        &ambra.esplora,
        &ambra.staker_secret,
        &pool_p,
        &ambra.fee,
        &ambra.sent(),
    )
    .unwrap()
    .expect("the coin finishes the join");
    let resumed_raw = node
        .rpc("getrawtransaction", json!([resumed]))
        .as_str()
        .unwrap()
        .to_string();
    assert_signed_record(&decode(&resumed_raw), &ambra, tip + 2);
    assert!(node
        .produce(&producer)
        .iter()
        .any(|t| t.to_string() == resumed));
    assert_eq!(node.delegation_of(&staker), Some(pool_p.to_hex()));
    assert!(staking::join_coins(&ambra.chain, &ambra.esplora, &staker, &ambra.sent())
        .unwrap()
        .is_empty());
    println!(
        "join finished from the coin by {resumed} (statement to {}) in block {}",
        tip + 2,
        node.tip()
    );
}

/// Ambra's join and move at the relay floor, the node holding the Sequence
/// token at the testnet's rate: each relays on the default policy and is
/// mined, and the same move one atom short of the floor is refused.
#[test]
fn records_at_the_floor_rate() {
    let (producer_sk, producer_pub) = random_key();
    let producer = wif(&producer_sk);
    let mut node = Node::start("ambra_stake_records_floor", chain_args(&producer_pub, &[]));
    let mut ambra = Ambra::new(&node, 1, String::new());
    fund(&mut node, &mut ambra, &producer);
    ambra.set_sequence_rate(&node, TESTNET_SEQUENCE_RATE);
    let mempool = node.rpc("getmempoolinfo", json!([]));
    println!("relay floor: {mempool}");
    ambra.fee = StakeFee::new(RELAY_FLOOR_KVB, TESTNET_SEQUENCE_RATE).unwrap();
    bond(&node, &mut ambra, &producer);
    let staker = ambra.staker.clone();
    let (_, pool_p) = random_key();
    let (_, pool_q) = random_key();

    join(&node, &mut ambra, &producer, &pool_p);

    // The node's own floor for a transaction of v vbytes, in atoms at this rate:
    // the reference fee rounded up, its atoms the least that are worth it.
    let floor_atoms = |v: u64| -> u64 {
        let reference = (RELAY_FLOOR_KVB * v).div_ceil(1000).max(1);
        (reference as u128 * 100_000_000u128).div_ceil(TESTNET_SEQUENCE_RATE as u128) as u64
    };
    let rec = ambra.find(&[&pool_p]).unwrap();
    let tip = node.tip();
    let signing = ambra.chain.signing_after(tip).unwrap();
    let (good_raw, _) = staking::build_delegation_spend(
        &ambra.chain,
        &rec,
        &ambra.staker_secret,
        Some(pool_q.clone()),
        Script::new(),
        tip,
        &ambra.fee,
    )
    .unwrap();
    let good = decode(&good_raw);
    let v = node.vsize(&good_raw);
    let paid = fee_paid(&good);
    assert!(paid >= floor_atoms(v), "{paid} atoms below the floor's {} for {v} vB", floor_atoms(v));
    // One atom short of the floor: the fee down, the new record up, signed again.
    // Signed again, its signature can be a byte shorter or longer, which can move
    // the floor across a reference atom: settled at its own size before it is judged.
    let mut short = good.clone();
    let mut short_v = v;
    let mut short_fee = 0;
    for _ in 0..5 {
        short_fee = floor_atoms(short_v) - 1;
        let record_value = rec.value - short_fee;
        short.output[0].value = Value::Explicit(record_value);
        let fee_index = short.output.iter().position(|o| o.is_fee()).unwrap();
        short.output[fee_index].value = Value::Explicit(short_fee);
        sign_stake_record_input(
            &mut short,
            0,
            &lwk_wollet::sequentia_delegation_script(&staker, &pool_p),
            Value::Explicit(rec.value),
            &ambra.staker_secret,
            signing,
        )
        .unwrap();
        short_v = node.vsize(&hex_of(&short));
        if short_fee == floor_atoms(short_v) - 1 {
            break;
        }
    }
    assert!(short_v.abs_diff(v) <= 1, "{short_v} vB against {v}");
    assert_eq!(short_fee + 1, floor_atoms(short_v), "one atom below the floor for {short_v} vB");
    let refused = node.refusal(&hex_of(&short));
    println!(
        "NEGATIVE move one atom below the floor ({short_fee} atoms for {short_v} vB, the floor's least {}): mempool \"{refused}\"",
        floor_atoms(short_v)
    );
    assert!(refused.contains("min relay fee not met"), "{refused}");
    assert_eq!(node.mempool_verdict(&good_raw), None);
    println!(
        "move at the floor: {paid} atoms for {v} vB (the floor's least: {}) at rate {TESTNET_SEQUENCE_RATE}",
        floor_atoms(v)
    );
    spend(&node, &ambra, &producer, Some(pool_q.clone()), "move at the floor");
    assert_eq!(node.delegation_of(&staker), Some(pool_q.to_hex()));
    spend(&node, &ambra, &producer, None, "leave at the floor");
    assert_eq!(node.delegation_of(&staker), None);
}

/// A membership at a tSEQ rate twelve times below the testnet's: the join
/// makes a record that can pay for its moves, each move leaves enough for one
/// more step, the first move that would not is refused before anything is
/// signed, and the leave that follows is mined.
#[test]
fn records_at_a_low_rate() {
    let (producer_sk, producer_pub) = random_key();
    let producer = wif(&producer_sk);
    let mut node = Node::start("ambra_stake_records_low_rate", chain_args(&producer_pub, &[]));
    let mut ambra = Ambra::new(&node, 1, String::new());
    fund(&mut node, &mut ambra, &producer);
    let rate = TESTNET_SEQUENCE_RATE / 12;
    ambra.set_sequence_rate(&node, rate);
    bond(&node, &mut ambra, &producer);
    let staker = ambra.staker.clone();
    let pools: Vec<Vec<u8>> = (0..2).map(|_| random_key().1).collect();

    join(&node, &mut ambra, &producer, &pools[0]);
    let mut moves = 0usize;
    loop {
        let costs = staking::pool_costs(&ambra.fee);
        let rec = ambra.find(&[&pools[moves % 2]]).expect("delegating");
        let to = pools[(moves + 1) % 2].clone();
        match staking::spend_delegation(
            &ambra.chain,
            &ambra.esplora,
            &rec,
            &ambra.staker_secret,
            Some(to.clone()),
            Script::new(),
            &ambra.fee,
        ) {
            Ok((raw, id)) => {
                let tx = decode(&raw);
                let left = tx.output[0].value.explicit().unwrap();
                assert!(left >= costs.least_record(), "move {moves} left {left}");
                assert_eq!(staking::broadcast(&ambra.esplora, &raw).unwrap(), id.to_string());
                assert!(node.produce(&producer).contains(&id));
                assert_eq!(node.delegation_of(&staker), Some(to.to_hex()));
                moves += 1;
            }
            Err(e) => {
                println!(
                    "NEGATIVE move {} at rate {rate} from {} (one move costs {}): {e}",
                    moves + 1,
                    rec.value,
                    costs.move_
                );
                assert_eq!(e.to_string(), format!("{REFUSAL_MARK}{}", staking::MOVE_UNAFFORDABLE));
                break;
            }
        }
        assert!(moves < 50);
    }
    assert!(moves >= staking::RECORD_MOVES as usize, "{moves} moves");
    assert!(node.rpc("getrawmempool", json!([])).as_array().unwrap().is_empty(), "the refused move sent nothing");
    let (left, _) = spend(&node, &ambra, &producer, None, "leave after the refused move");
    assert_eq!(node.delegation_of(&staker), None);
    println!("rate {rate}: joined, {moves} moves mined, the next refused, then left by {left}");
}

/// A coin at the staking key is a join's only when a transaction this wallet
/// sent paid it: coins another wallet paid there (one of the amount the app
/// used to pay) and the fees of blocks the key produced are neither counted nor
/// used, and a join still works; a coin this wallet paid of the web wallet's
/// amount (the record and its measured fee) is counted and finished.
#[test]
fn join_coins_are_known_by_origin() {
    let staker_sk = staking::staker_secret(MNEMONIC).unwrap();
    let staker = staking::public_bytes(&staker_sk);
    // The wallet's own staking key produces blocks too, so their fees pay it;
    // a second staker produces once the wallet has lent its weight to a pool.
    let (other_sk, other_pub) = random_key();
    let producer = format!("{}|{}", wif(&staker_sk), wif(&other_sk));
    let mut node = Node::start(
        "ambra_join_coins_origin",
        chain_args(&staker, &[format!("-staker={}:{}", other_pub.to_hex(), COIN)]),
    );
    let mut ambra = Ambra::new(&node, 1, String::new());
    let key_spk = lwk_wollet::sequentia_delegation::p2wpkh_script_pubkey(&staker);
    let asset = ambra.asset();
    let costs = staking::pool_costs(&ambra.fee);
    let old_amount = costs.join_payment(&ambra.fee);
    // Funded by blocks the wallet's key produces: their fees pay it.
    fund_with(
        &mut node,
        &mut ambra,
        &wif(&staker_sk),
        vec![
            explicit(asset, 100_500, key_spk.clone()),
            explicit(asset, old_amount, key_spk.clone()),
        ],
    );
    bond(&node, &mut ambra, &producer);
    let (_, pool_p) = random_key();
    let (_, pool_q) = random_key();

    let at_key = staking::key_coins(&ambra.chain, &ambra.esplora, &staker).unwrap();
    let coinbase: Vec<_> = at_key
        .iter()
        .filter(|c| {
            node.rpc("getrawtransaction", json!([c.txid.to_string(), true]))["vin"][0]
                .get("coinbase")
                .is_some()
        })
        .collect();
    println!(
        "coins at the staking key: {} ({} paid by another wallet, {} from blocks it produced)",
        at_key.len(),
        at_key.len() - coinbase.len(),
        coinbase.len()
    );
    assert_eq!(at_key.len() - coinbase.len(), 2);
    assert!(!coinbase.is_empty(), "the blocks' fees pay the producing key");
    assert!(staking::join_coins(&ambra.chain, &ambra.esplora, &staker, &ambra.sent())
        .unwrap()
        .is_empty(), "none of them is a join's");
    assert_eq!(
        staking::join_with_key_coin(
            &ambra.chain,
            &ambra.esplora,
            &ambra.staker_secret,
            &pool_p,
            &ambra.fee,
            &ambra.sent(),
        )
        .unwrap(),
        None,
        "nothing to finish: a join starts with its own payment"
    );
    // A join still works, and leaves those coins where they are.
    join(&node, &mut ambra, &producer, &pool_p);
    spend(&node, &ambra, &producer, None, "leave");

    // A web wallet's join of this phrase, interrupted between its two
    // broadcasts: its payment to the staking key, made the way the web wallet
    // makes it (the kit's record authorization, paid from this phrase's coins),
    // of the web wallet's amount (web_wallet_join_coin).
    let web = web_wallet_join_coin(&ambra, &pool_q);
    let pay = ambra.pset_tx(TxBuilder::new(ambra.chain.network).add_record_authorization(&staker, web));
    staking::broadcast(&ambra.esplora, &hex_of(&pay)).unwrap();
    assert!(node.produce(&producer).contains(&pay.txid()));
    ambra.applied(&pay);
    let joins = staking::join_coins(&ambra.chain, &ambra.esplora, &staker, &ambra.sent()).unwrap();
    assert_eq!(joins.len(), 1);
    assert_eq!((joins[0].txid, joins[0].value), (pay.txid(), web));
    let resumed = staking::join_with_key_coin(
        &ambra.chain,
        &ambra.esplora,
        &ambra.staker_secret,
        &pool_q,
        &ambra.fee,
        &ambra.sent(),
    )
    .unwrap()
    .expect("this wallet's join coin is finished");
    let raw = node.rpc("getrawtransaction", json!([resumed])).as_str().unwrap().to_string();
    let tx = decode(&raw);
    assert_eq!(tx.output.len(), 3, "the web wallet's coin goes wholly into the record: no change");
    assert_eq!(tx.output[0].value.explicit().unwrap() + fee_paid(&tx), web);
    assert!(node.produce(&producer).iter().any(|t| t.to_string() == resumed));
    assert_eq!(node.delegation_of(&staker), Some(pool_q.to_hex()));
    let still = staking::key_coins(&ambra.chain, &ambra.esplora, &staker).unwrap();
    for c in at_key.iter().filter(|c| !coinbase.iter().any(|b| b == c)) {
        assert!(still.contains(c), "another wallet's coin {}:{} is left alone", c.txid, c.vout);
    }
    for c in &coinbase {
        assert!(still.contains(c), "a block's reward {}:{} is left alone", c.txid, c.vout);
    }
    println!("web wallet's join coin of {web} finished by {resumed}; the other wallet's coins and the rewards left alone");
}

/// What the web wallet pays its staking key for a join at a node holding the
/// Sequence token at par, by its own rules (web wallet `stake-records.js`,
/// `prepareJoin`): the record `joinRecordAtoms` (the dust floor and eleven move
/// fees at the shared 413 vB, or 0.001 tSEQ if more) plus the record's fee as
/// `feeAtMeasuredSize` sets it: first the shared 370 vB, then the built
/// creation's measured size plus one vbyte if that is more, its fee rate being
/// `policyFeeRate` (2,000 reference atoms per 1000 vB at the node's rate, atoms
/// first). Its creation spends the whole coin, so the size is measured here on
/// the same kit build the web wallet's wasm runs.
fn web_wallet_join_coin(ambra: &Ambra, pool: &[u8]) -> u64 {
    let rate = SEQUENCE_RATE; // these chains hold the Sequence token at par
    let fee_rate = (2_000u64 * 100_000_000).div_ceil(rate).max(1); // policyFeeRate
    let fee_for = |vsize: u64| (vsize * fee_rate).div_ceil(1000).max(1); // feeForSize
    let record = (1_000 + 11 * fee_for(413)).max(100_000); // joinRecordAtoms
    let mut fee = fee_for(370); // feeFor(ctx, 'create'), VBYTES.create
    for _ in 0..3 {
        let (raw, _) = build_delegation_create_tx(&DelegationCreatePlan {
            coin_txid: Txid::from_str(&"07".repeat(32)).unwrap(),
            coin_vout: 0,
            coin_value: record + fee,
            asset: ambra.asset(),
            controller_secret: ambra.staker_secret,
            signer: pool.to_vec(),
            record_value: record,
            change_spk: Script::new(),
            fee_atoms: fee,
            dust_floor: staking::DUST_FLOOR,
            locktime: 1_000,
            genesis_hash: ambra.chain.genesis(),
            expiry_height: 1_144,
        })
        .unwrap();
        let due = fee_for(staking::vsize_of(&raw).unwrap() + 1);
        if fee >= due {
            return record + fee;
        }
        fee = due;
    }
    panic!("the web wallet's join fee does not settle");
}

/// A membership the wallet's rate can no longer pay to leave is left at the
/// network's minimum (KR218 F1): the token's rate falls until a leave at the
/// wallet's rate costs more than the membership holds, and the leave pays all
/// it holds above the dust floor, which the node takes under its default relay
/// policy and mines; one atom less is refused by the node (`min relay fee not
/// met`). At a rate where even the minimum cannot be paid, the wallet refuses in
/// plain words and sends nothing.
///
/// Then the coins earlier joins left at the staking key: one too small to make
/// a membership at today's fees is left alone (counted, never used) while a
/// join pays afresh; and a large one is put wholly into the next membership,
/// with no change (RV155 R2). A membership lookup that fails (503) is an error,
/// never "in no pool" (RV155 R1).
#[test]
fn waiting_coins_and_a_leave_at_the_network_minimum() {
    let (producer_sk, producer_pub) = random_key();
    let producer = wif(&producer_sk);
    let mut node = Node::start("ambra_leave_floor", chain_args(&producer_pub, &[]));
    let mut ambra = Ambra::new(&node, 1, String::new());
    fund(&mut node, &mut ambra, &producer);
    bond(&node, &mut ambra, &producer);
    let staker = ambra.staker.clone();
    let (_, pool_p) = random_key();
    let (_, pool_q) = random_key();
    let (_, pool_r) = random_key();

    // --- A failed lookup ------------------------------------------------------
    let (_, record_tx) = join(&node, &mut ambra, &producer, &pool_p);
    let probe_hash = script_hash_of(&lwk_wollet::sequentia_delegation_script(&staker, &pool_p).to_hex());
    failing_lookups().lock().unwrap().entry(node.port).or_default().insert(probe_hash.clone());
    let history = staking::records_in_wallet_history(&ambra.wollet, &staker).unwrap();
    let e = staking::find_delegation_from(&ambra.esplora, &staker, history, vec![pool_p.to_hex()])
        .expect_err("a probe answering 503 is an error, never \"in no pool\"");
    println!("NEGATIVE membership lookup answered 503: {e}");
    failing_lookups().lock().unwrap().get_mut(&node.port).unwrap().remove(&probe_hash);
    let rec = ambra.find(&[&pool_p]).expect("found again once the explorer answers");
    assert_eq!(rec.txid, record_tx.to_string());

    // --- A leave at the network's minimum --------------------------------------
    // A join at par holds 100,000. At a rate of 100,000 a 235 vB leave costs
    // 470,000 atoms at the wallet's rate and 24,000 at the network's minimum, and
    // 1,000 atoms are dust to the node: what comes back is its dust threshold for
    // the coin, 14,000 (`least_back`).
    let rate = 100_000;
    ambra.set_sequence_rate(&node, rate);
    let costs = staking::pool_costs(&ambra.fee);
    let back_least = staking::least_back(rate);
    assert_eq!(back_least, 14_000);
    assert!(rec.value < back_least + costs.leave, "the wallet's rate cannot be paid");
    assert!(rec.value >= back_least + costs.floor_leave, "the minimum can");
    let back = ambra.address_spk(9);
    let (raw, id) = staking::spend_delegation(
        &ambra.chain, &ambra.esplora, &rec, &ambra.staker_secret, None, back.clone(), &ambra.fee,
    )
    .unwrap();
    let tx = decode(&raw);
    let vsize = node.vsize(&raw);
    let floor = StakeFee::new(staking::NETWORK_FLOOR_KVB, rate).unwrap();
    assert_eq!(tx.output.len(), 2, "the coins and the fee");
    assert_eq!(tx.output[0].value.explicit().unwrap(), back_least, "all above what must come back pays the fee");
    assert!(fee_paid(&tx) >= floor.atoms(vsize) && fee_paid(&tx) < ambra.fee.atoms(vsize));
    // The same leave, (a) one atom short of the network's minimum, and (b) sending
    // back only 1,000 atoms: each refused by the node, for its own reason.
    let leave_paying = |fee_atoms: u64| {
        let (raw, _) = build_delegation_spend_tx(&DelegationSpendPlan {
            record_txid: Txid::from_str(&rec.txid).unwrap(),
            record_vout: rec.vout,
            record_value: rec.value,
            asset: ambra.asset(),
            current_signer: pool_p.clone(),
            controller_secret: ambra.staker_secret,
            rotate_to: None,
            reclaim_spk: back.clone(),
            fee_atoms,
            dust_floor: staking::DUST_FLOOR,
            locktime: node.tip(),
            signing: ambra.chain.signing_after(node.tip()).unwrap(),
            genesis_hash: ambra.chain.genesis(),
            expiry_height: ambra.chain.statement_expiry(node.tip()).unwrap(),
        })
        .unwrap();
        raw
    };
    for (what, fee_atoms, why) in [
        ("one atom under the network's minimum", floor.atoms(vsize) - 1, "min relay fee not met"),
        ("sending back 1,000 atoms", rec.value - staking::DUST_FLOOR, "dust"),
    ] {
        let short = leave_paying(fee_atoms);
        let verdict = node.mempool_verdict(&short);
        println!(
            "NEGATIVE leave {what} ({} atoms for {} vB at rate {rate}): {verdict:?}",
            fee_paid(&decode(&short)),
            node.vsize(&short)
        );
        assert!(verdict.as_deref().unwrap_or("").contains(why), "{what}: {verdict:?}");
    }
    assert_eq!(staking::broadcast(&ambra.esplora, &raw).unwrap(), id.to_string());
    assert!(node.produce(&producer).contains(&id));
    assert_eq!(node.delegation_of(&staker), None);
    println!(
        "leave at the network's minimum: {id} paid {} atoms for {vsize} vB (the wallet's rate wants {}; the minimum {}), {} back, mined",
        fee_paid(&tx),
        ambra.fee.atoms(vsize),
        floor.atoms(vsize),
        back_least
    );

    // Below the minimum: refused in words, nothing sent. At 30,000 what must come
    // back is 46,667 and the minimum 80,000, more than the other 53,333.
    ambra.set_sequence_rate(&node, SEQUENCE_RATE);
    join(&node, &mut ambra, &producer, &pool_q);
    let rec = ambra.find(&[&pool_q]).unwrap();
    ambra.set_sequence_rate(&node, 30_000);
    let e = staking::spend_delegation(
        &ambra.chain, &ambra.esplora, &rec, &ambra.staker_secret, None, back.clone(), &ambra.fee,
    )
    .unwrap_err();
    println!("NEGATIVE leave below the network's minimum at rate 30,000: {e}");
    assert_eq!(e.to_string(), format!("{REFUSAL_MARK}{}", staking::LEAVE_UNAFFORDABLE));
    assert!(node.rpc("getrawmempool", json!([])).as_array().unwrap().is_empty(), "nothing sent");
    ambra.set_sequence_rate(&node, SEQUENCE_RATE);
    spend(&node, &ambra, &producer, None, "leave at par");

    // --- Waiting coins --------------------------------------------------------
    let costs = staking::pool_costs(&ambra.fee);
    let small = costs.least_join_coin() - 1;
    let pay_small = ambra.pset_tx(TxBuilder::new(ambra.chain.network).add_record_authorization(&staker, small));
    staking::broadcast(&ambra.esplora, &hex_of(&pay_small)).unwrap();
    assert!(node.produce(&producer).contains(&pay_small.txid()));
    ambra.applied(&pay_small);
    let coins = staking::join_coins(&ambra.chain, &ambra.esplora, &staker, &ambra.sent()).unwrap();
    assert_eq!(coins.iter().map(|c| c.value).collect::<Vec<_>>(), vec![small], "counted as this wallet's");
    assert_eq!(staking::join_coin_to_use(&coins, &costs), None, "too small at today's fees: not used");
    assert_eq!(
        staking::join_with_key_coin(&ambra.chain, &ambra.esplora, &ambra.staker_secret, &pool_r, &ambra.fee, &ambra.sent())
            .unwrap(),
        None,
        "the join pays afresh"
    );
    join(&node, &mut ambra, &producer, &pool_r);
    let still = staking::key_coins(&ambra.chain, &ambra.esplora, &staker).unwrap();
    assert!(still.iter().any(|c| c.txid == pay_small.txid() && c.value == small), "the small coin is left alone");
    println!("a waiting coin of {small} (one under the {} a join needs) left alone; the join paid afresh", costs.least_join_coin());
    spend(&node, &ambra, &producer, None, "leave");

    // A large coin: wholly into the record, no change.
    let large = costs.join_payment(&ambra.fee) + 49_260;
    let pay_large = ambra.pset_tx(TxBuilder::new(ambra.chain.network).add_record_authorization(&staker, large));
    staking::broadcast(&ambra.esplora, &hex_of(&pay_large)).unwrap();
    assert!(node.produce(&producer).contains(&pay_large.txid()));
    ambra.applied(&pay_large);
    let coins = staking::join_coins(&ambra.chain, &ambra.esplora, &staker, &ambra.sent()).unwrap();
    assert_eq!(coins.len(), 2, "the small coin and the large one");
    assert_eq!(staking::join_coin_to_use(&coins, &costs).map(|c| c.value), Some(large));
    let tip = node.tip();
    let resumed = staking::join_with_key_coin(&ambra.chain, &ambra.esplora, &ambra.staker_secret, &pool_p, &ambra.fee, &ambra.sent())
        .unwrap()
        .expect("the large coin finishes the join");
    let raw = node.rpc("getrawtransaction", json!([resumed])).as_str().unwrap().to_string();
    let tx = decode(&raw);
    assert_eq!(tx.output.len(), 3, "record, statement, fee: no change");
    let value = assert_signed_record(&tx, &ambra, tip + RECORD_STATEMENT_EXPIRY_BLOCKS);
    assert_eq!(value + fee_paid(&tx), large, "the whole coin, less its fee");
    assert!(fee_paid(&tx) >= ambra.fee.atoms(node.vsize(&raw)));
    assert!(node.produce(&producer).iter().any(|t| t.to_string() == resumed));
    assert_eq!(node.delegation_of(&staker), Some(pool_p.to_hex()));
    let still = staking::key_coins(&ambra.chain, &ambra.esplora, &staker).unwrap();
    assert!(still.iter().any(|c| c.txid == pay_small.txid()), "the small coin is still left alone");
    println!(
        "a waiting coin of {large} made a record of {value} ({} vB, fee {}) with no change, mined",
        node.vsize(&raw),
        fee_paid(&tx)
    );
}

// --- Stakes under both locks ----------------------------------------------------

/// Bond 50 coins to Ambra's staking key under `csv`, through the wallet's PSET
/// path (`build_stake_tx` builds the same output). Returns the bond's txid.
fn bond_with(node: &Node, ambra: &mut Ambra, producer: &str, csv: u32, what: &str) -> Txid {
    let staker = ambra.staker.clone();
    let tx = ambra.pset_tx(TxBuilder::new(ambra.chain.network).add_stake_output(
        &staker,
        csv,
        50 * COIN,
    ));
    let id = node.send(&hex_of(&tx));
    assert!(node.produce(producer).contains(&id));
    ambra.applied(&tx);
    assert!(tx
        .output
        .iter()
        .any(|o| o.script_pubkey == sequentia_stake_script(&staker, csv)));
    println!("bond {what} (csv {csv:#x}) {id} in block {}", node.tip());
    id
}

fn stakes(ambra: &Ambra) -> Vec<staking::Stake> {
    staking::find_stakes(
        &ambra.chain,
        &ambra.esplora,
        &format!("{}/anchor", ambra.esplora),
        &ambra.staker,
    )
    .unwrap()
}

fn stake_of(ambra: &Ambra, txid: Txid) -> staking::Stake {
    stakes(ambra)
        .into_iter()
        .find(|s| s.txid == txid)
        .unwrap_or_else(|| panic!("{txid} is listed"))
}

/// The unbond the wallet would refuse to build yet, built anyway with the kit
/// for the next block: what the node makes of an early unbond.
fn forced_unbond(node: &Node, ambra: &Ambra, s: &staking::Stake) -> Transaction {
    let tip = node.tip();
    let (raw, _) = lwk_wollet::build_unbond_tx(&lwk_wollet::UnbondPlan {
        stakes: vec![lwk_wollet::StakeOutput {
            txid: s.txid,
            vout: s.vout,
            value: s.value,
            script_pubkey: s.script.clone(),
        }],
        asset: ambra.asset(),
        staker_secret: ambra.staker_secret,
        fee_atoms: 1_000,
        locktime: tip,
        signing: ambra.chain.signing_after(tip).unwrap(),
    })
    .unwrap();
    decode(&raw)
}

/// The claim the wallet would refuse to build yet, built anyway with the kit.
fn forced_claim(node: &Node, ambra: &Ambra, s: &staking::Stake) -> Transaction {
    let tip = node.tip();
    let (raw, _) = lwk_wollet::build_unbond_claim_tx(&lwk_wollet::UnbondClaimPlan {
        unbonding: vec![lwk_wollet::UnbondingOutput {
            txid: s.txid,
            vout: s.vout,
            value: s.value,
        }],
        asset: ambra.asset(),
        staker_secret: ambra.staker_secret,
        destination: ambra.address_spk(11),
        fee_atoms: 1_000,
        dust_floor: staking::DUST_FLOOR,
        locktime: tip,
        signing: ambra.chain.signing_after(tip).unwrap(),
    })
    .unwrap();
    decode(&raw)
}

/// Unbond `bond` with Ambra's code once listed as unbondable, mine it, and
/// return the unbonding output as listed.
fn unbond(node: &Node, ambra: &Ambra, producer: &str, bond: Txid, what: &str) -> staking::Stake {
    let s = stake_of(ambra, bond);
    assert_eq!(s.phase, staking::StakePhase::Unbondable, "{what}");
    let (raw, id) =
        staking::build_unbond(&ambra.chain, &ambra.esplora, &ambra.staker_secret, &s, &ambra.fee).unwrap();
    let fee = fee_paid(&decode(&raw));
    assert!(fee >= ambra.fee.atoms(node.vsize(&raw)), "the unbond pays its size at the wallet's rate");
    assert_eq!(staking::broadcast(&ambra.esplora, &raw).unwrap(), id.to_string());
    assert!(node.produce(producer).contains(&id));
    println!(
        "unbond {what} {id} in block {} ({} vB, fee {fee} atoms from the stake)",
        node.tip(),
        node.vsize(&raw),
    );
    assert!(stakes(ambra).iter().all(|x| x.txid != bond), "the bond is spent");
    let u = stake_of(ambra, id);
    assert_eq!(u.phase, staking::StakePhase::Unbonding);
    assert_eq!(u.csv, None);
    assert_eq!(u.value, 50 * COIN - fee);
    assert_eq!(u.claimable_at_anchor, Some(node.tip() + UNBOND_DEPTH));
    u
}

/// Claim `u` with Ambra's code once listed as claimable, mine it, and check the
/// coins reached the wallet's address and left the list.
fn claim(node: &Node, ambra: &Ambra, producer: &str, u: &staking::Stake, index: u32, what: &str) {
    let dest = ambra.address_spk(index);
    let (raw, id) = staking::build_claim(
        &ambra.chain,
        &ambra.esplora,
        &ambra.staker_secret,
        u,
        dest.clone(),
        &ambra.fee,
    )
    .unwrap();
    let tx = decode(&raw);
    let fee = fee_paid(&tx);
    assert!(fee >= ambra.fee.atoms(node.vsize(&raw)), "the claim pays its size at the wallet's rate");
    assert_eq!(staking::broadcast(&ambra.esplora, &raw).unwrap(), id.to_string());
    assert!(node.produce(producer).contains(&id));
    assert_eq!(tx.output[0].script_pubkey, dest);
    assert_eq!(tx.output[0].value, Value::Explicit(u.value - fee));
    println!(
        "claim {what} {id} in block {} ({} vB, fee {fee} atoms): {} atoms to the wallet",
        node.tip(),
        node.vsize(&raw),
        u.value - fee
    );
    assert!(stakes(ambra).iter().all(|x| x.txid != u.txid), "claimed back");
}

#[test]
fn stakes_under_both_locks() {
    let (producer_sk, producer_pub) = random_key();
    let producer = wif(&producer_sk);
    let mut node = Node::start("ambra_stakes_both_locks", chain_args(&producer_pub, &[]));
    let mut ambra = Ambra::new(&node, 1, String::new());
    fund(&mut node, &mut ambra, &producer);

    // A stake under the height lock, as the web wallet and the extension
    // bond (43,200 blocks on the testnet, the chain's minimum here), and one
    // under the time lock the app bonds with.
    let by_height = bond_with(&node, &mut ambra, &producer, UNBONDING, "under the height lock");
    let by_time = bond_with(&node, &mut ambra, &producer, staking::TIME_CSV, "under the time lock");
    let listed = stakes(&ambra);
    assert_eq!(listed.len(), 2, "both found: {listed:?}");
    let h = stake_of(&ambra, by_height);
    let t = stake_of(&ambra, by_time);
    assert_eq!(h.phase, staking::StakePhase::Bonded);
    assert_eq!(t.phase, staking::StakePhase::Bonded);
    assert_eq!(h.matures_at_height, Some(h.height.unwrap() + UNBONDING));
    assert_eq!(staking::staked_total(&listed), 100 * COIN);
    println!(
        "found: {by_height} height lock, unbondable from block {}; {by_time} time lock, from median time {} (tip's {})",
        h.matures_at_height.unwrap(),
        t.matures_at_time.unwrap(),
        t.tip_time.unwrap()
    );

    // --- The height lock ------------------------------------------------------
    let e = staking::build_unbond(&ambra.chain, &ambra.esplora, &ambra.staker_secret, &h, &ambra.fee)
        .unwrap_err()
        .to_string();
    println!("NEGATIVE early unbond, wallet: {e}");
    assert!(e.contains("cannot be taken back yet"), "{e}");
    refused_everywhere(
        &node,
        &producer,
        &forced_unbond(&node, &ambra, &h),
        &[],
        "unbond before the height lock",
        "non-BIP68-final",
        "bad-txns-nonfinal",
    );
    while stake_of(&ambra, by_height).phase == staking::StakePhase::Bonded {
        node.produce(&producer);
    }
    assert_eq!(node.tip() + 1, h.matures_at_height.unwrap(), "unbondable exactly when the node takes it");
    let u = unbond(&node, &ambra, &producer, by_height, "of the height-locked stake");

    let e = staking::build_claim(&ambra.chain, &ambra.esplora, &ambra.staker_secret, &u, ambra.address_spk(10), &ambra.fee)
        .unwrap_err()
        .to_string();
    println!("NEGATIVE early claim, wallet: {e}");
    assert!(e.contains("not ready to return to your wallet yet"), "{e}");
    refused_everywhere(
        &node,
        &producer,
        &forced_claim(&node, &ambra, &u),
        &[],
        "claim before the unbonding depth",
        "bad-unbond-premature",
        "bad-unbond-premature",
    );
    let u = loop {
        let u = stake_of(&ambra, u.txid);
        if u.phase == staking::StakePhase::Claimable {
            break u;
        }
        node.produce(&producer);
    };
    claim(&node, &ambra, &producer, &u, 10, "of the height-locked stake");

    // --- The time lock --------------------------------------------------------
    let t = stake_of(&ambra, by_time);
    assert_eq!(t.phase, staking::StakePhase::Bonded);
    let e = staking::build_unbond(&ambra.chain, &ambra.esplora, &ambra.staker_secret, &t, &ambra.fee)
        .unwrap_err()
        .to_string();
    assert!(e.contains("cannot be taken back yet"), "{e}");
    refused_everywhere(
        &node,
        &producer,
        &forced_unbond(&node, &ambra, &t),
        &[],
        "unbond before the time lock",
        "non-BIP68-final",
        "bad-txns-nonfinal",
    );
    // The lock is 2,532 × 512 s, about 15 days: the node's clock is moved on,
    // and blocks produced until the tip's median time passes it.
    let mut clock = t.matures_at_time.unwrap() + 60;
    node.rpc("setmocktime", json!([clock]));
    let mut produced = 0;
    while stake_of(&ambra, by_time).phase == staking::StakePhase::Bonded {
        clock += 10;
        node.rpc("setmocktime", json!([clock]));
        node.produce(&producer);
        produced += 1;
        assert!(produced < 30, "the median time never passed the lock");
    }
    let t = stake_of(&ambra, by_time);
    println!(
        "time lock passed after {produced} blocks: tip's median time {} >= {}",
        t.tip_time.unwrap(),
        t.matures_at_time.unwrap()
    );
    let u = unbond(&node, &ambra, &producer, by_time, "of the time-locked stake");
    let u = loop {
        let u = stake_of(&ambra, u.txid);
        if u.phase == staking::StakePhase::Claimable {
            break u;
        }
        clock += 10;
        node.rpc("setmocktime", json!([clock]));
        node.produce(&producer);
    };
    claim(&node, &ambra, &producer, &u, 12, "of the time-locked stake");
    assert!(stakes(&ambra).is_empty(), "nothing left at the staking key");
}
