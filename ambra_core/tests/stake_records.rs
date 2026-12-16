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
//! - a leave; then a join made from a coin already at the staking address
//!   (one transaction, no payment), the same record without its statement
//!   refused (`bad-record-auth`), and a second leave;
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
//! `a_dropped_join_is_made_again_from_its_coin` (a node with the rule;
//! statements last two blocks here): a join's record kept out of blocks is read
//! as waiting with its own expiry; past it the node drops it, the mempool and a
//! block refuse it (`bad-record-auth-expired`), the wallet reads "in no pool",
//! the explorer no longer knows the record, and the payment's coin is in the
//! balance of a wallet scanned afresh; the join is made again from that coin
//! with one transaction.
//!
//! `a_join_waits_where_the_rule_is_off`: the same record past its expiry on a
//! node where the rule is not active is not dropped: read as waiting, still
//! known to the explorer, and mined once a producer takes it.
//!
//! `two_wallets_with_one_phrase_join_at_once` (a node with the rule): two
//! wallets of one phrase join from readings made before either sent, their
//! payments the same transaction and then spending different coins; one
//! membership results, nothing is left waiting, and only fees are spent.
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
//! `coins_at_the_staking_key_are_the_wallets`: the coin of an unfinished
//! join (a web wallet's, of its own amount), a payout (the fees of blocks the
//! key produced, mature) and a stranger's payment are each counted in the
//! balance of Ambra's wallet as the app builds and scans it, and an ordinary
//! send of everything spends each; the stake is never selected.
//!
//! `a_strangers_payment_is_never_under_a_join`: another wallet's unconfirmed
//! payment to the staking address and to the wallet's address is in the
//! balance, but a join neither makes its record from it nor pays from it
//! (`staking::payment_utxos`: confirmed, explicit tSEQ coins only), though the
//! kit's builder left to itself would; the join's record is mined whatever
//! becomes of that payment.
//!
//! `a_join_leaves_other_assets_alone`: a wallet holding an issued asset joins;
//! its payment spends only confirmed, explicit tSEQ coins, the fewest that cover
//! it, so the asset's coins are untouched and no output is blinded, where the
//! kit's builder handed every coin would have swept them in.
//!
//! `a_join_from_confidential_tseq_says_the_way`: tSEQ held in a confirmed
//! confidential coin cannot pay a join, and the wallet says so with the way out
//! (send it to the usual address first); that send is made, and once it is in a
//! block the join is made and mined.
//!
//! `a_join_right_after_the_wallets_own_send`: the wallet, scanned as the app
//! scans it with its updates saved, sends; once the send is mined its change
//! pays a join.
//!
//! `a_join_payment_is_sent_as_reviewed`, `the_way_out_ends_a_join` and
//! `a_step_done_again_goes_through_once` run with the rule from block 1 and
//! from block 1,000 on a node that has it, and with none on one that does not:
//! a join's payment goes out as reviewed or not at all; sending all of the
//! wallet's tSEQ to itself, in a block, ends a join's family; a move or a leave
//! done again goes through once, in either order, and the loser forced into a
//! block after the winner is refused (`bad-txns-inputs-missingorspent`).
//!
//! `an_ending_is_undone_by_a_replaced_block`, `a_leave_speed_up_stays_within_its_review` and
//! `a_join_refused_after_its_payment_says_so` run on the same three chains: an ending by a block
//! is undone when the block is replaced (recorded as tapes for the app's note reading); a leave's
//! speed-up never pays more than its review showed; a join refused after its payment went out
//! says so rather than failing.
//!
//! `a_join_whose_payment_is_refused_guards_nothing`, `a_join_whose_record_is_refused_is_made_again_from_its_coin`
//! and `a_join_whose_answers_are_lost_ends_with_the_way_out` run on the same three chains: the
//! node's answer is reported and changes no note; a block ends it (the coin the refused payment
//! needed, spent in one); a join made again after a refused record spends its payment's coin
//! whole; and the way out ends a join whose payment never went out (recorded as tapes for the
//! app's note reading).
//!
//! `a_join_noted_whole_ends_wherever_the_app_died` runs on the same three chains: a join's note
//! written whole before anything is sent ends by the chain's facts wherever the app died
//! (recorded as tapes for the app's note reading).
//!
//! The staking rule's proof cases ("join again from the same coins"), each on the same three
//! chains, every refusal forced into a block with its reason asserted:
//! `a_join_again_after_lost_answers_spends_the_same_coins` (and, without the rule, the earlier
//! join accepted after a leave); `a_join_again_that_adds_a_coin_still_spends_the_first`;
//! `three_joins_again_each_conflict_with_every_earlier` (and, with only the newest checked, the
//! first accepted after a leave); `a_live_family_uses_only_its_own_coins` (a payout in range and
//! a stranger's waiting payment); `a_note_past_its_last_block_still_guards` (the tip taken back
//! below the expiry; with the note deleted at expiry, the earlier join accepted);
//! `a_join_again_while_the_earlier_is_held` (the node's exact answer, and a connection that never
//! opens); `a_second_device_joins_from_the_first_devices_payment`; and
//! `a_join_is_sent_only_as_noted_and_every_step_signals_replacement`.
//!
//! `max_drains_the_coins_behind_the_figure`: Max of the Sequence token drains
//! exactly the coins behind the Send screen's figure, with no change and nothing
//! blinded: several coins, one, right after the wallet's own send, a confidential
//! coin, and beside someone else's payment arriving, which it does not spend.
//!
//! `a_store_saved_by_the_release_opens_in_the_new_wallet`: a store
//! saved by the current release, without the staking key, opens in the new
//! wallet as saved, with nothing cleared, and after a scan the join's coin at
//! the staking address is counted.
//!
//! Every join pays what `pool_costs` gives at the rate in force (priced from the
//! sizes both Sequentia wallets share); unbonds and
//! claims pay their measured size at the wallet's rate.
//!
//! `coins_at_the_key_and_a_leave_at_the_network_minimum`: a membership lookup
//! answering 503 is an error, never "in no pool"; with the token's rate low
//! enough that a leave at the wallet's rate costs more than the membership
//! holds, the leave pays all above the dust floor, which clears the network's
//! minimum and is mined, while the same leave one atom under that minimum is
//! refused (`min relay fee not met`), and one sending back only 1,000 atoms,
//! dust at that rate, is refused (`dust`); lower still, the wallet refuses in plain
//! words and sends nothing; a coin at the staking address too small to make a
//! membership is left in the balance while a join pays; a payout more than twice
//! a join's amount is not locked into a record (the join pays an exact coin); a
//! coin under that cap goes wholly into the next membership in one transaction,
//! with no change, exactly as the review showed.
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
use lwk_wollet::clients::blocking::{BlockchainBackend as _, EsploraClient};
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
    RECORD_STATEMENT_EXPIRY_BLOCKS,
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

/// Every file under `dir`.
fn walk(dir: &Path) -> Vec<PathBuf> {
    let mut out = vec![];
    if let Ok(rd) = std::fs::read_dir(dir) {
        for e in rd.flatten() {
            let p = e.path();
            if p.is_dir() {
                out.extend(walk(&p));
            } else {
                out.push(p);
            }
        }
    }
    out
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

    /// A transaction by id, decoded, or None when the node does not know it.
    fn try_rpc_tx(&self, txid: &str) -> Option<Json> {
        try_rpc(self.port, "getrawtransaction", json!([txid, true])).ok()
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
        for _ in 0..120 {
            for w in wifs.split('|') {
                match try_rpc(self.port, "generateposblock", json!([w])) {
                    Ok(r) => return r,
                    Err(e) if e.contains("not a registered staker for the current slot") => {}
                    // A height this node signed before an `invalidateblock`: it signs no other block
                    // there until a round has passed.
                    Err(e) if e.contains("signs no other block there") => {}
                    Err(e) => {
                        // The node's own reason, from its log, beside the RPC's.
                        let mut why = String::new();
                        for entry in walk(&self.dir) {
                            if entry.ends_with("debug.log") {
                                let log = std::fs::read_to_string(&entry).unwrap_or_default();
                                let lines: Vec<&str> = log.lines().collect();
                                why = lines[lines.len().saturating_sub(12)..].join("\n");
                            }
                        }
                        panic!("generateposblock: {e}\n{why}")
                    }
                }
            }
            std::thread::sleep(Duration::from_millis(500));
        }
        panic!("no key of {} leads a slot", wifs.split('|').count());
    }

    /// Produce a block that replaces one this node invalidated: the node signs no rival at that
    /// height until one round has passed without a certificate for the block it signed, so the
    /// request is made again until that round is over.
    fn produce_rival(&self, staker_wif: &str) -> Vec<Txid> {
        for _ in 0..120 {
            match try_rpc(self.port, "generateposblock", json!([staker_wif])) {
                Err(e) if e.contains("signs no other block there") || e.contains("not a registered staker for the current slot") => {
                    std::thread::sleep(Duration::from_millis(500));
                }
                Err(e) => panic!("generateposblock: {e}"),
                Ok(r) => {
                    let hash = r["hash"].as_str().unwrap().to_string();
                    return self.rpc("getblock", json!([hash, 1]))["tx"]
                        .as_array()
                        .unwrap()
                        .iter()
                        .map(|t| Txid::from_str(t.as_str().unwrap()).unwrap())
                        .collect();
                }
            }
        }
        panic!("no rival block within a minute")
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
    // The wallet's scan (raw transactions, block headers, address histories) is the kit's stand-in's,
    // passed on byte for byte.
    if method == "GET" && (path.ends_with("/raw") || path.ends_with("/header") || path.starts_with("/address/")) {
        if let Some(base) = scan_fallbacks().lock().unwrap().get(&rpc_port).cloned() {
            let (code, bytes) = match reqwest::blocking::get(format!("{base}{path}")) {
                Ok(r) => (r.status().as_u16(), r.bytes().map(|b| b.to_vec()).unwrap_or_default()),
                Err(_) => (502, vec![]),
            };
            stream.write_all(format!("HTTP/1.1 {code} X\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", bytes.len()).as_bytes())?;
            return stream.write_all(&bytes);
        }
    }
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
            let mut tx = tx.clone();
            tx["blockhash"] = hash.clone();
            out.push((tx, Some(h as u32)));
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

/// [`status`] of a transaction, naming its block as the real explorer does.
fn status_of(tx: &Json, height: Option<u32>) -> Json {
    let mut s = status(height);
    if height.is_some() && tx["blockhash"].is_string() {
        s["block_hash"] = tx["blockhash"].clone();
    }
    s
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
    json!({"txid": tx["txid"], "vout": vout, "status": status_of(tx, height)})
}

/// Script hashes whose `/utxo` lookup answers 503 on the explorer of the node at
/// a port: a lookup that fails, as an explorer briefly away answers.
fn failing_lookups() -> &'static std::sync::Mutex<BTreeMap<u16, BTreeSet<String>>> {
    static F: std::sync::OnceLock<std::sync::Mutex<BTreeMap<u16, BTreeSet<String>>>> =
        std::sync::OnceLock::new();
    F.get_or_init(Default::default)
}

/// Explorers that lose every transaction handed to them: no answer, and nothing passed on to the
/// node (a sender cannot tell whether it is out).
fn lost_posts() -> &'static std::sync::Mutex<BTreeSet<u16>> {
    static L: std::sync::OnceLock<std::sync::Mutex<BTreeSet<u16>>> = std::sync::OnceLock::new();
    L.get_or_init(Default::default)
}

/// Explorers that answer every transaction with a 400 of their own, passing nothing on.
fn garbled_posts() -> &'static std::sync::Mutex<BTreeSet<u16>> {
    static G: std::sync::OnceLock<std::sync::Mutex<BTreeSet<u16>>> = std::sync::OnceLock::new();
    G.get_or_init(Default::default)
}

/// The kit's own explorer stand-in for a node, by the node's port: what this explorer does not
/// serve (the wallet's scan: block headers, raw transactions, address histories) is passed to it,
/// so the app's own functions see one explorer, as they do in the app.
fn scan_fallbacks() -> &'static std::sync::Mutex<BTreeMap<u16, String>> {
    static F: std::sync::OnceLock<std::sync::Mutex<BTreeMap<u16, String>>> = std::sync::OnceLock::new();
    F.get_or_init(Default::default)
}

fn passed_on(port: u16, path: &str) -> Option<(&'static str, String)> {
    let base = scan_fallbacks().lock().unwrap().get(&port).cloned()?;
    let resp = reqwest::blocking::get(format!("{base}{path}")).ok()?;
    let status = match resp.status().as_u16() {
        200 => "200 OK",
        404 => "404 Not Found",
        400 => "400 Bad Request",
        _ => "500 Internal Server Error",
    };
    Some((status, resp.text().unwrap_or_default()))
}

