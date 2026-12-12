// java_hash_map.dart: the iteration order of a java.util.HashMap, for the model of the released app's move
// (flutter_secure_storage 9.2.4 walks `getAll()`, a HashMap copy of the map its XML loaded into, and stops
// at the first entry it cannot decode). OpenJDK's HashMap, as Android's libcore has it: String.hashCode,
// the spread `h ^ (h >>> 16)`, power-of-two tables at load factor 0.75 that double and split each bucket
// in order, and the copy constructor sized from the source's size. Tree bins (eight names in one bucket)
// are not modelled. A test in the plugin checks this order against the JVM's own HashMap.

int _hash(String s) {
  var h = 0;
  for (final c in s.codeUnits) {
    h = (31 * h + c) & 0xffffffff;
  }
  return (h ^ (h >> 16)) & 0xffffffff;
}

int _tableSizeFor(int c) {
  var n = 1;
  while (n < c) {
    n <<= 1;
  }
  return n;
}

class _Map {
  List<List<String>>? table;
  int size = 0;
  int threshold = 0;

  void _resize() {
    final old = table;
    final oldCap = old?.length ?? 0;
    int newCap;
    if (oldCap > 0) {
      newCap = oldCap * 2;
    } else if (threshold > 0) {
      newCap = threshold;
    } else {
      newCap = 16;
    }
    threshold = (newCap * 0.75).floor();
    final t = List.generate(newCap, (_) => <String>[]);
    if (old != null) {
      for (var j = 0; j < oldCap; j++) {
        for (final k in old[j]) {
          final idx = (_hash(k) & oldCap) == 0 ? j : j + oldCap;
          t[idx].add(k);
        }
      }
    }
    table = t;
  }

  void put(String k) {
    if (table == null) _resize();
    final b = table![_hash(k) & (table!.length - 1)];
    if (b.contains(k)) return;
    b.add(k);
    if (++size > threshold) _resize();
  }

  List<String> get keys => [for (final b in table ?? const <List<String>>[]) ...b];
}

/// The keys in the order `new HashMap<>(loaded)` iterates them, where `loaded` was filled in [insertion]
/// order (as the platform's XML reader fills it).
List<String> javaHashMapOrder(List<String> insertion) {
  final loaded = _Map();
  for (final k in insertion) {
    loaded.put(k);
  }
  final copy = _Map();
  final ft = loaded.size / 0.75 + 1.0;
  final t = ft.floor();
  if (t > copy.threshold) copy.threshold = _tableSizeFor(t);
  for (final k in loaded.keys) {
    copy.put(k);
  }
  return copy.keys;
}
