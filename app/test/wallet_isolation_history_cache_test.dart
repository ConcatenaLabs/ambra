// What is kept and shown of one wallet never reaches another: an answer, a write or a list that
// finishes after its wallet was switched or removed changes nothing.
import 'dart:async';
import 'dart:convert';

import 'package:ambra/src/data/app_store.dart';
import 'package:ambra/src/data/default_words.dart';
import 'package:ambra/src/data/hidden_assets.dart';
import 'package:ambra/src/data/leaf_service.dart';
import 'package:ambra/src/data/wallet_cache.dart';
import 'package:ambra/src/data/wallet_switch.dart' show walletGeneration;
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:ambra/src/screens/history_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'support/mem_store.dart';

const walletA = 'wallet a phrase', walletB = 'wallet b phrase';
const operator = {'server': 'http://operator.test', 'node_url': 'http://node.test'};
final tagA = HiddenAssets.fingerprintOf(walletA), tagB = HiddenAssets.fingerprintOf(walletB);

/// Preferences whose write of a key holding [hold] waits for [release].
class _GatedPrefs extends InMemorySharedPreferencesStore {
  _GatedPrefs() : super.empty();
  String? hold;
  Completer<void> writing = Completer<void>(), release = Completer<void>();

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (hold != null && key.contains(hold!)) {
      writing.complete();
      await release.future;
    }
    return super.setValue(valueType, key, value);
  }
}

class _Core implements RustLibApi {
  final asked = <String, List<Completer<List<core.TxRow>>>>{};

