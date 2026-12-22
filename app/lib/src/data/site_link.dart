/// Sites paired with this wallet by a `nostrconnect://` code, and the requests they send.
///
/// The extension's `doc/PAIRING.md` is the wire: a site (SeqDEX) shows
/// `nostrconnect://<its key>?relay=wss://…&secret=…&name=…&url=…&protocol=sequentia-provider-1`
/// as a QR code or a link. The owner approves the pairing here; the wallet makes a key pair of
/// its own for that pairing and answers on every relay the code names with one kind-24133 event
/// carrying the secret. From then on the site sends `{id, method, params}` and the wallet answers
/// `{id, result}` or `{id, error}`, each a kind-24133 event, NIP-44 v2 encrypted, signed by its
/// sender (the crypto is `ambra_core`'s `nostr.rs`). The methods are the provider protocol's
/// (the extension's `doc/PROVIDER.md`): the account, the balances, the mode and the site's
/// orders ([SiteOrders]), a message signed ([SiteMessage]), and for a site that builds its own
/// transactions (Pignus) the network, the coins in the clear, a transaction it composed signed
/// behind an approval read from its bytes ([SitePset]), its broadcast, and coins moved onto the
/// chain for it ([SitePrepareCoins]). Every order and transaction is shown on this phone first,
/// and nothing is signed until its owner approves it.
///
/// The link runs while the app is open: a site's request reaches the phone while Ambra is in the
/// foreground, and a request sent while it is closed goes unanswered (the site says so).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'user_trade.dart' show forbiddenIn;

/// The protocol a pairing code must name: the provider protocol's methods, not NIP-46's.
const kSiteProtocol = 'sequentia-provider-1';

/// The event kind every message travels in.
const kConnectKind = 24133;

/// How far a request's time may be from this phone's clock, and how long an approval waits.
const kSiteWindow = Duration(minutes: 5);

const kSiteMethods = ['getCapabilities', 'getWalletMode', 'connect', 'getAccounts', 'getBalances', 'placeOrder', 'getOrders', 'cancelOrder', 'signMessage',
    ...kSitePsetMethods];

/// What a site that builds its own transactions (a lending site: Pignus) may also ask: the network,
/// the address and the coins on the chain in the clear, a transaction it composed signed behind this
/// phone's approval, its broadcast, and coins moved onto the chain for such a transaction (the
/// extension's `doc/PROVIDER.md`; the web wallet's `PSET_METHODS`).
const kSitePsetMethods = ['getNetwork', 'getAddress', 'getUtxos', 'signPset', 'broadcast', 'prepareCoins'];

/// `pset-site-built`: signPset adds this wallet's key origins itself, so a PSET a site composed with
/// only the coins it spends can be signed; `pset-sighash`: signPset takes `allowSighash` and signs a
/// declared single or anyonecanpay type, showing only what the signature covers; `prepare-coins`:
/// prepareCoins is served.
const kSiteFeatures = ['sign-message', 'pset-site-built', 'pset-sighash', 'prepare-coins'];

/// The words of the pairing screens and sheets (the web wallet's docs/DEFAULT_MODE.md: none of
/// its forbidden words).
class SiteLinkWords {
  static const entry = 'Connect to a site';
  static const entryLine =
      'Trade, borrow or lend on a site such as SeqDEX or Pignus from this wallet. Everything a site asks is shown here for you to approve.';
  static const scan = 'Scan the site\'s code';
  static const paste = 'Paste the site\'s link';
  static const pasteHint = 'nostrconnect://…';
  static const pasteGo = 'Continue';
  static String pairTitle(String name) => 'Connect to $name?';
  static const pairText =
      'The site will see your address, balances and coins, and can ask you to trade or to sign a transaction it built. Each is shown here first, and nothing moves until you approve it.';
  static const site = 'Site';
  static const saysItIs = 'Says it is';
  static const check = 'Check this address against the page in front of you: any page can show any address in its code.';

  /// A self-declared address. The wallet does not check it against the site.
  static const claimedUnverified = 'Claimed, not verified';

  /// The address a site wrote, for a list or a sheet. [noAddress] when it gave none.
  static String addressShown(String? url) =>
      (url == null || url.isEmpty) ? noAddress : '$url ($claimedUnverified)';

