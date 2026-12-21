// Balance before the leaf wallet opens (#156): what it last read is kept for each wallet, shown at
// launch, superseded by the first live reading, never shown for another wallet, and gone with it.
import 'dart:async';
import 'dart:convert';

import 'package:ambra/src/data/app_store.dart';
import 'package:ambra/src/data/leaf_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/mem_store.dart';

const walletA = 'wallet a phrase', walletB = 'wallet b phrase';
const operator = {'server': 'http://operator.test', 'node_url': 'http://node.test'};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final l = LeafService.instance;
  late MemStore store;
  late AppStore before;
  var held = <String, String>{};

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    before = AppStore.instance;
    store = MemStore({'ambra.mnemonic': walletA, 'ambra.leaves.operator': jsonEncode(operator)});
    AppStore.instance = store;
    held = {'aa': '980'};
    LeafService.debugClose = () {};
    LeafService.debugLibrary = (cmd, args) async => jsonEncode({
          'result': cmd == 'balance' ? {'held': held, 'sequentia_onchain': {}} : <String, dynamic>{}
        });
  });

  tearDown(() async {
    await l.forget();
    LeafService.debugLibrary = null;
    LeafService.debugClose = null;
    AppStore.instance = before;
  });

  /// [wallet]'s leaf wallet, open, reads its balance; then it closes and is forgotten in memory.
  Future<void> readLive(String wallet) async {
    l
      ..debugSession(wallet, '')
      ..operator = LeafOperator.fromJson(operator)
      ..joined = true
      ..open = true;
    l.balance = await l.run('balance') as Map<String, dynamic>;
  }

  test('the last reading is shown at launch, until a live one, zero included', () async {
    await readLive(walletA);
    await l.forget();
    expect(l.shownLeafAtoms(), isEmpty);
    await l.loadSnapshot();
    expect(l.shownLeafAtoms(), {'aa': BigInt.from(980)});

    held = {};
    await readLive(walletA);
    expect(l.shownLeafAtoms(), isEmpty, reason: 'live zero supersedes what was kept');
    await l.forget();
    await l.loadSnapshot();
    expect(l.shownLeafAtoms(), isEmpty);
  });

  test('each wallet sees only its own, and a removed wallet leaves nothing', () async {
    await readLive(walletA);
    await l.forget();

    await store.write('ambra.mnemonic', walletB);
    await l.loadSnapshot();
    expect(l.shownLeafAtoms(), isEmpty, reason: 'nothing of wallet A');
    held = {'bb': '5'};
    await readLive(walletB);
    await l.forget();
    await l.loadSnapshot();
    expect(l.shownLeafAtoms(), {'bb': BigInt.from(5)});

    await l.forget();
    await store.write('ambra.mnemonic', walletA);
    await l.loadSnapshot();
    expect(l.shownLeafAtoms(), {'aa': BigInt.from(980)});

    await l.forget();
    await LeafService.wipeKept(walletA);
    await l.loadSnapshot();
    expect(l.shownLeafAtoms(), isEmpty);
    await store.write('ambra.mnemonic', walletB);
    await l.loadSnapshot();
    expect(l.shownLeafAtoms(), {'bb': BigInt.from(5)}, reason: 'another wallet\'s is kept');
  });

  test('a reading taken with another operator is not shown', () async {
    await readLive(walletA);
    await l.forget();
    await store.write('ambra.leaves.operator', jsonEncode({...operator, 'server': 'http://other.test'}));
    await l.loadSnapshot();
    expect(l.shownLeafAtoms(), isEmpty);
  });

  test('a reading that answers after its wallet closed is neither kept nor taken', () async {
    l
      ..debugSession(walletA, '')
      ..operator = LeafOperator.fromJson(operator)
      ..open = true;
    final answer = Completer<String>();
    LeafService.debugLibrary = (cmd, args) => answer.future;
    final read = expectLater(l.run('balance'), throwsA(isA<LeafRefusal>()));
    await pumpEventQueue();
    await l.forget();
    answer.complete(jsonEncode({'result': {'held': held}}));
    await read;
    await l.loadSnapshot();
    expect(l.shownLeafAtoms(), isEmpty);
  });

  test('boards are kept for the wallet that made them, a manual one too', () async {
    await readLive(walletA);
    LeafService.debugLibrary = (cmd, args) async => jsonEncode({'result': {'txid': 'board-a'}});
    await l.run('board');
    expect(l.boardTxids, {'board-a'});
    await l.forget();
    expect(l.boardTxids, isEmpty);
    expect(await l.loadBoardTxids(walletA), {'board-a'});
    expect(await l.loadBoardTxids(walletB), isEmpty);
    await LeafService.wipeKept(walletA);
    expect(await l.loadBoardTxids(walletA), isEmpty);
  });
}
