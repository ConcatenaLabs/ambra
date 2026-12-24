import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../rust/api.dart' as core;
import '../rust/api/ark_btc.dart' as ark;
import 'ark_limits.dart';
import 'btc_lightning.dart' show decodeBtcInvoice;
import 'user_onchain.dart';
import 'move_backoff.dart';
import 'btc_state.dart';
import 'default_words.dart';
import 'config.dart';
import 'dev_mode.dart';
import 'leaf_service.dart';
import 'lightning_to_ark.dart';
import 'price_service.dart';
import 'wallet_repository.dart';

/// What the ark can pay one address now, in sats ([ArkBtcService.moveRoomOf]): the most, its own fee
/// paid out of what is spendable; that fee; what is spendable; and the least the address takes.
typedef MoveRoom = ({BigInt max, BigInt fee, BigInt spendable, BigInt min});

/// What one payment out of the ark costs on top of its amount, in sats, and whether the ark's
/// coins can pay it as they stand ([ArkBtcService.quote]).
typedef ArkQuote = ({BigInt fee, bool payable});

/// BTC on the Bitcoin ark, in user mode: the wallet's BTC lives there by itself,
/// native bitcoin the holder can always take on the chain. Confirmed BTC at the
/// shared address is moved in by the wallet (one transaction from the address to a
/// board), invoices and other wallets of the ark are paid from it in seconds, and an
/// address is paid out of it on the chain. Developer mode opens it too, so what it holds
/// is counted in BTC's figure, but moves nothing into it or out of it by itself.
///
/// The ark wallet is Second's Bark client in the Rust core (`ambra_core/src/ark_btc.rs`),
/// opened from the same recovery phrase against the default node's ark
/// ([Backend.bitcoinArk]); a custom node has none, and BTC stays as it was.
class ArkBtcService extends ChangeNotifier {
  ArkBtcService._();
  static final ArkBtcService instance = ArkBtcService._();

  /// How often the wallet syncs while the app runs: payments received, boards
  /// confirmed, Lightning receives claimed, coins refreshed before they expire.
  static const tick = Duration(seconds: 20);

  /// How long an open that failed waits before it is tried again.
  static const retry = Duration(minutes: 2);

  /// What a board leaves over the server's least board, in sats, for the fees of the
  /// funding and the board (the web wallet's `BOARD_MARGIN_SATS`).
  static const boardMargin = 1000;

  /// The fee rate of a board's funding transaction, sat/vB.
  static const boardFeeRate = 2.0;

  /// How many of the largest boards the wallet keeps on the ark by itself: past it, BTC at the
  /// address stays there (in the one BTC figure, sendable as ever) until a trade or a payment needs
  /// more. Thousands of coins on the ark would slow every command the wallet makes there.
  static const keepBoards = 4;

  /// Whether the server's limits have been read (its info, from the last handshake): until
  /// they are, the wallet boards nothing and moves nothing into the ark by itself. Every limit
  /// is the server's own; the wallet holds none of its own.
  bool get limitsRead => balance?['min_board'] != null;

  /// What one board may carry (the server's largest coin, a board making one), in sats; null
  /// when the server names no largest or has not been read.
  BigInt? get maxBoard {
    final v = BigInt.tryParse('${balance?['max_board'] ?? ''}');
    return v != null && v > BigInt.zero ? v : null;
  }

  /// The least board the wallet makes by itself, in sats: the server's least board and
  /// [boardMargin]; null before the server's limits are read.
  BigInt? get minBoard {
    final v = BigInt.tryParse('${balance?['min_board'] ?? ''}');
    return v == null ? null : v + BigInt.from(boardMargin);
  }

  /// What a board of [have] sats at the address carries, its funding [fee] off: at most the
  /// server's largest coin ([max], null for none) and at most what the band leaves room for ([cap],
  /// [arkRoom]; null for no limit), whatever is left over staying at the address for later boards;
  /// null below the least board ([min], null before the server's limits are read: nothing is
  /// boarded on a guess).
  static BigInt? boardPlan({required BigInt have, required BigInt fee, required BigInt? min, required BigInt? max, BigInt? cap}) {
    if (min == null) return null;
    var amount = have - fee;
    if (max != null && amount > max) amount = max;
    if (cap != null && amount > cap) amount = cap;
    return amount < min ? null : amount;
  }

  /// The band default mode keeps the ark within, in USD (ark_limits.dart), and BTC's price.
  ArkFigures get band => arkLimitsNow().btc;
  double? get _btcUsd => PriceService.instance.usdPrice('BTC');

  /// How much more BTC the wallet moves into the ark by itself ([boardRoom]): nothing while it holds
  /// a quarter of the resting level or more, else the rest up to it; null for no limit. With no
  /// price yet, nothing moves in until there is one (the web wallet's `arkRoom('BTC')`).
  BigInt? arkRoom() {
    final l = band, p = _btcUsd;
    if (l.board != null && !(p != null && p > 0)) return BigInt.zero;
    return boardRoom(held: held, limitUsd: l.board, price: p, precision: 8);
  }

  /// Whether one BTC payment of [sats] goes to the address rather than into an ark ([goesToAddress]),
  /// and the sentence the review says it with; null when it does not. Default mode only.
  String? directWhy(BigInt? sats) {
    if (DevMode.instance.on || sats == null) return null;
    final l = band;
    if (!goesToAddress(atoms: sats, direct: l.direct, price: _btcUsd, precision: 8)) return null;
    return DefaultWords.byAddressLarge(usdFigure(directUsd(l)!));
  }

