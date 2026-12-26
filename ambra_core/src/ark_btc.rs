//! BTC on the Bitcoin ark: Second's Bark client (`bark::Wallet`, from the
//! arca repository's `arca-wallet` crate) against an ark server on Bitcoin
//! (testnet4 here), from the same recovery phrase as the rest of the wallet.
//! BTC stays native bitcoin: the ark holds it in Bitcoin transactions the
//! holder can always take on the chain.
//!
//! One wallet is open at a time, driven on a runtime of its own. Every call
//! answers JSON as text, and fails with `{"error": {"kind": "ark", "message"}}`.
//!
//! Boarding spends the kit's own BTC: the kit builds and signs an ordinary
//! payment from the shared address to the board's funding address
//! ([`bark::Wallet::board_funding_address`]), and Bark takes it as a finished
//! PSBT ([`bark::Wallet::board_psbt`]), so a board is one transaction and the
//! wallet keeps no second on-chain wallet.

use std::path::{Path, PathBuf};
use std::str::FromStr;
use std::sync::{Mutex, OnceLock};

use bark::ark::bitcoin::{self, consensus, Address, Amount, Network};
use bark::actions::lightning::pay::LightningSendState;
use bark::actions::lightning::receive::LightningReceiveState;
use bark::ark::lightning::{Invoice, PaymentHash};
use bark::ark::Address as ArkAddress;
use bark::bip39;
use bark::{Config, OpenWalletArgs, Wallet, WalletSeed};
use serde_json::{json, Value};

fn runtime() -> &'static tokio::runtime::Runtime {
    static RT: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
    RT.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .expect("a runtime")
    })
}

static WALLET: Mutex<Option<std::sync::Arc<Wallet>>> = Mutex::new(None);

/// The Bitcoin ark watchtowers of the open wallet's server and the file that
/// keeps the deposits they hold ([`tower_pass`]).
static TOWERS: Mutex<Option<(PathBuf, Vec<String>)>> = Mutex::new(None);

/// Whether the wallet deposits its coins with the towers. Off: it still asks
/// the plan, so a coin a tower holds never gets a scheduled renewal too.
const TOWER_DEPOSITS: bool = false;

/// A refusal as the app reads it.
pub fn refusal(msg: impl std::fmt::Display) -> Value {
    json!({"error": {"kind": "ark", "message": format!("{:#}", msg)}})
}

fn err(e: anyhow::Error) -> Value {
    refusal(e)
}

fn wallet() -> Result<std::sync::Arc<Wallet>, Value> {
    WALLET.lock().expect("lock").clone().ok_or_else(|| refusal("the Bitcoin wallet is not open"))
}

/// The directory of the ark wallet of `mnemonic` under the app's `dir`: one per
/// recovery phrase, named by its fingerprint, so two phrases never share a store.
pub fn datadir(dir: &Path, network: Network, mnemonic: &bip39::Mnemonic) -> PathBuf {
    let fp = WalletSeed::new_from_mnemonic(network, mnemonic).fingerprint();
    dir.join(format!("ark-{}", fp))
}

fn network(name: &str) -> Result<Network, Value> {
    match name {
        "testnet4" => Ok(Network::Testnet4),
        "signet" => Ok(Network::Signet),
        "regtest" => Ok(Network::Regtest),
        "bitcoin" | "mainnet" => Ok(Network::Bitcoin),
        o => Err(refusal(format!("unknown Bitcoin network {:?}", o))),
    }
}

/// Opens (creating when there is none, and then recovering what the server
/// holds for this phrase) the ark wallet of `mnemonic` against the server at
/// `server` with the chain read from the esplora at `esplora`. A wallet open
/// already for the same phrase is kept. The answer is `{"fingerprint",
/// "server_pubkey", "network"}`.
pub fn open(dir: &Path, mnemonic: &str, net: &str, server: &str, esplora: &str) -> Result<Value, Value> {
    #[cfg(target_os = "android")]
    android_logger::init_once(
        android_logger::Config::default().with_max_level(log::LevelFilter::Info).with_tag("bark"),
    );
    let network = network(net)?;
    let m = bip39::Mnemonic::from_str(mnemonic.trim()).map_err(|e| refusal(format!("the recovery phrase: {}", e)))?;
    let seed = WalletSeed::new_from_mnemonic(network, &m);
    if let Some(w) = WALLET.lock().expect("lock").clone() {
        if w.fingerprint() == seed.fingerprint() {
            return Ok(json!({"fingerprint": w.fingerprint().to_string(), "network": net, "kept": true}));
        }
    }
    let dd = datadir(dir, network, &m);
    let mut config = Config::network_default(network);
    config.server_address = server.to_string();
    config.esplora_address = Some(esplora.to_string());
    config.bitcoind_address = None;
    let mut args = OpenWalletArgs {
        datadir: Some(dd),
        create_if_not_exists: true,
        run_daemon: false,
        ..Default::default()
    };
    // The phrase's BIP84 account, the kit's own BTC at the shared address, as Bark's onchain
    // wallet: it pays an exit's fees ([`exit`]).
    runtime().block_on(arca_bark_wasm::exit::attach_funding(&mut args, network, mnemonic)).map_err(err)?;
    let w = runtime().block_on(Wallet::open(network, seed, config, args)).map_err(err)?;
    let props = runtime().block_on(w.properties()).map_err(err)?;
    let out = json!({
        "fingerprint": props.fingerprint.to_string(),
        "network": net,
        "server_pubkey": props.server_pubkey.map(|k| k.to_string()),
    });
    // The server's site runs its watchtower at /btc-watchtower.
    let origin: String = server.splitn(4, '/').take(3).collect::<Vec<_>>().join("/");
    *TOWERS.lock().expect("lock") = Some((dd_towers(dir, network, &m), vec![format!("{}/btc-watchtower", origin)]));
    *WALLET.lock().expect("lock") = Some(std::sync::Arc::new(w));
    Ok(out)
}

