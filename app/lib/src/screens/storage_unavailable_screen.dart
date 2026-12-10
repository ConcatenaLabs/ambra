import 'package:flutter/material.dart';

import '../data/wallet_repository.dart';
import '../theme/theme.dart';
import '../widgets/widgets.dart';
import 'recover_screen.dart';

/// Shown instead of the welcome screen when this phone may hold a wallet that this session cannot use:
/// nothing read proves the encrypted store open (a value read back under a key with no entry in the
/// plugin's plain store), or it did and the phrase in it is refused. The plugin's fallback lasts the
/// engine's life, so closing the app can help. Only where the store is proven open and the phrase alone
/// is refused does it offer a restore, which warns it replaces the wallet, and then Set up again is
/// never offered. Without that proof it offers no restore: the way out is closing the app, then Set up
/// again. Never a way to create one: a wallet created now could replace the one this phone holds.
/// Every sentence here is true in every start state that shows it.
class StorageUnavailableScreen extends StatefulWidget {
  const StorageUnavailableScreen({super.key});

  static const title = "Ambra can't use its secure storage";
  static const body =
      'Your wallet may still be on this phone, but in this session Ambra cannot confirm that its secure '
      'storage opened, so it shows nothing and changes nothing. Close Ambra and open it again.';
  static const setUpAgainLabel = 'Set up again from your recovery phrase';
  static const setUpAgainTitle = 'Set up again from your recovery phrase?';
  static const setUpAgainBody =
      'Ambra cannot use its secure storage on this phone, even after the phone restarted. Setting up again '
      'moves that storage aside, where it is kept but no longer used, and closes Ambra. Nothing in it is '
      'deleted. Open Ambra again and restore your wallet from its recovery phrase. The trades listed '
      'afterwards are copies Ambra kept: each can be resumed if it belongs to the wallet you restore. A '
      'cross-chain swap in progress and a move into Lightning in progress have no copy and do not come back. '
      'Without the recovery phrase, Ambra cannot open the old wallet again.';
  static const restartFirst = 'If this keeps happening, restart the phone, then open Ambra again.';
  // Where no file of the plugin's is there: no Set up again is offered, as it would have nothing to move.
  static const cannotCheck =
      'Ambra cannot check its storage on this start. Restart the phone and open Ambra again. If this '
      'continues, restore your wallet from its recovery phrase in Ambra on another phone.';
  static const stillAfterRestart =
      'Nothing has changed after the phone restarted. You can set Ambra up again from your recovery phrase.';
  // Where the store opened and only the phrase cannot be read.
  static const phraseTitle = "Ambra can't read your recovery phrase";
  static const phraseBody =
      'Ambra\'s storage on this phone opened, but the recovery phrase saved in it cannot be read in this '
      'session, so Ambra shows nothing and changes nothing. Close Ambra and open it again.';
  static const phraseNext =
      'If opening Ambra again does not help, restore your wallet from its recovery phrase. Every trade '
      'saved on this phone is kept. Those Ambra can tell belong to the wallet you restore carry on; the '
      'rest are listed on the Swap tab, to resume once their own wallet is restored, or to keep if Ambra '
      'cannot tell whose they are.';
  static const restoreTitle = 'Restore from a recovery phrase?';
  static const restoreBody =
      'Restoring replaces the wallet on this phone. Do it only with this wallet\'s own recovery phrase, or '
      'if the wallet that was here is no longer needed.';

  @override
  State<StorageUnavailableScreen> createState() => _StorageUnavailableScreenState();
}

class _StorageUnavailableScreenState extends State<StorageUnavailableScreen> {

  Future<void> _setUpAgain() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: AmbraColors.panel,
        title: const Text(StorageUnavailableScreen.setUpAgainTitle, style: AmbraText.title),
        content: const Text(StorageUnavailableScreen.setUpAgainBody, style: AmbraText.muted),
        actions: [
          GhostButton(label: 'Cancel', onPressed: () => Navigator.pop(context, false)),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Set up again', style: TextStyle(color: AmbraColors.amber2, fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await WalletRepository.instance.setUpAgain(); // closes Ambra
  }

  Future<void> _restore() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: AmbraColors.panel,
        title: const Text(StorageUnavailableScreen.restoreTitle, style: AmbraText.title),
        content: const Text(StorageUnavailableScreen.restoreBody, style: AmbraText.muted),
        actions: [
          GhostButton(label: 'Cancel', onPressed: () => Navigator.pop(context, false)),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Restore', style: TextStyle(color: AmbraColors.amber2, fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );
    if (ok == true && mounted) {
      await Navigator.of(context).push(MaterialPageRoute(builder: (_) => const RecoverScreen()));
    }
  }

  @override
  Widget build(BuildContext context) {
    final phraseOnly = WalletRepository.instance.phraseUnreadable;
    return Scaffold(
      body: AmbraBackground(
        child: SafeArea(
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Expanded(
              child: ListView(padding: const EdgeInsets.all(24), children: [
                const SizedBox(height: 40),
                Text(phraseOnly ? StorageUnavailableScreen.phraseTitle : StorageUnavailableScreen.title,
                    key: const ValueKey('storageUnavailable'), style: AmbraText.title),
                const SizedBox(height: 14),
                Text(
                    phraseOnly
                        ? StorageUnavailableScreen.phraseBody
                        : WalletRepository.instance.phraseNotSaved
                            ? kPhraseNotSavedMessage
                            : StorageUnavailableScreen.body,
                    key: const ValueKey('storageBody'), style: AmbraText.muted),
                const SizedBox(height: 10),
                Text(
                    phraseOnly
                        ? StorageUnavailableScreen.phraseNext
                        : WalletRepository.instance.storageUnchecked
                            ? StorageUnavailableScreen.cannotCheck
                            : WalletRepository.instance.canSetUpAgain
                                ? StorageUnavailableScreen.stillAfterRestart
                                : StorageUnavailableScreen.restartFirst,
                    key: const ValueKey('storageNext'),
                    style: AmbraText.muted),
              ]),
            ),
            if (WalletRepository.instance.canSetUpAgain)
              BottomActionBar(children: [
                SecondaryButton(
                  key: const ValueKey('storageSetUpAgain'),
                  label: StorageUnavailableScreen.setUpAgainLabel,
                  icon: Icons.restart_alt,
                  onPressed: _setUpAgain,
                ),
              ]),
            // A restore can be written only where the store is proven open and refused the phrase itself;
            // elsewhere nothing can be written, so no button is offered that cannot work.
            if (phraseOnly)
              BottomActionBar(children: [
                SecondaryButton(
                  key: const ValueKey('storageRestore'),
                  label: 'Restore from recovery phrase',
                  icon: Icons.key,
                  onPressed: _restore,
                ),
              ]),
          ]),
        ),
      ),
    );
  }
}