  @override
  Future<List<core.TxRow>> crateApiWalletTransactions({required String mnemonic, required String esploraUrl}) {
    final c = Completer<List<core.TxRow>>();
    (asked[mnemonic] ??= []).add(c);
    return c.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError('${invocation.memberName}');
}

core.TxRow _tx(String id, String kind) => core.TxRow(
      txid: id * 64,
      height: 10,
      kind: kind,
      fee: BigInt.zero,
      feeAsset: '',
      deltas: [core.AssetDelta(assetId: 'ab' * 32, atoms: kind == 'outgoing' ? '-100000000' : '100000000')],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final l = LeafService.instance;
  final mock = _Core();
  late MemStore store;
  late AppStore before;
  late _GatedPrefs prefs;

  setUpAll(() => RustLib.initMock(api: mock));

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    SharedPreferencesStorePlatform.instance = prefs = _GatedPrefs();
    before = AppStore.instance;
    store = MemStore({'ambra.mnemonic': walletA, 'ambra.leaves.operator': jsonEncode(operator)});
    AppStore.instance = store;
    mock.asked.clear();
    LeafService.debugClose = () {};
  });

  tearDown(() async {
    await l.forget();
    LeafService.debugLibrary = null;
    LeafService.debugClose = null;
    AppStore.instance = before;
  });

  void openLeaves(String wallet) => l
    ..debugSession(wallet, '')
    ..operator = LeafOperator.fromJson(operator)
    ..joined = true
    ..open = true;

  Future<Set<String>> keys() async {
    final p = await SharedPreferences.getInstance();
    await p.reload();
    return p.getKeys();
  }

  for (final removed in [false, true]) {
    test('a board answered after its wallet was ${removed ? 'removed' : 'switched'} is kept nowhere', () async {
      openLeaves(walletA);
      final answer = Completer<String>();
      LeafService.debugLibrary = (cmd, args) => answer.future;
      final made = l.run('board');
      await pumpEventQueue();
      await l.forget();
      if (removed) await LeafService.wipeKept(walletA);
      await store.write('ambra.mnemonic', walletB);
      openLeaves(walletB);
      answer.complete(jsonEncode({'result': {'txid': 'board-a'}}));
      await made;
      expect(l.boardTxids, isEmpty);
      expect((await keys()).where((k) => k.startsWith('ambra.leaves.boardTxids')), isEmpty);
    });
  }

  test('boards are not read from a leaf wallet still open under another phrase', () async {
    openLeaves(walletA);
    LeafService.debugLibrary = (cmd, args) async => jsonEncode({
          'result': [
            {'server': {'txid': 'board-a'}}
          ]
        });
    await store.write('ambra.mnemonic', walletB);
    expect(await l.boardTransactions(), isEmpty);
    expect(await l.loadBoardTxids(walletB), isEmpty);
  });

  for (final viaRefresh in [false, true]) {
    test('a wallet removed while its figures are written keeps none, and takes no balance'
        '${viaRefresh ? ' (refresh)' : ''}', () async {
      openLeaves(walletA);
      LeafService.debugLibrary = (cmd, args) async => jsonEncode({
            'result': cmd == 'balance' ? {'held': {'aa': '980'}} : null
          });
      prefs.hold = 'ambra.leaves.snapshot.';
      final Future<void> read = viaRefresh
          ? l.refresh()
          : expectLater(l.run('balance'), throwsA(isA<LeafRefusal>()));
      await prefs.writing.future;
      await l.forget();
      final wiped = LeafService.wipeKept(walletA);
      await pumpEventQueue();
      final next = <String, dynamic>{'held': {'bb': '5'}};
      l.balance = next;
      prefs.release.complete();
      await read;
      await wiped;
      expect(l.balance, same(next));
      expect((await keys()).where((k) => k.startsWith('ambra.leaves.snapshot')), isEmpty);
    });
  }

  test('a board list kept for no wallet is dropped, never given to the one that reads', () async {
    final p = await SharedPreferences.getInstance();
    await p.setStringList('ambra.leaves.boardTxids', ['whose']);
    expect(await l.loadBoardTxids(walletB), isEmpty);
    expect(await l.loadBoardTxids(walletA), isEmpty);
    expect((await keys()).where((k) => k.startsWith('ambra.leaves.boardTxids')), isEmpty);
  });

  test('kept transactions are each wallet\'s own, and a clearing outlasts a write in flight', () async {
    await WalletCache.saveTxs(tagA, [_tx('1', 'outgoing')], current: () => true);
    expect(await WalletCache.loadTxs(tagB), isNull);
    var current = true;
    prefs.hold = 'ambra.cache.txs.';
    final write = WalletCache.saveTxs(tagA, [_tx('2', 'outgoing')], current: () => current);
    await prefs.writing.future;
    current = false;
    final cleared = WalletCache.clear();
    await pumpEventQueue();
    prefs.release.complete();
    await write;
    await cleared;
    await WalletCache.saveTxs(tagA, [_tx('3', 'outgoing')], current: () => current);
    expect((await keys()).where((k) => k.contains('ambra.cache.txs')), isEmpty);
  });

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 5; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  Widget history(bool active) => MaterialApp(home: Scaffold(body: HistoryTab(isActive: active)));

  Future<void> switchToB() async {
    walletGeneration++;
    await store.write('ambra.mnemonic', walletB);
    await WalletCache.clear();
  }

  testWidgets('a list answered after a switch is neither shown nor kept', (t) async {
    await t.pumpWidget(history(false));
    await settle(t);
    await switchToB();
    mock.asked[walletA]!.single.complete([_tx('1', 'outgoing')]);
    await settle(t);
    expect(find.text(DefaultWords.rowSent), findsNothing);
    expect(await WalletCache.loadTxs(tagA), isNull);
    expect(await WalletCache.loadTxs(tagB), isNull);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('the next wallet\'s list is not overwritten by a late one', (t) async {
    await t.pumpWidget(history(false));
    await settle(t);
    await switchToB();
    await t.pumpWidget(history(true));
    await settle(t);
    mock.asked[walletB]!.single.complete([_tx('2', 'incoming')]);
    await settle(t);
    mock.asked[walletA]!.single.complete([_tx('1', 'outgoing')]);
    await settle(t);
    expect(find.text(DefaultWords.rowReceived), findsOneWidget);
    expect(find.text(DefaultWords.rowSent), findsNothing);
    expect((await WalletCache.loadTxs(tagB))!.single.txid, '2' * 64);
    expect(await WalletCache.loadTxs(tagA), isNull);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a list answered after History is gone is not kept', (t) async {
    await t.pumpWidget(history(false));
    await settle(t);
    await t.pumpWidget(const SizedBox.shrink());
    mock.asked[walletA]!.single.complete([_tx('1', 'outgoing')]);
    await settle(t);
    expect(await WalletCache.loadTxs(tagA), isNull);
  });
}
