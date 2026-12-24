import 'dart:async';
import '../data/user_onchain.dart';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../rust/api.dart' as core;
import '../data/pool_state.dart';
import '../data/stake_words.dart';
import '../data/api_client.dart';
import '../data/ark_btc_service.dart';
import '../data/asset_picker.dart';
import '../data/btc_state.dart';
import '../data/config.dart';
import '../data/btc_lightning.dart' show decodeBtcInvoice;
import '../data/default_words.dart';
import '../data/dev_mode.dart';
import '../data/fee_asset_rule.dart';
import '../data/format.dart';
import '../data/hidden_assets.dart';
import '../data/leaf_service.dart';
import '../data/lightning_service.dart';
import '../data/ln_rail.dart';
import '../data/openamp_service.dart';
import '../data/pay_code.dart';
import '../data/price_service.dart';
import '../data/seqln_keys.dart' as lnkeys;
import '../data/subswap_service.dart' show bolt11AmountMsat;
import '../data/send_request.dart';
import '../data/wallet_cache.dart';
import '../data/wallet_repository.dart';
import '../theme/theme.dart';
import '../widgets/asset_sheet.dart';
import '../widgets/ln_cards.dart';
import '../widgets/widgets.dart';
import 'scan_screen.dart';
import '../data/payment_name_service.dart';
import '../data/lnaddr.dart' show parseLnAddress, resolveLnAddress, resolveLnurlPay, lnurlOfSendInput, lnurlPayUrl, lnurlName, LnAddressError, NamePin, commitNamePin, firstPaymentNote;
import '../data/confidential_pay.dart';
import '../data/on_chain_need.dart';
import '../data/address_payments.dart';
import '../data/pretty_error.dart';

/// Whether a payment of [asset] to [addr] for [amount] (as typed) is the one Max set ([maxFor]):
/// only for the asset the fee is paid in, and only while neither the address nor the amount has
/// changed since. Such a payment is reviewed as Max's drain, with no change.
bool isMaxPayment(String asset, ({String addr, String amount})? maxFor, String addr, String amount) =>
    asset == SeqAssets.policy && maxFor != null && maxFor.addr == addr && maxFor.amount == amount;

@visibleForTesting
Future<core.WalletSync> Function()? sendSyncForTest;
@visibleForTesting
Future<core.BtcBalance> Function()? sendBtcSyncForTest;
/// The wallet's own Lightning channels, read with [sendSyncForTest].
@visibleForTesting
List<Map>? sendLnChannelsForTest;
/// Fee rates used with [sendSyncForTest].
@visibleForTesting
Map<String, BigInt>? sendFeeRatesForTest;

class SendTab extends StatefulWidget {
  const SendTab({super.key, this.isActive = false});
  final bool isActive;
  @override
  State<SendTab> createState() => _SendTabState();
}

class _SendTabState extends State<SendTab> {
  final _addr = TextEditingController();
  final _amount = TextEditingController();
  final _feeRateCtl = TextEditingController(); // sat/vB, optional; empty = network default
  List<core.AssetBalance> _balances = [];
  core.BtcBalance? _btc; // parent-chain (testnet4) balance, sendable like any asset
  List<Map> _lnChannels = const []; // this wallet's own Lightning channels, for the picker's holdings
  Map<String, BigInt> _feeRates = {};
  Map<String, BigInt> _largestCoins = {}; // each asset's largest coin, for the fee-asset rule
  String _assetId = _btcId; // BTC is the first-class default pick (principle 2), not tSEQ
  String? _feeAsset; // the fee asset's id; null = the wallet holds nothing the node accepts
  bool _feeManual = false; // true once the user explicitly picks a fee asset
  bool _loading = true;
  bool _sendingInTree = false; // a payment to a receive code is on its way
  /// What the screen says while coins move out of the Ark for a confidential payment.
  String? _moveSay;

  /// The Sequence token ready to send (in a block, or the wallet's own change) and arriving from
  /// others ([core.sendReady]): the figure Max sends, less its fee. Null until read.
  core.SendReady? _ready;

  /// What Max filled: the address and the amount it set, and the drain behind them. The payment is
  /// reviewed as that drain while both are unchanged.
  ({String addr, String amount})? _maxFor;

  bool get _isFeeAsset => _assetId == SeqAssets.policy;

  /// Max: the drain of every coin behind the figure to the address entered, less the fee, the
  /// amount read from the built transaction.
  Future<void> _max() async {
    final addr = _addr.text.trim();
    if (addr.isEmpty) return _snack(DefaultWords.maxNeedsAddress);
    if (!DevMode.instance.on && !_isRestricted && LeafService.instance.paysInTree(_to)) {
      final service = LeafService.instance;
      final asset = _assetId, destination = _to;
      final generation = service.walletGeneration, wallet = _walletGeneration;
      bool current() => mounted && generation == service.walletGeneration && wallet == _walletGeneration && asset == _assetId && destination == _to;
      try {
        final tree = service.spendableAtoms(asset);
        final money = await service.chainMoney(asset);
        if (!current()) return;
        var most = codeMost(tree: tree, chain: money?.atoms ?? BigInt.zero, minimum: money?.minimum,
          movable: money?.stays == null ? money?.movable ?? BigInt.zero : BigInt.zero,
          margin: money?.margin ?? BigInt.zero);
        if (most <= tree) {
          var fits = most <= BigInt.zero;
          for (var i = 0; i < 4 && most > BigInt.zero; i++) {
            final q = await service.run('send_quote', {'request': destination, 'asset': asset, 'amount': '$most'}, LeafPriority.user);
            if (!current()) return;
            final fee = q is Map ? BigInt.tryParse('${q['fee']}') : null;
            if (fee == null || fee < BigInt.zero) throw const BringRefusal('fee');
            if (most + fee <= tree) { fits = true; break; }
            most = tree - fee;
          }
          if (!fits && most > BigInt.zero) throw const BringRefusal('fee');
        }
        if (!current()) return;
        setState(() {
          _amount.text = formatAtoms((most > BigInt.zero ? most : BigInt.zero).toString(), SeqAssets.labelFor(asset).precision);
          _maxFor = null;
        });
      } catch (_) { if (current()) _snack(DefaultWords.bringRefused); }
      return;
    }
    if (isConfidentialAddress(addr)) return _snack(DefaultWords.maxInTheClear);
    final rate = _rateFor(SeqAssets.policy);
    if (rate == null) return _snack(DefaultWords.maxNoFee);
    final m = await WalletRepository.instance.readMnemonic();
    if (m == null) return;
    try {
      final plan = await core.buildDrainTx(
          mnemonic: m, esploraUrl: Backend.esplora, address: addr, fee: feeAssetParam(SeqAssets.policy, rate));
      if (!mounted) return;
      final amount = formatAtoms(plan.amount.toString(), 8);
      setState(() {
        _amount.text = amount;
        _maxFor = (addr: addr, amount: amount);
      });
    } catch (e) {
      _snack(friendlyError(e));
    }
  }

  /// Whether the payment on the form is the one Max set.
  bool get _isMax => isMaxPayment(_assetId, _maxFor, _addr.text.trim(), _amount.text);

  Future<void> _readReady() async {
    final m = await WalletRepository.instance.readMnemonic();
    if (m == null) return;
    try {
      final r = await core.sendReady(mnemonic: m, esploraUrl: Backend.esplora);
      if (mounted) setState(() => _ready = r);
    } catch (_) {/* the figure stays as last read */}
  }

  /// The way chosen out of a receive code in the recipient field (its receive request,
  /// its ark address or its address), for the payment being reviewed; null when the field
  /// holds a single destination.
  String? _route;

  /// The destination of the payment being reviewed.
  String get _to => _route ?? _addr.text.trim();

  /// The name key this review would pay. Written only once the person confirms, before anything is signed.
  /// Null when this wallet has already paid the name, or when the payment keeps no key.
  NamePin? _namePin;

  /// What the confirm sheet says when [_namePin] is a first payment. Null otherwise.
  String? get _namePinNote => firstPaymentNote(_namePin);

