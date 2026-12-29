/// The Swap tab in default mode: the pair's market, then You pay and You receive, Review, Trade.
///
/// The web wallet's `user-composer.js` (docs/DEFAULT_MODE.md "Trade" and "Market"; change them
/// together). The engine ([UserTradeEngine], `data/user_trade.dart`) reads the single-step book,
/// prices the trade with the leaf library and settles it in one native step; this widget draws it.
///
/// - The chosen pair's market shows above You pay (`widgets/market_view.dart`).
/// - Both pickers are the wallet's one asset chooser ([showAssetSheet]): a search box, your assets
///   first with their balances (BTC always), what the book offers now next, hidden assets left out
///   until searched for.
/// - The two amounts are tethered: the one typed stays as typed, the other follows the book's best
///   price now ([UserTradeEngine.estimate]), again a moment after each keystroke and every ten
///   seconds while the tab is shown. Under You pay: its balance and Max.
/// - Review shows what you pay, what you receive and one line of fees before anything is signed;
///   the trade then reads "Sent", then "Settled", or "Returned: nothing traded.", under Your
///   trades, Open then Past. Market trades only.
///
/// Every word it shows is a [UserWords] or [MarketWords] entry, none of [kUserModeForbiddenWords]
/// (user_trade_test.dart and market_view_test.dart check).
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import '../data/restricted_host.dart';
import '../data/on_chain_need.dart';
import '../data/restricted_trade.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../data/ark_btc_lightning.dart';
import '../data/ark_btc_service.dart';
import '../data/btc_lightning.dart';
import '../data/btc_state.dart';
import '../data/config.dart';
import '../data/dev_mode.dart';
import '../data/asset_picker.dart' show AssetPickerItem;
import '../data/format.dart';
import '../data/hidden_assets.dart';
import '../data/leaf_rail.dart' show offerForVerify;
import '../data/leaf_service.dart';
import '../data/lightning_service.dart';
import '../data/ln_rail.dart';
import '../data/lsp_client.dart';
import '../data/market_view.dart';
import '../data/price_service.dart';
import '../data/seqln_keys.dart' as lnkeys;
import '../data/user_trade.dart';
import '../data/user_onchain.dart';
import '../data/user_trade_btc.dart' show kSettleLateMs;
import '../data/wallet_cache.dart';
import '../data/wallet_repository.dart';
import '../rust/api.dart' as core;
import '../widgets/asset_sheet.dart';
import '../widgets/market_view.dart';

/// The wallet's own hosted Bitcoin node, as the composer's BTC trades drive it ([HostedBtcLightning]:
/// holds under the wallet's own hash, payments capped at the ticket's route), once Lightning runs
/// for this build; null before.
BtcLightning? _btcLn;
String? _btcLnTag;
BtcLightning? appBtcLightning(String walletTag) {
  if (!LightningService.instance.configured) return null;
  if (_btcLn != null && _btcLnTag == walletTag) return _btcLn;
  Future<String>? up;
  Future<String> nodeKey() async {
    // Brought up once, and again after a failure (the node may have restarted).
    final f = up ??= () async {
      final k = await LightningService.instance.btcNodeKey();
      await LspClient.waitNodeReady(k);
      return k;
    }();
    try {
      return await f;
    } catch (_) {
      up = null;
      rethrow;
    }
  }

  // The wallet's own BTC channels, as /status reports them now: read again at each call, never
  // kept, so room a first trade's node was just given shows at once.
  Future<LegLiquidity> btcLeg() async {
    final m = await WalletRepository.instance.readMnemonic();
    if (m == null) return legLiquidity(const [], RailTarget.btc());
    final st = await LightningService.instance.getStatus(nodes: [lnkeys.ownNodeKeyForBtc(m)]);
    return legLiquidity(((st.raw['channels'] as List?) ?? const []).whereType<Map>().toList(), RailTarget.btc());
  }

  final key = 'ambra.btcln.holds.$walletTag';
  _btcLnTag = walletTag;
  return _btcLn = HostedBtcLightning(
    lsp: const LspBtcCalls(),
    nodeKey: nodeKey,
    spendable: () async => (await btcLeg()).spendable,
    receivable: () async => (await btcLeg()).receivable,
    read: () async => (await SharedPreferences.getInstance()).getString(key),
    write: (v) async => (await SharedPreferences.getInstance()).setString(key, v),
    log: (m) => debugPrint(m),
  );
}

/// The Bitcoin ark as the composer's Bitcoin Lightning: in default mode a trade's BTC is paid
/// from the ark and received into it, like every other BTC payment there.
final ArkBtcLightning _arkLn = ArkBtcLightning(const CoreArkCalls(), onMoved: () => ArkBtcService.instance.refresh());

/// New trades use Ark in default mode while it is open or opening. If Ark fails or is
/// absent, they use the hosted Lightning node; developer mode always uses that node.
String appBtcRail() => !DevMode.instance.on &&
    (ArkBtcService.instance.open || (ArkBtcService.instance.lastError == null && Backend.bitcoinArk != null))
    ? 'ark' : 'lightning';

/// The wallet's Bitcoin Lightning on `rail`: the ark (null while it is not open) or the hosted node.
BtcLightning? appBtcOn(String rail, String walletTag) =>
    rail == 'ark' ? (ArkBtcService.instance.open ? _arkLn : null) : appBtcLightning(walletTag);

/// The engine as the app runs it: the leaf library through [LeafService], the maker and the
/// relay at the app's backend, the pairs list the drill keeps (the web wallet's
/// `user-mode/pairs.json`, served at [Backend.userModePairs]). One per wallet: the Swap tab and
/// a connected site's orders share it, and with it one list of trades.
final _engines = <String, UserTradeEngine>{};
UserTradeEngine appTradeEngine({required String walletTag}) {
  final generation = LeafService.instance.walletGeneration;
  _engines.removeWhere((key, _) => !key.endsWith(':$generation'));
  return _engines['$walletTag:$generation'] ??= _newTradeEngine(walletTag);
}

