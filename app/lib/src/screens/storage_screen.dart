// storage_screen.dart: what the person sees when the store's start does not simply open a wallet (design
// §6, rows 4, 8, 9, 10 and 12). Every screen has a way forward, and none offers to create a wallet without
// first saying a phrase may still be kept on this phone.

import 'dart:convert';

import 'package:ambra_secret_store/ambra_secret_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/secret_import/phrase_check.dart';
import '../data/secret_import/secret_start.dart';
import '../data/secret_import/start_rows.dart';
import '../data/secret_import/value_rule.dart';
import '../data/wallet_repository.dart';
import '../rust/api.dart' as core;
import '../theme/theme.dart';
import '../widgets/widgets.dart';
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
    } catch (e) {
      if (mounted) setState(() => _note = 'That did not work: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// A damaged phrase is renamed aside (kept, never deleted) before another phrase is written over its name.
  Future<void> _setDamagedAside() async {
    if (_facts.phrase == PhraseState.damaged) await SecretStore.setValueAside(StoreNames.phrase);
  }

  Future<void> _restore() => _run(() async {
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
            : 'Your earlier wallet\'s phrase stays kept on this phone. A new wallet has a new recovery phrase; '
                'restore the earlier one any time with its own phrase.'),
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

  /// A phrase kept beside, used as the wallet's phrase (it stays kept as well).
  Future<void> _useKept() => _run(() async {
        final names = await SecretStore.names();
        for (final n in names.where((n) => n.startsWith(ImportNames.keptPhrasePrefix))) {
          final raw = await SecretStore.read(n);
          final phrase = raw == null ? null : '${(jsonDecode(raw) as Map)['value']}';
          if (phrase != null && isValidPhrase(phrase)) {
            await _setDamagedAside();
            await _repo.persistNewWallet(phrase);
            return;
          }
        }
        throw StateError('no kept phrase reads');
      });

  /// Shows a phrase from the earlier storage, read the import's own way, behind the device credential.
  Future<void> _showOldPhrase() => _run(() async {
        if (!await _repo.authenticate(reason: 'Show your recovery phrase')) return;
        final read = await SecretStore.readPluginFiles();
        final phrases = <String>{
          for (final v in (read['values'] as List? ?? const []))
            if ((v as Map)['name'] == StoreNames.phrase && isValidPhrase('${v['value']}')) '${v['value']}',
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
      await SecretStore.setStoreAside();
      await _repo.restart();
    });
  }

  List<Widget> _buttons() {
    final a = _row.acts;
    return [
      if (a.contains(Act.restore)) PrimaryButton(label: 'Restore from my recovery phrase', onPressed: _busy ? null : _restore),
      if (a.contains(Act.useKeptPhrase)) SecondaryButton(label: 'Use the kept phrase', onPressed: _busy ? null : _useKept),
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
        4 => 'Ambra could not read its storage. Your wallet is still on this phone.',
        8 => 'Ambra cannot open its storage on this phone. If this phone received Ambra from another phone, '
            'its storage cannot be read here: restore your wallet from its recovery phrase.',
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
              child: Padding(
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

  @override
  void initState() {
    super.initState();
    for (final c in widget.choices) {
      core.receiveAddress(mnemonic: c.phrase).then((a) {
        if (mounted) setState(() => _address[c.phrase] = a);
      }, onError: (_) {});
    }
  }

  Future<void> _pick(PhraseChoice chosen) async {
    setState(() => _busy = true);
    try {
      // The chosen phrase is written; every other one is kept beside, for good; then the choices go.
      var n = 1;
      for (final c in widget.choices.where((c) => c.phrase != chosen.phrase)) {
        await SecretStore.write('${ImportNames.keptPhrasePrefix}${n++}', jsonEncode({'store': StoreNames.phrase, 'value': c.phrase, 'from': c.from.name}));
      }
      await WalletRepository.instance.persistNewWallet(chosen.phrase);
      for (final name in (await SecretStore.names()).where((x) => x.startsWith(ImportNames.choicePrefix))) {
        await SecretStore.delete(name);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: Colors.transparent,
        body: AmbraBackground(
          child: SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                const SizedBox(height: 28),
                const Text('Two wallets were found on this phone.', style: AmbraText.title),
                const SizedBox(height: 8),
                const Text('Choose the one to open. The other stays kept on this phone.', style: AmbraText.muted),
                const SizedBox(height: 20),
                for (final c in widget.choices)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: AmbraCard(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(_address[c.phrase] ?? '…', style: AmbraText.mono),
                        if (c.usedLast) ...[const SizedBox(height: 6), const Text('Used last on this phone', style: AmbraText.muted)],
                        const SizedBox(height: 10),
                        PrimaryButton(label: 'Open this wallet', onPressed: _busy ? null : () => _pick(c)),
                      ]),
                    ),
                  ),
              ]),
            ),
          ),
        ),
      );
}