  /// [text] as the review shows it, with the first-payment mark under it when this name is new.
  /// Without a mark, the widget is the same text the review showed before.
  Widget _reviewWords(String text) {
    final pin = _namePinNote;
    final body = Text(text, style: AmbraText.muted);
    if (pin == null) return body;
    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
      body,
      const SizedBox(height: 8),
      Text(pin, key: const Key('send-name-pin'), style: AmbraText.muted),
    ]);
  }

  /// Keeps [_namePin] before a confirmed payment is signed or sent. A sentence means stop, and nothing was written
  /// when the store refused. Null when this payment keeps no key, or the key is now kept.
  Future<String?> _keepNamePin() async {
    final pin = _namePin;
    if (pin == null) return null;
    try {
      await commitNamePin(PaymentNameService.instance.pins, pin);
      return null;
    } on LnAddressError catch (e) {
      return e.message;
    }
  }

  /// Picks the way a receive code ([PayCode]) is paid, without asking, instant first: an
  /// asset to its receive request when this wallet's instant part holds it; BTC to its ark
  /// address when the ark holds the amount, else to its invoice when the ark or Lightning
  /// pays it; anything else to its address ([_byAddress] then says so in plain words).
  Future<String?> _routeOf(PayCode code) async {
    _byAddress = false;
    _why = null;
    if (_isBtc) {
      final sats = parseAtoms(_amount.text, 8);
      final ark = ArkBtcService.instance;
      final some = sats != null && sats > BigInt.zero;
      // One payment of the band's `direct` figure or more goes to the address straight away
      // (ark_limits.dart): the receiving wallet would only move it out of its ark again.
      final large = code.address != null && some ? ark.directWhy(sats) : null;
      if (large != null) {
        _byAddress = true;
        _why = large;
        return code.address;
      }
      if (code.ark != null && ark.open && some && sats <= ark.spendable) return code.ark;
      final inv = code.lightning;
      if (inv != null) {
        final msat = bolt11AmountMsat(inv);
        final want = msat == null ? sats : msat ~/ BigInt.from(1000);
        // The ark pays it over Lightning only within the most the operator takes in one payment
        // (ln_max_payment.dart): above it, the code's address, said so first.
        final fits = LeafService.instance.lnFitsNow('BTC', 'out', want);
        if (want != null && ark.open && want <= ark.spendable && !fits && code.address != null) {
          _byAddress = true;
          _why = DefaultWords.byAddressNoWay;
          return code.address;
        }
        if (want != null && ((ark.open && want <= ark.spendable) || want <= _lnAtoms(_btcId))) return inv;
      }
      _byAddress = code.address != null;
      return code.address ?? code.ark;
    }
    final seq = code.sequentia;
    final paid = seq == null ? null : LeafService.instance.payable(seq);
    if (paid != null) {
      final label = SeqAssets.labelFor(_assetId);
      final atoms = parseAtoms(_amount.text, label.precision);
      // Paid from the instant part when it holds the amount; the review says so otherwise.
      if (atoms == null || atoms <= LeafService.instance.spendableAtoms(_assetId) || code.address == null) return paid;
      if (!DevMode.instance.on) {
        try {
          final chain = await LeafService.instance.chainMoney(_assetId);
          if (chain != null && codeRoute(amount: atoms,
              tree: LeafService.instance.spendableAtoms(_assetId), chain: chain.atoms,
              movable: chain.movable, margin: chain.margin, minimum: chain.minimum, address: true) == 'bring-in') {
            return paid;
          }
        } catch (_) { /* The address remains available when funding cannot be read. */ }
      }
    }
    _byAddress = code.address != null;
    return code.address;
  }

  /// A payment that just left, in History at once ([WalletCache.addPayment]): pending while
  /// it waits for a block ([txid] given), done otherwise.
  /// A payment its payee holds ([hash] given) is pending until it is taken or comes back.
  Future<void> _logSent(String ticker, BigInt atoms, int precision, String rail, {String? txid, String? chain, String? hash}) async {
    try {
      await WalletCache.addPayment({
        'kind': 'payment',
        'ticker': ticker,
        'atoms': atoms.toString(),
        'precision': precision,
        'rail': rail,
        'pending': txid != null || hash != null,
        'txid': ?txid,
        'chain': ?chain,
        'hash': ?hash,
      });
    } catch (_) {/* history tracking is best-effort */}
  }

  /// Whether the payment being reviewed is a receive code paid at its address, because no
  /// instant way fits: the review says so ([DefaultWords.byAddress]), or in its own sentence
  /// ([_why]) when the wallet passed an instant way over on purpose.
  bool _byAddress = false;
  String? _why;

  /// The review's first line for a code paid at its address, followed by when it arrives.
  String? _addressNote(String arrives) {
    if (!_byAddress || DevMode.instance.on) return null;
    final why = _why;
    return why == null ? DefaultWords.byAddress(arrives) : '$why $arrives';
  }
  String? _error;

  /// The synthetic asset id for parent-chain Bitcoin in the picker/state.
  static const _btcId = 'BTC';

  @override
  void initState() {
    super.initState();
    _addr.addListener(_feeFormChanged);
    _amount.addListener(_feeFormChanged);
    WalletRepository.instance.addListener(_walletChanged);
    _btc = BtcState.instance.last; // show BTC at once if the Balance tab already scanned
    _loadCached(); // render the form from last-known balances at once
    _load(); // eager: load at launch (also reloads on activation)
    SendRequest.instance.addListener(_onRequest);
    _boardsSeen = LeafService.instance.boardsMade;
    _btcBoardsSeen = ArkBtcService.instance.boardsMade;
    ArkBtcService.instance.addListener(_onLeaves);
    LeafService.instance.addListener(_onLeaves);
  }

  int _boardsSeen = 0;
  int _btcBoardsSeen = 0;

  void _onLeaves() {
    if (!mounted) return;
    final boards = LeafService.instance.boardsMade;
    if (boards != _boardsSeen || _btcBoardsSeen != ArkBtcService.instance.boardsMade) {
      _btcBoardsSeen = ArkBtcService.instance.boardsMade;
      _boardsSeen = boards;
      unawaited(_load());
    }
    setState(() {});
  }

  /// A request while this tab is already shown; one made while it is not is taken when it opens.
  void _onRequest() {
    if (widget.isActive && SendRequest.instance.pending) unawaited(_allToSelf());
  }

  /// Show the send form instantly using the last-known balances (shared with the
  /// Balance tab's cache), so a cold start never blocks on a spinner. The live
  /// sync below refreshes balances and fee rates in the background.
  Future<void> _loadCached() async {
    final b = await WalletCache.loadBalances();
    if (b == null || !mounted || _balances.isNotEmpty) return; // don't clobber a finished sync
    setState(() {
      // Restricted (OpenAMP) assets are sendable among equals; show last-known.
      _balances = [...b, ...OpenAmpService.instance.balances];
      if (!_feeManual) _feeAsset = _defaultFeeFor(_assetId);
      _loading = false;
    });
  }

  @override
  void didUpdateWidget(SendTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Re-sync when the tab is opened so newly-received assets are sendable
    // without restarting the app. Form fields are preserved across the reload.
    if (widget.isActive && !oldWidget.isActive) {
      if (SendRequest.instance.pending) {
        unawaited(_allToSelf());
      } else {
        _load();
      }
    }
  }

  /// All of the wallet's tSEQ to its own address in the clear, as another screen asked: filled as
  /// Max fills it, then the ordinary review.
  Future<void> _allToSelf() async {
    final to = SendRequest.instance.take();
    if (to == null) return;
    await _load();
    if (!mounted) return;
    setState(() {
      _assetId = SeqAssets.policy;
      _addr.text = to;
      _amount.clear();
      _maxFor = null;
    });
    await _max();
    if (mounted && _isMax) await _review();
  }

  @override
  void dispose() {
    SendRequest.instance.removeListener(_onRequest);
    LeafService.instance.removeListener(_onLeaves);
    ArkBtcService.instance.removeListener(_onLeaves);
    WalletRepository.instance.removeListener(_walletChanged);
    _addr.removeListener(_feeFormChanged);
    _amount.removeListener(_feeFormChanged);
    _addr.dispose();
    _amount.dispose();
    _feeRateCtl.dispose();
    super.dispose();
  }

  /// Asset ids the wallet actually holds (balance > 0). tSEQ is not privileged,
  /// so it only appears here when funded — just like every other asset.
  List<String> _heldIds() => _balances
      .where((b) => (BigInt.tryParse(b.atoms) ?? BigInt.zero) > BigInt.zero)
      .map((b) => b.assetId)
      .toList();

  bool get _isBtc => _assetId == _btcId;

  /// Atoms of [id] spendable in this wallet's own Lightning channels (BTC included).
  BigInt _lnAtoms(String id) {
    if (_lnChannels.isEmpty) return BigInt.zero;
    final t = id == _btcId ? RailTarget.btc() : RailTarget.asset(hex: id, ticker: SeqAssets.labelFor(id).ticker);
    return legLiquidity(_lnChannels, t).spendable;
  }

  /// Atoms of [id] in this wallet's leaves (none until it joined an operator; BTC is never a leaf).
  BigInt _leafAtoms(String id) =>
      LeafService.instance.joined ? (LeafService.instance.leafAtoms()[id] ?? BigInt.zero) : BigInt.zero;

  /// BTC the Bitcoin ark holds (user mode keeps BTC there).
  BigInt _arkSats(String id) =>
      id == _btcId && ArkBtcService.instance.open ? ArkBtcService.instance.held : BigInt.zero;

  /// What the wallet holds of [id] on every rail: on-chain, Lightning, leaves and, for BTC in
  /// user mode, the Bitcoin ark.
  BigInt _heldOf(String id) =>
      (BigInt.tryParse(_balanceOf(id)) ?? BigInt.zero) + _lnAtoms(id) + _leafAtoms(id) + _arkSats(id);

  /// User mode: what of [id] vests later (part of its figure, never of what can be sent).
  BigInt _vestingOf(String id) =>
      !DevMode.instance.on && LeafService.instance.joined ? (LeafService.instance.vestingAtoms()[id] ?? BigInt.zero) : BigInt.zero;

  /// The asset's figure, as the balance shows it: what it holds and what vests later.
  BigInt _totalOf(String id) => _heldOf(id) + _vestingOf(id);

  /// User mode: the sentence a send of [atoms] of the picked asset says when it needs what has not
  /// vested yet (nothing is signed then), or null.
  String? _notVested(BigInt atoms) {
    if (DevMode.instance.on || !LeafService.instance.joined) return null;
    final label = SeqAssets.labelFor(_assetId);
    return LeafService.instance.notVested(_assetId, atoms, _heldOf(_assetId), ticker: label.ticker, precision: label.precision);
  }

  /// The picker's rows in the wallet's order: BTC first (listed even at 0), then every
  /// asset held on any rail, then every other asset the wallet can name, for the search.
  List<String> _pickerIds() {
    final candidates = <String>{
      for (final b in _balances) b.assetId,
      if (LeafService.instance.joined) ...LeafService.instance.leafAtoms().keys,
      if (LeafService.instance.joined && !DevMode.instance.on) ...LeafService.instance.vestingAtoms().keys,
      for (final c in _lnChannels)
        if ('${c['leg'] ?? ''}' != 'btc' && '${c['asset'] ?? ''}'.isNotEmpty) '${c['asset']}',
    };
    return pickerOrder(
      held: candidates.where((id) => _totalOf(id) > BigInt.zero),
      known: SeqAssets.resolvedIds,
    );
  }

  int _chainRead = 0;
  int _walletGeneration = 0;
  void _walletChanged() { _walletGeneration++; }

  Future<void> _load() async {
    final read = ++_chainRead;
    final walletGeneration = _walletGeneration;
    final btcGen = BtcState.instance.generation; // of the wallet the phrase below is read for
    try {
      final test = sendSyncForTest;
      if (test != null) {
        final s = await test();
        final btc = await sendBtcSyncForTest?.call();
        if (!mounted || read != _chainRead || walletGeneration != _walletGeneration) return;
        setState(() {
          _btc = btc;
          _balances = s.balances;
          _lnChannels = sendLnChannelsForTest ?? _lnChannels;
          _largestCoins = largestCoinsOf(s);
          if (sendFeeRatesForTest != null) {
            _feeRates = sendFeeRatesForTest!;
            if (!_feeManual) _feeAsset = _defaultFeeFor(_assetId);
          }
          _loading = false;
        });
        return;
      }
      final m = await WalletRepository.instance.readMnemonic();
      if (m == null) return;
      // Fee rates are independent of the chain sync; fetch + apply them first so
      // fee pricing stays correct even if the sync is slow or fails.
      try {
        final rates = await ApiClient.feeRates();
        if (mounted && rates.isNotEmpty) setState(() => _feeRates = rates);
      } catch (_) {/* fee-rate list unavailable; the default fee still works */}
      unawaited(_readReady());
      // Scan the parent chain concurrently; a BTC failure must not block sending
      // Sequentia assets, so it resolves to null on error.
      final btcF = () async {
        try {
          return await core.btcSync(mnemonic: m, t4Api: Backend.testnet4);
        } catch (_) {
          return null;
        }
      }();
      final ampF = OpenAmpService.instance.refresh(m); // restricted assets, fail-soft
      final s = await core.syncWallet(mnemonic: m, esploraUrl: Backend.esplora);
      final btc = await btcF;
      final amp = await ampF;
      final lnCh = await _ownChannels(m, s.balances);
      if (!mounted || read != _chainRead || walletGeneration != _walletGeneration) return;
      if (BtcState.instance.generation != btcGen) return;
      WalletCache.saveBalances(s.balances); // keep the shared cache fresh
      if (btc != null) BtcState.instance.observe(btc: btc, seqNext: s.nextIndex, generation: btcGen);
      if (!mounted) return;
      setState(() {
        _error = null; // a successful load clears any earlier (transient) error
        _balances = [...s.balances, ...amp];
        _largestCoins = largestCoinsOf(s);
        if (btc != null) _btc = btc;
        if (lnCh != null) _lnChannels = lnCh;
        // The send asset is the user's pick, BTC until they make one (principle 2); a
        // reload never moves it, and never to tSEQ.
        // Default the fee to the asset being sent (asset-agnostic). Keep the
        // user's manual fee choice while they still hold it; otherwise re-apply
        // the default for the current send asset.
        if (_feeManual && _feeAsset != null && !_heldIds().contains(_feeAsset)) {
          _feeManual = false;
        }
        if (!_feeManual) _feeAsset = _defaultFeeFor(_assetId);
        _loading = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          // Keep last-good data on a transient reload error; only surface it when
          // there's nothing to show. Send has no pull-to-refresh, so don't tell
          // the user to "pull down" — the error card carries a Retry button.
          if (_balances.isEmpty) _error = friendlyError(e, pullToRefresh: false);
          _loading = false;
        });
      }
    }
  }

  /// This wallet's own Lightning channels (best-effort: null when Lightning is off or
  /// the provider does not answer), so an asset held only in a channel is still listed
  /// among the wallet's holdings. Keyed like the Balance tab: a node key for BTC and for
  /// every asset the wallet can name or holds.
  Future<List<Map>?> _ownChannels(String m, List<core.AssetBalance> balances) async {
    if (!LightningService.instance.configured) return null;
    try {
      final nodes = <String>{
        lnkeys.ownNodeKeyForBtc(m),
        for (final id in SeqAssets.resolvedIds) lnkeys.ownNodeKeyForAsset(m, id),
        for (final b in balances) lnkeys.ownNodeKeyForAsset(m, b.assetId),
      }.toList();
      final st = await LightningService.instance.getStatus(nodes: nodes);
      return ((st.raw['channels'] as List?) ?? const [])
          .whereType<Map>()
          .where((c) => '${c['node_key'] ?? ''}'.isNotEmpty)
          .toList();
    } catch (_) {
      return null;
    }
  }

  core.AssetBalance? get _selected {
    for (final b in _balances) {
      if (b.assetId == _assetId) return b;
    }
    return null;
  }

  /// The node's rate for an asset from its fee-rate feed; null = not accepted for fees.
  BigInt? _rateFor(String hex) => feeRateFor(_feeRates, hex);

  /// The fee asset's ticker, or a dash when the wallet holds nothing the node accepts.
  String get _feeLabel => _feeAsset == null ? '—' : SeqAssets.labelFor(_feeAsset!).ticker;

  /// True when the send asset is a restricted (OpenAMP enclave) asset — moved via
  /// the enclave transfer flow, not an on-chain PSET, and addressed by account id.
  bool get _isRestricted => OpenAmpService.instance.isRestricted(_assetId);

  /// The fee picker's rows: every asset held on-chain that the node accepts for fees,
  /// tSEQ judged like any other. Restricted (enclave-held) assets cannot pay an
  /// on-chain fee.
  List<String> _feeOptions() => _heldIds()
      .where((id) => !OpenAmpService.instance.isRestricted(id) && _rateFor(id) != null)
      .toList();

  /// The fee asset by the wallet rule ([walletFeeAsset]): the asset sent when the node
  /// accepts it, else the accepted asset whose largest coin covers the most fees; null
  /// when the wallet holds nothing the node accepts. Never a tSEQ fallback.
  String? _defaultFeeFor(String assetId) => walletFeeAsset(
        moved: assetId,
        rates: _feeRates,
        // Before the first sync of this session, the cached balances stand in for the largest coins.
        largestCoin: _largestCoins.isNotEmpty
            ? _largestCoins
            : {for (final b in _balances) b.assetId: BigInt.tryParse(b.atoms) ?? BigInt.zero},
      );

  Future<void> _pickAsset() async {
    final rows = [
      for (final id in _pickerIds())
        AssetPickerItem(
          hex: id,
          ticker: id == _btcId ? 'BTC' : SeqAssets.labelFor(id).ticker,
          name: id == _btcId ? 'Bitcoin' : SeqAssets.labelFor(id).subtitle,
          held: id == _btcId || _totalOf(id) > BigInt.zero,
          hidden: HiddenAssets.instance.isHidden(id),
        ),
    ];
    final picked = await showAssetSheet(
      context,
      title: 'Choose asset',
      rows: rows,
      registrySearch: true,
      balanceOf: (id) => formatAtoms(_totalOf(id).toString(), id == _btcId ? 8 : SeqAssets.labelFor(id).precision),
    );
    if (picked != null) {
      setState(() {
        _assetId = picked;
        // Re-apply the "fee in the asset being sent" default for the new asset.
        // (BTC pays its own fee in BTC, so the fee-asset picker doesn't apply.)
        _feeManual = false;
        _feeAsset = _defaultFeeFor(picked);
        _feeRateCtl.clear(); // the rate unit differs (sat/vB for BTC, asset/vB otherwise)
      });
    }
  }

  Future<void> _pickFee() async {
    final picked = await showAssetSheet(
      context,
      title: 'Pay fee in',
      rows: [
        for (final id in _feeOptions())
          AssetPickerItem(hex: id, ticker: SeqAssets.labelFor(id).ticker, name: SeqAssets.labelFor(id).subtitle),
      ],
      balanceOf: (id) => formatAtoms(_balanceOf(id), SeqAssets.labelFor(id).precision),
    );
    if (picked != null) {
      setState(() {
        _feeManual = true;
        _feeAsset = picked;
      });
    }
  }

  String _balanceOf(String id) {
    if (id == _btcId) return _btc?.balanceSats ?? '0';
    for (final b in _balances) {
      if (b.assetId == id) return b.atoms;
    }
    return '0';
  }

  void _snack(String m) => ScaffoldMessenger.of(context).showSnackBar(ambraSnack(m));

  /// Scan a QR into the recipient field. Accepts a plain address or a BIP21-style
  /// URI (scheme:address?amount=...); the build step validates the address.
  Future<void> _scan() async {
    final raw = await Navigator.of(context).push<String>(MaterialPageRoute(builder: (_) => const ScanScreen()));
    if (raw == null || !mounted) return;
    // A receive code is kept whole: its other ways to pay (instant ones) are in its query.
    try {
      final code = PayCode.read(raw);
      if (code != null && (code.ark != null || code.sequentia != null || code.lightning != null || code.lnurl != null)) {
        setState(() {
          _addr.text = raw.trim();
          if (_isBtc && code.amount != null && double.tryParse(code.amount!) != null) _amount.text = code.amount!;
        });
        return;
      }
    } on FormatException catch (e) {
      return _snack(e.message);
    }
    // An LNURL-pay, kept as it is: Review pays it (ambra#271).
    if (lnurlPayUrl(raw) != null) {
      setState(() => _addr.text = raw.trim());
      return;
    }
    // A payment name, in any spelling a QR code carries it (bare, lightning:, BIP353's ₿).
    final name = parseLnAddress(raw);
    if (name != null) {
      setState(() => _addr.text = '${name.name}@${name.domain}');
      return;
    }
    var s = raw.trim();
    if (s.contains(':')) s = s.substring(s.indexOf(':') + 1); // drop any URI scheme
    String? amount;
    final q = s.indexOf('?');
    if (q >= 0) {
      amount = Uri.splitQueryString(s.substring(q + 1))['amount'];
      s = s.substring(0, q);
    }
    setState(() {
      _addr.text = s;
      if (amount != null && double.tryParse(amount) != null) _amount.text = amount;
    });
  }

  bool _reviewing = false;

  Future<void> _review({bool moved = false}) async {
    if (_reviewing) return;
    setState(() => _reviewing = true);
    try {
      await _reviewOnce(moved: moved);
    } finally {
      if (mounted) setState(() => _reviewing = false);
    }
  }

  Future<void> _reviewOnce({bool moved = false}) async {
    final assetId = _assetId;
    final walletGeneration = _walletGeneration;
    bool current() => mounted && _assetId == assetId && _walletGeneration == walletGeneration;
    _namePin = null;
    _route = null;
    _byAddress = false;
    _why = null;
    // A payment name (lnaddr.dart) is paid as what it stands for: one at the node's own domain at a
    // receive code its wallet left signed with the service, any asset, once the signature checks out
    // against the name's key and the key this wallet paid it at before; another service's in BTC, at
    // the invoice it makes for the amount.
    var input = _addr.text;
    // An LNURL-pay (ambra#271): LUD-16's URL of a payment name is paid as that name; any other is
    // paid in BTC over Lightning, at the invoice it makes for the amount.
    final lnurl = lnurlOfSendInput(input);
    if (lnurl != null) {
      final name = lnurlName(lnurl);
      if (name != null) {
        debugPrint('[ambra-send] an LNURL-pay, paid as the name $name');
        input = name;
      } else {
        try {
          final sats = _isBtc ? parseAtoms(_amount.text, 8) : null;
          final t = await resolveLnurlPay(
            url: lnurl,
            btc: _isBtc,
            msat: sats == null ? null : sats * BigInt.from(1000),
            decodeMsat: (pr) => decodeBtcInvoice(pr)['msat'] as BigInt,
            descriptionHashOf: (pr) => decodeBtcInvoice(pr)['description_hash'] as String?,
            what: 'code',
          );
          if (!mounted || !current()) return;
          debugPrint('[ambra-send] an LNURL-pay at ${lnurl.host}, paid at its invoice');
          _route = t.invoice;
          input = t.invoice!;
        } on LnAddressError catch (e) {
          if (!mounted || !current()) return;
          return _snack(e.message);
        }
      }
    }
    if (parseLnAddress(input) != null) {
      try {
        final sats = _isBtc ? parseAtoms(_amount.text, 8) : null;
        final t = await resolveLnAddress(
          text: input,
          btc: _isBtc,
          msat: sats == null ? null : sats * BigInt.from(1000),
          domain: Backend.lnaddrDomain,
          base: Backend.lsp,
          decodeMsat: (pr) => decodeBtcInvoice(pr)['msat'] as BigInt,
            descriptionHashOf: (pr) => decodeBtcInvoice(pr)['description_hash'] as String?,
          pins: PaymentNameService.instance.pins,
        );
        if (!mounted || !current()) return;
        _namePin = t.pendingPin;
        if (t.invoice != null) _route = t.invoice;
        input = t.code ?? t.invoice!;
      } on LnAddressError catch (e) {
        if (!mounted || !current()) return;
        return _snack(e.message);
      }
    }
    try {
      final code = PayCode.read(input);
      if (code != null) {
        _route = await _routeOf(code);
        if (!mounted || !current()) return;
        if (_route == null) return _snack(DefaultWords.codeTakesAssets);
        final way = _route == code.ark
            ? 'ark'
            : _route == code.lightning
                ? 'invoice'
                : _route == code.address
                    ? 'address'
                    : 'request';
        debugPrint('[ambra-send] a receive code, paid at its $way${_byAddress ? ' (nothing held pays it in seconds)' : ''}');
      }
    } on FormatException catch (e) {
      if (!mounted || !current()) return;
      return _snack(e.message);
    }
    // User mode: BTC the Bitcoin ark holds pays a BTC invoice, an ark address or (BTC
    // picked) a Bitcoin address, chosen without asking; what the ark cannot cover takes
    // the path it always took.
    if (!DevMode.instance.on && ArkBtcService.instance.open) {
      final routed = await _maybeArkBtc();
      if (routed || !mounted || !current()) return;
    }
    // A Lightning invoice in the recipient field is paid over Lightning, whatever asset is picked:
    // the invoice names its own amount, and the pay screen its asset.
    final invoice = bolt11Of(_to);
    if (invoice != null && LightningService.instance.configured) {
      if (!mounted || !current()) return;
      await Navigator.of(context).push(MaterialPageRoute<void>(
          builder: (_) => LnPayScreen(invoice: invoice, beforePay: _keepNamePin, pinNote: _namePinNote)));
      if (!mounted || !current()) return;
      return;
    }
    // A receive code of another wallet on this wallet's operator: paid off the chain, in
    // seconds. Anything else (an address, an invoice, an account id) takes the path it
    // always took.
    if (LeafService.instance.paysInTree(_to)) {
      if (_isBtc || _isRestricted) {
        return _snack(DefaultWords.codeTakesAssets);
      }
      await _reviewInTree(assetId, walletGeneration);
      if (!mounted || !current()) return;
      return;
    }
    LeafService.instance.personActed(); // the wallet's own upkeep keeps off the coins this send spends
    if (assetId == _btcId) {
      await _reviewBtc(assetId, walletGeneration);
      if (!mounted || !current()) return;
      return;
    }
    if (_isRestricted) return _reviewOpenamp();
    final label = SeqAssets.labelFor(assetId);
    final addr = _to;
    final atoms = parseAtoms(_amount.text, label.precision);
    if (addr.isEmpty) return _snack('Enter a recipient address');
    if (atoms == null || atoms <= BigInt.zero) return _snack('Enter a valid amount');
    if (atoms >= (BigInt.one << 64)) return _snack('Amount is too large.'); // u64 FFI guard
    // Max: reviewed as the drain it set, whatever the mode: every coin behind the figure, no change.
    if (_isMax) return _reviewMax(addr, label.ticker);
    final readFrom = DateTime.now();
    Object? chainReadErr;
    if (!DevMode.instance.on) {
      try {
        await _onChainAtoms(assetId);
      } catch (e) {
        chainReadErr = e;
      }
      if (!mounted || _assetId != assetId || walletGeneration != _walletGeneration) return;
    }
    if (chainReadErr != null &&
        (isConfidentialAddress(addr) || !LeafService.instance.open || atoms > LeafService.instance.spendableAtoms(assetId))) {
      return _snack(friendlyError(chainReadErr, pullToRefresh: false));
    }
    final notVested = _notVested(atoms);
    if (notVested != null) return _snack(notVested);
    final read = chainReadErr != null ? BigInt.zero : (BigInt.tryParse(_selected?.atoms ?? '0') ?? BigInt.zero);
    // What a board just spent is not the chain's to pay from, though this reading may still list
    // it: the chain is only tried with what is left beside the board, so a payment right after a
    // board never signs a spent coin.
    final bal = DevMode.instance.on ? read : LeafService.instance.onchainLessBoards(assetId, read, readFrom: readFrom);
    // Default mode: a payment to a confidential address is made so that its amount is hidden
    // (confidential_pay.dart, the web wallet's Send): on the chain, beside a second blinded output
    // to the wallet's own confidential address. When the chain holds too little, a round amount is
    // moved out of the Ark to the wallet's own address first, saying so, never the payment's own.
    var own = BigInt.zero;
    String? confidentialSaid;
    if (!DevMode.instance.on && isConfidentialAddress(addr)) {
      final rate = _rateFor(assetId);
      if (rate == null) return _snack(DefaultWords.addressNotNow);
      final margin = feeMarginAtoms(rate);
      final leaves = LeafService.instance;
      // What the chain holds now, read again: a figure read before the wallet moved its coins into
      // the Ark by itself still counts them.
      final onchain = bal;
      if (!mounted || _assetId != assetId || walletGeneration != _walletGeneration) return;
      debugPrint('[ambra-send] confidential: $atoms of ${assetId.substring(0, 8)}, $onchain on the chain, ${leaves.open ? leaves.spendableAtoms(assetId) : 0} held for instant payments');
      final minLeaf = leaves.open ? minLeaves(leaves.info)[assetId] : null;
      var plan = confidentialPlan(
        amount: atoms,
        margin: margin,
        onchain: onchain,
        instant: leaves.open ? leaves.spendableAtoms(assetId) : null,
        minLeaf: minLeaf,
        precision: label.precision,
      );
      // Part of what is held for instant payments may not be movable now (a channel's balance, a
      // coin not final yet): the library says how much is, and the plan is made on that.
      if (plan.move > BigInt.zero && !moved && leaves.open) {
        try {
          final m = await WalletRepository.instance.readMnemonic();
          if (!mounted || !current()) return;
          if (m != null) {
            final address = await core.receiveAddress(mnemonic: m);
            if (!mounted || !current()) return;
            await leaves.run('offboard_quote', {'asset': assetId, 'amount': '${plan.move}', 'address': address}, LeafPriority.user);
            if (!mounted || !current()) return;
          }
        } catch (e) {
          if (!mounted || !current()) return;
          final live = liveFromRefusal('$e');
          debugPrint('[ambra-send] what can move now: $live');
          if (live != null) {
            plan = confidentialPlan(amount: atoms, margin: margin, onchain: onchain, instant: live, minLeaf: minLeaf, precision: label.precision);
            if (plan.short != null) return _snack(DefaultWords.notMoved);
          }
        }
        if (!mounted || _assetId != assetId || walletGeneration != _walletGeneration) return;
      }
      if (plan.short != null) {
        // What is still arriving would cover it: said so, rather than that the wallet holds too little.
        if (onchain + _leafAtoms(assetId) >= atoms + margin) return _snack(DefaultWords.stillArriving(label.ticker));
        return _snack(DefaultWords.notEnough(formatAtoms('${plan.short}', label.precision), label.ticker));
      }
      debugPrint('[ambra-send] confidential plan: $plan');
      if (plan.move > BigInt.zero && !moved) return _moveOutThenReview(label.ticker, label.precision, onchain + plan.move);
      own = ownShare(amount: atoms, margin: margin, onchain: onchain);
      confidentialSaid = own > BigInt.zero ? DefaultWords.confidentialAmountHidden(label.ticker) : DefaultWords.confidentialSeen;
    }
    // User mode: what the chain cannot cover the instant part pays, out to the address.
    // Also when no coin on the chain can pay the fee: the instant part pays its own (ambra #257).
    if ((atoms > bal || _feeAsset == null) && !DevMode.instance.on && LeafService.instance.open && confidentialSaid == null) {
      if (atoms <= LeafService.instance.spendableAtoms(assetId)) return _reviewOffboard(addr, atoms);
      // Coins still arriving would cover it (the change of a payment just made, a coin just
      // received): said, with when, never as not enough (web wallet #607). What a payment still on
      // its way gives up comes back only as its change.
      final comingBack = (LeafService.instance.arrivingAtoms()[assetId] ?? BigInt.zero) - await WalletCache.pendingOutAtoms(assetId);
      if (!mounted || _assetId != assetId || walletGeneration != _walletGeneration) return;
      if (stillArrivingCovers(atoms, LeafService.instance.spendableAtoms(assetId), comingBack)) {
        return _snack(DefaultWords.stillArrivingWithin(label.ticker, LeafService.instance.addressMinutes()));
      }
      if (atoms <= bal + _leafAtoms(assetId)) return _snack(DefaultWords.addressNotNow);
    }
    if (atoms > bal) return _snack('Amount exceeds your ${label.ticker} balance');

    // Fund checks (fees are multi-asset — another asset's balance can't cover a
    // fee), so the user isn't asked to authorize a doomed payment.
    final feeHex = _feeAsset;
    final feeRate = feeHex == null ? null : _rateFor(feeHex);
    if (feeHex == null || feeRate == null) return _snack(noFeeAssetMessage);
    // The fee comes out of the same asset when it is the one sent: leave a little behind.
    if (feeHex == assetId && atoms == bal) {
      return _snack('Leave a little ${label.ticker} for the network fee; send a bit less.');
    }
    final feeBal = BigInt.tryParse(_balanceOf(feeHex)) ?? BigInt.zero;
    if (feeBal <= BigInt.zero) return _snack('You have no $_feeLabel to pay the fee with.');
    final feeAsset = feeAssetParam(feeHex, feeRate);

    // Optional fee rate in the chosen asset's own units per vByte (never sat/vB,
    // which is a Bitcoin unit). Convert it to the internal rate lwk needs:
    // r × 10^precision × R / 1e5, where R is the asset's published rate (tSEQ's
    // included). Empty = the network default.
    double? feeRateSatKvb;
    final frText = _feeRateCtl.text.trim();
    if (frText.isNotEmpty) {
      final fr = double.tryParse(frText);
      if (fr == null || fr <= 0) return _snack('Enter a valid fee rate, or leave it blank.');
      final label = SeqAssets.labelFor(feeHex);
      feeRateSatKvb = fr * math.pow(10, label.precision) * feeRate.toDouble() / 100000;
    }

    // The wallet's own confidential output goes to an address of its own that is not the one coins
    // are moved out to (index 0): a script seen twice would tell the outputs apart.
    final extra = <core.Recipient>[];
    if (own > BigInt.zero) {
      final m = await WalletRepository.instance.readMnemonic();
      if (!mounted || _assetId != assetId || walletGeneration != _walletGeneration) return;
      if (m == null) return _snack(DefaultWords.couldNotSend);
      final idx = BtcState.instance.unifiedNext < 1 ? 1 : BtcState.instance.unifiedNext;
      final me = await core.receiveAddressAt(mnemonic: m, index: idx, confidential: true);
      if (!mounted || !current()) return;
      extra.add(core.Recipient(address: me.address, assetId: assetId, satoshi: own));
    }
    final note = [_addressNote(DefaultWords.arrivesNextBlock), confidentialSaid].whereType<String>().join(' ');
    if (!mounted || !current()) return;
    final txid = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AmbraColors.panel,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(AmbraRadii.card))),
      builder: (_) => _ReviewSheet(
        extra: extra,
        address: addr,
        assetId: assetId,
        atoms: atoms,
        ticker: label.ticker,
        amountStr: formatAtoms(atoms.toString(), label.precision),
        feeAsset: feeAsset,
        feeLabel: _feeLabel,
        feeRateSatKvb: feeRateSatKvb,
        note: note.isEmpty ? null : note,
        pinNote: _namePinNote,
        beforeSend: _keepNamePin,
      ),
    );
    if (!mounted || !current()) return;
    if (txid != null && mounted && !DevMode.instance.on) {
      // Default mode: what was sent and when it arrives, no transaction id.
      _addr.clear();
      _amount.clear();
      ScaffoldMessenger.of(context).showSnackBar(
          ambraSnack(DefaultWords.sentThen(formatAtoms(atoms.toString(), label.precision), label.ticker, DefaultWords.arrivesNextBlock)));
      _load();
    } else if (txid != null && mounted) {
      _addr.clear();
      _amount.clear();
      ScaffoldMessenger.of(context).showSnackBar(ambraSnack(
        'Sent · ${txid.substring(0, 16)}…',
        action: SnackBarAction(
          label: 'Copy txid',
          textColor: AmbraColors.amber,
          onPressed: () => Clipboard.setData(ClipboardData(text: txid)),
        ),
      ));
      _load();
    }
  }

  /// Review + send Max: the drain of the coins behind the figure, the amount and the fee read from
  /// the transaction built for the review.
  Future<void> _reviewMax(String addr, String ticker) async {
    final rate = _rateFor(SeqAssets.policy);
    if (rate == null) return _snack(DefaultWords.maxNoFee);
    final txid = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AmbraColors.panel,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(AmbraRadii.card))),
      builder: (_) => _ReviewSheet(
        address: addr,
        assetId: SeqAssets.policy,
        atoms: BigInt.zero,
        ticker: ticker,
        amountStr: _amount.text,
        feeAsset: feeAssetParam(SeqAssets.policy, rate),
        feeLabel: ticker,
        feeRateSatKvb: null,
        drain: true,
        note: _addressNote(DefaultWords.arrivesNextBlock),
        pinNote: _namePinNote,
        beforeSend: _keepNamePin,
        // Max read again at Review: when the drain pays another amount now, the field shows it.
        onDrainAmount: (amount) {
          if (!mounted) return;
          setState(() {
            _amount.text = amount;
            _maxFor = (addr: addr, amount: amount);
          });
        },
      ),
    );
    if (txid != null && mounted) {
      final sent = _amount.text;
      _addr.clear();
      _amount.clear();
      _maxFor = null;
      ScaffoldMessenger.of(context).showSnackBar(ambraSnack(DevMode.instance.on
          ? 'Sent · ${txid.substring(0, 16)}…'
          : DefaultWords.sentThen(sent, ticker, DefaultWords.arrivesNextBlock)));
      _load();
    }
  }

  /// Review + send a parent-chain Bitcoin (testnet4) payment. BTC pays its own fee
  /// in BTC (sat/vB), so there's no fee-asset market here — a different path from
  /// the Sequentia send above.
  Future<void> _reviewBtc(String assetId, int walletGeneration) async {
    try {
      final mnemonic = sendBtcSyncForTest == null ? await WalletRepository.instance.readMnemonic() : null;
      if (!mounted || _assetId != assetId || walletGeneration != _walletGeneration) return;
      final test = sendBtcSyncForTest;
      if (mnemonic == null && test == null) return;
      final btc = test != null ? await test() : await core.btcSync(mnemonic: mnemonic!, t4Api: Backend.testnet4);
      if (!mounted || _assetId != assetId || walletGeneration != _walletGeneration) return;
      if (test == null && mnemonic != await WalletRepository.instance.readMnemonic()) return;
      if (!mounted || _assetId != assetId || walletGeneration != _walletGeneration) return;
      setState(() => _btc = btc);
    } catch (e) {
      if (mounted && _assetId == assetId) _snack(friendlyError(e, pullToRefresh: false));
      return;
    }
    final addr = _to;
    final atoms = parseAtoms(_amount.text, 8); // BTC has 8 decimals
    if (addr.isEmpty) return _snack('Enter a recipient address');
    if (atoms == null || atoms <= BigInt.zero) return _snack('Enter a valid amount');
    if (atoms >= (BigInt.one << 64)) return _snack('Amount is too large.');
    final bal = BigInt.tryParse(_balanceOf(_btcId)) ?? BigInt.zero;
    if (atoms > bal) return _snack('Amount exceeds your BTC balance');

    double feeRate = 0; // 0 => the core uses the testnet4 default
    final frText = _feeRateCtl.text.trim();
    if (frText.isNotEmpty) {
      final fr = double.tryParse(frText);
      if (fr == null || fr <= 0) return _snack('Enter a valid fee rate (sat/vB), or leave it blank.');
      feeRate = fr;
    }

    final txid = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AmbraColors.panel,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(AmbraRadii.card))),
      builder: (_) => _BtcReviewSheet(
        address: addr,
        amountSats: atoms,
        amountStr: formatAtoms(atoms.toString(), 8),
        feeRate: feeRate,
        note: _addressNote(DefaultWords.arrivesAfterBlock),
        pinNote: _namePinNote,
        beforeSend: _keepNamePin,
      ),
    );
    if (txid != null) unawaited(_logSent('BTC', atoms, 8, 'btc', txid: txid, chain: 'btc'));
    if (txid != null && mounted) {
      _addr.clear();
      _amount.clear();
      ScaffoldMessenger.of(context).showSnackBar(ambraSnack(
        'Sent BTC · ${txid.substring(0, 16)}…',
        action: SnackBarAction(
          label: 'Copy txid',
          textColor: AmbraColors.amber,
          onPressed: () => Clipboard.setData(ClipboardData(text: txid)),
        ),
      ));
      _load();
    }
  }

  /// What the wallet holds of [asset] on the chain now, read again.
  Future<BigInt> _onChainAtoms(String asset) async {
    final walletGeneration = _walletGeneration;
    final test = sendSyncForTest;
    final m = test == null ? await WalletRepository.instance.readMnemonic() : '';
    if (m == null) throw StateError('Wallet is unavailable');
    final s = test != null ? await test() : await core.syncWallet(mnemonic: m, esploraUrl: Backend.esplora);
    if (walletGeneration != _walletGeneration || (test == null && m != await WalletRepository.instance.readMnemonic())) throw StateError('Wallet changed while reading balances. Please try again.');
    if (mounted) {
      setState(() {
        _balances = [...s.balances, ...OpenAmpService.instance.balances];
        _largestCoins = largestCoinsOf(s);
        if (!_feeManual) _feeAsset = _defaultFeeFor(_assetId);
      });
    }
    for (final b in s.balances) {
      if (b.assetId == asset) return BigInt.tryParse(b.atoms) ?? BigInt.zero;
    }
    return BigInt.zero;
  }

  /// User mode, a confidential address: [need] atoms of the asset (the amount and a margin for its
  /// fee) are moved out of the Ark to the wallet's own address, the screen saying so while they
  /// move, and the payment is then reviewed on the chain. When they cannot be moved, one sentence
  /// says why and nothing moves.
  Future<void> _moveOutThenReview(String ticker, int precision, BigInt need) async {
    final asset = _assetId;
    setState(() {
      _sendingInTree = true;
      _moveSay = null;
    });
    try {
      await ensureOnChain(
        asset: asset,
        ticker: ticker,
        precision: precision,
        need: need,
        onChain: () => _onChainAtoms(asset),
        purpose: DefaultWords.confidentialPurpose,
        say: (t) {
          if (mounted) setState(() => _moveSay = t);
        },
      );
    } on OnChainRefusal catch (e) {
      if (mounted) {
        setState(() {
          _sendingInTree = false;
          _moveSay = null;
        });
        _snack(e.message);
      }
      return;
    } catch (e) {
      if (mounted) {
        setState(() {
          _sendingInTree = false;
          _moveSay = null;
        });
        _snack(DefaultWords.notMoved);
      }
      return;
    }
    if (!mounted) return;
    await _load();
    if (!mounted) return;
    setState(() {
      _sendingInTree = false;
      _moveSay = null;
    });
    if (_assetId != asset) return;
    return _reviewOnce(moved: true);
  }

  /// User mode: a payment to an address out of the leaves (the library's `offboard`),
  /// quoted first and made only on the quote shown.
  Future<void> _reviewOffboard(String address, BigInt atoms) async {
    final label = SeqAssets.labelFor(_assetId);
    final args = {'asset': _assetId, 'amount': atoms.toString(), 'address': address};
    final Map quote;
    try {
      final q = await LeafService.instance.run('offboard_quote', args, LeafPriority.user);
      if (q is! Map) throw LeafRefusal('refused', 'no quote');
      quote = q;
    } catch (_) {
      return _snack(DefaultWords.addressNotNow);
    }
    if (!mounted) return;
    final amountStr = formatAtoms(atoms.toString(), label.precision);
    final feeAtoms = BigInt.tryParse('${(quote['fee'] is Map) ? (quote['fee'] as Map)['amount'] : 0}') ?? BigInt.zero;
    final arrives = '${DefaultWords.arrivesIn(LeafService.instance.offboardMinutes(quote))} ${DefaultWords.keepOpen}';
    // The same payment already on its way: sending this pays it twice (web pending-sends.js).
    final same = await LeafService.instance.samePendingNow(_assetId, atoms, address);
    if (!mounted) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: AmbraColors.panel,
        title: Text(DefaultWords.review(amountStr, label.ticker), style: AmbraText.title),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(arrives, style: AmbraText.muted),
          if (same) ...[
            const SizedBox(height: 8),
            const Text(DefaultWords.sameOnItsWay, key: Key('send-same-on-its-way'), style: AmbraText.muted),
          ],
          if (feeAtoms > BigInt.zero) ...[
            const SizedBox(height: 8),
            Text(DefaultWords.fee(formatAtoms(feeAtoms.toString(), label.precision), label.ticker), style: AmbraText.muted),
          ],
          if (_namePinNote != null) ...[
            const SizedBox(height: 8),
            Text(_namePinNote!, key: const Key('send-name-pin'), style: AmbraText.muted),
          ],
        ]),
        actions: [
          GhostButton(label: 'Cancel', onPressed: () => Navigator.pop(context, false)),
          TextButton(key: const Key('send-offboard-confirm'), onPressed: () => Navigator.pop(context, true), child: const Text('Send')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final stop = await _keepNamePin();
    if (stop != null) return _snack(stop);
    if (!mounted) return;
    setState(() => _sendingInTree = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      // Written down while it waits for a round: an app closed meanwhile makes it once on reopening.
      final v = await LeafService.instance.payPending('offboard', {...args, 'shown': quote},
          kind: 'address', asset: _assetId, atoms: atoms, to: address, ticker: label.ticker, precision: label.precision);
      // The same payment asked again while the first is on its way is that first one: nothing
      // more is sent or written down, and the person is told so, never "Sent" a second time.
      final already = offboardAlready(v);
      final id = v is Map && v['offboard'] != null ? '${v['offboard']}' : null;
      if (!already) {
        // Written down with the library's id for it, so it is followed to its end (ambra's
        // address_payments.dart; web wallet #604): "Sent" only once the library has made it.
        await WalletCache.addPayment({
          'kind': 'payment',
          'ticker': label.ticker,
          'atoms': atoms.toString(),
          'precision': label.precision,
          'rail': 'address',
          'pending': true,
          'asset': _assetId,
          'address': address,
          'fee_atoms': feeAtoms.toString(),
          'offboard': ?id,
          if (id != null) 'stage': 'pending',
        });
      }
      if (!mounted) return;
      _addr.clear();
      _amount.clear();
      if (already || id == null) {
        messenger.showSnackBar(ambraSnack(already
            ? DefaultWords.sentAlready(amountStr, label.ticker, arrives)
            : DefaultWords.sendingLater(amountStr, label.ticker)));
      } else {
        unawaited(_followOffboard(messenger, id, address, amountStr, label.ticker));
      }
      await LeafService.instance.refresh();
    } on BringRefusal catch (e) {
      if (mounted) _snack(bringRefusalText(e));
    } catch (e) {
      if (mounted) _snack(LeafRefusal.of(e).message);
    } finally {
      if (mounted) setState(() => _sendingInTree = false);
    }
    _load();
  }

  /// A payment to an address out of the tree, followed from Send to its end: "Sending" while the
  /// library has not made it (this screen open meanwhile signs its part of the settlement), then
  /// "Sent", or that it was not made. The end is said here once; Balance says it otherwise.
  Future<void> _followOffboard(ScaffoldMessengerState messenger, String id, String address, String amountStr, String ticker) async {
    final sending = messenger.showSnackBar(SnackBar(
      key: const Key('send-offboard-sending'),
      content: Text(DefaultWords.sendingLater(amountStr, ticker), style: const TextStyle(color: AmbraColors.txt, fontWeight: FontWeight.w600)),
      backgroundColor: AmbraColors.panel,
      behavior: SnackBarBehavior.floating,
      persist: false,
      duration: kOffboardFollow,
    ));
    final until = DateTime.now().add(kOffboardFollow);
    String? stage;
    while (DateTime.now().isBefore(until)) {
      await Future<void>.delayed(const Duration(seconds: 5));
      stage = await LeafService.instance.followAddressPayments(sync: true, id: id);
      if (stage == 'made' || offboardEnded(stage)) break;
    }
    debugPrint('[ambra-send] payment to an address $id: $stage');
    if (stage == 'made') {
      sending.close();
      messenger.showSnackBar(ambraSnack(DefaultWords.sentMade(amountStr, ticker, LeafService.instance.addressMinutes())));
    } else if (offboardEnded(stage)) {
      sending.close();
      await WalletCache.markTold(id);
      messenger.showSnackBar(ambraSnack(offboardNewsText(stage, address, amountStr, ticker)));
    }
    if (mounted) _load();
  }

  /// Pays out of the Bitcoin ark when the destination is one it pays and it holds the
  /// amount; answers whether it took the payment (or refused it in plain words).
  Future<bool> _maybeArkBtc() async {
    final ark = ArkBtcService.instance;
    final generation = ark.walletGeneration, wallet = _walletGeneration, asset = _assetId;
    bool sameWallet() => generation == ark.walletGeneration && wallet == _walletGeneration;
    bool current() => mounted && sameWallet();
    final raw = _to;
    final inv = bolt11Of(raw);
    final dest = inv ?? raw;
    final btcInvoice = inv != null && RegExp(r'^lntb[0-9]', caseSensitive: false).hasMatch(inv);
    final kind = ark.kindOf(dest);
    BigInt? sats;
    if (kind == 'lightning' && btcInvoice) {
      final msat = bolt11AmountMsat(inv);
      // An invoice naming no amount, or none above zero: the old path deals with it.
      if (msat == null || msat <= BigInt.zero) return false;
      // Rounded up, as the ark pays it.
      sats = (msat + BigInt.from(999)) ~/ BigInt.from(1000);
    } else if (kind == 'ark' || (kind == 'onchain' && _isBtc)) {
      sats = parseAtoms(_amount.text, 8);
      if (sats == null || sats <= BigInt.zero) {
        _snack('Enter a valid amount');
        return true;
      }
    } else {
      return false;
    }
    if (sats > ark.spendable) {
      if (kind == 'onchain') return false; // an address is paid as before
      // An invoice the wallet's own Lightning holds enough for is paid there, at once.
      if (kind == 'lightning' && LightningService.instance.configured && sats <= _lnAtoms(_btcId)) return false;
      _snack(ark.spendable > BigInt.zero
          ? DefaultWords.btcUpTo(formatAtoms(ark.spendable.toString(), 8))
          : DefaultWords.noBtcThisWay);
      return true;
    }
    // Like the web wallet's default-mode invoice path: a bare invoice has no
    // address to fall back to. Handle the refusal here so Lightning is not offered.
    if (kind == 'lightning' && !LeafService.instance.lnFitsNow('BTC', 'out', sats)) {
      _snack(DefaultWords.payTooLarge);
      return true;
    }
    // The fee is read before the review, which is never shown without it.
    final typed = _amount.text;
    bool unchanged() => current() && _assetId == asset && _to == raw && _amount.text == typed;
    final ArkQuote quote;
    try {
      quote = await ark.quote(kind, dest, sats);
    } catch (e) {
      debugPrint('[ambra-send] no fee for a payment from the ark: $e');
      if (!unchanged()) return true;
      if (kind == 'onchain') return false; // an address is paid as before
      // An invoice goes the other way only if the wallet's own Lightning holds enough for it.
      if (kind == 'lightning' && LightningService.instance.configured && sats <= _lnAtoms(_btcId)) return false;
      _snack(DefaultWords.couldNotSend);
      return true;
    }
    if (!unchanged()) return true;
    final fee = quote.fee;
    if (!quote.payable || sats + fee > ark.spendable) {
      // As above: an address the chain's own BTC covers is paid from there.
      final chain = BigInt.tryParse(_btc?.balanceSats ?? '');
      if (kind == 'onchain' && (chain == null || chain >= sats)) return false;
      if (kind == 'lightning' && LightningService.instance.configured && sats <= _lnAtoms(_btcId)) return false;
      final room = ark.spendable - fee;
      _snack(room <= BigInt.zero
          ? DefaultWords.btcFeeShort
          : (room < sats ? DefaultWords.btcUpTo(formatAtoms(room.toString(), 8)) : DefaultWords.couldNotSend));
      return true;
    }
    final amountStr = formatAtoms(sats.toString(), 8);
    final fast = kind != 'onchain';
    if (!mounted) return true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: AmbraColors.panel,
        title: Text(DefaultWords.review(amountStr, 'BTC'), style: AmbraText.title),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          // A code paid at its address says why first.
          if (!fast && _addressNote(DefaultWords.arrivesAfterBlock) != null) ...[
            Text(_addressNote(DefaultWords.arrivesAfterBlock)!, key: const Key('send-why'), style: AmbraText.muted),
            const SizedBox(height: 6),
          ],
          Text('To  ${dest.length > 24 ? '${dest.substring(0, 12)}…${dest.substring(dest.length - 8)}' : dest}',
              style: AmbraText.muted),
          const SizedBox(height: 6),
          if (fast || _addressNote(DefaultWords.arrivesAfterBlock) == null)
            Text(fast ? DefaultWords.reviewLine : DefaultWords.arrivesAfterBlock, style: AmbraText.muted),
          const SizedBox(height: 8),
          Text(fee > BigInt.zero ? DefaultWords.fee(formatAtoms(fee.toString(), 8), 'BTC') : DefaultWords.noFees,
              key: const Key('send-btc-fee'), style: AmbraText.muted),
          if (_namePinNote != null) ...[
            const SizedBox(height: 8),
            Text(_namePinNote!, key: const Key('send-name-pin'), style: AmbraText.muted),
          ],
        ]),
        actions: [
          GhostButton(label: 'Cancel', onPressed: () => Navigator.pop(context, false)),
          TextButton(key: const Key('send-btc-confirm'), onPressed: () => Navigator.pop(context, true), child: const Text('Send')),
        ],
      ),
    );
    if (ok != true || !mounted || !unchanged()) return true;
    final stop = await _keepNamePin();
    if (stop != null) {
      if (mounted) _snack(stop);
      return true;
    }
    if (!mounted) return true;
    setState(() => _sendingInTree = true);
    final started = DateTime.now();
    final messenger = ScaffoldMessenger.of(context);
    try {
      // An invoice is held to the fee reviewed.
      final r = kind == 'lightning' ? await ark.payInvoice(dest, maxFee: fee) : await ark.send(dest, sats);
      // Another wallet is open now: nothing of this payment is said or recorded in it.
      if (!sameWallet()) return true;
      final secs = DateTime.now().difference(started).inMilliseconds / 1000;
      // An invoice whose payee holds the payment is not paid until they take it: "On its way"
      // until then, followed to its end even after this screen is left.
      final held = kind == 'lightning' && r['state'] != 'complete' && r['payment_hash'] is String ? '${r['payment_hash']}' : null;
      unawaited(_logSent('BTC', sats, 8, kind == 'onchain' ? 'address' : (kind == 'lightning' ? 'lightning' : 'ark'), hash: held));
      if (held != null) unawaited(_followHeld(messenger, held, amountStr, started));
      if (!current()) return true;
      _addr.clear();
      _amount.clear();
      messenger.showSnackBar(ambraSnack(held != null
          ? DefaultWords.payWaiting
          : (fast ? DefaultWords.sent(amountStr, 'BTC', secs) : DefaultWords.btcSentAfterBlock(amountStr))));
    } catch (e) {
      debugPrint('ark send refused: $e');
      // Neither another wallet nor an edited form is paid another way, or quoted again.
      if (!current()) return true;
      setState(() => _sendingInTree = false);
      if (!unchanged()) {
        _snack(DefaultWords.couldNotSend);
        return true;
      }
      if (kind == 'lightning' && ArkBtcService.feeRefused(e)) {
        _snack(DefaultWords.feeChanged);
        return _maybeArkBtc();
      }
      // Never worse than before: an invoice or an address the ark could not pay goes the
      // way it always went; an ark address has no other way.
      if (kind != 'ark') return false;
      _snack(DefaultWords.couldNotSend);
    } finally {
      if (mounted) setState(() => _sendingInTree = false);
    }
    _load();
    return true;
  }

  /// A payment out of the ark its payee holds, followed until they take it ("Sent …") or it
  /// comes back ("Not paid …", the BTC in the balance again); History follows it too.
  Future<void> _followHeld(ScaffoldMessengerState messenger, String hash, String amountStr, DateTime started) async {
    final generation = ArkBtcService.instance.walletGeneration;
    final out = await ArkBtcService.instance.payOutcome(hash);
    debugPrint('[ambra-ark] held payment $hash: $out');
    // The outcome read after a wallet switch is not this payment's.
    bool stillSame() => generation == ArkBtcService.instance.walletGeneration;
    if (out == 'pending' || !stillSame()) return;
    await WalletCache.settleHeld(hash, paid: out == 'complete', stillValid: stillSame);
    if (!stillSame()) return;
    final secs = DateTime.now().difference(started).inMilliseconds / 1000;
    messenger.showSnackBar(ambraSnack(out == 'complete' ? DefaultWords.sent(amountStr, 'BTC', secs) : DefaultWords.payCameBack));
    if (mounted) _load();
  }

  /// A payment to a receive code ([LeafService.paysInTree]): off the chain, from this
  /// wallet's leaves, as the library's `send`. User mode says a refusal in its plain words.
  Future<void> _reviewInTree(String assetId, int walletGeneration, {BigInt? quotedFee}) async {
    final destination = _to;
    final mnemonic = await WalletRepository.instance.readMnemonic();
    if (!mounted || _assetId != assetId || walletGeneration != _walletGeneration) return;
    final label = SeqAssets.labelFor(assetId);
    final atoms = parseAtoms(_amount.text, label.precision);
    if (atoms == null || atoms <= BigInt.zero) return _snack('Enter a valid amount');
    if (atoms >= (BigInt.one << 64)) return _snack('Amount is too large.');
    final notVested = _notVested(atoms);
    if (notVested != null) return _snack(notVested);
    final service = LeafService.instance;
    final generation = service.walletGeneration;
    bool current() => mounted && walletGeneration == _walletGeneration && generation == service.walletGeneration;
    final instant = service.spendableAtoms(assetId);
    BringPlan? move;
    if (!DevMode.instance.on && atoms > instant) {
      try {
        final chain = await service.chainMoney(assetId);
        if (!current()) return;
        if (chain != null) move = bringPlan(amount: atoms, tree: instant, chain: chain);
      } catch (_) { if (current()) _snack(DefaultWords.bringRefused); return; }
    }
    final amountStr = formatAtoms(atoms.toString(), label.precision);
    if (atoms > instant && move == null) {
      final arriving = LeafService.instance.arrivingAtoms()[assetId] ?? BigInt.zero;
      if (atoms <= instant + arriving) {
        return _snack(DefaultWords.stillArriving(label.ticker));
      }
      return _snack('Amount exceeds your ${label.ticker} balance');
    }
    if (!mounted) return;
    // The channel reads hold while the person reviews, so the payment never waits behind one.
    LeafService.instance.holdReads(const Duration(minutes: 5));
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: AmbraColors.panel,
        title: Text(DefaultWords.review(amountStr, label.ticker), style: AmbraText.title),
        content: _reviewWords(move == null ? (quotedFee == null ? DefaultWords.reviewLine : '${DefaultWords.reviewLine}\n${DefaultWords.fee(formatAtoms(quotedFee.toString(), label.precision), label.ticker)}') :
          '${DefaultWords.bringIn(move.minutes)}\n${DefaultWords.bringFees(formatAtoms(move.margin.toString(), label.precision), label.ticker)}\n${DefaultWords.bringTotal(formatAtoms((atoms + move.margin).toString(), label.precision), label.ticker)}'),
        actions: [
          GhostButton(label: 'Cancel', onPressed: () => Navigator.pop(context, false)),
          TextButton(key: const Key('send-code-confirm'), onPressed: () => Navigator.pop(context, true), child: const Text('Send')),
        ],
      ),
    );
    LeafService.instance.holdReads(Duration.zero);
    if (ok != true || !mounted || _assetId != assetId || walletGeneration != _walletGeneration) return;
    if (mnemonic != await WalletRepository.instance.readMnemonic()) return;
    if (!mounted || _assetId != assetId || walletGeneration != _walletGeneration) return;
    final stop = await _keepNamePin();
    if (stop != null) return _snack(stop);
    if (!mounted || _assetId != assetId || walletGeneration != _walletGeneration) return;
    setState(() => _sendingInTree = true);
    final started = DateTime.now();
    try {
      final args = {'request': destination, 'amount': atoms.toString(), 'asset': assetId};
      if (!current()) return;
      if (DevMode.instance.on) {
        await LeafService.instance.pay('send', args, false);
      } else {
        // Written down while it waits for a round: an app closed meanwhile makes it once on reopening.
        await LeafService.instance.payPending('send', args,
            kind: 'code', asset: assetId, atoms: atoms, to: destination, ticker: label.ticker, precision: label.precision, bring: move);
      }
      final secs = DateTime.now().difference(started).inMilliseconds / 1000;
      unawaited(_logSent(label.ticker, atoms, label.precision, 'tree'));
      if (!mounted) return;
      _addr.clear();
      _amount.clear();
      ScaffoldMessenger.of(context)
          .showSnackBar(ambraSnack(DefaultWords.sent(amountStr, label.ticker, secs)));
      await LeafService.instance.refresh();
    } catch (e) {
      if (e is BringFeeMoved && current()) {
        setState(() => _sendingInTree = false);
        _snack(DefaultWords.feeMoved);
        await _reviewInTree(assetId, walletGeneration, quotedFee: e.fee);
      } else if (mounted) {
        _snack(e is BringRefusal ? bringRefusalText(e) : LeafRefusal.of(e).message);
      }
    } finally {
      if (mounted) setState(() => _sendingInTree = false);
    }
    _load();
  }

  /// Review + send a restricted (OpenAMP) asset. The enclave holds the funds; the
  /// recipient is addressed by their OpenAMP account id (AID), not an address, and
  /// the fee is taken by conversion inside the enclave (no any-asset fee market).
  /// The wallet drafts the transfer, Schnorr-signs each sighash on-device, and
  /// completes it — the signing key never leaves the phone.
  Future<void> _reviewOpenamp() async {
    final label = SeqAssets.labelFor(_assetId);
    final recipient = _addr.text.trim();
    final atoms = parseAtoms(_amount.text, label.precision);
    if (recipient.isEmpty) return _snack('Enter a recipient account id (AID)');
    if (atoms == null || atoms <= BigInt.zero) return _snack('Enter a valid amount');
    if (atoms >= (BigInt.one << 64)) return _snack('Amount is too large.');
    final bal = BigInt.tryParse(_selected?.atoms ?? '0') ?? BigInt.zero;
    if (atoms > bal) return _snack('Amount exceeds your ${label.ticker} balance');

    final txid = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AmbraColors.panel,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(AmbraRadii.card))),
      builder: (_) => _OpenampReviewSheet(
        recipientAid: recipient,
        assetId: _assetId,
        atoms: atoms,
        ticker: label.ticker,
        amountStr: formatAtoms(atoms.toString(), label.precision),
        pinNote: _namePinNote,
        beforeSend: _keepNamePin,
      ),
    );
    if (txid != null && mounted) {
      _addr.clear();
      _amount.clear();
      ScaffoldMessenger.of(context).showSnackBar(ambraSnack(
        'Sent · ${txid.substring(0, txid.length < 16 ? txid.length : 16)}…',
        action: SnackBarAction(
          label: 'Copy txid',
          textColor: AmbraColors.amber,
          onPressed: () => Clipboard.setData(ClipboardData(text: txid)),
        ),
      ));
      _load();
    }
  }

  /// Offboards quote their own fee from leaves, not the wallet's chain coins.
  void _feeFormChanged() {
    if (mounted) setState(() {});
  }

  bool get _showNetworkFee {
    if (DevMode.instance.on) return true;
    final input = _addr.text.trim();
    if (input.isEmpty || LeafService.instance.paysInTree(input)) return false;
    try {
      if (PayCode.read(input) != null) return false;
    } on FormatException {
      return false;
    }
    final bal = BigInt.tryParse(_balanceOf(_assetId)) ?? BigInt.zero;
    final atoms = parseAtoms(_amount.text, SeqAssets.labelFor(_assetId).precision) ?? BigInt.zero;
    if (bal <= BigInt.zero || atoms > bal) return false;
    if (!isConfidentialAddress(input) && _feeAsset == null &&
        LeafService.instance.open && atoms > BigInt.zero &&
        atoms <= LeafService.instance.spendableAtoms(_assetId)) {
      return false;
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final label = SeqAssets.labelFor(_assetId);
    final held = _heldIds();
    final canPickFee = _feeOptions().length > 1; // more than one held asset to choose from
    final canSend = !_loading && !_reviewing && _error == null;
    final prec = _isBtc ? 8 : label.precision;
    final balStr = formatDisplayAtoms(_balanceOf(_assetId), prec);
    final totalAtoms = _totalOf(_assetId).toString();
    final shownAtoms = !DevMode.instance.on ? totalAtoms : _balanceOf(_assetId);
    final shownRounded = !displayIsExact(shownAtoms, prec);
    final totalPrefix = displayIsExact(totalAtoms, prec) ? '' : '~';
    final balPrefix = displayIsExact(_balanceOf(_assetId), prec) ? '' : '~';
    // The form spends on-chain coins; when part of the holding sits in Lightning or
    // leaves, the field says which part it can send.
    final elsewhere = _lnAtoms(_assetId) + _leafAtoms(_assetId) > BigInt.zero;
    // Nothing anywhere: no asset on any rail, and no BTC on the chain, in Lightning or on the ark.
    // What vests later is held too: a wallet holding only that is not told to get coins.
    final nothingHeld = !{
          ...held,
          if (LeafService.instance.joined) ...LeafService.instance.leafAtoms().keys,
          if (LeafService.instance.joined && !DevMode.instance.on) ...LeafService.instance.vestingAtoms().keys,
        }.any((id) => _totalOf(id) > BigInt.zero) &&
        _totalOf(_btcId) == BigInt.zero;
    return Column(
      children: [
        Expanded(
          child: ListView(padding: const EdgeInsets.fromLTRB(20, 20, 20, 24), children: [
            const Text('Send', style: AmbraText.h1),
            const SizedBox(height: 20),
            if (_loading)
              const Padding(padding: EdgeInsets.only(top: 40), child: Center(child: CircularProgressIndicator(color: AmbraColors.amber)))
            else if (_error != null)
              AmbraCard(
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Text(_error!, style: const TextStyle(color: AmbraColors.red)),
                  const SizedBox(height: 14),
                  SecondaryButton(label: 'Retry', icon: Icons.refresh, onPressed: _load),
                ]),
              )
            else ...[
              if (nothingHeld) ...[
                const AmbraCard(
                    child: Text(
                        'Nothing to send yet. Get free testnet coins from the faucet (More tab), '
                        'or receive funds to your address.',
                        style: AmbraText.muted)),
                const SizedBox(height: 18),
              ],
              const SectionLabel('Asset'),
              const SizedBox(height: 8),
              _PickerField(
                key: const ValueKey('send-asset-picker'),
                label: _isBtc ? 'BTC' : label.ticker,
                trailing: !DevMode.instance.on
                    ? 'balance $totalPrefix${formatDisplayAtoms(totalAtoms, prec)}'
                    : (elsewhere ? '$balPrefix$balStr on-chain' : 'balance $balPrefix$balStr'),
                onTap: _pickAsset,
              ),
              // The picker line is rounded for reading; say so, and keep the exact figure one tap away
              // (outside the picker, so tapping it never opens the asset list).
              if (shownRounded)
                Padding(
                  padding: const EdgeInsets.only(top: 6, left: 4),
                  child: Tooltip(
                    key: const ValueKey('send-balance-exact'),
                    message: 'Exact: ${formatAtoms(shownAtoms, prec)} ${_isBtc ? 'BTC' : label.ticker}',
                    triggerMode: TooltipTriggerMode.tap,
                    child: Text('~ rounded · tap for exact balance', style: AmbraText.sub),
                  ),
                ),
              const SizedBox(height: 18),
              AmbraField(
                label: _isRestricted
                    ? 'Recipient account id (AID)'
                    : (LeafService.instance.open && !DevMode.instance.on ? DefaultWords.recipient : 'Recipient address'),
                controller: _addr,
                hint: _isRestricted
                    ? 'their OpenAMP account id'
                    : (LeafService.instance.open && !DevMode.instance.on
                        ? DefaultWords.recipientHint
                        : (LightningService.instance.configured ? 'tb1…, tsqb1… or a Lightning invoice' : 'tb1… or tsqb1…')),
                mono: true,
                suffix: _isRestricted
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.qr_code_scanner, color: AmbraColors.amber2),
                        tooltip: 'Scan QR',
                        onPressed: _scan,
                      ),
              ),
              const SizedBox(height: 18),
              AmbraField(label: 'Amount (${_isBtc ? 'BTC' : label.ticker})', controller: _amount, hint: '0.0'),
              if (!DevMode.instance.on && !_isRestricted && LeafService.instance.paysInTree(_to))
                TextButton(key: const Key('send-max'), onPressed: _max, child: const Text(DefaultWords.max)),
              if (_isFeeAsset && _ready != null) ...[
                const SizedBox(height: 6),
                Row(children: [
                  Expanded(
                    child: Text(
                      [
                        DefaultWords.sendReady(formatAtoms(_ready!.atoms.toString(), 8), label.ticker),
                        if (_ready!.arriving > BigInt.zero)
                          DefaultWords.sendArriving(formatAtoms(_ready!.arriving.toString(), 8), label.ticker),
                      ].join(' '),
                      key: const Key('send-ready'),
                      style: AmbraText.sub,
                    ),
                  ),
                  if (DevMode.instance.on || !LeafService.instance.paysInTree(_to))
                    TextButton(key: const Key('send-max'), onPressed: _max, child: const Text(DefaultWords.max)),
                ]),
              ],
              const SizedBox(height: 18),
              if (_isRestricted) ...[
                // Restricted (OpenAMP) assets move inside the enclave; the fee is
                // taken by conversion there, so there's no any-asset fee market.
                const Text('Restricted asset: sent via the OpenAMP enclave to a recipient '
                    'account id. The fee is taken by conversion inside the enclave.',
                    style: AmbraText.sub),
              ] else if (_isBtc) ...[
                // Parent-chain Bitcoin pays its own fee in BTC (sat/vB is a Bitcoin
                // unit and only correct here); there's no any-asset fee market.
                if (DevMode.instance.on) ...[
                  const Text('Bitcoin (testnet4): the fee is paid in BTC at the rate below.', style: AmbraText.sub),
                  const SizedBox(height: 16),
                  AmbraField(label: 'Fee rate (sat/vB, optional)', controller: _feeRateCtl, hint: 'default 2'),
                ] else
                  const Text(DefaultWords.btcFee, style: AmbraText.sub),
              ] else if (_showNetworkFee) ...[
                // The instant part quotes its own fee in review (ambra #257).
                // Default mode shows this panel only for the wallet's chain coins.
                SectionLabel(DevMode.instance.on ? 'Pay fee in' : 'Network fee'),
                const SizedBox(height: 8),
                _PickerField(
                  label: _feeLabel,
                  trailing: DevMode.instance.on && canPickFee ? 'any asset you hold' : null,
                  onTap: DevMode.instance.on && canPickFee ? _pickFee : null,
                ),
                const SizedBox(height: 10),
                if (_feeAsset == null)
                  const WarnCallout(noFeeAssetMessage)
                else
                  Text(
                    DevMode.instance.on
                        ? 'Fee paid in $_feeLabel at the node\'s published rate. '
                            'Confirmation depends on producers accepting it.'
                        : DefaultWords.feeIn(_feeLabel),
                    style: AmbraText.sub,
                  ),
                // The fee rate in the chosen asset's own units per vByte (e.g. OILX/vB, tSEQ/vB);
                // the actual fee is shown, estimated, on the review screen. Blank = network default.
                // Developer mode only: default mode has no fee-rate field.
                if (DevMode.instance.on) ...[
                  const SizedBox(height: 16),
                  AmbraField(label: 'Fee rate ($_feeLabel/vB, optional)', controller: _feeRateCtl, hint: ''),
                ],
              ],
            ],
            if (_moveSay != null) ...[
              const SizedBox(height: 16),
              Text(_moveSay!, key: const Key('send-moving'), style: AmbraText.sub),
            ],
          ]),
        ),
        if (canSend)
          BottomActionBar(children: [
            PrimaryButton(
                key: const Key('send-review'),
                label: 'Review & send',
                icon: Icons.north_east,
                busy: _sendingInTree,
                onPressed: _sendingInTree ? null : _review),
          ]),
      ],
    );
  }
}

