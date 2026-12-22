import 'dart:async';

import 'package:flutter/foundation.dart';

import 'close_destinations.dart';
import 'config.dart';
import 'ln_payment_limit.dart';
import 'lsp_client.dart';
import 'lsp_device_auth.dart';
import 'seqln_keys.dart' as keys;
import 'seqln_signer.dart';
import 'wallet_repository.dart';

/// Ambra's Lightning controller — the mobile twin of the web wallet's `seqln.js`
/// module state + `index.html`'s `initLightning`. Under the hosted-SeqLN LSP
/// model (UX-audit §8, Tier 2): WE host the SeqLN node; the phone is a thin,
/// NON-CUSTODIAL client that (a) holds the keys and co-signs the hosted node's
/// commitment updates via the on-device signer ([SeqlnSigner]) over a wss Noise
/// link, and (b) commands the hosted node to take a pure-LN order-book offer via
/// the [LspClient] HTTP API. The device signer never leaves the phone, so the
/// LSP can command routing but can never move the user's channel funds.
///
/// A [ChangeNotifier] singleton (like [WalletRepository] / [NodeConfig]) so the
/// swap UI can show a status indicator and the "Instant (Lightning)" rail appears
/// only while the signer is actually serving. When Lightning is not deployed for
/// the build ([Backend.lnWsUrl] / [Backend.lnHostPubkey] empty), [start] is a
/// no-op and [available] stays false, so the wallet behaves exactly as the
/// on-chain-only build.
/// The asset id standing for NATIVE Bitcoin on the Lightning surfaces. Not a Sequentia asset
/// id: it selects the device's BTC leg, which is provisioned from a different identity than an
/// asset leg, so every Lightning call that takes an asset checks for it first.
const String kLnBtc = 'BTC';

class LightningService extends ChangeNotifier {
  LightningService._() {
    ensureDeviceAuth();
  }

  /// Installs the device-transport resolver before any hosted-node request. Signing a request
  /// that names one of this wallet's nodes needs it, including a status read that happens
  /// before a signer is attached.
  static void ensureDeviceAuth() {
    _bindLspResolver();
  }

  static final LightningService instance = LightningService._();

  SeqlnSigner? _signer; // asset hub signer
  SeqlnSigner? _signerBtc; // BTC hub signer — the pure-LN rail's second leg

  /// Counts [stop]s: a connect begun before one registers nothing after it.
  int _gen = 0;

  /// idle | unconfigured | connecting | handshaking | authenticated | node_id |
  /// ready | closed | error. Tracks the ASSET hub signer (the primary).
  String phase = 'idle';
  String detail = '';
  bool connected = false; // asset hub signer serving
  bool _connectedBtc = false; // BTC hub signer serving
  String? nodeId; // asset hub node id
  String? nodeIdBtc; // BTC hub node id

  bool get _assetConfigured => Backend.lnWsUrl.trim().isNotEmpty && Backend.lnHostPubkey.trim().isNotEmpty;
  bool get _btcConfigured => Backend.lnWsUrlBtc.trim().isNotEmpty && Backend.lnHostPubkeyBtc.trim().isNotEmpty;

  /// Whether Lightning is deployed for this build (the asset hub's wss endpoint + host
  /// key). Without it, no on-device signer can come online.
  bool get configured => _assetConfigured;

  /// The pure-LN cross-chain rail needs BOTH keyless hub signers (asset + BTC) serving so
  /// the device co-signs BOTH legs (non-custodial). Available only when the asset signer
  /// serves AND — when the BTC hub is configured (the public default) — the BTC signer
  /// serves too. Mirrors seqln.js seqlnAvailable (every ENABLED node serving); deliberately
  /// conservative: a missing leg withholds the rail rather than flashing it then failing.
  bool get available => connected && (!_btcConfigured || _connectedBtc);

  /// Whether the BTC hub signer is serving (the pure-LN rail's second, BTC leg).
  bool get btcConnected => _connectedBtc;

  /// Pure-LN happy path: genuinely instant + final (nothing on-chain, zero reorg
  /// risk). The one swap state the DEX 0-conf policy lets us call "final".
  String finalityCopy() =>
      'Instant and final. Pure Lightning: nothing settles on-chain, so there is no Bitcoin-reorg risk.';

