// ---------------------------------------------------------------------------
// paylock.dart: an asset traded for on-chain bitcoin with the payment lock, the taker's side. The
// twin of the web wallet's paylock.js, step for step and in its words; what one changes the other
// changes too.
//
// The seller locks the asset in a taproot output. The buyer takes it with proof that Bitcoin mined
// an ordinary payment to the seller; if nobody pays by a Bitcoin height D, the seller takes the
// asset back 60 Sequentia blocks later. There is no secret and no Bitcoin script on the buyer's
// side. The rule is in the node's doc/sequentia/bitcoin-payment-proof.md, section 8.
//
//   the taker buys                               the taker sells
//   -> terms_request{pay_lock:{buyer}}           -> terms_request{pay_lock:{seller, receive_key}}
//   <- pay_lock_terms{terms}                     <- pay_lock_terms{terms}
//   the user confirms                            the user confirms
//   -> pay_lock_accept
//   <- pay_lock_locked{txid, vout}               -> pay_lock_locked{txid, vout}
//   the wallet checks the lock, then pays        the maker checks the lock, then pays
//
// What keeps it safe:
//  - No signed payment leaves the wallet before the lock passes every check.
//  - Every step that moves value is written to storage before it is taken, and a write that fails
//    stops the swap before the step.
//  - After the confirmation no message is needed: a closed app resumes from its record, and finds
//    the lock on chain by the script the terms make.
//  - The completion services hold no key. A claim pays this wallet whoever completes it, and the
//    wallet completes it by itself too whenever it is open. The payment's cancel stays in the
//    wallet: a service run by someone who also sells could use it when the price moves.
//
// No Flutter here: everything comes through the context (paylock_host.dart is the live one), so the
// tests and the proof on real nodes (tool/paylock_regtest_taker.dart) run this same file.
// ---------------------------------------------------------------------------

import 'dart:async';
import 'dart:convert';
import 'dart:math';

/// Bitcoin blocks before D: later than this the wallet no longer pays (a payment that confirms
/// after D buys nothing).
const int kPayMargin = 3;

/// From this many blocks before D an unconfirmed payment is taken back.
const int kCancelMargin = 2;

/// How long the review waits for an answer. The maker keeps the slice for this taker three minutes.
const Duration kConfirmFor = Duration(seconds: 150);

/// How far above Bitcoin's tip a maker's deadline may be: it bounds how long a lock can hold.
const int kMaxDeadline = 24;

/// A payment this deep is no longer watched by its seller.
const int kPaidConfs = 6;

/// A claim's virtual size with the heaviest proof the fees are priced for.
const int _claimVsize = 750;
const int _claimFeeHeadroom = 2;

/// A refund's fees, as multiples of the going one: it is signed hours before it is sent.
const List<int> _refundFees = [2, 10];

/// Where a swap stands. Each is written before the step it names.
class PL {
  static const agreed = 'agreed'; // confirmed by the user, nothing committed by this wallet
  static const locking = 'locking'; // seller: the lock is signed, and sent or about to be
  static const paying = 'paying'; // buyer: the payment is signed, and sent or about to be
  static const paid = 'paid'; // the payment is out (buyer) or confirmed (seller)
  static const done = 'done'; // buyer: the asset is here; seller: the bitcoin is
  static const refunded = 'refunded'; // seller: the asset is home
  static const cancelled = 'cancelled'; // buyer: nothing was paid, or the payment was taken back
  static const lost = 'lost'; // buyer: the payment confirmed after the deadline
}

/// What the core's error says when the BTC is there and set aside for the wallet's other swaps.
const kSetAside = 'set-aside';

/// How long after its deadline sellers refuse the UTXOs of a purchase nobody paid (their own setting: a
/// day unless they changed it).
const _asideAfter = Duration(hours: 24);

/// Why the seller did not lock, for the user. [said] is the courier's error, which names the maker's code.
String? payLockRefusedWhy(String said) {
  for (final e in const {
    'utxo_busy': 'The seller sees this BTC set aside for another swap that is still open. Try again when that swap ends, or swap with other BTC. Nothing was spent.',
    'utxo_unpaid': 'An earlier swap with this BTC was not paid in time, so sellers do not accept it again for a day. You can swap with other BTC. Nothing was spent.',
    'utxo_unknown': 'Many swaps are going unpaid right now, and the seller could not tell where this BTC came from. Try again later, or swap with BTC you have held for longer. Nothing was spent.',
    'utxo_spent': 'The seller does not see this BTC as available. If you have just received or moved it, wait for one confirmation and try again. Nothing was spent.',
  }.entries) {
    if (said.contains(e.key)) return e.value;
  }
  return null;
}

const _ended = {PL.done, PL.refunded, PL.cancelled, PL.lost};

/// One swap, as it is stored: the web wallet's record.
typedef PayLockRecord = Map<String, dynamic>;

bool payLockEnded(PayLockRecord s) => _ended.contains(s['status']);

/// The maker does not speak the payment lock. Nothing is committed: trade the hash-locked way.
/// [reply] is what it answered instead, if anything.
class PayLockUnsupported implements Exception {
  PayLockUnsupported([this.reply]);
  final Map<String, dynamic>? reply;
  @override
  String toString() => 'the maker does not support the payment lock';
}

/// The driving stopped (the wallet closed or was exchanged); the swap goes on from its record.
class PayLockHalted implements Exception {
  @override
  String toString() => 'stopped: the swap goes on from its record';
}

class PayLockException implements Exception {
  PayLockException(this.message);
  final String message;
  @override
  String toString() => message;
}

typedef PayLockTxStatus = ({bool known, bool confirmed, int? height, String? blockHash, int? anchorHeight});
typedef PayLockOutspend = ({bool known, bool spent, bool confirmed, String? txid});
typedef PayLockPaid = ({String txid, int vout, int value, bool confirmed, int? height});
typedef PayLockPoint = ({String txid, int vout});
typedef PayLockScript = ({String spk, String receiveAddress, String receiveSpk});
typedef PayLockSigned = ({String hex, String txid, List<String> inputs, String cancelHex, String cancelTxid});
/// A UTXO (`txid:vout`) set aside for one lock, and its owner's signature.
typedef PayLockAsideCoin = ({String coin, String sig});
typedef PayLockBuilt = ({String hex, String txid, int vout});
typedef PayLockSwapKeys = ({String buyer, String seller, String receiveKey});

