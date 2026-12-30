//! `flutter_rust_bridge` API surface for Ambra — the functions the Flutter
//! (Dart) UI calls. Keep signatures FFI-friendly (String / primitives /
//! `anyhow::Result`) and delegate the real work to the crate-root wallet logic.
//!
//! Generated Dart bindings land in `app/lib/src/rust/` via
//! `flutter_rust_bridge_codegen generate`.

/// Phone-side SeqLN Tier-2 device signer (the WASM signer's native twin): holds
/// the wallet's keys on-device and co-signs a hosted SeqLN node over Noise_XK.
pub mod signer;

/// SEQUENTIA staking rewards: which coins a staker was PAID, and which of them
/// to convert. Both decisions come straight from the kit, so a phone and a
/// desktop watching one staker's keys cannot disagree about that staker's coins.
pub mod rewards;

/// Leaves: join an operator, run the leaf wallet's commands, and the scheduled
/// job that syncs while the app is closed.
pub mod leaves;

/// BTC on the Bitcoin ark: open the ark wallet of the phrase, its balance,
/// payments in the ark, over Lightning and on the chain, and boards funded by
/// the kit's own BTC.
pub mod ark_btc;

/// Contract spends under the five-point rule: a drip, a Pignus loan's spends, any
/// spend of a template the kit carries, checked and signed by the kit's engine.
pub mod contracts;

/// The payment lock: an asset traded for an ordinary on-chain bitcoin payment.
pub mod paylock;
/// The wallet's UTXOs, and joining the Bitcoin ones into one.
pub mod utxos;

/// A site paired by a `nostrconnect://` code: the pairing's own key, and its messages
/// sealed and opened (NIP-44 v2, kind-24133 events).
pub mod nostr;

/// A paired site's own transactions: the network, the wallet's coins in the clear, a PSET the
/// site built read and signed through the kit's signing scope, and its broadcast.
pub mod site;

use std::str::FromStr;

use anyhow::Result;
use lwk_common::Signer;
use lwk_signer::SwSigner;
use lwk_wollet::clients::blocking::{BlockchainBackend, EsploraClient};
use lwk_wollet::clients::EsploraClientBuilder;
use lwk_wollet::elements::pset::PartiallySignedTransaction;
use lwk_wollet::bitcoin::bip32::{ChildNumber, DerivationPath};
use lwk_wollet::bitcoin::hex::FromHex;
use lwk_wollet::elements::{Address, AssetId, Txid};
use lwk_wollet::secp256k1::PublicKey;
use lwk_wollet::TxBuilder;
use lwk_wollet::{
    build_covenant_fill_tx, build_covenant_refund_tx, covenant_secret_from_hex, maker_payout_program,
    Chain, CovenantFillPlan, CovenantInput, CovenantRefundInput, CovenantRefundPlan, FillCredit,
    FillRemainder, TakerFundingInput,
};

use crate::order_note;
use crate::seqob_covenant_derive as covd;
use crate::seqob_wire as wire;

fn err(s: String) -> anyhow::Error {
    anyhow::Error::msg(s)
}

fn rerr<E: std::fmt::Debug>(e: E) -> anyhow::Error {
    anyhow::Error::msg(format!("{e:?}"))
}

/// The kit's address parameters for the Bitcoin parent chain (testnet4): shared
/// coin_type 1 / `tb` HRP with the Sequentia side.
fn btc_params() -> lwk_wollet::btc::addr::ChainAddressParams {
    lwk_wollet::btc::addr::ChainAddressParams::testnet()
}

/// Whether a refused send is the network holding another transaction on the same coins
/// ([`crate::staking::CONFLICT_WORDS`], the one list the Stake screen also reads).
#[flutter_rust_bridge::frb(sync)]
pub fn is_conflict_refusal(why: String) -> bool {
    crate::staking::refused_for_conflict(&why)
}

/// The active Sequentia network's identifier, e.g. `"sequentia-testnet"`.
#[flutter_rust_bridge::frb(sync)]
pub fn network_name() -> String {
    crate::sequentia_testnet().as_str().to_string()
}

/// Point wallet persistence at the app's writable directory. Call once at
/// startup, before any sync, so cold starts resume scanned state from disk
/// instead of re-scanning the whole wallet.
#[flutter_rust_bridge::frb(sync)]
pub fn set_data_dir(path: String) {
    crate::set_data_dir(path);
}

/// Set the `Authorization` header for a node behind HTTP auth (a bearer token or
/// basic-auth credentials). Pass an empty string to clear it. Applied to every
/// Esplora request; call whenever the node or its credentials change.
#[flutter_rust_bridge::frb(sync)]
pub fn set_auth_header(value: String) {
    crate::set_auth_header(value);
}

/// Generate a fresh 12-word BIP39 recovery phrase.
pub fn generate_mnemonic() -> Result<String> {
    crate::generate_mnemonic().map_err(err)
}

/// The default (non-confidential, Bitcoin-format `tb1…`) receive address for a
/// recovery phrase, at index 0. The same address also receives on Bitcoin
/// testnet4 — one address, both chains.
pub fn receive_address(mnemonic: String) -> Result<String> {
    let descriptor = crate::descriptor_from_mnemonic(&mnemonic).map_err(err)?;
    let wollet = checked_wollet(&mnemonic, &descriptor)?;
    crate::receive_address(&wollet, 0).map_err(err)
}

/// The opt-in confidential ("private", blech32 `tsqb…`) receive address at
/// index 0. NOT Bitcoin-compatible (it embeds a blinding key).
pub fn confidential_receive_address(mnemonic: String) -> Result<String> {
    let descriptor = crate::descriptor_from_mnemonic(&mnemonic).map_err(err)?;
    let wollet = checked_wollet(&mnemonic, &descriptor)?;
    crate::confidential_receive_address(&wollet, 0).map_err(err)
}

/// A confidential (blech32 `tsqb…`) receive address together with its 33-byte
/// blinding pubkey (hex). Both are published in a confidential-book offer's
/// `same_chain{maker_recv_address, maker_blinding_pub}` so the counterparty can
/// add a blinded output crediting this leg — both legs blind on-chain. Index 0.
pub struct ConfidentialReceive {
    pub address: String,
    pub blinding_pub_hex: String,
}

/// The blinded (blech32) receive address + its 33-byte blinding pubkey (hex) for a
/// confidential same-chain DEX credit/refund. `blinding_pub_hex` is empty only if
/// the address somehow carries no blinding key (never for the CT descriptor).
pub fn confidential_receive_with_blinding_pub(mnemonic: String) -> Result<ConfidentialReceive> {
    let descriptor = crate::descriptor_from_mnemonic(&mnemonic).map_err(err)?;
    let wollet = checked_wollet(&mnemonic, &descriptor)?;
    let res = wollet.address(Some(0)).map_err(rerr)?;
    let addr = res.address();
    let blinding_pub_hex = addr
        .blinding_pubkey
        .as_ref()
        .map(|pk| tohex(&pk.serialize()))
        .unwrap_or_default();
    Ok(ConfidentialReceive { address: addr.to_string(), blinding_pub_hex })
}

/// The wallet's CT output descriptor for a recovery phrase.
pub fn descriptor_from_mnemonic(mnemonic: String) -> Result<String> {
    crate::descriptor_from_mnemonic(&mnemonic).map_err(err)
}

/// The account extended public key, in the keyorigin form a watch-only import
/// wants: `[fingerprint/84h/1h/0h]tpub...`. ONE key covers both chains — the
/// Sequentia and Bitcoin sides derive from the same m/84'/1'/0' account, which
/// is what makes their `tb1` address the same string.
pub fn account_xpub(mnemonic: String) -> Result<String> {
    let signer = SwSigner::new(&mnemonic, /* is_mainnet */ false).map_err(rerr)?;
    signer
        .keyorigin_xpub(lwk_common::Bip::Bip84, /* is_mainnet */ false)
        .map_err(rerr)
}

/// A message signed with the STAKING key (m/2/0), for a site that reads the
/// stake behind a key: it recovers this key from the signature and looks the
/// stake up. Levo's sign-in works this way. Non-spending, like the classic
/// signature: it can authorise nothing.
pub struct StakerSignedMessage {
    /// Base64, the format `verifymessage` takes and a verifier recovers from.
    pub signature: String,
    /// The 33-byte compressed staking key, hex: what the verifier recovers.
    pub staker_pubkey: String,
}

/// Sign `message` with the staking key, in the classic recoverable form.
pub fn sign_message_with_staker_key(mnemonic: String, message: String) -> Result<StakerSignedMessage> {
    use lwk_wollet::bitcoin::secp256k1::Secp256k1;
    let signer = SwSigner::new(&mnemonic, /* is_mainnet */ false).map_err(rerr)?;
    let path = DerivationPath::from(vec![
        ChildNumber::Normal { index: 2 },
        ChildNumber::Normal { index: 0 },
    ]);
    let xprv = signer.derive_xprv(&path).map_err(rerr)?;
    let secp = Secp256k1::new();
    let sk = xprv.private_key;
    let compact = recoverable_signature(&secp, &sk, &message);
    Ok(StakerSignedMessage {
        signature: base64_encode(&compact),
        staker_pubkey: sk.public_key(&secp).to_string(),
    })
}

/// The 65-byte recoverable signature over the Bitcoin signed-message digest:
/// header (27 + recovery id + 4, the +4 saying the key is compressed, which
/// is all this wallet derives), then r and s.
fn recoverable_signature(
    secp: &lwk_wollet::bitcoin::secp256k1::Secp256k1<lwk_wollet::bitcoin::secp256k1::All>,
    sk: &lwk_wollet::bitcoin::secp256k1::SecretKey,
    message: &str,
) -> [u8; 65] {
    use lwk_wollet::bitcoin::{secp256k1::{ecdsa::RecoveryId, Message}, sign_message::signed_msg_hash};
    let hash = signed_msg_hash(message);
    let msg = Message::from_digest(*hash.as_ref());
    let (recovery, sig) = secp.sign_ecdsa_recoverable(&msg, sk).serialize_compact();
    let mut compact = [0u8; 65];
    compact[0] = 27 + (RecoveryId::to_i32(recovery) as u8) + 4;
    compact[1..].copy_from_slice(&sig);
    compact
}

/// A classic signed message, and the address a verifier must be given for it.
pub struct SignedMessage {
    /// Base64, the format `verifymessage` takes.
    pub signature: String,
    /// The LEGACY (P2PKH) form of the signing key.
    pub verify_address: String,
    /// The wallet's own address for the same key, the one it hands out.
    pub address: String,
}

/// Sign `message` with the key behind the wallet's receive address at `index`,
/// in the "Bitcoin Signed Message" format: the magic string and the message
/// each length-prefixed, hashed twice, signed with recoverable ECDSA, base64.
///
/// Verification is offered against the LEGACY form of the address, because a
/// node's MessageVerify takes a PKHash destination and rejects bech32 whatever
/// key stands behind it. Sequentia's testnet keeps Bitcoin testnet's P2PKH
/// version byte, so one signature verifies on sequentiad and Bitcoin Core alike.
///
/// Non-spending, like the OpenAMP signatures beside it: it proves control of an
/// address and can authorize nothing.
pub fn sign_message_classic(mnemonic: String, index: u32, message: String) -> Result<SignedMessage> {
    use lwk_wollet::bitcoin::{secp256k1::Secp256k1, Network, PublicKey};
    let signer = SwSigner::new(&mnemonic, /* is_mainnet */ false).map_err(rerr)?;
    let path = DerivationPath::from_str(&format!("m/84h/1h/0h/0/{index}")).map_err(rerr)?;
    let xprv = signer.derive_xprv(&path).map_err(rerr)?;

    let secp = Secp256k1::new();
    let sk = xprv.private_key;
    let compact = recoverable_signature(&secp, &sk, &message);

    let pk = PublicKey::new(sk.public_key(&secp));
    let btc = lwk_wollet::bitcoin::Address::p2wpkh(
        &lwk_wollet::bitcoin::CompressedPublicKey(pk.inner),
        Network::Testnet,
    );
    Ok(SignedMessage {
        signature: base64_encode(&compact),
        verify_address: lwk_wollet::bitcoin::Address::p2pkh(pk, Network::Testnet).to_string(),
        address: btc.to_string(),
    })
}

/// Base64 for the 65-byte signature. Written out rather than pulled in: the one
/// place this crate needs it, and the alphabet is not going to change.
fn base64_encode(bytes: &[u8]) -> String {
    const A: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity((bytes.len() + 2) / 3 * 4);
    for chunk in bytes.chunks(3) {
        let b = [chunk[0], *chunk.get(1).unwrap_or(&0), *chunk.get(2).unwrap_or(&0)];
        let n = ((b[0] as u32) << 16) | ((b[1] as u32) << 8) | b[2] as u32;
        out.push(A[(n >> 18) as usize & 63] as char);
        out.push(A[(n >> 12) as usize & 63] as char);
        out.push(if chunk.len() > 1 { A[(n >> 6) as usize & 63] as char } else { '=' });
        out.push(if chunk.len() > 2 { A[n as usize & 63] as char } else { '=' });
    }
    out
}

/// A receive address together with the derivation index it came from.
pub struct AddressInfo {
    pub address: String,
    pub index: u32,
}

/// Validate a BIP39 recovery phrase (import flow). Throws on an invalid phrase.
pub fn validate_mnemonic(mnemonic: String) -> Result<()> {
    crate::validate_mnemonic(&mnemonic).map_err(err)
}

/// Receive address at `index`: non-confidential `tb1…` (default) or the opt-in
/// confidential `tsqb…` form. Returns the address + the index it used.
pub fn receive_address_at(mnemonic: String, index: u32, confidential: bool) -> Result<AddressInfo> {
    let address = crate::receive_address_at(&mnemonic, index, confidential).map_err(err)?;
    Ok(AddressInfo { address, index })
}

// --- Bitcoin parent-chain (testnet4) wallet -----------------------------------

/// Result of scanning the Bitcoin keychain: the balance (sats, as a string for
/// FFI precision-safety) plus the next-unused indices for cross-chain address
/// cycling (the shared receive address advances past use on EITHER chain).
pub struct BtcBalance {
    pub balance_sats: String,
    pub external_next: u32,
    pub change_next: u32,
}

/// A built + signed (not yet broadcast) Bitcoin transaction, for the review step.
pub struct BtcTx {
    pub hex: String,
    pub txid: String,
    pub fee_sats: String,
    pub vsize: u64,
    pub inputs: u32,
}

/// Scan the wallet's Bitcoin (testnet4) keychain; returns the balance and the
/// cycling indices. `t4_api` is the testnet4 esplora base (e.g. `<node>/testnet4/api`).
pub fn btc_sync(mnemonic: String, t4_api: String) -> Result<BtcBalance> {
    let s = lwk_wollet::btc::wallet::scan(&btc_params(), &mnemonic, &t4_api).map_err(rerr)?;
    Ok(BtcBalance {
        balance_sats: s.balance_sats.to_string(),
        external_next: s.external_next,
        change_next: s.change_next,
    })
}

/// Build + sign (but DON'T broadcast) a Bitcoin testnet4 payment of `amount_sats`
/// to `address`, at `fee_rate` sat/vB. Show the returned fee/vsize for review,
/// then [`btc_broadcast`] the hex to send.
pub fn btc_prepare(
    mnemonic: String,
    t4_api: String,
    address: String,
    amount_sats: u64,
    fee_rate: f64,
) -> Result<BtcTx> {
    let p = lwk_wollet::btc::wallet::prepare(&btc_params(), &mnemonic, &t4_api, &address, amount_sats, fee_rate)
        .map_err(rerr)?;
    Ok(BtcTx { hex: p.hex, txid: p.txid, fee_sats: p.fee_sats.to_string(), vsize: p.vsize, inputs: p.inputs })
}

/// The kit's Bitcoin (testnet4) coins by confirmation, in sats as strings:
/// what the coins whose transaction is in a block hold (`confirmed_sats`, all a
/// board of the Bitcoin ark may spend: [`btc_prepare_confirmed`]), what those
/// still in the mempool hold (`unconfirmed_sats`), and how many coins are
/// confirmed. [`btc_sync`]'s balance counts both.
pub struct BtcConfirmed {
    pub confirmed_sats: String,
    pub unconfirmed_sats: String,
    pub confirmed_coins: u32,
}

/// Reads the wallet's Bitcoin coins, each with its confirmation: [`BtcConfirmed`].
pub fn btc_confirmed(mnemonic: String, t4_api: String) -> Result<BtcConfirmed> {
    let got = crate::btc_confirmed::gather(&btc_params(), &mnemonic, &t4_api).map_err(err)?;
    Ok(BtcConfirmed {
        confirmed_sats: crate::btc_confirmed::confirmed_sats(&got.coins).map_err(anyhow::Error::msg)?.to_string(),
        unconfirmed_sats: crate::btc_confirmed::unconfirmed_sats(&got.coins).map_err(anyhow::Error::msg)?.to_string(),
        confirmed_coins: got.coins.iter().filter(|c| c.confirmed).count() as u32,
    })
}

/// As [`btc_prepare`], but spending confirmed coins only: a board's funding,
/// which a coin still in the mempool would leave invalid were its transaction
/// replaced or dropped. Built and signed, not broadcast.
pub fn btc_prepare_confirmed(
    mnemonic: String,
    t4_api: String,
    address: String,
    amount_sats: u64,
    fee_rate: f64,
) -> Result<BtcTx> {
    let (tx, fee) = crate::btc_confirmed::prepare(&btc_params(), &mnemonic, &t4_api, &address, amount_sats, fee_rate)
        .map_err(err)?;
    let (hex, txid) = crate::btc_confirmed::hex_and_txid(&tx);
    Ok(BtcTx { hex, txid, fee_sats: fee.to_string(), vsize: tx.vsize() as u64, inputs: tx.input.len() as u32 })
}

/// The fee, in sats as a string, of a board's funding that drains `inputs`
/// confirmed coins whole to `address` (one output, no change) at `fee_rate`
/// sat/vB: priced for as many inputs as there are coins
/// ([`BtcConfirmed::confirmed_coins`]), so [`btc_prepare_confirmed`] builds the
/// payment of everything confirmed less it however many coins that spends.
/// The web wallet's `boardAmount` `chainFee`.
#[flutter_rust_bridge::frb(sync)]
pub fn btc_drain_fee(address: String, inputs: u32, fee_rate: f64) -> Result<String> {
    crate::btc_confirmed::drain_fee_to(&btc_params(), &address, inputs, fee_rate).map(|f| f.to_string()).map_err(err)
}

/// Broadcast a prepared Bitcoin testnet4 transaction hex; returns the txid.
pub fn btc_broadcast(t4_api: String, tx_hex: String) -> Result<String> {
    lwk_wollet::btc::wallet::broadcast(&t4_api, &tx_hex).map_err(rerr)
}

// --- SeqDEX same-chain atomic swap --------------------------------------------

/// The taker half of a same-chain swap: the random swap id + the SwapRequest JSON
/// to POST to the daemon's /v1/trade/propose.
pub struct SeqdexSwapRequestOut {
    pub id: String,
    pub swap_request_json: String,
}

/// Build the taker (proposer) half of a SeqDEX same-chain swap. `asset_*` are
/// display hex; amounts are atoms. Open fee market: `fee_amount == 0` ⇒ the maker
/// funds the network fee in `asset_r` (default); `fee_amount > 0` ⇒ the taker
/// funds it in `fee_asset` (any held, fee-eligible asset except `asset_r`),
/// adding a fee input + explicit fee output. `fee_rate` is `fee_asset`'s
/// published rate (atoms per 1e8 native), used only for the dust threshold.
/// `confidential` is the holder's choice for this swap: false (the default) receives
/// at the wallet's usual address, every output of the taker's half explicit, and
/// spends coins held in the clear only; true receives at the blinded form, which the
/// maker blinds to.
/// Returns the swap id + the SwapRequest JSON to hand to the daemon's ProposeTrade;
/// keep the JSON: [`seqdex_sign_accept`] checks the maker's answer against it.
#[allow(clippy::too_many_arguments)]
pub fn seqdex_build_swap_request(
    mnemonic: String,
    esplora_url: String,
    asset_p: String,
    amount_p: u64,
    asset_r: String,
    amount_r: u64,
    fee_asset: String,
    fee_amount: u64,
    fee_rate: u64,
    confidential: bool,
) -> Result<SeqdexSwapRequestOut> {
    with_synced_wollet(&mnemonic, &esplora_url, |wollet| {
        let address = wollet.address(None).map_err(rerr)?.address().clone();
        let opts = lwk_wollet::SeqdexSwapRequestOpts {
            asset_p: AssetId::from_str(&asset_p).map_err(rerr)?,
            amount_p,
            asset_r: AssetId::from_str(&asset_r).map_err(rerr)?,
            amount_r,
            // Transparent by default: the usual address builds an explicit half; the
            // blinded form only when the holder chose it for this swap.
            receive_address: if confidential { address } else { address.to_unconfidential() },
            fee_asset: AssetId::from_str(&fee_asset).map_err(rerr)?,
            fee_amount,
            fee_rate,
        };
        let req = wollet.seqdex_swap_request(&opts).map_err(rerr)?;
        let swap_request_json = crate::seqdex::swap_request_json(&req).map_err(err)?;
        Ok(SeqdexSwapRequestOut { id: req.id, swap_request_json })
    })
}

/// Check the maker's SwapAccept PSET (base64) against this wallet's own
/// `swap_request_json` (from [`seqdex_build_swap_request`]), then sign it and return
/// the stripped, signed PSET (base64) for /v1/trade/complete. Nothing is signed
/// unless the maker's transaction is the swap this wallet proposed: its inputs
/// unchanged and signed over the whole transaction, no other coin of the wallet
/// spent, and every output of its half paying the same script, asset and amount in
/// the form it asked for (lwk_wollet `seqdex_verify_accept`); otherwise this fails,
/// naming what the maker changed. Runs through the synced wallet so add_details can
/// recognise the taker's own input by its scriptPubKey. The maker's signatures on
/// its inputs are preserved.
pub fn seqdex_sign_accept(
    mnemonic: String,
    esplora_url: String,
    swap_request_json: String,
    accept_pset: String,
) -> Result<String> {
    let request = crate::seqdex::swap_request_from_json(&swap_request_json).map_err(err)?;
    with_synced_wollet(&mnemonic, &esplora_url, |wollet| {
        let mut pset = PartiallySignedTransaction::from_str(&accept_pset).map_err(rerr)?;
        wollet.seqdex_verify_accept(&request, &pset).map_err(rerr)?;
        // The bare swap PSET carries no bip32 derivation; re-attach the taker
        // input's keypath from the wallet descriptor so the signer can sign it.
        wollet.add_details(&mut pset).map_err(rerr)?;
        let signer = SwSigner::new(&mnemonic, false).map_err(rerr)?;
        signer.sign(&mut pset).map_err(rerr)?;
        // The daemon's go-elements parser rejects the elements-rs bip32/xpub fields;
        // strip them (the partial signatures stay) before CompleteTrade.
        crate::seqdex::strip_bip32(&pset.to_string()).map_err(err)
    })
}

// --- SeqOB passive-CLOB covenant order book (same-chain, transparent) --------
//
// The web wallet replaced the RFQ daemon with the P2P SeqOB relay: a maker RESTS
// a self-enforcing covenant limit order ("the order is the coin") and a taker
// LIFTS it by broadcasting a permissionless FILL. These FFIs reuse the SWK raw-tx
// assemblers (build_covenant_fill_tx) + the ported byte-exact derivation
// (seqob_covenant_derive) + the ported relay wire (seqob_wire). The plain-HTTP
// relay transport itself lives in Dart (seqob_client.dart); every signature is
// produced here so the bytes match the Go relay.

/// The BIP84 coin type: 1 on testnet/regtest, 1776 on mainnet (matches
/// `lwk_common::singlesig_desc`). Ambra is testnet-only for now.
const SEQ_COIN_TYPE: u32 = 1;

/// Derive the maker's stable SeqOB identity private key (NOT a fund key) from the
/// wallet seed: `sha256("seqob-maker-identity-v1" || bip39_seed)`.
fn maker_identity_priv(mnemonic: &str) -> Result<[u8; 32]> {
    maker_identity_priv_of(&SwSigner::new(mnemonic, false).map_err(rerr)?)
}

fn maker_identity_priv_of(signer: &SwSigner) -> Result<[u8; 32]> {
    let seed = signer
        .seed()
        .ok_or_else(|| err("wallet seed unavailable for maker identity".into()))?;
    wire::maker_key_from_seed(&seed).map_err(err)
}

/// A BIP86 taproot maker-payout address + its 32-byte covenant `maker_prog`.
pub struct CovenantMakerAddress {
    /// The 32-byte v1-taproot payout program hex (the offer's `maker_prog`).
    pub program_hex: String,
    /// The `OP_1 <program>` scriptPubKey the FILL credit pays.
    pub spk_hex: String,
    /// The unblinded (transparent) BIP86 taproot receive address.
    pub address: String,
    /// The x-only internal key hex (the offer's `maker_x`, REFUND authoriser).
    pub internal_key_hex: String,
    /// The derivation path `m/86'/coin'/0'/0/index`.
    pub path: String,
}

/// Derive the maker payout at `m/86'/coin'/0'/0/index` — the taproot output the
/// covenant FILL credits, and the x-only key the REFUND leaf commits to.
pub fn covenant_maker_address(mnemonic: String, index: u32) -> Result<CovenantMakerAddress> {
    maker_address_of(&SwSigner::new(&mnemonic, false).map_err(rerr)?, index)
}

fn maker_address_of(signer: &SwSigner, index: u32) -> Result<CovenantMakerAddress> {
    let (program, spk, internal_hex) = maker_payout_of(signer, index)?;
    let script = lwk_wollet::elements::Script::from(hexbytes(&spk)?);
    let address =
        lwk_wollet::elements::Address::from_script(&script, None, seq_addr_params())
            .ok_or_else(|| err("cannot form taproot address from program".into()))?;
    Ok(CovenantMakerAddress {
        program_hex: program,
        spk_hex: spk,
        address: address.to_string(),
        internal_key_hex: internal_hex,
        path: format!("m/86'/{SEQ_COIN_TYPE}'/0'/0/{index}"),
    })
}

/// The Sequentia transparent-address params (Elements bech32 HRP on testnet).
/// The Sequentia testnet's address parameters (`tb1…` for an unblinded output),
/// the ones every address the wallet hands to its own builders is parsed with.
fn seq_addr_params() -> &'static lwk_wollet::elements::AddressParams {
    crate::sequentia_testnet().address_params()
}

/// Derive `(maker_prog_hex, spk_hex, internal_x_only_hex)` for a maker index.
fn maker_payout_of(signer: &SwSigner, index: u32) -> Result<(String, String, String)> {
    use lwk_wollet::bitcoin::secp256k1::Secp256k1;
    let path = DerivationPath::from(vec![
        ChildNumber::Hardened { index: 86 },
        ChildNumber::Hardened { index: SEQ_COIN_TYPE },
        ChildNumber::Hardened { index: 0 },
        ChildNumber::Normal { index: 0 },
        ChildNumber::Normal { index },
    ]);
    let xprv = signer.derive_xprv(&path).map_err(rerr)?;
    let secp = Secp256k1::signing_only();
    let (internal, _parity) = xprv.private_key.public_key(&secp).x_only_public_key();
    let (program, spk) = maker_payout_program(internal).map_err(rerr)?;
    Ok((tohex(&program), tohex(&spk), tohex(&internal.serialize())))
}

/// The prepared (pre-funding) parameters for a covenant resting LIMIT order.
pub struct CovenantPrepared {
    /// Opaque JSON round-tripped back into `covenant_finalize_offer` after funding.
    pub prepared_json: String,
    /// The address the maker must FUND with `sell_atoms` of the sold asset.
    pub covenant_address: String,
    /// The covenant scriptPubKey (used to locate the funded vout after funding).
    pub covenant_spk_hex: String,
    /// Atoms of the wanted asset a FULL fill pays the maker (ceil price).
    pub required_b: String,
    /// The min-lot floor (atoms of the sold asset) a taker may fill.
    pub min_lot: String,
    /// The absolute REFUND expiry height.
    pub expiry_locktime: u32,
    /// The fresh maker payout index used (persist to avoid credit collisions).
    pub maker_index: u32,
    /// The maker's SeqOB identity pubkey hex (offer namespace + cancel auth).
    pub maker_pubkey: String,
}

/// Derive everything a covenant resting LIMIT order needs, WITHOUT wallet I/O:
/// the covenant scriptPubKey/address to fund, the reduced rate, the min-lot, and
/// the maker payout. The caller then funds `covenant_address` with `sell_atoms`
/// of `sell_asset` (via the ordinary send path) and calls
/// `covenant_finalize_offer` with the funded txid/vout.
#[allow(clippy::too_many_arguments)]
pub fn covenant_prepare_offer(
    mnemonic: String,
    sell_asset: String,
    sell_atoms: u64,
    buy_asset: String,
    buy_atoms: u64,
    tip_height: u32,
    expiry_blocks: u32,
    maker_index: u32,
) -> Result<CovenantPrepared> {
    if sell_atoms == 0 || buy_atoms == 0 {
        return Err(err("amounts must be greater than zero".into()));
    }
    let signer = SwSigner::new(&mnemonic, false).map_err(rerr)?;
    let expiry = covd::order_expiry(tip_height, expiry_blocks);
    // The leaf bakes the asset ids in INTERNAL byte order: that is what the covenant's
    // output-asset introspection compares against. The wallet speaks display hex.
    prepare_with(&signer, &sell_asset, sell_atoms, &buy_asset, buy_atoms, expiry, maker_index, true, false)
}

/// The prepared parameters of the covenant resting order with these terms: the one derivation
/// behind an order placed now ([`covenant_prepare_offer`], `ids_internal` true, `legacy` false)
/// and an order its note rebuilds ([`covenant_orders_from_notes`], in the byte order and leaf
/// generation its funded script says). The covenant is [`order_note::derive_order`]'s, the same
/// the funding's note is checked against.
#[allow(clippy::too_many_arguments)]
fn prepare_with(
    signer: &SwSigner,
    sell_asset: &str,
    sell_atoms: u64,
    buy_asset: &str,
    buy_atoms: u64,
    expiry: u32,
    maker_index: u32,
    ids_internal: bool,
    legacy: bool,
) -> Result<CovenantPrepared> {
    if sell_atoms == 0 || buy_atoms == 0 {
        return Err(err("amounts must be greater than zero".into()));
    }
    let payout = maker_address_of(signer, maker_index)?;
    let maker = order_note::MakerKey { program: payout.program_hex.clone(), x: payout.internal_key_hex.clone() };
    let terms = order_note::NoteTerms {
        receive: buy_asset.to_string(),
        recv_atoms: buy_atoms,
        expiry,
        maker_index,
        ids_internal,
    };
    let order = order_note::derive_order(sell_asset, sell_atoms, &terms, &maker, ids_internal).map_err(err)?;
    let (rate_num, rate_den, min_lot) = (order.rate_num, order.rate_den, order.min_lot);
    let tap = if legacy {
        covd::derive_legacy_taptree(&order).map_err(err)?
    } else {
        covd::derive_taptree(&order).map_err(err)?
    };
    let spk_hex = tohex(&tap.script_pubkey);
    let cov_address = covenant_address_of(&tap.script_pubkey)?;

    let maker_pubkey = wire::maker_pubkey_hex(&maker_identity_priv_of(signer)?).map_err(err)?;
    let required_b = covd::ceil_price(sell_atoms, rate_num, rate_den);
    let internal_key_hex = tohex(&tap.internal_key);
    let merkle_path: Vec<String> = tap.merkle_path.iter().map(|p| tohex(p)).collect();

    let mut prepared = serde_json::json!({
        // Display ids; `ids_internal` says the leaf was derived from them byte-reversed.
        "sell_asset": sell_asset,
        "buy_asset": buy_asset,
        "ids_internal": ids_internal,
        "sell_atoms": sell_atoms.to_string(),
        "buy_atoms": buy_atoms.to_string(),
        "rate_num": rate_num.to_string(),
        "rate_den": rate_den.to_string(),
        "min_lot": min_lot.to_string(),
        "expiry_locktime": expiry,
        "maker_prog": payout.program_hex,
        "maker_prog_ver": 1,
        "maker_x": payout.internal_key_hex,
        // The maker key's index: the funding's note carries it (covenant_build_funding_tx).
        "maker_index": maker_index,
        "internal_key": internal_key_hex,
        "merkle_path": merkle_path,
        "maker_recv_address": payout.address,
        "maker_pubkey": maker_pubkey,
        "spk_hex": spk_hex,
    });
    if legacy {
        prepared["legacy_fill_leaf"] = serde_json::json!(true);
    }

    Ok(CovenantPrepared {
        prepared_json: prepared.to_string(),
        covenant_address: cov_address,
        covenant_spk_hex: spk_hex,
        required_b: required_b.to_string(),
        min_lot: min_lot.to_string(),
        expiry_locktime: expiry,
        maker_index,
        maker_pubkey,
    })
}

