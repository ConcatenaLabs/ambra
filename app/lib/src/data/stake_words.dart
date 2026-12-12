/// What the Stake screen says in default mode, and how it reads the pool board in plain words.
///
/// The web wallet's docs/DEFAULT_MODE.md "Stake, pools and Mix" (change them together). Every
/// string here is checked against [kUserModeForbiddenWords] (stake_words_test.dart).
library;

import 'default_words.dart';

/// Every string the Stake screen shows in default mode.
class StakeWords {
  static const title = 'Stake';

  // What staking is for.
  static const whatTitle = 'What staking is for';
  static const what =
      'Staking puts your Sequence tokens (tSEQ) to work making the network\'s blocks. Whoever makes a '
      'block earns the fees paid in it, in whatever assets they were paid. Your staked tSEQ also sets '
      'your tier on Levo. Only tSEQ can be staked, and it stays yours the whole time.';

  // How much.
  static const howMuchTitle = 'How much';
  static String howMuch(String min, String have) => 'At least $min tSEQ. You hold $have tSEQ.';

  // Where it goes.
  static const whereTitle = 'Where your stake makes blocks';
  static const where =
      'A phone cannot make blocks itself, so your stake makes them through a pool you choose. The pool '
      'never holds your stake and can never spend it; you can leave it, or move to another, without asking anyone.';

  // What it costs.
  static const costTitle = 'What it costs';
  static const cost =
      'A small network fee to stake, and another to take it back. The pool keeps part of what your '
      'stake earns (its commission, shown with each pool). While staked, your tSEQ cannot be spent.';

  // How to get it back.
  static const backTitle = 'How to get it back';
  static const back =
      'A stake stays locked for about 15 days. Then press Take back: about two weeks later it is '
      'ready, and Return to wallet puts it back in your balance.';

  // Step one: the stake.
  static const step1 = '1. Stake';
  static const amount = 'Amount (tSEQ)';
  static const review = 'Review stake';
  static String reviewTitle(String amount) => 'Stake $amount tSEQ?';
  static const reviewBody =
      'It stays in your balance but cannot be spent while it is staked: it is locked for about 15 '
      'days, and comes back about two weeks after you take it back.';
  static const stake = 'Stake';
  static String staked(String amount) => 'Staked $amount tSEQ. Now choose a pool for it below.';
  static String tooLittle(String min) => 'The least you can stake is $min tSEQ.';
  static String notEnough(String short) => DefaultWords.notEnough(short, 'tSEQ');

  // What a stake, a pool's membership and a mix need is moved out of the Ark first, in default
  // mode's own sentences (default_words.dart), as a confidential payment's is.
  static String movingOut(String what, String purpose, [int? minutes]) => DefaultWords.movingOut(what, purpose, minutes);
  static String cannotMoveNow(String what) => DefaultWords.cannotMoveNow(what);
  static const notMoved = DefaultWords.notMoved;
  static const notArrived = DefaultWords.notReady;
  static const purposeStake = 'staked';
  static const purposeJoin = 'used to join the pool';

  // Step two: the pool.
  static const step2 = '2. Choose a pool';
  static const noPools =
      'No pool is open to join right now. Your stake is safe and stays yours; come back to choose one later.';
  static const join = 'Join this pool';
  static const move = 'Move to this pool';
  static const leave = 'Leave this pool';
  static const chooseFirst = 'Choose a pool first.';
  static String joinTitle(String pool) => 'Join $pool?';
  static String moveTitle(String pool) => 'Move to $pool?';
  static const joinBody =
      'Your stake makes blocks through this pool. Your stake does not move, and the pool can never spend '
      'it. You can leave without asking anyone. What you trust the pool with is paying you what it promised.';
  static const moveBody =
      'Your stake makes blocks through the new pool instead. Your stake does not move, and neither pool can '
      'spend it.';

