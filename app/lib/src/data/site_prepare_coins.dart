/// `prepareCoins({ coins: [{ asset, amount }] })`: makes sure the wallet holds at least `amount`
/// atoms of each `asset` as coins on the chain in the clear, which a transaction a site composes
/// from `getUtxos` can spend (the extension's `doc/PROVIDER.md` and `src/prepare-coins.js`, the web
/// wallet's `docs/PAGE_API.md`). What the wallet keeps elsewhere (in the Ark, where default mode
/// keeps what it receives) is moved to its own address, on its owner's approval only, and waited for.
///
/// The contract is here; the wallet's parts are [PrepareCoinsDeps], so it is tested without native
/// code. Nothing moves without the approval, which shows each amount moved, the fee for the move and
/// the site. When the chain already holds enough it answers at once, with no approval. One request
/// at a time: a second while one waits is refused, never queued behind a sheet its owner may not
/// have seen. A request ends at once, its approval withdrawn and its wait cut short, when the wallet
/// is locked or switched or the site is forgotten or disconnects ([SitePrepareCoins.cancel]): from
/// its first read on, its quotes and a move still waiting to be made included.
///
/// Like Ambra's own moves (`ensureOnChain`), a move already on its way to the wallet's address counts:
/// it is waited for, never asked twice. When those moves cannot be read, nothing is asked or moved.
library;

import 'dart:async';

import 'site_link.dart';

/// The words of the approval and of every refusal (none of default mode's forbidden words).
class PrepareCoinsWords {
  static String title(String name) => 'Get coins ready for $name?';
  static String text(String name) =>
      '$name needs coins on the chain for what you asked there. The wallet moves them to your own address; they stay yours, and only the fee for the move is paid.';
  static const move = 'Moves';
  static const moveFee = 'Fee for the move';
  static const askedBy = 'Asked by';
  static const notList = 'coins must be a list of { asset, amount }';
  static const tooMany = 'coins is limited to ${SitePrepareCoins.maxCoins} entries';
  static const assetId = 'asset must be a 64-hex asset id';
  static const amount = 'amount must be a positive number of atoms';
  static const busy = 'another request to get coins ready is waiting; try again once it is done';
  static const gone = 'The wallet was locked, switched or disconnected, so nothing more was moved. Check your balance before trying again.';
  static const goneEarly = 'The wallet was locked, switched or disconnected before anything moved. Nothing was spent: ask again.';
  static const partly = 'Some of these coins were already moved, and the rest could not be moved. Check your balance before trying again.';
  static const notAll = 'These coins are no longer all on the chain: check your balance before asking again.';
  static const notArrived = 'The coins are on their way but have not arrived yet: ask again in a few minutes.';
  static const cannotQuote = 'These coins cannot be made ready just now. Nothing has moved: try again in a moment.';
  static const cannotMove = 'These coins could not be made ready. Nothing was spent: try again in a moment.';
  static const notKnown =
      'This wallet cannot tell just now whether coins are already on their way to it, so it moves nothing. Nothing was spent: try again in a moment.';
  static String short(String amount) => 'Not enough of these coins are on the chain: $amount short.';

  /// The sentences a person reads (the site's own refusals of its params aside).
  static List<String> all() => [title('Pignus'), text('Pignus'), move, moveFee, askedBy, busy, gone, goneEarly, partly, notAll, notArrived,
      cannotQuote, cannotMove, notKnown, short('1.5 GOLD')];
}

/// What a move out of the Ark costs, and what it moves (at least the operator's smallest coin).
typedef MoveQuote = ({BigInt moves, ({String asset, BigInt atoms})? fee});

/// One asset the chain holds too little of: how much to move now ([atoms], zero when a move already
/// under way covers it), its fee, and how much the request needs there in all.
typedef Shortfall = ({String asset, BigInt atoms, ({String asset, BigInt atoms})? fee, BigInt need});

/// The wallet's parts.
class PrepareCoinsDeps {
  PrepareCoinsDeps({
    required this.onchain,
    required this.quote,
    required this.approve,
    required this.move,
    required this.isSameWallet,
    required this.wait,
    required this.short,
    this.coming,
  });

  /// Atoms of [asset] the chain holds in the clear now, as `getUtxos` lists them.
  final Future<BigInt> Function(String asset) onchain;

  /// Atoms of [asset] a move already under way is bringing to the wallet's own address. Throws when
  /// those moves cannot be read: the request is then refused ([PrepareCoinsWords.notKnown]), never
  /// taken as nothing coming, which would ask for the same move twice.
  final Future<BigInt> Function(String asset)? coming;