/// The (unblinded) address of a covenant's scriptPubKey.
fn covenant_address_of(spk: &[u8]) -> Result<String> {
    let script = lwk_wollet::elements::Script::from(spk.to_vec());
    Ok(lwk_wollet::elements::Address::from_script(&script, None, seq_addr_params())
        .ok_or_else(|| err("cannot form covenant address".into()))?
        .to_string())
}

/// Build the funding of a covenant resting order, an UNSIGNED PSET (base64) to sign and broadcast
/// as any send ([`sign_pset`], [`finalize_and_broadcast`]): `sell_atoms` of the sold asset to the
/// covenant of `prepared_json` ([`covenant_prepare_offer`]), and the order's note
/// ([`crate::order_note`]) in a data output of the fee asset (the policy asset when `fee_asset` is
/// None), so a restore from the phrase alone rebuilds the order. The note is the web wallet's, so
/// either wallet restores it.
///
/// Before anything is built the note's terms are checked to derive the covenant's very script,
/// and the built transaction is checked to pay the covenant exactly and to carry the note: an
/// order is never funded with a note that would not rebuild it. Refused when the terms do not fit
/// a note (a maker key index above 65535). The funding is final and marked as a swap lock
/// ([`build_swap_lock_tx`], ambra#291): no input signals replacement, nLockTime is 0.
pub fn covenant_build_funding_tx(
    mnemonic: String,
    esplora_url: String,
    prepared_json: String,
    fee_rate_sat_kvb: Option<f32>,
    fee_asset: Option<FeeAsset>,
) -> Result<String> {
    let signer = SwSigner::new(&mnemonic, false).map_err(rerr)?;
    let funding = funding_of(&signer, &prepared_json)?;
    let key = order_note::note_key(&signer).map_err(err)?;
    let note = order_note::seal_note(&key, &funding.terms).map_err(err)?;
    with_synced_wollet(&mnemonic, &esplora_url, |wollet| {
        build_funding_on(wollet, &funding, &note, fee_rate_sat_kvb, fee_asset.as_ref())
    })
}

/// What a covenant's funding pays, and the terms its note carries.
struct Funding {
    /// The asset locked.
    pay: AssetId,
    sell_atoms: u64,
    /// The covenant's scriptPubKey.
    spk: Vec<u8>,
    terms: order_note::NoteTerms,
}

/// The funding of the order `prepared_json` describes, its note's terms checked to derive the
/// covenant's script (in the asset byte order the recipe names).
fn funding_of(signer: &SwSigner, prepared_json: &str) -> Result<Funding> {
    let p: serde_json::Value =
        serde_json::from_str(prepared_json).map_err(|e| err(format!("bad prepared json: {e}")))?;
    let pay = ct_str(&p, &["sell_asset"]).to_ascii_lowercase();
    let sell_atoms = ct_u64(&p, &["sell_atoms"]);
    if sell_atoms == 0 {
        return Err(err("the order locks nothing".into()));
    }
    let spk = hexbytes(&ct_str(&p, &["spk_hex"]))?;
    let maker_index = p
        .get("maker_index")
        .and_then(|v| v.as_u64())
        .ok_or_else(|| err("the order's recipe has no maker key index for its note".into()))?;
    let terms = order_note::NoteTerms {
        receive: ct_str(&p, &["buy_asset"]).to_ascii_lowercase(),
        recv_atoms: ct_u64(&p, &["buy_atoms"]),
        expiry: u32::try_from(ct_u64(&p, &["expiry_locktime"])).map_err(rerr)?,
        maker_index: u32::try_from(maker_index).map_err(rerr)?,
        ids_internal: p.get("ids_internal").and_then(|v| v.as_bool()).unwrap_or(false),
    };
    if order_note::encode_terms(&terms).is_none() {
        return Err(err(format!(
            "the order's terms do not fit its note (maker key index {}, at most 65535): not funded",
            terms.maker_index
        )));
    }
    let (program, _, x) = maker_payout_of(signer, terms.maker_index)?;
    let maker = order_note::MakerKey { program, x };
    // New fundings must always commit to internal-order asset IDs and the issuance-guarded FILL leaf.
    if !terms.ids_internal
        || p.get("legacy_fill_leaf").and_then(|v| v.as_bool()).unwrap_or(false)
        || order_note::terms_derive(&pay, sell_atoms, &terms, &maker, &spk)
            != Some(order_note::DerivedMatch { ids_internal: true, legacy: false })
    {
        return Err(err("the order's note would not derive its covenant: not funded".into()));
    }
    Ok(Funding { pay: AssetId::from_str(&pay).map_err(rerr)?, sell_atoms, spk, terms })
}

/// The funding PSET of `f` on `wollet`, its note in the fee asset, checked once built.
fn build_funding_on(
    wollet: &lwk_wollet::Wollet,
    f: &Funding,
    note: &[u8; order_note::NOTE_BYTES],
    fee_rate_sat_kvb: Option<f32>,
    fee_asset: Option<&FeeAsset>,
) -> Result<String> {
    let network = crate::sequentia_testnet();
    let script = lwk_wollet::elements::Script::from(f.spk.clone());
    let address = Address::from_script(&script, None, network.address_params())
        .ok_or_else(|| err("cannot form covenant address".into()))?;
    let note_asset = match fee_asset {
        Some(fa) => AssetId::from_str(&fa.asset_id).map_err(rerr)?,
        None => wollet.policy_asset(),
    };
    // FINAL (ambra#291): a taker fills this lock, so it never signals replacement and carries no
    // locktime, exactly as [`build_swap_lock_tx`] builds a lock.
    let b = TxBuilder::new(network)
        .enable_rbf(false)
        .add_explicit_recipient(&address, f.sell_atoms, f.pay)
        .map_err(rerr)?
        .add_data_output(note, note_asset)
        .map_err(rerr)?;
    let pset = apply_fee_and_finish(b, wollet, fee_rate_sat_kvb, fee_asset)?;
    check_funding(&pset, f, note, note_asset)?;
    let mut p = PartiallySignedTransaction::from_str(&pset).map_err(rerr)?;
    let tx = p.extract_tx().map_err(rerr)?;
    if let Some(why) = lock_not_final(&tx) {
        return Err(err(format!("this order's funding would not be final ({why}), so it was not built")));
    }
    // The same mark as a swap lock: [`finalize_and_broadcast`] refuses to send it unless final.
    mark_swap_lock(&mut p);
    Ok(p.to_string())
}

/// A funding pays the covenant exactly once, the amount locked in the asset locked, and carries
/// the note once, value 0 in `note_asset`.
fn check_funding(pset: &str, f: &Funding, note: &[u8; order_note::NOTE_BYTES], note_asset: AssetId) -> Result<()> {
    let p = PartiallySignedTransaction::from_str(pset).map_err(rerr)?;
    let note_spk = order_note::note_script(note);
    let to_covenant: Vec<_> = p.outputs().iter().filter(|o| o.script_pubkey.as_bytes() == f.spk.as_slice()).collect();
    let notes: Vec<_> = p
        .outputs()
        .iter()
        .filter(|o| order_note::note_of_script(o.script_pubkey.as_bytes()).is_some())
        .collect();
    let paid = matches!(to_covenant.as_slice(), [o] if o.amount == Some(f.sell_atoms) && o.asset == Some(f.pay));
    let noted = matches!(notes.as_slice(), [o] if o.script_pubkey.as_bytes() == note_spk.as_slice()
        && o.amount == Some(0) && o.asset == Some(note_asset));
    if !paid {
        return Err(err("the funding does not pay the covenant exactly once: not funded".into()));
    }
    if !noted {
        return Err(err("the funding does not carry the order's note: not funded".into()));
    }
    Ok(())
}

/// A resting order the wallet's own notes rebuild ([`covenant_orders_from_notes`]): what My
/// orders keeps of an order it placed, at the funding's covenant output.
#[derive(Debug, Clone)]
pub struct NoteOrder {
    /// The funding transaction, and its output that locked the order.
    pub fund_txid: String,
    pub fund_vout: u32,
    /// The asset locked, display hex.
    pub pay: String,
    /// The asset asked for, display hex.
    pub receive: String,
    /// The atoms the funding locked.
    pub sell_atoms: String,
    /// The atoms asked for the whole amount locked.
    pub recv_atoms: String,
    pub maker_index: u32,
    pub covenant_spk_hex: String,
    /// The covenant recipe, as [`covenant_prepare_offer`] gives it: what Reclaim rebuilds from.
    pub prepared_json: String,
    /// The refund's lock: a height below 500,000,000, else a median time.
    pub expiry_locktime: u32,
}

/// The resting orders the wallet's notes rebuild from its own transactions (synced first). Each
/// transaction the wallet paid from that carries a note (a 59-byte data output) is opened with the
/// phrase's note key, and an order is kept only when its terms, with the asset and amount of a
/// taproot output beside it, derive that output's very script: a note that does not open, or
/// opens to terms of another script, rebuilds nothing. `known_spks` are the covenant scripts the
/// wallet's records hold already; they are not rebuilt again. Where each order's coin rests now
/// (unspent, re-rested by a partial fill, or gone by a fill or a refund) is the caller's to ask.
pub fn covenant_orders_from_notes(
    mnemonic: String,
    esplora_url: String,
    known_spks: Vec<String>,
) -> Result<Vec<NoteOrder>> {
    let signer = SwSigner::new(&mnemonic, false).map_err(rerr)?;
    let key = order_note::note_key(&signer).map_err(err)?;
    let known: std::collections::HashSet<String> = known_spks.iter().map(|s| s.to_ascii_lowercase()).collect();
    let found = with_synced_wollet(&mnemonic, &esplora_url, |wollet| {
        Ok(notes_in(&signer, &key, &wollet.transactions().map_err(rerr)?, &known))
    })?;
    Ok(found.into_iter().filter_map(|o| note_order(&signer, o).ok()).collect())
}

/// The orders the notes of `txs` rebuild: only transactions the wallet paid from are read.
fn notes_in(
    signer: &SwSigner,
    key: &[u8; 32],
    txs: &[lwk_wollet::WalletTx],
    known: &std::collections::HashSet<String>,
) -> Vec<order_note::FoundOrder> {
    let makers = std::cell::RefCell::new(std::collections::HashMap::new());
    let maker_at = |i: u32| {
        makers
            .borrow_mut()
            .entry(i)
            .or_insert_with(|| maker_payout_of(signer, i).ok().map(|(program, _, x)| order_note::MakerKey { program, x }))
            .clone()
    };
    let spends = txs.iter().filter(|t| t.inputs.iter().any(Option::is_some)).map(|t| (t.txid, &t.tx));
    order_note::orders_from_notes(spends, |n| order_note::open_note(key, n), maker_at, known)
}

/// The record of a rebuilt order, its recipe derived as a placed order's is, checked once more
/// against the script it was found at.
fn note_order(signer: &SwSigner, o: order_note::FoundOrder) -> Result<NoteOrder> {
    let t = &o.terms;
    let p = prepare_with(signer, &o.pay, o.sell_atoms, &t.receive, t.recv_atoms, t.expiry, t.maker_index, o.ids_internal, o.legacy)?;
    if p.covenant_spk_hex != o.spk_hex {
        return Err(err("a rebuilt order's recipe derives another script".into()));
    }
    Ok(NoteOrder {
        fund_txid: o.fund_txid.to_string(),
        fund_vout: o.fund_vout,
        pay: o.pay,
        receive: t.receive.clone(),
        sell_atoms: o.sell_atoms.to_string(),
        recv_atoms: t.recv_atoms.to_string(),
        maker_index: t.maker_index,
        covenant_spk_hex: o.spk_hex,
        prepared_json: p.prepared_json,
        expiry_locktime: t.expiry,
    })
}

/// After funding the covenant, assemble the `seqob.v1.Offer` (covenant resting
/// SELL) from the prepared params + the funded `covenant_txid`:`covenant_vout`,
/// sign it with the maker identity key, and return the signed offer JSON (hex
/// `bytes` fields). The caller converts the covenant hex fields to base64 for the
/// grpc-gateway POST (`seqob_client.dart`).
pub fn covenant_finalize_offer(
    mnemonic: String,
    prepared_json: String,
    covenant_txid: String,
    covenant_vout: u32,
) -> Result<String> {
    let p: serde_json::Value =
        serde_json::from_str(&prepared_json).map_err(|e| err(format!("bad prepared json: {e}")))?;
    let s = |k: &str| p.get(k).and_then(|v| v.as_str()).unwrap_or("").to_string();

    let sell_asset = s("sell_asset");
    let buy_asset = s("buy_asset");
    let sell_atoms = s("sell_atoms");
    let buy_atoms = s("buy_atoms");
    // SBTC silent peg: a covenant that LOCKS SBTC (asset_a = sell_asset) advertises itself as a BTC
    // offer so it rests in the asset/BTC market (route by the SELECTED asset, not the locked one). When
    // the prepared params carry `advertise_sell_as` (e.g. the BTC sentinel), the OFFER ENVELOPE (pair
    // base + offer_asset) uses it; the COVENANT terms + on-chain funding stay `sell_asset`. SBTC == BTC
    // 1:1 so the advertised amount equals the locked amount. Defaults to sell_asset (same-chain).
    let adv_sell = {
        let a = p.get("advertise_sell_as").and_then(|v| v.as_str()).unwrap_or("");
        if a.is_empty() { sell_asset.clone() } else { a.to_string() }
    };

    // Refuse finalizing/advertising pre-upgrade legacy or display-order recipes on the relay.
    let ids_internal = p.get("ids_internal").and_then(|v| v.as_bool()).unwrap_or(false);
    let legacy_leaf = p.get("legacy_fill_leaf").and_then(|v| v.as_bool()).unwrap_or(false);
    if !ids_internal || legacy_leaf {
        return Err(err("pre-upgrade covenant orders cannot be listed on the relay (reclaim only)".into()));
    }
    let (terms_a, terms_b) = (rev_hex(&sell_asset), rev_hex(&buy_asset));
    let spk_hex = s("spk_hex");
    if spk_hex.is_empty() {
        return Err(err("covenant recipe missing spk_hex: refusing to finalize unverified offer".into()));
    }
    let mut ord = order_from_terms(&p)?;
    ord.asset_a = terms_a.clone();
    ord.asset_b = terms_b.clone();
    let spk_bytes = hexbytes(&spk_hex)?;
    covd::verify_against_spk(&ord, &spk_bytes, false).map_err(err)?;
    let covenant = serde_json::json!({
        "covenant_txid": covenant_txid,
        "covenant_vout": covenant_vout,
        "asset_a": terms_a,
        "asset_b": terms_b,
        "rate_num": s("rate_num"),
        "rate_den": s("rate_den"),
        "maker_prog": s("maker_prog"),
        "maker_prog_ver": p.get("maker_prog_ver").and_then(|v| v.as_u64()).unwrap_or(1),
        "min_lot": s("min_lot"),
        "expiry_locktime": p.get("expiry_locktime").and_then(|v| v.as_u64()).unwrap_or(0),
        "maker_x": s("maker_x"),
        "internal_key": s("internal_key"),
        "merkle_path": p.get("merkle_path").cloned().unwrap_or(serde_json::json!([])),
    });

    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let ttl = 3600u64;
    // A unique offer id derived from the funding outpoint + time (16 bytes hex).
    let offer_id = {
        use lwk_wollet::elements::hashes::{sha256, Hash};
        let seed = format!("{covenant_txid}:{covenant_vout}:{now}");
        let h = sha256::Hash::hash(seed.as_bytes()).to_byte_array();
        tohex(&h[..8])
    };

    let mut offer = serde_json::json!({
        "offer_id": offer_id,
        "schema_version": 1,
        "pair": { "base_asset": adv_sell, "quote_asset": buy_asset },
        "trade_dir": 1, // SELL: maker gives base (the advertised asset; covenant locks asset_a)
        "base_amount": sell_atoms,
        "offer_amount": sell_atoms, "offer_asset": adv_sell,
        "want_amount": buy_atoms, "want_asset": buy_asset,
        "allow_partial": true,
        "min_fill": s("min_lot"),
        "created_at_unix": now.to_string(),
        "expires_at_unix": (now + ttl).to_string(),
        "fee_asset_hint": buy_asset,
        // ONLY `covenant` in the settlement oneof. Emitting `same_chain` here too made every covenant
        // POST fail to decode at the relay ("oneof seqob.v1.Offer.settlement is already set"); the
        // covenant self-describes its payout via maker_prog, so a separate maker_recv_address is redundant.
        "covenant": covenant,
    });

    let priv_key = maker_identity_priv(&mnemonic)?;
    wire::sign_offer(&mut offer, &priv_key).map_err(err)?;
    Ok(offer.to_string())
}

/// Sign an already-assembled offer JSON with the maker identity key (used when the
/// caller builds the offer object itself). Returns the signed offer JSON.
pub fn seqob_sign_offer(mnemonic: String, offer_json: String) -> Result<String> {
    let mut offer: serde_json::Value =
        serde_json::from_str(&offer_json).map_err(|e| err(format!("bad offer json: {e}")))?;
    let priv_key = maker_identity_priv(&mnemonic)?;
    wire::sign_offer(&mut offer, &priv_key).map_err(err)?;
    Ok(offer.to_string())
}

/// Verify a relay-served offer's maker signature locally (the relay is untrusted).
pub fn seqob_verify_offer(offer_json: String) -> Result<bool> {
    let offer: serde_json::Value =
        serde_json::from_str(&offer_json).map_err(|e| err(format!("bad offer json: {e}")))?;
    Ok(wire::verify_offer(&offer))
}

/// The maker's SeqOB identity pubkey hex (offer namespace + `myOffers` lookup).
pub fn seqob_maker_pubkey(mnemonic: String) -> Result<String> {
    wire::maker_pubkey_hex(&maker_identity_priv(&mnemonic)?).map_err(err)
}

/// Sign an `OfferCancel` for an offer this wallet made. Returns the cancel JSON
/// to POST to `/v1/offers/cancel`.
pub fn seqob_sign_cancel(mnemonic: String, offer_id: String, nonce: u64) -> Result<String> {
    let priv_key = maker_identity_priv(&mnemonic)?;
    let cancel = wire::sign_cancel(&offer_id, &priv_key, nonce).map_err(err)?;
    Ok(cancel.to_string())
}

/// A fresh ephemeral secp256k1 keypair for a cross-lift courier session (forward secrecy — one per lift).
/// The taker seals its XcMsgs with [priv_hex]; [pub_hex] (compressed) goes in the StartLift as the
/// taker_session_pubkey so the maker can derive the same ECDH key.
pub struct SeqobKeypair {
    pub priv_hex: String,
    pub pub_hex: String,
}

pub fn seqob_ephemeral_key() -> Result<SeqobKeypair> {
    use lwk_wollet::secp256k1::{PublicKey, Secp256k1, SecretKey};
    let secp = Secp256k1::new();
    for _ in 0..64 {
        let mut b = [0u8; 32];
        getrandom::getrandom(&mut b).map_err(|e| anyhow::anyhow!("rng: {e}"))?;
        if let Ok(sk) = SecretKey::from_slice(&b) {
            let pk = PublicKey::from_secret_key(&secp, &sk);
            return Ok(SeqobKeypair { priv_hex: tohex(&b), pub_hex: tohex(&pk.serialize()) });
        }
    }
    anyhow::bail!("could not sample a session key")
}

fn priv32(hex: &str) -> Result<[u8; 32]> {
    let pb = hexbytes(hex)?;
    if pb.len() != 32 {
        anyhow::bail!("private key must be 32 bytes");
    }
    let mut k = [0u8; 32];
    k.copy_from_slice(&pb);
    Ok(k)
}

/// Seal a plaintext XcMsg for the maker over the cross courier: nonce(12) || AES-256-GCM. [my_priv_hex]
/// is the taker's ephemeral session key, [peer_pub_hex] the maker's identity pubkey. Byte-matches the Go
/// relay + web wallet Crypter (key = sha256(secp256k1 ECDH raw-X)).
pub fn seqob_e2e_seal(my_priv_hex: String, peer_pub_hex: String, plaintext: Vec<u8>) -> Result<Vec<u8>> {
    let key = priv32(&my_priv_hex)?;
    let peer = hexbytes(&peer_pub_hex)?;
    crate::seqob_courier::seal(&key, &peer, &plaintext).map_err(|e| anyhow::anyhow!(e))
}

/// Open a sealed XcMsg from the maker over the cross courier. Errors on tampering (GCM tag mismatch).
pub fn seqob_e2e_open(my_priv_hex: String, peer_pub_hex: String, sealed: Vec<u8>) -> Result<Vec<u8>> {
    let key = priv32(&my_priv_hex)?;
    let peer = hexbytes(&peer_pub_hex)?;
    crate::seqob_courier::open(&key, &peer, &sealed).map_err(|e| anyhow::anyhow!(e))
}

/// The built raw FILL/lift transaction: Elements hex + its txid.
pub struct BuiltRawTx {
    pub raw_hex: String,
    pub txid: String,
}

/// Assemble + sign the permissionless covenant FILL (TAKE/lift) that fills a
/// chosen resting offer. `covenant_terms_json` is the offer's `CovenantTerms`
/// (from the relay book). The covenant is trustlessly re-derived and checked
/// against the funded UTXO's on-chain scriptPubKey (anti-relay-lie); the taker's
/// own asset-B + fee UTXOs fund the maker credit + network fee. `take_atoms` is
/// clamped to the covenant's locked amount. The fee is paid in `fee_asset`
/// (open fee market; must NOT be the sold asset A). Returns the raw Elements tx
/// hex to broadcast via `xchain_seq_broadcast`.
pub fn covenant_build_fill_tx(
    mnemonic: String,
    esplora_url: String,
    covenant_terms_json: String,
    take_atoms: u64,
    fee_asset: String,
    fee_atoms: u64,
) -> Result<BuiltRawTx> {
    let ct: serde_json::Value = serde_json::from_str(&covenant_terms_json)
        .map_err(|e| err(format!("bad covenant terms json: {e}")))?;
    let order = order_from_terms(&ct)?;
    let cov_txid = ct_str(&ct, &["covenant_txid", "covenantTxid"]);
    let cov_vout = ct_u64(&ct, &["covenant_vout", "covenantVout"]) as u32;
    if cov_txid.is_empty() {
        return Err(err("covenant terms missing covenant_txid".into()));
    }

    // Fetch the funded UTXO on-chain: its real spk (for the anti-relay-lie check),
    // locked value, and asset.
    let (onchain_spk, locked, onchain_asset) = fetch_utxo(&esplora_url, &cov_txid, cov_vout)?;
    let onchain_spk_bytes = hexbytes(&onchain_spk)?;
    let tap = covd::verify_against_spk(&order, &onchain_spk_bytes, false).map_err(err)?;
    let (a_display, b_display) = covenant_display_ids(&order, &onchain_asset, "terms")?;

    let filled = take_atoms.min(locked);
    let plan = covd::plan_fill(&order, locked, filled).map_err(err)?;

    let a_asset = AssetId::from_str(&a_display).map_err(rerr)?;
    let b_asset = AssetId::from_str(&b_display).map_err(rerr)?;
    let fee_asset_id = AssetId::from_str(&fee_asset).map_err(rerr)?;
    if fee_asset_id == a_asset {
        return Err(err(
            "fee asset must not be the covenant's sold asset A (fund the fee from asset B or another asset)".into(),
        ));
    }

    with_synced_wollet(&mnemonic, &esplora_url, |wollet| {
        let signer = SwSigner::new(&mnemonic, false).map_err(rerr)?;

        // Fund the maker credit (asset B) + the network fee (fee asset) from the
        // taker's own coins. Asset A comes entirely from the covenant.
        let mut need: std::collections::BTreeMap<AssetId, u64> = std::collections::BTreeMap::new();
        *need.entry(b_asset).or_insert(0) += plan.required_b;
        *need.entry(fee_asset_id).or_insert(0) += fee_atoms;

        let taker_inputs = select_taker_inputs(wollet, &signer, &need, a_asset)?;

        let receipt_addr = wollet
            .address(None)
            .map_err(rerr)?
            .address()
            .to_unconfidential();
        let change_addr = receipt_addr.clone();

        let remainder = if plan.partial {
            Some(FillRemainder {
                asset: a_asset,
                value: plan.remainder,
                spk: tap.script_pubkey.clone(),
            })
        } else {
            None
        };

        let fill_plan = CovenantFillPlan {
            covenant: CovenantInput {
                txid: cov_txid.clone(),
                vout: cov_vout,
                asset: a_asset,
                locked,
                fill_leaf: tap.fill_leaf.clone(),
                control_block: tap.control_block.clone(),
            },
            credit: FillCredit {
                asset: b_asset,
                program: hexbytes(&order.maker_prog)?,
                version: order.maker_ver,
                value: plan.required_b,
            },
            remainder,
            taker_inputs,
            receipt_addr,
            change_addr,
            fee_atoms,
            fee_asset: fee_asset_id,
        };

        let (raw_hex, txid) = build_covenant_fill_tx(&fill_plan).map_err(rerr)?;
        Ok(BuiltRawTx {
            raw_hex,
            txid: txid.to_string(),
        })
    })
}

/// Derive the maker payout SECRET key for a maker index — the key the covenant
/// REFUND leaf commits to via `maker_x`. Same BIP86 path as [`maker_payout_of`]'s
/// public key (`m/86'/coin'/0'/0/index`); the refund builder re-checks the signature
/// verifies against the leaf's committed key.
fn derive_maker_secret(
    mnemonic: &str,
    index: u32,
) -> Result<lwk_wollet::bitcoin::secp256k1::SecretKey> {
    let signer = SwSigner::new(mnemonic, false).map_err(rerr)?;
    let path = DerivationPath::from(vec![
        ChildNumber::Hardened { index: 86 },
        ChildNumber::Hardened { index: SEQ_COIN_TYPE },
        ChildNumber::Hardened { index: 0 },
        ChildNumber::Normal { index: 0 },
        ChildNumber::Normal { index },
    ]);
    let xprv = signer.derive_xprv(&path).map_err(rerr)?;
    Ok(xprv.private_key)
}

/// Assemble + sign the covenant REFUND (cancel/reclaim) transaction: spend a resting
/// covenant order back to the maker via the CLTV REFUND leaf, once it has matured
/// (chain tip >= expiry_locktime). `prepared_json` is the recipe the wallet stored
/// when it posted the order (`PlacedCovenant.preparedJson`), carrying the params the
/// taptree derives from. The funded covenant UTXO is fetched on-chain for its REAL
/// locked value + scriptPubKey (so a partially-filled remainder reclaims its ACTUAL
/// value, and an already-spent covenant errors cleanly), the taptree is re-derived
/// (REFUND leaf + control block) and checked against that spk, and the maker key at
/// `maker_index` signs the tapscript-path Schnorr signature. The fee is paid in
/// `fee_asset`: if it equals the covenant asset it is taken from the reclaimed value
/// (no wallet inputs); otherwise it is funded from the wallet's own coins with change
/// returned. The reclaimed asset A is sent to the wallet's own address. Returns the
/// raw Elements tx to broadcast via [`xchain_seq_broadcast`]. NOTE: the tx sets
/// nLockTime = expiry, so a node accepts it only once the tip reaches that height —
/// call after the order has matured.
#[allow(clippy::too_many_arguments)]
pub fn covenant_build_refund_tx(
    mnemonic: String,
    esplora_url: String,
    prepared_json: String,
    covenant_txid: String,
    covenant_vout: u32,
    maker_index: u32,
    fee_asset: String,
    fee_atoms: u64,
) -> Result<BuiltRawTx> {
    let pj: serde_json::Value = serde_json::from_str(&prepared_json)
        .map_err(|e| err(format!("bad prepared json: {e}")))?;
    let mut order = order_from_terms(&pj)?;
    if order.asset_a.is_empty() {
        return Err(err("prepared json missing the covenant sold asset".into()));
    }
    // A record prepared with `ids_internal` derived its leaf from the byte-reversed ids.
    if pj.get("ids_internal").and_then(|v| v.as_bool()).unwrap_or(false) {
        order.asset_a = rev_hex(&order.asset_a);
        order.asset_b = rev_hex(&order.asset_b);
    }
    if covenant_txid.is_empty() {
        return Err(err("covenant txid required".into()));
    }

    // The funded covenant UTXO on-chain: its REAL locked value + spk (a partial-fill
    // remainder differs from the original), which also proves it is still unspent.
    let (onchain_spk, locked, onchain_asset) =
        fetch_utxo(&esplora_url, &covenant_txid, covenant_vout)
            .map_err(|e| err(format!("covenant output not found or already spent: {e}")))?;
    let onchain_spk_bytes = hexbytes(&onchain_spk)?;
    let tap = covd::verify_refund_against_spk(&order, &onchain_spk_bytes, false).map_err(err)?;
    let (a_display, _) = covenant_display_ids(&order, &onchain_asset, "prepared")?;

    let a_asset = AssetId::from_str(&a_display).map_err(rerr)?;
    let fee_asset_id = AssetId::from_str(&fee_asset).map_err(rerr)?;
    let genesis_hash = crate::sequentia_testnet().genesis_hash();
    let maker_secret = derive_maker_secret(&mnemonic, maker_index)?;

    with_synced_wollet(&mnemonic, &esplora_url, |wollet| {
        let signer = SwSigner::new(&mnemonic, false).map_err(rerr)?;
        let reclaim_addr = wollet
            .address(None)
            .map_err(rerr)?
            .address()
            .to_unconfidential();

        // Fee funding: in the covenant asset it comes out of the reclaimed value (no
        // inputs); otherwise from the wallet's own coins (asset A is never funded here).
        let fee_inputs = if fee_asset_id == a_asset {
            Vec::new()
        } else {
            let mut need: std::collections::BTreeMap<AssetId, u64> =
                std::collections::BTreeMap::new();
            *need.entry(fee_asset_id).or_insert(0) += fee_atoms;
            select_taker_inputs(wollet, &signer, &need, a_asset)?
        };

        let plan = CovenantRefundPlan {
            covenant: CovenantRefundInput {
                txid: covenant_txid.clone(),
                vout: covenant_vout,
                asset: a_asset,
                locked,
                spk: tap.script_pubkey.clone(),
                refund_leaf: tap.refund_leaf.clone(),
                control_block: tap.refund_control_block.clone(),
                maker_secret,
            },
            expiry_locktime: order.expiry_locktime,
            reclaim_addr: reclaim_addr.clone(),
            fee_atoms,
            fee_asset: fee_asset_id,
            fee_inputs,
            change_addr: reclaim_addr,
            genesis_hash,
        };

        let (raw_hex, txid) = build_covenant_refund_tx(&plan).map_err(rerr)?;
        Ok(BuiltRawTx {
            raw_hex,
            txid: txid.to_string(),
        })
    })
}

/// A 32-byte id between display and internal byte order (the reversal is its own inverse).
fn rev_hex(h: &str) -> String {
    let b = h.as_bytes();
    b.chunks(2).rev().map(|c| std::str::from_utf8(c).unwrap_or("")).collect()
}

/// A covenant's asset ids (A, B) in display order, the order the wallet funds and
/// receives in. The leaf bakes them in internal byte order, so CovenantTerms carry
/// them so; a covenant derived from display ids (made before the wallet reversed
/// them) carries display ids. The funded coin's asset tells the two apart, and
/// anything else is refused.
fn covenant_display_ids(order: &covd::DeriveOrder, onchain_asset: &str, whose: &str) -> Result<(String, String)> {
    if onchain_asset == rev_hex(&order.asset_a) {
        Ok((rev_hex(&order.asset_a), rev_hex(&order.asset_b)))
    } else if onchain_asset == order.asset_a {
        Ok((order.asset_a.clone(), order.asset_b.clone()))
    } else {
        Err(err(format!(
            "funded covenant asset {onchain_asset} is not the {whose} asset_a {} in either byte order",
            order.asset_a
        )))
    }
}

/// Parse a relay `CovenantTerms` object into the pure derive order.
fn order_from_terms(ct: &serde_json::Value) -> Result<covd::DeriveOrder> {
    let internal_key = {
        let ik = ct_str(ct, &["internal_key", "internalKey"]);
        if ik.is_empty() {
            None
        } else {
            Some(ik)
        }
    };
    Ok(covd::DeriveOrder {
        // Accept both the relay CovenantTerms names (asset_a/asset_b) and the wallet's
        // stored prepared_json names (sell_asset/buy_asset) so the covenant REFUND path
        // can rebuild the order from the recipe it persisted when posting the offer.
        asset_a: ct_str(ct, &["asset_a", "assetA", "sell_asset", "sellAsset"]),
        asset_b: ct_str(ct, &["asset_b", "assetB", "buy_asset", "buyAsset"]),
        rate_num: ct_u64(ct, &["rate_num", "rateNum"]),
        rate_den: ct_u64(ct, &["rate_den", "rateDen"]),
        min_lot: ct_u64(ct, &["min_lot", "minLot"]),
        maker_prog: ct_str(ct, &["maker_prog", "makerProg"]),
        maker_ver: ct_u64(ct, &["maker_prog_ver", "makerProgVer"]).max(1) as u8,
        expiry_locktime: ct_u64(ct, &["expiry_locktime", "expiryLocktime"]) as u32,
        maker_x: ct_str(ct, &["maker_x", "makerX"]),
        internal_key,
    })
}

