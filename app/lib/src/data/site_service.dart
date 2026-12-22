/// The paired sites as the app runs them: [SiteLink] over the core's crypto and dart:io's
/// WebSocket, the pairings kept per wallet in secure storage, and the provider protocol's
/// methods served from this wallet ([SiteOrders] for the orders; [SitePset] and
/// [SitePrepareCoins] for a site that builds its own transactions). An approval is the app's
/// sheet ([ask]); one shows at a time, and one left unanswered for five minutes is declined.
/// What a site asked and still waits on ends at once when the wallet locks or another opens, or
/// the site is forgotten or disconnects: its approval is withdrawn and nothing more moves. Every
/// request is bound to the session it arrived in ([SiteSession]: the wallet's generation and unlock
/// session, the link's run, the pairing that asked): served only while it lasts, and answered only
/// while it lasts.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'app_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../rust/api.dart' as core;
import '../rust/api/nostr.dart' as pairing;
import '../rust/api/site.dart' as site_core;
import '../screens/user_composer.dart' show appTradeEngine;
import 'ark_btc_service.dart';
import 'config.dart';
import 'default_words.dart';
import 'dev_mode.dart';
import 'format.dart';
import 'leaf_rail.dart' show offerForVerify;
import 'leaf_service.dart';
import 'on_chain_need.dart' show kKeepOnChain, kMoveWait, movesComing, operatorFundable;
import 'pretty_error.dart' show errText;
import 'seqob_client.dart';
import 'site_link.dart';
import 'site_orders.dart';
import 'site_message.dart';
import 'site_prepare_coins.dart';
import 'site_pset.dart';
import 'wallet_cache.dart';
import 'wallet_repository.dart';
import 'wallet_switch.dart' show walletGeneration;

class FfiSiteCrypto implements SiteCrypto {
  const FfiSiteCrypto();
  @override
  Future<({String secret, String pubkey})> newKeys() async {
    final k = pairing.pairingNewKeys();
    return (secret: k.secretHex, pubkey: k.pubkeyHex);
  }

  @override
  Future<String> seal(String secret, String peer, int createdAt, String plaintext) async =>
      pairing.pairingSeal(secretHex: secret, peerHex: peer, createdAt: BigInt.from(createdAt), plaintext: plaintext);

  @override
  Future<({String from, int createdAt, String text})> open(String secret, String eventJson) async {
    final m = pairing.pairingOpen(secretHex: secret, eventJson: eventJson);
    return (from: m.fromHex, createdAt: m.createdAt.toInt(), text: m.text);
  }
}

/// The pairings of the open wallet, in secure storage (each holds its pairing's secret key).
class SecureSiteStore implements SiteStore {
  String get _key => 'ambra.sites.${DevMode.instance.tag ?? 'default'}';
  @override
  Future<List<SitePairing>> load() async {
    final s = await AppStore.instance.read(_key);
    if (s == null || s.isEmpty) return [];
    try {
      return [for (final j in jsonDecode(s) as List) SitePairing.fromJson(j as Map)];
    } catch (e) {
      // Never "no pairings": a save after an empty load would write the keys away.
      throw StoreUnreadable(_key, 'the site pairings do not decode: $e');
    }
  }

  @override
  Future<void> save(List<SitePairing> all) => AppStore.instance.write(_key, jsonEncode([for (final p in all) p.toJson()]));
}

class AmbraSites {
  AmbraSites._();
  static final AmbraSites instance = AmbraSites._();

  late final SiteLink link = SiteLink(
    crypto: const FfiSiteCrypto(),
    connect: IoRelaySocket.open,
    store: SecureSiteStore(),
    serve: _serve,
    log: (m) => debugPrint(m),
    wallet: () => (generation: walletGeneration, unlock: WalletRepository.instance.unlockSession),
  )..onGone = (p) => cancel(p.clientPubkey);

  /// The requests to get coins ready for a site's transaction, one at a time.
  final prepareCoins = SitePrepareCoins();

  /// The transactions waiting on their approval, each with the site that asked.
  final _signing = <SiteCancel, String>{};

  /// The wallet generation the link was started for: another wallet ends what the last one was asked.
  int _gen = walletGeneration;
  bool _watching = false;