UserTradeEngine _newTradeEngine(String walletTag) {
  final generation = LeafService.instance.walletGeneration;
  bool current() => generation == LeafService.instance.walletGeneration && (DevMode.instance.tag ?? 'default') == walletTag;
  void check() { if (!current()) throw const BringRefusal('wallet-changed'); }
  bool btcBalanceUnknown = false;
  Future<void> ensureBtcBalanceLoaded() async {
    check();
    try {
      if (BtcState.instance.last == null) {
        await BtcState.instance.rescan(() async {
          final mnemonic = await WalletRepository.instance.readMnemonic();
          check();
          if (mnemonic == null) return null;
          final balance = await core.btcSync(mnemonic: mnemonic, t4Api: Backend.testnet4);
          check();
          return balance;
        });
      }
      check();
      btcBalanceUnknown = BtcState.instance.last == null;
    } catch (e) {
      if (e is BringRefusal && e.reason == 'wallet-changed') rethrow;
      check();
      btcBalanceUnknown = true;
    }
  }
  final arkGeneration = ArkBtcService.instance.walletGeneration;
  final pinnedArk = ArkBtcLightning(CoreArkCalls(current: () => current() && arkGeneration == ArkBtcService.instance.walletGeneration), onMoved: () async {
    if (current() && arkGeneration == ArkBtcService.instance.walletGeneration) await ArkBtcService.instance.refresh();
  });
  BtcLightning? btcOn(String rail) {
    check();
    return rail == 'ark' ? (ArkBtcService.instance.open ? pinnedArk : null) : appBtcOn(rail, walletTag);
  }
  // A read (a maker's quotes) that has not answered in 20 s is given up, so a silent maker costs
  // the price one source rather than holding it. A POST runs for as long as [kMakerPostTimeout]:
  // a firm offer or an acceptance can take minutes at a busy maker, and a firm cut short reads as
  // "too small to trade" while the maker was still pricing it (the web wallet leaves them to run).
  Future<Map<String, dynamic>> fetchJson(String url, {Map<String, dynamic>? post}) async {
    final r = post == null
        ? await http.get(Uri.parse(url)).timeout(const Duration(seconds: 20))
        : await http.post(Uri.parse(url), headers: {'Content-Type': 'application/json'}, body: jsonEncode(post)).timeout(kMakerPostTimeout);
    Map<String, dynamic> j;
    try {
      j = jsonDecode(r.body) as Map<String, dynamic>;
    } catch (_) {
      j = {};
    }
    // The body comes with the refusal: a maker's `gone` names an offer the operator refused.
    if (r.statusCode != 200) throw MakerError('${j['error'] ?? 'HTTP ${r.statusCode}'}', j);
    return j;
  }

  Future<List<Map<String, dynamic>>> one(String base, String quote) async {
    try {
      final r = await http.get(Uri.parse('${Backend.seqob}/v1/market/$base/$quote/orderbook')).timeout(const Duration(seconds: 30));
      if (r.statusCode != 200) return const [];
      final j = jsonDecode(r.body) as Map;
      final list = (j['offers'] as List?) ?? const [];
      final statuses = (j['statuses'] as List?) ?? const [];
      return verifiedRestrictedOffers(list, statuses,
        (o) => core.seqobVerifyOffer(offerJson: jsonEncode(offerForVerify(o))));
    } catch (_) {
      return const [];
    }
  }

  // The pairs list and the chain are read once per node: a change of node reads them again.
  Map? pairsCache;
  String? genesis;
  String? readFrom;
  final key = 'ambra.usertrade.$walletTag';
  return UserTradeEngine(UserTradeDeps(
    // A trade that needs a planned coin is made through the next round, by itself; a
    // refusal user mode has plain words for is said in them.
    // The engine's own following of a trade (its syncs and reads) is not a person's action: it
    // keeps no board waiting, so coins arriving while a trade waits still move in.
    current: current,
    chain: (asset) { check(); return asset == kUserBtc && appBtcRail() == 'ark' ? ArkBtcService.instance.chainMoney() : LeafService.instance.chainMoney(asset); },
    bringIn: (asset, want, bound, prepared) { check(); return asset == kUserBtc && appBtcRail() == 'ark' ? ArkBtcService.instance.bringIn(want, bound, prepared) : LeafService.instance.bringIn(asset, want, bound, prepared); },
    run: (cmd, args) {
      check();
      if (cmd == 'offboard') LeafService.instance.keepOnChain(kMoveWait + kKeepOnChain);
      return LeafService.instance.pay(cmd, args, true, !kFollowCommands.contains(cmd));
    },
    // The operator's anchor depth: at 0 a coin not ready yet is on its way, ready in a minute or two.
    anchorDepth: () => LeafService.instance.anchorDepth(),
    fetchJson: fetchJson,
    makers: () => [Backend.leafMaker, Backend.leafMakerBtc],
    relayBook: (pay, receive) async => [...await one(receive, pay), ...await one(pay, receive)],
    restricted: AppRestrictedHost((pay, receive) async => [...await one(receive, pay), ...await one(pay, receive)]),
    relayFills: (pay, receive) async {
      Future<List<Map<String, dynamic>>> fills(String base, String quote) async {
        try {
          final r = await http.get(Uri.parse('${Backend.seqob}/v1/market/$base/$quote/fills?limit=500')).timeout(const Duration(seconds: 30));
          if (r.statusCode != 200) return const [];
          return [for (final f in ((jsonDecode(r.body) as Map)['fills'] as List?) ?? const []) Map<String, dynamic>.from(f as Map)];
        } catch (_) {
          return const [];
        }
      }

      return [...await fills(receive, pay), ...await fills(pay, receive)];
    },
    admitted: () async {
      if (readFrom != Backend.origin) {
        pairsCache = null;
        genesis = null;
        readFrom = Backend.origin;
      }
      try {
        pairsCache ??= jsonDecode((await http.get(Uri.parse(Backend.userModePairs)).timeout(const Duration(seconds: 20))).body) as Map;
      } catch (_) {
        pairsCache = null;
      }
      if (genesis == null) {
        try {
          final h = (await http.get(Uri.parse('${Backend.esplora}/block-height/0')).timeout(const Duration(seconds: 20))).body.trim();
          if (RegExp(r'^[0-9a-f]{64}$').hasMatch(h)) genesis = h;
        } catch (_) {}
      }
      // A pair with a supervised asset only as the operator serves it: the in-tree swap.
      return (pairs: servedPairs(pairsCache, LeafService.instance.supervisedAssets()), genesis: genesis);
    },
    read: () async => (await SharedPreferences.getInstance()).getString(key),
    // A write the phone refuses throws, so the engine keeps fewer ended trades, or signs nothing.
    write: (v) async {
      if (!await (await SharedPreferences.getInstance()).setString(key, v)) throw StateError('the trade records were not written');
    },
    btc: () => btcOn(appBtcRail()),
    btcRail: appBtcRail,
    btcStatus: () {
      check();
      return appBtcRail() == 'ark' && !ArkBtcService.instance.open
          ? 'btc-opening'
          : null;
    },
    btcUnavailable: () {
      check();
      return !DevMode.instance.on && !ArkBtcService.instance.open &&
          (ArkBtcService.instance.lastError != null || Backend.bitcoinArk == null);
    },
    btcBoardFailed: () {
      check();
      return appBtcRail() == 'ark' && ArkBtcService.instance.boardError != null;
    },
    btcBalanceUnknown: () => btcBalanceUnknown,
    btcOf: btcOn,
    // What the balance shows of an asset (on the chain and as leaves): one held but not payable
    // yet reads as not ready, and default mode is asked to board it.
    held: (a) async {
      check();
      if (a == kUserBtc) {
        await ensureBtcBalanceLoaded();
        var channel = BigInt.zero;
        try {
          channel = await btcOn('lightning')?.balance() ?? BigInt.zero;
        } catch (e) {
          if (e is BringRefusal && e.reason == 'wallet-changed') rethrow;
          check();
          btcBalanceUnknown = true;
        }
        check();
        return ArkBtcService.instance.held +
            (BigInt.tryParse(BtcState.instance.last?.balanceSats ?? '') ?? BigInt.zero) + channel;
      }
      var chain = BigInt.zero;
      for (final b in await WalletCache.loadBalances() ?? const []) {
        if (b.assetId == a) chain = BigInt.tryParse(b.atoms) ?? BigInt.zero;
      }
      check();
      return chain + (LeafService.instance.leafAtoms()[a] ?? BigInt.zero);
    },
    prepare: (_) { check(); LeafService.instance.boardSoon(); },
    leavesOpen: () => LeafService.instance.open || !LeafService.instance.joined,
    // Coins a refresh plan keeps are freed for a trade in the wallet's next round.
    release: (a, leaves) => LeafService.instance.releaseFor(a, leaves),
    // BTC at the wallet's address (as the last look at it saw it), moved to the Bitcoin ark for a
    // trade that pays more than the ark holds: in default mode only, where the ark is where a
    // trade's BTC is paid from.
    // BTC already on its way onto the ark (a board waiting for its blocks) counts too: the trade
    // says it is being moved rather than only what can be paid now.
    btcArriving: () { check(); return appBtcRail() == 'ark' ? ArkBtcService.instance.arriving : BigInt.zero; },
    btcAtAddress: () async {
      await ensureBtcBalanceLoaded();
      return appBtcRail() == 'ark'
          ? (BigInt.tryParse(BtcState.instance.last?.balanceSats ?? '') ?? BigInt.zero) + ArkBtcService.instance.arriving
          : BigInt.zero;
    },
    btcMove: (sats) { check(); ArkBtcService.instance.boardFor(sats); },
    btcMoveBlocks: () => ArkBtcService.instance.boardConfirmations,
    log: (m) => debugPrint(m),
  ));
}

