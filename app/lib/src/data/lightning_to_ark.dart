import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../rust/api.dart' as core;
import 'api_client.dart';
import 'btc_state.dart';
import 'lsp_client.dart';

import 'seqln_keys.dart' as lnkeys;
import 'ark_btc_service.dart';
import 'config.dart';
import 'dev_mode.dart';
import 'hidden_assets.dart';
import 'leaf_service.dart';
import 'ln_max_payment.dart';
import 'ln_payment_limit.dart';
import 'lightning_service.dart';
import 'ln_rail.dart';
import 'wallet_repository.dart';

/// User mode keeps BTC on the Bitcoin ark and every other asset in the operator's tree, where
/// each is sent in seconds and needs no channel. A wallet made before that holds balances in its
/// own Lightning channels: this moves them, as the wallet's own upkeep.
///
///   BTC      an invoice of the wallet's own ark, paid from its BTC channel ([tick]).
///   assets   a Lightning receive of the wallet's own leaf wallet (`lightning_receive`: an
///            invoice of the operator's node in the asset, under a hash whose preimage only the
///            wallet holds), paid from its channel in that asset ([tickAssets]). The operator
///            holds the payment until it has put the wallet's leaf in the asset's next round; the
///            leaf wallet's sync then claims the leaf with the preimage, which settles the payment.
///            An asset the operator serves without a Lightning node, or one that cannot be held
///            in a channel at all (a supervised asset), has nothing to move here.
///
/// Nothing is asked and nothing is lost: until a move is paid the balance stays in the channel,
/// spendable as before and in the asset's one figure; while it is on its way it stays in the
/// figure and is said to be moving ([moving], [movingAssets]); a payment that fails comes back
/// to the channel. A move that fails is tried again after [retry]; one is never made while
/// something a person asked for runs, nor in developer mode, where channels are the person's to
/// use.
///
/// Once a channel is emptied and closing it is cheap and safe ([closeVerdict]), it is closed
/// cooperatively to an address of the wallet ([_closeEmptied]), whose coins are then boarded by
/// themselves; what it paid stays in the figure until the wallet's own scan counts it
/// ([closing]). Otherwise it stays, and developer mode says why ([closeWhy]). The same rules as
/// the web wallet's and Ambra browser's `lightning-to-ark.js`.
class LightningToArk extends ChangeNotifier {
  LightningToArk._();
  static LightningToArk? _instance;
  // Screens keep their subscription while each wallet gets separate mutable state.
  // Old continuations can only touch their abandoned instance.
  static final ChangeNotifier _changes = ChangeNotifier();
  final _guard = _MoveWallet();
  static LightningToArk get instance {
    if (_instance == null || !_instance!._guard.current) _instance = LightningToArk._();
    return _instance!;
  }
  @override
  void addListener(VoidCallback listener) => _changes.addListener(listener);
  @override
  void removeListener(VoidCallback listener) => _changes.removeListener(listener);
  @override
  void notifyListeners() {
    if (_guard.current) _changes.notifyListeners();
  }
  String _key(String base) => '$base.${_guard.tag}';

  Future<void>? _migration;
  Future<SharedPreferences> _preferences() async {
    final p = await _guard.wait(() => SharedPreferences.getInstance());
    if (_guard.tag != null) {
      try {
        await _guard.wait(() => _migration ??= _migrate(p));
      } catch (_) {
        _migration = null;
        rethrow;
      }
    }
    return p;
  }

  Future<void> _migrate(SharedPreferences p) async {
    for (final base in [_kPaid, _kOwnInvoices, _kGivenUp, _kClosed]) {
      _guard.check();
      if (!p.containsKey(base)) continue;
      final key = _key(base);
      final bool saved;
      if (base == _kClosed) {
        final legacy = jsonDecode(p.getString(base)!) as Map;
        final tagged = jsonDecode(p.getString(key) ?? '{}') as Map;
        saved = await _guard.wait(() => p.setString(key, jsonEncode({...legacy, ...tagged})));
      } else {
        final entries = {...?p.getStringList(base), ...?p.getStringList(key)};
        saved = await _guard.wait(() => p.setStringList(key, entries.toList()));
      }
      if (!saved) throw StateError('Could not keep wallet records.');
      await _guard.wait(() => p.remove(base));
    }
  }

  /// The least worth moving, in sats: below it the routing fee is too large a share.
  static const minMove = 5000;

  /// How long after a move, or a move that failed, before the channel is looked at again.
  static const retry = Duration(minutes: 15);

  /// How long after a BTC move landed a channel read that predates it is taken for stale.
  static const landedHold = Duration(minutes: 10);

  static const _kBtcMove = 'ambra.lnToArk.btcMove';
  static const _kMoving = 'ambra.lnToArk.moving';
  static const _kPaidBaseline = 'ambra.lnToArk.paidBaseline';

  DateTime? _lastTry;
  bool _running = false;
  bool _btcMoveLoaded = false;
  bool _movingLoaded = false;

  /// Active BTC move persisted across restarts (`hash`, `sats`, `from`, `node_key`, `at`, `expires_at`).
  Map<String, dynamic>? _btcMove;
  /// Most recently landed BTC move (`from`, `sats`, `at`), used to prevent stale-read double-counts or closes.
  Map<String, dynamic>? _btcLanded;
  String? _btcArkHas;

  /// What is on its way from the channel to the ark, in sats, or null.
  BigInt? moving;

  /// How long a move the phone's daily limit refused waits before it is tried again.
  static const limitWait = Duration(hours: 6);

  DateTime _now() => debugNow?.call() ?? DateTime.now();
  Future<void> _sleep(Duration d) => debugSleep?.call(d) ?? Future<void>.delayed(d);

  /// A move of [amount] held to what the phone's daily Lightning limit allows ([allowance], in
  /// the same atoms; null when it cannot be valued now): at most nine tenths of it, so the
  /// payment's fee and the day's other payments fit, and what is left moves on a later day.
  /// Null when nothing worth moving is left ([min]: the least a move must be).
  static BigInt? withinAllowance(BigInt? amount, BigInt? allowance, {BigInt? min}) {
    if (amount == null || allowance == null) return amount;
    final cap = allowance * BigInt.from(9) ~/ BigInt.from(10);
    final a = amount < cap ? amount : cap;
    return a >= (min ?? BigInt.from(minMove)) && a > BigInt.zero ? a : null;
  }

  /// What of each asset is on its way from its channel to the tree, in atoms: paid from the
  /// channel, its leaf not yet the wallet's.
  Map<String, BigInt> movingAssets = const {};
  Map? _lastReceives;
  Set<String>? _paidCache;
  Map<String, Map<String, dynamic>> _paidBaselineCache = const {};

  /// What each asset's channels held when its move began: while it moves, the asset's figure
  /// counts the channels and the move together at no more than this, whether the channels were
  /// read before the payment left them or after ([channelPart]).
  final Map<String, BigInt> movingFrom = {};

