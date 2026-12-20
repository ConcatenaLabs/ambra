/// A payment another screen asks the Send tab to review: the way out of a staking wait, which sends
/// all of the wallet's tSEQ to its own address in the clear. The Send tab fills it as Max does and
/// opens its ordinary review, in either mode; nothing is sent before that review is confirmed.
library;

import 'package:flutter/foundation.dart';

class SendRequest extends ChangeNotifier {
  SendRequest._();
  static final instance = SendRequest._();

  /// The address to send all of the wallet's tSEQ to, waiting for the Send tab.
  String? _allToSelf;

  /// Ask for the review of all of the wallet's tSEQ sent to [ownAddress] (the wallet's own, in the
  /// clear). The shell shows the Send tab, which takes the request.
  void sendAllToSelf(String ownAddress) {
    _allToSelf = ownAddress;
    notifyListeners();
  }

  bool get pending => _allToSelf != null;

  /// The request, taken once.
  String? take() {
    final a = _allToSelf;
    _allToSelf = null;
    return a;
  }
}