fn dd_towers(dir: &Path, network: Network, m: &bip39::Mnemonic) -> PathBuf {
    datadir(dir, network, m).join("towers.json")
}

/// The coins `schedule_refreshes` leaves out after a tower pass: those a
/// tower holds a deposit for (`covered`), and those whose deposit a tower
/// accepted in this pass. A coin the plan meant for a deposit that no tower
/// took is renewed as any other: a coin gets either a tower or a scheduled
/// renewal, never both, and never neither.
pub fn tower_except(plan: &Value, accepted: &[String]) -> Vec<String> {
    let mut ids: Vec<String> = accepted.to_vec();
    for c in plan["covered"].as_array().cloned().unwrap_or_default() {
        if let Some(v) = c["vtxo"].as_str() {
            if !ids.iter().any(|i| i == v) {
                ids.push(v.to_string());
            }
        }
    }
    ids
}

/// Bitcoin ark watchtowers, before renewals are scheduled: the library's
/// plan (`tower_plan`) says which deposits to send, which to take back (a
/// coin spent, or left to its renewal) and which coins a tower covers.
/// Deposits are sent only when [`TOWER_DEPOSITS`] is on; withdrawals always,
/// so a deposit never outlives its coin. Answers the coins to leave out of
/// the renewals; without a plan, the coins a tower holds.
async fn tower_pass(w: &Wallet) -> Vec<String> {
    let Some((file, towers)) = TOWERS.lock().expect("lock").clone() else { return vec![] };
    let mut kept: Vec<Value> = std::fs::read_to_string(&file).ok()
        .and_then(|t| serde_json::from_str::<Vec<Value>>(&t).ok()).unwrap_or_default();
    let kept_ids = |k: &Vec<Value>| k.iter().filter_map(|d| d["vtxo"].as_str().map(String::from)).collect::<Vec<_>>();
    let http = reqwest::Client::builder().timeout(std::time::Duration::from_secs(20)).build();
    let Ok(http) = http else { return kept_ids(&kept) };
    let mut named = vec![];
    if TOWER_DEPOSITS {
        for url in &towers {
            if let Ok(r) = http.get(format!("{}/v1/info", url)).send().await {
                if let Ok(info) = r.json::<Value>().await {
                    named.push(json!({"url": url, "info": info}));
                }
            }
        }
    }
    let plan = match arca_bark_wasm::tower::run(w, "tower_plan", &json!({"towers": named, "deposited": kept})).await {
        Ok(p) => p,
        Err(e) => {
            log::warn!("tower plan: {:#}", e);
            return kept_ids(&kept);
        }
    };
    log::info!("tower plan: {} covered, {} not covered, {} not worth it, deposits {}",
        plan["covered"].as_array().map_or(0, |v| v.len()), plan["uncovered"].as_array().map_or(0, |v| v.len()),
        plan["not_worth"].as_array().map_or(0, |v| v.len()), if TOWER_DEPOSITS { "on" } else { "off" });
    let mut accepted = vec![];
    if TOWER_DEPOSITS {
        for d in plan["deposit"].as_array().cloned().unwrap_or_default() {
            let tower = d["tower"].as_str().unwrap_or("");
            match http.post(format!("{}/v1/deposit", tower)).json(&d["body"]).send().await {
                Ok(r) if r.status().is_success() => {
                    accepted.push(d["vtxo"].as_str().unwrap_or("").to_string());
                    kept.push(json!({"tower": tower, "vtxo": d["vtxo"], "claim_txid": d["claim_txid"]}));
                }
                Ok(r) => log::warn!("tower {} refused a deposit: {}", tower, r.status()),
                Err(e) => log::warn!("tower {}: {:#}", tower, e),
            }
        }
    }
    for wd in plan["withdraw"].as_array().cloned().unwrap_or_default() {
        let tower = wd["tower"].as_str().unwrap_or("").to_string();
        if let Ok(r) = http.post(format!("{}/v1/withdraw", tower)).json(&wd["body"]).send().await {
            if r.status().is_success() || r.status() == reqwest::StatusCode::NOT_FOUND {
                kept.retain(|k| !(k["tower"].as_str() == Some(tower.as_str()) && k["vtxo"] == wd["vtxo"]));
            }
        }
    }
    let _ = std::fs::write(&file, serde_json::to_string(&kept).unwrap_or_else(|_| "[]".into()));
    tower_except(&plan, &accepted)
}

/// Closes the open wallet.
pub fn close() {
    WALLET.lock().expect("lock").take();
    TOWERS.lock().expect("lock").take();
}

fn sats(a: Amount) -> String {
    a.to_sat().to_string()
}

/// What the wallet holds, in sats: `spendable` (in the ark now), and what is on
/// its way (`pending_board`, `pending_in_round`, `claimable_lightning_receive`)
/// or leaving (`pending_lightning_send`, `pending_exit`); and how many boards are
/// still in progress (`boards_in_progress`, those not yet broadcast included), each
/// with its funding transaction (`boards`). With the server's info from the last
/// handshake, also what one board may carry (`max_board`: the server's largest coin;
/// a board makes one coin, `null` when it names no largest), the least it takes
/// (`min_board`), and the Bitcoin confirmations a board waits for before it can be
/// spent (`board_confirmations`).
pub fn balance() -> Result<Value, Value> {
    let w = wallet()?;
    let b = runtime().block_on(w.balance()).map_err(err)?;
    let pending = runtime().block_on(w.pending_boards()).unwrap_or_default();
    let info = runtime().block_on(w.ark_info()).ok().flatten();
    // Each board in progress by its funding transaction, so the app can tell one whose
    // transaction the network never took (a failed broadcast) from one waiting for its block.
    let boards: Vec<Value> = pending
        .iter()
        .map(|p| json!({"funding_txid": p.funding_tx.compute_txid().to_string(), "amount": sats(p.amount)}))
        .collect();
    Ok(json!({
        "boards_in_progress": boards.len(),
        "boards": boards,
        "spendable": sats(b.spendable),
        "pending_board": sats(b.pending_board),
        "pending_in_round": sats(b.pending_in_round),
        "claimable_lightning_receive": sats(b.claimable_lightning_receive),
        "pending_lightning_send": sats(b.pending_lightning_send),
        "pending_exit": b.pending_exit.map(sats),
        "max_board": info.as_ref().and_then(|i| i.max_vtxo_amount).map(sats),
        "min_board": info.as_ref().map(|i| sats(i.min_board_amount)),
        "board_confirmations": info.as_ref().map(|i| i.required_board_confirmations),
    }))
}