  /// The Bitcoin confirmations a board waits for before its BTC can be spent.
  int get boardConfirmations => (balance?['board_confirmations'] as num?)?.toInt() ?? 2;

  /// BTC a trade or a payment asked to have on the ark, beyond what is there (sats), and when.
  BigInt _wanted = BigInt.zero;

  /// Asks for at least [sats] more BTC on the ark, moved from the address now: a board of what is
  /// asked (at least what the wallet keeps there by itself, at most what one board carries), made
  /// at once even while the person is busy, the refusal wait set aside.
  void boardFor(BigInt sats) {
    if (sats <= BigInt.zero) return;
    _wanted = sats;
    _boardRefusedAt = null;
    unawaited(autoBoard(asked: true));
  }

  bool open = false;
  bool _opening = false;

  /// How many boards the wallet made by itself since the app started (see LeafService.boardsMade).
  int boardsMade = 0;
  bool _ticking = false;
  bool _boarding = false;
  Timer? _timer;
  Map<String, dynamic>? balance;
  Object? lastError;
  Object? boardError;
  DateTime? _boardRefusedAt;

  BigInt _sats(String k) => BigInt.tryParse('${balance?[k] ?? 0}') ?? BigInt.zero;

  // ---- leaving the ark alone (bark-wasm's exit commands, `ambra_core` `ark_exit`) ----

  /// How often the wallet asks its one rule whether a coin must leave the ark alone
  /// (`exit_auto`), and how often while one is leaving.
  static const exitEvery = Duration(minutes: 5);
  static const exitMovingEvery = Duration(minutes: 1);

  /// What the BTC row says about BTC leaving the ark alone, in both modes; null when nothing.
  String? exitNote;
  String? _exitKind;

  /// While a coin leaves, or needs the address's BTC to pay its way out, nothing is boarded.
  bool exitHolds = false;
  bool _exitPending = false;
  DateTime? _exitAt;
  String? _exitCost, _exitAmount, _exitSaid;

  /// One of the exit commands, its answer decoded.
  Future<Map<String, dynamic>> exitRun(String command, [Map<String, dynamic> args = const {}]) async =>
      Map<String, dynamic>.from(jsonDecode(await ark.arkExit(command: command, args: jsonEncode(args))) as Map);

  static const _leaving = ['starting', 'on_its_way', 'waiting_out_its_delay', 'claimable'];
  static bool leaving(Map? r) =>
      ((r?['progress'] as Map?)?['exits'] as List? ?? const []).any((e) => _leaving.contains((e as Map)['state']));
  static String _btc(Object? sats) => formatSats(BigInt.tryParse('${sats ?? 0}') ?? BigInt.zero);
  static String formatSats(BigInt n) {
    final w = n ~/ BigInt.from(100000000), f = (n % BigInt.from(100000000)).toString().padLeft(8, '0').replaceAll(RegExp(r'0+$'), '');
    return f.isEmpty ? '$w' : '$w.$f';
  }

  /// What default mode says about `exit_auto`'s answer [r]: the web wallet's exitNoteOf.
  /// -> (kind, text) or null.
  static (String, String)? exitNoteOf(Map? r, {BigInt? pendingSats, String? lastCost, String? lastAmount}) {
    if (r == null) return null;
    final progress = r['progress'] as Map?;
    final claimed = progress?['claimed'] as Map?;
    if (claimed != null) return ('arrived', DefaultWords.exitArrived(_btc(claimed['amount']), lastCost == null ? null : _btc(lastCost)));
    final started = r['started'] as Map?;
    if (r['action'] == 'started' && started != null) return ('started', DefaultWords.exitStarted(_btc(started['amount']), _btc(started['cost'])));
    if (leaving(r)) {
      final p = pendingSats ?? BigInt.zero;
      final amount = p > BigInt.zero ? p : (BigInt.tryParse(lastAmount ?? '') ?? BigInt.zero);
      if (amount > BigInt.zero) return ('moving', DefaultWords.exitMoving(formatSats(amount)));
    }
    if (r['action'] == 'cannot_start') {
      final need = r['needed'] == null ? null : (BigInt.tryParse('${r['needed']}') ?? BigInt.zero) - (BigInt.tryParse('${r['available'] ?? 0}') ?? BigInt.zero);
      if (need != null && need > BigInt.zero) return ('needs', DefaultWords.exitNeedsFees(_btc(r['amount']), formatSats(need)));
      return null;
    }
    var small = BigInt.zero;
    for (final c in (r['not_worth'] as List? ?? const [])) {
      small += BigInt.tryParse('${(c as Map)['amount']}') ?? BigInt.zero;
    }
    if (r['ark'] != null && r['ark'] != 'answering' && small > BigInt.zero) return ('not-worth', DefaultWords.exitNotWorth(formatSats(small)));
    return null;
  }