  void _set(String p, [String? d]) {
    phase = p;
    detail = d ?? '';
    notifyListeners();
  }

  /// Bring the on-device signer online against the hosted node, so the
  /// "Instant (Lightning)" rail becomes available. Non-fatal and opt-in: if
  /// Lightning is not [configured] the call no-ops (LN stays off and the composer
  /// uses the on-chain rail). Safe to call again — a live signer is kept.
  ///
  /// TODO(device-verify): the real signer connect (Noise_XK over wss to a live
  /// LSP) + a live swap need a device/emulator and a running hosted node. This
  /// wires the flow byte-for-byte; the wss round-trip is device-verified.
  Future<void> start(String mnemonic) async {
    if (!configured) {
      _set('unconfigured', 'Lightning not deployed for this node');
      return;
    }
    // Bring up BOTH shared hub signers (asset + BTC) so the pure-LN cross-chain rail can co-sign both
    // legs on-device (non-custodial). Each connect is independent + non-fatal: a slow/failed BTC leg
    // must not wedge the asset leg (which the sub-asset + Move-to-Lightning flows also use). Mirrors
    // seqln.js initLightning bringing up every enabled node's device signer.
    await Future.wait([
      _startHub('asset', Backend.lnWsUrl.trim(), Backend.lnHostPubkey.trim(), mnemonic),
      if (_btcConfigured) _startHub('btc', Backend.lnWsUrlBtc.trim(), Backend.lnHostPubkeyBtc.trim(), mnemonic),
    ]);
  }

  /// Bring ONE shared hub signer online against its keyless hosted node. The device identity is the
  /// per-node derived pair ([keys.lnDeriveNode]): [LnNodeKeys.transportPrivkey] authenticates the Noise
  /// link, and [LnNodeKeys.signingSeed] — NOT the raw mnemonic — determines the node's LN identity
  /// (node_id + channel keys), so the asset and BTC hubs are DISTINCT nodes and a seed imported into the
  /// web wallet presents the SAME identity (cross-client recovery). Idempotent per node; non-fatal.
  Future<void> _startHub(String node, String wsUrl, String hostPubkeyHex, String mnemonic) async {
    final isBtc = node == 'btc';
    final gen = _gen;
    if (isBtc ? (_signerBtc != null && _connectedBtc) : (_signer != null && connected)) return; // already serving
    if (!isBtc) _set('connecting', 'starting on-device signer');
    SeqlnSigner? made;
    try {
      final id = keys.lnDeriveNode(mnemonic, node);
      final hostPub = _hexBytes(hostPubkeyHex);
      // Harness pinning honours [Backend.lnDeviceKeyOverride] for the asset transport (the legacy
      // single-node hook); every other key is seed-derived.
      final ov = Backend.lnDeviceKeyOverride.trim();
      final transportPriv =
          (!isBtc && RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(ov)) ? _hexBytes(ov) : id.transportPrivkey;
      _rememberTransport(transportPriv, gen: gen);
      final signer = made = (debugSigner ?? SeqlnSigner.fromMnemonic)(id.signingSeed)
        ..setPolicy(Backend.lnPolicy == 'enforce' ? SeqlnPolicy.enforce : SeqlnPolicy.permissive);
      // The daily payment limit, in the reference unit, at each asset's rate.
      await LnPaymentLimit.instance
          .applyTo(signer, isBtc ? const [LnPaymentLimit.kBtcKey] : SeqAssets.resolvedIds);
      if (gen != _gen) return; // stopped meanwhile
      signer.onStatus = (st) {
        if (gen != _gen) return;
        if (isBtc) {
          nodeIdBtc = st.nodeId ?? nodeIdBtc;
          if (st.state == 'closed' || st.state == 'error') {
            _connectedBtc = false;
            _signerBtc = null; // null the dead signer so a later start() rebuilds it
          }
          notifyListeners();
        } else {
          nodeId = st.nodeId ?? nodeId;
          if (st.state == 'closed' || st.state == 'error') connected = false;
          _set(st.state, st.detail);
        }
      };
      if (isBtc) {
        _signerBtc = signer;
      } else {
        _signer = signer;
      }
      await signer.connect(wsUrl: wsUrl, hostStaticPubkey: hostPub, deviceStaticPrivkey: transportPriv);
      if (gen != _gen) return await _drop(signer);
      final nid = await signer.whenNodeId(timeout: const Duration(seconds: 30));
      if (gen != _gen) return await _drop(signer);
      if (isBtc) {
        nodeIdBtc = nid;
        _connectedBtc = true;
        notifyListeners();
      } else {
        nodeId = nid;
        connected = true;
        _set('ready', 'signer serving');
      }
    } catch (e) {
      // Stopped meanwhile: the signers and the phase are no longer this attempt's to set.
      if (gen != _gen) {
        if (made != null) await _drop(made);
        return;
      }
      if (isBtc) {
        _signerBtc = null;
        _connectedBtc = false;
        notifyListeners();
      } else {
        _signer = null;
        connected = false;
        _set('error', e.toString().replaceFirst('Exception: ', ''));
      }
    }
  }

