// wallet_switch.dart: what is forgotten when the open wallet's phrase goes or is exchanged for another, so
// the next wallet shows and spends only its own: the leaf wallet and the Bitcoin ark wallet of this phrase
// close, and what was read of them is forgotten. Each cleanup step is isolated so a failure in one cannot
// leave stale stake holdings or cached balances behind. Nothing stored is deleted here.

import 'ark_btc_service.dart';
import 'leaf_service.dart';
import 'payment_name_service.dart';
import 'stakes.dart';
import 'wallet_cache.dart';

Future<void> forgetOpenWallet() async {
  StakeHoldings.instance.clear();
  try {
    await LeafService.instance.forget();
  } catch (_) {}
  try {
    ArkBtcService.instance.stop();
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
}
