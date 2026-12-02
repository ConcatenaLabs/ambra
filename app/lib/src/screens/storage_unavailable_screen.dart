import 'dart:io' show exit;

import 'package:flutter/material.dart';

import '../data/secure_store.dart' show SecureSession, SecureState;
import '../data/wallet_repository.dart';
import '../theme/theme.dart';
import '../widgets/widgets.dart';
import 'recover_screen.dart';

/// Shown instead of the welcome screen when this phone holds a wallet (its marker says so) but the
/// secure store cannot read the phrase in this session (the plugin's fallback lasts the engine's life,
/// so only closing the app helps). Where the store opened but refused the phrase, it offers a restore
/// that warns it replaces the wallet. Never a way to create one: a wallet created now would replace
/// the one this phone holds at its next healthy start.
class StorageUnavailableScreen extends StatefulWidget {
  const StorageUnavailableScreen({super.key});

  static const title = "Ambra can't open its secure storage";
  static const body =
      'Your wallet may still be on this phone, but Ambra cannot read it in this session, so it shows '
      'nothing and changes nothing. Close Ambra and open it again; if this keeps happening, restart the '
      'phone.';
  static const setUpAgainLabel = 'Set up again from your recovery phrase';
  static const setUpAgainTitle = 'Set up again from your recovery phrase?';
  static const setUpAgainBody =
      'Ambra has not been able to open its secure storage on this phone for several starts. Setting up '
      'again moves that storage aside, where it stays but is no longer used, and starts a new one. It keeps '
      'the copies of your trades in progress and the rest of what Ambra saved. Then you restore your wallet '
      'from its recovery phrase, and your trades come back with it. Without the recovery phrase, nothing on '
      'this phone can open the old wallet again.';
  static const setUpAgainDone =
      'Done. Close Ambra and open it again, then restore your wallet from its recovery phrase.';
  static const restoreTitle = 'Restore from a recovery phrase?';
  static const restoreBody =
      'Restoring replaces the wallet on this phone. Do it only with this wallet\'s own recovery phrase, or '
      'if the wallet that was here is no longer needed.';

  @override
  State<StorageUnavailableScreen> createState() => _StorageUnavailableScreenState();
}

class _StorageUnavailableScreenState extends State<StorageUnavailableScreen> {
  bool _setUp = false;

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
    await WalletRepository.instance.setUpAgain();
    if (mounted) setState(() => _setUp = true);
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
    return Scaffold(
      body: AmbraBackground(
        child: SafeArea(
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Expanded(
              child: ListView(padding: const EdgeInsets.all(24), children: [
                const SizedBox(height: 40),
                const Text(StorageUnavailableScreen.title, key: ValueKey('storageUnavailable'), style: AmbraText.title),
                const SizedBox(height: 14),
                Text(_setUp ? StorageUnavailableScreen.setUpAgainDone : StorageUnavailableScreen.body,
                    key: const ValueKey('storageBody'), style: AmbraText.muted),
              ]),
            ),
            // The app has to start afresh for the plugin to open the new storage.
            if (_setUp)
              BottomActionBar(children: [
                PrimaryButton(label: 'Close Ambra', icon: Icons.close, onPressed: () => exit(0)),
              ])
            else if (WalletRepository.instance.canSetUpAgain)
              BottomActionBar(children: [
                SecondaryButton(
                  key: const ValueKey('storageSetUpAgain'),
                  label: StorageUnavailableScreen.setUpAgainLabel,
                  icon: Icons.restart_alt,
                  onPressed: _setUpAgain,
                ),
              ]),
            // A restore can be written only where the store opened and refused the phrase itself; where
            // it did not open, nothing can be written, so no button is offered that cannot work.
            if (!_setUp && SecureSession.state == SecureState.refused)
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