  /// Tear the signer link down (e.g. on wallet lock / removal). Connects still under way are
  /// invalidated at once: they register nothing and detach what they made.
  Future<void> stop() async {
    _gen++;
    // The device transport keys that sign hosted-node requests go with the signer. A connect
    // begun meanwhile keeps its own, and registers them only if it is still this generation.
    LspDeviceAuth.forget();
    // Everything is let go before the first await, so a connect begun meanwhile keeps its own.
    final signers = [_signer, _signerBtc, for (final n in _own.values) n.signer].nonNulls.toList();
    _signer = null;
    _signerBtc = null;
    connected = false;
    _connectedBtc = false;
    for (final n in _own.values) {
      n.signer = null;
      n.connected = false;
    }
    _own.clear();
    _set('idle');
    await Future.wait(signers.map(_drop));
  }

  /// Disconnects [signer], never throwing and never waiting on it for long.
  Future<void> _drop(SeqlnSigner signer) async {
    try {
      await signer.disconnect().timeout(const Duration(seconds: 5));
    } catch (_) {}
  }

  // -- LSP HTTP delegates (available even before the signer serves, for status) --

  /// Hosted-node status. Pass [nodes] — this device's OWN provisioned-node keys (from
  /// seqln_keys.dart) — so `/status` also reports THIS device's per-asset channels across restarts.
  Future<LspStatus> getStatus({List<String>? nodes}) => LspClient.getStatus(nodes: nodes);

  /// Take a pure-LN offer. SELF-CUSTODY (mirror the web reviewLn): [nodeKey]/[counterNodeKey] name the
  /// user's OWN per-asset nodes so the LSP drives the swap on THEM (the device co-signs), [quoteAsset]
  /// carries the real counter asset for a same-chain asset↔asset swap, [offerId]/[makerPubkey] PIN
  /// the exact reviewed offer, and [takeAtoms] carries the SLICE (integer base-asset atoms; null =
  /// lift the whole offer). All optional, so the plain asset↔BTC call is unchanged.
  Future<LspSwapResult> swap({
    required String side,
    required String asset,
    required num amount,
    String? nodeKey,
    String? counterNodeKey,
    String? quoteAsset,
    String? offerId,
    String? makerPubkey,
    BigInt? takeAtoms,
  }) =>
      LspClient.swap(
        side: side,
        asset: asset,
        amount: amount,
        nodeKey: nodeKey,
        counterNodeKey: counterNodeKey,
        quoteAsset: quoteAsset,
        offerId: offerId,
        makerPubkey: makerPubkey,
        takeAtoms: takeAtoms,
      );

  /// The pure-LN order book for (base [asset], [quoteAsset]) — a best-effort pre-check so the composer
  /// pins the reviewed offer and never enables-then-fails. Empty when the LSP is unreachable / predates
  /// `/lnbook`. Mirrors the web wallet's `L.lnBook`.
  Future<LnBook> lnBook(String asset, {String? quoteAsset}) => LspClient.lnBook(asset, quoteAsset: quoteAsset);

  // -- sub-asset swap rail delegates (asset over Lightning <-> BTC on-chain HTLC) ---------------
  // Thin pass-throughs to the [LspClient] sub-asset methods, plus [assetNodeKey] which brings the
  // user's OWN hosted asset node online (provision + device signer) and returns its LSP node_key —
  // the twin of the web wallet's `L.assetNodeKey`. The sub-asset SELL/BUY services drive the flow.

