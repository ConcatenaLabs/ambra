// A payment name's key is kept when the payment is confirmed. A store that cannot be read, or that
// holds a value that is not a key, is not a first payment. A lookup writes nothing. Confirming
// writes the key, and a later lookup keeps that key and refuses a different one.
import 'dart:convert';

import 'package:ambra/src/data/default_words.dart';
import 'package:ambra/src/data/dev_mode.dart';
import 'package:ambra/src/data/lnaddr.dart';
import 'package:ambra/src/data/name_key.dart';
import 'package:ambra/src/data/pay_code.dart';
import 'package:ambra/src/data/payment_name_service.dart';
import 'package:ambra/src/screens/send_screen.dart'
    show chainReviewSheetForTest;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

const domain = 'sequentiatestnet.com';
const base = 'https://sequentiatestnet.com/lsp';
const phrase =
    'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about';
const other = 'zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo wrong';
const addr = 'tb1qw508d6qejxtdg4y5r3zarvary0c5xw7kxpjzsx';
const name = 'alice@$domain';
const now = 1900000000;

String sqr(int until) => bech32mEncode('sqr', [
  1,
  0,
  1,
  2,
  3,
  4,
  5,
  6,
  7,
  8,
  1,
  ...List.filled(95, 7),
  0,
  144,
  (until >> 24) & 255,
  (until >> 16) & 255,
  (until >> 8) & 255,
  until & 255,
]);

Matcher says(String words) => throwsA(predicate((e) => '$e' == words));

/// One JSON object, the way the wallet stores pins. [get] reads it strictly. [set] counts writes.
class _Store {
  _Store([this.raw]);
  String? raw;
  var writes = 0;

  NamePins get pins => (
    get: (a) async => readNamePins(raw)[a],
    set: (a, pub) async {
      final m = readNamePins(raw);
      final key = storedNamePin(pub);
      final cur = m[a];
      if (cur != null && cur != key) throw const LnAddressError(NameWords.changed);
      if (cur == key) return;
      m[a] = key;
      raw = jsonEncode(m);
      writes++;
    },
  );
}