/// The Bitcoin chain and this wallet's coins on it.
abstract class PayLockBtc {
  Future<int> tipHeight();
  Future<String> blockHash(int height);
  Future<String> header(int height);
  Future<List<String>> blockTxids(String hash);
  Future<String> txHex(String txid);
  Future<PayLockTxStatus> txStatus(String txid);
  Future<List<PayLockPaid>> paymentsTo(PayLockScript to);
  Future<PayLockOutspend> outspend(String txid, int vout);

  /// Throws, in words for the user, when the confirmed coins that are not [held] cannot pay [sats];
  /// with [kSetAside] when they would with the held ones.
  Future<void> ensure(int sats, List<String> held);

  /// Signs the payment of [terms] and its cancel, from the UTXOs set [aside] for it or others that are
  /// not [held]. Sends nothing.
  Future<PayLockSigned> pay(String terms, List<String> held, List<String> aside);

  /// Picks the UTXOs that will pay [terms], none of them [held], and signs that they are set aside for
  /// that lock and for [maker]. Moves nothing.
  Future<List<PayLockAsideCoin>> setAside(String terms, String maker, List<String> held);

  /// Signs the move of a payment out of the lock's receiving script. Sends nothing.
  Future<String> collect(int index, String terms, PayLockPaid paid);
  Future<String> broadcast(String hex);
}

/// The Sequentia chain and this wallet's coins on it.
abstract class PayLockSeq {
  Future<PayLockTxStatus> txStatus(String txid);
  Future<int> blockTime(String txid);
  Future<int?> tipAnchor();
  Future<List<PayLockPoint>> findLock(String spk);
  Future<String> txHex(String txid);
  Future<PayLockOutspend> outspend(String txid, int vout);

  /// A fee in atoms of [asset] at the node's rate; throws when it takes no fee in it.
  Future<int> feeAtoms(String asset, int vsize);

  /// Builds and signs the lock from coins a buyer accepts: [refused] names, of the transactions a
  /// lock would spend coins of, those a buyer would refuse. Sends nothing.
  Future<PayLockBuilt> buildLock(String terms, Future<Set<String>> Function(List<String> txids) refused);
  Future<void> broadcast(String hex);
}

/// The kit's half: keys, scripts, checks and signatures (ambra_core's paylock.rs).
abstract class PayLockKit {
  Future<PayLockSwapKeys> keys(int index);
  Future<PayLockScript> scripts(String terms);
  Future<List<String>> check(String terms, String lockTx, int vout, int lockAnchor, int btcTip);
  Future<int> topFee(String claim, int value);
  Future<String> signClaim(int index, String terms, String lockTx, int vout, int fee);
  Future<String> signRefund(int index, String terms, String lockTx, int vout, int fee);
  Future<String> complete(String terms, String claim,
      {required int height, required List<String> headers, required List<String> txids, required String coinbase, required String payment, required int lockAnchor});
  String txid(String hex);
  Future<String> sealNote(String lock, String note);
}

/// A sealed session with the maker (cross_courier.dart).
abstract class PayLockSession {
  /// The key the maker's offer is signed with, hex.
  String get maker;
  Future<void> send(Map<String, dynamic> msg);

  /// The next message of one of [types].
  Future<Map<String, dynamic>> recv(List<String> types, Duration timeout);
  Future<void> fail(String code, String message);
  Future<void> close();
}

/// Where the records are kept. [save] throws when it did not write.
abstract class PayLockStore {
  Future<List<PayLockRecord>> load();
  Future<void> save(List<PayLockRecord> records);
}

/// A completion service: its address, and a token when it asks for one.
class PayLockServiceAt {
  const PayLockServiceAt(this.url, {this.token});
  final String url;
  final String? token;
}

/// Asks a service; throws with its own words on a refusal.
typedef PayLockAsk = Future<Map<String, dynamic>> Function(PayLockServiceAt service, String method, String path, [Map<String, dynamic>? body]);

/// What the user answers to the review.
enum PayLockAnswer { yes, no, late }

/// What the user asked for: compared with the terms a maker sends.
class PayLockWant {
  const PayLockWant({required this.asset, required this.atoms, required this.sats, this.buyer, this.seller, this.receiveKey});
  final String asset;
  final int atoms;
  final int sats;
  final String? buyer, seller, receiveKey;
}

final _hex64 = RegExp(r'^[0-9a-f]{64}$');

/// Compares the maker's terms with the trade the user asked for and with this side's own keys.
/// Returns why they are refused, or null. The script itself is rebuilt from the terms.
String? payLockTermsRefusal(Object? terms, PayLockWant want, int tip) {
  if (terms is! Map) return 'no terms';
  final t = terms;
  for (final k in ['atoms', 'price_sat', 'floor', 'deadline', 'refund_at']) {
    final v = t[k];
    if (v is! int || v <= 0) return "the terms' $k is not a usable number";
  }
  if ('${t['asset']}'.toLowerCase() != want.asset.toLowerCase() || t['atoms'] != want.atoms || t['price_sat'] != want.sats) {
    return 'the terms are not those of the offer';
  }
  if (t['fee_pot'] != null) return 'the terms carry a fee pot, which this wallet does not use';
  if ((want.buyer != null && t['buyer'] != want.buyer) ||
      (want.seller != null && t['seller'] != want.seller) ||
      (want.receiveKey != null && t['receive_key'] != want.receiveKey)) {
    return "the terms do not name this wallet's keys";
  }
  if (t['buyer'] == t['seller']) return 'the terms name one key for both sides';
  final floor = t['floor'] as int, deadline = t['deadline'] as int;
  if (t['refund_at'] != deadline) return 'the refund must open at the deadline';
  if (floor >= tip) return "the floor $floor is not below Bitcoin's tip $tip";
  if (deadline <= tip + kPayMargin) return "the deadline $deadline leaves no time to pay from Bitcoin's tip $tip";
  if (deadline > tip + kMaxDeadline) return "the deadline $deadline is more than $kMaxDeadline blocks above Bitcoin's tip $tip";
  return null;
}

class PayLockEngine {
  PayLockEngine({
    required this.btc,
    required this.seq,
    required this.kit,
    required this.store,
    required this.services,
    required this.ask,
    required this.walletId,
    this.onChange,
    this.log = _noLog,
    this.poll = const Duration(seconds: 10),
    DateTime Function()? now,
  }) : now = now ?? DateTime.now;