class _PickerField extends StatelessWidget {
  const _PickerField({super.key, required this.label, this.trailing, this.onTap});
  final String label;
  final String? trailing;
  final VoidCallback? onTap;
  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(AmbraRadii.input),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
        decoration: BoxDecoration(
          color: AmbraColors.panelDeep,
          border: Border.all(color: AmbraColors.line),
          borderRadius: BorderRadius.circular(AmbraRadii.input),
        ),
        child: Row(children: [
          Text(label, style: AmbraText.body),
          const Spacer(),
          if (trailing != null) Text(trailing!, style: AmbraText.sub),
          if (onTap != null) ...[const SizedBox(width: 8), const Icon(Icons.expand_more, color: AmbraColors.dim, size: 20)],
        ]),
      ),
    );
  }
}

class _ReviewSheet extends StatefulWidget {
  const _ReviewSheet({
    required this.address,
    required this.assetId,
    required this.atoms,
    required this.ticker,
    required this.amountStr,
    required this.feeAsset,
    required this.feeLabel,
    required this.feeRateSatKvb,
    this.note,
    this.pinNote,
    this.extra = const [],
    this.dev,
    this.drain = false,
    this.onDrainAmount,
    this.beforeSend,
  });
  /// Max: told the drain's amount when it is not the one the form shows.
  final void Function(String amount)? onDrainAmount;
  /// Max: the payment is the drain of the coins behind the Send screen's figure, its amount read
  /// from the transaction built here.
  final bool drain;
  /// Outputs beside the payment: a confidential payment's own output to the wallet.
  final List<core.Recipient> extra;
  /// A plain sentence over the figures (a receive code paid at its address, and why).
  final String? note;
  /// Said when this payment is the first to a name. Null when the name was paid before, or is not a name.
  final String? pinNote;
  final String address;
  final String assetId;
  final BigInt atoms;
  final String ticker;
  final String amountStr;
  final core.FeeAsset? feeAsset;
  final String feeLabel;
  final double? feeRateSatKvb;
  /// Developer mode's sheet when true, default mode's when false; the mode now when null.
  final bool? dev;
  /// Called after the person confirms and before anything is signed. A sentence stops the payment.
  final Future<String?> Function()? beforeSend;