  /// Live map of what of each asset is moving, re-checked against [coins] so a claimed leaf
  /// stops counting as moving the moment it enters the wallet's coins.
  Map<String, BigInt> liveMovingAssets([List<dynamic>? coins]) {
    final rcv = _lastReceives, paid = _paidCache;
    if (rcv != null && paid != null) {
      return movingOf(rcv, coins ?? LeafService.instance.coins, paid, now: _now(), baseline: _paidBaselineCache);
    }
    return movingAssets;
  }

  /// What of [asset] is currently moving from its channel to the tree, live against [coins].
  BigInt? movingFor(String asset, {List<dynamic>? coins}) => liveMovingAssets(coins)[asset];

  /// The channels' part of [asset]'s figure, [read] as last read: with what is moving added,
  /// at most what they held when the move began.
  BigInt channelPart(String asset, BigInt read, {List<dynamic>? coins}) {
    final m = movingFor(asset, coins: coins);
    if (m == null) return read;
    final from = movingFrom[asset];
    final sum = read + m;
    return from != null && sum > from ? from : sum;
  }

  /// The BTC channels' part of BTC's figure, [read] as last read: while a move is in flight,
  /// keeps the figure whole without dipping or double-counting; once the ark holds it (either
  /// [arkClaimable] covers it or the move landed), counts only what remains in the channel
  /// until a fresh read reflects the move.
  BigInt btcPart(BigInt read, {BigInt? arkClaimable}) {
    final b = _btcMove;
    if (b != null) {
      final sats = _big(b['sats']);
      final from = b['from'] != null ? _big(b['from']) : null;
      final claimableBase = _big(b['claimable_base']);
      final hash = '${b['hash'] ?? ''}';
      if (arkClaimable != null && sats > BigInt.zero && arkClaimable >= claimableBase + sats) _btcArkHas = hash;
      final landed = hash.isNotEmpty && _btcArkHas == hash;
      return btcChannelPart(read, moving: sats, from: from, landed: landed);
    }
    final l = _btcLanded;
    if (l == null) return read;
    final at = (l['at'] as num?)?.toInt() ?? 0;
    if (_now().millisecondsSinceEpoch - at >= landedHold.inMilliseconds) {
      _btcLanded = null;
      return read;
    }
    final sats = _big(l['sats']);
    final from = _big(l['from']);
    final v = btcChannelPart(read, moving: sats, from: from, landed: true);
    if (read <= from - sats) _btcLanded = null;
    return v;
  }

  DateTime? _lastAssetTry;
  bool _assetsRunning = false;
  final Map<String, DateTime> _assetRefused = {};

  /// The hashes of the receives this wallet paid from its own channels, kept across restarts.
  static const _kPaid = 'ambra.lnToArk.paid';

  /// What of [spendable] sats in the channel is moved: all of it less the routing fee the
  /// channel must also pay (1% and 10 sats, the hosted nodes' fee bound), or null when that is
  /// below [minMove].
  /// For an asset, [min] is the operator's smallest leaf in it, which the move must reach.
  static BigInt? amountToMove(BigInt spendable, {BigInt? min}) {
    final fee = spendable ~/ BigInt.from(100) + BigInt.from(10);
    final a = spendable - fee;
    return a >= (min ?? BigInt.from(minMove)) && a > BigInt.zero ? a : null;
  }

  /// A BTC move held to the ark's largest coin ([max], the server's published `max_vtxo_amount`,
  /// null when it names none): a receive over it is refused, so the move carries at most that and
  /// the rest of the channel moves on a later pass.
  static BigInt? withinArk(BigInt? amount, BigInt? max) => amount != null && max != null && amount > max ? max : amount;

  Future<void> _loadBtcMove() async {
    if (_btcMoveLoaded) return;
    final p = await _preferences();
    try {
      final raw = p.getString(_key(_kBtcMove));
      if (raw != null && raw.isNotEmpty) {
        final j = jsonDecode(raw);
        if (j is Map) {
          _btcMove = Map<String, dynamic>.from(j);
          final sats = _big(_btcMove!['sats']);
          if (sats > BigInt.zero) moving = sats;
        }
      }
    } catch (_) {}
    _btcMoveLoaded = true;
  }

  Future<void> _saveBtcMove(Map<String, dynamic>? rec) async {
    _btcMove = rec;
    final p = await _preferences();
    if (rec == null) {
      await _guard.wait(() => p.remove(_key(_kBtcMove)));
    } else {
      await _guard.wait(() => p.setString(_key(_kBtcMove), jsonEncode(rec)));
    }
  }

  Future<void> _loadMoving() async {
    if (_movingLoaded) return;
    final p = await _preferences();
    try {
      final raw = p.getString(_key(_kMoving));
      if (raw != null && raw.isNotEmpty) {
        final j = jsonDecode(raw);
        if (j is Map) {
          final loaded = <String, BigInt>{};
          j.forEach((k, v) {
            if (v is Map) {
              final m = BigInt.tryParse('${v['moving'] ?? ''}');
              if (m != null && m > BigInt.zero) {
                loaded['$k'] = m;
                final f = BigInt.tryParse('${v['from'] ?? ''}');
                if (f != null) movingFrom['$k'] = f;
              }
            }
          });
          if (loaded.isNotEmpty && movingAssets.isEmpty) {
            movingAssets = loaded;
            notifyListeners();
          }
        }
      }
    } catch (_) {}
    _movingLoaded = true;
  }

  Future<void> _saveMoving() async {
    final p = await _preferences();
    if (movingAssets.isEmpty) {
      await _guard.wait(() => p.remove(_key(_kMoving)));
    } else {
      final out = <String, dynamic>{
        for (final e in movingAssets.entries)
          e.key: {'moving': '${e.value}', 'from': movingFrom[e.key]?.toString()},
      };
      await _guard.wait(() => p.setString(_key(_kMoving), jsonEncode(out)));
    }
  }

  Future<String?> _readMnemonic() => debugMnemonic != null ? _guard.wait(debugMnemonic!) : _guard.wait(() => WalletRepository.instance.readMnemonic());

  Future<List<Map>> _readChannels(List<String> nodes) async {
    if (debugStatus != null) return _guard.wait(() => debugStatus!(nodes));
    final st = await _guard.wait(() => LightningService.instance.getStatus(nodes: nodes));
    return ((st.raw['channels'] as List?) ?? const []).whereType<Map>().toList();
  }

  Future<BigInt?> _allowance(String kind) => debugAllowance != null
      ? _guard.wait(() => debugAllowance!(kind))
      : _guard.wait(() => LnPaymentLimit.instance.allowanceAtoms(kind));

  static bool _isTerminalPayRefusal(Map<String, dynamic>? st) {
    final s = st?['state'];
    return s == 'failed' || s == 'none';
  }

