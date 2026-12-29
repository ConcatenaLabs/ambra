//! `ambra_core` — the shared Rust core for **Ambra**, a non-custodial Sequentia
//! wallet for Android + iOS.
//!
//! It is built on **SWK** (a Sequentia fork of Blockstream LWK) with the
//! `sequentia` feature enabled, so the full Sequentia send-flow — any-asset
//! fees, RBF/CPFP rescue, non-confidential-as-first-class funds, staking — is
//! reachable. The Flutter UI talks to this crate via `flutter_rust_bridge`
//! (wired in a later milestone); for now the functions below are the seed of
//! that API surface and are exercised directly by the smoke test.
//!
//! CONSENSUS LAW (must never be contradicted by the UX layered on top): Bitcoin
//! anchoring is supreme — Sequentia reorgs whenever Bitcoin reorgs away a
//! block's anchor, overriding immediate finality and checkpoints. A tx's real
//! safety depth is the *Bitcoin* confirmation depth of its block's anchor, not
//! its Sequentia block depth.

/// flutter_rust_bridge API surface consumed by the Flutter (Dart) app.
pub mod api;
// The Bitcoin parent-chain wallet + HTLC leg now live in the kit
// (lwk_wollet::btc, feature `btc-blocking`) so every Sequentia wallet shares one
// implementation; api/mod.rs calls into it directly.
/// SeqDEX same-chain atomic swap helpers (JSON serializer + bip32 strip).
mod seqdex;
/// Issuing and reissuing an asset with explicit outputs. `api` wraps it for
/// the testnet.
pub mod issuance;
/// Staking pools on any Sequentia chain: join, find, move and leave a
/// delegation record. `api` wraps it for the testnet.
pub mod staking;

/// Max on the Send screen: the coins behind its figure, drained with no change.
pub mod send_max;
/// The kit's BTC at the shared address, confirmed coins only: what a board of the Bitcoin ark spends.
pub mod btc_confirmed;

/// Contract spends under the five-point rule, through the kit's contract engine.
pub mod contracts;
/// Leaves of an operator's covenant trees: the operator's wallet library
/// (`bark::arca`) with the phone's HTTP and store, and the scheduled job's pass.
pub mod leaves;
pub mod ark_btc;
/// The payment lock: signing, checking and finding the swaps of an asset for on-chain bitcoin.
pub mod paylock;
/// NIP-44 v2 encryption and BIP340-signed Nostr events: the transport of a site pairing.
pub mod nostr;
/// SeqOB passive-CLOB covenant DERIVATION (port of covenant.js: leaves, taptree,
/// planFill, ceilPrice, rate math) — pinned to SWK's golden vectors.
pub mod seqob_covenant_derive;
/// SeqOB relay WIRE (port of seqob.js: deterministic Offer codec + ECDSA
/// sign/verify + cancel + maker identity key) — byte-matched to the Go relay.
pub mod seqob_wire;
pub mod seqob_courier;
/// A resting order's terms in a note the wallet writes to itself in the order's funding (the web
/// wallet's order-note.js format), and the orders those notes rebuild on a restore.
pub mod order_note;
// The cross-chain (BTC<->SEQ asset) swap glue now lives in the kit
// (lwk_wollet::btc::xchain); api/mod.rs's xchain_* shims call into it.
mod frb_generated;

use std::str::FromStr;

use lwk_common::{singlesig_desc, DescriptorBlindingKey, Singlesig};
use lwk_signer::SwSigner;
use lwk_wollet::{Network, Wollet, WolletBuilder, WolletDescriptor};

/// Errors surfaced across the core API (kept as strings for an easy FFI mapping
/// until the FRB layer introduces a typed error enum).
pub type AmbraResult<T> = Result<T, String>;

/// The Sequentia testnet network handle (policy asset, genesis, address params).
pub fn sequentia_testnet() -> Network {
    #[cfg(feature = "test-chain")]
    if let Some((network, _)) = TEST_CHAIN.lock().unwrap_or_else(|e| e.into_inner()).clone() {
        return network;
    }
    Network::sequentia_testnet()
}

/// The chain the core's app-facing functions run on in a test build (feature `test-chain`, never in
/// the app): a regtest node's network and the height its statements rule binds from (0: none).
#[cfg(feature = "test-chain")]
static TEST_CHAIN: std::sync::Mutex<Option<(Network, u32)>> = std::sync::Mutex::new(None);