  /// Asks the one rule (`exit_auto`) every [exitEvery], every [exitMovingEvery] while a coin
  /// leaves; [force] asks now.
  Future<Map?> exitCheck({bool force = false}) async {
    if (!open) return null;
    final last = _exitAt;
    if (!force && last != null && DateTime.now().difference(last) < (_exitPending ? exitMovingEvery : exitEvery)) return null;
    _exitAt = DateTime.now();
    try {
      final r = await exitRun('exit_auto');
      final said = '${r['action']} (${r['ark']})';
      if (said != _exitSaid) debugPrint('[ambra-ark] exit rule: $said');
      _exitSaid = said;
      final started = r['started'] as Map?;
      if (r['action'] == 'started' && started != null) {
        _exitCost = '${started['cost']}';
        _exitAmount = '${started['amount']}';
        debugPrint('[ambra-ark] leaving alone: ${started['started']} cost ${started['cost']}');
      }
      await refresh();
      final pending = BigInt.tryParse('${balance?['pending_exit'] ?? 0}') ?? BigInt.zero;
      _exitPending = leaving(r) || (((r['progress'] as Map?)?['pending'] as num?) ?? 0) > 0;
      final note = exitNoteOf(r, pendingSats: pending, lastCost: _exitCost, lastAmount: _exitAmount);
      if (note != null && note.$1 == 'arrived' && !leaving(r)) _exitCost = _exitAmount = null;
      // What arrived stays said until something else happens; a coin too small to leave is said after it.
      if (_exitKind == 'arrived' && (note == null || note.$1 == 'not-worth')) {
        if (note != null) exitNote = '${exitNote!.split(' The service holding').first} ${note.$2}';
      } else {
        _exitKind = note?.$1;
        exitNote = note?.$2;
      }
      exitHolds = _exitPending || r['action'] == 'started' || r['action'] == 'cannot_start';
      notifyListeners();
      return r;
    } catch (e) {
      debugPrint('[ambra-ark] leaving alone: $e');
      return null;
    }
  }

  /// Developer mode: each coin priced alone, and the start of the exit of [vtxos].
  Future<Map<String, dynamic>> exitEstimate() => exitRun('exit_estimate');
  Future<Map<String, dynamic>> exitStart(List<String> vtxos) async {
    final r = await exitRun('exit_start', {'vtxos': vtxos});
    _exitCost = '${r['cost']}';
    _exitAmount = '${r['amount']}';
    _exitPending = true;
    exitHolds = true;
    _exitAt = null;
    notifyListeners();
    return r;
  }

  /// BTC in the ark now, spendable at once.
  BigInt get spendable => _sats('spendable');

  /// BTC on its way into the ark (a board, a round, a Lightning receive to claim).
  BigInt get arriving => _sats('pending_board') + _sats('pending_in_round') + _sats('claimable_lightning_receive');

  /// Lightning receive sats held by the ark server and claimable by this wallet.
  BigInt get claimableLightningReceive => _sats('claimable_lightning_receive');

  /// Everything of the ark that counts in the BTC figure.
  BigInt get held => spendable + arriving + _sats('pending_lightning_send');

  /// Opens the ark wallet in user mode, in the background; a failure changes nothing
  /// (BTC stays on the chain and in Lightning) and is tried again after [retry].
  Future<void> start() async {
    final server = Backend.bitcoinArk;
    if (open || _opening || server == null) return;
    _opening = true;
    final m = await WalletRepository.instance.readMnemonic();
    if (m == null) {
      _opening = false;
      return;
    }
    try {
      await ark.arkOpen(
          dir: await LeafService.dataDir(), mnemonic: m, network: 'testnet4', server: server, esplora: Backend.testnet4);
      open = true;
      lastError = null;
      await refresh();
      debugPrint('[ambra-ark] open: ${jsonEncode(balance)}');
      // A store made before (another device of the phrase, or this one before a remove and an
      // import) learns here what the phrase's other wallets boarded, received and spent.
      await catchUp();
      _plan(const Duration(seconds: 1));
    } catch (e) {
      lastError = e;
      debugPrint('[ambra-ark] open refused: $e');
      _timer?.cancel();
      _timer = Timer(retry, () => unawaited(start()));
    } finally {
      _opening = false;
      notifyListeners();
    }
  }

  /// Which wallet is open: [stop] moves it on, so a pass begun on a wallet that was stopped or
  /// exchanged for another meanwhile knows, after each step it waited for, that what it holds is
  /// not the open wallet's ([autoBoard], [refresh]).
  int _gen = 0;
  int get walletGeneration => _gen;

  void stop() {
    _gen++;
    _moveBackoff = MoveBackoff();
    _holdAt = null;
    // What was asked of this wallet's ark, refused by it or waited for there is not the next one's.
    _wanted = BigInt.zero;
    _boardRefusedAt = null;
    boardError = null;
    lastError = null;
    _missingSince.clear();
    _timer?.cancel();
    _timer = null;
    _watching = null;
    received = null;
    _caughtUpAt = null;
    if (open) ark.arkClose();
    open = false;
    balance = null;
    notifyListeners();
  }

  Future<void> refresh() async {
    if (!open) return;
    final gen = _gen;
    try {
      final read = Map<String, dynamic>.from(jsonDecode(await ark.arkBalance()) as Map);
      // A read begun on a wallet stopped or exchanged meanwhile is not the open one's.
      if (gen != _gen || !open) return;
      balance = read;
    } catch (e) {
      if (gen != _gen || !open) return;
      lastError = e;
    }
    notifyListeners();
  }

  void _plan(Duration d) {
    _timer?.cancel();
    if (!open) return;
    _timer = Timer(d, () => unawaited(_tick()));
  }

  /// How often the store is brought up to date with the phrase's other wallets while open.
  static const catchUpEvery = Duration(minutes: 5);
  DateTime? _caughtUpAt;

