// Runs around every test file in this folder: before each test, the test wallet is the open wallet
// (`support/test_wallet.dart`), so every record a test writes carries an owner, as on a phone.
import 'dart:async';

import 'package:ambra/src/data/secure_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/test_wallet.dart';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  setUp(() => SecureSession.walletFp = kTestWalletFp);
  await testMain();
}
