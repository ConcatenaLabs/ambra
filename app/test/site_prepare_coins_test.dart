// prepareCoins (data/site_prepare_coins.dart) with the wallet's parts faked: the extension's
// test/prepare-coins.test.mjs case for case, and Ambra's own rules (a move already on its way is
// waited for, never asked twice; the operator's smallest coin is what moves when less is missing).
import 'dart:async';

import 'package:ambra/src/data/leaf_service.dart' show LeafRefusal, payEndedRefusal, payThroughRelease;
import 'package:ambra/src/data/site_link.dart';
import 'package:ambra/src/data/site_prepare_coins.dart';
import 'package:ambra/src/data/user_trade.dart' show forbiddenIn;
import 'package:ambra/src/data/wallet_repository.dart';
import 'package:ambra/src/data/wallet_switch.dart' show walletGeneration;
import 'package:ambra/src/screens/sites_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

final a = 'a' * 64, b = 'b' * 64;
BigInt n(int v) => BigInt.from(v);

/// The wallet's parts, faked; [log] records what was asked of them in order.
class Fake {
  final log = <List<Object?>>[];
  bool same = true, waited = false, noQuote = false, reject = false, timeout = false;
  Map<String, BigInt> have = {};
  Map<String, BigInt>? after;
  Map<String, BigInt> coming = {};
  ({String asset, BigInt atoms})? Function(String asset) fee = (asset) => (asset: asset, atoms: n(7));
  BigInt? leastCoin;
  String? failMove;
  Future<void> Function(Fake f, String asset, BigInt atoms)? onMove;
  Future<MoveQuote?> Function(String asset, BigInt atoms)? quoteWith;
  Future<bool> Function(List<Shortfall> s, String site, SiteCancel c)? approveWith;
  Future<void> Function(List<({String asset, BigInt atoms})> needs, Future<bool> Function() same, SiteCancel c)? waitWith;
  Future<BigInt> Function(String asset)? onchainWith;
  Future<BigInt> Function(String asset)? comingWith;
  Future<bool> Function()? sameWith;
  Future<void> Function(String asset, BigInt atoms, SiteCancel c)? moveWith;

  PrepareCoinsDeps deps() => PrepareCoinsDeps(
    onchain: (x) async {
      if (onchainWith != null) return onchainWith!(x);
      if (waited) return after != null ? after![x] ?? BigInt.zero : BigInt.from(10).pow(30);
      return have[x] ?? BigInt.zero;
    },
    coming: (x) async {
      if (comingWith != null) return comingWith!(x);
      return coming[x] ?? BigInt.zero;
    },
    quote: (x, atoms) async {
      log.add(['quote', x, atoms]);
      if (quoteWith != null) return quoteWith!(x, atoms);
      if (noQuote) return null;
      final least = leastCoin;
      return (moves: least != null && least > atoms ? least : atoms, fee: fee(x));
    },
    approve: (s, site, c) async {
      log.add(['approve', s, site]);
      if (approveWith != null) return approveWith!(s, site, c);
      return !reject;
    },
    move: (x, atoms, c) async {
      log.add(['move', x, atoms]);
      if (moveWith != null) return moveWith!(x, atoms, c);
      if (onMove != null) await onMove!(this, x, atoms);
      if (failMove == x) throw StateError('boom ${x.substring(0, 2)}');
    },
    isSameWallet: () async => sameWith != null ? sameWith!() : same,
    wait: (needs, s, c) async {
      log.add(['wait', needs]);
      if (waitWith != null) return waitWith!(needs, s, c);
      if (timeout) throw StateError('not yet');
      waited = true;
    },
    short: (x, atoms) => 'short ${x.substring(0, 2)} $atoms',
  );

  List<String> get kinds => [for (final e in log) e[0] as String];
}

Matcher refused(Object text) => throwsA(isA<StateError>().having((e) => e.message, 'message', text));
List<Map<String, Object>> coins(List<(String, Object)> l) => [for (final (x, v) in l) {'asset': x, 'amount': v}];