  /// Ends what sites asked and still wait on: every request, or only [siteKey]'s (its key).
  void cancel([String? siteKey]) {
    prepareCoins.cancel(siteKey);
    for (final e in [..._signing.entries]) {
      if (siteKey == null || e.value == siteKey) e.key.abort();
    }
  }

  // A lock, another wallet opened, or the wallet removed: what sites asked ends at once.
  void _onWallet() {
    if (!WalletRepository.instance.unlocked || walletGeneration != _gen) cancel();
  }

  /// Shows an approval and answers whether its owner approved it. Set by the app.
  Future<bool> Function(SiteApproval a)? ask;

  Timer? _follow;
  String? _startedFor;

  /// Listens for the open wallet's sites (the shell is up, the wallet unlocked).
  Future<void> start() async {
    final tag = DevMode.instance.tag ?? 'default';
    if (!_watching) {
      _watching = true;
      WalletRepository.instance.addListener(_onWallet);
    }
    if (link.running && _startedFor == tag && _gen == walletGeneration) return;
    cancel();
    _gen = walletGeneration;
    if (link.running) await link.stop();
    _startedFor = tag;
    await link.start();
    _follow?.cancel();
    // The site's orders move on while the app is open: trades are followed, and an order placed
    // here is listed on the book once it rests.
    _follow = Timer.periodic(const Duration(seconds: 60), (_) {
      if (link.sites.isNotEmpty) unawaited(orders().follow());
    });
  }

  Future<void> stop() async {
    cancel();
    _follow?.cancel();
    _follow = null;
    _startedFor = null;
    await link.stop();
  }

  SiteOrders? _orders;
  String? _ordersTag;
  SiteOrders orders() {
    final tag = DevMode.instance.tag ?? 'default';
    if (_orders != null && _ordersTag == tag) return _orders!;
    final engine = appTradeEngine(walletTag: tag);
    final key = 'ambra.siteorders.$tag';
    const reads = {'schedule', 'orders'};
    _ordersTag = tag;
    return _orders = SiteOrders(SiteOrderDeps(
      quote: engine.quote,
      confirm: engine.confirm,
      drop: engine.drop,
      advance: engine.advance,
      records: engine.records,
      // A site's reads go after a person's own commands and before the wallet's upkeep.
      leaves: (cmd, args) =>
          reads.contains(cmd) ? LeafService.instance.run(cmd, args, LeafPriority.waiting) : LeafService.instance.pay(cmd, args, true),
      meta: (h) {
        final l = SeqAssets.labelFor(h);
        return (ticker: l.ticker, precision: l.precision);
      },
      read: () async => (await SharedPreferences.getInstance()).getString(key),
      write: (v) async => (await SharedPreferences.getInstance()).setString(key, v),
      list: _listOrder,
      notVested: (asset, atoms) async {
        var chain = BigInt.zero;
        for (final b in await WalletCache.loadBalances() ?? const []) {
          if (b.assetId == asset) chain = BigInt.tryParse(b.atoms) ?? BigInt.zero;
        }
        final l = SeqAssets.labelFor(asset);
        return LeafService.instance.notVested(asset, atoms, chain + LeafService.instance.spendableAtoms(asset),
            ticker: l.ticker, precision: l.precision);
      },
      log: (m) => debugPrint(m),
    ));
  }

  /// Lists an order placed from leaves on the book: the library's unsigned offer for it, signed
  /// with this wallet's book key, posted.
  static Future<Map<String, dynamic>> _listOrder(Map<String, dynamic> o, Map<String, dynamic> rec) async {
    final offer = o['offer'];
    if (offer is! Map || offer['offer_id'] == null) throw StateError('not listable: ${offer is Map ? offer['note'] : 'no offer'}');
    final m = await WalletRepository.instance.readMnemonic();
    if (m == null) throw StateError('no wallet is open');
    final hexed = offerForVerify(Map<String, dynamic>.from(offer));
    final signed = jsonDecode(await core.seqobSignOffer(mnemonic: m, offerJson: jsonEncode(hexed))) as Map<String, dynamic>;
    await SeqObClient.postOffer(signed);
    debugPrint('[sites] listed order ${o['order']} at ${o['rests_at']} as ${offer['offer_id']}');
    return {'relay_expires': offer['expires_at_unix']};
  }

