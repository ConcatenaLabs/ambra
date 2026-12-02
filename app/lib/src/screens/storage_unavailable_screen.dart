import 'package:flutter/material.dart';

import '../data/wallet_repository.dart';
import '../theme/theme.dart';
import '../widgets/widgets.dart';
import 'recover_screen.dart';

/// Shown instead of the welcome screen when this phone holds a wallet (its marker says so) but the
/// secure store cannot read the phrase now. It offers Retry and a restore from the recovery phrase,
/// and no way to create a wallet: one created now would replace the one this phone holds at its next
/// healthy start.
class StorageUnavailableScreen extends StatefulWidget {
  const StorageUnavailableScreen({super.key});

  static const title = "Ambra can't open its secure storage";
  static const body =
      'Your wallet is still on this phone, but Ambra cannot read it right now, so it shows nothing and '
      'changes nothing. Try again; if this keeps happening, restart the phone. You can also restore '
      'the wallet from its recovery phrase.';

  @override
  State<StorageUnavailableScreen> createState() => _StorageUnavailableScreenState();
}

class _StorageUnavailableScreenState extends State<StorageUnavailableScreen> {
  bool _busy = false;

  Future<void> _retry() async {
    setState(() => _busy = true);
    await WalletRepository.instance.load();
    if (mounted) setState(() => _busy = false);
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
                const Text(StorageUnavailableScreen.body, style: AmbraText.muted),
              ]),
            ),
            BottomActionBar(children: [
              PrimaryButton(
                key: const ValueKey('storageRetry'),
                label: 'Try again',
                icon: Icons.refresh,
                busy: _busy,
                onPressed: _busy ? null : _retry,
              ),
              const SizedBox(height: 10),
              SecondaryButton(
                label: 'Restore from recovery phrase',
                icon: Icons.key,
                onPressed: _busy
                    ? null
                    : () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const RecoverScreen())),
              ),
            ]),
          ]),
        ),
      ),
    );
  }
}
