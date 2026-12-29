//! The payment lock (`lwk_wollet::btc::paylock`): an asset sold for an ordinary on-chain bitcoin
//! payment, with no hash lock and no Bitcoin script. The node's
//! `doc/sequentia/bitcoin-payment-proof.md`, section 8, holds the rule.
//!
//! These are the signing, checking and finding halves, on what the caller read of the chains. The
//! swap itself is driven in Dart (`app/lib/src/data/paylock.dart`), the twin of the web wallet's
//! `paylock.js`, and keys, notes and records are the web wallet's own: one phrase finds its swaps
//! in either wallet.

use aes_gcm::aead::{Aead, KeyInit, Payload};
use aes_gcm::{Aes256Gcm, Nonce};
use lwk_signer::SwSigner;
use lwk_wollet::bitcoin::bip32::{ChildNumber, DerivationPath, Xpriv};
use lwk_wollet::bitcoin::hashes::{sha256, Hash};
use lwk_wollet::bitcoin::secp256k1::{PublicKey, Secp256k1, SecretKey};
use lwk_wollet::btc::paylock as pl;
use lwk_wollet::elements::encode::{deserialize, serialize};
use lwk_wollet::elements::{OutPoint, Script, Transaction};
use serde_json::Value;

type Res<T> = Result<T, String>;

fn e(x: impl std::fmt::Display) -> String {
    x.to_string()
}

fn terms(json: &str) -> Res<pl::PayLockTerms> {
    let v: Value = serde_json::from_str(json).map_err(|x| format!("terms: {x}"))?;
    pl::PayLockTerms::from_json(&v).map_err(e)
}

fn tx(hex: &str) -> Res<Transaction> {
    deserialize(&pl::hex_decode(hex).map_err(e)?).map_err(e)
}

fn script(hex: &str) -> Res<Script> {
    Ok(Script::from(pl::hex_decode(hex).map_err(e)?))
}

/// The key roles of a payment lock, each its own branch under `m/7` (the web wallet's).
#[derive(Clone, Copy)]
enum Role {
    Buyer = 0,
    Seller = 1,
    Receive = 2,
}

fn derive(mnemonic: &str, path: &[ChildNumber]) -> Res<Xpriv> {
    let signer = SwSigner::new(mnemonic, false).map_err(|x| format!("{x:?}"))?;
    signer.derive_xprv(&DerivationPath::from(path.to_vec())).map_err(|x| format!("{x:?}"))
}

fn branch(mnemonic: &str, role: Role) -> Res<Xpriv> {
    derive(mnemonic, &[ChildNumber::Normal { index: 7 }, ChildNumber::Normal { index: role as u32 }])
}

fn secret(mnemonic: &str, role: Role, index: u32) -> Res<[u8; 32]> {
    let child = ChildNumber::from_normal_idx(index).map_err(e)?;
    let key = branch(mnemonic, role)?.derive_priv(&Secp256k1::new(), &[child]).map_err(e)?;
    Ok(key.private_key.secret_bytes())
}

fn leaf_key(mnemonic: &str, role: Role, index: u32) -> Res<lwk_wollet::elements::secp256k1_zkp::SecretKey> {
    lwk_wollet::elements::secp256k1_zkp::SecretKey::from_slice(&secret(mnemonic, role, index)?).map_err(e)
}

/// Lock `index`'s public keys, `(buyer, seller, receive_key)`: x-only for the leaves, compressed
/// for the Bitcoin receiving script. An index is used once: two locks naming one receiving key are
/// two sales paid once.
pub fn keys(mnemonic: &str, index: u32) -> Res<(String, String, String)> {
    let secp = Secp256k1::new();
    let key = |role| -> Res<PublicKey> {
        let sk = SecretKey::from_slice(&secret(mnemonic, role, index)?).map_err(e)?;
        Ok(PublicKey::from_secret_key(&secp, &sk))
    };
    let xonly = |k: PublicKey| pl::hex_encode(&k.x_only_public_key().0.serialize());
    Ok((
        xonly(key(Role::Buyer)?),
        xonly(key(Role::Seller)?),
        pl::hex_encode(&key(Role::Receive)?.serialize()),
    ))
}