/// One pass of what the wallet does by itself: the server's news (payments
/// received, boards confirmed, rounds, coins the server renewed while the app
/// was closed), every pending Lightning receive driven on, the renewal of each
/// coin scheduled with the server, and the maintenance that refreshes coins
/// close to their expiry.
///
/// The scheduled renewal ([`bark::Wallet::schedule_refreshes`]) is what keeps
/// the BTC of a phone left closed: the server runs it by itself shortly before
/// the coin's expiry, and the next pass takes the new coin in. The maintenance
/// leaves a coin with a renewal scheduled to the server. Renewals fit under the
/// server's largest coin; a coin due that is alone above it is offboarded to the
/// phrase's own address instead (`offboarded`).
pub fn sync() -> Result<Value, Value> {
    let w = wallet()?;
    runtime().block_on(async {
        w.sync().await;
        let claimed = w.try_claim_all_lightning_receives(false).await.map(|v| v.len()).unwrap_or(0);
        // The tower plan first: a coin a tower covers gets no scheduled renewal.
        let except: std::collections::HashSet<bark::ark::VtxoId> = tower_pass(&w).await.iter()
            .filter_map(|i| i.parse().ok()).collect();
        let scheduled = match w.schedule_refreshes_except(&except).await {
            Ok(s) => {
                arca_bark_wasm::exit::note_server(&w, false);
                s.iter().map(|r| r.vtxos.len()).sum::<usize>()
            }
            Err(e) => {
                log::warn!("scheduling renewals: {:#}", e);
                // A refusal is what [`exit`]'s `exit_auto` acts on.
                arca_bark_wasm::exit::note_server(&w, true);
                0
            }
        };
        // A coin due that is alone above the server's largest (made before the server lowered
        // it) cannot be refreshed: it leaves the ark to the phrase's own first address, where
        // the app boards it again in coins the server takes. The maintenance then refreshes
        // the rest in refreshes that each fit under the largest.
        let offboarded = arca_bark_wasm::exit::offboard_oversized(&w, None).await.unwrap_or_else(|e| {
            log::warn!("offboarding coins above the server's largest: {:#}", e);
            vec![]
        });
        let maintained = w.maintenance().await.map(|_| true).unwrap_or(false);
        Ok(json!({"lightning_receives": claimed, "renewals_scheduled": scheduled, "offboarded": offboarded, "maintained": maintained}))
    })
}

/// Taking coins out of the ark without its server: bark-wasm's exit commands
/// (`exit_estimate`, `exit_start`, `exit_progress`, `exit_claim`, `exit_status`,
/// `exit_auto`), the same the web wallet and the extension run. The fees come
/// from the phrase's own BIP84 coins and a coin is claimed to its first address.
/// `exit_auto` is default mode's one rule: only when the server refused the last
/// renewal or cannot be reached, for coins worth their exit within a day of
/// expiry. `args` is the command's JSON object as text.
pub fn exit(command: &str, args: &str) -> Result<Value, Value> {
    if !arca_bark_wasm::exit::COMMANDS.contains(&command) {
        return Err(refusal(format!("no exit command {:?}", command)));
    }
    let w = wallet()?;
    let a: Value = if args.trim().is_empty() {
        json!({})
    } else {
        serde_json::from_str(args).map_err(|e| refusal(format!("the arguments are not JSON: {}", e)))?
    };
    runtime().block_on(arca_bark_wasm::exit::run(&w, command, &a)).map_err(err)
}

/// Brings the store up to date with what other wallets of the same phrase did
/// since it was made: coins they boarded or received, read from the server's
/// recovery mailbox and imported when the store lacks them, and coins they
/// spent, marked spent. [`open`] recovers only when it creates the store, so a
/// second device, or a store kept across a remove and an import, learns of them
/// only here. A board the phrase's own Bitcoin coins funded that no wallet of
/// the phrase registered (its device lost before the board's confirmations)
/// is found on the chain and taken in (`boards`, bark-wasm's
/// `boards_on_chain`). The native twin of bark-wasm's `catch_up`:
/// `{"recovered", "recovered_sat", "spent_elsewhere", "failed", "complete",
/// "boards"}`.
pub fn catch_up() -> Result<Value, Value> {
    let w = wallet()?;
    let r = runtime().block_on(w.catch_up_from_server()).map_err(err)?;
    let boards = runtime().block_on(arca_bark_wasm::command::boards_on_chain(&w));
    Ok(json!({
        "recovered": r.recovery.recovered().ids().map(|i| i.to_string()).collect::<Vec<_>>(),
        "recovered_sat": sats(r.recovery.recovered().total_amount()),
        "spent_elsewhere": r.spent_elsewhere.iter().map(|i| i.to_string()).collect::<Vec<_>>(),
        "failed": r.recovery.failed().ids().map(|i| i.to_string()).collect::<Vec<_>>(),
        "complete": r.recovery.is_complete(),
        "boards": boards,
    }))
}

/// The wallet's movements (Bark's history: each with its `subsystem`, `status`,
/// `effective_balance` in sats, `received_on`, `metadata` and `time`), newest
/// first, at most `limit`.
pub fn history(limit: usize) -> Result<Value, Value> {
    let w = wallet()?;
    let mut ms = runtime().block_on(w.history()).map_err(err)?;
    ms.truncate(limit);
    serde_json::to_value(&ms).map_err(|e| refusal(format!("the history: {}", e)))
}