fn ct_str(o: &serde_json::Value, names: &[&str]) -> String {
    for n in names {
        if let Some(v) = o.get(*n) {
            if let Some(s) = v.as_str() {
                return s.to_string();
            }
        }
    }
    String::new()
}

fn ct_u64(o: &serde_json::Value, names: &[&str]) -> u64 {
    for n in names {
        if let Some(v) = o.get(*n) {
            if let Some(u) = v.as_u64() {
                return u;
            }
            if let Some(s) = v.as_str() {
                if let Ok(u) = s.parse::<u64>() {
                    return u;
                }
            }
        }
    }
    0
}

/// Fetch a funded output's `(scriptpubkey_hex, value_atoms, asset_display_hex)`
/// from the wallet's own esplora `/tx/{txid}`.
fn fetch_utxo(esplora_url: &str, txid: &str, vout: u32) -> Result<(String, u64, String)> {
    let url = format!("{}/tx/{}", esplora_url.trim_end_matches('/'), txid);
    let mut req = reqwest::blocking::Client::builder()
        .timeout(std::time::Duration::from_secs(30))
        .build()
        .map_err(rerr)?
        .get(&url);
    if let Some(auth) = crate::auth_header() {
        req = req.header("Authorization", auth);
    }
    let resp = req.send().map_err(rerr)?;
    if !resp.status().is_success() {
        return Err(err(format!("esplora /tx/{txid} returned {}", resp.status())));
    }
    let tx: serde_json::Value = resp.json().map_err(rerr)?;
    let outs = tx
        .get("vout")
        .and_then(|v| v.as_array())
        .ok_or_else(|| err("esplora tx has no vout array".into()))?;
    let o = outs
        .get(vout as usize)
        .ok_or_else(|| err(format!("tx {txid} has no vout {vout}")))?;
    let spk = o
        .get("scriptpubkey")
        .and_then(|v| v.as_str())
        .ok_or_else(|| err("vout missing scriptpubkey".into()))?
        .to_string();
    let value = o
        .get("value")
        .and_then(|v| v.as_u64())
        .ok_or_else(|| err("vout has no explicit value (confidential?)".into()))?;
    let asset = o
        .get("asset")
        .and_then(|v| v.as_str())
        .ok_or_else(|| err("vout has no explicit asset".into()))?
        .to_string();
    Ok((spk, value, asset))
}

/// Greedy largest-first coin selection of the taker's OWN p2wpkh UTXOs covering
/// `need` (per asset), re-deriving each signing key at `m/84'/coin'/0'/chain/index`.
/// Rejects funding the covenant's sold asset `a_asset`.
fn select_taker_inputs(
    wollet: &lwk_wollet::Wollet,
    signer: &SwSigner,
    need: &std::collections::BTreeMap<AssetId, u64>,
    a_asset: AssetId,
) -> Result<Vec<TakerFundingInput>> {
    let utxos = wollet.utxos().map_err(rerr)?;
    let mut out: Vec<TakerFundingInput> = Vec::new();
    for (asset, target) in need {
        if *asset == a_asset {
            return Err(err("cannot fund the covenant's sold asset A".into()));
        }
        let mut cands: Vec<&lwk_wollet::WalletTxOut> = utxos
            .iter()
            .filter(|u| u.unblinded.asset == *asset && !u.is_spent)
            .collect();
        cands.sort_by(|a, b| b.unblinded.value.cmp(&a.unblinded.value));
        let mut sum: u64 = 0;
        for u in cands {
            if sum >= *target {
                break;
            }
            let spk = u.script_pubkey.as_bytes().to_vec();
            if spk.len() != 22 || spk[0] != 0x00 || spk[1] != 0x14 {
                continue; // only key-path p2wpkh coins are spendable by this builder
            }
            let chain = match u.ext_int {
                Chain::Internal => 1u32,
                Chain::External => 0u32,
            };
            let path = DerivationPath::from(vec![
                ChildNumber::Hardened { index: 84 },
                ChildNumber::Hardened { index: SEQ_COIN_TYPE },
                ChildNumber::Hardened { index: 0 },
                ChildNumber::Normal { index: chain },
                ChildNumber::Normal { index: u.wildcard_index },
            ]);
            let xprv = signer.derive_xprv(&path).map_err(rerr)?;
            let secret_key =
                covenant_secret_from_hex(&tohex(&xprv.private_key.secret_bytes())).map_err(rerr)?;
            out.push(TakerFundingInput {
                txid: u.outpoint.txid.to_string(),
                vout: u.outpoint.vout,
                value: u.unblinded.value,
                asset: *asset,
                spk,
                secret_key,
            });
            sum += u.unblinded.value;
        }
        if sum < *target {
            return Err(err(format!(
                "insufficient {asset}: need {target}, have {sum}"
            )));
        }
    }
    Ok(out)
}

// --- SeqDEX cross-chain (BTC <-> SEQ asset) HTLC swap -------------------------
//
// The wallet is Alice (holds BTC, wants the SEQ asset). She funds the BTC HTLC
// (reusing btc_prepare/btc_broadcast to the P2SH address), proposes to the
// daemon, verifies the SEQ leg is anchor-safe, then claims it revealing the
// preimage. See crate::xchain for the reveal-gate rationale.

fn hexbytes(s: &str) -> Result<Vec<u8>> {
    Vec::<u8>::from_hex(s).map_err(rerr)
}

/// A fresh swap preimage + its SHA256 hashlock. `secret_hex` is NOT HD-derivable;
/// the caller MUST persist it before locking any BTC.
pub struct XchainSecret {
    pub secret_hex: String,
    pub hash_hex: String,
}

/// The BTC HTLC the wallet funds: the redeemScript + its bare-P2SH address/spk.
pub struct BtcHtlcInfo {
    pub redeem_script_hex: String,
    pub p2sh_address: String,
    pub p2sh_spk_hex: String,
}

/// A located BTC HTLC funding output (value as a string for FFI precision).
pub struct BtcFunding {
    pub vout: u32,
    pub value_sats: String,
    pub height: i64,
    pub confirmations: i64,
}

/// The reveal-gate verdict + the evidence behind it (all from the wallet's own
/// nodes). `ok` true means it is safe to reveal the preimage.
pub struct AnchorEvidence {
    pub seq_anchor_height: i64,
    pub btc_leg_height: i64,
    pub btc_tip: i64,
    pub anchor_status: String,
    pub depth: i64,
    pub ok: bool,
}

/// Generate the swap preimage + hashlock.
pub fn xchain_new_secret() -> XchainSecret {
    let (secret_hex, hash_hex) = lwk_wollet::btc::xchain::new_secret();
    XchainSecret { secret_hex, hash_hex }
}

/// Alice's SEQ-leg claim pubkey (the HTLC claim key; secret stays in the core).
pub fn xchain_seq_claim_pubkey(mnemonic: String) -> Result<String> {
    lwk_wollet::btc::xchain::seq_claim_keypair(&btc_params(), &mnemonic, lwk_wollet::btc::xchain::PathMode::Canonical)
        .map(|(_, p)| p)
        .map_err(rerr)
}

/// Alice's BTC-leg refund pubkey.
pub fn xchain_btc_refund_pubkey(mnemonic: String) -> Result<String> {
    lwk_wollet::btc::xchain::btc_refund_keypair(&btc_params(), &mnemonic, lwk_wollet::btc::xchain::PathMode::Canonical)
        .map(|(_, p)| p)
        .map_err(rerr)
}

/// Build the BTC HTLC the wallet will fund: redeemScript + P2SH address/spk.
pub fn xchain_btc_htlc(
    hash_hex: String,
    claim_pub_hex: String,
    refund_pub_hex: String,
    locktime: u32,
) -> Result<BtcHtlcInfo> {
    let redeem = lwk_wollet::btc::htlc::build_htlc_redeem_script(
        &hexbytes(&hash_hex)?,
        &hexbytes(&claim_pub_hex)?,
        &hexbytes(&refund_pub_hex)?,
        locktime,
    )
    .map_err(rerr)?;
    let (address, spk) = lwk_wollet::btc::htlc::htlc_p2sh(&redeem).map_err(rerr)?;
    Ok(BtcHtlcInfo {
        redeem_script_hex: redeem.to_hex_string(),
        p2sh_address: address.to_string(),
        p2sh_spk_hex: spk.to_hex_string(),
    })
}

/// The SEQ-leg redeemScript Alice rebuilds, as hex — compare it to the daemon's
/// reported `seqLeg.redeemScript` (value-binding) before trusting the leg.
pub fn xchain_seq_redeem_script(
    mnemonic: String,
    hash_hex: String,
    maker_seq_refund_pub_hex: String,
    seq_locktime: u32,
) -> Result<String> {
    lwk_wollet::btc::xchain::seq_redeem_script_hex(
        &btc_params(),
        &mnemonic,
        lwk_wollet::btc::xchain::PathMode::Canonical,
        &hash_hex,
        &maker_seq_refund_pub_hex,
        seq_locktime,
    )
    .map_err(rerr)
}

/// Locate the BTC HTLC funding output by its P2SH scriptPubKey on testnet4.
pub fn xchain_find_btc_funding(t4_api: String, txid: String, p2sh_spk_hex: String) -> Result<BtcFunding> {
    let f = lwk_wollet::btc::wallet::find_htlc_funding(&t4_api, &txid, &p2sh_spk_hex).map_err(rerr)?;
    Ok(BtcFunding {
        vout: f.vout,
        value_sats: f.value_sats.to_string(),
        height: f.height,
        confirmations: f.confirmations,
    })
}

/// THE REVEAL GATE. ok == true means it is safe to broadcast the SEQ claim:
/// the SEQ leg's Bitcoin anchor >= the BTC funding height, anchorstatus "ok",
/// and the anchor is >= `min_depth` Bitcoin-confs deep (default D = 1).
pub fn xchain_verify_seq_leg_safe(
    seq_esplora: String,
    seq_block_hash: String,
    btc_leg_height: i64,
    t4_api: String,
    min_depth: i64,
) -> Result<AnchorEvidence> {
    let e = lwk_wollet::btc::xchain::blocking::verify_seq_leg_safe(
        &seq_esplora,
        &seq_block_hash,
        btc_leg_height,
        &t4_api,
        min_depth,
    )
    .map_err(rerr)?;
    Ok(AnchorEvidence {
        seq_anchor_height: e.seq_anchor_height,
        btc_leg_height: e.btc_leg_height,
        btc_tip: e.btc_tip,
        anchor_status: e.anchor_status,
        depth: e.depth,
        ok: e.ok,
    })
}

/// Build the SEQ claim tx (reveals the preimage). Only call after the reveal gate
/// passes. Returns the raw Elements tx hex to [`xchain_seq_broadcast`].
#[allow(clippy::too_many_arguments)]
pub fn xchain_seq_claim(
    mnemonic: String,
    seq_txid: String,
    seq_vout: u32,
    seq_amount: u64,
    seq_asset_id: String,
    dest_address: String,
    hash_hex: String,
    maker_seq_refund_pub_hex: String,
    seq_locktime: u32,
    fee: u64,
    preimage_hex: String,
) -> Result<String> {
    lwk_wollet::btc::xchain::seq_claim(
        &btc_params(),
        &mnemonic,
        lwk_wollet::btc::xchain::PathMode::Canonical,
        &seq_txid,
        seq_vout,
        seq_amount,
        &seq_asset_id,
        &dest_address,
        &hash_hex,
        &maker_seq_refund_pub_hex,
        seq_locktime,
        fee,
        &preimage_hex,
    )
    .map_err(rerr)
}

/// Broadcast a raw SEQ (Elements) tx hex; returns the txid.
pub fn xchain_seq_broadcast(seq_esplora: String, tx_hex: String) -> Result<String> {
    lwk_wollet::btc::xchain::blocking::seq_broadcast(&seq_esplora, &tx_hex).map_err(rerr)
}

/// Build the BTC HTLC refund (CLTV/ELSE branch), valid once the chain tip reaches
/// `locktime`. Returns raw tx hex for [`btc_broadcast`].
#[allow(clippy::too_many_arguments)]
pub fn xchain_btc_refund(
    mnemonic: String,
    btc_txid: String,
    btc_vout: u32,
    btc_amount_sats: u64,
    dest_address: String,
    fee_sats: u64,
    redeem_script_hex: String,
    locktime: u32,
) -> Result<String> {
    let (sk, _) = lwk_wollet::btc::xchain::btc_refund_keypair(
        &btc_params(),
        &mnemonic,
        lwk_wollet::btc::xchain::PathMode::Canonical,
    )
    .map_err(rerr)?;
    let redeem = lwk_wollet::bitcoin::ScriptBuf::from_hex(&redeem_script_hex).map_err(rerr)?;
    let dest = lwk_wollet::bitcoin::Address::from_str(&dest_address)
        .map_err(|_| err("invalid Bitcoin address".to_string()))?
        .require_network(lwk_wollet::bitcoin::Network::Testnet)
        .map_err(|_| err("address is not a Bitcoin testnet (tb1) address".to_string()))?;
    let spend = lwk_wollet::btc::htlc::BtcHtlcSpend {
        txid: btc_txid,
        vout: btc_vout,
        amount_sats: btc_amount_sats,
        dest_spk: dest.script_pubkey(),
        fee_sats,
    };
    lwk_wollet::btc::htlc::build_refund_tx(&redeem, &spend, locktime, &sk).map_err(rerr)
}

// --- REVERSE cross-chain (Sequentia asset -> BTC on-chain HTLC) ----------------
//
// The MIRROR of the forward buy. Here the wallet is the TAKER SELLING an asset:
// the remote MAKER holds the secret and locks the BTC leg FIRST, the taker funds
// the SEQ asset leg SECOND, the maker claims the asset (revealing the secret), and
// the taker claims the BTC with that secret. The taker NEVER holds or reveals a
// preimage in this direction, so the "never reveal before the paying leg is
// anchor-safe" discipline is upheld BY CONSTRUCTION; the taker's own discipline is
// verify-the-maker's-BTC-leg-before-funding + wait-for-its-confirmation (so the
// SEQ leg anchors at/above it) + T_btc > T_seq + a CLTV asset refund off-ramp.
// The BTC claim itself is on the anchor-supreme parent chain and needs no gate.

/// A reverse-swap SEQ HTLC the taker FUNDS: its redeemScript + Sequentia P2SH
/// address/spk. Fund the address with an EXPLICIT (unblinded) asset output via
/// [`build_send_tx`] so the maker can read the asset + amount before it claims.
pub struct SeqHtlcInfo {
    pub redeem_script_hex: String,
    pub p2sh_address: String,
    pub p2sh_spk_hex: String,
}

/// The taker's BTC-leg CLAIM pubkey for a REVERSE swap: the pubkey the maker must
/// embed as the IF/claim key in its BTC HTLC, and whose secret (kept in-core)
/// signs the on-chain claim once the maker reveals the preimage. Distinct HD path
/// from the BTC-refund key, so one leaked key never unlocks both HTLC branches.
pub fn xchain_btc_claim_pubkey(mnemonic: String) -> Result<String> {
    lwk_wollet::btc::xchain::btc_claim_keypair(&btc_params(), &mnemonic, lwk_wollet::btc::xchain::PathMode::Canonical)
        .map(|(_, p)| p)
        .map_err(rerr)
}

/// Build the SEQ-leg HTLC the taker FUNDS in a reverse (asset -> BTC) swap. The
/// maker CLAIMS it (revealing the preimage) via the IF branch, and the taker
/// REFUNDS it via the CLTV/ELSE branch after `seq_locktime`. So claim = the
/// maker's SEQ-claim pubkey and refund = the taker's OWN canonical SEQ key (the
/// same key [`xchain_seq_claim_pubkey`] returns — reused, so refund recovery is
/// HD-derivable). Returns the redeemScript plus the Sequentia P2SH address/spk to
/// fund via [`build_send_tx`] as an explicit recipient.
pub fn xchain_seq_htlc_reverse(
    mnemonic: String,
    hash_hex: String,
    maker_seq_claim_pub_hex: String,
    seq_locktime: u32,
) -> Result<SeqHtlcInfo> {
    let (_sk, taker_seq_refund_pub) =
        lwk_wollet::btc::xchain::seq_claim_keypair(&btc_params(), &mnemonic, lwk_wollet::btc::xchain::PathMode::Canonical)
            .map_err(rerr)?;
    let redeem = lwk_wollet::build_htlc_redeem_script(
        &hexbytes(&hash_hex)?,
        &hexbytes(&maker_seq_claim_pub_hex)?,
        &hexbytes(&taker_seq_refund_pub)?,
        seq_locktime,
    )
    .map_err(rerr)?;
    // Sequentia P2SH (p2sh_prefix 196, byte-identical to Bitcoin testnet), encoded
    // under the SEQUENTIA address params so `build_send_tx` round-trips the address.
    let address = lwk_wollet::elements::Address::p2sh(&redeem, None, crate::sequentia_testnet().address_params());
    Ok(SeqHtlcInfo {
        redeem_script_hex: tohex(redeem.as_bytes()),
        p2sh_spk_hex: tohex(address.script_pubkey().as_bytes()),
        p2sh_address: address.to_string(),
    })
}

/// The SEQ-leg HTLC info for a FORWARD (BTC -> asset) swap: the redeemScript PLUS its Sequentia P2SH
/// address/spk. Here the MAKER funds this leg and the TAKER claims it with the preimage (IF branch,
/// claim = the taker's own canonical SEQ key), the maker refunding after `seq_locktime` (refund =
/// `maker_seq_refund_pub_hex`) — the exact script [`xchain_seq_redeem_script`] rebuilds. Exposing the
/// P2SH spk lets the forward taker BIND the maker's reported leg to a REAL on-chain output (existence +
/// script + asset + value) before it reveals the secret, closing the "maker reports a fabricated or
/// wrong-script leg" reveal-into-nothing attack. Pure derivation from the same inputs — no network.
pub fn xchain_seq_htlc_forward(
    mnemonic: String,
    hash_hex: String,
    maker_seq_refund_pub_hex: String,
    seq_locktime: u32,
) -> Result<SeqHtlcInfo> {
    let redeem_hex = lwk_wollet::btc::xchain::seq_redeem_script_hex(
        &btc_params(),
        &mnemonic,
        lwk_wollet::btc::xchain::PathMode::Canonical,
        &hash_hex,
        &maker_seq_refund_pub_hex,
        seq_locktime,
    )
    .map_err(rerr)?;
    let redeem = lwk_wollet::elements::Script::from(hexbytes(&redeem_hex)?);
    // Sequentia P2SH (p2sh_prefix 196, byte-identical to Bitcoin testnet), under the SEQUENTIA params.
    let address = lwk_wollet::elements::Address::p2sh(&redeem, None, crate::sequentia_testnet().address_params());
    Ok(SeqHtlcInfo {
        redeem_script_hex: redeem_hex,
        p2sh_spk_hex: tohex(address.script_pubkey().as_bytes()),
        p2sh_address: address.to_string(),
    })
}

/// Build the taker's BTC CLAIM (reverse swap): spend the maker's funded BTC HTLC
/// via the IF/preimage branch to `dest_address`, paying `amount - fee`. Only call
/// once the maker has revealed the preimage on the SEQ leg (read it with
/// [`xchain_read_seq_preimage`]). Returns raw tx hex for [`btc_broadcast`].
#[allow(clippy::too_many_arguments)]
pub fn xchain_btc_claim(
    mnemonic: String,
    btc_txid: String,
    btc_vout: u32,
    btc_amount_sats: u64,
    dest_address: String,
    fee_sats: u64,
    redeem_script_hex: String,
    preimage_hex: String,
) -> Result<String> {
    let (sk, _) = lwk_wollet::btc::xchain::btc_claim_keypair(
        &btc_params(),
        &mnemonic,
        lwk_wollet::btc::xchain::PathMode::Canonical,
    )
    .map_err(rerr)?;
    let redeem = lwk_wollet::bitcoin::ScriptBuf::from_hex(&redeem_script_hex).map_err(rerr)?;
    let dest = lwk_wollet::bitcoin::Address::from_str(&dest_address)
        .map_err(|_| err("invalid Bitcoin address".to_string()))?
        .require_network(lwk_wollet::bitcoin::Network::Testnet)
        .map_err(|_| err("address is not a Bitcoin testnet (tb1) address".to_string()))?;
    let spend = lwk_wollet::btc::htlc::BtcHtlcSpend {
        txid: btc_txid,
        vout: btc_vout,
        amount_sats: btc_amount_sats,
        dest_spk: dest.script_pubkey(),
        fee_sats,
    };
    lwk_wollet::btc::htlc::build_claim_tx(&redeem, &spend, &hexbytes(&preimage_hex)?, &sk).map_err(rerr)
}

/// Build the taker's SEQ asset-leg REFUND (reverse swap): spend the funded SEQ
/// HTLC back to `dest_address` via the CLTV/ELSE branch, valid once the SEQ tip
/// reaches `seq_locktime`. The refund key is the taker's OWN canonical SEQ key
/// (the one [`xchain_seq_htlc_reverse`] embedded as the refund pubkey). `fee_atoms`
/// is paid in the CLAIMED asset (the HTLC holds no native tSEQ): the caller MUST
/// derive it from the asset's published rate and cap it at half the output — the
/// flat forward-direction claim fee would be rejected as "Fee exceeds maximum" for
/// a valuable asset (memory principle 4). Returns raw Elements tx hex for
/// [`xchain_seq_broadcast`].
#[allow(clippy::too_many_arguments)]
pub fn xchain_seq_refund(
    mnemonic: String,
    seq_txid: String,
    seq_vout: u32,
    seq_amount: u64,
    seq_asset_id: String,
    dest_address: String,
    fee_atoms: u64,
    redeem_script_hex: String,
    seq_locktime: u32,
) -> Result<String> {
    let (sk, _) = lwk_wollet::btc::xchain::seq_claim_keypair(
        &btc_params(),
        &mnemonic,
        lwk_wollet::btc::xchain::PathMode::Canonical,
    )
    .map_err(rerr)?;
    let redeem = lwk_wollet::elements::Script::from(hexbytes(&redeem_script_hex)?);
    let dest = lwk_wollet::elements::Address::parse_with_params(&dest_address, crate::sequentia_testnet().address_params())
        .map_err(rerr)?;
    let spend = lwk_wollet::SeqHtlcSpend {
        txid: seq_txid,
        vout: seq_vout,
        amount: seq_amount,
        asset_id: seq_asset_id,
        dest_spk: dest.script_pubkey().as_bytes().to_vec(),
        fee: fee_atoms,
    };
    lwk_wollet::build_refund_tx(&spend, &redeem, &sk, seq_locktime).map_err(rerr)
}

/// Read the maker's revealed preimage from its on-chain spend of the taker's
/// funded SEQ asset leg (the reverse-swap reveal). Returns the preimage hex once
/// the leg is spent and a push hashing to `hash_hex` (H) is visible, else `None`.
/// The `sha256(push) == H` validation runs in trusted core — the taker learns the
/// secret from the chain, never on the counterparty's word.
pub fn xchain_read_seq_preimage(
    seq_esplora: String,
    seq_leg_txid: String,
    seq_vout: u32,
    hash_hex: String,
) -> Result<Option<String>> {
    lwk_wollet::btc::xchain::blocking::read_seq_preimage(&seq_esplora, &seq_leg_txid, seq_vout, &hash_hex).map_err(rerr)
}

/// A per-asset balance: the asset id (hex) and the amount in atoms (a string to
/// avoid any integer-precision loss across the FFI boundary).
pub struct AssetBalance {
    pub asset_id: String,
    pub atoms: String,
}

/// A snapshot of the wallet after a full scan against an esplora backend.
pub struct WalletSync {
    pub tip_height: u32,
    pub tip_hash: String,
    pub balances: Vec<AssetBalance>,
    /// Each asset's largest single coin (atoms), for the fee-asset rule: when the asset
    /// moved cannot pay the fee, the wallet pays it in the accepted asset whose largest
    /// coin covers the most fees.
    pub largest_coins: Vec<AssetBalance>,
    pub next_index: u32,
}

/// Full-scan the wallet against `esplora_url`, apply the update, and return the
/// chain tip, per-asset balances, and the next unused receive index. Runs on an
/// FRB worker thread (off the UI thread).
pub fn sync_wallet(mnemonic: String, esplora_url: String) -> Result<WalletSync> {
    with_synced_wollet(&mnemonic, &esplora_url, |wollet| {
        let tip = wollet.tip();
        let balances = wollet
            .balance()
            .map_err(rerr)?
            .iter()
            .map(|(asset, atoms)| AssetBalance {
                asset_id: asset.to_string(),
                atoms: atoms.to_string(),
            })
            .collect();
        // From the coins every send selects from (spendable_utxos: the descriptor's and the
        // staking address's, less immature rewards), so the largest coin matches the balance.
        let mut largest: std::collections::BTreeMap<String, u64> = std::collections::BTreeMap::new();
        for u in wollet.spendable_utxos().map_err(rerr)? {
            let e = largest.entry(u.unblinded.asset.to_string()).or_insert(0);
            *e = (*e).max(u.unblinded.value);
        }
        let largest_coins = largest
            .into_iter()
            .map(|(asset_id, atoms)| AssetBalance { asset_id, atoms: atoms.to_string() })
            .collect();
        let next_index = wollet.address(None).map_err(rerr)?.index();
        Ok(WalletSync {
            tip_height: tip.height(),
            tip_hash: tip.hash().to_string(),
            balances,
            largest_coins,
            next_index,
        })
    })
}

/// A send recipient: who, which asset, how many atoms.
pub struct Recipient {
    pub address: String,
    pub asset_id: String,
    pub satoshi: u64,
}

/// Pay the fee in any accepted asset at the node's published rate.
pub struct FeeAsset {
    pub asset_id: String,
    pub rate: u64,
}

/// Validate a recipient address is a well-formed **Sequentia** address (rejects
/// foreign-network addresses).
pub fn validate_address(address: String) -> Result<()> {
    Address::parse_with_params(&address, crate::sequentia_testnet().address_params())
        .map(|_| ())
        .map_err(rerr)
}

/// Build an UNSIGNED send PSET (base64). Syncs first so the wallet has utxos.
/// `fee_asset` pays the fee in any accepted asset at the EXACT published rate
/// (never fabricated); `fee_rate_sat_kvb` None = builder default. RBF is on by
/// default (so a stuck tx can be bump/CPFP-rescued later). A swap lock is built
/// by [`build_swap_lock_tx`] instead, which never signals replacement.
pub fn build_send_tx(
    mnemonic: String,
    esplora_url: String,
    recipients: Vec<Recipient>,
    fee_rate_sat_kvb: Option<f32>,
    fee_asset: Option<FeeAsset>,
) -> Result<String> {
    check_recipients(&recipients)?;
    with_synced_wollet(&mnemonic, &esplora_url, |wollet| {
        send_on(wollet, &recipients, fee_rate_sat_kvb, fee_asset.as_ref(), true)
    })
}

/// Build an UNSIGNED PSET (base64) for one of the wallet's own LOCKS: a swap HTLC
/// the other side claims with the secret, or a resting order's covenant. The same
/// send as [`build_send_tx`], but FINAL: no input signals replacement (every
/// nSequence is 0xffffffff) and nLockTime is 0.
///
/// Why (ambra#291, seqdex#155): a Sequentia block rests on a Bitcoin anchor. When
/// Bitcoin reorganises that anchor block the Sequentia block goes with it, and its
/// transactions return to the mempool. A lock that signals replacement (BIP125) can
/// then be replaced by this wallet in every honest mempool, dropping the claim of a
/// counterparty that has already revealed its secret or paid, so this wallet would
/// keep both coins. Sending the lock final takes that option away from this wallet,
/// and a buyer that refuses replaceable locks (as this wallet does, see the app's
/// swap_lock_finality.dart) accepts it. The built PSET is checked before it is
/// returned, so a builder whose defaults change fails closed rather than sending a
/// replaceable lock. The PSET carries a mark that it is a swap lock, so
/// [`finalize_and_broadcast`] checks the finalized transaction again and refuses to
/// send it unless it is still final. A stuck lock is still sped up by a child (CPFP).
pub fn build_swap_lock_tx(
    mnemonic: String,
    esplora_url: String,
    recipients: Vec<Recipient>,
    fee_rate_sat_kvb: Option<f32>,
    fee_asset: Option<FeeAsset>,
) -> Result<String> {
    check_recipients(&recipients)?;
    with_synced_wollet(&mnemonic, &esplora_url, |wollet| {
        swap_lock_on(wollet, &recipients, fee_rate_sat_kvb, fee_asset.as_ref())
    })
}

fn check_recipients(recipients: &[Recipient]) -> Result<()> {
    if recipients.is_empty() {
        return Err(err("add at least one recipient".to_string()));
    }
    if recipients.iter().any(|r| r.satoshi == 0) {
        return Err(err("amount must be greater than zero".to_string()));
    }
    Ok(())
}

/// The send of [`build_send_tx`] on an already-synced wallet; `replaceable` says
/// whether its inputs signal BIP125 replacement (SWK's default) or not.
fn send_on(
    wollet: &lwk_wollet::Wollet,
    recipients: &[Recipient],
    fee_rate_sat_kvb: Option<f32>,
    fee_asset: Option<&FeeAsset>,
    replaceable: bool,
) -> Result<String> {
    // Parse recipients with the SEQUENTIA address params so foreign-network
    // addresses (Liquid ex1/lq1, Elements ert1, …) are REJECTED; `from_str`
    // would happily accept them and we'd broadcast funds to an unrecoverable
    // foreign script.
    let params = crate::sequentia_testnet().address_params();
    let mut b = TxBuilder::new(crate::sequentia_testnet()).enable_rbf(replaceable);
    for r in recipients {
        let address = Address::parse_with_params(&r.address, params).map_err(rerr)?;
        let asset = AssetId::from_str(&r.asset_id).map_err(rerr)?;
        // Sequentia defaults to explicit (tb1) recipients; confidential
        // (tsqb1) go through the blinded path.
        b = if address.blinding_pubkey.is_some() {
            b.add_recipient(&address, r.satoshi, asset).map_err(rerr)?
        } else {
            b.add_explicit_recipient(&address, r.satoshi, asset).map_err(rerr)?
        };
    }
    apply_fee_and_finish(b, wollet, fee_rate_sat_kvb, fee_asset)
}

/// The lock of [`build_swap_lock_tx`] on an already-synced wallet: built with
/// replacement off, then checked final before it is handed back.
fn swap_lock_on(
    wollet: &lwk_wollet::Wollet,
    recipients: &[Recipient],
    fee_rate_sat_kvb: Option<f32>,
    fee_asset: Option<&FeeAsset>,
) -> Result<String> {
    let pset = send_on(wollet, recipients, fee_rate_sat_kvb, fee_asset, false)?;
    let mut p = PartiallySignedTransaction::from_str(&pset).map_err(rerr)?;
    let tx = p.extract_tx().map_err(rerr)?;
    if let Some(why) = lock_not_final(&tx) {
        return Err(err(format!("this swap lock would not be final ({why}), so it was not built")));
    }
    mark_swap_lock(&mut p);
    Ok(p.to_string())
}

/// The PSET global (BIP174 proprietary, prefix `ambra`) that marks a PSET as one of
/// the wallet's own swap locks. It rides through signing into [`finalize_signed`],
/// which then refuses to send the lock unless the finalized transaction is final.
/// It is never part of the transaction that is broadcast.
fn swap_lock_mark() -> lwk_wollet::elements::pset::raw::ProprietaryKey {
    lwk_wollet::elements::pset::raw::ProprietaryKey { prefix: b"ambra".to_vec(), subtype: 0x01, key: vec![] }
}

fn mark_swap_lock(p: &mut PartiallySignedTransaction) {
    p.global.proprietary.insert(swap_lock_mark(), vec![1]);
}

fn is_swap_lock(p: &PartiallySignedTransaction) -> bool {
    p.global.proprietary.contains_key(&swap_lock_mark())
}

/// The least nSequence that signals neither BIP125 replacement nor a relative
/// lock (BIP68's disable flag is set from 0x80000000 up).
const NON_REPLACEABLE_SEQUENCE: u32 = 0xffff_fffe;

/// Why `tx` is not a final lock, or `None` when it is: nLockTime 0, at least one
/// input, and every input's nSequence at least [`NON_REPLACEABLE_SEQUENCE`]. The
/// same rule the app's buyers apply to the other side's lock.
fn lock_not_final(tx: &lwk_wollet::elements::Transaction) -> Option<String> {
    let locktime = tx.lock_time.to_consensus_u32();
    if locktime != 0 {
        return Some(format!("it carries a locktime ({locktime})"));
    }
    if tx.input.is_empty() {
        return Some("it has no inputs".to_string());
    }
    tx.input.iter().enumerate().find_map(|(i, input)| {
        let sequence = input.sequence.to_consensus_u32();
        (sequence < NON_REPLACEABLE_SEQUENCE)
            .then(|| format!("its input {i} signals replacement (sequence {sequence:#010x})"))
    })
}

/// What the Send screen shows for the Sequence token ([`crate::send_max::send_coins`]): the coins
/// Max spends (in a block, or the wallet's own change) and what is arriving from others.
#[derive(Debug, Clone)]
pub struct SendReady {
    pub atoms: u64,
    pub arriving: u64,
}

