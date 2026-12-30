/// The words of the UTXO view and of consolidating, and what the view reads. The web wallet has the
/// same in `utxos.js`: keep the words equal in both.
library;

import '../rust/api.dart' as api;
import '../rust/api/utxos.dart' as core;
import 'ark_btc_service.dart';
import 'config.dart';
import 'paylock_service.dart';
import 'wallet_repository.dart';

class UtxoWords {
  UtxoWords._();
  static const card = 'Your UTXOs';
  static const cardText =
      'Your balance is made of separate pieces, called UTXOs: one for each payment you received, and one for the change of each payment you made. See them all, with their addresses, and join your BTC ones into one.';
  static const open = 'Show my UTXOs';
  static const title = 'Your UTXOs';
  static const why =
      'A UTXO is a piece of your balance: each payment you receive adds one, and so does the change of each payment you make. The more of them a payment uses, the higher its network fee, and a BTC swap on the chain can use at most 7. Consolidating joins them into one: your wallet sends them to itself in one transaction.';
  static const notRead = 'Your Bitcoin UTXOs could not be read just now. Check your connection and try again in a minute.';
  static const none = 'None on the chain.';
  static String count(int n) => '$n ${n == 1 ? 'UTXO' : 'UTXOs'}';
  static String receiving(int i) => 'Receiving address ${i + 1}';
  static String change(int i) => 'Change address ${i + 1}';
  static const own = 'Your address';
  static const blinded = 'Blinded address';
  static const waiting = 'waiting for confirmation';
  static String inArk(String amount) => 'You also hold $amount BTC in the Ark, as VTXOs. They are not listed here and need no consolidating.';
  static const button = 'Consolidate UTXOs';
  static const one = 'Nothing to consolidate: you need at least two confirmed UTXOs.';
  static const small = 'Nothing to consolidate: these UTXOs are worth less than the network fee to join them.';
  static const swap = 'A swap is about to pay with your BTC. You can consolidate once its payment is sent.';
  static String review(int n) => 'Consolidate $n UTXOs into one';
  static const joined = 'You consolidate';
  static const to = 'To a new address of yours';
  static const fee = 'Network fee';
  static const after = 'You will have';
  static String afterOne(String amount) => '$amount BTC in one UTXO';
  static const stays = 'The BTC stays in your wallet: only the network fee is paid. You can use it after one Bitcoin confirmation, usually about ten minutes.';
  static const linked = 'On the public Bitcoin chain, these addresses will be seen to belong to the same wallet.';
  static const leftOut = 'Left out';
  static String left(int waiting, int small, int more) => [
        if (waiting > 0) '${count(waiting)} still waiting for confirmation',
        if (small > 0) '${count(small)} worth less than the network fee to spend',
        if (more > 0) '${count(more)} over the most one transaction joins: consolidate again afterwards',
      ].join('; ');
  static const failed = 'Not sent: ';
  static const auth = 'Authentication failed or cancelled. Nothing was sent.';
  static String sent(int n) => 'Sent. Your $n UTXOs become one with the next Bitcoin confirmation.';
}

/// What the view reads and does; a test gives its own.
class UtxoSource {
  const UtxoSource();

  Future<String> _mnemonic() async => await WalletRepository.instance.readMnemonic() ?? (throw StateError('wallet unavailable'));

  Future<List<core.WalletUtxo>> btc() async => core.utxosBtc(mnemonic: await _mnemonic(), t4Api: Backend.testnet4);
  Future<List<core.WalletUtxo>> sequentia() async => core.utxosSequentia(mnemonic: await _mnemonic(), esploraUrl: Backend.esplora);
  BigInt arkSats() => ArkBtcService.instance.held;

  /// A payment-lock purchase is confirmed and its payment not sent: consolidating would spend what it pays with.
  bool swapPaying() => PayLockService.instance.aboutToPay;

  /// 0: the kit's own rate, as for a payment with none chosen.
  Future<core.Consolidation> plan() async => core.utxosConsolidate(mnemonic: await _mnemonic(), t4Api: Backend.testnet4, feeRate: 0);
  Future<bool> authorize() => WalletRepository.instance.requirePaymentAuth();
  Future<String> send(String hex) => api.btcBroadcast(t4Api: Backend.testnet4, txHex: hex);
}
