/// A paired site's own transactions (a lending site, Pignus): `signPset` behind an approval read
/// from the transaction's bytes, and the reads and the broadcast around it. The extension's
/// `doc/PROVIDER.md` (`signPset`, `getUtxos`, `broadcast`) and the web wallet's page channel
/// (`wallet-api.js`, `PSET_METHODS`), with their words.
///
/// What the approval shows is what is signed. ambra_core's `site_pset_scope` reads the PSET with the
/// kit's `Wollet::signing_scope`: from the transaction the signer will sign and the wallet's own
/// records, every key origin a site wrote taken off first. `site_sign_pset` reads it again and signs
/// nothing unless it gives the digest the approval showed. The rows are [approvalLines]: what the
/// wallet sends, what it receives, and the fee. Nothing is ever signed blind: a PSET the kit refuses
/// is refused to the site before any approval, in [refusalWords].
///
/// The wallet must stay the one that read the PSET: it is checked unlocked, the same phrase and the
/// same wallet generation ([walletGeneration]) before the approval, after it, right before the
/// signature and before the signed PSET goes back (the rule `signMessage` keeps, #221). A site
/// forgotten or disconnected meanwhile gets nothing.
library;

import 'pset_scope.dart';
import 'site_link.dart';

/// The words of a site's transaction on this phone (the web wallet's `PSET_WORDS`).
class SitePsetWords {
  static String title(String name) => 'Sign a transaction for $name?';
  static String text(String name) =>
      '$name built this transaction. This is what your signature commits you to; approve it only if it is what you asked for there.';
  static const askedBy = 'Asked by';
  static String askedByOf(String name, String? url) => url == null ? name : '$name, which says it is $url';
  static const locked = 'the wallet is locked';
  static const changed = 'the wallet changed; request a new approval';
  static const gone = 'the site that asked is gone';
  static const psetRequired = 'pset is required';
  static const tooLarge = 'pset is too large for this wallet to read, so it signs nothing';
  static const notRead = 'this wallet could not read its coins just now, so it signs nothing; try again in a moment';
  static const notSigned = 'this wallet could not sign that transaction just now; nothing was signed';
  static const assetId = 'asset must be a 64-hex asset id';

  static List<String> all() => [title('Pignus'), text('Pignus'), askedBy, askedByOf('Pignus', 'https://example.com/lending/')];
}

/// The longest PSET a site may hand over, in base64 characters (ambra_core's `SITE_PSET_MAX`).
const kSitePsetMax = 1000000;

final _hex64 = RegExp(r'^[0-9a-f]{64}$');

/// `getUtxos({ asset? })`: the asset a site filters on, lower case, or null for every asset. Anything
/// but a 64-hex asset id is refused.
String? siteUtxoAsset(Object? asset) {
  if (asset == null || asset == '') return null;
  if (asset is! String || !_hex64.hasMatch(asset.toLowerCase())) throw StateError(SitePsetWords.assetId);
  return asset.toLowerCase();
}

/// What `broadcast({ pset?, hex?, chain? })` sends: a signed PSET or a raw transaction on Sequentia,
/// or a raw transaction on Bitcoin (`chain: 'bitcoin'`).
typedef SiteBroadcast = ({String? pset, String? hex, bool bitcoin});

/// Reads `broadcast`'s params strictly.
SiteBroadcast siteBroadcastParams(Map<String, dynamic> params) {
  final chain = params['chain'];
  if (chain != null && chain != 'sequentia' && chain != 'bitcoin') throw StateError('chain must be sequentia or bitcoin');
  final pset = params['pset'] is String && (params['pset'] as String).trim().isNotEmpty ? (params['pset'] as String).trim() : null;
  final hex = params['hex'] is String && (params['hex'] as String).trim().isNotEmpty ? (params['hex'] as String).trim() : null;
  if (pset == null && hex == null) throw StateError('pset or hex is required');
  if (pset != null && hex != null) throw StateError('give pset or hex, not both');
  if (hex != null && (hex.length > 2 * kSitePsetMax || hex.length.isOdd || !RegExp(r'^[0-9a-fA-F]+$').hasMatch(hex))) {
    throw StateError('hex must be a transaction in hex');
  }
  if (pset != null && pset.length > kSitePsetMax) throw StateError(SitePsetWords.tooLarge);
  if (chain == 'bitcoin' && hex == null) throw StateError('a Bitcoin transaction is sent as hex');
  return (pset: pset, hex: hex, bitcoin: chain == 'bitcoin');
}