pub fn send_ready(mnemonic: String, esplora_url: String) -> Result<SendReady> {
    let asset = *crate::sequentia_testnet().policy_asset();
    synced_now(&mnemonic, &esplora_url, |w| {
        let c = crate::send_max::send_coins(w, asset)?;
        Ok(SendReady { atoms: c.atoms, arriving: c.arriving })
    })
}

/// Max of the Sequence token to `address` (in the clear), its fee in the Sequence token at `fee`:
/// the kit's drain of exactly the coins behind the Send screen's figure, with no change output.
/// The amount and the fee are read from the built transaction.
#[derive(Debug, Clone)]
pub struct DrainPlan {
    pub pset: String,
    pub amount: u64,
    pub fee: u64,
}

pub fn build_drain_tx(mnemonic: String, esplora_url: String, address: String, fee: FeeAsset) -> Result<DrainPlan> {
    let network = crate::sequentia_testnet();
    let asset = *network.policy_asset();
    if fee.asset_id != asset.to_string() {
        return Err(err("Max pays its fee in tSEQ".to_string()));
    }
    let to = Address::parse_with_params(&address, network.address_params()).map_err(rerr)?;
    synced_now(&mnemonic, &esplora_url, |w| {
        let coins = crate::send_max::send_coins(w, asset)?;
        let b = crate::send_max::drain(network, &to, &coins)?;
        let pset = apply_fee_and_finish(b, w, None, Some(&fee))?;
        let tx = PartiallySignedTransaction::from_str(&pset).map_err(rerr)?.extract_tx().map_err(rerr)?;
        let (amount, fee) = crate::send_max::checked_drain(&tx, &coins, &to)?;
        Ok(DrainPlan { pset, amount, fee })
    })
}

/// Sign a PSET with the software signer (mnemonic read transiently, never
/// cached). Returns the signed PSET as base64.
pub fn sign_pset(mnemonic: String, pset: String) -> Result<String> {
    let signer = SwSigner::new(&mnemonic, false).map_err(rerr)?;
    let mut p = PartiallySignedTransaction::from_str(&pset).map_err(rerr)?;
    signer.sign(&mut p).map_err(rerr)?;
    Ok(p.to_string())
}

/// Finalize a signed PSET into a transaction and broadcast it. Returns the txid.
/// A swap lock ([`build_swap_lock_tx`]) is sent only if it is still final.
pub fn finalize_and_broadcast(mnemonic: String, esplora_url: String, pset: String) -> Result<String> {
    let tx = finalize_signed(&mnemonic, &pset)?;
    let client = esplora_client(&esplora_url).map_err(rerr)?;
    let txid = client.broadcast(&tx).map_err(rerr)?;
    clear_scan_marks(); // spent UTXOs changed; make the next sync actually rescan
    Ok(txid.to_string())
}

/// The transaction [`finalize_and_broadcast`] sends: the signed PSET finalized by
/// the wallet of `mnemonic`. A PSET marked as a swap lock is refused here, before
/// anything is sent, when its finalized transaction is not final (ambra#291).
fn finalize_signed(mnemonic: &str, pset: &str) -> Result<lwk_wollet::elements::Transaction> {
    let descriptor = crate::descriptor_from_mnemonic(mnemonic).map_err(err)?;
    let wollet = checked_wollet(mnemonic, &descriptor)?;
    let mut p = PartiallySignedTransaction::from_str(pset).map_err(rerr)?;
    let swap_lock = is_swap_lock(&p);
    let tx = wollet.finalize(&mut p).map_err(rerr)?;
    if swap_lock {
        if let Some(why) = lock_not_final(&tx) {
            return Err(err(format!("this swap lock is not final ({why}), so it was not sent")));
        }
    }
    Ok(tx)
}

/// A signed per-asset delta on a transaction (atoms as a string; may be negative).
pub struct AssetDelta {
    pub asset_id: String,
    pub atoms: String,
}

/// A wallet transaction history row.
pub struct TxRow {
    pub txid: String,
    pub height: Option<u32>,
    pub timestamp: Option<u64>,
    /// "incoming" | "outgoing" | "swap" | "issuance" | "reissuance" | "burn" | "redeposit" | "unknown".
    pub kind: String,
    pub fee: u64,
    /// The asset id (hex) the network fee was paid in. Sequentia's open fee market
    /// lets the fee be ANY accepted asset, not just the policy asset, so the UI
    /// must label the fee with its real asset instead of assuming tSEQ. Falls back
    /// to the policy asset when the tx has no explicit fee output (fee == 0).
    pub fee_asset: String,
    pub deltas: Vec<AssetDelta>,
}

/// Sync and return the wallet's transaction history (net signed per-asset deltas
/// per tx). Ordering is left to the UI.
pub fn wallet_transactions(mnemonic: String, esplora_url: String) -> Result<Vec<TxRow>> {
    with_synced_wollet(&mnemonic, &esplora_url, |wollet| {
        // The policy asset is the fee-asset fallback for txs with no explicit fee
        // output (e.g. incoming, fee == 0).
        let policy = wollet.policy_asset();
        let rows = wollet
            .transactions()
            .map_err(rerr)?
            .into_iter()
            .map(|t| {
                // lwk's `type_` is policy-asset-centric, so an any-asset-fee send
                // (no tSEQ delta) comes back "unknown". Re-derive the direction
                // from the net change across ALL assets.
                let (mut neg, mut pos) = (false, false);
                for v in t.balance.values() {
                    if *v < 0 {
                        neg = true;
                    } else if *v > 0 {
                        pos = true;
                    }
                }
                let deltas = t
                    .balance
                    .iter()
                    .map(|(a, v)| AssetDelta {
                        asset_id: a.to_string(),
                        atoms: v.to_string(),
                    })
                    .collect();
                // One asset out and another in, which lwk cannot name (an issuance it
                // names as such): a swap, such as a fill of a covenant order.
                let kind = match (neg, pos) {
                    (true, false) => "outgoing".to_string(),
                    (false, true) => "incoming".to_string(),
                    (true, true) if t.type_ == "unknown" => "swap".to_string(),
                    _ => t.type_,
                };
                // The fee output's asset (any-asset fee market): the fee need not
                // be tSEQ. Read it straight off the tx's explicit fee output.
                let fee_asset = t
                    .tx
                    .output
                    .iter()
                    .find(|o| o.is_fee())
                    .and_then(|o| o.asset.explicit())
                    .unwrap_or(policy)
                    .to_string();
                TxRow {
                    txid: t.txid.to_string(),
                    height: t.height,
                    timestamp: t.timestamp.map(|ts| ts as u64),
                    kind,
                    fee: t.fee,
                    fee_asset,
                    deltas,
                }
            })
            .collect();
        Ok(rows)
    })
}

// --- M6: RBF / CPFP rescue (cross-asset, RBF on by default) -----------------

/// Process-lifetime wallet cache, keyed by descriptor. Keeping the scanned
/// `Wollet` between calls is the whole performance story: lwk's `full_scan` is
/// INCREMENTAL when the wallet already holds state, so a cached wallet syncs only
/// new data instead of re-scanning every address from scratch on every balance
/// refresh, tab switch, history view, and build. `Wollet` is not `Clone`, so
/// operations run against the cached wallet under the lock via
/// [`with_synced_wollet`].
/// Every wallet the app had open, and when each was scanned, forgotten (a test build changing its
/// chain).
#[cfg(feature = "test-chain")]
pub(crate) fn forget_wallets() {
    wollet_cache().lock().unwrap_or_else(|e| e.into_inner()).clear();
    if let Ok(mut m) = last_scan().lock() {
        m.clear();
    }
}

fn wollet_cache() -> &'static std::sync::Mutex<std::collections::HashMap<String, lwk_wollet::Wollet>> {
    static CACHE: std::sync::OnceLock<std::sync::Mutex<std::collections::HashMap<String, lwk_wollet::Wollet>>> =
        std::sync::OnceLock::new();
    CACHE.get_or_init(|| std::sync::Mutex::new(std::collections::HashMap::new()))
}

/// When each cached wallet was last scanned, so back-to-back ops can share a scan.
fn last_scan() -> &'static std::sync::Mutex<std::collections::HashMap<String, std::time::Instant>> {
    static S: std::sync::OnceLock<std::sync::Mutex<std::collections::HashMap<String, std::time::Instant>>> =
        std::sync::OnceLock::new();
    S.get_or_init(|| std::sync::Mutex::new(std::collections::HashMap::new()))
}

/// True if this wallet was scanned within the last few seconds (so a launch's
/// three tabs, or a send's review-then-broadcast, reuse one scan).
fn scanned_recently(descriptor: &str) -> bool {
    last_scan()
        .lock()
        .ok()
        .and_then(|m| m.get(descriptor).map(|t| t.elapsed() < std::time::Duration::from_secs(10)))
        .unwrap_or(false)
}

/// Drop one wallet's scan time, so its next op scans.
fn forget_scan(descriptor: &str) {
    if let Ok(mut m) = last_scan().lock() {
        m.remove(descriptor);
    }
}

fn mark_scanned(descriptor: &str) {
    if let Ok(mut m) = last_scan().lock() {
        m.insert(descriptor.to_string(), std::time::Instant::now());
    }
}

/// Drop all scan timestamps so the next op rescans (e.g. after broadcasting a tx,
/// so the new balance shows promptly).
fn clear_scan_marks() {
    if let Ok(mut m) = last_scan().lock() {
        m.clear();
    }
}

/// A blocking Esplora client with a 30s request timeout, so a hung connection
/// errors out instead of holding the shared wallet lock indefinitely. Sends the
/// configured `Authorization` header (set via `set_auth_header`) so a node
/// behind HTTP auth is reachable.
fn esplora_client(url: &str) -> std::result::Result<EsploraClient, lwk_wollet::Error> {
    let mut builder = EsploraClientBuilder::new(url, crate::sequentia_testnet()).timeout(30);
    if let Some(value) = crate::auth_header() {
        let mut headers = std::collections::HashMap::new();
        headers.insert("Authorization".to_string(), value);
        builder = builder.headers(headers);
    }
    builder.build_blocking()
}

/// The wallet of `mnemonic` as the app builds it: with its staking key (`m/2/0`), checked
/// against the phrase's own signer once built (the kit's `check_staking_key`), so it never counts
/// coins its signer cannot spend.
fn checked_wollet(mnemonic: &str, descriptor: &str) -> Result<lwk_wollet::Wollet> {
    let wollet = crate::build_wollet(descriptor, &crate::staker_hex(mnemonic).map_err(err)?).map_err(err)?;
    let signer = SwSigner::new(mnemonic, false).map_err(rerr)?;
    wollet.check_staking_key(&signer).map_err(rerr)?;
    Ok(wollet)
}

/// Sync the cached wallet (incrementally) and run `f` against it. All blockchain
/// reads/builds go through here so they share one persistent, incrementally
/// scanned wallet per descriptor.
fn with_synced_wollet<T>(
    mnemonic: &str,
    esplora_url: &str,
    f: impl FnOnce(&lwk_wollet::Wollet) -> Result<T>,
) -> Result<T> {
    let descriptor = crate::descriptor_from_mnemonic(mnemonic).map_err(err)?;
    // Recover a poisoned lock (from a prior panic) instead of bricking every wallet op.
    let mut guard = wollet_cache().lock().unwrap_or_else(|e| e.into_inner());
    if !guard.contains_key(&descriptor) {
        let w = checked_wollet(&mnemonic, &descriptor)?;
        guard.insert(descriptor.clone(), w);
    }
    // Skip the network scan when this wallet was scanned moments ago: a launch
    // (three tabs) or a send flow (balance -> review -> broadcast) then shares one
    // scan instead of each paying a full esplora round-trip.
    if !scanned_recently(&descriptor) {
        let mut client = esplora_client(esplora_url).map_err(rerr)?;
        match scan_into(guard.get_mut(&descriptor).expect("just inserted"), &mut client) {
            Ok(()) => {}
            // The persisted cache is ahead of the backend: a testnet reorg/reindex
            // dropped blocks below our saved tip, so every update looks "too old".
            // Discard the stale memory + disk state and rebuild from the current
            // chain (the fresh wallet starts empty, so the next scan applies cleanly).
            Err(lwk_wollet::Error::UpdateHeightTooOld { .. }) => {
                guard.remove(&descriptor);
                crate::clear_data_dir();
                let w = checked_wollet(&mnemonic, &descriptor)?;
                guard.insert(descriptor.clone(), w);
                scan_into(guard.get_mut(&descriptor).expect("just inserted"), &mut client).map_err(rerr)?;
            }
            Err(e) => return Err(rerr(e)),
        }
        mark_scanned(&descriptor);
    }
    let wollet = guard.get(&descriptor).expect("present after sync");
    f(wollet)
}

/// Incrementally scan `wollet` against `client`, applying any returned update.
fn scan_into(
    wollet: &mut lwk_wollet::Wollet,
    client: &mut EsploraClient,
) -> std::result::Result<(), lwk_wollet::Error> {
    if let Some(update) = client.full_scan(&*wollet)? {
        wollet.apply_update(update)?;
    }
    Ok(())
}

/// Forget any cached wallet state (called when the wallet is removed).
pub fn clear_wallet_cache() {
    let mut guard = wollet_cache().lock().unwrap_or_else(|e| e.into_inner());
    guard.clear();
}

/// Default fee rate (2 sat/vB) for any tx that does not set its own. The lwk
/// builder default is 0.1 sat/vB, which is below the network min-relay, so every
/// build path here applies at least this.
const DEFAULT_FEERATE_SAT_KVB: f32 = 2000.0;

/// Chain a fee rate (defaulted when absent) and the fee asset onto a builder, finish.
///
/// The rate is in reference atoms per kvB. A fee asset is valued at its node rate
/// (`value = atoms * rate / 1e8`), the policy asset included: the node holds no asset
/// at 1:1. The builder pays the policy asset natively, at a rate in its own atoms, so
/// that rate is the reference rate converted at the policy asset's node rate; every
/// other asset the builder converts itself. With no fee asset the builder pays the
/// policy asset at the reference rate unconverted, which only callers that never
/// learned the node's rate still do.
fn apply_fee_and_finish(
    mut b: TxBuilder,
    wollet: &lwk_wollet::Wollet,
    fee_rate_sat_kvb: Option<f32>,
    fee_asset: Option<&FeeAsset>,
) -> Result<String> {
    let reference_rate = fee_rate_sat_kvb.unwrap_or(DEFAULT_FEERATE_SAT_KVB);
    match fee_asset {
        Some(fa) => {
            if fa.rate == 0 {
                return Err(err(format!("the node does not accept {} for fees (its rate is 0)", fa.asset_id)));
            }
            let asset = AssetId::from_str(&fa.asset_id).map_err(rerr)?;
            if asset == wollet.policy_asset() {
                b = b.fee_rate(Some(policy_native_rate(reference_rate, fa.rate)));
            } else {
                b = b.fee_rate(Some(reference_rate)).fee_asset(asset, fa.rate);
            }
        }
        None => b = b.fee_rate(Some(reference_rate)),
    }
    Ok(b.finish(wollet).map_err(rerr)?.to_string())
}

/// A reference fee rate (atoms/kvB) as a rate in the policy asset's own atoms, at
/// the node's rate for it: `reference * 1e8 / rate`.
fn policy_native_rate(reference_rate: f32, policy_rate: u64) -> f32 {
    ((reference_rate as f64) * 100_000_000f64 / policy_rate as f64) as f32
}

/// The network fee of a built PSET: the fee output's asset and amount (atoms).
pub struct PsetFee {
    pub asset_id: String,
    pub atoms: String,
}

/// Read the network fee out of a built (unsigned) PSET so the review can show an
/// estimate. For an any-asset-fee tx this is the chosen fee asset, not tSEQ.
/// The coins a PSET spends, `txid:vout`, sorted: what a send was refused over can be told apart
/// from what it was not.
pub fn pset_spends(pset: String) -> Result<Vec<String>> {
    let p = PartiallySignedTransaction::from_str(&pset).map_err(rerr)?;
    let mut coins: Vec<String> = p.inputs().iter().map(|i| format!("{}:{}", i.previous_txid, i.previous_output_index)).collect();
    coins.sort();
    Ok(coins)
}

pub fn pset_fee(pset: String) -> Result<PsetFee> {
    let p = PartiallySignedTransaction::from_str(&pset).map_err(rerr)?;
    let tx = p.extract_tx().map_err(rerr)?;
    for o in &tx.output {
        if o.is_fee() {
            let atoms = o.value.explicit().ok_or_else(|| err("fee value not explicit".to_string()))?;
            let asset = o.asset.explicit().ok_or_else(|| err("fee asset not explicit".to_string()))?;
            return Ok(PsetFee {
                asset_id: asset.to_string(),
                atoms: atoms.to_string(),
            });
        }
    }
    Err(err("pset has no fee output".to_string()))
}

/// RBF fee-bump: re-send the SAME payment at a higher fee (optionally in another
/// asset). The replacement's reference (rfa) fee must exceed the original's.
pub fn build_rbf_bump_tx(
    mnemonic: String,
    esplora_url: String,
    txid: String,
    fee_rate_sat_kvb: f32,
    fee_asset: Option<FeeAsset>,
) -> Result<String> {
    with_synced_wollet(&mnemonic, &esplora_url, |wollet| {
        let id = Txid::from_str(&txid).map_err(rerr)?;
        refuse_pool_step(&mnemonic, wollet, &id)?;
        refuse_final(wollet, &id)?;
        let b = wollet.bump_fee_of(id).map_err(rerr)?;
        apply_fee_and_finish(b, wollet, Some(fee_rate_sat_kvb), fee_asset.as_ref())
    })
}

/// RBF replace: same inputs, brand-new recipients — to correct a still-pending
/// payment's address/asset/amount.
pub fn build_rbf_replace_tx(
    mnemonic: String,
    esplora_url: String,
    txid: String,
    new_recipients: Vec<Recipient>,
    fee_rate_sat_kvb: f32,
    fee_asset: Option<FeeAsset>,
) -> Result<String> {
    if new_recipients.is_empty() {
        return Err(err("a replacement needs at least one recipient".to_string()));
    }
    with_synced_wollet(&mnemonic, &esplora_url, |wollet| {
        let id = Txid::from_str(&txid).map_err(rerr)?;
        refuse_pool_step(&mnemonic, wollet, &id)?;
        refuse_final(wollet, &id)?;
        let mut b = wollet.replace_tx_of(id).map_err(rerr)?;
        let params = crate::sequentia_testnet().address_params();
        for r in &new_recipients {
            let address = Address::parse_with_params(&r.address, params).map_err(rerr)?;
            let asset = AssetId::from_str(&r.asset_id).map_err(rerr)?;
            b = if address.blinding_pubkey.is_some() {
                b.add_recipient(&address, r.satoshi, asset).map_err(rerr)?
            } else {
                b.add_explicit_recipient(&address, r.satoshi, asset).map_err(rerr)?
            };
        }
        apply_fee_and_finish(b, wollet, Some(fee_rate_sat_kvb), fee_asset.as_ref())
    })
}

/// CPFP: a child that spends the parent's unconfirmed wallet output and pays a
/// high fee (in any accepted asset) to lift the {parent, child} package. With
/// `max_fee`, a child whose fee (in the fee asset's atoms) would be more is not
/// built.
pub fn build_cpfp_tx(
    mnemonic: String,
    esplora_url: String,
    parent_txid: String,
    fee_rate_sat_kvb: f32,
    fee_asset: Option<FeeAsset>,
    max_fee: Option<u64>,
) -> Result<String> {
    with_synced_wollet(&mnemonic, &esplora_url, |wollet| {
        let id = Txid::from_str(&parent_txid).map_err(rerr)?;
        refuse_speed_up(&mnemonic, wollet, &id)?;
        cpfp_child(wollet, id, fee_rate_sat_kvb, fee_asset.as_ref(), max_fee)
    })
}

/// [`build_cpfp_tx`] from a wallet already read: the child built, or refused when its fee would
/// be more than `max_fee`.
#[flutter_rust_bridge::frb(ignore)]
pub fn cpfp_child(
    wollet: &lwk_wollet::Wollet,
    parent: Txid,
    fee_rate_sat_kvb: f32,
    fee_asset: Option<&FeeAsset>,
    max_fee: Option<u64>,
) -> Result<String> {
    let b = wollet.cpfp_of(parent).map_err(rerr)?;
    let pset = apply_fee_and_finish(b, wollet, Some(fee_rate_sat_kvb), fee_asset)?;
    if let Some(most) = max_fee {
        let fee: u64 = pset_fee(pset.clone())?.atoms.parse().map_err(rerr)?;
        if fee > most {
            return Err(err(format!("the child would pay {fee}, more than the {most} left to it")));
        }
    }
    Ok(pset)
}

/// Whether the explorer's spender of a coin is in a block, corroborated
/// ([`crate::staking::spender_in_block`]); an error is could not read.
pub fn spender_in_block(esplora_url: String, spender: String, coin_txid: String, vout: u32) -> Result<bool> {
    crate::staking::spender_in_block(&esplora_url, &spender, &coin_txid, vout)
}

/// The coin a transaction spends first, `txid:vout` ([`crate::staking::first_input`]).
pub fn first_input(esplora_url: String, txid: String) -> Result<Option<String>> {
    crate::staking::first_input(&esplora_url, &txid)
}

/// A conservative child fee rate (sat/kvb) that lifts the {parent, child}
/// package to `target_feerate`.
pub fn cpfp_suggested_feerate(
    mnemonic: String,
    esplora_url: String,
    parent_txid: String,
    target_feerate: f32,
) -> Result<f32> {
    with_synced_wollet(&mnemonic, &esplora_url, |wollet| {
        wollet
            .cpfp_suggested_feerate(Txid::from_str(&parent_txid).map_err(rerr)?, target_feerate)
            .map_err(rerr)
    })
}

// --- M7: asset issuance / reissue / burn + staking --------------------------

/// Issue a brand-new asset: mint `asset_sats` of it plus `token_sats` reissuance
/// tokens, both to this wallet as explicit outputs (`crate::issuance`). The new
/// asset's id appears after the tx confirms and the wallet re-syncs.
pub fn build_issue_tx(
    mnemonic: String,
    esplora_url: String,
    asset_sats: u64,
    token_sats: u64,
    fee_rate_sat_kvb: Option<f32>,
    fee_asset: Option<FeeAsset>,
) -> Result<String> {
    with_synced_wollet(&mnemonic, &esplora_url, |wollet| {
        let b = crate::issuance::issue_builder(crate::sequentia_testnet(), wollet, asset_sats, token_sats)
            .map_err(err)?;
        apply_fee_and_finish(b, wollet, fee_rate_sat_kvb, fee_asset.as_ref())
    })
}

/// Reissue more of an existing asset (needs its reissuance token in this
/// wallet), to this wallet as an explicit output (`crate::issuance`).
pub fn build_reissue_tx(
    mnemonic: String,
    esplora_url: String,
    asset_id: String,
    satoshi: u64,
    fee_rate_sat_kvb: Option<f32>,
    fee_asset: Option<FeeAsset>,
) -> Result<String> {
    with_synced_wollet(&mnemonic, &esplora_url, |wollet| {
        let asset = AssetId::from_str(&asset_id).map_err(rerr)?;
        let b = crate::issuance::reissue_builder(crate::sequentia_testnet(), wollet, asset, satoshi)
            .map_err(err)?;
        apply_fee_and_finish(b, wollet, fee_rate_sat_kvb, fee_asset.as_ref())
    })
}

/// Permanently destroy `satoshi` atoms of an asset.
pub fn build_burn_tx(
    mnemonic: String,
    esplora_url: String,
    asset_id: String,
    satoshi: u64,
    fee_rate_sat_kvb: Option<f32>,
    fee_asset: Option<FeeAsset>,
) -> Result<String> {
    with_synced_wollet(&mnemonic, &esplora_url, |wollet| {
        let asset = AssetId::from_str(&asset_id).map_err(rerr)?;
        let b = TxBuilder::new(crate::sequentia_testnet())
            .add_burn(satoshi, asset)
            .map_err(rerr)?;
        apply_fee_and_finish(b, wollet, fee_rate_sat_kvb, fee_asset.as_ref())
    })
}

/// The 33-byte staker public key (compressed hex) at m/2/0 — the key a stake is
/// bonded to (the wallet controls the matching private key to later unbond).
pub fn staker_public_key(mnemonic: String) -> Result<String> {
    let signer = SwSigner::new(&mnemonic, false).map_err(rerr)?;
    let path = DerivationPath::from(vec![
        ChildNumber::Normal { index: 2 },
        ChildNumber::Normal { index: 0 },
    ]);
    let xpub = signer.derive_xpub(&path).map_err(rerr)?;
    Ok(xpub.public_key.to_string())
}

/// Minimum blocksigner stake: 40,000 tSEQ (0.01% of supply), 8 decimals.
const MIN_STAKE_ATOMS: u64 = 4_000_000_000_000;

/// Bond `satoshi` atoms of tSEQ into the canonical CSV-locked staking script for
/// `staker_pubkey` (33-byte hex). Enforces the 40,000-tSEQ minimum. The output
/// is non-confidential (only explicit stake confers weight).
pub fn build_stake_tx(
    mnemonic: String,
    esplora_url: String,
    staker_pubkey: String,
    csv: u32,
    satoshi: u64,
    fee_rate_sat_kvb: Option<f32>,
    fee_asset: Option<FeeAsset>,
) -> Result<String> {
    if satoshi < MIN_STAKE_ATOMS {
        return Err(err("minimum stake is 40,000 tSEQ".to_string()));
    }
    with_synced_wollet(&mnemonic, &esplora_url, |wollet| {
        let pubkey = PublicKey::from_str(&staker_pubkey).map_err(rerr)?.serialize();
        let b = TxBuilder::new(crate::sequentia_testnet()).add_stake_output(&pubkey, csv, satoshi);
        apply_fee_and_finish(b, wollet, fee_rate_sat_kvb, fee_asset.as_ref())
    })
}


// --- SEQUENTIA staking pools -------------------------------------------------
//
// Delegating lends this wallet's stake WEIGHT to a pool's signer. The staked
// coins are never touched, and the pool can never spend them: its key appears
// nowhere in the staking output's spending condition. What is lent lives in one
// small bare output, the delegation record, which only this wallet's staking key
// (m/2/0, the same key the stake is bonded to) can spend. That is why leaving is
// unilateral, and why the wallet must be able to spend a bare script at all:
// offering "join a pool" without "leave a pool" would be a one-way door.
//
// These are the testnet wrappers; the chain-independent logic, and why a join
// takes two transactions, is in `crate::staking`.
//
// Starting a pool is deliberately NOT here. Announcing a payout policy binds
// every block a key ever produces and needs that key online on the machine
// producing them, which a phone cannot promise, so it lives only in the node.

/// This wallet's delegation record, as found on-chain.
#[derive(Debug, Clone)]
pub struct DelegationRecord {
    /// The transaction that funded the record.
    pub txid: String,
    /// Its output index.
    pub vout: u32,
    /// Its value in atoms, recoverable in full (less the fee) by leaving.
    pub value: u64,
    /// The pool signer this delegation currently points at (33-byte hex).
    pub signer: String,
    /// A delegation is not in force until its record confirms.
    pub confirmed: bool,
}

/// The staking key (m/2/0) and the pool signer `signer_pubkey` names, checked.
fn controller_and_signer(
    mnemonic: &str,
    signer_pubkey: &str,
) -> Result<(lwk_wollet::elements::secp256k1_zkp::SecretKey, Vec<u8>)> {
    let signer = lwk_wollet::sequentia_delegation::delegation_pubkey_from_hex(signer_pubkey, "pool signer")
        .map_err(rerr)?;
    let secret = crate::staking::staker_secret(mnemonic)?;
    crate::staking::check_signer(&crate::staking::public_bytes(&secret), &signer)?;
    Ok((secret, signer))
}

/// What a pool membership's own transactions pay: the wallet's rate, in the
/// Sequence token at `fee`'s rate, the node's rate for that token. They spend
/// only the staking key's Sequence token, so `fee` must name that token; it is
/// a refusal, never a substitution, when it does not.
fn sequence_fee(fee: &FeeAsset) -> Result<crate::staking::StakeFee> {
    let policy = *crate::sequentia_testnet().policy_asset();
    if AssetId::from_str(&fee.asset_id).map_err(rerr)? != policy {
        return Err(crate::staking::refusal(
            "This step pays its fee in tSEQ, the funds it moves, and in nothing else.",
        ));
    }
    debug_assert_eq!(
        crate::staking::WALLET_REFERENCE_RATE_KVB as f32,
        DEFAULT_FEERATE_SAT_KVB,
        "the staking fee is the wallet's own rate"
    );
    crate::staking::StakeFee::at_node_rate(fee.rate)
}

/// A fresh unblinded receive script of this wallet: where the coins of a leave,
/// an unbond's claim or the like come back to. Unblinded because those
/// transactions create explicit outputs.
fn fresh_unblinded_spk(mnemonic: &str, esplora_url: &str) -> Result<lwk_wollet::elements::Script> {
    with_synced_wollet(mnemonic, esplora_url, |wollet| {
        let a = wollet.address(None).map_err(rerr)?;
        Ok(a.address().to_unconfidential().script_pubkey())
    })
}

/// What a join pays the staking key at the rate in force: a record that can pay
/// for eleven moves (never less than 0.001 tSEQ) and the fee of creating it
/// ([`crate::staking::PoolCosts::join_payment`]). `fee` as for
/// [`broadcast_delegation`]. `esplora_url` is not read: the costs come from the
/// sizes both Sequentia wallets share.
pub fn join_cost(esplora_url: String, fee: FeeAsset) -> Result<u64> {
    let _ = esplora_url;
    let fee = sequence_fee(&fee)?;
    Ok(crate::staking::pool_costs(&fee).join_payment(&fee))
}

/// A pool membership's thresholds at the rate in force, in atoms of the
/// Sequence token, from the sizes both Sequentia wallets share
/// ([`crate::staking::PoolCosts`]).
#[derive(Debug, Clone)]
pub struct PoolThresholds {
    /// The fee of creating a record from a coin at the staking key.
    pub create_fee: u64,
    /// The fee of a move.
    pub move_fee: u64,
    /// The fee of a leave at the wallet's rate, and at the network's minimum.
    pub leave_fee: u64,
    pub floor_leave_fee: u64,
    /// The least a membership keeps after a join or a move.
    pub least_record: u64,
    /// What a join puts in the membership, and what its payment pays the
    /// staking key (that and the fee of creating it).
    pub join_record: u64,
    pub join_payment: u64,
    /// The fee a join's payment leaves for the membership's creation.
    pub join_create_fee: u64,
    /// The least a coin an earlier join left must hold for a join to use it.
    pub least_join_coin: u64,
}

/// [`PoolThresholds`] at `fee` (the node's rate for the Sequence token). Reads
/// nothing from the network.
pub fn pool_thresholds(fee: FeeAsset) -> Result<PoolThresholds> {
    Ok(thresholds_at(&sequence_fee(&fee)?))
}

fn thresholds_at(fee: &crate::staking::StakeFee) -> PoolThresholds {
    let c = crate::staking::pool_costs(fee);
    PoolThresholds {
        create_fee: c.create,
        move_fee: c.move_,
        leave_fee: c.leave,
        floor_leave_fee: c.floor_leave,
        least_record: c.least_record(),
        join_record: c.join_record(),
        join_payment: c.join_payment(fee),
        join_create_fee: c.join_create_fee(fee),
        least_join_coin: c.least_join_coin(),
    }
}

/// A coin at the staking address, as a join's review names it.
#[derive(Debug, Clone)]
pub struct StakeCoin {
    pub txid: String,
    pub vout: u32,
    pub value: u64,
}

/// A join as its review shows it, carried back unchanged to its Confirm
/// ([`crate::staking::JoinShape`]): the coin at the staking address it uses, or else what its
/// payment pays, the coins that payment spends and its own fee; what the membership holds; the
/// record's fee; and the node's rate for the Sequence token it was priced at. The step runs
/// exactly as this says, or is refused ([`crate::staking::STEP_CHANGED`]) and reviewed again; the
/// fees shown are paid while they still clear the network's minimum ([`crate::staking::fee_holds`]).
#[derive(Debug, Clone)]
pub struct JoinPlan {
    pub coin: Option<StakeCoin>,
    pub payment: u64,
    /// The coins the payment spends, `txid:vout`, sorted; empty when it cannot be made from the
    /// chain now (its tSEQ is elsewhere, or short): it is then planned again before it is sent.
    pub payment_coins: Vec<String>,
    /// The payment's own fee, in tSEQ atoms; 0 with no payment coins.
    pub payment_fee: u64,
    /// Why the chain cannot make the payment now, when it cannot: said unless its tSEQ is moved out
    /// of the Ark first.
    pub payment_refused: Option<String>,
    /// The coins of a live family the payment must spend (`txid:vout`), whatever else it spends.
    pub family_coins: Vec<String>,
    pub record: u64,
    pub create_fee: u64,
    pub rate: u64,
    pub thresholds: PoolThresholds,
}

