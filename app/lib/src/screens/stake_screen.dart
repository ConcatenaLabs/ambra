import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'dart:async';

import 'package:flutter/material.dart';

import '../data/dev_mode.dart';
import '../data/leaf_service.dart';
import '../data/on_chain_need.dart';
import '../data/reward_convert.dart';
import '../data/stake_words.dart';
import '../rust/api/rewards.dart' as rewards_api;
import 'package:http/http.dart' as http;

import '../rust/api.dart' as core;
import '../data/api_client.dart';
import '../data/config.dart';
import '../data/fee_asset_rule.dart';
import '../data/format.dart';
import '../data/idle_stake.dart';
import '../data/pool_refusal.dart';
import '../data/pool_state.dart';
import '../data/send_request.dart';
import '../data/speed_up_service.dart';
import '../data/stakes.dart';
import '../data/tx_flow.dart';
import '../data/wallet_repository.dart';
import '../theme/theme.dart';
import '../widgets/widgets.dart';

/// Sequentia staking constants (mirror the chain): 40,000 tSEQ minimum; the
/// stake's lock is TIME-based: SEQUENCE_LOCKTIME_TYPE_FLAG (1<<22) OR
/// ceil(posunbonding * posslotinterval / 512) = ceil(43200*30/512) = 2532
/// (≈15 days), the core's `TIME_CSV`. The web wallet and the extension bond with
/// the height lock (43,200 blocks) instead; the stake list below finds and unbonds
/// a stake of this wallet's key under either.
final BigInt _minStakeAtoms = BigInt.from(40000) * BigInt.from(100000000);
const int _unbondCsv = (1 << 22) | 2532;

/// What is moved out of the Ark beyond the stake itself, for its network fee when that is paid in
/// tSEQ (0.1 tSEQ: far above any fee the network takes for one stake).
final BigInt _stakeFeeMargin = BigInt.from(10000000);

class StakeScreen extends StatefulWidget {
  const StakeScreen({super.key, this.then, this.remind});

  /// A reminder that was due at start-up: its step's confirmation is shown here once.
  final ReminderStep? remind;

  /// What the owner already chose for a stake in no pool, when the question was asked before
  /// this screen opened (once at start-up): carried out here, with its one confirmation, rather
  /// than asked again.
  final IdleChoice? then;
  @override
  State<StakeScreen> createState() => _StakeScreenState();
}

class _StakeScreenState extends State<StakeScreen> {
  /// setState for this screen's port, while it is on the screen.
  void _set(VoidCallback f) {
    if (mounted) setState(f);
  }

  final _amount = TextEditingController();
  final _poolKey = GlobalKey<_PoolSectionState>();
  final _stakesKey = GlobalKey<_StakesSectionState>();
  bool _idleAsking = false;
  bool _idleDone = false;
  String? _stakerKey;
  BigInt _tseq = BigInt.zero;
  bool _busy = false;

  // Staking rewards, and what the standing instruction would do with them.
  List<Map<String, dynamic>> _rewardTotals = <Map<String, dynamic>>[];
  List<RewardPassRow> _rewardRows = <RewardPassRow>[];
  int? _maturity; // blocks before a block reward is spendable, from the kit

  @override
  void initState() {
    super.initState();
    _load();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final r = widget.remind;
      if (r != null) await _stakesKey.currentState?.remindStep(r);
      await _maybeAskIdle();
    });
  }

  @override
  void dispose() {
    _amount.dispose();
    super.dispose();
  }

  /// [_maybeAskIdle] as a test starts it, for the wallet [m], once more this opening.
  @visibleForTesting
  Future<void> debugAskIdle(String m) {
    _idleDone = false;
    return _maybeAskIdle(words: m);
  }

  /// A stake in no pool makes no blocks and earns nothing: ask its owner once what to do with it
  /// ([IdleFlow]), from a fresh reading in which every lookup answered, only while the wallet is
  /// unlocked and this screen is in front, and carry out the answer through the step it names,
  /// which asks for its own one confirmation. Once per opening of this screen.
  Future<void> _maybeAskIdle({String? words}) async {
    if (_idleAsking || _idleDone || !mounted) return;
    final gen = StakeHoldings.instance.generation;
    final m = words ?? await WalletRepository.instance.readMnemonic();
    if (m == null || !mounted || StakeHoldings.instance.generation != gen) return;
    _idleAsking = true;
    try {
      final reminders = await PrefsIdleAnswers.reminders();
      if (StakeHoldings.instance.generation != gen) return;
      final store = await PrefsIdleAnswers.open();
      if (StakeHoldings.instance.generation != gen) return;
      final flow = IdleFlow(
        read: () => readIdleLive(m, expectedGen: gen),
        store: store,
        canAsk: idleCanAskIn(this, expectedGen: gen),
        ask: (idle, offered, r) => askAboutIdleStake(context, idle: idle, offered: offered, reading: r),
        join: (pool) async =>
            StakeHoldings.instance.generation == gen && (await _poolKey.currentState?.joinPool(pool) ?? false),
        takeBack: (stake) async =>
            StakeHoldings.instance.generation == gen && (await _stakesKey.currentState?.takeBack(stake) ?? false),
        reminders: reminders,
        remind: (step) async =>
            StakeHoldings.instance.generation == gen && (await _stakesKey.currentState?.remindStep(step) ?? false),
      );
      debugIdleFlowMade?.call(flow);
      final outcome = await flow.run(already: widget.then);
      debugPrint('[stake] the question about a stake in no pool: ${outcome.name}');
      if (StakeHoldings.instance.generation != gen) return;
      if (outcome == IdleOutcome.remindLater && mounted) _snack(StakeWords.idleSet);
      await _stakesKey.currentState?.reloadFlags();
      if (StakeHoldings.instance.generation != gen) return;
      // A choice made at start-up that could not be carried out is said, never dropped.
      final said = widget.then == null ? null : choiceNotCarriedOut(outcome);
      if (said != null && mounted) {
        if (outcome == IdleOutcome.notAsked) {
          setState(() => _status = said);
        } else {
          await showPlainNotice(context, StakeWords.choiceTitle, said);
        }
      }
    } finally {
      _idleAsking = false;
      if (StakeHoldings.instance.generation == gen) _idleDone = true;
    }
  }

  /// What staking has paid, and a DRY RUN of what would be converted.
  ///
  /// Dry, always, on a render path: a cross-chain conversion waits on Bitcoin
  /// confirmations and can run for the better part of an hour, and a screen that
  /// awaited one would simply hang. The real pass runs in the background.
  Future<void> _loadRewards(String mnemonic) async {
    try {
      await RewardConvert.instance.loadFor(mnemonic);
      final txsJson = await rewards_api.walletTxFacts(
          mnemonic: mnemonic, esploraUrl: Backend.esplora);
      final keysJson = await rewards_api.stakingKeyFacts(
          mnemonic: mnemonic, delegated: false);
      final tip = await rewards_api.tipHeight(
          mnemonic: mnemonic, esploraUrl: Backend.esplora);
      // The maturity comes from the kit, never a literal here: Sequentia's is
      // 1,000 blocks, not Bitcoin's 100, because the protection is a wall-clock
      // one and this chain runs at 60 seconds. A wallet that guessed 100 would
      // call a reward spendable 900 blocks early and then build a transaction
      // the chain rejects.
      final maturity = await rewards_api.sequentiaCoinbaseMaturity();
      if (mounted) setState(() => _maturity = maturity);
      final rewardsJson = await rewards_api.attributeStakingRewards(
        txsJson: txsJson,
        stakingKeysJson: keysJson,
        tipHeight: tip,
        coinbaseMaturity: maturity,
      );
      final rewards = (jsonDecode(rewardsJson) as List).cast<Map<String, dynamic>>();
      final report = await RewardConvert.instance.runPass(
        rewards: rewards,
        quoteFor: (asset, atoms, target) async => null,
        execute: (asset, atoms, target) async => null,
        dryRun: true,
      );
      if (!mounted) return;
      setState(() {
        _rewardTotals = rewardTotals(rewards);
        _rewardRows = report.considered;
      });
    } catch (_) {
      // A wallet that cannot answer yet is not an error worth a banner: the
      // card simply shows nothing until it can.
    }
  }

  Future<void> _load() async {
    final m = await WalletRepository.instance.readMnemonic();
    if (m == null) return;
    unawaited(_loadRewards(m));
    try {
      final key = await core.stakerPublicKey(mnemonic: m);
      final s = await core.syncWallet(mnemonic: m, esploraUrl: Backend.esplora);
      BigInt tseq = BigInt.zero;
      for (final b in s.balances) {
        if (b.assetId == SeqAssets.policy) tseq = BigInt.tryParse(b.atoms) ?? BigInt.zero;
      }
      if (mounted) {
        setState(() {
          _stakerKey = key;
          _tseq = tseq;
        });
      }
    } catch (_) {}
  }

  void _snack(String s) => ScaffoldMessenger.of(context).showSnackBar(ambraSnack(s));

  /// The tSEQ the wallet holds on the chain now.
  Future<BigInt> _onChainTseq() async {
    final m = await WalletRepository.instance.readMnemonic();
    if (m == null) return BigInt.zero;
    final s = await core.syncWallet(mnemonic: m, esploraUrl: Backend.esplora);
    var tseq = BigInt.zero;
    for (final b in s.balances) {
      if (b.assetId == SeqAssets.policy) tseq = BigInt.tryParse(b.atoms) ?? BigInt.zero;
    }
    if (mounted) setState(() => _tseq = tseq);
    return tseq;
  }

  /// What the wallet holds of tSEQ wherever it is held: on the chain and in the Ark.
  BigInt get _tseqHeld => _tseq + LeafService.instance.spendableAtoms(SeqAssets.policy);

  String? _status;

  Future<void> _stake() async {
    final plain = !DevMode.instance.on;
    final atoms = parseAtoms(_amount.text, 8);
    if (atoms == null || atoms < _minStakeAtoms) return _snack(plain ? StakeWords.tooLittle('40,000') : 'Minimum stake is 40,000 tSEQ');
    if (atoms >= (BigInt.one << 64)) return _snack('Amount is too large');
    final key = _stakerKey;
    if (key == null) return _snack('Staker key not ready; try again');
    // No review before this session has read the network's fees; then the tSEQ on the chain (with
    // a margin for the fee when it is paid in tSEQ), the review, the send ([bondFlow]).
    await bondFlow(_BondScreenPort(this, key), atoms, margin: _stakeFeeMargin);
  }

  Widget _section(String title, String body, {Key? key}) => Padding(
        key: key,
        padding: const EdgeInsets.only(bottom: 14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(title, style: AmbraText.title),
          const SizedBox(height: 6),
          Text(body, style: AmbraText.muted),
        ]),
      );

  /// Default mode: what staking is for, how much, where, what it costs and how to get it back, then
  /// the stake (step 1), the pool it makes blocks through (step 2), the stakes held, and rewards.
  Widget _plainBody() {
    return Column(children: [
      Expanded(
        child: stakeScrollBody(key: const ValueKey('stakePlain'), children: [
          _section(StakeWords.whatTitle, StakeWords.what, key: const ValueKey('stakeWhat')),
          _section(StakeWords.howMuchTitle, StakeWords.howMuch('40,000', formatAtoms('$_tseqHeld', 8)), key: const ValueKey('stakeHowMuch')),
          _section(StakeWords.whereTitle, StakeWords.where),
          _section(StakeWords.costTitle, StakeWords.cost),
          _section(StakeWords.backTitle, StakeWords.back),
          const SizedBox(height: 8),
          const Text(StakeWords.step1, style: AmbraText.title),
          const SizedBox(height: 8),
          AmbraField(label: StakeWords.amount, controller: _amount, hint: '40000'),
          if (_status != null) ...[
            const SizedBox(height: 10),
            Text(_status!, key: const ValueKey('stakeStatus'), style: AmbraText.muted),
          ],
          const SizedBox(height: 12),
          PrimaryButton(
              key: const ValueKey('stakeReview'),
              label: StakeWords.review,
              busy: _busy,
              icon: Icons.lock_outline,
              onPressed: _busy ? null : _stake),
          const SizedBox(height: 26),
          PoolSection(key: _poolKey, plain: true),
          const SizedBox(height: 26),
          StakesSection(key: _stakesKey, plain: true),
          const SizedBox(height: 26),
          RewardsCard(
            totals: _rewardTotals,
            rows: _rewardRows,
            maturity: _maturity,
            onChanged: () async {
              final m = await WalletRepository.instance.readMnemonic();
              if (m != null) await _loadRewards(m);
            },
          ),
        ]),
      ),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.transparent,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: const Text(StakeWords.title, style: AmbraText.title),
        iconTheme: const IconThemeData(color: AmbraColors.dim),
      ),
      body: AmbraBackground(
        child: !DevMode.instance.on
            ? _plainBody()
            : Column(children: [
          Expanded(
            child: stakeScrollBody(children: [
              const Text(
                'Bond Sequence (tSEQ) to participate in block production. Stake weight = the amount '
                '(no benefit to a longer lock). It uses the network minimum unbonding period.',
                style: AmbraText.muted,
              ),
              const SizedBox(height: 18),
              RewardsCard(
                totals: _rewardTotals,
                rows: _rewardRows,
                maturity: _maturity,
                onChanged: () async {
                  final m = await WalletRepository.instance.readMnemonic();
                  if (m != null) await _loadRewards(m);
                },
              ),
              const SizedBox(height: 18),
              AmbraField(label: 'Amount (tSEQ)', controller: _amount, hint: '40000'),
              const SizedBox(height: 18),
              AmbraCard(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Column(children: [
                  _Kv('Spendable tSEQ', formatAtoms(_tseq.toString(), 8)),
                  _Kv('Minimum stake', '40,000 tSEQ'),
                  _Kv('Locked for', 'about 15 days'),
                  _Kv('Unbonding', 'about 2 weeks more'),
                  _Kv('Your staker key', _stakerKey == null ? '…' : '${_stakerKey!.substring(0, 16)}…'),
                ]),
              ),
              const SizedBox(height: 14),
              const WarnCallout(
                'Staked tSEQ counts in your balance but cannot be spent while it is staked: it is '
                'locked for about 15 days, and once you unbond it, it returns to your wallet '
                'about two weeks (2,016 Bitcoin blocks) later. Only stake what you can lock for a month.',
              ),
              const SizedBox(height: 26),
              StakesSection(key: _stakesKey),
              const SizedBox(height: 26),
              PoolSection(key: _poolKey),
            ]),
          ),
          BottomActionBar(children: [
            PrimaryButton(label: 'Review & stake', busy: _busy, icon: Icons.lock_outline, onPressed: _busy ? null : _stake),
          ]),
        ]),
      ),
    );
  }
}