  // The rows of a join's, a move's and a leave's confirmation (the web wallet's rows).
  static const rowKept = 'Kept with the pool';
  static const rowFee = 'Network fee';
  static const rowFees = 'Network fees';
  static const rowBack = 'Comes back to your wallet';
  static const rowStake = 'Your stake';
  static const rowStakeValue = 'does not move; the pool can never spend it';
  static const rowStakeStays = 'stays staked';
  static const rowPoolSize = 'Its size';
  static String joinKeeps(String amount) =>
      '$amount tSEQ is kept with the pool while you are in it, and comes back when you leave, less the network '
      'fee of leaving';
  static String joinFee(String amount) => '$amount tSEQ to make the membership';
  static String joinFees(String amount, String payment) =>
      '$amount tSEQ to make the membership, and $payment tSEQ for the payment';
  // The payment's fee before its tSEQ is moved out of the Ark: shown in full before it is sent.
  static String joinFeesAfterMove(String amount) =>
      '$amount tSEQ to make the membership, and the payment\'s own fee, shown before it is sent';
  // A leave waiting for a block may be sped up by the wallet (child pays for parent).
  static String leaveSpeedUp(String amount) => 'If it waits, the wallet may pay at most $amount tSEQ more to get it into a block.';
  // The Leave confirmation, when a join of this key that could still be mined waits in the mempool.
  static String joinStillWaiting(String pool) =>
      'A join to $pool from this wallet is still waiting. After you leave, it can go through, and you would then be in $pool.';
  static String moveFee(String amount) => '$amount tSEQ, from what is kept with the pool';
  static String keptAfter(String amount) => '$amount tSEQ';
  static String leaveBack(String amount) => '$amount tSEQ kept with the pool comes back to your wallet';
  static const leaveTitle = 'Leave this pool?';
  static const leaveBody =
      'Your stake stops making blocks through this pool. This does not take your stake back: your tSEQ '
      'stays staked, and you can join another pool.';
  static const inPool = 'Your stake makes blocks through this pool.';
  static String joined(String pool) => 'Joined $pool.';
  static String moved(String pool) => 'Moved to $pool.';
  static const left = 'Left the pool.';
  static const noStakeYet = 'Stake first: a pool makes blocks with your stake.';

  // Where this wallet stands with pools: the rows of the staking rule's R4, word for word, the
  // first that fits shown. POOL is the pool's name ([poolName]).
  static const couldNotRead = 'Could not read where this wallet stands.';
  // Row 1 when the reading stopped at its cap; the core's own refusal, word for word, is the first.
  static const historyTooLongCore = 'This wallet\'s staking history is too long to read here.';
  static const historyTooLong = 'This wallet\'s staking history is too long to read here. Reload tries again.';
  static String movingTo(String pool) => 'Moving to $pool: waiting for a block.';
  static String leavingPool(String pool) => 'Leaving $pool: waiting for a block.';
  static const moveUnseen = 'The network has not shown this move.';
  static const leaveUnseen = 'The network has not shown this leave.';
  static const doItAgain = 'You can do it again: only one can go through.';
  static String inPoolNamed(String pool) => 'In $pool.';
  static String joiningPool(String pool) => 'Joining $pool: waiting for a block.';
  static const joinNotInTime = 'This join was not included in time. You can join again.';
  static const paymentInBlock =
      'The payment for this join is in a block, the join itself is not. You can join again: only one of the two can '
      'go through.';
  static const paymentWaiting =
      'The payment for this join is waiting for a block, and the network has not shown the join itself. You can join '
      'again: only one of the two can go through.';
  static const joinUnseen = 'The network has not shown this join. You can join again: only one of the two can go through.';
  static const notInPool = 'You are not in a pool.';
  // The buttons the rows offer.
  static const reload = 'Reload';
  // Row 1 when a note this phone kept of an earlier step is not whole.
  static const notesIncomplete =
      'A note this phone kept of an earlier step with a pool is incomplete, so where this wallet stands cannot be read, '
      'and no step with a pool is sent. Sending all of your tSEQ to yourself still works.';
  // Under the row: a move or a leave noted earlier that does not spend the membership in force.
  static String keptStep(String kind) =>
      'A ${kind == 'leave' ? 'leave' : 'move'} noted earlier is still kept; it does nothing now.';
  // The Send tab, when the network refused a send because it holds a step with a pool of this
  // wallet that uses the same coins.
  static const sendHeldStep =
      'Nothing was sent: the network is holding a step with a pool from this wallet that uses these coins. The Stake '
      'screen shows where that step stands; once it is in a block, this can be sent again.';
  static const rowJoin = 'Join';
  static const rowMove = 'Move';
  static const rowLeave = 'Leave';
  static const moveAgain = 'Move again';
  static const leaveAgain = 'Leave again';
  static const joinAgain = 'Join again';
  static const chooseAnotherPool = 'Choose another pool';
  // Right after a join is sent, when the node did not take it: one sentence until a later block,
  // the node's reason in plain words ([reasonWords]), never its own.
  static String notTaken(String reason) => 'The network did not take this join: $reason.';
  static const reasonFee = 'its fee is less than the network asks for today';
  static const reasonSpent = 'a coin it spends is already spent, or not known to the network yet';
  static const reasonMember = 'the network already holds a membership of this wallet';
  static const reasonUnread = 'the network could not read it';
  static const reasonRule = 'it breaks one of the network’s rules';