  /// The move of [atoms] of [asset] to the wallet's own address, quoted; null when this wallet has
  /// nothing elsewhere to move from (developer mode, no Ark). Throws the wallet's own sentence when
  /// it cannot be made now.
  final Future<MoveQuote?> Function(String asset, BigInt atoms) quote;

  /// Shows the approval; true once its owner approves. [cancel] withdraws it.
  final Future<bool> Function(List<Shortfall> shortfalls, String site, SiteCancel cancel) approve;

  /// Starts the move of [atoms] of [asset] to the wallet's own address, as quoted. [cancel] ends the
  /// request: a move still waiting to be made (for the wallet's restore, or a round) is then never
  /// made; one already made is not undone, and returns.
  final Future<void> Function(String asset, BigInt atoms, SiteCancel cancel) move;

  /// True while the wallet is unlocked, is the one the request came from, and the site is paired.
  final Future<bool> Function() isSameWallet;

  /// Resolves once every need is on the chain; throws on timeout or when [same] turns false
  /// (checked on every poll). [cancel] cuts its sleep short.
  final Future<void> Function(List<({String asset, BigInt atoms})> needs, Future<bool> Function() same, SiteCancel cancel) wait;

  /// The sentence for a wallet that cannot move [atoms] of [asset] (nothing held elsewhere, or
  /// developer mode).
  final String Function(String asset, BigInt atoms) short;
}

/// Checks both before dispatch and after each asynchronous preparation step.
class PrepareGuard {
  PrepareGuard(this.cancel, this.current);
  final SiteCancel cancel;
  final bool Function() current;
  bool get ended => cancel.aborted || !current();
  void check() {
    if (ended) throw StateError(PrepareCoinsWords.gone);
  }
  Future<T> run<T>(Future<T> Function() operation) async {
    check();
    final value = await operation();
    check();
    return value;
  }
}

final _hex64 = RegExp(r'^[0-9a-f]{64}$');
final _atoms = RegExp(r'^\d{1,30}$');

/// The site's list, read strictly: one entry per asset (a repeated asset's amounts are added), each
/// a 64-hex asset id and a positive whole number of atoms. Anything else is refused outright.
List<({String asset, BigInt atoms})> readCoins(Object? raw) {
  if (raw is! List || raw.isEmpty) throw StateError(PrepareCoinsWords.notList);
  if (raw.length > SitePrepareCoins.maxCoins) throw StateError(PrepareCoinsWords.tooMany);
  final sums = <String, BigInt>{};
  for (final c in raw) {
    if (c is! Map) throw StateError(PrepareCoinsWords.notList);
    final a = c['asset'];
    if (a is! String || !_hex64.hasMatch(a.toLowerCase())) throw StateError(PrepareCoinsWords.assetId);
    final asset = a.toLowerCase();
    final v = c['amount'];
    final BigInt atoms;
    if (v is String && _atoms.hasMatch(v)) {
      atoms = BigInt.parse(v);
    } else if (v is int && v > 0 && v <= 9007199254740991) {
      atoms = BigInt.from(v);
    } else {
      throw StateError(PrepareCoinsWords.amount);
    }
    if (atoms <= BigInt.zero) throw StateError(PrepareCoinsWords.amount);
    sums[asset] = (sums[asset] ?? BigInt.zero) + atoms;
  }
  return [for (final e in sums.entries) (asset: e.key, atoms: e.value)];
}

/// The approval's rows: each amount moved and its fee, and the site.
List<(String, String)> prepareCoinsRows(List<Shortfall> shortfalls, String site, String Function(BigInt atoms, String asset) word) => [
  for (final s in shortfalls)
    if (s.atoms > BigInt.zero) ...[
      (PrepareCoinsWords.move, word(s.atoms, s.asset)),
      if (s.fee != null) (PrepareCoinsWords.moveFee, word(s.fee!.atoms, s.fee!.asset)),
    ],
  (PrepareCoinsWords.askedBy, site),
];

/// The requests to get coins ready, one at a time.
class SitePrepareCoins {
  static const maxCoins = 32;

  bool _busy = false;

  /// Whether a request is under way.
  bool get busy => _busy;

  final _active = <SiteCancel, String>{};

  /// Ends every request under way at once, or only [site]'s: its approval is withdrawn, its wait
  /// cut short, and the slot is free again without waiting for the next poll.
  void cancel([String? site]) {
    for (final e in [..._active.entries]) {
      if (site == null || e.value == site) e.key.abort();
    }
  }