/// The Stake screen's [BondPort].
class _BondScreenPort implements BondPort {
  _BondScreenPort(this.s, this.key);
  final _StakeScreenState s;
  final String key;

  @override
  bool get plain => !DevMode.instance.on;

  @override
  Future<bool> readRates() async {
    s._set(() => s._status = StakeWords.ratesReading);
    try {
      await ApiClient.feeRates();
      s._set(() => s._status = null);
      return s.mounted;
    } catch (_) {
      s._set(() => s._status = StakeWords.ratesFailed);
      return false;
    }
  }

  @override
  Future<bool> moveOut(BigInt need) async {
    s._set(() => s._busy = true);
    try {
      await ensureOnChain(
        asset: SeqAssets.policy,
        ticker: 'tSEQ',
        precision: 8,
        need: need,
        onChain: s._onChainTseq,
        purpose: StakeWords.purposeStake,
        say: (t) => s._set(() => s._status = t),
      );
    } on OnChainRefusal catch (e) {
      s._set(() => s._status = e.message);
      return false;
    } catch (e) {
      s._set(() => s._status = friendlyError(e));
      return false;
    } finally {
      s._set(() => s._busy = false);
    }
    s._set(() => s._status = null);
    return s.mounted;
  }

  @override
  bool holdsMoreThan(BigInt atoms) => s._tseq > atoms;

  @override
  Future<bool> review(BigInt atoms) async {
    if (!s.mounted) return false;
    final ok = await showDialog<bool>(
        context: s.context,
        builder: (_) => AlertDialog(
          backgroundColor: AmbraColors.panel,
          title: Text(plain ? StakeWords.reviewTitle(formatAtoms(atoms.toString(), 8)) : 'Confirm stake', style: AmbraText.title),
          content: Text(
            plain
                ? StakeWords.reviewBody
                : 'Stake ${formatAtoms(atoms.toString(), 8)} tSEQ to staker key '
                    '${key.substring(0, 16)}…\n\n'
                    'Staked tSEQ counts in your balance but cannot be spent: it is locked for about 15 days. '
                    'After that you can unbond it here, and it returns to your wallet about two weeks later.',
            style: AmbraText.muted,
          ),
          actions: [
            GhostButton(label: 'Cancel', onPressed: () => Navigator.pop(s.context, false)),
            TextButton(
              onPressed: () => Navigator.pop(s.context, true),
              child: const Text('Stake', style: TextStyle(color: AmbraColors.amber2, fontWeight: FontWeight.w700)),
            ),
          ],
        ),
      );
    return ok == true && s.mounted;
  }

  @override
  Future<void> send(BigInt atoms) async {
    s._set(() => s._busy = true);
    try {
      final txid = await authorizeBuildBroadcast((m) async => core.buildStakeTx(
            mnemonic: m,
            esploraUrl: Backend.esplora,
            stakerPubkey: key,
            csv: _unbondCsv,
            satoshi: atoms,
            feeAsset: await walletFeeParam(m, moved: SeqAssets.policy, movedAtoms: atoms),
          ));
      if (s.mounted) {
        s._amount.clear();
        s._snack(DevMode.instance.on ? 'Staked · ${txid.substring(0, 16)}…' : StakeWords.staked(formatAtoms(atoms.toString(), 8)));
        s._load();
      }
    } catch (e) {
      if (s.mounted) s._snack('Stake failed: ${friendlyError(e)}');
    } finally {
      s._set(() => s._busy = false);
    }
  }

  @override
  void say(String words) => s._snack(words);
}

class _Kv extends StatelessWidget {
  const _Kv(this.k, this.v);
  final String k;
  final String v;
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 9),
        child: Row(children: [
          SizedBox(width: 130, child: Text(k, style: AmbraText.sub)),
          Expanded(child: Text(v, textAlign: TextAlign.right, style: AmbraText.mono)),
        ]),
      );
}


/// Every stake of this wallet's key, whichever wallet made it: under the time lock
/// this app bonds with or the height lock of the web wallet and the extension. Each
/// is unbonded here once its lock has passed, and the unbonded coins are returned to
/// the wallet once the unbonding period has passed (2,016 Bitcoin blocks, counted
/// from the Bitcoin block the unbond's own block anchors to).
class StakesSection extends StatefulWidget {
  const StakesSection({super.key, this.autoLoad = true, this.plain = false});

  /// Default mode's words ([StakeWords]).
  final bool plain;

  /// Read the stakes from the chain when shown (off in widget tests, which set
  /// [StakeHoldings] themselves).
  final bool autoLoad;
  @override
  State<StakesSection> createState() => _StakesSectionState();
}

class _StakesSectionState extends State<StakesSection> {
  /// setState for this section's port, while it is on the screen.
  void _set(VoidCallback f) {
    if (mounted) setState(f);
  }

  StakeHoldings get _h => StakeHoldings.instance;
  bool _loading = true;
  String? _busy; // txid of the stake being acted on
  int? _tip;

  /// The stakes set to be taken back when they unlock ([kTakeBackLaterKey]).
  List<String> _flagged = const [];

  /// Read the reminders again (after the question set one).
  Future<void> reloadFlags() async {
    try {
      final r = await PrefsIdleAnswers.reminders();
      if (mounted) setState(() => _flagged = r.read());
    } catch (_) {}
  }

  /// "Keep staked": the reminder is dropped; the stake stays as it is.
  Future<void> _keep(core.StakeEntry s) async {
    final r = await PrefsIdleAnswers.reminders();
    await unflag(r, [stakeId(s), s.txid]);
    await reloadFlags();
  }

  /// A reminder's step, shown for its confirmation. Whether it was sent.
  Future<bool> remindStep(ReminderStep step) => _step(step.stake, unbond: step.unbond);

  @override
  void initState() {
    super.initState();
    _h.addListener(_changed);
    if (widget.autoLoad) {
      _load();
    } else {
      _loading = false;
    }
  }

  @override
  void dispose() {
    _h.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _snack(String s) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(ambraSnack(s));
  }

  Future<void> _load() async {
    final gen = _h.generation;
    if (mounted) setState(() => _loading = true);
    try {
      await reloadFlags();
      final m = await WalletRepository.instance.readMnemonic();
      if (m != null && _h.generation == gen) {
        try {
          final r = await http
              .get(Uri.parse('${Backend.esplora}/blocks/tip/height'), headers: Backend.authHeaders)
              .timeout(const Duration(seconds: 15));
          if (r.statusCode == 200 && _h.generation == gen) _tip = int.tryParse(r.body.trim());
        } catch (_) {}
        await _h.refresh(m, force: true, readDelegation: false, expectedGen: gen);
      }
    } finally {
      if (mounted && _h.generation == gen) setState(() => _loading = false);
    }
  }

  Future<bool> _confirm(String title, String body, String action) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: AmbraColors.panel,
        title: Text(title, style: AmbraText.title),
        content: Text(body, style: AmbraText.muted),
        actions: [
          GhostButton(label: 'Cancel', onPressed: () => Navigator.pop(context, false)),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(action, style: const TextStyle(color: AmbraColors.amber2, fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );
    return ok == true;
  }

  /// Take back [s] (unbond it), after its one confirmation. Whether it was sent.
  Future<bool> takeBack(core.StakeEntry s) => _step(s, unbond: true);

  Future<bool> _step(core.StakeEntry s, {required bool unbond}) async {
    // A step already under way: this tap starts nothing.
    if (_busy != null) return false;
    final port = _StakeStepScreenPort(this, s);
    return stakeStepFlow(debugStakeStepPort?.call(port) ?? port, unbond: unbond);
  }

  @override
  Widget build(BuildContext context) {
    final list = _h.stakes;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        Expanded(child: Text(widget.plain ? StakeWords.yours : 'Your stakes', style: AmbraText.title)),
        IconButton(
          onPressed: _loading ? null : _load,
          icon: const Icon(Icons.refresh, color: AmbraColors.dim, size: 20),
          tooltip: 'Reload',
        ),
      ]),
      const SizedBox(height: 8),
      if (_loading && list.isEmpty)
        const Padding(padding: EdgeInsets.all(12), child: Text(StakeWords.looking, style: AmbraText.muted))
      else if (list.isEmpty)
        Padding(
          padding: const EdgeInsets.all(12),
          child: Text(
              _h.error != null && _h.readAt == null
                  ? 'Could not read your stakes: ${friendlyError(_h.error!)}'
                  : StakeWords.none,
              style: AmbraText.muted),
        )
      else
        for (final s in list)
          Padding(
            key: Key('stake-${s.txid}'),
            padding: const EdgeInsets.only(bottom: 8),
            child: AmbraCard(
              padding: const EdgeInsets.all(14),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Row(children: [
                  Expanded(
                      child: Text('${formatAtoms(s.value.toString(), 8)} tSEQ',
                          style: AmbraText.mono.copyWith(color: AmbraColors.txt, fontWeight: FontWeight.w700))),
                  if (!widget.plain) Text('${s.txid.substring(0, 8)}…', style: AmbraText.sub),
                ]),
                const SizedBox(height: 6),
                Text(stakeLineText(s, _flagged, plain: widget.plain, tip: _tip), style: AmbraText.sub),
                if (s.state == 'unbondable' || s.state == 'claimable') ...[
                  const SizedBox(height: 10),
                  PrimaryButton(
                    key: ValueKey('stakeStep-${s.txid.substring(0, 8)}'),
                    label: s.state == 'unbondable'
                        ? (isFlagged(s, _flagged) ? StakeWords.takeBackNow : (widget.plain ? StakeWords.takeBack : 'Unbond'))
                        : 'Return to wallet',
                    busy: _busy == s.txid,
                    icon: s.state == 'unbondable' ? Icons.lock_open : Icons.south_west,
                    onPressed: _busy != null ? null : () => _step(s, unbond: s.state == 'unbondable'),
                  ),
                ],
                if (isFlagged(s, _flagged) && (s.state == 'bonded' || s.state == 'unbondable')) ...[
                  const SizedBox(height: 8),
                  GhostButton(
                    key: ValueKey('keepStaked-${s.txid.substring(0, 8)}'),
                    label: StakeWords.keepStaked,
                    onPressed: _busy != null ? null : () => _keep(s),
                  ),
                ],
              ]),
            ),
          ),
    ]);
  }
}

/// A pool as the public board reports it.
/// The Stake screen's [StakeStepPort] for one stake [e].
class _StakeStepScreenPort implements StakeStepPort {
  _StakeStepScreenPort(this.s, this.e);
  final _StakesSectionState s;
  final core.StakeEntry e;

  @override
  Future<core.FeeAsset?> rates() async {
    try {
      return await poolFeeParam();
    } catch (err) {
      if (s.mounted) await showPlainNotice(s.context, StakeWords.refusedTitle, refusalText(err) ?? StakeWords.ratesFailed);
      return null;
    }
  }

  @override
  Future<bool> review({required bool unbond}) async {
    if (!s.mounted) return false;
    final amount = '${formatAtoms(e.value.toString(), 8)} tSEQ';
    final plain = s.widget.plain;
    final n = formatAtoms(e.value.toString(), 8);
    return plain
        ? (unbond
            ? await s._confirm(StakeWords.takeBackTitle(n), StakeWords.takeBackBody, StakeWords.takeBack)
            : await s._confirm(StakeWords.returnTitle(n), StakeWords.returnBody, StakeWords.returnToWallet))
        : unbond
        ? await s._confirm(
            'Unbond $amount?',
            'It stops counting as stake once this confirms, and returns to your wallet about two '
                'weeks later (2,016 Bitcoin blocks), when you can move it back here. The network '
                'fee, at most 1% of the stake, is taken from it.',
            'Unbond')
        : await s._confirm(
            'Return $amount to your wallet?',
            'The unbonding period is over: this moves it back into your wallet, where it can be '
                'spent. The network fee is taken from it.',
            'Return');
  }

  @override
  Future<bool> authenticate() => WalletRepository.instance.requirePaymentAuth();

