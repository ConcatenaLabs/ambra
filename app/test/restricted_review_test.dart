import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:ambra/src/data/default_words.dart';
import 'package:ambra/src/data/restricted_trade.dart';
import 'package:ambra/src/data/restricted_engine.dart';
import 'package:ambra/src/data/user_trade.dart';
import 'support/restricted_fake.dart';
import 'user_trade_btc_test.dart' as btc;

class MovingHost extends FakeRestrictedHost {
  bool throws = false;
  @override
  Future<bool> movingFor(Map rec) async {
    if (throws) throw StateError('offline');
    return rec['moveAssets'] == paymentAsset;
  }
}

class SwitchingHost extends FakeRestrictedHost {
  int generation = 0;
  @override
  int walletGeneration() => generation;
  @override
  Future<void> ensure(
    List<Map<String, dynamic>> needs, {
    int? walletGeneration,
  }) async {
    expect(walletGeneration, 0);
    generation++;
  }
}

void main() {
  test('wallet switch during ensure never takes the pending trade', () async {
    final host = SwitchingHost();
    final quote = await restrictedQuote(
      host,
      pay: paymentAsset,
      receive: restrictedAsset,
      amount: BigInt.from(500),
    );
    final rec = <String, dynamic>{
      'ticket': {'payAsset': paymentAsset, 'fees': <Map<String, dynamic>>[]},
    };
    await restrictedConfirm(host, quote!.choice!, rec, (r) async => r, () => 1);
    expect(host.takes, 0);
    expect(rec['state'], 'failed');
    expect(rec['error'], contains('Wallet changed'));
  });

  test('move wait is related, bounded, and tolerant of read errors', () async {
    for (final scenario in ['related', 'unrelated', 'expired', 'offline']) {
      final h = MovingHost()..throws = scenario == 'offline';
      final rec = <String, dynamic>{
        'state': 'confirming',
        'movingSince': 1,
        'moveAssets': scenario == 'unrelated' ? restrictedAsset : paymentAsset,
      };
      await restrictedAdvance(
        h,
        rec,
        (r) async => r,
        () => scenario == 'expired' ? restrictedMoveMostMs + 1 : 100,
      );
      expect(
        rec['state'],
        (scenario == 'related' || scenario == 'offline')
            ? 'confirming'
            : 'failed',
      );
    }
  });

  test(
    'malformed relay row does not blank the book or shift statuses',
    () async {
      final rows = await verifiedRestrictedOffers(
        [
          {
            'offer_id': 'bad',
            'restricted': {'policy_x': '%!'},
          },
          {
            'offer_id': 'good',
            'restricted': {'policy_x': 'aa'},
          },
        ],
        ['bad', 'good'],
        (_) async => true,
      );
      expect(rows.single['offer_id'], 'good');
      expect(rows.single['_status'], 'good');
    },
  );
  test('explicit null position verdict never falls back to standing', () {
    expect(
      restrictedAnchorFinal({
        'ok': true,
        'anchor_height': 1,
        'anchor_status': 'ok',
        'posfinal': true,
        'pos_anchor_status': null,
        'anchorstatus': 'standing',
        'unresolvedconflict': false,
        'chain_operational': true,
      }, null),
      false,
    );
  });
  test(
    'all restricted customer sentences avoid the full forbidden vocabulary',
    () {
      for (final file in [
        'restricted_composed.dart',
        'restricted_engine.dart',
        'restricted_trade.dart',
      ]) {
        final source = File('lib/src/data/$file').readAsStringSync();
        // Customer sentences contain whitespace; identifiers and protocol keys do not.
        for (final match in RegExp(
          r"'([^'\n]*\s[^'\n]*)'",
        ).allMatches(source)) {
          final text = match.group(1)!;
          if (!RegExp(r'^[A-Za-z]').hasMatch(text) ||
              text.contains('=>') ||
              text.contains('[') ||
              text.contains('refused:')) {
            continue;
          }
          for (final word in DefaultWords.forbidden) {
            expect(
              RegExp(
                '(^|[^A-Za-z])${RegExp.escape(word)}(s|es)?(\$|[^A-Za-z])',
                caseSensitive: false,
              ).hasMatch(text),
              false,
              reason: '$file: $text says $word',
            );
          }
        }
      }
    },
  );
  for (final state in [
    'multiple-outputs',
    'merged-inputs',
    'pending',
    'receiving',
    'refreshing',
    'spent',
    'given',
    'offered',
    'sending',
    'exiting',
    'exited',
  ]) {
    test('composed coin $state is classified by the real engine', () async {
      final host = FakeRestrictedHost();
      final deps = btc.engine(btc.StandIn(), 'BTC', btc.x).d;
      String? stored = jsonEncode([
        {
          'id': 'p',
          'source': 'composed',
          'state': 'sent',
          'at': 1,
          'first': 'f',
          'firstSettledAt': 2,
          'via': paymentAsset,
          'ticket': {'receiveAsset': restrictedAsset},
        },
        {
          'id': 'f',
          'partOf': 'p',
          'state': 'settled',
          'settleTargets': [
            {'leaf_id': 'bought'},
          ],
        },
      ]);
      final e = UserTradeEngine(
        UserTradeDeps(
          restricted: host,
          makers: deps.makers,
          fetchJson: deps.fetchJson,
          admitted: deps.admitted,
          relayBook: deps.relayBook,
          now: () => 1000,
          read: () async => stored,
          write: (s) async => stored = s,
          run: (cmd, args) async => cmd == 'coins'
              ? [
                  {
                    'leaf_id': 'bought',
                    'state': state.contains('-') ? 'given' : state,
                    'asset': paymentAsset,
                    if (state.contains('-')) 'refresh_waiting': 'part',
                  },
                ]
              : cmd == 'participations'
              ? [
                  {
                    'participation': 'part',
                    'state': 'released',
                    'gives': ['bought', if (state == 'merged-inputs') 'other'],
                    'new_leaves': [
                      {'leaf_id': 'a'},
                      {'leaf_id': 'b'},
                    ],
                  },
                ]
              : [],
        ),
      );
      await e.resume();
      final rec = (await e.records()).firstWhere((r) => r['id'] == 'p');
      if ([
        'multiple-outputs',
        'pending',
        'receiving',
        'refreshing',
      ].contains(state)) {
        expect(rec['ended'], isNull);
        expect(rec['why'], 'its coin is being prepared.');
      } else {
        expect(rec['endWhy'], state == 'merged-inputs' ? 'merged' : 'spent');
      }
    });
  }
  test('settle-first ticket includes trade and move fees', () async {
    final host = FakeRestrictedHost()
      ..balance = BigInt.zero
      ..arriving = BigInt.from(1000)
      ..move = {
        'fees': [
          {'asset': paymentAsset, 'atoms': '10'},
        ],
        'minutes': 5,
      };
    final deps = btc.engine(btc.StandIn(), 'BTC', btc.x).d;
    final e = UserTradeEngine(
      UserTradeDeps(
        restricted: host,
        makers: deps.makers,
        fetchJson: deps.fetchJson,
        admitted: deps.admitted,
        relayBook: deps.relayBook,
        read: deps.read,
        write: deps.write,
        run: (cmd, args) async => cmd == 'coins' ? [] : {},
      ),
    );
    final q = await e.quote(
      pay: paymentAsset,
      receive: restrictedAsset,
      amount: BigInt.from(1000),
    );
    expect(q.ok, true);
    expect(q.ticket!.source, 'settling');
    expect(q.ticket!.fees.map((f) => '${f['atoms']}'), ['7', '10']);
    final rec = await e.confirm(
      q.choice!,
      q.ticket!,
      prior: {'id': 'child', 'partOf': 'parent'},
    );
    expect(rec['partOf'], 'parent');
  });
}