  /// How an approval names a site. The address is only what the site wrote in its code.
  static String claimed(String name, String? url) =>
      (url == null || url.isEmpty) ? name : '$name, which says it is $url ($claimedUnverified)';
  static const noAddress = 'gives no address';
  static const approve = 'Approve';
  static const decline = 'Decline';
  static const connected = 'Connected';
  static const paired = 'Connected sites';
  static const none = 'No site is connected.';
  static const forget = 'Forget';
  static const openOnly = 'A site reaches this wallet while Ambra is open.';
  static String connectedTo(String name) => 'Connected to $name.';
  static const rejected = 'the user rejected the request';

  static List<String> all() => [entry, entryLine, scan, paste, pasteGo, pairTitle('SeqDEX'), pairText, site, saysItIs, check, claimedUnverified,
      addressShown('https://example.com/dex/'), addressShown(null), noAddress, approve, decline, connected, paired, none, forget, openOnly,
      connectedTo('SeqDEX'), claimed('SeqDEX', 'https://example.com/dex/'), claimed('SeqDEX', null)];
}

/// The pairing sheet: the site's name, the address it wrote, and that the address is its own claim.
SiteApproval pairingApproval(PairingUri u) => SiteApproval(SiteLinkWords.pairTitle(u.name), SiteLinkWords.pairText, [
  (SiteLinkWords.site, u.name),
  (SiteLinkWords.saysItIs, SiteLinkWords.addressShown(u.url)),
  ('', SiteLinkWords.check),
]);

/// A pairing code, read.
class PairingUri {
  PairingUri({required this.clientPubkey, required this.relays, required this.secret, required this.name, required this.url});
  final String clientPubkey, secret, name;
  final List<String> relays;

  /// The site's own claim of its address (null when it gives none).
  final String? url;
}

/// Reads a `nostrconnect://` pairing code. Refuses one without a secret, a relay, or
/// `protocol=sequentia-provider-1` (a Nostr signer's code is not a site's).
PairingUri parsePairingUri(String text) {
  final t = text.trim();
  final m = RegExp(r'^nostrconnect://([0-9a-fA-F]{64})\?(.*)$', dotAll: true).firstMatch(t);
  if (m == null) throw const FormatException('This is not a site\'s connection code.');
  final q = Uri.splitQueryString(m.group(2)!);
  final all = <String, List<String>>{};
  for (final part in m.group(2)!.split('&')) {
    final i = part.indexOf('=');
    if (i <= 0) continue;
    final k = Uri.decodeQueryComponent(part.substring(0, i));
    (all[k] ??= []).add(Uri.decodeQueryComponent(part.substring(i + 1)));
  }
  if ((q['protocol'] ?? '') != kSiteProtocol) {
    throw const FormatException('This code is not for a wallet: it does not name the Sequentia provider protocol.');
  }
  final secret = (q['secret'] ?? '').trim();
  if (secret.isEmpty || secret.length > 256) throw const FormatException('This code has no secret: ask the site for a new one.');
  final relays = <String>[];
  for (final r in all['relay'] ?? const <String>[]) {
    final s = allowedRelayUrl(r);
    if (s == null) continue;
    if (!relays.contains(s)) relays.add(s);
  }
  if (relays.isEmpty) throw const FormatException('This code names no way to reach the site.');
  final name = (q['name'] ?? '').trim();
  final url = (q['url'] ?? '').trim();
  final u = Uri.tryParse(url);
  return PairingUri(
    clientPubkey: m.group(1)!.toLowerCase(),
    relays: relays.take(6).toList(),
    secret: secret,
    name: name.isEmpty ? 'A site' : (name.length > 64 ? name.substring(0, 64) : name),
    url: url.isNotEmpty && u != null && (u.scheme == 'https' || u.scheme == 'http') && u.host.isNotEmpty ? url : null,
  );
}

/// Normalizes a relay URL if it uses TLS (`wss://` with a non-empty host), or returns null.
/// Cleartext (`ws://`) is refused everywhere: the pairing secret and every request cross this link.
String? allowedRelayUrl(String raw) {
  final u = Uri.tryParse(raw.trim());
  if (u == null || u.scheme != 'wss' || u.host.isEmpty) return null;
  return u.toString();
}

/// One paired site: its key and relays, what it says it is, and this wallet's key for it.
class SitePairing {
  SitePairing({
    required this.clientPubkey,
    required this.relays,
    required this.name,
    required this.url,
    required this.secretHex,
    required this.pubkeyHex,
    required this.pairedAt,
    List<String>? answered,
  }) : answered = answered ?? [];
  final String clientPubkey, name, secretHex, pubkeyHex;
  final String? url;
  final List<String> relays;
  final int pairedAt;

