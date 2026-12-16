// storage_screen.dart: what the person sees when the store's start does not simply open a wallet (design
// §6, rows 4, 8, 9, 10 and 12). Every screen has a way forward, and none offers to create a wallet without
// first saying a phrase may still be kept on this phone.


import 'package:ambra_secret_store/ambra_secret_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/secret_import/phrase_acts.dart';
import '../data/secret_import/phrase_check.dart';
import '../data/secret_import/secret_start.dart';
import '../data/secret_import/start_rows.dart';
import '../data/secret_import/value_rule.dart';
import '../data/wallet_repository.dart';
import '../data/wallet_switch.dart';
import '../rust/api.dart' as core;
import '../theme/theme.dart';
import '../widgets/widgets.dart';
import 'kept_phrases_screen.dart';
import 'onboarding.dart';
import 'recover_screen.dart';

class StorageScreen extends StatefulWidget {
  const StorageScreen({super.key, required this.outcome});
  final StartOutcome outcome;

  @override
  State<StorageScreen> createState() => _StorageScreenState();
}

class _StorageScreenState extends State<StorageScreen> {
  bool _busy = false;
  String? _note;

  WalletRepository get _repo => WalletRepository.instance;
  StartRow get _row => widget.outcome.row;
  StartFacts get _facts => widget.outcome.facts;