  Future<SubassetBook> subassetBook(String asset, {String? quote}) =>
      LspClient.subassetBook(asset, quote: quote);

  Future<HodlInvoiceStatus> invoiceStatus({required String nodeKey, required String paymentHash}) =>
      LspClient.invoiceStatus(nodeKey: nodeKey, paymentHash: paymentHash);

  Future<SwapJob> jobStatus(String pollPathOrId) => LspClient.jobStatus(pollPathOrId);

  Future<SubSwapResult> swapSub({
    required String side,
    required String asset,
    required String nodeKey,
    num? amount,
    bool hodl = false,
    String? paymentHash,
    BigInt? assetAmount,
    required String payRail,
    required String recvRail,
    Map<String, dynamic>? btcHtlc,
    String? btcClaimPub,
    String? offerId,
    String? makerPubkey,
    String? swapNonce,
    String? quoteAsset,
  }) =>
      LspClient.swapSub(
        side: side,
        asset: asset,
        nodeKey: nodeKey,
        amount: amount,
        hodl: hodl,
        paymentHash: paymentHash,
        assetAmount: assetAmount,
        payRail: payRail,
        recvRail: recvRail,
        btcHtlc: btcHtlc,
        btcClaimPub: btcClaimPub,
        offerId: offerId,
        makerPubkey: makerPubkey,
        swapNonce: swapNonce,
        quoteAsset: quoteAsset,
      );

  /// Bring the user's OWN hosted [asset] node online (provision + device signer) and return its LSP
  /// node_key — the node that pays / receives / settles the asset leg over Lightning. Mirrors the web
  /// wallet's `assetNodeKey`. Falls back to the deterministic [ownNodeKey] if the connect returns no
  /// key. Throws a clean message when Lightning is dormant (via [connectNode], fail-closed).
  Future<String> assetNodeKey(String asset) async {
    final m = await WalletRepository.instance.readMnemonic();
    if (m == null) throw Exception('Your wallet is locked; unlock it and try again.');
    final key = await connectNode(m, asset: asset);
    return key.isNotEmpty ? key : ownNodeKey(m, asset: asset);
  }

  /// Bring the user's OWN hosted BTC node online (provision + device signer) and return its LSP node_key —
  /// the node that pays / receives Bitcoin over Lightning (the submarine taker's BTC leg + the asset↔BTC
  /// pure-LN counter leg). Mirrors the web wallet's `btcNodeKey`. Falls back to the deterministic
  /// [ownNodeKey] if the connect returns no key.
  Future<String> btcNodeKey() async {
    final m = await WalletRepository.instance.readMnemonic();
    if (m == null) throw Exception('Your wallet is locked; unlock it and try again.');
    final key = await connectNode(m, chain: 'btc');
    return key.isNotEmpty ? key : ownNodeKey(m, chain: 'btc');
  }

  // -- per-asset OWN-node signers: general Lightning pay / receive + Move-to-Lightning ----------
  // The shared [start]/[_signer] above serves the DEMO node. General pay/receive and the Balance
  // channel flows act on the user's OWN, per-asset (or per-BTC) hosted node, each with its own
  // device signer. This registry keeps those signers keyed by LSP node_key so repeat calls
  // re-attach idempotently. Dart orchestration over the signer FFIs (the twin of seqln.js's
  // provisionAndConnect + the provNodes map).

  final Map<String, _OwnNode> _own = {};

  /// The connect under way for a node, completed (never with an error) when it ends.
  final Map<String, Future<void>> _connecting = {};

  /// How a test makes an own node's signer, in place of the native one.
  @visibleForTesting
  SeqlnSigner Function(String signingSeed)? debugSigner;

  /// How long a test lets a node take to become ready, in place of [LspClient.waitNodeReady]'s own.
  @visibleForTesting
  Duration? debugReadyTimeout;

  /// The registry key for this device's OWN hosted node for [asset] (or the BTC node when
  /// [chain] == 'btc'), reconstructable purely from the mnemonic. Used to thread `?nodes=` into
  /// [getStatus] and to name the node in deposit/open/close.
  String ownNodeKey(String mnemonic, {String chain = 'seq', String? asset}) =>
      chain == 'btc' ? keys.ownNodeKeyForBtc(mnemonic) : keys.ownNodeKeyForAsset(mnemonic, asset!);