  /// The ids of the last requests answered (a repeated id is dropped).
  final List<String> answered;

  /// The pairing's record key: the client key that authenticated it.
  /// [url] is only the address the site wrote, and is never a record key.
  String get origin => clientPubkey;

  Map<String, dynamic> toJson() => {
    'client': clientPubkey,
    'relays': relays,
    'name': name,
    'url': url,
    'secret': secretHex,
    'pubkey': pubkeyHex,
    'at': pairedAt,
    'answered': answered,
  };

  static SitePairing fromJson(Map j) => SitePairing(
    clientPubkey: '${j['client']}',
    relays: [for (final r in (j['relays'] as List?) ?? const []) ?allowedRelayUrl('$r')],
    name: '${j['name']}',
    url: j['url'] as String?,
    secretHex: '${j['secret']}',
    pubkeyHex: '${j['pubkey']}',
    pairedAt: (j['at'] as num?)?.toInt() ?? 0,
    answered: [for (final a in (j['answered'] as List?) ?? const []) '$a'],
  );
}

/// What an approval shows: a title, a sentence and rows. An approval whose request ends before its
/// owner decides (the wallet locked or switched, the site gone) is [withdrawn]: its sheet closes, and
/// it answers no.
class SiteApproval {
  SiteApproval(this.title, this.text, this.rows, {this.withdrawn});
  final String title, text;
  final List<(String, String)> rows;
  final SiteCancel? withdrawn;
}

/// A request's end, before it has finished: the wallet was locked or switched, or the site that
/// asked was forgotten or disconnected. Whatever waits on it stops at once.
class SiteCancel {
  bool _aborted = false;
  final _fns = <void Function()>[];

  bool get aborted => _aborted;

  /// Runs [f] when the request ends (at once when it already has).
  void listen(void Function() f) {
    if (_aborted) return f();
    _fns.add(f);
  }

  void unlisten(void Function() f) => _fns.remove(f);

  void abort() {
    if (_aborted) return;
    _aborted = true;
    final fns = [..._fns];
    _fns.clear();
    for (final f in fns) {
      f();
    }
  }
}

/// A wait of [d] that ends early, its timer cancelled, when [cancel] aborts.
Future<void> siteSleep(Duration d, SiteCancel? cancel) {
  final done = Completer<void>();
  void finish() {
    if (!done.isCompleted) done.complete();
  }

  final t = Timer(d, finish);
  void stop() {
    t.cancel();
    finish();
  }

  cancel?.listen(stop);
  return done.future.whenComplete(() => cancel?.unlisten(stop));
}

/// The crypto of a pairing (ambra_core's `nostr.rs` in the app; a fake in tests).
abstract class SiteCrypto {
  Future<({String secret, String pubkey})> newKeys();
  Future<String> seal(String secret, String peer, int createdAt, String plaintext);
  Future<({String from, int createdAt, String text})> open(String secret, String eventJson);
}

/// A relay connection (dart:io WebSocket in the app; a fake in tests).
abstract class RelaySocket {
  Stream<dynamic> get messages;
  void send(String text);
  Future<void> close();
}

/// The open wallet as a request finds it: its generation (another wallet, or its phrase replaced, is
/// another) and its unlock session (a new one on every lock and every unlock).
typedef SiteWallet = ({int generation, int unlock});

/// What a request arrived under, taken before anything is awaited: the open wallet ([SiteWallet]),
/// the link's run (a stop or a start is another) and the pairing that asked, as this very pairing (a
/// site forgotten and paired again is another). A request is served, and its answer sent, only while
/// each is still the current one ([current]).
class SiteSession {
  SiteSession(this.site, this.wallet, bool Function() current) : _current = current;

  /// The pairing that asked.
  final SitePairing site;

  /// The open wallet when the request arrived.
  final SiteWallet wallet;

  final bool Function() _current;

  /// Whether the wallet, its unlock session, the link's run and the pairing are those the request
  /// arrived under.
  bool get current => _current();
}

/// What the wallet serves a paired site: one method and its answer, for the request's [session]
/// (its site is [SiteSession.site]). Throws a message the site receives as the error.
typedef SiteServe = Future<Object?> Function(SiteSession session, String method, Map<String, dynamic> params);