  Future<Map<String, dynamic>?> _payStatus(String nodeKey, String hash) async {
    try {
      if (debugPayStatus != null) return await _guard.wait(() => debugPayStatus!(nodeKey, hash));
      return await _guard.wait(() => LspClient.call(
          '/node/pay-status?node=${Uri.encodeComponent(nodeKey)}&payment_hash=${Uri.encodeComponent(hash)}'));
    } catch (_) {
      _guard.check();
      return null;
    }
  }

  Future<Map<String, dynamic>?> _arkReceiveStatus(ArkBtcService ark, String hash) async {
    try {
      if (debugArkReceiveStatus != null) return await _guard.wait(() => debugArkReceiveStatus!(hash));
      return await _guard.wait(() => ark.receiveStatus(hash, claim: true));
    } catch (_) {
      _guard.check();
      return null;
    }
  }

  Future<void> _finishBtcLanded(String mnemonic, ArkBtcService ark, {required String hash, required BigInt from, required BigInt amount, required String nodeKey}) async {
    _btcArkHas = hash;
    _btcLanded = {'from': '$from', 'sats': '$amount', 'at': _now().millisecondsSinceEpoch};
    await _guard.wait(() => _saveBtcMove(null));
    moving = null;
    notifyListeners();
    try {
      if (debugArkRefresh != null) {
        await _guard.wait(debugArkRefresh!);
      } else {
        await _guard.wait(() => ark.refresh());
      }
    } catch (_) {
      _guard.check();
    }
    try {
      for (var i = 0; i < 4; i++) {
        final fresh = await _readChannels([nodeKey]);
        if (legLiquidity(fresh, RailTarget.btc()).balance <= from - amount) {
          await _guard.wait(() => _closeEmptied(mnemonic, 'BTC', fresh, min: BigInt.from(minMove)));
          return;
        }
        if (i < 3) await _guard.wait(() => _sleep(const Duration(seconds: 5)));
      }
    } catch (_) {
      _guard.check();
    }
  }

  Future<void> _followPendingBtc(String mnemonic, ArkBtcService ark, Map<String, dynamic> rec) async {
    final hash = '${rec['hash'] ?? ''}';
    final sats = _big(rec['sats']);
    final from = _big(rec['from']);
    final nodeKey = '${rec['node_key'] ?? (debugOwnNode?.call(mnemonic, 'BTC') ?? lnkeys.ownNodeKeyForBtc(mnemonic))}';
    final exp = (rec['expires_at'] as num?)?.toInt();
    final r = hash.isEmpty ? null : await _arkReceiveStatus(ark, hash);
    if (r != null && r['state'] == 'paid') {
      await _finishBtcLanded(mnemonic, ark, hash: hash, from: from, amount: sats, nodeKey: nodeKey);
      return;
    }
    final st = hash.isEmpty ? null : await _payStatus(nodeKey, hash);
    if (st != null && !_isTerminalPayRefusal(st)) {
      moving = sats;
      notifyListeners();
      return;
    }
    final nowMs = _now().millisecondsSinceEpoch;
    final lapsed = exp != null && exp * 1000 + 60000 < nowMs;
    if (hash.isNotEmpty && st == null && !lapsed) {
      // Status could not be read and the invoice has not expired yet: hold off rather than pay twice.
      moving = sats;
      notifyListeners();
      return;
    }
    await _guard.wait(() => _saveBtcMove(null));
    moving = null;
    _lastTry = _now();
    notifyListeners();
  }

  /// One look at the wallet's own BTC channel; a move when it holds enough.
  Future<void> tick() async {
    final ark = ArkBtcService.instance;
    final ln = LightningService.instance;
    // Nothing moves before the ark's server has said its limits.
    if (!_guard.current || _guard.tag == null || _running || DevMode.instance.on || !ark.open || !ark.limitsRead || (!ln.configured && debugStatus == null)) return;
    _running = true;
    try {
      await _guard.wait(() => _loadBtcMove());
      await _guard.wait(() => _checkClosed());
      final m = await _readMnemonic();
      if (m == null) return;
      if (HiddenAssets.fingerprintOf(m) != _guard.tag) return;
      if (_btcMove != null) {
        await _followPendingBtc(m, ark, _btcMove!);
        return;
      }
      if (LeafService.instance.personBusy) return;
      final last = _lastTry;
      if (last != null && _now().difference(last) < retry) return;
      final nodeKey = debugOwnNode?.call(m, 'BTC') ?? lnkeys.ownNodeKeyForBtc(m);
      final all = await _readChannels([nodeKey]);
      // Only a channel locked in can pay: one still opening is counted in the figure, not paid from.
      final channels = all.where(channelLockedIn).toList();
      final spendable = legLiquidity(channels, RailTarget.btc()).spendable;
      final amount = withinArk(
          withinAllowance(amountToMove(spendable), await _allowance(LnPaymentLimit.kBtcKey)), ark.maxBoard);
      if (amount == null) {
        if (amountToMove(spendable) == null) await _guard.wait(() => _closeEmptied(m, 'BTC', all, min: BigInt.from(minMove)));
        return;
      }
      _lastTry = _now();
      final from = legLiquidity(all, RailTarget.btc()).balance;
      final inv = debugArkInvoice != null ? await _guard.wait(() => debugArkInvoice!(amount)) : await _guard.wait(() => ark.invoiceWithMeta(amount));
      await _guard.wait(() => _markOwnInvoice(inv.invoice));
      final rec = <String, dynamic>{
        'hash': inv.paymentHash,
        'sats': '$amount',
        'from': '$from',
        'claimable_base': '${ark.claimableLightningReceive}',
        'node_key': nodeKey,
        'at': _now().millisecondsSinceEpoch,
        'expires_at': inv.expiresAt,
      };
      await _guard.wait(() => _saveBtcMove(rec));
      moving = amount;
      notifyListeners();
      debugPrint('[ambra-ln-ark] moving $amount sat of $spendable from the channel to the ark');
      try {
        final r = await _guard.wait(() => debugPay?.call(inv.invoice, kLnBtc) ?? ln.payInvoice(bolt11: inv.invoice, asset: kLnBtc, checkWallet: _guard.check));
        debugPrint('[ambra-ln-ark] paid: ${r.paid}');
        if (!r.paid) throw StateError('the payment did not complete');
        await _finishBtcLanded(m, ark, hash: inv.paymentHash, from: from, amount: amount, nodeKey: nodeKey);
      } catch (e) {
        _guard.check();
        if (!LnPaymentLimit.isRefusal(e)) {
          final ar = await _arkReceiveStatus(ark, inv.paymentHash);
          if (ar != null && ar['state'] == 'paid') {
            await _finishBtcLanded(m, ark, hash: inv.paymentHash, from: from, amount: amount, nodeKey: nodeKey);
            return;
          }
          final st = await _payStatus(nodeKey, inv.paymentHash);
          if (e is TimeoutException || !_isTerminalPayRefusal(st)) {
            debugPrint('[ambra-ln-ark] BTC move still on its way ($e; state=${st?['state'] ?? 'unreadable'})');
            return;
          }
        }
        await _guard.wait(() => _saveBtcMove(null));
        moving = null;
        // A payment over what the phone's daily limit leaves is tried again once the day has
        // moved on.
        _lastTry = LnPaymentLimit.isRefusal(e) ? _now().add(limitWait - retry) : _now();
        debugPrint('[ambra-ln-ark] not moved now: $e');
      }
    } catch (e) {
      if (!_guard.current) return;
      _lastTry = LnPaymentLimit.isRefusal(e) ? _now().add(limitWait - retry) : _now();
      debugPrint('[ambra-ln-ark] not moved now: $e');
    } finally {
      if (_btcMove == null) moving = null;
      _running = false;
      notifyListeners();
    }
  }