/// `signPset`, its native parts given, so it is tested without them.
class SitePset {
  SitePset({
    required this.isUnlocked,
    required this.mnemonic,
    required this.generation,
    required this.paired,
    required this.scope,
    required this.sign,
    required this.approve,
    required this.amount,
    this.ticker,
    this.cancel,
    this.current,
  });

  /// Whether the wallet is unlocked now (`WalletRepository.unlocked`).
  final bool Function() isUnlocked;

  /// The open wallet's phrase, read now.
  final Future<String?> Function() mnemonic;

  /// The open wallet's generation ([walletGeneration]).
  final int Function() generation;

  /// Whether the site that asked is still paired.
  final bool Function() paired;

  /// The kit's reading of the PSET against this wallet (`site_pset_scope`, decoded).
  final Future<Map<String, dynamic>> Function(String mnemonic, String pset, List<String> allow) scope;

  /// The kit's signature of what was shown (`site_sign_pset`, decoded).
  final Future<Map<String, dynamic>> Function(String mnemonic, String pset, List<String> allow, String digest) sign;

  /// Shows the approval; true when its owner approved.
  final Future<bool> Function(SiteApproval) approve;

  /// An amount in the wallet's own words: "1.5 GOLD".
  final String Function(String atoms, String asset) amount;

  /// The asset's name in the wallet's record, or null when it has none.
  final String? Function(String asset)? ticker;

  /// Ends the request early (the wallet locked or switched, the site gone): its approval is withdrawn.
  final SiteCancel? cancel;

  /// Whether the session the request arrived in is still the current one ([SiteSession.current]):
  /// a lock and an unlock meanwhile, or the link restarted, end it even when the wallet is open again.
  final bool Function()? current;

  /// Answers `{ pset }`: the site's PSET signed for this wallet's coins as the approval showed them,
  /// with no key origin on it, neither finalized nor broadcast. [name] is the site's name, [url] what
  /// it says it is.
  Future<Map<String, String>> request(String name, String? url, Map<String, dynamic> params) async {
    final raw = params['pset'];
    if (raw is! String || raw.trim().isEmpty) throw StateError(SitePsetWords.psetRequired);
    final pset = raw.trim();
    if (pset.length > kSitePsetMax) throw StateError(SitePsetWords.tooLarge);
    final allow = allowList(params['allowSighash']);

    void requireUnlocked() {
      if (!isUnlocked()) throw StateError(SitePsetWords.locked);
    }

    void requireSession() {
      if (!(current?.call() ?? true)) throw StateError(SitePsetWords.changed);
    }

    requireUnlocked();
    if (!paired()) throw StateError(SitePsetWords.gone);
    requireSession();
    final gen = generation();
    final phrase = await mnemonic();
    if (phrase == null || phrase.isEmpty) throw StateError(SitePsetWords.locked);
    requireUnlocked();
    requireSession();

    // The same wallet, unlocked, the site still paired: checked last with no wait after it, so what
    // follows a check runs on the wallet that read the PSET.
    Future<void> same() async {
      requireUnlocked();
      if (!paired()) throw StateError(SitePsetWords.gone);
      if (generation() != gen || await mnemonic() != phrase) {
        requireUnlocked();
        throw StateError(SitePsetWords.changed);
      }
      requireUnlocked();
      if (generation() != gen) throw StateError(SitePsetWords.changed);
      if (!paired()) throw StateError(SitePsetWords.gone);
      requireSession();
      // Ended for a reason none of the above names (the link stopped): nothing more is done.
      if (cancel?.aborted ?? false) throw StateError(SitePsetWords.gone);
    }

    final Map<String, dynamic> read;
    try {
      read = await scope(phrase, pset, allow);
    } catch (_) {
      await same();
      throw StateError(SitePsetWords.notRead);
    }
    final refusal = read['refusal'];
    if (refusal != null) throw StateError(refusalWords(refusal));
    final digest = read['digest'];
    if (digest is! String || digest.isEmpty || read['signed'] is! List || (read['signed'] as List).isEmpty) {
      throw StateError(kPsetUnreadable);
    }
    await same();

    // The rows are the kit's reading: what the wallet sends, what it receives, the fee.
    final byScript = <String, String>{
      for (final o in (read['outputs'] as List?) ?? const [])
        if (o is Map && o['script'] is String && o['address'] is String) o['script'] as String: o['address'] as String,
    };
    final rows = [
      ...approvalLines(read, amount: amount, address: (s) => byScript[s], ticker: ticker),
      (SitePsetWords.askedBy, SitePsetWords.askedByOf(name, url)),
    ];
    final ok = await approve(SiteApproval(SitePsetWords.title(name), SitePsetWords.text(name), rows, withdrawn: cancel));
    requireUnlocked();
    if (!paired()) throw StateError(SitePsetWords.gone);
    // Withdrawn (locked, another wallet, the site gone): said as what happened, never as a decline.
    if (cancel?.aborted ?? false) await same();
    if (!ok) throw StateError(SiteLinkWords.rejected);
    await same();

    // Right before the signature: [same] ends on the checks, and the signature is asked at once.
    final Map<String, dynamic> out;
    try {
      out = await sign(phrase, pset, allow, digest);
    } catch (_) {
      throw StateError(SitePsetWords.notSigned);
    }
    // Locked, switched or gone while it signed: the signature is not handed over.
    await same();
    if (out['refusal'] != null) throw StateError(refusalWords(out['refusal']));
    final signed = out['pset'];
    if (signed is! String || signed.isEmpty) throw StateError(refusalWords(const {'code': 'not-all-signed'}));
    return {'pset': signed};
  }
}