fn route(port: u16, method: &str, path: &str, body: &str) -> (&'static str, String) {
    let parts: Vec<&str> = path.trim_start_matches('/').split('/').collect();
    if method == "POST" && parts == ["tx"] && lost_posts().lock().unwrap().contains(&port) {
        return ("503 Service Unavailable", String::new());
    }
    // An explorer that could not read the node's reply: a 400 of its own, nothing passed on.
    if method == "POST" && parts == ["tx"] && garbled_posts().lock().unwrap().contains(&port) {
        return ("400 Bad Request", "wrong sendrawtransaction response id 7, expected 8".to_string());
    }
    if let ("GET", ["scripthash", hash, "utxo"]) = (method, parts.as_slice()) {
        let failing = failing_lookups().lock().unwrap();
        if failing.get(&port).is_some_and(|f| f.contains(*hash)) {
            return ("503 Service Unavailable", String::new());
        }
    }
    match (method, parts.as_slice()) {
        ("GET", ["delegation", controller]) => {
            if controller.len() != 66
                || !(controller.starts_with("02") || controller.starts_with("03"))
                || !controller.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
            {
                return (
                    "400 Bad Request",
                    json!({"error": "controller must be a 66-character compressed public key in hex"}).to_string(),
                );
            }
            let (Ok(before), Ok(map), Ok(after)) = (
                try_rpc(port, "getblockchaininfo", json!([])),
                try_rpc(port, "getdelegationinfo", json!([])),
                try_rpc(port, "getblockchaininfo", json!([])),
            ) else {
                return ("502 Bad Gateway", json!({"error": "node unreachable"}).to_string());
            };
            if before["bestblockhash"] != after["bestblockhash"] {
                return (
                    "502 Bad Gateway",
                    json!({"error": "tip moved while reading delegation map"}).to_string(),
                );
            }
            let body = json!({
                "controller": controller,
                "signer": map.get(*controller).and_then(|v| v.as_str()),
                "tip": {
                    "height": after["blocks"],
                    "hash": after["bestblockhash"],
                },
                "age_s": 0,
            });
            ("200 OK", body.to_string())
        }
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
        // A transaction with each input's prevout (its script), and its status: what a waiting
        // record's reading needs (its expiry from its statement; whether it moves a record).
        ("GET", ["tx", txid]) => {
            let txs = chain_txs(port);
            let Some((tx, h)) = txs.iter().find(|(t, _)| t["txid"].as_str() == Some(txid)) else {
                return ("404 Not Found", String::new());
            };
            let mut e = esplora_tx(tx, *h);
            let vin: Vec<Json> = tx["vin"]
                .as_array()
                .unwrap()
                .iter()
                .map(|i| {
                    let prev = txs.iter().find_map(|(p, _)| {
                        (p["txid"] == i["txid"]).then(|| {
                            p["vout"].as_array().unwrap().iter().find(|o| o["n"] == i["vout"]).cloned()
                        })?
                    });
                    json!({
                        "txid": i["txid"],
                        "vout": i["vout"],
                        "prevout": prev.map(|o| json!({"scriptpubkey": o["scriptPubKey"]["hex"]})),
                    })
                })
                .collect();
            e["vin"] = Json::Array(vin);
            ("200 OK", e.to_string())
        }
        // As the real explorer answers it: "unconfirmed" for a transaction it does not hold.
        ("GET", ["tx", txid, "status"]) => {
            let found = chain_txs(port).into_iter().find(|(t, _)| t["txid"].as_str() == Some(txid));
            let s = match &found {
                Some((t, h)) => status_of(t, *h),
                None => status(None),
            };
            ("200 OK", s.to_string())
        }
        ("GET", ["tx", txid, "outspend", vout]) => {
            let vout: u32 = vout.parse().unwrap();
            let spender = chain_txs(port).into_iter().find(|(tx, _)| {
                tx["vin"].as_array().unwrap().iter().any(|i| {
                    i["txid"].as_str() == Some(txid) && i["vout"].as_u64() == Some(vout as u64)
                })
            });
            match spender {
                Some((tx, _)) => ("200 OK", json!({"spent": true, "txid": tx["txid"]}).to_string()),
                None => ("200 OK", json!({"spent": false}).to_string()),
            }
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
        ("GET", _) => passed_on(port, path).unwrap_or(("404 Not Found", String::new())),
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
        let staker_secret = staking::staker_secret(MNEMONIC).unwrap();
        let staker = staking::public_bytes(&staker_secret);
        // The wallet as the app builds it: its staking key is part of it.
        let mut wollet = ambra_wollet(network);
        register_scripts(&mut wollet);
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
                // A node with the rule has it from block 1 unless told otherwise (die_case).
                statements_from: if node_has_the_rule() { 1 } else { 0 },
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

    /// The coins at the staking address a record can be made from, as the app reads them
    /// (`staking::join_coins`): the wallet's own, explicit, of the Sequence token, spendable now
    /// and confirmed.
    fn key_coins(&self) -> Vec<staking::KeyCoin> {
        // This wallet is handed its transactions rather than scanned, so it holds no heights: each
        // coin's confirmation is read from the explorer, as a scan would give it.
        let coins = self
            .wollet
            .staking_key_coins()
            .unwrap()
            .into_iter()
            .map(|mut c| {
                let (_, mined) = staking::tx_status(&self.esplora, &c.outpoint.txid.to_string()).unwrap();
                c.height = mined.then_some(1);
                c
            })
            .collect();
        staking::join_coins(coins, self.asset())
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

    /// [`Ambra::pset_tx`], an error (a builder that cannot cover the payment) returned.
    fn try_pset_tx(&mut self, builder: TxBuilder) -> Result<Transaction, String> {
        let mut pset = builder.fee_rate(Some(self.pset_rate)).finish(&self.wollet).map_err(|e| format!("{e:?}"))?;
        self.signer.sign(&mut pset).map_err(|e| format!("{e:?}"))?;
        self.wollet.finalize(&mut pset).map_err(|e| format!("{e:?}"))
    }

    /// A join's payment as the app builds it: from the fewest confirmed, explicit tSEQ coins that
    /// cover it (`staking::payment_utxos`, `staking::pay_from_fewest`).
    fn pay_as_the_app(&mut self, atoms: u64) -> Transaction {
        let funds = staking::payment_utxos(&self.wollet, self.asset()).unwrap();
        let staker = self.staker.clone();
        let network = self.chain.network;
        let least_fee = self.fee.atoms(staking::LEAST_PAYMENT_VB);
        staking::pay_from_fewest(&funds.candidates, funds.short_because(atoms), atoms, least_fee, |picked| {
            self.try_pset_tx(staking::add_delegation_authorization(TxBuilder::new(network), &staker, atoms).set_wallet_utxos(picked))
                .map_err(|e| anyhow::anyhow!(e))
        })
        .unwrap()
    }

    /// [`Ambra::pay_as_the_app`], its refusal returned.
    fn try_pay_as_the_app(&mut self, atoms: u64) -> Result<Transaction, String> {
        let funds = staking::payment_utxos(&self.wollet, self.asset()).unwrap();
        let staker = self.staker.clone();
        let network = self.chain.network;
        let least_fee = self.fee.atoms(staking::LEAST_PAYMENT_VB);
        staking::pay_from_fewest(&funds.candidates, funds.short_because(atoms), atoms, least_fee, |picked| {
            self.try_pset_tx(staking::add_delegation_authorization(TxBuilder::new(network), &staker, atoms).set_wallet_utxos(picked))
                .map_err(|e| anyhow::anyhow!(e))
        })
        .map_err(|e| e.to_string())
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
fn key_coins_of(wollet: &Wollet, asset: AssetId) -> Vec<staking::KeyCoin> {
    staking::join_coins(wollet.staking_key_coins().unwrap(), asset)
}

/// Ambra's wallet for this phrase on `network`, built as the app builds it
/// (`ambra_core::build_wollet_on`, with the staking key).
fn ambra_wollet(network: Network) -> Wollet {
    let desc = ambra_core::descriptor_from_mnemonic(MNEMONIC).unwrap();
    let staker = staking::public_bytes(&staking::staker_secret(MNEMONIC).unwrap());
    let wollet = ambra_core::build_wollet_on(network, &desc, &staker.to_hex(), None).unwrap();
    // The kit's check, as the app makes it once the wallet is built.
    wollet.check_staking_key(&SwSigner::new(MNEMONIC, false).unwrap()).unwrap();
    wollet
}

/// The kit's own esplora stand-in (`lwk_wollet/tests/node_esplora.py`), serving what the kit's
/// `EsploraClient` reads in a scan, from the node's RPC: Ambra's wallet scanned as the app scans
/// it, with each transaction at its height, and a transaction the network dropped gone.
struct KitEsplora {
    child: Child,
    url: String,
}

impl KitEsplora {
    fn start(node: &Node) -> KitEsplora {
        let script = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../SWK/lwk_wollet/tests/node_esplora.py");
        assert!(script.exists(), "the kit's esplora stand-in, at {}", script.display());
        let port = free_port();
        let mut child = Command::new("python3")
            .arg("-I")
            .arg(&script)
            .args([node.port.to_string(), port.to_string(), "u".into(), "p".into()])
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .expect("python3");
        let mut line = String::new();
        BufReader::new(child.stdout.take().unwrap()).read_line(&mut line).unwrap();
        assert!(line.starts_with("ready"), "the kit's esplora: {line:?}");
        // What the harness's explorer for this node does not serve, this one does.
        scan_fallbacks().lock().unwrap().insert(node.port, format!("http://127.0.0.1:{port}"));
        KitEsplora { child, url: format!("http://127.0.0.1:{port}") }
    }

    /// A wallet built afresh and scanned in full, as the app does at each opening.
    fn scanned(&self, network: Network) -> Wollet {
        let mut wollet = ambra_wollet(network);
        let mut client = EsploraClient::new(&self.url, network).unwrap();
        if let Some(update) = client.full_scan(&wollet).unwrap() {
            wollet.apply_update(update).unwrap();
        }
        wollet
    }
}

impl Drop for KitEsplora {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// The wallet's spendable coins at its descriptor's addresses (not at the staking address).
fn descriptor_coins(wollet: &Wollet) -> Vec<OutPoint> {
    wollet
        .spendable_utxos()
        .unwrap()
        .into_iter()
        .filter(|u| !wollet.is_staking_key_script(&u.script_pubkey))
        .map(|u| u.outpoint)
        .collect()
}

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
    // What its review shows: no coin at the staking address that makes a membership, so a payment.
    let shape = staking::plan_join(&ambra.key_coins(), &ambra.fee);
    assert_eq!((shape.coin.as_ref(), shape.payment), (None, paid), "a join with a payment");
    let tip = node.tip();
    let (record, expiry) = staking::join_with_signed(
        &ambra.chain,
        &ambra.esplora,
        &pay,
        &ambra.staker_secret,
        pool,
        &ambra.fee,
        &shape,
    )
    .unwrap();
    assert_eq!(expiry, Some(tip + RECORD_STATEMENT_EXPIRY_BLOCKS), "the note keeps the record's own expiry");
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
    ambra.applied(&tx);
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
    let (create_raw, _) = staking::build_join_record(
        &ambra.chain,
        &coin,
        &ambra.staker_secret,
        &pool_p,
        node.tip(),
        &ambra.fee,
        &staking::plan_join(&[coin.clone()], &ambra.fee),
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
    // key, which is the wallet's own, so both histories hold it.
    assert_eq!(
        staking::records_in_wallet_history(&ambra.wollet, &staker).unwrap().len(),
        1,
        "the record is in the wallet's own history"
    );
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
    // The move is found by probing its signer, and without the hint too: the
    // spent join the histories hold is followed to the move that spent it.
    let found = ambra.find(&[&pool_q]).unwrap();
    assert_eq!(found.txid, moved.to_string());
    assert_eq!(ambra.find(&[]).map(|r| r.txid), Some(moved.to_string()));

    // --- Leave ---------------------------------------------------------------
    let (left, _) = spend(&node, &ambra, &producer, None, "leave");
    assert_eq!(node.delegation_of(&staker), None);
    assert!(ambra.find(&[&pool_p, &pool_q]).is_none());
    let _ = left;

    // --- A join from a coin already at the staking address -------------------
    assert!(ambra.key_coins().is_empty(), "no coin at the staking address");
    assert!(staking::plan_join(&ambra.key_coins(), &ambra.fee).coin.is_none(), "a join starts with a payment");
    let pay = ambra.pay_for_join(&node);
    staking::broadcast(&ambra.esplora, &hex_of(&pay)).unwrap();
    assert!(node.produce(&producer).contains(&pay.txid()));
    ambra.applied(&pay);
    let coins = ambra.key_coins();
    assert_eq!(coins.len(), 1);
    assert_eq!(coins[0].txid, pay.txid());
    let shape = staking::plan_join(&coins, &ambra.fee);
    assert_eq!(shape.coin.as_ref(), Some(&coins[0]), "the review names the coin; no payment");
    assert_eq!(shape.payment, 0);
    // Ambra's record from that coin, and the same without its statement.
    let (create_raw, _) = staking::build_join_record(
        &ambra.chain,
        &coins[0],
        &ambra.staker_secret,
        &pool_p,
        node.tip(),
        &ambra.fee,
        &shape,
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
    let (from_coin, _) = staking::join_from_coin(
        &ambra.chain,
        &ambra.esplora,
        &ambra.staker_secret,
        &pool_p,
        &ambra.fee,
        &shape,
    )
    .unwrap();
    let from_coin = Txid::from_str(&from_coin).unwrap();
    assert!(node.produce(&producer).contains(&from_coin));
    assert_eq!(node.delegation_of(&staker), Some(pool_p.to_hex()));
    println!(
        "payment {} alone in block {}, join made from its coin {from_coin} in block {}",
        pay.txid(),
        node.tip() - 1,
        node.tip()
    );
    assert_eq!(ambra.find(&[]).unwrap().txid, from_coin.to_string());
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

/// What the wallet reads of its pool state now (`read_staking`), as the app reads it.
fn read_state(ambra: &Ambra, probes: &[&[u8]]) -> staking::StakingRead {
    let history = staking::records_in_wallet_history(&ambra.wollet, &ambra.staker).unwrap();
    staking::read_staking(&ambra.esplora, &ambra.staker, None, history, probes.iter().map(|p| p.to_hex()).collect())
        .unwrap()
}

/// A join sent and held out of blocks: its payment mined, its record kept out of the next blocks
/// (as a record paying too little would be). Returns (payment, record txid, record tx, expiry).
fn join_held_back(node: &Node, ambra: &mut Ambra, producer: &str, pool: &[u8]) -> (Transaction, String, Transaction, u32) {
    let pay = ambra.pay_for_join(node);
    let shape = staking::plan_join(&ambra.key_coins(), &ambra.fee);
    let tip = node.tip();
    let (record, expiry) = staking::join_with_signed(
        &ambra.chain,
        &ambra.esplora,
        &pay,
        &ambra.staker_secret,
        pool,
        &ambra.fee,
        &shape,
    )
    .unwrap();
    let expiry = expiry.expect("the record carries its statement");
    assert_eq!(expiry, tip + ambra.chain.statement_blocks);
    ambra.applied(&pay);
    let record_tx = decode(node.rpc("getrawtransaction", json!([record])).as_str().unwrap());
    assert_signed_record(&record_tx, ambra, expiry);
    node.rpc("prioritisetransaction", json!([record, 0, -100_000_000]));
    assert!(node.produce(producer).contains(&pay.txid()));
    (pay, record, record_tx, expiry)
}

/// On a node with the rule: a join whose record was not mined before its statement expired
/// waits, read as waiting with its own expiry; the node drops it at the expiry and a block refuses
/// it; the wallet then reads "in no pool", the explorer no longer knows the record (the note's
/// check), and the payment's coin is in the balance of a wallet scanned afresh; the join is
/// made again from that same coin with one transaction. Statements here last two blocks rather
/// than 144.
#[test]
fn a_dropped_join_is_made_again_from_its_coin() {
    if !node_has_the_rule() {
        println!("SKIPPED: this sequentiad does not read statements, so none expires");
        return;
    }
    let (producer_sk, producer_pub) = random_key();
    let producer = wif(&producer_sk);
    let mut node = Node::start("ambra_stake_records_expiry", chain_args(&producer_pub, &[]));
    let mut ambra = Ambra::new(&node, 1, String::new());
    ambra.chain.statement_blocks = 2;
    fund(&mut node, &mut ambra, &producer);
    bond(&node, &mut ambra, &producer);
    let esplora = KitEsplora::start(&node);
    let staker = ambra.staker.clone();
    let (_, pool_p) = random_key();

    let (pay, record, record_tx, expiry) = join_held_back(&node, &mut ambra, &producer, &pool_p);
    let read = read_state(&ambra, &[&pool_p]);
    let waiting = read.waiting.as_ref().expect("read as waiting");
    assert!(read.live.is_none());
    assert_eq!((waiting.txid.as_str(), waiting.expiry, waiting.moves), (record.as_str(), Some(expiry), false));
    assert_eq!(staking::tx_status(&ambra.esplora, &record).unwrap(), (true, false), "known, not mined");
    let held = esplora.scanned(ambra.chain.network);
    assert!(key_coins_of(&held, ambra.asset()).is_empty(), "the waiting record spends the coin");
    println!("record {record} waits (statement to {expiry}) at block {}", node.tip());

    let second = node.produce(&producer);
    assert!(!second.iter().any(|t| t.to_string() == record));
    assert_eq!(node.tip(), expiry, "the next block is past the statement's expiry");
    let mempool = node.rpc("getrawmempool", json!([]));
    assert!(
        !mempool.as_array().unwrap().iter().any(|t| t.as_str() == Some(&record)),
        "the node dropped the expired record: {mempool}"
    );
    assert_eq!(node.delegation_of(&staker), None);
    refused_everywhere(
        &node,
        &producer,
        &record_tx,
        &[],
        "the join's record sent again after its statement expired",
        EXPIRED,
        EXPIRED,
    );
    // Read, not remembered: in no pool; the note's record unknown to the explorer (dropped).
    let read = read_state(&ambra, &[&pool_p]);
    assert!(read.live.is_none() && read.waiting.is_none(), "in no pool");
    assert_eq!(staking::tx_status(&ambra.esplora, &record).unwrap(), (false, false), "dropped");
    // The coin it spent reads unspent again: what ends the note where records do not expire.
    let spent = record_tx.input[0].previous_output;
    assert_eq!(staking::coin_spender(&ambra.esplora, &spent.txid.to_string(), spent.vout).unwrap(), None);
    // The payment's coin is back in the balance of a wallet scanned afresh.
    let after = esplora.scanned(ambra.chain.network);
    let coins = key_coins_of(&after, ambra.asset());
    let key_spk = lwk_wollet::sequentia_delegation::p2wpkh_script_pubkey(&staker);
    let paid = pay.output.iter().find(|o| o.script_pubkey == key_spk).unwrap().value.explicit().unwrap();
    assert_eq!(coins.iter().map(|c| (c.txid, c.value)).collect::<Vec<_>>(), vec![(pay.txid(), paid)]);
    assert!(
        after.spendable_utxos().unwrap().iter().any(|u| u.outpoint.txid == pay.txid()),
        "counted in the balance"
    );
    println!("record dropped at block {}; its coin {}:{} is in the balance", node.tip(), coins[0].txid, coins[0].vout);

    // Made again from the same coin, with one transaction.
    let shape = staking::plan_join(&coins, &ambra.fee);
    assert_eq!(shape.coin.as_ref(), Some(&coins[0]));
    assert_eq!(shape.payment, 0, "no second payment");
    let mempool_before = node.rpc("getrawmempool", json!([])).as_array().unwrap().len();
    let tip = node.tip();
    let (again, again_expiry) = staking::join_from_coin(
        &ambra.chain,
        &ambra.esplora,
        &ambra.staker_secret,
        &pool_p,
        &ambra.fee,
        &shape,
    )
    .unwrap();
    assert_eq!(again_expiry, Some(tip + 2));
    assert_eq!(
        node.rpc("getrawmempool", json!([])).as_array().unwrap().len(),
        mempool_before + 1,
        "one transaction"
    );
    let again_tx = decode(node.rpc("getrawtransaction", json!([again])).as_str().unwrap());
    assert_eq!(again_tx.input[0].previous_output, OutPoint::new(coins[0].txid, coins[0].vout), "the same coin");
    assert_signed_record(&again_tx, &ambra, tip + 2);
    assert!(node.produce(&producer).iter().any(|t| t.to_string() == again));
    assert_eq!(node.delegation_of(&staker), Some(pool_p.to_hex()));
    let read = read_state(&ambra, &[&pool_p]);
    assert_eq!(read.live.map(|r| r.txid), Some(again.clone()));
    println!("join made again from the coin by {again} in block {}", node.tip());
}

/// Where the rule is not active (a node with its height far off, or one without it): a join's
/// record held out of blocks past its statement's expiry is not dropped. The wallet reads it as
/// waiting, with its expiry, and the explorer still knows it; no time is promised for it (the app
/// shows one only where the rule binds); it is mined once a producer takes it.
#[test]
fn a_join_waits_where_the_rule_is_off() {
    let (producer_sk, producer_pub) = random_key();
    let producer = wif(&producer_sk);
    let extra = if node_has_the_rule() { vec!["-posstakeauthheight=1000".to_string()] } else { vec![] };
    let mut node = Node::start("ambra_stake_records_waits", chain_args(&producer_pub, &extra));
    let mut ambra = Ambra::new(&node, 1, String::new());
    ambra.chain.statement_blocks = 2;
    fund(&mut node, &mut ambra, &producer);
    bond(&node, &mut ambra, &producer);
    let staker = ambra.staker.clone();
    let (_, pool_p) = random_key();

    let (_, record, _, expiry) = join_held_back(&node, &mut ambra, &producer, &pool_p);
    for _ in 0..3 {
        let block = node.produce(&producer);
        assert!(!block.iter().any(|t| t.to_string() == record));
    }
    assert!(node.tip() > expiry, "past its statement's expiry");
    let read = read_state(&ambra, &[&pool_p]);
    assert!(read.live.is_none());
    assert_eq!(read.waiting.as_ref().map(|w| (w.txid.as_str(), w.expiry)), Some((record.as_str(), Some(expiry))));
    assert_eq!(staking::tx_status(&ambra.esplora, &record).unwrap(), (true, false), "still known");
    let record_tx = decode(node.rpc("getrawtransaction", json!([record])).as_str().unwrap());
    let spent = record_tx.input[0].previous_output;
    assert_eq!(
        staking::coin_spender(&ambra.esplora, &spent.txid.to_string(), spent.vout).unwrap(),
        Some(record.clone()),
        "its coin is spent by the record: the note keeps guarding"
    );
    println!("record {record} still waits at block {}, past its expiry {expiry}", node.tip());
    node.rpc("prioritisetransaction", json!([record, 0, 100_000_000]));
    assert!(node.produce(&producer).iter().any(|t| t.to_string() == record));
    assert_eq!(node.delegation_of(&staker), Some(pool_p.to_hex()));
    println!("then mined in block {}", node.tip());
}

/// Two wallets with the same phrase join at once, each from its own reading made before
/// either sent; a node with the rule (statements last two blocks here). A key holds at most one
/// record on the chain, so one membership results. Twice: both devices reading the same wallet (they
/// build the same payment, byte for byte, so it goes out once, and the second record, conflicting
/// with the first, is refused at once in plain words), then the second device's payment spending
/// another coin (its payment goes out; its record is refused at once, or waits and is dropped at
/// its expiry). Either way what the second device paid stays the wallet's, and nothing but fees is
/// spent.
#[test]
fn two_wallets_with_one_phrase_join_at_once() {
    if !node_has_the_rule() {
        println!("SKIPPED: without the rule a second record is never dropped ");
        return;
    }
    let (producer_sk, producer_pub) = random_key();
    let producer = wif(&producer_sk);
    let mut node = Node::start("ambra_stake_records_two", chain_args(&producer_pub, &[]));
    let mut a = Ambra::new(&node, 1, String::new());
    a.chain.statement_blocks = 2;
    fund(&mut node, &mut a, &producer);
    let mut b = Ambra::new(&node, 1, a.esplora.clone());
    b.chain.statement_blocks = 2;
    bond(&node, &mut a, &producer);
    let esplora = KitEsplora::start(&node);
    let (_, pool_p) = random_key();
    let (_, pool_q) = random_key();
    for other_coin in [false, true] {
        join_at_once(&node, &producer, &mut a, &mut b, &esplora, &pool_p, &pool_q, other_coin);
        spend(&node, &a, &producer, None, "leave");
        assert_eq!(node.delegation_of(&a.staker), None);
    }
}

#[allow(clippy::too_many_arguments)]
fn join_at_once(
    node: &Node,
    producer: &str,
    a: &mut Ambra,
    b: &mut Ambra,
    esplora: &KitEsplora,
    pool_p: &[u8],
    pool_q: &[u8],
    other_coin: bool,
) {
    let staker = a.staker.clone();
    if other_coin {
        // A second coin to pay from: the wallet pays itself 10 tSEQ.
        a.wollet = esplora.scanned(a.chain.network);
        let addr = a.wollet.address(Some(5)).unwrap().address().to_unconfidential();
        let split = a.pset_tx(TxBuilder::new(a.chain.network).add_explicit_recipient(&addr, 10 * COIN, a.asset()).unwrap());
        let id = node.send(&hex_of(&split));
        assert!(node.produce(producer).contains(&id));
    }
    // Each device as it stands: scanned now; both read "in no pool".
    a.wollet = esplora.scanned(a.chain.network);
    b.wollet = esplora.scanned(b.chain.network);
    let asset = a.asset();
    let before = a.wollet.balance().unwrap().get(&asset).copied().unwrap_or(0);
    assert!(read_state(a, &[pool_p, pool_q]).waiting.is_none() && read_state(b, &[pool_p, pool_q]).waiting.is_none());
    let shape_a = staking::plan_join(&a.key_coins(), &a.fee);
    let shape_b = staking::plan_join(&b.key_coins(), &b.fee);
    let (pay_a, pay_b) = if other_coin {
        // The devices' payments spend different coins (the kit's builder spends every coin of the
        // asset it is given, so each is given one).
        let coins: Vec<OutPoint> = b
            .wollet
            .spendable_utxos()
            .unwrap()
            .into_iter()
            .filter(|u| u.unblinded.asset == asset && !b.wollet.is_staking_key_script(&u.script_pubkey))
            .filter(|u| u.unblinded.value > COIN)
            .map(|u| u.outpoint)
            .take(2)
            .collect();
        assert_eq!(coins.len(), 2, "two coins to pay from");
        let pay = |w: &mut Ambra, coin: OutPoint| {
            let atoms = w.join_payment(node);
            let staker = w.staker.clone();
            w.pset_tx(staking::add_delegation_authorization(TxBuilder::new(w.chain.network), &staker, atoms).set_wallet_utxos(vec![coin]))
        };
        (pay(a, coins[0]), pay(b, coins[1]))
    } else {
        (a.pay_for_join(node), b.pay_for_join(node))
    };
    let same_coin = pay_a.input.iter().any(|i| pay_b.input.iter().any(|j| j.previous_output == i.previous_output));
    assert_eq!(same_coin, !other_coin);
    // Reading the same wallet, the two devices build the same payment, byte for byte.
    let identical = pay_a.txid() == pay_b.txid();
    println!("[other coin {other_coin}] the payments are {}", if identical { "one and the same transaction" } else { "different" });
    let (record_a, _) = staking::join_with_signed(&a.chain, &a.esplora, &pay_a, &a.staker_secret, pool_p, &a.fee, &shape_a)
        .expect("the first device's join goes out");
    let sent_b = staking::join_with_signed(&b.chain, &b.esplora, &pay_b, &b.staker_secret, pool_q, &b.fee, &shape_b);
    let mut ids = vec![pay_a.txid().to_string(), pay_b.txid().to_string(), record_a.clone()];
    match &sent_b {
        Ok((record_b, _)) => {
            println!("[other coin {other_coin}] second device: payment {} and record {record_b} accepted; one waits", pay_b.txid());
            ids.push(record_b.clone());
        }
        Err(e) => {
            let words = e.to_string();
            println!("[other coin {other_coin}] second device refused: {words}");
            if same_coin && !identical {
                assert!(node.try_rpc_tx(&pay_b.txid().to_string()).is_none(), "it sent nothing");
                assert_eq!(words, format!("{REFUSAL_MARK}{}", staking::EARLIER_WAITS), "a conflict, said as one");
            } else {
                // Its payment is out (the first device's, when identical); its record conflicts with
                // the first's and is refused at once: the node holds an earlier step on these coins.
                assert_eq!(words, format!("{REFUSAL_MARK}{}", staking::EARLIER_WAITS), "said in plain words");
            }
        }
    }
    // Mine past every expiry: one membership, never two, nothing left waiting.
    for _ in 0..4 {
        node.produce(producer);
    }
    let member = node.delegation_of(&staker).expect("one membership");
    assert!([pool_p.to_hex(), pool_q.to_hex()].contains(&member));
    assert!(node.rpc("getrawmempool", json!([])).as_array().unwrap().is_empty(), "nothing waits");
    let a_now = esplora.scanned(a.chain.network);
    let read = staking::read_staking(
        &a.esplora,
        &staker,
        None,
        staking::records_in_wallet_history(&a_now, &staker).unwrap(),
        vec![pool_p.to_hex(), pool_q.to_hex()],
    )
    .unwrap();
    assert_eq!(read.live.as_ref().map(|r| r.signer.clone()), Some(member.clone()));
    assert!(read.waiting.is_none());
    // What the other device paid and did not use is in the balance; only fees were spent.
    let kept = read.live.as_ref().unwrap().value;
    let after = a_now.balance().unwrap().get(&asset).copied().unwrap_or(0);
    ids.sort();
    ids.dedup();
    let fees = node_fees_of(node, &ids);
    println!("[other coin {other_coin}] one membership with {member} ({kept} kept); balance {before} -> {after}; fees {fees}");
    assert_eq!(after + kept + fees, before, "nothing lost but fees");
    a.wollet = a_now;
}

/// The fees the mined transactions among `txids` paid (a transaction not mined paid none).
fn node_fees_of(node: &Node, txids: &[String]) -> u64 {
    txids
        .iter()
        .filter_map(|t| node.try_rpc_tx(t))
        .filter(|tx| tx["blockhash"].is_string())
        .map(|tx| {
            tx["vout"]
                .as_array()
                .unwrap()
                .iter()
                .filter(|o| o["scriptPubKey"]["hex"].as_str() == Some(""))
                .filter_map(|o| atoms(&o["value"]))
                .sum::<u64>()
        })
        .sum()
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
    // The short twin is this test's own transaction, re-signed: its one DER signature, in the
    // witness, is a byte longer or shorter (the statement's is a fixed 64-byte Schnorr signature),
    // so its size may differ by one vbyte; two is allowed.
    assert!(short_v.abs_diff(v) <= 2, "the test's re-signed twin is {short_v} vB against {v}: more than its signatures' play");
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

/// Every coin at the staking address is an ordinary coin of the wallet. Three kinds: the coin
/// of an unfinished join (a web wallet's join of this phrase, interrupted between its payment and
/// its record), a payout (the fees of blocks the key produced, once mature), and a stranger's
/// payment. A wallet built as the app builds it and scanned as the app scans counts each in its
/// balance, and an ordinary send of everything spends each; the stake is never selected. Before
/// that, the unfinished join's coin is what a join's review names, and wholly: no change.
#[test]
fn coins_at_the_staking_key_are_the_wallets() {
    let staker_sk = staking::staker_secret(MNEMONIC).unwrap();
    let staker = staking::public_bytes(&staker_sk);
    // The wallet's own staking key produces the blocks, so their fees pay it.
    let mut node = Node::start("ambra_key_coins_f2", chain_args(&staker, &[]));
    let mut ambra = Ambra::new(&node, 1, String::new());
    let key_spk = lwk_wollet::sequentia_delegation::p2wpkh_script_pubkey(&staker);
    let asset = ambra.asset();
    let stranger = 100_500u64;
    let producer = wif(&staker_sk);
    fund_with(&mut node, &mut ambra, &producer, vec![explicit(asset, stranger, key_spk.clone())]);
    // The kit's builder spends every coin of the asset it is given: the bond is given the
    // descriptor's, so the stranger's coin stays at the staking address for what follows.
    let bond_tx = {
        let s = ambra.staker.clone();
        let mine = descriptor_coins(&ambra.wollet);
        ambra.pset_tx(TxBuilder::new(ambra.chain.network).add_stake_output(&s, UNBONDING, 50 * COIN).set_wallet_utxos(mine))
    };
    let bond_id = node.send(&hex_of(&bond_tx));
    assert!(node.produce(&producer).contains(&bond_id));
    ambra.applied(&bond_tx);
    let (_, pool_q) = random_key();

    // A web wallet's join of this phrase, interrupted between its two broadcasts.
    let web = web_wallet_join_coin(&ambra, &pool_q);
    // Paid from the descriptor's coins, as the web wallet's page then did (it held no key coins).
    let mine = descriptor_coins(&ambra.wollet);
    let pay = ambra.pset_tx(TxBuilder::new(ambra.chain.network).add_record_authorization(&staker, web).set_wallet_utxos(mine));
    staking::broadcast(&ambra.esplora, &hex_of(&pay)).unwrap();
    assert!(node.produce(&producer).contains(&pay.txid()));
    // The blocks' fees paid the key; let them mature.
    let maturity = lwk_wollet::staking_key::DEFAULT_COINBASE_MATURITY;
    for _ in 0..maturity {
        node.produce(&producer);
    }
    let esplora = KitEsplora::start(&node);
    let wallet = esplora.scanned(ambra.chain.network);
    let at_key = wallet.staking_key_coins().unwrap();
    let rewards: Vec<_> = at_key.iter().filter(|c| c.coinbase && c.spendable && c.value > 0).collect();
    let stranger_coin = at_key.iter().find(|c| !c.coinbase && c.value == stranger).expect("the stranger's payment");
    let join_coin = at_key.iter().find(|c| c.outpoint.txid == pay.txid()).expect("the unfinished join's coin");
    assert!(!rewards.is_empty(), "the blocks' fees pay the producing key, and are mature");
    let reward = rewards[0];
    println!(
        "coins at the staking key: a stranger's {} at {}, the unfinished join's {} at {}, {} payouts (first {} at {})",
        stranger_coin.value, stranger_coin.outpoint, join_coin.value, join_coin.outpoint, rewards.len(), reward.value, reward.outpoint
    );
    // Counted in the balance.
    let spendable = wallet.spendable_utxos().unwrap();
    for c in [stranger_coin, join_coin, reward] {
        assert!(spendable.iter().any(|u| u.outpoint == c.outpoint), "{} is in the balance", c.outpoint);
    }
    let balance = wallet.balance().unwrap().get(&asset).copied().unwrap_or(0);
    assert_eq!(balance, spendable.iter().filter(|u| u.unblinded.asset == asset).map(|u| u.unblinded.value).sum::<u64>());
    // A join's review names the unfinished join's coin (the smallest that makes a membership;
    // the others are not large enough or are larger), wholly: the web wallet's amount.
    let coins = key_coins_of(&wallet, asset);
    let shape = staking::plan_join(&coins, &ambra.fee);
    println!("a join's review now: coin {:?}, kept {}", shape.coin.as_ref().map(|c| c.value), shape.record);

    // An ordinary send of everything spends each of them; the stake is not selected.
    ambra.wollet = wallet;
    let dest = ambra.address_spk(14);
    let dest_addr = lwk_wollet::elements::Address::from_script(&dest, None, ambra.chain.network.address_params()).unwrap();
    let send = ambra.pset_tx(TxBuilder::new(ambra.chain.network).drain_lbtc_wallet().drain_lbtc_to(dest_addr));
    let spent: Vec<OutPoint> = send.input.iter().map(|i| i.previous_output).collect();
    for c in [stranger_coin, join_coin, reward] {
        assert!(spent.contains(&c.outpoint), "the ordinary send spends {}", c.outpoint);
    }
    assert!(!spent.iter().any(|o| o.txid == bond_tx.txid()), "the stake is never selected");
    let id = node.send(&hex_of(&send));
    assert!(node.produce(&producer).contains(&id));
    let after = esplora.scanned(ambra.chain.network);
    assert!(key_coins_of(&after, asset).iter().all(|c| ![stranger_coin.outpoint, join_coin.outpoint, reward.outpoint]
        .contains(&OutPoint::new(c.txid, c.vout))));
    println!("ordinary send {id} spent the three ({} inputs) and was mined in block {}", spent.len(), node.tip());
}

/// Another wallet's unconfirmed payment sits at the staking address (an amount a join could take)
/// and at the wallet's ordinary address. A join uses neither: the record is not made from that
/// coin, and the join's payment spends only confirmed, explicit tSEQ coins
/// (`staking::payment_utxos`), though the kit's builder, left to itself, would take it. The join's
/// record is mined whatever becomes of that payment.
#[test]
fn a_strangers_payment_is_never_under_a_join() {
    let (producer_sk, producer_pub) = random_key();
    let producer = wif(&producer_sk);
    let mut node = Node::start("ambra_stranger_payment", chain_args(&producer_pub, &[]));
    let mut ambra = Ambra::new(&node, 1, String::new());
    let asset = ambra.asset();
    let (stranger_sk, stranger_pub) = random_key();
    let stranger_spk = lwk_wollet::sequentia_delegation::p2wpkh_script_pubkey(&stranger_pub);
    let stranger_fund = 300 * COIN;
    let stranger_gift = 250 * COIN;
    fund_with(&mut node, &mut ambra, &producer, vec![explicit(asset, stranger_fund, stranger_spk.clone())]);
    bond(&node, &mut ambra, &producer);
    let esplora = KitEsplora::start(&node);
    let staker = ambra.staker.clone();
    let key_spk = lwk_wollet::sequentia_delegation::p2wpkh_script_pubkey(&staker);
    let (_, pool_p) = random_key();
    // The stranger's coin, from the funding transaction.
    let funding = chain_txs_of(&node).into_iter().find(|tx| tx.output.iter().any(|o| o.script_pubkey == stranger_spk)).unwrap();
    let vout = funding.output.iter().position(|o| o.script_pubkey == stranger_spk).unwrap() as u32;
    let stranger_pays = |outputs: Vec<TxOut>| {
        let mut tx = Transaction {
            version: 2,
            lock_time: LockTime::ZERO,
            input: vec![TxIn {
                previous_output: OutPoint::new(funding.txid(), vout),
                is_pegin: false,
                script_sig: Script::new(),
                sequence: Sequence::from_consensus(0xffff_fffd),
                asset_issuance: Default::default(),
                witness: TxInWitness::default(),
            }],
            output: outputs,
        };
        sign_key_coin_input(&mut tx, 0, stranger_fund, &stranger_sk).unwrap();
        tx
    };
    let in_range = staking::pool_costs(&ambra.fee).least_join_coin() + 10_000;
    let gift = stranger_pays(vec![
        explicit(asset, in_range, key_spk.clone()),
        // Larger than any confirmed tSEQ coin of the wallet's own (200 tSEQ), so a largest-first
        // unrestricted builder picks this unconfirmed coin first.
        explicit(asset, stranger_gift, ambra.address_spk(2)),
        explicit(asset, stranger_fund - stranger_gift - in_range - 10_000, stranger_spk.clone()),
        TxOut::new_fee(10_000, asset),
    ]);
    let gift_id = node.send(&hex_of(&gift));
    println!("a stranger's payment {gift_id}, unconfirmed and replaceable: {in_range} to the staking address, 250 tSEQ to the wallet");

    // The wallet as the app reads it: scanned now. The stranger's coins are in its balance.
    ambra.wollet = esplora.scanned(ambra.chain.network);
    assert!(ambra.wollet.spendable_utxos().unwrap().iter().any(|u| u.outpoint.txid == gift_id), "counted");
    let shape = staking::plan_join(&key_coins_of(&ambra.wollet, asset), &ambra.fee);
    assert!(shape.coin.is_none(), "the record is not made from the stranger's coin: a payment");
    let allowed = staking::payment_utxos(&ambra.wollet, asset).unwrap().candidates;
    assert!(!allowed.iter().any(|(o, _)| o.txid == gift_id), "the payment may spend none of the stranger's coins");
    // Left to itself, the kit's builder would take them.
    let free = ambra.pset_tx(staking::add_delegation_authorization(TxBuilder::new(ambra.chain.network), &staker, shape.payment));
    assert!(free.input.iter().any(|i| i.previous_output.txid == gift_id), "the case is real: an unrestricted payment takes them");
    let pay = ambra.pay_as_the_app(shape.payment);
    assert!(!pay.input.iter().any(|i| i.previous_output.txid == gift_id));
    let (record, _) =
        staking::join_with_signed(&ambra.chain, &ambra.esplora, &pay, &ambra.staker_secret, &pool_p, &ambra.fee, &shape).unwrap();
    // Whatever becomes of the other wallet's payment, the join's record is mined.
    let replaced = stranger_pays(vec![explicit(asset, stranger_fund - 50_000, stranger_spk.clone()), TxOut::new_fee(50_000, asset)]);
    let replaced_id = node.send(&hex_of(&replaced));
    let mempool = node.rpc("getrawmempool", json!([]));
    assert!(mempool.as_array().unwrap().iter().any(|t| t.as_str() == Some(record.as_str())), "the record stays: {mempool}");
    let block = node.produce(&producer);
    assert!(block.iter().any(|t| t.to_string() == record) && block.contains(&replaced_id));
    assert_eq!(node.delegation_of(&staker), Some(pool_p.to_hex()));
    println!("the stranger replaced its payment by {replaced_id}; the join's record {record} stayed and was mined in block {}", node.tip());
}

/// A wallet holding another asset joins: its payment spends only confirmed, explicit tSEQ coins,
/// the fewest that cover it, so the other asset's coins are untouched and no output of the payment
/// or the record is blinded; the kit's builder, handed every coin, would have swept them in.
#[test]
fn a_join_leaves_other_assets_alone() {
    let (producer_sk, producer_pub) = random_key();
    let producer = wif(&producer_sk);
    let mut node = Node::start("ambra_other_asset", chain_args(&producer_pub, &[]));
    let mut ambra = Ambra::new(&node, 1, String::new());
    fund(&mut node, &mut ambra, &producer);
    bond(&node, &mut ambra, &producer);
    let esplora = KitEsplora::start(&node);
    let asset = ambra.asset();
    let staker = ambra.staker.clone();
    let (_, pool_p) = random_key();
    // An asset of the wallet's own, issued to its transparent addresses in a coin larger than any
    // tSEQ coin (so a largest-first pick over every asset would reach it first), and tSEQ coins.
    let to = |w: &Wollet, i: u32| w.address(Some(i)).unwrap().address().to_unconfidential();
    let (a3, a4) = (to(&ambra.wollet, 3), to(&ambra.wollet, 4));
    let issue = ambra.pset_tx(TxBuilder::new(ambra.chain.network).issue_asset(100_000_000_000, Some(a3), 1, Some(a4), None).unwrap());
    let issue_id = node.send(&hex_of(&issue));
    assert!(node.produce(&producer).contains(&issue_id));
    ambra.wollet = esplora.scanned(ambra.chain.network);
    let mine = descriptor_coins(&ambra.wollet);
    let split = ambra.pset_tx(
        TxBuilder::new(ambra.chain.network)
            .add_explicit_recipient(&to(&ambra.wollet, 5), COIN, asset)
            .unwrap()
            .add_explicit_recipient(&to(&ambra.wollet, 6), COIN, asset)
            .unwrap()
            .set_wallet_utxos(mine),
    );
    let split_id = node.send(&hex_of(&split));
    assert!(node.produce(&producer).contains(&split_id));
    ambra.wollet = esplora.scanned(ambra.chain.network);
    let others: Vec<OutPoint> =
        ambra.wollet.spendable_utxos().unwrap().iter().filter(|u| u.unblinded.asset != asset).map(|u| u.outpoint).collect();
    assert!(!others.is_empty(), "the wallet holds another asset");
    let shape = staking::plan_join(&key_coins_of(&ambra.wollet, asset), &ambra.fee);
    // Handed every coin, the kit would sweep the other asset in.
    let all: Vec<OutPoint> = ambra.wollet.spendable_utxos().unwrap().iter().map(|u| u.outpoint).collect();
    let swept = ambra.pset_tx(
        staking::add_delegation_authorization(TxBuilder::new(ambra.chain.network), &staker, shape.payment).set_wallet_utxos(all),
    );
    assert!(swept.input.iter().any(|i| others.contains(&i.previous_output)), "the case is real");
    let pay = ambra.pay_as_the_app(shape.payment);
    assert!(!pay.input.iter().any(|i| others.contains(&i.previous_output)), "the other asset's coins are untouched");
    assert!(pay.output.iter().all(|o| o.value.is_explicit() && o.asset.is_explicit()), "no output of the payment is blinded");
    println!(
        "join payment {}: {} input(s) of {} tSEQ coins, {} outputs, none blinded; the other asset's {} coin(s) untouched",
        pay.txid(),
        pay.input.len(),
        staking::payment_utxos(&ambra.wollet, asset).unwrap().candidates.len(),
        pay.output.len(),
        others.len()
    );
    let (record, _) =
        staking::join_with_signed(&ambra.chain, &ambra.esplora, &pay, &ambra.staker_secret, &pool_p, &ambra.fee, &shape).unwrap();
    assert!(node.produce(&producer).iter().any(|t| t.to_string() == record));
    let record_tx = decode(node.rpc("getrawtransaction", json!([record])).as_str().unwrap());
    assert!(record_tx.output.iter().all(|o| o.value.is_explicit() && o.asset.is_explicit()), "no output of the record is blinded");
    assert_eq!(node.delegation_of(&staker), Some(pool_p.to_hex()));
    let after = esplora.scanned(ambra.chain.network);
    for o in &others {
        assert!(after.spendable_utxos().unwrap().iter().any(|u| u.outpoint == *o), "{o} still the wallet's, unspent");
    }
}

/// A wallet whose tSEQ sits in a confirmed confidential coin (as an issuance or a send to its own
/// confidential address leaves it) cannot pay a join, which pays from transparent coins only, and
/// is told so in words that give the way: send it to the usual address first. That send is made as
/// the words say, its outputs are recorded, and once it is in a block the join is made and mined.
#[test]
fn a_join_from_confidential_tseq_says_the_way() {
    let (producer_sk, producer_pub) = random_key();
    let producer = wif(&producer_sk);
    let mut node = Node::start("ambra_confidential_tseq", chain_args(&producer_pub, &[]));
    let mut ambra = Ambra::new(&node, 1, String::new());
    fund(&mut node, &mut ambra, &producer);
    bond(&node, &mut ambra, &producer);
    let esplora = KitEsplora::start(&node);
    let asset = ambra.asset();
    let staker = ambra.staker.clone();
    let (_, pool_p) = random_key();
    // All of the wallet's tSEQ to its own confidential address.
    ambra.wollet = esplora.scanned(ambra.chain.network);
    let blinded_addr = ambra.wollet.address(Some(8)).unwrap().address().clone();
    assert!(blinded_addr.blinding_pubkey.is_some());
    let hide = ambra.pset_tx(TxBuilder::new(ambra.chain.network).drain_lbtc_wallet().drain_lbtc_to(blinded_addr));
    let hide_id = node.send(&hex_of(&hide));
    assert!(node.produce(&producer).contains(&hide_id));
    ambra.wollet = esplora.scanned(ambra.chain.network);
    let shape = staking::plan_join(&key_coins_of(&ambra.wollet, asset), &ambra.fee);
    let funds = staking::payment_utxos(&ambra.wollet, asset).unwrap();
    println!(
        "after a send to its confidential address: {} transparent tSEQ coin(s), {} atoms confidential",
        funds.candidates.len(),
        funds.confidential
    );
    assert_eq!(funds.short_because(shape.payment), Some(staking::COINS_CONFIDENTIAL));
    let e = ambra.try_pay_as_the_app(shape.payment).unwrap_err();
    assert_eq!(e, format!("{REFUSAL_MARK}{}", staking::COINS_CONFIDENTIAL), "said in words, nothing built");
    // The way the words give: send it to the usual address, and join once that is in a block.
    let usual = ambra.wollet.address(Some(9)).unwrap().address().to_unconfidential();
    let back = ambra.pset_tx(TxBuilder::new(ambra.chain.network).drain_lbtc_wallet().drain_lbtc_to(usual));
    let back_id = node.send(&hex_of(&back));
    let blinded = back.output.iter().filter(|o| !o.value.is_explicit()).count();
    println!(
        "the send to the usual address {back_id}: {} outputs, {blinded} blinded, transparent {:?}",
        back.output.len(),
        back.output.iter().filter_map(|o| o.value.explicit()).collect::<Vec<_>>()
    );
    ambra.wollet = esplora.scanned(ambra.chain.network);
    assert_eq!(
        ambra.try_pay_as_the_app(shape.payment).unwrap_err(),
        format!("{REFUSAL_MARK}{}", staking::COINS_ARRIVING),
        "before its block: still arriving"
    );
    assert!(node.produce(&producer).contains(&back_id));
    ambra.wollet = esplora.scanned(ambra.chain.network);
    let pay = ambra.pay_as_the_app(shape.payment);
    let (record, _) =
        staking::join_with_signed(&ambra.chain, &ambra.esplora, &pay, &ambra.staker_secret, &pool_p, &ambra.fee, &shape).unwrap();
    assert!(node.produce(&producer).iter().any(|t| t.to_string() == record));
    assert_eq!(node.delegation_of(&staker), Some(pool_p.to_hex()));
    let left: Vec<String> = esplora
        .scanned(ambra.chain.network)
        .spendable_utxos()
        .unwrap()
        .iter()
        .filter(|u| u.unblinded.asset == asset)
        .map(|u| {
            let hidden = u.unblinded.value_bf != lwk_wollet::elements::confidential::ValueBlindingFactor::zero();
            format!("{}{}", u.unblinded.value, if hidden { " (confidential)" } else { "" })
        })
        .collect();
    println!("joined from the moved tSEQ by {record}; the wallet's tSEQ coins now: {left:?}");
}

/// A join right after one of the wallet's own sends, the wallet scanned as the app scans it (one
/// wallet kept across scans, its updates saved): the send spends every tSEQ coin, so the join can
/// only pay from the send's change, which must read as confirmed once its block is in.
#[test]
fn a_join_right_after_the_wallets_own_send() {
    let (producer_sk, producer_pub) = random_key();
    let producer = wif(&producer_sk);
    let mut node = Node::start("ambra_join_after_send", chain_args(&producer_pub, &[]));
    let mut ambra = Ambra::new(&node, 1, String::new());
    fund(&mut node, &mut ambra, &producer);
    bond(&node, &mut ambra, &producer);
    let esplora = KitEsplora::start(&node);
    let network = ambra.chain.network;
    let asset = ambra.asset();
    let staker = ambra.staker.clone();
    let (_, pool_p) = random_key();
    let store = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join("ambra_join_after_send_store");
    let _ = std::fs::remove_dir_all(&store);
    std::fs::create_dir_all(&store).unwrap();
    let desc = ambra_core::descriptor_from_mnemonic(MNEMONIC).unwrap();
    let mut wallet = ambra_core::build_wollet_on(network, &desc, &staker.to_hex(), Some(store.to_str().unwrap())).unwrap();
    let scan = |w: &mut Wollet| {
        let mut client = EsploraClient::new(&esplora.url, network).unwrap();
        if let Some(u) = client.full_scan(w).unwrap() {
            w.apply_update(u).unwrap();
        }
    };
    scan(&mut wallet);
    // The wallet's own send, broadcast as the app broadcasts it (not applied by hand): every tSEQ
    // coin goes in, 1 tSEQ out, the change back.
    let (_, stranger) = random_key();
    let to = lwk_wollet::elements::Address::from_script(
        &lwk_wollet::sequentia_delegation::p2wpkh_script_pubkey(&stranger),
        None,
        network.address_params(),
    )
    .unwrap();
    ambra.wollet = wallet;
    let send = ambra.pset_tx(TxBuilder::new(network).add_explicit_recipient(&to, COIN, asset).unwrap());
    let send_id = EsploraClient::new(&esplora.url, network).unwrap().broadcast(&send).unwrap();
    let mut wallet = std::mem::replace(&mut ambra.wollet, ambra_wollet(network));
    scan(&mut wallet); // the app's next reading: the send in the mempool
    assert!(node.produce(&producer).contains(&send_id));
    scan(&mut wallet); // and the one after its block
    let height = wallet.transactions().unwrap().iter().find(|t| t.txid == send_id).and_then(|t| t.height);
    let funds = staking::payment_utxos(&wallet, asset).unwrap();
    println!(
        "after the wallet's own send {send_id} was mined: its height reads {height:?}; {} transparent confirmed tSEQ coin(s)",
        funds.candidates.len()
    );
    ambra.wollet = wallet;
    let shape = staking::plan_join(&key_coins_of(&ambra.wollet, asset), &ambra.fee);
    let pay = ambra.try_pay_as_the_app(shape.payment);
    println!("a join right after it: {}", match &pay { Ok(p) => format!("pays by {}", p.txid()), Err(e) => e.clone() });
    let pay = pay.expect("the send's change, mined, pays the join");
    let (record, _) =
        staking::join_with_signed(&ambra.chain, &ambra.esplora, &pay, &ambra.staker_secret, &pool_p, &ambra.fee, &shape).unwrap();
    assert!(node.produce(&producer).iter().any(|t| t.to_string() == record));
    assert_eq!(node.delegation_of(&staker), Some(pool_p.to_hex()));
}

/// Max on the Send screen drains exactly the coins behind its figure: the inputs are that list,
/// the one payment is the list's sum less the fee, and nothing else is in the transaction.
fn max_once(node: &Node, ambra: &mut Ambra, esplora: &KitEsplora, to: &lwk_wollet::elements::Address, what: &str) -> Transaction {
    ambra.wollet = esplora.scanned(ambra.chain.network);
    let coins = ambra_core::send_max::send_coins(&ambra.wollet, ambra.asset()).unwrap();
    let tx = ambra.pset_tx(ambra_core::send_max::drain(ambra.chain.network, to, &coins).unwrap());
    // The checks the app's Max runs, from the core: exactly the coins behind the figure, one payment
    // and its fee, the figure to the atom.
    let (amount, fee) = ambra_core::send_max::checked_drain(&tx, &coins, to).unwrap();
    // Nothing blinded but, where the kit adds it, its one carrier (a bare OP_RETURN that pays no one).
    assert!(
        tx.output.iter().all(|o| (o.value.is_explicit() && o.asset.is_explicit()) || ambra_core::send_max::is_carrier(o)),
        "{what}: nothing blinded"
    );
    let id = node.send(&hex_of(&tx));
    println!("Max {what}: {} coin(s), {} atoms, pays {amount}, fee {fee}, by {id}", coins.coins.len(), coins.atoms);
    tx
}

/// Max of the Sequence token, as the Send screen makes it: several coins, one coin, right after
/// the wallet's own send (its change not in a block yet is the wallet's), a confidential coin in a
/// block (drained to an address in the clear), and someone else's payment not in a block yet
/// (shown as arriving and never spent).
#[test]
fn max_drains_the_coins_behind_the_figure() {
    let (producer_sk, producer_pub) = random_key();
    let producer = wif(&producer_sk);
    let mut node = Node::start("ambra_send_max", chain_args(&producer_pub, &[]));
    let mut ambra = Ambra::new(&node, 1, String::new());
    let asset = ambra.asset();
    let (stranger_sk, stranger_pub) = random_key();
    let stranger_spk = lwk_wollet::sequentia_delegation::p2wpkh_script_pubkey(&stranger_pub);
    fund_with(&mut node, &mut ambra, &producer, vec![explicit(asset, 5 * COIN, stranger_spk.clone())]);
    let esplora = KitEsplora::start(&node);
    let net = ambra.chain.network;
    let plain = |w: &Wollet, i: u32| w.address(Some(i)).unwrap().address().to_unconfidential();

    // Several coins (the funding's two), to the wallet's own address in the clear.
    let to = plain(&ambra.wollet, 5);
    max_once(&node, &mut ambra, &esplora, &to, "of several coins");
    node.produce(&producer);
    // One coin, then right after that send, before its block: its output is the wallet's own.
    let to = plain(&ambra.wollet, 6);
    max_once(&node, &mut ambra, &esplora, &to, "of one coin");
    let to = plain(&ambra.wollet, 7);
    max_once(&node, &mut ambra, &esplora, &to, "right after the wallet's own send");
    node.produce(&producer);

    // A confidential coin in a block: drained to an address in the clear, nothing blinded.
    ambra.wollet = esplora.scanned(net);
    let blinded = ambra.wollet.address(Some(8)).unwrap().address().clone();
    let hide = ambra.pset_tx(TxBuilder::new(net).drain_lbtc_wallet().drain_lbtc_to(blinded));
    assert!(hide.output.iter().any(|o| !o.value.is_explicit()), "the coin is confidential");
    node.send(&hex_of(&hide));
    node.produce(&producer);
    let to = plain(&ambra.wollet, 9);
    max_once(&node, &mut ambra, &esplora, &to, "of a confidential coin");
    node.produce(&producer);

    // Someone else's payment, not in a block yet: arriving, never spent.
    let funding = chain_txs_of(&node).into_iter().find(|tx| tx.output.iter().any(|o| o.script_pubkey == stranger_spk)).unwrap();
    let vout = funding.output.iter().position(|o| o.script_pubkey == stranger_spk).unwrap() as u32;
    let mut gift = Transaction {
        version: 2,
        lock_time: LockTime::ZERO,
        input: vec![TxIn {
            previous_output: OutPoint::new(funding.txid(), vout),
            is_pegin: false,
            script_sig: Script::new(),
            sequence: Sequence::from_consensus(0xffff_fffd),
            asset_issuance: Default::default(),
            witness: TxInWitness::default(),
        }],
        output: vec![
            explicit(asset, COIN, plain(&ambra.wollet, 10).script_pubkey()),
            explicit(asset, 4 * COIN - 10_000, stranger_spk.clone()),
            TxOut::new_fee(10_000, asset),
        ],
    };
    sign_key_coin_input(&mut gift, 0, 5 * COIN, &stranger_sk).unwrap();
    let gift_id = node.send(&hex_of(&gift));
    ambra.wollet = esplora.scanned(net);
    let coins = ambra_core::send_max::send_coins(&ambra.wollet, asset).unwrap();
    assert_eq!(coins.arriving, COIN, "shown as arriving");
    assert!(!coins.coins.iter().any(|(o, _)| o.txid == gift_id), "not behind the figure");
    let to = plain(&ambra.wollet, 11);
    let tx = max_once(&node, &mut ambra, &esplora, &to, "beside someone else's payment arriving");
    assert!(!tx.input.iter().any(|i| i.previous_output.txid == gift_id), "the payment arriving is not spent");
    assert!(node.produce(&producer).contains(&tx.txid()));

    // A send of the wallet's own that spends someone else's payment not in a block yet: every
    // input is the wallet's, but one stands on a transaction someone else can replace, so its
    // change is arriving, not ready, until that payment is in a block.
    let gift2 = {
        let mut g = gift.clone();
        g.input[0].previous_output = OutPoint::new(gift_id, 1);
        g.output = vec![
            explicit(asset, COIN, plain(&ambra.wollet, 12).script_pubkey()),
            explicit(asset, 3 * COIN - 20_000, stranger_spk.clone()),
            TxOut::new_fee(10_000, asset),
        ];
        g.input[0].witness = TxInWitness::default();
        sign_key_coin_input(&mut g, 0, 4 * COIN - 10_000, &stranger_sk).unwrap();
        g
    };
    let gift2_id = node.send(&hex_of(&gift2));
    ambra.wollet = esplora.scanned(net);
    let on_it = ambra.pset_tx(
        TxBuilder::new(net)
            .add_explicit_recipient(&plain(&ambra.wollet, 13), COIN / 2, asset)
            .unwrap()
            .set_wallet_utxos(vec![OutPoint::new(gift2_id, 0)]),
    );
    let on_it_id = node.send(&hex_of(&on_it));
    ambra.wollet = esplora.scanned(net);
    let coins = ambra_core::send_max::send_coins(&ambra.wollet, asset).unwrap();
    assert!(!coins.coins.iter().any(|(o, _)| o.txid == on_it_id), "its change is not ready");
    assert!(coins.arriving >= COIN - 20_000, "it is arriving: {}", coins.arriving);
    println!("a send of the wallet's own on someone else's payment not in a block: its change arriving ({} atoms)", coins.arriving);
    node.produce(&producer);
    ambra.wollet = esplora.scanned(net);
    let coins = ambra_core::send_max::send_coins(&ambra.wollet, asset).unwrap();
    assert!(coins.coins.iter().any(|(o, _)| o.txid == on_it_id), "once in a block, ready");
}

/// The chains a case runs on: on a node with the rule, from block 1 and from block 1,000 (not yet
/// binding); on one without it, none.
fn rule_configs() -> Vec<(&'static str, Vec<String>)> {
    if node_has_the_rule() {
        vec![("rule from block 1", vec![]), ("rule from block 1,000", vec!["-posstakeauthheight=1000".to_string()])]
    } else {
        vec![("no rule", vec![])]
    }
}

/// A join's payment as its review shows it: built as the app builds it, the coins it spends
/// (`txid:vout`, sorted) and its own fee.
fn payment_review(ambra: &mut Ambra, atoms: u64) -> (Transaction, Vec<String>, u64) {
    let tx = ambra.pay_as_the_app(atoms);
    let mut coins: Vec<String> =
        tx.input.iter().map(|i| format!("{}:{}", i.previous_output.txid, i.previous_output.vout)).collect();
    coins.sort();
    let fee = fee_paid(&tx);
    (tx, coins, fee)
}

/// A join's payment is sent as its review showed it, or nothing is: the same payment built again
/// is taken; one paying a higher fee, or one whose reviewed coin another device spent meanwhile, is
/// refused and nothing goes out; reviewed again, it is sent as shown, its fee and the membership's
/// still above the network's minimum at the rate now.
#[test]
fn a_join_payment_is_sent_as_reviewed() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        let (producer_sk, producer_pub) = random_key();
        let producer = wif(&producer_sk);
        let mut node = Node::start(&format!("ambra_payment_as_reviewed_{i}"), chain_args(&producer_pub, &extra));
        let mut ambra = Ambra::new(&node, 1, String::new());
        fund(&mut node, &mut ambra, &producer);
        bond(&node, &mut ambra, &producer);
        let esplora = KitEsplora::start(&node);
        let net = ambra.chain.network;
        let staker = ambra.staker.clone();
        let (_, pool) = random_key();
        ambra.wollet = esplora.scanned(net);
        let shape = staking::plan_join(&ambra.key_coins(), &ambra.fee);
        assert!(shape.coin.is_none() && shape.payment > 0, "a join with a payment");
        let (_, shown_coins, shown_fee) = payment_review(&mut ambra, shape.payment);

        // Built again unchanged: the payment reviewed.
        let (_, c, f) = payment_review(&mut ambra, shape.payment);
        assert!(staking::payment_as_reviewed(&shown_coins, shown_fee, &c, f), "{rule}: the same payment");
        // A higher fee than shown: refused.
        ambra.pset_rate *= 2.0;
        let (_, c, f) = payment_review(&mut ambra, shape.payment);
        ambra.pset_rate /= 2.0;
        assert!(f > shown_fee && !staking::payment_as_reviewed(&shown_coins, shown_fee, &c, f), "{rule}: a higher fee");
        // The reviewed coin spent meanwhile by another device: refused, nothing sent.
        let (txid, vout) = shown_coins[0].split_once(':').unwrap();
        let first = OutPoint::new(Txid::from_str(txid).unwrap(), vout.parse().unwrap());
        let own = ambra.wollet.address(Some(4)).unwrap().address().to_unconfidential();
        let other = ambra.pset_tx(
            TxBuilder::new(net).add_explicit_recipient(&own, COIN, ambra.asset()).unwrap().set_wallet_utxos(vec![first]),
        );
        let other_id = node.send(&hex_of(&other));
        assert!(node.produce(&producer).contains(&other_id));
        ambra.wollet = esplora.scanned(net);
        let (_, c, f) = payment_review(&mut ambra, shape.payment);
        assert!(!staking::payment_as_reviewed(&shown_coins, shown_fee, &c, f), "{rule}: the reviewed coin is gone");
        assert!(node.rpc("getrawmempool", json!([])).as_array().unwrap().is_empty(), "{rule}: nothing sent");

        // Reviewed again, and confirmed: sent as shown.
        let (_, coins, fee) = payment_review(&mut ambra, shape.payment);
        let (pay, c, f) = payment_review(&mut ambra, shape.payment);
        assert!(staking::payment_as_reviewed(&coins, fee, &c, f));
        let rate = sequence_rate(&node, ambra.asset()).unwrap();
        staking::fee_holds(f, staking::vsize_of(&hex_of(&pay)).unwrap(), rate).unwrap();
        staking::fee_holds(shape.fee, staking::CREATE_VB, rate).unwrap();
        let (record, _) =
            staking::join_with_signed(&ambra.chain, &ambra.esplora, &pay, &ambra.staker_secret, &pool, &ambra.fee, &shape)
                .unwrap();
        let block = node.produce(&producer);
        assert!(block.contains(&pay.txid()) && block.iter().any(|t| t.to_string() == record));
        assert_eq!(node.delegation_of(&staker), Some(pool.to_hex()));
        println!(
            "{rule}: reviewed {shown_coins:?} fee {shown_fee}; refused at a higher fee and after {other_id} spent the coin; \
             sent as reviewed again ({coins:?}, fee {fee}) with record {record}"
        );
    }
}

/// The way out of a join whose fate the wallet cannot tell (its payment in a block, its record
/// held where this wallet cannot see it): all of the wallet's tSEQ sent to its own address in the
/// clear, as Max sends it. That spends the coin the record needs, so once it is in a block the
/// join can no longer go through, and the coin reads as spent by it.
#[test]
fn the_way_out_ends_a_join() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        let (producer_sk, producer_pub) = random_key();
        let producer = wif(&producer_sk);
        let mut node = Node::start(&format!("ambra_way_out_{i}"), chain_args(&producer_pub, &extra));
        let mut ambra = Ambra::new(&node, 1, String::new());
        fund(&mut node, &mut ambra, &producer);
        bond(&node, &mut ambra, &producer);
        let esplora = KitEsplora::start(&node);
        let net = ambra.chain.network;
        let (_, pool) = random_key();
        ambra.wollet = esplora.scanned(net);
        let shape = staking::plan_join(&ambra.key_coins(), &ambra.fee);
        let pay = ambra.pay_as_the_app(shape.payment);
        let pay_id = node.send(&hex_of(&pay));
        assert!(node.produce(&producer).contains(&pay_id));
        ambra.applied(&pay);
        let coin = staking::authorization_coin(&ambra.chain, &pay, &ambra.staker).unwrap();
        // The record, held where this wallet cannot see it.
        let (record_hex, record_id) =
            staking::build_join_record(&ambra.chain, &coin, &ambra.staker_secret, &pool, node.tip(), &ambra.fee, &shape)
                .unwrap();
        // The button: Max of tSEQ to the wallet's own address in the clear.
        ambra.wollet = esplora.scanned(net);
        let coins = ambra_core::send_max::send_coins(&ambra.wollet, ambra.asset()).unwrap();
        let spent = OutPoint::new(coin.txid, coin.vout);
        assert!(coins.coins.iter().any(|(o, _)| *o == spent), "{rule}: the join's coin is behind the figure");
        let own = ambra.wollet.address(Some(0)).unwrap().address().to_unconfidential();
        let out = max_once(&node, &mut ambra, &esplora, &own, &format!("{rule}: the way out"));
        assert!(out.input.iter().any(|i| i.previous_output == spent), "{rule}: it spends the join's coin");
        assert!(node.produce(&producer).contains(&out.txid()));
        // The join can no longer go through.
        let verdict = node.mempool_verdict(&record_hex).expect("the record is refused");
        assert_eq!(
            staking::coin_spender(&ambra.esplora, &coin.txid.to_string(), coin.vout).unwrap(),
            Some(out.txid().to_string())
        );
        assert_eq!(staking::tx_status(&ambra.esplora, &out.txid().to_string()).unwrap(), (true, true));
        assert_eq!(node.delegation_of(&ambra.staker), None);
        println!("{rule}: the way out {} ended the join; its record {record_id} refused: {verdict}", out.txid());
    }
}

/// A move done again (the earlier one past its last block, its fate not known): the new move spends
/// the same membership, so at most one is in a block, in either order. The earlier one still with
/// the network and the new one paying no more: the new one is refused as a conflict (the wallet
/// then says the earlier one waits); one paying more would replace it. The earlier one gone: the one done again goes through. The one done again with the
/// network and the earlier one mined: the earlier holds, the other is gone. In each, the coin reads
/// as spent by the one in a block. A leave done again behaves the same.
#[test]
fn a_step_done_again_goes_through_once() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        let (producer_sk, producer_pub) = random_key();
        let producer = wif(&producer_sk);
        let mut node = Node::start(&format!("ambra_done_again_{i}"), chain_args(&producer_pub, &extra));
        let mut ambra = Ambra::new(&node, 1, String::new());
        fund(&mut node, &mut ambra, &producer);
        bond(&node, &mut ambra, &producer);
        let staker = ambra.staker.clone();
        let (_, pool_p) = random_key();
        let (_, pool_q) = random_key();
        join(&node, &mut ambra, &producer, &pool_p);
        // Two builds of the same step on one membership, a block apart: two transactions.
        let twice = |ambra: &Ambra, from: &[u8], to: Option<Vec<u8>>| {
            let rec = ambra.find(&[from]).expect("in a pool");
            let build = |tip: u32| {
                let (raw, id) = staking::build_delegation_spend(
                    &ambra.chain,
                    &rec,
                    &ambra.staker_secret,
                    to.clone(),
                    if to.is_some() { Script::new() } else { ambra.address_spk(7) },
                    tip,
                    &ambra.fee,
                )
                .unwrap();
                (raw, id)
            };
            let earlier = build(node.tip());
            node.produce(&producer);
            let again = build(node.tip());
            assert_ne!(earlier.1, again.1);
            (rec, earlier, again)
        };
        let spent_by = |rec: &DelegationRecord| {
            let by = staking::coin_spender(&ambra.esplora, &rec.txid, rec.vout).unwrap().expect("spent");
            assert_eq!(staking::tx_status(&ambra.esplora, &by).unwrap(), (true, true), "by a transaction in a block");
            by
        };

        // The earlier move still with the network: the one done again is refused as a conflict.
        let (rec, (m1, m1_id), (m2, m2_id)) = twice(&ambra, &pool_p, Some(pool_q.clone()));
        node.send(&m1);
        match staking::send_step(&ambra.esplora, &m2, &m2_id) {
            staking::Sending::Refused(why) => {
                assert!(staking::refused_for_conflict(&why), "{rule}: a conflict: {why}");
                println!("{rule}: the move done again refused while the earlier waits: {}", why.trim());
            }
            other => panic!("{rule}: the move done again was not refused: {other:?}"),
        }
        assert!(node.produce(&producer).contains(&m1_id));
        assert_eq!(spent_by(&rec), m1_id.to_string());
        assert!(node.mempool_verdict(&m2).is_some());
        // The loser forced into a block after the winner: refused.
        let verdict = forced(&node, &producer, vec![decode(&m2)]);
        println!("{rule}: the move done again, forced after the earlier: {verdict:?}");
        assert!(verdict.unwrap_err().contains("bad-txns-inputs-missingorspent"), "{rule}");
        assert_eq!(node.delegation_of(&staker), Some(pool_q.to_hex()));

        // The earlier move gone from the network: the one done again goes through.
        let (rec, (m3, _), (m4, m4_id)) = twice(&ambra, &pool_q, Some(pool_p.clone()));
        assert!(matches!(staking::send_step(&ambra.esplora, &m4, &m4_id), staking::Sending::Sent(_)));
        assert!(node.produce(&producer).contains(&m4_id));
        assert_eq!(spent_by(&rec), m4_id.to_string());
        assert!(node.mempool_verdict(&m3).is_some(), "{rule}: the earlier one can no longer go through");
        assert_eq!(node.delegation_of(&staker), Some(pool_p.to_hex()));

        // The one done again with the network, and the earlier one mined: the earlier holds.
        let (rec, (m5, m5_id), (m6, m6_id)) = twice(&ambra, &pool_p, Some(pool_q.clone()));
        node.send(&m6);
        // Another node's block takes the earlier one: here, the node is made to prefer it.
        node.rpc("prioritisetransaction", json!([m6_id.to_string(), 0, -100_000_000]));
        node.send(&m5);
        let block = node.produce(&producer);
        assert!(block.contains(&m5_id) && !block.contains(&m6_id));
        assert_eq!(spent_by(&rec), m5_id.to_string());
        assert!(node.mempool_verdict(&m6).is_some());
        assert_eq!(node.delegation_of(&staker), Some(pool_q.to_hex()));

        // A leave done again: the same.
        let (rec, (l1, l1_id), (l2, l2_id)) = twice(&ambra, &pool_q, None);
        node.send(&l1);
        assert!(matches!(staking::send_step(&ambra.esplora, &l2, &l2_id), staking::Sending::Refused(w) if staking::refused_for_conflict(&w)));
        assert!(node.produce(&producer).contains(&l1_id));
        assert_eq!(spent_by(&rec), l1_id.to_string());
        assert_eq!(node.delegation_of(&staker), None);
        let verdict = forced(&node, &producer, vec![decode(&l2)]);
        println!("{rule}: the leave done again, forced after the earlier: {verdict:?}");
        assert!(verdict.unwrap_err().contains("bad-txns-inputs-missingorspent"), "{rule}");
        println!("{rule}: done again in each order, one went through each time: {m1_id}, {m4_id}, {m5_id}, {l1_id}");
    }
}

/// One phase of a reading as the explorer answered it, for the app's note reading to replay
/// (`app/test/tapes/`): the core's reading, and what the explorer says of each transaction and of
/// the note's coin.
fn tape_phase(ambra: &mut Ambra, esplora: &KitEsplora, probes: &[&[u8]], name: &str, txids: &[&str], coin: (&str, u32)) -> Json {
    ambra.wollet = esplora.scanned(ambra.chain.network);
    let r = read_state(ambra, probes);
    let status: serde_json::Map<String, Json> = txids
        .iter()
        .map(|t| {
            let (k, m) = staking::tx_status(&ambra.esplora, t).unwrap();
            (t.to_string(), json!([k, m]))
        })
        .collect();
    let by = staking::coin_spender(&ambra.esplora, coin.0, coin.1).unwrap();
    let in_block = by.as_ref().map(|b| match staking::spender_in_block(&ambra.esplora, b, coin.0, coin.1) {
        Ok(v) => json!(v),
        Err(_) => json!("error"),
    });
    json!({
        "phase": name,
        "read": {
            "tip": r.tip,
            "live": r.live.as_ref().map(|l| json!({ "txid": l.txid, "vout": l.vout, "value": l.value, "signer": l.signer, "confirmed": l.confirmed })),
            "waiting": r.waiting.as_ref().map(|w| json!({ "txid": w.txid, "signer": w.signer, "expiry": w.expiry, "moves": w.moves, "vout": w.vout, "value": w.value })),
            "joins": r.joins.iter().map(|w| json!({ "txid": w.txid, "signer": w.signer, "expiry": w.expiry, "moves": w.moves, "vout": w.vout, "value": w.value })).collect::<Vec<_>>(),
            "leaving": r.leaving,
            "statementsFrom": ambra.chain.statements_from,
        },
        "status": status,
        "spender": by,
        "inBlock": in_block,
    })
}

/// Write a tape when `STAKE_RECORDS_TAPES` names a folder.
fn write_tape(name: &str, tape: &Json) {
    if let Ok(dir) = std::env::var("STAKE_RECORDS_TAPES") {
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(Path::new(&dir).join(format!("{name}.json")), serde_json::to_string_pretty(tape).unwrap()).unwrap();
    }
}

/// An ending by a block is undone when that block is replaced. A join's record mined, then its
/// block replaced: the record is back in the mempool and reads as waiting, then is mined again. A
/// join's coin spent by another transaction in a block (all of the wallet's tSEQ sent to itself),
/// then that block replaced: the spender is back in the mempool, read as spending the coin and in
/// no block; the record then takes its place and is mined. The spender is corroborated: read, it
/// spends the coin and names a block, or not; named for another coin, it is could not read. Each
/// phase is recorded for the app's reading of its note.
#[test]
fn an_ending_is_undone_by_a_replaced_block() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        let (producer_sk, producer_pub) = random_key();
        let producer = wif(&producer_sk);
        // A second producer makes the replacing blocks: a member never signs two blocks at one
        // height.
        let (other_sk, other_pub) = random_key();
        let other_producer = wif(&other_sk);
        let mut extra = extra.clone();
        extra.push(format!("-staker={}:{}", other_pub.to_hex(), COIN));
        let mut node = Node::start(&format!("ambra_replaced_block_{i}"), chain_args(&producer_pub, &extra));
        let mut ambra = Ambra::new(&node, 1, String::new());
        fund(&mut node, &mut ambra, &producer);
        bond(&node, &mut ambra, &producer);
        let esplora = KitEsplora::start(&node);
        let net = ambra.chain.network;
        let staker = ambra.staker.clone();

        // A: the record mined, its block replaced, mined again.
        let (_, pool) = random_key();
        ambra.wollet = esplora.scanned(net);
        let shape = staking::plan_join(&ambra.key_coins(), &ambra.fee);
        let pay = ambra.pay_as_the_app(shape.payment);
        let at = node.tip();
        let t = staking::try_join_with_signed(&ambra.chain, &ambra.esplora, &pay, &ambra.staker_secret, &pool, &ambra.fee, &shape)
            .unwrap();
        assert!(t.reason.is_none());
        let coin = (t.coin.txid.to_string(), t.coin.vout);
        let rec = t.record.clone();
        let mined_block = node.produce(&producer);
        assert!(mined_block.iter().any(|x| x.to_string() == rec));
        let txids = [rec.as_str()];
        let mut phases = vec![tape_phase(&mut ambra, &esplora, &[&pool], "mined", &txids, (&coin.0, coin.1))];
        let best = node.rpc("getbestblockhash", json!([])).as_str().unwrap().to_string();
        node.rpc("invalidateblock", json!([best]));
        assert_eq!(staking::tx_status(&ambra.esplora, &rec).unwrap(), (true, false), "{rule}: back in the mempool");
        phases.push(tape_phase(&mut ambra, &esplora, &[&pool], "replaced", &txids, (&coin.0, coin.1)));
        let again = node.produce_rival(&other_producer);
        assert!(again.iter().any(|x| x.to_string() == rec), "{rule}: mined again");
        phases.push(tape_phase(&mut ambra, &esplora, &[&pool], "mined_again", &txids, (&coin.0, coin.1)));
        assert_eq!(node.delegation_of(&staker), Some(pool.to_hex()));
        write_tape(
            &format!("replaced_record_{i}"),
            &json!({ "rule": rule, "note": { "txid": rec, "expiry": t.expiry, "kind": "join", "signer": pool.to_hex(), "coin": format!("{}:{}", coin.0, coin.1), "at": at }, "phases": phases }),
        );
        println!("{rule}: record {rec} mined, its block replaced (back in the mempool), mined again");

        // B: leave, then a join whose coin the wallet's own send spends in a block; that block
        // replaced; the record mined instead.
        spend(&node, &ambra, &producer, None, "leave");
        let (_, pool2) = random_key();
        ambra.wollet = esplora.scanned(net);
        let shape = staking::plan_join(&ambra.key_coins(), &ambra.fee);
        let shape = if shape.coin.is_some() {
            // The leave returned a coin that makes a membership: use a payment all the same.
            staking::plan_join(&[], &ambra.fee)
        } else {
            shape
        };
        let pay = ambra.pay_as_the_app(shape.payment);
        let pay_id = node.send(&hex_of(&pay));
        assert!(node.produce(&producer).contains(&pay_id));
        ambra.applied(&pay);
        let kc = staking::authorization_coin(&ambra.chain, &pay, &staker).unwrap();
        let at = node.tip();
        let (record_hex, record_id) =
            staking::build_join_record(&ambra.chain, &kc, &ambra.staker_secret, &pool2, at, &ambra.fee, &shape).unwrap();
        let expiry = staking::statement_expiry_in(&record_hex);
        let coin = (kc.txid.to_string(), kc.vout);
        let own = ambra.wollet.address(Some(0)).unwrap().address().to_unconfidential();
        let drain = max_once(&node, &mut ambra, &esplora, &own, &format!("{rule}: the way out"));
        let drain_id = drain.txid().to_string();
        assert!(node.produce(&producer).contains(&drain.txid()));
        let rec2 = record_id.to_string();
        let txids = [rec2.as_str(), drain_id.as_str()];
        assert!(staking::spender_in_block(&ambra.esplora, &drain_id, &coin.0, coin.1).unwrap(), "{rule}: corroborated");
        let other = pay.input[0].previous_output;
        assert!(
            staking::spender_in_block(&ambra.esplora, &drain_id, &other.txid.to_string(), other.vout + 7).is_err(),
            "{rule}: named for a coin it does not spend: could not read"
        );
        let mut phases = vec![tape_phase(&mut ambra, &esplora, &[&pool2], "spent", &txids, (&coin.0, coin.1))];
        let best = node.rpc("getbestblockhash", json!([])).as_str().unwrap().to_string();
        node.rpc("invalidateblock", json!([best]));
        assert!(!staking::spender_in_block(&ambra.esplora, &drain_id, &coin.0, coin.1).unwrap(), "{rule}: in no block now");
        phases.push(tape_phase(&mut ambra, &esplora, &[&pool2], "replaced", &txids, (&coin.0, coin.1)));
        // Another block takes the record instead of the send.
        node.rpc("prioritisetransaction", json!([drain_id, 0, -100_000_000]));
        assert_eq!(node.send(&record_hex), record_id);
        let block = node.produce_rival(&other_producer);
        assert!(block.contains(&record_id) && !block.contains(&drain.txid()), "{rule}: the record mined");
        phases.push(tape_phase(&mut ambra, &esplora, &[&pool2], "record_mined", &txids, (&coin.0, coin.1)));
        assert_eq!(node.delegation_of(&staker), Some(pool2.to_hex()));
        // The replaced spender, gone from the explorer altogether: in no block, never could not read.
        assert_eq!(staking::tx_status(&ambra.esplora, &drain_id).unwrap(), (false, false));
        assert!(!staking::spender_in_block(&ambra.esplora, &drain_id, &coin.0, coin.1).unwrap(), "{rule}: 404 is no block");
        write_tape(
            &format!("replaced_spender_{i}"),
            &json!({ "rule": rule, "note": { "txid": rec2, "expiry": expiry, "kind": "join", "signer": pool2.to_hex(), "coin": format!("{}:{}", coin.0, coin.1), "at": at }, "phases": phases }),
        );
        println!("{rule}: coin spent by {drain_id} in a block, that block replaced, then record {rec2} mined");
    }
}

/// A leave's speed-up stays within the most its review showed, priced in the Sequence token at
/// the node's rate for it. Above par (the token worth ten reference units) and below it, a child at
/// the speed-up's last rate is built within that figure and mined with the leave. A child that
/// would pay more than what is left of the figure (here, a figure one atom short of what it
/// needs) is not built.
#[test]
fn a_leave_speed_up_stays_within_its_review() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        for rate in [1_000_000_000u64, 10_000_000u64] {
            let (producer_sk, producer_pub) = random_key();
            let producer = wif(&producer_sk);
            let mut node = Node::start(&format!("ambra_speed_up_{i}_{rate}"), chain_args(&producer_pub, &extra));
            let mut ambra = Ambra::new(&node, 1, String::new());
            fund(&mut node, &mut ambra, &producer);
            ambra.set_sequence_rate(&node, rate);
            bond(&node, &mut ambra, &producer);
            let esplora = KitEsplora::start(&node);
            let net = ambra.chain.network;
            let (_, pool) = random_key();
            join(&node, &mut ambra, &producer, &pool);
            let rec = ambra.find(&[&pool]).unwrap();
            let (raw, leave_id) = staking::spend_delegation(
                &ambra.chain,
                &ambra.esplora,
                &rec,
                &ambra.staker_secret,
                None,
                ambra.address_spk(7),
                &ambra.fee,
            )
            .unwrap();
            node.send(&raw);
            let paid = fee_paid(&decode(&raw));
            let most = staking::leave_speed_up_most(rate, paid);
            ambra.wollet = esplora.scanned(net);
            let target = staking::SPEED_UP_TOP_KVB as f32;
            let child_rate = ambra.wollet.cpfp_suggested_feerate(leave_id, target).unwrap();
            let fee = ambra_core::api::FeeAsset { asset_id: ambra.asset().to_string(), rate };
            let capped = ambra_core::api::cpfp_child(&ambra.wollet, leave_id, child_rate, Some(&fee), Some(most));
            let free = ambra_core::api::cpfp_child(&ambra.wollet, leave_id, child_rate, Some(&fee), None).unwrap();
            let free_tx = {
                let p = lwk_wollet::elements::pset::PartiallySignedTransaction::from_str(&free).unwrap();
                p.extract_tx().unwrap()
            };
            let free_fee = fee_paid(&free_tx);
            println!(
                "{rule}, rate {rate}: leave paid {paid}, review's most {most}; child at the last rate: {} input(s), fee {free_fee}",
                free_tx.input.len()
            );
            assert!(
                ambra_core::api::cpfp_child(&ambra.wollet, leave_id, child_rate, Some(&fee), Some(free_fee - 1)).is_err(),
                "{rule}: more than what is left of the figure: not built"
            );
            {
                let pset = capped.expect("built within the figure");
                let mut p = lwk_wollet::elements::pset::PartiallySignedTransaction::from_str(&pset).unwrap();
                ambra.signer.sign(&mut p).unwrap();
                let child = ambra.wollet.finalize(&mut p).unwrap();
                assert!(fee_paid(&child) <= most, "{rule}: within the figure");
                let child_id = node.send(&hex_of(&child));
                let block = node.produce(&producer);
                assert!(block.contains(&leave_id) && block.contains(&child_id), "{rule}: mined together");
            }
        }
    }
}