/// A new ark address of the wallet's: what another wallet of the same ark pays
/// in seconds.
pub fn address() -> Result<Value, Value> {
    let w = wallet()?;
    let a = runtime().block_on(w.new_address()).map_err(err)?;
    Ok(json!({"address": a.to_string()}))
}

/// What `destination` is, as the wallet would pay it: `ark` (an address of an
/// ark), `lightning` (a BOLT11 invoice) or `onchain` (a Bitcoin address), or
/// `none`.
pub fn kind_of(destination: &str) -> &'static str {
    let d = destination.trim();
    if ArkAddress::from_str(d).is_ok() {
        "ark"
    } else if bark::lightning_invoice::Bolt11Invoice::from_str(d).is_ok() {
        "lightning"
    } else if Address::from_str(d).is_ok() {
        "onchain"
    } else {
        "none"
    }
}

/// Pays `sats` to `destination` out of the ark: an ark address in the ark
/// (seconds), an invoice over Lightning (its own amount unless it names
/// none), a Bitcoin address on the chain (after a Bitcoin block). The answer
/// is `{"kind", "txid"?}`; for an invoice, `{"kind", "payment_hash", "state",
/// ...}` with the payment's state as [`pay`] gives it.
pub fn send(destination: &str, sats_amount: Option<u64>) -> Result<Value, Value> {
    let w = wallet()?;
    let d = destination.trim();
    let amount = sats_amount.map(Amount::from_sat);
    match kind_of(d) {
        "ark" => {
            let a = ArkAddress::from_str(d).map_err(|e| refusal(format!("the address: {}", e)))?;
            let amount = amount.ok_or_else(|| refusal("the amount is missing"))?;
            runtime().block_on(w.send_arkoor_payment(&a, amount)).map_err(err)?;
            Ok(json!({"kind": "ark"}))
        },
        "lightning" => {
            // A payee that holds the payment (a hold invoice) has not been paid until it takes
            // it, and may fail it back: the answer carries the payment's state, as [`pay`] gives
            // it, and its hash, which [`pay_status`] follows to its end.
            let inv = bark::lightning_invoice::Bolt11Invoice::from_str(d).map_err(|e| refusal(format!("the invoice: {}", e)))?;
            let hash = PaymentHash::from(&inv);
            let st = runtime().block_on(async {
                match w.pay_lightning_invoice(inv, amount, true).await {
                    Ok(_) => Ok(send_state(w.lightning_send_state(hash).await.map_err(err)?)),
                    Err(e) => match w.lightning_send_state(hash).await.map_err(err)? {
                        LightningSendState::Unknown => Err(err(e)),
                        st => Ok(send_state(st)),
                    },
                }
            })?;
            let mut v = json!({"kind": "lightning", "payment_hash": hash.to_string()});
            if let (Some(o), Some(s)) = (v.as_object_mut(), st.as_object()) {
                o.extend(s.clone());
            }
            Ok(v)
        },
        "onchain" => {
            let a = Address::from_str(d)
                .map_err(|e| refusal(format!("the address: {}", e)))?
                .require_network(runtime().block_on(w.network()).map_err(err)?)
                .map_err(|e| refusal(format!("the address: {}", e)))?;
            let amount = amount.ok_or_else(|| refusal("the amount is missing"))?;
            let txid = runtime().block_on(w.send_onchain(a, amount)).map_err(err)?;
            Ok(json!({"kind": "onchain", "txid": txid.to_string()}))
        },
        _ => Err(refusal("not an ark address, an invoice or a Bitcoin address")),
    }
}

/// A Bitcoin address, read before the wallet is asked anything: an
/// offboard's destination ([`offboard_fee`], [`offboard_max`]).
fn bitcoin_address(destination: &str) -> Result<Address<bitcoin::address::NetworkUnchecked>, Value> {
    Address::from_str(destination.trim()).map_err(|_| refusal("not a Bitcoin address"))
}

/// The address checked against the open wallet's network.
fn on_network(w: &Wallet, a: Address<bitcoin::address::NetworkUnchecked>) -> Result<Address, Value> {
    a.require_network(runtime().block_on(w.network()).map_err(err)?)
        .map_err(|e| refusal(format!("the address: {}", e)))
}

/// What paying `sats` out of the ark to the Bitcoin address `destination`
/// costs now (an offboard: [`send`]'s `onchain`), its fee on top of the
/// amount: `{"fee", "gross", "vtxos"}`, `vtxos` the number of the ark's coins
/// that would pay it. The native twin of bark-wasm's `offboard_fee`.
///
/// Bark's `estimate_send_onchain` never refuses for want of coins: when its
/// selection fails for any reason (too little spendable, more coins needed
/// than the server's `max_offboard_inputs`, a fee that does not converge) it
/// prices the amount as one coin expiring last, the most it could cost, and
/// selects nothing. `vtxos` is then 0: the fee is that ceiling, and the ark
/// cannot make this payment now as it stands.
pub fn offboard_fee(destination: &str, sats_amount: u64) -> Result<Value, Value> {
    let a = bitcoin_address(destination)?;
    if sats_amount == 0 {
        return Err(refusal("an amount greater than zero"));
    }
    let w = wallet()?;
    let dest = on_network(&w, a)?;
    let e = runtime().block_on(w.estimate_send_onchain(&dest, Amount::from_sat(sats_amount))).map_err(err)?;
    Ok(json!({"fee": sats(e.fee), "gross": sats(e.gross_amount), "vtxos": e.vtxos_spent.len()}))
}