  @override
  Future<String> build(core.FeeAsset fee, {required bool unbond}) async {
    final m = await WalletRepository.instance.readMnemonic();
    if (m == null) throw StateError('wallet unavailable');
    return unbond
        ? core.buildUnbond(
            mnemonic: m, esploraUrl: Backend.esplora, anchorUrl: Backend.anchorBase, txid: e.txid, vout: e.vout, fee: fee)
        : core.buildUnbondClaim(
            mnemonic: m, esploraUrl: Backend.esplora, anchorUrl: Backend.anchorBase, txid: e.txid, vout: e.vout, fee: fee);
  }

  @override
  Future<String> broadcast(String raw) => core.broadcastStakeStep(esploraUrl: Backend.esplora, txHex: raw);

  @override
  void busy(bool on) => s._set(() => s._busy = on ? e.txid : null);

  @override
  Future<void> after(String txid, {required bool unbond}) async {
    // A stake set to be taken back keeps its reminder through its unbonding, so that its return
    // is shown when due; once returned, it is done.
    if (isFlagged(e, s._flagged)) {
      final r = await PrefsIdleAnswers.reminders();
      if (unbond) {
        await followUnbond(r, e, txid);
      } else {
        await unflag(r, [stakeId(e), e.txid]);
      }
      await s.reloadFlags();
    }
    final plain = s.widget.plain;
    s._snack(plain
        ? (unbond ? StakeWords.takeBack : StakeWords.returnToWallet)
        : '${unbond ? 'Unbonding' : 'Returning to your wallet'} · ${txid.substring(0, 16)}…');
    await s._load();
  }

  @override
  void say(String words) => s._snack(words);
}

class _Pool {
  _Pool(this.signer, this.weight, this.delegators, this.payout, this.reliability,
      this.eligible, this.pendingBlocks, this.pendingMode, this.declared, this.policyInForce);

  /// The payout policy in force, as the board gives it ({mode, commission_bp, …}).
  final Map? policyInForce;

  /// What it pays, in plain words: from the policy in force, else the board's sentence.
  String get payoutWords => poolPayoutWords(policyInForce, payout);
  final String signer;
  /// Whether this signer declared itself a pool by committing a payout policy.
  /// The feed carries every staker so the screen can describe whichever one this
  /// wallet is lent to; only declared ones are offered to join.
  final bool declared;
  final BigInt weight;
  final int delegators;
  final String payout;
  final double? reliability;
  final bool eligible;
  final int? pendingBlocks;
  final String? pendingMode;

  /// This pool as the question's rule weighs it.
  PoolChoice get choice => PoolChoice(
        signer: signer,
        weight: weight,
        reliability: reliability,
        eligible: eligible,
        declared: declared,
        payout: payout,
        delegators: delegators,
        policyInForce: policyInForce,
        changePending: pendingBlocks != null,
      );

  static _Pool? parse(dynamic j) {
    if (j is! Map) return null;
    final signer = j['signer'];
    if (signer is! String) return null;
    final pending = (j['policy_pending'] is List && (j['policy_pending'] as List).isNotEmpty)
        ? (j['policy_pending'] as List).first
        : null;
    return _Pool(
      signer,
      BigInt.tryParse('${j['weight']}') ?? BigInt.zero,
      (j['delegators'] as num?)?.toInt() ?? 0,
      (j['payout'] as String?) ?? '',
      (j['reliability'] as num?)?.toDouble(),
      j['eligible'] != false,
      pending is Map ? (pending['blocks_away'] as num?)?.toInt() : null,
      pending is Map ? pending['mode'] as String? : null,
      j['declared'] != false,
      j['policy_in_force'] is Map ? j['policy_in_force'] as Map : null,
    );
  }
}

/// Joining, moving between and leaving staking pools.
///
/// Delegating lends this wallet's stake WEIGHT to a pool's signer. The staked
/// coins are never touched and the pool can never spend them: its key appears
/// nowhere in the staking output's spending condition. Leaving is unilateral,
/// which is why it is always one tap away here and never behind a confirmation
/// that could fail.
///
/// Starting a pool is deliberately absent. Announcing a payout policy binds
/// every block a key ever produces and needs that key online on the machine
/// producing them, which a phone cannot promise, so it lives only in the node
/// wallet.
class PoolSection extends StatefulWidget {
  const PoolSection({
    super.key,
    this.plain = false,
    this.autoLoad = true,
    @visibleForTesting this.initialState,
    @visibleForTesting this.initialPoolSigners = const [],
  });

  /// Default mode: plain words, each pool by whether it is producing and what it pays, no keys.
  final bool plain;
  final bool autoLoad;
  final PoolState? initialState;
  final List<String> initialPoolSigners;
  @override
  State<PoolSection> createState() => _PoolSectionState();
}

/// A test's own port for a step with a pool, given the screen's ([PoolStepPort]).
@visibleForTesting
PoolStepPort Function(PoolStepPort screen)? debugPoolStepPort;

/// Signers this device has delegated to. A HINT for finding a record again, not
/// a source of truth: a pool with no weight and no announced policy never
/// appears on the board, so nothing else would remember its key.
const _hintKey = StakeHoldings.hintKey;

/// What a first membership needs on the chain beyond its payment to the staking key: the payment's
/// own network fee (0.01 tSEQ, far above it).
final BigInt _joinFeeMargin = BigInt.from(1000000);

/// What a join must move out of the Ark first in default mode: nothing when it is funded by a coin
/// already at the staking address ([core.JoinPlan.coin]), or when the chain already holds its
/// payment and that payment's own fee; otherwise that much.
BigInt? joinMoveOutNeed({required bool plain, required core.JoinPlan plan, required BigInt? onChain}) {
  if (!plain || plan.coin != null) return null;
  final need = plan.payment + _joinFeeMargin;
  return (onChain ?? BigInt.zero) < need ? need : null;
}

/// The rows of a join's review: what is kept with the pool, the fees, the pool's size when it
/// would hold a third or more of all stake, and that the stake does not move. The same rows
/// whichever coin funds it.
List<(String, String)> joinReviewRows(core.JoinPlan plan, {PoolShare? share}) {
  String t(BigInt a) => formatAtoms(a.toString(), 8);
  return [
    (StakeWords.rowKept, StakeWords.joinKeeps(t(plan.record))),
    plan.coin != null
        ? (StakeWords.rowFee, StakeWords.joinFee(t(plan.createFee)))
        // The payment's own fee as it will be signed; before its tSEQ is moved out of the Ark it is
        // not known, and the review is shown again with it.
        : plan.paymentCoins.isEmpty
            ? (StakeWords.rowFees, StakeWords.joinFeesAfterMove(t(plan.createFee)))
            : (StakeWords.rowFees, StakeWords.joinFees(t(plan.createFee), t(plan.paymentFee))),
    if (share != null && share.overThird) (StakeWords.rowPoolSize, StakeWords.poolLarge(share.pct)),
    (StakeWords.rowStake, StakeWords.rowStakeValue),
  ];
}

/// A leave's size and its speed-up child's, in vbytes: what the most the speed-up may add is priced
/// on.
const kLeaveVb = 235;
const kSpeedUpChildVb = 150;

/// The most the wallet's speed-up may add to a leave that paid [paid] atoms of tSEQ, at the node's
/// rate for tSEQ ([rate]): the pair at the speed-up's last rate ([SpeedUpService.defaultKvb]
/// doubled [SpeedUpService.maxRaises] times, per 1000 vbytes, in reference atoms), less what the
/// leave paid.
BigInt leaveSpeedUpMost({required BigInt rate, required BigInt paid}) {
  if (rate <= BigInt.zero) return BigInt.zero;
  final kvb = BigInt.from(SpeedUpService.defaultKvb.round()) << SpeedUpService.maxRaises;
  BigInt up(BigInt a, BigInt b) => (a + b - BigInt.one) ~/ b;
  final reference = up(BigInt.from(kLeaveVb + kSpeedUpChildVb) * kvb, BigInt.from(1000));
  final atoms = up(reference * BigInt.from(100000000), rate);
  return atoms > paid ? atoms - paid : BigInt.zero;
}

/// What a reading made while the pool board did not answer shows: in no pool is then not known
/// (the record may be with a pool only the board names), so it is "could not read", and no Join is
/// offered.
PoolState boardReadState(PoolState st, {required bool boardRead}) =>
    !boardRead && st.row == PoolRow.notInPool ? const PoolState(PoolRow.couldNotRead) : st;

/// Whether a step reviewed with its pool's share ([shownLarge]: the review said a third or more)
/// may go on with the share read again at Confirm ([now]): a pool that now holds a third or more
/// stops a step whose review did not say so; nothing else changes the step.
bool shareStillAsShown(PoolShare? now, {required bool shownLarge}) => shownLarge || !(now?.overThird ?? false);

/// What Confirm may do with a reviewed step ([confirmStep]).
enum ConfirmVerdict {
  /// Build, note and send it.
  send,

  /// Show the review again with the new facts.
  again,

  /// The state no longer allows the step: nothing is sent.
  notNow,

  /// The prompt for the PIN or fingerprint was not passed: nothing is sent.
  cancelled,
}

/// Confirm, as the staking rule has it. The state read again ([read]) must still allow the step
/// ([allowed]) and be the state its review was made from ([holds]). Then the person authenticates
/// ([authenticate]: the prompt for the PIN or fingerprint, open as long as the person leaves it; none
/// for a step that asks for none), and after that pause the state is read and held against the
/// review once more. Only [ConfirmVerdict.send] lets the step be built, noted and sent; what follows
/// it (building, signing, the note and the broadcast) has no person in it, and the core's own scan
/// when it builds a join refuses a step of this key that arrived since and the family does not name.
Future<(ConfirmVerdict, PoolState?)> confirmStep({
  required Future<PoolState> Function() read,
  required bool Function(PoolState now) allowed,
  required bool Function(PoolState now) holds,
  Future<bool> Function()? authenticate,
}) async {
  ConfirmVerdict? judge(PoolState now) => !allowed(now) ? ConfirmVerdict.notNow : (holds(now) ? null : ConfirmVerdict.again);
  var now = await read();
  final first = judge(now);
  if (first != null) return (first, now);
  if (authenticate == null) return (ConfirmVerdict.send, now);
  if (!await authenticate()) return (ConfirmVerdict.cancelled, now);
  now = await read();
  return (judge(now) ?? ConfirmVerdict.send, now);
}

/// Whether a move or a leave reviewed from [reviewed] may be sent now that the state reads [now]:
/// the same row, on the same record in force, with the same joins of this key waiting that the
/// leave would let through (a join that arrived or went since is shown again).
bool stepReviewHolds(PoolState reviewed, PoolState now) {
  String joins(PoolState s) => [for (final j in s.joinsCanGoThrough) '${j.txid}:${j.vout}'].join(';');
  return reviewed.row == now.row &&
      reviewed.record?.txid == now.record?.txid &&
      reviewed.record?.vout == now.record?.vout &&
      joins(reviewed) == joins(now);
}

/// How a step with a pool ended ([joinFlow], [moveFlow], [leaveFlow]).
enum StepEnd {
  /// Sent (or its answer lost), or refused by the node with its sentence said.
  done,

  /// Nothing sent, and nothing more to do: said already, or the person stopped.
  stopped,

  /// Changed since its review: said, then reviewed again with today's figures.
  again,

  /// Reviewed again with no word said (a payment moved out of the Ark is now on the chain).
  fresh,
}

/// A step's review, as its confirmation shows it: title, body, rows, a line after them, the button.
class PoolReview {
  const PoolReview(
      {required this.key, required this.title, required this.body, required this.rows, this.after, required this.action});
  final String key;
  final String title;
  final String body;
  final List<(String, String)> rows;
  final String? after;
  final String action;
}

/// Everything a step with a pool reaches outside itself: the node and the core, the confirmation,
/// the prompt for the PIN or fingerprint, the notes, the words said. The Stake screen gives the real
/// ones; a test gives its own and reads what each flow did, in order.
abstract class PoolStepPort {
  bool get plain;
  Future<core.FeeAsset?> rates();
  Future<PoolState> readNow();
  Future<bool> authenticate();
  Future<bool> review(PoolReview r);
  PoolShare? shareOf(String target);
  Future<void> refuse(String words);
  Future<void> failed(Object e);
  Future<NoteStore> notes();
  Future<String> stakerKey();
  Future<void> rememberSigner(String signer);
  /// What a move to [rotateTo] (or a leave) of the reviewed record [d] pays, for its review: nothing
  /// is signed.
  Future<BigInt> quoteSpend(String? rotateTo, core.DelegationRecord d, core.FeeAsset fee);

  /// The move or the leave of [d], signed after Confirm, paying [paid] (the fee its review showed);
  /// refused ([isStepChanged]) unless [d] is still the record in force and [paid] still clears [fee].
  Future<String> signSpend(String? rotateTo, core.DelegationRecord d, core.FeeAsset fee, BigInt paid);
  Future<String> txIdOf(String raw);
  Future<int?> expiryOf(String raw);
  Future<core.StepSent> sendStep(String raw);
  Future<void> capFor(String txid, BigInt most, int? at);
  Future<core.JoinPlan> joinPlan(core.FeeAsset fee, List<core.FamilyJoin> family);
  Future<BigInt?> moveOutNeed(core.JoinPlan plan);
  Future<bool> moveOut(BigInt need);
  Future<core.JoinBuilt> buildJoin(String target, core.JoinPlan plan, core.FeeAsset fee, List<core.FamilyJoin> family);
  Future<core.JoinSent> sendJoin(core.JoinBuilt built, List<core.FamilyJoin> family);

