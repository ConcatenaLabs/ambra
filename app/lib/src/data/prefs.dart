// The one place that touches the app's preferences (`shared_preferences`). Every other file reads and
// writes them through [Prefs], with a key only the registry (`stored_registry.dart`) can make: a
// [PrefKey]. A key found in the preferences rather than named in code (the reset that clears what is
// there, the closed-app job's entries) is read or removed through [readBack], which never writes.
// `test/stored_registry_guard_test.dart` fails if any other file imports the plugin.
import 'package:shared_preferences/shared_preferences.dart' as plugin;

import 'stored_registry.dart';

class Prefs {
  Prefs._(this._p);
  final plugin.SharedPreferences _p;

  static Future<Prefs> getInstance() async => Prefs._(await plugin.SharedPreferences.getInstance());

  Object? get(PrefKey key) => _p.get(key.name);
  String? getString(PrefKey key) => _p.getString(key.name);
  bool? getBool(PrefKey key) => _p.getBool(key.name);
  int? getInt(PrefKey key) => _p.getInt(key.name);
  double? getDouble(PrefKey key) => _p.getDouble(key.name);
  List<String>? getStringList(PrefKey key) => _p.getStringList(key.name);
  bool containsKey(PrefKey key) => _p.containsKey(key.name);

  /// The names of every key the preferences hold.
  Set<String> getKeys() => _p.getKeys();
  Future<void> reload() => _p.reload();

  Future<bool> setString(PrefKey key, String value) => _p.setString(key.name, value);
  Future<bool> setBool(PrefKey key, bool value) => _p.setBool(key.name, value);
  Future<bool> setInt(PrefKey key, int value) => _p.setInt(key.name, value);
  Future<bool> setDouble(PrefKey key, double value) => _p.setDouble(key.name, value);
  Future<bool> setStringList(PrefKey key, List<String> value) => _p.setStringList(key.name, value);
  Future<bool> remove(PrefKey key) => _p.remove(key.name);

  /// The value under [name], a key found in the preferences ([getKeys]) rather than named in code;
  /// with [remove], it is then removed. Nothing is ever written through this.
  Future<Object?> readBack(String name, {bool remove = false}) async {
    final v = _p.get(name);
    if (remove) await _p.remove(name);
    return v;
  }
}
