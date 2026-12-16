//! Max on the Send screen, for the asset the network's fee is paid in (the Sequence token).
//!
//! The figure the Send screen shows for that asset, what Max fills and what the review shows are
//! one number, read from one list ([`send_coins`]): the wallet's coins of the asset that are in a
//! block, and its own change not in a block yet. A payment from someone else that is not in a
//! block yet is in neither: it is shown as arriving and is not spent. Max hands the kit exactly
//! that list and drains it to one address in the clear ([`drain`]): every coin of the list goes
//! in, and all of it, less the fee, goes to the address, with no change output.

use anyhow::{anyhow, Result};
use lwk_wollet::elements::{Address, AssetId, OutPoint, Transaction, TxOut, Txid};
use lwk_wollet::{TxBuilder, Wollet};

/// The coins behind the Send screen's figure for one asset, and what is arriving beside them.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SendCoins {
    /// The coins Max spends: in a block, or the wallet's own change.
    pub coins: Vec<(OutPoint, u64)>,
    /// What they hold: the figure.
    pub atoms: u64,
    /// Someone else's payments not in a block yet: shown as arriving, never spent.
    pub arriving: u64,
}

/// [`SendCoins`] of `asset` in `wollet`. A coin not in a block is the wallet's own change only
/// when nobody else can replace its transaction: every input of it is the wallet's, and each of
/// those is in a block or is itself such a coin, down to a block. A transaction that only lowers
/// the wallet's balance is not enough (the side of a swap paying this wallet can still replace
/// its own payment): such a coin is arriving.
pub fn send_coins(wollet: &Wollet, asset: AssetId) -> Result<SendCoins> {
    use std::collections::HashMap;
    // Each transaction the wallet holds: its height, and for each input the transaction it spends
    // when the input is the wallet's (None: someone else's).
    let held: HashMap<Txid, (Option<u32>, Vec<Option<Txid>>)> = wollet
        .transactions()
        .map_err(|e| anyhow!("{e:?}"))?
        .into_iter()
        .map(|t| {
            let ins = t.inputs.iter().zip(t.tx.input.iter()).map(|(m, i)| m.as_ref().map(|_| i.previous_output.txid)).collect();
            (t.txid, (t.height, ins))
        })
        .collect();
    fn own(txid: &Txid, depth: u32, held: &HashMap<Txid, (Option<u32>, Vec<Option<Txid>>)>, memo: &mut HashMap<Txid, bool>) -> bool {
        if let Some(v) = memo.get(txid) {
            return *v;
        }
        memo.insert(*txid, false);
        let ok = match held.get(txid) {
            None => false,
            Some((Some(_), _)) => true,
            Some((None, ins)) => {
                depth < 25
                    && !ins.is_empty()
                    && ins.iter().all(|i| matches!(i, Some(prev) if own(prev, depth + 1, held, memo)))
            }
        };
        memo.insert(*txid, ok);
        ok
    }
    let mut memo = HashMap::new();
    let mut out = SendCoins::default();
    for u in wollet.spendable_utxos().map_err(|e| anyhow!("{e:?}"))? {
        if u.unblinded.asset != asset {
            continue;
        }
        if u.height.is_some() || own(&u.outpoint.txid, 0, &held, &mut memo) {
            out.coins.push((u.outpoint, u.unblinded.value));
            out.atoms += u.unblinded.value;
        } else {
            out.arriving += u.unblinded.value;
        }
    }
    Ok(out)
}

/// The kit's drain of exactly `coins` to `address` (an address in the clear): the builder, for the
/// caller to set the fee on and finish.
pub fn drain(network: lwk_wollet::Network, address: &Address, coins: &SendCoins) -> Result<TxBuilder> {
    if address.blinding_pubkey.is_some() {
        return Err(anyhow!("Max sends to an address in the clear"));
    }
    if coins.coins.is_empty() {
        return Err(anyhow!("nothing to send"));
    }
    Ok(TxBuilder::new(network)
        .drain_lbtc_wallet()
        .drain_lbtc_to(address.clone())
        .set_wallet_utxos(coins.coins.iter().map(|(o, _)| *o).collect()))
}