  Future<void> _queue = Future.value();

  /// One approval at a time; declined when its owner does not answer within five minutes.
  Future<bool> approve(SiteApproval a) {
    final c = Completer<bool>();
    _queue = _queue.then((_) async {
      final f = ask;
      if (f == null || !WalletRepository.instance.unlocked || (a.withdrawn?.aborted ?? false)) return c.complete(false);
      try {
        c.complete(await f(a).timeout(kSiteWindow, onTimeout: () => false));
      } catch (_) {
        if (!c.isCompleted) c.complete(false);
      }
    });
    return c.future;
  }

  Future<Map<String, dynamic>> _account() async {
    final m = await WalletRepository.instance.readMnemonic();
    if (m == null) throw StateError('the wallet is locked');
    final a = await core.receiveAddressAt(mnemonic: m, index: 0, confidential: false);
    return {'network': 'sequentia-testnet', 'address': a.address};
  }

  /// `getBalances`: on-chain Sequentia assets, testnet4 BTC, and apart from them what is held as
  /// leaves and BTC in the Bitcoin ark (the wallet's one figure per asset is their sum), and
  /// `spendable`: what a trade can pay from now.
  Future<Map<String, dynamic>> _balances() async {
    final m = await WalletRepository.instance.readMnemonic();
    if (m == null) throw StateError('the wallet is locked');
    // A read the site waits on briefly (SeqDEX gives one 20 s): a sync that takes longer leaves
    // the figures the wallet last read, and goes on by itself.
    const wait = Duration(seconds: 8);
    final chainF = core.syncWallet(mnemonic: m, esploraUrl: Backend.esplora).then((s) => s.balances);
    final btcF = core.btcSync(mnemonic: m, t4Api: Backend.testnet4).then((b) => b.balanceSats);
    List<core.AssetBalance> chain;
    try {
      chain = await chainF.timeout(wait);
    } catch (e) {
      debugPrint('[sites] balances from the last read: $e');
      chain = await WalletCache.loadBalances() ?? const [];
    }
    String btc;
    try {
      btc = await btcF.timeout(wait);
    } catch (_) {
      btc = await WalletCache.loadBtc() ?? '0';
    }
    final l = LeafService.instance;
    final ark = ArkBtcService.instance;
    // What a trade can pay from now, per asset (the trade engine's own figure), and BTC in the ark.
    final spendable = <String, String>{};
    try {
      for (final e in (await appTradeEngine(walletTag: DevMode.instance.tag ?? 'default').spendable()).entries) {
        if (e.value > BigInt.zero) spendable[e.key] = '${e.value}';
      }
    } catch (_) {}
    if (ark.open && ark.spendable > BigInt.zero) spendable['BTC'] = '${ark.spendable}';
    return {
      'assets': {for (final b in chain) if ((BigInt.tryParse(b.atoms) ?? BigInt.zero) > BigInt.zero) b.assetId: b.atoms},
      'btc': btc,
      'leaves': {for (final e in (l.joined ? l.leafAtoms() : const <String, BigInt>{}).entries) if (e.value > BigInt.zero) e.key: '${e.value}'},
      'btc_ark': ark.open ? '${ark.held}' : '0',
      'spendable': spendable,
    };
  }

