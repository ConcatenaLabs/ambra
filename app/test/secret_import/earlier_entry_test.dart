// earlier_entry_test.dart: ambra#300 through the start as the app runs it (SecretStart.run), over a fake of
// the store plugin. The earlier storage holds values of encrypted-mode stores twice: in its encrypted part,
// and under their readable names in its fallback store, as an earlier version left them in a start where the
// encrypted part did not open. The released app's next healthy start would move each readable one over the
// encrypted one (flutter_secure_storage 9.2.4, `checkAndMigrateToEncrypted`). The start:
// - keeps the encrypted values live, each readable one beside them under a name of its own, and says so, in the
//   log by name only, never a value;
// - never calls the storage plugin, and of the earlier files only reads: its move never runs;
// - writes in one commit: killed there, nothing is written and the next start does the same import;
// - lists each copy kept aside on Found on this phone by its kind, never its value, and More says one is there;
//   coming back from the screen, More counts again, so a Hide shows at once;
// - says, on that screen and in More's line, no word default mode forbids.

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, File;

import 'package:ambra/src/data/app_store.dart';
import 'package:ambra/src/data/secret_import/secret_start.dart';
import 'package:ambra/src/data/secret_import/value_rule.dart';
import 'package:ambra/src/screens/found_again_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/forbidden_words.dart';
import '../support/secret_import/released_phone.dart' show kPhraseA, kPhraseB;

const _site = '${StoreNames.sitesPrefix}default';
const _pluginChannel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
const _store = MethodChannel('ambra/secret_store');

class Killed implements Exception {}

/// The earlier storage as the reader returns it: each value with whether it sits in the encrypted part.
Map<String, Object?> _earlierFiles(List<(String, String, bool)> values) => {
      'present': true,
      'espOpens': true,
      'source': 'MAIN',
      'values': [
        for (final (n, v, esp) in values) {'name': n, 'esp': esp, 'value': v, 'moved': true},
      ],
      'unread': const [],
      'mirrors': const {},
      'files': const {'FlutterSecureStorage.xml': 'h'},
    };

/// The phone of the issue: a wallet, its app lock, its leaf wallet and a site pairing in the encrypted part;
/// a fallback start of an earlier version wrote the lock, the leaf wallet and the pairing again.
final _issuePhone = [
  (StoreNames.phrase, kPhraseA, true),
  (StoreNames.lock, '1', true),
  (StoreNames.leafOperator, '{"op":"one"}', true),
  (StoreNames.leafPassword, 'pw-one', true),
  (_site, '[1]', true),
  (StoreNames.lock, '0', false),
  (StoreNames.leafOperator, '{"op":"three"}', false),
  (StoreNames.leafPassword, 'pw-three', false),
  (_site, '[2]', false),
];

/// The store plugin over one phone: no store until the import's commit makes one. [killImport]: the process
/// dies at the import's commit (before it lands), and every call after that fails as in a dead process.
class FakeStore {
  FakeStore(this.files);
  final Map<String, Object?> files;
  Map<String, String>? current;
  bool killImport = false;
  bool dead = false;
  final calls = <String>[];

  Future<Object?> handle(MethodCall call) async {
    if (dead) throw Killed();
    calls.add(call.method);
    final a = (call.arguments as Map?)?.cast<String, Object?>() ?? const {};
    final cur = current;
    switch (call.method) {
      case 'recoverAtStart':
      case 'open':
        return null;
      case 'startFacts':
        return {
          'staging': false,
          'secure': cur != null,
          'aside': false,
          'importing': false,
          'current': cur == null ? null : {'opens': true, 'names': (cur.keys.toList()..sort()), 'asides': const [], 'damaged': const []},
          'others': const [],
        };
      case 'readPluginFiles':
        return files;
      case 'pluginFileCount':
        return 1;
      case 'pluginFingerprints':
        return const {'FlutterSecureStorage.xml': 'h'};
      case 'importCommit':
        if (killImport) {
          dead = true;
          throw Killed();
        }
        current = {
          '${ImportNames.filePrefix}FlutterSecureStorage.xml': jsonEncode(files),
          ...(a['values'] as Map).cast<String, String>(),
          ImportNames.done: a['done'] as String,
        };
        return null;
      case 'names':
        return (cur!.keys.toList()..sort());
      case 'read':
        if (cur == null) throw PlatformException(code: 'no_store');
        return cur[a['name']];
      case 'write':
        cur![a['name'] as String] = a['value'] as String;
        return null;
      case 'commit':
        cur!.addAll((a['writes'] as Map).cast<String, String>());
        for (final n in (a['deletes'] as List).cast<String>()) {
          cur.remove(n);
        }
        return null;
    }
    throw PlatformException(code: 'failed', message: 'the fake has no ${call.method}');
  }
}