  /// True once the OWN-node signer for [nodeKey] is connected (so its node can pay/receive/close).
  bool ownConnected(String nodeKey) => _own[nodeKey]?.connected == true;

  /// Provision (or re-attach) the user's OWN hosted node for [asset] (Sequentia) or the BTC node
  /// ([chain] == 'btc'), and bring its on-device signer online over the node's Noise responder.
  /// Idempotent per node_key: a live signer is reused. Returns the LSP registry node_key. Throws a
  /// clean message when Lightning is not [configured] (dormant) or the signer cannot come online.
  /// Mirrors seqln.js provisionAndConnect.
  Future<String> connectNode(String mnemonic, {String chain = 'seq', String? asset, void Function()? checkWallet}) async {
    final gen = _gen;
    // Asked after every await: the wallet first, so an exchanged one is said as that.
    void check() {
      checkWallet?.call();
      if (gen != _gen) throw Exception('Lightning was stopped; try again.');
    }

    check();
    if (!configured) throw Exception('Lightning is not enabled on this node.');
    final btc = chain == 'btc';
    if (!btc && (asset == null || asset.isEmpty)) throw Exception('connectNode: an asset id is required.');
    final id = btc ? keys.lnDeriveNode(mnemonic, 'btc') : keys.lnDeriveAsset(mnemonic, asset!);
    final devicePub = keys.deviceTransportPubkey(id.transportPrivkey);
    // The provision request is signed with this key, as every later request to the node is.
    _rememberTransport(id.transportPrivkey, gen: gen);
    final label = btc ? 'BTC' : SeqAssets.labelFor(asset!).ticker;
    final node = await LspClient.provisionNode(
      deviceTransportPubkey: devicePub,
      asset: btc ? null : asset,
      chain: btc ? 'btc' : 'seq',
      label: label,
    );
    check();
    final nodeKey = node.key.isNotEmpty
        ? node.key
        : (btc ? keys.ownNodeKeyForBtc(mnemonic) : keys.ownNodeKeyForAsset(mnemonic, asset!));
    _rememberTransport(id.transportPrivkey, nodeKey: nodeKey, gen: gen);
    // One attempt per node at a time: a second caller waits for the one under way, then takes its
    // signer, or makes its own attempt if that one failed. A failure is never shared, so one
    // caller's [checkWallet] refusal is not another's.
    while (_connecting[nodeKey] != null) {
      await _connecting[nodeKey];
      check();
    }
    if (_own[nodeKey]?.connected == true) return nodeKey; // already serving
    final done = Completer<void>();
    _connecting[nodeKey] = done.future;
    try {
      await _attachOwn(nodeKey, node, id, btc: btc, asset: asset, label: label, check: check);
    } finally {
      _connecting.remove(nodeKey);
      done.complete();
    }
    return nodeKey;
  }

