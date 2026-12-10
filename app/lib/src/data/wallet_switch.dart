// wallet_switch.dart: what is forgotten before the open wallet's phrase goes or is exchanged for another, so
// the next wallet shows and spends only its own: the leaf wallet and the Bitcoin ark wallet of this phrase
// close, and what was read of them is forgotten. Nothing stored is deleted here.

import 'ark_btc_service.dart';
import 'leaf_service.dart';
import 'payment_name_service.dart';
import 'stakes.dart';
import 'wallet_cache.dart';

Future<void> forgetOpenWallet() async {
  await LeafService.instance.forget();
  ArkBtcService.instance.stop();
  PaymentNameService.instance.stop();
  await WalletCache.clear();
  StakeHoldings.instance.clear();
  await LeafService.forgetCare();
}