/// How long the composer waits for a maker's answer to a POST (a firm offer, an acceptance).
const Duration kMakerPostTimeout = Duration(minutes: 5);

class UserComposer extends StatefulWidget {
  const UserComposer({super.key, this.header, required this.engine, required this.assets, required this.held, required this.ticker,
      required this.precision, this.admittedReceives, this.onMoved, this.known, this.isHidden, this.refValue, this.relay, this.marketGet,
      this.draftKey, this.notVested, this.waitForLiveWallet = false, this.isActive = true});

  /// Shown above the composer, or nothing.
  final Widget? header;
  final UserTradeEngine engine;
  /// What can be paid: BTC always, and every other asset the wallet holds.
  final List<String> Function() assets;
  final BigInt Function(String asset) held;
  final String Function(String asset) ticker;
  final int Function(String asset) precision;
  final Future<List<String>> Function(String pay)? admittedReceives;
  /// Called after open trades moved on, so the app reads its balances again.
  final Future<void> Function()? onMoved;
  /// Every asset the wallet can name (the registry's), which the receive chooser's search reaches.
  final List<String> Function()? known;
  final bool Function(String asset)? isHidden;
  /// An amount's value in the reference currency, in words ("≈ 1.23 USD"), or null.
  final String? Function(String asset, BigInt atoms)? refValue;
  /// The relay's base URL, for the market view; no market view without it.
  final String Function()? relay;
  final MarketGet? marketGet;

  /// Where what the person has entered is kept (the two assets, the amount typed, whether a price
  /// was asked for), so it is there again after the app was in the background, locked or
  /// restarted. Null: nothing is kept.
  final String? draftKey;
  final bool waitForLiveWallet;
  final bool isActive;

  /// The sentence a trade paying [atoms] of [asset] says when that needs what has not vested yet
  /// (more than [held] can pay, the rest held until a date), or null. Nothing is priced or signed
  /// then.
  final String? Function(String asset, BigInt atoms)? notVested;

  @override
  State<UserComposer> createState() => _UserComposerState();
}

/// While the wallet gets coins ready for a trade (BTC moved where trades pay from, coins refreshed
/// for a resting order), the trade is priced again this often, this many times at most.
const int kReadyRetryMs = 20000;
const int kReadyTries = 90;

/// While the book's offers are not known yet (the wallet's Bitcoin side still starting), they are
/// asked again this often, this many times at most: two minutes. The web wallet's
/// OFFERS_PENDING_MS and OFFERS_PENDING_TRIES.
const int kOffersPendingMs = 5000;
const int kOffersPendingTries = 24;

/// How long Confirm waits for the trade's step before the screen is free again: after it, the trade
/// goes on in Open as "Sending…", and the person can leave and come back.
const Duration kConfirmShownFor = Duration(milliseconds: 1500);

/// How long a person waits on Review at most, whatever the wallet's library is doing: then the
/// wallet says it is busy, and a price that comes later is let go of. The web wallet's QUOTE_MOST_MS.
const Duration kReviewAtMost = Duration(seconds: 45);

class _UserComposerState extends State<UserComposer> {
  String? _pay, _get;
  bool _payChosen = false, _getChosen = false;
  final _amount = TextEditingController();
  final _receive = TextEditingController();
  final _amountFocus = FocusNode(), _receiveFocus = FocusNode();
  /// Which amount the person typed: 'pay' or 'receive'. The other follows the book.
  String _fixed = 'pay';
  RestrictedCard? _card;
  Ticket? _ticket;
  Candidate? _choice;
  bool _busy = false;
  /// Review has run past the makers' window: the wallet still checks a price it was given.
  bool _pricingLong = false;
  String? _note, _error;
  List<Map<String, dynamic>> _trades = [];
  List<String> _admitted = [];
  /// The book's offers for what is paid. `failed`: they could not be read, or are not known yet
  /// (the wallet's Bitcoin side still starting), so nothing is said about a market from them.
  ({String pay, List<String> list, int at, bool failed})? _offered;
  bool _offeredLoading = false;
  int _offeredTries = 0;
  Timer? _timer, _estTimer, _refresh, _readyTimer, _offeredTimer;
  int _estSeq = 0, _readyTries = 0;
  /// BTC is being moved for the ticket shown, beyond what it pays now.
  bool _moving = false;
  /// Max asked for all of [_maxOf], the fees in (the person's figure is all-in): cleared by anything
  /// typed or chosen. [_maxAgain]: the exact amount that empties the coins was priced once already.
  /// [_stays]: what one trade could not take, named on the ticket. The web wallet's S.maxed,
  /// S.maxOf, S.maxAgain and S.stays.
  bool _maxed = false, _maxAgain = false;
  BigInt? _maxOf;
  BigInt _stays = BigInt.zero;

  /// The ticket and the candidate shown, for a test to read what the screen draws from.
  @visibleForTesting
  Ticket? get ticketForTest => _ticket;
  @visibleForTesting
  Candidate? get choiceForTest => _choice;
  /// Restored from [UserComposer.draftKey]: until it is, nothing is kept over what was there.
  bool _restored = false;
  late final int _walletGeneration;
  late final String? _walletTag;
  int _editVersion = 0, _reviewVersion = 0;
  bool get _currentWallet => mounted &&
      _walletGeneration == LeafService.instance.walletGeneration && _walletTag == DevMode.instance.tag;
  bool get _walletReady => !widget.waitForLiveWallet ||
      (!LeafService.instance.joined && !LeafService.instance.starting) || LeafService.instance.liveBalancesReady;
  void _walletChanged() {
    if (!mounted) return;
    if (!_currentWallet) _reviewOnRestore = false;
    setState(() {});
  }
  void _cancelRestoredReview() {
    _reviewVersion++;
    _reviewOnRestore = false;
  }

  String _amt(String asset, BigInt atoms) => '${formatAtoms('$atoms', widget.precision(asset))} ${widget.ticker(asset)}';

