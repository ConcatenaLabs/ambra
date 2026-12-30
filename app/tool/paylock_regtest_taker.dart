// The app's side of a payment-lock swap against real nodes: the engine, the courier and the core the
// app runs, over an Esplora server for each chain. tool/paylock_ambra.py runs it as a taker, in the
// place of the web wallet's tooling/paylock-regtest-taker.mjs, whose commands and output it keeps.
//
//   PLT='{"cmd":"run","side":"buy",...}' AMBRA_CORE_LIB=<libambra_core.so built with test-chain> \
//     dart run tool/paylock_regtest_taker.dart
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ambra/src/data/config.dart';
import 'package:ambra/src/data/cross_courier.dart';
import 'package:ambra/src/data/paylock.dart';
import 'package:ambra/src/data/paylock_host.dart';
import 'package:ambra/src/data/paylock_recover.dart';
import 'package:ambra/src/data/seqob_client.dart';
import 'package:ambra/src/rust/api.dart' as core;
import 'package:ambra/src/rust/frb_generated.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated_io.dart' show ExternalLibrary;

class _FileStore implements PayLockStore {
  _FileStore(this.path);
  final String path;
  @override
  Future<List<PayLockRecord>> load() async {
    final f = File(path);
    return f.existsSync() ? (jsonDecode(f.readAsStringSync()) as List).cast<PayLockRecord>() : [];
  }

  @override
  Future<void> save(List<PayLockRecord> records) async {
    File('$path.new').writeAsStringSync(jsonEncode(records), flush: true);
    File('$path.new').renameSync(path);
  }
}

void _say(String line) => stdout.writeln('${DateTime.now().toIso8601String().substring(11, 19)} $line');

Never _exit(int code) {
  exit(code);
}

Pointer<Uint8> _cString(DynamicLibrary lib, String s) {
  final malloc = DynamicLibrary.process().lookupFunction<Pointer<Uint8> Function(Size), Pointer<Uint8> Function(int)>('malloc');
  final b = utf8.encode(s), p = malloc(b.length + 1);
  p.asTypedList(b.length + 1).setAll(0, [...b, 0]);
  return p;
}

Future<void> main() async {
  final p = jsonDecode(Platform.environment['PLT']!) as Map<String, dynamic>;
  final path = Platform.environment['AMBRA_CORE_LIB']!;
  await RustLib.init(externalLibrary: ExternalLibrary.open(path));
  Backend.origin = p['origin'] as String;
  final seqUrl = Backend.esplora, btcUrl = Backend.testnet4, words = p['mnemonic'] as String;
  Future<String> mnemonic() async => words;

  // The core on this chain instead of the testnet's.
  final lib = DynamicLibrary.open(path);
  final genesis = await PayLockEsplora(seqUrl).text('/block-height/0');
  final set = lib.lookupFunction<Bool Function(Pointer<Uint8>, Pointer<Uint8>), bool Function(Pointer<Uint8>, Pointer<Uint8>)>('ambra_use_test_chain');
  if (!set(_cString(lib, p['policy'] as String), _cString(lib, genesis))) throw StateError('the test chain was refused');

  final cmd = p['cmd'] as String;
  if (cmd == 'spk') {
    final a = (await core.receiveAddressAt(mnemonic: words, index: 0, confidential: false)).address;
    final spk = core.addressScriptPubkey(address: a);
    stdout.writeln(jsonEncode({'seq': await spk, 'btc': await spk}));
    _exit(0);
  }
  if (cmd == 'balance') {
    final s = await core.syncWallet(mnemonic: words, esploraUrl: seqUrl);
    final b = await core.btcConfirmed(mnemonic: words, t4Api: btcUrl);
    stdout.writeln(jsonEncode({
      'seq': {for (final a in s.balances) if (a.atoms != '0') a.assetId: int.parse(a.atoms)},
      'btc': int.parse(b.confirmedSats),
    }));
    _exit(0);
  }

  final rates = (p['rates'] as Map).cast<String, dynamic>();
  BigInt rateOf(String a) => rates[a] == null ? throw PayLockException('no fee rate for $a') : BigInt.from(rates[a] as int);
  var last = '';
  final stopAt = p['stopAt'];
  final engine = PayLockEngine(
    btc: PayLockBtcLive(btcUrl, mnemonic, feeRate: () async => 2),
    seq: PayLockSeqLive(seqUrl, mnemonic,
        feeRateOf: (a) async => rateOf(a),
        feeAssets: (a) async => [for (final id in {a, p['policy'] as String}) core.FeeAsset(assetId: id, rate: rateOf(id))]),
    kit: PayLockKitLive(mnemonic),
    store: _FileStore(p['store'] as String),
    services: [for (final u in p['services'] as List) PayLockServiceAt(u as String)],
    ask: askPayLockService,
    walletId: () => 'w',
    poll: const Duration(seconds: 1),
    log: (l) => _say('  log $l'),
    onChange: (s) {
      final line = '${s['status']}: ${describePayLock(s).text}';
      if (line != last) _say(last = line);
      if (stopAt != null && (s['status'] == stopAt || (stopAt == 'locked' && s['lock'] != null))) {
        _say('PAGE CLOSED');
        _exit(0);
      }
    },
  );
  Never finish(PayLockRecord? s) {
    _say('END ${s == null ? 'none' : s['status']} ${jsonEncode({'claim': s?['claim_txid'], 'refund': s?['refund_txid'], 'paid_by': s?['paid_by']})}');
    _exit(0);
  }

  if (cmd == 'restore') {
    final checked = <String>{};
    final found = await PayLockRecovery(engine: engine, finder: PayLockFinderLive(seqUrl, mnemonic)).find(checked);
    _say('FOUND ${found.length} CHECKED ${checked.length}');
    for (final r in found) {
      await engine.adopt(r);
    }
    if (found.isEmpty) _exit(0);
  }
  if (cmd == 'resume' || cmd == 'restore') {
    await engine.resume();
    while (engine.active().isNotEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    finish(engine.list().last);
  }

  final offer = (await SeqObClient.crossBook(p['base'] as String)).firstWhere((o) => o.offerId == p['offer']);
  final buying = p['side'] == 'buy', whole = offer.assetAtoms;
  final atoms = BigInt.from((p['atoms'] as int?) ?? whole.toInt());
  final sats = buying ? (offer.btcSats * atoms + whole - BigInt.one) ~/ whole : offer.btcSats * atoms ~/ whole;
  final session = PayLockCourier(await CrossCourier.open(offerId: offer.offerId, makerPubHex: offer.makerPubkey, takeAmount: atoms));
  try {
    final run = buying ? engine.buy : engine.sell;
    finish(await run(
        session: session,
        asset: p['base'] as String,
        atoms: atoms.toInt(),
        sats: sats.toInt(),
        confirm: (t, _) async {
          _say('confirm ${jsonEncode(t)}');
          return p['refuse'] == true ? PayLockAnswer.no : PayLockAnswer.yes;
        }));
  } on PayLockUnsupported catch (e) {
    _say('UNSUPPORTED ${e.reply?['type'] ?? 'refused'}');
    _exit(3);
  } catch (e, st) {
    _say('FAILED $e $st');
    _exit(1);
  }
}