/// A join whose record the network refuses after its payment went out returns what was handed to
/// the network, not an error: the record built and the refusal, so its note stays. A join refused
/// before anything was sent returns an error, and nothing is in the mempool.
#[test]
fn a_join_refused_after_its_payment_says_so() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        let (producer_sk, producer_pub) = random_key();
        let producer = wif(&producer_sk);
        let mut node = Node::start(&format!("ambra_join_refused_{i}"), chain_args(&producer_pub, &extra));
        let mut ambra = Ambra::new(&node, 1, String::new());
        fund(&mut node, &mut ambra, &producer);
        bond(&node, &mut ambra, &producer);
        let esplora = KitEsplora::start(&node);
        ambra.wollet = esplora.scanned(ambra.chain.network);
        let (_, pool_p) = random_key();
        let (_, pool_q) = random_key();
        let shape = staking::plan_join(&ambra.key_coins(), &ambra.fee);
        let pay = ambra.pay_as_the_app(shape.payment);
        // Refused before anything was sent: an error, and nothing in the mempool.
        let mut wrong = shape.clone();
        wrong.payment += 1;
        assert!(staking::try_join_with_signed(&ambra.chain, &ambra.esplora, &pay, &ambra.staker_secret, &pool_p, &ambra.fee, &wrong).is_err());
        assert!(node.rpc("getrawmempool", json!([])).as_array().unwrap().is_empty(), "{rule}: nothing sent");
        // The first record goes out; a second record on the same payment is refused after the
        // payment was handed over again: an answer, not an error.
        let first = staking::try_join_with_signed(&ambra.chain, &ambra.esplora, &pay, &ambra.staker_secret, &pool_p, &ambra.fee, &shape)
            .unwrap();
        assert!(first.reason.is_none());
        let second = staking::try_join_with_signed(&ambra.chain, &ambra.esplora, &pay, &ambra.staker_secret, &pool_q, &ambra.fee, &shape)
            .expect("an answer: something was handed to the network");
        let words = second.reason.clone().expect("refused");
        assert!(second.conflict, "{rule}: a conflict with the record the node holds: {words}");
        println!("{rule}: the second record {} refused after the payment: {words}", second.record);
        assert_ne!(second.record, first.record);
        assert_eq!((second.coin.txid, second.coin.vout), (first.coin.txid, first.coin.vout), "the same coin, kept by its note");
        assert!(node.produce(&producer).iter().any(|t| t.to_string() == first.record));
    }
}