  Future<Object?> _serve(SiteSession session, String method, Map<String, dynamic> params) async {
    final site = session.site;
    // The address in the pairing code is the site's own claim. Orders belong to the key that signed.
    final askedBy = SiteLinkWords.claimed(site.name, site.url);
    switch (method) {
      case 'getCapabilities':
        return {'provider': 'ambra', 'network': 'sequentia-testnet', 'methods': kSiteMethods, 'events': <String>[], 'features': kSiteFeatures};
      case 'signMessage':
        return SiteMessage(
          isUnlocked: () => WalletRepository.instance.unlocked,
          mnemonic: () async {
            if (!WalletRepository.instance.unlocked) throw StateError('the wallet is locked');
            return WalletRepository.instance.readMnemonic();
          },
          address: (m) async => (await core.receiveAddressAt(mnemonic: m, index: 0, confidential: false)).address,
          sign: (m, message) async {
            final result = await core.signMessageClassic(mnemonic: m, index: 0, message: message);
            return (address: result.address, signature: result.signature);
          },
          approve: approve,
        ).request(site.name, params['message'], claims: site.url);
      case 'getNetwork':
        // The genesis hash names the chain a contract instance must be for.
        final n = site_core.siteNetwork();
        return {'network': n.network, 'genesis': n.genesis};
      case 'getAddress':
        return _reads.getAddress(session, params);
      case 'getUtxos':
        return _reads.getUtxos(session, params);
      case 'signPset':
        return _signPset(session, params);
      case 'broadcast':
        return _reads.send(session, params);
      case 'prepareCoins':
        return _prepareCoins(session, params);
      case 'getWalletMode':
        return {'mode': DevMode.instance.mode};
      case 'connect':
        // The pairing its owner approved is the site's connection.
        return _account();
      case 'getAccounts':
        return {
          'accounts': [await _account()],
        };
      case 'getBalances':
        return _balances();
      case 'getOrders':
        unawaited(orders().follow());
        return orders().orders(site.clientPubkey);
      case 'placeOrder':
        return _approved(site, () => orders().quote(params, site.clientPubkey, askedBy: askedBy), (id) => orders().confirm(id), orders().drop);
      case 'cancelOrder':
        return _approved(site, () => orders().quoteCancel(params, site.clientPubkey, askedBy: askedBy), (id) => orders().confirmCancel(id), (_) {});
    }
    throw StateError('unknown method: $method');
  }

  /// The open wallet's phrase, for a request that needs the wallet unlocked.
  Future<String> _phrase() async {
    if (!WalletRepository.instance.unlocked) throw StateError(SitePsetWords.locked);
    final m = await WalletRepository.instance.readMnemonic();
    if (m == null || m.isEmpty || !WalletRepository.instance.unlocked) throw StateError(SitePsetWords.locked);
    return m;
  }

  /// Whether [s] is still the session its request arrived in, on the wallet the link was started
  /// for, unlocked.
  bool _live(SiteSession s) => WalletRepository.instance.unlocked && s.current && _gen == s.wallet.generation;

  /// Throws the words for why [s] is no longer the session its request arrived in: what was asked in
  /// it is never done, nor answered, for another wallet, after a lock, or for a site gone.
  void _check(SiteSession s) {
    if (!WalletRepository.instance.unlocked) throw StateError(SitePsetWords.locked);
    if (!link.holds(s.site)) throw StateError(SitePsetWords.gone);
    if (!_live(s)) throw StateError(SitePsetWords.changed);
  }

  /// `getAddress`, `getUtxos` and `broadcast`, each checked against its request's session.
  late final SiteReads _reads = SiteReads(
    check: _check,
    mnemonic: () async {
      if (!WalletRepository.instance.unlocked) throw StateError(SitePsetWords.locked);
      return WalletRepository.instance.readMnemonic();
    },
    address: (m, confidential) async {
      final a = await core.receiveAddressAt(mnemonic: m, index: 0, confidential: confidential);
      return (address: a.address, index: a.index);
    },
    utxos: (m) async => [
      for (final u in await site_core.siteUtxos(mnemonic: m, esploraUrl: Backend.esplora))
        {
          'txid': u.txid,
          'vout': u.vout,
          'asset': u.asset,
          'value': u.value,
          'scriptPubkey': u.scriptPubkey,
          'address': u.address,
          'height': u.height,
          'explicit': true,
        },
    ],
    broadcast: (m, b) async {
      try {
        return b.bitcoin
            ? await core.btcBroadcast(t4Api: Backend.testnet4, txHex: b.hex!)
            : await site_core.siteBroadcast(mnemonic: m, esploraUrl: Backend.esplora, pset: b.pset, hex: b.hex);
      } catch (e) {
        throw StateError(errText(e));
      }
    },
  );

  /// An amount as default mode writes it: the asset's own decimals and its name, never atoms.
  static String _amount(String atoms, String asset) {
    final l = SeqAssets.labelFor(asset);
    return '${formatAtoms(atoms, l.precision)} ${l.ticker}';
  }