  /// The node's reason for a refusal, in plain words (the three wallets' words).
  static String reasonWords(String why) {
    final w = why.toLowerCase();
    if (RegExp(r'min relay fee not met|insufficient fee|rejecting replacement|not enough additional fees|\bdust\b|mempool min fee|insufficient priority')
        .hasMatch(w)) {
      return reasonFee;
    }
    if (w.contains('missingorspent') || w.contains('missing-inputs')) return reasonSpent;
    if (RegExp(r'bad-delegation-(?:exists|conflict)').hasMatch(w)) return reasonMember;
    if (w.contains('decode')) return reasonUnread;
    return reasonRule;
  }
  static const sendAllToSelf = 'Send all my tSEQ to myself';
  // The core's refusal of a join whose tSEQ is partly in confidential coins (the web wallet's words).
  static const joinCoinsConfidential =
      'Some of the tSEQ this join needs is in confidential coins, which a join cannot spend. Send all of your tSEQ '
      'to yourself, then try again once that payment is in a block.';
  static const sendAllNoFee = 'This needs its fee paid in tSEQ, which this wallet cannot do just now. Nothing was sent.';
  // R5: a new step the node refused as a conflict with a step it holds, or as a replacement paying
  // too little.
  static const earlierWaits =
      'The network is already holding an earlier step from this wallet that uses these coins. This screen shows where '
      'you stand once it reaches a block.';
  static const stepChanged =
      'Something changed since this was shown, so nothing was sent. Here it is again with today\'s figures.';
  // A step sent when the network's answer was lost: it may be out.
  static const sentNotSure =
      'Sent. The network\'s answer did not arrive, so whether it has the step is not known yet: the Stake screen '
      'shows it once it is read. Nothing more is paid.';
  static const stepNotNow = 'That step cannot be taken right now: the Stake screen shows where this wallet stands.';
  // Said once, when a join's family ended because its coins went to another transaction of this wallet.
  static const noticeSpent = 'This join did not go through: its coins were used by another payment from this wallet.';
  // A pool that would hold a third or more of all stake with this wallet's stake in it.
  static String poolLarge(String pct) => 'With your stake in it, this pool would hold $pct of all stake: a third or more.';
  static String poolLargeNow(String pct) => 'With your stake in it, this pool holds $pct of all stake: a third or more.';
  // Before this session has read the network's fees, no staking step is shown or built.
  static const ratesReading =
      'Reading today\'s network fees. Staking, joining, moving, leaving and taking back wait until they are read.';
  static const ratesFailed =
      'Today\'s network fees could not be read, so staking, joining, moving, leaving and taking back wait. Nothing '
      'was done.';

