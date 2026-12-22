import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Device authentication of requests to the hosted Lightning service.
///
/// Every hosted node is pinned to one device. A request that names a node is signed with that
/// node's device transport key, and a request that names several nodes carries one signature per
/// key. The signed text, the headers and the low-S compact signature are the service's own
/// (lsp-auth.js, checked by tooling/lsp/device-auth.mjs):
///
///   x-seqln-device-key    compressed secp256k1 public keys, lowercase hex, comma-separated
///   x-seqln-timestamp     Unix time in seconds
///   x-seqln-nonce         16 random bytes, lowercase hex
///   x-seqln-signature     one compact signature per key, in the same order: r || s, 64 bytes,
///                         lowercase hex, low-S
///
/// Each signature is over the SHA-256 of these lines joined by "\n" with no trailing newline:
///
///   seqln-lsp-auth/1
///   METHOD
///   path and query the service receives, after the base URL
///   SHA-256 of the body, or of no bytes
///   timestamp
///   nonce
///   this signing key
///
/// A signature the service refuses because of its clock is sent once more at the service's time.

const authDomain = 'seqln-lsp-auth/1';
const authHeaderKey = 'x-seqln-device-key';
const authHeaderTimestamp = 'x-seqln-timestamp';
const authHeaderNonce = 'x-seqln-nonce';
const authHeaderSignature = 'x-seqln-signature';

/// What a signed request's time may differ from the service's clock by, in seconds.
const authSkewSeconds = 120;

/// The most device keys one request is signed with.
const authMaxSigners = 32;

const provisionPath = '/node/provision';

/// A node key stands under one of these names, in the query or at the top of a JSON body.
const nodeKeyFields = ['node', 'node_key', 'counter_node_key', 'btc_node_key'];

/// And a list of them under one of these: comma-separated in a query, an array in a body.
const nodeKeyLists = ['nodes', 'keys'];

final _pubkeyRe = RegExp(r'^0[23][0-9a-f]{64}$');
final _nonceRe = RegExp(r'^[0-9a-f]{32}$');
final _sigRe = RegExp(r'^[0-9a-f]{128}$');
final _timestampRe = RegExp(r'^[1-9][0-9]{0,11}$');
final _hashRe = RegExp(r'^[0-9a-f]{64}$');
final _privRe = RegExp(r'^[0-9a-fA-F]{64}$');
final _keyedRe = RegExp(r'^(?:btc|seq:[0-9a-f]{64}):(0[23][0-9a-f]{64})$');

bool isDevicePubkey(String s) => _pubkeyRe.hasMatch(s);
bool isNonce(String s) => _nonceRe.hasMatch(s);
bool isSignature(String s) => _sigRe.hasMatch(s);
bool isTimestamp(String s) => _timestampRe.hasMatch(s);

/// Whether [path] is one of a node's own endpoints.
bool isNodePath(String path) => path == '/node' || path.startsWith('/node/');

/// The device key a registry key names (`btc:<pubkey>`, `seq:<asset id>:<pubkey>`), or null when
/// the key names none.
String? deviceOfNodeKey(String? nodeKey) {
  final m = _keyedRe.firstMatch((nodeKey ?? '').toLowerCase());
  return m?.group(1);
}

/// SHA-256 of a request body (text, bytes, or nothing) in lowercase hex.
String bodyHashOf(Object? body) {
  if (body == null || body == '') return _hex(_sha(const []));
  if (body is String) return _hex(_sha(utf8.encode(body)));
  if (body is List<int>) return _hex(_sha(body));
  throw AuthRejected('auth: not a body');
}

/// The text a signature is over. Every field is checked, so no field can carry a line of another.
String authPayload({
  required String method,
  required String target,
  required String bodySha256,
  required String timestamp,
  required String nonce,
  required String key,
}) {
  final m = method.toUpperCase();
  if (!RegExp(r'^[A-Z]{1,16}$').hasMatch(m)) {
    throw AuthRejected('auth: not a method');
  }
  if (!RegExp(r'^/[\x21-\x7e]*$').hasMatch(target)) {
    throw AuthRejected('auth: not a request target');
  }
  if (!_hashRe.hasMatch(bodySha256)) {
    throw AuthRejected('auth: not a body hash');
  }
  if (!isTimestamp(timestamp)) throw AuthRejected('auth: not a timestamp');
  if (!isNonce(nonce)) throw AuthRejected('auth: not a nonce');
  if (!isDevicePubkey(key)) throw AuthRejected('auth: not a device key');
  return [authDomain, m, target, bodySha256, timestamp, nonce, key].join('\n');
}

