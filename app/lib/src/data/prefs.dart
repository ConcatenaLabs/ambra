// The one place that touches the app's preferences (`shared_preferences`). Every other file reads and
// writes them through [Prefs], and a write under a key the registry (`stored_registry.dart`) does not
// name is refused: a thrown error in tests and debug builds; in a release build it is logged and
// nothing is written. `test/stored_registry_guard_test.dart` fails if any other file imports the
// plugin.
import 'package:flutter/foundation.dart' show kReleaseMode;
import 'package:shared_preferences/shared_preferences.dart' as plugin;

import 'store_log.dart';
import 'stored_registry.dart';

class Prefs {
  Prefs._(this._p);
  final plugin.SharedPreferences _p;

  static Future<Prefs> getInstance() async => Prefs._(await plugin.SharedPreferences.getInstance());

  Object? get(String key) => _p.get(key);
  String? getString(String key) => _p.getString(key);
  bool? getBool(String key) => _p.getBool(key);
  int? getInt(String key) => _p.getInt(key);
  double? getDouble(String key) => _p.getDouble(key);
  List<String>? getStringList(String key) => _p.getStringList(key);
  Set<String> getKeys() => _p.getKeys();
  bool containsKey(String key) => _p.containsKey(key);
  Future<void> reload() => _p.reload();

  Future<bool> setString(String key, String value) async => _named(key) && await _p.setString(key, value);
  Future<bool> setBool(String key, bool value) async => _named(key) && await _p.setBool(key, value);
  Future<bool> setInt(String key, int value) async => _named(key) && await _p.setInt(key, value);
  Future<bool> setDouble(String key, double value) async => _named(key) && await _p.setDouble(key, value);
  Future<bool> setStringList(String key, List<String> value) async =>
      _named(key) && await _p.setStringList(key, value);
  Future<bool> remove(String key) async => _named(key) && await _p.remove(key);

  /// Whether the registry names [key] as kept in the preferences; refuses it otherwise.
  static bool _named(String key) {
    if (storedNames(key, StoredIn.prefs)) return true;
    final why = 'the preferences keep nothing under "$key": the registry does not name it';
    if (!kReleaseMode) throw StateError(why);
    storeLog('$why - not written');
    return false;
  }
}