  final PayLockBtc btc;
  final PayLockSeq seq;
  final PayLockKit kit;
  final PayLockStore store;
  final List<PayLockServiceAt> services;
  final PayLockAsk ask;

  /// The open wallet: a swap is driven only while its own wallet is open.
  final String Function() walletId;
  final void Function(PayLockRecord s)? onChange;
  final void Function(String line) log;
  final Duration poll;
  final DateTime Function() now;

  static void _noLog(String _) {}

  final Set<String> _running = {}; // ids of the swaps driven here
  final Set<String> _held = {}; // coins of a payment signed and not yet written down
  List<PayLockRecord> _all = [];
  Future<void> _writes = Future.value();
  Future<void>? _loading;
  bool _stopped = false;

  bool _halted(PayLockRecord s) => _stopped || s['wallet'] != walletId();
  void stop() => _stopped = true;

  // ---- records -------------------------------------------------------------
  /// Reads the records once. Every call that writes waits for it: a list never read is never written
  /// over. One that fails is read again at the next call.
  Future<void> open() => _loading ??= store.load().then((l) {
        _all = l;
      }).onError((Object e, StackTrace st) {
        _loading = null;
        Error.throwWithStackTrace(e, st);
      });

  Future<void> _write() {
    final list = [for (final r in _all) jsonDecode(jsonEncode(r)) as PayLockRecord];
    final done = _writes.then((_) => store.save(list));
    _writes = done.catchError((Object _) {});
    return done;
  }

  Future<void> _save(PayLockRecord s, [String? status]) async {
    await open();
    if (status != null && s['status'] != status) {
      s['status'] = status;
      s['since'] = now().millisecondsSinceEpoch;
    }
    if (!payLockEnded(s)) s.remove('read');
    final list = _all.where((r) => r['id'] != s['id']).toList();
    // Ended swaps are kept a while for the record; the oldest go first.
    var drop = max(0, list.where(payLockEnded).length - 19);
    _all = [...list.where((r) => !(payLockEnded(r) && drop-- > 0)), s];
    await _write();
    try {
      onChange?.call(s);
    } catch (_) {}
  }

  Future<void> _note(PayLockRecord s, String text) async {
    if (s['note'] == text) return;
    s['note'] = text;
    try {
      await _save(s);
    } catch (_) {}
  }

  /// One index, one lock: a receiving key used twice is two sales paid once. The seconds of the
  /// clock never repeat on one device, and a second device would have to start in the same second.
  int _lastIndex = 0;
  int _freshIndex() {
    final last = _all.fold<int>(_lastIndex, (m, r) => max(m, (r['index'] as int?) ?? 0));
    return _lastIndex = max(now().millisecondsSinceEpoch ~/ 1000, last + 1) & 0x7fffffff;
  }

  // ---- the services --------------------------------------------------------
  /// Whether every service answers now. Asked before a trade is offered this way: a buyer does not
  /// pay, and a seller does not lock, without them.
  Future<bool> ready() async {
    if (services.isEmpty) return false;
    final up = await Future.wait(services.map((v) async {
      try {
        await ask(v, 'GET', '/jobs/none').timeout(const Duration(seconds: 5));
        return false;
      } catch (e) {
        return '$e'.contains('no such job');
      }
    }));
    return up.every((x) => x);
  }

  Map<String, dynamic> _t(PayLockRecord s) => (s['terms'] as Map).cast<String, dynamic>();
  String _terms(PayLockRecord s) => jsonEncode(s['terms']);
  Map<String, dynamic>? _lock(PayLockRecord s) => (s['lock'] as Map?)?.cast<String, dynamic>();
  String _lockTxid(PayLockRecord s) => _lock(s)!['txid'] as String;
  int _lockVout(PayLockRecord s) => _lock(s)!['vout'] as int;
  String _lockName(PayLockRecord s) => '${_lockTxid(s)}:${_lockVout(s)}';
  int _deadline(PayLockRecord s) => _t(s)['deadline'] as int;
  int _atoms(PayLockRecord s) => _t(s)['atoms'] as int;
  Map<String, dynamic> _payment(PayLockRecord s) => (s['payment'] as Map).cast<String, dynamic>();
  List<String> _strings(Object? l) => [for (final x in (l as List?) ?? const []) '$x'];

  /// Every service's answer, or its error.
  Future<List<({Map<String, dynamic>? ok, String? error})>> _askAll(String path, Map<String, dynamic> body) =>
      Future.wait(services.map((v) async {
        try {
          return (ok: await ask(v, 'POST', path, body), error: null);
        } catch (e) {
          return (ok: null, error: payLockWords(e));
        }
      }));

  // ---- the buyer's checks --------------------------------------------------
  /// Why the wallet must not pay yet; empty when it may. Every service must find the lock payable,
  /// and what takes no node of one's own the wallet checks for itself.
  Future<List<String>> lockReasons(PayLockRecord s) async {
    if (services.isEmpty) return ['no completion service is configured'];
    final answers = await _askAll('/check-lock', {'terms': s['terms'], 'lock': _lockName(s)});
    final why = <String>{};
    for (final a in answers) {
      final v = a.ok;
      if (v == null) {
        why.add('a completion service did not answer: ${a.error}');
      } else if (v['payable'] != true) {
        final r = _strings(v['reasons']);
        why.addAll(r.isEmpty ? ['a completion service does not find the lock payable'] : r);
      }
    }
    if (why.isNotEmpty) return why.toList();
    final txid = _lockTxid(s);
    final (tip, st, raw) = await (btc.tipHeight(), seq.txStatus(txid), seq.txHex(txid)).wait;
    final anchor = st.anchorHeight;
    if (!st.confirmed || anchor == null) return ['your explorer does not show the lock in a block yet'];
    if (raw.isEmpty || kit.txid(raw) != txid) return ['your explorer returned another transaction for the lock'];
    why.addAll(await kit.check(_terms(s), raw, _lockVout(s), anchor, tip));
    for (final a in answers) {
      final v = a.ok!;
      final at = v['lock_anchor'];
      if (at != anchor) why.add("the explorer and a completion service disagree on the lock's anchor");
      if (at is! int || (await btc.blockHash(at)).toLowerCase() != '${v['anchor_hash']}'.toLowerCase()) {
        why.add("the lock's anchor is not on Bitcoin's chain in your explorer");
      }
    }
    return why.toList();
  }

