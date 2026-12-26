//! A resting order's terms, in a note the wallet writes to itself in the order's funding
//! transaction, and the orders those notes rebuild (the web wallet's `order-note.js` and
//! `covenant-recovery.js` `ordersFromNotes`, sequentia-web-wallet #717 and #730).
//!
//! A resting covenant order's terms (the asset and amount asked for, the refund lock, the maker
//! key's index) are inside the covenant script's taproot commitment, which the chain shows only as
//! a hash. Without them the wallet cannot rebuild the order, so it cannot take it back. The note
//! puts them on the chain, encrypted to a key only the wallet's phrase gives: a restore from the
//! phrase alone reads its own transactions, opens its notes and rebuilds every order exactly. The
//! format is the web wallet's, byte for byte, so either wallet restores an order the other placed.
//!
//! The note is one data output of the funding transaction (`OP_RETURN <59 bytes>`, value 0), in
//! the funding's fee asset: an asset the transaction already moves, so it adds no input and no
//! change.
//!
//! Format (59 bytes):
//!   nonce          12 bytes, random per note
//!   ciphertext     47 bytes: AES-256-CTR of the terms below, counter block = nonce ‖ 00000000
//! Terms (47 bytes, big-endian integers):
//!   flags           1 byte: bits 0-3 the format version (1), bit 4 set when the covenant was
//!                   derived from asset ids in internal byte order, bits 5-7 zero
//!   asked asset    32 bytes: the asset asked for, display byte order (as the explorer shows it)
//!   asked amount    8 bytes: atoms of the asked asset for the whole amount locked
//!   lock            4 bytes: the refund's nLockTime (below 500,000,000 a height, else a time)
//!   maker key       2 bytes: the index of the order's maker key (`m/86'/coin'/0'/0/index`)
//! The asset and amount locked are the covenant output's own, explicit on the chain beside it.
//!
//! The key: the 32-byte private key at `m/1017'/9'/0'` of the phrase's BIP32 tree, through
//! HKDF-SHA256 with an empty salt and the info `sequentia/resting-order-note/v1`.
//!
//! There is no authentication tag. A note is taken for an order only when its terms, with the
//! locked asset and amount, derive the covenant's very script ([`orders_from_notes`]); a wrong key
//! or someone else's note yields terms that derive another script.

use std::collections::HashSet;

use aes::cipher::{KeyIvInit, StreamCipher};
use lwk_signer::SwSigner;
use lwk_wollet::bitcoin::bip32::{ChildNumber, DerivationPath};
use lwk_wollet::elements::{confidential, Transaction, Txid};

use crate::seqob_covenant_derive as covd;

/// The note key's path in the phrase's key tree (the web wallet's private range).
pub const NOTE_PATH: [u32; 3] = [1017, 9, 0];
/// The HKDF label that makes the note key a key of its own.
pub const NOTE_INFO: &[u8] = b"sequentia/resting-order-note/v1";
pub const NOTE_VERSION: u8 = 1;
pub const NONCE_BYTES: usize = 12;
pub const TERMS_BYTES: usize = 47;
/// 59.
pub const NOTE_BYTES: usize = NONCE_BYTES + TERMS_BYTES;
/// The flag of a covenant derived from asset ids in internal byte order.
const IDS_INTERNAL: u8 = 0x10;
/// `OP_RETURN`, then a push of 59 bytes.
const NOTE_SCRIPT_PREFIX: [u8; 2] = [0x6a, NOTE_BYTES as u8];

type Aes256Ctr32 = ctr::Ctr32BE<aes::Aes256>;

/// A resting order's terms, as a note carries them.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NoteTerms {
    /// The asset asked for, display hex (lower case).
    pub receive: String,
    /// Atoms of `receive` asked for the whole amount locked.
    pub recv_atoms: u64,
    /// The refund's nLockTime.
    pub expiry: u32,
    /// The index of the order's maker key.
    pub maker_index: u32,
    /// The covenant was derived from asset ids in internal byte order.
    pub ids_internal: bool,
}

/// The 32-byte note key of the phrase whose signer is `signer`.
pub fn note_key(signer: &SwSigner) -> Result<[u8; 32], String> {
    let path = DerivationPath::from(
        NOTE_PATH.iter().map(|&index| ChildNumber::Hardened { index }).collect::<Vec<_>>(),
    );
    let xprv = signer.derive_xprv(&path).map_err(|e| format!("the note key: {e:?}"))?;
    note_key_from(&xprv.private_key.secret_bytes())
}