/// A join's payment refused (a coin it spends was spent elsewhere first, in a block): its record is
/// never sent, the node's reason is said, and the block that spent the coin ends the note; the next
/// join is offered and goes through.
#[test]
fn a_join_whose_payment_is_refused_guards_nothing() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        let (producer_sk, producer_pub) = random_key();
        let producer = wif(&producer_sk);
        let mut node = Node::start(&format!("ambra_payment_refused_{i}"), chain_args(&producer_pub, &extra));
        let mut ambra = Ambra::new(&node, 1, String::new());
        fund(&mut node, &mut ambra, &producer);
        bond(&node, &mut ambra, &producer);
        let esplora = KitEsplora::start(&node);
        let net = ambra.chain.network;
        let staker = ambra.staker.clone();
        let (_, pool) = random_key();
        ambra.wollet = esplora.scanned(net);
        let shape = staking::plan_join(&ambra.key_coins(), &ambra.fee);
        let pay = ambra.pay_as_the_app(shape.payment);
        // Its coin spent elsewhere first.
        let own = ambra.wollet.address(Some(4)).unwrap().address().to_unconfidential();
        let other = ambra.pset_tx(
            TxBuilder::new(net)
                .add_explicit_recipient(&own, COIN, ambra.asset())
                .unwrap()
                .set_wallet_utxos(vec![pay.input[0].previous_output]),
        );
        let other_id = node.send(&hex_of(&other));
        assert!(node.produce(&producer).contains(&other_id));
        let t = staking::try_join_with_signed(&ambra.chain, &ambra.esplora, &pay, &ambra.staker_secret, &pool, &ambra.fee, &shape)
            .expect("an answer");
        assert_eq!((t.payment, t.record_outcome), (staking::StepOutcome::Refused, staking::StepOutcome::NotAttempted), "{rule}");
        let why = t.reason.clone().expect("the node's reason");
        assert!(!t.conflict && why.contains("missingorspent"), "{rule}: {why}");
        assert!(staking::spender_in_block(&ambra.esplora, &other_id.to_string(), &pay.input[0].previous_output.txid.to_string(), pay.input[0].previous_output.vout).unwrap(), "{rule}: the note's ending");
        assert!(node.rpc("getrawmempool", json!([])).as_array().unwrap().is_empty(), "{rule}: nothing out");
        // Nothing guarded: the next join goes through.
        ambra.wollet = esplora.scanned(net);
        let shape = staking::plan_join(&ambra.key_coins(), &ambra.fee);
        let pay = ambra.pay_as_the_app(shape.payment);
        let t = staking::try_join_with_signed(&ambra.chain, &ambra.esplora, &pay, &ambra.staker_secret, &pool, &ambra.fee, &shape)
            .unwrap();
        assert_eq!((t.payment, t.record_outcome), (staking::StepOutcome::Accepted, staking::StepOutcome::Accepted));
        assert!(node.produce(&producer).iter().any(|x| x.to_string() == t.record));
        assert_eq!(node.delegation_of(&staker), Some(pool.to_hex()));
        println!("{rule}: payment refused after {other_id} spent its coin; nothing sent; the next join {} mined", t.record);
    }
}

/// A join whose payment went out and whose record the network refused: the answer changes nothing
/// of the note, whose family stays live; once the payment is in a block, the join made again spends
/// the family's record coin (the payment's output) whole, with no second payment, and conflicts
/// with the earlier record by that coin.
#[test]
fn a_join_whose_record_is_refused_is_made_again_from_its_coin() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        let (producer_sk, producer_pub) = random_key();
        let producer = wif(&producer_sk);
        let mut node = Node::start(&format!("ambra_record_refused_{i}"), chain_args(&producer_pub, &extra));
        let mut ambra = Ambra::new(&node, 1, String::new());
        fund(&mut node, &mut ambra, &producer);
        bond(&node, &mut ambra, &producer);
        let esplora = KitEsplora::start(&node);
        let net = ambra.chain.network;
        let staker = ambra.staker.clone();
        let (_, pool) = random_key();
        ambra.wollet = esplora.scanned(net);
        let full = staking::plan_join(&ambra.key_coins(), &ambra.fee);
        // A record paying 10 atoms, which the node refuses below its relay floor.
        let shape = staking::JoinShape { coin: None, payment: full.payment, record: full.payment - 10, fee: 10 };
        let pay = ambra.pay_as_the_app(shape.payment);
        let low = StakeFee::new(1, sequence_rate(&node, ambra.asset()).unwrap()).unwrap();
        let t = staking::try_join_with_signed(&ambra.chain, &ambra.esplora, &pay, &ambra.staker_secret, &pool, &low, &shape)
            .expect("an answer");
        assert_eq!((t.payment, t.record_outcome), (staking::StepOutcome::Accepted, staking::StepOutcome::Refused), "{rule}");
        let why = t.reason.clone().expect("the node's reason");
        assert!(!t.conflict, "{rule}: {why}");
        println!("{rule}: the record refused: {why}");
        assert!(node.produce(&producer).contains(&pay.txid()));
        ambra.applied(&pay);
        let before = esplora.scanned(net).balance().unwrap().get(&ambra.asset()).copied().unwrap_or(0);
        // Join again from the family: its payment in a block, so its record coin, whole.
        ambra.wollet = esplora.scanned(net);
        let earlier = staking::FamilyJoin {
            record: Some(t.record.clone()),
            record_coin: Some(format!("{}:{}", t.coin.txid, t.coin.vout)),
            pay: Some(pay.txid().to_string()),
            pay_ins: t.payment_coins.clone(),
        };
        let anchor = staking::FamilyAnchor {
            record_coin: Some(t.coin.clone()),
            has_pay: true,
            pay_readable: true,
            pay_ins: vec![],
        };
        let next = staking::plan_join_in(&ambra.key_coins(), Some(&anchor), &ambra.fee).unwrap();
        assert!(next.forced.is_empty());
        let coin = next.shape.coin.clone().expect("the join again spends the family's coin");
        assert_eq!((coin.txid, coin.vout), (t.coin.txid, t.coin.vout), "{rule}: that coin");
        assert_eq!(next.shape.payment, 0, "{rule}: nothing more is paid");
        let b = staking::build_join_from_coin(&ambra.chain, &ambra.esplora, &ambra.staker_secret, &pool, &ambra.fee, &next.shape)
            .unwrap();
        let sent = staking::send_join(&ambra.esplora, &b, &[earlier]).unwrap();
        assert!(sent.reason.is_none(), "{rule}: {:?}", sent.reason);
        let record = sent.record.clone();
        assert!(node.produce(&producer).iter().any(|x| x.to_string() == record));
        assert_eq!(node.delegation_of(&staker), Some(pool.to_hex()));
        let after = esplora.scanned(net).balance().unwrap().get(&ambra.asset()).copied().unwrap_or(0);
        println!("{rule}: record refused, payment {} out; the next join {record} used its coin; balance {before} -> {after}", pay.txid());
    }
}

/// A join whose answers were both lost and whose payment never reached the node: its note waits,
/// naming the payment's coins. Sending all of the wallet's tSEQ to itself spends them; once that
/// is in a block the payment, and so the record, cannot exist. Each phase is recorded for the
/// app's reading of the note.
#[test]
fn a_join_whose_answers_are_lost_ends_with_the_way_out() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        let (producer_sk, producer_pub) = random_key();
        let producer = wif(&producer_sk);
        let mut node = Node::start(&format!("ambra_answers_lost_{i}"), chain_args(&producer_pub, &extra));
        let mut ambra = Ambra::new(&node, 1, String::new());
        ambra.chain.statement_blocks = 2;
        fund(&mut node, &mut ambra, &producer);
        bond(&node, &mut ambra, &producer);
        let esplora = KitEsplora::start(&node);
        let net = ambra.chain.network;
        let (_, pool) = random_key();
        ambra.wollet = esplora.scanned(net);
        let shape = staking::plan_join(&ambra.key_coins(), &ambra.fee);
        let pay = ambra.pay_as_the_app(shape.payment);
        let at = node.tip();
        // An explorer's 400 of its own, nothing passed on: not known, never refused.
        garbled_posts().lock().unwrap().insert(node.port);
        let g = staking::try_join_with_signed(&ambra.chain, &ambra.esplora, &pay, &ambra.staker_secret, &pool, &ambra.fee, &shape)
            .expect("an answer");
        garbled_posts().lock().unwrap().remove(&node.port);
        assert_eq!((g.payment, g.record_outcome), (staking::StepOutcome::Unknown, staking::StepOutcome::Unknown), "{rule}: a 400 of its own");
        lost_posts().lock().unwrap().insert(node.port);
        let t = staking::try_join_with_signed(&ambra.chain, &ambra.esplora, &pay, &ambra.staker_secret, &pool, &ambra.fee, &shape)
            .expect("an answer");
        lost_posts().lock().unwrap().remove(&node.port);
        assert_eq!((t.payment, t.record_outcome), (staking::StepOutcome::Unknown, staking::StepOutcome::Unknown), "{rule}");
        let pay_id = pay.txid().to_string();
        let first = t.payment_coins[0].clone();
        let (ft, fv) = first.split_once(':').unwrap();
        let fv: u32 = fv.parse().unwrap();
        let txids = [t.record.as_str(), pay_id.as_str()];
        let mut phases = vec![tape_phase(&mut ambra, &esplora, &[&pool], "lost", &txids, (ft, fv))];
        node.produce(&producer);
        node.produce(&producer);
        phases.push(tape_phase(&mut ambra, &esplora, &[&pool], "past", &txids, (ft, fv)));
        // The way out: Max of tSEQ to the wallet's own address in the clear.
        let own = ambra.wollet.address(Some(0)).unwrap().address().to_unconfidential();
        let drain = max_once(&node, &mut ambra, &esplora, &own, &format!("{rule}: the way out"));
        assert!(
            drain.input.iter().any(|x| format!("{}:{}", x.previous_output.txid, x.previous_output.vout) == first),
            "{rule}: it spends the payment's coin"
        );
        assert!(node.produce(&producer).contains(&drain.txid()));
        assert!(staking::spender_in_block(&ambra.esplora, &drain.txid().to_string(), ft, fv).unwrap());
        assert_eq!(staking::tx_status(&ambra.esplora, &pay_id).unwrap(), (false, false), "{rule}: the payment in no block");
        let txids = [t.record.as_str(), pay_id.as_str(), &drain.txid().to_string()];
        phases.push(tape_phase(&mut ambra, &esplora, &[&pool], "drained", &txids, (ft, fv)));
        write_tape(
            &format!("lost_{i}"),
            &json!({ "rule": rule, "note": { "txid": t.record, "expiry": t.expiry, "kind": "join", "signer": pool.to_hex(), "coin": format!("{}:{}", t.coin.txid, t.coin.vout), "at": at, "pay": pay_id, "payIns": t.payment_coins }, "phases": phases }),
        );
        println!("{rule}: both answers lost, payment {pay_id} never out; the way out {} spent its coin in a block", drain.txid());
    }
}