  /// The lock, from the maker's message or from the chain: the script the terms make is this swap's
  /// own, so an output paying it with the agreed amount is the lock whoever tells of it.
  Future<Map<String, dynamic>?> _findLock(PayLockRecord s) async {
    final terms = _terms(s);
    final spk = (await kit.scripts(terms)).spk;
    for (final u in await seq.findLock(spk)) {
      final st = await seq.txStatus(u.txid);
      if (!st.confirmed || st.anchorHeight == null) continue;
      final why = await kit.check(terms, await seq.txHex(u.txid), u.vout, st.anchorHeight!, await btc.tipHeight());
      // Only what the transaction itself says: the rest is asked again before paying.
      if (!why.any((w) => RegExp('in the clear|leaves|no such output|replacement').hasMatch(w))) return {'txid': u.txid, 'vout': u.vout};
    }
    return null;
  }

  /// Two drivers of one purchase could each sign a payment: one per swap.
  Future<T?> _own<T>(String id, Future<T> Function() fn) async {
    if (!_running.add(id)) return null;
    try {
      return await fn();
    } finally {
      _running.remove(id);
    }
  }

  // ---- agreeing (both directions) ------------------------------------------
  Future<PayLockRecord?> _agree({
    required bool buyer,
    required PayLockSession session,
    required String asset,
    required int atoms,
    required int sats,
    required Future<PayLockAnswer> Function(Map<String, dynamic> terms, Duration within) confirm,
    required Duration termsWithin,
  }) async {
    await open();
    // Before the seller is asked for anything: once it locks, it has nothing back for two hours. The
    // claim and the refund pay their fee in the asset itself: one no producer takes trades another way.
    try {
      await seq.feeAtoms(asset, _claimVsize);
    } catch (e) {
      log('paylock: no fee in this asset: $e');
      throw PayLockUnsupported();
    }
    if (buyer) await _orSetAside(() => btc.ensure(sats, _heldCoins()));
    final index = _freshIndex();
    final k = await kit.keys(index);
    await session.send({
      'type': 'terms_request',
      'pay_lock': buyer ? {'buyer': k.buyer} : {'seller': k.seller, 'receive_key': k.receiveKey},
      'seq_amount': atoms, 'btc_amount': sats, // the price this offer makes, for a maker that has signed it again since
    });
    final Map<String, dynamic> m;
    try {
      m = await session.recv(['pay_lock_terms', 'terms', 'btc_leg_locked'], termsWithin);
    } catch (e) {
      // A maker that only buys the hash-locked way refuses a request without its keys.
      if ('$e'.contains('bad_pubkey')) throw PayLockUnsupported();
      rethrow;
    }
    if (m['type'] != 'pay_lock_terms') throw PayLockUnsupported(m);
    final pl = m['pay_lock'];
    final terms = pl is Map ? pl['terms'] : null;
    final want = buyer
        ? PayLockWant(asset: asset, atoms: atoms, sats: sats, buyer: k.buyer)
        : PayLockWant(asset: asset, atoms: atoms, sats: sats, seller: k.seller, receiveKey: k.receiveKey);
    final bad = payLockTermsRefusal(terms, want, await btc.tipHeight());
    if (bad != null) {
      await session.fail('bad_terms', bad);
      throw PayLockException("Terms didn't match the offer: $bad");
    }
    final t = (terms as Map).cast<String, dynamic>();
    await kit.scripts(jsonEncode(t)); // throws on terms that make no lock
    final said = await confirm(t, kConfirmFor);
    if (said != PayLockAnswer.yes) {
      await session.fail('cancelled', said == PayLockAnswer.late ? 'the taker took too long' : 'taker cancelled before committing');
      if (said == PayLockAnswer.late) throw PayLockException('The swap was not confirmed in time.');
      return null;
    }
    // Asking the user took time: the deadline must still leave room.
    if ((t['deadline'] as int) <= (await btc.tipHeight()) + kPayMargin) {
      await session.fail('bad_terms', 'the deadline is too close');
      throw PayLockException("The offer's deadline passed while you were deciding - nothing was spent.");
    }
    return {
      'id': k.buyer.substring(0, 16),
      'wallet': walletId(),
      'role': buyer ? 'buyer' : 'seller',
      'index': index,
      'terms': t,
      'created': now().millisecondsSinceEpoch,
      if (buyer && pl is Map && pl['notice'] == true) 'asked': true,
    };
  }

  /// Says when BTC set aside for the wallet's other swaps can be used, if that is what is missing.
  Future<T> _orSetAside<T>(Future<T> Function() f) async {
    try {
      return await f();
    } catch (e) {
      if (!'$e'.contains(kSetAside)) rethrow;
      final times = _aside().values;
      if (times.isEmpty || times.contains(0)) {
        throw PayLockException('Your BTC is set aside for a swap that is still open. Try again when it ends, or swap a smaller amount.');
      }
      final at = DateTime.fromMillisecondsSinceEpoch(times.reduce(max));
      final when = '${at.day}/${at.month} at ${'${at.hour}'.padLeft(2, '0')}:${'${at.minute}'.padLeft(2, '0')}';
      throw PayLockException('You did not pay for an earlier swap in time, so sellers do not accept the same BTC again until $when. You can swap with other BTC.');
    }
  }

  /// The UTXOs set aside for this wallet's purchases, and until when sellers refuse them for another
  /// (ms): 0 while the purchase is open, a day after the deadline of one that locked an asset and was not
  /// paid (what its cancel returned, too).
  Map<String, int> _aside([String? except]) {
    final busy = <String, int>{};
    for (final r in _all) {
      if (r['role'] != 'buyer' || r['id'] == except || r['aside'] == null) continue;
      final until = payLockEnded(r) ? (r['aside_until'] as int? ?? -1) : 0;
      if (until != 0 && until <= now().millisecondsSinceEpoch) continue;
      for (final c in _strings(r['aside'])) {
        busy[c] = until;
      }
      if (until != 0 && r['payment'] != null) busy['${_payment(r)['cancel_txid']}:0'] = until;
    }
    return busy;
  }