  /// One look at the wallet's own asset channels; for each asset the operator receives over
  /// Lightning and the channel holds enough of, a move into the tree.
  Future<void> tickAssets() async {
    final leaves = LeafService.instance;
    final ln = LightningService.instance;
    if (!_guard.current || _guard.tag == null || _assetsRunning || DevMode.instance.on) return;
    if (!leaves.open || (!ln.configured && debugStatus == null) || leaves.personBusy) {
      return _why(!leaves.open ? 'the leaf wallet is not open' : (!ln.configured ? 'no Lightning here' : 'a person asked for something'));
    }
    _assetsRunning = true;
    try {
      await _guard.wait(() => _loadMoving());
      final receives = await _guard.wait(() => _receives(leaves));
      final ended = await _guard.wait(() => _setMoving(receives, leaves.coins));
      if (ended.isNotEmpty) {
        final m = await _readMnemonic();
        if (m != null && HiddenAssets.fingerprintOf(m) == _guard.tag) {
          final nodes = [for (final a in ended) debugOwnNode?.call(m, a) ?? lnkeys.ownNodeKeyForAsset(m, a)];
          try {
            final freshAll = await _readChannels(nodes);
            for (final asset in ended) {
              await _closeAsset(m, asset, freshAll, min: minLeaves(leaves.info)[asset] ?? BigInt.one);
            }
          } catch (_) {
            _guard.check();
          }
        }
      }
      final last = _lastAssetTry;
      if (last != null && _now().difference(last) < const Duration(minutes: 2)) return;
      _lastAssetTry = _now();
      final legs = lightningLegs(leaves.info);
      if (legs.isEmpty) return _why('the operator receives no asset over Lightning');
      final m = await _readMnemonic();
      if (m == null) return;
      if (HiddenAssets.fingerprintOf(m) != _guard.tag) return;
      final nodes = [for (final a in legs) debugOwnNode?.call(m, a) ?? lnkeys.ownNodeKeyForAsset(m, a)];
      final givenUp = await _guard.wait(() => _givenUp());
      final all = await _readChannels(nodes);
      // Only a channel locked in can pay: one still opening is counted in the figure, not paid from.
      final channels = all.where(channelLockedIn).toList();
      await _guard.wait(() => _checkClosed());
      for (final asset in legs) {
        if (leaves.personBusy) break;
        final a8 = asset.substring(0, 8);
        if (receivesUnderWay(receives, asset, _now(), givenUp: givenUp)) {
          _why('$a8: a move is under way');
          continue;
        }
        final refused = _assetRefused[asset];
        if (refused != null && _now().difference(refused) < retry) {
          _why('$a8: refused at $refused, tried again later');
          continue;
        }
        final spendable = legLiquidity(channels, RailTarget.asset(hex: asset)).spendable;
        final min = minLeaves(leaves.info)[asset];
        if (amountToMove(spendable, min: min) == null) {
          await _closeAsset(m, asset, all, min: min ?? BigInt.one);
        }
        if (spendable <= BigInt.zero) {
          _why('$a8: nothing to pay from a channel that is locked in');
          continue;
        }
        final allowance = await _allowance(asset);
        var amount = withinAllowance(amountToMove(spendable, min: min), allowance, min: min);
        if (amount == null) {
          _why('$a8: $spendable in the channel, too little to move (smallest leaf $min, the day\'s limit $allowance)');
          continue;
        }
        // The operator refuses one payment over Lightning above the limit it publishes
        // (ln_max_payment.dart): the move is held to it, the rest moving on a later pass.
        final most = lnMaxPayment(leaves.info, asset, 'in');
        if (most != null && amount > most) {
          if (most < (min ?? BigInt.one)) {
            _why('$a8: the operator takes at most $most in one payment over Lightning now, under the smallest leaf $min');
            continue;
          }
          amount = most;
        }
        final nodeKey = debugOwnNode?.call(m, asset) ?? lnkeys.ownNodeKeyForAsset(m, asset);
        try {
          movingFrom[asset] = legLiquidity(all, RailTarget.asset(hex: asset)).balance;
          await _guard.wait(() => _moveAsset(leaves, ln, asset, amount!, spendable, nodeKey: nodeKey));
        } catch (e) {
          _guard.check();
          movingFrom.remove(asset);
          _assetRefused[asset] = LnPaymentLimit.isRefusal(e) ? _now().add(limitWait - retry) : _now();
          debugPrint('[ambra-ln-ark] ${asset.substring(0, 8)} not moved now: $e');
        }
      }
      await _guard.wait(() async => _setMoving(await _guard.wait(() => _receives(leaves)), leaves.coins));
    } catch (e) {
      debugPrint('[ambra-ln-ark] asset channels not read now: $e');
    } finally {
      _assetsRunning = false;
    }
  }

  // ---- emptied channels: closed when that is cheap and safe, or kept with the reason ----

  /// A close is made only when what comes back is more than this many times its fee.
  static const closeWorth = 4;

  /// How long what a close paid stays in the figure at most, waiting for the wallet's scan.
  static const closeHold = Duration(hours: 2);

  /// How long a close that never answered is held before the channel is looked at again.
  static const closePending = Duration(minutes: 15);

  /// How long the hosted node waits for the routing peer before closing unilaterally.
  static const closeUnilateralSeconds = 600;

  static const _kClosed = 'ambra.lnToArk.closed';

  /// Why each emptied channel stays open (by short channel id), for developer mode; null once
  /// it is closed.
  final Map<String, String?> closeWhy = {};

  /// The closes this wallet made, by short channel id: when, its transaction, its kind ('BTC' or
  /// an asset id), what it held, and when the wallet's scan counted it. Kept across restarts.
  Map<String, Map<String, dynamic>> _closed = {};
  bool _closedLoaded = false;
  bool _closing = false;

  Future<void> _loadClosed() async {
    if (_closedLoaded) return;
    final p = await _preferences();
    try {
      final j = jsonDecode(p.getString(_key(_kClosed)) ?? '{}');
      if (j is Map) _closed = {for (final e in j.entries) if (e.value is Map) '${e.key}': Map<String, dynamic>.from(e.value as Map)};
    } catch (_) {}
    _closedLoaded = true;
  }