  List<String> _payList() => pickerOrder(widget.assets(), widget.held, widget.ticker);
  List<String> _offeredNow() => _offered != null && _offered!.pay == _pay ? _offered!.list.where((a) => a != _pay).toList() : const [];
  List<String> _getList() {
    final all = pickerOrder({...widget.assets(), ...?widget.known?.call()}, widget.held, widget.ticker).where((a) => a != _pay).toList();
    // BTC first, then what the book offers for this asset now, then what is admitted, then the rest.
    return {
      if (_pay != kUserBtc) kUserBtc,
      ..._offeredNow(),
      ..._admitted.where((a) => a != _pay),
      ...all,
    }.where((a) => a != _pay).toList();
  }

  String? _defaultGet(List<String> gl) {
    final o = _offeredNow();
    for (final a in gl) {
      if (o.contains(a)) return a;
    }
    return gl.isEmpty ? null : gl.first;
  }

  StreamSubscription<void>? _changed;
  bool _following = false;

  @override
  void initState() {
    super.initState();
    _walletGeneration = LeafService.instance.walletGeneration;
    _walletTag = DevMode.instance.tag;
    LeafService.instance.addListener(_walletChanged);
    DevMode.instance.addListener(_walletChanged);
    widget.engine.figure = widget.held;
    unawaited(_restoreDraft());
    _loadTrades().then((_) => _follow());
    // A trade made elsewhere (a connected site's) shows at once, and is followed.
    _changed = widget.engine.changes.listen((_) async {
      await _loadTrades();
      if (!_following && !(_timer?.isActive ?? false)) _timer = Timer(const Duration(seconds: 4), _follow);
    });
    // The amount not typed follows the price every ten seconds while the tab is shown.
    _refresh = Timer.periodic(const Duration(seconds: 10), (_) {
      if (mounted && TickerMode.valuesOf(context).enabled) _schedule(0);
    });
  }