  /// A purchase given up after the seller locked: its UTXOs wait.
  Future<void> _giveUp(PayLockRecord s) async {
    if (s['lock'] != null && s['aside'] != null) {
      var left = 6;
      try {
        left = max(0, _deadline(s) - await btc.tipHeight());
      } catch (_) {}
      s['aside_until'] = now().add(Duration(minutes: left * 10) + _asideAfter).millisecondsSinceEpoch;
    }
    await _save(s, PL.cancelled);
  }

  /// Writes the purchase down. A seller that asks is told, before it locks, which UTXOs will pay, each
  /// signed by its key: one UTXO holds one lock at a time.
  Future<List<PayLockAsideCoin>?> _tellCoins(PayLockRecord s, PayLockSession session) async {
    if (s.remove('asked') != true) {
      await _save(s, PL.agreed);
      return null;
    }
    final List<PayLockAsideCoin> got;
    try {
      got = await _orSetAside(() => btc.setAside(_terms(s), session.maker, _heldCoins()));
    } catch (_) {
      await session.fail('cancelled', 'the buyer has no bitcoin to pay with');
      rethrow;
    }
    s['aside'] = [for (final c in got) c.coin];
    await _save(s, PL.agreed);
    return got;
  }

  /// The coins of payments signed here that the chain may not show as spent yet.
  List<String> _heldCoins([String? own]) => [
        ..._held,
        ..._aside(own).keys,
        for (final r in _all)
          if (!payLockEnded(r) && r['payment'] != null) ..._strings(_payment(r)['inputs']),
      ];

  // ---- buying --------------------------------------------------------------
  /// Runs a purchase from the open session to its end. Throws [PayLockUnsupported] before anything
  /// is committed when the maker does not speak it. Null when the user said no.
  Future<PayLockRecord?> buy({
    required PayLockSession session,
    required String asset,
    required int atoms,
    required int sats,
    required Future<PayLockAnswer> Function(Map<String, dynamic> terms, Duration within) confirm,
    void Function(PayLockRecord s)? onStart,
    Duration termsWithin = const Duration(seconds: 30),
  }) async {
    final s = await _agree(buyer: true, session: session, asset: asset, atoms: atoms, sats: sats, confirm: confirm, termsWithin: termsWithin);
    if (s == null) return null;
    return _own(s['id'] as String, () async {
      final coins = await _tellCoins(s, session);
      await session.send({
        'type': 'pay_lock_accept',
        'pay_lock': <String, dynamic>{
          if (coins != null)
            'coins': [
              for (final c in coins) {'txid': c.coin.split(':').first, 'vout': int.parse(c.coin.split(':').last), 'sig': c.sig},
            ],
        },
      });
      onStart?.call(s);
      await _awaitLock(s, session);
      return _drive(s, session);
    });
  }

  Future<void> _awaitLock(PayLockRecord s, PayLockSession? session) async {
    Map? told;
    var dead = session == null;
    if (session != null) {
      unawaited(session.recv(['pay_lock_locked'], const Duration(minutes: 45)).then((m) {
        told = (m['pay_lock'] as Map?) ?? const {};
      }, onError: (Object e) {
        dead = true;
        if ('$e'.contains('failed the lift')) s['refused'] = '$e'; // the maker's own refusal (cross_courier.dart)
      }));
    }
    while (s['lock'] == null) {
      if (_halted(s)) throw PayLockHalted();
      final txid = told?['txid'], vout = told?['vout'] ?? 0;
      if (txid is String && _hex64.hasMatch(txid) && vout is int) {
        s['lock'] = {'txid': txid, 'vout': vout};
      } else {
        try {
          final l = await _findLock(s);
          if (l != null) s['lock'] = l;
        } catch (_) {}
        if (s['lock'] == null && s['refused'] != null) {
          final why = payLockRefusedWhy('${s['refused']}');
          if (why != null) s['refused_why'] = why; // the card says it: the review has closed by now
          await _save(s, PL.cancelled);
          throw PayLockException(why ?? 'The maker could not lock the asset - nothing was spent.');
        }
        if (s['lock'] == null && await _tooLate(s)) {
          await _save(s, PL.cancelled);
          throw PayLockException('The maker never locked the asset - nothing was spent.');
        }
        await _note(s, dead ? "Looking for the seller's lock on the chain" : 'Waiting for the seller to lock the asset');
      }
      if (s['lock'] == null) await _sleep(3);
    }
    await _save(s);
  }

  Future<void> _sleep([int? atMostSeconds]) {
    final most = atMostSeconds == null ? poll : Duration(seconds: atMostSeconds);
    return Future<void>.delayed(most < poll ? most : poll);
  }

  Future<bool> _tooLate(PayLockRecord s) async {
    try {
      return (await btc.tipHeight()) + kPayMargin >= _deadline(s);
    } catch (_) {
      return false;
    }
  }

  /// Takes a purchase from wherever its record stands to its end.
  Future<PayLockRecord> _drive(PayLockRecord s, PayLockSession? session) async {
    if (s['status'] == PL.agreed) await _pay(s, session);
    if (s['status'] == PL.paying) await _handOver(s);
    if (session != null && s['claims'] != null) {
      try {
        await session.send({'type': 'pay_lock_claims', 'pay_lock': {'claims': s['claims']}});
      } catch (_) {}
    }
    return _until(s, watchPurchase);
  }

  Future<PayLockRecord> _until(PayLockRecord s, Future<void> Function(PayLockRecord) watch) async {
    while (!payLockEnded(s)) {
      if (_halted(s)) return s;
      try {
        await watch(s);
      } catch (e) {
        log('paylock ${s['id']}: $e');
      }
      if (!payLockEnded(s)) await _sleep();
    }
    return s;
  }