  Future<void> _saveClosed() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    // Records past the hold are no longer needed for the figure; a day of them keeps a channel
    // from being closed twice.
    _closed.removeWhere((_, v) => now - ((v['at'] as num?)?.toInt() ?? 0) > const Duration(days: 1).inMilliseconds);
    final p = await _preferences();
    await _guard.wait(() => p.setString(_key(_kClosed), jsonEncode(_closed)));
  }

  /// What cooperative closes paid the wallet that its own scan does not count yet, in [kind]'s
  /// atoms ('BTC' or an asset id): the channel has left [listed] (the channels as last read),
  /// and its balance is on its way to the wallet's address.
  BigInt closing(String kind, List<Map> listed) =>
      closingOf(_closed, kind, listed, DateTime.now());

  /// Closes each emptied channel of [kind] in [channels] when that is cheap and safe; otherwise
  /// says why it stays ([closeWhy]). [min] is the least a move is in that kind.
  Future<void> _closeEmptied(String mnemonic, String kind, List<Map> channels, {required BigInt min}) async {
    _guard.check();
    if (_closing || DevMode.instance.on || HiddenAssets.fingerprintOf(mnemonic) != _guard.tag) return;
    _closing = true;
    try {
      await _guard.wait(() => _closeEmptiedChecked(mnemonic, kind, channels, min: min));
    } finally {
      _closing = false;
    }
  }

  Future<void> _closeAsset(String mnemonic, String asset, List<Map> channels, {required BigInt min}) async {
    try {
      await _guard.wait(() => _closeEmptied(mnemonic, asset, channels, min: min));
    } catch (e) {
      _guard.check();
      _why('${asset.substring(0, 8)}: close check unavailable: $e');
    }
  }

  @visibleForTesting
  Future<void> closeAssetForTest(String mnemonic, String asset, List<Map> channels, {required BigInt min}) =>
      _closeAsset(mnemonic, asset, channels, min: min);
  @visibleForTesting
  Future<NodePayResult> Function(String, String)? debugPay;
  @visibleForTesting
  Future<Map<String, dynamic>> Function(String nodeKey, String hash)? debugPayStatus;
  @visibleForTesting
  Future<String?> Function()? debugMnemonic;
  @visibleForTesting
  Future<List<Map>> Function(List<String> nodes)? debugStatus;
  @visibleForTesting
  Future<BigInt?> Function(String kind)? debugAllowance;
  @visibleForTesting
  Future<({String invoice, String paymentHash, int? expiresAt})> Function(BigInt sats)? debugArkInvoice;
  @visibleForTesting
  Future<Map<String, dynamic>> Function(String hash)? debugArkReceiveStatus;
  @visibleForTesting
  Future<void> Function()? debugArkRefresh;
  @visibleForTesting
  DateTime Function()? debugNow;
  @visibleForTesting
  Future<void> Function(Duration)? debugSleep;
  @visibleForTesting
  Future<void> moveAssetForTest(String asset, BigInt amount, {String? nodeKey}) =>
      _moveAsset(LeafService.instance, LightningService.instance, asset, amount, amount, nodeKey: nodeKey);

  @visibleForTesting
  Future<BigInt?> Function(String)? debugCloseFee;
  @visibleForTesting
  String Function(String, String)? debugOwnNode;
  @visibleForTesting
  Future<CloseResult> Function(String, String, Map)? debugClose;
  @visibleForTesting
  Future<void> closeEmptiedForTest(String mnemonic, String kind, List<Map> channels, {required BigInt min}) =>
      _closeEmptied(mnemonic, kind, channels, min: min);

  Future<void> _closeEmptiedChecked(String mnemonic, String kind, List<Map> channels, {required BigInt min}) async {
    if (kind != 'BTC') {
      final receives = await _guard.wait(() => _receives(LeafService.instance));
      final givenUp = await _guard.wait(_givenUp);
      if (receivesUnderWay(receives, kind, DateTime.now(), givenUp: givenUp)) return;
    }
    await _guard.wait(() => _loadClosed());
    final btc = kind == 'BTC';
    // A read from before the BTC move landed is not acted on: its balance is the moved one.
    if (btc && _btcLanded != null) {
      final at = (_btcLanded!['at'] as num?)?.toInt() ?? 0;
      if (_now().millisecondsSinceEpoch - at < landedHold.inMilliseconds &&
          legLiquidity(channels, RailTarget.btc()).balance > _big(_btcLanded!['from']) - _big(_btcLanded!['sats'])) {
        _why('BTC channels: their balance is not read since the move yet');
        return;
      }
    }
    final target = btc ? RailTarget.btc() : RailTarget.asset(hex: kind);
    final moving = btc ? (this.moving != null || _btcMove != null) : movingFor(kind) != null;
    for (final c in channels) {
      _guard.check();
      final own = debugOwnNode?.call(mnemonic, kind) ?? (btc ? lnkeys.ownNodeKeyForBtc(mnemonic) : lnkeys.ownNodeKeyForAsset(mnemonic, kind));
      if (c['node_key'] != own || !channelMatches(c, target)) continue;
      final id = '${c['short_channel_id'] ?? c['scid'] ?? c['node_key']}';
      final was = _closed[id];
      if (was != null &&
          !(was['type'] == 'closing' &&
              DateTime.now().millisecondsSinceEpoch - ((was['at'] as num?)?.toInt() ?? 0) > closePending.inMilliseconds)) {
        continue;
      }
      final left = _big(c['balance_units'] ?? c['spendable_units'] ?? 0);
      BigInt? fee;
      try {
        fee = await _guard.wait(() => _closeFee(kind));
      } catch (_) {}
      _guard.check();
      final v = closeVerdict(channel: c, left: left, spendable: _big(c['spendable_units'] ?? 0), fee: fee, min: min, moving: moving);
      closeWhy[id] = v.why;
      if (!v.close) {
        _why('${kind.length > 8 ? kind.substring(0, 8) : kind} channel $id stays open: ${v.why}');
        continue;
      }
      // Held in the figure from the moment the channel leaves the service's list, before its
      // close has answered.
      _closed[id] = {'at': DateTime.now().millisecondsSinceEpoch, 'txid': null, 'type': 'closing', 'kind': kind, 'left': '$left'};
      await _guard.wait(() => _saveClosed());
      notifyListeners();
      try {
        debugPrint('[ambra-ln-ark] closing the emptied ${btc ? 'BTC' : kind.substring(0, 8)} channel $id, $left left in it, fee about $fee');
        final r = await _guard.wait(() => _cooperativeClose(mnemonic, kind, c));
        _closed[id] = {
          'at': DateTime.now().millisecondsSinceEpoch,
          'txid': r.closingTxid,
          'type': r.type,
          'kind': kind,
          'left': '$left',
          'address': r.destination,
        };
        closeWhy[id] = null;
        debugPrint('[ambra-ln-ark] closed $id: ${r.type ?? ''} ${r.closingTxid ?? ''}');
      } on TimeoutException catch (e) {
        // Asked, and not answered: the close may well be under way, so the channel is not asked
        // again, and what it held stays in the figure, until [closePending] has passed.
        closeWhy[id] = 'its close was asked and not answered yet';
        debugPrint('[ambra-ln-ark] close of $id not answered: $e');
      } catch (e) {
        _closed.remove(id);
        closeWhy[id] = 'its close was refused now, and is tried again later: $e';
        debugPrint('[ambra-ln-ark] close of $id refused: $e');
      } finally {
        await _guard.wait(() => _saveClosed());
        notifyListeners();
      }
    }
  }

  Future<CloseResult> _cooperativeClose(String mnemonic, String kind, Map c) async {
    if (debugClose != null) return _guard.wait(() => debugClose!(mnemonic, kind, c));
    final btc = kind == 'BTC';
    final chain = btc ? 'btc' : 'seq';
    final nodeKey = await _guard.wait(() => LightningService.instance.connectNode(mnemonic, chain: chain, asset: btc ? null : kind, checkWallet: _guard.check));
    if (nodeKey != c['node_key']) throw StateError('The channel belongs to a different node.');
    final dest = (await _guard.wait(() => core.receiveAddressAt(mnemonic: mnemonic, index: BtcState.instance.unifiedNext, confidential: false))).address;
    // The device refuses a close of this side's balance to any script it was not told is ours.
    final script = await _guard.wait(() => core.addressScriptPubkey(address: dest));
    await _guard.wait(() => LightningService.instance.approveCloseDestination(nodeKey, script));
    final scid = '${c['short_channel_id'] ?? c['scid'] ?? ''}';
    return await _guard.wait(() => LspClient.channelClose(
        chain: chain,
        destination: dest,
        asset: btc ? null : kind,
        node: nodeKey,
        scid: scid.isEmpty ? null : scid,
        unilateraltimeout: closeUnilateralSeconds,
        // The service answers once the peer has signed, or after the unilateral timeout.
        timeout: const Duration(seconds: closeUnilateralSeconds + 60)));
  }

  /// What closing a channel of [kind] costs this side, in its atoms: about 200 vB at the
  /// default fee rate (2 sat/vB on testnet4; 2 of the policy unit per vB on Sequentia, valued in
  /// the asset at the fee exchange rates). Null when the asset has no rate now.
  Future<BigInt?> _closeFee(String kind) async {
    if (debugCloseFee != null) return _guard.wait(() => debugCloseFee!(kind));
    if (kind == 'BTC') return BigInt.from(400);
    final rates = await _guard.wait(() => ApiClient.feeRates());
    final rate = rates[kind] ?? rates[SeqAssets.labelFor(kind).ticker];
    if (rate == null || rate <= BigInt.zero) return null;
    final policy = BigInt.from(400) * BigInt.from(100000000);
    return (policy + rate - BigInt.one) ~/ rate;
  }

  /// Asks the chain whether each close's payment is there, and marks it counted once the
  /// wallet's own scan of that chain ran after it was first seen there.
  Future<void> _checkClosed() async {
    await _guard.wait(() => _loadClosed());
    var changed = false;
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final v in _closed.values) {
      final txid = v['txid'];
      if (txid is! String || txid.isEmpty || v['seen'] != null || v['type'] == 'unilateral') continue;
      if (now - ((v['at'] as num?)?.toInt() ?? 0) >= closeHold.inMilliseconds) continue;
      final btc = v['kind'] == 'BTC';
      if (v['found'] == null) {
        try {
          final r = await _guard.wait(() => http.get(Uri.parse('${btc ? Backend.testnet4 : Backend.esplora}/tx/$txid/status'), headers: Backend.authHeaders))
              .timeout(const Duration(seconds: 15));
          if (r.statusCode != 200) continue;
        } catch (_) {
          continue;
        }
        v['found'] = now;
        changed = true;
      }
      final scanned = btc ? BtcState.instance.btcScanAt : BtcState.instance.seqScanAt;
      if (scanned != null && scanned.millisecondsSinceEpoch > (v['found'] as num).toInt()) {
        v['seen'] = scanned.millisecondsSinceEpoch;
        changed = true;
      }
    }
    if (changed) {
      await _guard.wait(() => _saveClosed());
      notifyListeners();
    }
  }

  static BigInt _big(Object? v) => BigInt.tryParse('$v'.split('.').first) ?? BigInt.zero;

  final Set<String> _said = {};

  /// Logs why the asset channels' move did nothing, once per reason.
  void _why(String why) {
    if (_said.add(why)) debugPrint('[ambra-ln-ark] assets: $why');
  }

  Future<void> _moveAsset(LeafService leaves, LightningService ln, String asset, BigInt amount, BigInt spendable, {String? nodeKey}) async {
    // What the operator charges and what the claim's margins take is the library's to check
    // (its bound refuses more); a quote refused says why nothing moves.
    await _guard.wait(() => leaves.run('lightning_receive_quote', {'asset': asset, 'amount': '$amount'}));
    final r = await _guard.wait(() => leaves.run('lightning_receive', {'asset': asset, 'amount': '$amount', 'description': 'Ambra: from the channel to the tree'}))
        as Map;
    final hash = '${r['payment_hash']}';
    final baseline = coinBaseline(leaves.coins, asset, '${r['value'] ?? ''}');
    await _guard.wait(() => _markPaid(hash, baseline: baseline));
    final ticker = SeqAssets.labelFor(asset).ticker;
    debugPrint('[ambra-ln-ark] moving $amount of $spendable $ticker (${asset.substring(0, 8)}) from the channel to the tree, '
        'leaf ${r['value']}, fee ${r['fee']}, hash $hash');
    try {
      await _guard.wait(() async => _setMoving(await _guard.wait(() => _receives(leaves)), leaves.coins));
    } catch (_) {
      _guard.check();
    }
    try {
      // Held by the operator until the leaf's round: the call may outlast its wait, and the
      // payment goes on; the leaf wallet's sync claims the leaf and settles it.
      final p = await _guard.wait(() => debugPay?.call('${r['invoice']}', asset) ?? ln.payInvoice(bolt11: '${r['invoice']}', asset: asset, checkWallet: _guard.check));
      debugPrint('[ambra-ln-ark] ${asset.substring(0, 8)} paid: ${p.paid}');
      if (!p.paid) throw StateError('the payment did not complete');
    } on TimeoutException catch (e) {
      debugPrint('[ambra-ln-ark] ${asset.substring(0, 8)} payment still on its way: $e (the receive is followed by its hash)');
    } catch (e) {
      _guard.check();
      if (!LnPaymentLimit.isRefusal(e) && nodeKey != null) {
        final st = await _payStatus(nodeKey, hash);
        if (!_isTerminalPayRefusal(st)) {
          debugPrint('[ambra-ln-ark] ${asset.substring(0, 8)} payment still on its way ($e; state=${st?['state'] ?? 'unreadable'})');
          return;
        }
      }
      // Refused before anything left the channel (no route, the phone's limit): the receive is
      // given up, and nothing is moving.
      debugPrint('[ambra-ln-ark] ${asset.substring(0, 8)} not moved now: $e');
      _assetRefused[asset] = LnPaymentLimit.isRefusal(e) ? _now().add(limitWait - retry) : _now();
      movingFrom.remove(asset);
      await _guard.wait(() => _unmarkPaid(hash));
      try {
        await _guard.wait(() async => _setMoving(await _guard.wait(() => _receives(leaves)), leaves.coins));
      } catch (_) {
        _guard.check();
        if (movingAssets.containsKey(asset)) {
          movingAssets = {for (final e in movingAssets.entries) if (e.key != asset) e.key: e.value};
          await _guard.wait(() => _saveMoving());
          notifyListeners();
        }
      }
    }
  }

  Future<Map> _receives(LeafService leaves) async {
    final read = await _guard.wait(() => leaves.run('lightning_receives'));
    if (read is! Map) throw StateError('Receives could not be read.');
    return read;
  }

  static const _kOwnInvoices = 'ambra.lnToArk.invoices';

  /// The ark invoices this wallet paid from its own channel: a move within the wallet, which
  /// History does not list as money received.
  Future<Set<String>> ownInvoices() async {
    final p = await _preferences();
    return (p.getStringList(_key(_kOwnInvoices)) ?? const []).toSet();
  }

  Future<void> _markOwnInvoice(String invoice) async {
    final p = await _preferences();
    final l = p.getStringList(_key(_kOwnInvoices)) ?? <String>[];
    await _guard.wait(() => p.setStringList(_key(_kOwnInvoices), [...l.length > 50 ? l.sublist(l.length - 50) : l, invoice]));
  }

  Future<Set<String>> _paid() async {
    final p = await _preferences();
    return (p.getStringList(_key(_kPaid)) ?? const []).toSet();
  }

  Future<Map<String, Map<String, dynamic>>> _paidBaselines() async {
    final p = await _preferences();
    try {
      final raw = p.getString(_key(_kPaidBaseline));
      if (raw != null && raw.isNotEmpty) {
        final j = jsonDecode(raw);
        if (j is Map) {
          return {
            for (final e in j.entries)
              if (e.value is Map) '${e.key}': Map<String, dynamic>.from(e.value as Map),
          };
        }
      }
    } catch (_) {}
    return {};
  }

  Future<void> _savePaidBaselines(Map<String, Map<String, dynamic>> baselines, Set<String> keep) async {
    final pruned = {
      for (final e in baselines.entries)
        if (keep.contains(e.key)) e.key: e.value,
    };
    _paidBaselineCache = pruned;
    final p = await _preferences();
    if (pruned.isEmpty) {
      await _guard.wait(() => p.remove(_key(_kPaidBaseline)));
    } else {
      await _guard.wait(() => p.setString(_key(_kPaidBaseline), jsonEncode(pruned)));
    }
  }

  Future<void> _markPaid(String hash, {Map<String, dynamic>? baseline}) async {
    final p = await _preferences();
    final l = p.getStringList(_key(_kPaid)) ?? <String>[];
    final next = l.contains(hash) ? l : [...l.length > 50 ? l.sublist(l.length - 50) : l, hash];
    if (!l.contains(hash)) await _guard.wait(() => p.setStringList(_key(_kPaid), next));
    if (baseline != null) {
      final all = await _paidBaselines();
      all[hash] = baseline;
      await _savePaidBaselines(all, next.toSet());
    }
  }

  /// A receive whose payment was refused: neither moving nor under way.
  Future<void> _unmarkPaid(String hash) async {
    final p = await _preferences();
    final remaining = [...(p.getStringList(_key(_kPaid)) ?? const <String>[]).where((h) => h != hash)];
    await _guard.wait(() => p.setStringList(_key(_kPaid), remaining));
    _paidCache = remaining.toSet();
    final all = await _paidBaselines();
    if (all.remove(hash) != null) await _savePaidBaselines(all, _paidCache!);
    final g = p.getStringList(_key(_kGivenUp)) ?? <String>[];
    await _guard.wait(() => p.setStringList(_key(_kGivenUp), [...g.length > 50 ? g.sublist(g.length - 50) : g, hash]));
  }

  static const _kGivenUp = 'ambra.lnToArk.givenUp';

  Future<Set<String>> _givenUp() async {
    final p = await _preferences();
    return (p.getStringList(_key(_kGivenUp)) ?? const []).toSet();
  }

  Future<List<String>> _setMoving(Map receives, List<dynamic> coins) async {
    final paid = await _guard.wait(() => _paid());
    final baselines = await _guard.wait(() => _paidBaselines());
    _lastReceives = receives;
    _paidCache = paid;
    _paidBaselineCache = baselines;
    final next = movingOf(receives, coins, paid, now: _now(), baseline: baselines);
    final ended = [for (final a in movingAssets.keys) if (!next.containsKey(a)) a];
    movingFrom.removeWhere((a, _) => !next.containsKey(a));
    if (!mapEquals(next, movingAssets)) {
      movingAssets = next;
      await _guard.wait(() => _saveMoving());
      notifyListeners();
    }
    return ended;
  }
}