  /// The one sentence a refused join adds under its row, until a reading at a later block.
  void answered(String sentence);

  /// The step went out (or its answer was lost): said, and the screen read again.
  Future<void> sent(String words);
}

String _atoms(BigInt atoms) => formatAtoms(atoms.toString(), 8);

/// Whether a refusal is the core's "changed since its review".
bool isStepChanged(Object e) => (refusalText(e) ?? '').startsWith('Something changed since this was shown');

/// Confirm for a step ([confirmStep]) through [p]: the words said when nothing may be sent.
Future<ConfirmVerdict> confirmThrough(PoolStepPort p, PoolState reviewed, {String? recordTxid}) async {
  final join = recordTxid == null;
  final (verdict, now) = await confirmStep(
    read: p.readNow,
    allowed: (s) => join ? (s.canJoin || s.canJoinAgain) : (s.canMoveOrLeave && s.record?.txid == recordTxid),
    holds: (s) => join ? joinReviewHolds(reviewed, s) : stepReviewHolds(reviewed, s),
    authenticate: join ? p.authenticate : null,
  );
  if (verdict == ConfirmVerdict.notNow) {
    await p.refuse(now?.phase == PoolPhase.unknown ? StakeWords.couldNotRead : StakeWords.stepNotNow);
  } else if (verdict == ConfirmVerdict.cancelled) {
    await p.failed(Exception('Authentication failed or cancelled.'));
  }
  return verdict;
}

/// A join to [target] from the state [st] its review is made from: today's rate read first (it prices
/// the review), planned (from every live family's coins, R3), reviewed, then Confirm ([confirmThrough]: read again, the prompt,
/// read again), then authenticated build, the note written whole, and the send of exactly what was
/// built and noted, with the family. An answer adds one sentence and never touches the note.
Future<StepEnd> joinFlow(PoolStepPort p, {required PoolState st, required String target}) async {
  final plain = p.plain;
  final fee = await p.rates();
  if (fee == null) return StepEnd.stopped;
  final family = st.canJoinAgain ? st.family : const <core.FamilyJoin>[];
  final core.JoinPlan plan;
  final BigInt? moveOutNeed;
  try {
    plan = await p.joinPlan(fee, family);
    moveOutNeed = await p.moveOutNeed(plan);
  } catch (e) {
    await p.failed(e);
    return StepEnd.stopped;
  }
  // A payment the chain cannot make now, with nothing to move out of the Ark: said, and no review.
  final cannotPay = plan.paymentRefused;
  if (plan.coin == null && plan.paymentCoins.isEmpty && moveOutNeed == null) {
    await (cannotPay != null ? p.failed(cannotPay) : p.refuse(StakeWords.stepNotNow));
    return StepEnd.stopped;
  }
  final name = StakeWords.poolName(target);
  final share = p.shareOf(target);
  final shownLarge = share?.overThird ?? false;
  final ok = await p.review(PoolReview(
    key: 'joinConfirm',
    title: plain ? StakeWords.joinTitle(name) : 'Delegate to this pool?',
    body: [
      plain
          ? StakeWords.joinBody
          : 'Your stake’s block-signing rights go to ${target.length >= 16 ? target.substring(0, 16) : target}…\n\n'
              'Your stake does NOT move, and this pool can never spend it: only this wallet can. '
              'The amount kept with the pool is a separate coin of this wallet’s staking key; it comes '
              'back when you leave.\n\n'
              'What you are trusting it for is the reward. Check what it has committed to paying.',
      if (moveOutNeed != null) StakeWords.joinMovesOut,
    ].join('\n\n'),
    rows: joinReviewRows(plan, share: share),
    action: plain ? StakeWords.join : 'Delegate',
  ));
  if (!ok) return StepEnd.stopped;
  // Today's rate, for the core: the fees shown are paid while they clear the network's minimum at
  // it; past that the step is refused and reviewed again.
  final now = await p.rates();
  if (now == null) return StepEnd.stopped;
  // The payment's tSEQ moved out of the Ark first: then reviewed again with its coins and its fee.
  if (moveOutNeed != null) return await p.moveOut(moveOutNeed) ? StepEnd.fresh : StepEnd.stopped;
  // Confirm sends only what was reviewed against the state as it is now, read again after the
  // prompt for the PIN or fingerprint.
  final verdict = await confirmThrough(p, st);
  if (verdict == ConfirmVerdict.again) return StepEnd.again;
  if (verdict != ConfirmVerdict.send) return StepEnd.stopped;
  if (!shareStillAsShown(p.shareOf(target), shownLarge: shownLarge)) return StepEnd.again;
  await p.rememberSigner(target);
  try {
    final key = await p.stakerKey();
    final notes = await p.notes();
    // Built and signed, nothing sent (the core's own scan refuses a step that arrived since).
    final built = await p.buildJoin(target, plan, now, family);
    // The note written whole before anything is sent: the record's id and coin, the payment that
    // made that coin and its coins, the last block.
    await noteBuiltJoin(notes, key: key, signer: target, at: st.tip, built: built, family: family);
    // Exactly the bytes built and noted, checked against the note and the family first (R1, R3).
    final out = await p.sendJoin(built, family);
    final reason = out.reason;
    if (reason != null) {
      p.answered(out.conflict ? StakeWords.earlierWaits : StakeWords.notTaken(StakeWords.reasonWords(reason)));
      return StepEnd.done;
    }
    await p.sent(out.recordOutcome == core.StepOutcome.unknown
        ? StakeWords.sentNotSure
        : plain
            ? StakeWords.joined(name)
            : 'Delegated · ${out.record.txid.length >= 16 ? out.record.txid.substring(0, 16) : out.record.txid}…');
    return StepEnd.done;
  } catch (e) {
    if (isStepChanged(e)) return StepEnd.again;
    await p.failed(e);
    return StepEnd.stopped;
  }
}

/// A move of the record in force [d] to [target], from the state [st]: today's rate read first, its
/// fee quoted before its review with nothing signed (a move the membership cannot pay is refused
/// then), reviewed, Confirm's reading, the pool's share read again, then signed against [d] alone
/// paying the fee shown (refused when [d] is no longer the record in force), noted, sent.
Future<StepEnd> moveFlow(PoolStepPort p, {required PoolState st, required core.DelegationRecord d, required String target}) async {
  final plain = p.plain;
  final fee = await p.rates();
  if (fee == null) return StepEnd.stopped;
  final name = StakeWords.poolName(target);
  final BigInt paid;
  try {
    paid = await p.quoteSpend(target, d, fee);
  } catch (e) {
    if (isStepChanged(e)) return StepEnd.again;
    await p.failed(e);
    return StepEnd.stopped;
  }
  final share = p.shareOf(target);
  final ok = await p.review(PoolReview(
    key: 'moveConfirm',
    title: plain ? StakeWords.moveTitle(name) : 'Move to this pool?',
    body: plain
        ? StakeWords.moveBody
        : 'Your stake’s block-signing rights go to ${target.length >= 16 ? target.substring(0, 16) : target}… instead. '
            'Your stake does NOT move; the fee comes out of what is kept with the pool.',
    rows: [
      (StakeWords.rowFee, StakeWords.moveFee(_atoms(paid))),
      (StakeWords.rowKept, StakeWords.keptAfter(_atoms(d.value - paid))),
      if (share != null && share.overThird) (StakeWords.rowPoolSize, StakeWords.poolLarge(share.pct)),
      (StakeWords.rowStake, StakeWords.rowStakeValue),
    ],
    action: plain ? StakeWords.move : 'Move',
  ));
  if (!ok) return StepEnd.stopped;
  final today = await p.rates();
  if (today == null) return StepEnd.stopped;
  final verdict = await confirmThrough(p, st, recordTxid: d.txid);
  if (verdict == ConfirmVerdict.again) return StepEnd.again;
  if (verdict != ConfirmVerdict.send) return StepEnd.stopped;
  if (!shareStillAsShown(p.shareOf(target), shownLarge: share?.overThird ?? false)) return StepEnd.again;
  // Signed now, after Confirm, against the record the review showed, paying the fee it showed.
  final String raw;
  try {
    raw = await p.signSpend(target, d, today, paid);
  } catch (e) {
    if (isStepChanged(e)) return StepEnd.again;
    await p.failed(e);
    return StepEnd.stopped;
  }
  await p.rememberSigner(target);
  try {
    final key = await p.stakerKey();
    final notes = await p.notes();
    // Noted before it is sent: a step that may be out is never taken for one that is not.
    await noteSent(notes,
        key: key,
        txid: await p.txIdOf(raw),
        expiry: await p.expiryOf(raw),
        kind: 'move',
        signer: target,
        coin: '${d.txid}:${d.vout}',
        at: st.tip);
    // A refusal never changes the note's life: the screen shows where things stand.
    final step = await p.sendStep(raw);
    await p.sent(!step.surely
        ? StakeWords.sentNotSure
        : plain
            ? StakeWords.moved(name)
            : 'Moving pool · ${step.txid.length >= 16 ? step.txid.substring(0, 16) : step.txid}…');
    return StepEnd.done;
  } catch (e) {
    await p.failed(e);
    return StepEnd.stopped;
  }
}

/// A leave of the record in force [d], from the state [st]: today's rate read first, its fee quoted
/// before its review with nothing signed (a leave the membership cannot pay is refused then, in
/// full), reviewed with the most the speed-up may add and every join of this key that the leave
/// would let through, Confirm's reading, then signed against [d] alone paying the fee shown, the
/// speed-up's cap set and the note written, sent.
Future<StepEnd> leaveFlow(PoolStepPort p, {required PoolState st, required core.DelegationRecord d}) async {
  final plain = p.plain;
  final fee = await p.rates();
  if (fee == null) return StepEnd.stopped;
  final BigInt paid;
  try {
    paid = await p.quoteSpend(null, d, fee);
  } catch (e) {
    if (isStepChanged(e)) return StepEnd.again;
    await p.failed(e);
    return StepEnd.stopped;
  }
  final most = leaveSpeedUpMost(rate: fee.rate, paid: paid);
  final ok = await p.review(PoolReview(
    key: 'leaveConfirm',
    title: plain ? StakeWords.leaveTitle : 'Leave this pool?',
    body: plain
        ? StakeWords.leaveBody
        : 'Your stake’s weight counts for you again from the next confirmation, and the pool loses it.\n\n'
            'This does NOT unstake: your stake was never moved by delegating and is not moved now.',
    rows: [
      (StakeWords.rowBack, StakeWords.leaveBack(_atoms(d.value - paid))),
      (StakeWords.rowFee, '${_atoms(paid)} tSEQ'),
      (StakeWords.rowStake, StakeWords.rowStakeStays),
    ],
    // One line: the most the wallet's speed-up may add while it waits; and a join of this key that
    // could still be mined, which the leave lets through.
    after: [
      StakeWords.leaveSpeedUp(_atoms(most)),
      for (final j in st.joinsCanGoThrough) StakeWords.joinStillWaiting(StakeWords.poolName(j.signer)),
    ].join('\n\n'),
    action: 'Leave',
  ));
  if (!ok) return StepEnd.stopped;
  final today = await p.rates();
  if (today == null) return StepEnd.stopped;
  final verdict = await confirmThrough(p, st, recordTxid: d.txid);
  if (verdict == ConfirmVerdict.again) return StepEnd.again;
  if (verdict != ConfirmVerdict.send) return StepEnd.stopped;
  // Signed now, after Confirm, against the record the review showed, paying the fee it showed.
  final String raw;
  try {
    raw = await p.signSpend(null, d, today, paid);
  } catch (e) {
    if (isStepChanged(e)) return StepEnd.again;
    await p.failed(e);
    return StepEnd.stopped;
  }
  try {
    final key = await p.stakerKey();
    final notes = await p.notes();
    final leaveId = await p.txIdOf(raw);
    // The most its review showed the speed-up may add: the speed-up never pays more.
    await p.capFor(leaveId, most, st.tip);
    // Noted before it is sent: a step that may be out is never taken for one that is not.
    await noteSent(notes, key: key, txid: leaveId, kind: 'leave', signer: d.signer, coin: '${d.txid}:${d.vout}', at: st.tip);
    // A refusal never changes the note's life: the screen shows where things stand.
    final step = await p.sendStep(raw);
    await p.sent(!step.surely
        ? StakeWords.sentNotSure
        : plain
            ? StakeWords.left
            : 'Left the pool · ${step.txid.length >= 16 ? step.txid.substring(0, 16) : step.txid}…');
    return StepEnd.done;
  } catch (e) {
    await p.failed(e);
    return StepEnd.stopped;
  }
}

/// Whether a join reviewed from [reviewed] may be sent as reviewed now that the state reads [now]:
/// the same row and the same family (every join of it, by its record, coins and payment).
bool joinReviewHolds(PoolState reviewed, PoolState now) {
  String id(core.FamilyJoin f) => '${f.record}|${f.recordCoin}|${f.pay}|${f.payIns.join(',')}';
  return reviewed.row == now.row && reviewed.family.map(id).join(';') == now.family.map(id).join(';');
}

