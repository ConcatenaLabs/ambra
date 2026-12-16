// kept_phrases_screen.dart: the recovery phrases kept on this phone beside the current one (design §5.9):
// the phrase not picked of two, the earlier phrase when another wallet was created or opened, a phrase read
// later from the earlier storage. Reached behind the device credential. Each is shown by its first receiving
// address and when it was set aside; its words are shown on request; it can be opened in place of the
// current wallet (which then becomes a kept phrase), and deleted, one at a time, only after its words have
// been shown here and the person confirms.

import 'package:flutter/material.dart';

import '../data/secret_import/phrase_acts.dart';
import '../data/wallet_repository.dart';
import '../data/wallet_switch.dart';
import '../rust/api.dart' as core;
import '../theme/theme.dart';
import '../widgets/widgets.dart';

class KeptPhrasesScreen extends StatefulWidget {
  const KeptPhrasesScreen({super.key, required this.walletOpen});

  /// A wallet is open: a kept phrase is opened INSTEAD of it. Otherwise (no current phrase) it is opened.
  final bool walletOpen;

  @override
  State<KeptPhrasesScreen> createState() => _KeptPhrasesScreenState();
}

class _KeptPhrasesScreenState extends State<KeptPhrasesScreen> {
  List<KeptPhrase>? _kept;
  final Map<String, String> _address = {};
  final Set<String> _shown = {};
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final k = await PhraseActs.kept();
      if (!mounted) return;
      setState(() => _kept = k);
      for (final p in k) {
        core.receiveAddress(mnemonic: p.phrase).then((a) {
          if (mounted) setState(() => _address[p.name] = a);
        }, onError: (_) {});
      }
    } catch (_) {
      if (mounted) setState(() => _error = 'The kept recovery phrases cannot be read right now. Nothing is deleted.');
    }
  }

  String _when(KeptPhrase k) {
    final at = k.at?.toLocal();
    if (at == null) return 'Kept on this phone';
    String two(int n) => n.toString().padLeft(2, '0');
    return 'Kept since ${at.year}-${two(at.month)}-${two(at.day)} ${two(at.hour)}:${two(at.minute)}';
  }

  Future<void> _show(KeptPhrase k) async {
    setState(() => _shown.add(k.name));
    await showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        backgroundColor: AmbraColors.panel,
        title: const Text('Recovery phrase', style: AmbraText.title),
        // A fixed width: the word grid cannot report an intrinsic width, which a dialog asks of its content.
        content: SizedBox(
          width: double.maxFinite,
          child: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              AmbraCard(child: MnemonicWordGrid(words: k.phrase.split(' '))),
              const SizedBox(height: 12),
              const WarnCallout('Never share these words. Anyone with them controls the funds of this wallet.'),
            ]),
          ),
        ),
        actions: [TextButton(onPressed: () => Navigator.of(c).pop(), child: const Text('Done'))],
      ),
    );
  }

  Future<void> _open(KeptPhrase k) async {
    if (widget.walletOpen) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          backgroundColor: AmbraColors.panel,
          title: const Text('Open this wallet instead?', style: AmbraText.title),
          content: const Text('The wallet open now is kept on this phone, and you can open it again from here.', style: AmbraText.muted),
          actions: [
            GhostButton(label: 'Cancel', onPressed: () => Navigator.of(c).pop(false)),
            TextButton(onPressed: () => Navigator.of(c).pop(true), child: const Text('Open')),
          ],
        ),
      );
      if (ok != true) return;
    }
    setState(() => _busy = true);
    try {
      if (widget.walletOpen) {
        // The one gate first (it refuses while trades are in flight), then the open wallet is forgotten.
        await PhraseActs.gate(PhraseAct.openInstead, target: k.phrase);
        await forgetOpenWallet();
        await PhraseActs.openInstead(k);
      } else {
        await PhraseActs.useKept(k);
      }
      try {
        await forgetOpenWallet();
      } catch (_) {}
      if (!mounted) return;
      Navigator.of(context).popUntil((r) => r.isFirst);
      await WalletRepository.instance.restart();
    } on FundsInFlight catch (f) {
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (c) => AlertDialog(
          backgroundColor: AmbraColors.panel,
          title: const Text('Not while trades are in progress', style: AmbraText.title),
          content: Text(f.sentence, style: AmbraText.muted),
          actions: [TextButton(onPressed: () => Navigator.of(c).pop(), child: const Text('OK'))],
        ),
      );
    } catch (e) {
      debugPrint('[store] opening a kept phrase failed: $e');
      if (mounted) setState(() => _error = PhraseActs.actErrorMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete(KeptPhrase k) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        backgroundColor: AmbraColors.panel,
        title: const Text('Delete this recovery phrase?', style: AmbraText.title),
        content: Text(
          'Ambra stops keeping and offering it. Its wallet can then be restored only from the words you have '
          'written down. (If it came from Ambra\'s earlier storage, a sealed copy of that storage stays inside '
          'Ambra\'s storage on this phone until the app\'s data is cleared.)\n\n${_address[k.name] ?? ''}',
          style: AmbraText.muted,
        ),
        actions: [
          GhostButton(label: 'Cancel', onPressed: () => Navigator.of(c).pop(false)),
          TextButton(
            onPressed: () => Navigator.of(c).pop(true),
            child: const Text('Delete', style: TextStyle(color: AmbraColors.red, fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await PhraseActs.deleteKept(k);
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final kept = _kept;
    return Scaffold(
      appBar: AppBar(title: const Text('Recovery phrases kept on this phone')),
      body: AmbraBackground(
        child: ListView(padding: const EdgeInsets.all(16), children: [
          const Text(
            'Each is another wallet\'s recovery phrase, kept on this phone. A wallet is shown by its first '
            'receiving address.',
            style: AmbraText.muted,
          ),
          const SizedBox(height: 16),
          if (_error != null) ...[Text(_error!, style: const TextStyle(color: AmbraColors.red)), const SizedBox(height: 12)],
          if (_busy) const LinearProgressIndicator(color: AmbraColors.amber),
          if (kept != null && kept.isEmpty) const Text('No other recovery phrase is kept on this phone.', style: AmbraText.muted),
          for (final k in kept ?? const <KeptPhrase>[])
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: AmbraCard(
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Text(_address[k.name] ?? '…', style: AmbraText.mono),
                  const SizedBox(height: 6),
                  Text(_when(k), style: AmbraText.sub),
                  const SizedBox(height: 10),
                  SecondaryButton(label: 'Show its recovery phrase', onPressed: _busy ? null : () => _show(k)),
                  const SizedBox(height: 8),
                  PrimaryButton(label: widget.walletOpen ? 'Open this wallet instead' : 'Open this wallet', onPressed: _busy ? null : () => _open(k)),
                  if (_shown.contains(k.name)) ...[
                    const SizedBox(height: 8),
                    DangerButton(label: 'Delete this phrase', onPressed: _busy ? null : () => _delete(k)),
                  ],
                ]),
              ),
            ),
        ]),
      ),
    );
  }
}