void main() {
  final key = nameKey(phrase);
  final thief = nameKey(other);
  final code = PayCode(
    address: addr,
    ark: 'tark1qexample',
    sequentia: sqr(now + 86400),
  ).build();

  Map<String, Object?> served(({List<int> priv, String pub}) who) {
    final s = signCode(who.priv, domain, 'alice', code);
    return {
      'ok': true,
      'pubkey': who.pub,
      'id': s.id,
      'code': s.code,
      'sig': s.sig,
      'fresh': true,
    };
  }

  Future<LnAddressTarget> look(
    NamePins? pins, {
    ({List<int> priv, String pub})? who,
  }) => resolveLnAddress(
    text: name,
    btc: true,
    domain: domain,
    base: base,
    decodeMsat: (_) => throw const FormatException('no invoices here'),
    client: MockClient(
      (r) async => http.Response(
        jsonEncode(served(who ?? (priv: key.priv, pub: key.pub))),
        200,
      ),
    ),
    pins: pins,
    nowS: () => now,
  );

  test(
    'a pin store that cannot be read or parsed is not a first payment',
    () async {
      final pending = NamePin(address: name, pub: key.pub);
      for (final raw in [
        '',
        '{',
        '[]',
        'null',
        '"hello"',
        '42',
        '   ',
        '{"not":"json"',
      ]) {
        final store = _Store(raw);
        await expectLater(
          look(store.pins),
          says(NameWords.pinsUnreadable),
          reason: raw,
        );
        await expectLater(
          commitNamePin(store.pins, pending),
          says(NameWords.pinsUnreadable),
          reason: raw,
        );
        expect(store.writes, 0, reason: raw);
        expect(store.raw, raw, reason: raw);
      }
      for (final value in [
        '',
        'zz',
        '0',
        'not-a-key',
        'abcd',
        null,
        0,
        false,
      ]) {
        final raw = jsonEncode({name: value});
        final store = _Store(raw);
        await expectLater(
          look(store.pins),
          says(NameWords.pinsUnreadable),
          reason: '$value',
        );
        await expectLater(
          commitNamePin(store.pins, pending),
          says(NameWords.pinsUnreadable),
          reason: '$value',
        );
        expect(store.writes, 0, reason: '$value');
        expect(store.raw, raw, reason: '$value');
      }
      // A saved value for another name that is not a key blocks this one too: the store is not empty.
      final mixed = jsonEncode({name: key.pub, 'bob@$domain': 'nope'});
      final mixedStore = _Store(mixed);
      await expectLater(look(mixedStore.pins), says(NameWords.pinsUnreadable));
      expect(mixedStore.writes, 0);
      expect(mixedStore.raw, mixed);

      // A store that answers with the bad value, rather than throwing, is the same failure.
      for (final value in ['', 'not-a-key', 'zz']) {
        var writes = 0;
        final pins = (
          get: (_) async => value,
          set: (String a, String p) async {
            writes++;
          },
        );
        await expectLater(
          look(pins),
          says(NameWords.pinsUnreadable),
          reason: value,
        );
        await expectLater(
          commitNamePin(pins, pending),
          says(NameWords.pinsUnreadable),
          reason: value,
        );
        expect(writes, 0, reason: value);
      }
      var threw = 0;
      final throwing = (
        get: (_) async => throw StateError('disk'),
        set: (String a, String p) async {
          threw++;
        },
      );
      await expectLater(look(throwing), says(NameWords.pinsUnreadable));
      await expectLater(
        commitNamePin(throwing, pending),
        says(NameWords.pinsUnreadable),
      );
      expect(threw, 0);

      expect(readStoredPin(null), isNull);
      expect(() => readStoredPin(''), throwsA(isA<LnAddressError>()));
      expect(readStoredPin('  ${key.pub.toUpperCase()}\n'), key.pub);
      expect(readNamePins(null), isEmpty);
      expect(readNamePins(jsonEncode({name: '  ${key.pub.toUpperCase()}\n'})), {
        name: key.pub,
      });
      expect(
        namePinMark('  ${key.pub.toUpperCase()}\n'),
        key.pub.substring(0, 8),
      );
      expect(() => storedNamePin(1), throwsA(isA<LnAddressError>()));
      expect(
        () => commitNamePin(
          _Store(null).pins,
          NamePin(address: name, pub: 'abcd'),
        ),
        says(NameWords.pinsUnreadable),
      );
    },
  );

  test('the saved pin list on this device fails closed the same way', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final k = 'ambra.lnaddr.pins.${DevMode.instance.tag ?? 'default'}';
    final pending = NamePin(address: name, pub: key.pub);
    for (final raw in [
      '{',
      '[]',
      jsonEncode({name: 'not-a-key'}),
      jsonEncode({name: 1}),
    ]) {
      SharedPreferences.setMockInitialValues({k: raw});
      final store = PaymentNameService.instance.pins;
      await expectLater(
        store.get(name),
        says(NameWords.pinsUnreadable),
        reason: raw,
      );
      await expectLater(
        look(store),
        says(NameWords.pinsUnreadable),
        reason: raw,
      );
      await expectLater(
        commitNamePin(store, pending),
        says(NameWords.pinsUnreadable),
        reason: raw,
      );
      expect(
        (await SharedPreferences.getInstance()).getString(k),
        raw,
        reason: raw,
      );
    }
    SharedPreferences.setMockInitialValues({});
    final store = PaymentNameService.instance.pins;
    expect(await store.get(name), isNull);
    await expectLater(
      store.set(name, 'not-a-key'),
      says(NameWords.pinsUnreadable),
    );
    expect(await store.get(name), isNull);
    await store.set(name, '  ${key.pub.toUpperCase()} ');
    expect(await store.get(name), key.pub);
    await expectLater(store.set(name, thief.pub), says(NameWords.changed));
    expect(await store.get(name), key.pub);
  });

  test(
    'a lookup does not write a pin; confirming it does, and the sheet says it is the first',
    () async {
      final store = _Store(null);
      final t = await look(store.pins);
      expect(store.writes, 0);
      expect(store.raw, isNull);
      expect(t.code, code);
      expect(t.pendingPin?.address, name);
      expect(t.pendingPin?.pub, key.pub);
      final mark = namePinMark(t.pendingPin!.pub);
      expect(mark, key.pub.substring(0, 8));
      final line = NameWords.firstPay(name, mark);
      expect(firstPaymentNote(t.pendingPin), line);
      expect(
        line,
        'First payment to $name. Its mark is $mark. Check it with the recipient.',
      );
      expect(
        NameWords.yourMark(mark),
        'Your mark is $mark. Someone paying you at this name for the first time can check it.',
      );
      for (final s in [
        line,
        NameWords.yourMark(mark),
        NameWords.firstPay(name, ''),
        NameWords.yourMark(''),
      ]) {
        for (final w in DefaultWords.forbidden) {
          final hit = RegExp(
            '(^|[^A-Za-z])${RegExp.escape(w)}(s|es)?(\$|[^A-Za-z])',
            caseSensitive: false,
          ).hasMatch(s);
          expect(hit, isFalse, reason: '"$s" says "$w"');
        }
      }
      // Declining writes nothing.
      expect(store.writes, 0);
      await commitNamePin(store.pins, t.pendingPin!);
      expect(store.writes, 1);
      expect(jsonDecode(store.raw!)[name], key.pub);
      // Confirming the same key again, in any case, writes nothing more.
      await commitNamePin(
        store.pins,
        NamePin(address: name, pub: '  ${key.pub.toUpperCase()}\n'),
      );
      expect(store.writes, 1);
      expect(jsonDecode(store.raw!)[name], key.pub);
      expect(firstPaymentNote(null), isNull);
      expect(
        firstPaymentNote(NamePin(address: name, pub: 'not-a-key')),
        isNull,
      );
    },
  );

  test(
    'a later lookup keeps the committed key and refuses a different one',
    () async {
      final stored = '  ${key.pub.toUpperCase()}\n';
      final raw = jsonEncode({name: stored});
      final store = _Store(raw);
      final again = await look(store.pins);
      expect(again.pendingPin, isNotNull);
      expect(again.pendingPin!.address, name);
      expect(again.pendingPin!.pub, key.pub);
      expect(again.pendingPin!.firstPayment, isFalse);
      expect(again.code, code);
      expect(firstPaymentNote(again.pendingPin), isNull);
      expect(store.writes, 0);
      expect(store.raw, raw);

      // Confirming a repeat payment re-checks the store without writing when unchanged,
      // and fails closed if storage was corrupted or swapped between lookup and confirm.
      await commitNamePin(store.pins, again.pendingPin!);
      expect(store.writes, 0);
      final tampered = _Store(jsonEncode({name: thief.pub}));
      await expectLater(
        commitNamePin(tampered.pins, again.pendingPin!),
        says(NameWords.changed),
      );
      expect(tampered.writes, 0);
      final broken = _Store('{');
      await expectLater(
        commitNamePin(broken.pins, again.pendingPin!),
        says(NameWords.pinsUnreadable),
      );
      expect(broken.writes, 0);

      await expectLater(
        look(store.pins, who: (priv: thief.priv, pub: thief.pub)),
        says(NameWords.changed),
      );
      expect(store.writes, 0);
      expect(store.raw, raw);
      await expectLater(
        commitNamePin(store.pins, NamePin(address: name, pub: thief.pub)),
        says(NameWords.changed),
      );
      expect(store.writes, 0);
      expect(jsonDecode(store.raw!)[name], stored);

      final kept = await look(store.pins);
      expect(kept.pendingPin, isNotNull);
      expect(kept.pendingPin!.firstPayment, isFalse);
      expect(kept.code, code);
      expect(store.writes, 0);
      expect(jsonDecode(store.raw!)[name], stored);
    },
  );

  testWidgets(
    'the confirm sheet shows a first payment, and nothing when there is none',
    (t) async {
      final line = NameWords.firstPay(name, key.pub.substring(0, 8));
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: chainReviewSheetForTest(
              address: addr,
              amountStr: '1',
              ticker: 'OILX',
              dev: false,
              pinNote: line,
            ),
          ),
        ),
      );
      await t.pump();
      expect(find.text('Send 1 OILX?'), findsOneWidget);
      expect(find.byKey(const Key('send-name-pin')), findsOneWidget);
      expect(find.text(line), findsOneWidget);

      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: chainReviewSheetForTest(
              address: addr,
              amountStr: '1',
              ticker: 'OILX',
              dev: false,
            ),
          ),
        ),
      );
      await t.pump();
      expect(find.text('Send 1 OILX?'), findsOneWidget);
      expect(find.byKey(const Key('send-name-pin')), findsNothing);

      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: chainReviewSheetForTest(
              address: addr,
              amountStr: '1',
              ticker: 'OILX',
              dev: true,
              pinNote: line,
            ),
          ),
        ),
      );
      await t.pump();
      expect(find.text('Confirm payment'), findsOneWidget);
      expect(find.text(line), findsOneWidget);
    },
  );
}