  Future<void> _run(Future<void> Function() body) async {
    setState(() {
      _busy = true;
      _note = null;
    });
    try {
      await body();
    } on FundsInFlight catch (f) {
      if (mounted) setState(() => _note = f.sentence);
    } catch (e) {
      debugPrint('[store] an act on the storage screen failed: $e');
      if (mounted) setState(() => _note = PhraseActs.actErrorMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// A damaged phrase is renamed aside (kept, never deleted) before another phrase is written over its name.
  Future<void> _setDamagedAside() async {
    if (_facts.phrase == PhraseState.damaged && (await StoreRead.of(StoreNames.phrase)).state != ReadState.absent) {
      await SecretStore.setValueAside(StoreNames.phrase);
    }
  }

  Future<void> _restore() => _run(() async {
        // Row 4: the earlier storage's files are first kept whole in a new store (as Continue without it
        // does), so restoring loses nothing they hold.
        if (_row.number == 4) {
          final o = await SecretStart.runSafely(continueWithout: true);
          if (o.row.number == 4 || o.row.number == 8) {
            if (mounted) setState(() => _note = 'Ambra could not set up its storage on this phone yet, so there is nowhere to keep a phrase. Try again.');
            return;
          }
        }
        await _setDamagedAside();
        if (mounted) await Navigator.of(context).push(MaterialPageRoute(builder: (_) => const RecoverScreen()));
      });

  Future<void> _createBehindWarning() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Create a new wallet?'),
        content: Text(_row.number == 10
            ? 'The wallet that was on this phone is no longer in its storage. A new wallet has a new recovery phrase.'
            : 'An earlier recovery phrase may still remain on this phone, untouched. A new wallet has a new '
                'recovery phrase; restore an earlier wallet any time with its own phrase.'),
        actions: [
          TextButton(onPressed: () => Navigator.of(c).pop(false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.of(c).pop(true), child: const Text('Create')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await _run(() async {
      await _setDamagedAside();
      if (mounted) await Navigator.of(context).push(MaterialPageRoute(builder: (_) => const CreateScreen()));
    });
  }

  /// The phrases kept on this phone, behind the device credential: one of them opened as the wallet.
  Future<void> _useKept() => _run(() async {
        if (!await _repo.authenticate(reason: 'Show the recovery phrases kept on this phone')) return;
        await _setDamagedAside();
        if (mounted) await Navigator.of(context).push(MaterialPageRoute(builder: (_) => const KeptPhrasesScreen(walletOpen: false)));
      });

  /// Shows a phrase from the earlier storage, read the import's own way, behind the device credential.
  Future<void> _showOldPhrase() => _run(() async {
        if (!await _repo.authenticate(reason: 'Show your recovery phrase')) return;
        // The earlier files on the phone, else the copies of them the store keeps.
        Map<String, Object?> read;
        try {
          read = await SecretStore.readPluginFiles();
          if (read['present'] != true) throw StateError('no files');
        } catch (_) {
          read = await SecretStore.readPluginFiles(fromStore: true);
        }
        final rawValues = read['values'];
        final phrases = <String>{
          for (final v in (rawValues is List ? rawValues : const []))
            if (v is Map && v['name'] == StoreNames.phrase && v['value'] is String && isValidPhrase(v['value'] as String))
              v['value'] as String,
        };
        if (!mounted) return;
        await showDialog<void>(
          context: context,
          builder: (c) => AlertDialog(
            title: const Text('Your recovery phrase'),
            content: SelectableText(phrases.isEmpty ? 'No recovery phrase could be read from the earlier storage.' : phrases.join('\n\n')),
            actions: [TextButton(onPressed: () => Navigator.of(c).pop(), child: const Text('Done'))],
          ),
        );
      });

  Future<void> _setUpAgain() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Set up again?'),
        content: const Text('Ambra keeps its unreadable storage aside, untouched, and starts a new one. You will '
            'restore your wallet from its recovery phrase.'),
        actions: [
          TextButton(onPressed: () => Navigator.of(c).pop(false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.of(c).pop(true), child: const Text('Set up again')),
        ],
      ),
    );
    if (ok != true) return;
    await _run(() async {
      await PhraseActs.gate(PhraseAct.setUpAgain);
      await SecretStore.setStoreAside();
      try {
        await forgetOpenWallet();
      } catch (_) {}
      await _repo.restart();
    });
  }

  List<Widget> _buttons() {
    final a = _row.acts;
    return [
      if (a.contains(Act.restore)) PrimaryButton(label: 'Restore from my recovery phrase', onPressed: _busy ? null : _restore),
      if (a.contains(Act.useKeptPhrase)) SecondaryButton(label: 'Use a phrase kept on this phone', onPressed: _busy ? null : _useKept),
      if (a.contains(Act.tryAgain) || a.contains(Act.retryUnread))
        SecondaryButton(label: 'Try again', onPressed: _busy ? null : () => _run(() => _repo.restart())),
      if (a.contains(Act.showPhraseFromOldStorage)) SecondaryButton(label: 'Show my recovery phrase', onPressed: _busy ? null : _showOldPhrase),
      if (a.contains(Act.continueWithout))
        SecondaryButton(label: 'Continue without it', onPressed: _busy ? null : () => _run(() => _repo.restart(continueWithout: true))),
      if (a.contains(Act.restart)) PrimaryButton(label: 'Restart Ambra', onPressed: () => SystemNavigator.pop()),
      if (a.contains(Act.setUpAgain)) SecondaryButton(label: 'Set up again', onPressed: _busy ? null : _setUpAgain),
      if (a.contains(Act.createBehindWarning)) SecondaryButton(label: 'Create a new wallet', onPressed: _busy ? null : _createBehindWarning),
    ];
  }

  String get _sentence => switch (_row.number) {
        4 when widget.outcome.newStoreFailed => 'Ambra read its earlier storage but could not set up its new '
            'storage on this phone. Nothing is lost: the earlier storage stays as it is. Try again, or restore your '
            'wallet from its recovery phrase.',
        4 => 'Ambra could not read its earlier storage. Whatever it holds stays on this phone: try again, or '
            'restore your wallet from its recovery phrase.',
        8 when _row.acts.contains(Act.tryAgain) => 'Ambra could not finish opening your wallet on this phone. '
            'Your storage is intact: try again, or restart Ambra.',
        8 when _row.acts.contains(Act.setUpAgain) => 'Ambra still cannot open its storage on this phone. '
            'Set up again keeps that unreadable storage aside, untouched, and starts a new one; you then restore '
            'your wallet from the recovery phrase you wrote down.',
        8 => 'Ambra cannot open its storage on this phone. Restart Ambra. If it still cannot open after you '
            'restart your phone, Set up again appears here. If this phone received Ambra from another phone, '
            'its storage cannot be read here: restart the phone, then Set up again.',
        9 => 'A recovery phrase may still be kept on this phone.',
        10 => 'The wallet that was on this phone is no longer in its storage.',
        _ => 'Ambra needs you to choose how to go on.',
      };

  @override
  Widget build(BuildContext context) {
    if (_row.number == 12) return _PickScreen(choices: widget.outcome.choices);
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: AmbraBackground(
        child: SafeArea(
          child: Column(children: [
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const SizedBox(height: 28),
                  const BrandMark(size: 48),
                  const SizedBox(height: 22),
                  Text(_sentence, style: AmbraText.title),
                  if (_note != null) ...[const SizedBox(height: 12), Text(_note!, style: const TextStyle(color: AmbraColors.red))],
                  if (_busy) ...[const SizedBox(height: 16), const LinearProgressIndicator(color: AmbraColors.amber)],
                ]),
              ),
            ),
            BottomActionBar(children: [
              for (final (i, b) in _buttons().indexed) ...[if (i > 0) const SizedBox(height: 12), b],
            ]),
          ]),
        ),
      ),
    );
  }
}