/// The persistent list of pairings of the open wallet.
abstract class SiteStore {
  Future<List<SitePairing>> load();
  Future<void> save(List<SitePairing> all);
}

/// The relays, the pairings and the requests.
class SiteLink extends ChangeNotifier {
  SiteLink({
    required this.crypto,
    required this.connect,
    required this.store,
    required this.serve,
    int Function()? now,
    void Function(String)? log,
    SiteWallet Function()? wallet,
  }) : now = now ?? (() => DateTime.now().millisecondsSinceEpoch ~/ 1000),
       log = log ?? ((_) {}),
       wallet = wallet ?? (() => (generation: 0, unlock: 0));

  final SiteCrypto crypto;
  final Future<RelaySocket> Function(String url) connect;
  final SiteStore store;
  SiteServe serve;
  final int Function() now;
  final void Function(String) log;

  /// The open wallet now (its generation and unlock session).
  final SiteWallet Function() wallet;

  /// The link's run: a new one on every start and every stop.
  int _run = 0;

  /// The session a request from [p] arrives in now ([SiteSession]).
  SiteSession session(SitePairing p) {
    final w = wallet();
    final run = _run;
    return SiteSession(p, w, () => running && _run == run && wallet() == w && holds(p));
  }

  /// Whether [p] is the very pairing this wallet holds now: one forgotten, disconnected, or read
  /// again by a restart is not.
  bool holds(SitePairing p) => sites.any((s) => identical(s, p));

  /// Told when a site is forgotten here or disconnects itself: what it asked and still waits ends.
  void Function(SitePairing site)? onGone;

  List<SitePairing> sites = [];

  /// The saved pairings could not be read this session: no save is made over them.
  bool unreadable = false;

  /// The saved pairings have been read this session: before that, nothing is saved over them (a pairing
  /// made before the start has read them would write a one-site list over the stored ones).
  bool loaded = false;

  Future<void> _save() async {
    if (unreadable) throw StateError('the saved site pairings cannot be read; nothing is saved over them');
    if (!loaded) throw StateError('the saved site pairings are not read yet; try again in a moment');
    await store.save(sites);
  }
  bool running = false;
  final _relays = <String, _Relay>{};
  final _seenEvents = <String>{};
  final _rng = Random.secure();

  String _rid() => List.generate(8, (_) => _rng.nextInt(256).toRadixString(16).padLeft(2, '0')).join();

  /// Loads the open wallet's pairings and listens on their relays.
  Future<void> start() async {
    _run++;
    try {
      sites = await store.load();
      unreadable = false;
      loaded = true;
    } catch (_) {
      // The pairings are there and cannot be read: nothing listens, and nothing is saved over them.
      unreadable = true;
      sites = [];
      notifyListeners();
      rethrow;
    }
    running = true;
    _sync();
    notifyListeners();
  }

  /// Stops listening (the wallet locked, closed or removed).
  Future<void> stop() async {
    running = false;
    _run++;
    for (final r in _relays.values) {
      await r.close();
    }
    _relays.clear();
    sites = [];
    notifyListeners();
  }

  /// Pairs with a site whose code its owner approved: a key of this pairing, and the secret back
  /// on every relay the code names.
  Future<SitePairing> pair(PairingUri u) async {
    final k = await crypto.newKeys();
    sites.removeWhere((s) => s.clientPubkey == u.clientPubkey);
    final p = SitePairing(clientPubkey: u.clientPubkey, relays: u.relays, name: u.name, url: u.url, secretHex: k.secret,
        pubkeyHex: k.pubkey, pairedAt: now());
    sites.add(p);
    await _save();
    running = true;
    _sync();
    await _send(p, {'id': _rid(), 'result': u.secret});
    notifyListeners();
    return p;
  }

  /// Forgets a site: it hears `disconnect`, and nothing of it is kept.
  Future<void> forget(SitePairing p) async {
    try {
      await _send(p, {'event': 'disconnect'});
    } catch (e) {
      log('[sites] disconnect: $e');
    }
    sites.removeWhere((s) => s.clientPubkey == p.clientPubkey);
    onGone?.call(p);
    await _save();
    _sync();
    notifyListeners();
  }

  /// Whether [p] is still paired with this wallet.
  bool paired(SitePairing p) => sites.any((s) => s.clientPubkey == p.clientPubkey);