/// The most a payment out of `have` sats can carry once its own fee is paid
/// out of them, `price` pricing each amount tried as `(its fee, whether coins
/// were found to pay it)`: everything priced, the fee taken off, priced again
/// (a fee may grow with the amount), at most six times, keeping the largest
/// amount that fits with its own fee and that coins were found for (Bark
/// prices an amount it cannot pay all the same: [`offboard_fee`]). `(amount,
/// its fee)`; `(0, the fee)` when the fee takes everything. The web wallet's
/// `btcArk.max` (btc-ark.js `max`), which does not yet ask whether coins were
/// found: change the two together.
pub fn largest_payable<E>(have: u64, mut price: impl FnMut(u64) -> Result<(u64, bool), E>) -> Result<(u64, u64), E> {
    let (mut amount, mut best, mut best_fee, mut last_fee) = (have, 0u64, 0u64, 0u64);
    for _ in 0..6 {
        if amount == 0 {
            break;
        }
        let (fee, covered) = price(amount)?;
        last_fee = fee;
        if covered && amount.saturating_add(fee) <= have && amount > best {
            best = amount;
            best_fee = fee;
        }
        let next = have.saturating_sub(fee);
        if next == amount {
            break;
        }
        amount = next;
    }
    Ok((best, if best > 0 { best_fee } else { last_fee }))
}

/// What one offboard can draw on, of the coins `(amount, exit depth)`: the
/// `max_inputs` largest of those whose exit depth is under `max_depth`. Bark's
/// `send_onchain` selects from exactly those (its `spend_input_selection`,
/// capped at the server's `max_offboard_inputs`), and a selection at the cap
/// keeps the largest coins it has seen, so no payment and its fee reach past
/// this however much more is spendable.
pub fn offboard_reach(coins: impl IntoIterator<Item = (u64, u16)>, max_inputs: usize, max_depth: u16) -> u64 {
    let mut amounts: Vec<u64> = coins.into_iter().filter(|&(_, depth)| depth < max_depth).map(|(a, _)| a).collect();
    amounts.sort_unstable_by(|a, b| b.cmp(a));
    amounts.into_iter().take(max_inputs).fold(0, u64::saturating_add)
}

/// The most the ark can pay the Bitcoin address `destination` now, the
/// payment's own fee paid out of what one offboard can draw on
/// ([`offboard_reach`]: at most the server's `max_offboard_inputs` coins),
/// priced as [`offboard_fee`] prices it and sized by [`largest_payable`], an
/// amount Bark's estimate found no coins for never taken. `{"max", "fee",
/// "spendable", "reach", "min"}` in sats: `max` is "0" when the fee takes all
/// there is, `reach` is what one offboard can draw on of what is `spendable`,
/// and `min` is the least the destination takes (its dust), under which the
/// ark sends nothing. The web wallet's `btcArk.max(to)`.
///
/// Bark leaves one difference it gives no way to close: its estimate selects
/// without the exit-depth limit its send applies (`spend_input_selection` and
/// the server connection that prices the offboard are private), so when the
/// ark holds coins at the server's exit depth the fee priced may be that of
/// other coins than the send spends.
pub fn offboard_max(destination: &str) -> Result<Value, Value> {
    let a = bitcoin_address(destination)?;
    let w = wallet()?;
    let dest = on_network(&w, a)?;
    let (have, reach) = runtime()
        .block_on(async {
            let info = w.require_ark_info().await?;
            let have = w.balance().await?.spendable.to_sat();
            let coins = w.spendable_vtxos().await?;
            let reach = offboard_reach(
                coins.iter().map(|v| (v.amount().to_sat(), v.exit_depth)),
                info.max_offboard_inputs,
                info.max_vtxo_exit_depth,
            );
            anyhow::Ok((have, reach.min(have)))
        })
        .map_err(err)?;
    let (max, fee) = largest_payable(reach, |amount| {
        runtime()
            .block_on(w.estimate_send_onchain(&dest, Amount::from_sat(amount)))
            .map(|e| (e.fee.to_sat(), !e.vtxos_spent.is_empty()))
    })
    .map_err(err)?;
    Ok(json!({
        "max": max.to_string(),
        "fee": fee.to_string(),
        "spendable": have.to_string(),
        "reach": reach.to_string(),
        "min": sats(dest.script_pubkey().minimal_non_dust()),
    }))
}

/// An invoice of `sats` paid into the ark: claimed by [`sync`] while the app
/// runs, or at once by [`receive_status`] with `claim`. The answer is
/// `{"invoice", "payment_hash", "expires_at"}`.
pub fn invoice(sats_amount: u64, description: Option<String>) -> Result<Value, Value> {
    let w = wallet()?;
    let inv = runtime()
        .block_on(w.bolt11_invoice(Amount::from_sat(sats_amount), description, None))
        .map_err(err)?;
    let expires_at = inv.duration_since_epoch().as_secs() + inv.expiry_time().as_secs();
    Ok(json!({
        "invoice": inv.to_string(),
        "payment_hash": PaymentHash::from(&inv).to_string(),
        "expires_at": expires_at,
    }))
}

/// An invoice of `sats` paid into the ark that commits to `description_hash`
/// (64 hex characters) in its `h` field instead of carrying a memo: a payment
/// name's, whose payer checks it against the LNURL-pay metadata it was served
/// (if it checks the description hash). The wallet refuses an invoice without exactly that hash, which a
/// server that cannot make one answers with. The answer is as [`invoice`]'s.
pub fn invoice_committed(sats_amount: u64, description_hash: &str) -> Result<Value, Value> {
    use bitcoin::hex::FromHex;
    let bytes = <[u8; 32]>::from_hex(description_hash.trim())
        .map_err(|_| refusal("a description hash is 64 hex characters"))?;
    let hash = <bitcoin::hashes::sha256::Hash as bitcoin::hashes::Hash>::from_byte_array(bytes);
    let w = wallet()?;
    let inv = runtime()
        .block_on(w.bolt11_invoice_with_description_hash(Amount::from_sat(sats_amount), hash, None))
        .map_err(err)?;
    let expires_at = inv.duration_since_epoch().as_secs() + inv.expiry_time().as_secs();
    Ok(json!({
        "invoice": inv.to_string(),
        "payment_hash": PaymentHash::from(&inv).to_string(),
        "expires_at": expires_at,
    }))
}

