// On-device drive of write first, then move coins: a resting covenant order whose record cannot be
// written in full is not funded. On the real Android secure store and file system, with the order's
// file copy made unwritable (a file stands where its directory belongs), the Swap tab's own post path
// stops before it builds the funding, and asks the node for nothing.
//
//   flutter build apk --debug -t integration_test/order_write_first_drive_test.dart \
//     --dart-define=AMBRA_DRIVE_NODE=http://10.0.2.2:19500
//
// then install and open it; the result is in the log under "[order drive]". The node named is only
// watched: no request may reach it. Without AMBRA_DRIVE_NODE it does nothing.

import 'dart:io';

import 'package:ambra/src/data/config.dart';
import 'package:ambra/src/data/placed_orders.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:ambra/src/screens/swap_screen.dart' show debugExecuteRestPost;
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

const node = String.fromEnvironment('AMBRA_DRIVE_NODE');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('an order whose record cannot be written in full is not funded', (t) async {
    if (node.isEmpty) return;
    await RustLib.init();
    Backend.origin = node;
    // A throwaway phrase made here, holding nothing.
    final phrase = await core.generateMnemonic();
    final docs = await getApplicationDocumentsDirectory();
    final copies = Directory('${docs.path}/trade-mirror');
    if (copies.existsSync()) copies.deleteSync(recursive: true);
    File(copies.path).writeAsStringSync('not a directory'); // the file copy cannot be written
    Object? refused;
    try {
      await debugExecuteRestPost(
        mnemonic: phrase,
        payAsset: 'aa' * 32,
        sellAtoms: BigInt.from(1000),
        recvAsset: 'bb' * 32,
        buyAtoms: BigInt.from(2000),
        feeAsset: 'aa' * 32,
        feeRate: BigInt.from(100),
        tipHeight: 1000,
      );
    } catch (e) {
      refused = e;
    }
    File(copies.path).deleteSync();
    debugPrint('[order drive] refused=${refused != null} reason=$refused');
    expect(refused, isNotNull, reason: 'the post must stop before the funding');
    // What the secure copy kept is a record not yet funded: it clears itself.
    final kept = await PlacedOrders.list();
    debugPrint('[order drive] records=${kept.length} funded=${kept.where((o) => o.funded).length}');
    expect(kept.where((o) => o.funded), isEmpty);
  });
}