/// A join's payment built from `wollet` now, at `pool_fee`: the PSET, the coins it spends
/// (`txid:vout`, sorted) and its own fee. Only confirmed, explicit tSEQ coins, the fewest that
/// cover it; no other asset.
fn join_payment(
    wollet: &lwk_wollet::Wollet,
    controller: &[u8],
    payment: u64,
    pool_fee: &FeeAsset,
    forced: &[lwk_wollet::elements::OutPoint],
) -> Result<(String, Vec<String>, u64)> {
    let asset = *crate::sequentia_testnet().policy_asset();
    let funds = crate::staking::payment_utxos(wollet, asset)?;
    let least_fee = sequence_fee(pool_fee)?.atoms(crate::staking::LEAST_PAYMENT_VB);
    // A live family's coins, spent whatever else is: each must still be the wallet's to spend.
    let all = wollet.spendable_utxos().map_err(rerr)?;
    let forced: Vec<(lwk_wollet::elements::OutPoint, u64)> = forced
        .iter()
        .map(|o| {
            all.iter()
                .find(|u| u.outpoint == *o)
                .map(|u| (*o, u.unblinded.value))
                .ok_or_else(|| crate::staking::refusal(crate::staking::FAMILY_COINS_IN_USE))
        })
        .collect::<Result<_>>()?;
    let pset = crate::staking::pay_with(&forced, &funds.candidates, funds.short_because(payment), payment, least_fee, |picked| {
        let b = crate::staking::add_delegation_authorization(TxBuilder::new(crate::sequentia_testnet()), controller, payment)
            .set_wallet_utxos(picked);
        apply_fee_and_finish(b, wollet, None, Some(pool_fee))
    })?;
    let p = PartiallySignedTransaction::from_str(&pset).map_err(rerr)?;
    let tx = p.extract_tx().map_err(rerr)?;
    let fee = tx.output.iter().filter(|o| o.is_fee()).filter_map(|o| o.value.explicit()).sum();
    Ok((pset, coins_of(&tx), fee))
}

/// The coins a transaction spends, `txid:vout`, sorted.
fn coins_of(tx: &lwk_wollet::elements::Transaction) -> Vec<String> {
    let mut coins: Vec<String> =
        tx.input.iter().map(|i| format!("{}:{}", i.previous_output.txid, i.previous_output.vout)).collect();
    coins.sort();
    coins
}

/// One join of a live family, as its note names it ([`crate::staking::FamilyJoin`]): its record's
/// id (none while only its payment is known), the coin the record spends, its payment's id and the
/// coins that payment spends. A join made again is planned from the newest, and must conflict with
/// every one of them.
#[derive(Debug, Clone)]
pub struct FamilyJoin {
    pub record: Option<String>,
    pub record_coin: Option<String>,
    pub pay: Option<String>,
    pub pay_ins: Vec<String>,
}

fn family_of(family: &[FamilyJoin]) -> Vec<crate::staking::FamilyJoin> {
    family
        .iter()
        .map(|f| crate::staking::FamilyJoin {
            record: f.record.clone(),
            record_coin: f.record_coin.clone(),
            pay: f.pay.clone(),
            pay_ins: f.pay_ins.clone(),
        })
        .collect()
}

fn outpoint_of(s: &str) -> Result<lwk_wollet::elements::OutPoint> {
    let (t, v) = s.split_once(':').ok_or_else(|| err(format!("not a coin: {s}")))?;
    Ok(lwk_wollet::elements::OutPoint::new(Txid::from_str(t).map_err(rerr)?, v.parse().map_err(rerr)?))
}

/// A join of a live family as a join made again reads it now ([`crate::staking::FamilyAnchor`]):
/// its record coin with its value when the wallet holds it, and whether its payment can be read. A
/// coin whose transaction is known nowhere is not the wallet's: never a failed reading.
fn anchor_of(wollet: &lwk_wollet::Wollet, esplora_url: &str, newest: &crate::staking::FamilyJoin) -> Result<crate::staking::FamilyAnchor> {
    let asset = *crate::sequentia_testnet().policy_asset();
    let record_coin = match &newest.record_coin {
        Some(c) => {
            let o = outpoint_of(c)?;
            wollet
                .staking_key_coins()
                .map_err(rerr)?
                .into_iter()
                .find(|k| k.outpoint == o && k.asset == asset && !k.confidential)
                .map(|k| crate::staking::KeyCoin { txid: o.txid, vout: o.vout, value: k.value })
        }
        None => None,
    };
    let pay_readable = match &newest.pay {
        Some(p) => crate::staking::tx_status(esplora_url, p)?.0,
        None => false,
    };
    Ok(crate::staking::FamilyAnchor {
        record_coin,
        has_pay: newest.pay.is_some(),
        pay_readable,
        pay_ins: newest.pay_ins.iter().map(|c| outpoint_of(c)).collect::<Result<_>>()?,
    })
}

/// The steps of the key `controller` the wallet holds that are not in a block yet and spend only its
/// coins ([`crate::staking::mempool_steps`]).
fn steps_now(w: &lwk_wollet::Wollet, controller: &[u8]) -> Result<Vec<crate::staking::MempoolStep>> {
    let txs: Vec<_> = w
        .transactions()
        .map_err(rerr)?
        .into_iter()
        .map(|t| {
            let own = t.inputs.iter().map(|i| i.is_some()).collect();
            (t.txid, t.height, t.tx, own)
        })
        .collect();
    Ok(crate::staking::mempool_steps(&txs, controller))
}

/// The plan of a join made now (R3): with no live family, as any join; otherwise from every live
/// family's newest join whose coins are still the wallet's ([`crate::staking::plan_join_families`]).
fn family_plan(
    w: &lwk_wollet::Wollet,
    esplora_url: &str,
    family: &[FamilyJoin],
    coins: &[crate::staking::KeyCoin],
    fee: &crate::staking::StakeFee,
) -> Result<crate::staking::JoinPlanned> {
    let (anchors, spendable) = anchors_and_spendable(w, esplora_url, family)?;
    crate::staking::plan_join_families(coins, &anchors, fee, &|o| spendable.contains(o))
}

/// Each live family's joins as anchors (the newest first), and the coins the wallet can spend now.
fn anchors_and_spendable(
    w: &lwk_wollet::Wollet,
    esplora_url: &str,
    family: &[FamilyJoin],
) -> Result<(Vec<Vec<crate::staking::FamilyAnchor>>, std::collections::HashSet<lwk_wollet::elements::OutPoint>)> {
    let mut anchors = vec![];
    for f in crate::staking::families_of(&family_of(family)) {
        anchors.push(f.iter().rev().map(|j| anchor_of(w, esplora_url, j)).collect::<Result<Vec<_>>>()?);
    }
    let spendable = w.spendable_utxos().map_err(rerr)?.into_iter().map(|u| u.outpoint).collect();
    Ok((anchors, spendable))
}

/// [`crate::staking::plan_for_signing`] on the scan `w` the build signs from: the last check.
fn checked_on(w: &lwk_wollet::Wollet, esplora_url: &str, mnemonic: &str, plan: &JoinPlan, family: &[FamilyJoin]) -> Result<()> {
    let controller = crate::staking::public_bytes(&crate::staking::staker_secret(mnemonic)?);
    let (anchors, spendable) = anchors_and_spendable(w, esplora_url, family)?;
    crate::staking::plan_for_signing(
        &record_coins(w)?,
        &anchors,
        &reviewed_fee(plan)?,
        &|o| spendable.contains(o),
        &steps_now(w, &controller)?,
        &family_of(family),
        &shape_of(plan)?,
    )?;
    // A record of this key in a block, mined since the reading (another device's join): this join
    // can no longer go through, so nothing is signed or paid for it.
    let history = crate::staking::records_in_wallet_history(w, &controller)?;
    if crate::staking::record_in_force(esplora_url, &controller, None, history, vec![])?.is_some() {
        return Err(crate::staking::refusal(crate::staking::STEP_CHANGED));
    }
    Ok(())
}

/// The fee a join's review priced it at: the wallet's rate, at the node's rate for the Sequence
/// token when the review was made.
fn reviewed_fee(plan: &JoinPlan) -> Result<crate::staking::StakeFee> {
    crate::staking::StakeFee::at_node_rate(plan.rate)
}

fn shape_of(plan: &JoinPlan) -> Result<crate::staking::JoinShape> {
    Ok(crate::staking::JoinShape {
        coin: match &plan.coin {
            Some(c) => Some(crate::staking::KeyCoin {
                txid: lwk_wollet::sequentia_delegation::delegation_txid_from_hex(&c.txid).map_err(rerr)?,
                vout: c.vout,
                value: c.value,
            }),
            None => None,
        },
        payment: plan.payment,
        record: plan.record,
        fee: plan.create_fee,
    })
}

/// The coins at the staking address a record can be made from ([`crate::staking::join_coins`]):
/// from the kit's wallet (its staking key is part of it), explicit Sequence token coins, spendable
/// now and confirmed. A list the kit cannot give is an error, never "no coin".
fn record_coins(wollet: &lwk_wollet::Wollet) -> Result<Vec<crate::staking::KeyCoin>> {
    Ok(crate::staking::join_coins(
        wollet.staking_key_coins().map_err(rerr)?,
        *crate::sequentia_testnet().policy_asset(),
    ))
}

/// Refuse to replace a step with a pool, or any unconfirmed transaction it spends
/// ([`crate::staking::pool_step_txids`]): a step with a pool is never replaced.
fn refuse_pool_step(mnemonic: &str, wollet: &lwk_wollet::Wollet, txid: &Txid) -> Result<()> {
    let controller = crate::staking::public_bytes(&crate::staking::staker_secret(mnemonic)?);
    if crate::staking::pool_steps_in(wollet, &controller)?.contains(txid) {
        return Err(crate::staking::refusal(crate::staking::POOL_STEP_NOT_REPLACED));
    }
    Ok(())
}

/// What the wallet says when asked to replace a transaction that does not signal replacement.
const FINAL_NOT_REPLACED: &str = "This transaction was sent final, as every swap lock is, so the network \
does not let it be replaced. Speed it up with a child payment instead.";

/// Refuse to replace (bump or rewrite) a transaction held by the wallet none of whose inputs signals
/// BIP125 replacement: a node holding it refuses any replacement, so say why before building one. The
/// wallet's own swap locks are sent so ([`build_swap_lock_tx`]); a child (CPFP) still speeds them up.
fn refuse_final(wollet: &lwk_wollet::Wollet, txid: &Txid) -> Result<()> {
    let held = wollet.transactions().map_err(rerr)?;
    let final_tx = held.iter().any(|t| {
        t.txid == *txid
            && !t.tx.input.is_empty()
            && t.tx.input.iter().all(|i| i.sequence.to_consensus_u32() >= NON_REPLACEABLE_SEQUENCE)
    });
    if final_tx {
        return Err(err(FINAL_NOT_REPLACED.to_string()));
    }
    Ok(())
}

/// Refuse to speed up (by a child) a step with a pool whose coin a child could spend against the
/// record ([`crate::staking::may_speed_up`]); a leave may be sped up.
fn refuse_speed_up(mnemonic: &str, wollet: &lwk_wollet::Wollet, txid: &Txid) -> Result<()> {
    let controller = crate::staking::public_bytes(&crate::staking::staker_secret(mnemonic)?);
    let held = wollet.transactions().map_err(rerr)?;
    if held.iter().any(|t| t.txid == *txid && !crate::staking::may_speed_up(&t.tx, &controller)) {
        return Err(crate::staking::refusal(crate::staking::POOL_STEP_NOT_REPLACED));
    }
    Ok(())
}

/// The wallet as it stands now: a scan made now, never one kept from a few seconds ago, so a
/// payment just made is known.
fn synced_now<T>(
    mnemonic: &str,
    esplora_url: &str,
    f: impl FnOnce(&lwk_wollet::Wollet) -> Result<T>,
) -> Result<T> {
    forget_scan(&crate::descriptor_from_mnemonic(mnemonic).map_err(err)?);
    with_synced_wollet(mnemonic, esplora_url, f)
}

/// What a join would do now, for its review ([`crate::staking::plan_join`]): read from a fresh
/// scan of the wallet and priced at `fee` (the node's rate for the Sequence token).
pub fn join_plan(mnemonic: String, esplora_url: String, fee: FeeAsset, family: Vec<FamilyJoin>) -> Result<JoinPlan> {
    let stake_fee = sequence_fee(&fee)?;
    let asset = *crate::sequentia_testnet().policy_asset();
    // R3: with live families, from their coins; otherwise as any join.
    let (planned, funds) = synced_now(&mnemonic, &esplora_url, |w| {
        let coins = record_coins(w)?;
        Ok((family_plan(w, &esplora_url, &family, &coins, &stake_fee), crate::staking::payment_utxos(w, asset)?))
    })?;
    let planned = planned?;
    let shape = planned.shape;
    let family_coins: Vec<String> = planned.forced.iter().map(|o| format!("{}:{}", o.txid, o.vout)).collect();
    // A payment the wallet's transparent, confirmed tSEQ cannot make although it holds enough:
    // said before the review opens, in words that say why.
    let (mut payment_coins, mut payment_fee, mut payment_refused) = (vec![], 0, None);
    if shape.coin.is_none() {
        if family_coins.is_empty() {
            if let Some(words) = funds.short_because(shape.payment) {
                return Err(crate::staking::refusal(words));
            }
        }
        // The payment as it will be signed, so its review shows its coins and its own fee. One the
        // chain cannot make now (its tSEQ is in the Ark, or short) is planned again before it is
        // sent.
        let controller = crate::staking::public_bytes(&crate::staking::staker_secret(&mnemonic)?);
        let forced = planned.forced.clone();
        match synced_now(&mnemonic, &esplora_url, |w| join_payment(w, &controller, shape.payment, &fee, &forced)) {
            Ok((_, c, f)) => (payment_coins, payment_fee) = (c, f),
            Err(e) => payment_refused = Some(e.to_string()),
        }
    }
    Ok(JoinPlan {
        coin: shape.coin.as_ref().map(|c| StakeCoin {
            txid: c.txid.to_string(),
            vout: c.vout,
            value: c.value,
        }),
        payment: shape.payment,
        payment_coins,
        payment_fee,
        payment_refused,
        family_coins,
        record: shape.record,
        create_fee: shape.fee,
        rate: fee.rate,
        thresholds: thresholds_at(&stake_fee),
    })
}

/// Refuse a join whose plan, made again now from a fresh scan at the rate its review was priced
/// at, is not the one its review showed: the coin it used is gone or changed, or a coin arrived
/// that makes a membership without the payment the review showed. A larger coin beside the one
/// reviewed changes nothing: the smallest that serves is still the one used. Its record's fee is
/// paid as shown while it clears the network's minimum at `fee`, the node's rate now.
fn same_plan(mnemonic: &str, esplora_url: &str, fee: &FeeAsset, plan: &JoinPlan, family: &[FamilyJoin]) -> Result<()> {
    crate::staking::fee_holds(plan.create_fee, crate::staking::CREATE_VB, fee.rate)?;
    // The scan the record is signed from, taken after the prompt for the PIN or fingerprint: a step
    // of this key that arrived since the review and that the family does not name stops it here.
    synced_now(mnemonic, esplora_url, |w| coin_join_on(w, esplora_url, mnemonic, plan, family))
}

/// A join from a coin at the staking key, on the scan `w` its record is signed from: the last check.
fn coin_join_on(w: &lwk_wollet::Wollet, esplora_url: &str, mnemonic: &str, plan: &JoinPlan, family: &[FamilyJoin]) -> Result<()> {
    checked_on(w, esplora_url, mnemonic, plan, family)
}

/// A join's payment, signed from the scan `w` once the last check on that same scan holds.
#[allow(clippy::too_many_arguments)]
fn payment_on(
    w: &lwk_wollet::Wollet,
    esplora_url: &str,
    mnemonic: &str,
    plan: &JoinPlan,
    family: &[FamilyJoin],
    controller: &[u8],
    reviewed: &FeeAsset,
    forced: &[lwk_wollet::elements::OutPoint],
) -> Result<(String, Vec<String>, u64)> {
    checked_on(w, esplora_url, mnemonic, plan, family)?;
    join_payment(w, controller, plan.payment, reviewed, forced)
}

/// A record this wallet just sent: its transaction, the expiry signed into its statement and the
/// coin it spends, which the step's note keeps.
#[derive(Debug, Clone)]
pub struct SentRecord {
    pub txid: String,
    pub expiry: Option<u32>,
    /// The coin the record spends, `txid:vout`: the note keeps it, so that before records expire
    /// it ends only on a reading of that coin.
    pub spends: String,
}

/// Who spends the coin `txid:vout` (`None`: unspent), as the explorer has it.
pub fn coin_spender(esplora_url: String, txid: String, vout: u32) -> Result<Option<String>> {
    crate::staking::coin_spender(&esplora_url, &txid, vout)
}

/// Put transactions this wallet has just sent into its view at once (`ids`, read back from the
/// explorer that took them), so the coins they spend read as spent before the next scan. One the
/// explorer does not give back is left to that scan; one the network later drops leaves at it.
fn view_sent(mnemonic: &str, esplora_url: &str, txs: Vec<lwk_wollet::elements::Transaction>, ids: &[String]) {
    let Ok(descriptor) = crate::descriptor_from_mnemonic(mnemonic) else { return };
    let mut all = txs;
    for id in ids {
        if let Ok(Some(hex)) = crate::staking::tx_hex(esplora_url, id) {
            if let Ok(bytes) = Vec::<u8>::from_hex(&hex) {
                if let Ok(tx) = lwk_wollet::elements::encode::deserialize(&bytes) {
                    all.push(tx);
                }
            }
        }
    }
    let mut guard = wollet_cache().lock().unwrap_or_else(|e| e.into_inner());
    if let Some(w) = guard.get_mut(&descriptor) {
        for tx in all {
            let _ = w.apply_transaction(tx);
        }
    }
}

/// A step's transaction (a move or a leave) sent: its id once taken, or when the answer was lost
/// and it may be out (`surely` false); a refusal by the network is an error, and nothing of it is
/// out. Either way that is known before the wallet records anything as ended.
#[derive(Debug, Clone)]
pub struct StepSent {
    pub txid: String,
    pub surely: bool,
}

/// The id of a built transaction, before it is sent.
pub fn tx_id_of(tx_hex: String) -> Result<String> {
    let tx: lwk_wollet::elements::Transaction =
        lwk_wollet::elements::encode::deserialize(&Vec::<u8>::from_hex(&tx_hex).map_err(rerr)?).map_err(rerr)?;
    Ok(tx.txid().to_string())
}

/// Send a move or a leave ([`crate::staking::send_step`]).
pub fn send_step(esplora_url: String, tx_hex: String) -> Result<StepSent> {
    let id = Txid::from_str(&tx_id_of(tx_hex.clone())?).map_err(rerr)?;
    match crate::staking::send_step(&esplora_url, &tx_hex, &id) {
        crate::staking::Sending::Sent(txid) => Ok(StepSent { txid, surely: true }),
        crate::staking::Sending::NotKnown(_) => Ok(StepSent { txid: id.to_string(), surely: false }),
        crate::staking::Sending::Refused(why) => Err(crate::staking::step_refused(&why)),
    }
}

/// Put a staking transaction this wallet just sent (a move or a leave) into its view at once.
pub fn view_sent_tx(mnemonic: String, esplora_url: String, txid: String) {
    view_sent(&mnemonic, &esplora_url, vec![], &[txid]);
}

/// The expiry signed into a record transaction's statement (a move's, before it is sent).
pub fn stake_tx_expiry(tx_hex: String) -> Option<u32> {
    crate::staking::statement_expiry_in(&tx_hex)
}

/// Join a pool from a coin already at the staking address, exactly as `plan` (its review) says:
/// the same coin, still spendable and holding the same amount, the fee shown still above the
/// network's minimum at `fee` (the node's rate for the Sequence token now). Builds and signs the
/// record and sends nothing ([`JoinBuilt`]): the app writes its note from it, then hands it to
/// [`send_join`]. An error means nothing was built.
pub fn build_join_with_coin(
    mnemonic: String,
    esplora_url: String,
    signer_pubkey: String,
    fee: FeeAsset,
    plan: JoinPlan,
    family: Vec<FamilyJoin>,
) -> Result<JoinBuilt> {
    let shape = shape_of(&plan)?;
    if shape.coin.is_none() {
        return Err(crate::staking::refusal(crate::staking::STEP_CHANGED));
    }
    same_plan(&mnemonic, &esplora_url, &fee, &plan, &family)?;
    // The record is checked against the network's minimum now, for the size it is built at.
    let stake_fee = crate::staking::floor_at(fee.rate)?;
    let (secret, signer) = controller_and_signer(&mnemonic, &signer_pubkey)?;
    let built = crate::staking::build_join_from_coin(
        &crate::staking::StakeChain::testnet(),
        &esplora_url,
        &secret,
        &signer,
        &stake_fee,
        &shape,
    )?;
    Ok(join_built(built))
}

/// A join built and signed, nothing of it sent ([`crate::staking::JoinBuilt`]): its record (id,
/// expiry, the coin it spends, and its bytes), and for a join funded by its own payment, that
/// payment (id, bytes, the coins it spends). The note is written whole from this before
/// [`send_join`] sends exactly these bytes.
#[derive(Debug, Clone)]
pub struct JoinBuilt {
    pub record: SentRecord,
    pub record_hex: String,
    pub coin_value: u64,
    pub payment_hex: Option<String>,
    pub payment_txid: Option<String>,
    pub payment_coins: Vec<String>,
}

fn join_built(b: crate::staking::JoinBuilt) -> JoinBuilt {
    JoinBuilt {
        record: SentRecord { txid: b.record, expiry: b.expiry, spends: format!("{}:{}", b.coin.txid, b.coin.vout) },
        record_hex: b.record_hex,
        coin_value: b.coin.value,
        payment_hex: b.payment_hex,
        payment_txid: b.payment_txid,
        payment_coins: b.payment_coins,
    }
}

/// Send a join exactly as it was built ([`build_join_with_coin`], [`build_join_with_payment`]):
/// its payment, when it has one, then its record, each checked to be the transaction built
/// ([`crate::staking::send_join`]). The answer says what became of each ([`JoinSent`]); an error
/// means nothing was sent.
pub fn send_join(mnemonic: String, esplora_url: String, built: JoinBuilt, family: Vec<FamilyJoin>) -> Result<JoinSent> {
    let (txid, vout) = built.record.spends.split_once(':').ok_or_else(|| err("no coin".to_string()))?;
    let core_built = crate::staking::JoinBuilt {
        record_hex: built.record_hex.clone(),
        record: built.record.txid.clone(),
        expiry: built.record.expiry,
        coin: crate::staking::KeyCoin {
            txid: Txid::from_str(txid).map_err(rerr)?,
            vout: vout.parse().map_err(rerr)?,
            value: built.coin_value,
        },
        payment_hex: built.payment_hex.clone(),
        payment_txid: built.payment_txid.clone(),
        payment_coins: built.payment_coins.clone(),
    };
    let tried = crate::staking::send_join(&esplora_url, &core_built, &family_of(&family));
    // Whether or not the record went out, the payment may have: the next scan reads the wallet
    // afresh.
    clear_scan_marks();
    let sent = join_sent(tried?);
    // Applied to the view only when what was sent was taken; otherwise the next scan reads it.
    let payment_ok = matches!(sent.payment, StepOutcome::Accepted | StepOutcome::NotAttempted);
    if payment_ok && sent.record_outcome == StepOutcome::Accepted {
        let pay: Vec<lwk_wollet::elements::Transaction> = built
            .payment_hex
            .iter()
            .filter_map(|h| Vec::<u8>::from_hex(h).ok())
            .filter_map(|b| lwk_wollet::elements::encode::deserialize(&b).ok())
            .collect();
        view_sent(&mnemonic, &esplora_url, pay, &[sent.record.txid.clone()]);
    }
    Ok(sent)
}

/// What became of one transaction of a join ([`crate::staking::StepOutcome`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StepOutcome {
    NotAttempted,
    Refused,
    Accepted,
    Unknown,
}

impl From<crate::staking::StepOutcome> for StepOutcome {
    fn from(o: crate::staking::StepOutcome) -> Self {
        match o {
            crate::staking::StepOutcome::NotAttempted => StepOutcome::NotAttempted,
            crate::staking::StepOutcome::Refused => StepOutcome::Refused,
            crate::staking::StepOutcome::Accepted => StepOutcome::Accepted,
            crate::staking::StepOutcome::Unknown => StepOutcome::Unknown,
        }
    }
}

/// A join once something of it was built ([`crate::staking::JoinTry`]): the record (its
/// transaction, expiry and the coin it spends), what became of the payment and of the record, the
/// payment's id and the coins it spends, and what the wallet says when either was not taken. A join
/// call that returns an error handed nothing to the network.
#[derive(Debug, Clone)]
pub struct JoinSent {
    pub record: SentRecord,
    /// The node's own reason when it refused the payment or the record.
    pub reason: Option<String>,
    /// That refusal was a conflict with a step the node holds ([`crate::staking::EARLIER_WAITS`]).
    pub conflict: bool,
    pub payment: StepOutcome,
    pub record_outcome: StepOutcome,
    pub payment_txid: Option<String>,
    pub payment_coins: Vec<String>,
}

fn join_sent(t: crate::staking::JoinTry) -> JoinSent {
    JoinSent {
        record: SentRecord { txid: t.record, expiry: t.expiry, spends: format!("{}:{}", t.coin.txid, t.coin.vout) },
        reason: t.reason,
        conflict: t.conflict,
        payment: t.payment.into(),
        record_outcome: t.record_outcome.into(),
        payment_txid: t.payment_txid,
        payment_coins: t.payment_coins,
    }
}

/// Join a pool, step one, when its review said a payment funds it: an unsigned PSET in which this
/// wallet pays its staking address `plan.payment` (the membership and its creation's fee, as
/// reviewed), for the normal sign flow; `fee_asset` is the payment's own fee. Refused when the rate
/// moved since the review. Hand the signed PSET and the same `plan` to [`broadcast_delegation`].
///
/// This creates a FIRST delegation. Moving to another pool must spend the old record and create
/// the new one in one transaction, because consensus permits at most one live record per staking
/// key; use [`build_delegation_spend`].
pub fn build_delegate_tx(
    mnemonic: String,
    esplora_url: String,
    signer_pubkey: String,
    fee_rate_sat_kvb: Option<f32>,
    fee_asset: Option<FeeAsset>,
    pool_fee: FeeAsset,
    plan: JoinPlan,
    family: Vec<FamilyJoin>,
) -> Result<String> {
    if plan.coin.is_some() || plan.payment == 0 || plan.payment_coins.is_empty() {
        return Err(crate::staking::refusal(crate::staking::STEP_CHANGED));
    }
    crate::staking::fee_holds(plan.create_fee, crate::staking::CREATE_VB, pool_fee.rate)?;
    let forced: Vec<lwk_wollet::elements::OutPoint> = plan.family_coins.iter().map(|c| outpoint_of(c)).collect::<Result<_>>()?;
    let (secret, _signer) = controller_and_signer(&mnemonic, &signer_pubkey)?;
    let controller = crate::staking::public_bytes(&secret);
    // The payment pays its fee in tSEQ, at the rate its review was priced at: it spends tSEQ coins
    // only.
    let _ = (fee_asset, fee_rate_sat_kvb);
    let reviewed = FeeAsset { asset_id: pool_fee.asset_id.clone(), rate: plan.rate };
    // One scan, made now: the last check runs on it, and the payment is signed from it. A coin
    // mined since reads as confirmed; a step of this key that arrived since stops the join here.
    let (pset, coins, fee) =
        synced_now(&mnemonic, &esplora_url, |w| payment_on(w, &esplora_url, &mnemonic, &plan, &family, &controller, &reviewed, &forced))?;
    // The payment as its review showed it: the same coins, and no more than the fee shown.
    if !crate::staking::payment_as_reviewed(&plan.payment_coins, plan.payment_fee, &coins, fee) {
        return Err(crate::staking::refusal(crate::staking::STEP_CHANGED));
    }
    Ok(pset)
}

/// Join a pool, step two: finalize the signed PSET from [`build_delegate_tx`] (the payment) and
/// build the record from the coin it pays the staking address, exactly as `plan` says, the payment
/// checked to be the one reviewed (its coins, a fee no higher than shown and still above the
/// network's minimum now). Builds and signs both and sends nothing ([`JoinBuilt`]): the app writes
/// its note from it, then hands it to [`send_join`]. An error means nothing was built.
pub fn build_join_with_payment(
    mnemonic: String,
    esplora_url: String,
    pset: String,
    signer_pubkey: String,
    fee: FeeAsset,
    plan: JoinPlan,
) -> Result<JoinBuilt> {
    let shape = shape_of(&plan)?;
    crate::staking::fee_holds(plan.create_fee, crate::staking::CREATE_VB, fee.rate)?;
    // The record is checked against the network's minimum now, for the size it is built at.
    let stake_fee = crate::staking::floor_at(fee.rate)?;
    let (secret, signer) = controller_and_signer(&mnemonic, &signer_pubkey)?;
    let descriptor = crate::descriptor_from_mnemonic(&mnemonic).map_err(err)?;
    let wollet = checked_wollet(&mnemonic, &descriptor)?;
    let mut p = PartiallySignedTransaction::from_str(&pset).map_err(rerr)?;
    let authorization = wollet.finalize(&mut p).map_err(rerr)?;
    let coins = coins_of(&authorization);
    let hex = lwk_wollet::elements::encode::serialize_hex(&authorization);
    let paid = crate::staking::fee_paid(&hex)?;
    if !crate::staking::payment_as_reviewed(&plan.payment_coins, plan.payment_fee, &coins, paid) {
        return Err(crate::staking::refusal(crate::staking::STEP_CHANGED));
    }
    crate::staking::fee_holds(paid, crate::staking::vsize_of(&hex)?, fee.rate)?;
    let built = crate::staking::build_join_with_signed(
        &crate::staking::StakeChain::testnet(),
        &esplora_url,
        &authorization,
        &secret,
        &signer,
        &stake_fee,
        &shape,
    )?;
    Ok(join_built(built))
}

/// The fee a staking transaction built here pays (its explicit fee output), in atoms: what a
/// move's or a leave's confirmation shows.
pub fn stake_tx_fee(tx_hex: String) -> Result<u64> {
    crate::staking::fee_paid(&tx_hex)
}

/// A record of this key waiting for the network ([`crate::staking::WaitingRecord`]).
#[derive(Debug, Clone)]
pub struct WaitingRecordInfo {
    pub txid: String,
    pub signer: String,
    /// The expiry height signed into its statement; `None` when it carries none.
    pub expiry: Option<u32>,
    /// It moves an existing membership (else it joins).
    pub moves: bool,
    /// The record's output and what it holds, counted at the staking key while it waits.
    pub vout: u32,
    pub value: u64,
}

/// Where this wallet stands with pools, read from the chain and the mempool
/// ([`crate::staking::read_staking`]): the record in force, a record waiting, and the explorer's
/// tip. An error means "could not read", never "in no pool". `probe_signers` as for
/// [`find_delegation`].
#[derive(Debug, Clone)]
pub struct StakingStateRead {
    pub live: Option<DelegationRecord>,
    pub waiting: Option<WaitingRecordInfo>,
    pub tip: u32,
    /// Steps of this key the wallet holds that are not in a block yet and spend only its coins
    /// ([`crate::staking::mempool_steps`]): each is treated as a noted step.
    pub steps: Vec<MempoolStep>,
    /// Every record of this key in the wallet's history, in a block or not
    /// ([`crate::staking::records_in_wallet_history`]): a transaction among them is this key's own
    /// record, never "another payment".
    pub records: Vec<String>,
    /// Every join of this key waiting in the mempool (`waiting` names one of them, or a move).
    pub joins: Vec<WaitingRecordInfo>,
    /// A leave of the record in force waiting in the mempool: its transaction.
    pub leaving: Option<String>,
    /// The first block from which a record needs its statement and an expired one is refused; 0:
    /// not on this chain ([`crate::staking::StakeChain::statements_from`]).
    pub statements_from: u32,
}

/// A step of this wallet's staking key not in a block yet ([`crate::staking::MempoolStep`]).
#[derive(Debug, Clone)]
pub struct MempoolStep {
    pub kind: String,
    pub txid: String,
    pub signer: Option<String>,
    pub coin: Option<String>,
    pub pay_ins: Vec<String>,
}

