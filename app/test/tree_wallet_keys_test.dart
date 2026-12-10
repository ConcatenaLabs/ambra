// The tree wallet keeps two values per wallet in the preferences, under the wallet's tag: when its restore
// ran to its end (so it is not run again at every open), and how many receive keys it was handed (so a
// board check does not hand them all again). Both are written and read back through the preferences'
// writer with a real tag.
import 'package:ambra/src/data/dev_mode.dart';
import 'package:ambra/src/data/leaf_service.dart';
import 'package:ambra/src/data/prefs.dart';
import 'package:ambra/src/data/stored_registry.dart';
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/test_wallet.dart';

/// The library: counts the restores it is asked for, each of which ends.
class _Library implements RustLibApi {
  var restores = 0;
  @override
  dynamic noSuchMethod(Invocation i) {
    if (i.memberName.toString().contains('LeavesRun') && i.namedArguments[#command] == 'restore') {
      restores++;
      return Future<String>.value('{"result":{}}');
    }
    return Future<String>.value('{}');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final library = _Library();
  setUpAll(() => RustLib.initMock(api: library));

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await DevMode.instance.loadFor(kTestPhrase);
  });

  test('the restore is marked done under the wallet\'s tag, and not run again', () async {
    final tree = LeafService.instance;
    expect(tree.restoredKey.name, 'ambra.leaves.restored.$kTestWalletFp');
    await tree.restoreOnce();
    expect(library.restores, 1);
    final p = await Prefs.getInstance();
    expect(p.getInt(tree.restoredKey), isNotNull, reason: 'written through the writer');
    expect((await SharedPreferences.getInstance()).getInt('ambra.leaves.restored.$kTestWalletFp'), isNotNull);
    await tree.restoreOnce();
    expect(library.restores, 1, reason: 'read back: the restore is not run again');
  });

  test('the receive keys handed are remembered under the wallet\'s tag', () async {
    final tree = LeafService.instance;
    expect(tree.windowKey.name, 'ambra.leaves.window.$kTestWalletFp');
    final p = await Prefs.getInstance();
    // As the board check hands them: from what is remembered up to what the wallet has handed out.
    var handed = 0;
    Future<int> cover(int want) => coverReceiveKeys(
          want: want,
          had: p.getInt(tree.windowKey) ?? 0,
          handOne: () async => handed++,
          remember: (n) async => p.setInt(tree.windowKey, n),
        );
    expect(await cover(3), 3);
    expect(p.getInt(tree.windowKey), 3);
    expect((await SharedPreferences.getInstance()).getInt('ambra.leaves.window.$kTestWalletFp'), 3);
    expect(await cover(3), 0, reason: 'read back: nothing handed again');
    expect(handed, 3);
    expect(kWindowKeys.of(kTestWalletFp), tree.windowKey);
  });
}