/// The lock the terms make: `(scriptPubKey, the address the payment goes to, its scriptPubKey)`.
/// Refuses terms that make no swap.
pub fn scripts(terms_json: &str, network: lwk_wollet::bitcoin::Network) -> Res<(String, String, String)> {
    let t = terms(terms_json)?;
    Ok((
        pl::hex_encode(t.tree().map_err(e)?.script_pubkey.as_bytes()),
        t.receive_address(network).to_string(),
        pl::hex_encode(t.receive_script_pubkey().as_bytes()),
    ))
}

/// The buyer's own checks on a mined lock: every reason it is not payable, empty when they pass.
pub fn check(terms_json: &str, lock_tx: &str, vout: u32, lock_anchor: u32, btc_tip: u32) -> Res<Vec<String>> {
    Ok(pl::check_lock(&terms(terms_json)?, &pl::LockFacts { lock_tx: &tx(lock_tx)?, vout, lock_anchor, btc_tip }))
}

pub fn check_payment(terms_json: &str, payment: &str) -> Res<()> {
    pl::check_swap_payment(&terms(terms_json)?, &pl::hex_decode(payment).map_err(e)?).map_err(e)
}

/// The top tier's fee of a signed claim, in atoms of the asset sold (`value`: the amount locked).
pub fn top_fee(claim: &str, value: u64) -> Res<u64> {
    let v = pl::claim_vsize(&tx(claim)?, pl::PRICED_PROOF_BYTES);
    Ok(pl::top_tier_fee(value, v, pl::BLOCK_VSIZE, pl::TOP_TIER_BLOCKS, 2))
}

/// The buyer's claim, signed before it pays: the asset to `to`, `fee` out of it.
pub fn sign_claim(mnemonic: &str, index: u32, terms_json: &str, lock_tx: &str, vout: u32, to: &str, fee: u64) -> Res<String> {
    let (t, l) = (terms(terms_json)?, tx(lock_tx)?);
    let claim = pl::sign_claim_with(
        &t,
        OutPoint::new(l.txid(), vout),
        script(to)?,
        &pl::FeePlan::locked(fee),
        crate::sequentia_testnet().genesis_hash(),
        &leaf_key(mnemonic, Role::Buyer, index)?,
        None,
    )
    .map_err(e)?;
    Ok(pl::hex_encode(&serialize(&claim)))
}

/// The seller's refund: valid 60 Sequentia blocks after the first one anchored at the deadline.
pub fn sign_refund(mnemonic: &str, index: u32, terms_json: &str, lock_tx: &str, vout: u32, to: &str, fee: u64) -> Res<String> {
    let (t, l) = (terms(terms_json)?, tx(lock_tx)?);
    let refund = pl::sign_refund_with(
        &t,
        OutPoint::new(l.txid(), vout),
        script(to)?,
        &pl::FeePlan::locked(fee),
        crate::sequentia_testnet().genesis_hash(),
        &leaf_key(mnemonic, Role::Seller, index)?,
        None,
    )
    .map_err(e)?;
    Ok(pl::hex_encode(&serialize(&refund)))
}

/// The seller's move of a confirmed payment of `sat` from lock `index`'s receiving script, which
/// ordinary sends cannot spend, to `to`: `(hex, txid)`.
#[allow(clippy::too_many_arguments)]
pub fn collect(mnemonic: &str, index: u32, terms_json: &str, txid: &str, vout: u32, sat: u64, to: lwk_wollet::bitcoin::ScriptBuf, fee: u64) -> Res<(String, String)> {
    let key = SecretKey::from_slice(&secret(mnemonic, Role::Receive, index)?).map_err(e)?;
    let from = lwk_wollet::bitcoin::OutPoint::new(txid.parse().map_err(e)?, vout);
    let t = pl::sign_collect(&terms(terms_json)?, from, sat, to, fee, &key).map_err(e)?;
    Ok(crate::btc_confirmed::hex_and_txid(&t))
}