  // A stake in no pool (asked once per stake): the web wallet's IDLE_WORDS.
  static const idleTitle = 'Your stake is not making blocks';
  static String idleBody(String amount) =>
      'Your $amount tSEQ stake is in no pool, so it makes no blocks and earns nothing: this wallet cannot make '
      'blocks itself. What would you like to do with it?';
  static const idleJoinHead = 'Join a pool';
  static const idleJoinIntro =
      'The pool makes blocks with your stake. Your stake does not move, the pool can never spend it, and you can '
      'leave without asking anyone. Pools producing their share come first, then the smallest; none holding a '
      'third of all stake is offered.';
  static const idleJoinPick = 'Choose a pool above to join it.';
  static const idleJoin = 'Join';
  static const idleNoPool = 'No pool is making blocks right now, so there is none to join yet.';
  // True whichever rule left each pool out (too large, not paying its members, a change announced, all of it kept as
  // commission, not eligible, not rated): one sentence, not a list (the web wallet's words).
  static const idleNoPoolOffered =
      'No pool can be suggested right now: none of the pools making blocks meets everything this wallet asks of a '
      'pool it suggests. You can still choose one yourself on the Stake screen.';
  static const idleTakeBackHead = 'Take it back';
  static const idleTakeBackNow =
      'It stops counting as stake once this confirms, and is ready to return to your wallet about two weeks later.';
  static String idleTakeBackLater(String date) =>
      'It is locked until about $date. When the lock has passed, this wallet shows you that step to confirm, the '
      'next time you open it. About two weeks after that, it can return to your wallet: that is a step you confirm '
      'too.';
  static const idleTakeBackLaterUndated =
      'It is still locked, and its unlock date could not be read just now. When the lock has passed, this wallet '
      'shows you that step to confirm, the next time you open it. About two weeks after that, it can return to your '
      'wallet: that is a step you confirm too.';
  static String idleTakeBackWhich(String amount) =>
      'This takes back your $amount tSEQ stake. Your other stakes stay as they are, and are asked about next time.';
  static const idleTakeBack = 'Take back';
  static const idleTakeBackLaterButton = 'Take back when it unlocks';
  static const idleNotNow = 'Not now';
  static const idleSet = 'When its lock has passed, this wallet shows you that step to confirm.';

  // A stake set to be taken back, on its line, and its buttons.
  static const reminderSet = 'you chose to take it back: when its lock has passed, you are asked to confirm';
  static const reminderDue = 'its lock has passed, and you chose to take it back';
  static const takeBackNow = 'Take back now';
  static const keepStaked = 'Keep staked';

  // A choice made at start-up that the Stake screen could not carry out.
  static const choiceUnread = 'Could not check whether this wallet is in a pool. Nothing was done; try again in a moment.';
  static const choiceInPool = 'This wallet is already in a pool, joined from another device. Nothing was done.';
  static const choiceStale =
      'That stake can no longer be taken back from here: the list of your stakes shows where it stands. Nothing was '
      'done.';
  static const choiceLocked = 'Your choice was not carried out because the wallet locked first. Choose again below.';
  static const choiceTitle = 'Nothing was done';
  static const ok = 'OK';

  // A move or a leave refused before its confirmation.
  static const refusedTitle = 'Not possible right now';
  static const joinMovesOut =
      'Your tSEQ for this is in the Ark, so what joining needs is moved out to your wallet first, with its own '
      'small network fee.';