/// The words of the row of R4 a reading shows ([PoolState.row]), word for word: POOL is the pool's
/// name. Before the first reading: none.
List<String> rowWords(PoolState? st) {
  if (st == null) return const [];
  final pool = StakeWords.poolName(st.pool ?? st.record?.signer);
  final leave = st.stepKind == 'leave';
  final kept = st.keptStep;
  return [
    ...switch (st.row) {
      PoolRow.couldNotRead => [
          st.incomplete
              ? StakeWords.notesIncomplete
              : st.tooLong
                  ? StakeWords.historyTooLong
                  : StakeWords.couldNotRead
        ],
      PoolRow.stepWaiting => [leave ? StakeWords.leavingPool(pool) : StakeWords.movingTo(pool)],
      PoolRow.stepUnseen => [leave ? StakeWords.leaveUnseen : StakeWords.moveUnseen, StakeWords.doItAgain],
      PoolRow.inPool => [StakeWords.inPoolNamed(pool)],
      PoolRow.joining => [StakeWords.joiningPool(pool)],
      PoolRow.notInTime => [StakeWords.joinNotInTime],
      PoolRow.paymentInBlock => [StakeWords.paymentInBlock],
      PoolRow.paymentWaiting => [StakeWords.paymentWaiting],
      PoolRow.joinUnseen => [StakeWords.joinUnseen],
      PoolRow.notInPool => [StakeWords.notInPool],
    },
    // A move or a leave noted earlier that spends no record in force: one true line under the row.
    if (kept != null) StakeWords.keptStep(kept),
  ];
}

/// The buttons of the row of R4 shown, in the table's order. In the rows where a join can be made
/// again, the ordinary Send of everything to the wallet's own address follows, as a quiet third
/// choice (R6).
List<String> rowButtons(PoolState? st) {
  if (st == null) return const [];
  final leave = st.stepKind == 'leave';
  return switch (st.row) {
    PoolRow.couldNotRead => [StakeWords.reload, if (st.incomplete) StakeWords.sendAllToSelf],
    PoolRow.stepWaiting || PoolRow.joining => const [],
    // Again, and the other step: Move again beside Leave; Leave again beside Move.
    PoolRow.stepUnseen => leave ? [StakeWords.leaveAgain, StakeWords.rowMove] : [StakeWords.moveAgain, StakeWords.rowLeave],
    PoolRow.inPool => [StakeWords.rowMove, StakeWords.rowLeave],
    PoolRow.notInTime || PoolRow.paymentInBlock || PoolRow.paymentWaiting || PoolRow.joinUnseen => [
        StakeWords.joinAgain,
        StakeWords.chooseAnotherPool,
        StakeWords.sendAllToSelf,
      ],
    PoolRow.notInPool => [StakeWords.rowJoin],
  };
}

/// The row of R4 on the screen: its words, the one sentence the node's answer adds right after a
/// send ([after]), and its buttons in the table's order, each calling [onButton] with its label.
class PoolRowView extends StatelessWidget {
  const PoolRowView({super.key, required this.state, this.after, required this.onButton, this.busy = false, this.disabled = false});
  final PoolState? state;
  final String? after;
  final void Function(String label) onButton;
  final bool busy;
  final bool disabled;

  @override
  Widget build(BuildContext context) {
    final words = rowWords(state);
    final buttons = rowButtons(state);
    final off = busy || disabled;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      for (final w in words) ...[
        Text(w, key: ValueKey('rowWords-$w'), style: AmbraText.body),
        const SizedBox(height: 6),
      ],
      if (after != null) ...[
        Text(after!, key: const ValueKey('rowAfterSend'), style: AmbraText.sub),
        const SizedBox(height: 6),
      ],
      for (final (i, b) in buttons.indexed) ...[
        const SizedBox(height: 6),
        if (i == 0)
          PrimaryButton(key: ValueKey('rowButton-$b'), label: b, busy: busy, onPressed: off ? null : () => onButton(b))
        else
          GhostButton(key: ValueKey('rowButton-$b'), label: b, onPressed: off ? null : () => onButton(b)),
      ],
    ]);
  }
}

/// What a pool's line says when it would hold a third or more of all stake with this stake.
String? poolLargeLine(PoolShare share, {required bool current}) =>
    share.overThird ? (current ? StakeWords.poolLargeNow(share.pct) : StakeWords.poolLarge(share.pct)) : null;

/// The tSEQ the wallet holds on the chain now.
Future<BigInt> _tseqOnChain() async {
  final m = await WalletRepository.instance.readMnemonic();
  if (m == null) return BigInt.zero;
  final s = await core.syncWallet(mnemonic: m, esploraUrl: Backend.esplora);
  for (final b in s.balances) {
    if (b.assetId == SeqAssets.policy) return BigInt.tryParse(b.atoms) ?? BigInt.zero;
  }
  return BigInt.zero;
}

Future<List<String>> _loadHints() async {
  try {
    final p = await SharedPreferences.getInstance();
    return p.getStringList(_hintKey) ?? const [];
  } catch (_) { return const []; }
}

Future<void> _rememberSigner(String signer) async {
  try {
    final p = await SharedPreferences.getInstance();
    final seen = p.getStringList(_hintKey) ?? <String>[];
    if (seen.contains(signer)) return;
    await p.setStringList(_hintKey, [signer, ...seen].take(20).toList());
  } catch (_) { /* a hint that cannot be stored simply is not used */ }
}

/// Everything a stake (a bond) reaches outside itself; the screen gives the real ones, a test its own.
abstract class BondPort {
  bool get plain;

  /// The network's fees read for this session: false when they could not be (said).
  Future<bool> readRates();

  /// The stake's tSEQ moved out of the Ark first (default mode): false when it could not be (said).
  Future<bool> moveOut(BigInt need);

  /// Whether the wallet holds more tSEQ on the chain than [atoms] (developer mode).
  bool holdsMoreThan(BigInt atoms);
  Future<bool> review(BigInt atoms);
  Future<void> send(BigInt atoms);
  void say(String words);
}

/// A stake of [atoms]: no review before this session has read the network's fees (the stake's fee is
/// priced from them), then its tSEQ on the chain ([margin] for its fee), the review, the send.
Future<void> bondFlow(BondPort p, BigInt atoms, {required BigInt margin}) async {
  if (!await p.readRates()) return;
  if (p.plain) {
    if (!await p.moveOut(atoms + margin)) return;
  } else if (!p.holdsMoreThan(atoms)) {
    return p.say('Not enough tSEQ. You need the staked amount plus a network fee.');
  }
  if (!await p.review(atoms)) return;
  await p.send(atoms);
}

/// Everything taking a stake back, or returning it to the wallet, reaches outside itself.
abstract class StakeStepPort {
  /// Today's rate for tSEQ, which prices the step's fee: null when it could not be read (said).
  Future<core.FeeAsset?> rates();
  Future<bool> review({required bool unbond});
  Future<bool> authenticate();
  Future<String> build(core.FeeAsset fee, {required bool unbond});
  Future<String> broadcast(String raw);
  Future<void> after(String txid, {required bool unbond});
  void say(String words);

  /// The step is being built, sent and followed up (its button shows it, every stake button waits);
  /// [stakeStepFlow] ends it however the step ends.
  void busy(bool on);
}

/// A test's own port for a stake's step, given the screen's ([StakeStepPort]).
@visibleForTesting
StakeStepPort Function(StakeStepPort screen)? debugStakeStepPort;

/// Taking a stake back ([unbond]) or returning it: no review before today's rate for tSEQ is read,
/// then the review, the prompt for the PIN or fingerprint, the build at that rate and the send.
Future<bool> stakeStepFlow(StakeStepPort p, {required bool unbond}) async {
  // Busy from the first tap: a second tap while the rates load or the review is open starts
  // nothing.
  p.busy(true);
  try {
    final fee = await p.rates();
    if (fee == null) return false;
    if (!await p.review(unbond: unbond)) return false;
    if (!await p.authenticate()) {
      p.say('Authentication failed or cancelled.');
      return false;
    }
    final txid = await p.broadcast(await p.build(fee, unbond: unbond));
    await p.after(txid, unbond: unbond);
    return true;
  } catch (e) {
    p.say('Failed: ${friendlyError(e)}');
    return false;
  } finally {
    p.busy(false);
  }
}

/// The Stake screen's [PoolStepPort]: the node through the core, the confirmation sheet, the prompt
/// for the PIN or fingerprint, the notes in SharedPreferences, the screen's own words.
class _ScreenPort implements PoolStepPort {
  _ScreenPort(this.s, this.m) : _gen = StakeHoldings.instance.generation;
  final _PoolSectionState s;
  final String m;
  final int _gen;

  Future<T> _busy<T>(Future<T> Function() work) => s._withBusy(work);

  @override
  bool get plain => s.widget.plain;
  @override
  Future<core.FeeAsset?> rates() => _busy(s._rates);
  @override
  Future<PoolState> readNow() => _busy(s._readNow);
  @override
  Future<bool> authenticate() => s._withDialog(WalletRepository.instance.requirePaymentAuth);
  @override
  Future<bool> review(PoolReview r) => s._withDialog(() async =>
      s.mounted &&
      await confirmWithRows(s.context,
          key: ValueKey(r.key), title: r.title, body: r.body, rows: r.rows, after: r.after, action: r.action));
  @override
  PoolShare? shareOf(String target) => s._shareOf(target);

  @override
  Future<void> refuse(String words) => s._refuse(words);
  @override
  Future<void> failed(Object e) => s._failed(e);
  @override
  Future<NoteStore> notes() => PrefsNoteStore.open();
  @override
  Future<String> stakerKey() => core.stakerPublicKey(mnemonic: m);
  @override
  Future<void> rememberSigner(String signer) => _rememberSigner(signer);
  @override
  Future<BigInt> quoteSpend(String? rotateTo, core.DelegationRecord d, core.FeeAsset fee) => _busy(() async =>
      (await core.quoteDelegationSpend(
          mnemonic: m,
          esploraUrl: Backend.esplora,
          record: '${d.txid}:${d.vout}',
          rotateTo: rotateTo,
          probeSigners: await s._probeSigners(),
          fee: fee)));
  @override
  Future<String> signSpend(String? rotateTo, core.DelegationRecord d, core.FeeAsset fee, BigInt paid) =>
      _busy(() async => core.buildDelegationSpend(
          mnemonic: m,
          esploraUrl: Backend.esplora,
          record: '${d.txid}:${d.vout}',
          rotateTo: rotateTo,
          probeSigners: await s._probeSigners(),
          fee: fee,
          feeAtoms: paid));
  @override
  Future<String> txIdOf(String raw) => core.txIdOf(txHex: raw);
  @override
  Future<int?> expiryOf(String raw) => core.stakeTxExpiry(txHex: raw);
  @override
  Future<core.StepSent> sendStep(String raw) => _busy(() async {
        final step = await core.sendStep(esploraUrl: Backend.esplora, txHex: raw);
        core.viewSentTx(mnemonic: m, esploraUrl: Backend.esplora, txid: step.txid);
        return step;
      });
  @override
  Future<void> capFor(String txid, BigInt most, int? at) => SpeedUpService.instance.capFor(txid, most, at: at);
  @override
  Future<core.JoinPlan> joinPlan(core.FeeAsset fee, List<core.FamilyJoin> family) =>
      _busy(() => core.joinPlan(mnemonic: m, esploraUrl: Backend.esplora, fee: fee, family: family));
  @override
  Future<BigInt?> moveOutNeed(core.JoinPlan plan) async =>
      joinMoveOutNeed(plain: plain, plan: plan, onChain: plan.coin == null ? await _tseqOnChain() : null);
  @override
  Future<bool> moveOut(BigInt need) => _busy(() async {
        try {
          await ensureOnChain(
            asset: SeqAssets.policy,
            ticker: 'tSEQ',
            precision: 8,
            need: need,
            onChain: _tseqOnChain,
            purpose: StakeWords.purposeJoin,
            say: (t) {
              s._set(() => s._status = t);
            },
          );
          s._set(() => s._status = null);
          return s.mounted;
        } on OnChainRefusal catch (e) {
          s._set(() => s._status = e.message);
          return false;
        } catch (e) {
          s._set(() => s._status = friendlyError(e));
          return false;
        }
      });
  @override
  Future<core.JoinBuilt> buildJoin(String target, core.JoinPlan plan, core.FeeAsset fee, List<core.FamilyJoin> family) =>
      _busy(() async {
        // Authenticated at Confirm ([confirmStep]); the core's own scan here refuses a step that
        // arrived since that reading and that the family does not name.
        if (plan.coin != null) {
          return core.buildJoinWithCoin(
              mnemonic: m, esploraUrl: Backend.esplora, signerPubkey: target, fee: fee, plan: plan, family: family);
        }
        final pset = await core.buildDelegateTx(
            mnemonic: m,
            esploraUrl: Backend.esplora,
            signerPubkey: target,
            // It spends tSEQ coins only, so it pays its fee in tSEQ, at the node's rate.
            feeAsset: fee,
            poolFee: fee,
            plan: plan,
            family: family);
        final signed = await core.signPset(mnemonic: m, pset: pset);
        return core.buildJoinWithPayment(
            mnemonic: m, esploraUrl: Backend.esplora, pset: signed, signerPubkey: target, fee: fee, plan: plan);
      });
  @override
  Future<core.JoinSent> sendJoin(core.JoinBuilt built, List<core.FamilyJoin> family) =>
      _busy(() => core.sendJoin(mnemonic: m, esploraUrl: Backend.esplora, built: built, family: family));
  @override
  void answered(String sentence) {
    if (s.mounted) {
      s._set(() {
        s._after = sentence;
        s._afterTip = s._state?.tip;
      });
    }
    unawaited(s._load());
  }