/// Whether `o` is the kit's carrier: the one output a drain of a coin whose blinding does not
/// cancel gains, a bare `OP_RETURN` (its script exactly the byte `6a`) with a confidential value
/// that commits to nothing and no nonce. It pays no one and burns nothing: the payment and the fee
/// are still exactly the coins spent, which the caller checks against the figure.
pub fn is_carrier(o: &TxOut) -> bool {
    o.script_pubkey.as_bytes() == [0x6a] && o.value.is_confidential() && o.nonce.is_null()
}

/// Every check a drain passes before it is shown: it spends exactly the coins behind the figure
/// ([`spends_exactly`]), it is one payment to `to`, its fee and at most one carrier ([`drained`]),
/// and the payment and the fee are the figure to the atom. What it pays and its fee.
pub fn checked_drain(tx: &Transaction, coins: &SendCoins, to: &Address) -> Result<(u64, u64)> {
    spends_exactly(tx, coins)?;
    let (amount, fee) = drained(tx, to)?;
    if amount + fee != coins.atoms {
        return Err(anyhow!("the drain pays {amount} and {fee}, not the {} behind the figure", coins.atoms));
    }
    Ok((amount, fee))
}

/// Whether a built drain spends exactly the coins behind the figure, no more and no fewer.
pub fn spends_exactly(tx: &Transaction, coins: &SendCoins) -> Result<()> {
    let mut ins: Vec<OutPoint> = tx.input.iter().map(|i| i.previous_output).collect();
    let mut listed: Vec<OutPoint> = coins.coins.iter().map(|(o, _)| *o).collect();
    ins.sort();
    listed.sort();
    if ins != listed {
        return Err(anyhow!("the drain spends {} coin(s), not the {} behind the figure", ins.len(), listed.len()));
    }
    Ok(())
}

/// What a built drain pays `to` and its fee, read from the transaction itself: one payment to `to`,
/// the fee, and at most one carrier ([`is_carrier`]); anything else is not a drain. The carrier is
/// never counted as a payment or a recipient.
pub fn drained(tx: &Transaction, to: &Address) -> Result<(u64, u64)> {
    let spk = to.script_pubkey();
    let pays: Vec<&TxOut> = tx.output.iter().filter(|o| o.script_pubkey == spk).collect();
    let fee: u64 = tx.output.iter().filter(|o| o.is_fee()).filter_map(|o| o.value.explicit()).sum();
    let carriers = tx.output.iter().filter(|o| !o.is_fee() && o.script_pubkey != spk && is_carrier(o)).count();
    let others = tx.output.iter().filter(|o| !o.is_fee() && o.script_pubkey != spk && !is_carrier(o)).count();
    if pays.len() != 1 || others != 0 || carriers > 1 {
        return Err(anyhow!(
            "the drain has {} payment(s), {carriers} carrier(s) and {others} other output(s)",
            pays.len()
        ));
    }
    let amount = pays[0].value.explicit().ok_or_else(|| anyhow!("the drain's payment is not explicit"))?;
    Ok((amount, fee))
}

#[cfg(test)]
mod tests {
    use super::*;
    use lwk_wollet::elements::confidential::{Asset, Nonce, Value};
    use lwk_wollet::elements::hashes::Hash as _;
    use lwk_wollet::elements::{AddressParams, LockTime, Script, TxOutWitness};

    fn out(asset: AssetId, value: u64, to: &Address) -> TxOut {
        TxOut {
            asset: Asset::Explicit(asset),
            value: Value::Explicit(value),
            nonce: Nonce::Null,
            script_pubkey: to.script_pubkey(),
            witness: TxOutWitness::default(),
        }
    }

    /// A drain is one payment to the address and its fee, nothing else: what it pays and its fee are
    /// read from it; a transaction with change, or with no payment to the address, is not a drain.
    #[test]
    fn a_drain_is_one_payment_and_its_fee() {
        let asset = AssetId::from_slice(&[1; 32]).unwrap();
        let to = Address::p2sh(&Script::from(vec![0x51]), None, &AddressParams::ELEMENTS);
        let change = Address::p2sh(&Script::from(vec![0x52]), None, &AddressParams::ELEMENTS);
        let tx = |output: Vec<TxOut>| Transaction { version: 2, lock_time: LockTime::ZERO, input: vec![], output };
        assert_eq!(drained(&tx(vec![out(asset, 9_000, &to), TxOut::new_fee(300, asset)]), &to).unwrap(), (9_000, 300));
        assert!(drained(&tx(vec![out(asset, 9_000, &to), out(asset, 50, &change), TxOut::new_fee(300, asset)]), &to).is_err());
        assert!(drained(&tx(vec![out(asset, 9_000, &change), TxOut::new_fee(300, asset)]), &to).is_err());
    }