pub fn staking_state(
    mnemonic: String,
    esplora_url: String,
    probe_signers: Vec<String>,
    known_record: Option<String>,
) -> Result<StakingStateRead> {
    let controller = crate::staking::public_bytes(&crate::staking::staker_secret(&mnemonic)?);
    let (history, steps) = with_synced_wollet(&mnemonic, &esplora_url, |wollet| {
        Ok((crate::staking::records_in_wallet_history(wollet, &controller)?, steps_now(wollet, &controller)?))
    })?;
    let records: Vec<String> = history.iter().map(|(_, r)| r.txid.clone()).collect();
    let r = crate::staking::read_staking(&esplora_url, &controller, known_of(known_record.as_deref())?, history, probe_signers)?;
    let info = |w: crate::staking::WaitingRecord| WaitingRecordInfo {
        txid: w.txid,
        signer: w.signer,
        expiry: w.expiry,
        moves: w.moves,
        vout: w.vout,
        value: w.value,
    };
    Ok(StakingStateRead {
        records,
        live: r.live,
        waiting: r.waiting.map(info),
        joins: r.joins.into_iter().map(info).collect(),
        leaving: r.leaving,
        statements_from: crate::staking::StakeChain::testnet().statements_from,
        tip: r.tip,
        steps: steps
            .into_iter()
            .map(|m| MempoolStep { kind: m.kind, txid: m.txid, signer: m.signer, coin: m.coin, pay_ins: m.pay_ins })
            .collect(),
    })
}

/// Whether the explorer knows transaction `txid` (in a block or in its mempool), and if so whether
/// it is mined: (known, mined). Each note of a step sent is checked against this.
pub fn tx_status(esplora_url: String, txid: String) -> Result<(bool, bool)> {
    crate::staking::tx_status(&esplora_url, &txid)
}

/// This wallet's live delegation, or `None`.
///
/// Queries `<origin>/delegation/<controller>` first and corroborates any named
/// signer on-chain against `sequentia_delegation_script(controller, signer)`.
/// When the explorer does not serve that route (`404` or `405`), falls back to
/// `known_record`, `probe_signers` (a hint from the pool board and signers this
/// device has used before, never a source of truth), the wallet's own history,
/// and the staking key's `P2WPKH` history.
/// The details are in [`crate::staking::find_delegation_from`].
pub fn find_delegation(
    mnemonic: String,
    esplora_url: String,
    probe_signers: Vec<String>,
    known_record: Option<String>,
) -> Result<Option<DelegationRecord>> {
    let controller = crate::staking::public_bytes(&crate::staking::staker_secret(&mnemonic)?);
    let history = with_synced_wollet(&mnemonic, &esplora_url, |wollet| {
        crate::staking::records_in_wallet_history(wollet, &controller)
    })?;
    // The balance counts the record in force, or else a join's record waiting (its coin is spent
    // in the mempool, so the record holds that value until the network takes it).
    let r = crate::staking::read_staking(&esplora_url, &controller, known_of(known_record.as_deref())?, history, probe_signers)?;
    let joined = r.waiting.filter(|w| !w.moves);
    Ok(r.live.or(joined.map(|w| DelegationRecord { txid: w.txid, vout: w.vout, value: w.value, signer: w.signer, confirmed: false })))
}

/// A record named `txid:vout` (the record a device last read in force, or the one a review showed).
fn known_of(record: Option<&str>) -> Result<Option<(String, u32)>> {
    let Some(r) = record.map(str::trim).filter(|r| !r.is_empty()) else {
        return Ok(None);
    };
    let (txid, vout) = r.split_once(':').ok_or_else(|| anyhow::anyhow!("not a record: {r}"))?;
    Txid::from_str(txid).map_err(|e| anyhow::anyhow!("not a record: {e}"))?;
    Ok(Some((txid.to_string(), vout.parse().map_err(|e| anyhow::anyhow!("not a record: {e}"))?)))
}

/// The record in force, the only one a move or a leave spends: in a block, no block having spent
/// it ([`crate::staking::record_in_force`]), read from `known` first. One waiting in the mempool is
/// never spent.
fn record_in_force(mnemonic: &str, esplora_url: &str, known: Option<(String, u32)>, probe_signers: Vec<String>) -> Result<Option<DelegationRecord>> {
    let controller = crate::staking::public_bytes(&crate::staking::staker_secret(mnemonic)?);
    let history = with_synced_wollet(mnemonic, esplora_url, |wollet| crate::staking::records_in_wallet_history(wollet, &controller))?;
    crate::staking::record_in_force(esplora_url, &controller, known, history, probe_signers)
}

/// The record a review showed (`record`, `txid:vout`), still the one in force now, else
/// [`crate::staking::STEP_CHANGED`]: a move or a leave is signed against it alone.
fn reviewed_record(mnemonic: &str, esplora_url: &str, record: &str, probe_signers: Vec<String>) -> Result<DelegationRecord> {
    let known = known_of(Some(record))?.ok_or_else(|| anyhow::anyhow!("no record named"))?;
    match record_in_force(mnemonic, esplora_url, Some(known.clone()), probe_signers)? {
        Some(r) if (r.txid.as_str(), r.vout) == (known.0.as_str(), known.1) => Ok(r),
        _ => Err(crate::staking::refusal(crate::staking::STEP_CHANGED)),
    }
}

/// What a move to `rotate_to` (or a leave, `rotate_to` empty) of the reviewed record `record`
/// pays, for its review ([`crate::staking::quote_delegation_spend`]): nothing is signed by the
/// staking key.
pub fn quote_delegation_spend(
    mnemonic: String,
    esplora_url: String,
    record: String,
    rotate_to: Option<String>,
    probe_signers: Vec<String>,
    fee: FeeAsset,
) -> Result<u64> {
    let fee = sequence_fee(&fee)?;
    let rec = reviewed_record(&mnemonic, &esplora_url, &record, probe_signers)?;
    let (rotate_bytes, reclaim_spk) = spend_ends(&mnemonic, &esplora_url, rotate_to)?;
    crate::staking::quote_delegation_spend(
        &crate::staking::StakeChain::testnet(),
        &rec,
        rotate_bytes,
        reclaim_spk,
        crate::staking::tip_height(&esplora_url),
        &fee,
    )
}

/// Where a spend goes: the new pool's signer (a move), or the wallet's own fresh address (a leave).
fn spend_ends(mnemonic: &str, esplora_url: &str, rotate_to: Option<String>) -> Result<(Option<Vec<u8>>, lwk_wollet::elements::Script)> {
    let rotate_bytes = match rotate_to.as_deref().map(str::trim) {
        Some(s) if !s.is_empty() => Some(
            lwk_wollet::sequentia_delegation::delegation_pubkey_from_hex(s, "new pool signer")
                .map_err(rerr)?,
        ),
        _ => None,
    };
    // Leaving needs somewhere to put the record's coins; moving puts them
    // straight back into the new record.
    let reclaim_spk = if rotate_bytes.is_some() {
        lwk_wollet::elements::Script::new()
    } else {
        fresh_unblinded_spk(mnemonic, esplora_url)?
    };
    Ok((rotate_bytes, reclaim_spk))
}

/// Spend this wallet's delegation record `record` (`txid:vout`, the one its review showed): move to
/// another pool (`rotate_to` set), or leave (`rotate_to` empty). Called after Confirm: refused
/// ([`crate::staking::STEP_CHANGED`]) unless `record` is still the record in force, and paying
/// exactly `fee_atoms`, the fee the review showed ([`quote_delegation_spend`]), refused the same way
/// when that no longer clears `fee`, the rate now. Returns the raw signed transaction hex to
/// broadcast at once: a move carries the staking key's statement over its new record, valid for
/// 144 blocks from the tip it was built at. The fee comes out of the record.
///
/// Moving spends the old record and creates the new one in ONE transaction.
/// Consensus permits at most one live record per staking key, so leaving and
/// re-joining as two loose transactions could be mined in the order that leaves
/// two live records, which invalidates the block carrying the second.
///
/// The spend is signed for the block after the explorer's tip, which decides
/// the signature; a tip that cannot be read is a refusal.
///
/// Leaving takes nobody's cooperation and has no notice period: the record's
/// signature check names this wallet's staking key and nothing else. It does NOT
/// unstake; the staked coins were never moved by delegating.
pub fn build_delegation_spend(
    mnemonic: String,
    esplora_url: String,
    record: String,
    rotate_to: Option<String>,
    probe_signers: Vec<String>,
    fee: FeeAsset,
    fee_atoms: u64,
) -> Result<String> {
    let fee = sequence_fee(&fee)?;
    // Signed after Confirm, against the record the review showed and nothing else, paying the fee
    // it showed.
    let rec = reviewed_record(&mnemonic, &esplora_url, &record, probe_signers)?;
    let (rotate_bytes, reclaim_spk) = spend_ends(&mnemonic, &esplora_url, rotate_to)?;
    let (raw_hex, _txid) = crate::staking::build_delegation_spend_paying(
        &crate::staking::StakeChain::testnet(),
        &rec,
        &crate::staking::staker_secret(&mnemonic)?,
        rotate_bytes,
        reclaim_spk,
        crate::staking::tip_height(&esplora_url),
        &fee,
        fee_atoms,
    )?;
    Ok(raw_hex)
}

// --- SEQUENTIA stakes: listed, unbonded, claimed ----------------------------
//
// A stake of this wallet's key (m/2/0) is found on the chain under either lock a
// Sequentia wallet bonds with (the height lock of the web wallet and the
// extension, the time lock of this app), so a stake made by any of them is
// listed, unbonded and claimed here. The logic is in `crate::staking`.

/// A coin of this wallet's staking key that is still its Sequence token.
#[derive(Debug, Clone)]
pub struct StakeEntry {
    /// The coin: the bond's staking output, or the unbonding output.
    pub txid: String,
    pub vout: u32,
    /// Atoms of the Sequence token.
    pub value: u64,
    /// "height" or "time" for a bond; "" for an unbonding output.
    pub lock: String,
    /// "pending", "bonded", "unbondable", "unbonding" or "claimable".
    pub state: String,
    /// The block the coin is in; None while unconfirmed.
    pub height: Option<u32>,
    /// Height lock: the first block an unbond may enter.
    pub matures_at_height: Option<u32>,
    /// Time lock: the median time (unix seconds) the chain must reach first.
    pub matures_at_time: Option<u64>,
    /// The chain tip's median time when this was read (time lock only).
    pub tip_time: Option<u64>,
    /// Unbonding: the Bitcoin height the chain tip's anchor must reach.
    pub claimable_at_anchor: Option<u32>,
    /// Unbonding: the chain tip's Bitcoin anchor when this was read.
    pub tip_anchor: Option<u32>,
}

impl From<&crate::staking::Stake> for StakeEntry {
    fn from(s: &crate::staking::Stake) -> Self {
        StakeEntry {
            txid: s.txid.to_string(),
            vout: s.vout,
            value: s.value,
            lock: match s.csv {
                Some(c) if crate::staking::is_time_csv(c) => "time".into(),
                Some(_) => "height".into(),
                None => String::new(),
            },
            state: s.phase.name().into(),
            height: s.height,
            matures_at_height: s.matures_at_height,
            matures_at_time: s.matures_at_time,
            tip_time: s.tip_time,
            claimable_at_anchor: s.claimable_at_anchor,
            tip_anchor: s.tip_anchor,
        }
    }
}

fn find_own_stakes(mnemonic: &str, esplora_url: &str, anchor_url: &str) -> Result<Vec<crate::staking::Stake>> {
    let staker = crate::staking::public_bytes(&crate::staking::staker_secret(mnemonic)?);
    crate::staking::find_stakes(&crate::staking::StakeChain::testnet(), esplora_url, anchor_url, &staker)
}

/// Every stake of this wallet's key that is still its Sequence token: each
/// bonded stake under either lock and each unbonding output not yet claimed,
/// with where it stands. `anchor_url` answers `<anchor_url>/<block hash>` with
/// the block's Bitcoin anchor height.
pub fn list_stakes(mnemonic: String, esplora_url: String, anchor_url: String) -> Result<Vec<StakeEntry>> {
    Ok(find_own_stakes(&mnemonic, &esplora_url, &anchor_url)?
        .iter()
        .map(StakeEntry::from)
        .collect())
}

fn own_stake(
    mnemonic: &str,
    esplora_url: &str,
    anchor_url: &str,
    txid: &str,
    vout: u32,
) -> Result<crate::staking::Stake> {
    find_own_stakes(mnemonic, esplora_url, anchor_url)?
        .into_iter()
        .find(|s| s.txid.to_string() == txid && s.vout == vout)
        .ok_or_else(|| err("that stake is no longer on the chain".to_string()))
}

/// Unbond the stake at `txid:vout` once its lock has passed: the raw signed
/// transaction moving it into the unbonding output of the same key, its fee
/// (its size at the wallet's rate, in tSEQ at `fee`'s rate, at most 1% of the
/// stake) taken out of the stake. Broadcast it with [`broadcast_stake_step`].
pub fn build_unbond(
    mnemonic: String,
    esplora_url: String,
    anchor_url: String,
    txid: String,
    vout: u32,
    fee: FeeAsset,
) -> Result<String> {
    let fee = sequence_fee(&fee)?;
    let stake = own_stake(&mnemonic, &esplora_url, &anchor_url, &txid, vout)?;
    let (raw, _) = crate::staking::build_unbond(
        &crate::staking::StakeChain::testnet(),
        &esplora_url,
        &crate::staking::staker_secret(&mnemonic)?,
        &stake,
        &fee,
    )?;
    Ok(raw)
}

/// Claim the unbonding output at `txid:vout` back into the wallet once the
/// unbonding depth has passed: the raw signed transaction paying it to a fresh
/// address of the wallet, its fee (its size at the wallet's rate, in tSEQ at
/// `fee`'s rate) taken out of it. Broadcast it with [`broadcast_stake_step`].
pub fn build_unbond_claim(
    mnemonic: String,
    esplora_url: String,
    anchor_url: String,
    txid: String,
    vout: u32,
    fee: FeeAsset,
) -> Result<String> {
    let fee = sequence_fee(&fee)?;
    let unbonding = own_stake(&mnemonic, &esplora_url, &anchor_url, &txid, vout)?;
    let destination = fresh_unblinded_spk(&mnemonic, &esplora_url)?;
    let (raw, _) = crate::staking::build_claim(
        &crate::staking::StakeChain::testnet(),
        &esplora_url,
        &crate::staking::staker_secret(&mnemonic)?,
        &unbonding,
        destination,
        &fee,
    )?;
    Ok(raw)
}

/// Broadcast an unbond or a claim. Returns its txid. The next sync rescans,
/// so a claim's coins appear in the wallet.
pub fn broadcast_stake_step(esplora_url: String, tx_hex: String) -> Result<String> {
    let txid = crate::staking::broadcast(&esplora_url, &tx_hex)?;
    clear_scan_marks();
    Ok(txid)
}

// --- OpenAMP restricted-asset enclave signing --------------------------------
//
// OpenAMP holds a user's restricted (clawback-capable) assets in an enclave
// keyed by a DEDICATED taproot x-only key the wallet derives from its own
// mnemonic. The enclave never sees the private key: it hands the wallet the
// sighashes to sign for a transfer, the wallet Schnorr-signs each under the
// dedicated key, and the enclave completes the tx. This is the ONLY native
// crypto OpenAMP needs; everything else is plain HTTP in the Dart layer.

/// Lowercase hex-encode bytes (dependency-free; mirrors the signer module).
fn tohex(b: &[u8]) -> String {
    let mut s = String::with_capacity(b.len() * 2);
    for x in b {
        s.push_str(&format!("{x:02x}"));
    }
    s
}

/// Derive the dedicated OpenAMP keypair from the wallet mnemonic.
///
/// Uses the standard BIP39 seed (empty passphrase) — the same seed source as
/// the SeqLN device key — through a DEDICATED, otherwise-unused BIP32 path
/// **m/5/0**. That index is distinct from every other role Ambra derives: the
/// staker key at m/2/0, and the SeqLN device transport key at m/1017'/0'/0'.
/// A single key is used both to register the enclave user (its x-only pubkey)
/// and to Schnorr-sign transfer sighashes, so the two must agree bit-for-bit.
fn openamp_keypair(mnemonic: &str) -> Result<lwk_wollet::bitcoin::secp256k1::Keypair> {
    use lwk_wollet::bitcoin::secp256k1::{Keypair, Secp256k1};
    // Standard 64-byte BIP39 seed via the "32 zero bytes || mnemonic" on-disk
    // form (same path as seqln_device_transport_privkey); yields secret.seed.
    let mut bytes = vec![0u8; 32];
    bytes.extend_from_slice(mnemonic.trim().as_bytes());
    let secret = seqln_signer::hsm_secret::parse(&bytes).map_err(|e| err(format!("{e:?}")))?;
    let secp = Secp256k1::new();
    // The BIP32 network version affects only the (unused) xprv serialization, not
    // the derived private-key bytes, so testnet here is fine and cross-consistent.
    let master = lwk_wollet::bitcoin::bip32::Xpriv::new_master(
        lwk_wollet::bitcoin::Network::Testnet,
        &secret.seed,
    )
    .map_err(rerr)?;
    let path = DerivationPath::from(vec![
        ChildNumber::Normal { index: 5 },
        ChildNumber::Normal { index: 0 },
    ]);
    let child = master.derive_priv(&secp, &path).map_err(rerr)?;
    Ok(Keypair::from_secret_key(&secp, &child.private_key))
}

/// The 32-byte x-only public key (BIP340) at m/5/0, as 64-char hex — the key an
/// OpenAMP enclave user registers under (`POST /v1/users {pubkeys:[..]}`).
#[flutter_rust_bridge::frb(sync)]
pub fn openamp_xonly_pubkey(mnemonic: String) -> Result<String> {
    let kp = openamp_keypair(&mnemonic)?;
    let (xonly, _parity) = kp.x_only_public_key();
    Ok(xonly.to_string())
}

/// Schnorr-sign a 32-byte enclave transfer sighash (64-char hex) under the same
/// dedicated m/5/0 key, returning the 64-byte (128-char hex) BIP340 signature.
/// Verifies under the key from [`openamp_xonly_pubkey`].
#[flutter_rust_bridge::frb(sync)]
pub fn openamp_sign_sighash(mnemonic: String, sighash_hex: String) -> Result<String> {
    use lwk_wollet::bitcoin::secp256k1::{Message, Secp256k1};
    let kp = openamp_keypair(&mnemonic)?;
    let bytes = hexbytes(&sighash_hex)?;
    let arr: [u8; 32] = bytes
        .as_slice()
        .try_into()
        .map_err(|_| err("sighash must be 32 bytes".to_string()))?;
    let msg = Message::from_digest(arr);
    let secp = Secp256k1::new();
    let sig = secp.sign_schnorr_no_aux_rand(&msg, &kp);
    Ok(tohex(&sig.serialize()))
}

// --- OpenAMP client-side safety mechanism (SWK-6, spec 0.4(3)) ---------------
//
// The enclave is hosted, so it MUST NOT be trusted to tell the wallet what it is
// signing. These are the three primitives the Dart layer uses to (1) verify the
// account id it registered under, (2) recompute every enclave-spend sighash
// itself and refuse to sign anything whose digest it cannot reproduce, and (3)
// decode a candidate spend into human-readable effects to show before signing.
//
// Ported from the SWK reference (`SWK/lwk_wollet/src/openamp.rs`); ambra_core
// does not compile lwk_wollet's `openamp` feature, and flutter_rust_bridge can
// only mirror structs declared in `crate::api`, so the pure functions + result
// structs live here directly. The elements crate is the SAME vendored fork SWK
// uses (`../../SWK/rust-elements`), so the taproot sighash is byte-identical
// (locked by `enclave_sighash_parity_vector` below).

use lwk_wollet::elements::hashes::{sha256, Hash, HashEngine};
use lwk_wollet::elements::sighash::{Prevouts, SchnorrSighashType, ScriptPath, SighashCache};
use lwk_wollet::elements::{confidential, BlockHash, Script, Transaction, TxOut};

/// Tag prepended to the sorted pubkey set before hashing to the AID (spec 0.2).
const OPENAMP_AID_TAG: &str = "openamp-aid-v1";

/// A transaction prevout as the wallet knows it: explicit asset id, explicit
/// value (atoms), and the scriptPubKey (hex). Restricted-asset transactions are
/// transparent (spec 0.6), so these are always explicit. Aligned 1:1 with the
/// transaction inputs when passed to [`enclave_sighash`] / [`decode_enclave_spend`].
pub struct EnclavePrevout {
    /// The prevout's asset id, display hex.
    pub asset: String,
    /// The prevout's explicit value, atoms.
    pub value: u64,
    /// The prevout's scriptPubKey, hex.
    pub script: String,
}

/// One decoded input of a candidate enclave spend.
pub struct EnclaveDecodedInput {
    /// Input index in the transaction.
    pub index: u32,
    /// Prevout txid, display hex.
    pub txid: String,
    /// Prevout vout.
    pub vout: u32,
    /// Prevout asset id (display hex) if the prevout was supplied.
    pub asset: Option<String>,
    /// Prevout value (atoms) if the prevout was supplied.
    pub value: Option<u64>,
    /// True when the prevout scriptPubKey is one of MY enclave scripts.
    pub mine: bool,
}

/// One decoded output of a candidate enclave spend.
pub struct EnclaveDecodedOutput {
    /// Output index in the transaction.
    pub index: u32,
    /// Explicit asset id (display hex), or `None` if the output is confidential.
    pub asset: Option<String>,
    /// Explicit value (atoms), or `None` if the output is confidential.
    pub value: Option<u64>,
    /// The output scriptPubKey, hex (empty for the Elements fee output).
    pub script: String,
    /// True for the explicit Elements fee output (empty scriptPubKey).
    pub is_fee: bool,
    /// True when this output pays one of MY enclave scripts (a receipt to me).
    pub mine: bool,
}

/// The human-readable effects of a candidate enclave spend, shown to the user
/// BEFORE signing (spec 0.4(3)): which of my UTXOs are spent, what each output
/// pays and to whom, and whether anything is confidential (a red flag).
pub struct EnclaveSpendEffects {
    /// The transaction id.
    pub txid: String,
    /// Every input, with `mine` set for my enclave prevouts.
    pub inputs: Vec<EnclaveDecodedInput>,
    /// Every output, with `mine` set for receipts to my enclave scripts.
    pub outputs: Vec<EnclaveDecodedOutput>,
    /// Indices of the inputs that spend MY enclave UTXOs.
    pub my_inputs_spent: Vec<u32>,
    /// True if ANY output is confidential (restricted-asset spends must be fully
    /// transparent, spec 2.4/0.6, so this is an integrity warning).
    pub any_confidential: bool,
}

fn enclave_prevout_to_txout(p: &EnclavePrevout) -> Result<TxOut> {
    let asset = AssetId::from_str(&p.asset)
        .map_err(|e| err(format!("invalid asset id {}: {e}", p.asset)))?;
    let spk = Script::from(hexbytes(&p.script)?);
    Ok(TxOut {
        asset: confidential::Asset::Explicit(asset),
        value: confidential::Value::Explicit(p.value),
        nonce: confidential::Nonce::Null,
        script_pubkey: spk,
        witness: Default::default(),
    })
}

fn enclave_prevouts_to_txouts(prevouts: &[EnclavePrevout]) -> Result<Vec<TxOut>> {
    prevouts.iter().map(enclave_prevout_to_txout).collect()
}

fn parse_openamp_tx(tx_hex: &str) -> Result<Transaction> {
    let bytes = hexbytes(tx_hex)?;
    lwk_wollet::elements::encode::deserialize(&bytes)
        .map_err(|e| err(format!("invalid tx hex: {e}")))
}

/// Recompute the Elements taproot script-path sighash (SIGHASH_DEFAULT,
/// genesis-committed) for a foreign NUMS enclave input, exactly as openampd does.
/// The leaf version is recovered from the control block's first byte with the
/// parity bit cleared (`0xc4` for an enclave leaf).
fn enclave_sighash_inner(
    tx: &Transaction,
    input_index: usize,
    prevouts: &[TxOut],
    leaf_script: &Script,
    control_block: &[u8],
    genesis_hash: BlockHash,
) -> Result<[u8; 32]> {
    if control_block.is_empty() {
        return Err(err("enclave control block is empty".to_string()));
    }
    if input_index >= tx.input.len() {
        return Err(err(format!(
            "input index {input_index} out of range ({} inputs)",
            tx.input.len()
        )));
    }
    if prevouts.len() != tx.input.len() {
        return Err(err(format!(
            "prevouts ({}) must align with inputs ({})",
            prevouts.len(),
            tx.input.len()
        )));
    }
    let leaf_version = control_block[0] & 0xfe;
    let script_path = ScriptPath::new(leaf_script, 0xFFFF_FFFF, leaf_version);
    let mut cache = SighashCache::new(tx);
    let sighash = cache
        .taproot_script_spend_signature_hash(
            input_index,
            &Prevouts::All(prevouts),
            script_path,
            SchnorrSighashType::Default,
            genesis_hash,
        )
        .map_err(|e| err(format!("enclave tapscript sighash: {e}")))?;
    Ok(sighash.to_byte_array())
}

/// Compute an OpenAMP AID locally from a set of 64-hex x-only pubkeys, exactly
/// matching Go `store.AID`: `hex(first 20 bytes of sha256("openamp-aid-v1" ||
/// pubkeys lowercased, sorted lexicographically, concatenated as UTF-8))`. The
/// wallet MUST call this and assert equality with the server's AID (spec 1.3);
/// a mismatch means the server registered a different or additional key.
#[flutter_rust_bridge::frb(sync)]
pub fn openamp_compute_aid(pubkeys: Vec<String>) -> String {
    let mut sorted: Vec<String> = pubkeys.iter().map(|p| p.trim().to_lowercase()).collect();
    sorted.sort();
    let mut engine = sha256::Hash::engine();
    engine.input(OPENAMP_AID_TAG.as_bytes());
    for p in &sorted {
        engine.input(p.as_bytes());
    }
    let digest = sha256::Hash::from_engine(engine).to_byte_array();
    tohex(&digest[..20])
}

/// The Sequentia network genesis block hash (hex), the taproot sighash domain
/// separator the wallet must pass to [`enclave_sighash`]. Resolved from the
/// active network so Dart never hardcodes it.
#[flutter_rust_bridge::frb(sync)]
pub fn sequentia_genesis_hash() -> String {
    crate::sequentia_testnet().genesis_hash().to_string()
}

/// Recompute the enclave-spend sighash the wallet must sign (SWK-6, spec 0.4(3)).
///
/// - `tx_hex`: the FULL unsigned transaction the enclave asked the wallet to sign.
/// - `input_index`: which input this enclave spend is.
/// - `prevouts`: `{asset, value, script}` for EVERY input, aligned by index
///   (taproot SIGHASH_DEFAULT commits to all prevout amounts + scripts).
/// - `leaf_script_hex`: the enclave transfer leaf.
/// - `control_block_hex`: the transfer-leaf control block (first byte = leaf
///   version `0xc4` with the parity bit).
/// - `genesis_hex`: the network genesis block hash (from [`sequentia_genesis_hash`]).
///
/// Returns the 32-byte sighash as hex. The wallet MUST sign THIS value and refuse
/// if it differs from the server's `to_sign` digest.
#[flutter_rust_bridge::frb(sync)]
pub fn enclave_sighash(
    tx_hex: String,
    input_index: u32,
    prevouts: Vec<EnclavePrevout>,
    leaf_script_hex: String,
    control_block_hex: String,
    genesis_hex: String,
) -> Result<String> {
    let tx = parse_openamp_tx(&tx_hex)?;
    let txouts = enclave_prevouts_to_txouts(&prevouts)?;
    let leaf = Script::from(hexbytes(&leaf_script_hex)?);
    let cb = hexbytes(&control_block_hex)?;
    let genesis =
        BlockHash::from_str(&genesis_hex).map_err(|e| err(format!("invalid genesis hash: {e}")))?;
    let digest = enclave_sighash_inner(&tx, input_index as usize, &txouts, &leaf, &cb, genesis)?;
    Ok(tohex(&digest))
}

/// Decode a candidate enclave-spend transaction into the effects a wallet must
/// display before signing (SWK-6, spec 0.4(3)). `my_scripts` is the set of MY
/// enclave scriptPubKeys (hex); a prevout or output matching one is flagged
/// `mine`. `prevouts` aligns with the transaction inputs; pass an empty list to
/// only enumerate each input's outpoint (txid/vout/index).
#[flutter_rust_bridge::frb(sync)]
pub fn decode_enclave_spend(
    tx_hex: String,
    prevouts: Vec<EnclavePrevout>,
    my_scripts: Vec<String>,
) -> Result<EnclaveSpendEffects> {
    let tx = parse_openamp_tx(&tx_hex)?;
    let txouts = enclave_prevouts_to_txouts(&prevouts)?;
    let mine: std::collections::BTreeSet<String> =
        my_scripts.iter().map(|s| s.trim().to_lowercase()).collect();

    let mut inputs = Vec::with_capacity(tx.input.len());
    let mut my_inputs_spent = Vec::new();
    for (i, txin) in tx.input.iter().enumerate() {
        let (asset, value, is_mine) = match txouts.get(i) {
            Some(o) => {
                let asset = match o.asset {
                    confidential::Asset::Explicit(a) => Some(a.to_string()),
                    _ => None,
                };
                let value = match o.value {
                    confidential::Value::Explicit(v) => Some(v),
                    _ => None,
                };
                let spk = tohex(o.script_pubkey.as_bytes());
                (asset, value, mine.contains(&spk))
            }
            None => (None, None, false),
        };
        if is_mine {
            my_inputs_spent.push(i as u32);
        }
        inputs.push(EnclaveDecodedInput {
            index: i as u32,
            txid: txin.previous_output.txid.to_string(),
            vout: txin.previous_output.vout,
            asset,
            value,
            mine: is_mine,
        });
    }

    let mut outputs = Vec::with_capacity(tx.output.len());
    let mut any_confidential = false;
    for (i, o) in tx.output.iter().enumerate() {
        let asset = match o.asset {
            confidential::Asset::Explicit(a) => Some(a.to_string()),
            _ => {
                any_confidential = true;
                None
            }
        };
        let value = match o.value {
            confidential::Value::Explicit(v) => Some(v),
            _ => {
                any_confidential = true;
                None
            }
        };
        let spk = tohex(o.script_pubkey.as_bytes());
        outputs.push(EnclaveDecodedOutput {
            index: i as u32,
            asset,
            value,
            script: spk.clone(),
            is_fee: o.is_fee(),
            mine: mine.contains(&spk),
        });
    }

    Ok(EnclaveSpendEffects {
        txid: tx.txid().to_string(),
        inputs,
        outputs,
        my_inputs_spent,
        any_confidential,
    })
}

#[cfg(test)]
mod covenant_byte_order_tests {
    use super::*;

    const USDX: &str = "2a515539da5e6a60caa7766ecd65bac0c10d15717ddd2088844ba58f4d04b9de";
    const EURX: &str = "e39685e718516156679088d9400d11a1eb82bf7cc27c5b9f5a614b8c91246d13";

    fn order(a: &str, b: &str) -> covd::DeriveOrder {
        covd::DeriveOrder {
            asset_a: a.into(),
            asset_b: b.into(),
            rate_num: 1,
            rate_den: 1,
            min_lot: 1,
            maker_prog: "11".repeat(32),
            maker_ver: 1,
            expiry_locktime: 400,
            maker_x: "22".repeat(32),
            internal_key: None,
        }
    }

    #[test]
    fn reversal_is_the_relays_internal_order() {
        // The relay's terms for a USDX covenant name it deb9…512a.
        assert_eq!(rev_hex(USDX), "deb9044d8fa54b848820dd7d71150dc1c0ba65cd6e76a7ca606a5eda3955512a");
        assert_eq!(rev_hex(&rev_hex(EURX)), EURX);
    }

    #[test]
    fn terms_in_internal_order_give_display_ids() {
        let o = order(&rev_hex(USDX), &rev_hex(EURX));
        assert_eq!(covenant_display_ids(&o, USDX, "terms").unwrap(), (USDX.to_string(), EURX.to_string()));
    }

    #[test]
    fn a_display_derived_covenant_still_reads() {
        let o = order(USDX, EURX);
        assert_eq!(covenant_display_ids(&o, USDX, "prepared").unwrap(), (USDX.to_string(), EURX.to_string()));
    }

    #[test]
    fn a_coin_of_another_asset_is_refused() {
        let o = order(&rev_hex(USDX), &rev_hex(EURX));
        let e = covenant_display_ids(&o, EURX, "terms").unwrap_err().to_string();
        assert!(e.contains("is not the terms asset_a"), "{e}");
    }

    #[test]
    fn a_prepared_offer_derives_and_posts_internal_ids() {
        let m = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about";
        let p = covenant_prepare_offer(m.into(), USDX.into(), 1_000, EURX.into(), 900, 100, 0, 0).unwrap();
        let pj: serde_json::Value = serde_json::from_str(&p.prepared_json).unwrap();
        assert_eq!(pj["ids_internal"], true);
        assert_eq!(pj["sell_asset"], USDX);
        // The covenant address is one the wallet's own send builder accepts.
        assert!(p.covenant_address.starts_with("tb1p"), "{}", p.covenant_address);
        validate_address(p.covenant_address.clone()).unwrap();
        // The address the wallet funds is the taptree of the reversed ids.
        let mut o = order_from_terms(&pj).unwrap();
        o.asset_a = rev_hex(&o.asset_a);
        o.asset_b = rev_hex(&o.asset_b);
        let tap = covd::derive_taptree(&o).unwrap();
        assert_eq!(tohex(&tap.script_pubkey), p.covenant_spk_hex);
        // The posted terms carry the same ids the leaf baked.
        let offer: serde_json::Value =
            serde_json::from_str(&covenant_finalize_offer(m.into(), p.prepared_json.clone(), "00".repeat(32), 0).unwrap())
                .unwrap();
        assert_eq!(offer["covenant"]["asset_a"], rev_hex(USDX));
        assert_eq!(offer["covenant"]["asset_b"], rev_hex(EURX));
        assert_eq!(offer["pair"]["base_asset"], USDX);
    }
}