  @override
  State<_ReviewSheet> createState() => _ReviewSheetState();
}

/// Max's drain, as a test builds it (null: the core builds it).
@visibleForTesting
Future<core.DrainPlan> Function(String address, core.FeeAsset fee)? drainForTest;

/// Max's review, for a widget test: [amountStr] is what the form shows.
@visibleForTesting
Widget maxReviewSheetForTest({required String amountStr, required void Function(String) onDrainAmount, required bool dev}) =>
    _ReviewSheet(
        address: 'tb1qtest',
        assetId: SeqAssets.policy,
        atoms: BigInt.zero,
        ticker: 'tSEQ',
        amountStr: amountStr,
        feeAsset: core.FeeAsset(assetId: SeqAssets.policy, rate: BigInt.from(100000000)),
        feeLabel: 'tSEQ',
        feeRateSatKvb: null,
        drain: true,
        onDrainAmount: onDrainAmount,
        dev: dev);

/// The review of a payment on the chain from the wallet's own coins, for a widget test.
@visibleForTesting
Widget chainReviewSheetForTest(
        {required String address, required String amountStr, required String ticker, required bool dev, String? pinNote}) =>
    _ReviewSheet(extra: const [], address: address, assetId: '00' * 32, atoms: BigInt.one, ticker: ticker, amountStr: amountStr,
        feeAsset: null, feeLabel: ticker, feeRateSatKvb: null, dev: dev, pinNote: pinNote);