/// `getAddress`, `getUtxos` and `broadcast`, their native parts given, so they are tested without
/// them. Each is bound to the session its request arrived in ([SiteSession]): [check] runs before
/// the phrase is read and after every wait, so what was read for one wallet, or before a lock, is
/// never answered for another, and nothing is broadcast once the session has ended. The link sends
/// nothing for a session that has ended either.
class SiteReads {
  SiteReads({required this.check, required this.mnemonic, required this.address, required this.utxos, required this.broadcast});

  /// Throws the words for why [session] is no longer the one its request arrived in (the wallet
  /// locked, another opened, the site gone, the link restarted); returns while it is.
  final void Function(SiteSession session) check;

  /// The open wallet's phrase, read now (null or empty while there is none).
  final Future<String?> Function() mnemonic;

  /// The wallet's address (index 0), confidential or not.
  final Future<({String address, int index})> Function(String mnemonic, bool confidential) address;

  /// The wallet's coins on the chain in the clear, each as `getUtxos` answers it (its `asset` among
  /// its keys).
  final Future<List<Map<String, Object?>>> Function(String mnemonic) utxos;

  /// Sends a signed transaction and answers its txid; throws the network's own words when it is
  /// refused.
  final Future<String> Function(String mnemonic, SiteBroadcast b) broadcast;

  Future<String> _phrase(SiteSession session) async {
    check(session);
    final m = await mnemonic();
    check(session);
    if (m == null || m.isEmpty) throw StateError(SitePsetWords.locked);
    return m;
  }

  /// `getAddress({ confidential? })`.
  Future<Map<String, Object>> getAddress(SiteSession session, Map<String, dynamic> params) async {
    final m = await _phrase(session);
    final a = await address(m, params['confidential'] == true);
    check(session);
    return {'address': a.address, 'index': a.index};
  }

  /// `getUtxos({ asset? })`: a silent read. A site composes its transaction from these and sends it
  /// back through signPset, where its owner approves the actual spend.
  Future<Map<String, Object>> getUtxos(SiteSession session, Map<String, dynamic> params) async {
    final asset = siteUtxoAsset(params['asset']);
    final m = await _phrase(session);
    final all = await utxos(m);
    check(session);
    return {
      'utxos': [for (final u in all) if (asset == null || u['asset'] == asset) u],
    };
  }

  /// `broadcast({ pset?, hex?, chain? })`: relays a transaction already signed (signing was the
  /// approved step). The session is checked last right before it is sent, with no wait between.
  /// Once sent, its txid is the answer whatever ends after: never an error that would say it was not
  /// sent.
  Future<Map<String, Object>> send(SiteSession session, Map<String, dynamic> params) async {
    final b = siteBroadcastParams(params);
    final m = await _phrase(session);
    check(session);
    return {'txid': await broadcast(m, b)};
  }
}