/// A node, a funded and bonded wallet, its explorer, and a pool, for one die-and-read case.
fn die_case(name: &str, extra: &[String]) -> (Node, Ambra, KitEsplora, String, Vec<u8>) {
    let (producer_sk, producer_pub) = random_key();
    let producer = wif(&producer_sk);
    let mut node = Node::start(name, chain_args(&producer_pub, extra));
    let mut ambra = Ambra::new(&node, 1, String::new());
    if let Some(h) = extra.iter().find_map(|a| a.strip_prefix("-posstakeauthheight=")) {
        ambra.chain.statements_from = if node_has_the_rule() { h.parse().unwrap() } else { 0 };
    }
    fund(&mut node, &mut ambra, &producer);
    bond(&node, &mut ambra, &producer);
    let esplora = KitEsplora::start(&node);
    let (_, pool) = random_key();
    ambra.wollet = esplora.scanned(ambra.chain.network);
    (node, ambra, esplora, producer, pool)
}

/// The note the app writes from a join built and signed, before anything is sent.
fn built_note(b: &staking::JoinBuilt, pool: &[u8], at: u32) -> Json {
    json!({
        "txid": b.record, "expiry": b.expiry, "kind": "join", "signer": pool.to_hex(),
        "coin": format!("{}:{}", b.coin.txid, b.coin.vout), "at": at,
        "pay": b.payment_txid, "payIns": b.payment_coins,
    })
}

/// The app dies at each point of a join, its note already written whole from what was built: the
/// chain's facts end the note in each case, and the way out works. Each case runs on its own node,
/// and its phases are recorded for the app's reading of the note:
/// - "noted": nothing sent; all of the wallet's tSEQ sent to itself spends the payment's coins;
/// - "paid": the payment sent and mined, the record not; draining the payment's output ends it;
/// - "paid_then_record": the same, and the record sent later and mined: in the pool;
/// - "mined": both sent and mined while the app was gone: in the pool, nothing said;
/// - "coin_mined": a join from a coin at the staking address sent and mined: in the pool.
/// What is sent is the very transaction noted: its bytes give the id the note keeps.
#[test]
fn a_join_noted_whole_ends_wherever_the_app_died() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        let read = |a: &mut Ambra, e: &KitEsplora, pool: &[u8], name: &str, b: &staking::JoinBuilt, more: &[String], coin: &str| {
            let mut ids = vec![b.record.clone()];
            ids.extend(b.payment_txid.clone());
            ids.extend(more.iter().cloned());
            let ids: Vec<&str> = ids.iter().map(|s| s.as_str()).collect();
            let (t, v) = coin.split_once(':').unwrap();
            tape_phase(a, e, &[pool], name, &ids, (t, v.parse().unwrap()))
        };
        // "noted": nothing sent, then the way out.
        {
            let (node, mut ambra, esplora, producer, pool) = die_case(&format!("ambra_die_noted_{i}"), &extra);
            let shape = staking::plan_join(&ambra.key_coins(), &ambra.fee);
            let pay = ambra.pay_as_the_app(shape.payment);
            let at = node.tip();
            let b = staking::build_join_with_signed(&ambra.chain, &ambra.esplora, &pay, &ambra.staker_secret, &pool, &ambra.fee, &shape)
                .unwrap();
            assert!(node.rpc("getrawmempool", json!([])).as_array().unwrap().is_empty(), "{rule}: built, nothing sent");
            assert_eq!(decode(b.payment_hex.as_ref().unwrap()).txid().to_string(), *b.payment_txid.as_ref().unwrap());
            assert_eq!(decode(&b.record_hex).txid().to_string(), b.record);
            let first = b.payment_coins[0].clone();
            let mut phases = vec![read(&mut ambra, &esplora, &pool, "noted", &b, &[], &first)];
            let own = ambra.wollet.address(Some(0)).unwrap().address().to_unconfidential();
            let drain = max_once(&node, &mut ambra, &esplora, &own, &format!("{rule}: the way out"));
            assert!(node.produce(&producer).contains(&drain.txid()));
            phases.push(read(&mut ambra, &esplora, &pool, "drained", &b, &[drain.txid().to_string()], &first));
            write_tape(&format!("die_noted_{i}"), &json!({ "rule": rule, "note": built_note(&b, &pool, at), "phases": phases }));
        }
        // "paid": the payment out and mined, the record never sent; then drained, or the record
        // sent later.
        for later in [false, true] {
            let (node, mut ambra, esplora, producer, pool) = die_case(&format!("ambra_die_paid_{i}_{later}"), &extra);
            let shape = staking::plan_join(&ambra.key_coins(), &ambra.fee);
            let pay = ambra.pay_as_the_app(shape.payment);
            let at = node.tip();
            let b = staking::build_join_with_signed(&ambra.chain, &ambra.esplora, &pay, &ambra.staker_secret, &pool, &ambra.fee, &shape)
                .unwrap();
            node.send(b.payment_hex.as_ref().unwrap());
            node.produce(&producer);
            let coin = format!("{}:{}", b.coin.txid, b.coin.vout);
            let mut phases = vec![read(&mut ambra, &esplora, &pool, "paid", &b, &[], &coin)];
            if later {
                assert_eq!(node.send(&b.record_hex).to_string(), b.record, "{rule}: the very record noted");
                assert!(node.produce(&producer).iter().any(|x| x.to_string() == b.record));
                phases.push(read(&mut ambra, &esplora, &pool, "record_mined", &b, &[], &coin));
                assert_eq!(node.delegation_of(&ambra.staker), Some(pool.to_hex()));
            } else {
                ambra.applied(&pay);
                let own = ambra.wollet.address(Some(0)).unwrap().address().to_unconfidential();
                let drain = max_once(&node, &mut ambra, &esplora, &own, &format!("{rule}: the way out after the payment"));
                assert!(drain.input.iter().any(|x| x.previous_output == OutPoint::new(b.coin.txid, b.coin.vout)));
                assert!(node.produce(&producer).contains(&drain.txid()));
                phases.push(read(&mut ambra, &esplora, &pool, "drained", &b, &[drain.txid().to_string()], &coin));
            }
            let name = if later { "die_paid_then_record" } else { "die_paid" };
            write_tape(&format!("{name}_{i}"), &json!({ "rule": rule, "note": built_note(&b, &pool, at), "phases": phases }));
        }
        // "mined": both sent and mined while the app was gone.
        {
            let (node, mut ambra, esplora, producer, pool) = die_case(&format!("ambra_die_mined_{i}"), &extra);
            let shape = staking::plan_join(&ambra.key_coins(), &ambra.fee);
            let pay = ambra.pay_as_the_app(shape.payment);
            let at = node.tip();
            let b = staking::build_join_with_signed(&ambra.chain, &ambra.esplora, &pay, &ambra.staker_secret, &pool, &ambra.fee, &shape)
                .unwrap();
            let t = staking::send_join(&ambra.esplora, &b, &[]).unwrap();
            assert_eq!(t.record, b.record);
            assert!(node.produce(&producer).iter().any(|x| x.to_string() == b.record));
            let coin = format!("{}:{}", b.coin.txid, b.coin.vout);
            let phases = vec![read(&mut ambra, &esplora, &pool, "mined", &b, &[], &coin)];
            write_tape(&format!("die_mined_{i}"), &json!({ "rule": rule, "note": built_note(&b, &pool, at), "phases": phases }));
        }
        // "coin_mined": a join from a coin at the staking address (an earlier payment), sent and
        // mined while the app was gone.
        {
            let (node, mut ambra, esplora, producer, pool) = die_case(&format!("ambra_die_coin_{i}"), &extra);
            let atoms = ambra.join_payment(&node);
            let staker = ambra.staker.clone();
            let pay = ambra.pset_tx(staking::add_delegation_authorization(TxBuilder::new(ambra.chain.network), &staker, atoms));
            node.send(&hex_of(&pay));
            node.produce(&producer);
            ambra.wollet = esplora.scanned(ambra.chain.network);
            let shape = staking::plan_join(&ambra.key_coins(), &ambra.fee);
            assert!(shape.coin.is_some(), "{rule}: from the coin");
            let at = node.tip();
            let b = staking::build_join_from_coin(&ambra.chain, &ambra.esplora, &ambra.staker_secret, &pool, &ambra.fee, &shape).unwrap();
            assert!(b.payment_hex.is_none());
            staking::send_join(&ambra.esplora, &b, &[]).unwrap();
            assert!(node.produce(&producer).iter().any(|x| x.to_string() == b.record));
            let coin = format!("{}:{}", b.coin.txid, b.coin.vout);
            let phases = vec![read(&mut ambra, &esplora, &pool, "mined", &b, &[], &coin)];
            write_tape(&format!("die_coin_mined_{i}"), &json!({ "rule": rule, "note": built_note(&b, &pool, at), "phases": phases }));
        }
        println!("{rule}: the app dying after the note, after the payment, and after both: each case recorded");
    }
}

/// A join's payment as the app builds it for a live family (`api::join_payment`): every coin of
/// `forced` spent, then the fewest others that cover it, none of `skip`.
fn pay_forced(ambra: &mut Ambra, atoms: u64, forced: &[OutPoint], skip: &[OutPoint]) -> Transaction {
    let funds = staking::payment_utxos(&ambra.wollet, ambra.asset()).unwrap();
    let all = ambra.wollet.spendable_utxos().unwrap();
    let forced: Vec<(OutPoint, u64)> = forced
        .iter()
        .map(|o| (*o, all.iter().find(|u| u.outpoint == *o).expect("the family's coin is the wallet's").unblinded.value))
        .collect();
    let candidates: Vec<_> = funds.candidates.iter().filter(|c| !skip.contains(&c.0)).cloned().collect();
    let staker = ambra.staker.clone();
    let network = ambra.chain.network;
    let least_fee = ambra.fee.atoms(staking::LEAST_PAYMENT_VB);
    staking::pay_with(&forced, &candidates, None, atoms, least_fee, |picked| {
        ambra
            .try_pset_tx(staking::add_delegation_authorization(TxBuilder::new(network), &staker, atoms).set_wallet_utxos(picked))
            .map_err(|e| anyhow::anyhow!(e))
    })
    .unwrap()
}

fn point(o: &str) -> OutPoint {
    let (t, v) = o.split_once(':').unwrap();
    OutPoint::new(Txid::from_str(t).unwrap(), v.parse().unwrap())
}

/// A first join to `pool` as the app builds it, nothing sent, its payment spending none of `skip`.
fn first_join(ambra: &mut Ambra, pool: &[u8], skip: &[OutPoint]) -> staking::JoinBuilt {
    let shape = staking::plan_join(&ambra.key_coins(), &ambra.fee);
    assert!(shape.coin.is_none(), "a first join pays");
    let pay = pay_forced(ambra, shape.payment, &[], skip);
    staking::build_join_with_signed(&ambra.chain, &ambra.esplora, &pay, &ambra.staker_secret, pool, &ambra.fee, &shape).unwrap()
}

/// A live family's newest join as the app reads it (`api::anchor_of`): its record coin, and whether
/// its payment can be read anywhere.
fn anchor_for(ambra: &Ambra, j: &staking::JoinBuilt) -> staking::FamilyAnchor {
    let readable = j.payment_txid.as_ref().is_some_and(|p| staking::tx_status(&ambra.esplora, p).unwrap().0);
    staking::FamilyAnchor {
        record_coin: Some(j.coin.clone()),
        has_pay: j.payment_txid.is_some(),
        pay_readable: readable,
        pay_ins: j.payment_coins.iter().map(|c| point(c)).collect(),
    }
}

/// A join made again from a live family to `pool`, planned and built as the app does (R3).
fn join_again(ambra: &mut Ambra, anchor: &staking::FamilyAnchor, pool: &[u8]) -> staking::JoinBuilt {
    let plan = staking::plan_join_in(&ambra.key_coins(), Some(anchor), &ambra.fee).unwrap();
    match plan.shape.coin {
        Some(_) => {
            assert!(plan.forced.is_empty());
            staking::build_join_from_coin(&ambra.chain, &ambra.esplora, &ambra.staker_secret, pool, &ambra.fee, &plan.shape).unwrap()
        }
        None => {
            let pay = pay_forced(ambra, plan.shape.payment, &plan.forced, &[]);
            staking::build_join_with_signed(&ambra.chain, &ambra.esplora, &pay, &ambra.staker_secret, pool, &ambra.fee, &plan.shape)
                .unwrap()
        }
    }
}

/// Send `b` with every answer lost: the explorer passes nothing on, as when it went to a node that
/// is not connected to this one.
fn send_lost(node: &Node, ambra: &Ambra, b: &staking::JoinBuilt) {
    lost_posts().lock().unwrap().insert(node.port);
    let t = staking::send_join(&ambra.esplora, b, &[]).unwrap();
    lost_posts().lock().unwrap().remove(&node.port);
    assert_eq!(t.record_outcome, staking::StepOutcome::Unknown);
    assert!(node.rpc("getrawmempool", json!([])).as_array().unwrap().is_empty(), "nothing reached this node");
}

/// Send `b` with its family: taken by the node.
fn send_taken(ambra: &Ambra, b: &staking::JoinBuilt, family: &[staking::FamilyJoin]) {
    let t = staking::send_join(&ambra.esplora, b, family).unwrap();
    assert!(t.reason.is_none(), "taken: {:?}", t.reason);
    assert_eq!(t.record_outcome, staking::StepOutcome::Accepted);
}

/// The transactions a join sends: its payment, if any, then its record.
fn join_txs(b: &staking::JoinBuilt) -> Vec<Transaction> {
    b.payment_hex.iter().map(|h| decode(h)).chain([decode(&b.record_hex)]).collect()
}

/// Leave the pool now: the record in force spent, in a block.
fn leave_now(node: &Node, ambra: &mut Ambra, esplora: &KitEsplora, producer: &str) {
    ambra.wollet = esplora.scanned(ambra.chain.network);
    spend(node, ambra, producer, None, "leave");
    assert_eq!(node.delegation_of(&ambra.staker), None);
}

/// What a block makes of `txs` forced into it, as another node's block would carry them; any of
/// them already on the chain (a payment built again byte for byte) is left out.
fn forced(node: &Node, producer: &str, txs: Vec<Transaction>) -> Result<(), String> {
    // The txindex also finds a transaction in a replaced block: left out only when the active chain
    // holds it (a confirmation), so a transaction of a replaced block is forced again.
    let confirmed = |id: &str| node.try_rpc_tx(id).is_some_and(|j| j["confirmations"].as_u64().unwrap_or(0) > 0);
    let txs: Vec<Transaction> = txs.into_iter().filter(|t| !confirmed(&t.txid().to_string())).collect();
    assert!(!txs.is_empty(), "something to force");
    // A transaction forced without its unmined parent is refused for the missing parent whatever
    // the rule does: that shape proves nothing, so it is never forced.
    let ids: BTreeSet<Txid> = txs.iter().map(|t| t.txid()).collect();
    for t in &txs {
        for i in &t.input {
            let parent = i.previous_output.txid;
            assert!(
                ids.contains(&parent) || confirmed(&parent.to_string()),
                "{} forced without its parent {parent}, which is in no block: force them together",
                t.txid()
            );
        }
    }
    node.block_verdicts(producer, &[txs]).remove(0)
}

/// Split one coin of `atoms` off to the wallet itself, in a block: a second coin to pay from.
fn split_off(node: &Node, ambra: &mut Ambra, esplora: &KitEsplora, producer: &str, atoms: u64, index: u32) -> OutPoint {
    let own = ambra.wollet.address(Some(index)).unwrap().address().to_unconfidential();
    let asset = ambra.asset();
    let tx = ambra.pset_tx(TxBuilder::new(ambra.chain.network).add_explicit_recipient(&own, atoms, asset).unwrap());
    let id = node.send(&hex_of(&tx));
    assert!(node.produce(producer).contains(&id));
    ambra.wollet = esplora.scanned(ambra.chain.network);
    let v = tx.output.iter().position(|o| o.script_pubkey == own.script_pubkey() && o.value.explicit() == Some(atoms)).unwrap();
    OutPoint::new(id, v as u32)
}

/// Lost answers, then Join again: the join again spends the same coins as the noted payment, so
/// once it is in a block and left, the earlier join forced into a block is refused as
/// `bad-txns-inputs-missingorspent`. Without R3 (a join again from other coins, sent with no family
/// check), the earlier join is accepted after the leave: a second membership the person did not
/// ask for. The family check on the signed bytes refuses that join before anything is sent.
#[test]
fn a_join_again_after_lost_answers_spends_the_same_coins() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        for with_r3 in [true, false] {
            let (node, mut ambra, esplora, producer, pool_p) = die_case(&format!("ambra_again_lost_{i}_{with_r3}"), &extra);
            let (_, pool_q) = random_key();
            // A second coin, so a payment from other coins can be made.
            let atoms = ambra.join_payment(&node) * 3;
            let spare = split_off(&node, &mut ambra, &esplora, &producer, atoms, 9);
            let b1 = first_join(&mut ambra, &pool_p, &[spare]);
            send_lost(&node, &ambra, &b1);
            let family = vec![b1.as_family_join()];
            let anchor = anchor_for(&ambra, &b1);
            assert!(anchor.has_pay && !anchor.pay_readable, "{rule}: the payment can be read nowhere");
            let b2 = if with_r3 {
                let b2 = join_again(&mut ambra, &anchor, &pool_q);
                let ins: BTreeSet<_> = b2.payment_coins.iter().cloned().collect();
                assert!(b1.payment_coins.iter().all(|c| ins.contains(c)), "{rule}: the same coins as the noted payment");
                send_taken(&ambra, &b2, &family);
                b2
            } else {
                let b2 = first_join(&mut ambra, &pool_q, &anchor.pay_ins);
                let t = staking::send_join(&ambra.esplora, &b2, &family);
                assert!(t.is_err(), "{rule}: the family check refuses a join that does not conflict");
                assert!(node.rpc("getrawmempool", json!([])).as_array().unwrap().is_empty(), "{rule}: nothing sent");
                send_taken(&ambra, &b2, &[]);
                b2
            };
            assert!(node.produce(&producer).iter().any(|t| t.to_string() == b2.record));
            assert_eq!(node.delegation_of(&ambra.staker), Some(pool_q.to_hex()));
            leave_now(&node, &mut ambra, &esplora, &producer);
            let verdict = forced(&node, &producer, join_txs(&b1));
            println!("{rule}, R3 {with_r3}: the earlier join forced after the leave: {verdict:?}");
            if with_r3 {
                assert!(verdict.as_ref().unwrap_err().contains("bad-txns-inputs-missingorspent"), "{rule}: {verdict:?}");
            } else {
                assert_eq!(verdict, Ok(()), "{rule}: without R3 the earlier join is a second membership");
            }
        }
    }
}

/// A join again that adds a coin after the rate rose (its family's coin no longer covers it), then a
/// Send of the added coin alone in a block, which ends that join: the family stays live by the
/// first, and the next join, through the app's own plan, still spends the first's coin; forcing the
/// first after a leave fails by R3 alone (the second shares that coin, and its added one is spent).
#[test]
fn a_join_again_that_adds_a_coin_still_spends_the_first() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        let (node, mut ambra, esplora, producer, pool) = die_case(&format!("ambra_again_added_{i}"), &extra);
        let net = ambra.chain.network;
        let (a, b1) = tight_join(&node, &mut ambra, &esplora, &producer, &pool);
        // The rate rises: tSEQ is worth a tenth, so fees take ten times the atoms.
        let rate = sequence_rate(&node, ambra.asset()).unwrap();
        ambra.set_sequence_rate(&node, rate / 10);
        let b2 = { let a = anchor_for(&ambra, &b1); join_again(&mut ambra, &a, &pool) };
        assert!(b2.payment_coins.contains(&format!("{}:{}", a.txid, a.vout)), "{rule}: the first's coin");
        assert!(b2.payment_coins.len() > 1, "{rule}: a coin added");
        send_lost(&node, &ambra, &b2);
        // The added coin, sent alone to the wallet itself, in a block: the second join cannot be.
        let added = b2.payment_coins.iter().map(|c| point(c)).find(|o| *o != a).unwrap();
        let own = ambra.wollet.address(Some(11)).unwrap().address().to_unconfidential();
        let send = ambra.pset_tx(TxBuilder::new(net).add_explicit_recipient(&own, 1000, ambra.asset()).unwrap().set_wallet_utxos(vec![added]));
        let send_id = node.send(&hex_of(&send));
        assert!(node.produce(&producer).contains(&send_id));
        ambra.wollet = esplora.scanned(net);
        // The family is live by the first join: the next spends its coin.
        let family = vec![b1.as_family_join(), b2.as_family_join()];
        // Through the app's own plan: the newest join's coins are gone (C sent alone), so it falls
        // back to the first join, whose coin is still the wallet's.
        let b3 = join_as_app(&mut ambra, &family, &pool).expect("the app's plan falls back to the first join");
        assert!(b3.payment_coins.contains(&format!("{}:{}", a.txid, a.vout)), "{rule}: still the first's coin");
        send_taken(&ambra, &b3, &family);
        assert!(node.produce(&producer).iter().any(|t| t.to_string() == b3.record));
        leave_now(&node, &mut ambra, &esplora, &producer);
        // The first: refused by R3 alone, its one coin being the third join's.
        let verdict = forced(&node, &producer, join_txs(&b1));
        println!("{rule}: the first join forced after the leave: {verdict:?}");
        assert!(verdict.unwrap_err().contains("bad-txns-inputs-missingorspent"), "{rule}: the first");
        // The second can never come back either, for two reasons at once: its first coin is the
        // third join's (R3) and its added coin is the Send's. What this case proves of it is that
        // the plan fell back to the first join and still spent the coin the second shares with it.
        let first_coin = format!("{}:{}", a.txid, a.vout);
        assert!(b2.payment_coins.contains(&first_coin) && b3.payment_coins.contains(&first_coin), "{rule}: the coin R3 shares");
        let verdict = forced(&node, &producer, join_txs(&b2));
        println!("{rule}: the second join (its coins: the third's and the Send's) forced after the leave: {verdict:?}");
        assert!(verdict.unwrap_err().contains("bad-txns-inputs-missingorspent"), "{rule}: the second");
    }
}

/// A first join paid from one coin just large enough, its answers lost: the coin, and the join.
fn tight_join(node: &Node, ambra: &mut Ambra, esplora: &KitEsplora, producer: &str, pool: &[u8]) -> (OutPoint, staking::JoinBuilt) {
    let need = ambra.join_payment(node) + ambra.fee.atoms(staking::LEAST_PAYMENT_VB) * 4;
    let a = split_off(node, ambra, esplora, producer, need, 9);
    let shape = staking::plan_join(&ambra.key_coins(), &ambra.fee);
    let others: Vec<OutPoint> = ambra.wollet.spendable_utxos().unwrap().iter().map(|u| u.outpoint).filter(|o| *o != a).collect();
    let pay = pay_forced(ambra, shape.payment, &[a], &others);
    assert_eq!(pay.input.len(), 1);
    let b1 = staking::build_join_with_signed(&ambra.chain, &ambra.esplora, &pay, &ambra.staker_secret, pool, &ambra.fee, &shape).unwrap();
    send_lost(node, ambra, &b1);
    (a, b1)
}

/// Three joins again in a row (the first after a rate rise adds a coin), each to another pool and
/// each spending a coin every earlier record of the family spends. A join that spends the added
/// coin and not the first's conflicts with the newest only: the family check refuses it; sent
/// anyway (only the newest checked), the first join is accepted after a leave.
#[test]
fn three_joins_again_each_conflict_with_every_earlier() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        for every in [true, false] {
            let (node, mut ambra, esplora, producer, pool) = die_case(&format!("ambra_again_three_{i}_{every}"), &extra);
            let (a, b1) = tight_join(&node, &mut ambra, &esplora, &producer, &pool);
            let rate = sequence_rate(&node, ambra.asset()).unwrap();
            ambra.set_sequence_rate(&node, rate / 10);
            let mut family = vec![b1.as_family_join()];
            let mut last = b1.clone();
            for _ in 0..3 {
                let (_, to) = random_key();
                let b = { let an = anchor_for(&ambra, &last); join_again(&mut ambra, &an, &to) };
                assert!(b.payment_coins.contains(&format!("{}:{}", a.txid, a.vout)), "{rule}: the first's coin");
                assert!(staking::conflicts_with_every(&b.as_family_join(), &family).is_ok(), "{rule}");
                send_lost(&node, &ambra, &b);
                family.push(b.as_family_join());
                last = b;
            }
            let added = family[1].pay_ins.iter().map(|c| point(c)).find(|o| *o != a).expect("the first join again added a coin");
            // A join spending the added coin and never the first's.
            let b4 = {
                let shape = staking::plan_join(&ambra.key_coins(), &ambra.fee);
                let pay = pay_forced(&mut ambra, shape.payment, &[added], &[a]);
                staking::build_join_with_signed(&ambra.chain, &ambra.esplora, &pay, &ambra.staker_secret, &pool, &ambra.fee, &shape).unwrap()
            };
            let j4 = b4.as_family_join();
            assert!(staking::joins_conflict(&j4, family.last().unwrap(), &family), "{rule}: with the newest");
            assert!(!staking::joins_conflict(&j4, &family[0], &family), "{rule}: never with the first");
            assert!(staking::send_join(&ambra.esplora, &b4, &family).is_err(), "{rule}: refused by the family check");
            assert!(node.rpc("getrawmempool", json!([])).as_array().unwrap().is_empty(), "{rule}: nothing sent");
            let sent = if every {
                let b = { let an = anchor_for(&ambra, &last); join_again(&mut ambra, &an, &pool) };
                send_taken(&ambra, &b, &family);
                b
            } else {
                // Only the newest checked.
                staking::conflicts_with_every(&j4, &family[family.len() - 1..]).unwrap();
                send_taken(&ambra, &b4, &[]);
                b4
            };
            assert!(node.produce(&producer).iter().any(|t| t.to_string() == sent.record));
            leave_now(&node, &mut ambra, &esplora, &producer);
            let verdict = forced(&node, &producer, join_txs(&b1));
            println!("{rule}, every earlier checked {every}: the first join forced after the leave: {verdict:?}");
            if every {
                assert!(verdict.unwrap_err().contains("bad-txns-inputs-missingorspent"), "{rule}");
            } else {
                assert_eq!(verdict, Ok(()), "{rule}: an earlier one accepted after the leave");
            }
        }
    }
}