// The calls below are the ones the trade composer makes of a Bitcoin Lightning
// wallet, answered by the ark. They are the native twins of the commands of
// the same names in arca's `bark-wasm/src/command.rs`, which the web wallet's
// ark runs: change them together.

/// The longest lock, in blocks, a Lightning payment out of the ark can take:
/// the server pays with at most its HTLC-send delta less its own margin.
fn max_route_delay(info: &bark::ark::ArkInfo) -> u32 {
    (info.htlc_send_expiry_delta as u32).saturating_sub(info.htlc_expiry_delta as u32)
}

fn send_state(st: LightningSendState) -> Value {
    match st {
        LightningSendState::Paid(p) => json!({"state": "complete", "preimage": p.preimage.to_string()}),
        LightningSendState::InProgress(s) => json!({"state": "pending", "fee": sats(s.fee), "amount": sats(s.payment_amount)}),
        LightningSendState::Unknown => json!({"state": "none"}),
    }
}

fn receive_state(st: LightningReceiveState) -> Value {
    match st {
        LightningReceiveState::Settled(r) => json!({"state": "paid", "preimage": r.preimage.to_string(), "amount": sats(r.amount)}),
        LightningReceiveState::InProgress(r) => json!({"state": "waiting", "invoice": r.invoice.to_string()}),
    }
}

fn payment_hash(hash: &str) -> Result<PaymentHash, Value> {
    PaymentHash::from_str(hash.trim()).map_err(|_| refusal("not a payment hash"))
}

/// What paying `sats` over Lightning out of the ark costs now, and the longest
/// lock the server's payment may take: `{"fee", "gross", "max_route_delay"}`.
pub fn pay_fee(sats_amount: u64) -> Result<Value, Value> {
    let w = wallet()?;
    runtime().block_on(async {
        let info = w.require_ark_info().await.map_err(err)?;
        let e = w.estimate_lightning_send_fee(Amount::from_sat(sats_amount)).await.map_err(err)?;
        Ok(json!({"fee": sats(e.fee), "gross": sats(e.gross_amount), "max_route_delay": max_route_delay(&info)}))
    })
}

/// Pays the invoice out of the ark, refused before anything moves when its fee
/// would be more than `max_fee_sats` or the route's lock could run past
/// `max_delay` blocks. A payment already made under the invoice's hash is
/// never made again: its state is the answer. The answer is
/// `{"state": "complete", "preimage"} | {"state": "pending"} | {"state":
/// "failed", "reason"}`.
pub fn pay(invoice: &str, max_fee_sats: Option<u64>, max_delay: Option<u32>, wait: bool) -> Result<Value, Value> {
    let w = wallet()?;
    let inv = bark::lightning_invoice::Bolt11Invoice::from_str(invoice.trim())
        .map_err(|e| refusal(format!("the invoice does not decode: {}", e)))?;
    let hash = PaymentHash::from(&inv);
    runtime().block_on(async {
        match w.lightning_send_state(hash).await.map_err(err)? {
            LightningSendState::Unknown => {},
            st => return Ok(send_state(st)),
        }
        let msat = inv.amount_milli_satoshis().ok_or_else(|| refusal("the invoice names no amount"))?;
        let amount = Amount::from_sat(msat.div_ceil(1000));
        let info = w.require_ark_info().await.map_err(err)?;
        if let Some(max) = max_delay {
            if max_route_delay(&info) > max {
                return Err(refusal(format!(
                    "refused: a payment from the ark may lock for {} blocks, more than the {} allowed",
                    max_route_delay(&info),
                    max
                )));
            }
        }
        let fee = w.estimate_lightning_send_fee(amount).await.map_err(err)?.fee;
        if let Some(max) = max_fee_sats {
            if fee > Amount::from_sat(max) {
                return Err(refusal(format!(
                    "refused: the payment's fee of {} sat is more than the {} allowed",
                    fee.to_sat(),
                    max
                )));
            }
        }
        match w.pay_lightning_invoice(Invoice::Bolt11(inv), None, wait).await {
            Ok(_) => Ok(send_state(w.lightning_send_state(hash).await.map_err(err)?)),
            Err(e) => match w.lightning_send_state(hash).await.map_err(err)? {
                LightningSendState::Unknown => Ok(json!({"state": "failed", "reason": format!("{:#}", e)})),
                st => Ok(send_state(st)),
            },
        }
    })
}

/// A payment's state under `hash`; with `drive`, the wallet first asks the
/// server how it stands. `{"state": "none" | "pending" | "complete",
/// "preimage"?}`.
pub fn pay_status(hash: &str, drive: bool) -> Result<Value, Value> {
    let w = wallet()?;
    let h = payment_hash(hash)?;
    runtime().block_on(async {
        let st = if drive {
            w.check_lightning_payment(h, false).await.map_err(err)?
        } else {
            w.lightning_send_state(h).await.map_err(err)?
        };
        Ok(send_state(st))
    })
}

/// A receive's state under `hash`; with `claim`, the wallet first claims a
/// payment the server holds for it. `{"state": "paid", "preimage", "amount",
/// "fee", "net"} | {"state": "waiting"} | {"state": "unknown", "reason"}`
/// (unknown: never made here, or given up). `amount` is what the invoice was
/// paid; `net` is what arrived in the ark, `amount` less the server's fee for
/// a receive of that size (`fee`; both absent when the server's terms cannot be
/// read).
pub fn receive_status(hash: &str, claim: bool) -> Result<Value, Value> {
    let w = wallet()?;
    let h = payment_hash(hash)?;
    runtime().block_on(async {
        let st = if claim { w.try_claim_lightning_receive(h, false).await } else { w.lightning_receive_state(h).await };
        let st = match st {
            Ok(st) => st,
            Err(e) => return Ok(json!({"state": "unknown", "reason": format!("{:#}", e)})),
        };
        let paid = match &st {
            LightningReceiveState::Settled(r) => Some(r.amount),
            _ => None,
        };
        let mut v = receive_state(st);
        if let Some(amount) = paid {
            if let Ok(e) = w.estimate_lightning_receive_fee(amount).await {
                v["fee"] = json!(sats(e.fee));
                v["net"] = json!(sats(e.net_amount));
            }
        }
        Ok(v)
    })
}

