// An AppStore in memory, for host tests.
import 'package:ambra/src/data/app_store.dart';

class MemStore implements AppStore {
  MemStore([Map<String, String> values = const {}]) : values = {...values};
  final Map<String, String> values;

  @override
  Future<String?> read(String name) async => values[name];
  @override
  Future<void> write(String name, String value) async => values[name] = value;
  @override
  Future<void> delete(String name) async => values.remove(name);
  @override
  Future<void> setAside(String name) async => values.remove(name);
}