  /// Brings the store up to date with what the phrase's other wallets did; a failure changes
  /// nothing and is tried again at the next [catchUpEvery].
  Future<void> catchUp() async {
    if (!open) return;
    _caughtUpAt = DateTime.now();
    try {
      final t0 = DateTime.now();
      final r = jsonDecode(await ark.arkCatchUp()) as Map;
      final n = (r['recovered'] as List?)?.length ?? 0, gone = (r['spent_elsewhere'] as List?)?.length ?? 0;
      // Boards no wallet of the phrase registered, found on the chain: each taken in, or why not.
      final boards = r['boards'] is List ? (r['boards'] as List) : const [];
      for (final b in boards) {
        if (b is Map) debugPrint('[ambra-ark] board on the chain ${b['funding']} ${b['amount']} sat: ${b['outcome']}');
      }
      if (r['boards'] is Map && (r['boards'] as Map)['error'] != null) {
        debugPrint('[ambra-ark] boards on the chain: ${(r['boards'] as Map)['error']}');
      }
      final taken = boards.where((b) => b is Map && (b['outcome'] == 'adopted' || b['outcome'] == 'recovered')).length;
      if (n > 0 || gone > 0 || taken > 0) {
        debugPrint('[ambra-ark] caught up in ${DateTime.now().difference(t0).inMilliseconds} ms: '
            '$n coins (${r['recovered_sat']} sat) recovered, $gone spent elsewhere, $taken board(s) taken in');
        await refresh();
      }
    } catch (e) {
      debugPrint('[ambra-ark] catch up refused: $e');
    }
  }

  Future<void> _tick() async {
    if (!open || _ticking) return;
    _ticking = true;
    try {
      await ark.arkSync();
      final last = _caughtUpAt;
      if (last == null || DateTime.now().difference(last) >= catchUpEvery) await catchUp();
      await refresh();
      await exitCheck();
      await holdTick();
      await autoBoard();
      // A wallet from before BTC lived on the ark moves its Lightning BTC here by itself.
      unawaited(LightningToArk.instance.tick());
      // And its assets' channels into the tree: the leaf wallet's own pass can be far apart
      // while nothing is on its way.
      unawaited(LightningToArk.instance.tickAssets());
    } catch (e) {
      lastError = e;
      debugPrint('[ambra-ark] sync refused: $e');
    }
    _ticking = false;
    _plan(tick);
  }

  /// Read-only confirmed-chain funding available to a reviewed default-mode action.
  Future<ChainMoney?> chainMoney() async {
    final gen = _gen;
    bool unavailable() => !open || DevMode.instance.on || exitHolds || _boarding ||
        ((balance?['boards_in_progress'] as num?) ?? 0) > 0 || arriving > BigInt.zero;
    if (unavailable()) {
      return null;
    }
    void check() { if (gen != _gen || !open) throw const BringRefusal('wallet-changed'); }
    final mnemonic = await WalletRepository.instance.readMnemonic();
    check();
    if (mnemonic == null) return null;
    final coins = await core.btcConfirmed(mnemonic: mnemonic, t4Api: Backend.testnet4);
    check();
    final have = BigInt.parse(coins.confirmedSats);
    if (have <= BigInt.zero) return null;
    final where = jsonDecode(await ark.arkBoardAddress()) as Map;
    check();
    final fee = BigInt.parse(core.btcDrainFee(address: '${where['address']}', inputs: coins.confirmedCoins, feeRate: boardFeeRate));
    final min = minBoard, max = maxBoard;
    if (min == null) return null;
    final movable = max != null && have > max + fee ? max + fee : have;
    if (unavailable()) return null;
    return ChainMoney(atoms: have, movable: movable, minimum: min, margin: fee + BigInt.from(boardMargin),
      minutes: boardConfirmations * 20 + 10, blocks: boardConfirmations,
      stays: have - fee < min ? 'dust' : null);
  }

  /// Explicit funding submits at most one bounded move; ordinary upkeep remains unchanged.
  Future<BigInt> bringIn(BigInt want, BigInt bound, Future<void> Function(BigInt) prepared) async {
    final gen = _gen;
    if (!open || _boarding || exitHolds || DevMode.instance.on) throw const BringRefusal('busy');
    BigInt? movedFee;
    _wanted = want;
    _boardRefusedAt = null;
    try {
      await autoBoard(asked: true, feeBound: bound, prepared: (fee) async {
        if (gen != _gen) throw const BringRefusal('wallet-changed');
        await prepared(fee);
        if (gen != _gen) throw const BringRefusal('wallet-changed');
        movedFee = fee;
      });
      if (gen != _gen) throw const BringRefusal('wallet-changed');
      if (movedFee == null) throw const BringRefusal('not-ready');
      return movedFee!;
    } finally {
      if (gen == _gen) _wanted = BigInt.zero;
    }
  }