  @override
  Future<void> sent(String words) async {
    s._snack(words);
    await s._load();
    await StakeHoldings.instance.refresh(m, force: true, readDelegation: false, expectedGen: _gen);
  }
}

class _PoolSectionState extends State<PoolSection> {
  static const _maxAgainRetries = 3;

  /// setState for this section's port, while it is on the screen.
  void _set(VoidCallback f) {
    if (mounted) setState(f);
  }

  /// Join (or move to) [signer] through the usual step and its one confirmation. Whether it was sent.
  Future<bool> joinPool(String signer) async {
    if (!mounted || _locked) return false;
    setState(() => _selected = signer);
    return _delegate();
  }

  List<_Pool> _pools = const [];
  BigInt _networkWeight = BigInt.zero;
  BigInt? _minStake;
  int _stakers = 0;
  int _blockSeconds = 60;

  /// Where this wallet stands with pools, read now ([readPoolState]); null before the first reading.
  PoolState? _state;
  String? _selected;
  int _busyCount = 0;
  int _dialogCount = 0;
  bool get _locked => _busyCount > 0;
  bool get _busy => _busyCount > 0 && _dialogCount == 0;
  bool _loading = true;
  String? _status;
  bool _noticeShown = false;

  Future<T> _withBusy<T>(Future<T> Function() work) async {
    _busyCount++;
    if (mounted) setState(() {});
    try {
      return await work();
    } finally {
      _busyCount--;
      if (mounted) setState(() {});
    }
  }

  Future<T> _withDialog<T>(Future<T> Function() work) async {
    _dialogCount++;
    if (mounted) setState(() {});
    try {
      return await work();
    } finally {
      _dialogCount--;
      if (mounted) setState(() {});
    }
  }

  /// The node's answer to the last join sent, said until a reading at a later block ([_afterTip]).
  String? _after;
  int? _afterTip;

  core.DelegationRecord? get _deleg => _state?.record;

  PoolStepPort _port(String m) {
    final screen = _ScreenPort(this, m);
    return debugPoolStepPort?.call(screen) ?? screen;
  }

  @override
  void initState() {
    super.initState();
    if (widget.initialState != null) {
      _state = widget.initialState;
    }
    if (widget.initialPoolSigners.isNotEmpty) {
      _pools = [
        for (final s in widget.initialPoolSigners)
          _Pool(s, BigInt.from(10000000000000), 2, 'pays every delegator (split), commission 5.00%', 1.0, true, null,
              null, true, const {'mode': 'split', 'commission_bp': 500}),
      ];
      _networkWeight = BigInt.from(100000000000000);
      _minStake = BigInt.from(4000000000000);
    }
    if (widget.autoLoad) {
      _load();
    } else {
      _loading = false;
    }
  }