  bool _wasVisible = true;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = TickerMode.valuesOf(context).enabled;
    if (_wasVisible && !visible) _cancelRestoredReview();
    _wasVisible = visible;
  }

  @override
  void didUpdateWidget(UserComposer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isActive && !widget.isActive) _cancelRestoredReview();
  }

  void _userEdited() {
    _editVersion++;
    _cancelRestoredReview();
  }

  // ---- What the person entered, kept ----
  Future<void> _restoreDraft() async {
    final edit = _editVersion;
    final review = _reviewVersion;
    final k = widget.draftKey;
    if (k == null) {
      _restored = true;
      return;
    }
    Map? j;
    try {
      final v = (await SharedPreferences.getInstance()).getString(k);
      if (v != null) j = jsonDecode(v) as Map;
    } catch (_) {}
    if (!_currentWallet) return;
    _restored = true;
    if (edit != _editVersion) {
      _saveDraft();
      return;
    }
    if (j == null) return;
    _reviewOnRestore = review == _reviewVersion && widget.isActive && j['reviewing'] == true && '${j['amount'] ?? ''}'.trim().isNotEmpty;
    setState(() {
      // Taken up once the lists hold them (a balance read after a restart may come later).
      if (j!['pay'] is String) {
        _wantPay = j['pay'] as String;
        _payChosen = j['payChosen'] == true;
      }
      if (j['get'] is String) {
        _wantGet = j['get'] as String;
        _getChosen = j['getChosen'] == true;
      }
      _fixed = j['fixed'] == 'receive' ? 'receive' : 'pay';
      _amount.text = '${j['amount'] ?? ''}';
      _receive.text = '${j['receive'] ?? ''}';
    });
    unawaited(_receivesFor(_wantPay ?? _pay));
    // A price asked for when the app went away is asked for again: the terms held then have lapsed.
    if (!_reviewOnRestore) {
      _schedule(0);
    }
  }

  void _saveDraft() {
    final k = widget.draftKey;
    if (k == null || !_restored || !_currentWallet) return;
    final v = jsonEncode({
      'pay': _wantPay ?? _pay,
      'get': _wantGet ?? _get,
      'payChosen': _payChosen,
      'getChosen': _getChosen,
      'fixed': _fixed,
      'amount': _amount.text,
      'receive': _receive.text,
      'reviewing': _reviewOnRestore || _reviewing || _ticket != null,
    });
    unawaited(SharedPreferences.getInstance().then((p) => _currentWallet ? p.setString(k, v) : Future.value(false)).catchError((_) => false));
  }

  /// Review was pressed and its price is being asked for now.
  bool _reviewing = false;
  /// The assets kept from before, until the lists hold them; and a price to ask for again then.
  String? _wantPay, _wantGet;
  bool _reviewOnRestore = false;

  @override
  void setState(VoidCallback fn) {
    super.setState(fn);
    _saveDraft();
  }

  @override
  void dispose() {
    LeafService.instance.removeListener(_walletChanged);
    DevMode.instance.removeListener(_walletChanged);
    _readyTimer?.cancel();
    _changed?.cancel();
    _timer?.cancel();
    _estTimer?.cancel();
    _refresh?.cancel();
    _offeredTimer?.cancel();
    _amount.dispose();
    _receive.dispose();
    _amountFocus.dispose();
    _receiveFocus.dispose();
    super.dispose();
  }

  Future<void> _loadTrades() async {
    final r = await widget.engine.records();
    if (mounted) setState(() => _trades = r);
  }

  Future<void> _receivesFor(String? pay) async {
    if (pay == null || widget.admittedReceives == null) return;
    final r = await widget.admittedReceives!(pay);
    if (_currentWallet && pay == _pay) setState(() => _admitted = r);
  }

  /// The book's offers for what is paid, asked when that changes and again after a minute.
  Future<void> _loadOffered() async {
    final pay = _pay;
    if (pay == null || _offeredLoading) return;
    if (_offered != null && _offered!.pay == pay && DateTime.now().millisecondsSinceEpoch - _offered!.at < 60000) return;
    _offeredLoading = true;
    List<String> list = const [];
    var failed = false, pending = false;
    try {
      final o = await widget.engine.offered(pay);
      list = o;
      pending = o.pending;
    } catch (e) {
      failed = true;
      debugPrint('[user composer] offers: $e');
    }
    _offeredLoading = false;
    if (!mounted) return;
    // A list not known yet (the wallet's Bitcoin side still starting) is asked again shortly, for
    // two minutes at most: a wallet whose Bitcoin side never starts is not asked forever.
    _offeredTries = pending ? _offeredTries + 1 : 0;
    setState(() => _offered = (pay: pay, list: list, at: pending ? 0 : DateTime.now().millisecondsSinceEpoch, failed: failed || pending));
    _offeredTimer?.cancel();
    if (pending && pay == _pay && _offeredTries < kOffersPendingTries) {
      _offeredTimer = Timer(const Duration(milliseconds: kOffersPendingMs), () {
        if (mounted) _loadOffered();
      });
    }
    if (pay != _pay) {
      _loadOffered();
    } else if (_ticket == null && !_busy) {
      if (!_getChosen) setState(() => _get = _defaultGet(_getList()));
      // The offers just read may say there is no market for what is chosen: said now.
      _schedule(0);
    }
  }

  /// Whether the book is known to offer nothing for [h] paid with what is paid now: only once the
  /// offers for it were read (and not when reading them failed or they are not known yet). No
  /// request of its own: the offers are read anyway. The web wallet's `noMarket`.
  bool _noMarket(String? h) {
    final o = _offered;
    if (h == null || h == _pay || o == null || o.pay != _pay || _offeredLoading || o.failed) return false;
    return !o.list.contains(h);
  }

  String? _marketNote() => _noMarket(_get) ? UserWords.noMarket(widget.ticker(_get!), widget.ticker(_pay!)) : null;

  void _reset() {
    _cancelRestoredReview();
    _card = null;
    _ticket = null;
    _choice = null;
    _note = null;
    _error = null;
    _moving = false;
    _stays = BigInt.zero;
  }

  /// ⇅: the two sides change places, each amount riding with its asset (the web wallet's flip):
  /// "I was buying 50 GOLD" becomes "I am selling 50 GOLD", never the number in the other asset.
  void _flip() {
    _userEdited();
    final p = _pay, g = _get;
    if (p == null || g == null) return;
    if (_ticket != null) widget.engine.drop(_choice);
    final a = _amount.text, r = _receive.text;
    setState(() {
      _reset();
      _wantPay = null;
      _wantGet = null;
      _pay = g;
      _get = p;
      _payChosen = true;
      _getChosen = true;
      _maxed = false;
      _amount.text = r;
      _receive.text = a;
      _fixed = _fixed == 'pay' ? 'receive' : 'pay';
    });
    _receivesFor(_pay);
    _schedule(0);
  }

  /// Prices the trade again by itself, while the wallet gets what it pays ready, as long as nothing
  /// the person entered changed.
  void _readyAgain([int ms = kReadyRetryMs]) {
    final asked = '$_pay|$_get|${_amount.text}';
    _readyTimer?.cancel();
    if (++_readyTries > kReadyTries) {
      _readyTries = 0;
      return;
    }
    _readyTimer = Timer(Duration(milliseconds: ms), () {
      if (!mounted || '$_pay|$_get|${_amount.text}' != asked || _busy || _ticket != null) {
        _readyTries = 0;
        return;
      }
      _review();
    });
  }

  // ---- You pay and You receive, tethered ----
  void _schedule([int ms = 350]) {
    _estTimer?.cancel();
    _estTimer = Timer(Duration(milliseconds: ms), () => _estimateNow().catchError((e) => debugPrint('[user composer] estimate: $e')));
  }

  Future<void> _estimateNow() async {
    final pay = _pay, get = _get;
    if (!_currentWallet || pay == null || get == null || _ticket != null || _busy) return;
    final typedPay = _fixed == 'pay';
    final typed = typedPay ? _amount.text : _receive.text;
    final atoms = parseAtoms(typed.trim(), widget.precision(typedPay ? pay : get));
    final other = typedPay ? _receive : _amount;
    final otherFocus = typedPay ? _receiveFocus : _amountFocus;
    if (atoms == null || atoms <= BigInt.zero) {
      if (!otherFocus.hasFocus) other.text = '';
      setState(() => _note = _marketNote());
      return;
    }
    final seq = ++_estSeq;
    // No market for the pair: said at once, while the book's own answer is asked.
    final market = _marketNote();
    if (market != null) setState(() => _note = market);
    final e = await widget.engine.estimate(pay: pay, receive: get, payAtoms: typedPay ? atoms : null, receiveAtoms: typedPay ? null : atoms);
    if (!_currentWallet || seq != _estSeq || _ticket != null || pay != _pay || get != _get) return;
    setState(() {
      if (!e.ok) {
        final p = widget.ticker(pay), g = widget.ticker(get);
        _note = switch (e.why) {
          'not-listed' => UserWords.notListed(g, p),
          'too-small' => UserWords.tooSmall,
          'soon' => UserWords.notOfferedSoon(g, p),
          _ => e.again ? UserWords.offeredAgain(g, p) : UserWords.notOffered(g, p),
        };
        if (!otherFocus.hasFocus) other.text = '';
        // Offered a moment ago: estimated again shortly, by itself.
        if (e.again) _schedule(kOfferedAgainEveryMs);
        return;
      }
      final fill = typedPay ? formatAtoms('${e.receive}', widget.precision(get)) : formatAtoms('${e.pay}', widget.precision(pay));
      if (!otherFocus.hasFocus) other.text = fill;
      _note = e.short != null ? (e.soon ? UserWords.bookUpToSoon : UserWords.bookUpTo)(_amt(get, e.short!.receive)) : null;
    });
  }

  Future<void> _review() async {
    if (!_currentWallet || _pay == null) return;
    setState(_reset);
    final atoms = parseAtoms(_amount.text.trim(), widget.precision(_pay!));
    if (atoms == null || atoms <= BigInt.zero) {
      setState(() => _error = UserWords.enter);
      return;
    }
    if (_get == null) return;
    final pay = _pay!, get = _get!;
    final notVested = widget.notVested?.call(pay, atoms);
    if (notVested != null) {
      setState(() => _error = notVested);
      return;
    }
    setState(() {
      _busy = true;
      _reviewing = true;
      _pricingLong = false;
    });
    final longTimer = Timer(const Duration(milliseconds: kQuoteFirmMs + 1000), () {
      if (_currentWallet && _busy && _ticket == null) setState(() => _pricingLong = true);
    });
    final t0 = DateTime.now();
    var again = false, againSoon = false;
    BigInt? allOf;
    try {
      // The engine answers within its own deadline; this guards a wait on anything else.
      var late = false;
      final asked = widget.engine.quote(pay: pay, receive: get, amount: atoms).then((q) {
        if (late && q.ok) widget.engine.drop(q.choice);
        return q;
      });
      final q = await asked.timeout(kReviewAtMost, onTimeout: () {
        late = true;
        debugPrint('[user composer] quote: no answer in ${kReviewAtMost.inSeconds} s');
        return QuoteResult.no('wallet-busy');
      });
      debugPrint('[user composer] quote ${q.ok ? 'ticket' : q.why} in ${DateTime.now().difference(t0).inMilliseconds} ms');
      if (!_currentWallet) return;
      // What was asked changed while the price came: this answer is not for it.
      if (pay != _pay || get != _get) {
        if (q.ok) widget.engine.drop(q.choice);
        return;
      }
      setState(() {
        if (q.card != null) {
          _card = q.card;
          _error = null;
        } else if (q.ok) {
          _card = null;
          _ticket = q.ticket;
          _choice = q.choice;
          _moving = q.moving;
          _readyTries = 0;
          // After Max: the amount is what the trade pays in all, and what it could not take stays,
          // named on the ticket.
          final paid = q.ticket!.amountIn;
          if (_maxed && _fixed == 'pay' && _maxOf != null && q.ticket!.payAsset == pay && paid < _maxOf!) {
            _stays = _maxOf! - paid;
            _amount.text = formatAtoms('$paid', widget.precision(pay));
          }
        } else if (q.why == 'own-short' && q.all != null && _maxed && !_maxAgain && _fixed == 'pay' && q.all! < atoms) {
          // Max asked for all of it and no trade takes that much: what emptying the coins pays in all
          // (the engine's `all`, the fees in) is priced, once.
          _maxAgain = true;
          allOf = q.all;
        } else {
          final p = widget.ticker(pay), g = widget.ticker(get);
          _error = switch (q.why) {
            'own-short' => UserWords.ownShort(_amt(pay, q.most ?? BigInt.zero)),
            'btc-opening' => UserWords.btcOpening,
            'btc-unavailable' => UserWords.btcUnavailable,
            'btc-balance-unavailable' => UserWords.btcBalanceUnknown,
            'btc-board-failed' => UserWords.btcMoveFailed,
            'btc-channel' => UserWords.btcChannel,
            'no-funds' => UserWords.noFunds(p),
            'not-ready' => UserWords.notReady(p, q.soon),
            'busy' => q.moving ? UserWords.busyMoving(p) : UserWords.busy(p),
            'redoing' => UserWords.redoing(p),
            'freeing' => UserWords.freeing(p, q.soon),
            'readying' => UserWords.readying(p, q.soon),
            'btc-moving' => UserWords.btcMoving(widget.engine.btcMoveBlocks),
            'part-ready' => UserWords.moreThanHeld(_amt(pay, q.ready ?? BigInt.zero)),
            'chain-dust' => UserWords.chainDust(p),
            'chain-stays' => UserWords.chainStays(p),
            'too-small' => UserWords.tooSmall,
            'no-firm-offer' => UserWords.noFirmOffer,
            'wallet-busy' => UserWords.walletBusy,
            'opening' => UserWords.opening,
            'not-listed' => UserWords.notListed(g, p),
            'btc-ahead' => UserWords.btcAhead,
            _ => q.again ? UserWords.offeredAgain(g, p) : UserWords.notOffered(g, p),
          };
          // Behind a purchase paid with BTC still to pay: priced again by itself, so the ticket comes
          // once that one is paid.
          // What the wallet itself is doing ends by itself: priced again too.
          again = q.why == 'btc-opening' || (q.why == 'btc-unavailable' && Backend.bitcoinArk != null) || q.why == 'readying' || q.why == 'btc-moving' || q.why == 'opening' || q.why == 'btc-ahead' ||
              (q.why == 'busy' && q.moving);
          // A pair offered a moment ago that nobody offers now (a maker reading its coins again after
          // a trade): priced again every few seconds while it was offered within the engine's window.
          againSoon = !again && q.again;
        }
      });
    } catch (e) {
      debugPrint('[user composer] quote: $e');
      if (_currentWallet) setState(() => _error = e is LeafRefusal && e.plain ? e.message : UserWords.notOffered(widget.ticker(get), widget.ticker(pay)));
    } finally {
      longTimer.cancel();
      if (_currentWallet) {
        setState(() {
          _busy = false;
          _reviewing = false;
          _pricingLong = false;
        });
      }
    }
    if (again && _currentWallet) _readyAgain();
    if (againSoon && _currentWallet) _readyAgain(kOfferedAgainEveryMs);
    final all = allOf;
    if (all != null && _currentWallet) {
      _amount.text = formatAtoms('$all', widget.precision(pay));
      return _review();
    }
  }

  /// Trade: the step is taken in the background. If it is not done within [kConfirmShownFor], the
  /// screen is free again at once and the trade goes on in Open ("Sending…", then "Sent"), where it
  /// is followed whether the person stays, leaves or closes the app. A refusal that comes at once
  /// (the price moved) is said here, as before.
  Future<void> _confirm() async {
    final c = _choice, t = _ticket;
    if (c == null || t == null) return;
    setState(() => _busy = true);
    final t0 = DateTime.now();
    final done = widget.engine.confirm(c, t).then<Object?>((r) => r, onError: (Object e) => e);
    final first = await Future.any<Object?>([done, Future.delayed(kConfirmShownFor, () => #later)]);
    debugPrint('[user composer] confirm: screen free after ${DateTime.now().difference(t0).inMilliseconds} ms'
        '${first == #later ? ' (goes on in Open)' : ''}');
    if (!mounted) return;
    if (first is LapsedError) {
      setState(() {
        _reset();
        _busy = false;
      });
      await _priceAgain();
      return;
    }
    if (first is Object && first is! Map && first != #later) {
      debugPrint('[user composer] confirm: $first');
      setState(() {
        _reset();
        _busy = false;
        _error = first is StorageFullError
            ? UserWords.storageFull
            : first is LeafRefusal && first.plain
                ? first.message
                : UserWords.failed;
      });
      await _loadTrades();
      return;
    }
    final asked = _amount.text, pay = _pay, get = _get;
    setState(() {
      _reset();
      _busy = false;
      _amount.clear();
      _receive.clear();
    });
    await _loadTrades();
    if (first == #later) {
      // Followed from Open once its step is taken; a refusal then shows on its row.
      unawaited(done.then((r) async {
        debugPrint('[user composer] confirm: step taken in ${DateTime.now().difference(t0).inMilliseconds} ms'
            '${r is Map ? '' : ': $r'}');
        if (mounted) await _loadTrades();
        // Lapsed after the screen was freed: no trade came of it, so the price is asked again,
        // unless the person has moved on to something else.
        if (r is LapsedError && _currentWallet && !_busy && _ticket == null && _pay == pay && _get == get && _amount.text.isEmpty && _receive.text.isEmpty) {
          _amount.text = asked;
          await _priceAgain();
        }
        _follow();
      }));
    } else {
      _follow();
    }
  }

  /// The terms shown no longer held: priced again, and said.
  Future<void> _priceAgain() async {
    await _review();
    if (mounted && _ticket != null) setState(() => _note = UserWords.priceMoved);
  }

  /// Open trades move on every few seconds while any is young, waits, or settles ([followFast]), and
  /// every half minute otherwise; never while a person is pricing or confirming one.
  Future<void> _follow() async {
    _timer?.cancel();
    final openRecs = _trades.where((r) => !['settled', 'returned', 'failed'].contains(r['state'])).toList();
    final confirming = openRecs.any((r) => widget.engine.confirmingNow(r['id']));
    if (openRecs.isEmpty || !mounted || _following) return;
    if (_busy || (confirming && openRecs.every((r) => widget.engine.confirmingNow(r['id'])))) {
      _timer = Timer(const Duration(seconds: 4), _follow);
      return;
    }
    _following = true;
    try {
      await widget.engine.resume();
      await widget.onMoved?.call();
    } catch (e) {
      debugPrint('[user composer] resume: $e');
    } finally {
      _following = false;
    }
    await _loadTrades();
    // Followed every few seconds while a person watches something move ([followFast]).
    final fast = followFast(_trades.where((r) => !['settled', 'returned', 'failed'].contains(r['state'])).toList(), DateTime.now().millisecondsSinceEpoch);
    if (mounted) _timer = Timer(Duration(milliseconds: fast ? 4000 : kFollowSlowMs), _follow);
  }

  String _stateWord(Map r) {
    if (r['source'] == 'composed' && r['viaHeld'] == true) return 'Your bitcoin bought ${widget.ticker('${r['via']}')}; ${r['ended'] == 'via' ? 'it is yours to trade or send.' : r['why'] ?? 'the rest of the trade is waiting.'}';
    if (r['state'] == 'settled') return UserWords.settled;
    final fees = (r['feesPaid'] as List?) ?? const [];
    if (r['state'] == 'returned' && fees.isNotEmpty) {
      return UserWords.returnedFees([for (final f in fees) _amt('${(f as Map)['asset']}', BigInt.parse('${f['atoms']}'))].join(' and '));
    }
    return tradeStateWord(r, DateTime.now().millisecondsSinceEpoch) ?? UserWords.returned;
  }

  /// A picker: a button naming the asset chosen, which opens the wallet's one asset chooser.
  Widget _chooser(String key, List<String> list, String? value, void Function(String) onChanged) {
    final offered = _offeredNow().toSet();
    final tradable = key == 'ucGet' ? _admitted.toSet() : const <String>{};
    // The button reads as the asset it names, to a screen reader as on screen.
    return Semantics(
      container: true,
      button: true,
      label: '${key == 'ucPay' ? UserWords.pay : UserWords.get}: ${value == null ? '' : widget.ticker(value)}',
      excludeSemantics: true,
      child: OutlinedButton(
      key: ValueKey(key),
      onPressed: _busy
          ? null
          : () async {
              final rows = [
                for (final h in list)
                  AssetPickerItem(
                    hex: h,
                    ticker: widget.ticker(h),
                    name: h == kUserBtc ? 'Bitcoin' : SeqAssets.labelFor(h).subtitle,
                    held: widget.held(h) > BigInt.zero,
                    hidden: widget.isHidden?.call(h) ?? false,
                    offered: offered.contains(h),
                    tradable: tradable.contains(h),
                    value: widget.held(h) > BigInt.zero ? widget.refValue?.call(h, widget.held(h)) : null,
                    note: key == 'ucGet' && _noMarket(h) ? UserWords.noMarketRow : null,
                  ),
              ];
              final picked = await showAssetSheet(context,
                  title: key == 'ucPay' ? UserWords.pay : UserWords.get,
                  rows: rows,
                  registrySearch: true,
                  balanceOf: (h) => widget.held(h) > BigInt.zero ? formatAtoms('${widget.held(h)}', widget.precision(h)) : '');
              if (picked != null && mounted) onChanged(picked);
            },
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Text(value == null ? '…' : widget.ticker(value), key: ValueKey('$key-${value ?? ''}')),
        const SizedBox(width: 4),
        const Icon(Icons.arrow_drop_down, size: 18),
      ]),
    ));
  }

  // The amount not typed follows the book's price now: an estimate until Review, so it reads as one
  // ("about …"), and Review's ticket gives the exact amounts.
  Widget _amountField(String key, TextEditingController c, FocusNode f, String side) => TextField(
        key: ValueKey(key),
        controller: c,
        focusNode: f,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        decoration: InputDecoration(
            hintText: UserWords.amount,
            prefixText: _fixed != side && _ticket == null && c.text.trim().isNotEmpty ? '${UserWords.about} ' : null),
        onChanged: (_) {
          _userEdited();
          _fixed = side;
          _maxed = false;
          setState(() {
            _error = null;
            if (_ticket != null) _reset();
          });
          _schedule();
        },
      );

  @override
  Widget build(BuildContext context) {
    final pays = _payList();
    if (_wantPay != null && pays.contains(_wantPay)) {
      _pay = _wantPay;
      _wantPay = null;
      unawaited(_receivesFor(_pay));
    }
    if (_pay == null || !_payChosen || !pays.contains(_pay)) {
      final first = pays.firstWhere((a) => widget.held(a) > BigInt.zero, orElse: () => pays.first);
      if (first != _pay) {
        _pay = first;
        unawaited(_receivesFor(_pay));
      }
    }
    unawaited(_loadOffered());
    final gets = _getList();
    if (_wantPay == null && _wantGet != null && gets.contains(_wantGet)) {
      _get = _wantGet;
      _wantGet = null;
    }
    if (_get == null || !gets.contains(_get)) _get = _defaultGet(gets);
    if (_currentWallet && widget.isActive && _walletReady && TickerMode.valuesOf(context).enabled && _reviewOnRestore && _wantPay == null && _wantGet == null && _pay != null && _get != null) {
      final review = _reviewVersion;
      scheduleMicrotask(() {
        if (_currentWallet && _walletReady && _reviewOnRestore && review == _reviewVersion && widget.isActive &&
            TickerMode.valuesOf(context).enabled && !_busy && _ticket == null) {
          _reviewOnRestore = false;
          _review();
        }
      });
    }
    final t = _ticket;
    final shown = _trades
        .where((r) => r['partOf'] == null)
        .where((r) => (r['state'] != 'confirming' || r['uncertain'] == true || widget.engine.confirmingNow(r['id'])) && r['ticket'] is Map)
        .toList()
        .reversed
        .take(12)
        .toList();
    bool done(Map r) => ['settled', 'returned', 'failed'].contains(r['state']);
    final dir = _pay != null && _get != null && _pay != _get ? canonicalPair(_pay!, _get!, widget.ticker) : null;
    return ListView(key: const ValueKey('userComposer'), padding: const EdgeInsets.fromLTRB(20, 20, 20, 24), children: [
      ?widget.header,
      Text(UserWords.title, style: Theme.of(context).textTheme.headlineSmall),
      const SizedBox(height: 12),
      Text(UserWords.pay, style: Theme.of(context).textTheme.labelLarge),
      Row(children: [
        _chooser('ucPay', pays, _pay, (v) {
          _userEdited();
          setState(() {
            _wantPay = null;
            _wantGet = null;
            _pay = v;
            _maxed = false;
            _payChosen = true;
            _getChosen = false;
            _get = null;
            _reset();
          });
          _receivesFor(v);
          _schedule(0);
        }),
        const SizedBox(width: 12),
        Expanded(child: _amountField('ucAmount', _amount, _amountFocus, 'pay')),
      ]),
      if (_pay != null)
        Row(key: const ValueKey('ucHave'), children: [
          Expanded(child: Text(UserWords.balance(_amt(_pay!, widget.held(_pay!))), style: Theme.of(context).textTheme.bodySmall)),
          TextButton(
              key: const ValueKey('ucMax'),
              onPressed: _busy || widget.held(_pay!) <= BigInt.zero
                  ? null
                  : () {
                      // Max asks for all of it, the fees in: the trade empties the coins, and the
                      // ticket's You pay is that same figure, or names what one trade could not take.
                      _userEdited();
                      _amount.text = formatAtoms('${widget.held(_pay!)}', widget.precision(_pay!));
                      _fixed = 'pay';
                      _maxed = true;
                      _maxOf = widget.held(_pay!);
                      _maxAgain = false;
                      setState(() {
                        if (_ticket != null) _reset();
                      });
                      _schedule(0);
                    },
              child: const Text(UserWords.max)),
        ]),
      Center(
        child: IconButton(
          key: const ValueKey('ucFlip'),
          tooltip: UserWords.flip,
          icon: const Icon(Icons.swap_vert),
          onPressed: _busy || _pay == null || _get == null ? null : _flip,
        ),
      ),
      Text(UserWords.get, style: Theme.of(context).textTheme.labelLarge),
      Row(children: [
        _chooser('ucGet', gets, _get, (v) {
          _userEdited();
          setState(() {
            _wantGet = null;
            _get = v;
            _getChosen = true;
            _reset();
          });
          _schedule(0);
        }),
        const SizedBox(width: 12),
        Expanded(child: _amountField('ucReceive', _receive, _receiveFocus, 'receive')),
      ]),
      const SizedBox(height: 16),
      if (t != null) ...[
        _line(UserWords.pay, _amt(t.payAsset, t.amountIn), 'ucIn'),
        // A ticket that settles what it pays first: the price now, "about", the least it goes for,
        // its fees when the settling charges any, and how long it waits, only as the wallet said it.
        _line(UserWords.get, t.indicative ? '${UserWords.about} ${_amt(t.receiveAsset, t.about!)}' : _amt(t.receiveAsset, t.amountOut), 'ucOut'),
        Text(t.indicative ? UserWords.atLeast(_amt(t.receiveAsset, t.amountOut)) : costLine(t.fees, _amt, t.payAsset),
            key: const ValueKey('ucCost'), style: Theme.of(context).textTheme.bodySmall),
        if (t.bringBlocks != null) Text(UserWords.btcMoving(t.bringBlocks!), style: Theme.of(context).textTheme.bodySmall),
        if (t.bringBlocks == null && t.bringMinutes != null) Text(UserWords.bringIn(t.bringMinutes!), style: Theme.of(context).textTheme.bodySmall),
        if (t.indicative && t.fees.isNotEmpty)
          Text(costLine(t.fees, _amt, t.payAsset), key: const ValueKey('ucFees'), style: Theme.of(context).textTheme.bodySmall),
        if (t.indicative && t.bringBlocks == null && t.bringMinutes == null)
          Text(
              t.finalBy == null
                  ? UserWords.settling
                  : DateTime.now().millisecondsSinceEpoch > t.finalBy! + kSettleLateMs
                      ? UserWords.goesThroughLate
                      : UserWords.goesThrough(((t.finalBy! - DateTime.now().millisecondsSinceEpoch) / 60000).ceil().clamp(1, 1 << 30)),
              key: const ValueKey('ucWait'),
              style: Theme.of(context).textTheme.bodySmall),
        if (t.upTo != null) Text(UserWords.upTo(_amt(t.payAsset, t.upTo!)), key: const ValueKey('ucUpTo')),
        // After Max, what one trade could not take: named, never left unsaid.
        if (_stays > BigInt.zero) Text(UserWords.stays(_amt(t.payAsset, _stays)), key: const ValueKey('ucStays')),
        if (_moving) Text(UserWords.btcMore(widget.engine.btcMoveBlocks), key: const ValueKey('ucMoving')),
        const SizedBox(height: 12),
      ],
      if ((_error ?? _note) != null)
        Text(_error ?? _note!, key: const ValueKey('ucNote'), style: TextStyle(color: _error != null ? Theme.of(context).colorScheme.error : null)),
      const SizedBox(height: 12),
      if (_card != null) Card(key: const ValueKey('ucCard'), child: Padding(padding: const EdgeInsets.all(12), child: Column(
          crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(_card!.text),
            if (_card!.reason != null) Text(_card!.reason!),
            if (_card!.code != null) TextButton(onPressed: () => Clipboard.setData(ClipboardData(text: _card!.code!)), child: const Text(RestrictedWords.copyCode)),
            if (_card!.url != null) TextButton(onPressed: () => launchUrl(Uri.parse(_card!.url!), mode: LaunchMode.externalApplication), child: Text(_card!.linkText ?? 'Open issuer’s page')),
            for (final a in _card!.choices) TextButton(onPressed: () => setState(() {
              final side = _card!.side; _reset(); if (side == 'pay') { _pay = a; } else { _get = a; }
            }), child: Text(RestrictedWords.choice(_card!.side, widget.ticker(a)))),
          ]))),
        if (t?.keep != null && t!.keep! > BigInt.zero) Text(RestrictedWords.keep(_amt(t.via!, t.keep!))),
        if (t?.minutes != null) Text(RestrictedWords.takes(t!.minutes!)),
      if (t == null)
        FilledButton(key: const ValueKey('ucReview'), onPressed: !_currentWallet || _busy || _pay == null || _get == null ? null : _review,
            child: Text(!_walletReady && _reviewOnRestore ? 'Opening your wallet…' : _busy ? (_pricingLong ? UserWords.pricingLong : UserWords.pricing) : UserWords.review))
      else
        Row(children: [
          FilledButton(key: const ValueKey('ucConfirm'), onPressed: _busy ? null : _confirm, child: Text(_busy ? UserWords.sending : UserWords.confirm)),
          const SizedBox(width: 12),
          TextButton(
              key: const ValueKey('ucCancel'),
              onPressed: _busy
                  ? null
                  : () {
                      widget.engine.drop(_choice);
                      setState(_reset);
                      _schedule(0);
                    },
              child: const Text(UserWords.cancel)),
        ]),
      if (shown.isNotEmpty) ...[
        const SizedBox(height: 24),
        Text(UserWords.recent, style: Theme.of(context).textTheme.labelLarge),
        for (final (word, group) in [(UserWords.openTrades, shown.where((r) => !done(r)).toList()), (UserWords.pastTrades, shown.where(done).take(8).toList())])
          if (group.isNotEmpty) ...[
            Padding(
                padding: const EdgeInsets.only(top: 8, bottom: 2),
                child: Text(word, key: ValueKey('ucGroup-$word'), style: Theme.of(context).textTheme.bodySmall)),
            for (final r in group)
              Padding(
                key: ValueKey('ucTrade-${r['id']}'),
                padding: const EdgeInsets.symmetric(vertical: 4),
                // A short status beside the amounts; a sentence (a returned trade) on its own line
                // under them, so neither squeezes the other.
                child: Builder(builder: (_) {
                  final amounts = Text(
                      '${_amt('${(r['ticket'] as Map)['payAsset']}', BigInt.parse('${(r['ticket'] as Map)['amountIn']}'))} → ${_amt('${(r['ticket'] as Map)['receiveAsset']}', BigInt.parse('${(r['ticket'] as Map)['amountOut']}'))}');
                  final word = _stateWord(r);
                  final state = Text(word, key: ValueKey('ucState-${r['id']}'));
                  if (word.length <= 16) return Row(children: [Expanded(child: amounts), state]);
                  return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [amounts, state]);
                }),
              ),
          ],
      ],
      // The chosen pair's market (its chart, price, book and recent trades) goes last, as in the web
      // wallet's user-composer.js: the assets are chosen first, then the market of the pair they make,
      // and a trade just sent is seen under the button rather than below the chart.
      if (dir != null && widget.relay != null) ...[
        const SizedBox(height: 24),
        MarketView(
            key: const ValueKey('ucMarketView'),
            base: dir.base,
            quote: dir.quote,
            ticker: widget.ticker,
            precision: widget.precision,
            relay: widget.relay!,
            get: widget.marketGet),
      ],
    ]);
  }

  Widget _line(String k, String v, String key) => Padding(
        key: ValueKey(key),
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(children: [Expanded(child: Text(k)), Text(v)]),
      );
}

/// The composer's chooser and figures as the app draws them: hidden assets, values in the
/// reference currency.
bool appIsHidden(String h) => HiddenAssets.instance.isHidden(h);
String? appRefValue(String h, BigInt atoms) =>
    h == kUserBtc ? PriceService.instance.approx('BTC', '$atoms', 8) : PriceService.instance.approx(SeqAssets.labelFor(h).ticker, '$atoms', SeqAssets.labelFor(h).precision);