void main() {
  test('cancellation during address lookup stops the following quote', () async {
    final prep = SitePrepareCoins();
    final cancel = SiteCancel();
    final guard = PrepareGuard(cancel, () => true);
    final own = Completer<String>();
    final entered = Completer<void>();
    var quotes = 0;
    final fake = Fake()..quoteWith = (_, _) async {
      entered.complete();
      await guard.run(() => own.future);
      await guard.run(() async { quotes++; });
      return null;
    };
    final work = prep.request(coins([(a, '1')]), 's', fake.deps(), cancel: cancel);
    final checked = expectLater(work, refused(PrepareCoinsWords.goneEarly));
    await entered.future;
    prep.cancel();
    await checked;
    own.complete('address');
    await pumpEventQueue();
    expect(quotes, 0);
    expect(fake.kinds, ['quote']);
  });

  test('cancellation during polling stops subsequent asset reads', () async {
    final prep = SitePrepareCoins();
    final cancel = SiteCancel();
    final guard = PrepareGuard(cancel, () => true);
    final first = Completer<BigInt>();
    final entered = Completer<void>();
    final reads = <String>[];
    final fake = Fake()..coming = {a: n(1), b: n(1)};
    fake.waitWith = (needs, _, _) async {
      for (final need in needs) {
        await guard.run(() {
          reads.add(need.asset);
          entered.complete();
          return first.future;
        });
      }
    };
    final work = prep.request(coins([(a, '1'), (b, '1')]), 's', fake.deps(), cancel: cancel);
    final checked = expectLater(work, refused(PrepareCoinsWords.goneEarly));
    await entered.future;
    prep.cancel();
    await checked;
    first.complete(BigInt.zero);
    await pumpEventQueue();
    expect(reads, [a]);
  });

  late SitePrepareCoins p;
  setUp(() => p = SitePrepareCoins());
  Future<Map<String, Object>> later() => p.request(coins([(a, '1')]), 's', Fake().deps());

  test('input is read strictly', () {
    for (final bad in <Object?>[
      null, [], 'x', {}, [null], [{}], [{'asset': a}], [{'amount': '1'}],
      [{'asset': 'zz', 'amount': '1'}], [{'asset': a.substring(1), 'amount': '1'}], [{'asset': 5, 'amount': '1'}],
      [{'asset': a, 'amount': '0'}], [{'asset': a, 'amount': '-1'}], [{'asset': a, 'amount': 0}], [{'asset': a, 'amount': -3}],
      [{'asset': a, 'amount': 1.5}], [{'asset': a, 'amount': '1.5'}], [{'asset': a, 'amount': '1e3'}], [{'asset': a, 'amount': ' 1'}],
      [{'asset': a, 'amount': null}], [{'asset': a, 'amount': true}], [{'asset': a, 'amount': ''}], [{'asset': a, 'amount': 'x' * 40}],
      [{'asset': a, 'amount': '1' * 31}], [{'asset': a, 'amount': '1'}, 7],
      List.generate(SitePrepareCoins.maxCoins + 1, (_) => {'asset': a, 'amount': '1'}),
    ]) {
      expect(() => readCoins(bad), throwsA(isA<StateError>().having((e) => e.message, 'message', matches(RegExp('coins|asset|amount')))),
          reason: '$bad');
    }
    final r = readCoins(coins([(a.toUpperCase(), 5), (b, '2'), (a, '3')]));
    expect([for (final c in r) (c.asset, c.atoms)], [(a, n(8)), (b, n(2))]);
  });

  test('bad input asks and moves nothing', () async {
    final f = Fake();
    await expectLater(p.request(coins([(a, '0')]), 's', f.deps()), refused(PrepareCoinsWords.amount));
    await expectLater(p.request([], 's', f.deps()), refused(PrepareCoinsWords.notList));
    expect(f.log, isEmpty);
  });

  test('coins already on the chain: answered at once, no quote, no approval, no move', () async {
    final f = Fake()..have = {a: n(100), b: n(5)};
    expect(await p.request(coins([(a, '100'), (b, '5')]), 's', f.deps()), {'moved': []});
    expect(f.log, isEmpty);
  });

  test('coins missing: quoted, then asked with amount and fee, then moved, then waited for', () async {
    final f = Fake()..have = {a: n(40)};
    final r = await p.request(coins([(a, '100'), (b, '5')]), 'site', f.deps());
    expect(r, {
      'moved': [
        {'asset': a, 'amount': '60'},
        {'asset': b, 'amount': '5'},
      ],
    });
    expect(f.kinds, ['quote', 'quote', 'approve', 'move', 'move', 'wait']);
    final ask = f.log.firstWhere((e) => e[0] == 'approve');
    expect(ask[2], 'site');
    expect([for (final s in ask[1] as List<Shortfall>) (s.asset, s.atoms, s.fee!.atoms)], [(a, n(60), n(7)), (b, n(5), n(7))]);
    final waited = f.log.firstWhere((e) => e[0] == 'wait')[1] as List<({String asset, BigInt atoms})>;
    expect([for (final x in waited) (x.asset, x.atoms)], [(a, n(100)), (b, n(5))]);
    expect(p.busy, isFalse);
  });

  test('the approval\'s rows: each amount moved and its fee, and the site', () {
    String word(BigInt atoms, String asset) => '$atoms ${asset.substring(0, 2)}';
    final rows = prepareCoinsRows([
      (asset: a, atoms: n(60), fee: (asset: a, atoms: n(7)), need: n(100)),
      (asset: b, atoms: n(5), fee: null, need: n(5)),
      (asset: b, atoms: BigInt.zero, fee: null, need: n(9)),
    ], 'Pignus', word);
    expect(rows, [('Moves', '60 aa'), ('Fee for the move', '7 aa'), ('Moves', '5 bb'), ('Asked by', 'Pignus')]);
    for (final t in PrepareCoinsWords.all()) {
      expect(forbiddenIn(t), isEmpty, reason: t);
    }
  });

  test('a rejection moves nothing', () async {
    final f = Fake()..reject = true;
    await expectLater(p.request(coins([(a, '1')]), 's', f.deps()), refused(SiteLinkWords.rejected));
    expect(f.kinds, isNot(contains('move')));
    expect(f.kinds, isNot(contains('wait')));
    await later();
  });

  test('no way to move (developer mode, nothing held elsewhere): refused with the shortfall, before any approval', () async {
    final f = Fake()
      ..noQuote = true
      ..have = {a: n(1)};
    await expectLater(p.request(coins([(a, '4')]), 's', f.deps()), refused('short aa 3'));
    expect(f.kinds, ['quote']);
  });

  test('a quote that fails stops before the approval; no fee line when none is quoted; a timeout is said', () async {
    final f = Fake()..quoteWith = (x, atoms) async => throw StateError('cannot be made now');
    await expectLater(p.request(coins([(a, '1')]), 's', f.deps()), refused('cannot be made now'));
    expect(f.kinds, isNot(contains('approve')));
    final none = Fake()..fee = (_) => null;
    await p.request(coins([(a, '1')]), 's', none.deps());
    expect((none.log.firstWhere((e) => e[0] == 'approve')[1] as List<Shortfall>).single.fee, isNull);
    final zero = Fake()..fee = (x) => (asset: x, atoms: BigInt.zero);
    await p.request(coins([(a, '1')]), 's', zero.deps());
    expect((zero.log.firstWhere((e) => e[0] == 'approve')[1] as List<Shortfall>).single.fee, isNull, reason: 'a fee of nothing is no fee');
    final t = Fake()..timeout = true;
    await expectLater(p.request(coins([(a, '1')]), 's', t.deps()), refused('not yet'));
    // and the slot is free afterwards
    await later();
  });

  test('a second request while one waits is refused, not queued', () async {
    final release = Completer<bool>();
    final slow = Fake()..approveWith = (s, site, c) => release.future;
    final first = p.request(coins([(a, '1')]), 's', slow.deps());
    await pumpEventQueue();
    expect(p.busy, isTrue);
    await expectLater(p.request(coins([(a, '1')]), 's', Fake().deps()), refused(PrepareCoinsWords.busy));
    // A request the chain already covers is still answered at once.
    expect(await p.request(coins([(a, '1')]), 's', (Fake()..have = {a: n(1)}).deps()), {'moved': []});
    release.complete(true);
    expect((await first)['moved'], hasLength(1));
    expect(p.busy, isFalse);
  });

  test('a lock or a switch during the approval aborts before any move and frees the slot', () async {
    final f = Fake();
    f.approveWith = (s, site, c) async {
      f.same = false;
      return true;
    };
    await expectLater(p.request(coins([(a, '1'), (b, '1')]), 's', f.deps()), refused(PrepareCoinsWords.goneEarly));
    expect(f.kinds, isNot(contains('move')));
    expect(f.kinds, isNot(contains('wait')));
    await later();
  });

  test('a wallet already gone before the quote is refused without a quote', () async {
    final f = Fake()..same = false;
    await expectLater(p.request(coins([(a, '1')]), 's', f.deps()), refused(PrepareCoinsWords.goneEarly));
    expect(f.log, isEmpty);
    await later();
  });

  test('a switch between two moves stops the second and says some coins moved', () async {
    final f = Fake()..onMove = (x, _, _) async => x.same = false;
    await expectLater(p.request(coins([(a, '1'), (b, '1')]), 's', f.deps()), refused(PrepareCoinsWords.gone));
    expect(PrepareCoinsWords.gone, isNot(contains('Nothing was spent')));
    expect(f.log.where((e) => e[0] == 'move'), hasLength(1));
    await later();
  });

  test('a lock or switch while polling aborts at once and frees the slot', () async {
    var polls = 0;
    final f = Fake();
    f.waitWith = (needs, same, c) async {
      for (;;) {
        polls++;
        if (!await same()) throw StateError(PrepareCoinsWords.gone);
        if (polls == 2) f.same = false;
        if (polls > 5) throw StateError('kept polling');
      }
    };
    final t = Stopwatch()..start();
    await expectLater(p.request(coins([(a, '1')]), 's', f.deps()), refused(PrepareCoinsWords.gone));
    expect(t.elapsedMilliseconds, lessThan(1000));
    expect(polls, 3);
    expect(f.log.where((e) => e[0] == 'wait'), hasLength(1));
    await later();
  });

  test('asset A moves, asset B fails: partial completion is disclosed, never "Nothing was spent"', () async {
    final f = Fake()..failMove = b;
    await expectLater(p.request(coins([(a, '1'), (b, '1')]), 's', f.deps()), refused(PrepareCoinsWords.partly));
    expect(PrepareCoinsWords.partly, contains('Check your balance'));
    expect(PrepareCoinsWords.partly.toLowerCase(), isNot(contains('nothing was spent')));
    await later();
  });

  test("a failure on the first asset reports the wallet's own nothing-spent sentence", () async {
    final f = Fake()..failMove = a;
    await expectLater(p.request(coins([(a, '1'), (b, '1')]), 's', f.deps()), refused('boom aa'));
    expect(f.log.where((e) => e[0] == 'move'), hasLength(1));
  });

  test('an asset that was enough but is spent during the approval fails the full check', () async {
    final f = Fake()
      ..have = {a: BigInt.zero, b: n(5)}
      ..after = {a: n(10), b: n(2)};
    await expectLater(p.request(coins([(a, '5'), (b, '5')]), 's', f.deps()), refused(PrepareCoinsWords.notAll));
    final waited = f.log.firstWhere((e) => e[0] == 'wait')[1] as List<({String asset, BigInt atoms})>;
    expect([for (final x in waited) (x.asset, x.atoms)], [(a, n(5)), (b, n(5))]);
    expect([for (final e in f.log.where((e) => e[0] == 'move')) e[1]], [a]);
    await later();
  });

  test('when every asset is covered at the end it resolves', () async {
    final f = Fake()
      ..have = {a: BigInt.zero, b: n(5)}
      ..after = {a: n(5), b: n(5)};
    expect(await p.request(coins([(a, '5'), (b, '5')]), 's', f.deps()), {
      'moved': [
        {'asset': a, 'amount': '5'},
      ],
    });
  });

  test('cancelling while the poll sleeps frees the slot at once and leaves no timer', () async {
    final f = Fake();
    f.waitWith = (needs, same, c) async {
      await siteSleep(const Duration(seconds: 10), c);
      throw StateError('woke');
    };
    final t = Stopwatch()..start();
    final run = p.request(coins([(a, '5')]), 'site', f.deps());
    await Future<void>.delayed(const Duration(milliseconds: 50));
    p.cancel();
    await expectLater(run, refused(PrepareCoinsWords.gone));
    expect(t.elapsedMilliseconds, lessThan(500), reason: 'ended well under the poll interval');
    // the slot is free: the next call proceeds
    expect((await p.request(coins([(a, '5')]), 'site', Fake().deps()))['moved'], [
      {'asset': a, 'amount': '5'},
    ]);
  });

  test('cancelling while the approval waits withdraws it at once', () async {
    final f = Fake();
    SiteCancel? saw;
    final never = Completer<bool>();
    f.approveWith = (s, site, c) {
      saw = c;
      return never.future;
    };
    final t = Stopwatch()..start();
    final run = p.request(coins([(a, '5')]), 'site', f.deps());
    await Future<void>.delayed(const Duration(milliseconds: 50));
    p.cancel();
    await expectLater(run, refused(PrepareCoinsWords.goneEarly));
    expect(t.elapsedMilliseconds, lessThan(500));
    expect(saw!.aborted, isTrue, reason: 'the approval is withdrawn');
    expect(f.kinds, isNot(contains('move')), reason: 'nothing moved');
    // The sheet, withdrawn, answers no; nothing comes of it.
    never.complete(false);
    await p.request(coins([(a, '5')]), 'site', Fake().deps());
  });

  test('cancelling another site leaves the active one alone; its own site ends at once', () async {
    final f = Fake();
    f.approveWith = (s, site, c) {
      final r = Completer<bool>();
      c.listen(() => r.complete(false));
      return r.future;
    };
    final run = p.request(coins([(a, '5')]), 'site', f.deps());
    final settled = run.then<String>((_) => 'ok', onError: (Object e) => (e as StateError).message);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    p.cancel('other');
    expect(await Future.any([settled, Future<String>.delayed(const Duration(milliseconds: 100), () => 'pending')]), 'pending');
    final t = Stopwatch()..start();
    p.cancel('site');
    expect(await settled, PrepareCoinsWords.goneEarly);
    expect(t.elapsedMilliseconds, lessThan(500));
  });

  test('cancelled while a move is being made: the move settles first, then the request ends saying coins moved', () async {
    final f = Fake();
    final moving = Completer<void>();
    f.onMove = (x, _, _) => moving.future;
    final run = p.request(coins([(a, '5'), (b, '5')]), 'site', f.deps());
    final settled = run.then<String>((_) => 'ok', onError: (Object e) => (e as StateError).message);
    await pumpEventQueue();
    p.cancel();
    expect(p.busy, isTrue, reason: 'the slot is held until the move has settled');
    moving.complete();
    expect(await settled, PrepareCoinsWords.gone);
    expect(f.log.where((e) => e[0] == 'move'), hasLength(1), reason: 'the second move is never made');
    expect(p.busy, isFalse);
  });

  test('a move already on its way to the wallet is waited for, never asked twice', () async {
    final f = Fake()
      ..have = {a: n(40)}
      ..coming = {a: n(60)};
    expect(await p.request(coins([(a, '100')]), 's', f.deps()), {'moved': []});
    expect(f.kinds, ['wait'], reason: 'no quote, no approval, no move');
    // One bringing part of it: only the rest is moved.
    final g = Fake()
      ..have = {a: n(40)}
      ..coming = {a: n(20)};
    expect((await p.request(coins([(a, '100')]), 's', g.deps()))['moved'], [
      {'asset': a, 'amount': '40'},
    ]);
    expect(g.log.firstWhere((e) => e[0] == 'quote')[2], n(40));
  });

  test('less missing than the smallest coin moves: the approval shows, and the wallet moves, that coin', () async {
    final f = Fake()
      ..have = {a: n(95)}
      ..leastCoin = n(1000);
    expect((await p.request(coins([(a, '100')]), 's', f.deps()))['moved'], [
      {'asset': a, 'amount': '1000'},
    ]);
    expect((f.log.firstWhere((e) => e[0] == 'approve')[1] as List<Shortfall>).single.atoms, n(1000));
    expect(f.log.firstWhere((e) => e[0] == 'move')[2], n(1000));
  });

  test('cancelled while the chain is first read: ends at once, before any quote', () async {
    final f = Fake()..onchainWith = (x) => Completer<BigInt>().future;
    final run = p.request(coins([(a, '5')]), 'site', f.deps());
    final settled = run.then<String>((_) => 'ok', onError: (Object e) => (e as StateError).message);
    await pumpEventQueue();
    final t = Stopwatch()..start();
    p.cancel('site');
    expect(await settled, PrepareCoinsWords.goneEarly);
    expect(t.elapsedMilliseconds, lessThan(500));
    expect(f.log, isEmpty, reason: 'no quote, no approval, no move');
    await later();
  });

  test('cancelled while a quote is made: ends at once without waiting for it, and frees the slot', () async {
    final quoting = Completer<MoveQuote?>();
    final f = Fake()..quoteWith = (x, atoms) => quoting.future;
    final run = p.request(coins([(a, '5')]), 'site', f.deps());
    final settled = run.then<String>((_) => 'ok', onError: (Object e) => (e as StateError).message);
    await pumpEventQueue();
    expect(f.kinds, ['quote']);
    expect(p.busy, isTrue);
    final t = Stopwatch()..start();
    p.cancel('site');
    expect(await settled, PrepareCoinsWords.goneEarly);
    expect(t.elapsedMilliseconds, lessThan(500));
    expect(p.busy, isFalse);
    // The quote settling late asks nothing more.
    quoting.complete((moves: n(5), fee: null));
    await pumpEventQueue();
    expect(f.kinds, ['quote']);
    await later();
  });

  test('moves under way that cannot be read: refused before any quote, never a second move', () async {
    final f = Fake()
      ..have = {a: n(40)}
      ..comingWith = (x) async => throw StateError('the moves under way did not read');
    await expectLater(p.request(coins([(a, '100')]), 's', f.deps()), refused(PrepareCoinsWords.notKnown));
    expect(f.kinds, isEmpty, reason: 'no quote, no approval, no move');
    expect(p.busy, isFalse);
    expect(PrepareCoinsWords.notKnown, contains('Nothing was spent'));
    // Cancelled while they are read: said as the request ending, not as an unreadable read.
    final g = Fake()
      ..have = {a: n(40)}
      ..comingWith = (x) => Completer<BigInt>().future;
    final run = p.request(coins([(a, '100')]), 'site', g.deps());
    final settled = run.then<String>((_) => 'ok', onError: (Object e) => (e as StateError).message);
    await pumpEventQueue();
    p.cancel('site');
    expect(await settled, PrepareCoinsWords.goneEarly);
    expect(g.kinds, isEmpty);
    await later();
  });

  group('bound to the session it arrived in', () {
    final repo = WalletRepository.instance;
    late bool wasUnlocked;
    late int wasGeneration;
    final pairing = SitePairing(
        clientPubkey: 'ab' * 32, relays: const [], name: 'Pignus', url: null, secretHex: 's', pubkeyHex: 'cd' * 32, pairedAt: 0);
    setUp(() {
      wasUnlocked = repo.unlocked;
      wasGeneration = walletGeneration;
      repo.unlocked = true;
    });
    tearDown(() {
      repo.unlocked = wasUnlocked;
      walletGeneration = wasGeneration;
    });

    // The session as the app takes it when the request arrives: the wallet's generation and its unlock session.
    SiteSession arrive() {
      SiteWallet now() => (generation: walletGeneration, unlock: repo.unlockSession);
      final asked = now();
      return SiteSession(pairing, asked, () => repo.unlocked && now() == asked);
    }

    void lockAndUnlock() {
      repo.unlocked = false;
      repo.unlocked = true;
    }

    test('a lock and an unlock while the chain is read end it: nothing quoted, asked or moved', () async {
      final s = arrive();
      final f = Fake()
        ..sameWith = (() async => s.current)
        ..onchainWith = (x) async {
          lockAndUnlock();
          return BigInt.zero;
        };
      await expectLater(p.request(coins([(a, '5')]), 's', f.deps()), refused(PrepareCoinsWords.goneEarly));
      expect(repo.unlocked, isTrue, reason: 'open again, and still not the session the request came in');
      expect(f.log, isEmpty);
      await later();
    });

    test('the same with every coin already there: no answer for the earlier session', () async {
      final s = arrive();
      final f = Fake()
        ..sameWith = (() async => s.current)
        ..onchainWith = (x) async {
          lockAndUnlock();
          return n(100);
        };
      await expectLater(p.request(coins([(a, '5')]), 's', f.deps()), refused(PrepareCoinsWords.goneEarly));
      expect(f.log, isEmpty);
      // In the session it arrived in, it is answered as before.
      final ok = arrive();
      final g = Fake()
        ..sameWith = (() async => ok.current)
        ..have = {a: n(100)};
      expect(await p.request(coins([(a, '5')]), 's', g.deps()), {'moved': []});
    });

    test('a lock and an unlock while a move under way is read end it too', () async {
      final s = arrive();
      final f = Fake()
        ..sameWith = (() async => s.current)
        ..comingWith = (x) async {
          lockAndUnlock();
          return BigInt.zero;
        };
      await expectLater(p.request(coins([(a, '5')]), 's', f.deps()), refused(PrepareCoinsWords.goneEarly));
      expect(f.log, isEmpty);
    });

    test('another wallet opened while the chain is read ends it', () async {
      final s = arrive();
      final f = Fake()
        ..sameWith = (() async => s.current)
        ..onchainWith = (x) async {
          walletGeneration++;
          return BigInt.zero;
        };
      await expectLater(p.request(coins([(a, '5')]), 's', f.deps()), refused(PrepareCoinsWords.goneEarly));
      expect(f.log, isEmpty);
    });

    test('a lock and an unlock while it is quoted end it before any approval', () async {
      final s = arrive();
      final f = Fake()..sameWith = () async => s.current;
      f.quoteWith = (x, atoms) async {
        lockAndUnlock();
        return (moves: atoms, fee: null);
      };
      await expectLater(p.request(coins([(a, '5')]), 's', f.deps()), refused(PrepareCoinsWords.goneEarly));
      expect(f.kinds, ['quote']);
    });
  });

  test('cancelled while a move waits for a round: the move is never asked again, and nothing is said spent', () async {
    // The move as the wallet makes it ([payThroughRelease]): refused for coins a plan holds, which
    // are given up in the next round, then asked again once that round is through.
    final asked = <String>[];
    Future<dynamic> library(String cmd, Map<String, dynamic> args) async {
      asked.add(cmd);
      switch (cmd) {
        case 'offboard':
          throw LeafRefusal('planned', 'the planned coins would cover it', asset: a, release: const ['c1']);
        case 'coins':
          // The round is not through yet when the site is forgotten.
          p.cancel('site');
          return [
            {'leaf_id': 'c1', 'state': 'given'},
          ];
      }
      return <String, dynamic>{};
    }

    Object? failure;
    final f = Fake()
      ..moveWith = (x, atoms, c) async {
        try {
          await payThroughRelease('offboard', {'asset': x, 'amount': '$atoms'},
              run: library, sleep: (_) async {}, cancelled: () => c.aborted);
        } catch (e) {
          failure = e;
          rethrow;
        }
      };
    await expectLater(p.request(coins([(a, '5')]), 'site', f.deps()), refused(PrepareCoinsWords.goneEarly));
    expect(asked, ['offboard', 'plan_release', 'sync', 'coins'], reason: 'nothing asked after the request ended');
    expect(asked.where((c) => c == 'offboard'), hasLength(1));
    expect(payEndedRefusal(failure!), isTrue);
    expect(f.kinds, isNot(contains('wait')));
    expect(p.busy, isFalse);
  });

  test('cancelled while the move is being made: it is made, counted, and said so', () async {
    final f = Fake()
      ..moveWith = (x, atoms, c) async {
        // The library answers the move it was asked for, though the request ended meanwhile.
        final out = await payThroughRelease('offboard', {'asset': x}, run: (cmd, args) async {
          p.cancel('site');
          return {'offboard': 'o1'};
        }, cancelled: () => c.aborted);
        expect(out, {'offboard': 'o1'});
      };
    await expectLater(p.request(coins([(a, '5'), (b, '5')]), 'site', f.deps()), refused(PrepareCoinsWords.gone));
    expect(f.log.where((e) => e[0] == 'move'), hasLength(1), reason: 'the second move is never made');
  });

  test('siteSleep ends at its time, or at once when cancelled', () async {
    final t = Stopwatch()..start();
    await siteSleep(const Duration(milliseconds: 20), null);
    expect(t.elapsedMilliseconds, greaterThanOrEqualTo(15));
    final c = SiteCancel();
    final s = siteSleep(const Duration(seconds: 30), c);
    c.abort();
    await s.timeout(const Duration(seconds: 1));
    final done = SiteCancel()..abort();
    await siteSleep(const Duration(seconds: 30), done).timeout(const Duration(seconds: 1));
  });

  testWidgets('the approval sheet shows the move, its fee and the site, and closes when withdrawn', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final cancel = SiteCancel();
    late Future<bool> result;
    final a = SiteApproval(
      PrepareCoinsWords.title('Pignus'),
      PrepareCoinsWords.text('Pignus'),
      prepareCoinsRows([(asset: 'c8' * 32, atoms: n(150000000), fee: (asset: 'c8' * 32, atoms: n(1200)), need: n(150000000))], 'Pignus',
          (atoms, asset) => '$atoms tSEQ'),
      withdrawn: cancel,
    );
    await tester.pumpWidget(MaterialApp(
      home: Builder(builder: (context) => Scaffold(body: TextButton(onPressed: () => result = showSiteApproval(context, a), child: const Text('Open')))),
    ));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    for (final t in ['Get coins ready for Pignus?', 'Moves', '150000000 tSEQ', 'Fee for the move', '1200 tSEQ', 'Asked by', 'Pignus']) {
      expect(find.text(t), findsOneWidget, reason: t);
    }
    cancel.abort();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('site-approval')), findsNothing);
    expect(await result, isFalse);
  });
}