class _ReviewSheetState extends State<_ReviewSheet> {
  bool _busy = false; // signing + broadcasting
  bool _loading = true; // building the tx to estimate the fee
  String? _error;
  String? _pset; // built up front so the fee estimate is the exact tx we send
  core.PsetFee? _feeEst;
  String? _drainAmount; // Max: what the built drain pays
  bool _drainChanged = false; // Max: the coins behind the figure changed since Max was pressed

  String get _amountStr => _drainAmount ?? widget.amountStr;

  @override
  void initState() {
    super.initState();
    _prepare();
  }

  /// Build the actual transaction now so the review can show the real fee (in
  /// the chosen asset), then reuse that exact PSET on confirm.
  Future<void> _prepare() async {
    try {
      if (widget.drain) {
        final test = drainForTest;
        final core.DrainPlan plan;
        if (test != null) {
          plan = await test(widget.address, widget.feeAsset!);
        } else {
          final m = await WalletRepository.instance.readMnemonic();
          if (m == null) throw Exception('wallet unavailable');
          plan = await core.buildDrainTx(mnemonic: m, esploraUrl: Backend.esplora, address: widget.address, fee: widget.feeAsset!);
        }
        final amount = formatAtoms(plan.amount.toString(), 8);
        if (amount != widget.amountStr) widget.onDrainAmount?.call(amount);
        if (mounted) {
          setState(() {
            _pset = plan.pset;
            // The drain's own fee, from the transaction built here.
            _feeEst = core.PsetFee(assetId: widget.feeAsset!.assetId, atoms: plan.fee.toString());
            _drainAmount = amount;
            _drainChanged = amount != widget.amountStr;
            _loading = false;
          });
        }
        return;
      }
      final m = await WalletRepository.instance.readMnemonic();
      if (m == null) throw Exception('wallet unavailable');
      final pset = await core.buildSendTx(
        mnemonic: m,
        esploraUrl: Backend.esplora,
        recipients: [core.Recipient(address: widget.address, assetId: widget.assetId, satoshi: widget.atoms), ...widget.extra],
        feeRateSatKvb: widget.feeRateSatKvb,
        feeAsset: widget.feeAsset,
      );
      core.PsetFee? fee;
      try {
        fee = await core.psetFee(pset: pset);
      } catch (_) {/* the estimate is best-effort; the send still works */}
      if (mounted) {
        setState(() {
          _pset = pset;
          _feeEst = fee;
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = _pretty(e);
          _loading = false;
        });
      }
    }
  }