/// What a start reads of the earlier files: none of these changes them.
const _readsOfTheEarlierFiles = {'readPluginFiles', 'pluginFileCount', 'pluginFingerprints'};

/// Every call a start may make: those reads, and Ambra's own store (the import's commit keeps copies of the
/// earlier files in it). Nothing else, so nothing writes, renames or loads the earlier files.
const _startMayCall = {..._readsOfTheEarlierFiles, 'recoverAtStart', 'open', 'startFacts', 'importCommit', 'names', 'read', 'write', 'commit'};

late FakeStore _fake;
late List<MethodCall> _pluginCalls;

void _install(FakeStore fake) {
  _fake = fake;
  _pluginCalls = [];
  final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  m.setMockMethodCallHandler(_store, (c) => _fake.handle(c));
  // Anything that reached the storage plugin would run its move on a phone: it must never be called.
  m.setMockMethodCallHandler(_pluginChannel, (c) async {
    _pluginCalls.add(c);
    return null;
  });
}

/// One start; the `[ambra-store]` lines it printed.
Future<(StartOutcome, List<String>)> _start() async {
  final lines = <String>[];
  final o = await runZoned(
    () => SecretStart.runSafely(),
    zoneSpecification: ZoneSpecification(print: (self, parent, zone, line) {
      if (line.startsWith('[ambra-store]')) lines.add(line);
    }),
  );
  return (o, lines);
}

/// The issue's phone, and a record list and a trade list held twice: a resting order and a swap the encrypted
/// part holds, and in the fallback store a newer step of that swap and a record of each kind besides.
final _recordsPhone = [
  ..._issuePhone,
  (StoreNames.placedOrders, '[{"covTxid":"a","covVout":0}]', true),
  (StoreNames.placedOrders, '[{"covTxid":"b","covVout":0}]', false),
  ('ambra.subswaps', '[{"id":"a","v":1}]', true),
  ('ambra.subswaps', '[{"id":"a","v":2},{"id":"b","v":3}]', false),
];

/// Every text on screen now.
List<String> _texts(WidgetTester tester) => [
      for (final t in tester.widgetList<Text>(find.byType(Text))) t.data ?? t.textSpan?.toPlainText() ?? '',
    ];

/// Hides every card on Found on this phone, each after the person confirms.
Future<void> _hideAll(WidgetTester tester) async {
  while (find.text('Hide').evaluate().isNotEmpty) {
    await tester.tap(find.text('Hide').first);
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Hide')));
    await tester.pumpAndSettle();
  }
  expect(find.text('Nothing is waiting here.'), findsOneWidget);
}

/// More's Wallet card as it is on a phone with Ambra's own store: the way to Found on this phone, and the line.
Widget _moreWalletCard() => MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => Column(children: [
            TextButton(onPressed: () => openFoundOnThisPhone(context), child: const Text('Found on this phone')),
            const EarlierEntriesLine(top: 10),
          ]),
        ),
      ),
    );