  // A pool as the list shows it.
  /// A pool by the first eight characters of its key; a key this phone does not have whole (a
  /// payment another device made toward a pool it never named here) is said in words.
  static String poolName(String? key) =>
      key != null && RegExp(r'^[0-9a-fA-F]{8}').hasMatch(key) ? 'Pool ${key.substring(0, 8)}' : unknownPool;
  static const unknownPool = 'a pool this phone does not know';
  static const producing = 'Producing its share';
  static const missingSome = 'Missing some blocks';
  static const mostlyOffline = 'Mostly offline';
  static const notProducing = 'Not producing yet';
  static const tooSmall = 'Too small to make blocks yet';
  static String share(String pct) => '$pct of all stake';
  static String members(int n) => n == 1 ? '1 member' : '$n members';
  static String payKeepsAll() => 'Has promised to pay nothing: it keeps what its blocks earn.';
  static String paySplit(String commission) => 'Pays each member its share of every block, less $commission.';
  static String payLottery(String commission) =>
      'Pays one member per block, drawn by stake: your share over time, in occasional lumps, less $commission.';
  static const payFixed = 'Pays a fixed address it chose; nothing obliges it to share with you.';
  static String changing(int blocks) => 'Has announced a change to what it pays, in $blocks blocks. Leave before then if you do not accept it.';

  // Your stakes.
  static const yours = 'Your stakes';
  static const none = 'No stakes yet. A stake made with this recovery phrase in any Sequentia wallet shows here.';
  static const looking = 'Looking for your stakes…';
  static const takeBack = 'Take back';
  static const returnToWallet = 'Return to wallet';
  static String takeBackTitle(String amount) => 'Take back $amount tSEQ?';
  static const takeBackBody =
      'It stops making blocks once this confirms, and is ready to return to your wallet about two weeks '
      'later. The network fee is taken from it.';
  static String returnTitle(String amount) => 'Return $amount tSEQ to your wallet?';
  static const returnBody = 'This puts it back in your balance, where it can be spent. The network fee is taken from it.';

  static List<String> all() => [
        title,
        whatTitle,
        what,
        howMuchTitle,
        howMuch('40,000', '1'),
        whereTitle,
        where,
        costTitle,
        cost,
        backTitle,
        back,
        step1,
        amount,
        review,
        reviewTitle('1'),
        reviewBody,
        stake,
        staked('1'),
        tooLittle('40,000'),
        notEnough('1'),
        movingOut('1 tSEQ', purposeStake),
        movingOut('1 tSEQ', purposeJoin),
        cannotMoveNow('1 tSEQ'),
        notMoved,
        notArrived,
        step2,
        noPools,
        join,
        move,
        leave,
        chooseFirst,
        joinTitle('Pool 0000aaaa'),
        moveTitle('Pool 0000aaaa'),
        joinBody,
        leaveTitle,
        leaveBody,
        inPool,
        joined('Pool 0000aaaa'),
        moved('Pool 0000aaaa'),
        left,
        noStakeYet,
        moveBody,
        rowKept,
        rowFee,
        rowFees,
        rowBack,
        rowStake,
        rowStakeValue,
        rowStakeStays,
        rowPoolSize,
        joinKeeps('0.001'),
        joinFee('0.0000074'),
        joinFees('0.0000074', '0.0000038'),
        joinFeesAfterMove('0.0000074'),
        leaveSpeedUp('0.0012'),
        joinStillWaiting('Pool 02aabbcc'),
        couldNotRead,
        historyTooLong,
        movingTo('Pool 02aabbcc'),
        leavingPool('Pool 02aabbcc'),
        moveUnseen,
        leaveUnseen,
        doItAgain,
        inPoolNamed('Pool 02aabbcc'),
        joiningPool('Pool 02aabbcc'),
        joinNotInTime,
        paymentInBlock,
        paymentWaiting,
        joinUnseen,
        notInPool,
        notTaken(reasonFee),
        sendHeldStep,
        notesIncomplete,
        keptStep('move'),
        keptStep('leave'),
        reasonSpent,
        reasonMember,
        reasonUnread,
        reasonRule,
        sendAllToSelf,
        sendAllNoFee,
        earlierWaits,
        joinCoinsConfidential,
        moveFee('0.00000826'),
        keptAfter('0.001'),
        leaveBack('0.001'),
        stepChanged,
        stepNotNow,
        sentNotSure,
        noticeSpent,
        poolLarge('35.3%'),
        poolLargeNow('35.3%'),
        ratesReading,
        ratesFailed,
        idleTitle,
        idleBody('40,000'),
        idleJoinHead,
        idleJoinIntro,
        idleJoinPick,
        idleJoin,
        idleNoPool,
        idleNoPoolOffered,
        idleTakeBackHead,
        idleTakeBackNow,
        idleTakeBackLater('1 Jan 2027'),
        idleTakeBackLaterUndated,
        idleTakeBackWhich('40,000'),
        idleTakeBack,
        idleTakeBackLaterButton,
        idleNotNow,
        idleSet,
        reminderSet,
        reminderDue,
        takeBackNow,
        keepStaked,
        choiceUnread,
        choiceInPool,
        choiceStale,
        choiceLocked,
        choiceTitle,
        ok,
        refusedTitle,
        joinMovesOut,
        poolName('0000aaaa'),
        unknownPool,
        producing,
        missingSome,
        mostlyOffline,
        notProducing,
        tooSmall,
        share('1.0%'),
        members(1),
        members(2),
        payKeepsAll(),
        paySplit('a 5% commission'),
        payLottery('a 5% commission'),
        payFixed,
        changing(10),
        yours,
        none,
        looking,
        takeBack,
        returnToWallet,
        takeBackTitle('1'),
        takeBackBody,
        returnTitle('1'),
        returnBody,
      ];
}