/// HKDF-SHA256 of the private key at the note path, with an empty salt and the note's label.
fn note_key_from(ikm: &[u8; 32]) -> Result<[u8; 32], String> {
    let mut key = [0u8; 32];
    hkdf::Hkdf::<sha2::Sha256>::new(Some(&[][..]), ikm)
        .expand(NOTE_INFO, &mut key)
        .map_err(|e| format!("the note key: {e}"))?;
    Ok(key)
}

/// The 47 bytes of `terms`, or `None` when a field does not fit the format.
pub fn encode_terms(terms: &NoteTerms) -> Option<[u8; TERMS_BYTES]> {
    let asset = terms.receive.to_ascii_lowercase();
    if asset.len() != 64 || !asset.bytes().all(|c| c.is_ascii_hexdigit()) {
        return None;
    }
    if terms.recv_atoms < 1 || terms.maker_index > 0xffff {
        return None;
    }
    let mut out = [0u8; TERMS_BYTES];
    out[0] = NOTE_VERSION | if terms.ids_internal { IDS_INTERNAL } else { 0 };
    for (i, b) in out[1..33].iter_mut().enumerate() {
        *b = u8::from_str_radix(&asset[2 * i..2 * i + 2], 16).ok()?;
    }
    out[33..41].copy_from_slice(&terms.recv_atoms.to_be_bytes());
    out[41..45].copy_from_slice(&terms.expiry.to_be_bytes());
    out[45..47].copy_from_slice(&(terms.maker_index as u16).to_be_bytes());
    Some(out)
}

/// The terms in 47 bytes, or `None` when they cannot be a note of this format.
pub fn decode_terms(b: &[u8]) -> Option<NoteTerms> {
    if b.len() != TERMS_BYTES {
        return None;
    }
    let flags = b[0];
    if flags & 0x0f != NOTE_VERSION || flags & !(0x0f | IDS_INTERNAL) != 0 {
        return None;
    }
    let recv_atoms = u64::from_be_bytes(b[33..41].try_into().ok()?);
    if recv_atoms < 1 {
        return None;
    }
    Some(NoteTerms {
        receive: hex(&b[1..33]),
        recv_atoms,
        expiry: u32::from_be_bytes(b[41..45].try_into().ok()?),
        maker_index: u16::from_be_bytes(b[45..47].try_into().ok()?) as u32,
        ids_internal: flags & IDS_INTERNAL != 0,
    })
}

/// AES-256-CTR over `data` in place, the counter block `nonce ‖ 00000000` (a 32-bit counter).
fn ctr_apply(key: &[u8; 32], nonce: &[u8; NONCE_BYTES], data: &mut [u8]) {
    let mut iv = [0u8; 16];
    iv[..NONCE_BYTES].copy_from_slice(nonce);
    Aes256Ctr32::new(key.into(), &iv.into()).apply_keystream(data);
}

/// The note of `terms` under `key`, with `nonce`; `None` when the terms do not fit the format.
pub fn seal_note_with(key: &[u8; 32], terms: &NoteTerms, nonce: [u8; NONCE_BYTES]) -> Option<[u8; NOTE_BYTES]> {
    let mut plain = encode_terms(terms)?;
    ctr_apply(key, &nonce, &mut plain);
    let mut out = [0u8; NOTE_BYTES];
    out[..NONCE_BYTES].copy_from_slice(&nonce);
    out[NONCE_BYTES..].copy_from_slice(&plain);
    Some(out)
}

/// The note of `terms` under `key`, with a fresh random nonce.
pub fn seal_note(key: &[u8; 32], terms: &NoteTerms) -> Result<[u8; NOTE_BYTES], String> {
    let mut nonce = [0u8; NONCE_BYTES];
    getrandom::getrandom(&mut nonce).map_err(|e| format!("the note's nonce: {e}"))?;
    seal_note_with(key, terms, nonce).ok_or_else(|| "the order's terms do not fit its note".to_string())
}

/// The terms in `note` under `key`, or `None` when it cannot be a note. Terms that decode are
/// only a candidate: they are kept only if they derive the order's script.
pub fn open_note(key: &[u8; 32], note: &[u8]) -> Option<NoteTerms> {
    if note.len() != NOTE_BYTES {
        return None;
    }
    let nonce: [u8; NONCE_BYTES] = note[..NONCE_BYTES].try_into().ok()?;
    let mut plain = [0u8; TERMS_BYTES];
    plain.copy_from_slice(&note[NONCE_BYTES..]);
    ctr_apply(key, &nonce, &mut plain);
    decode_terms(&plain)
}

