import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'app_store.dart';

import '../rust/api.dart' as core;
import 'config.dart';

/// Which backend node Ambra talks to, plus optional HTTP-auth credentials for a
/// private node. The default is the open public Sequentia testnet node. The
/// choice and credentials are persisted (credentials in secure storage) and
/// applied to [Backend] and the core before the first sync/price fetch.
class NodeConfig extends ChangeNotifier {
  NodeConfig._();
  static final NodeConfig instance = NodeConfig._();

  static const _key = 'ambra.node.origin';
  static const _kToken = 'ambra.node.token';
  static const _kUser = 'ambra.node.user';
  static const _kPass = 'ambra.node.pass';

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
  /// The saved node settings could not be read: the default node is used meanwhile, the node screen says
  /// so, and nothing is written over the saved settings until the person sets a node again.
  bool unreadable = false;

  Future<void> load() async {
    try {
      final saved = await AppStore.instance.read(_key);
      final token = (await AppStore.instance.read(_kToken)) ?? '';
      final user = (await AppStore.instance.read(_kUser)) ?? '';
      final pass = (await AppStore.instance.read(_kPass)) ?? '';
      if (saved != null && saved.trim().isNotEmpty) Backend.origin = saved;
      _token = token;
      _user = user;
      _pass = pass;
      unreadable = false;
    } on StoreUnreadable {
      unreadable = true;
    }
    _applyAuth();
  }

  Future<void> setOrigin(String origin, {String token = '', String user = '', String pass = ''}) async {
    Backend.origin = origin; // normalized by the setter
    _token = token;
    _user = user;
    _pass = pass;
    await AppStore.instance.write(_key, Backend.origin);
    await _writeOrDelete(_kToken, token);
    await _writeOrDelete(_kUser, user);
    await _writeOrDelete(_kPass, pass);
    _applyAuth();
    notifyListeners();
  }

  Future<void> resetToDefault() async {
    Backend.origin = Backend.defaultOrigin;
    _token = '';
    _user = '';
    _pass = '';
    await AppStore.instance.delete(_key);
    await AppStore.instance.delete(_kToken);
    await AppStore.instance.delete(_kUser);
    await AppStore.instance.delete(_kPass);
    _applyAuth();
    notifyListeners();
  }

  Future<void> _writeOrDelete(String key, String value) async {
    if (value.isEmpty) {
      await AppStore.instance.delete(key);
    } else {
      await AppStore.instance.write(key, value);
    }
  }
}