/// Row 12: two phrases were found; nothing opens until the person picks. Each is shown by its first
/// receiving address; the one the released app would have opened is marked as used last on this phone.
class _PickScreen extends StatefulWidget {
  const _PickScreen({required this.choices});
  final List<PhraseChoice> choices;

  @override
  State<_PickScreen> createState() => _PickScreenState();
}

class _PickScreenState extends State<_PickScreen> {
  final Map<String, String> _address = {};
  bool _busy = false;
  String? _error;

  /// Trades with funds in flight: only the wallet used last opens (null while being read).
  List<String>? _inFlight;

  @override
  void initState() {
    super.initState();
    PhraseActs.inFlight().then((f) {
      if (mounted) setState(() => _inFlight = f);
    }, onError: (_) {
      if (mounted) setState(() => _inFlight = const ['Trades that could not be read']);
    });
    for (final c in widget.choices) {
      Future.sync(() => core.receiveAddress(mnemonic: c.phrase)).then((a) {
        if (mounted) setState(() => _address[c.phrase] = a);
      }, onError: (_) {});
    }
  }

  Future<void> _pick(PhraseChoice chosen) async {
    setState(() => _busy = true);
    try {
      // One commit: the chosen phrase current, every other kept on this phone, the choices gone.
      await PhraseActs.pick(chosen, widget.choices);
      try {
        await forgetOpenWallet();
      } catch (_) {}
      await WalletRepository.instance.restart();
    } on FundsInFlight catch (f) {
      if (mounted) setState(() => _inFlight = f.records);
    } catch (e) {
      if (mounted) setState(() => _error = PhraseActs.actErrorMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: Colors.transparent,
        body: AmbraBackground(
          child: SafeArea(
            // Scrollable: at the largest font the second wallet's card is below the screen.
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                const SizedBox(height: 28),
                const Text('Two wallets were found on this phone.', style: AmbraText.title),
                const SizedBox(height: 8),
                Text(
                  (_inFlight ?? const []).isEmpty
                      ? 'Choose the one to open. The other stays kept on this phone, and you can open it later. '
                          'Trades in progress continue with the wallet that is open.'
                      : 'Trades in progress continue with the wallet used last, so that one opens now. The other '
                          'stays kept on this phone: you can open it once they are finished.',
                  style: AmbraText.muted,
                ),
                if (_error != null) ...[const SizedBox(height: 8), Text(_error!, style: const TextStyle(color: AmbraColors.red))],
                const SizedBox(height: 20),
                for (final c in widget.choices)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: AmbraCard(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(_address[c.phrase] ?? '…', style: AmbraText.mono),
                        const SizedBox(height: 6),
                        Text(c.usedLast ? 'Used last on this phone' : 'Not used last', style: AmbraText.muted),
                        const SizedBox(height: 10),
                        if (_inFlight == null)
                          const SizedBox.shrink()
                        else if (c.usedLast || _inFlight!.isEmpty)
                          PrimaryButton(label: 'Open this wallet', onPressed: _busy ? null : () => _pick(c))
                        else
                          const Text('Kept on this phone', style: AmbraText.sub),
                      ]),
                    ),
                  ),
              ]),
            ),
          ),
        ),
      );
}