  void _snack(String s) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(ambraSnack(s));
  }

  /// The pool board, read now: whether it answered.
  Future<bool> _readBoard() async {
    try {
      final r = await http.get(Uri.parse(Backend.pools)).timeout(const Duration(seconds: 20));
      if (r.statusCode != 200) return false;
      {
        final j = jsonDecode(r.body);
        final list = (j['pools'] as List?) ?? const [];
        final parsed = <_Pool>[];
        for (final e in list) {
          final p = _Pool.parse(e);
          if (p != null) parsed.add(p);
        }
        if (mounted) {
          setState(() {
            _pools = parsed;
            _networkWeight = BigInt.tryParse('${j['network_weight']}') ?? BigInt.zero;
            _minStake = BigInt.tryParse('${j['min_stake']}');
            _blockSeconds = (j['block_seconds'] as num?)?.toInt() ?? 60;
            _stakers = (j['stakers'] as num?)?.toInt() ?? 0;
          });
        }
      }
      return true;
    } catch (_) {
      // keep whatever was showing; the card says when it has no list
      return false;
    }
  }

  Future<void> _load() async {
    final gen = StakeHoldings.instance.generation;
    setState(() => _loading = true);
    try {
      await _loadOnce();
    } catch (_) {
      // Anything that failed leaves the row at "could not read", with Reload; never loading.
      if (mounted && StakeHoldings.instance.generation == gen) {
        setState(() => _state = const PoolState(PoolRow.couldNotRead));
      }
    } finally {
      if (mounted && StakeHoldings.instance.generation == gen) setState(() => _loading = false);
    }
  }

  Future<void> _loadOnce() async {
    final gen = StakeHoldings.instance.generation;
    final boardRead = await _readBoard();
    if (StakeHoldings.instance.generation != gen) return;
    final m = await WalletRepository.instance.readMnemonic();
    if (m != null && StakeHoldings.instance.generation == gen) {
      final st = boardReadState(await readPoolStateLive(m, await _probeSigners()), boardRead: boardRead);
      if (StakeHoldings.instance.generation != gen) return;
      if (st.phase != PoolPhase.unknown) {
        StakeHoldings.instance.setDelegation(countedRecord(st), expectedGen: gen);
      }
      final key = await core.stakerPublicKey(mnemonic: m);
      if (StakeHoldings.instance.generation != gen) return;
      final notes = await PrefsNoteStore.open();
      if (StakeHoldings.instance.generation != gen) return;
      PoolNotice? notice;
      if (st.notice && !_noticeShown) notice = await takeNotice(notes, key: key);
      if (StakeHoldings.instance.generation != gen) return;
      // A notice whose ending was undone (its block replaced) is withdrawn, said or not.
      final withdrawn = _status == StakeWords.noticeSpent && !spentNoticeStands(notes, key: key);
      if (mounted && StakeHoldings.instance.generation == gen) {
        setState(() {
          _state = st;
          if (withdrawn) {
            _status = null;
            _noticeShown = false;
          }
          if (notice != null) {
            _noticeShown = true;
            _status = StakeWords.noticeSpent;
          }
        });
      }
    }
  }

  /// Everything worth probing for a record of ours, in the ORDER it should be
  /// tried: the signers this device has used, then the rest of the board.
  ///
  /// The order is part of the contract. find_delegation stops as soon as a probe
  /// finds something, so putting the one or two keys this device actually used
  /// first turns the ordinary case into a single request instead of one per
  /// pool. A Dart Set preserves insertion order, which is what keeps that true.
  Future<List<String>> _probeSigners() async {
    final out = <String>{...await _loadHints()};
    for (final p in _pools) {
      out.add(p.signer);
    }
    return out.toList();
  }

  _Pool? get _currentPool {
    final d = _deleg;
    if (d == null) return null;
    for (final p in _pools) {
      if (p.signer == d.signer) return p;
    }
    return null;
  }

  /// This key's stake that counts: every stake bonded, locked or not.
  BigInt get _stakeWeight => StakeHoldings.instance.stakes
      .where((s) => s.state == 'bonded' || s.state == 'unbondable')
      .fold(BigInt.zero, (t, s) => t + s.value);

  /// Every pool with the share it would hold with this stake, in the question's order.
  List<(_Pool, PoolShare)> get _ranked {
    final byChoice = {for (final p in _pools) p.signer: p};
    return [
      for (final (c, share) in rankPools(_pools.map((p) => p.choice),
          networkWeight: _networkWeight, minStake: _minStake, stake: _stakeWeight, fromSigner: _deleg?.signer))
        (byChoice[c.signer]!, share),
    ];
  }

  PoolShare? _shareOf(String signer) {
    for (final (p, share) in _ranked) {
      if (p.signer == signer) return share;
    }
    return null;
  }

  /// Show a refusal in full, in its own dialog: before a confirmation would open, never after it
  /// and never in a snackbar.
  Future<void> _refuse(String text) async {
    if (!mounted) return;
    final wayOut = text == StakeWords.joinCoinsConfidential;
    final go = await _withDialog(() => showPlainNotice(context, StakeWords.refusedTitle, text,
        action: wayOut ? StakeWords.sendAllToSelf : null));
    if (go) await _wayOut();
  }

  /// A failure while building or sending: a refusal in full; anything else on the card.
  Future<void> _failed(Object e) async {
    final r = refusalText(e);
    if (r != null) return _refuse(r);
    if (mounted) setState(() => _status = friendlyError(e));
  }


  /// Today's rate for tSEQ, read now; no staking step is shown or built without it.
  Future<core.FeeAsset?> _rates() async {
    if (mounted) setState(() => _status = StakeWords.ratesReading);
    try {
      final f = await poolFeeParam();
      if (mounted) setState(() => _status = null);
      return f;
    } catch (e) {
      if (mounted) setState(() => _status = null);
      final r = refusalText(e);
      await _refuse(r ?? StakeWords.ratesFailed);
      return null;
    }
  }

  /// The state as it is now, the pool board read again with it ([readPoolStateLive]).
  Future<PoolState> _readNow() async {
    final gen = StakeHoldings.instance.generation;
    final m = await WalletRepository.instance.readMnemonic();
    if (m == null || StakeHoldings.instance.generation != gen) return const PoolState(PoolRow.couldNotRead);
    final boardRead = await _readBoard();
    if (StakeHoldings.instance.generation != gen) return const PoolState(PoolRow.couldNotRead);
    final st = boardReadState(await readPoolStateLive(m, await _probeSigners()), boardRead: boardRead);
    if (StakeHoldings.instance.generation != gen) return const PoolState(PoolRow.couldNotRead);
    if (st.phase != PoolPhase.unknown) {
      StakeHoldings.instance.setDelegation(countedRecord(st), expectedGen: gen);
    }
    if (mounted) setState(() => _state = st);
    return st;
  }


  /// The way out of a live join family (the quiet third choice of its rows), or of tSEQ a join
  /// cannot spend: all of the wallet's tSEQ sent to its own address in the clear, through the Send
  /// tab's review. Once in a block it spends the family's coins and ends the family.
  Future<void> _wayOut() async {
    final m = await WalletRepository.instance.readMnemonic();
    if (m == null) return;
    try {
      SendRequest.instance.sendAllToSelf(await core.receiveAddress(mnemonic: m));
    } catch (e) {
      await _failed(e);
    }
  }

  /// A step that changed since its review: said, read again now, and reviewed again with today's
  /// figures only while the fresh reading still allows the same step.
  Future<bool> _again(PoolStepPort port, {required bool move, required String target, required int attempt}) async {
    final gen = StakeHoldings.instance.generation;
    await port.refuse(StakeWords.stepChanged);
    if (!mounted || StakeHoldings.instance.generation != gen) return false;
    final now = await port.readNow();
    if (!mounted || StakeHoldings.instance.generation != gen) return false;
    if (now.phase != PoolPhase.unknown) {
      StakeHoldings.instance.setDelegation(countedRecord(now), expectedGen: gen);
    }
    setState(() => _state = now);
    if (attempt >= _maxAgainRetries) return false;
    final allowed = move
        ? (now.canMoveOrLeave && now.record != null && now.record!.signer != target)
        : (now.canJoin || now.canJoinAgain);
    if (!allowed) return false;
    return _delegateStep(port: port, attempt: attempt + 1);
  }

  Future<bool> _delegate() {
    if (_locked) return Future.value(false);
    return _withBusy(_delegateStep);
  }

  Future<bool> _delegateStep({PoolStepPort? port, int attempt = 0, bool freshDone = false}) async {
    final plain = widget.plain;
    final target = _selected;
    if (target == null) {
      _snack(plain ? StakeWords.chooseFirst : 'Choose a pool first');
      return false;
    }
    final st = _state;
    final d = _deleg;
    if (d != null && d.signer == target) {
      _snack('You are already in that pool');
      return false;
    }
    if (plain && StakeHoldings.instance.stakes.isEmpty) {
      _snack(StakeWords.noStakeYet);
      return false;
    }
    if (st == null || !(st.canJoin || st.canJoinAgain || st.canMoveOrLeave)) {
      await _refuse(st?.phase == PoolPhase.unknown ? StakeWords.couldNotRead : StakeWords.stepNotNow);
      return false;
    }
    final activePort = port ??
        await () async {
          final m = await WalletRepository.instance.readMnemonic();
          return (m == null || !mounted) ? null : _port(m);
        }();
    if (activePort == null || !mounted) return false;
    final move = st.canMoveOrLeave;
    final StepEnd end;
    if (move) {
      end = await moveFlow(activePort, st: st, d: d!, target: target);
    } else {
      end = await joinFlow(activePort, st: st, target: target);
    }
    if (!mounted) return false;
    if (end == StepEnd.again) return _again(activePort, move: move, target: target, attempt: attempt);
    if (end == StepEnd.fresh && !freshDone) return _delegateStep(port: activePort, attempt: attempt, freshDone: true);
    return end == StepEnd.done;
  }

  /// Leaving: built before its confirmation opens, so a leave the membership cannot pay even at the
  /// network's minimum is refused then, in full; the confirmation shows what comes back and the fee.
  Future<void> _leave() {
    if (_locked) return Future.value();
    return _withBusy(_leaveStep);
  }

  Future<void> _leaveStep({PoolStepPort? port, int attempt = 0}) async {
    final d = _deleg;
    final st = _state;
    if (d == null || !mounted) return;
    if (st == null || !st.canMoveOrLeave) {
      await _refuse(StakeWords.stepNotNow);
      return;
    }
    final activePort = port ??
        await () async {
          final m = await WalletRepository.instance.readMnemonic();
          return (m == null || !mounted) ? null : _port(m);
        }();
    if (activePort == null || !mounted) return;
    final end = await leaveFlow(activePort, st: st, d: d);
    if (!mounted) return;
    if (end == StepEnd.again) {
      final gen = StakeHoldings.instance.generation;
      await activePort.refuse(StakeWords.stepChanged);
      if (!mounted || StakeHoldings.instance.generation != gen) return;
      final now = await activePort.readNow();
      if (!mounted || StakeHoldings.instance.generation != gen) return;
      if (now.phase != PoolPhase.unknown) {
        StakeHoldings.instance.setDelegation(countedRecord(now), expectedGen: gen);
      }
      setState(() => _state = now);
      if (attempt >= _maxAgainRetries || !now.canMoveOrLeave || now.record == null) return;
      return _leaveStep(port: activePort, attempt: attempt + 1);
    }
  }

  /// What a delegator most needs to see, and would otherwise have to go looking
  /// for: a pool that has promised nothing, and a promise about to change.
  List<String> get _warnings {
    final d = _deleg;
    if (d == null) return const [];
    final out = <String>[];
    final p = _currentPool;
    if (p == null) {
      out.add('This pool is not on the board right now, so what it has committed to cannot be shown. '
          'Leaving it needs nobody’s permission.');
      return out;
    }
    if (!p.declared) {
      out.add('This signer has not declared itself a pool: it has committed to no payout policy and never '
          'asked for delegations. It keeps everything its blocks earn, and nothing on-chain obliges it to '
          'pay you.');
    } else if (p.payout.contains('no policy committed')) {
      out.add('This pool has committed to no payout policy, so by default it keeps everything its '
          'blocks earn. Nothing on-chain obliges it to pay you.');
    } else if (p.payout.startsWith('pays a committed address')) {
      out.add('This pool pays a committed address. The chain stops it redirecting the reward '
          'silently, but does not check that address shares anything with you.');
    } else if (p.payout.startsWith('pays every delegator')) {
      out.add('This pool shares rewards proportionally: they pool up on-chain and anyone can '
          'trigger the payout. Leaving gives up your share that has not been paid out yet, so '
          'have your rewards paid out before you leave.');
    }
    final away = p.pendingBlocks;
    if (away != null) {
      final when = DateTime.now().add(Duration(seconds: away * _blockSeconds));
      out.add('This pool has announced a NEW payout policy (${p.pendingMode ?? 'changed'}) binding in '
          '$away blocks, around ${when.toLocal()}. If you do not accept it, leave before then: '
          'leaving needs nobody’s permission.');
    }
    if ((p.reliability ?? 1) < 0.5) {
      out.add('This pool has produced far fewer blocks than its weight is owed. While that lasts, '
          'your delegated weight is earning you nothing.');
    }
    return out;
  }

  /// A pool can be chosen in the list for the row's Join, Move, or Choose another pool.
  bool get _canChoose =>
      !_locked && _state != null && (_state!.canJoin || _state!.canMoveOrLeave || _state!.canJoinAgain);

  /// The sentence the node's answer adds right after a send, until a reading at a later block.
  String? get _afterLine => _after != null && _afterTip != null && (_state?.tip ?? _afterTip!) <= _afterTip! ? _after : null;

  /// What a row's button does (R4): Reload; Move again (to the same pool) / Leave again; Move (to
  /// the pool chosen); Leave; Join again (to the family's pool, from the family's coins); Choose
  /// another pool (a join again to the pool chosen); Join; and the way out (R6).
  Future<void> _onRow(String label) async {
    if (_locked) return;
    final st = _state;
    if (label == StakeWords.reload) return _withBusy(_load);
    if (label == StakeWords.leaveAgain || label == StakeWords.rowLeave) return _leave();
    if (label == StakeWords.sendAllToSelf) return _withBusy(_wayOut);
    // Again, to the pool of the step this repeats; a family whose pool this phone does not know (a
    // payment found from another device) is joined again to the pool chosen in the list.
    final known = st?.pool != null && StakeWords.poolName(st!.pool) != StakeWords.unknownPool;
    if ((label == StakeWords.moveAgain || label == StakeWords.joinAgain) && known) {
      await joinPool(st.pool!);
      return;
    }
    if (_selected == null || (label == StakeWords.chooseAnotherPool && _selected == st?.pool)) {
      _snack(StakeWords.chooseFirst);
      return;
    }
    await _delegate();
  }

  Widget get _rowView =>
      PoolRowView(state: _state, after: _afterLine, busy: _busy, disabled: _locked, onButton: (b) => _onRow(b));

  /// Default mode's pool list: each pool by whether it is producing, its share of all stake and its
  /// members, and what it pays, in words, in the question's order, a pool that would hold a third
  /// or more of all stake last with a line saying so; none chosen until the person chooses.
  Widget _plainBuild() {
    final d = _deleg;
    final cur = _currentPool;
    return Column(key: const ValueKey('poolsPlain'), crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        const Expanded(child: Text(StakeWords.step2, style: AmbraText.title)),
        IconButton(
          onPressed: _loading || _locked ? null : _load,
          icon: const Icon(Icons.refresh, color: AmbraColors.dim, size: 20),
          tooltip: 'Reload',
        ),
      ]),
      if (_state != null) ...[
        AmbraCard(padding: const EdgeInsets.all(14), child: _rowView),
        if (cur?.pendingBlocks != null) ...[
          const SizedBox(height: 8),
          WarnCallout(StakeWords.changing(cur!.pendingBlocks!)),
        ],
        const SizedBox(height: 10),
      ],
      if (_status != null) ...[
        Text(_status!, key: const ValueKey('poolStatus'), style: AmbraText.muted),
        const SizedBox(height: 10),
      ],
      if (_loading && _pools.isEmpty)
        const Padding(padding: EdgeInsets.all(12), child: Text('…', style: AmbraText.muted))
      else if (!_pools.any((p) => p.declared))
        const Padding(padding: EdgeInsets.all(12), child: Text(StakeWords.noPools, style: AmbraText.muted))
      else
        for (final (p, share) in _ranked.where((x) => x.$1.declared))
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: InkWell(
              key: ValueKey('pool-${p.signer.substring(0, 8)}'),
              onTap: _canChoose ? () => setState(() => _selected = p.signer) : null,
              child: AmbraCard(
                padding: const EdgeInsets.all(14),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(children: [
                    Expanded(child: Text(StakeWords.poolName(p.signer), style: AmbraText.body)),
                    if (_selected == p.signer || (d != null && d.signer == p.signer))
                      const Icon(Icons.check_circle, color: AmbraColors.amber2, size: 18),
                  ]),
                  const SizedBox(height: 6),
                  Text(poolVerdict(reliability: p.reliability, eligible: p.eligible, weight: p.weight),
                      style: const TextStyle(color: AmbraColors.amber2, fontSize: 13, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 4),
                  Text([?poolShare(p.weight, _networkWeight), StakeWords.members(p.delegators)].join(' · '), style: AmbraText.sub),
                  const SizedBox(height: 4),
                  Text(p.payoutWords, style: AmbraText.sub),
                  if (poolLargeLine(share, current: d?.signer == p.signer) case final large?) ...[
                    const SizedBox(height: 4),
                    Text(large, key: ValueKey('poolLarge-${p.signer.substring(0, 8)}'),
                        style: const TextStyle(color: AmbraColors.amber2, fontSize: 13)),
                  ],
                ]),
              ),
            ),
          ),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    if (widget.plain) return _plainBuild();
    final d = _deleg;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      const Text('Staking pool', style: AmbraText.title),
      const SizedBox(height: 8),
      const Text(
        'A pool produces blocks on your behalf, so a stake too small to win blocks often, or a '
        'wallet you would rather keep closed, still earns. Your coins never move and the pool can '
        'never spend them: it is lent only the right to sign with your weight. You can take that '
        'back at any moment, without asking anyone.',
        style: AmbraText.muted,
      ),
      const SizedBox(height: 14),
      AmbraCard(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Column(children: [
          _Kv('Status', switch (_state?.phase) {
            PoolPhase.inPool => 'Delegated',
            PoolPhase.waiting => 'Waiting to confirm',
            PoolPhase.leaving => 'Leaving',
            PoolPhase.unknown => 'Could not read',
            _ => 'Not delegating',
          }),
          if (d != null) _Kv('Pool', '${d.signer.substring(0, 16)}…'),
          if (d != null) _Kv('In the record', '${formatAtoms(d.value.toString(), 8)} tSEQ'),
        ]),
      ),
      if (_state != null) ...[
        const SizedBox(height: 10),
        _rowView,
      ],
      for (final w in _warnings) ...[
        const SizedBox(height: 10),
        WarnCallout(w),
      ],
      if (_status != null) ...[
        const SizedBox(height: 10),
        Text(_status!, style: AmbraText.muted),
      ],
      const SizedBox(height: 16),
      Row(children: [
        const Expanded(child: Text('Choose a pool', style: AmbraText.title)),
        IconButton(
          onPressed: _loading || _locked ? null : _load,
          icon: const Icon(Icons.refresh, color: AmbraColors.dim, size: 20),
          tooltip: 'Reload',
        ),
      ]),
      const Text(
        '"Pays out" is what each pool has committed to on-chain. A pool that has committed to '
        'nothing keeps every fee its blocks earn.',
        style: AmbraText.muted,
      ),
      const SizedBox(height: 10),
      if (_loading && _pools.isEmpty)
        const Padding(padding: EdgeInsets.all(12), child: Text('Loading pools…', style: AmbraText.muted))
      else if (!_pools.any((p) => p.declared))
        Padding(
            padding: const EdgeInsets.all(12),
            child: Text(
                'No pool has declared itself yet. $_stakers signer(s) are producing blocks for themselves; '
                'a staker becomes a pool by committing a payout policy on-chain, and appears here when it does.',
                style: AmbraText.muted))
      else
        for (final (p, share) in _ranked.where((x) => x.$1.declared))
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: InkWell(
              onTap: _canChoose ? () => setState(() => _selected = p.signer) : null,
              child: AmbraCard(
                padding: const EdgeInsets.all(14),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(children: [
                    Expanded(child: Text('${p.signer.substring(0, 16)}…', style: AmbraText.mono)),
                    if (_selected == p.signer || (d != null && d.signer == p.signer))
                      const Icon(Icons.check_circle, color: AmbraColors.amber2, size: 18),
                  ]),
                  const SizedBox(height: 6),
                  Text(
                    '${formatAtoms(p.weight.toString(), 8)} tSEQ · ${share.pct} with your stake · '
                    '${p.delegators} delegator(s)'
                    '${p.reliability == null ? '' : ' · produces ${p.reliability!.toStringAsFixed(2)} of its share'}',
                    style: AmbraText.sub,
                  ),
                  const SizedBox(height: 4),
                  Text(p.payout, style: AmbraText.sub),
                  if (poolLargeLine(share, current: d?.signer == p.signer) case final large?) ...[
                    const SizedBox(height: 4),
                    Text(large, style: const TextStyle(color: AmbraColors.amber2, fontSize: 12)),
                  ],
                  if (p.pendingBlocks != null) ...[
                    const SizedBox(height: 4),
                    Text('⚠ has announced a payout change binding in ${p.pendingBlocks} blocks',
                        style: const TextStyle(color: AmbraColors.amber2, fontSize: 12)),
                  ],
                  if (!p.eligible) ...[
                    const SizedBox(height: 4),
                    const Text('below the network minimum stake, so it cannot produce yet',
                        style: TextStyle(color: Colors.redAccent, fontSize: 12)),
                  ],
                ]),
              ),
            ),
          ),
    ]);
  }
}


/// STAKING REWARDS — what staking has paid, and the standing instruction to
/// convert it.
///
/// A staker earns the transaction fees of the blocks it produces, in whichever
/// assets the payers chose, so rewards arrive as a tail of small balances in
/// assets nobody chose to hold. This card shows that tail, and offers to sell it
/// for ONE asset the staker picks. Bitcoin is the default and the first entry,
/// but not the only choice: outside staking no asset is privileged.
///
/// Which coins are rewards, and which batches convert, are decided by the kit
/// (see [RewardConvert]) — never here, and never differently from the desktop
/// wallet watching the same keys.
class RewardsCard extends StatefulWidget {
  const RewardsCard({super.key, required this.totals, required this.rows, this.maturity, this.onChanged});

  /// Blocks before a block reward can be spent, from the kit (null until read).
  final int? maturity;

  /// Per-asset totals, from `rewardTotals`.
  final List<Map<String, dynamic>> totals;

  /// What a dry run says would happen, from `RewardConvert.runPass`.
  final List<RewardPassRow> rows;

  final VoidCallback? onChanged;

  @override
  State<RewardsCard> createState() => _RewardsCardState();
}

class _RewardsCardState extends State<RewardsCard> {
  RewardConvert get _rc => RewardConvert.instance;