  /// Moves the confirmed BTC at the shared address into the ark: the kit pays all of
  /// it, less the fee, to a new board's funding address from confirmed coins alone, and the ark
  /// wallet boards that transaction. Never while something a person asked for runs or within a
  /// minute of it (the payment spends the address's coins), never before the server's limits are
  /// read nor below its least board ([minBoard]), never above its largest coin ([maxBoard]), and
  /// after a refusal not again for ten minutes. BTC still in the mempool waits at the address for
  /// its block: were its transaction replaced or dropped, a board funded from it would never be
  /// valid (the web wallet's `btcDrainUnsigned` takes confirmed coins only, as this does).
  ///
  /// One pass at a time, taken before anything is awaited, so a trade's [boardFor] and the tick
  /// never both build from the same coins. A pass belongs to the wallet it began on: once that is
  /// stopped or exchanged for another ([stop]), it stops at its next step, and nothing of the old
  /// wallet's is boarded, counted, refused or read into the new one.
  Future<void> autoBoard({bool asked = false, BigInt? feeBound, Future<void> Function(BigInt)? prepared}) async {
    if (!open || _boarding || exitHolds || DevMode.instance.on || (!asked && LeafService.instance.personBusy)) return;
    final refused = _boardRefusedAt;
    if (refused != null && DateTime.now().difference(refused) < const Duration(minutes: 10)) return;
    _boarding = true;
    final gen = _gen;
    bool gone() => gen != _gen || !open;
    try {
      // One board at a time: a board in progress still holds the coins it spends until it is
      // seen on the chain, and the address's balance does not show them spent before then. A
      // board whose transaction the network never took (its broadcast failed) holds nothing, and
      // waiting on it would stop every board after it for good: once the network has not known
      // it for [lostBoard], the BTC at the address is boarded again.
      if (((balance?['boards_in_progress'] as num?) ?? 0) > 0 && !await boardsLost(balance?['boards'])) return;
      if (gone()) return;
      final m = await WalletRepository.instance.readMnemonic();
      if (m == null || gone()) return;
      final min = minBoard, max = maxBoard;
      if (min == null) {
        if (asked) throw const BringRefusal('board-limits-unavailable');
        return;
      }
      // Within the band (ark_limits.dart): only below a quarter of the resting level, back up to
      // it; a trade or a payment that asks for more there gets it.
      var cap = arkRoom();
      final wanted = _wanted;
      if (cap != null && wanted > cap) cap = wanted;
      if (cap != null && cap <= BigInt.zero) return;
      // Only what is confirmed at the address counts: what is still in the mempool is no part of a board.
      final coins = await core.btcConfirmed(mnemonic: m, t4Api: Backend.testnet4);
      if (gone()) return;
      final have = BigInt.parse(coins.confirmedSats);
      if (have < min) {
        if (BigInt.parse(coins.unconfirmedSats) > BigInt.zero || arriving > BigInt.zero) {
          if (boardError != null) {
            boardError = null;
            notifyListeners();
          }
          return;
        }
        if (asked) throw const BringRefusal('below-board-minimum');
        return;
      }
      // Enough is on the ark already, and nothing more was asked for: the rest stays at the address.
      if (wanted <= BigInt.zero && max != null && held >= max * BigInt.from(keepBoards)) return;
      final where = jsonDecode(await ark.arkBoardAddress()) as Map;
      if (gone()) return;
      // The fee of draining every confirmed coin into the board, priced by the core for as many
      // inputs as there are confirmed coins (the web wallet's `boardAmount`), so the payment of
      // everything less it is built whether that spends one coin or ten.
      final fee = BigInt.parse(
          core.btcDrainFee(address: '${where['address']}', inputs: coins.confirmedCoins, feeRate: boardFeeRate));
      // Everything at the address less the fee, but never more than one board may carry: a board
      // over the server's largest coin is refused, and the BTC would never move at all. The rest
      // moves in later boards, one at a time.
      final amount = boardPlan(have: have, fee: fee, min: min, max: max, cap: cap);
      if (amount == null) {
        if (asked) throw const BringRefusal('below-board-fee');
        return;
      }
      if (!asked && LeafService.instance.personBusy) return;
      final tx = await core.btcPrepareConfirmed(
          mnemonic: m,
          t4Api: Backend.testnet4,
          address: '${where['address']}',
          amountSats: amount,
          feeRate: boardFeeRate);
      // Built for the wallet the pass began on: never handed to another.
      if (gone()) return;
      final actualFee = BigInt.parse(tx.feeSats);
      if (feeBound != null && actualFee > feeBound) throw const BringRefusal('fee-moved');
      if (prepared != null) await prepared(actualFee);
      if (gone()) return;
      // A board registered counts as in progress at once, whatever its broadcast does, so the
      // next tick never boards the same coins again.
      balance = {...?balance, 'boards_in_progress': 1};
      final done = jsonDecode(await ark.arkBoardWith(
          txHex: tx.hex, keyIndex: (where['key_index'] as num).toInt(), expiryHeight: (where['expiry_height'] as num).toInt())) as Map;
      if (gone()) return;
      if (done['broadcast_error'] != null) debugPrint('[ambra-ark] board broadcast: ${done['broadcast_error']}');
      boardError = null;
      final waiting = BigInt.tryParse(coins.unconfirmedSats) ?? BigInt.zero;
      debugPrint('[ambra-ark] boarded $amount sat of $have confirmed at the address in ${tx.inputs} coin(s), fee ${tx.feeSats}'
          '${waiting > BigInt.zero ? ' ($waiting sat unconfirmed waits)' : ''}${asked ? ' (asked for $wanted)' : ''}: ${tx.txid}');
      _wanted = wanted > amount ? wanted - amount : BigInt.zero;
      boardsMade++;
      // A sync first, so the figure counts the board at once; and the address read again, so
      // the coin the board spent is not counted on the chain as well meanwhile, and so the receive
      // index passes the address that was paid. The board is made: a sync that fails here
      // neither refuses it nor keeps the address from being read.
      try {
        await ark.arkSync();
      } catch (e) {
        debugPrint('[ambra-ark] sync after the board: $e');
      }
      if (gone()) return;
      try {
        await BtcState.instance.rescan(() async {
          final chain = await core.btcSync(mnemonic: m, t4Api: Backend.testnet4);
          return gone() ? null : chain;
        });
      } catch (_) {}
      if (gone()) return;
      await refresh();
    } catch (e) {
      // A refusal met by a wallet stopped or exchanged meanwhile is not the open one's.
      if (gone()) return;
      boardError = e;
      debugPrint('[ambra-ark] board refused: $e');
      _boardRefusedAt = DateTime.now();
      if (feeBound != null) rethrow;
    } finally {
      _boarding = false;
      notifyListeners();
    }
  }