/// What a completed claim is made from, as an Esplora server gives it: transaction ids in their
/// display order, the rest raw hex.
pub struct Proof<'a> {
    pub height: u32,
    /// The payment block's header, then every one up to a header a Sequentia block is anchored at.
    pub headers: &'a [String],
    pub txids: &'a [String],
    pub coinbase: &'a str,
    pub payment: &'a str,
    /// The anchor height of the block that mined the lock.
    pub lock_anchor: u32,
}

/// Completes a signed claim with the proof of a mined payment: what the completion service does,
/// for a wallet that is open. The proof is checked as the node checks it, short of its anchor.
pub fn complete(terms_json: &str, claim: &str, p: &Proof) -> Res<String> {
    let t = terms(terms_json)?;
    let header = |h: &String| -> Res<[u8; 80]> {
        pl::hex_decode(h).map_err(e)?.try_into().map_err(|_| "a Bitcoin header is 80 bytes".to_string())
    };
    let txid = |h: &String| -> Res<[u8; 32]> {
        let mut b: [u8; 32] =
            pl::hex_decode(h).map_err(e)?.try_into().map_err(|_| "a transaction id is 32 bytes".to_string())?;
        b.reverse();
        Ok(b)
    };
    if p.height <= t.floor || p.height > t.deadline {
        return Err("the payment was not mined in the lock's heights".into());
    }
    let payment = pl::hex_decode(p.payment).map_err(e)?;
    let vout = *pl::paying_outputs(&t, &payment)
        .map_err(e)?
        .first()
        .ok_or("the payment does not pay the seller the price")?;
    let (first, links) = p.headers.split_first().ok_or("no Bitcoin header was given")?;
    let proof = pl::PaymentProof::build(
        &pl::ProofSource {
            height: p.height,
            header: header(first)?,
            txids: p.txids.iter().map(txid).collect::<Res<_>>()?,
            coinbase: pl::hex_decode(p.coinbase).map_err(e)?,
            payment,
            links: links.iter().map(header).collect::<Res<_>>()?,
        },
        p.lock_anchor,
    )
    .map_err(e)?;
    let done = pl::attach_proof(&tx(claim)?, &proof, vout).map_err(e)?;
    Ok(pl::hex_encode(&serialize(&done)))
}

pub fn txid(tx_hex: &str) -> Res<String> {
    Ok(tx(tx_hex)?.txid().to_string())
}

// --- a sale found again from the phrase (the web wallet's paylock-recover.js) ----------------

const NOTE_INFO: &[u8] = b"sequentia/paylock-sale/v1";

fn note_cipher(mnemonic: &str) -> Res<Aes256Gcm> {
    let path: DerivationPath = "m/1017h/10h/0h".parse().map_err(e)?;
    let signer = SwSigner::new(mnemonic, false).map_err(|x| format!("{x:?}"))?;
    let base = signer.derive_xprv(&path).map_err(|x| format!("{x:?}"))?.private_key.secret_bytes();
    let mut key = [0u8; 32];
    hkdf::Hkdf::<sha2::Sha256>::new(None, &base).expand(NOTE_INFO, &mut key).map_err(e)?;
    Aes256Gcm::new_from_slice(&key).map_err(e)
}

/// What a sale is, sealed to this wallet and bound to its lock (`txid:vout`): the completion
/// services keep it, and only this phrase opens it.
pub fn seal_note(mnemonic: &str, lock: &str, note: &str) -> Res<String> {
    let mut iv = [0u8; 12];
    getrandom::getrandom(&mut iv).map_err(e)?;
    seal_with(mnemonic, lock, note, iv)
}

fn seal_with(mnemonic: &str, lock: &str, note: &str, iv: [u8; 12]) -> Res<String> {
    let body = note_cipher(mnemonic)?
        .encrypt(Nonce::from_slice(&iv), Payload { msg: note.as_bytes(), aad: lock.as_bytes() })
        .map_err(|_| "the note could not be sealed".to_string())?;
    Ok(pl::hex_encode(&iv) + &pl::hex_encode(&body))
}