/// A coin at the staking address in a join's range (a pool's payout) while a family is live: the
/// join again does not use it, where a first join would. A stranger's unconfirmed payment to the
/// staking address is never a noted step (R7), and no record spends it.
#[test]
fn a_live_family_uses_only_its_own_coins() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        let (producer_sk, producer_pub) = random_key();
        let producer = wif(&producer_sk);
        let mut node = Node::start(&format!("ambra_again_payout_{i}"), chain_args(&producer_pub, &extra));
        let mut ambra = Ambra::new(&node, 1, String::new());
        let asset = ambra.asset();
        let (stranger_sk, stranger_pub) = random_key();
        let stranger_spk = lwk_wollet::sequentia_delegation::p2wpkh_script_pubkey(&stranger_pub);
        fund_with(&mut node, &mut ambra, &producer, vec![explicit(asset, 5 * COIN, stranger_spk.clone())]);
        bond(&node, &mut ambra, &producer);
        let esplora = KitEsplora::start(&node);
        let net = ambra.chain.network;
        let (_, pool) = random_key();
        ambra.wollet = esplora.scanned(net);
        let funding = chain_txs_of(&node).into_iter().find(|tx| tx.output.iter().any(|o| o.script_pubkey == stranger_spk)).unwrap();
        let vout = funding.output.iter().position(|o| o.script_pubkey == stranger_spk).unwrap() as u32;
        let stranger_pays = |prev: OutPoint, value: u64, outputs: Vec<TxOut>| {
            let mut tx = Transaction {
                version: 2,
                lock_time: LockTime::ZERO,
                input: vec![TxIn {
                    previous_output: prev,
                    is_pegin: false,
                    script_sig: Script::new(),
                    sequence: Sequence::from_consensus(0xffff_fffd),
                    asset_issuance: Default::default(),
                    witness: TxInWitness::default(),
                }],
                output: outputs,
            };
            sign_key_coin_input(&mut tx, 0, value, &stranger_sk).unwrap();
            tx
        };
        let b1 = first_join(&mut ambra, &pool, &[]);
        send_lost(&node, &ambra, &b1);
        // A payout in range at the staking address, in a block, from coins not the wallet's.
        let key_spk = lwk_wollet::sequentia_delegation::p2wpkh_script_pubkey(&ambra.staker);
        let payout = staking::pool_costs(&ambra.fee).least_join_coin() + 1000;
        let rest = 5 * COIN - payout - 10_000;
        let paid = stranger_pays(
            OutPoint::new(funding.txid(), vout),
            5 * COIN,
            vec![explicit(asset, payout, key_spk.clone()), explicit(asset, rest, stranger_spk.clone()), TxOut::new_fee(10_000, asset)],
        );
        let paid_id = node.send(&hex_of(&paid));
        assert!(node.produce(&producer).contains(&paid_id));
        ambra.wollet = esplora.scanned(net);
        let coins = ambra.key_coins();
        assert!(coins.iter().any(|c| c.txid == paid_id), "{rule}: the payout is at the staking address");
        assert_eq!(staking::plan_join(&coins, &ambra.fee).coin.map(|c| c.txid), Some(paid_id), "{rule}: a first join would use it");
        let plan = staking::plan_join_in(&coins, Some(&anchor_for(&ambra, &b1)), &ambra.fee).unwrap();
        assert!(plan.shape.coin.is_none(), "{rule}: the join again does not");
        assert!(plan.forced.iter().all(|o| o.txid != paid_id));
        // A stranger's payment to the staking address, not in a block: no step, no record on it.
        let waiting = stranger_pays(
            OutPoint::new(paid_id, 1),
            rest,
            vec![explicit(asset, payout, key_spk.clone()), explicit(asset, rest - payout - 10_000, stranger_spk.clone()), TxOut::new_fee(10_000, asset)],
        );
        let waiting_id = node.send(&hex_of(&waiting));
        ambra.wollet = esplora.scanned(net);
        let steps = steps_of(&ambra);
        assert!(steps.iter().all(|s| s.txid != waiting_id.to_string()), "{rule}: never a noted step: {steps:?}");
        assert!(ambra.key_coins().iter().all(|c| c.txid != waiting_id), "{rule}: never a record's coin");
        println!("{rule}: payout {paid_id} kept out of the join again; the stranger's waiting payment {waiting_id} is no step ({} steps)", steps.len());
    }
}

/// The steps of the staking key this wallet holds that are not in a block (R7).
fn steps_of(ambra: &Ambra) -> Vec<staking::MempoolStep> {
    let txs: Vec<_> = ambra
        .wollet
        .transactions()
        .unwrap()
        .into_iter()
        .map(|t| {
            let own = t.inputs.iter().map(|i| i.is_some()).collect();
            (t.txid, t.height, t.tx, own)
        })
        .collect();
    staking::mempool_steps(&txs, &ambra.staker)
}

/// A note past its last block where the rule binds, the tip then taken back below it: the family is
/// live, and the join again conflicts, so the earlier join forced after a leave is refused. With the
/// note deleted at its expiry (a fresh join from other coins), it is accepted.
#[test]
fn a_note_past_its_last_block_still_guards() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        if rule != "rule from block 1" {
            println!("{rule}: records do not expire here");
            continue;
        }
        for kept in [true, false] {
            let (node, mut ambra, esplora, producer, pool) = die_case(&format!("ambra_again_expiry_{i}_{kept}"), &extra);
            ambra.chain.statement_blocks = 8;
            let atoms = ambra.join_payment(&node) * 3;
            let spare = split_off(&node, &mut ambra, &esplora, &producer, atoms, 9);
            let b1 = first_join(&mut ambra, &pool, &[spare]);
            let expiry = b1.expiry.expect("the rule binds");
            send_lost(&node, &ambra, &b1);
            let start = node.tip();
            while node.tip() <= expiry {
                node.produce(&producer);
            }
            let back_to = node.rpc("getblockhash", json!([start + 1]));
            assert_eq!(forced(&node, &producer, join_txs(&b1)).map_err(|e| e.contains("expired") || e.contains("statement")), Err(true), "{rule}: past its last block");
            // The tip taken back below the expiry.
            node.rpc("invalidateblock", json!([back_to]));
            assert!(node.tip() < expiry);
            ambra.wollet = esplora.scanned(ambra.chain.network);
            // To another pool: built again at the same tip to the same pool, the join would be the
            // earlier one byte for byte.
            let (_, pool_q) = random_key();
            let b2 = if kept {
                let b2 = { let a = anchor_for(&ambra, &b1); join_again(&mut ambra, &a, &pool_q) };
                send_taken(&ambra, &b2, &[b1.as_family_join()]);
                b2
            } else {
                let b2 = first_join(&mut ambra, &pool_q, &b1.payment_coins.iter().map(|c| point(c)).collect::<Vec<_>>());
                send_taken(&ambra, &b2, &[]);
                b2
            };
            assert!(node.produce_rival(&producer).iter().any(|t| t.to_string() == b2.record));
            leave_now(&node, &mut ambra, &esplora, &producer);
            assert!(node.tip() + 1 < expiry);
            let verdict = forced(&node, &producer, join_txs(&b1));
            println!("{rule}, note kept {kept}: the earlier join forced below its expiry after the leave: {verdict:?}");
            if kept {
                assert!(verdict.unwrap_err().contains("bad-txns-inputs-missingorspent"), "{rule}");
            } else {
                assert_eq!(verdict, Ok(()), "{rule}: the note deleted at expiry guards nothing");
            }
        }
    }
}

/// A join again while the earlier record is held at the same node: the exact reject, a conflict,
/// R5's sentence; and the way out (Max of tSEQ to the wallet itself) at that moment. A send that
/// never reaches anything (a connection that never opens) leaves the family live, and the join
/// again goes through.
#[test]
fn a_join_again_while_the_earlier_is_held() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        let (node, mut ambra, esplora, producer, pool) = die_case(&format!("ambra_again_held_{i}"), &extra);
        let net = ambra.chain.network;
        let b1 = first_join(&mut ambra, &pool, &[]);
        // The way out as a reading that does not show the join builds it (the only rows that offer
        // it): Max of tSEQ to the wallet itself, from the coins the join's payment spends.
        let own = ambra.wollet.address(Some(0)).unwrap().address().to_unconfidential();
        let unseen = max_tx(&mut ambra, &own);
        assert!(unseen.input.iter().any(|x| b1.payment_coins.contains(&format!("{}:{}", x.previous_output.txid, x.previous_output.vout))));
        send_taken(&ambra, &b1, &[]);
        // Sent as the Send tab sends it, through the explorer: the node's own answer.
        let why = match staking::send_step(&ambra.esplora, &hex_of(&unseen), &unseen.txid()) {
            staking::Sending::Refused(why) => why,
            other => panic!("{rule}: the way out was not refused: {other:?}"),
        };
        println!("{rule}: the way out while the join is held, built from a reading that does not show it: {why}");
        assert!(staking::refused_for_conflict(&why), "{rule}: a conflict: {why}");
        ambra.wollet = esplora.scanned(net);
        let anchor = anchor_for(&ambra, &b1);
        assert!(anchor.pay_readable);
        // The same join built again (same pool, same tip) is the earlier one itself: taken as held.
        let same = join_again(&mut ambra, &anchor, &pool);
        assert_eq!(same.record, b1.record, "{rule}: byte for byte");
        let t = staking::send_join(&ambra.esplora, &same, &[b1.as_family_join()]).unwrap();
        println!("{rule}: the same join sent again while held: {:?} {:?}", t.record_outcome, t.reason);
        // To another pool: a different record on the same coin.
        let (_, pool_q) = random_key();
        let b2 = join_again(&mut ambra, &anchor, &pool_q);
        assert_eq!((b2.coin.txid, b2.coin.vout), (b1.coin.txid, b1.coin.vout), "{rule}: the family's record coin");
        let t = staking::send_join(&ambra.esplora, &b2, &[b1.as_family_join()]).unwrap();
        println!("{rule}: a join again while the earlier record is held: reason {:?}, conflict {}", t.reason, t.conflict);
        assert!(t.conflict, "{rule}: R5's sentence is shown for {:?}", t.reason);
        // The way out from a reading that shows the held join: it spends none of the family's coins,
        // so the node takes it and the family ends only when the join's own block does.
        let drain = max_tx(&mut ambra, &own);
        let ends = drain.input.iter().any(|x| x.previous_output == OutPoint::new(b1.coin.txid, b1.coin.vout));
        let verdict = node.mempool_verdict(&hex_of(&drain));
        println!("{rule}: the way out from a reading that shows the held join: spends the record's coin {ends}; the node: {verdict:?}");
        assert!(node.produce(&producer).iter().any(|x| x.to_string() == b1.record), "{rule}: the held record is mined");

        // A connection that never opens: nothing reaches the node, and the join again works.
        leave_now(&node, &mut ambra, &esplora, &producer);
        let b3 = first_join(&mut ambra, &pool, &[]);
        let dead = staking::send_join("http://127.0.0.1:9", &b3, &[]);
        println!("{rule}: a send over a connection that never opens: {:?}", dead.as_ref().map(|t| (t.payment, t.record_outcome)));
        assert!(node.rpc("getrawmempool", json!([])).as_array().unwrap().is_empty());
        ambra.wollet = esplora.scanned(net);
        let b4 = { let a = anchor_for(&ambra, &b3); join_again(&mut ambra, &a, &pool) };
        send_taken(&ambra, &b4, &[b3.as_family_join()]);
        assert!(node.produce(&producer).iter().any(|x| x.to_string() == b4.record));
        assert_eq!(node.delegation_of(&ambra.staker), Some(pool.to_hex()));
    }
}

/// Max of tSEQ to `to`, built and checked as the Send tab does, not sent.
fn max_tx(ambra: &mut Ambra, to: &lwk_wollet::elements::Address) -> Transaction {
    let coins = ambra_core::send_max::send_coins(&ambra.wollet, ambra.asset()).unwrap();
    let tx = ambra.pset_tx(ambra_core::send_max::drain(ambra.chain.network, to, &coins).unwrap());
    ambra_core::send_max::checked_drain(&tx, &coins, to).unwrap();
    tx
}

/// A second device that sees the first's payment in the mempool, its record never sent: the step
/// is found (R7), and its join spends that payment's coin, so the first device's record can never
/// be in a block with it.
#[test]
fn a_second_device_joins_from_the_first_devices_payment() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        let (node, mut ambra, esplora, producer, pool) = die_case(&format!("ambra_again_device_{i}"), &extra);
        let net = ambra.chain.network;
        let b1 = first_join(&mut ambra, &pool, &[]);
        node.send(b1.payment_hex.as_ref().unwrap());
        ambra.wollet = esplora.scanned(net);
        let steps = steps_of(&ambra);
        let pay_id = b1.payment_txid.clone().unwrap();
        let step = steps.iter().find(|s| s.txid == pay_id).expect("the first device's payment is a step");
        assert_eq!(step.kind, "payment");
        assert_eq!(step.coin.as_deref(), Some(format!("{}:{}", b1.coin.txid, b1.coin.vout).as_str()));
        assert_eq!(step.pay_ins, b1.payment_coins);
        // Its note, as the app writes it, and the join from it.
        let found = staking::FamilyJoin { record: None, record_coin: step.coin.clone(), pay: Some(pay_id.clone()), pay_ins: step.pay_ins.clone() };
        let anchor = staking::FamilyAnchor { record_coin: Some(b1.coin.clone()), has_pay: true, pay_readable: true, pay_ins: vec![] };
        let b2 = join_again(&mut ambra, &anchor, &pool);
        assert_eq!((b2.coin.txid, b2.coin.vout), (b1.coin.txid, b1.coin.vout), "{rule}: its coin");
        send_taken(&ambra, &b2, &[found]);
        assert!(node.produce(&producer).iter().any(|x| x.to_string() == b2.record));
        let verdict = node.mempool_verdict(&b1.record_hex);
        println!("{rule}: the second device joined from {pay_id}; the first device's record now: {verdict:?}");
        assert!(verdict.is_some());
    }
}

/// A note whose coins differ from the signed bytes: nothing is sent. Every staking transaction the
/// wallet builds signals replacement (read from the bytes): a record, its payment, a move, a leave.
#[test]
fn a_join_is_sent_only_as_noted_and_every_step_signals_replacement() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        let (node, mut ambra, esplora, producer, pool) = die_case(&format!("ambra_as_noted_{i}"), &extra);
        let net = ambra.chain.network;
        let b1 = first_join(&mut ambra, &pool, &[]);
        let mut other = b1.clone();
        other.payment_coins = vec![format!("{}:{}", b1.coin.txid, 7)];
        assert!(staking::send_join(&ambra.esplora, &other, &[]).is_err());
        let mut other = b1.clone();
        other.coin.vout += 1;
        assert!(staking::send_join(&ambra.esplora, &other, &[]).is_err());
        assert!(node.rpc("getrawmempool", json!([])).as_array().unwrap().is_empty(), "{rule}: nothing sent");
        let signals = |hex: &str| decode(hex).input.iter().all(|x| x.sequence.is_rbf());
        let mut seen = vec![("payment", signals(b1.payment_hex.as_ref().unwrap())), ("record", signals(&b1.record_hex))];
        send_taken(&ambra, &b1, &[]);
        node.produce(&producer);
        ambra.wollet = esplora.scanned(net);
        let rec = ambra.find(&[&pool]).expect("in the pool");
        let (_, other_pool) = random_key();
        for (what, to) in [("move", Some(other_pool.clone())), ("leave", None)] {
            let (raw, _) = staking::build_delegation_spend(&ambra.chain, &rec, &ambra.staker_secret, to.clone(), if to.is_some() { Script::new() } else { ambra.address_spk(7) }, node.tip(), &ambra.fee).unwrap();
            seen.push((what, signals(&raw)));
        }
        println!("{rule}: replacement signalled, from the bytes: {seen:?}");
        assert!(seen.iter().all(|(_, s)| *s), "{rule}: {seen:?}");
    }
}

/// The chain setting as a tape's name carries it: `rule_from_1`, `rule_from_1000`, `no_rule`.
fn slug(rule: &str) -> String {
    match rule {
        "rule from block 1" => "rule_from_1".into(),
        "rule from block 1,000" => "rule_from_1000".into(),
        _ => "no_rule".into(),
    }
}

/// Every answer the app's reading of its notes can ask for, as the explorer gives them now: the
/// reading (tip, the record in force, a record waiting), the steps of the key (R7), the status of
/// every transaction the notes, the steps and the spenders name, the spender of every coin they
/// name and whether each spender is in a block. `add`: the notes the app writes before this
/// reading; `notes`: those written before it.
fn tape_all(ambra: &mut Ambra, esplora: &KitEsplora, probes: &[&[u8]], name: &str, notes: &[Json], add: Vec<Json>) -> Json {
    ambra.wollet = esplora.scanned(ambra.chain.network);
    let r = read_state(ambra, probes);
    let steps = steps_of(ambra);
    let mut txids: BTreeSet<String> = BTreeSet::new();
    let mut coins: BTreeSet<String> = BTreeSet::new();
    for n in notes.iter().chain(add.iter()) {
        if let Some(t) = n["txid"].as_str().filter(|t| !t.is_empty()) {
            txids.insert(t.to_string());
        }
        if let Some(p) = n["pay"].as_str() {
            txids.insert(p.to_string());
        }
        if let Some(c) = n["coin"].as_str() {
            coins.insert(c.to_string());
        }
        for c in n["payIns"].as_array().into_iter().flatten() {
            coins.insert(c.as_str().unwrap().to_string());
        }
    }
    for s in &steps {
        txids.insert(s.txid.clone());
        if let Some(c) = &s.coin {
            coins.insert(c.clone());
        }
        coins.extend(s.pay_ins.iter().cloned());
    }
    let mut spender = serde_json::Map::new();
    let mut in_block = serde_json::Map::new();
    for c in &coins {
        let o = point(c);
        let by = staking::coin_spender(&ambra.esplora, &o.txid.to_string(), o.vout).unwrap();
        if let Some(b) = &by {
            txids.insert(b.clone());
            let v = match staking::spender_in_block(&ambra.esplora, b, &o.txid.to_string(), o.vout) {
                Ok(v) => json!(v),
                Err(_) => json!("error"),
            };
            in_block.insert(format!("{b}|{c}"), v);
        }
        spender.insert(c.clone(), json!(by));
    }
    let status: serde_json::Map<String, Json> = txids
        .iter()
        .map(|t| {
            let (k, m) = staking::tx_status(&ambra.esplora, t).unwrap();
            (t.clone(), json!([k, m]))
        })
        .collect();
    let steps_json: Vec<Json> = steps
        .iter()
        .map(|s| json!({"kind": s.kind, "txid": s.txid, "signer": s.signer, "coin": s.coin, "payIns": s.pay_ins}))
        .collect();
    let records: Vec<String> =
        staking::records_in_wallet_history(&ambra.wollet, &ambra.staker).unwrap().into_iter().map(|(_, r)| r.txid).collect();
    json!({
        "phase": name,
        "add": add,
        "read": {
            "tip": r.tip,
            "records": records,
            "live": r.live.as_ref().map(|l| json!({ "txid": l.txid, "vout": l.vout, "value": l.value, "signer": l.signer, "confirmed": l.confirmed })),
            "waiting": r.waiting.as_ref().map(|w| json!({ "txid": w.txid, "signer": w.signer, "expiry": w.expiry, "moves": w.moves, "vout": w.vout, "value": w.value })),
            "joins": r.joins.iter().map(|w| json!({ "txid": w.txid, "signer": w.signer, "expiry": w.expiry, "moves": w.moves, "vout": w.vout, "value": w.value })).collect::<Vec<_>>(),
            "leaving": r.leaving,
            "statementsFrom": ambra.chain.statements_from,
        },
        "steps": steps_json,
        "status": status,
        "spender": spender,
        "inBlock": in_block,
    })
}

/// The note the app writes for a move or a leave before it is sent.
fn step_note(txid: &str, kind: &str, signer: &[u8], coin: &str, expiry: Option<u32>, at: u32) -> Json {
    json!({"txid": txid, "expiry": expiry, "kind": kind, "signer": signer.to_hex(), "coin": coin, "at": at})
}

/// The note the app writes for a join built and signed (`noteBuiltJoin`): with no payment of its
/// own, the family payment that made its record coin, with that payment's coins.
fn join_note(b: &staking::JoinBuilt, pool: &[u8], at: u32, family: &[staking::FamilyJoin]) -> Json {
    let mut n = built_note(b, pool, at);
    if b.payment_txid.is_none() {
        let made = b.coin.txid.to_string();
        if let Some(f) = family.iter().rev().find(|f| f.pay.as_deref() == Some(made.as_str()) && !f.pay_ins.is_empty()) {
            n["pay"] = json!(made);
            n["payIns"] = json!(f.pay_ins);
        }
    }
    n
}

/// A join as the app's notes name it (`familyJoinOf`).
fn family_join_of(n: &Json) -> staking::FamilyJoin {
    let s = |k: &str| n[k].as_str().filter(|v| !v.is_empty()).map(str::to_string);
    staking::FamilyJoin {
        record: s("txid"),
        record_coin: s("coin"),
        pay: s("pay"),
        pay_ins: n["payIns"].as_array().into_iter().flatten().map(|c| c.as_str().unwrap().to_string()).collect(),
    }
}

/// Every block of `from` that `to` lacks, submitted to `to` in height order: two nodes with no link.
fn sync_blocks(from: &Node, to: &Node) {
    for h in 1..=from.tip() {
        let hash = from.rpc("getblockhash", json!([h]));
        if try_rpc(to.port, "getblockheader", json!([hash.clone()])).is_ok() {
            continue;
        }
        let hex = from.rpc("getblock", json!([hash, 0]));
        let r = to.rpc("submitblock", json!([hex]));
        assert!(r.is_null() || r == json!("duplicate") || r == json!("inconclusive"), "submitblock at {h}: {r}");
    }
}

fn mempool_of(node: &Node) -> Vec<String> {
    node.rpc("getrawmempool", json!([])).as_array().unwrap().iter().map(|t| t.as_str().unwrap().to_string()).collect()
}

/// A join of a live family as the app reads it at a join again (`api::anchor_of`): its record coin
/// only when the wallet holds it at the staking key, and whether its payment can be read.
fn anchor_as_app(ambra: &Ambra, j: &staking::FamilyJoin) -> staking::FamilyAnchor {
    let asset = ambra.asset();
    let record_coin = j.record_coin.as_ref().and_then(|c| {
        let o = point(c);
        ambra
            .wollet
            .staking_key_coins()
            .unwrap()
            .into_iter()
            .find(|k| k.outpoint == o && k.asset == asset && !k.confidential)
            .map(|k| staking::KeyCoin { txid: o.txid, vout: o.vout, value: k.value })
    });
    let pay_readable = j.pay.as_ref().is_some_and(|p| staking::tx_status(&ambra.esplora, p).unwrap().0);
    staking::FamilyAnchor { record_coin, has_pay: j.pay.is_some(), pay_readable, pay_ins: j.pay_ins.iter().map(|c| point(c)).collect() }
}

/// A join planned and built as the app does (`api::join_plan` with every live family, then the
/// record from a coin or a payment): the refusal's words when nothing is planned.
fn join_as_app(ambra: &mut Ambra, family: &[staking::FamilyJoin], pool: &[u8]) -> Result<staking::JoinBuilt, String> {
    let anchors: Vec<Vec<staking::FamilyAnchor>> =
        staking::families_of(family).iter().map(|f| f.iter().rev().map(|j| anchor_as_app(ambra, j)).collect()).collect();
    let spendable: BTreeSet<OutPoint> = ambra.wollet.spendable_utxos().unwrap().into_iter().map(|u| u.outpoint).collect();
    let plan = staking::plan_join_families(&ambra.key_coins(), &anchors, &ambra.fee, &|o| spendable.contains(o)).map_err(|e| e.to_string())?;
    match plan.shape.coin {
        Some(_) => staking::build_join_from_coin(&ambra.chain, &ambra.esplora, &ambra.staker_secret, pool, &ambra.fee, &plan.shape)
            .map_err(|e| e.to_string()),
        None => {
            let pay = pay_forced(ambra, plan.shape.payment, &plan.forced, &[]);
            staking::build_join_with_signed(&ambra.chain, &ambra.esplora, &pay, &ambra.staker_secret, pool, &ambra.fee, &plan.shape)
                .map_err(|e| e.to_string())
        }
    }
}

/// The join again as planned before every family's newest joins were weighed: the newest join of
/// the newest family only, its note naming no family payment (the counterfactual).
fn join_as_before(ambra: &mut Ambra, newest: &staking::FamilyJoin) -> Result<staking::JoinPlanned, String> {
    let bare = staking::FamilyJoin { pay: None, pay_ins: vec![], ..newest.clone() };
    let a = anchor_as_app(ambra, if newest.pay.is_some() && newest.record_coin.as_deref().map(|c| c.split(':').next() == newest.pay.as_deref()) == Some(true) { &bare } else { newest });
    staking::plan_join_in(&ambra.key_coins(), Some(&a), &ambra.fee).map_err(|e| e.to_string())
}

/// The first join's record lost while its payment p1 is held; the join
/// again from p1's coin, its answer lost too; then p1 leaves every mempool (the node restarted, its
/// mempool not kept). The join again's note stands on p1's coins: the reading shows Join again,
/// which pays from the coins p1 spent; mined, then left, both earlier records forced into a block
/// are refused. Planned as before (the newest note alone, naming no payment): nothing is planned,
/// for good. The way out in a block ends the family. Each reading is recorded for the app to replay.
#[test]
fn a_join_again_after_its_payment_left_every_mempool() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        for way_out in [false, true] {
            let (mut node, mut ambra, mut esplora, producer, pool_p) = die_case(&format!("ambra_left_{i}_{way_out}"), &extra);
            let net = ambra.chain.network;
            let (_, pool_q) = random_key();
            let at1 = node.tip();
            let b1 = first_join(&mut ambra, &pool_p, &[]);
            node.send(b1.payment_hex.as_ref().unwrap());
            let n1 = join_note(&b1, &pool_p, at1, &[]);
            let mut phases = vec![tape_all(&mut ambra, &esplora, &[&pool_p, &pool_q], "payment_held", &[], vec![n1.clone()])];
            let family = vec![family_join_of(&n1)];
            ambra.wollet = esplora.scanned(net);
            let at2 = node.tip();
            let b2 = join_as_app(&mut ambra, &family, &pool_q).expect("join again from the payment's coin");
            assert!(b2.payment_hex.is_none() && b2.coin == b1.coin, "{rule}: from the payment's coin");
            // Its answer lost: nothing of it reaches the node, which still holds p1.
            lost_posts().lock().unwrap().insert(node.port);
            let t = staking::send_join(&ambra.esplora, &b2, &family).unwrap();
            lost_posts().lock().unwrap().remove(&node.port);
            assert_eq!(t.record_outcome, staking::StepOutcome::Unknown);
            assert_eq!(mempool_of(&node), vec![b1.payment_txid.clone().unwrap()], "{rule}: only p1 held");
            let n2 = join_note(&b2, &pool_q, at2, &family);
            assert_eq!(n2["pay"], json!(b1.payment_txid), "{rule}: the note stands on p1");
            phases.push(tape_all(&mut ambra, &esplora, &[&pool_p, &pool_q], "again_lost", &[n1.clone()], vec![n2.clone()]));
            // The payment leaves every mempool.
            node.restart_with_default_policy();
            ambra.esplora = serve_explorer(node.port);
            drop(esplora);
            esplora = KitEsplora::start(&node);
            assert!(mempool_of(&node).is_empty(), "{rule}: nothing held anywhere");
            phases.push(tape_all(&mut ambra, &esplora, &[&pool_p, &pool_q], "payment_left", &[n1.clone(), n2.clone()], vec![]));
            let family = vec![family_join_of(&n1), family_join_of(&n2)];
            ambra.wollet = esplora.scanned(net);
            let before = join_as_before(&mut ambra, &family[1]);
            println!("{rule}: planned as before (the newest note, no payment named): {:?}", before.as_ref().map(|p| &p.forced));
            assert!(before.is_err(), "{rule}: before the fix nothing is planned");
            if way_out {
                let own = ambra.wollet.address(Some(0)).unwrap().address().to_unconfidential();
                let w = max_tx(&mut ambra, &own);
                assert!(w.input.iter().any(|x| b1.payment_coins.contains(&format!("{}:{}", x.previous_output.txid, x.previous_output.vout))));
                let w_id = node.send(&hex_of(&w));
                assert!(node.produce(&producer).contains(&w_id));
                phases.push(tape_all(&mut ambra, &esplora, &[&pool_p, &pool_q], "way_out_mined", &[n1.clone(), n2.clone()], vec![]));
                for _ in 0..3 {
                    node.produce(&producer);
                }
                phases.push(tape_all(&mut ambra, &esplora, &[&pool_p, &pool_q], "later", &[n1, n2], vec![]));
                write_tape(&format!("run_payment_left_way_out_{}", slug(rule)), &json!({ "rule": rule, "phases": phases }));
                println!("{rule}: the way out {w_id} in a block ends the family");
                continue;
            }
            let at3 = node.tip();
            // To a third pool: at the same tip from the same coins, to either earlier pool, it would be
            // that earlier join byte for byte.
            let (_, pool_r) = random_key();
            let b3 = join_as_app(&mut ambra, &family, &pool_r).expect("Join again after the payment left");
            assert!(b1.payment_coins.iter().all(|c| b3.payment_coins.contains(c)), "{rule}: from the coins p1 spent");
            send_taken(&ambra, &b3, &family);
            let n3 = join_note(&b3, &pool_r, at3, &family);
            assert!(node.produce(&producer).iter().any(|t| t.to_string() == b3.record));
            phases.push(tape_all(&mut ambra, &esplora, &[&pool_p, &pool_q], "joined_again", &[n1.clone(), n2.clone()], vec![n3.clone()]));
            write_tape(&format!("run_payment_left_{}", slug(rule)), &json!({ "rule": rule, "phases": phases }));
            leave_now(&node, &mut ambra, &esplora, &producer);
            // The second join has no payment of its own: it is forced with the payment that made its
            // coin (p1), which is in no block unless the join again rebuilt it byte for byte.
            let second: Vec<Transaction> = b1.payment_hex.iter().map(|h| decode(h)).chain([decode(&b2.record_hex)]).collect();
            for (what, txs) in [("first", join_txs(&b1)), ("second", second)] {
                let verdict = forced(&node, &producer, txs);
                println!("{rule}: the {what} join forced after the leave: {verdict:?}");
                assert!(verdict.unwrap_err().contains("bad-txns-inputs-missingorspent"), "{rule}: the {what}");
            }
        }
    }
}