  /// Waits until the lock is safe, then signs and writes down the payment. Whatever fails on the way
  /// (an explorer, a service, coins not confirmed yet) is tried again while there is time to pay: the
  /// seller has already locked the asset for this purchase.
  Future<void> _pay(PayLockRecord s, PayLockSession? session) async {
    for (;;) {
      if (_halted(s)) throw PayLockHalted();
      List<String> why;
      var text = "Checking the seller's lock. This takes about a minute";
      try {
        why = await lockReasons(s);
      } catch (e) {
        why = [payLockWords(e)];
      }
      if (why.isEmpty) {
        try {
          return await _prepare(s);
        } on PayLockHalted {
          rethrow;
        } catch (e) {
          why = [payLockWords(e)];
          text = 'Preparing your payment: ${why.first}. Trying again';
        }
      }
      s['why'] = why.first; // for whoever wants the detail; the screen says it plainly
      log('paylock ${s['id']}: not paid yet: ${why.first}');
      if (await _tooLate(s)) {
        await _giveUp(s);
        if (session != null) await session.fail('lock_refused', 'the buyer did not pay');
        throw PayLockException('The purchase was not made: ${why.join('; ')}. Nothing was spent.');
      }
      await _note(s, text);
      await _sleep(5);
    }
  }

  Future<void> _prepare(PayLockRecord s) async {
    final terms = _terms(s), index = s['index'] as int, atoms = _atoms(s), vout = _lockVout(s);
    final lockTx = await seq.txHex(_lockTxid(s));
    Future<String> sign(int fee) => kit.signClaim(index, terms, lockTx, vout, fee);
    final cap = atoms ~/ 2;
    final fee = _capped(await seq.feeAtoms(_t(s)['asset'] as String, _claimVsize * _claimFeeHeadroom), cap);
    final going = await sign(fee);
    final top = await kit.topFee(going, atoms);
    final claims = top > fee && top <= cap ? [going, await sign(top)] : [going];
    // Its nLockTime is the floor: no reorganization can mine the payment where it opens nothing.
    final p = await btc.pay(terms, _heldCoins(s['id'] as String), _strings(s['aside'] ?? const []));
    _held.addAll(p.inputs);
    try {
      // Signing took time, and a payment sent cannot be taken back once mined: look again.
      final why = await lockReasons(s);
      if (why.isNotEmpty) throw PayLockException('the lock stopped being payable: ${why.join('; ')}');
      if (await _tooLate(s)) throw PayLockException('too close to the deadline to pay');
      if (_halted(s)) throw PayLockHalted();
      s['claims'] = claims;
      s['claim_ids'] = [for (final c in claims) kit.txid(c)];
      s['payment'] = {'txid': p.txid, 'hex': p.hex, 'cancel': p.cancelHex, 'cancel_txid': p.cancelTxid, 'inputs': p.inputs};
      await _save(s, PL.paying);
    } catch (_) {
      for (final k in ['payment', 'claims', 'claim_ids']) {
        s.remove(k);
      }
      s['status'] = PL.agreed;
      rethrow;
    } finally {
      _held.removeAll(p.inputs);
    }
  }

  static int _capped(int fee, int cap) => max(1, min(fee, cap));

  /// Gives the services the claims, the payment and its cancel, and sends the payment. Bitcoin takes the
  /// cancel from nobody before two blocks below the deadline, so a service cannot undo a payment that
  /// has time left; from there it takes back one that did not confirm, this app closed or not. From here on it may be
  /// out, whatever an error says. It waits for one service: without any, only this app would
  /// complete the claim.
  Future<void> _handOver(PayLockRecord s) async {
    final hex = _payment(s)['hex'] as String;
    final body = {'terms': s['terms'], 'lock': _lockName(s), 'claims': s['claims'], 'payment_hex': hex, 'cancel': (s['payment'] as Map)['cancel']};
    for (;;) {
      if (_halted(s)) throw PayLockHalted();
      if (await _tooLate(s)) {
        if (s['handed'] != true) {
          await _giveUp(s);
          throw PayLockException('Too close to the deadline to pay - nothing was spent.');
        }
        break; // a service may have it and have sent it: the watch below takes it back in time
      }
      if (s['handed'] != true) {
        s['handed'] = true;
        await _save(s);
      }
      final got = await _askAll('/jobs', body);
      final ids = [for (final g in got) g.ok?['id']];
      if (ids.any((x) => x != null)) {
        s['jobs'] = ids;
        break;
      }
      s['why'] = got.first.error ?? 'no answer';
      await _note(s, 'Reaching the service that completes the swap');
      await _sleep(5);
    }
    await _save(s, PL.paid);
    if (s['jobs'] == null) return;
    await _note(s, 'Payment sent. Waiting for a Bitcoin block');
    try {
      await btc.broadcast(hex);
    } catch (e) {
      log('paylock: the service sends the payment too: $e');
    }
  }

  Future<void> watchPurchase(PayLockRecord s) async {
    final txid = _lockTxid(s), p = _payment(s), payTxid = p['txid'] as String, claimIds = _strings(s['claim_ids']);
    var spent = await seq.outspend(txid, _lockVout(s));
    // A claim of this wallet's in a block is the lock's spend, whatever is said of the output.
    if (!(spent.spent && spent.confirmed)) {
      for (final c in claimIds) {
        if ((await seq.txStatus(c)).confirmed) spent = (known: true, spent: true, confirmed: true, txid: c);
      }
    }
    if (spent.known && spent.spent && spent.confirmed) {
      if (claimIds.contains(spent.txid)) {
        s['claim_txid'] = spent.txid;
        await _note(s, 'The asset arrived. Waiting for it to be final');
        if (await _claimFinal(s)) await _save(s, PL.done);
        return;
      }
      s['refund_txid'] = spent.txid;
      return (await btc.txStatus(payTxid)).confirmed ? _save(s, PL.lost) : _giveUp(s);
    }
    final (st, tip) = await (btc.txStatus(payTxid), btc.tipHeight()).wait;
    if (st.confirmed) {
      s['paid_height'] = st.height;
      if (st.height! > _deadline(s)) return _note(s, 'The payment confirmed after the deadline');
      await _note(s, 'Paid. Collecting the asset');
      return _completeOurselves(s, st);
    }
    // Another transaction took one of its coins for good (the cancel, or a send of this wallet's
    // from another device): the payment can no longer happen.
    for (final i in _strings(p['inputs'])) {
      final at = i.lastIndexOf(':');
      final o = await btc.outspend(i.substring(0, at), int.parse(i.substring(at + 1)));
      if (o.known && o.spent && o.confirmed && o.txid != payTxid) {
        if (o.txid == p['cancel_txid']) s['returned'] = o.txid;
        return _giveUp(s);
      }
    }
    if (tip >= _deadline(s) - kCancelMargin) {
      // Unconfirmed with two blocks left: take it back. Whichever of the two Bitcoin mines decides.
      await _note(s, 'The payment did not confirm in time. Taking it back');
      if (!(await btc.txStatus(p['cancel_txid'] as String)).known) {
        try {
          await btc.broadcast(p['cancel'] as String);
        } catch (e) {
          log('paylock cancel: $e');
        }
      }
      return;
    }
    if (!st.known && s['jobs'] != null && !await _tooLate(s)) {
      try {
        await btc.broadcast(p['hex'] as String);
      } catch (_) {}
    }
  }