/// The assets the operator receives over Lightning (`info.server_info.assets[].lightning`: up
/// and receiving). A supervised asset is never one: it cannot be held in a channel.
List<String> lightningLegs(Map? info) {
  final si = info?['server_info'];
  final assets = si is Map ? si['assets'] : null;
  if (assets is! List) return const [];
  return [
    for (final a in assets.whereType<Map>())
      if (a['asset'] is String && a['supervised'] == null && a['lightning'] is Map && a['lightning']['state'] == 'up' &&
          a['lightning']['receives'] == true)
        a['asset'] as String,
  ];
}

/// Whether a Lightning receive of [asset] is under way ([receives]: the leaf wallet's
/// `lightning_receives`): asked and its invoice not lapsed, or held and its leaf coming. One
/// whose payment the wallet saw refused ([givenUp]) is not.
bool receivesUnderWay(Map receives, String asset, DateTime now, {Set<String> givenUp = const {}}) {
  for (final e in receives.entries) {
    final r = e.value;
    if (r is! Map || r['asset'] != asset || givenUp.contains(e.key)) continue;
    final st = r['state'];
    if (st == 'issuing' || st == 'claiming') return true;
    if (st == 'requested' || st == 'waiting') {
      final exp = (r['expires_at'] as num?)?.toInt();
      if (exp == null || exp * 1000 > now.millisecondsSinceEpoch) return true;
    }
  }
  return false;
}