/// On two nodes with no link (one chain; blocks moved by `submitblock`
/// only). The first join goes to B only; the join again is made on A, mined there, and left; B
/// mines the first join and its chain grows longer: the earlier choice wins and the leave is undone.
/// The leave's note stood on the join again's record, which can never be now: it ends, and the
/// reading shows the pool the person is really in, with Leave. Each reading is recorded.
#[test]
fn the_earlier_join_wins_a_fork_after_the_leave() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        let (sk_a, pub_a) = random_key();
        let (sk_b, pub_b) = random_key();
        let (prod_a, prod_b) = (wif(&sk_a), wif(&sk_b));
        let mut extra2 = extra.clone();
        extra2.push(format!("-staker={}:{}", pub_b.to_hex(), COIN));
        let args = chain_args(&pub_a, &extra2);
        let mut a = Node::start(&format!("ambra_fork_a_{i}"), args.clone());
        let b = Node::start(&format!("ambra_fork_b_{i}"), args.clone());
        assert_eq!(a.rpc("getconnectioncount", json!([])), json!(0));
        let mut ambra = Ambra::new(&a, 1, String::new());
        fund(&mut a, &mut ambra, &prod_a);
        bond(&a, &mut ambra, &prod_a);
        let esplora = KitEsplora::start(&a);
        let net = ambra.chain.network;
        ambra.wollet = esplora.scanned(net);
        let (_, pool_p) = random_key();
        let (_, pool_q) = random_key();
        let atoms = ambra.join_payment(&a) * 3;
        let spare = split_off(&a, &mut ambra, &esplora, &prod_a, atoms, 9);
        sync_blocks(&a, &b);
        let b_url = serve_explorer(b.port);
        let at1 = a.tip();
        let b1 = first_join(&mut ambra, &pool_p, &[spare]);
        let t1 = staking::send_join(&b_url, &b1, &[]).unwrap();
        assert_eq!(t1.record_outcome, staking::StepOutcome::Accepted, "B holds it");
        assert!(mempool_of(&a).is_empty(), "A never sees it");
        let n1 = join_note(&b1, &pool_p, at1, &[]);
        let family = vec![family_join_of(&n1)];
        ambra.wollet = esplora.scanned(net);
        let at2 = a.tip();
        let b2 = join_as_app(&mut ambra, &family, &pool_q).expect("join again");
        send_taken(&ambra, &b2, &family);
        let n2 = join_note(&b2, &pool_q, at2, &family);
        assert!(a.produce(&prod_a).iter().any(|t| t.to_string() == b2.record));
        ambra.wollet = esplora.scanned(net);
        let rec_q = ambra.find(&[&pool_q]).expect("in Q");
        let at3 = a.tip();
        let (leave_id, _) = spend(&a, &ambra, &prod_a, None, "leave");
        let n3 = step_note(&leave_id.to_string(), "leave", &pool_q, &format!("{}:{}", rec_q.txid, rec_q.vout), None, at3);
        let mut phases = vec![tape_all(&mut ambra, &esplora, &[&pool_p, &pool_q], "left_on_a", &[], vec![n1.clone(), n2.clone(), n3.clone()])];
        // B mines the first join and grows longer; A is given B's chain.
        assert!(b.produce(&prod_b).iter().any(|t| t.to_string() == b1.record), "B mined the first join");
        b.produce(&prod_b);
        b.produce(&prod_b);
        sync_blocks(&b, &a);
        assert_eq!(a.rpc("getbestblockhash", json!([])), b.rpc("getbestblockhash", json!([])), "{rule}: A follows B");
        assert_eq!(a.delegation_of(&ambra.staker), Some(pool_p.to_hex()), "{rule}: the earlier choice wins");
        phases.push(tape_all(&mut ambra, &esplora, &[&pool_p, &pool_q], "b_wins", &[n1.clone(), n2.clone(), n3.clone()], vec![]));
        // Leave, from the pool the person is really in.
        ambra.wollet = esplora.scanned(net);
        let rec_p = ambra.find(&[&pool_p]).expect("in P");
        let at4 = a.tip();
        let (leave2, _) = spend(&a, &ambra, &prod_a, None, "leave");
        let n4 = step_note(&leave2.to_string(), "leave", &pool_p, &format!("{}:{}", rec_p.txid, rec_p.vout), None, at4);
        assert_eq!(a.delegation_of(&ambra.staker), None);
        phases.push(tape_all(&mut ambra, &esplora, &[&pool_p, &pool_q], "left", &[n1.clone(), n2.clone(), n3.clone()], vec![n4.clone()]));
        for _ in 0..3 {
            a.produce(&prod_a);
        }
        phases.push(tape_all(&mut ambra, &esplora, &[&pool_p, &pool_q], "later", &[n1, n2, n3, n4], vec![]));
        write_tape(&format!("run_fork_{}", slug(rule)), &json!({ "rule": rule, "phases": phases }));
        println!("{rule}: the earlier join won the fork; left from it by {leave2}");
    }
}

/// Another device's payment found by R7 (its pool unknown here),
/// then that device's record mined before this wallet reads again. Recorded for the app's replay.
#[test]
fn a_payment_found_from_another_device() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        let (node, mut ambra, esplora, producer, pool_p) = die_case(&format!("ambra_found_{i}"), &extra);
        let bd = first_join(&mut ambra, &pool_p, &[]);
        node.send(bd.payment_hex.as_ref().unwrap());
        let mut phases = vec![tape_all(&mut ambra, &esplora, &[&pool_p], "found", &[], vec![])];
        node.send(&bd.record_hex);
        assert!(node.produce(&producer).iter().any(|x| x.to_string() == bd.record));
        let found = json!({"txid": "", "pay": bd.payment_txid, "coin": format!("{}:{}", bd.coin.txid, bd.coin.vout), "payIns": bd.payment_coins});
        phases.push(tape_all(&mut ambra, &esplora, &[&pool_p], "record_mined", &[found], vec![]));
        write_tape(&format!("run_found_{}", slug(rule)), &json!({ "rule": rule, "phases": phases }));
    }
}

/// A first join is reviewed (its payment from one coin); before Confirm,
/// another device's payment from another coin arrives and is found (R7), its record held elsewhere.
/// The reading at Confirm differs from the review's (row 10 then, a live family now), so nothing is
/// sent and the review is made again: from that payment's coin. Mined and left, the other device's
/// record forced into a block is refused. Had Confirm sent the first review (an empty family), it
/// is mined, and after a leave the other device's record is accepted: a stale record.
#[test]
fn confirm_after_another_devices_payment() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        for checked in [true, false] {
            let (node, mut ambra, esplora, producer, pool_p) = die_case(&format!("ambra_confirm_{i}_{checked}"), &extra);
            let net = ambra.chain.network;
            let (_, pool_q) = random_key();
            let atoms = ambra.join_payment(&node) * 3;
            let other_coin = split_off(&node, &mut ambra, &esplora, &producer, atoms, 9);
            // The review: a first join, from the coins other than the other device's.
            let reviewed = first_join(&mut ambra, &pool_q, &[other_coin]);
            // The other device: a payment from the other coin, sent; its record held elsewhere.
            let shape = staking::plan_join(&ambra.key_coins(), &ambra.fee);
            let others: Vec<OutPoint> = ambra.wollet.spendable_utxos().unwrap().iter().map(|u| u.outpoint).filter(|o| *o != other_coin).collect();
            let pd = pay_forced(&mut ambra, shape.payment, &[other_coin], &others);
            let bd = staking::build_join_with_signed(&ambra.chain, &ambra.esplora, &pd, &ambra.staker_secret, &pool_p, &ambra.fee, &shape).unwrap();
            node.send(bd.payment_hex.as_ref().unwrap());
            // Confirm reads again: a payment of this key found.
            ambra.wollet = esplora.scanned(net);
            let steps = steps_of(&ambra);
            let found = steps.iter().find(|s| Some(&s.txid) == bd.payment_txid.as_ref()).expect("found at Confirm");
            let family = vec![staking::FamilyJoin { record: None, record_coin: found.coin.clone(), pay: Some(found.txid.clone()), pay_ins: found.pay_ins.clone() }];
            let sent = if checked {
                // Nothing of the review is sent; the review made again from the found payment's coin.
                assert!(mempool_of(&node).iter().all(|t| *t != reviewed.record), "{rule}: nothing sent");
                let again = join_as_app(&mut ambra, &family, &pool_q).expect("the new review");
                assert_eq!((again.coin.txid, again.coin.vout), (bd.coin.txid, bd.coin.vout), "{rule}: from the found payment's coin");
                send_taken(&ambra, &again, &family);
                again
            } else {
                send_taken(&ambra, &reviewed, &[]);
                reviewed
            };
            assert!(node.produce(&producer).iter().any(|t| t.to_string() == sent.record));
            leave_now(&node, &mut ambra, &esplora, &producer);
            let verdict = forced(&node, &producer, join_txs(&bd));
            println!("{rule}, Confirm checked {checked}: the other device's record forced after the leave: {verdict:?}");
            if checked {
                assert!(verdict.unwrap_err().contains("bad-txns-inputs-missingorspent"), "{rule}");
            } else {
                assert_eq!(verdict, Ok(()), "{rule}: a stale record");
            }
        }
    }
}

/// Two live join families that do not conflict: this wallet's own join (its answers lost) and
/// another device's payment found beside it, its record held elsewhere. The join again spends a
/// coin of each (one payment), and is mined; after a leave each earlier record forced into a block
/// is refused. Made from the newest family alone (before), the other family's record is accepted.
#[test]
fn a_join_again_spends_a_coin_of_every_live_family() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        for every in [true, false] {
            let (node, mut ambra, esplora, producer, pool_p) = die_case(&format!("ambra_two_families_{i}_{every}"), &extra);
            let net = ambra.chain.network;
            let (_, pool_q) = random_key();
            let atoms = ambra.join_payment(&node) * 3;
            let other_coin = split_off(&node, &mut ambra, &esplora, &producer, atoms, 9);
            // Family one: this wallet's join, its answers lost.
            let at = node.tip();
            let b1 = first_join(&mut ambra, &pool_p, &[other_coin]);
            send_lost(&node, &ambra, &b1);
            let n1 = join_note(&b1, &pool_p, at, &[]);
            // Family two: another device's payment from the other coin, found here.
            let shape = staking::plan_join(&ambra.key_coins(), &ambra.fee);
            let others: Vec<OutPoint> = ambra.wollet.spendable_utxos().unwrap().iter().map(|u| u.outpoint).filter(|o| *o != other_coin).collect();
            let pd = pay_forced(&mut ambra, shape.payment, &[other_coin], &others);
            let bd = staking::build_join_with_signed(&ambra.chain, &ambra.esplora, &pd, &ambra.staker_secret, &pool_q, &ambra.fee, &shape).unwrap();
            node.send(bd.payment_hex.as_ref().unwrap());
            ambra.wollet = esplora.scanned(net);
            let found = staking::FamilyJoin {
                record: None,
                record_coin: Some(format!("{}:{}", bd.coin.txid, bd.coin.vout)),
                pay: bd.payment_txid.clone(),
                pay_ins: bd.payment_coins.clone(),
            };
            let all = vec![family_join_of(&n1), found.clone()];
            assert_eq!(staking::families_of(&all).len(), 2, "{rule}: two families");
            let b3 = if every {
                let b3 = join_as_app(&mut ambra, &all, &pool_p).expect("one join again for both");
                assert!(b3.payment_txid.is_some(), "{rule}: one payment");
                let k = format!("{}:{}", bd.coin.txid, bd.coin.vout);
                assert!(b3.payment_coins.contains(&k), "{rule}: the found family's coin");
                assert!(b1.payment_coins.iter().any(|c| b3.payment_coins.contains(c)), "{rule}: this wallet's family's coin");
                send_taken(&ambra, &b3, &all);
                b3
            } else {
                let b3 = join_as_app(&mut ambra, &all[1..], &pool_p).expect("from the newest family alone");
                assert!(staking::send_join(&ambra.esplora, &b3, &all).is_err(), "{rule}: the check over both refuses it");
                send_taken(&ambra, &b3, &all[1..]);
                b3
            };
            assert!(node.produce(&producer).iter().any(|t| t.to_string() == b3.record));
            leave_now(&node, &mut ambra, &esplora, &producer);
            let v1 = forced(&node, &producer, join_txs(&b1));
            println!("{rule}, every family {every}: this wallet's earlier join forced after the leave: {v1:?}");
            let v2 = forced(&node, &producer, join_txs(&bd));
            println!("{rule}, every family {every}: the other device's record forced after the leave: {v2:?}");
            assert!(v2.unwrap_err().contains("bad-txns-inputs-missingorspent"), "{rule}");
            if every {
                assert!(v1.unwrap_err().contains("bad-txns-inputs-missingorspent"), "{rule}");
            } else {
                assert_eq!(v1, Ok(()), "{rule}: the other family's record is a second membership");
            }
        }
    }
}

/// What the node does with a join it had mined when that block is taken back: the payment and the
/// record return to its mempool, and the node's own reason for any it refuses is read from its log.
#[test]
fn a_join_whose_block_is_taken_back() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        let (node, mut ambra, _esplora, producer, pool) = die_case(&format!("ambra_taken_back_{i}"), &extra);
        let b = first_join(&mut ambra, &pool, &[]);
        send_taken(&ambra, &b, &[]);
        let block = node.produce(&producer);
        assert!(block.iter().any(|t| t.to_string() == b.record));
        let hash = node.rpc("getbestblockhash", json!([]));
        node.rpc("invalidateblock", json!([hash]));
        let held = mempool_of(&node);
        let pay_back = held.contains(b.payment_txid.as_ref().unwrap());
        let record_back = held.contains(&b.record);
        let mut why = String::new();
        for entry in walk(&node.dir) {
            if entry.ends_with("debug.log") {
                let log = std::fs::read_to_string(&entry).unwrap_or_default();
                why = log.lines().filter(|l| l.contains(&b.record[..16]) || l.contains("REORG") || l.contains("reorg")).collect::<Vec<_>>().join("\n");
            }
        }
        println!("{rule}: block taken back: payment in the mempool {pay_back}, record {record_back}; the node's log on it:\n{why}");
        assert!(pay_back, "{rule}: the payment returns");
        let again = node.mempool_verdict(&b.record_hex);
        println!("{rule}: the record sent again: {again:?}");
    }
}

/// The window after Confirm's reading: a first join is reviewed (its payment from one coin) and
/// confirmed with nothing found; while the prompt for the PIN or fingerprint is open, another
/// device's payment from another coin reaches the mempool, its record held elsewhere; the prompt is
/// passed. The build's own scan, taken after the prompt, finds that payment, which the reviewed
/// (empty) family does not name: nothing is built, noted or sent. The new review builds from that
/// payment's coin; mined; after a leave the other device's record forced into a block is refused.
/// Without the core's check the reviewed join is sent and mined, and after a leave the other
/// device's record is accepted: a stale record.
#[test]
fn a_payment_that_arrives_at_the_prompt_stops_the_join() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        for checked in [true, false] {
            let (node, mut ambra, esplora, producer, pool_p) = die_case(&format!("ambra_prompt_{i}_{checked}"), &extra);
            let net = ambra.chain.network;
            let (_, pool_q) = random_key();
            let atoms = ambra.join_payment(&node) * 3;
            let other_coin = split_off(&node, &mut ambra, &esplora, &producer, atoms, 9);
            // Confirm's reading: no step of this key anywhere; the reviewed family is empty.
            ambra.wollet = esplora.scanned(net);
            assert!(steps_of(&ambra).is_empty(), "{rule}: nothing found at Confirm");
            // The prompt is open: another device pays from the other coin.
            let shape = staking::plan_join(&ambra.key_coins(), &ambra.fee);
            let others: Vec<OutPoint> = ambra.wollet.spendable_utxos().unwrap().iter().map(|u| u.outpoint).filter(|o| *o != other_coin).collect();
            let pd = pay_forced(&mut ambra, shape.payment, &[other_coin], &others);
            let bd = staking::build_join_with_signed(&ambra.chain, &ambra.esplora, &pd, &ambra.staker_secret, &pool_p, &ambra.fee, &shape).unwrap();
            node.send(bd.payment_hex.as_ref().unwrap());
            // The prompt passed: the build, with its own scan taken now.
            ambra.wollet = esplora.scanned(net);
            let now = steps_of(&ambra);
            let check = staking::steps_all_named(&now, &[]);
            let sent = if checked {
                assert_eq!(check.unwrap_err().to_string(), format!("{REFUSAL_MARK}{}", staking::STEP_CHANGED), "{rule}");
                assert_eq!(mempool_of(&node), vec![bd.payment_txid.clone().unwrap()], "{rule}: nothing sent");
                // The review again, from the found payment.
                let found = now.iter().find(|s| Some(&s.txid) == bd.payment_txid.as_ref()).unwrap();
                let family = vec![staking::FamilyJoin { record: None, record_coin: found.coin.clone(), pay: Some(found.txid.clone()), pay_ins: found.pay_ins.clone() }];
                let again = join_as_app(&mut ambra, &family, &pool_q).expect("the new review");
                assert_eq!((again.coin.txid, again.coin.vout), (bd.coin.txid, bd.coin.vout), "{rule}: from that payment's coin");
                staking::steps_all_named(&now, &family).unwrap();
                send_taken(&ambra, &again, &family);
                again
            } else {
                // Built from the review as it stood, with no family.
                let reviewed = first_join(&mut ambra, &pool_q, &[other_coin]);
                send_taken(&ambra, &reviewed, &[]);
                reviewed
            };
            assert!(node.produce(&producer).iter().any(|t| t.to_string() == sent.record));
            leave_now(&node, &mut ambra, &esplora, &producer);
            let verdict = forced(&node, &producer, join_txs(&bd));
            println!("{rule}, the core's check {checked}: the other device's record forced after the leave: {verdict:?}");
            if checked {
                assert!(verdict.unwrap_err().contains("bad-txns-inputs-missingorspent"), "{rule}");
            } else {
                assert_eq!(verdict, Ok(()), "{rule}: a stale record");
            }
        }
    }
}

/// Another device's payment found here (R7); before this phone reads again that device's record
/// is mined and then moved, or left. Recorded for the app: the record is this key's own, so no
/// "did not go through" is said.
#[test]
fn a_found_payment_whose_record_is_mined_then_moved_or_left() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        for then in ["move", "leave"] {
            let (node, mut ambra, esplora, producer, pool_p) = die_case(&format!("ambra_found_then_{i}_{then}"), &extra);
            let (_, pool_q) = random_key();
            let bd = first_join(&mut ambra, &pool_p, &[]);
            node.send(bd.payment_hex.as_ref().unwrap());
            let mut phases = vec![tape_all(&mut ambra, &esplora, &[&pool_p, &pool_q], "found", &[], vec![])];
            node.send(&bd.record_hex);
            assert!(node.produce(&producer).iter().any(|x| x.to_string() == bd.record));
            ambra.wollet = esplora.scanned(ambra.chain.network);
            spend(&node, &ambra, &producer, if then == "move" { Some(pool_q.clone()) } else { None }, then);
            let found = json!({"txid": "", "pay": bd.payment_txid, "coin": format!("{}:{}", bd.coin.txid, bd.coin.vout), "payIns": bd.payment_coins});
            phases.push(tape_all(&mut ambra, &esplora, &[&pool_p, &pool_q], &format!("record_mined_then_{then}"), &[found], vec![]));
            write_tape(&format!("run_found_then_{then}_{}", slug(rule)), &json!({ "rule": rule, "phases": phases }));
        }
    }
}

/// Every transaction the node has mined, decoded.
fn chain_txs_of(node: &Node) -> Vec<Transaction> {
    chain_txs(node.port)
        .into_iter()
        .filter_map(|(tx, _)| tx["hex"].as_str().map(decode))
        .collect()
}