  /// Final: a service's node says so, or the payment is too deep for Bitcoin to undo.
  Future<bool> _claimFinal(PayLockRecord s) async {
    final st = await btc.txStatus(_payment(s)['txid'] as String);
    if (st.confirmed && (await btc.tipHeight()) - st.height! + 1 >= kPaidConfs) return true;
    final jobs = (s['jobs'] as List?) ?? const [];
    for (var i = 0; i < services.length && i < jobs.length; i++) {
      if (jobs[i] == null) continue;
      try {
        if ((await ask(services[i], 'GET', '/jobs/${jobs[i]}'))['state'] == 'final') return true;
      } catch (_) {}
    }
    return false;
  }

  /// What the services do, from here: the claim with its proof, once a Sequentia block is anchored at
  /// the payment's block or above. A second copy of one claim is one claim.
  Future<void> _completeOurselves(PayLockRecord s, PayLockTxStatus st) async {
    final (anchor, lock) = await (seq.tipAnchor(), seq.txStatus(_lockTxid(s))).wait;
    final height = st.height!;
    if (anchor == null || anchor < height || !lock.confirmed || lock.anchorHeight == null) return;
    if (anchor - height >= 50) return; // the services link what an app need not fetch
    final headers = await Future.wait([for (var h = height; h <= anchor; h++) btc.header(h)]);
    final txids = await btc.blockTxids(st.blockHash!);
    final coinbase = await btc.txHex(txids.first);
    try {
      await seq.broadcast(await kit.complete(_terms(s), _strings(s['claims']).first,
          height: height, headers: headers, txids: txids, coinbase: coinbase, payment: _payment(s)['hex'] as String, lockAnchor: lock.anchorHeight!));
    } catch (e) {
      log('paylock: completing the claim: $e');
    }
  }

  // ---- selling -------------------------------------------------------------
  Future<PayLockRecord?> sell({
    required PayLockSession session,
    required String asset,
    required int atoms,
    required int sats,
    required Future<PayLockAnswer> Function(Map<String, dynamic> terms, Duration within) confirm,
    void Function(PayLockRecord s)? onStart,
    Duration termsWithin = const Duration(seconds: 30),
  }) async {
    final s = await _agree(buyer: false, session: session, asset: asset, atoms: atoms, sats: sats, confirm: confirm, termsWithin: termsWithin);
    if (s == null) return null;
    return _own(s['id'] as String, () async {
      try {
        await _lockAsset(s);
      } catch (_) {
        await session.fail('lock_failed', 'the seller could not lock the asset');
        rethrow;
      }
      onStart?.call(s);
      try {
        await seq.broadcast(_lock(s)!['hex'] as String);
      } catch (e) {
        log('paylock: sending the lock: $e');
      }
      try {
        await session.send({'type': 'pay_lock_locked', 'pay_lock': {'txid': _lockTxid(s), 'vout': _lockVout(s)}});
      } catch (_) {}
      return _until(s, watchSale);
    });
  }

  Future<void> _lockAsset(PayLockRecord s) async {
    final l = await seq.buildLock(_terms(s), (txids) async {
      final r = await ask(services.first, 'POST', '/check-funding', {'txids': txids, 'asset': _t(s)['asset']});
      return {for (final k in ((r['refused'] as Map?) ?? const {}).keys) '$k'};
    });
    s['lock'] = {'txid': l.txid, 'vout': l.vout, 'hex': l.hex};
    await _protect(s);
    await _save(s, PL.locking); // before it is sent: with the record alone the wallet refunds it
    await _note(s, 'Locking your asset');
  }

  /// Hands the services the signed refund and a note only this wallet reads, before the lock is sent:
  /// with them the asset comes home, and the sale is found again, from the recovery phrase alone
  /// (paylock_recover.dart). One service is enough; without any, nothing is locked.
  Future<void> _protect(PayLockRecord s) async {
    final terms = _terms(s), hex = _lock(s)!['hex'] as String, cap = _atoms(s) ~/ 2;
    final going = await seq.feeAtoms(_t(s)['asset'] as String, _claimVsize);
    final fees = {for (final n in _refundFees) _capped(going * n, cap)};
    final refunds = [for (final fee in fees) await kit.signRefund(s['index'] as int, terms, hex, _lockVout(s), fee)];
    final note = await kit.sealNote(_lockName(s), jsonEncode({'index': s['index'], 'terms': s['terms']}));
    final got = await _askAll('/refunds', {'terms': s['terms'], 'lock': _lockName(s), 'lock_tx': hex, 'refunds': refunds, 'note': note});
    if (!got.any((g) => g.ok?['id'] != null)) {
      throw PayLockException('no completion service took the refund: ${got.map((g) => g.error).whereType<String>().firstOrNull ?? 'no answer'}');
    }
    s['refund_ids'] = [for (final r in refunds) kit.txid(r)];
    s['refunds'] = refunds;
  }