  /// The estimated fee in the asset it's paid in, plus the reference equivalent.
  String _feeEstStr() {
    final f = _feeEst!;
    final label = SeqAssets.labelFor(f.assetId);
    final amt = formatAtoms(f.atoms, label.precision);
    final ref = PriceService.instance.refValue(label.ticker, f.atoms, label.precision);
    final refStr = ref != null ? '  (≈ ${PriceService.instance.fmtRef(ref)} ${PriceService.instance.ref})' : '';
    return '$amt ${label.ticker}$refStr';
  }

  Future<void> _confirm() async {
    final pset = _pset;
    if (pset == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final ok = await WalletRepository.instance.requirePaymentAuth();
      if (!ok) {
        setState(() {
          _busy = false;
          _error = 'Authentication failed or cancelled; payment not sent.';
        });
        return;
      }
      final stop = await widget.beforeSend?.call();
      if (stop != null) {
        if (mounted) {
          setState(() {
            _busy = false;
            _error = stop;
          });
        }
        return;
      }
      final m = await WalletRepository.instance.readMnemonic();
      if (m == null) throw Exception('wallet unavailable');
      final signed = await core.signPset(mnemonic: m, pset: pset);
      final txid = await core.finalizeAndBroadcast(mnemonic: m, esploraUrl: Backend.esplora, pset: signed);
      if (mounted) Navigator.pop(context, txid);
    } catch (e) {
      final words = await _sendError(e, pset);
      if (mounted) {
        setState(() {
          _busy = false;
          _error = words;
        });
      }
    }
  }