/// The note [`seal_note`] sealed, or `None` when it is not this wallet's or not this lock's.
pub fn open_note(mnemonic: &str, lock: &str, sealed: &str) -> Res<Option<String>> {
    let Ok(b) = pl::hex_decode(sealed) else { return Ok(None) };
    if b.len() < 12 + 16 {
        return Ok(None);
    }
    let plain = note_cipher(mnemonic)?.decrypt(Nonce::from_slice(&b[..12]), Payload { msg: &b[12..], aad: lock.as_bytes() });
    Ok(plain.ok().and_then(|p| String::from_utf8(p).ok()))
}

/// What a claim leaf shows of its terms: all but the seller's keys.
#[derive(Debug, PartialEq, Eq)]
struct Leaf {
    buyer: String,
    floor: u32,
    deadline: u32,
    program: [u8; 32],
    price_sat: u64,
}

/// Reads a script as SWK's `PayLockTerms::claim_leaf` writes it. A script that only looks like one
/// is harmless: the caller rebuilds the lock from what is read here.
fn read_leaf(s: &[u8]) -> Option<Leaf> {
    fn take<'a>(s: &mut &'a [u8], n: usize) -> Option<&'a [u8]> {
        let (a, b) = (s.get(..n)?, s.get(n..)?);
        *s = b;
        Some(a)
    }
    fn is(s: &mut &[u8], want: &[u8]) -> Option<()> {
        (take(s, want.len())? == want).then_some(())
    }
    fn num(s: &mut &[u8]) -> Option<u32> {
        let n = take(s, 1)?[0] as usize;
        if !(1..=4).contains(&n) {
            return None;
        }
        Some(take(s, n)?.iter().rev().fold(0u32, |a, b| (a << 8) | u32::from(*b)))
    }
    let mut s = s;
    let s = &mut s;
    is(s, &[0x20])?;
    let buyer = pl::hex_encode(take(s, 32)?);
    is(s, &[0xad, pl::OP_INSPECTBTCPAYMENT, 0x75, 0x76])?;
    let floor = num(s)?;
    is(s, &[0xa0, 0x69])?;
    let deadline = num(s)?;
    is(s, &[0xa1, 0x69])?;
    take(s, 2)?; // the field, and OP_INSPECTBTCTX
    is(s, &[0x00, 0x88, 0x20])?;
    let program = take(s, 32)?.try_into().ok()?;
    is(s, &[0x88, 0x08])?;
    let price_sat = u64::from_le_bytes(take(s, 8)?.try_into().ok()?);
    Some(Leaf { buyer, floor, deadline, program, price_sat })
}

/// The claim leaves a transaction reveals, wherever they stand in its witnesses.
fn claim_leaves(t: &Transaction) -> Vec<Leaf> {
    t.input.iter().flat_map(|i| i.witness.script_witness.iter()).filter_map(|w| read_leaf(w)).collect()
}

/// The index whose receiving key a leaf's P2WSH program holds. An index is the second its lock was
/// agreed in: looked for around `at`, the lock's block time, nearest first, then an hour ahead for
/// a clock that was wrong, then a day either way.
fn index_of(mnemonic: &str, program: &[u8; 32], at: u32) -> Res<Option<u32>> {
    let secp = Secp256k1::new();
    let node = lwk_wollet::bitcoin::bip32::Xpub::from_priv(&secp, &branch(mnemonic, Role::Receive)?);
    let near = (at.saturating_sub(7200)..=at).rev().chain(at + 1..at.saturating_add(3600));
    let far = (at.saturating_sub(86_400)..at.saturating_sub(7200)).rev().chain(at + 3600..at.saturating_add(86_400));
    for i in near.chain(far) {
        let Ok(child) = ChildNumber::from_normal_idx(i) else { continue };
        let k = node.derive_pub(&secp, &[child]).map_err(e)?.public_key.serialize();
        let mut wsh = Vec::with_capacity(37);
        wsh.push(0x21);
        wsh.extend_from_slice(&k);
        wsh.extend_from_slice(&[0xad, 0x51, 0xb2]);
        if sha256::Hash::hash(&wsh).to_byte_array() == *program {
            return Ok(Some(i));
        }
    }
    Ok(None)
}