/// The device transport public key of a transport private key (64 hex), as the service pins it.
String devicePubkeyOf(String privHex) {
  if (!_privRe.hasMatch(privHex)) {
    throw AuthRejected('auth: a device key is 32 bytes of hex');
  }
  return _hex(_compressedPub(_unhex(privHex)));
}

/// The node keys and device keys a request names, in lower case, each once.
///
/// [target] is the path and query. [body] is the parsed JSON body, or null. A name that holds
/// something other than a key's text throws: the service reads those names as text.
({String path, List<String> nodeKeys, List<String> devices}) requestNodeKeys(
  String target,
  Object? body,
) {
  final uri = Uri.parse('http://x${target.isEmpty ? '/' : target}');
  final path = uri.path;
  final nodeKeys = <String>[];
  final devices = <String>[];
  final seenNodes = <String>{};
  final seenDevices = <String>{};

  void add(Object? v, String what) {
    if (v == null || v == '') return;
    if (v is! String) throw AuthRejected('$what must be a node key');
    final k = v.trim().toLowerCase();
    if (k.isEmpty || !seenNodes.add(k)) return;
    nodeKeys.add(k);
  }

  void addList(Object? v, String what) {
    if (v == null || v == '') return;
    if (v is String) {
      for (final k in v.split(',')) {
        add(k, what);
      }
      return;
    }
    if (v is! List) throw AuthRejected('$what must be a list of node keys');
    for (final k in v) {
      add(k, what);
    }
  }

  for (final f in nodeKeyFields) {
    for (final v in uri.queryParametersAll[f] ?? const <String>[]) {
      add(v, f);
    }
  }
  for (final f in nodeKeyLists) {
    for (final v in uri.queryParametersAll[f] ?? const <String>[]) {
      addList(v, f);
    }
  }
  if (body is Map) {
    for (final f in nodeKeyFields) {
      add(body[f], f);
    }
    for (final f in nodeKeyLists) {
      addList(body[f], f);
    }
    if (path == provisionPath && body['device_transport_pubkey'] != null) {
      final d = body['device_transport_pubkey'];
      if (d is! String || !isDevicePubkey(d.toLowerCase())) {
        throw AuthRejected(
          'device_transport_pubkey must be a 33-byte compressed public key in hex',
        );
      }
      final pub = d.toLowerCase();
      if (seenDevices.add(pub)) devices.add(pub);
    }
  }
  return (path: path, nodeKeys: nodeKeys, devices: devices);
}

/// The path and query the service receives for [path]: what follows [baseUrl] once the address is
/// written the way a request sends it.
String wireTarget(String baseUrl, String path) {
  try {
    final base = Uri.parse(baseUrl);
    final full = Uri.parse('$baseUrl$path');
    final prefix = base.path.replaceAll(RegExp(r'/+$'), '');
    final pathname = prefix.isNotEmpty && full.path.startsWith(prefix)
        ? full.path.substring(prefix.length)
        : full.path;
    final search = full.hasQuery ? '?${full.query}' : '';
    final target = '$pathname$search';
    return target.isEmpty ? '/' : target;
  } catch (_) {
    return path;
  }
}

/// The headers that sign one request with [keys] (device transport private keys, 64 hex each),
/// or none for no key. [now] is Unix seconds, already including any clock offset. [nonce] is only
/// for a test.
Map<String, String> signRequest({
  required String method,
  required String target,
  Object? body,
  required List<String> keys,
  required num now,
  String? nonce,
}) {
  final privs = <String>[];
  final seen = <String>{};
  for (final k in keys) {
    final priv = k.toLowerCase();
    if (seen.add(priv)) privs.add(priv);
  }
  if (privs.isEmpty) return const {};
  if (privs.length > authMaxSigners) {
    throw AuthRejected(
      'a request is signed with at most $authMaxSigners device keys',
    );
  }
  final timestamp = '${now.floor()}';
  final n = nonce ?? _randomNonce();
  final hash = bodyHashOf(body);
  final pubs = <String>[];
  final sigs = <String>[];
  for (final priv in privs) {
    final key = devicePubkeyOf(priv);
    final digest = _sha(
      utf8.encode(
        authPayload(
          method: method,
          target: target,
          bodySha256: hash,
          timestamp: timestamp,
          nonce: n,
          key: key,
        ),
      ),
    );
    // The digest is signed as it is. The signature is r || s, low-S.
    sigs.add(_hex(_signDigest(digest, _unhex(priv))));
    pubs.add(key);
  }
  return {
    authHeaderKey: pubs.join(','),
    authHeaderTimestamp: timestamp,
    authHeaderNonce: n,
    authHeaderSignature: sigs.join(','),
  };
}