/// A wallet store saved by the current release (built without the staking key, every
/// scan's update saved by `with_legacy_fs_store`) is opened by the new wallet (with the key) as it
/// was saved, and a scan after it brings nothing new. Three saved updates: a payment in, the
/// wallet's payment to its staking key, a payment in. On a kit before the fix (bf03c755) the
/// store's third update is refused and Ambra falls back to an empty wallet that scans from nothing
/// at every opening.
#[test]
fn a_store_saved_by_the_release_opens_in_the_new_wallet() {
    let (producer_sk, producer_pub) = random_key();
    let producer = wif(&producer_sk);
    let mut node = Node::start("ambra_store_replay", chain_args(&producer_pub, &[]));
    let mut ambra = Ambra::new(&node, 1, String::new());
    fund(&mut node, &mut ambra, &producer);
    let esplora = KitEsplora::start(&node);
    let network = ambra.chain.network;
    let desc = ambra_core::descriptor_from_mnemonic(MNEMONIC).unwrap();
    let store = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join("ambra_store_replay_store");
    let _ = std::fs::remove_dir_all(&store);
    std::fs::create_dir_all(&store).unwrap();
    let store_str = store.to_str().unwrap().to_string();
    // The current release's wallet: no staking key, every update saved.
    let release = || {
        lwk_wollet::WolletBuilder::new(network, lwk_wollet::WolletDescriptor::from_str(&desc).unwrap())
            .with_legacy_fs_store(&store_str)
            .unwrap()
            .build()
            .unwrap()
    };
    let scan = |w: &mut Wollet| {
        let mut client = EsploraClient::new(&esplora.url, network).unwrap();
        if let Some(update) = client.full_scan(w).unwrap() {
            w.apply_update(update).unwrap();
        }
    };
    let mut old = release();
    scan(&mut old); // U1: the payment in
    let pay = ambra.pay_for_join(&node);
    let pay_id = node.send(&hex_of(&pay));
    assert!(node.produce(&producer).contains(&pay_id));
    ambra.applied(&pay);
    let mut old = { drop(old); release() };
    scan(&mut old); // U2: the wallet pays its staking key
    let addr = ambra.wollet.address(Some(3)).unwrap().address().to_unconfidential();
    // From the descriptor's coins, so the join's coin stays at the staking address to be counted.
    let mine = descriptor_coins(&ambra.wollet);
    let inbound = ambra.pset_tx(
        TxBuilder::new(network).add_explicit_recipient(&addr, COIN, ambra.asset()).unwrap().set_wallet_utxos(mine),
    );
    let inbound_id = node.send(&hex_of(&inbound));
    assert!(node.produce(&producer).contains(&inbound_id));
    let mut old = { drop(old); release() };
    scan(&mut old); // U3: a payment in
    let saved = old.transactions().unwrap().len();
    assert!(saved >= 3, "the release's wallet holds its history ({saved})");
    drop(old);

    // The new wallet, as the app opens it.
    let staker = staking::public_bytes(&staking::staker_secret(MNEMONIC).unwrap());
    let mut new = ambra_core::build_wollet_on(network, &desc, &staker.to_hex(), Some(&store_str)).unwrap();
    let opened = new.transactions().unwrap().len();
    println!("store of {saved} transactions opened by the new wallet with {opened}");
    assert_eq!(opened, saved, "the saved store opens as it was saved");
    let before = new.status();
    let mut client = EsploraClient::new(&esplora.url, network).unwrap();
    let update = client.full_scan(&new).unwrap();
    if let Some(u) = update {
        new.apply_update(u).unwrap();
    }
    assert!(
        new.spendable_utxos().unwrap().iter().any(|u| u.outpoint.txid == pay.txid() && new.is_staking_key_script(&u.script_pubkey)),
        "the join's coin at the staking address is counted"
    );
    assert_eq!(new.transactions().unwrap().len(), saved, "a scan after it finds nothing it did not hold");
    let _ = before;
    let _ = std::fs::remove_dir_all(&store);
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
/// network's minimum: the token's rate falls until a leave at the
/// wallet's rate costs more than the membership holds, and the leave pays all
/// it holds above the dust floor, which the node takes under its default relay
/// policy and mines; one atom less is refused by the node (`min relay fee not
/// met`). At a rate where even the minimum cannot be paid, the wallet refuses in
/// plain words and sends nothing.
///
/// Then coins at the staking address: one too small to make a membership at
/// today's fees stays in the balance while a join pays; one over twice a join's
/// amount is not used; one under it goes wholly into the next membership. A
/// membership lookup that fails (503) is an error, never "in no pool".
#[test]
fn coins_at_the_key_and_a_leave_at_the_network_minimum() {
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

    // --- Coins at the staking address -----------------------------------------
    // One too small to make a membership at today's fees is not used: the join pays afresh, and
    // the small coin stays in the balance.
    let costs = staking::pool_costs(&ambra.fee);
    let small = costs.least_join_coin() - 1;
    let pay_small = ambra.pset_tx(TxBuilder::new(ambra.chain.network).add_record_authorization(&staker, small));
    staking::broadcast(&ambra.esplora, &hex_of(&pay_small)).unwrap();
    assert!(node.produce(&producer).contains(&pay_small.txid()));
    ambra.applied(&pay_small);
    let coins = ambra.key_coins();
    assert_eq!(coins.iter().map(|c| c.value).collect::<Vec<_>>(), vec![small], "the wallet's own coin");
    assert!(staking::plan_join(&coins, &ambra.fee).coin.is_none(), "too small at today's fees: the join pays");
    let (pay_r, _) = join(&node, &mut ambra, &producer, &pool_r);
    // Its value stays the wallet's: still at the staking address, or spent by the wallet's own
    // payment like any other coin; never put into the record as a membership.
    let at_key = ambra.key_coins().iter().any(|c| c.txid == pay_small.txid() && c.value == small);
    let in_payment = pay_r.input.iter().any(|i| i.previous_output.txid == pay_small.txid());
    assert!(at_key || in_payment, "the small coin is the wallet's");
    println!("the small coin {}", if at_key { "stays at the staking address" } else { "was spent by the join's payment, as any coin may be" });
    println!("a coin of {small} at the staking address (one under the {} a join needs) not used; the join paid", costs.least_join_coin());
    spend(&node, &ambra, &producer, None, "leave");

    // A payout too large to lock into a record (more than twice a join's amount) is not used: the
    // join pays an exact coin. One under that cap is used wholly, in one transaction, no change.
    let most = costs.most_join_coin();
    let payout = most + 1;
    let pay_payout = ambra.pset_tx(TxBuilder::new(ambra.chain.network).add_record_authorization(&staker, payout));
    staking::broadcast(&ambra.esplora, &hex_of(&pay_payout)).unwrap();
    assert!(node.produce(&producer).contains(&pay_payout.txid()));
    ambra.applied(&pay_payout);
    let shape = staking::plan_join(&ambra.key_coins(), &ambra.fee);
    assert_eq!((shape.coin.as_ref(), shape.payment), (None, costs.join_payment(&ambra.fee)), "above the cap: a payment");
    println!("a coin of {payout} at the staking address (one over the cap {most}) is not locked into a record");
    let large = costs.join_payment(&ambra.fee) + 49_260;
    assert!(large <= most);
    // While its payment is unconfirmed the coin is not used: a join uses confirmed coins only.
    let pay_large = ambra.pset_tx(
        TxBuilder::new(ambra.chain.network)
            .add_record_authorization(&staker, large)
            .set_wallet_utxos(descriptor_coins(&ambra.wollet)),
    );
    staking::broadcast(&ambra.esplora, &hex_of(&pay_large)).unwrap();
    ambra.applied(&pay_large);
    assert!(
        staking::plan_join(&ambra.key_coins(), &ambra.fee).coin.is_none(),
        "an unconfirmed coin at the staking address is never used"
    );
    assert!(node.produce(&producer).contains(&pay_large.txid()));
    ambra.applied(&pay_large);
    let coins = ambra.key_coins();
    assert!(coins.iter().any(|c| c.value == payout) && coins.iter().any(|c| c.value == large));
    let shape = staking::plan_join(&coins, &ambra.fee);
    assert_eq!(shape.coin.as_ref().map(|c| c.value), Some(large));
    assert_eq!(shape.record + shape.fee, large, "the whole coin");
    let tip = node.tip();
    let (from_coin, _) = staking::join_from_coin(
        &ambra.chain,
        &ambra.esplora,
        &ambra.staker_secret,
        &pool_p,
        &ambra.fee,
        &shape,
    )
    .unwrap();
    let raw = node.rpc("getrawtransaction", json!([from_coin])).as_str().unwrap().to_string();
    let tx = decode(&raw);
    assert_eq!(tx.output.len(), 3, "record, statement, fee: no change");
    let value = assert_signed_record(&tx, &ambra, tip + RECORD_STATEMENT_EXPIRY_BLOCKS);
    assert_eq!((value, fee_paid(&tx)), (shape.record, shape.fee), "exactly as reviewed");
    assert!(fee_paid(&tx) >= ambra.fee.atoms(node.vsize(&raw)));
    assert!(node.produce(&producer).iter().any(|t| t.to_string() == from_coin));
    assert_eq!(node.delegation_of(&staker), Some(pool_p.to_hex()));
    ambra.applied(&tx);
    let left: Vec<u64> = ambra.key_coins().iter().map(|c| c.value).collect();
    assert!(left.contains(&payout), "the payout stays in the balance");
    println!(
        "a coin of {large} made a record of {value} ({} vB, fee {}), no change, mined",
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

/// A move (`rotate_to` set) or a leave as the app builds it (`api::build_delegation_spend`): the
/// record in force as `find_delegation_from` gives it, then `spend_delegation`; the refusal in words.
fn spend_as_app(
    ambra: &mut Ambra,
    esplora: &KitEsplora,
    probes: &[&[u8]],
    rotate_to: Option<Vec<u8>>,
) -> Result<(String, Txid, DelegationRecord), String> {
    ambra.wollet = esplora.scanned(ambra.chain.network);
    let history = staking::records_in_wallet_history(&ambra.wollet, &ambra.staker).unwrap();
    let rec = staking::find_delegation_from(&ambra.esplora, &ambra.staker, history, probes.iter().map(|p| p.to_hex()).collect())
        .map_err(|e| e.to_string())?
        .ok_or_else(|| "no record in force".to_string())?;
    let (raw, id) = staking::spend_delegation(&ambra.chain, &ambra.esplora, &rec, &ambra.staker_secret, rotate_to, ambra.address_spk(7), &ambra.fee)
        .map_err(|e| format!("{e} (the record it picked: {} confirmed {})", rec.txid, rec.confirmed))?;
    Ok((raw, id, rec))
}

/// A move or a leave as the app makes it: built from the record in force, noted, sent through the
/// explorer and taken; its note.
fn step_as_app(ambra: &mut Ambra, esplora: &KitEsplora, probes: &[&[u8]], rotate_to: Option<Vec<u8>>, at: u32) -> Result<(Txid, Json), String> {
    let kind = if rotate_to.is_some() { "move" } else { "leave" };
    let to = rotate_to.clone();
    let (raw, id, rec) = spend_as_app(ambra, esplora, probes, rotate_to)?;
    let expiry = staking::statement_expiry_in(&raw);
    let signer = to.unwrap_or_else(|| Vec::<u8>::from_hex(&rec.signer).unwrap());
    let note = step_note(&id.to_string(), kind, &signer, &format!("{}:{}", rec.txid, rec.vout), expiry, at);
    assert_eq!(staking::broadcast(&ambra.esplora, &raw).map_err(|e| e.to_string())?, id.to_string());
    Ok((id, note))
}

/// The reading as the core gives it, by pool name: the record in force and the record waiting.
fn reading_named(ambra: &mut Ambra, esplora: &KitEsplora, probes: &[&[u8]], names: &[(&[u8], &str)]) -> (Option<String>, Option<(String, bool)>) {
    ambra.wollet = esplora.scanned(ambra.chain.network);
    let r = read_state(ambra, probes);
    let name = |hex: &str| names.iter().find(|(k, _)| k.to_hex() == hex).map(|(_, n)| n.to_string()).unwrap_or_else(|| hex[..8].to_string());
    (r.live.as_ref().map(|l| { assert!(l.confirmed, "the record in force is in a block"); name(&l.signer) }), r.waiting.as_ref().map(|w| (name(&w.signer), w.moves)))
}

/// One phone, every step its own (the oracle): join (no record in a block, the join waiting) → mined
/// (in the pool) → move (waiting) → mined (in the new pool) → leave (waiting) → mined (in no pool) →
/// join again (waiting). What the core reads at each phase, and the tape the app replays.
#[test]
fn one_phone_joins_moves_leaves_and_joins_again() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        let (node, mut ambra, esplora, producer, pool_p) = die_case(&format!("ambra_honest_{i}"), &extra);
        let (_, pool_q) = random_key();
        let probes: [&[u8]; 2] = [&pool_p, &pool_q];
        let names: Vec<(&[u8], &str)> = vec![(&pool_p, "P"), (&pool_q, "Q")];
        let mut notes: Vec<Json> = vec![];
        let mut phases = vec![];
        let tape = format!("run_honest_{}", slug(rule));
        let mut phase = |ambra: &mut Ambra, name: &str, add: Vec<Json>, notes: &mut Vec<Json>| {
            let t = tape_all(ambra, &esplora, &probes, name, notes, add.clone());
            notes.extend(add);
            // The steps the app notes itself from this reading (R7): every later reading looks them up.
            for st in t["steps"].as_array().cloned().unwrap_or_default() {
                notes.push(json!({"txid": st["txid"], "coin": st["coin"], "payIns": st["payIns"]}));
            }
            phases.push(t);
            write_tape(&tape, &json!({ "rule": rule, "phases": phases }));
        };
        // What the core reads at each phase, compared once the tape is whole.
        type Reading = (Option<String>, Option<(String, bool)>);
        let mut read: Vec<(&str, Reading, Reading)> = vec![];
        let b = first_join(&mut ambra, &pool_p, &[]);
        let at = node.tip();
        send_taken(&ambra, &b, &[]);
        read.push(("joining", reading_named(&mut ambra, &esplora, &probes, &names), (None, Some(("P".into(), false)))));
        phase(&mut ambra, "join_sent", vec![join_note(&b, &pool_p, at, &[])], &mut notes);
        assert!(node.produce(&producer).iter().any(|t| t.to_string() == b.record));
        read.push(("in P", reading_named(&mut ambra, &esplora, &probes, &names), (Some("P".into()), None)));
        phase(&mut ambra, "join_mined", vec![], &mut notes);
        let (mv, n) = step_as_app(&mut ambra, &esplora, &probes, Some(pool_q.clone()), node.tip()).expect("the move");
        read.push(("moving", reading_named(&mut ambra, &esplora, &probes, &names), (Some("P".into()), Some(("Q".into(), true)))));
        phase(&mut ambra, "move_sent", vec![n], &mut notes);
        assert!(node.produce(&producer).contains(&mv));
        read.push(("in Q", reading_named(&mut ambra, &esplora, &probes, &names), (Some("Q".into()), None)));
        phase(&mut ambra, "move_mined", vec![], &mut notes);
        let (lv, n) = step_as_app(&mut ambra, &esplora, &probes, None, node.tip()).expect("the leave");
        read.push(("leaving", reading_named(&mut ambra, &esplora, &probes, &names), (Some("Q".into()), None)));
        phase(&mut ambra, "leave_sent", vec![n], &mut notes);
        assert!(node.produce(&producer).contains(&lv));
        read.push(("in no pool", reading_named(&mut ambra, &esplora, &probes, &names), (None, None)));
        phase(&mut ambra, "leave_mined", vec![], &mut notes);
        let b2 = first_join(&mut ambra, &pool_p, &[]);
        let at = node.tip();
        send_taken(&ambra, &b2, &[]);
        read.push(("joining again", reading_named(&mut ambra, &esplora, &probes, &names), (None, Some(("P".into(), false)))));
        phase(&mut ambra, "join_again_sent", vec![join_note(&b2, &pool_p, at, &[])], &mut notes);
        for (what, got, want) in &read {
            println!("{rule}: {what}: the core reads {got:?}");
            assert_eq!(got, want, "{rule}: {what}");
        }
        println!("{rule}: the one-phone sequence read as the rule says at every phase");
    }
}

/// Two records of one key reach the mempool and one is mined; the other waits. Two routes: another
/// device's join arriving after this phone's last check (its payment and record sent before this
/// phone's), and two phones confirming from different coin views (this phone's sent first). The
/// record in a block is the one in force: the reading shows the pool it is in, and Move and Leave
/// spend it while the other join waits. A move mined: the waiting join cannot be mined. The leave
/// mined: the waiting join is the row, then it is mined, then Leave works again.
#[test]
fn two_records_of_one_key_the_one_in_a_block_is_in_force() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        for route in ["after_the_check", "two_views"] {
            let (node, mut ambra, esplora, producer, pool_p) = die_case(&format!("ambra_two_records_{i}_{route}"), &extra);
            let net = ambra.chain.network;
            let (_, pool_q) = random_key();
            let (_, pool_r) = random_key();
            let probes: [&[u8]; 3] = [&pool_p, &pool_q, &pool_r];
            let names: Vec<(&[u8], &str)> = vec![(&pool_p, "P"), (&pool_q, "Q"), (&pool_r, "R")];
            let atoms = ambra.join_payment(&node) * 3;
            let other_coin = split_off(&node, &mut ambra, &esplora, &producer, atoms, 9);
            // This phone's last check: nothing of this key held.
            ambra.wollet = esplora.scanned(net);
            staking::steps_all_named(&steps_of(&ambra), &[]).expect("nothing held: the check passes");
            let shape = staking::plan_join(&ambra.key_coins(), &ambra.fee);
            let others: Vec<OutPoint> =
                ambra.wollet.spendable_utxos().unwrap().iter().map(|u| u.outpoint).filter(|o| *o != other_coin).collect();
            // The other device's join, to P, from the other coin; this phone's, to Q, from the rest.
            let pd = pay_forced(&mut ambra, shape.payment, &[other_coin], &others);
            let bd = staking::build_join_with_signed(&ambra.chain, &ambra.esplora, &pd, &ambra.staker_secret, &pool_p, &ambra.fee, &shape).unwrap();
            let pay = pay_forced(&mut ambra, shape.payment, &[], &[other_coin]);
            let b = staking::build_join_with_signed(&ambra.chain, &ambra.esplora, &pay, &ambra.staker_secret, &pool_q, &ambra.fee, &shape).unwrap();
            let at = node.tip();
            if route == "after_the_check" {
                node.send(bd.payment_hex.as_ref().unwrap());
                node.send(&bd.record_hex);
                send_taken(&ambra, &b, &[]);
            } else {
                send_taken(&ambra, &b, &[]);
                node.send(bd.payment_hex.as_ref().unwrap());
                node.send(&bd.record_hex);
            }
            let mut notes: Vec<Json> = vec![];
            let mut phases = vec![];
            let tape = format!("run_two_records_{route}_{}", slug(rule));
            let mut phase = |ambra: &mut Ambra, name: &str, add: Vec<Json>, notes: &mut Vec<Json>| {
                let t = tape_all(ambra, &esplora, &probes, name, notes, add.clone());
                notes.extend(add);
                // The steps the app notes itself from this reading (R7): every later reading looks them up.
                for st in t["steps"].as_array().cloned().unwrap_or_default() {
                    notes.push(json!({"txid": st["txid"], "coin": st["coin"], "payIns": st["payIns"]}));
                }
                phases.push(t);
                write_tape(&tape, &json!({ "rule": rule, "phases": phases }));
            };
            phase(&mut ambra, "both_sent", vec![join_note(&b, &pool_q, at, &[])], &mut notes);
            let mined = node.produce(&producer);
            let ours = mined.iter().any(|t| t.to_string() == b.record);
            let theirs = mined.iter().any(|t| t.to_string() == bd.record);
            assert!(ours != theirs, "{rule} {route}: one record mined ({ours}, {theirs})");
            let (won, lost, won_name, lost_name) = if ours { (&b, &bd, "Q", "P") } else { (&bd, &b, "P", "Q") };
            assert!(mempool_of(&node).contains(&lost.record), "{rule} {route}: the other record waits");
            phase(&mut ambra, "one_mined", vec![], &mut notes);
            let leave_try = spend_as_app(&mut ambra, &esplora, &probes, None).map(|(_, _, r)| r.txid);
            let move_try = spend_as_app(&mut ambra, &esplora, &probes, Some(pool_r.clone())).map(|(_, _, r)| r.txid);
            println!("{rule} {route}: one mined, the other waiting: Leave builds from {leave_try:?}; Move from {move_try:?}");
            assert_eq!(
                reading_named(&mut ambra, &esplora, &probes, &names),
                (Some(won_name.to_string()), Some((lost_name.to_string(), false))),
                "{rule} {route}: in the pool of the record in a block, the other join waiting"
            );
            // Leave and Move, built while the other join waits: each spends the record in force.
            let (leave_raw, _, picked) = spend_as_app(&mut ambra, &esplora, &probes, None).expect("Leave while the other join waits");
            assert_eq!(picked.txid, won.record, "{rule} {route}: the record in force");
            assert_eq!(node.mempool_verdict(&leave_raw), None, "{rule} {route}: the leave is taken");
            let (mv, n) = step_as_app(&mut ambra, &esplora, &probes, Some(pool_r.clone()), node.tip()).expect("Move while the other join waits");
            phase(&mut ambra, "move_sent", vec![n], &mut notes);
            assert!(node.produce(&producer).contains(&mv), "{rule} {route}: the move mined");
            let still = mempool_of(&node).contains(&lost.record);
            let forced_after_move = forced(&node, &producer, vec![decode(&lost.record_hex)]);
            println!("{rule} {route}: after the move: the other record still in the mempool {still}; forced into a block: {forced_after_move:?}");
            assert!(forced_after_move.is_err(), "{rule} {route}: after a move the waiting join cannot be mined");
            assert_eq!(
                reading_named(&mut ambra, &esplora, &probes, &names),
                (Some("R".to_string()), if still { Some((lost_name.to_string(), false)) } else { None }),
                "{rule} {route}: in R"
            );
            phase(&mut ambra, "moved", vec![], &mut notes);
            let (lv, n) = step_as_app(&mut ambra, &esplora, &probes, None, node.tip()).expect("Leave while the other join waits");
            phase(&mut ambra, "leave_sent", vec![n], &mut notes);
            // The leave and the waiting join can share a block (seen on this node). Held out of the
            // leave's block here, so the reading between them is seen too.
            if !mempool_of(&node).contains(&lost.record) {
                node.send(&lost.record_hex);
            }
            node.rpc("prioritisetransaction", json!([lost.record, 0, -100_000_000]));
            let blk = node.produce(&producer);
            assert!(blk.contains(&lv), "{rule} {route}: the leave mined");
            assert!(!blk.iter().any(|t| t.to_string() == lost.record), "{rule} {route}: held out of the leave's block");
            node.rpc("prioritisetransaction", json!([lost.record, 0, 100_000_000]));
            assert_eq!(
                reading_named(&mut ambra, &esplora, &probes, &names),
                (None, Some((lost_name.to_string(), false))),
                "{rule} {route}: left; the waiting join is the row"
            );
            phase(&mut ambra, "left", vec![], &mut notes);
            assert!(node.produce(&producer).iter().any(|t| t.to_string() == lost.record), "{rule} {route}: the waiting join mined after the leave");
            assert_eq!(node.delegation_of(&ambra.staker), Some(lost_name_key(&names, lost_name)), "{rule} {route}: the node agrees");
            assert_eq!(reading_named(&mut ambra, &esplora, &probes, &names), (Some(lost_name.to_string()), None), "{rule} {route}: in its pool");
            phase(&mut ambra, "waiting_join_mined", vec![], &mut notes);
            let (lv2, n) = step_as_app(&mut ambra, &esplora, &probes, None, node.tip()).expect("Leave works");
            assert!(node.produce(&producer).contains(&lv2), "{rule} {route}: left again");
            phase(&mut ambra, "left_again", vec![n], &mut notes);
            assert_eq!(node.delegation_of(&ambra.staker), None);
        }
    }
}

fn lost_name_key(names: &[(&[u8], &str)], name: &str) -> String {
    names.iter().find(|(_, n)| *n == name).unwrap().0.to_hex()
}

/// The check runs on the scan the join is signed from. Timed as the review timed it, from the end of
/// the scan the check reads to the join's last post: before, the check's scan, then a second scan
/// that checked nothing, then the payment signed, the record built and both sent; now, one scan,
/// checked and signed from. Another device's payment and record arriving where the second scan
/// stood are refused before anything is signed; the window that is left is what follows the scan.
#[test]
fn the_join_is_checked_on_the_scan_it_is_signed_from() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        for arrives in [false, true] {
            let (node, mut ambra, esplora, producer, pool_p) = die_case(&format!("ambra_last_scan_{i}_{arrives}"), &extra);
            let net = ambra.chain.network;
            let (_, pool_q) = random_key();
            let atoms = ambra.join_payment(&node) * 3;
            let other_coin = split_off(&node, &mut ambra, &esplora, &producer, atoms, 9);
            ambra.wollet = esplora.scanned(net);
            let shape = staking::plan_join(&ambra.key_coins(), &ambra.fee);
            let others: Vec<OutPoint> =
                ambra.wollet.spendable_utxos().unwrap().iter().map(|u| u.outpoint).filter(|o| *o != other_coin).collect();
            let pd = pay_forced(&mut ambra, shape.payment, &[other_coin], &others);
            let bd = staking::build_join_with_signed(&ambra.chain, &ambra.esplora, &pd, &ambra.staker_secret, &pool_p, &ambra.fee, &shape).unwrap();
            if arrives {
                // Where the second scan stood: the other device's payment and record arrive.
                node.send(bd.payment_hex.as_ref().unwrap());
                node.send(&bd.record_hex);
            }
            // The one scan: checked, then signed from.
            ambra.wollet = esplora.scanned(net);
            let t0 = Instant::now();
            let check = staking::steps_all_named(&steps_of(&ambra), &[]);
            if arrives {
                assert_eq!(check.unwrap_err().to_string(), format!("{REFUSAL_MARK}{}", staking::STEP_CHANGED), "{rule}");
                assert_eq!(mempool_of(&node).len(), 2, "{rule}: nothing of this phone's signed or sent");
                println!("{rule}: the other device's join arriving where the second scan stood: refused on the scan the join would be signed from, before signing");
                continue;
            }
            check.unwrap();
            let pay = pay_forced(&mut ambra, shape.payment, &[], &[other_coin]);
            let t_pay = t0.elapsed();
            let b = staking::build_join_with_signed(&ambra.chain, &ambra.esplora, &pay, &ambra.staker_secret, &pool_q, &ambra.fee, &shape).unwrap();
            let t_build = t0.elapsed();
            send_taken(&ambra, &b, &[]);
            let window = t0.elapsed();
            println!(
                "{rule}: window now, from the end of the scan checked and signed from to the last post: {window:?} (check and payment signed {t_pay:?}, record built {t_build:?})"
            );
            assert!(window < Duration::from_millis(400), "{rule}: the window is what follows the scan, not another scan: {window:?}");
            // As it was: the check's scan, then a second scan the payment was signed from.
            ambra.wollet = esplora.scanned(net);
            let t1 = Instant::now();
            ambra.wollet = esplora.scanned(net);
            let second = t1.elapsed();
            println!("{rule}: the second scan the build used to take after the check: {second:?}, inside the window before");
        }
    }
}


// --- Through the app's own functions (`api`, on this node's chain) ---------------------------------

/// The app's own functions on this node's chain, from here on (the `test-chain` build).
fn as_app(ambra: &Ambra) {
    ambra_core::use_test_chain(ambra.chain.network, ambra.chain.statements_from);
}

/// The node's rate for the Sequence token, as the app passes it.
fn app_fee(ambra: &Ambra) -> ambra_core::api::FeeAsset {
    ambra_core::api::FeeAsset { asset_id: ambra.asset().to_string(), rate: SEQUENCE_RATE }
}

/// A move and a leave through the app's own functions: quoted before the review with nothing
/// signed, then signed after Confirm against the record the review showed, paying exactly the fee
/// it showed. When the record in force changed in between (another device moved it), nothing is
/// signed: "Something changed since this was shown".
#[test]
fn a_move_and_a_leave_are_signed_against_the_reviewed_record() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        let (node, mut ambra, esplora, producer, pool_p) = die_case(&format!("ambra_pinned_{i}"), &extra);
        let (_, pool_q) = random_key();
        let (_, pool_r) = random_key();
        let b = first_join(&mut ambra, &pool_p, &[]);
        send_taken(&ambra, &b, &[]);
        assert!(node.produce(&producer).iter().any(|t| t.to_string() == b.record));
        as_app(&ambra);
        let probes = vec![pool_p.to_hex(), pool_q.to_hex(), pool_r.to_hex()];
        let reviewed = format!("{}:0", b.record);
        // The reading through the app: in P.
        let state = ambra_core::api::staking_state(MNEMONIC.into(), ambra.esplora.clone(), probes.clone(), None).unwrap();
        assert_eq!(state.live.as_ref().map(|l| format!("{}:{}", l.txid, l.vout)), Some(reviewed.clone()), "{rule}");
        // The move to Q quoted; meanwhile another device moves the record to R, mined.
        let quoted = ambra_core::api::quote_delegation_spend(MNEMONIC.into(), ambra.esplora.clone(), reviewed.clone(), Some(pool_q.to_hex()), probes.clone(), app_fee(&ambra)).unwrap();
        ambra.wollet = esplora.scanned(ambra.chain.network);
        let (other, _) = spend(&node, &ambra, &producer, Some(pool_r.clone()), "another device's move");
        // Confirm: nothing is signed against a record no longer in force.
        let e = ambra_core::api::build_delegation_spend(MNEMONIC.into(), ambra.esplora.clone(), reviewed.clone(), Some(pool_q.to_hex()), probes.clone(), app_fee(&ambra), quoted)
            .unwrap_err()
            .to_string();
        assert!(e.contains(staking::STEP_CHANGED), "{rule}: {e}");
        // The leave of the record in force now, through the app: it pays exactly what was shown.
        let now = format!("{other}:0");
        let shown = ambra_core::api::quote_delegation_spend(MNEMONIC.into(), ambra.esplora.clone(), now.clone(), None, probes.clone(), app_fee(&ambra)).unwrap();
        let raw = ambra_core::api::build_delegation_spend(MNEMONIC.into(), ambra.esplora.clone(), now, None, probes.clone(), app_fee(&ambra), shown).unwrap();
        assert_eq!(staking::fee_paid(&raw).unwrap(), shown, "{rule}: the fee shown, exactly");
        let id = staking::broadcast(&ambra.esplora, &raw).unwrap();
        assert!(node.produce(&producer).iter().any(|t| t.to_string() == id), "{rule}: the leave mined");
        assert_eq!(node.delegation_of(&ambra.staker), None, "{rule}");
        println!("{rule}: quoted {quoted} for the move; the record changed before Confirm: nothing signed; the leave paid {shown}, as shown");
    }
}

/// Another device's join MINED between this phone's reading and its build: the build, through the
/// app's own functions, refuses before anything is signed or paid (a join from a payment and a join
/// from a coin at the staking address).
#[test]
fn a_join_whose_key_is_in_a_pool_by_now_is_not_paid_for() {
    for (i, (rule, extra)) in rule_configs().into_iter().enumerate() {
        for from_coin in [false, true] {
            let (node, mut ambra, esplora, producer, pool_p) = die_case(&format!("ambra_mined_meanwhile_{i}_{from_coin}"), &extra);
            let net = ambra.chain.network;
            let (_, pool_q) = random_key();
            let atoms = ambra.join_payment(&node) * 3;
            let other_coin = split_off(&node, &mut ambra, &esplora, &producer, atoms, 9);
            if from_coin {
                // A coin at the staking address, as a join from a coin uses.
                let shape = staking::plan_join(&ambra.key_coins(), &ambra.fee);
                let to_key = lwk_wollet::elements::Address::from_script(&lwk_wollet::sequentia_delegation::p2wpkh_script_pubkey(&ambra.staker), None, net.address_params()).unwrap();
                let tx = ambra.pset_tx(TxBuilder::new(net).add_explicit_recipient(&to_key, shape.payment, ambra.asset()).unwrap().set_wallet_utxos(
                    ambra.wollet.spendable_utxos().unwrap().iter().map(|u| u.outpoint).filter(|o| *o != other_coin).collect()));
                let id = node.send(&hex_of(&tx));
                assert!(node.produce(&producer).contains(&id));
                ambra.wollet = esplora.scanned(net);
            }
            as_app(&ambra);
            // The review: the plan through the app.
            let plan = ambra_core::api::join_plan(MNEMONIC.into(), ambra.esplora.clone(), app_fee(&ambra), vec![]).unwrap();
            assert_eq!(plan.coin.is_some(), from_coin, "{rule}");
            // Meanwhile another device joins from the other coin, and it is mined.
            let shape = staking::plan_join(&[], &ambra.fee);
            let others: Vec<OutPoint> = ambra.wollet.spendable_utxos().unwrap().iter().map(|u| u.outpoint).filter(|o| *o != other_coin).collect();
            let pd = pay_forced(&mut ambra, shape.payment, &[other_coin], &others);
            let bd = staking::build_join_with_signed(&ambra.chain, &ambra.esplora, &pd, &ambra.staker_secret, &pool_p, &ambra.fee, &shape).unwrap();
            send_taken(&ambra, &bd, &[]);
            assert!(node.produce(&producer).iter().any(|t| t.to_string() == bd.record), "{rule}: the other device's record mined");
            // The build after Confirm, through the app.
            let built = if from_coin {
                ambra_core::api::build_join_with_coin(MNEMONIC.into(), ambra.esplora.clone(), pool_q.to_hex(), app_fee(&ambra), plan, vec![]).map(|_| ())
            } else {
                ambra_core::api::build_delegate_tx(MNEMONIC.into(), ambra.esplora.clone(), pool_q.to_hex(), None, None, app_fee(&ambra), plan, vec![]).map(|_| ())
            };
            let e = built.expect_err("refused before signing").to_string();
            assert!(e.contains(staking::STEP_CHANGED), "{rule}: {e}");
            assert!(mempool_of(&node).is_empty(), "{rule}: nothing sent");
            println!("{rule}, from a coin {from_coin}: another device's join mined since the reading; the build refuses before signing");
        }
    }
}