#[cfg(test)]
mod swap_lock_tests {
    //! ambra#291: the wallet's own swap locks are final (nLockTime 0, every input's nSequence at
    //! least 0xfffffffe), built offline on a wallet holding coins no block has taken yet.
    use super::*;
    use lwk_wollet::elements::hashes::Hash;
    use lwk_wollet::elements::{confidential, LockTime, OutPoint, Script, Sequence, Transaction, TxIn, TxOut, TxOutWitness};

    const WORDS: &str = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about";
    const COIN: u64 = 6_000_000;

    fn policy() -> AssetId {
        *crate::sequentia_testnet().policy_asset()
    }

    /// A transaction spending `from` (each with `sequence`) into explicit policy-asset outputs.
    fn tx_of(from: &[(OutPoint, Sequence)], outs: Vec<(u64, Script)>, lock_time: LockTime) -> Transaction {
        Transaction {
            version: 2,
            lock_time,
            input: from
                .iter()
                .map(|(o, s)| TxIn { previous_output: *o, sequence: *s, ..Default::default() })
                .collect(),
            output: outs
                .into_iter()
                .map(|(value, spk)| TxOut {
                    asset: confidential::Asset::Explicit(policy()),
                    value: confidential::Value::Explicit(value),
                    nonce: confidential::Nonce::Null,
                    script_pubkey: spk,
                    witness: TxOutWitness::default(),
                })
                .collect(),
        }
    }

    /// The wallet as the app builds it, holding `coins` explicit tSEQ coins of [`COIN`] each at its
    /// first address, each in its own transaction no block has taken yet.
    fn wallet_with_coins(coins: u32) -> lwk_wollet::Wollet {
        wallet_of(WORDS, coins)
    }

    /// [`wallet_with_coins`] for the phrase `words`.
    fn wallet_of(words: &str, coins: u32) -> lwk_wollet::Wollet {
        let descriptor = crate::descriptor_from_mnemonic(words).unwrap();
        let mut w = checked_wollet(words, &descriptor).unwrap();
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
        for vout in 0..coins {
            let from = OutPoint::new(lwk_wollet::elements::Txid::all_zeros(), 100 + vout);
            let funding = tx_of(&[(from, Sequence::MAX)], vec![(COIN, first.clone())], LockTime::ZERO);
            w.apply_transaction(funding).unwrap();
        }
        w
    }

    /// A reverse swap's asset HTLC address, the lock the wallet funds for the other side to claim.
    fn htlc_address() -> String {
        let maker = "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798".to_string();
        xchain_seq_htlc_reverse(WORDS.to_string(), "11".repeat(32), maker, 200_000).unwrap().p2sh_address
    }

    fn lock_to(atoms: u64) -> Vec<Recipient> {
        vec![Recipient { address: htlc_address(), asset_id: policy().to_string(), satoshi: atoms }]
    }

    fn fee() -> FeeAsset {
        FeeAsset { asset_id: policy().to_string(), rate: 100_000_000 }
    }

    fn unsigned(pset: &str) -> Transaction {
        PartiallySignedTransaction::from_str(pset).unwrap().extract_tx().unwrap()
    }

    fn assert_final(tx: &Transaction) {
        assert_eq!(tx.lock_time.to_consensus_u32(), 0, "a swap lock carries no locktime");
        assert!(!tx.input.is_empty());
        for (i, input) in tx.input.iter().enumerate() {
            let s = input.sequence.to_consensus_u32();
            assert!(s >= 0xffff_fffe, "input {i} of a swap lock signals replacement: {s:#010x}");
        }
        assert_eq!(lock_not_final(tx), None);
    }

    #[test]
    fn a_swap_lock_is_final_where_a_send_signals_replacement() {
        let w = wallet_with_coins(1);
        let lock = unsigned(&swap_lock_on(&w, &lock_to(1_000_000), None, Some(&fee())).unwrap());
        assert_eq!(lock.input.len(), 1);
        assert_final(&lock);
        // The output the other side claims is there, in the clear.
        let htlc = Address::parse_with_params(&htlc_address(), crate::sequentia_testnet().address_params())
            .unwrap()
            .script_pubkey();
        assert!(lock.output.iter().any(|o| o.script_pubkey == htlc && o.value.explicit() == Some(1_000_000)));

        // The same payment as an ordinary send still signals replacement (SWK's default), so the
        // check above tells the two builds apart.
        let send = unsigned(&send_on(&w, &lock_to(1_000_000), None, Some(&fee()), true).unwrap());
        assert!(send.input.iter().all(|i| i.sequence == Sequence::ENABLE_RBF_NO_LOCKTIME));
        assert!(lock_not_final(&send).unwrap().contains("signals replacement"));
    }

    #[test]
    fn a_swap_lock_spending_several_coins_is_final_on_every_input() {
        let w = wallet_with_coins(3);
        // More than any one coin holds, so the lock spends at least two.
        let lock = unsigned(&swap_lock_on(&w, &lock_to(COIN + COIN / 2), None, Some(&fee())).unwrap());
        assert!(lock.input.len() >= 2, "{} inputs", lock.input.len());
        assert_final(&lock);
        // And with the builder's default fee (no fee asset given).
        let lock = unsigned(&swap_lock_on(&w, &lock_to(COIN + COIN / 2), None, None).unwrap());
        assert!(lock.input.len() >= 2);
        assert_final(&lock);
    }

    #[test]
    fn a_lock_is_final_only_with_no_locktime_and_no_replaceable_input() {
        let o = |v| OutPoint::new(lwk_wollet::elements::Txid::all_zeros(), v);
        let out = || vec![(1_000, Script::new())];
        let final_seqs = [Sequence(0xffff_fffe), Sequence::MAX];
        assert_eq!(lock_not_final(&tx_of(&[(o(0), final_seqs[0]), (o(1), final_seqs[1])], out(), LockTime::ZERO)), None);
        for s in [Sequence(0xffff_fffd), Sequence(0), Sequence(0x8000_0000), Sequence(0xffff_fff0)] {
            let why = lock_not_final(&tx_of(&[(o(0), Sequence::MAX), (o(1), s)], out(), LockTime::ZERO)).unwrap();
            assert!(why.contains("input 1 signals replacement"), "{why}");
        }
        for lt in [1u32, 200_000, 500_000_000] {
            let why = lock_not_final(&tx_of(&[(o(0), Sequence::MAX)], out(), LockTime::from_consensus(lt))).unwrap();
            assert!(why.contains("locktime"), "{why}");
        }
        assert!(lock_not_final(&tx_of(&[], out(), LockTime::ZERO)).unwrap().contains("no inputs"));
    }

    #[test]
    fn a_final_lock_is_refused_a_replacement_where_a_send_is_not() {
        let mut w = wallet_with_coins(2);
        let lock = unsigned(&swap_lock_on(&w, &lock_to(1_000_000), None, Some(&fee())).unwrap());
        w.apply_transaction(lock.clone()).unwrap();
        let send = unsigned(&send_on(&w, &lock_to(1_000_000), None, Some(&fee()), true).unwrap());
        w.apply_transaction(send.clone()).unwrap();
        // The lock cannot be replaced at a node, so a bump or rewrite of it is refused with words
        // that say why and point at the child that still speeds it up.
        let e = refuse_final(&w, &lock.txid()).unwrap_err().to_string();
        assert!(e.contains("sent final") && e.contains("child payment"), "{e}");
        // An ordinary send signals replacement and may still be bumped; a transaction the wallet
        // does not hold is left to the builder.
        refuse_final(&w, &send.txid()).unwrap();
        refuse_final(&w, &Txid::all_zeros()).unwrap();
    }

    /// The phrase of the wallet only [`a_signed_finalized_swap_lock_is_final_as_broadcast`] keeps in
    /// the shared wallet cache, so no other test's wallet is touched.
    const KEPT_WORDS: &str = "letter advice cage absurd amount doctor acoustic avoid letter advice cage above";

    /// An explorer no test reaches: a scan against it fails at once.
    const AWAY: &str = "http://127.0.0.1:9";

    /// The whole path the app takes for its own lock: `build_swap_lock_tx` (on the wallet it keeps,
    /// seeded with coins and marked just scanned, so the away explorer is never asked), `sign_pset`,
    /// then the finalization `finalize_and_broadcast` runs before it broadcasts. The transaction it
    /// would broadcast is final: nLockTime 0 and every input's nSequence at least 0xfffffffe.
    #[test]
    fn a_signed_finalized_swap_lock_is_final_as_broadcast() {
        let descriptor = crate::descriptor_from_mnemonic(KEPT_WORDS).unwrap();
        wollet_cache()
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(descriptor.clone(), wallet_of(KEPT_WORDS, 3));
        // One coin; several coins; and with the builder's default fee (no fee asset given).
        for (atoms, with_fee_asset) in [(1_000_000, true), (COIN + COIN / 2, true), (COIN + COIN / 2, false)] {
            mark_scanned(&descriptor);
            let pset = build_swap_lock_tx(KEPT_WORDS.into(), AWAY.into(), lock_to(atoms), None, with_fee_asset.then(fee))
                .unwrap_or_else(|e| panic!("build {atoms}: {e}"));
            assert!(is_swap_lock(&PartiallySignedTransaction::from_str(&pset).unwrap()));
            let signed = sign_pset(KEPT_WORDS.into(), pset.clone()).unwrap();
            assert_ne!(signed, pset, "the signer signed the lock");
            assert!(is_swap_lock(&PartiallySignedTransaction::from_str(&signed).unwrap()), "the mark survives signing");

            let tx = finalize_signed(KEPT_WORDS, &signed).unwrap_or_else(|e| panic!("finalize {atoms}: {e}"));
            assert_eq!(tx.lock_time.to_consensus_u32(), 0, "the broadcast lock carries no locktime");
            assert!(!tx.input.is_empty());
            if atoms > COIN {
                assert!(tx.input.len() >= 2, "{} inputs", tx.input.len());
            }
            for (i, input) in tx.input.iter().enumerate() {
                let s = input.sequence.to_consensus_u32();
                assert!(s >= 0xffff_fffe, "input {i} of the broadcast lock signals replacement: {s:#010x}");
                assert!(!input.witness.script_witness.is_empty(), "input {i} is signed and finalized");
            }
            assert_final(&tx);
            // Signing and finalizing changed no nSequence and no nLockTime: the txid commits to both.
            assert_eq!(tx.txid(), unsigned(&pset).txid());
            // The output the other side claims is there.
            let htlc = Address::parse_with_params(&htlc_address(), crate::sequentia_testnet().address_params())
                .unwrap()
                .script_pubkey();
            assert!(tx.output.iter().any(|o| o.script_pubkey == htlc && o.value.explicit() == Some(atoms)));
        }
        forget_scan(&descriptor);
        wollet_cache().lock().unwrap_or_else(|e| e.into_inner()).remove(&descriptor);
    }

    /// The finalization before broadcast checks a swap lock again: one that is not final is refused
    /// before anything is sent, whatever built it. An ordinary send (unmarked) finalizes as before.
    #[test]
    fn finalization_refuses_a_swap_lock_that_is_not_final_and_leaves_a_send_alone() {
        let w = wallet_with_coins(1);
        let send = send_on(&w, &lock_to(1_000_000), None, Some(&fee()), true).unwrap();
        assert!(!is_swap_lock(&PartiallySignedTransaction::from_str(&send).unwrap()));
        let tx = finalize_signed(WORDS, &sign_pset(WORDS.into(), send.clone()).unwrap()).unwrap();
        assert!(lock_not_final(&tx).unwrap().contains("signals replacement"), "a send still signals replacement");

        // The same replaceable send, marked as a swap lock.
        let mut p = PartiallySignedTransaction::from_str(&send).unwrap();
        mark_swap_lock(&mut p);
        let signed = sign_pset(WORDS.into(), p.to_string()).unwrap();
        let e = finalize_signed(WORDS, &signed).unwrap_err().to_string();
        assert!(e.contains("not final") && e.contains("signals replacement") && e.contains("not sent"), "{e}");
        // finalize_and_broadcast refuses it before the explorer is asked (it is away: an attempt to
        // broadcast would fail with other words).
        let e = finalize_and_broadcast(WORDS.into(), AWAY.into(), signed).unwrap_err().to_string();
        assert!(e.contains("not final") && e.contains("not sent"), "{e}");

        // A final lock given a locktime after it was built, still marked.
        let mut p =
            PartiallySignedTransaction::from_str(&swap_lock_on(&w, &lock_to(1_000_000), None, Some(&fee())).unwrap())
                .unwrap();
        assert!(is_swap_lock(&p));
        p.global.tx_data.fallback_locktime = Some(LockTime::from_consensus(200_000));
        let signed = sign_pset(WORDS.into(), p.to_string()).unwrap();
        let e = finalize_signed(WORDS, &signed).unwrap_err().to_string();
        assert!(e.contains("locktime (200000)") && e.contains("not sent"), "{e}");
    }

    #[test]
    fn a_swap_lock_with_no_recipient_or_nothing_to_lock_is_refused_before_any_scan() {
        // Refused before the wallet is synced, so the unreachable explorer is never asked.
        let e = build_swap_lock_tx(WORDS.into(), "http://127.0.0.1:9".into(), vec![], None, None).unwrap_err();
        assert!(e.to_string().contains("recipient"), "{e}");
        let e = build_swap_lock_tx(WORDS.into(), "http://127.0.0.1:9".into(), lock_to(0), None, None).unwrap_err();
        assert!(e.to_string().contains("greater than zero"), "{e}");
    }
}

#[cfg(test)]
mod order_note_tests {
    //! The funding of a resting order carries its note, and the note alone rebuilds the order
    //! (sequentia-web-wallet #717: the same format, so either wallet restores the other's).
    use super::*;
    use lwk_wollet::elements::hashes::Hash;
    use lwk_wollet::elements::{confidential, OutPoint, Script, Transaction, TxIn, TxOut, TxOutWitness};
    use std::collections::HashSet;

    const WORDS: &str = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about";
    const OTHER: &str = "exist carry drive collect lend cereal occur much tiger just involve mean";

    /// 32 bytes k, k+1, … as display hex: no id reads the same in both byte orders.
    fn ids(k: u8) -> String {
        (0..32u8).map(|i| format!("{:02x}", k.wrapping_add(i))).collect()
    }
    fn sell() -> String {
        ids(0x10)
    }
    fn buy() -> String {
        ids(0x80)
    }
    fn fee() -> String {
        ids(0x40)
    }
    fn asset(display: &str) -> AssetId {
        AssetId::from_str(display).unwrap()
    }
    fn signer() -> SwSigner {
        SwSigner::new(WORDS, false).unwrap()
    }
    fn key_of(words: &str) -> [u8; 32] {
        order_note::note_key(&SwSigner::new(words, false).unwrap()).unwrap()
    }

    fn txout(asset: AssetId, value: u64, spk: Script) -> TxOut {
        TxOut {
            asset: confidential::Asset::Explicit(asset),
            value: confidential::Value::Explicit(value),
            nonce: confidential::Nonce::Null,
            script_pubkey: spk,
            witness: TxOutWitness::default(),
        }
    }

    fn tx(salt: u8, outs: Vec<TxOut>) -> Transaction {
        Transaction {
            version: 2,
            lock_time: lwk_wollet::elements::LockTime::ZERO,
            input: vec![TxIn {
                previous_output: OutPoint::new(Txid::from_byte_array([salt; 32]), 0),
                ..Default::default()
            }],
            output: outs,
        }
    }

    /// The wallet of WORDS as the app builds it, holding one explicit coin of each asset.
    fn wallet_holding(coins: &[(AssetId, u64)]) -> lwk_wollet::Wollet {
        let descriptor = crate::descriptor_from_mnemonic(WORDS).unwrap();
        let mut w = checked_wollet(WORDS, &descriptor).unwrap();
        let mut scripts = vec![];
        for i in 0..4 {
            let n = lwk_wollet::bitcoin::bip32::ChildNumber::from_normal_idx(i).unwrap();
            scripts.push((Chain::External, n, w.address(Some(i)).unwrap().address().script_pubkey(), None));
            scripts.push((Chain::Internal, n, w.change(Some(i)).unwrap().address().script_pubkey(), None));
        }
        w.apply_update(lwk_wollet::Update {
            version: 4,
            wollet_status: w.status(),
            new_txs: lwk_wollet::DownloadTxResult::default(),
            txid_height_new: vec![],
            txid_height_delete: vec![],
            timestamps: vec![],
            scripts_with_blinding_pubkey: scripts,
            tip: lwk_wollet::elements::BlockHeader {
                version: 0,
                prev_blockhash: lwk_wollet::elements::BlockHash::all_zeros(),
                merkle_root: lwk_wollet::elements::TxMerkleNode::all_zeros(),
                time: 0,
                height: 100,
                ext: lwk_wollet::elements::BlockExtData::default(),
                bitcoin_anchor: Some((0, lwk_wollet::elements::BlockHash::all_zeros())),
                pos_witness: Default::default(),
            },
            unspent: vec![],
            last_unused: lwk_wollet::clients::LastUnused::default(),
        })
        .unwrap();
        for (i, (a, v)) in coins.iter().enumerate() {
            let spk = w.address(Some(i as u32)).unwrap().address().script_pubkey();
            w.apply_transaction(tx(i as u8 + 1, vec![txout(*a, *v, spk)])).unwrap();
        }
        w
    }

    fn prepared(sell_atoms: u64, buy_atoms: u64, maker_index: u32) -> CovenantPrepared {
        covenant_prepare_offer(WORDS.into(), sell(), sell_atoms, buy(), buy_atoms, 100, 0, maker_index).unwrap()
    }

    fn outputs(pset: &str) -> Vec<lwk_wollet::elements::pset::Output> {
        PartiallySignedTransaction::from_str(pset).unwrap().outputs().to_vec()
    }

    fn the_note(pset: &str) -> Vec<u8> {
        let notes: Vec<Vec<u8>> = outputs(pset)
            .iter()
            .filter_map(|o| order_note::note_of_script(o.script_pubkey.as_bytes()).map(|n| n.to_vec()))
            .collect();
        assert_eq!(notes.len(), 1, "one note");
        notes[0].clone()
    }

    #[test]
    fn a_prepared_order_names_its_maker_key() {
        let p = prepared(1_000_000, 900, 7);
        let pj: serde_json::Value = serde_json::from_str(&p.prepared_json).unwrap();
        assert_eq!(pj["maker_index"], 7);
        assert_eq!(pj["ids_internal"], true);
        // The recipe is the one Reclaim derives the refund from: it derives the funded script.
        let mut o = order_from_terms(&pj).unwrap();
        o.asset_a = rev_hex(&o.asset_a);
        o.asset_b = rev_hex(&o.asset_b);
        covd::verify_against_spk(&o, &hexbytes(&p.covenant_spk_hex).unwrap(), false).unwrap();
    }

    #[test]
    fn a_funding_carries_the_note_in_the_fee_asset() {
        let w = wallet_holding(&[(asset(&sell()), 5_000_000), (asset(&fee()), 10_000_000)]);
        let p = prepared(1_000_000, 900, 7);
        let s = signer();
        let f = funding_of(&s, &p.prepared_json).unwrap();
        let note = order_note::seal_note(&key_of(WORDS), &f.terms).unwrap();
        let fa = FeeAsset { asset_id: fee(), rate: 100_000_000 };
        let pset = build_funding_on(&w, &f, &note, None, Some(&fa)).unwrap();
        let outs = outputs(&pset);
        let spk = hexbytes(&p.covenant_spk_hex).unwrap();
        // The covenant output: the amount locked, explicit, in the asset locked.
        let cov: Vec<_> = outs.iter().filter(|o| o.script_pubkey.as_bytes() == spk.as_slice()).collect();
        assert_eq!(cov.len(), 1);
        assert_eq!(cov[0].amount, Some(1_000_000));
        assert_eq!(cov[0].asset, Some(asset(&sell())));
        assert!(cov[0].blinding_key.is_none());
        // The note: OP_RETURN and a push of 59 bytes, value 0, in the fee asset.
        let data: Vec<_> = outs.iter().filter(|o| o.script_pubkey.as_bytes().first() == Some(&0x6a)).collect();
        assert_eq!(data.len(), 1, "one data output");
        assert_eq!(data[0].script_pubkey.len(), 61);
        assert_eq!(&data[0].script_pubkey.as_bytes()[..2], &[0x6a, 0x3b]);
        assert_eq!(data[0].amount, Some(0));
        assert_eq!(data[0].asset, Some(asset(&fee())));
        assert_eq!(the_note(&pset), note.to_vec());
        // The fee is paid in the fee asset: the policy asset is not touched.
        let policy = *crate::sequentia_testnet().policy_asset();
        assert!(outs.iter().all(|o| o.asset != Some(policy)));
        // It opens with the phrase's key to the order's terms, and those derive the covenant.
        let terms = order_note::open_note(&key_of(WORDS), &note).unwrap();
        assert_eq!(
            terms,
            order_note::NoteTerms { receive: buy(), recv_atoms: 900, expiry: p.expiry_locktime, maker_index: 7, ids_internal: true }
        );
        let (program, _, x) = maker_payout_of(&s, 7).unwrap();
        let maker = order_note::MakerKey { program, x };
        assert_eq!(
            order_note::terms_derive(&sell(), 1_000_000, &terms, &maker, &spk),
            Some(order_note::DerivedMatch { ids_internal: true, legacy: false })
        );
        // Another phrase's key opens it to nothing that derives it.
        let theirs = order_note::open_note(&key_of(OTHER), &note);
        assert!(theirs.is_none_or(|t| order_note::terms_derive(&sell(), 1_000_000, &t, &maker, &spk).is_none()));
    }

    /// ambra#291: a resting order's funding is final and marked, so finalization enforces it, and
    /// the signed, finalized transaction still carries the 59-byte note.
    #[test]
    fn a_funding_is_final_marked_and_still_carries_its_note_through_finalization() {
        let w = wallet_holding(&[(asset(&sell()), 5_000_000), (asset(&fee()), 10_000_000)]);
        let p = prepared(1_000_000, 900, 7);
        let f = funding_of(&signer(), &p.prepared_json).unwrap();
        let note = order_note::seal_note(&key_of(WORDS), &f.terms).unwrap();
        let fa = FeeAsset { asset_id: fee(), rate: 100_000_000 };
        let pset = build_funding_on(&w, &f, &note, None, Some(&fa)).unwrap();
        assert!(is_swap_lock(&PartiallySignedTransaction::from_str(&pset).unwrap()), "marked as a swap lock");
        let signed = sign_pset(WORDS.into(), pset.clone()).unwrap();
        let tx = finalize_signed(WORDS, &signed).unwrap();
        assert_eq!(tx.lock_time.to_consensus_u32(), 0);
        assert!(!tx.input.is_empty());
        assert!(tx.input.iter().all(|i| i.sequence.to_consensus_u32() >= 0xffff_fffe));
        let notes: Vec<_> = tx
            .output
            .iter()
            .filter(|o| o.script_pubkey.as_bytes().first() == Some(&0x6a))
            .collect();
        assert_eq!(notes.len(), 1);
        assert_eq!(notes[0].script_pubkey.len(), 61);
        assert_eq!(order_note::note_of_script(notes[0].script_pubkey.as_bytes()).unwrap().to_vec(), note.to_vec());
        // Given a locktime after it was built, the marked funding is refused at finalization.
        let mut q = PartiallySignedTransaction::from_str(&pset).unwrap();
        q.global.tx_data.fallback_locktime = Some(lwk_wollet::elements::LockTime::from_consensus(200_000));
        let signed = sign_pset(WORDS.into(), q.to_string()).unwrap();
        let e = finalize_signed(WORDS, &signed).unwrap_err().to_string();
        assert!(e.contains("locktime (200000)") && e.contains("not sent"), "{e}");
    }

    #[test]
    fn with_no_fee_asset_the_note_is_in_the_policy_asset() {
        let policy = *crate::sequentia_testnet().policy_asset();
        let w = wallet_holding(&[(asset(&sell()), 5_000_000), (policy, 10_000_000)]);
        let p = prepared(1_000_000, 900, 7);
        let f = funding_of(&signer(), &p.prepared_json).unwrap();
        let note = order_note::seal_note(&key_of(WORDS), &f.terms).unwrap();
        let pset = build_funding_on(&w, &f, &note, None, None).unwrap();
        let data: Vec<_> = outputs(&pset).into_iter().filter(|o| order_note::note_of_script(o.script_pubkey.as_bytes()).is_some()).collect();
        assert_eq!(data.len(), 1);
        assert_eq!(data[0].asset, Some(policy));
        // In the asset locked, when that pays the fee: no other asset is moved.
        let fa = FeeAsset { asset_id: sell(), rate: 100_000_000 };
        let pset = build_funding_on(&w, &f, &note, None, Some(&fa)).unwrap();
        let outs = outputs(&pset);
        assert!(outs.iter().all(|o| o.asset == Some(asset(&sell()))));
        assert_eq!(the_note(&pset), note.to_vec());
    }

    #[test]
    fn a_funding_is_refused_when_its_note_would_not_rebuild_the_order() {
        let s = signer();
        // A maker key index the note cannot carry.
        let big = prepared(1_000_000, 900, 70_000);
        let e = funding_of(&s, &big.prepared_json).err().unwrap().to_string();
        assert!(e.contains("do not fit its note"), "{e}");
        // A recipe without its maker key index (written before the note).
        let mut old: serde_json::Value = serde_json::from_str(&prepared(1_000_000, 900, 7).prepared_json).unwrap();
        old.as_object_mut().unwrap().remove("maker_index");
        let e = funding_of(&s, &old.to_string()).err().unwrap().to_string();
        assert!(e.contains("no maker key index"), "{e}");
        // Terms that derive another script: another amount asked, another key, another lock.
        for (k, v) in [("buy_atoms", serde_json::json!("901")), ("maker_index", serde_json::json!(8)), ("expiry_locktime", serde_json::json!(101))] {
            let mut pj: serde_json::Value = serde_json::from_str(&prepared(1_000_000, 900, 7).prepared_json).unwrap();
            pj[k] = v;
            let e = funding_of(&s, &pj.to_string()).err().unwrap().to_string();
            assert!(e.contains("would not derive its covenant"), "{k}: {e}");
        }
        // A built funding that does not carry the note is refused at the check.
        let p = prepared(1_000_000, 900, 7);
        let f = funding_of(&s, &p.prepared_json).unwrap();
        let w = wallet_holding(&[(asset(&sell()), 5_000_000), (asset(&fee()), 10_000_000)]);
        let fa = FeeAsset { asset_id: fee(), rate: 100_000_000 };
        let note = order_note::seal_note(&key_of(WORDS), &f.terms).unwrap();
        let pset = build_funding_on(&w, &f, &note, None, Some(&fa)).unwrap();
        let other_note = order_note::seal_note(&key_of(WORDS), &f.terms).unwrap();
        let e = check_funding(&pset, &f, &other_note, asset(&fee())).err().unwrap().to_string();
        assert!(e.contains("does not carry the order's note"), "{e}");
        let e = check_funding(&pset, &f, &note, asset(&sell())).err().unwrap().to_string();
        assert!(e.contains("does not carry the order's note"), "{e}");
        let wrong = Funding { sell_atoms: 999_999, ..funding_of(&s, &p.prepared_json).unwrap() };
        let e = check_funding(&pset, &wrong, &note, asset(&fee())).err().unwrap().to_string();
        assert!(e.contains("does not pay the covenant"), "{e}");
    }

    #[test]
    fn a_restore_rebuilds_the_order_from_its_funding_alone() {
        let mut w = wallet_holding(&[(asset(&sell()), 5_000_000), (asset(&fee()), 10_000_000)]);
        let p = prepared(1_000_000, 900, 7);
        let s = signer();
        let f = funding_of(&s, &p.prepared_json).unwrap();
        let key = key_of(WORDS);
        let note = order_note::seal_note(&key, &f.terms).unwrap();
        let fa = FeeAsset { asset_id: fee(), rate: 100_000_000 };
        let pset = build_funding_on(&w, &f, &note, None, Some(&fa)).unwrap();
        let funding = PartiallySignedTransaction::from_str(&pset).unwrap().extract_tx().unwrap();
        let vout = funding.output.iter().position(|o| tohex(o.script_pubkey.as_bytes()) == p.covenant_spk_hex).unwrap();
        w.apply_transaction(funding.clone()).unwrap();

        // The phone is lost: only the phrase and the chain are left.
        let found = notes_in(&s, &key, &w.transactions().unwrap(), &HashSet::new());
        assert_eq!(found.len(), 1);
        let r = note_order(&s, found[0].clone()).unwrap();
        assert_eq!(r.fund_txid, funding.txid().to_string());
        assert_eq!(r.fund_vout, vout as u32);
        assert_eq!((r.pay.as_str(), r.receive.as_str()), (sell().as_str(), buy().as_str()));
        assert_eq!((r.sell_atoms.as_str(), r.recv_atoms.as_str()), ("1000000", "900"));
        assert_eq!(r.maker_index, 7);
        assert_eq!(r.expiry_locktime, p.expiry_locktime);
        assert_eq!(r.covenant_spk_hex, p.covenant_spk_hex);
        // The very recipe the order was placed with: Reclaim rebuilds the refund from it.
        assert_eq!(r.prepared_json, p.prepared_json);
        let pj: serde_json::Value = serde_json::from_str(&r.prepared_json).unwrap();
        let mut o = order_from_terms(&pj).unwrap();
        o.asset_a = rev_hex(&o.asset_a);
        o.asset_b = rev_hex(&o.asset_b);
        let tap = covd::verify_against_spk(&o, &hexbytes(&r.covenant_spk_hex).unwrap(), false).unwrap();
        assert_eq!(
            tap.refund_leaf,
            covd::build_refund_leaf(p.expiry_locktime, &maker_payout_of(&s, 7).unwrap().2).unwrap()
        );
        assert_eq!(covenant_display_ids(&o, &sell(), "prepared").unwrap(), (sell(), buy()));
        // An order the records hold is not rebuilt again.
        assert!(notes_in(&s, &key, &w.transactions().unwrap(), &HashSet::from([p.covenant_spk_hex.clone()])).is_empty());
        // Another phrase finds nothing in this wallet's notes.
        let other = SwSigner::new(OTHER, false).unwrap();
        assert!(notes_in(&other, &key_of(OTHER), &w.transactions().unwrap(), &HashSet::new()).is_empty());
    }

    /// The order of `terms` beside a coin of `sell` atoms of the sold asset, as the wallet places it.
    fn spk_of(sell_atoms: u64, recv: u64, maker_index: u32, expiry: u32, ids_internal: bool) -> Script {
        let p = prepare_with(&signer(), &sell(), sell_atoms, &buy(), recv, expiry, maker_index, ids_internal, false).unwrap();
        Script::from(hexbytes(&p.covenant_spk_hex).unwrap())
    }

    fn legacy_spk_of(sell_atoms: u64, recv: u64, maker_index: u32, expiry: u32, ids_internal: bool) -> Script {
        let p = prepare_with(&signer(), &sell(), sell_atoms, &buy(), recv, expiry, maker_index, ids_internal, true).unwrap();
        Script::from(hexbytes(&p.covenant_spk_hex).unwrap())
    }

    fn note_script_of(words: &str, terms: &order_note::NoteTerms) -> Script {
        Script::from(order_note::note_script(&order_note::seal_note(&key_of(words), terms).unwrap()))
    }