/// Coin states that no longer count in the wallet's leaf balance: a spent or exited leaf
/// from an earlier move of the same amount must not hide a new move.
const _kGoneCoinStates = {'spent', 'exited', 'lost', 'handed', 'void', 'expired'};

/// Snapshot of non-gone coins already held for ([asset], [value]) when a Lightning receive starts,
/// so a pre-existing live leaf from an earlier capped move never masks a new move of the same size.
Map<String, dynamic> coinBaseline(List<dynamic> coins, String asset, String value) {
  final ids = <String>[];
  var anon = 0;
  for (final c in coins.whereType<Map>()) {
    if ('${c['asset'] ?? ''}' != asset || '${c['value'] ?? ''}' != value) continue;
    if (_kGoneCoinStates.contains('${c['state'] ?? ''}')) continue;
    final id = c['leaf_id'];
    if (id != null && '$id'.isNotEmpty) {
      ids.add('$id');
    } else {
      anon++;
    }
  }
  return {'ids': ids, 'anon': anon};
}

/// What of each asset is on its way from the wallet's channel to its tree: each receive it paid
/// ([paid]) not yet received, until a new held coin of its `(asset, value)` beyond [baseline]
/// appears in [coins] (whether `receiving`, `pending`, or already `live`).
Map<String, BigInt> movingOf(Map receives, List<dynamic> coins, Set<String> paid,
    {DateTime? now, Map<String, Map<String, dynamic>> baseline = const {}}) {
  final at = (now ?? DateTime.now()).millisecondsSinceEpoch;
  final out = <String, BigInt>{};

  bool hasNewLeaf(String hash, String asset, String value) {
    final base = baseline[hash];
    final seenIds = base != null && base['ids'] is List
        ? {for (final id in base['ids'] as List) '$id'}
        : const <String>{};
    final baseAnon = (base?['anon'] as num?)?.toInt() ?? 0;
    var anon = 0;
    for (final c in coins.whereType<Map>()) {
      if ('${c['asset'] ?? ''}' != asset || '${c['value'] ?? ''}' != value) continue;
      if (_kGoneCoinStates.contains('${c['state'] ?? ''}')) continue;
      final id = c['leaf_id'];
      if (id != null && '$id'.isNotEmpty) {
        if (!seenIds.contains('$id')) return true;
      } else {
        anon++;
        if (anon > baseAnon) return true;
      }
    }
    return false;
  }

  receives.forEach((hash, r) {
    if (r is! Map || !paid.contains(hash)) return;
    if (r['state'] != 'waiting' && r['state'] != 'issuing') return;
    // An invoice that lapsed unpaid moved nothing.
    final exp = (r['expires_at'] as num?)?.toInt();
    if (r['state'] == 'waiting' && exp != null && exp * 1000 <= at) return;
    if (hasNewLeaf('$hash', '${r['asset'] ?? ''}', '${r['value'] ?? ''}')) return;
    final a = BigInt.tryParse('${r['amount'] ?? ''}');
    if (a == null || a <= BigInt.zero) return;
    out['${r['asset']}'] = (out['${r['asset']}'] ?? BigInt.zero) + a;
  });
  return out;
}