/// Whether [sigHex] (r || s, low-S) is [pubHex]'s signature over the SHA-256 of [payload].
bool verifyDeviceSignature(String pubHex, String payload, String sigHex) {
  try {
    if (!isDevicePubkey(pubHex) || !isSignature(sigHex)) return false;
    final r = BigInt.parse(sigHex.substring(0, 64), radix: 16);
    final s = BigInt.parse(sigHex.substring(64), radix: 16);
    if (r == BigInt.zero || r >= _n || s == BigInt.zero || s > (_n >> 1)) {
      return false;
    }
    final digest = _sha(utf8.encode(payload));
    final pub = _decompress(_unhex(pubHex));
    if (pub == null) return false;
    final w = s.modInverse(_n);
    final h = _modN(_intOf(digest));
    final u1 = (h * w) % _n;
    final u2 = (r * w) % _n;
    final point = _add(_mul(u1), _mul(u2, pub));
    return point != null && (point.x % _n) == r;
  } catch (_) {
    return false;
  }
}

/// The device keys this wallet will sign with, and how far its clock sits from the service's.
class LspDeviceAuth {
  LspDeviceAuth._();

  static final Map<String, String> _keys = {}; // pubkey -> private key
  static final Map<String, String> _nodeDevices =
      {}; // a node key that names no device -> pubkey
  static final Set<String> _notOurs = {};
  static int _generation = 0;

  /// Seconds to add to this clock so a signature carries the service's time.
  static double clockOffsetSeconds = 0;

  /// `nodeKey` -> that node's device transport private key (64 hex), or null. Asked when the key
  /// is not already remembered. Set by the Lightning service from the open wallet's phrase.
  static Future<String?> Function(String nodeKey)? resolver;

  /// False while the wallet is locked: nothing is signed and nothing new is remembered.
  static bool Function()? open;

  /// A test's clock, Unix seconds, before [clockOffsetSeconds].
  static num Function()? nowOverride;

  /// A test's nonce. A request otherwise draws 16 random bytes.
  static String Function()? nonceOverride;

  static bool get _open => open?.call() ?? true;

  /// Forget every device key held here, and the clock offset learned from the service.
  static void forget() {
    _generation++;
    _keys.clear();
    _nodeDevices.clear();
    _notOurs.clear();
    clockOffsetSeconds = 0;
  }

  /// Remember a device transport private key, and with [nodeKey] the node it is for.
  /// Returns its public key, as the service pins it. Does nothing while the wallet is locked.
  static String register(List<int> transportPrivkey, {String? nodeKey}) {
    final hex = _hex(transportPrivkey);
    if (!_open) return '';
    final pub = devicePubkeyOf(hex);
    _keys[pub] = hex.toLowerCase();
    final k = (nodeKey ?? '').toLowerCase();
    if (k.isNotEmpty && deviceOfNodeKey(k) == null) _nodeDevices[k] = pub;
    return pub;
  }

  /// The headers of one request: a signature of each device whose node the request names.
  /// None when the request names no node this wallet holds, or the wallet is locked.
  static Future<Map<String, String>> headers({
    required String method,
    required String baseUrl,
    required String path,
    String? body,
  }) async {
    if (!_open) return const {};
    final gen = _generation;
    final target = wireTarget(baseUrl, path);
    Object? parsed;
    if (body != null && body.isNotEmpty) {
      try {
        parsed = jsonDecode(body);
      } catch (_) {
        parsed = null;
      }
    }
    final named = requestNodeKeys(target, parsed);
    final keys = <String>[];
    final seen = <String>{};
    void take(String? priv) {
      if (priv == null) return;
      final p = priv.toLowerCase();
      if (seen.add(p)) keys.add(p);
    }

    for (final k in named.nodeKeys) {
      take(await _keyFor(k, gen));
      if (gen != _generation || !_open) return const {};
    }
    for (final pub in named.devices) {
      var priv = _keys[pub];
      if (priv == null && named.path == provisionPath && parsed is Map) {
        final chain = parsed['chain'];
        final asset = '${parsed['asset'] ?? ''}'.toLowerCase();
        final nodeKey = chain == 'btc' ? 'btc:$pub' : 'seq:$asset:$pub';
        priv = await _keyFor(nodeKey, gen);
        if (gen != _generation || !_open) return const {};
      }
      take(priv);
    }
    if (!_open || gen != _generation || keys.isEmpty) return const {};
    final now =
        (nowOverride?.call() ?? DateTime.now().millisecondsSinceEpoch / 1000) +
        clockOffsetSeconds;
    return signRequest(
      method: method,
      target: target,
      body: body,
      keys: keys,
      now: now,
      nonce: nonceOverride?.call(),
    );
  }