  Future<void> watchSale(PayLockRecord s) async {
    final terms = _terms(s), t = _t(s), lock = _lock(s)!;
    final to = await kit.scripts(terms);
    final (paid, tip) = await (btc.paymentsTo(to), btc.tipHeight()).wait;
    final confirmed = paid.where((p) => p.confirmed).toList();
    final inTime = confirmed.where((p) => p.value >= (t['price_sat'] as int) && p.height! > (t['floor'] as int) && p.height! <= _deadline(s)).toList()
      ..sort((a, b) => a.height!.compareTo(b.height!));
    // Whatever else confirmed at the address is this wallet's too.
    for (final p in confirmed) {
      await _collect(s, terms, p);
    }
    if (inTime.isNotEmpty) {
      final p = inTime.first;
      if (s['paid_by'] != p.txid) {
        s['paid_by'] = p.txid;
        s['paid_height'] = p.height;
        await _save(s, PL.paid);
      }
      final c = (s['collected'] as Map?)?['${p.txid}:${p.vout}'] as String?;
      final home = c != null && (await btc.txStatus(c)).confirmed;
      await _note(s, home ? 'The bitcoin is in your wallet' : 'Paid. Moving the bitcoin to your wallet');
      if (home && tip - p.height! + 1 >= kPaidConfs) await _save(s, PL.done);
      return;
    }
    if (s['paid_by'] != null) {
      s.remove('paid_by');
      s.remove('paid_height');
      await _save(s, PL.locking);
      await _note(s, "The payment left Bitcoin's chain");
    }
    final txid = lock['txid'] as String, vout = lock['vout'] as int, hex = lock['hex'] as String;
    if (tip < _deadline(s)) {
      final st = await seq.txStatus(txid);
      if (!st.known) await seq.broadcast(hex); // a reorganization may have dropped it
      return _note(s, st.confirmed ? "Asset locked. Waiting for the buyer's payment to confirm" : 'Locking your asset');
    }
    final spent = await seq.outspend(txid, vout);
    // Sent from here, by a service, or by this wallet on another device.
    if (spent.known && spent.spent && spent.confirmed && (spent.txid == s['refund_txid'] || _strings(s['refund_ids']).contains(spent.txid))) {
      s['refund_txid'] = spent.txid;
      s.remove('refunds');
      return _save(s, PL.refunded);
    }
    if (spent.known && spent.spent) return;
    await _note(s, 'Nobody paid. Your asset comes back about an hour after the deadline');
    for (final r in _strings(s['refunds'])) {
      try {
        await seq.broadcast(r);
        return;
      } catch (e) {
        log('paylock: the refund is not due yet: $e');
      }
    }
    final fee = _capped(await seq.feeAtoms(t['asset'] as String, _claimVsize), _atoms(s) ~/ 2);
    final refund = await kit.signRefund(s['index'] as int, terms, hex, vout, fee);
    // Written first: the refund's id is how the wallet knows it from a claim.
    s['refund_txid'] = kit.txid(refund);
    await _save(s);
    try {
      await seq.broadcast(refund);
    } catch (e) {
      log('paylock: the refund is not due yet: $e');
    }
  }

  /// Moves a confirmed payment out of the lock's receiving script, which ordinary sends cannot spend,
  /// to an ordinary address.
  Future<void> _collect(PayLockRecord s, String terms, PayLockPaid p) async {
    final name = '${p.txid}:${p.vout}', done = (s['collected'] as Map?) ?? const {};
    final o = await btc.outspend(p.txid, p.vout);
    if (!o.known || (o.spent && (done.isEmpty || o.confirmed || done[name] != null))) return;
    final txid = await btc.broadcast(await btc.collect(s['index'] as int, terms, p));
    s['collected'] = {...done, name: txid};
    await _save(s);
  }

  // ---- after a restart -----------------------------------------------------
  /// Drives every swap whose record is not at its end. Safe to call at any time.
  Future<void> resume() async {
    await open();
    for (final s in _all.toList()) {
      final id = s['id'] as String;
      if (payLockEnded(s) || _running.contains(id) || s['wallet'] != walletId()) continue;
      unawaited(_own(id, () async {
        if (s['role'] == 'seller') return _until(s, watchSale);
        if (s['lock'] == null) await _awaitLock(s, null);
        return _drive(s, null);
      }).then((_) {}, onError: (Object e) => log('paylock resume $id: $e')));
    }
  }

  /// A sale found again from the phrase (paylock_recover.dart) goes on like any other.
  Future<bool> adopt(PayLockRecord rec) async {
    await open();
    if (_all.any((r) => r['id'] == rec['id'])) return false;
    await _save({...rec, 'wallet': walletId()});
    await resume();
    return true;
  }

  List<PayLockRecord> list() => List.unmodifiable(_all);
  Iterable<PayLockRecord> get _mine => _all.where((s) => s['wallet'] == walletId());
  List<PayLockRecord> active() => _mine.where((s) => !payLockEnded(s)).toList();

  /// An ended swap stays on the screen until the user has read it.
  List<PayLockRecord> shown() =>
      _mine.where((s) => !(payLockEnded(s) && s['read'] == true)).toList()..sort((a, b) => ((b['created'] as int?) ?? 0).compareTo((a['created'] as int?) ?? 0));

  Future<void> dismiss(String id) async {
    for (final s in _mine.where((r) => r['id'] == id && payLockEnded(r)).toList()) {
      s['read'] = true;
      await _save(s);
    }
  }
}

/// An error's own words, without what Dart and the bridge put round them.
String payLockWords(Object? e) => '$e'
    .replaceFirst(RegExp(r'^(Exception|Bad state|ClientException|FormatException): '), '')
    .replaceFirst(RegExp(r'^AnyhowException\((.*)\)$', dotAll: true), r'$1')
    .split('\n\nStack backtrace')
    .first
    .trim();

/// What a swap is doing, for the screens: a headline, and whether the app must stay open.
({String text, bool keepOpen, bool end}) describePayLock(PayLockRecord s) {
  final buyer = s['role'] == 'buyer', note = s['note'] as String?;
  ({String text, bool keepOpen, bool end}) on(String text, {bool keepOpen = false}) => (text: note ?? text, keepOpen: keepOpen, end: false);
  ({String text, bool keepOpen, bool end}) over(String text) => (text: text, keepOpen: false, end: true);
  return switch (s['status']) {
    PL.agreed => on('Waiting for the seller to lock the asset', keepOpen: true),
    PL.paying => on('Sending your payment', keepOpen: true),
    PL.locking => on('Locking your asset'),
    PL.paid => on(buyer ? 'Payment sent' : 'Paid'),
    PL.done => over(buyer ? 'Swap complete: the asset is in your wallet' : 'Swap complete: the bitcoin is in your wallet'),
    PL.refunded => over('Nobody paid: your asset is back in your wallet'),
    PL.cancelled => over(s['returned'] != null
        ? 'The payment did not confirm in time, so your wallet took it back. Only the network fee was spent'
        : s['refused_why'] as String? ?? 'The swap did not go through. Nothing was paid'),
    PL.lost => over('The payment confirmed after the deadline, so it did not buy the asset. Only the seller can return it'),
    _ => on(''),
  };
}