/// The funding address of a new board and the key and height it is made for:
/// the kit pays it from the shared address, then [`board_with`] boards it.
pub fn board_address() -> Result<Value, Value> {
    let w = wallet()?;
    runtime().block_on(async {
        let (kp, idx) = w.derive_store_next_keypair().await.map_err(err)?;
        let (addr, expiry) = w.board_funding_address(&kp).await.map_err(err)?;
        Ok(json!({"address": addr.to_string(), "key_index": idx, "expiry_height": expiry}))
    })
}

/// Boards the signed transaction `tx_hex` (the kit's payment to the funding
/// address [`board_address`] gave for `key_index` and `expiry_height`): Bark
/// broadcasts it and registers the board with the server.
pub fn board_with(tx_hex: &str, key_index: u32, expiry_height: u32) -> Result<Value, Value> {
    let w = wallet()?;
    let bytes = hex_decode(tx_hex)?;
    let tx: bitcoin::Transaction = consensus::deserialize(&bytes).map_err(|e| refusal(format!("the transaction: {}", e)))?;
    let mut unsigned = tx.clone();
    for i in unsigned.input.iter_mut() {
        i.witness = bitcoin::Witness::new();
        i.script_sig = bitcoin::ScriptBuf::new();
    }
    let mut psbt = bitcoin::Psbt::from_unsigned_tx(unsigned).map_err(|e| refusal(format!("the transaction: {}", e)))?;
    for (p, i) in psbt.inputs.iter_mut().zip(tx.input.iter()) {
        p.final_script_witness = Some(i.witness.clone());
    }
    runtime().block_on(async {
        // Bark checks every input's amount: each spent output, read from the chain.
        for (p, i) in psbt.inputs.iter_mut().zip(tx.input.iter()) {
            let prev = w.chain().get_tx(&i.previous_output.txid).await.map_err(err)?
                .ok_or_else(|| refusal(format!("the coin {} is not on the chain", i.previous_output)))?;
            let out = prev.output.get(i.previous_output.vout as usize).cloned()
                .ok_or_else(|| refusal(format!("the coin {} is not in its transaction", i.previous_output)))?;
            p.witness_utxo = Some(out);
        }
        let kp = w.peek_keypair(key_index).await.map_err(err)?;
        let b = w.board_psbt(psbt, kp, expiry_height as _).await.map_err(err)?;
        // The transaction is signed and final: put it on the network now rather than
        // leave it to Bark's own push, which waits silently when the chain source
        // answers anything but a clean acceptance. A transaction already there is no harm.
        let pushed = match w.chain().broadcast_tx(&tx).await {
            Ok(()) => Value::Null,
            Err(e) => json!(format!("{:#}", e)),
        };
        w.sync().await;
        Ok(json!({"amount": sats(b.amount), "funding_txid": b.funding_tx.compute_txid().to_string(), "broadcast_error": pushed}))
    })
}

