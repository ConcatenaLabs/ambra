import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../rust/api.dart' as core;
import 'config.dart';
import 'pool_state.dart' show knownRecordOf, PrefsNoteStore;
import 'pretty_error.dart';

/// The Sequence token this wallet holds at its staking key (m/2/0): each bonded stake
/// under either lock a Sequentia wallet bonds with (the height lock of the web wallet
/// and the extension, the time lock of this app), each unbonding output not yet
/// returned to the wallet, and the delegation record. All of it is the holder's, so it
/// counts in the token's figure and in the headline, in both modes. A plain coin at the
/// staking key's address (a payout, a join that did not finish, anyone's payment) is not
/// counted here: the wallet itself is built with the staking key, so its balance counts
/// such a coin, once. A stake returned to the wallet is on-chain again and counted there,
/// once.
///
/// Read from the chain (`core.listStakes`, `core.findDelegation`), never stored as the
/// truth: a reorg can move any of it back. [refresh] reads at most every
/// [minInterval] unless forced; the stake screen forces a read when it opens and after
/// each step.
class StakeHoldings extends ChangeNotifier {
  StakeHoldings._();
  static final StakeHoldings instance = StakeHoldings._();

  static const minInterval = Duration(minutes: 5);

  /// Signers this device has delegated to (the stake screen keeps them): the hints a
  /// moved delegation record is found by.
  static const hintKey = 'seq.staking.signerHints';

  List<core.StakeEntry> _stakes = const [];
  core.DelegationRecord? _delegation;

  /// When the membership counted in the figure was read. While readings fail it is kept, but only
  /// for [keepReading]: it may have been left or dropped elsewhere meanwhile.
  DateTime? _delegationAt;
  static const keepReading = Duration(minutes: 10);

  /// The clock, which a test sets.
  @visibleForTesting
  static DateTime Function() clock = DateTime.now;

  /// Test hooks for [refresh] without loading the native library or reaching the explorer.
  @visibleForTesting
  static Future<List<core.StakeEntry>> Function(String mnemonic)? debugListStakes;
  @visibleForTesting
  static Future<core.DelegationRecord?> Function(String mnemonic)? debugFindDelegation;

  DateTime? _readAt;
  String? _error;
  Future<void>? _inFlight;
  int _gen = 0;

  /// Whether the start-up question about an idle stake has had its chance for the open wallet.
  /// Reset in [clear] when the wallet is removed or switched.
  bool idleAsked = false;

  int get generation => _gen;

  List<core.StakeEntry> get stakes => _stakes;
  core.DelegationRecord? get delegation => _delegation;
  DateTime? get delegationAt => _delegationAt;

  /// The membership counted in the figure: the last one read, for at most [keepReading].
  core.DelegationRecord? get countedDelegation {
    final at = _delegationAt;
    if (_delegation == null || at == null || clock().difference(at) > keepReading) return null;
    return _delegation;
  }

  DateTime? get readAt => _readAt;
  String? get error => _error;

  /// Every atom of the Sequence token at the staking key.
  BigInt get stakedAtoms => stakedTotal(_stakes.map((s) => s.value), countedDelegation?.value);

  /// Read the stakes, and the delegation record unless [readDelegation] is false (the
  /// stake screen reads that itself with the pool board's signers as probes, then
  /// hands it to [setDelegation]). When [expectedGen] is given and no longer matches
  /// [generation], the call returns at once without reading, mutating, or notifying.
  Future<void> refresh(String mnemonic, {bool force = false, bool readDelegation = true, int? expectedGen}) {
    if (expectedGen != null && expectedGen != _gen) return Future.value();
    final last = _readAt;
    if (!force && last != null && clock().difference(last) < minInterval) return Future.value();
    final existing = _inFlight;
    if (existing != null) return existing;
    final gen = _gen;
    late final Future<void> run;
    run = _read(mnemonic, readDelegation, gen).whenComplete(() {
      if (identical(_inFlight, run)) _inFlight = null;
    });
    _inFlight = run;
    return run;
  }

  Future<void> _read(String mnemonic, bool readDelegation, int gen) async {
    try {
      final s = debugListStakes != null
          ? await debugListStakes!(mnemonic)
          : await core.listStakes(
              mnemonic: mnemonic, esploraUrl: Backend.esplora, anchorUrl: Backend.anchorBase);
      if (gen != _gen) return;
      core.DelegationRecord? d;
      DateTime? dAt;
      if (readDelegation) {
        if (debugFindDelegation != null) {
          d = await debugFindDelegation!(mnemonic);
        } else {
          final key = await core.stakerPublicKey(mnemonic: mnemonic);
          if (gen != _gen) return;
          d = await core.findDelegation(
              mnemonic: mnemonic,
              esploraUrl: Backend.esplora,
              probeSigners: await _hints(),
              knownRecord: knownRecordOf(await PrefsNoteStore.open(), key));
        }
        if (gen != _gen) return;
        dAt = clock();
      }
      if (gen != _gen) return;
      _stakes = s;
      if (readDelegation) {
        _delegation = d;
        _delegationAt = dAt;
      }
      _readAt = clock();
      _error = null;
    } catch (e) {
      if (gen != _gen) return;
      // The last reading stays: an explorer that is briefly away must not make the
      // stake disappear from the balance.
      _error = plainErr(e);
    }
    if (gen != _gen) return;
    notifyListeners();
  }

