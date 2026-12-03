// The wallet every test runs with unless it says otherwise (`flutter_test_config.dart` opens it before
// each test). A record written in a test therefore carries an owner, as it does on a phone; a test that
// means "no wallet is open" sets `SecureSession.walletFp = null` itself.
import 'package:ambra/src/data/hidden_assets.dart';

const kTestPhrase = 'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about';
final kTestWalletFp = HiddenAssets.fingerprintOf(kTestPhrase);