  @override
  Widget build(BuildContext context) {
    return AmbraCard(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('Staking rewards', style: AmbraText.title),
        const SizedBox(height: 8),
        Text(
          'What staking has paid you, in whatever assets the fees were paid in. Sequentia has no '
          'block subsidy: a block earns its own transaction fees and nothing else. '
          '${widget.maturity == null ? 'Block rewards can be spent once they mature' : 'Block rewards are spendable ${formatAtoms('${widget.maturity}', 0)} blocks after they are earned'}'
          '; a pool payout is spendable at once.',
          style: AmbraText.muted,
        ),
        const SizedBox(height: 12),
        if (widget.totals.isEmpty)
          const Text(
            'No staking rewards yet. A block pays its own fees, so rewards appear once a block '
            'you (or your pool) produced carried some.',
            style: AmbraText.muted,
          )
        else
          ...widget.totals.map((t) {
            final mature = (t['mature'] as BigInt).toString();
            final immature = (t['immature'] as BigInt).toString();
            final maturing = (t['immature'] as BigInt) > BigInt.zero ? ' · $immature maturing' : '';
            return _Kv(t['asset'] as String, '$mature spendable$maturing');
          }),
        const SizedBox(height: 16),
        // Its own Material, so the tile's ink paints above the card's colour.
        Material(
          type: MaterialType.transparency,
          child: SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Convert my staking rewards automatically', style: AmbraText.body),
            value: _rc.enabled,
            onChanged: (v) async {
              setState(() => _rc.enabled = v);
              await _rc.save();
              widget.onChanged?.call();
            },
          ),
        ),
        const Text(
          'Once this is on, the wallet sells without asking again. It never converts more than '
          'staking has paid you, never touches your stake, and never converts what it cannot get '
          'a fair price for — but the selling itself is unattended, which is the point of it.',
          style: AmbraText.muted,
        ),
        if (_rc.enabled) ...[
          const SizedBox(height: 12),
          _Kv('Convert into', _rc.target == RewardConvert.btc ? 'BTC (Bitcoin)' : _rc.target),
          _Kv('Only once worth at least', _rc.minReceive.toString()),
          _Kv('Refuse a price worse than', '${(_rc.maxSlippageBp / 100).toStringAsFixed(2)}%'),
          const SizedBox(height: 12),
          if (widget.rows.isEmpty)
            const Text(
              'Nothing to convert right now. Rewards are gathered per asset until a batch is '
              'worth converting.',
              style: AmbraText.muted,
            )
          else
            // Why it would NOT convert matters as much as why it would:
            // "nothing happened" and "nothing should have happened" look
            // identical otherwise, and the second is far the more common.
            ...widget.rows.map((r) => _Kv(
                  '${r.value} ${r.asset}',
                  r.converts ? 'converting' : r.reason,
                )),
        ],
      ]),
    );
  }
}

/// The question about stakes in no pool (Sequentia #446), in the web wallet's words: join one of
/// the [offered] pools (up to three, each shown with its share and payout as the pool list shows
/// them, the person picking one), take one stake back (now when its lock has passed, else a
/// reminder for when it does), or not now. The pools scroll inside the dialog; the three choices
/// stay pinned under them, always in view. Choosing names the step; the step then asks for its own
/// confirmation, so nothing happens from the question alone. A tap outside it or Back returns
/// null: no answer.
Future<IdleChoice?> askAboutIdleStake(BuildContext context,
    {required List<core.StakeEntry> idle, required List<PoolChoice> offered, required IdleReading reading}) {
  final total = idle.fold(BigInt.zero, (a, s) => a + s.value);
  final ready = idle.where((s) => s.state == 'unbondable').toList();
  final target = ready.isNotEmpty ? ready.first : idle.first;
  final unlocked = ready.isNotEmpty;
  final when = unlocked ? null : takeBackFrom(target, tip: reading.tip, blockSeconds: reading.blockSeconds);
  String? picked;
  Widget head(String t) => Padding(
        padding: const EdgeInsets.only(top: 16, bottom: 4),
        child: Text(t, style: const TextStyle(color: AmbraColors.txt, fontWeight: FontWeight.w700)),
      );
  return showDialog<IdleChoice>(
    context: context,
    builder: (dialogContext) => StatefulBuilder(
      builder: (dialogContext, setLocal) => AlertDialog(
        key: const ValueKey('idleQuestion'),
        backgroundColor: AmbraColors.panel,
        title: const Text(StakeWords.idleTitle, style: AmbraText.title),
        content: SizedBox(
          width: double.maxFinite,
          // The thumb in the dim text colour, so it shows on the dark panel.
          child: ScrollbarTheme(
            data: ScrollbarThemeData(
              thumbColor: const WidgetStatePropertyAll(AmbraColors.dim),
              thickness: const WidgetStatePropertyAll(4),
              radius: const Radius.circular(2),
            ),
            child: Scrollbar(
            key: const ValueKey('idleScrollbar'),
            thumbVisibility: true,
            child: SingleChildScrollView(
              key: const ValueKey('idleScroll'),
              padding: const EdgeInsets.only(right: 10),
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Text(StakeWords.idleBody(formatAtoms(total.toString(), 8)), style: AmbraText.muted),
                head(StakeWords.idleJoinHead),
                if (offered.isEmpty)
                  Text(noPoolOffered(reading.pools), key: const ValueKey('idleNoPool'), style: AmbraText.sub)
                else ...[
                  const Text(StakeWords.idleJoinIntro, style: AmbraText.sub),
                  for (final p in offered)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: InkWell(
                        key: ValueKey('idlePool-${p.signer.substring(0, 8)}'),
                        onTap: () => setLocal(() => picked = p.signer),
                        child: AmbraCard(
                          padding: const EdgeInsets.all(12),
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Row(children: [
                              Expanded(child: Text(StakeWords.poolName(p.signer), style: AmbraText.body)),
                              if (picked == p.signer) const Icon(Icons.check_circle, color: AmbraColors.amber2, size: 18),
                            ]),
                            const SizedBox(height: 4),
                            Text(poolVerdict(reliability: p.reliability, eligible: p.eligible, weight: p.weight),
                                style: const TextStyle(color: AmbraColors.amber2, fontSize: 13, fontWeight: FontWeight.w600)),
                            const SizedBox(height: 2),
                            Text([?poolShare(p.weight, reading.networkWeight), StakeWords.members(p.delegators)].join(' · '),
                                style: AmbraText.sub),
                            const SizedBox(height: 2),
                            Text(p.payoutWords, style: AmbraText.sub),
                          ]),
                        ),
                      ),
                    ),
                  if (picked == null)
                    const Padding(
                      padding: EdgeInsets.only(top: 8),
                      child: Text(StakeWords.idleJoinPick, key: ValueKey('idleJoinPick'), style: AmbraText.sub),
                    ),
                ],
                head(StakeWords.idleTakeBackHead),
                if (idle.length > 1) ...[
                  Text(StakeWords.idleTakeBackWhich(formatAtoms(target.value.toString(), 8)),
                      key: const ValueKey('idleTakeBackWhich'), style: AmbraText.sub),
                  const SizedBox(height: 4),
                ],
                Text(
                    unlocked
                        ? StakeWords.idleTakeBackNow
                        : when == null
                            ? StakeWords.idleTakeBackLaterUndated
                            : StakeWords.idleTakeBackLater(formatDay(when)),
                    key: ValueKey('idleTakeBackWhen-${target.txid.substring(0, 8)}'),
                    style: AmbraText.sub),
              ]),
            ),
          ),
          ),
        ),
        actions: [
          TextButton(
            key: const ValueKey('idleJoin'),
            onPressed: picked == null ? null : () => Navigator.pop(dialogContext, IdleChoice.join(picked!)),
            child: Text(StakeWords.idleJoin,
                style: TextStyle(color: picked == null ? AmbraColors.dim : AmbraColors.amber2, fontWeight: FontWeight.w700)),
          ),
          TextButton(
            key: const ValueKey('idleTakeBack'),
            onPressed: () => Navigator.pop(
                dialogContext, unlocked ? IdleChoice.takeBack(target) : IdleChoice.takeBackLater(target)),
            child: Text(unlocked ? StakeWords.idleTakeBack : StakeWords.idleTakeBackLaterButton,
                style: const TextStyle(color: AmbraColors.amber2, fontWeight: FontWeight.w700)),
          ),
          TextButton(
            key: const ValueKey('idleNotNow'),
            onPressed: () => Navigator.pop(dialogContext, const IdleChoice.notNow()),
            child: const Text(StakeWords.idleNotNow, style: TextStyle(color: AmbraColors.dim, fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    ),
  );
}

/// A day as the wallets write it: "1 Jan 2027".
String formatDay(DateTime d) {
  const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  final l = d.toLocal();
  return '${l.day} ${months[l.month - 1]} ${l.year}';
}

/// The Stake screen's content with every section built at once, scrolled into view or not. A
/// `ListView` builds only what is near the screen, and the question and a due reminder reach the
/// pool and stake sections through their keys: a section not built has no state, so its step would
/// silently not open (seen on a device: Take back and a due reminder did nothing).
Widget stakeScrollBody({Key? key, required List<Widget> children}) => SingleChildScrollView(
      key: key,
      padding: const EdgeInsets.all(20),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
    );

/// A stake's line: where it stands, and, when its owner chose to take it back once it unlocks, that
/// it will be asked; once its lock has passed, that alone ("its lock has passed, and you chose to
/// take it back"), as the web wallet says it.
String stakeLineText(core.StakeEntry s, Iterable<String> flagged, {required bool plain, int? tip}) {
  final reminder = reminderLine(s, flagged);
  if (reminder != null && s.state == 'unbondable') return reminder;
  final status = plain ? plainStakeStatus(s, tip: tip) : stakeStatusText(s, tip: tip);
  return reminder == null ? status : '$status · $reminder';
}

/// What a stake's line adds when its owner chose to take it back once it unlocks: that it will be
/// asked, or that its lock has passed; null otherwise.
String? reminderLine(core.StakeEntry s, Iterable<String> flagged) {
  if (!isFlagged(s, flagged)) return null;
  if (s.state == 'bonded') return StakeWords.reminderSet;
  if (s.state == 'unbondable') return StakeWords.reminderDue;
  return null;
}

/// Whether the question may be asked now from [state]'s screen: mounted, its route in front (no
/// lock screen or other route covering it), [active] (Balance: its tab is the one shown), and the
/// wallet unlocked. Both places that ask use this, so a question never shows above the lock screen.
/// A test's look at each question flow a screen makes (the Stake screen's and Balance's), before
/// it runs. Null outside tests.
void Function(IdleFlow flow)? debugIdleFlowMade;

bool Function() idleCanAskIn(State state, {bool Function()? active, int? expectedGen}) => () =>
    state.mounted &&
    WalletRepository.instance.unlocked &&
    (expectedGen == null || StakeHoldings.instance.generation == expectedGen) &&
    (ModalRoute.of(state.context)?.isCurrent ?? false) &&
    (active?.call() ?? true);

/// What the Stake screen says when a choice made at start-up was not carried out, or null when it
/// was (or the person cancelled its confirmation, which says itself).
String? choiceNotCarriedOut(IdleOutcome o) => switch (o) {
      IdleOutcome.unread => StakeWords.choiceUnread,
      IdleOutcome.inPool => StakeWords.choiceInPool,
      IdleOutcome.stale || IdleOutcome.nothingIdle => StakeWords.choiceStale,
      IdleOutcome.notAsked => StakeWords.choiceLocked,
      _ => null,
    };

/// A notice in its own dialog, with one button: what a refusal or an undone choice says, in full,
/// where a snackbar would cut it short.
/// A notice with OK, and an [action] beside it when given: whether the action was chosen.
Future<bool> showPlainNotice(BuildContext context, String title, String body, {String? action}) async =>
    await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const ValueKey('plainNotice'),
        backgroundColor: AmbraColors.panel,
        title: Text(title, style: AmbraText.title),
        content: SingleChildScrollView(child: Text(body, style: AmbraText.muted)),
        actions: [
          if (action != null)
            GhostButton(key: const ValueKey('noticeAction'), label: action, onPressed: () => Navigator.pop(dialogContext, true)),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text(StakeWords.ok, style: TextStyle(color: AmbraColors.amber2, fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    ) ==
    true;

/// A confirmation with its rows (label, value) under its body, the web wallet's review in
/// Ambra's dialog. Whether the person confirmed.
Future<bool> confirmWithRows(BuildContext context,
    {required String title,
    required String body,
    required List<(String, String)> rows,
    required String action,
    String? after,
    Key? key}) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      key: key,
      backgroundColor: AmbraColors.panel,
      title: Text(title, style: AmbraText.title),
      content: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(body, style: AmbraText.muted),
          for (final (k, v) in rows) ...[
            const SizedBox(height: 10),
            Text(k, style: AmbraText.sub),
            const SizedBox(height: 2),
            Text(v, style: AmbraText.body),
          ],
          if (after != null) ...[
            const SizedBox(height: 10),
            Text(after, key: const ValueKey('confirmAfter'), style: AmbraText.sub),
          ],
        ]),
      ),
      actions: [
        GhostButton(label: 'Cancel', onPressed: () => Navigator.pop(dialogContext, false)),
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, true),
          child: Text(action, style: const TextStyle(color: AmbraColors.amber2, fontWeight: FontWeight.w700)),
        ),
      ],
    ),
  );
  return ok == true;
}