  /// The fee as default mode says it: its amount in the asset it is paid in.
  String _feePlain() {
    final f = _feeEst!;
    final label = SeqAssets.labelFor(f.assetId);
    return DefaultWords.fee(formatAtoms(f.atoms, label.precision), label.ticker);
  }

  @override
  Widget build(BuildContext context) => (widget.dev ?? DevMode.instance.on) ? _devSheet(context) : _plainSheet(context);

  /// Default mode's review, the one every other payment has (the web wallet's
  /// docs/DEFAULT_MODE.md, Send; ambra#241): "Send `amount` `TICKER`?", to whom, the fee, when it
  /// arrives, and Cancel and Send. No network, no fee asset, no "sign".
  Widget _plainSheet(BuildContext context) {
    final a = widget.address;
    final to = a.length > 24 ? '${a.substring(0, 12)}\u2026${a.substring(a.length - 8)}' : a;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(DefaultWords.review(_amountStr, widget.ticker), key: const Key('send-review-title'), style: AmbraText.h1),
          const SizedBox(height: 10),
          if (widget.note != null)
            Text(widget.note!, key: const Key('send-by-address-note'), style: AmbraText.sub)
          else
            const Text(DefaultWords.arrivesNextBlock, style: AmbraText.sub),
          if (widget.pinNote != null) ...[
            const SizedBox(height: 8),
            Text(widget.pinNote!, key: const Key('send-name-pin'), style: AmbraText.sub),
          ],
          if (_drainChanged) ...[
            const SizedBox(height: 8),
            const Text(DefaultWords.maxAmountChanged, key: Key('send-max-changed'), style: AmbraText.sub),
          ],
          const SizedBox(height: 18),
          AmbraCard(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Column(children: [
              _Row('To', to, mono: true),
              if (_feeEst != null) Padding(
                padding: const EdgeInsets.symmetric(vertical: 10),
                child: Align(alignment: Alignment.centerLeft, child: Text(_feePlain(), key: const Key('send-review-fee'), style: AmbraText.body)),
              ),
            ]),
          ),
          const SizedBox(height: 14),
          if (_error != null)
            Padding(padding: const EdgeInsets.only(bottom: 12), child: Text(_error!, style: const TextStyle(color: AmbraColors.red))),
          PrimaryButton(
              key: const Key('send-review-send'),
              label: 'Send',
              busy: _busy,
              onPressed: (_busy || _loading || _pset == null) ? null : _confirm),
          const SizedBox(height: 6),
          GhostButton(label: 'Cancel', onPressed: _busy ? null : () => Navigator.pop(context)),
        ]),
      ),
    );
  }

  /// Developer mode's sheet: every detail of the transaction.
  Widget _devSheet(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const Text('Confirm payment', style: AmbraText.h1),
          if (_drainChanged) ...[
            const SizedBox(height: 10),
            const Text(DefaultWords.maxAmountChanged, key: Key('send-max-changed'), style: AmbraText.sub),
          ],
          if (widget.note != null) ...[
            const SizedBox(height: 10),
            Text(widget.note!, key: const Key('send-by-address-note'), style: AmbraText.sub),
          ],
          if (widget.pinNote != null) ...[
            const SizedBox(height: 8),
            Text(widget.pinNote!, key: const Key('send-name-pin'), style: AmbraText.sub),
          ],
          const SizedBox(height: 18),
          AmbraCard(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Column(children: [
              _Row('Amount', '$_amountStr ${widget.ticker}'),
              _Row('To', widget.address, mono: true),
              _Row('Network', 'sequentia-testnet'),
              _Row('Fee paid in', widget.feeLabel),
              _Row('Network fee (est.)', _loading ? 'estimating…' : (_feeEst != null ? _feeEstStr() : 'unavailable')),
            ]),
          ),
          const SizedBox(height: 14),
          if (_error != null)
            Padding(padding: const EdgeInsets.only(bottom: 12), child: Text(_error!, style: const TextStyle(color: AmbraColors.red))),
          PrimaryButton(
              label: 'Confirm & sign',
              busy: _busy,
              icon: Icons.fingerprint,
              onPressed: (_busy || _loading || _pset == null) ? null : _confirm),
          const SizedBox(height: 6),
          GhostButton(label: 'Cancel', onPressed: _busy ? null : () => Navigator.pop(context)),
        ]),
      ),
    );
  }
}