  /// How often the ark is looked at for a move down to the resting level ([holdTick]).
  static const holdEvery = Duration(minutes: 2);
  DateTime? _holdAt;
  MoveBackoff _moveBackoff = MoveBackoff();

  @visibleForTesting
  Duration get moveRetryDelay => _moveBackoff.delay;
  bool _moving = false;

  /// The core's `offboard_max` for an address, read: the most the ark can pay there now with the
  /// move's own fee paid out of what one move can draw on (`max`), that fee, what is spendable, and
  /// the least the address takes (`min`).
  static MoveRoom moveRoomOf(Map answer) {
    BigInt n(String k) => BigInt.tryParse('${answer[k] ?? ''}') ?? BigInt.zero;
    return (max: n('max'), fee: n('fee'), spendable: n('spendable'), min: n('min'));
  }

  /// The core's `offboard_fee` for an amount, read: the fee the ark pays on top of it. A fee that
  /// does not read is a refusal, never a move sized as if it were free.
  static BigInt moveFeeOf(Map answer) => BigInt.parse('${answer['fee']}');

  /// What the move down carries ([moveOutSats], the web wallet's #530): what is over the resting
  /// level ([over]) less the move's own [fee], which the ark pays on top of what it sends, so it then
  /// rests at its level rather than that fee below it; and no more than the ark can pay once that
  /// fee is paid out of what it can spend ([room]'s `max`). Nothing when the fee is as much as what
  /// is over (a move that would cost more than it brings down), nor when what is left is under the
  /// least the address takes ([room]'s `min`), as when the fee takes all that is spendable.
  static BigInt moveDownSats(BigInt over, BigInt fee, MoveRoom room) {
    final sats = moveOutSats(over, fee, room.max);
    return sats > BigInt.zero && sats >= room.min ? sats : BigInt.zero;
  }

  /// Once the ark holds the band's ceiling, everything above its resting level moves out to the
  /// wallet's own address in one move ([moveOutAtoms]), less the move's own fee so the ark rests at
  /// its level, and sized so that fee is paid out of what the ark can spend ([moveDownSats]); never in
  /// developer mode (whose places are the person's), never while a person is busy or one such move is
  /// under way, at most every [holdEvery]. Nothing moves while the fee is as much as what is over, or
  /// would take all that is spendable (most of the ark still arriving), and that is no refusal: the
  /// retry wait stands as it was, and the move goes once it is worth its fee and can be paid. The web
  /// wallet's `arkHoldTick`.
  Future<void> holdTick({
    bool force = false,
    @visibleForTesting DateTime? now,
    @visibleForTesting BigInt? excess,
    @visibleForTesting BigInt? overFee,
    @visibleForTesting MoveRoom? room,
    @visibleForTesting Future<void> Function(BigInt)? moveOut,
  }) async {
    if (!open || _moving || exitHolds || DevMode.instance.on || LeafService.instance.personBusy) return;

    final l = band;
    final over = excess ?? moveOutAtoms(held: held, board: l.board, hold: l.hold, price: _btcUsd, precision: 8);
    if (over <= BigInt.zero) {
      _moveBackoff.reset();
      _holdAt = null;
      return;
    }
    final at = _holdAt;
    final clock = now ?? DateTime.now();
    final backoff = _moveBackoff;
    if (!backoff.ready(clock)) return;
    if (!force && at != null && !clock.isBefore(at) && clock.difference(at) < holdEvery) return;
    _holdAt = clock;
    _moving = true;
    bool gone() => !identical(backoff, _moveBackoff) || !open;
    try {
      // Nothing spendable yet (all of it still arriving): nothing to price or move.
      if (spendable <= BigInt.zero) return;
      // The wallet's own address, which the move pays and the ark prices it for; a test that both
      // prices and makes the move itself needs none.
      String? to;
      if (moveOut == null || overFee == null || room == null) {
        final m = await WalletRepository.instance.readMnemonic();
        if (m == null || gone()) return;
        to = (await core.receiveAddressAt(mnemonic: m, index: BtcState.instance.unifiedNext, confidential: false)).address;
        if (gone()) return;
      }
      // The move priced by the ark for this address as the web wallet's `arkHoldTick` prices it: the
      // fee of moving all that is over (the core's `offboard_fee`, `btcArk.quote(to, over)`). Bark's
      // offboard fee is a base, the output's weight and a rate on the amount sent, so the fee of what
      // then moves, less, is no more: the ark rests at its level or the few sats that saves above it.
      final fee = overFee ?? moveFeeOf(jsonDecode(await ark.arkOffboardFee(destination: to!, sats: over)) as Map);
      if (gone()) return;
      if (moveOutSats(over, fee) <= BigInt.zero) {
        debugPrint('[ambra-ark] [ark limit] $over sat over the resting level waits: the move\'s fee $fee is as much');
        return;
      }
      // And no more than the ark can pay there with that fee on top, out of what it can spend (the
      // core's `offboard_max`, `btcArk.max(to)`).
      final r = room ?? moveRoomOf(jsonDecode(await ark.arkOffboardMax(destination: to!)) as Map);
      if (gone()) return;
      final sats = moveDownSats(over, fee, r);
      if (sats <= BigInt.zero) {
        debugPrint('[ambra-ark] [ark limit] $over sat over the resting level waits: ${r.max} sat payable of '
            '${r.spendable} spendable, the move\'s fee $fee, the address takes ${r.min} at least');
        return;
      }
      if (moveOut != null) {
        await moveOut(sats);
        backoff.reset();
        return;
      }
      final sent = await ark.arkSend(destination: to!, sats: sats);
      backoff.reset();
      debugPrint('[ambra-ark] [ark limit] moved $sats sat of BTC (fee $fee) to the wallet\'s address '
          '${(jsonDecode(sent) as Map)['txid']}');
      await refresh();
    } catch (e) {
      backoff.failed(now ?? DateTime.now());
      debugPrint('[ambra-ark] [ark limit] moving out: $e');
    } finally {
      _moving = false;
    }
  }