  /// Opens each relay the pairings name, closes the others, and asks each for the events
  /// addressed to this wallet's keys.
  void _sync() {
    if (!running) return;
    final want = <String, List<String>>{};
    for (final s in sites) {
      for (final r in s.relays) {
        final ok = allowedRelayUrl(r);
        if (ok == null) continue;
        (want[ok] ??= []).add(s.pubkeyHex);
      }
    }
    for (final url in _relays.keys.toList()) {
      if (!want.containsKey(url)) unawaited(_relays.remove(url)!.close());
    }
    want.forEach((url, keys) {
      final r = _relays[url] ??= _Relay(url, this);
      r.subscribe(keys);
    });
  }

  /// Sends [msg] to [p] on each of its relays. An answer to a request carries its [session]: it goes
  /// out only while that session is current, and one waiting for a relay to open is dropped once it
  /// is not.
  Future<void> _send(SitePairing p, Map<String, dynamic> msg, {SiteSession? session}) async {
    final ev = await crypto.seal(p.secretHex, p.clientPubkey, now(), jsonEncode(msg));
    if (session != null && !session.current) {
      log('[sites] not sent ${msg['id']} to ${p.name}: ${_endedWords()}');
      return;
    }
    final frame = jsonEncode(['EVENT', jsonDecode(ev)]);
    var sent = 0;
    for (final url in p.relays) {
      final ok = allowedRelayUrl(url);
      if (ok == null) continue;
      final r = _relays[ok] ??= _Relay(ok, this);
      if (r.publish(frame, session)) sent++;
    }
    log('[sites] sent ${msg['id'] ?? msg['event']} to ${p.name} on $sent of ${p.relays.length} relays');
  }

  static String _endedWords() => 'the wallet was locked or changed, the link restarted, or the site is gone';

  /// An event a relay delivered.
  Future<void> onEvent(Map ev) async {
    final eid = '${ev['id']}';
    if (!_seenEvents.add(eid)) return;
    if (_seenEvents.length > 2000) _seenEvents.remove(_seenEvents.first);
    if (ev['kind'] != kConnectKind) return;
    final tags = (ev['tags'] as List?) ?? const [];
    final to = tags.whereType<List>().where((t) => t.length > 1 && t[0] == 'p').map((t) => '${t[1]}').toSet();
    final site = sites.where((s) => to.contains(s.pubkeyHex) && s.clientPubkey == ev['pubkey']).firstOrNull;
    if (site == null) return;
    // Taken before anything is awaited: the request is served, and answered, for this session only.
    final session = this.session(site);
    final ({String from, int createdAt, String text}) m;
    try {
      m = await crypto.open(site.secretHex, jsonEncode(ev));
    } catch (e) {
      log('[sites] dropped an event that does not open: $e');
      return;
    }
    if (!session.current) return;
    if (m.from != site.clientPubkey) return;
    if ((m.createdAt - now()).abs() > kSiteWindow.inSeconds) {
      log('[sites] dropped a request ${m.createdAt - now()} s off this phone\'s clock');
      return;
    }
    Map msg;
    try {
      msg = jsonDecode(m.text) as Map;
    } catch (_) {
      return;
    }
    if (msg['event'] == 'disconnect') {
      sites.removeWhere((s) => identical(s, site));
      onGone?.call(site);
      await _save();
      _sync();
      notifyListeners();
      return;
    }
    final id = msg['id'];
    final method = msg['method'];
    if (id is! String || id.isEmpty || method is! String) return;
    if (site.answered.contains(id)) {
      log('[sites] dropped repeated request $id');
      return;
    }
    site.answered.add(id);
    if (site.answered.length > 200) site.answered.removeAt(0);
    await _save();
    final params = msg['params'] is Map ? Map<String, dynamic>.from(msg['params'] as Map) : <String, dynamic>{};
    if (!session.current) {
      log('[sites] $method from ${site.name}: not served, ${_endedWords()}');
      return;
    }
    Map<String, dynamic> answer;
    try {
      answer = {'id': id, 'result': await serve(session, method, params)};
    } catch (e) {
      answer = {'id': id, 'error': e is Exception || e is Error ? _plain(e) : '$e'};
    }
    // What was read or made for one session is never handed over in another.
    if (!session.current) {
      log('[sites] $method from ${site.name}: not answered, ${_endedWords()}');
      return;
    }
    log('[sites] $method from ${site.name}: ${answer.containsKey('error') ? 'error ${answer['error']}' : 'answered'}');
    await _send(site, answer, session: session);
  }