  /// The service refused a signature for its time and gave its own. Keeps the difference, so the
  /// next signature carries the service's time. True when a new signature is worth one more try.
  static bool learnClock(int status, String rawBody) {
    if (status != 401) return false;
    Object? decoded;
    try {
      decoded = rawBody.isEmpty ? null : jsonDecode(rawBody);
    } catch (_) {
      return false;
    }
    if (decoded is! Map) return false;
    final auth = decoded['auth'];
    if (auth is! Map || auth['reason'] != 'timestamp') return false;
    final server = _finite(auth['server_time']);
    if (server == null) return false;
    clockOffsetSeconds = server - DateTime.now().millisecondsSinceEpoch / 1000;
    return true;
  }

  static Future<String?> _keyFor(String nodeKey, int gen) async {
    if (!_open || gen != _generation) return null;
    final k = nodeKey.toLowerCase();
    final named = deviceOfNodeKey(k) ?? _nodeDevices[k];
    if (named != null && _keys.containsKey(named)) return _keys[named];
    final resolve = resolver;
    if (resolve == null || _notOurs.contains(k)) return null;
    String? priv;
    try {
      priv = await resolve(k);
    } catch (_) {
      priv = null;
    }
    if (!_open || gen != _generation) return null;
    if (priv == null || !_privRe.hasMatch(priv)) return null;
    String pub;
    try {
      pub = devicePubkeyOf(priv);
    } catch (_) {
      return null;
    }
    // A key that names another device is not this wallet's node.
    if (named != null && named != pub) {
      if (gen == _generation) _notOurs.add(k);
      return null;
    }
    if (!_open || gen != _generation) return null;
    _keys[pub] = priv.toLowerCase();
    if (named == null) _nodeDevices[k] = pub;
    return priv.toLowerCase();
  }

  static double? _finite(Object? v) {
    if (v is num) {
      final n = v.toDouble();
      return n.isFinite ? n : null;
    }
    if (v is String) {
      final n = double.tryParse(v);
      if (n != null && n.isFinite) return n;
    }
    return null;
  }
}

class AuthRejected implements Exception {
  AuthRejected(this.message);
  final String message;
  @override
  String toString() => message;
}

// --- secp256k1, compact ECDSA, low-S, HMAC-DRBG (the signature noble-curves makes) ---

final _p = BigInt.parse(
  'fffffffffffffffffffffffffffffffffffffffffffffffffffffffefffffc2f',
  radix: 16,
);
final _n = BigInt.parse(
  'fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141',
  radix: 16,
);

class _Pt {
  const _Pt(this.x, this.y);
  final BigInt x, y;
}

final _g = _Pt(
  BigInt.parse(
    '79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798',
    radix: 16,
  ),
  BigInt.parse(
    '483ada7726a3c4655da4fbfc0e1108a8fd17b448a68554199c47d08ffb10d4b8',
    radix: 16,
  ),
);

_Pt? _add(_Pt? a, _Pt? b) {
  if (a == null) return b;
  if (b == null) return a;
  final BigInt l;
  if (a.x == b.x) {
    if ((a.y + b.y) % _p == BigInt.zero) return null;
    l = (BigInt.from(3) * a.x * a.x) * (BigInt.two * a.y).modInverse(_p) % _p;
  } else {
    l = (b.y - a.y) * (b.x - a.x).modInverse(_p) % _p;
  }
  final x = (l * l - a.x - b.x) % _p;
  return _Pt(x, (l * (a.x - x) - a.y) % _p);
}

