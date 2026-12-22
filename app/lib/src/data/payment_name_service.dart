import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../rust/api.dart' as core;
import 'ark_btc_service.dart';
import 'ark_limits.dart';
import 'btc_state.dart';
import 'config.dart';
import 'dev_mode.dart';
import 'leaf_service.dart';
import 'lnaddr.dart';
import 'name_key.dart';
import 'price_service.dart';
import 'wallet_repository.dart';

/// The open wallet's payment name ([LnAddress]), on the default node only: the name lives at that
/// node's domain and its invoices come from the Bitcoin ark, which only the default node has.
/// While the app runs and the wallet holds a name, it answers the service's requests (an invoice of
/// the Bitcoin ark for the amount a payer chose) and keeps the stock of signed receive codes it
/// leaves with the service topped up (name_stock.dart), so a Sequentia wallet paying the name gets
/// a new code of this wallet's while it is closed too.
///
/// In default mode every wallet holds a name with nothing asked ([LnAddress.ensure]): the name its
/// key holds at the service, else its word name; never again by itself once its person removed it,
/// on any device. A name is shown ([named]) only once the service has confirmed it since the wallet
/// opened and while the service answers; until then Receive shows the full code.
class PaymentNameService extends ChangeNotifier {
  PaymentNameService._() {
    // Back in default mode: the wallet gets its name, as when it opened.
    DevMode.instance.addListener(() {
      if (!DevMode.instance.on) _ensure();
    });
  }
  static final PaymentNameService instance = PaymentNameService._();

  /// What a payer may send, in sats: from this up to the ark's largest coin, under what goes to
  /// the address straight away, never above [maxSat] (the web wallet's LNADDR_MIN_SAT/MAX_SAT).
  static final minSat = BigInt.from(1000), maxSat = BigInt.from(1000000);

  LnAddress? _a;
  ({List<int> priv, String pub})? _key;
  String? _tag;

  /// The receive index the code shows now: the stock leaves it to the screen.
  int Function() receiveIndex = () => BtcState.instance.unifiedNext;

  /// The first address index no scan has seen used: the stock's window starts there.
  int Function() nextUnused = () => BtcState.instance.unifiedNext;

  bool get available => _a != null;
  String? get name => _a?.name;
  String? get address => _a?.address;

  /// Whether the service has confirmed, since the wallet opened, that the wallet holds [name].
  bool get verified => _a?.verified ?? false;

  /// Whether the service failed to answer the last time it was asked.
  bool get unreachable => _a?.unreachable ?? false;

  /// 'busy' while the service limits new names from this network (and the wallet asks again).
  String? get refused => _a?.refused;

  /// The name a payer can be given now: confirmed by the service and the service answering
  /// (`recvNamed` in the web wallet). Receive's QR code is this name, or the full code without one.
  String? get named => verified && !unreachable ? address : null;

  /// The name as a person reads it: a word name with a capital for each word.
  String? get display => _a?.display;

  /// Whether the name held is this wallet's word name.
  bool get isWordName => _a?.isWordName ?? false;
  /// The LNURL-pay a receive code carries, once the service has confirmed the name.
  String? get lnurl => verified ? _a?.lnurl : null;

  /// How many signed codes this wallet has left with the service, as last topped up.
  int get stocked => _a?.stock?.mine.length ?? 0;
  String get domain => Backend.lnaddrDomain ?? '';

  /// Opens the name of the wallet now open: its key, the name kept for it, the name its key holds
  /// at the service, and the link that answers payers.
  Future<void> start() async {
    final domain = Backend.lnaddrDomain;
    if (domain == null) return;
    final m = await WalletRepository.instance.readMnemonic();
    if (m == null) return;
    final tag = DevMode.instance.tag ?? 'default';
    if (_a != null && _tag == tag) return;
    stop();
    _tag = tag;
    try {
      _key = await compute(_keyOf, m);
    } catch (e) {
      debugPrint('[lnaddr] no name key: $e');
      return;
    }
    final prefKey = 'ambra.lnaddr.name.$tag', stockKey = 'ambra.lnaddr.stock.$tag', removedKey = 'ambra.lnaddr.removed.$tag';
    _a = LnAddress(
      base: Backend.lsp,
      domain: domain,
      key: () => _key,
      // The invoice commits to the LNURL-pay metadata the payer was served, so a payer that
      // checks the description hash pays the name.
      invoice: (msat, metadata) =>
          ArkBtcService.instance.invoice(msat ~/ BigInt.from(1000), descriptionHash: metadataHash(metadata)),
      code: () async => throw StateError('the stock makes codes'),
      stockCode: _stockCode,
      nextUnused: () => nextUnused(),
      shownIndex: () => receiveIndex(),
      loadStock: () async => (await SharedPreferences.getInstance()).getString(stockKey),
      saveStock: (j) async {
        final p = await SharedPreferences.getInstance();
        j == null ? await p.remove(stockKey) : await p.setString(stockKey, j);
      },
      limits: _limits,
      load: () async => (await SharedPreferences.getInstance()).getString(prefKey),
      save: (n) async {
        final p = await SharedPreferences.getInstance();
        n == null ? await p.remove(prefKey) : await p.setString(prefKey, n);
      },
      loadRemoved: () async => (await SharedPreferences.getInstance()).getBool(removedKey) ?? false,
      saveRemoved: (v) async {
        final p = await SharedPreferences.getInstance();
        v ? await p.setBool(removedKey, true) : await p.remove(removedKey);
      },
      log: (s) => debugPrint(s),
      onChange: notifyListeners,
    );
    final a = _a!;
    await a.recover();
    a.start();
    notifyListeners();
    _ensure();
  }