  /// Answers `{ moved: [{ asset, amount }] }`: what this request moved onto the chain, empty when
  /// the coins were there. [site] names the site in the approval and in [cancel].
  Future<Map<String, Object>> request(Object? rawCoins, String site, PrepareCoinsDeps deps, {SiteCancel? cancel}) async {
    final coins = readCoins(rawCoins);
    // Registered before anything is awaited: [cancel] ends the request from its first read on.
    final ctl = cancel ?? SiteCancel();
    _active[ctl] = site;
    var holding = false;
    final moved = <Map<String, String>>[];
    StateError gone() => StateError(moved.isEmpty ? PrepareCoinsWords.goneEarly : PrepareCoinsWords.gone);
    Future<bool> same() async => !ctl.aborted && await deps.isSameWallet() && !ctl.aborted;

    // `p` as it settles, or the gone-sentence the moment the wallet changes under it.
    Future<T> unlessGone<T>(Future<T> p) {
      if (ctl.aborted) {
        p.ignore();
        throw gone();
      }
      final out = Completer<T>();
      void onAbort() {
        if (!out.isCompleted) out.completeError(gone());
      }

      ctl.listen(onAbort);
      p.then((v) {
        if (!out.isCompleted) out.complete(v);
      }, onError: (Object e, StackTrace st) {
        if (!out.isCompleted) out.completeError(ctl.aborted ? gone() : e, st);
      });
      return out.future.whenComplete(() => ctl.unlisten(onAbort));
    }

    try {
      if (!await same()) throw gone();
      final short = <({String asset, BigInt atoms, BigInt need})>[];
      for (final c in coins) {
        final have = await unlessGone(deps.onchain(c.asset));
        if (have < c.atoms) {
          var coming = BigInt.zero;
          if (deps.coming != null) {
            try {
              coming = await unlessGone(deps.coming!(c.asset));
            } catch (_) {
              if (ctl.aborted) throw gone();
              throw StateError(PrepareCoinsWords.notKnown);
            }
          }
          final missing = c.atoms - have - coming;
          short.add((asset: c.asset, atoms: missing > BigInt.zero ? missing : BigInt.zero, need: c.atoms));
        }
      }
      // Every answer, the one with nothing to move too, is for the wallet and the session it was asked in.
      if (!await same()) throw gone();
      if (short.isEmpty) return {'moved': const <Map<String, String>>[]};
      if (_busy) throw StateError(PrepareCoinsWords.busy);
      _busy = holding = true;
      // Quoted before anything is asked: a move that cannot be made is refused without an approval.
      final shortfalls = <Shortfall>[];
      for (final s in short) {
        if (s.atoms == BigInt.zero) {
          shortfalls.add((asset: s.asset, atoms: BigInt.zero, fee: null, need: s.need));
          continue;
        }
        final q = await unlessGone(deps.quote(s.asset, s.atoms));
        if (q == null) throw StateError(deps.short(s.asset, s.atoms));
        final fee = q.fee != null && q.fee!.atoms > BigInt.zero ? q.fee : null;
        shortfalls.add((asset: s.asset, atoms: q.moves > s.atoms ? q.moves : s.atoms, fee: fee, need: s.need));
      }
      if (!await same()) throw gone();
      final moves = shortfalls.where((s) => s.atoms > BigInt.zero).toList();
      if (moves.isNotEmpty) {
        final ok = await unlessGone(deps.approve(shortfalls, site, ctl));
        if (!ok) throw StateError(SiteLinkWords.rejected);
      }
      for (final s in moves) {
        if (!await same()) throw gone();
        // Awaited outside any race: the slot stays held until this move has settled, however the
        // request was cancelled meanwhile, so two moves can never overlap. A move still waiting to
        // be made when the request ends is never made ([PrepareCoinsDeps.move]).
        try {
          await deps.move(s.asset, s.atoms, ctl);
        } catch (e) {
          // Ended before this move was made: said as what happened, with what moved before it.
          if (ctl.aborted || !await deps.isSameWallet()) throw gone();
          if (moved.isEmpty) rethrow;
          throw StateError(PrepareCoinsWords.partly);
        }
        moved.add({'asset': s.asset, 'amount': '${s.atoms}'});
      }
      // Every asked-for asset, not only the ones that were short: one that was enough may have been
      // spent while its owner decided or the move settled.
      await unlessGone(deps.wait([for (final c in coins) (asset: c.asset, atoms: c.atoms)], same, ctl));
      for (final c in coins) {
        if (await unlessGone(deps.onchain(c.asset)) < c.atoms) throw StateError(PrepareCoinsWords.notAll);
      }
      if (!await same()) throw StateError(PrepareCoinsWords.gone);
      return {'moved': moved};
    } finally {
      _active.remove(ctl);
      if (holding) _busy = false;
    }
  }
}
