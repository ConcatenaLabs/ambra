// The one gate (design §5.9): every act that changes, removes or replaces the phrase asks PhraseActs.gate.
// The table: every act × {nothing in flight, each kind of trade in flight, a trade store that cannot be
// read}, with the phrase the released start would open as the act's target or another, and the store
// opening or not (Set up again).

import 'package:ambra/src/data/secret_import/phrase_acts.dart';
import 'package:ambra/src/data/secret_import/value_rule.dart';
import 'package:ambra/src/data/wallet_repository.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/secret_import/released_phone.dart' show kPhraseA, kPhraseB;

enum Expect { allowed, refused }

void main() {
  const kinds = <String, List<String>>{
    'nothing in flight': [],
    'an asset purchase': ['An asset purchase (b1)'],
    'an asset sale': ['An asset sale (s1)'],
    'a swap': ['A swap (w1)'],
    'a bitcoin swap': ['A bitcoin swap (x1)'],
    'a Lightning transfer': ['A Lightning transfer (l1)'],
    'a Lightning swap': ['A Lightning swap (t1)'],
    'a channel move': ['A channel move (m1)'],
    'a resting order': ['A resting order (o1)'],
    'a cross-chain swap': ['A cross-chain swap (h1)'],
    'an earlier reverse swap': ['An earlier reverse swap in progress'],
    'a trade store that cannot be read': ['Swaps: could not be read'],
  };
  final rows = <String>[];
  for (final k in kinds.entries) {
    for (final act in PhraseAct.values) {
      for (final target in [kPhraseB, kPhraseA, null]) {
        for (final opens in [true, false]) {
          for (final released in [kPhraseB, null]) {
            if (act == PhraseAct.setUpAgain && target != null) continue;
            if (act == PhraseAct.remove && target != null) continue;
            if (act != PhraseAct.setUpAgain && !opens) continue;
            // The rule, written out: nothing in flight allows all; Set up again where the store does not
            // open; else only opening the released phrase (or, where none can be told, Restore and Create).
            final inFlight = k.value.isNotEmpty;
            final want = !inFlight ||
                    (act == PhraseAct.setUpAgain && !opens) ||
                    (target != null && act != PhraseAct.remove && act != PhraseAct.setUpAgain && released != null && target == released) ||
                    (target != null && act == PhraseAct.newPhrase && released == null)
                ? Expect.allowed
                : Expect.refused;
            test('${k.key}: ${act.name} to ${target == kPhraseB ? 'the released phrase' : target == null ? '(none)' : 'another phrase'}, store ${opens ? 'opens' : 'does not open'}, released ${released == null ? 'cannot be told' : 'known'}', () async {
              PhraseActs.inFlight = () async => k.value;
              PhraseActs.storeOpens = () async => opens;
              PhraseActs.releasedPhrase = () async => released;
              Expect got;
              try {
                await PhraseActs.gate(act, target: target);
                got = Expect.allowed;
              } on FundsInFlight catch (f) {
                got = Expect.refused;
                expect(f.sentence, startsWith('Not while trades are in progress.'));
                for (final r in k.value) {
                  expect(f.sentence, contains(r));
                }
              }
              rows.add('${k.key} | ${act.name} | ${target == kPhraseB ? 'released' : target == null ? '-' : 'other'} | ${opens ? 'opens' : 'closed'} | ${released == null ? 'unknown' : 'known'} | ${got.name}');
              expect(got, want);
            });
          }
        }
      }
    }
  }
  tearDownAll(() {
    // ignore: avoid_print
    print('GATE TABLE: ${rows.length} rows\n${rows.join('\n')}');
  });

  // Each act as the app calls it: with a trade in flight it is refused before anything reaches the store.
  group('every act asks the gate before it changes anything', () {
    final calls = <String>[];
    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      calls.clear();
      final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      for (final ch in ['ambra/secret_store', 'plugins.it_nomads.com/flutter_secure_storage']) {
        m.setMockMethodCallHandler(MethodChannel(ch), (c) async {
          calls.add(c.method);
          return c.method == 'names' ? <String>[] : null;
        });
      }
      PhraseActs.inFlight = () async => ['A swap (w1)'];
      PhraseActs.storeOpens = () async => true;
      PhraseActs.releasedPhrase = () async => kPhraseB;
      WalletRepository.gateNewPhrase = true;
    });
    const kept = KeptPhrase(name: 'kept.phrase.1', phrase: kPhraseA, from: 'readable');
    final acts = <String, Future<void> Function()>{
      'the pick of the phrase not used last': () => PhraseActs.pick(const PhraseChoice(kPhraseA, Source.encrypted, usedLast: false),
          const [PhraseChoice(kPhraseA, Source.encrypted, usedLast: false), PhraseChoice(kPhraseB, Source.readable, usedLast: true)]),
      'Open this wallet instead': () => PhraseActs.openInstead(kept),
      'Use a phrase kept on this phone': () => PhraseActs.useKept(kept),
      'Remove': () => PhraseActs.removeWallet(),
      'Restore or Create': () => WalletRepository.instance.persistNewWallet(kPhraseA),
    };
    for (final a in acts.entries) {
      test(a.key, () async {
        await expectLater(a.value(), throwsA(isA<FundsInFlight>()));
        expect(calls.where((c) => const {'commit', 'write', 'delete', 'removeWallet', 'setStoreAside'}.contains(c)), isEmpty);
      });
    }
    test('trades in flight that cannot be read at all: "cannot tell", refused', () async {
      PhraseActs.inFlight = () async => throw StateError('the stores do not read');
      await expectLater(PhraseActs.gate(PhraseAct.useKept, target: kPhraseA), throwsA(isA<FundsInFlight>()));
      await expectLater(PhraseActs.gate(PhraseAct.remove), throwsA(isA<FundsInFlight>()));
    });
    test('the pick of the phrase used last goes through', () async {
      await PhraseActs.pick(const PhraseChoice(kPhraseB, Source.readable, usedLast: true),
          const [PhraseChoice(kPhraseA, Source.encrypted, usedLast: false), PhraseChoice(kPhraseB, Source.readable, usedLast: true)]);
      expect(calls, contains('commit'));
    });
  });

  group('lone choice validation and unread readable phrase release matching', () {
    final origReleased = PhraseActs.releasedPhrase;
    tearDown(() {
      PhraseActs.releasedPhrase = origReleased;
    });

    test('kept() validates choice JSON and phrase before counting a lone surviving choice', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final store = <String, String>{
        'phrase.choice.1': '{"phrase":"$kPhraseA","from":"encrypted","usedLast":false}',
        'phrase.choice.2': 'not valid json',
      };
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('ambra/secret_store'),
        (c) async {
          final a = (c.arguments as Map?)?.cast<String, Object?>() ?? const {};
          if (c.method == 'names') return store.keys.toList()..sort();
          if (c.method == 'read') return store[a['name'] as String];
          return null;
        },
      );
      final oneValid = await PhraseActs.kept();
      expect(oneValid.map((k) => k.phrase).toList(), [kPhraseA]);

      // Also when the second choice is JSON with an invalid phrase, only the valid choice counts.
      store['phrase.choice.2'] = '{"phrase":"not valid bip39 words","from":"readable","usedLast":true}';
      final stillOne = await PhraseActs.kept();
      expect(stillOne.map((k) => k.phrase).toList(), [kPhraseA]);

      // Two valid choices wait for the pick screen and are not listed as a lone kept phrase.
      store['phrase.choice.2'] = '{"phrase":"$kPhraseB","from":"readable","usedLast":true}';
      expect(await PhraseActs.kept(), isEmpty);
    });

    test('when readable phrase fails decryption on a healthy phone, releasedPhrase matches valid ESP phrase', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      final store = <String, String>{
        'import.file.FlutterSecureStorage.xml': 'copy',
        'kept.phrase.1': '{"store":"ambra.mnemonic","value":"$kPhraseA","from":"encrypted"}',
      };
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('ambra/secret_store'),
        (c) async {
          final a = (c.arguments as Map?)?.cast<String, Object?>() ?? const {};
          switch (c.method) {
            case 'names':
              return store.keys.toList()..sort();
            case 'read':
              return store[a['name'] as String];
            case 'commit':
              store.addAll((a['writes'] as Map).cast<String, String>());
              for (final d in (a['deletes'] as List).cast<String>()) {
                store.remove(d);
              }
              return null;
            case 'readPluginFiles':
              return {
                'present': true,
                'espOpens': true,
                'values': [
                  {'name': StoreNames.phrase, 'esp': true, 'value': kPhraseA, 'moved': true},
                ],
                'unread': [
                  {
                    'name': StoreNames.phrase,
                    'stored': '${StoreNames.readablePrefix}ambra.mnemonic',
                    'esp': false,
                    'raw': 'bad',
                    'mayBePhrase': true,
                    'why': 'BadPaddingException',
                    'moved': false,
                  },
                ],
                'mirrors': <String, String>{},
                'files': {'FlutterSecureStorage.xml': '1:aa'},
              };
            default:
              return null;
          }
        },
      );
      PhraseActs.releasedPhrase = origReleased;
      PhraseActs.inFlight = () async => ['A swap (w1)'];
      PhraseActs.storeOpens = () async => true;
      WalletRepository.gateNewPhrase = true;

      expect(await PhraseActs.releasedPhrase(), kPhraseA);
      await expectLater(WalletRepository.instance.persistNewWallet(kPhraseB), throwsA(isA<FundsInFlight>()));
      await PhraseActs.useKept(const KeptPhrase(name: 'kept.phrase.1', phrase: kPhraseA, from: 'encrypted'));
      expect(store[StoreNames.phrase], kPhraseA);
    });
  });
}