  /// Brings [nodeKey]'s device signer online, then waits for the node. The signer comes first: a
  /// freshly provisioned keyless node does not finish starting until its signer is attached
  /// (seqln.js provisionAndConnect).
  Future<void> _attachOwn(String nodeKey, ProvisionedNode node, keys.LnNodeKeys id,
      {required bool btc, required String? asset, required String label, required void Function() check}) async {
    final wsPath = node.publicWsPath;
    final hostPub = node.hostPubkey;
    if (wsPath == null || wsPath.isEmpty || hostPub == null || hostPub.isEmpty) {
      throw Exception('Your Lightning node is still preparing; try again in a moment.');
    }
    final wsUrl = _wsBaseFor() + wsPath;
    // The node's LN identity comes from the per-node DERIVED signing seed (id.signingSeed), NOT the raw
    // mnemonic — so each own node has a distinct node_id and a seed imported into the web wallet presents
    // the same identity (cross-client recovery).
    final signer = (debugSigner ?? SeqlnSigner.fromMnemonic)(id.signingSeed)
      ..setPolicy(Backend.lnPolicy == 'enforce' ? SeqlnPolicy.enforce : SeqlnPolicy.permissive);
    // The daily payment limit, in the reference unit, at this node's asset's rate.
    await LnPaymentLimit.instance.applyTo(signer, [btc ? LnPaymentLimit.kBtcKey : asset!]);
    check();
    // The wallet's own close destinations this node may already be closing to: the device keeps
    // none across a start.
    final destinations = await CloseDestinations.forNode(nodeKey);
    check();
    for (final hex in destinations) {
      try {
        signer.approveCloseDestination(_hexBytes(hex));
      } catch (_) {}
    }
    Exception offline(Object e) => Exception(
        'Could not bring your device signer online for your $label Lightning node: ${e.toString().replaceFirst('Exception: ', '')}');
    final own = _own[nodeKey] = _OwnNode();
    signer.onStatus = (st) {
      own.nodeId = st.nodeId ?? own.nodeId;
      if (st.state == 'closed' || st.state == 'error') {
        own.connected = false;
        own.signer = null; // null the dead signer so a later reconnect rebuilds (mirrors seqln.js)
      }
    };
    own.signer = signer;
    try {
      try {
        await signer.connect(
          wsUrl: wsUrl,
          hostStaticPubkey: _hexBytes(hostPub),
          deviceStaticPrivkey: id.transportPrivkey,
        );
      } catch (e) {
        check();
        throw offline(e);
      }
      check();
      try {
        own.nodeId = await signer.whenNodeId(timeout: const Duration(seconds: 30));
      } catch (e) {
        check();
        throw offline(e);
      }
      check();
      // A freshly provisioned node boots + rescans before its RPC answers; wait (bounded) so the
      // first use after connect never hits a "node not ready" error. [check] is asked at every
      // poll, so a wallet exchanged meanwhile ends the wait. A node that never gets ready fails
      // the connect, so no later caller takes it for a serving one.
      await LspClient.waitNodeReady(nodeKey,
          onProgress: check, timeout: debugReadyTimeout ?? const Duration(minutes: 3));
      check();
      // The link dropped while the node was starting.
      if (!identical(_own[nodeKey], own) || own.signer == null) throw offline('the link closed');
      own.connected = true;
      notifyListeners();
    } catch (_) {
      own.signer = null;
      own.connected = false;
      if (identical(_own[nodeKey], own)) _own.remove(nodeKey);
      await _drop(signer);
      rethrow;
    }
  }

  /// Let the OWN node [nodeKey]'s next cooperative close pay this side's balance to [scriptHex], a
  /// script of this wallet's own address, and remember it for the next start of that signer.
  /// Throws when the node's signer is not running ([connectNode] first).
  Future<void> approveCloseDestination(String nodeKey, String scriptHex) async {
    final signer = _own[nodeKey]?.signer;
    if (signer == null) throw Exception('Your device signer for that Lightning node is not running.');
    signer.approveCloseDestination(_hexBytes(scriptHex));
    await CloseDestinations.add(nodeKey, scriptHex);
  }

  /// Create a plain bolt11 to RECEIVE [amount] atoms of [asset] into the user's OWN hosted node.
  /// Brings the node + signer online first (the node signs the invoice), then ensures best-effort
  /// JIT inbound liquidity. Throws a clean message when Lightning is dormant.
  Future<NodeInvoice> createInvoice({required String asset, required num amount, String? description}) async {
    final m = await WalletRepository.instance.readMnemonic();
    if (m == null) throw Exception('Your wallet is locked; unlock it and try again.');
    final btc = asset == kLnBtc;
    final nodeKey = btc ? await connectNode(m, chain: 'btc') : await connectNode(m, asset: asset);
    // JIT inbound liquidity is a Sequentia-asset endpoint — POST /channel/inbound answers
    // "asset must be a Sequentia asset id" — so the BTC leg takes the channel it already has.
    // For an asset it is best-effort AND the step most likely to stall, because the LSP can be
    // opening a channel on-chain behind it: give it a deadline rather than the whole wait.
    if (!btc) {
      try {
        await LspClient.channelInbound(nodeKey: nodeKey, asset: asset, amount: amount)
            .timeout(const Duration(seconds: 20));
      } catch (_) {/* a funded channel may already have inbound room; the invoice is worth having */}
    }
    return LspClient.nodeReceive(nodeKey: nodeKey, amount: amount, description: description);
  }