/// The note an output's script carries (`OP_RETURN` and a push of exactly 59 bytes), or `None`.
pub fn note_of_script(spk: &[u8]) -> Option<&[u8]> {
    (spk.len() == 2 + NOTE_BYTES && spk[..2] == NOTE_SCRIPT_PREFIX).then(|| &spk[2..])
}

/// The script of a note's data output.
pub fn note_script(note: &[u8; NOTE_BYTES]) -> Vec<u8> {
    let mut s = NOTE_SCRIPT_PREFIX.to_vec();
    s.extend_from_slice(note);
    s
}

/// A maker key at an index: the covenant's `maker_prog` and the refund's x-only key, hex.
#[derive(Debug, Clone)]
pub struct MakerKey {
    pub program: String,
    pub x: String,
}

/// The covenant the terms of a note derive, beside the coin locked (`pay`, display hex, and
/// `sell` atoms) and with the maker key the note names, the asset ids in `ids_internal` order.
pub fn derive_order(pay: &str, sell: u64, terms: &NoteTerms, maker: &MakerKey, ids_internal: bool) -> Result<covd::DeriveOrder, String> {
    let (rate_num, rate_den) = covd::compute_rate(sell, terms.recv_atoms)?;
    let (asset_a, asset_b) = if ids_internal {
        (rev_hex(pay), rev_hex(&terms.receive))
    } else {
        (pay.to_string(), terms.receive.clone())
    };
    Ok(covd::DeriveOrder {
        asset_a,
        asset_b,
        rate_num,
        rate_den,
        min_lot: min_lot(sell),
        maker_prog: maker.program.clone(),
        maker_ver: 1,
        expiry_locktime: terms.expiry,
        maker_x: maker.x.clone(),
        internal_key: None, // NUMS: no maker key-path spend
    })
}

/// The covenant's partial-fill floor: 0.1% of the amount locked, at least 1 (consensus-frozen:
/// it is baked into the fill leaf, so every wallet derives it the same).
pub fn min_lot(sell: u64) -> u64 {
    (sell / 1000).max(1)
}

/// Result of matching a note's terms against an on-chain taproot scriptPubKey.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DerivedMatch {
    /// Whether the matched covenant leaf baked asset IDs in internal byte order.
    pub ids_internal: bool,
    /// True when the matched covenant used the pre-issuance-guard FILL leaf (reclaim only).
    pub legacy: bool,
}

/// Whether `terms` beside the coin locked derive `spk` exactly, and in which byte order /
/// leaf generation: the note's own byte-order flag first, then the other (the flag only orders
/// the search; the script decides). Checks the issuance-guarded leaf first, then the legacy
/// pre-guard leaf so pre-upgrade orders remain recoverable for refund.
pub fn terms_derive(pay: &str, sell: u64, terms: &NoteTerms, maker: &MakerKey, spk: &[u8]) -> Option<DerivedMatch> {
    for ids_internal in [terms.ids_internal, !terms.ids_internal] {
        let Ok(order) = derive_order(pay, sell, terms, maker, ids_internal) else { continue };
        if covd::derive_taptree(&order).is_ok_and(|t| t.script_pubkey == spk) {
            return Some(DerivedMatch { ids_internal, legacy: false });
        }
        if covd::derive_legacy_taptree(&order).is_ok_and(|t| t.script_pubkey == spk) {
            return Some(DerivedMatch { ids_internal, legacy: true });
        }
    }
    None
}

/// An order a note rebuilds: the funding's covenant output and the terms that derive its script.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FoundOrder {
    pub fund_txid: Txid,
    pub fund_vout: u32,
    /// The asset locked, display hex.
    pub pay: String,
    /// The atoms the funding locked.
    pub sell_atoms: u64,
    pub terms: NoteTerms,
    /// The byte order of the asset ids the covenant was derived from (what the script says).
    pub ids_internal: bool,
    /// True when the funded script used the pre-issuance-guard FILL leaf (reclaim only).
    pub legacy: bool,
    pub spk_hex: String,
}