  /// `signPset`: the kit reads the site's PSET from its bytes, the approval shows what the wallet
  /// sends, what it receives and the fee, and the kit signs only what was shown.
  Future<Object?> _signPset(SiteSession session, Map<String, dynamic> params) async {
    final site = session.site;
    final cancel = SiteCancel();
    _signing[cancel] = site.clientPubkey;
    try {
      return await SitePset(
        isUnlocked: () => WalletRepository.instance.unlocked,
        mnemonic: () async {
          if (!WalletRepository.instance.unlocked) throw StateError(SitePsetWords.locked);
          return WalletRepository.instance.readMnemonic();
        },
        generation: () => walletGeneration,
        paired: () => link.holds(site),
        current: () => _live(session),
        scope: (m, pset, allow) async =>
            jsonDecode(await site_core.sitePsetScope(mnemonic: m, esploraUrl: Backend.esplora, pset: pset, allowSighash: allow))
                as Map<String, dynamic>,
        sign: (m, pset, allow, digest) async => jsonDecode(await site_core.siteSignPset(
              mnemonic: m,
              esploraUrl: Backend.esplora,
              pset: pset,
              allowSighash: allow,
              shownDigest: digest,
            )) as Map<String, dynamic>,
        approve: approve,
        amount: _amount,
        // An asset with no record of its own is named by its smallest units, and said so.
        ticker: (asset) => SeqAssets.resolved(asset) ? SeqAssets.labelFor(asset).ticker : null,
        cancel: cancel,
      ).request(site.name, site.url, params);
    } finally {
      _signing.remove(cancel);
    }
  }

