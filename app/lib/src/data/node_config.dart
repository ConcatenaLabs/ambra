import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../rust/api.dart' as core;
import 'config.dart';
import 'secure_store.dart';

/// Which backend node Ambra talks to, plus optional HTTP-auth credentials for a
/// private node. The default is the open public Sequentia testnet node. The
/// choice and credentials are persisted (credentials in secure storage) and
/// applied to [Backend] and the core before the first sync/price fetch.
/// The secure-store keys of the node choice and its credentials.
const kNodeKeys = ['ambra.node.origin', 'ambra.node.token', 'ambra.node.user', 'ambra.node.pass'];

/// Set (in SharedPreferences) when the one-mode upgrade dropped a node choice an earlier version had
/// kept; the More screen's node row says so once.
const kNodeResetByUpdateKey = 'ambra.storage.nodeResetByUpdate';

/// What the node row says after the upgrade dropped a node choice.
const kNodeResetByUpdateNotice = 'Your custom node setting was reset by this update. Set it again here.';

class NodeConfig extends ChangeNotifier {
  NodeConfig._();
  static final NodeConfig instance = NodeConfig._();

  static const _key = 'ambra.node.origin';
  static const _kToken = 'ambra.node.token';
  static const _kUser = 'ambra.node.user';
  static const _kPass = 'ambra.node.pass';
  final _storage = kSecureStorage;

  /// The upgrade dropped a node choice: the node row says so, this session.
  bool _resetByUpdate = false;
  bool get resetByUpdate => _resetByUpdate;

  /// The node row has shown the notice: it is not shown at the next start.
  Future<void> resetNoticeShown() async {
    try {
      await (await SharedPreferences.getInstance()).remove(kNodeResetByUpdateKey);
    } catch (_) {}
  }

  String _token = '';
  String _user = '';
  String _pass = '';

  String get origin => Backend.origin;
  String get defaultOrigin => Backend.defaultOrigin;
  bool get isDefault => Backend.isDefault;
  String get token => _token;
  String get user => _user;
  String get pass => _pass;

  /// The `Authorization` header value for the given credentials, or null. A
  /// non-empty token wins (bearer); otherwise a non-empty username is basic-auth.
  static String? authHeaderFor(String token, String user, String pass) {
    if (token.trim().isNotEmpty) return 'Bearer ${token.trim()}';
    if (user.trim().isNotEmpty) {
      return 'Basic ${base64Encode(utf8.encode('${user.trim()}:$pass'))}';
    }
    return null;
  }

  void _applyAuth() {
    final h = authHeaderFor(_token, _user, _pass);
    Backend.authHeader = h;
    core.setAuthHeader(value: h ?? '');
  }

  /// Apply any saved custom node and credentials at startup (call before
  /// PriceService.load()).
  Future<void> load() async {
    try {
      _resetByUpdate = (await SharedPreferences.getInstance()).getBool(kNodeResetByUpdateKey) ?? false;
    } catch (_) {}
    try {
      final saved = await _storage.read(key: _key);
      if (saved != null && saved.trim().isNotEmpty) Backend.origin = saved;
      _token = (await _storage.read(key: _kToken)) ?? '';
      _user = (await _storage.read(key: _kUser)) ?? '';
      _pass = (await _storage.read(key: _kPass)) ?? '';
    } catch (_) {
      // A refused read: the default node this session, and nothing saved over the choice.
      SecureSession.state = SecureState.refused;
    }
    _applyAuth();
  }

  /// Throws [SecureStoreUnavailable] in a session that cannot save it.
  Future<void> setOrigin(String origin, {String token = '', String user = '', String pass = ''}) async {
    SecureSession.requireWritable(_key);
    _resetByUpdate = false;
    await resetNoticeShown();
    Backend.origin = origin; // normalized by the setter
    _token = token;
    _user = user;
    _pass = pass;
    await _storage.write(key: _key, value: Backend.origin);
    await _writeOrDelete(_kToken, token);
    await _writeOrDelete(_kUser, user);
    await _writeOrDelete(_kPass, pass);
    _applyAuth();
    notifyListeners();
  }

  Future<void> resetToDefault() async {
    SecureSession.requireWritable(_key);
    Backend.origin = Backend.defaultOrigin;
    _token = '';
    _user = '';
    _pass = '';
    await _storage.delete(key: _key);
    await _storage.delete(key: _kToken);
    await _storage.delete(key: _kUser);
    await _storage.delete(key: _kPass);
    _applyAuth();
    notifyListeners();
  }

  Future<void> _writeOrDelete(String key, String value) async {
    if (value.isEmpty) {
      await _storage.delete(key: key);
    } else {
      await _storage.write(key: key, value: value);
    }
  }
}