/// The orders the wallet's notes rebuild from `txs`, the transactions the wallet paid from. For
/// each one that carries a note, the note's terms are tried against every taproot output beside
/// it with an explicit asset and amount whose script `known` does not hold; an order is kept only
/// when they derive that output's very script. A note that does not open, names a maker key the
/// wallet cannot derive, or derives no script beside it, rebuilds nothing.
pub fn orders_from_notes<'a>(
    txs: impl IntoIterator<Item = (Txid, &'a Transaction)>,
    open: impl Fn(&[u8]) -> Option<NoteTerms>,
    maker_at: impl Fn(u32) -> Option<MakerKey>,
    known: &HashSet<String>,
) -> Vec<FoundOrder> {
    let mut out = Vec::new();
    for (txid, tx) in txs {
        let notes: Vec<&[u8]> = tx.output.iter().filter_map(|o| note_of_script(o.script_pubkey.as_bytes())).collect();
        if notes.is_empty() {
            continue;
        }
        let mut locks: Vec<(u32, String, u64, &[u8])> = Vec::new();
        for (n, o) in tx.output.iter().enumerate() {
            let spk = o.script_pubkey.as_bytes();
            if spk.len() != 34 || spk[0] != 0x51 || spk[1] != 0x20 || known.contains(&hex(spk)) {
                continue;
            }
            if let (confidential::Asset::Explicit(a), confidential::Value::Explicit(v)) = (o.asset, o.value) {
                locks.push((n as u32, a.to_string(), v, spk));
            }
        }
        for note in notes {
            if locks.is_empty() {
                break;
            }
            let Some(terms) = open(note) else { continue };
            let Some(maker) = maker_at(terms.maker_index) else { continue };
            let hit = locks.iter().enumerate().find_map(|(i, (_, pay, sell, spk))| {
                if pay.eq_ignore_ascii_case(&terms.receive) {
                    return None;
                }
                terms_derive(pay, *sell, &terms, &maker, spk).map(|m| (i, m))
            });
            if let Some((i, matched)) = hit {
                let (vout, pay, sell, spk) = locks.remove(i);
                out.push(FoundOrder {
                    fund_txid: txid,
                    fund_vout: vout,
                    pay,
                    sell_atoms: sell,
                    terms,
                    ids_internal: matched.ids_internal,
                    legacy: matched.legacy,
                    spk_hex: hex(spk),
                });
            }
        }
    }
    out
}