/// Run the app-facing functions (`api`) on `network`, its statements rule from `statements_from`
/// (0: none), every wallet the app had open forgotten. A test build only.
#[cfg(feature = "test-chain")]
pub fn use_test_chain(network: Network, statements_from: u32) {
    *TEST_CHAIN.lock().unwrap_or_else(|e| e.into_inner()) = Some((network, statements_from));
    api::forget_wallets();
}

/// [`use_test_chain`] for a test that drives the core from Dart: `policy` and `genesis` are
/// NUL-terminated hex. Answers whether the chain was set. A test build only.
///
/// # Safety
/// Both pointers are valid NUL-terminated strings.
#[cfg(feature = "test-chain")]
#[no_mangle]
pub unsafe extern "C" fn ambra_use_test_chain(policy: *const std::ffi::c_char, genesis: *const std::ffi::c_char) -> bool {
    let read = |p| std::ffi::CStr::from_ptr(p).to_str().unwrap_or_default().to_string();
    let (Ok(policy), Ok(genesis)) = (read(policy).parse(), read(genesis).parse()) else { return false };
    let network = lwk_common::ElementsParamsBuilder::new()
        .with_policy_asset(policy)
        .with_genesis_hash(genesis)
        .with_address_params(Network::sequentia_testnet().address_params())
        .build();
    let Ok(network) = network else { return false };
    use_test_chain(Network::CustomElements(network), 0);
    true
}

/// The statements rule's height of the chain [`use_test_chain`] set, if any.
pub fn test_statements_from() -> Option<u32> {
    #[cfg(feature = "test-chain")]
    if let Some((_, h)) = TEST_CHAIN.lock().unwrap_or_else(|e| e.into_inner()).clone() {
        return Some(h);
    }
    None
}

/// Generate a fresh 12-word BIP39 recovery phrase (testnet).
pub fn generate_mnemonic() -> AmbraResult<String> {
    let (_signer, mnemonic) = SwSigner::random(false).map_err(|e| format!("{e:?}"))?;
    Ok(mnemonic.to_string())
}

/// Derive Ambra's standard Sequentia receive descriptor from a BIP39 mnemonic:
/// a single-sig native-segwit (wpkh) CT descriptor with a SLIP-77 blinding key.
/// On Sequentia testnet this yields non-confidential, Bitcoin-format `tb1…`
/// receive addresses (confidentiality is opt-in).
pub fn descriptor_from_mnemonic(mnemonic: &str) -> AmbraResult<String> {
    let signer = SwSigner::new(mnemonic, /* is_mainnet */ false).map_err(|e| format!("{e:?}"))?;
    singlesig_desc(&signer, Singlesig::Wpkh, DescriptorBlindingKey::Slip77)
}

/// App data directory for wallet persistence, set once from Dart at startup via
/// `crate::api::set_data_dir`. When present, the wallet persists its scanned
/// state to disk (per-descriptor, encrypted) so a cold start resumes from there
/// instead of a full re-scan.
static DATA_DIR: std::sync::Mutex<Option<String>> = std::sync::Mutex::new(None);

/// Set the persistence data dir (a writable app directory). No-op if empty.
pub fn set_data_dir(path: String) {
    if !path.is_empty() {
        if let Ok(mut g) = DATA_DIR.lock() {
            *g = Some(path);
        }
    }
}

/// `Authorization` header sent on every Esplora request, for nodes behind HTTP
/// auth (a bearer token or basic-auth). Set from Dart when the node changes.
static AUTH_HEADER: std::sync::Mutex<Option<String>> = std::sync::Mutex::new(None);

/// Set (or clear, when empty) the `Authorization` header for Esplora requests.
pub fn set_auth_header(value: String) {
    if let Ok(mut g) = AUTH_HEADER.lock() {
        *g = if value.is_empty() { None } else { Some(value) };
    }
}

/// The current `Authorization` header value, if any.
pub fn auth_header() -> Option<String> {
    AUTH_HEADER.lock().ok().and_then(|g| g.clone())
}

/// Delete the on-disk wallet store. Used to recover when the persisted state is
/// ahead of a regressed backend (a testnet reorg/reindex); the next wallet build
/// recreates the store and rescans from the current chain.
pub fn clear_data_dir() {
    if let Some(dir) = DATA_DIR.lock().ok().and_then(|g| g.clone()) {
        let _ = std::fs::remove_dir_all(&dir);
    }
}