Map<String, Map<String, Object?>> _kept(Map<String, String> store) => {
      for (final e in store.entries)
        if (e.key.startsWith(ImportNames.keptPrefix)) e.key: (jsonDecode(e.value) as Map).cast<String, Object?>(),
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.resetStatic();
    SharedPreferences.setMockInitialValues({});
    EarlierEntriesLine.ownStore = () => true;
  });

  tearDown(() {
    EarlierEntriesLine.ownStore = () => false;
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(_store, null);
    m.setMockMethodCallHandler(_pluginChannel, null);
  });

  test('the encrypted values stay live, each earlier entry is kept beside under its own name, and the start says so', () async {
    _install(FakeStore(_earlierFiles(_issuePhone)));
    final (o, log) = await _start();
    final store = _fake.current!;
    expect(o.row.number, 13, reason: 'the wallet opens');
    expect(store[StoreNames.phrase], kPhraseA);
    expect(store[StoreNames.lock], '1');
    expect(store[StoreNames.leafOperator], '{"op":"one"}');
    expect(store[StoreNames.leafPassword], 'pw-one');
    expect(store[_site], '[1]');

    final kept = _kept(store);
    expect({for (final k in kept.values) k['store']: (k['value'], k['from'], k['id'], k['earlier'])}, {
      StoreNames.lock: ('0', 'readable', null, true),
      StoreNames.leafOperator: ('{"op":"three"}', 'readable', null, true),
      StoreNames.leafPassword: ('pw-three', 'readable', null, true),
      _site: ('[2]', 'readable', null, true),
    });
    expect(kept.keys.toSet().length, 4, reason: 'one name each');
    expect(jsonDecode(store[ImportNames.notices]!), contains(Notice.earlierEntryKept.name));

    // The log names what was kept, never a value.
    expect(log.where((l) => l.contains('held twice')), hasLength(1));
    final line = log.singleWhere((l) => l.contains('held twice'));
    for (final n in [StoreNames.lock, StoreNames.leafOperator, StoreNames.leafPassword, _site]) {
      expect(line, contains(n));
    }
    for (final secret in ['pw-one', 'pw-three', '"op"', '[1]', '[2]', 'abandon']) {
      expect(line, isNot(contains(secret)));
    }
  });

  test('the start never calls the storage plugin, and of the earlier files only reads', () async {
    _install(FakeStore(_earlierFiles(_issuePhone)));
    await _start();
    await _start(); // a second start, with the store made
    expect(_pluginCalls, isEmpty, reason: 'its move would put each readable entry over the encrypted one');
    expect(_fake.calls.toSet().difference(_startMayCall), isEmpty);
    expect(_fake.calls.toSet().intersection(_readsOfTheEarlierFiles), isNotEmpty, reason: 'the files were read');
  });

  test('killed at the import\'s commit: nothing is written, nothing is lost, and the next start does the same import', () async {
    final files = _earlierFiles(_issuePhone);
    final before = jsonEncode(files);
    final killed = FakeStore(files)..killImport = true;
    _install(killed);
    await _start();
    expect(killed.current, isNull, reason: 'the commit did not land: no store, nothing half written');
    expect(jsonEncode(files), before, reason: 'the earlier files are as they were: both copies of every value');

    final again = FakeStore(files);
    _install(again);
    await _start();
    final clean = FakeStore(_earlierFiles(_issuePhone));
    _install(clean);
    await _start();
    String strip(Map<String, String> s) => jsonEncode({
          for (final e in s.entries)
            if (e.key != ImportNames.done) e.key: e.value,
        });
    expect(strip(again.current!), strip(clean.current!));
    expect(again.current![StoreNames.phrase], kPhraseA);
  });

  test('nothing encrypted under the names: the readable values are live, as the move makes them, and nothing is said', () async {
    _install(FakeStore(_earlierFiles([
      (StoreNames.phrase, kPhraseA, true),
      (StoreNames.leafPassword, 'pw-three', false),
      (_site, '[2]', false),
    ])));
    final (_, log) = await _start();
    expect(_fake.current![StoreNames.leafPassword], 'pw-three');
    expect(_fake.current![_site], '[2]');
    expect(_kept(_fake.current!), isEmpty);
    expect(log.where((l) => l.contains('held twice')), isEmpty);
    expect(await earlierEntries(), isEmpty);
  });

  test('two phrases: nothing opens until the person picks, and the encrypted one is offered, not replaced', () async {
    _install(FakeStore(_earlierFiles([
      (StoreNames.phrase, kPhraseA, true),
      (StoreNames.phrase, kPhraseB, false),
    ])));
    final (o, _) = await _start();
    expect(o.row.number, 12);
    expect(_fake.current![StoreNames.phrase], isNull);
    expect(o.choices.map((c) => (c.phrase, c.from)).toSet(), {(kPhraseA, Source.encrypted), (kPhraseB, Source.readable)});
  });

  test('every copy kept aside is listed with its kind, and its kind in words', () async {
    _install(FakeStore(_earlierFiles(_issuePhone)));
    await _start();
    final entries = await earlierEntries();
    expect(entries.map((e) => e.store).toSet(), {StoreNames.lock, StoreNames.leafOperator, StoreNames.leafPassword, _site});
    expect(entries.map((e) => earlierEntryTitle(e.store)).toSet(), {
      'An earlier app lock setting',
      'An earlier wallet connection setting',
      'An earlier connection password',
      'Earlier site pairings',
    });
  });

  testWidgets('the screen shows the kinds, never the values; Hide hides one and keeps it in the store', (tester) async {
    _install(FakeStore(_earlierFiles(_issuePhone)));
    await tester.runAsync(_start);
    final keptBefore = _kept(_fake.current!);
    // Tall enough that every card is laid out.
    tester.view.physicalSize = const Size(1200, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: FoundAgainScreen()));
    await tester.pumpAndSettle();
    expect(find.text('An earlier app lock setting'), findsOneWidget);
    expect(find.text('An earlier wallet connection setting'), findsOneWidget);
    expect(find.text('An earlier connection password'), findsOneWidget);
    expect(find.text('Earlier site pairings'), findsOneWidget);
    expect(find.text('Nothing is waiting here.'), findsNothing);
    for (final secret in ['pw-one', 'pw-three', '"op"', '[1]', '[2]', 'readable']) {
      expect(find.textContaining(secret), findsNothing, reason: 'no value is shown: $secret');
    }

    final card = find.ancestor(of: find.text('An earlier connection password'), matching: find.byType(Column)).first;
    await tester.tap(find.descendant(of: card, matching: find.text('Hide')));
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Hide')));
    await tester.pumpAndSettle();
    expect(find.text('An earlier connection password'), findsNothing);
    expect(find.text('An earlier app lock setting'), findsOneWidget);
    expect(_kept(_fake.current!), keptBefore, reason: 'hidden, not deleted');
  });

  testWidgets('More says an earlier copy is kept, and Review opens Found on this phone', (tester) async {
    _install(FakeStore(_earlierFiles(_issuePhone)));
    await tester.runAsync(_start);
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: EarlierEntriesLine())));
    await tester.pumpAndSettle();
    expect(find.textContaining('Ambra found 4 earlier copies of settings or records on this phone'), findsOneWidget);
    await tester.tap(find.text('Review'));
    await tester.pumpAndSettle();
    expect(find.byType(FoundAgainScreen), findsOneWidget);
    expect(find.text('An earlier app lock setting'), findsOneWidget);
  });

  testWidgets('a record list held twice: its earlier copy is listed by its kind, and its records are on the screen', (tester) async {
    _install(FakeStore(_earlierFiles(_recordsPhone)));
    await tester.runAsync(_start);
    final store = _fake.current!;
    expect(store[StoreNames.placedOrders], '[{"covTxid":"a","covVout":0}]');
    expect(store['ambra.subswaps'], '[{"id":"a","v":1}]');
    expect((await tester.runAsync(earlierEntries))!.map((e) => e.store).toSet(),
        {StoreNames.lock, StoreNames.leafOperator, StoreNames.leafPassword, _site, StoreNames.placedOrders, 'ambra.subswaps'});
    final before = AppStore.instance;
    AppStore.instance = SecretStoreAppStore();
    addTearDown(() => AppStore.instance = before);
    tester.view.physicalSize = const Size(1200, 6000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: FoundAgainScreen()));
    await tester.pumpAndSettle();
    expect(find.text('An earlier copy of your resting orders'), findsOneWidget);
    expect(find.text('An earlier copy of your swaps'), findsOneWidget);
    expect(find.text('A swap · a'), findsOneWidget, reason: 'live, with its newer step kept beside it');
    expect(find.text('A swap · b'), findsOneWidget, reason: 'found again: it can be resumed');
    expect(find.text('A resting order · b:0'), findsOneWidget);
  });

  testWidgets('every word Found on this phone and More\'s line show is a default-mode word', (tester) async {
    _install(FakeStore(_earlierFiles(_recordsPhone)));
    await tester.runAsync(_start);
    final before = AppStore.instance;
    AppStore.instance = SecretStoreAppStore();
    addTearDown(() => AppStore.instance = before);
    tester.view.physicalSize = const Size(1200, 6000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final seen = <String>[];
    await tester.pumpWidget(_moreWalletCard());
    await tester.pumpAndSettle();
    seen.addAll(_texts(tester));
    await tester.tap(find.text('Review'));
    await tester.pumpAndSettle();
    seen.addAll(_texts(tester));
    // The card of a record that may hold coins warns before it hides; the others do not.
    for (final card in ['A swap · b', 'An earlier app lock setting']) {
      final column = find.ancestor(of: find.text(card), matching: find.byType(Column)).first;
      await tester.tap(find.descendant(of: column, matching: find.text('Hide')));
      await tester.pumpAndSettle();
      seen.addAll(_texts(tester));
      await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Cancel')));
      await tester.pumpAndSettle();
    }
    // One of each: the line for a single copy kept.
    await _hideAll(tester);
    seen.addAll(_texts(tester));
    expect(seen, containsAll(['An earlier connection password', 'An earlier copy of your swaps', 'Hide this record?', 'Nothing is waiting here.']));
    expect(seen.where((t) => t.contains('collect or refund')), isNotEmpty, reason: 'the warning was read');
    for (final t in seen.toSet()) {
      expect(forbiddenIn(t), isEmpty, reason: '"$t"');
    }
  });

  testWidgets('every earlier copy hidden, then back: More\'s line is gone at once, through Review', (tester) async {
    _install(FakeStore(_earlierFiles(_issuePhone)));
    await tester.runAsync(_start);
    tester.view.physicalSize = const Size(1200, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_moreWalletCard());
    await tester.pumpAndSettle();
    expect(find.textContaining('Ambra found 4 earlier copies'), findsOneWidget);
    await tester.tap(find.text('Review'));
    await tester.pumpAndSettle();
    await _hideAll(tester);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byType(FoundAgainScreen), findsNothing);
    expect(find.textContaining('Ambra found'), findsNothing, reason: 'nothing is kept aside unhidden any more');
    expect(find.text('Review'), findsNothing);
    expect(_kept(_fake.current!), hasLength(4), reason: 'hidden, not deleted');
  });

  testWidgets('every earlier copy hidden, then back: More\'s line is gone at once, through Found on this phone', (tester) async {
    _install(FakeStore(_earlierFiles(_issuePhone)));
    await tester.runAsync(_start);
    tester.view.physicalSize = const Size(1200, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_moreWalletCard());
    await tester.pumpAndSettle();
    expect(find.textContaining('Ambra found 4 earlier copies'), findsOneWidget);
    await tester.tap(find.text('Found on this phone'));
    await tester.pumpAndSettle();
    // One hidden: back, and the line counts three.
    await tester.tap(find.text('Hide').first);
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Hide')));
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.textContaining('Ambra found 3 earlier copies'), findsOneWidget);
    // The rest hidden: back, and the line is gone.
    await tester.tap(find.text('Found on this phone'));
    await tester.pumpAndSettle();
    await _hideAll(tester);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.textContaining('Ambra found'), findsNothing);
  });

  test('every way to Found on this phone goes through openFoundOnThisPhone, so every count is taken again', () {
    for (final f in Directory('lib').listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart'))) {
      final code = f.readAsStringSync().replaceAll(RegExp(r'//[^\n]*'), '');
      final opens = RegExp(r'\bFoundAgainScreen\(\)').allMatches(code).length;
      if (f.path.endsWith('found_again_screen.dart')) {
        expect(opens, 1, reason: 'built once, in openFoundOnThisPhone');
        expect(code, contains('foundOnThisPhoneClosed.value++'));
      } else {
        expect(opens, 0, reason: '${f.path} opens the screen itself');
      }
    }
    final shell = File('lib/src/screens/shell.dart').readAsStringSync();
    final button = shell.indexOf("label: 'Found on this phone'");
    expect(shell.indexOf('onPressed: () => openFoundOnThisPhone(context)', button) - button, lessThan(200));
    final swaps = File('lib/src/screens/swap_screen.dart').readAsStringSync();
    expect(swaps, contains('foundOnThisPhoneClosed.addListener(_load)'));
    final screen = File('lib/src/screens/found_again_screen.dart').readAsStringSync();
    expect(RegExp(r'foundOnThisPhoneClosed\.addListener\(_load\)').allMatches(screen).length, 1, reason: 'More\'s line counts again');
  });

  test('More shows the line in its Wallet card, beside Found on this phone', () {
    final shell = File('lib/src/screens/shell.dart').readAsStringSync();
    final found = shell.indexOf("label: 'Found on this phone'");
    final line = shell.indexOf('const EarlierEntriesLine(', found);
    expect(found, greaterThan(0));
    expect(line, greaterThan(found));
    expect(line - found, lessThan(400), reason: 'right under the button');
  });

  testWidgets('no copy kept aside, or a phone without Ambra\'s own store: the line says nothing', (tester) async {
    _install(FakeStore(_earlierFiles([(StoreNames.phrase, kPhraseA, true)])));
    await tester.runAsync(_start);
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: EarlierEntriesLine())));
    await tester.pumpAndSettle();
    expect(find.textContaining('Ambra found'), findsNothing);

    _install(FakeStore(_earlierFiles(_issuePhone)));
    await tester.runAsync(_start);
    EarlierEntriesLine.ownStore = () => false;
    final callsBefore = _fake.calls.length;
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: EarlierEntriesLine(key: ValueKey('ios')))));
    await tester.pumpAndSettle();
    expect(find.textContaining('Ambra found'), findsNothing);
    expect(_fake.calls.length, callsBefore, reason: 'without Ambra\'s own store the line asks nothing');
  });
}