fn hex_decode(s: &str) -> Result<Vec<u8>, Value> {
    let s = s.trim();
    if s.len() % 2 != 0 {
        return Err(refusal("the transaction: odd hex"));
    }
    (0..s.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&s[i..i + 2], 16).map_err(|e| refusal(format!("the transaction: {}", e))))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn kinds() {
        assert_eq!(kind_of("tb1qw508d6qejxtdg4y5r3zarvary0c5xw7kxpjzsx"), "onchain");
        assert_eq!(kind_of("hello"), "none");
        assert_eq!(kind_of(""), "none");
    }

    /// A description hash that is not 64 hex characters is refused before the
    /// wallet is asked for anything.
    #[test]
    fn committed_invoice_needs_a_hash() {
        for bad in ["", "abcd", &"ab".repeat(31), &"zz".repeat(32), &"ab".repeat(33)] {
            let e = invoice_committed(21_000, bad).unwrap_err();
            assert_eq!(e["error"]["message"], "a description hash is 64 hex characters", "{bad}");
        }
    }

    /// Against a live ark: `ARK_SMOKE_SERVER`, `ARK_SMOKE_ESPLORA`, and a fresh
    /// phrase. Opens (creates) the wallet, reads its balance, draws an ark
    /// address, an invoice and a board address. Skipped without the variables.
    #[test]
    fn live_smoke() {
        let (Ok(server), Ok(esplora)) = (std::env::var("ARK_SMOKE_SERVER"), std::env::var("ARK_SMOKE_ESPLORA")) else {
            return;
        };
        let dir = std::env::var("ARK_SMOKE_DIR").expect("ARK_SMOKE_DIR");
        let phrase = std::env::var("ARK_SMOKE_PHRASE")
            .unwrap_or_else(|_| bip39::Mnemonic::generate(12).expect("12 words").to_string());
        let t = std::time::Instant::now();
        let o = open(Path::new(&dir), &phrase, "testnet4", &server, &esplora).expect("open");
        println!("open {:?} in {:?}", o, t.elapsed());
        println!("balance {}", balance().expect("balance"));
        let a = address().expect("address");
        println!("address {}", a);
        assert_eq!(kind_of(a["address"].as_str().unwrap()), "ark");
        let t = std::time::Instant::now();
        println!("sync {} in {:?}", sync().expect("sync"), t.elapsed());
        let t = std::time::Instant::now();
        println!("catch up {} in {:?}", catch_up().expect("catch up"), t.elapsed());
        println!("balance {}", balance().expect("balance"));
        match invoice(20_000, Some("smoke".into())) {
            Ok(i) => {
                println!("invoice {}", i);
                assert_eq!(kind_of(i["invoice"].as_str().unwrap()), "lightning");
                let h = i["payment_hash"].as_str().unwrap();
                println!("receive status {}", receive_status(h, true).expect("receive status"));
                // The wallet's own invoice, paid from an empty ark: refused before anything moves.
                println!("pay own invoice {:?}", pay(i["invoice"].as_str().unwrap(), Some(0), Some(66), false));
                println!("pay status {}", pay_status(h, false).expect("pay status"));
            },
            Err(e) => println!("invoice refused {}", e),
        }
        println!("pay fee {}", pay_fee(20_000).expect("pay fee"));
        let own = "tb1qw508d6qejxtdg4y5r3zarvary0c5xw7kxpjzsx";
        println!("offboard fee {:?}", offboard_fee(own, 20_000));
        println!("offboard max {:?}", offboard_max(own));
        println!("board address {}", board_address().expect("board address"));
        close();
    }

    #[test]
    fn hex() {
        assert_eq!(hex_decode("00ff10").unwrap(), vec![0, 255, 16]);
        assert!(hex_decode("abc").is_err());
    }

    /// #212 as the testnet met it: 11 649 sat spendable while a board still
    /// arrived, the move priced at 7 584 sat. Sent whole it needed 19 233; the
    /// most that fits with its own fee is what is spendable less that fee.
    #[test]
    fn the_largest_payment_leaves_room_for_its_fee() {
        let mut asked = vec![];
        let r = largest_payable(11_649, |a| {
            asked.push(a);
            Ok::<_, ()>(bark(11_649, a, 7_584))
        });
        assert_eq!(r, Ok((4_065, 7_584)));
        assert_eq!(asked, [11_649, 4_065]);
    }

    /// Bark's estimate as `offboard_max` reads it: the fee, and whether its selection found coins
    /// for the amount and that fee out of `have` (it prices the amount all the same when not).
    fn bark(have: u64, amount: u64, fee: u64) -> (u64, bool) {
        (fee, amount + fee <= have)
    }

    #[test]
    fn a_fee_that_takes_everything_leaves_nothing_to_pay() {
        assert_eq!(largest_payable(7_584, |a| Ok::<_, ()>(bark(7_584, a, 7_584))), Ok((0, 7_584)));
        assert_eq!(largest_payable(5_000, |a| Ok::<_, ()>(bark(5_000, a, 7_584))), Ok((0, 7_584)));
        // Nothing spendable: nothing is priced.
        assert_eq!(largest_payable(0, |_| -> Result<(u64, bool), ()> { panic!("priced") }), Ok((0, 0)));
    }

    #[test]
    fn a_fee_that_grows_with_the_amount_is_priced_again() {
        // 100 sat and 1% of the amount.
        let fee = |a: u64| 100 + a / 100;
        let (amount, f) = largest_payable(100_000, |a| Ok::<_, ()>(bark(100_000, a, fee(a)))).unwrap();
        assert_eq!((amount, f), (98_911, 1_089));
        assert!(amount + f <= 100_000);
        assert!(amount + 1 + fee(amount + 1) > 100_000, "one sat more would not fit");
        // A fee that steps up past 5 000 sat: never an amount that does not fit with its own fee,
        // and at most six prices.
        let mut calls = 0;
        let (amount, f) = largest_payable(5_300, |a| {
            calls += 1;
            Ok::<_, ()>(bark(5_300, a, if a > 5_000 { 500 } else { 200 }))
        })
        .unwrap();
        assert_eq!((amount, f), (4_800, 200));
        assert!(calls <= 6);
    }

    #[test]
    fn a_price_refused_is_the_answer() {
        assert_eq!(largest_payable(10_000, |_| Err::<(u64, bool), _>("the server")), Err("the server"));
    }

    /// Bark's estimate prices an amount its selection found no coins for (more coins than one
    /// offboard takes, say) as if it could be paid: such an amount is never the answer, though
    /// it and its fee fit in what is spendable. Nothing rather than a move the ark refuses.
    #[test]
    fn an_amount_bark_found_no_coins_for_is_never_the_answer() {
        // 10 000 spendable, but one offboard reaches 9 000 of it: above that Bark selects nothing.
        let price = |a: u64| Ok::<_, ()>((500, a + 500 <= 9_000));
        assert_eq!(largest_payable(10_000, price), Ok((0, 500)));
        // Sized on what one offboard can draw on, the most it can pay.
        assert_eq!(largest_payable(9_000, price), Ok((8_500, 500)));
    }

    /// What one offboard can draw on: the server's `max_offboard_inputs` largest coins, none at
    /// or past its exit depth (Bark's `send_onchain` selection).
    #[test]
    fn one_offboard_reaches_the_largest_coins_it_may_take() {
        // Twelve coins of 1 000 and a cap of ten: 10 000 of the 12 000 spendable.
        assert_eq!(offboard_reach([(1_000u64, 0u16); 12], 10, 3), 10_000);
        // The largest are kept whatever their order.
        assert_eq!(offboard_reach([(100, 0), (5_000, 0), (100, 0), (3_000, 0)], 2, 3), 8_000);
        // A coin at the exit depth is not taken.
        assert_eq!(offboard_reach([(50_000, 3), (5_000, 2), (3_000, 0)], 10, 3), 8_000);
        assert_eq!(offboard_reach([(5_000u64, 0u16)], 0, 3), 0);
        assert_eq!(offboard_reach(std::iter::empty(), 10, 3), 0);
        assert_eq!(offboard_reach([(u64::MAX, 0), (u64::MAX, 0)], 2, 3), u64::MAX);
    }

    /// The offboard's destination and amount are read before the wallet is asked.
    #[test]
    fn offboard_pricing_refuses_what_is_not_an_offboard() {
        for f in [offboard_fee("hello", 1_000), offboard_max("hello"), offboard_max("")] {
            assert_eq!(f.unwrap_err()["error"]["message"], "not a Bitcoin address");
        }
        let e = offboard_fee("tb1qw508d6qejxtdg4y5r3zarvary0c5xw7kxpjzsx", 0).unwrap_err();
        assert_eq!(e["error"]["message"], "an amount greater than zero");
    }
}