/// The wallet's staking key (`m/2/0`) for `mnemonic`, as 33-byte compressed hex: the key every
/// wallet of this app is built with ([`build_wollet`]).
pub fn staker_hex(mnemonic: &str) -> AmbraResult<String> {
    let secret = staking::staker_secret(mnemonic).map_err(|e| format!("{e:?}"))?;
    Ok(staking::public_bytes(&secret)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect())
}

/// Build a watch-only wallet for `descriptor` on Sequentia testnet, with its staking key
/// (`staker`, [`staker_hex`]) as part of it: coins at the staking address count in the balance and
/// ordinary sends spend them, whatever left them there (a join that did not finish, a pool's
/// payout, anyone's payment). Holds no keys. When a data dir is set, restores prior scanned state
/// from disk on build (and persists future updates there). If the on-disk store is missing or
/// unreadable, falls back to a fresh in-memory wallet rather than failing: the next scan rebuilds
/// and re-persists the state.
pub fn build_wollet(descriptor: &str, staker: &str) -> AmbraResult<Wollet> {
    let dir = DATA_DIR.lock().ok().and_then(|g| g.clone());
    build_wollet_on(sequentia_testnet(), descriptor, staker, dir.as_deref())
}

/// [`build_wollet`] on any network, with the store in `dir` (none: in memory).
pub fn build_wollet_on(
    network: Network,
    descriptor: &str,
    staker: &str,
    dir: Option<&str>,
) -> AmbraResult<Wollet> {
    if let Some(dir) = dir {
        let persisted = WolletDescriptor::from_str(descriptor)
            .map_err(|e| format!("{e:?}"))
            .and_then(|d| {
                WolletBuilder::new(network, d)
                    .with_staking_key(staker)
                    .with_legacy_fs_store(dir)
                    .map_err(|e| format!("{e:?}"))
            })
            .and_then(|b| b.build().map_err(|e| format!("{e:?}")));
        if let Ok(w) = persisted {
            return Ok(w);
        }
        // Fall through to a non-persisted wallet so a bad store never bricks the app.
    }
    let desc = WolletDescriptor::from_str(descriptor).map_err(|e| format!("{e:?}"))?;
    WolletBuilder::new(network, desc)
        .with_staking_key(staker)
        .build()
        .map_err(|e| format!("{e:?}"))
}

/// Derive the **default (non-confidential)** receive address at `index` — a
/// Bitcoin-format `tb1…` address. Sequentia defaults to transparent addresses
/// (confidentiality is opt-in), so even though the wallet uses a confidential
/// (`ct`) descriptor we hand back the *unblinded* form for the default receive
/// flow. The same key/script also receives on Bitcoin testnet4 — one address,
/// both chains.
pub fn receive_address(wollet: &Wollet, index: u32) -> AmbraResult<String> {
    let res = wollet.address(Some(index)).map_err(|e| format!("{e:?}"))?;
    Ok(res.address().to_unconfidential().to_string())
}

/// Derive the **confidential** ("private") receive address at `index` — a
/// blech32 `tsqb…` address that hides amount and asset. This is the opt-in
/// privacy path and is NOT Bitcoin-compatible (it embeds a blinding key).
pub fn confidential_receive_address(wollet: &Wollet, index: u32) -> AmbraResult<String> {
    let res = wollet.address(Some(index)).map_err(|e| format!("{e:?}"))?;
    Ok(res.address().to_string())
}

/// Validate a BIP39 recovery phrase (used by import before persisting it).
pub fn validate_mnemonic(mnemonic: &str) -> AmbraResult<()> {
    SwSigner::new(mnemonic, false)
        .map(|_| ())
        .map_err(|e| format!("{e:?}"))
}

/// Receive address at a specific `index`: non-confidential `tb1…` by default,
/// or the opt-in confidential `tsqb…` form. Powers "New address" + the
/// confidential toggle.
pub fn receive_address_at(mnemonic: &str, index: u32, confidential: bool) -> AmbraResult<String> {
    let descriptor = descriptor_from_mnemonic(mnemonic)?;
    let wollet = build_wollet(&descriptor, &staker_hex(mnemonic)?)?;
    let res = wollet.address(Some(index)).map_err(|e| format!("{e:?}"))?;
    let addr = res.address();
    Ok(if confidential {
        addr.to_string()
    } else {
        addr.to_unconfidential().to_string()
    })
}
