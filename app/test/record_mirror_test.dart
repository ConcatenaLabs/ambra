// The cross-chain swap record and the moves into Lightning keep a second copy in a file (record_mirror.dart):
// found again after the secure storage is lost, only for the phrase that wrote it, gone with the record.

import 'dart:convert';
import 'dart:io';

import 'package:ambra/src/data/app_store.dart';
import 'package:ambra/src/data/channel_move_service.dart';
import 'package:ambra/src/data/funds_in_flight.dart';
import 'package:ambra/src/data/record_mirror.dart';
import 'package:ambra/src/data/secret_import/value_rule.dart' show StoreNames;
import 'package:ambra/src/data/trade_slots.dart';
import 'package:ambra/src/data/wallet_switch.dart';
import 'package:ambra/src/data/xchain_swap_service.dart';
import 'package:flutter_test/flutter_test.dart';

const _phraseA = 'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about';
const _phraseB = 'legal winner thank year wave sausage worth useful legal winner thank yellow';

class _Store implements AppStore {
  final Map<String, String> data = {};
  bool broken = false; // every read throws, as when the keystore key is lost
  @override
  Future<String?> read(String name) async {
    if (broken) throw StoreUnreadable(name, 'keystore key lost');
    return data[name];
  }

  @override
  Future<void> write(String name, String value) async {
    if (broken) throw StoreUnreadable(name, 'keystore key lost');
    data[name] = value;
  }

  @override
  Future<void> delete(String name) async => data.remove(name);
  @override
  Future<void> setAside(String name) async => data.remove(name);
}

class _Mirror implements TradeMirrorTarget {
  final Map<String, String> files = {};
  bool failWrite = false;
  bool failDelete = false;
  @override
  Future<String?> read(String k) async => files[k];
  @override
  Future<void> write(String k, String v) async {
    if (failWrite) throw const FileSystemException('disk');
    files[k] = v;
  }

  @override
  Future<void> delete(String k) async {
    if (failDelete) throw const FileSystemException('disk');
    files.remove(k);
  }
}

XchainSwapRecord _swap({XStep step = XStep.btcLocked, String? hash}) => XchainSwapRecord(
      step: step,
      seqAsset: 'cc' * 32,
      seqAmount: BigInt.from(1000),
      btcAmount: BigInt.from(5000),
      feeBtc: BigInt.from(10),
      secretHex: 'dd' * 32,
      hashHex: hash ?? 'ab' * 32,
      seqClaimPub: '02${'ee' * 32}',
      btcRefundPub: '03${'ff' * 32}',
      makerBtcClaimPub: '02${'11' * 32}',
      makerSeqRefundPub: '02${'22' * 32}',
      btcLocktime: 900000,
      seqLocktime: 800000,
      quoteId: 'courier:x',
      btcRedeemScript: 'a1',
      btcP2shAddress: '2Nabc',
      btcP2shSpkHex: 'a914',
    );

ChannelMove _move(String id) => ChannelMove(
      id: id,
      chain: 'seq',
      asset: 'cc' * 32,
      ticker: 'tSEQ',
      amountAtoms: '100',
      nodeKey: 'node-$id',
      pollPath: '/job/$id',
      startedMs: 1,
    );