  /// `prepareCoins`: what a site's transaction needs on the chain in the clear, moved out of the Ark
  /// to the wallet's own address on its owner's approval, and waited for. Handed to [prepareCoins]
  /// before anything is awaited, so a lock, another wallet or the site gone ends it from its first
  /// read on; the phrase is read on its first need, for the request's session only.
  Future<Object?> _prepareCoins(SiteSession session, Map<String, dynamic> params) {
    final site = session.site;
    final leaves = LeafService.instance;
    final cancel = SiteCancel();
    final guard = PrepareGuard(cancel, () => _live(session));
    Future<String>? phraseRead;
    Future<String> phrase() => phraseRead ??= () async {
          guard.check();
          final m = await _phrase();
          guard.check();
          return m;
        }();
    Future<String>? ownRead;
    Future<String> own() => ownRead ??= () async {
      final m = await guard.run(phrase);
      return guard.run(() => core.receiveAddress(mnemonic: m));
    }();
    final quotes = <String, Map>{};
    String word(BigInt atoms, String asset) => _amount('$atoms', asset);
    Future<BigInt> onchain(String asset) async {
      final m = await guard.run(phrase);
      var n = BigInt.zero;
      for (final u in await guard.run(() => site_core.siteUtxos(mnemonic: m, esploraUrl: Backend.esplora))) {
        if (u.asset == asset) n += BigInt.parse(u.value);
      }
      return n;
    }

    // The request's session, the wallet unlocked and the same phrase: a lock and an unlock meanwhile
    // is another session, and ends it.
    Future<bool> same() async {
      try {
        final m = await guard.run(phrase);
        final current = await guard.run(WalletRepository.instance.readMnemonic);
        return current == m;
      } catch (_) {
        return false;
      }
    }

    final deps = PrepareCoinsDeps(
      onchain: onchain,
      coming: (asset) async {
        if (DevMode.instance.on || !leaves.open) return BigInt.zero;
        // A read that fails is never "nothing coming": the request is refused rather than asking for a
        // move that may already be under way.
        final rows = await guard.run(() => leaves.runCancellable('offboards', const {}, () => guard.ended, priority: LeafPriority.user));
        final address = await guard.run(own);
        return movesComing(rows, address, asset).atoms;
      },
      quote: (asset, atoms) async {
        // Developer mode moves nothing by itself, and a wallet with no Ark has nothing to move.
        if (DevMode.instance.on || !leaves.open) return null;
        // The operator pays nothing below its smallest coin of the asset.
        final least = minLeaves(leaves.info)[asset] ?? BigInt.zero;
        final moves = atoms < least ? least : atoms;
        final can = leaves.spendableAtoms(asset);
        if (can < moves) {
          final l = SeqAssets.labelFor(asset);
          throw StateError(leaves.notVested(asset, moves, can, ticker: l.ticker, precision: l.precision) ??
              PrepareCoinsWords.short(word(moves - can, asset)));
        }
        final Map q;
        try {
          final address = await guard.run(own);
          q = await guard.run(() => leaves.runCancellable('offboard_quote',
              {'asset': asset, 'amount': '$moves', 'address': address}, () => guard.ended, priority: LeafPriority.user)) as Map;
        } catch (e) {
          debugPrint('[sites] prepareCoins quote: $e');
          throw StateError(PrepareCoinsWords.cannotQuote);
        }
        // A move pays out the whole coin it gives (what is moved and its change) from the operator's
        // own coins: when that is more than it can pay now, nothing is asked.
        final pays = moves + (BigInt.tryParse('${q['change'] ?? 0}') ?? BigInt.zero);
        final fundable = operatorFundable(leaves.info, asset);
        if (fundable != null && pays > fundable) throw StateError(DefaultWords.cannotMoveNow(word(moves, asset)));
        quotes[asset] = q;
        final f = q['fee'];
        final fee = f is Map && BigInt.tryParse('${f['amount']}') != null
            ? (asset: '${f['asset'] ?? asset}', atoms: BigInt.parse('${f['amount']}'))
            : null;
        return (moves: moves, fee: fee);
      },
      approve: (shortfalls, _, withdrawn) => approve(SiteApproval(
        PrepareCoinsWords.title(site.name),
        PrepareCoinsWords.text(site.name),
        prepareCoinsRows(shortfalls, SitePsetWords.askedByOf(site.name, site.url), word),
        withdrawn: withdrawn,
      )),
      move: (asset, atoms, cancel) async {
        final to = await guard.run(own);
        // The wallet's own boarding leaves these coins on the chain while they move, and after.
        leaves.keepOnChain(kMoveWait + kKeepOnChain);
        try {
          // Asked of the library only while the request lasts: a wait for the wallet's restore or for a
          // round that ends after it never makes the move.
          await leaves.payCancellable('offboard', {'asset': asset, 'amount': '$atoms', 'address': to, 'shown': quotes[asset]},
              cancelled: () => cancel.aborted || !_live(session));
        } catch (e) {
          debugPrint('[sites] prepareCoins move: $e');
          throw StateError(PrepareCoinsWords.cannotMove);
        }
      },
      isSameWallet: same,
      wait: (needs, same, cancel) async {
        final until = DateTime.now().add(kMoveWait);
        for (var n = 1;; n++) {
          if (!await guard.run(same)) throw StateError(PrepareCoinsWords.gone);
          if (n % 3 == 0) {
            try {
              await guard.run(() => leaves.runCancellable('sync', const {}, () => guard.ended, priority: LeafPriority.waiting));
            } catch (_) {}
          }
          guard.check();
          var ok = true;
          for (final need in needs) {
            if (await guard.run(() => onchain(need.asset)) < need.atoms) ok = false;
          }
          if (!await guard.run(same)) throw StateError(PrepareCoinsWords.gone);
          if (ok) {
            leaves.keepOnChain(kKeepOnChain);
            return;
          }
          if (DateTime.now().isAfter(until)) throw StateError(PrepareCoinsWords.notArrived);
          await siteSleep(const Duration(seconds: 10), cancel);
          guard.check();
        }
      },
      short: (asset, atoms) => PrepareCoinsWords.short(word(atoms, asset)),
    );
    return prepareCoins.request(params['coins'], site.clientPubkey, deps, cancel: cancel);
  }

  Future<Object?> _approved(SitePairing site, Future<SiteReview> Function() review, Future<Map<String, dynamic>> Function(String id) go,
      void Function(String id) drop) async {
    final SiteReview r;
    try {
      r = await review();
    } on SiteRefusal catch (e) {
      throw StateError(e.message);
    }
    final ok = await approve(SiteApproval(r.title, r.text, r.rows));
    if (!ok || !WalletRepository.instance.unlocked) {
      drop(r.id);
      throw StateError(SiteLinkWords.rejected);
    }
    try {
      return await go(r.id);
    } on SiteRefusal catch (e) {
      throw StateError(e.message);
    }
  }
}