/// The sale a buyer's claim (`claim_tx`) ended, from the chain and the phrase alone: the index and
/// the terms of this wallet's lock with scriptPubKey `lock_script`, of `atoms` of `asset`, mined at
/// `block_time`. `None` when the transaction claims no lock of this wallet's.
pub fn sale_of_claim(mnemonic: &str, claim_tx: &str, lock_script: &str, asset: &str, atoms: u64, block_time: u32) -> Res<Option<(u32, String)>> {
    for l in claim_leaves(&tx(claim_tx)?) {
        let Some(index) = index_of(mnemonic, &l.program, block_time)? else { continue };
        let (_, seller, receive_key) = keys(mnemonic, index)?;
        let t = serde_json::json!({
            "asset": asset, "atoms": atoms, "price_sat": l.price_sat, "buyer": l.buyer, "seller": seller,
            "receive_key": receive_key, "floor": l.floor, "deadline": l.deadline, "refund_at": l.deadline,
        })
        .to_string();
        let made = terms(&t).and_then(|t| t.tree().map_err(e));
        if made.is_ok_and(|m| pl::hex_encode(m.script_pubkey.as_bytes()) == lock_script) {
            return Ok(Some((index, t)));
        }
    }
    Ok(None)
}

/// An output one of the wallet's own transactions paid in the clear to a taproot script: it may be
/// a lock of this wallet's.
pub struct OwnTaproot {
    pub txid: String,
    pub vout: u32,
    pub asset: String,
    pub atoms: u64,
    pub script: String,
    pub tx_hex: String,
}