  static String _plain(Object e) {
    final s = '$e';
    return s.replaceFirst(RegExp(r'^(Exception|FormatException|Invalid argument\(s\)|Bad state): '), '');
  }
}

/// One relay: its socket, kept open with a backoff, its subscription, and what waits to be sent.
class _Relay {
  _Relay(this.url, this.link) {
    _open();
  }
  final String url;
  final SiteLink link;
  RelaySocket? _ws;
  StreamSubscription? _sub;
  List<String> _keys = [];

  /// Frames waiting for the relay to open, each with the session of the request it answers (null
  /// for the pairing's own messages).
  final _queue = <(String, SiteSession?)>[];
  bool _closed = false;
  int _backoff = 2;
  final _subId = 'ambra-${Random.secure().nextInt(1 << 30).toRadixString(16)}';

  Future<void> _open() async {
    if (_closed) return;
    try {
      final ws = await link.connect(url);
      if (_closed) {
        await ws.close();
        return;
      }
      _ws = ws;
      _backoff = 2;
      _sub = ws.messages.listen(_onMessage, onDone: _lost, onError: (_) => _lost(), cancelOnError: true);
      _req();
      final waiting = [..._queue];
      _queue.clear();
      for (final (f, session) in waiting) {
        // An answer whose session ended while it waited is dropped, never sent late.
        if (session != null && !session.current) {
          link.log('[sites] relay $url: dropped an answer whose request\'s session ended');
          continue;
        }
        ws.send(f);
      }
      link.log('[sites] relay $url open');
    } catch (e) {
      link.log('[sites] relay $url: $e');
      _retry();
    }
  }

  void _lost() {
    _ws = null;
    _sub?.cancel();
    _sub = null;
    _retry();
  }

  void _retry() {
    if (_closed) return;
    final s = _backoff;
    _backoff = min(_backoff * 2, 60);
    Timer(Duration(seconds: s), _open);
  }

  void _req() {
    final ws = _ws;
    if (ws == null || _keys.isEmpty) return;
    ws.send(jsonEncode([
      'REQ',
      _subId,
      {
        'kinds': [kConnectKind],
        '#p': _keys,
        'since': link.now() - kSiteWindow.inSeconds,
      },
    ]));
  }

  void subscribe(List<String> keys) {
    final k = keys.toSet().toList()..sort();
    if (listEquals(k, _keys)) return;
    _keys = k;
    _req();
  }

  /// Sends a frame now, or once the relay is open (an answer only if its [session] is still current
  /// then). True when it went out now.
  bool publish(String frame, [SiteSession? session]) {
    final ws = _ws;
    if (ws == null) {
      _queue.add((frame, session));
      if (_queue.length > 50) _queue.removeAt(0);
      return false;
    }
    ws.send(frame);
    return true;
  }

  void _onMessage(dynamic data) {
    List m;
    try {
      m = jsonDecode('$data') as List;
    } catch (_) {
      return;
    }
    if (m.isEmpty) return;
    if (m[0] == 'EVENT' && m.length >= 3 && m[2] is Map) {
      unawaited(link.onEvent(m[2] as Map));
    } else if (m[0] == 'OK' && m.length >= 4 && m[2] != true) {
      link.log('[sites] relay $url refused an event: ${m[3]}');
    } else if (m[0] == 'NOTICE' || m[0] == 'CLOSED') {
      link.log('[sites] relay $url: $m');
    }
  }

  Future<void> close() async {
    _closed = true;
    await _sub?.cancel();
    await _ws?.close();
    _ws = null;
  }
}

/// A relay over dart:io's WebSocket.
class IoRelaySocket implements RelaySocket {
  IoRelaySocket._(this._ws);
  final WebSocket _ws;
  static Future<RelaySocket> open(String url) async {
    final ws = await WebSocket.connect(url).timeout(const Duration(seconds: 20));
    ws.pingInterval = const Duration(seconds: 30);
    return IoRelaySocket._(ws);
  }

  @override
  Stream<dynamic> get messages => _ws;
  @override
  void send(String text) => _ws.add(text);
  @override
  Future<void> close() => _ws.close();
}

/// Whether every string of the pairing screens keeps out of default mode's forbidden words.
List<String> siteLinkForbidden() => [for (final w in SiteLinkWords.all()) ...forbiddenIn(w)];