  void setDelegation(core.DelegationRecord? d, {int? expectedGen}) {
    if (expectedGen != null && expectedGen != _gen) return;
    _delegation = d;
    _delegationAt = clock();
    notifyListeners();
  }

  @visibleForTesting
  void debugSet(List<core.StakeEntry> stakes, {core.DelegationRecord? delegation, DateTime? delegationAt}) {
    _stakes = stakes;
    _delegation = delegation;
    _delegationAt = delegationAt ?? clock();
    _readAt = clock();
    _error = null;
    notifyListeners();
  }

  /// A reading that failed, as the explorer being away gives one.
  @visibleForTesting
  void debugFail(String e) {
    _error = e;
    notifyListeners();
  }

  /// A different wallet opened on this phone: nothing of the last one's stays.
  void clear() {
    _gen++;
    _inFlight = null;
    idleAsked = false;
    _stakes = const [];
    _delegation = null;
    _delegationAt = null;
    _readAt = null;
    _error = null;
    notifyListeners();
  }

  static Future<List<String>> _hints() async {
    try {
      final p = await SharedPreferences.getInstance();
      return p.getStringList(hintKey) ?? const [];
    } catch (_) {
      return const [];
    }
  }
}

/// The Sequence token at the staking key: every stake and unbonding output, and the
/// delegation record.
BigInt stakedTotal(Iterable<BigInt> stakes, BigInt? delegation) =>
    stakes.fold(BigInt.zero, (a, b) => a + b) + (delegation ?? BigInt.zero);

/// What a stake's line says, in plain words: where it stands and when it moves on.
/// [blockSeconds] is the chain's block spacing; [now] the phone's clock.
/// [stakeStatusText] in default mode's words: no lock heights, no Bitcoin block numbers.
String plainStakeStatus(core.StakeEntry s, {int? tip, int blockSeconds = 60, DateTime? now}) {
  final at = now ?? DateTime.now();
  String day(DateTime d) {
    const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    final l = d.toLocal();
    return '${l.day} ${months[l.month - 1]} ${l.year}';
  }

  switch (s.state) {
    case 'pending':
      return s.lock.isEmpty ? 'Coming back: waiting for the network to confirm it' : 'Waiting for the network to confirm it';
    case 'bonded':
      if (s.lock == 'time' && s.maturesAtTime != null) {
        return 'Locked until about ${day(DateTime.fromMillisecondsSinceEpoch(s.maturesAtTime!.toInt() * 1000))}';
      }
      if (s.maturesAtHeight != null && tip != null && s.maturesAtHeight! - 1 - tip > 0) {
        return 'Locked until about ${day(at.add(Duration(seconds: (s.maturesAtHeight! - 1 - tip) * blockSeconds)))}';
      }
      return 'Locked';
    case 'unbondable':
      return 'Unlocked: you can take it back';
    case 'unbonding':
      if (s.claimableAtAnchor != null && s.tipAnchor != null && s.claimableAtAnchor! - s.tipAnchor! > 0) {
        return 'Coming back: ready about ${day(at.add(Duration(minutes: (s.claimableAtAnchor! - s.tipAnchor!) * 10)))}';
      }
      return 'Coming back';
    case 'claimable':
      return 'Ready: return it to your wallet';
  }
  return 'Waiting for the network to confirm it';
}

String stakeStatusText(core.StakeEntry s, {int? tip, int blockSeconds = 60, DateTime? now}) {
  final at = now ?? DateTime.now();
  String day(DateTime d) {
    const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    final l = d.toLocal();
    return '${l.day} ${months[l.month - 1]} ${l.year}';
  }

  switch (s.state) {
    case 'pending':
      return s.lock.isEmpty ? 'Unbonding, waiting to confirm' : 'Waiting to confirm';
    case 'bonded':
      if (s.lock == 'time' && s.maturesAtTime != null) {
        final t = DateTime.fromMillisecondsSinceEpoch(s.maturesAtTime!.toInt() * 1000);
        return 'Locked until about ${day(t)}';
      }
      if (s.maturesAtHeight != null) {
        final left = tip == null ? null : s.maturesAtHeight! - 1 - tip;
        if (left != null && left > 0) {
          final when = at.add(Duration(seconds: left * blockSeconds));
          return 'Locked until block ${s.maturesAtHeight} (about ${day(when)})';
        }
        return 'Locked until block ${s.maturesAtHeight}';
      }
      return 'Locked';
    case 'unbondable':
      return 'Unlocked: you can unbond it';
    case 'unbonding':
      if (s.claimableAtAnchor != null && s.tipAnchor != null) {
        final left = s.claimableAtAnchor! - s.tipAnchor!;
        if (left > 0) {
          final when = at.add(Duration(minutes: left * 10));
          return 'Unbonding: can return to your wallet after Bitcoin block ${s.claimableAtAnchor} '
              '(about ${day(when)})';
        }
      }
      return s.height == null ? 'Unbonding, waiting to confirm' : 'Unbonding';
    case 'claimable':
      return 'Unbonded: ready to return to your wallet';
  }
  return s.state;
}