/// A 32-byte id between display and internal byte order (the reversal is its own inverse).
pub fn rev_hex(h: &str) -> String {
    let b = h.as_bytes();
    b.chunks(2).rev().map(|c| std::str::from_utf8(c).unwrap_or("")).collect()
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    const PHRASE: &str = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about";
    const OTHER: &str = "exist carry drive collect lend cereal occur much tiger just involve mean";

    // order-note.test.mjs: the vector every wallet that reads or writes these notes reproduces.
    const VECTOR_KEY: &str = "bc8917af3bac27072007449509536b32f3fa880a51f028de07230c8b99055227";
    const VECTOR_NONCE: &str = "000102030405060708090a0b";
    const VECTOR_NOTE: &str = "000102030405060708090a0bd565364d37716fb0bea8364b714dc8e29536f36bafcb12dcec3c4e69cf5e0903d95560de5d1ace26969232e32ceba9";

    /// order-note.test.mjs `ids(k)`: 32 bytes k, k+1, … as hex.
    fn ids(k: u8) -> String {
        (0..32u8).map(|i| format!("{:02x}", k.wrapping_add(i))).collect()
    }

    /// order-note.test.mjs TERMS: B asked, 9,000,000 atoms, a day after median time 1794465000
    /// (orderExpiryTime), maker key 3, internal byte order.
    fn vector_terms() -> NoteTerms {
        NoteTerms { receive: ids(0x80), recv_atoms: 9_000_000, expiry: 1_794_465_000 + 86_400, maker_index: 3, ids_internal: true }
    }

    fn unhex(s: &str) -> Vec<u8> {
        (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap()).collect()
    }

    fn key_of(phrase: &str) -> [u8; 32] {
        note_key(&SwSigner::new(phrase, false).unwrap()).unwrap()
    }

    #[test]
    fn the_key_is_the_web_wallets() {
        assert_eq!(NOTE_INFO, b"sequentia/resting-order-note/v1");
        let k = key_of(PHRASE);
        assert_eq!(hex(&k), VECTOR_KEY);
        // The label makes a key of its own, never the path's key itself.
        let path = DerivationPath::from(NOTE_PATH.iter().map(|&index| ChildNumber::Hardened { index }).collect::<Vec<_>>());
        let child = SwSigner::new(PHRASE, false).unwrap().derive_xprv(&path).unwrap();
        assert_ne!(k, child.private_key.secret_bytes());
        // An empty salt is HKDF's default salt (HashLen zeros): the same key either way.
        let mut by_default = [0u8; 32];
        hkdf::Hkdf::<sha2::Sha256>::new(None, &child.private_key.secret_bytes()).expand(NOTE_INFO, &mut by_default).unwrap();
        assert_eq!(by_default, k);
        // One key per phrase.
        assert_ne!(key_of(OTHER), k);
    }

    #[test]
    fn a_fixed_nonce_gives_the_web_wallets_note() {
        let key: [u8; 32] = unhex(VECTOR_KEY).try_into().unwrap();
        let nonce: [u8; 12] = unhex(VECTOR_NONCE).try_into().unwrap();
        let note = seal_note_with(&key, &vector_terms(), nonce).unwrap();
        assert_eq!(note.len(), 59);
        assert_eq!(hex(&note[..12]), VECTOR_NONCE, "the nonce is stored in the clear");
        assert_eq!(hex(&note), VECTOR_NOTE);
        // The note the web wallet wrote opens here to its terms.
        assert_eq!(open_note(&key, &unhex(VECTOR_NOTE)), Some(vector_terms()));
        // And the key from the phrase opens it too.
        assert_eq!(open_note(&key_of(PHRASE), &note), Some(vector_terms()));
    }

    #[test]
    fn a_second_vector_from_the_web_wallets_code() {
        // Made by sequentia-web-wallet's order-note.js (noteKeyBytes, encodeTerms, sealNote) for the
        // other phrase: display byte order, a height lock, the largest key index and amount.
        let terms = NoteTerms { receive: ids(0xf0), recv_atoms: u64::MAX, expiry: 4_321, maker_index: 65_535, ids_internal: false };
        let key = key_of(OTHER);
        assert_eq!(hex(&key), "5313ae9673e848d82e23547943a8d3220a3fc43a83bb4cd68a6afc9626eda4c1");
        assert_eq!(
            hex(&encode_terms(&terms).unwrap()),
            "01f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff000102030405060708090a0b0c0d0e0fffffffffffffffff000010e1ffff"
        );
        let note = "f0e1d2c3b4a5968778695a4beb9aa003b22a8fff06a41e2b9588de5b23b016bc6e5bd14a5e0b01a1d8849c9a4deec7b77f9d557bda50d60907de8c";
        let nonce: [u8; 12] = unhex("f0e1d2c3b4a5968778695a4b").try_into().unwrap();
        assert_eq!(hex(&seal_note_with(&key, &terms, nonce).unwrap()), note);
        assert_eq!(open_note(&key, &unhex(note)), Some(terms));
        assert_ne!(open_note(&key_of(PHRASE), &unhex(note)), open_note(&key, &unhex(note)));
    }

    #[test]
    fn the_vectors_terms_derive_the_web_wallets_covenant() {
        // Pre-issuance-guard (Gen 1) vector: sell 100.0 of A for 9,000,000 of B, time lock,
        // internal byte order. terms_derive recovers it as legacy=true, ids_internal=true.
        let x = "a0434d9e47f3c86235477c7b1ae6ae5d3442d49b1943c2b752a68e2a47e247c7";
        let legacy_spk = unhex("5120683ec5af4bb786fe06462e6bdc20f05c006a7c34de8079592f1e966594a00eb1");
        let maker = MakerKey { program: x.into(), x: x.into() };
        assert_eq!(
            terms_derive(&ids(0x10), 100_00000000, &vector_terms(), &maker, &legacy_spk),
            Some(DerivedMatch { ids_internal: true, legacy: true })
        );
        // Another amount locked, or the flag's other byte order alone, derives another script.
        assert_eq!(terms_derive(&ids(0x10), 100_00000001, &vector_terms(), &maker, &legacy_spk), None);
        let display_order = derive_order(&ids(0x10), 100_00000000, &vector_terms(), &maker, false).unwrap();
        let display_legacy_spk = covd::derive_legacy_taptree(&display_order).unwrap().script_pubkey;
        assert_ne!(display_legacy_spk, legacy_spk);
        // Gen 0 display-order legacy vector recovers as ids_internal=false, legacy=true.
        assert_eq!(
            terms_derive(&ids(0x10), 100_00000000, &vector_terms(), &maker, &display_legacy_spk),
            Some(DerivedMatch { ids_internal: false, legacy: true })
        );
        // Guarded internal-order (Gen 2) vector recovers as ids_internal=true, legacy=false.
        let guarded_order = derive_order(&ids(0x10), 100_00000000, &vector_terms(), &maker, true).unwrap();
        let guarded_spk = covd::derive_taptree(&guarded_order).unwrap().script_pubkey;
        assert_ne!(guarded_spk, legacy_spk);
        assert_eq!(
            terms_derive(&ids(0x10), 100_00000000, &vector_terms(), &maker, &guarded_spk),
            Some(DerivedMatch { ids_internal: true, legacy: false })
        );
    }

    #[test]
    fn the_terms_layout() {
        let t = encode_terms(&vector_terms()).unwrap();
        assert_eq!(t.len(), 47);
        assert_eq!(t[0], 0x11, "version 1, internal byte order");
        assert_eq!(hex(&t[1..33]), ids(0x80));
        assert_eq!(hex(&t[33..41]), "0000000000895440");
        assert_eq!(u32::from_be_bytes(t[41..45].try_into().unwrap()), 1_794_551_400);
        assert_eq!(hex(&t[45..47]), "0003");
        assert_eq!(decode_terms(&t), Some(vector_terms()));
        assert_eq!(encode_terms(&NoteTerms { ids_internal: false, ..vector_terms() }).unwrap()[0], 0x01);
        // Upper-case hex is the same asset.
        assert_eq!(encode_terms(&NoteTerms { receive: ids(0x80).to_uppercase(), ..vector_terms() }), Some(t));
        // What does not fit has no note.
        assert_eq!(encode_terms(&NoteTerms { maker_index: 65_536, ..vector_terms() }), None);
        assert!(encode_terms(&NoteTerms { maker_index: 65_535, ..vector_terms() }).is_some());
        assert_eq!(encode_terms(&NoteTerms { receive: "BTC".into(), ..vector_terms() }), None);
        assert_eq!(encode_terms(&NoteTerms { receive: "zz".repeat(32), ..vector_terms() }), None);
        assert_eq!(encode_terms(&NoteTerms { recv_atoms: 0, ..vector_terms() }), None);
        // Another version, or a flag bit this format does not know, is not a note.
        let mut v2 = t;
        v2[0] = 0x12;
        assert_eq!(decode_terms(&v2), None);
        let mut extra = t;
        extra[0] = 0x31;
        assert_eq!(decode_terms(&extra), None);
        let mut nothing = t;
        nothing[33..41].fill(0);
        assert_eq!(decode_terms(&nothing), None, "an order asks for something");
        assert_eq!(decode_terms(&t[..46]), None);
    }

    #[test]
    fn two_orders_at_the_same_terms_carry_unrelated_notes() {
        let key = key_of(PHRASE);
        let (a, b) = (seal_note(&key, &vector_terms()).unwrap(), seal_note(&key, &vector_terms()).unwrap());
        assert_ne!(a[..12], b[..12]);
        let same = a[12..].iter().zip(&b[12..]).filter(|(x, y)| x == y).count();
        assert!(same < 10, "ciphertexts share {same} of 47 bytes");
        assert_eq!(open_note(&key, &a), Some(vector_terms()));
        assert_eq!(open_note(&key, &b), Some(vector_terms()));
    }

    #[test]
    fn another_wallets_key_opens_a_note_to_nothing_usable() {
        let note = seal_note(&key_of(PHRASE), &vector_terms()).unwrap();
        assert_ne!(open_note(&key_of(OTHER), &note), Some(vector_terms()));
        assert_eq!(open_note(&key_of(PHRASE), &note[..58]), None);
    }

    #[test]
    fn a_note_is_read_only_from_a_59_byte_data_output() {
        let n = [0xabu8; 59];
        let s = note_script(&n);
        assert_eq!(hex(&s[..2]), "6a3b");
        assert_eq!(note_of_script(&s), Some(&n[..]));
        let mut short = vec![0x6a, 0x3a];
        short.extend_from_slice(&[0xab; 58]);
        assert_eq!(note_of_script(&short), None);
        let mut long = s.clone();
        long.push(0);
        assert_eq!(note_of_script(&long), None);
        let mut taproot = vec![0x51, 0x20];
        taproot.extend_from_slice(&[0xab; 32]);
        assert_eq!(note_of_script(&taproot), None);
        assert_eq!(note_of_script(&[]), None);
    }
}