/// Whether a pool is producing, in words, from the board's `reliability` (blocks made against
/// what its stake is owed, over the board's window): the pool board's own verdicts.
String poolVerdict({double? reliability, required bool eligible, required BigInt weight}) {
  if (!eligible) return StakeWords.tooSmall;
  final r = reliability;
  if (r == null || r <= 0) return StakeWords.notProducing;
  if (r >= 0.9) return StakeWords.producing;
  if (r >= 0.6) return StakeWords.missingSome;
  return StakeWords.mostlyOffline;
}

/// What a pool pays, in plain words: from the payout policy in force when the board gives it
/// (`policy_in_force`: its `mode` and `commission_bp`), else from the board's sentence.
String poolPayoutWords(Map? policyInForce, String board) {
  final mode = policyInForce?['mode'];
  if (mode is String) {
    final bp = policyInForce?['commission_bp'];
    final commission = bp is num ? 'a ${_pct(bp / 100)} commission' : 'its commission';
    switch (mode) {
      case 'split':
        return StakeWords.paySplit(commission);
      case 'lottery':
        return StakeWords.payLottery(commission);
      case 'direct':
        return StakeWords.payFixed;
    }
  }
  return poolPayout(board);
}

/// What a pool pays, in plain words, from the board's description of its payout policy.
String poolPayout(String board) {
  final m = RegExp(r'commission ([0-9.]+)%').firstMatch(board);
  final pct = m == null ? null : double.tryParse(m.group(1)!);
  final commission = pct == null ? 'its commission' : 'a ${_pct(pct)} commission';
  if (board.contains('no policy committed')) return StakeWords.payKeepsAll();
  if (board.contains('(split)') || board.startsWith('pays every delegator')) return StakeWords.paySplit(commission);
  if (board.contains('lottery')) return StakeWords.payLottery(commission);
  if (board.startsWith('pays a committed address')) return StakeWords.payFixed;
  return StakeWords.payKeepsAll();
}

String _pct(double v) => v == v.roundToDouble() ? '${v.toInt()}%' : '${v.toStringAsFixed(2).replaceFirst(RegExp(r'0$'), '')}%';

/// A pool's share of all stake, in words ("2.3% of all stake"), or null when the total is unknown.
String? poolShare(BigInt weight, BigInt network) {
  if (network <= BigInt.zero) return null;
  final permille = (weight * BigInt.from(1000) ~/ network).toInt();
  final s = permille < 1 && weight > BigInt.zero ? 'under 0.1%' : '${(permille / 10).toStringAsFixed(1)}%';
  return StakeWords.share(s);
}