_Pt? _mul(BigInt k, [_Pt? pt]) {
  _Pt? r;
  var q = pt ?? _g;
  for (var i = 0; i < k.bitLength; i++) {
    if ((k >> i) & BigInt.one == BigInt.one) r = _add(r, q);
    q = _add(q, q)!;
  }
  return r;
}

Uint8List _b32(BigInt v) {
  final out = Uint8List(32);
  var x = v;
  for (var i = 31; i >= 0; i--) {
    out[i] = (x & BigInt.from(0xff)).toInt();
    x >>= 8;
  }
  return out;
}

BigInt _intOf(List<int> b) =>
    b.fold(BigInt.zero, (a, x) => (a << 8) | BigInt.from(x & 0xff));

BigInt _modN(BigInt v) => v % _n;

Uint8List _unhex(String h) => Uint8List.fromList([
  for (var i = 0; i < h.length; i += 2)
    int.parse(h.substring(i, i + 2), radix: 16),
]);

String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

List<int> _sha(List<int> b) => sha256.convert(b).bytes;

Uint8List _hmac(List<int> key, List<int> msg) =>
    Uint8List.fromList(Hmac(sha256, key).convert(msg).bytes);

Uint8List _compressedPub(List<int> priv) {
  final d = _intOf(priv);
  if (d == BigInt.zero || d >= _n) {
    throw AuthRejected('auth: not a private key');
  }
  final q = _mul(d)!;
  final out = Uint8List(33);
  out[0] = q.y.isEven ? 0x02 : 0x03;
  out.setRange(1, 33, _b32(q.x));
  return out;
}

_Pt? _decompress(List<int> pub) {
  if (pub.length != 33) return null;
  final prefix = pub[0];
  if (prefix != 2 && prefix != 3) return null;
  final x = _intOf(pub.sublist(1));
  if (x >= _p) return null;
  final c = (x.modPow(BigInt.from(3), _p) + BigInt.from(7)) % _p;
  var y = c.modPow((_p + BigInt.one) >> 2, _p);
  if (y.modPow(BigInt.two, _p) != c) return null;
  if ((prefix == 3) != y.isOdd) y = _p - y;
  return _Pt(x, y);
}

/// Compact r || s over [digest], low-S. [digest] is signed as it stands (it is already a hash).
Uint8List _signDigest(List<int> digest, List<int> priv) {
  final d = _intOf(priv);
  if (d == BigInt.zero || d >= _n) {
    throw AuthRejected('auth: not a private key');
  }
  final h = _modN(_intOf(digest));
  final seed = Uint8List.fromList([..._b32(d), ..._b32(h)]);
  final sig = _hmacDrbg(seed, (kBytes) {
    final k = _intOf(kBytes);
    if (k == BigInt.zero || k >= _n) return null;
    final q = _mul(k);
    if (q == null) return null;
    final r = q.x % _n;
    if (r == BigInt.zero) return null;
    var s = (k.modInverse(_n) * ((h + r * d) % _n)) % _n;
    if (s == BigInt.zero) return null;
    if (s > (_n >> 1)) s = _n - s;
    return Uint8List.fromList([..._b32(r), ..._b32(s)]);
  });
  if (sig == null) throw AuthRejected('auth: could not sign');
  return sig;
}

/// HMAC-DRBG (SHA-256) as noble-curves draws an ECDSA nonce. [pred] returns null to ask for another.
T? _hmacDrbg<T>(List<int> seed, T? Function(Uint8List kBytes) pred) {
  var v = Uint8List(32)..fillRange(0, 32, 1);
  var k = Uint8List(32);
  Uint8List mac(List<List<int>> parts) =>
      _hmac(k, [for (final p in parts) ...p]);
  void reseed(List<int> data) {
    k = mac([
      v,
      [0],
      data,
    ]);
    v = mac([v]);
    if (data.isEmpty) return;
    k = mac([
      v,
      [1],
      data,
    ]);
    v = mac([v]);
  }

  Uint8List gen() {
    v = mac([v]);
    return Uint8List.fromList(v);
  }

  reseed(seed);
  for (var i = 0; i < 1000; i++) {
    final out = pred(gen());
    if (out != null) return out;
    reseed(const []);
  }
  return null;
}

String _randomNonce() {
  final b = Uint8List(16);
  final r = Random.secure();
  for (var i = 0; i < b.length; i++) {
    b[i] = r.nextInt(256);
  }
  return _hex(b);
}