/// The BTC channels' part of BTC's figure while a move of [moving] sats from channels that held
/// [from] is on its way or has just landed, [read] as last read.
BigInt btcChannelPart(BigInt read, {BigInt? moving, BigInt? from, bool landed = false}) {
  if (moving == null || moving <= BigInt.zero) return read;
  if (from == null) return read + moving;
  if (!landed) return from;
  final left = from - moving;
  if (read <= left) return read;
  return left > BigInt.zero ? left : BigInt.zero;
}

/// Whether channel [c] is locked in and can pay now (`CHANNELD_NORMAL`, with its daemon running
/// when `owner` is reported). [channelActive] also takes one still waiting for its funding to
/// confirm, which counts in the figure but routes nothing.
bool channelLockedIn(Map c) {
  if ('${c['state'] ?? ''}'.toUpperCase() != 'CHANNELD_NORMAL') return false;
  if (c.containsKey('owner') && (c['owner'] == null || '${c['owner']}'.isEmpty)) return false;
  return true;
}

/// Whether an emptied channel is closed now, and if not, why it stays (developer mode's words).
/// [left]: this side's balance in it; [fee]: what its close is estimated to cost this side, or
/// null when it cannot be priced; [min]: the least a move is. User mode never pays from a
/// channel, so one that holds too little to move is emptied; one that holds nothing of the
/// wallet's stays.
({bool close, String? why}) closeVerdict(
    {required Map channel, required BigInt left, required BigInt spendable, BigInt? fee, required BigInt min, bool moving = false}) {
  if (moving) return (close: false, why: 'a move from it is still on its way');
  if (!channelLockedIn(channel)) return (close: false, why: 'it is not open for payments now, so it cannot be closed cooperatively');
  if (LightningToArk.amountToMove(spendable, min: min) != null) return (close: false, why: 'it still holds enough to move');
  if (left <= BigInt.zero) return (close: false, why: 'nothing of this wallet’s is left in it');
  if (fee == null) return (close: false, why: 'its closing fee cannot be priced now');
  if (left <= fee * BigInt.from(LightningToArk.closeWorth)) {
    return (close: false, why: 'closing it would cost too much of the $left left in it (about $fee)');
  }
  return (close: true, why: null);
}

/// What the closes in [closed] paid that the wallet's scan does not count yet, in [kind]'s
/// atoms. A channel still in [listed] is counted by the figure itself; a unilateral close pays
/// the node's own address after its delay, not the wallet's, and is not held; a close that never
/// answered is held only for [LightningToArk.closePending].
BigInt closingOf(Map<String, Map<String, dynamic>> closed, String kind, List<Map> listed, DateTime now) {
  final open = {
    for (final c in listed)
      if ('${c['state'] ?? ''}'.toUpperCase().startsWith('CHANNELD')) '${c['short_channel_id'] ?? c['scid'] ?? c['node_key']}',
  };
  final at = now.millisecondsSinceEpoch;
  var n = BigInt.zero;
  closed.forEach((id, v) {
    if (v['kind'] != kind || v['type'] == 'unilateral' || v['seen'] != null) return;
    final when = (v['at'] as num?)?.toInt() ?? 0;
    if (at - when >= LightningToArk.closeHold.inMilliseconds) return;
    final txid = v['txid'];
    final answered = txid is String && txid.isNotEmpty;
    if (!answered && at - when > LightningToArk.closePending.inMilliseconds) return;
    if (open.contains(id)) return;
    n += BigInt.tryParse('${v['left'] ?? ''}') ?? BigInt.zero;
  });
  return n;
}

/// A move belongs to one wallet, including every continuation after a wait.
class _MoveWallet {
  final generation = LeafService.instance.walletGeneration;
  final tag = DevMode.instance.tag;
  bool get current => generation == LeafService.instance.walletGeneration && tag == DevMode.instance.tag;
  void check() {
    if (!current) throw StateError('The wallet changed.');
  }
  Future<T> wait<T>(Future<T> Function() work) async {
    check();
    try {
      return await work();
    } finally {
      check();
    }
  }
}
