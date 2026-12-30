// wallet_switch.dart: what is forgotten when the open wallet's phrase goes or is exchanged for another, so
// the next wallet shows and spends only its own: the leaf wallet and the Bitcoin ark wallet of this phrase
// close, and what was read of them is forgotten. Each cleanup step is isolated so a failure in one cannot
// leave stale stake holdings or cached balances behind. No record is deleted here; only the file copies of
// the cross-chain swap and of the Lightning moves that belong to another phrase than the open one go (a copy
// of the open phrase stays, and so does every copy while the open phrase cannot be read: a restore after a
// lost keystore looks for it).

import 'ark_btc_service.dart';
import 'btc_state.dart';
import 'leaf_service.dart';
import 'lightning_service.dart';
import 'openamp_service.dart';
import 'paylock_service.dart';
import 'payment_name_service.dart';
import 'record_mirror.dart';
import 'stakes.dart';
import 'wallet_cache.dart';

/// Invalidates work begun before a phrase is replaced or forgotten.
int walletGeneration = 0;

Future<void> forgetOpenWallet() async {
  walletGeneration++;
  BtcState.instance.reset();
  // Synchronously bump LightningService's generation before any await so in-flight
  // node/signer setups for the departing wallet abort immediately.
  final lnStop = LightningService.instance.stop();
  OpenAmpService.instance.forget();
  PayLockService.instance.stop();
  StakeHoldings.instance.clear();
  try {
    await LeafService.instance.forget();
  } catch (_) {}
  try {
    ArkBtcService.instance.stop();
  } catch (_) {}
  try {
    await lnStop;
  } catch (_) {}
  try {
    PaymentNameService.instance.stop();
  } catch (_) {}
  try {
    await WalletCache.clear();
  } catch (_) {}
  try {
    await LeafService.forgetCare();
  } catch (_) {}
  try {
    await RecordMirror.dropForeign();
  } catch (_) {}
}