void main() {
  final origStore = AppStore.instance;
  final origTarget = RecordMirror.target;
  final origOwner = RecordMirror.ownerOf;
  late _Store store;
  late _Mirror mirror;

  setUp(() {
    store = _Store()..data[StoreNames.phrase] = _phraseA;
    mirror = _Mirror();
    AppStore.instance = store;
    RecordMirror.target = mirror;
    RecordMirror.ownerOf = () async {
      final p = await AppStore.instance.read(StoreNames.phrase);
      return p == null ? null : RecordMirror.ownerOfPhrase(p);
    };
  });
  tearDown(() {
    AppStore.instance = origStore;
    RecordMirror.target = origTarget;
    RecordMirror.ownerOf = origOwner;
  });

  group('cross-chain swap', () {
    test('every save lands in both; a healthy read never needs the copy', () async {
      await XchainStore.save(_swap());
      expect(store.data[StoreNames.crossChain], isNotNull);
      expect(mirror.files[StoreNames.crossChain], contains('"owner"'));
      mirror.files[StoreNames.crossChain] = 'garbage';
      expect((await XchainStore.load())!.hashHex, 'ab' * 32);
    });

    test('keystore lost, same phrase set up again: the swap is found, resumable and refundable', () async {
      final rec = _swap(step: XStep.btcLocked)..seqLeg = null;
      await XchainStore.save(rec);
      // lost keystore: everything in secure storage gone, the phrase restored again
      store.data
        ..clear()
        ..[StoreNames.phrase] = _phraseA;
      final r = (await XchainStore.load())!;
      expect(r.secretHex, 'dd' * 32);
      expect(r.btcRedeemScript, 'a1');
      expect((await XchainStore.inFlightWithFunds())!.hashHex, 'ab' * 32);
      expect(store.data[StoreNames.crossChain], isNotNull, reason: 'written back over nothing');
      expect(await fundsInFlight(), anyElement(contains('cross-chain swap')));
    });

    test('secure storage unreadable but the phrase readable: the copy serves, nothing is written over', () async {
      await XchainStore.save(_swap());
      final before = store.data[StoreNames.crossChain];
      final reads = <String>[];
      AppStore.instance = _Flaky(store, StoreNames.crossChain, reads);
      expect((await XchainStore.load())!.hashHex, 'ab' * 32);
      expect(store.data[StoreNames.crossChain], before);
    });

    test('another phrase never reads, adopts or confuses it', () async {
      await XchainStore.save(_swap());
      store.data
        ..clear()
        ..[StoreNames.phrase] = _phraseB;
      expect(await XchainStore.load(), isNull);
      expect(await XchainStore.inFlightWithFunds(), isNull);
      expect(store.data.containsKey(StoreNames.crossChain), isFalse);
      // and the error of an unreadable store stands, rather than the other wallet's copy
      store.broken = true;
      store.data[StoreNames.phrase] = _phraseB;
      await expectLater(XchainStore.load(), throwsA(isA<StoreUnreadable>()));
    });

    test('no readable phrase: no copy is read, the store error stands', () async {
      await XchainStore.save(_swap());
      store.broken = true; // phrase unreadable too
      await expectLater(XchainStore.load(), throwsA(isA<StoreUnreadable>()));
    });

    test('corrupt, foreign-shaped or missing copies are ignored; healthy reads are untouched', () async {
      for (final junk in ['', 'garbage', '[]', '{"owner":1}', '{"owner":"x","value":"{}"}']) {
        mirror.files[StoreNames.crossChain] = junk;
        expect(await XchainStore.load(), isNull, reason: junk);
      }
      mirror.files.clear();
      expect(await XchainStore.load(), isNull);
      store.broken = true;
      await expectLater(XchainStore.load(), throwsA(isA<StoreUnreadable>()));
      store.broken = false;
      await XchainStore.save(_swap());
      mirror.files[StoreNames.crossChain] = 'garbage';
      expect(await XchainStore.load(), isNotNull);
    });

    test('a failing mirror never fails a save; a record whose secure copy is undecodable stays unreadable', () async {
      mirror.failWrite = true;
      await XchainStore.save(_swap());
      expect(await XchainStore.load(), isNotNull);
      store.data[StoreNames.crossChain] = '{not json';
      await expectLater(XchainStore.load(), throwsA(isA<StoreUnreadable>()));
    });

    test('clear removes both; a failing copy delete does not stop the record going', () async {
      await XchainStore.save(_swap());
      await XchainStore.clear();
      expect(store.data.containsKey(StoreNames.crossChain), isFalse);
      expect(mirror.files.containsKey(StoreNames.crossChain), isFalse);
      expect(await XchainStore.load(), isNull);
      await XchainStore.save(_swap());
      mirror.failDelete = true;
      await XchainStore.clear();
      expect(store.data.containsKey(StoreNames.crossChain), isFalse);
      // the copy could not be unlinked: a cleared marker replaced it, so a reload never resurrects the swap
      expect(mirror.files[StoreNames.crossChain], contains('"cleared"'));
      mirror.failDelete = false;
      expect(await XchainStore.load(), isNull);
      expect(store.data.containsKey(StoreNames.crossChain), isFalse, reason: 'nothing written back');
    });

    test('copy delete AND marker write both fail: clear throws and leaves secure storage alone', () async {
      await XchainStore.save(_swap());
      mirror.failDelete = true;
      mirror.failWrite = true;
      await expectLater(XchainStore.clear(), throwsA(isA<FileSystemException>()));
      expect(store.data[StoreNames.crossChain], isNotNull);
      expect(mirror.files[StoreNames.crossChain], isNotNull);
      mirror.failDelete = false;
      mirror.failWrite = false;
      expect((await XchainStore.load())!.hashHex, 'ab' * 32, reason: 'still the live record, not a ghost');
    });

    test('a record from before the update gets its copy on read, and survives a lost keystore', () async {
      store.data[StoreNames.crossChain] = jsonEncode(_swap().toJson()); // secure storage only, no file
      expect(mirror.files, isEmpty);
      expect((await XchainStore.load())!.hashHex, 'ab' * 32);
      expect(mirror.files[StoreNames.crossChain], contains('"owner"'));
      store.data
        ..clear()
        ..[StoreNames.phrase] = _phraseA;
      expect((await XchainStore.load())!.secretHex, 'dd' * 32);
      store.broken = false;
    });

    test('a failing mirror never fails a healthy read while backfilling', () async {
      store.data[StoreNames.crossChain] = jsonEncode(_swap().toJson());
      mirror.failWrite = true;
      expect(await XchainStore.load(), isNotNull);
    });

    test('phrase spacing and case do not change the owner', () async {
      store.data[StoreNames.phrase] = 'Abandon  abandon\nabandon abandon abandon abandon abandon abandon '
          'abandon abandon abandon  ABOUT ';
      await XchainStore.save(_swap());
      store.data
        ..clear()
        ..[StoreNames.phrase] = _phraseA;
      expect((await XchainStore.load())!.hashHex, 'ab' * 32);
      expect(RecordMirror.ownerOfPhrase('word1  word2\nword3'), RecordMirror.ownerOfPhrase('word1 word2 word3'));
    });
  });

  group('moves into Lightning', () {
    test('keystore lost, same phrase again: the move is found; removing the last one deletes the copy', () async {
      await ChannelMoveStore.put(_move('a'));
      await ChannelMoveStore.put(_move('b'));
      store.data
        ..clear()
        ..[StoreNames.phrase] = _phraseA;
      expect((await ChannelMoveStore.list()).map((e) => e.id).toSet(), {'a', 'b'});
      expect(await fundsInFlight(), anyElement(contains('channel move')));
      await ChannelMoveStore.remove('a', reason: 'test');
      expect((await ChannelMoveStore.list()).single.id, 'b');
      expect(mirror.files[StoreNames.channelMoves], contains('"owner"'));
      await ChannelMoveStore.remove('b', reason: 'test');
      expect(mirror.files.containsKey(StoreNames.channelMoves), isFalse);
      expect(store.data.containsKey(StoreNames.channelMoves), isFalse);
      expect(await ChannelMoveStore.list(), isEmpty);
    });

    test('another phrase finds nothing; a corrupt copy is ignored', () async {
      await ChannelMoveStore.put(_move('a'));
      store.data
        ..clear()
        ..[StoreNames.phrase] = _phraseB;
      expect(await ChannelMoveStore.list(), isEmpty);
      store.data[StoreNames.phrase] = _phraseA;
      mirror.files[StoreNames.channelMoves] = '{"v":1';
      expect(await ChannelMoveStore.list(), isEmpty);
    });
  });

  group('wallet removal and switch', () {
    test('wipeAll removes every copy', () async {
      await XchainStore.save(_swap());
      await ChannelMoveStore.put(_move('a'));
      await RecordMirror.wipeAll();
      expect(mirror.files, isEmpty);
    });

    test('dropForeign: the open phrase keeps its copies, another phrase\'s go; an unreadable phrase touches nothing', () async {
      await XchainStore.save(_swap());
      await ChannelMoveStore.put(_move('a'));
      await forgetOpenWallet();
      expect(mirror.files.length, 2);
      store.broken = true;
      await forgetOpenWallet();
      expect(mirror.files.length, 2);
      store.broken = false;
      store.data[StoreNames.phrase] = _phraseB;
      await forgetOpenWallet();
      expect(mirror.files, isEmpty);
    });
  });

  test('the Android backup rules keep the app\'s files out', () {
    for (final f in ['backup_rules.xml', 'data_extraction_rules.xml']) {
      final x = File('android/app/src/main/res/xml/$f').readAsStringSync();
      expect(x, contains('<exclude domain="root" path="." />'));
      expect(x, contains('<exclude domain="file" path="." />'));
    }
  });
}

/// A store whose read of one name fails, the rest served by [_inner].
class _Flaky implements AppStore {
  _Flaky(this._inner, this._name, this.reads);
  final _Store _inner;
  final String _name;
  final List<String> reads;
  @override
  Future<String?> read(String name) async {
    reads.add(name);
    if (name == _name) throw StoreUnreadable(name, 'does not open');
    return _inner.read(name);
  }

  @override
  Future<void> write(String name, String value) async => fail('written over an unreadable value');
  @override
  Future<void> delete(String name) => _inner.delete(name);
  @override
  Future<void> setAside(String name) => _inner.setAside(name);
}