/// Every such output of `t`, a transaction that spent the wallet's coins.
pub fn taproot_outputs(t: &Transaction) -> Vec<OwnTaproot> {
    let (txid, hex) = (t.txid().to_string(), pl::hex_encode(&serialize(t)));
    t.output
        .iter()
        .enumerate()
        .filter(|(_, o)| o.script_pubkey.is_v1_p2tr())
        .filter_map(|(vout, o)| {
            Some(OwnTaproot {
                txid: txid.clone(),
                vout: vout as u32,
                asset: o.asset.explicit()?.to_string(),
                atoms: o.value.explicit()?,
                script: pl::hex_encode(o.script_pubkey.as_bytes()),
                tx_hex: hex.clone(),
            })
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    const MNEMONIC: &str = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about";
    const OTHER: &str = "legal winner thank year wave sausage worth useful legal winner thank yellow";
    const INDEX: u32 = 1_798_500_000;
    const ASSET: &str = "2a515539da5e6a60caa7766ecd65bac0c10d15717ddd2088844ba58f4d04b9de";

    fn sale() -> (String, String) {
        let (_, seller, receive_key) = keys(MNEMONIC, INDEX).unwrap();
        let (buyer, _, _) = keys(OTHER, 5).unwrap();
        let t = serde_json::json!({"asset": ASSET, "atoms": 100_000_000, "price_sat": 150_000, "buyer": buyer, "seller": seller,
            "receive_key": receive_key, "floor": 120_000, "deadline": 120_020, "refund_at": 120_020})
        .to_string();
        let spk = scripts(&t, lwk_wollet::bitcoin::Network::Testnet).unwrap().0;
        (t, spk)
    }

    /// Computed by the web wallet (lwk_wasm's `payLockKeys` and `payLockScripts`) on the same phrase.
    #[test]
    fn keys_and_scripts_are_the_web_wallets() {
        assert_eq!(
            keys(MNEMONIC, INDEX).unwrap(),
            (
                "fce524743a6d1d0d868817c504d9fdd949a6168d49f5d6dbb7939f67cebdff7c".into(),
                "66684d38af894a89f1b418ec0a57c5b6cf2e027b0f1e4c81469dff6db0e4882d".into(),
                "028cc4d8621d5d71761c1aa2906d6a16bb7b6dd775db7dcae866b0cfe97a640c20".into()
            )
        );
        assert_eq!(
            scripts(&sale().0, lwk_wollet::bitcoin::Network::Testnet).unwrap(),
            (
                "5120f6245d8bd6fa773a9cb81c93d17fd230b7e9ce23d7a413fa26eb319674eed8f3".into(),
                "tb1qwfejr4mthhuuxzseejythczuwldtu5fvf8jhjpkt5hkdunh4nneqhwez3p".into(),
                "0020727321d76bbdf9c30a19cc88bbe05c77dabe512c49e57906cba5ecde4ef59cf2".into()
            )
        );
    }

    /// Sealed by the web wallet's `sealSale` key under a fixed nonce.
    #[test]
    fn notes_are_the_web_wallets() {
        let lock = "11".repeat(32) + ":1";
        let web = "070707070707070707070707180c3180bb87fdefd50a0b1caa67290791a18381ec7ae81a02a034";
        assert_eq!(seal_with(MNEMONIC, &lock, r#"{"index":5}"#, [7; 12]).unwrap(), web);
        assert_eq!(open_note(MNEMONIC, &lock, web).unwrap().as_deref(), Some(r#"{"index":5}"#));
        assert_eq!(open_note(MNEMONIC, &("22".repeat(32) + ":1"), web).unwrap(), None);
        assert_eq!(open_note(OTHER, &lock, web).unwrap(), None);
        assert_eq!(open_note(MNEMONIC, &lock, "zz").unwrap(), None);
        let mine = seal_note(MNEMONIC, &lock, "x").unwrap();
        assert_eq!(open_note(MNEMONIC, &lock, &mine).unwrap().as_deref(), Some("x"));
    }

    fn lock_tx(t: &str) -> String {
        use lwk_wollet::elements::{LockTime, TxIn};
        let t = terms(t).unwrap();
        let tx = Transaction { version: 2, lock_time: LockTime::ZERO, input: vec![TxIn::default()], output: vec![pl::lock_txout(&t).unwrap()] };
        pl::hex_encode(&serialize(&tx))
    }

    #[test]
    fn a_claimed_sale_is_found_from_the_claim_and_the_phrase() {
        let (t, spk) = sale();
        let claim = sign_claim(OTHER, 5, &t, &lock_tx(&t), 0, "0014751e76e8199196d454941c45d1b3a323f1433bd6", 1000).unwrap();
        // The lock was mined ten minutes after it was agreed.
        let (index, found) = sale_of_claim(MNEMONIC, &claim, &spk, ASSET, 100_000_000, INDEX + 600).unwrap().unwrap();
        assert_eq!(index, INDEX);
        assert_eq!(scripts(&found, lwk_wollet::bitcoin::Network::Testnet).unwrap().0, spk);
        // Another lock is not the one claimed, and a transaction with no claim in it ends none.
        assert!(sale_of_claim(MNEMONIC, &claim, &spk.replace("f6", "f7"), ASSET, 100_000_000, INDEX + 600).unwrap().is_none());
        assert!(sale_of_claim(MNEMONIC, &lock_tx(&t), &spk, ASSET, 100_000_000, INDEX + 600).unwrap().is_none());
    }

    #[test]
    fn own_taproot_outputs_are_read() {
        let (t, spk) = sale();
        let l = lock_tx(&t);
        let got = taproot_outputs(&tx(&l).unwrap());
        assert_eq!(got.len(), 1);
        assert_eq!((got[0].vout, got[0].atoms, got[0].asset.as_str(), &got[0].script), (0, 100_000_000, ASSET, &spk));
        assert_eq!(got[0].txid, txid(&l).unwrap());
    }
}