  /// How long a board's funding transaction may be unknown to the network before the board is
  /// taken as never made.
  static const lostBoard = Duration(minutes: 10);
  final Map<String, DateTime> _missingSince = {};

  /// Whether every board in progress ([boards], the core's `boards`) has a funding transaction
  /// the network has not known for [lostBoard]. Any doubt (no list, the explorer unreachable,
  /// one transaction known) is no.
  Future<bool> boardsLost(Object? boards, {Future<int> Function(String txid)? status, DateTime? at}) async {
    if (boards is! List || boards.isEmpty) return false;
    final gen = _gen;
    final ask = status ??
        (String txid) async => (await http
                .get(Uri.parse('${Backend.testnet4}/tx/$txid/status'), headers: Backend.authHeaders)
                .timeout(const Duration(seconds: 20)))
            .statusCode;
    final now = at ?? DateTime.now();
    for (final b in boards) {
      final txid = b is Map ? b['funding_txid']?.toString() : null;
      if (txid == null) return false;
      int code;
      try {
        code = await ask(txid);
      } catch (_) {
        return false;
      }
      if (gen != _gen) return false;
      if (code != 404) {
        _missingSince.remove(txid);
        return false;
      }
      final since = _missingSince.putIfAbsent(txid, () => now);
      if (now.difference(since) < lostBoard) return false;
    }
    debugPrint('[ambra-ark] ${boards.length} board(s) never reached the network: boarding again');
    return true;
  }

  /// What a destination is to the ark wallet: `ark`, `lightning`, `onchain` or `none`.
  String kindOf(String destination) => ark.arkKindOf(destination: destination);

  /// The core's `pay_fee` for a Lightning payment, read. A fee that does not read is a refusal,
  /// never a payment reviewed as free.
  static ArkQuote payQuoteOf(Map answer) => (fee: _quotedFee(answer), payable: true);

  /// The core's `offboard_fee` for a payment to a Bitcoin address, read. With no coins found to
  /// pay it (`vtxos` 0) the ark cannot make it now, and the fee is only the most it could be.
  static ArkQuote offboardQuoteOf(Map answer) {
    final vtxos = answer['vtxos'];
    return (fee: _quotedFee(answer), payable: vtxos is int && vtxos > 0);
  }

  static BigInt _quotedFee(Map answer) {
    final fee = moveFeeOf(answer);
    if (fee < BigInt.zero) throw const FormatException('a negative fee');
    return fee;
  }

  /// What paying [sats] to [destination], of [kind] ([kindOf]), costs now. A payment to another
  /// wallet of the ark costs nothing.
  Future<ArkQuote> quote(String kind, String destination, BigInt sats) async => switch (kind) {
        'lightning' => payQuoteOf(jsonDecode(await ark.arkPayFee(sats: sats)) as Map),
        'onchain' => offboardQuoteOf(jsonDecode(await ark.arkOffboardFee(destination: destination, sats: sats)) as Map),
        'ark' => (fee: BigInt.zero, payable: true),
        _ => throw ArgumentError.value(kind, 'kind'),
      };

  /// Whether [error] is [payInvoice] refusing a fee above the one it was held to.
  static bool feeRefused(Object error) => '$error'.contains("refused: the payment's fee");

  /// Pays [invoice] out of the ark, refused with nothing moved when its fee is over [maxFee].
  /// The answer is [send]'s for an invoice (`state`, `payment_hash`); a payment that failed
  /// throws.
  Future<Map<String, dynamic>> payInvoice(String invoice, {required BigInt maxFee}) async {
    final hash = '${decodeBtcInvoice(invoice)['payment_hash']}';
    LeafService.instance.personActed();
    final out = Map<String, dynamic>.from(
        jsonDecode(await ark.arkPay(invoice: invoice, maxFeeSats: maxFee, wait: true)) as Map);
    unawaited(refresh());
    if (out['state'] == 'failed') throw StateError('${out['reason'] ?? 'the payment failed'}');
    return {...out, 'payment_hash': hash};
  }

  /// Pays [sats] (null: the invoice's own amount) to [destination] out of the ark. For an
  /// invoice the answer carries the payment's `state` and `payment_hash`: `complete` once the
  /// payee took it, `pending` while the payee holds it without taking it yet ([payOutcome]
  /// follows it to its end).
  Future<Map<String, dynamic>> send(String destination, BigInt? sats) async {
    LeafService.instance.personActed();
    final out = Map<String, dynamic>.from(jsonDecode(await ark.arkSend(destination: destination, sats: sats)) as Map);
    unawaited(refresh());
    return out;
  }

  /// A payment out of the ark that its payee holds (a hold invoice), followed to its end:
  /// `complete` when they take it, `came-back` when it fails back (the BTC is the wallet's
  /// again), or `pending` still after [until]. The web wallet's `payOutcome`.
  Future<String> payOutcome(String hash,
      {Duration until = const Duration(minutes: 30), Duration every = const Duration(seconds: 3)}) async {
    final t0 = DateTime.now();
    while (true) {
      final st = await payState(hash);
      if (st == 'complete' || st == 'came-back') {
        await refresh();
        return st!;
      }
      if (DateTime.now().difference(t0) >= until) return 'pending';
      await Future.delayed(every);
    }
  }