  /// Pay [bolt11] from the user's OWN hosted [asset] node (the device co-signs each HTLC). [asset]
  /// selects which node pays, mirroring the web wallet's pay-from-asset dropdown. Throws a clean
  /// message when Lightning is dormant.
  Future<NodePayResult> payInvoice({required String bolt11, required String asset, void Function()? checkWallet}) async {
    checkWallet?.call();
    final m = await WalletRepository.instance.readMnemonic();
    checkWallet?.call();
    if (m == null) throw Exception('Your wallet is locked; unlock it and try again.');
    final nodeKey =
        asset == kLnBtc ? await connectNode(m, chain: 'btc', checkWallet: checkWallet) : await connectNode(m, asset: asset, checkWallet: checkWallet);
    checkWallet?.call();
    try {
      return await LspClient.nodePay(nodeKey: nodeKey, bolt11: bolt11);
    } catch (e) {
      // A payment over the device's daily limit is refused in plain words.
      throw LnPaymentLimit.explain(e);
    }
  }

  /// Gives every running signer the payment limit again (after it is changed in developer mode).
  Future<void> reapplyPaymentLimit() async {
    final s = _signer, b = _signerBtc;
    if (s != null) await LnPaymentLimit.instance.applyTo(s, SeqAssets.resolvedIds);
    if (b != null) await LnPaymentLimit.instance.applyTo(b, const [LnPaymentLimit.kBtcKey]);
    for (final e in _own.entries) {
      final sig = e.value.signer;
      if (sig != null) await LnPaymentLimit.instance.applyTo(sig, [...SeqAssets.resolvedIds, LnPaymentLimit.kBtcKey]);
    }
  }

  /// The wss base for a provisioned node's Noise responder: the active node origin, scheme-swapped
  /// http->ws / https->wss (the per-node `public_ws_path` is appended). Mirrors seqln.js provWsUrl.
  String _wsBaseFor() => Backend.origin.replaceFirst(RegExp(r'^http'), 'ws');

  /// Remembers [priv] for request signing when this connect is still current and the wallet is open.
  void _rememberTransport(List<int> priv, {String? nodeKey, required int gen}) {
    if (gen != _gen) return;
    try {
      LspDeviceAuth.register(priv, nodeKey: nodeKey);
    } catch (_) {}
  }

  static List<int> _hexBytes(String hex) {
    final s = hex.startsWith('0x') ? hex.substring(2) : hex;
    if (s.length.isOdd) throw const FormatException('odd-length hex');
    final out = Uint8List(s.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(s.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }
}

/// One entry in the OWN-node signer registry (a per-asset or per-BTC hosted node the user provisioned
/// and whose device signer this wallet serves). The twin of seqln.js's `provNodes` map value.
class _OwnNode {
  SeqlnSigner? signer;
  bool connected = false;
  String? nodeId;
}

String _transportHex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

/// The transport private key of [nodeKey] for the wallet that is open, or null when this wallet
/// does not hold it: the wallet is locked, the node is another device's, or there is no phrase.
Future<String?> _lspTransportPrivFor(String nodeKey) async {
  final repo = WalletRepository.instance;
  if (repo.lockEnabled && !repo.unlocked) return null;
  final ov = Backend.lnDeviceKeyOverride.trim();
  if (RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(ov)) {
    try {
      if (deviceOfNodeKey(nodeKey) == devicePubkeyOf(ov)) return ov.toLowerCase();
    } catch (_) {}
  }
  final String? phrase;
  try {
    phrase = (await repo.readMnemonic())?.trim();
  } catch (_) {
    return null;
  }
  if (phrase == null || phrase.isEmpty) return null;
  try {
    final k = nodeKey.toLowerCase();
    if (RegExp(r'^btc:0[23][0-9a-f]{64}$').hasMatch(k)) {
      return _transportHex(keys.lnDeriveNode(phrase, 'btc').transportPrivkey);
    }
    final seq = RegExp(r'^seq:([0-9a-f]{64}):0[23][0-9a-f]{64}$').firstMatch(k);
    if (seq != null) return _transportHex(keys.lnDeriveAsset(phrase, seq.group(1)!).transportPrivkey);
    if (RegExp(r'^[0-9a-f]{64}$').hasMatch(k)) return _transportHex(keys.lnDeriveAsset(phrase, k).transportPrivkey);
  } catch (_) {}
  return null;
}

void _bindLspResolver() {
  LspDeviceAuth.resolver = _lspTransportPrivFor;
  LspDeviceAuth.open = () {
    final repo = WalletRepository.instance;
    return !repo.lockEnabled || repo.unlocked;
  };
}