  /// Default mode's name for the open wallet, made with nothing asked ([LnAddress.ensure]); the
  /// link to the service starts once it is there.
  void _ensure() {
    final a = _a;
    if (a == null || DevMode.instance.on) return;
    unawaited(a.ensure(want: () => !DevMode.instance.on).then((_) {
      if (identical(a, _a)) {
        a.start();
        notifyListeners();
      }
    }, onError: (Object e) => debugPrint('[lnaddr] ensure: $e')));
  }

  void stop() {
    _a?.close();
    _a = null;
    _key = null;
    _tag = null;
    notifyListeners();
  }

  Future<String> register(String name) async {
    final a = _a;
    if (a == null) throw const LnAddressError('The name could not be saved. Check your connection and try again.');
    return a.register(name);
  }

  Future<void> release() async => _a?.release();

  /// Gives the wallet its word name in one step (Get a name, Use a word name instead).
  Future<String> claimWordName() async {
    final a = _a;
    if (a == null) throw const LnAddressError('The name could not be saved. Check your connection and try again.');
    return a.claimWordName();
  }

  /// The key each payment name was first paid at, for the wallet now open: Send refuses a code
  bool _pinsDirty = false;

  /// under another key (lnaddr.dart [resolveLnAddress]).
  NamePins get pins {
    final k = 'ambra.lnaddr.pins.${DevMode.instance.tag ?? 'default'}';
    Future<SharedPreferences> prefs() async {
      try {
        final p = await SharedPreferences.getInstance();
        if (_pinsDirty) {
          await p.reload();
          _pinsDirty = false;
        }
        return p;
      } catch (_) {
        throw const LnAddressError(NameWords.pinsUnreadable);
      }
    }

    Future<Map<String, String>> all() async {
      final raw = (await prefs()).getString(k);
      return readNamePins(raw);
    }

    return (
      get: (a) async => (await all())[a],
      set: (a, pub) async {
        final p = await prefs();
        final m = readNamePins(p.getString(k));
        final cur = m[a];
        if (cur != null && cur != pub) throw const LnAddressError(NameWords.changed);
        if (cur == pub) return;
        m[a] = pub;
        bool ok;
        try {
          ok = await p.setString(k, jsonEncode(m));
        } catch (_) {
          _pinsDirty = true;
          try {
            await p.reload();
            _pinsDirty = false;
          } catch (_) {}
          throw const LnAddressError(NameWords.pinsNotKept);
        }
        if (!ok) {
          _pinsDirty = true;
          try {
            await p.reload();
            _pinsDirty = false;
          } catch (_) {}
          throw const LnAddressError(NameWords.pinsNotKept);
        }
      },
    );
  }

  static ({List<int> priv, String pub}) _keyOf(String phrase) {
    final k = nameKey(phrase);
    return (priv: k.priv, pub: k.pub);
  }

  /// A code for the stock at address [index]: the address there, an address of the Bitcoin ark
  /// and a new receive request. None while the wallet can't hold coins with the operator yet: such
  /// a code could not be paid in seconds.
  Future<String?> _stockCode(int index) async {
    if (!LeafService.instance.open) return null;
    final m = await WalletRepository.instance.readMnemonic();
    if (m == null) return null;
    final address = (await core.receiveAddressAt(mnemonic: m, index: index, confidential: false)).address;
    String? ark, seq;
    try {
      if (ArkBtcService.instance.open) ark = await ArkBtcService.instance.address();
    } catch (_) {}
    try {
      // The stock's codes name no channel in default mode either ([receiveArgs]).
      final r = await LeafService.instance.run('receive', receiveArgs(DevMode.instance.on));
      seq = r is Map ? r['request']?.toString() : null;
    } catch (_) {}
    if (seq == null || seq.isEmpty) return null;
    return nameCode(address: address, ark: ark, sequentia: seq);
  }

  ({BigInt min, BigInt max})? _limits() {
    final ark = ArkBtcService.instance;
    if (!ark.open) return null;
    var max = maxSat;
    final largest = ark.maxBoard;
    if (largest != null && largest < max) max = largest;
    final l = arkLimitsNow().btc;
    final d = usdAtoms(directUsd(l), PriceService.instance.usdPrice('BTC'), 8);
    if (d != null && d - BigInt.one < max) max = d - BigInt.one;
    return max >= minSat ? (min: minSat, max: max) : null;
  }
}