  /// One look at the payment [hash] out of the ark, the server asked how it stands: `complete`,
  /// `came-back`, `pending`, or null when it could not be read now.
  Future<String?> payState(String hash) async {
    if (!open) return null;
    try {
      final r = jsonDecode(await ark.arkPayStatus(hash: hash, drive: true)) as Map;
      return switch (r['state']) {
        'complete' => 'complete',
        'none' || 'failed' => 'came-back',
        'pending' => 'pending',
        _ => null,
      };
    } catch (e) {
      debugPrint('[ambra-ark] payment status: $e');
      return null;
    }
  }

  /// An invoice of [sats] paid into the ark. While it runs the wallet looks for its payment
  /// every [watchEvery] and claims it at once ([received] then names it); a newer invoice
  /// takes the watch over.
  ///
  /// With [descriptionHash] (64 hex characters) the invoice commits to that hash in place of a
  /// memo: a payment name's, the SHA-256 of the LNURL-pay metadata its payer was served.
  /// The wallet refuses an invoice without exactly that hash, so no other is ever handed on.
  Future<String> invoice(BigInt sats, {String? descriptionHash}) async {
    final out = jsonDecode(descriptionHash == null
        ? await ark.arkInvoice(sats: sats)
        : await ark.arkInvoiceCommitted(sats: sats, descriptionHash: descriptionHash)) as Map;
    final hash = '${out['payment_hash']}';
    final until = ((out['expires_at'] as num?)?.toInt() ?? 0) * 1000;
    _watching = hash;
    unawaited(_watch(hash, sats, until));
    return '${out['invoice']}';
  }

  /// An invoice of [sats] paid into the ark, with its payment hash and expiry (unix seconds),
  /// watched and claimed as [invoice] does.
  Future<({String invoice, String paymentHash, int? expiresAt})> invoiceWithMeta(BigInt sats) async {
    final out = jsonDecode(await ark.arkInvoice(sats: sats)) as Map;
    final hash = '${out['payment_hash']}';
    final exp = (out['expires_at'] as num?)?.toInt();
    _watching = hash;
    unawaited(_watch(hash, sats, (exp ?? 0) * 1000));
    return (invoice: '${out['invoice']}', paymentHash: hash, expiresAt: exp);
  }

  /// One look at an ark Lightning receive [hash], claiming it when [claim] is true.
  Future<Map<String, dynamic>> receiveStatus(String hash, {bool claim = true}) async =>
      Map<String, dynamic>.from(jsonDecode(await ark.arkReceiveStatus(hash: hash, claim: claim)) as Map);

  /// How often an open invoice's payment is looked for.
  static const watchEvery = Duration(seconds: 3);

  String? _watching;

  /// The last invoice of the ark's that was paid and claimed: its hash and what arrived of it.
  ({String hash, BigInt sats})? received;

  Future<void> _watch(String hash, BigInt sats, int untilMs) async {
    while (open && _watching == hash && DateTime.now().millisecondsSinceEpoch < untilMs) {
      await Future.delayed(watchEvery);
      if (!open || _watching != hash) return;
      try {
        final gen = _gen;
        final st = jsonDecode(await ark.arkReceiveStatus(hash: hash, claim: true)) as Map;
        if (gen != _gen) return;
        if (st['state'] == 'paid') {
          final movements = await history();
          if (gen != _gen || !open || _watching != hash) return;
          _watching = null;
          received = (hash: hash, sats: creditedSats(st, movements, hash, sats));
          debugPrint('[ambra-ark] invoice paid and claimed: $hash');
          await refresh();
          return;
        }
        if (st['state'] == 'unknown') return;
      } catch (e) {
        debugPrint('[ambra-ark] invoice watch: $e');
      }
    }
  }

  /// What a paid invoice of [invoiced] sats put into the ark: what Bark's own movement for the
  /// payment [hash] credited (the web wallet's `invoiceStatus`), else the `net` the receive status
  /// [status] estimates, else its amount.
  static BigInt creditedSats(Map status, List<Map> movements, String hash, BigInt invoiced) {
    BigInt? figure(String key) {
      final v = BigInt.tryParse('${status[key]}');
      return v != null && v >= BigInt.zero ? v : null;
    }

    final amount = figure('amount') ?? invoiced;
    for (final m in movements) {
      if (m['status'] != 'successful' ||
          (m['subsystem'] as Map?)?['name'] != 'bark.lightning_receive' ||
          '${(m['metadata'] as Map?)?['payment_hash']}'.toLowerCase() != hash.toLowerCase()) {
        continue;
      }
      final credited = BigInt.tryParse('${m['effective_balance']}');
      if (credited != null && credited > BigInt.zero && credited <= amount) return credited;
    }
    return figure('net') ?? amount;
  }

  /// The ark's movements, newest first (Bark's history), or none while it is not open.
  Future<List<Map>> history({int limit = 200}) async {
    if (!open) return const [];
    try {
      return (jsonDecode(await ark.arkHistory(limit: limit)) as List).whereType<Map>().toList();
    } catch (e) {
      debugPrint('[ambra-ark] history: $e');
      return const [];
    }
  }

  /// A new address of the ark: another wallet of the same ark pays it in seconds.
  /// The ark wallet synced with its server (what was paid to it taken in), then read again: what a
  /// screen that says BTC arrived on the ark waits for, so the figure it shows agrees.
  Future<void> syncNow() async {
    if (!open) return;
    await ark.arkSync();
    await refresh();
  }

  Future<String> address() async => '${(jsonDecode(await ark.arkAddress()) as Map)['address']}';
}