    #[test]
    fn only_a_note_that_derives_its_covenant_rebuilds_an_order() {
        // order-note.test.mjs's funding cases, with this wallet's maker keys.
        let s = signer();
        let key = key_of(WORDS);
        let (a, b) = (asset(&sell()), asset(&buy()));
        let t1 = order_note::NoteTerms { receive: buy(), recv_atoms: 9_000_000, expiry: 1_794_551_400, maker_index: 3, ids_internal: true };
        let t2 = order_note::NoteTerms { recv_atoms: 7_000, expiry: 1_794_551_460, maker_index: 4, ..t1.clone() };
        let p1 = spk_of(100_00000000, 9_000_000, 3, t1.expiry, true);
        let p2 = spk_of(5_00000000, 7_000, 4, t2.expiry, true);
        let elsewhere = spk_of(100_00000000, 9_000_001, 3, t1.expiry, true);
        let n1 = note_script_of(WORDS, &t1);
        let n2 = note_script_of(WORDS, &t2);
        let wrong = note_script_of(OTHER, &t1);
        let wpkh = |b: u8| Script::from([vec![0x00, 0x14], vec![b; 20]].concat());
        let f1 = tx(1, vec![txout(a, 5, wpkh(0x11)), txout(a, 100_00000000, p1.clone()), txout(b, 0, n1.clone())]);
        // A note of this wallet beside a taproot output its terms do not derive (someone's address).
        let f2 = tx(2, vec![txout(a, 100_00000000, elsewhere), txout(a, 0, n1.clone())]);
        // The order beside a note under another wallet's key.
        let f3 = tx(3, vec![txout(a, 100_00000000, p1.clone()), txout(a, 0, wrong)]);
        // No note.
        let f4 = tx(4, vec![txout(a, 5_00000000, p2.clone()), txout(a, 1, wpkh(0x22))]);
        let f5 = tx(5, vec![txout(a, 5_00000000, p2.clone()), txout(a, 0, n2)]);
        // The note's terms beside the right script but another amount locked: another order.
        let f6 = tx(6, vec![txout(a, 100_00000001, p1.clone()), txout(a, 0, n1.clone())]);
        // A confidential output at the script tells nothing: its asset and amount are not explicit.
        let mut blind = txout(a, 100_00000000, p1.clone());
        blind.value = confidential::Value::Null;
        let f7 = tx(7, vec![blind, txout(a, 0, n1.clone())]);
        let txs = [&f1, &f2, &f3, &f4, &f5, &f6, &f7];
        let maker_at = |i: u32| maker_payout_of(&s, i).ok().map(|(program, _, x)| order_note::MakerKey { program, x });
        let scan = |known: &HashSet<String>| {
            order_note::orders_from_notes(txs.iter().map(|t| (t.txid(), *t)), |n| order_note::open_note(&key, n), maker_at, known)
        };
        let found = scan(&HashSet::new());
        assert_eq!(found.iter().map(|o| o.fund_txid).collect::<Vec<_>>(), vec![f1.txid(), f5.txid()]);
        assert_eq!((found[0].fund_vout, found[0].sell_atoms, found[0].terms.clone()), (1, 100_00000000, t1.clone()));
        assert_eq!((found[1].fund_vout, found[1].sell_atoms, found[1].terms.clone()), (0, 5_00000000, t2.clone()));
        assert!(found.iter().all(|o| o.ids_internal && o.pay == sell()));
        // What the records hold is not rebuilt again.
        let known = HashSet::from([tohex(p1.as_bytes()), tohex(p2.as_bytes())]);
        assert!(scan(&known).is_empty());
        let known = HashSet::from([tohex(p2.as_bytes())]);
        assert_eq!(scan(&known).iter().map(|o| o.fund_txid).collect::<Vec<_>>(), vec![f1.txid()]);
    }

    #[test]
    fn an_order_of_the_older_byte_order_comes_back_in_it() {
        // Pre-issuance-guard covenants — both Gen 0 (display ids, height lock) and Gen 1
        // (internal ids, time lock) — must still rebuild from notes and stay refundable,
        // while refusing new funding and relay finalization.
        let s = signer();
        let key = key_of(WORDS);
        for (ids_internal, expiry, maker_index) in [(false, 4_321u32, 65_535u32), (true, 1_794_551_400u32, 12u32)] {
            let terms = order_note::NoteTerms { receive: buy(), recv_atoms: 123_456, expiry, maker_index, ids_internal };
            let spk = legacy_spk_of(777_777, 123_456, maker_index, expiry, ids_internal);
            for flag in [false, true] {
                let f = tx(9, vec![
                    txout(asset(&sell()), 777_777, spk.clone()),
                    txout(asset(&fee()), 0, note_script_of(WORDS, &order_note::NoteTerms { ids_internal: flag, ..terms.clone() })),
                ]);
                let maker_at = |i: u32| maker_payout_of(&s, i).ok().map(|(program, _, x)| order_note::MakerKey { program, x });
                let found = order_note::orders_from_notes([(f.txid(), &f)], |n| order_note::open_note(&key, n), maker_at, &HashSet::new());
                assert_eq!(found.len(), 1, "ids_internal={ids_internal} flag={flag}");
                assert_eq!(found[0].ids_internal, ids_internal);
                assert!(found[0].legacy, "pre-upgrade covenant must be marked legacy");
                let r = note_order(&s, found[0].clone()).unwrap();
                assert_eq!(r.covenant_spk_hex, tohex(spk.as_bytes()));
                let pj: serde_json::Value = serde_json::from_str(&r.prepared_json).unwrap();
                assert_eq!(pj["ids_internal"], ids_internal);
                assert_eq!(pj["legacy_fill_leaf"], true);
                assert_eq!(r.expiry_locktime, expiry);
                assert_eq!(r.maker_index, maker_index);
                // Reclaim verifies via verify_refund_against_spk, while taker verify_against_spk refuses it.
                let mut o = order_from_terms(&pj).unwrap();
                if ids_internal {
                    o.asset_a = rev_hex(&o.asset_a);
                    o.asset_b = rev_hex(&o.asset_b);
                }
                assert!(covd::verify_against_spk(&o, spk.as_bytes(), false).is_err());
                covd::verify_refund_against_spk(&o, spk.as_bytes(), false).unwrap();
                // New funding and relay finalization must refuse legacy recipes.
                assert!(funding_of(&s, &r.prepared_json).is_err());
                assert!(covenant_finalize_offer(WORDS.into(), r.prepared_json.clone(), "00".repeat(32), 0).is_err());
                // Even an older saved Gen 1 recipe lacking the legacy_fill_leaf marker must be rejected.
                if ids_internal {
                    let mut unmarked = pj.clone();
                    unmarked.as_object_mut().unwrap().remove("legacy_fill_leaf");
                    let unmarked_s = unmarked.to_string();
                    let f_err = funding_of(&s, &unmarked_s).err().expect("must reject legacy funding").to_string();
                    assert!(f_err.contains("would not derive its covenant"), "unexpected funding error: {f_err}");
                    let fin_err = covenant_finalize_offer(WORDS.into(), unmarked_s, "00".repeat(32), 0).unwrap_err().to_string();
                    assert!(fin_err.contains("refund only"), "unexpected finalize error: {fin_err}");
                    // Empty spk_hex must also fail closed.
                    let mut no_spk = unmarked;
                    no_spk["spk_hex"] = serde_json::json!("");
                    let spk_err = covenant_finalize_offer(WORDS.into(), no_spk.to_string(), "00".repeat(32), 0).unwrap_err().to_string();
                    assert!(spk_err.contains("missing spk_hex"), "unexpected empty-spk error: {spk_err}");
                }
            }
        }
    }
}

#[cfg(test)]
mod last_scan_tests {
    use super::*;
    use lwk_wollet::elements::hashes::Hash;
    use lwk_wollet::elements::{confidential, OutPoint, Script, Transaction, TxIn, TxOut, TxOutWitness};

    const WORDS: &str = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about";

    fn out(value: u64, spk: Script) -> TxOut {
        TxOut {
            asset: confidential::Asset::Explicit(*crate::sequentia_testnet().policy_asset()),
            value: confidential::Value::Explicit(value),
            nonce: confidential::Nonce::Null,
            script_pubkey: spk,
            witness: TxOutWitness::default(),
        }
    }

    fn tx(from: OutPoint, outs: Vec<TxOut>) -> Transaction {
        Transaction {
            version: 2,
            lock_time: lwk_wollet::elements::LockTime::ZERO,
            input: vec![TxIn { previous_output: from, ..Default::default() }],
            output: outs,
        }
    }

    /// The wallet as the app scans it, holding one payment of this key to the staking address that
    /// no block has taken yet, made from a coin another device spent (a step the review never saw).
    fn wallet_with_a_step() -> lwk_wollet::Wollet {
        let descriptor = crate::descriptor_from_mnemonic(WORDS).unwrap();
        let mut w = checked_wollet(WORDS, &descriptor).unwrap();
        // The wallet's first address, as a scan registers it.
        let first = w.address(Some(0)).unwrap().address().script_pubkey();
        let n = lwk_wollet::bitcoin::bip32::ChildNumber::from_normal_idx(0).unwrap();
        w.apply_update(lwk_wollet::Update {
            version: 4,
            wollet_status: w.status(),
            new_txs: lwk_wollet::DownloadTxResult::default(),
            txid_height_new: vec![],
            txid_height_delete: vec![],
            timestamps: vec![],
            scripts_with_blinding_pubkey: vec![(lwk_wollet::Chain::External, n, first, None)],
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
        let mine = w.address(Some(0)).unwrap().address().script_pubkey();
        let controller = crate::staking::public_bytes(&crate::staking::staker_secret(WORDS).unwrap());
        let key = lwk_wollet::sequentia_delegation::p2wpkh_script_pubkey(&controller);
        let funding = tx(OutPoint::new(lwk_wollet::elements::Txid::all_zeros(), 7), vec![out(10_000_000, mine)]);
        let payment = tx(OutPoint::new(funding.txid(), 0), vec![out(9_000_000, key), out(1_000, Script::new())]);
        w.apply_transaction(funding).unwrap();
        w.apply_transaction(payment).unwrap();
        w
    }

    fn plan(coin: bool) -> JoinPlan {
        JoinPlan {
            coin: coin.then(|| StakeCoin { txid: "11".repeat(32), vout: 0, value: 4_000_000_000_000 }),
            payment: if coin { 0 } else { 4_000_000_000_000 },
            payment_coins: if coin { vec![] } else { vec![format!("{}:0", "22".repeat(32))] },
            payment_fee: 0,
            payment_refused: None,
            family_coins: vec![],
            record: 4_000_000_000_000,
            create_fee: 1_000,
            rate: 100_000_000,
            thresholds: thresholds_at(&crate::staking::StakeFee::at_node_rate(100_000_000).unwrap()),
        }
    }

    #[test]
    fn the_scan_a_join_is_signed_from_is_the_one_checked() {
        let w = wallet_with_a_step();
        let controller = crate::staking::public_bytes(&crate::staking::staker_secret(WORDS).unwrap());
        let steps = steps_now(&w, &controller).unwrap();
        assert_eq!(steps.iter().map(|s| s.kind.as_str()).collect::<Vec<_>>(), vec!["payment"], "the step the review never saw");
        let fee = FeeAsset { asset_id: crate::sequentia_testnet().policy_asset().to_string(), rate: 100_000_000 };
        let refused = |r: Result<()>| r.unwrap_err().to_string().contains(crate::staking::STEP_CHANGED);
        // From a payment: refused on the scan the payment would be signed from, before anything is built.
        assert!(refused(payment_on(&w, "http://127.0.0.1:9", WORDS, &plan(false), &[], &controller, &fee, &[]).map(|_| ())));
        // From a coin at the staking key: the same.
        assert!(refused(coin_join_on(&w, "http://127.0.0.1:9", WORDS, &plan(true), &[])));
    }
}

#[cfg(test)]
mod fee_rate_tests {
    use super::policy_native_rate;

    #[test]
    fn a_policy_fee_is_valued_at_the_node_rate() {
        // At a rate of 1e8 an atom of the policy asset is worth a reference atom.
        assert_eq!(policy_native_rate(2000.0, 100_000_000), 2000.0);
        // The testnet feed rates tSEQ at 36,168,727: an atom is worth 0.3617 reference
        // atoms, so 2 reference atoms/vB take 5.53 tSEQ atoms/vB, and the fee keeps its
        // value: 5529.6 * 36168727 / 1e8 = 2000.
        let r = policy_native_rate(2000.0, 36_168_727);
        assert!((r - 5529.65).abs() < 0.1, "{r}");
        assert!(((r as f64) * 36_168_727f64 / 1e8 - 2000.0).abs() < 0.1);
    }
}

#[cfg(test)]
mod openamp_tests {
    use super::*;
    use lwk_wollet::bitcoin::secp256k1::{schnorr, Message, Secp256k1, XOnlyPublicKey};

    // Standard BIP39 test vector mnemonic.
    const MNEMONIC: &str =
        "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about";

    #[test]
    fn openamp_sign_verifies_under_pubkey() {
        let xonly_hex = openamp_xonly_pubkey(MNEMONIC.to_string()).unwrap();
        assert_eq!(xonly_hex.len(), 64, "x-only pubkey is 32 bytes");

        let sighash = "3333333333333333333333333333333333333333333333333333333333333344";
        let sig_hex = openamp_sign_sighash(MNEMONIC.to_string(), sighash.to_string()).unwrap();
        assert_eq!(sig_hex.len(), 128, "schnorr sig is 64 bytes");

        let secp = Secp256k1::new();
        let xonly = XOnlyPublicKey::from_str(&xonly_hex).unwrap();
        let sig = schnorr::Signature::from_slice(&hexbytes(&sig_hex).unwrap()).unwrap();
        let msg_arr: [u8; 32] = hexbytes(sighash).unwrap().try_into().unwrap();
        let msg = Message::from_digest(msg_arr);
        assert!(secp.verify_schnorr(&sig, &msg, &xonly).is_ok());
    }

    // AID parity: sorted, lowercased, tag-prefixed sha256 first-20 (== Go store.AID).
    #[test]
    fn openamp_aid_is_sorted_and_case_insensitive() {
        let pk = "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798";
        let aid = openamp_compute_aid(vec![pk.to_string()]);
        assert_eq!(aid.len(), 40, "AID is 20 bytes as hex");
        let a = "aa".repeat(32);
        let b = "bb".repeat(32);
        assert_eq!(
            openamp_compute_aid(vec![a.clone(), b.clone()]),
            openamp_compute_aid(vec![b.clone(), a.to_uppercase()]),
            "AID must be order- and case-independent"
        );
        assert_ne!(openamp_compute_aid(vec![a.clone(), b]), openamp_compute_aid(vec![a]));
    }

    // Byte-parity with the SWK reference vector (openamp.rs:829): the SAME fixed
    // tx + prevout + 0xc4 NUMS transfer leaf must recompute to the SAME digest.
    // This proves the shared rust-elements taproot sighash is identical across the
    // two crates (the `sequentia` feature affects issuance parsing, not this path).
    #[test]
    fn enclave_sighash_parity_vector() {
        use lwk_wollet::elements::{
            confidential, AssetId, BlockHash, LockTime, OutPoint, Script, Sequence, Transaction,
            TxIn, TxInWitness, TxOut, Txid,
        };
        const ENCLAVE_NUMS_HEX: &str =
            "50929b74c1a04954b78b4b6035e97a5e078a5a0f28ec96d547bfee9ace803ac0";
        const ENCLAVE_LEAF_VERSION: u8 = 0xc4;
        let asset = AssetId::from_slice(&[0x01u8; 32]).unwrap();
        let value = 100_000u64;
        let spk = Script::from(
            hexbytes("5120aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
                .unwrap(),
        );
        // transfer leaf: <32B K_user> CHECKSIGVERIFY <32B K_policy> CHECKSIG
        let mut leaf_bytes = vec![0x20u8];
        leaf_bytes.extend_from_slice(&[0xbbu8; 32]);
        leaf_bytes.push(0xad);
        leaf_bytes.push(0x20);
        leaf_bytes.extend_from_slice(&[0xccu8; 32]);
        leaf_bytes.push(0xac);
        let leaf = Script::from(leaf_bytes);
        let mut cb = vec![ENCLAVE_LEAF_VERSION];
        cb.extend_from_slice(&hexbytes(ENCLAVE_NUMS_HEX).unwrap());
        let genesis = BlockHash::from_str(
            "0000000000000000000000000000000000000000000000000000000000000042",
        )
        .unwrap();
        let tx = Transaction {
            version: 2,
            lock_time: LockTime::ZERO,
            input: vec![TxIn {
                previous_output: OutPoint::new(Txid::from_str(&"11".repeat(32)).unwrap(), 0),
                is_pegin: false,
                script_sig: Script::new(),
                sequence: Sequence::MAX,
                asset_issuance: Default::default(),
                witness: TxInWitness::default(),
            }],
            output: vec![
                TxOut {
                    asset: confidential::Asset::Explicit(asset),
                    value: confidential::Value::Explicit(value - 1000),
                    nonce: confidential::Nonce::Null,
                    script_pubkey: spk.clone(),
                    witness: Default::default(),
                },
                TxOut::new_fee(1000, asset),
            ],
        };
        let prevout = TxOut {
            asset: confidential::Asset::Explicit(asset),
            value: confidential::Value::Explicit(value),
            nonce: confidential::Nonce::Null,
            script_pubkey: spk,
            witness: Default::default(),
        };
        let sighash = enclave_sighash_inner(&tx, 0, &[prevout], &leaf, &cb, genesis).unwrap();
        assert_eq!(
            tohex(&sighash),
            "1bff568af1b88b0518ea7b82374b047e5d8383b9bd230bb20df68452001db43c",
            "enclave sighash drifted from the SWK reference vector"
        );
    }
}

#[cfg(test)]
mod classic_signing_tests {
    use super::*;

    // Standard BIP39 test vector mnemonic — the same one the OpenAMP tests use.
    const MNEMONIC: &str =
        "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about";

    /// These are the WEB WALLET's vectors, and the web wallet's are the NODE's:
    /// `sequentia-cli signmessagewithprivkey` produces this exact base64, and
    /// `verifymessage` accepts it against this exact address. Asserting them here
    /// is what makes "Ambra and the web wallet sign the same" a checked claim
    /// rather than a hope — one phrase, one signature, either wallet.
    #[test]
    fn signs_what_the_web_wallet_and_the_node_do() {
        let out = sign_message_classic(
            MNEMONIC.to_string(),
            0,
            "sequentia web wallet classic signing".to_string(),
        )
        .unwrap();
        assert_eq!(
            out.signature,
            "IPqYE4yB1g2PC2I9Yflw3yWl7Y8uJ83t/9TmuLwsRe1DV1zOey2HU8AVAeSMI8IT5VCP2gCMn8z8eMFk3WyWNVo="
        );
        assert_eq!(out.verify_address, "mzYpQmSAGYWWyTLiLGbGaG8T3rHdjNcV11");
        assert_eq!(out.address, "tb1q6rz28mcfaxtmd6v789l9rrlrusdprr9pqcpvkl");
    }

    /// A message past the 252-byte boundary where the length prefix stops being
    /// one byte, and non-ASCII with it, so the message is measured in BYTES.
    #[test]
    fn signs_a_long_non_ascii_message_the_same_way() {
        let message = "ü ".repeat(120) + "end";
        let out = sign_message_classic(MNEMONIC.to_string(), 1, message).unwrap();
        assert_eq!(
            out.signature,
            "ILot/sycI3Gn3LUfG8xeqiNA9xTgsmESgBUb/pAvHK7tX6aairgmDfOet5dYyA/FhtWnEfLNthmENUuyS7i5wJY="
        );
        assert_eq!(out.verify_address, "mqhB5Q36hdgWv2hLhyDk79zzi7MxjRYfHn");
    }

    /// The signing key must be the key behind the address the wallet HANDS OUT,
    /// or a user would be proving control of something they were never shown.
    #[test]
    fn signs_with_the_key_behind_the_wallets_own_address() {
        for index in [0u32, 1, 7] {
            let out = sign_message_classic(MNEMONIC.to_string(), index, "x".to_string()).unwrap();
            let shown = lwk_wollet::btc::address(&btc_params(), MNEMONIC, false, index).unwrap();
            assert_eq!(out.address, shown, "index {index}");
        }
    }

    #[test]
    fn account_xpub_is_the_keyorigin_form() {
        let x = account_xpub(MNEMONIC.to_string()).unwrap();
        assert_eq!(
            x,
            "[73c5da0a/84h/1h/0h]tpubDC8msFGeGuwnKG9Upg7DM2b4DaRqg3CUZa5g8v2SRQ6K4NSkxUgd7HsL2XVWbVm39yBA4LAxysQAm397zwQSQoQgewGiYZqrA9DsP4zbQ1M"
        );
    }
}

// --- CoinJoin (seqcj) --------------------------------------------------------
//
// The wallet's half of a seqcj round: choose transparent coins, prove they are ours, and — the
// step everything else exists to protect — check the coordinator's transaction against OUR OWN
// blinding key before signing it. The protocol itself is wallet-agnostic and lives in Dart, the
// same shape the browser wallet vendors from the seqcj repository; what only a wallet can do is
// here, and it is the same code the browser wallet runs through lwk_wasm.
//
// Nothing here can lose coins. The only irreversible act is a signature, and it is produced by
// coinjoin_sign_inputs alone, over inputs matched by OUTPOINT — the coordinator shuffles the
// round, so a position it hands us is a value we must not trust.

/// A transparent coin of the wallet, in the shape a round registration needs.
pub struct CoinjoinUtxo {
    pub txid: String,
    pub vout: u32,
    /// Explicit value in atoms, as a string for FFI precision-safety.
    pub atoms: String,
    pub asset: String,
    pub spk_hex: String,
    /// 0 = external chain, 1 = internal (change), under m/84'/1'/0'.
    pub chain: u32,
    pub index: u32,
}

/// The wallet's TRANSPARENT coins. Confidential ones are excluded because the coordinator refuses
/// them: blinding the round would need their blinding factors, and handing those over would undo
/// the privacy of every transaction that coin has ever been in.
pub fn coinjoin_utxos(mnemonic: String, esplora_url: String) -> Result<Vec<CoinjoinUtxo>> {
    with_synced_wollet(&mnemonic, &esplora_url, |wollet| {
        let mut out = Vec::new();
        for u in wollet.utxos().map_err(rerr)? {
            let (asset, value) = (u.unblinded.asset, u.unblinded.value);
            out.push(CoinjoinUtxo {
                txid: u.outpoint.txid.to_string(),
                vout: u.outpoint.vout,
                atoms: value.to_string(),
                asset: asset.to_string(),
                spk_hex: hexstr_bytes(u.script_pubkey.as_bytes()),
                chain: match u.ext_int { lwk_wollet::Chain::Internal => 1, _ => 0 },
                index: u.wildcard_index,
            });
        }
        Ok(out)
    })
}

/// An output of the round transaction that unblinds under THIS wallet's blinding key.
pub struct CoinjoinMineOutput {
    pub vout: u32,
    pub script_pubkey: String,
    pub asset: String,
    pub value: String,
}

/// Which outputs of the round are ours, and for how much.
///
/// This is the participant's ONLY way to answer the question that decides whether to sign: does
/// this transaction actually pay me what the round owed? The coordinator built and blinded it, so
/// its word for the amounts is worth nothing; the wallet's own SLIP-77 blinding key settles it.
/// An output belonging to another participant simply fails to unblind, as it must.
pub fn coinjoin_unblind_outputs(mnemonic: String, tx_hex: String) -> Result<Vec<CoinjoinMineOutput>> {
    use lwk_wollet::elements;
    let bytes = Vec::<u8>::from_hex(&tx_hex).map_err(rerr)?;
    let tx: elements::Transaction = elements::encode::deserialize(&bytes).map_err(rerr)?;
    let desc_str = crate::descriptor_from_mnemonic(&mnemonic).map_err(err)?;
    let desc: lwk_wollet::WolletDescriptor = desc_str.parse().map_err(rerr)?;
    let ct = desc.ct_descriptor().map_err(rerr)?;
    let secp = lwk_wollet::secp256k1::Secp256k1::new();
    let mut mine = Vec::new();
    for (vout, out) in tx.output.iter().enumerate() {
        if out.is_fee() {
            continue;
        }
        let Some(key) = lwk_common::derive_blinding_key(ct, &out.script_pubkey) else { continue };
        if let Ok(secrets) = out.unblind(&secp, key) {
            mine.push(CoinjoinMineOutput {
                vout: vout as u32,
                script_pubkey: hexstr_bytes(out.script_pubkey.as_bytes()),
                asset: secrets.asset.to_string(),
                value: secrets.value.to_string(),
            });
        }
    }
    Ok(mine)
}

/// One of our coins to sign in the round transaction.
pub struct CoinjoinSignInput {
    pub txid: String,
    pub vout: u32,
    pub value: String,
    pub spk_hex: String,
    pub chain: u32,
    pub index: u32,
}

/// Sign OUR inputs of the round transaction, and only those. Inputs are located by outpoint, so
/// the coordinator's shuffling cannot redirect a signature onto a coin we did not mean to spend.
pub fn coinjoin_sign_inputs(
    mnemonic: String,
    tx_hex: String,
    inputs: Vec<CoinjoinSignInput>,
) -> Result<String> {
    let signer = SwSigner::new(&mnemonic, /* is_mainnet */ false).map_err(rerr)?;
    let mut ins = Vec::with_capacity(inputs.len());
    for i in &inputs {
        let path = DerivationPath::from_str(&format!("m/84h/1h/0h/{}/{}", i.chain, i.index)).map_err(rerr)?;
        let xprv = signer.derive_xprv(&path).map_err(rerr)?;
        ins.push(lwk_wollet::CoinjoinInput {
            txid: lwk_wollet::elements::Txid::from_str(&i.txid).map_err(rerr)?,
            vout: i.vout,
            value: i.value.parse::<u64>().map_err(rerr)?,
            spk: Vec::<u8>::from_hex(&i.spk_hex).map_err(rerr)?,
            secret_key: xprv.private_key,
        });
    }
    lwk_wollet::sign_coinjoin_inputs(&tx_hex, &ins).map_err(rerr)
}

/// An ownership proof over a round-bound message: ECDSA/SHA-256, DER, with the coin's own key.
pub struct OwnershipProof {
    pub pubkey: String,
    pub sig: String,
}

/// Prove a coin is ours. The Sequentia and Bitcoin sides share one derivation
/// (m/84'/1'/0'/chain/i), which is why the same key answers for a Sequentia coin.
pub fn coinjoin_prove_ownership(
    mnemonic: String,
    message: String,
    chain: u32,
    index: u32,
) -> Result<OwnershipProof> {
    use lwk_wollet::bitcoin::hashes::{sha256, Hash};
    use lwk_wollet::bitcoin::secp256k1::{Message, Secp256k1};
    let signer = SwSigner::new(&mnemonic, /* is_mainnet */ false).map_err(rerr)?;
    let path = DerivationPath::from_str(&format!("m/84h/1h/0h/{chain}/{index}")).map_err(rerr)?;
    let xprv = signer.derive_xprv(&path).map_err(rerr)?;
    let secp = Secp256k1::new();
    let digest = sha256::Hash::hash(message.as_bytes());
    let msg = Message::from_digest(digest.to_byte_array());
    let sig = secp.sign_ecdsa(&msg, &xprv.private_key);
    Ok(OwnershipProof {
        pubkey: hexstr_bytes(&xprv.private_key.public_key(&secp).serialize()),
        sig: hexstr_bytes(&sig.serialize_der()),
    })
}

fn hexstr_bytes(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

/// The scriptPubKey of an address, hex. The round's gate compares the outputs it could
/// unblind against the addresses it registered, and a script is what an output carries.
pub fn address_script_pubkey(address: String) -> Result<String> {
    let a = Address::from_str(&address).map_err(rerr)?;
    Ok(hexstr_bytes(a.script_pubkey().as_bytes()))
}

/// Every outpoint the transaction spends, as "txid:vout". The participant checks that the
/// coins it registered are all present before signing: a round missing one of them is not
/// the round that was agreed to.
pub fn coinjoin_tx_outpoints(tx_hex: String) -> Result<Vec<String>> {
    use lwk_wollet::elements;
    let bytes = Vec::<u8>::from_hex(&tx_hex).map_err(rerr)?;
    let tx: elements::Transaction = elements::encode::deserialize(&bytes).map_err(rerr)?;
    Ok(tx
        .input
        .iter()
        .map(|i| format!("{}:{}", i.previous_output.txid, i.previous_output.vout))
        .collect())
}

#[cfg(test)]
mod coinjoin_tests {
    use super::*;

    const MNEMONIC: &str =
        "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about";

    /// The ownership proof is what a coordinator checks before it will register a coin, so
    /// it must verify under the pubkey it carries — and be bound to the round and the coin,
    /// which is the caller's message.
    #[test]
    fn ownership_proof_verifies_under_its_own_pubkey() {
        use lwk_wollet::bitcoin::hashes::{sha256, Hash};
        use lwk_wollet::bitcoin::secp256k1::{ecdsa::Signature, Message, PublicKey, Secp256k1};

        let msg = "seqcj-ownership-v1|r1|".to_string() + &"ab".repeat(32) + ":0";
        let p = coinjoin_prove_ownership(MNEMONIC.to_string(), msg.clone(), 0, 3).unwrap();

        let secp = Secp256k1::verification_only();
        let pk = PublicKey::from_slice(&hexbytes(&p.pubkey).unwrap()).unwrap();
        let sig = Signature::from_der(&hexbytes(&p.sig).unwrap()).unwrap();
        let digest = sha256::Hash::hash(msg.as_bytes());
        assert!(secp
            .verify_ecdsa(&Message::from_digest(digest.to_byte_array()), &sig, &pk)
            .is_ok());
    }

    /// A proof for one coin must not verify for another: the message binds the outpoint,
    /// and a coordinator that accepted a floating proof would let anyone register a coin
    /// they do not own.
    #[test]
    fn a_proof_does_not_carry_to_another_coin() {
        use lwk_wollet::bitcoin::hashes::{sha256, Hash};
        use lwk_wollet::bitcoin::secp256k1::{ecdsa::Signature, Message, PublicKey, Secp256k1};

        let mine = "seqcj-ownership-v1|r1|".to_string() + &"ab".repeat(32) + ":0";
        let other = "seqcj-ownership-v1|r1|".to_string() + &"ab".repeat(32) + ":1";
        let p = coinjoin_prove_ownership(MNEMONIC.to_string(), mine, 0, 3).unwrap();

        let secp = Secp256k1::verification_only();
        let pk = PublicKey::from_slice(&hexbytes(&p.pubkey).unwrap()).unwrap();
        let sig = Signature::from_der(&hexbytes(&p.sig).unwrap()).unwrap();
        let digest = sha256::Hash::hash(other.as_bytes());
        assert!(secp
            .verify_ecdsa(&Message::from_digest(digest.to_byte_array()), &sig, &pk)
            .is_err());
    }

    /// The proving key is the key behind the coin, which is the same derivation the wallet
    /// hands addresses out from — proving with anything else would prove nothing about it.
    #[test]
    fn the_proving_key_is_the_key_behind_the_address() {
        use lwk_wollet::bitcoin::secp256k1::{PublicKey, Secp256k1};
        let p = coinjoin_prove_ownership(MNEMONIC.to_string(), "x".into(), 0, 3).unwrap();
        let secp = Secp256k1::new();
        let pk = PublicKey::from_slice(&hexbytes(&p.pubkey).unwrap()).unwrap();
        let addr = lwk_wollet::bitcoin::Address::p2wpkh(
            &lwk_wollet::bitcoin::CompressedPublicKey(pk),
            lwk_wollet::bitcoin::Network::Testnet,
        );
        let shown = lwk_wollet::btc::address(&btc_params(), MNEMONIC, false, 3).unwrap();
        assert_eq!(addr.to_string(), shown);
    }

    /// The gate compares the outputs it unblinded against the addresses it registered, and
    /// a script is what an output carries.
    #[test]
    fn an_address_yields_its_script_pubkey() {
        let info = receive_address_at(MNEMONIC.to_string(), 0, false).unwrap();
        let spk = address_script_pubkey(info.address).unwrap();
        assert!(spk.starts_with("0014"), "a v0 witness program: {spk}");
        assert_eq!(spk.len(), 44); // OP_0 PUSH20 <20 bytes>
    }
}

#[cfg(test)]
mod join_retry_tests {
    use super::*;

    const MNEMONIC: &str =
        "legal winner thank year wave sausage worth useful legal winner thank yellow";

    /// An explorer that is away: it takes each connection and closes it at once, so any scan
    /// fails quickly. Bound in the session's own port range.
    fn away_explorer() -> String {
        let listener = (19_900u16..19_999)
            .find_map(|p| std::net::TcpListener::bind(("127.0.0.1", p)).ok())
            .expect("a free port");
        let url = format!("http://{}", listener.local_addr().unwrap());
        std::thread::spawn(move || {
            for s in listener.incoming() {
                drop(s);
            }
        });
        url
    }

    /// A join's plan, and its step at Confirm, read the wallet afresh, never the scan kept from
    /// seconds before, which may not hold a payment just made. Shown by an explorer that is away: the kept scan answers without asking it;
    /// the retry's reading asks it, so it fails rather than answer from the old scan.
    #[test]
    fn a_retried_join_reads_the_wallet_afresh() {
        let url = away_explorer();
        let descriptor = crate::descriptor_from_mnemonic(MNEMONIC).unwrap();
        {
            let mut cache = wollet_cache().lock().unwrap_or_else(|e| e.into_inner());
            cache.insert(descriptor.clone(), crate::build_wollet(&descriptor, &crate::staker_hex(MNEMONIC).unwrap()).unwrap());
        }
        mark_scanned(&descriptor);
        let kept = with_synced_wollet(MNEMONIC, &url, |w| Ok(w.transactions().map_err(rerr)?.len()));
        assert!(kept.is_ok(), "the kept scan answers without the explorer: {kept:?}");
        mark_scanned(&descriptor);
        let fresh = synced_now(MNEMONIC, &url, |w| Ok(w.transactions().map_err(rerr)?.len()));
        assert!(fresh.is_err(), "a retry must scan now, not answer from the kept scan");
        forget_scan(&descriptor);
        wollet_cache().lock().unwrap_or_else(|e| e.into_inner()).remove(&descriptor);
    }
}