/// Review + broadcast a parent-chain Bitcoin (testnet4) payment. Builds + signs
/// up front (via [core.btcPrepare]) so the review shows the real fee, then
/// broadcasts that exact transaction on confirm.
class _BtcReviewSheet extends StatefulWidget {
  const _BtcReviewSheet({
    required this.address,
    required this.amountSats,
    required this.amountStr,
    required this.feeRate,
    this.note,
    this.pinNote,
    this.beforeSend,
  });
  /// A plain sentence over the figures (a receive code paid at its address, and why).
  final String? note;
  /// Said when this payment is the first to a name. Null when the name was paid before, or is not a name.
  final String? pinNote;
  final String address;
  final BigInt amountSats;
  final String amountStr;
  final double feeRate;
  /// Called after the person confirms and before the transaction is broadcast. A sentence stops it.
  final Future<String?> Function()? beforeSend;

  @override
  State<_BtcReviewSheet> createState() => _BtcReviewSheetState();
}

class _BtcReviewSheetState extends State<_BtcReviewSheet> {
  bool _busy = false; // broadcasting
  bool _loading = true; // building + signing to estimate the fee
  String? _error;
  core.BtcTx? _tx;

  @override
  void initState() {
    super.initState();
    _prepare();
  }

  Future<void> _prepare() async {
    try {
      final m = await WalletRepository.instance.readMnemonic();
      if (m == null) throw Exception('wallet unavailable');
      final tx = await core.btcPrepare(
        mnemonic: m,
        t4Api: Backend.testnet4,
        address: widget.address,
        amountSats: widget.amountSats,
        feeRate: widget.feeRate,
      );
      if (mounted) {
        setState(() {
          _tx = tx;
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = _pretty(e);
          _loading = false;
        });
      }
    }
  }

  String _feeStr() {
    final tx = _tx!;
    final amt = formatAtoms(tx.feeSats, 8);
    final ref = PriceService.instance.refValue('BTC', tx.feeSats, 8);
    final refStr = ref != null ? '  (≈ ${PriceService.instance.fmtRef(ref)} ${PriceService.instance.ref})' : '';
    return '$amt BTC$refStr · ${tx.inputs} input${tx.inputs == 1 ? '' : 's'}, ${tx.vsize} vB';
  }

  String _totalStr() {
    final fee = BigInt.tryParse(_tx!.feeSats) ?? BigInt.zero;
    return '${formatAtoms((widget.amountSats + fee).toString(), 8)} BTC';
  }

  Future<void> _confirm() async {
    final tx = _tx;
    if (tx == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final ok = await WalletRepository.instance.requirePaymentAuth();
      if (!ok) {
        setState(() {
          _busy = false;
          _error = 'Authentication failed or cancelled; payment not sent.';
        });
        return;
      }
      final stop = await widget.beforeSend?.call();
      if (stop != null) {
        if (mounted) {
          setState(() {
            _busy = false;
            _error = stop;
          });
        }
        return;
      }
      final txid = await core.btcBroadcast(t4Api: Backend.testnet4, txHex: tx.hex);
      if (mounted) Navigator.pop(context, txid);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = _pretty(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const Text('Confirm Bitcoin payment', style: AmbraText.h1),
          if (widget.note != null) ...[
            const SizedBox(height: 10),
            Text(widget.note!, key: const Key('send-btc-by-address-note'), style: AmbraText.sub),
          ],
          if (widget.pinNote != null) ...[
            const SizedBox(height: 8),
            Text(widget.pinNote!, key: const Key('send-name-pin'), style: AmbraText.sub),
          ],
          const SizedBox(height: 18),
          AmbraCard(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Column(children: [
              _Row('Amount', '${widget.amountStr} BTC'),
              _Row('To', widget.address, mono: true),
              _Row('Network', 'Bitcoin testnet4'),
              _Row('Network fee', _loading ? 'estimating…' : (_tx != null ? _feeStr() : 'unavailable')),
              if (!_loading && _tx != null) _Row('Total', _totalStr()),
            ]),
          ),
          const SizedBox(height: 14),
          if (_error != null)
            Padding(padding: const EdgeInsets.only(bottom: 12), child: Text(_error!, style: const TextStyle(color: AmbraColors.red))),
          PrimaryButton(
              label: 'Confirm & send',
              busy: _busy,
              icon: Icons.fingerprint,
              onPressed: (_busy || _loading || _tx == null) ? null : _confirm),
          const SizedBox(height: 6),
          GhostButton(label: 'Cancel', onPressed: _busy ? null : () => Navigator.pop(context)),
        ]),
      ),
    );
  }
}

/// Review + send a restricted (OpenAMP) asset. Two-phase, like [_ReviewSheet]:
/// `_prepare` drafts the transfer and VERIFIES it on-device (recompute every
/// enclave sighash, refuse on any mismatch, decode the real effects) before the
/// user sees anything; `_confirm` signs the locally recomputed digests and
/// completes it. The signing key never leaves the phone, and the wallet never
/// blind-signs the server's digest (spec 0.4(3)).
class _OpenampReviewSheet extends StatefulWidget {
  const _OpenampReviewSheet({
    required this.recipientAid,
    required this.assetId,
    required this.atoms,
    required this.ticker,
    required this.amountStr,
    this.pinNote,
    this.beforeSend,
  });
  final String recipientAid;
  final String assetId;
  final BigInt atoms;
  final String ticker;
  final String amountStr;
  /// Said when this payment is the first to a name. Null when the name was paid before, or is not a name.
  final String? pinNote;
  /// Called after the person confirms and before the transfer is signed. A sentence stops it.
  final Future<String?> Function()? beforeSend;

  @override
  State<_OpenampReviewSheet> createState() => _OpenampReviewSheetState();
}

class _OpenampReviewSheetState extends State<_OpenampReviewSheet> {
  bool _busy = false; // signing + completing
  bool _loading = true; // drafting + verifying + decoding
  String? _error;
  OpenampPrepared? _prepared;

  @override
  void initState() {
    super.initState();
    _prepare();
  }

  Future<void> _prepare() async {
    try {
      final m = await WalletRepository.instance.readMnemonic();
      if (m == null) throw Exception('wallet unavailable');
      final prepared = await OpenAmpService.instance.prepareTransfer(
        mnemonic: m,
        assetId: widget.assetId,
        recipientAid: widget.recipientAid,
        atoms: widget.atoms,
      );
      if (mounted) {
        setState(() {
          _prepared = prepared;
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = _pretty(e);
          _loading = false;
        });
      }
    }
  }

  String _tickerOf(String assetHex) => SeqAssets.labelFor(assetHex).ticker;
  int _precisionOf(String assetHex) => SeqAssets.labelFor(assetHex).precision;

  /// The decoded, locally verified effects as review rows.
  List<Widget> _effectRows() {
    final p = _prepared;
    if (p == null) return const [];
    final e = p.effects;
    final rows = <Widget>[];
    final spent = e.myInputsSpent.length;
    rows.add(_Row('Spending', '$spent of your ${widget.ticker} enclave ${spent == 1 ? 'output' : 'outputs'}'));
    if (p.convertAtoms != null && p.convertAtoms! > BigInt.zero) {
      rows.add(_Row('Fee (converted)',
          '${formatAtoms(p.convertAtoms!.toString(), _precisionOf(widget.assetId))} ${widget.ticker} (in-asset)'));
    }
    for (final o in e.outputs) {
      if (o.isFee) continue; // the fee is summarised above
      final amt = (o.value != null && o.asset != null)
          ? '${formatAtoms(o.value!.toString(), _precisionOf(o.asset!))} ${_tickerOf(o.asset!)}'
          : 'confidential';
      final dest = o.mine ? 'to you (change/receipt)' : 'to recipient';
      rows.add(_Row('Output', '$amt · $dest'));
    }
    return rows;
  }

  Future<void> _confirm() async {
    final prepared = _prepared;
    if (prepared == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final ok = await WalletRepository.instance.requirePaymentAuth();
      if (!ok) {
        setState(() {
          _busy = false;
          _error = 'Authentication failed or cancelled; payment not sent.';
        });
        return;
      }
      final stop = await widget.beforeSend?.call();
      if (stop != null) {
        if (mounted) {
          setState(() {
            _busy = false;
            _error = stop;
          });
        }
        return;
      }
      final m = await WalletRepository.instance.readMnemonic();
      if (m == null) throw Exception('wallet unavailable');
      final txid = await OpenAmpService.instance.completePrepared(prepared, m);
      if (mounted) Navigator.pop(context, txid);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = _pretty(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = _prepared;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const Text('Confirm transfer', style: AmbraText.h1),
          if (widget.pinNote != null) ...[
            const SizedBox(height: 8),
            Text(widget.pinNote!, key: const Key('send-name-pin'), style: AmbraText.sub),
          ],
          const SizedBox(height: 18),
          if (_loading)
            const Padding(
                padding: EdgeInsets.symmetric(vertical: 28),
                child: Center(child: CircularProgressIndicator(color: AmbraColors.amber)))
          else if (p != null) ...[
            AmbraCard(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Column(children: [
                _Row('Amount', '${widget.amountStr} ${widget.ticker}'),
                _Row('To (AID)', widget.recipientAid, mono: true),
                _Row('Via', 'OpenAMP enclave (verified on-device)'),
                ..._effectRows(),
              ]),
            ),
            if (p.effects.anyConfidential)
              const Padding(
                padding: EdgeInsets.only(top: 12),
                child: Text(
                    'This transfer contains confidential outputs the wallet cannot fully decode. '
                    'This transfer cannot be signed.',
                    style: TextStyle(color: AmbraColors.red)),
              ),
          ],
          const SizedBox(height: 14),
          if (_error != null)
            Padding(padding: const EdgeInsets.only(bottom: 12), child: Text(_error!, style: const TextStyle(color: AmbraColors.red))),
          PrimaryButton(
              label: 'Confirm & sign',
              busy: _busy,
              icon: Icons.fingerprint,
              onPressed: (_busy || _loading || _prepared == null) ? null : _confirm),
          const SizedBox(height: 6),
          GhostButton(label: 'Cancel', onPressed: _busy ? null : () => Navigator.pop(context)),
        ]),
      ),
    );
  }
}

class _Row extends StatelessWidget {
  const _Row(this.k, this.v, {this.mono = false});
  final String k;
  final String v;
  final bool mono;
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SizedBox(width: 90, child: Text(k, style: AmbraText.sub)),
          Expanded(child: Text(v, textAlign: TextAlign.right, style: mono ? AmbraText.mono : AmbraText.body)),
        ]),
      );
}

/// What a send's error says, as the Send tab shows it ([_pretty]). [heldStep]: the send spends a
/// coin a live step with a pool stands on ([stepStandsOn]).
String sendErrorText(Object e, {bool heldStep = false}) => _pretty(e, heldStep: heldStep);

/// Whether the network refused a send for a transaction it already holds on the same coins.
/// The core's one list of the node's words for it ([core.isConflictRefusal]), the Stake screen's too.
bool _isConflict(String s) => core.isConflictRefusal(why: s);

/// [_pretty] for a broadcast that failed: a conflict over a coin a held step with a pool stands on
/// (the way out while that step waits) says so, naming the Stake screen.
Future<String> _sendError(Object e, String pset) async {
  var held = false;
  if (_isConflict(e.toString())) {
    try {
      held = stepStandsOn(await PrefsNoteStore.open(), await core.psetSpends(pset: pset));
    } catch (_) {}
  }
  return _pretty(e, heldStep: held);
}

String _pretty(Object e, {bool heldStep = false}) {
  final s = e.toString().replaceFirst('Exception: ', '');
  if (_isConflict(s)) {
    // Never "not enough funds": a step with a pool that the network holds, or the ordinary refusal.
    if (heldStep) return StakeWords.sendHeldStep;
    final p = plainErr(s);
    return p.length > 200 ? '${p.substring(0, 200)}…' : p;
  }
  if (s.toLowerCase().contains('insufficient') || s.contains('InsufficientFunds')) {
    return 'Not enough funds to cover the amount plus the network fee. Try a smaller amount.';
  }
  final p = plainErr(s);
  return p.length > 200 ? '${p.substring(0, 200)}…' : p;
}

String bringRefusalText(BringRefusal refusal) => refusal is BringFeeMoved
    ? DefaultWords.feeMoved
    : refusal is BringLate ? DefaultWords.bringLate : DefaultWords.bringRefused;