    /// A drain spends exactly the coins behind the figure: one coin more, or one fewer, is refused.
    #[test]
    fn a_drain_spends_exactly_the_coins_behind_the_figure() {
        use lwk_wollet::elements::{Sequence, TxIn, TxInWitness};
        let op = |n: u8| OutPoint::new(Txid::from_slice(&[n; 32]).unwrap(), 0);
        let input = |o: OutPoint| TxIn {
            previous_output: o,
            is_pegin: false,
            script_sig: Script::new(),
            sequence: Sequence::MAX,
            asset_issuance: Default::default(),
            witness: TxInWitness::default(),
        };
        let tx = |ins: Vec<OutPoint>| Transaction {
            version: 2,
            lock_time: LockTime::ZERO,
            input: ins.into_iter().map(input).collect(),
            output: vec![],
        };
        let coins = SendCoins { coins: vec![(op(1), 5), (op(2), 7)], atoms: 12, arriving: 0 };
        spends_exactly(&tx(vec![op(2), op(1)]), &coins).unwrap();
        assert!(spends_exactly(&tx(vec![op(1), op(2), op(3)]), &coins).is_err(), "one more");
        assert!(spends_exactly(&tx(vec![op(1)]), &coins).is_err(), "one fewer");
    }

    /// The kit's carrier: a bare `OP_RETURN` with a confidential value and no nonce, at most one,
    /// is accepted beside the payment and the fee and counted as neither; an `OP_RETURN` with data,
    /// one with an explicit value, one with a nonce, or two carriers are not a drain.
    #[test]
    fn a_drain_may_carry_one_bare_confidential_op_return() {
        use lwk_wollet::elements::secp256k1_zkp::{Generator, PedersenCommitment, Secp256k1, Tag, Tweak};
        let asset = AssetId::from_slice(&[1; 32]).unwrap();
        let to = Address::p2sh(&Script::from(vec![0x51]), None, &AddressParams::ELEMENTS);
        let tx = |output: Vec<TxOut>| Transaction { version: 2, lock_time: LockTime::ZERO, input: vec![], output };
        let secp = Secp256k1::new();
        let generator = Generator::new_blinded(&secp, Tag::from([2; 32]), Tweak::from_slice(&[3; 32]).unwrap());
        let commitment = PedersenCommitment::new(&secp, 0, Tweak::from_slice(&[4; 32]).unwrap(), generator);
        let carrier = |script: Vec<u8>| TxOut {
            asset: Asset::Explicit(asset),
            value: Value::Confidential(commitment),
            nonce: Nonce::Null,
            script_pubkey: Script::from(script),
            witness: TxOutWitness::default(),
        };
        let pay = out(asset, 9_000, &to);
        let fee = TxOut::new_fee(300, asset);
        assert!(is_carrier(&carrier(vec![0x6a])));
        assert_eq!(drained(&tx(vec![pay.clone(), carrier(vec![0x6a]), fee.clone()]), &to).unwrap(), (9_000, 300));
        // Near misses.
        assert!(drained(&tx(vec![pay.clone(), carrier(vec![0x6a, 0x01, 0x00]), fee.clone()]), &to).is_err(), "data");
        let mut explicit = carrier(vec![0x6a]);
        explicit.value = Value::Explicit(0);
        assert!(drained(&tx(vec![pay.clone(), explicit, fee.clone()]), &to).is_err(), "an explicit value");
        let mut with_nonce = carrier(vec![0x6a]);
        with_nonce.nonce = Nonce::Explicit([5; 32]);
        assert!(drained(&tx(vec![pay.clone(), with_nonce, fee.clone()]), &to).is_err(), "a nonce");
        assert!(
            drained(&tx(vec![pay, carrier(vec![0x6a]), carrier(vec![0x6a]), fee]), &to).is_err(),
            "two carriers"
        );
    }
}
