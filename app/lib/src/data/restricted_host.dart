import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import '../rust/api.dart' as core;
import 'api_client.dart';
import 'config.dart';
import 'cross_courier.dart';
import 'leaf_service.dart';
import 'openamp_service.dart';
import 'on_chain_need.dart';
import 'restricted_engine.dart';
import 'restricted_trade.dart';
import 'restricted_transaction.dart';
import 'wallet_repository.dart';
import 'wallet_switch.dart' as wallet;
import 'fee_asset_rule.dart';

/// Ambra's existing signing APIs, with policy and explorer reads kept separate from pricing.
class AppRestrictedHost extends RestrictedHost {
  AppRestrictedHost(
    this.readBook, {
    this.readMnemonic,
    this.generation,
    this.account,
    this.localKey,
    this.readMoves,
    this.receiveAddress,
    this.readRates,
    this.readCoins,
    this.request,
    this.addressInfo,
    this.publicKey,
    this.receiveScript,
    this.scriptOf,
    this.signInputs,
    this.openCourier,
    this.gatedScript,
    this.clock,
  });
  final Future<String> Function()? readMnemonic;
  final int Function()? generation;
  final String? Function()? account;
  final String? Function()? localKey;
  final Future<List<dynamic>> Function()? readMoves;
  final Future<String> Function()? receiveAddress;
  final Future<Map<String, BigInt>> Function()? readRates;
  final Future<List<Map<String, dynamic>>> Function(String)? readCoins;
  final Future<dynamic> Function(String, Map<String, dynamic>?)? request;
  final Future<EnclaveAddressInfo> Function(String, String)? addressInfo;
  final String Function(String)? publicKey;
  final Future<String> Function(String)? receiveScript;
  final Future<String> Function(String)? scriptOf;
  final Future<String> Function(String, String, List<Map<String, dynamic>>)?
  signInputs;
  final Future<CrossCourier> Function(RestrictedEntry)? openCourier;
  // Must derive the script from the order terms, never trust a relay-supplied script.
  final Future<String> Function(Map)? gatedScript;
  @override
  bool get supportsGated => gatedScript != null;
  @override
  int walletGeneration() => _generation;
  final int Function()? clock;
  String? _pinnedMnemonic;
  int? _pinnedGeneration;
  int get _generation => generation?.call() ?? wallet.walletGeneration;
  void _current() {
    if (_pinnedGeneration != null && _generation != _pinnedGeneration) {
      throw StateError('Wallet changed. Try this trade again.');
    }
  }

  Future<Map<String, BigInt>> _rates() => (readRates ?? ApiClient.feeRates)();
  int get _now =>
      clock?.call() ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;

  final Future<List<Map<String, dynamic>>> Function(String, String) readBook;
  final _reserved = <String>{};
  bool _taking = false;
  String _key(Map c) => '${c['txid']}:${c['vout']}';
  Future<String> _mnemonic() async {
    _current();
    final mnemonic =
        _pinnedMnemonic ??
        (readMnemonic != null
            ? await readMnemonic!()
            : await WalletRepository.instance.readMnemonic());
    _current();
    return mnemonic ?? (throw StateError('Wallet is locked'));
  }

  Future<dynamic> _json(
    String url, {
    Map<String, dynamic>? post,
    bool absent = false,
  }) async {
    _current();
    if (request != null) {
      final result = await request!(url, post);
      _current();
      return result;
    }
    final uri = Uri.parse(url);
    final headers = {
      ...Backend.authHeaders,
      'Content-Type': 'application/json',
    };
    final r =
        await (post == null
                ? http.get(uri, headers: headers)
                : http.post(uri, headers: headers, body: jsonEncode(post)))
            .timeout(const Duration(seconds: 30));
    _current();
    if (absent && r.statusCode == 404) return null;
    if (r.statusCode != 200) throw StateError('HTTP ${r.statusCode}');
    return jsonDecode(r.body);
  }

  Future<dynamic> _policy(String path, {Map<String, dynamic>? post}) =>
      _json('${Backend.openamp}$path', post: post);
  Future<dynamic> _explorer(String path) =>
      _json('${Backend.esplora}$path', absent: true);
  @override
  bool isRestricted(String asset) =>
      OpenAmpService.instance.isRestricted(asset);
  @override
  String name(String asset) => SeqAssets.labelFor(asset).ticker;
  @override
  Future<List<String>> offered(String pay) async {
    try {
      if (isRestricted(pay)) return sellers(pay, sell: true);
      final out = <String>[];
      for (final a in OpenAmpService.instance.assets) {
        if (restrictedEntries(
          await book(pay, a.id),
          payAsset: pay,
          receiveAsset: a.id,
          supportsGated: supportsGated,
        ).isNotEmpty) {
          out.add(a.id);
        }
      }
      return out;
    } catch (_) {
      return [];
    }
  }

  @override
  Future<bool> available() async {
    try {
      await _policy('/v1/assets');
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<List<Map<String, dynamic>>> book(String pay, String receive) =>
      readBook(pay, receive);
  @override
  Future<List<String>> sellers(String asset, {required bool sell}) async {
    final out = <String>[];
    final j = await _json('${Backend.seqob}/v1/markets') as Map;
    for (final market in (j['markets'] as List? ?? []).whereType<Map>()) {
      final p = market['pair'] as Map? ?? market;
      final base = '${p['base_asset']}', quote = '${p['quote_asset']}';
      if (base != asset && quote != asset) continue;
      final other = base == asset ? quote : base;
      final pay = sell ? asset : other, receive = sell ? other : asset;
      if (restrictedEntries(
        await book(pay, receive),
        payAsset: pay,
        receiveAsset: receive,
        supportsGated: supportsGated,
      ).isNotEmpty) {
        out.add(other);
      }
    }
    return out.toSet().toList();
  }

  @override
  Future<RestrictedCard?> eligible(String asset, BigInt atoms) async {
    await OpenAmpService.instance.ensureRegistered(await _mnemonic());
    final aid = OpenAmpService.instance.aid;
    if (aid == null) {
      return const RestrictedCard(
        'Your wallet could not connect to this asset’s issuer. Try again later.',
      );
    }
    final e =
        await _policy(
              '/v1/eligibility?asset=${Uri.encodeComponent(asset)}&aid=${Uri.encodeComponent(aid)}&atoms=$atoms',
            )
            as Map;
    return e['eligible'] == true
        ? null
        : approvalCard(e, {'ticker': name(asset)}, aid);
  }

  Future<List<Map<String, dynamic>>> _coins() async {
    final mnemonic = await _mnemonic();
    final result = readCoins != null
        ? await readCoins!(mnemonic)
        : <Map<String, dynamic>>[
            for (final c in await core.coinjoinUtxos(
              mnemonic: mnemonic,
              esploraUrl: Backend.esplora,
            ))
              {
                'txid': c.txid,
                'vout': c.vout,
                'asset': c.asset,
                'value': c.atoms,
                'script': c.spkHex,
                'chain': c.chain,
                'index': c.index,
              },
          ];
    _current();
    return result;
  }

  @override
  Future<BigInt> held(String asset) async {
    if (isRestricted(asset)) {
      final aid = OpenAmpService.instance.aid;
      return aid == null ? BigInt.zero : ApiClient.openampBalance(aid, asset);
    }
    return (await _coins())
            .where((c) => c['asset'] == asset)
            .fold<BigInt>(
              BigInt.zero,
              (s, c) => s + restrictedBig(c['value']),
            ) +
        (LeafService.instance.leafAtoms()[asset] ?? BigInt.zero);
  }

  @override
  Future<String?> feeAsset(String pay, String receive) async {
    final rates = await _rates();
    final coins = await _coins();
    final held = Map<String, BigInt>.from(LeafService.instance.leafAtoms());
    for (final c in coins) {
      final a = '${c['asset']}';
      held[a] = (held[a] ?? BigInt.zero) + restrictedBig(c['value']);
    }
    for (final a in {pay, receive, ...held.keys}) {
      final rate = feeRateFor(rates, a);
      if (!isRestricted(a) &&
          rate != null &&
          (a == pay ||
              (held[a] ?? BigInt.zero) >=
                  (BigInt.from(2400) * BigInt.from(100000000) +
                          rate -
                          BigInt.one) ~/
                      rate)) {
        return a;
      }
    }
    return null;
  }

  @override
  Future<BigInt> fee(String asset) async {
    final rate = feeRateFor(await _rates(), asset);
    if (rate == null) throw StateError('No fee rate for this asset');
    final scale = BigInt.from(100000000);
    // Web-wallet sizing: 1200 vB at 2 reference atoms per vB.
    return (BigInt.from(1200 * 2) * scale + rate - BigInt.one) ~/ rate;
  }

  @override
  Future<String> address() async => receiveAddress != null
      ? receiveAddress!()
      : core.receiveAddress(mnemonic: await _mnemonic());
  Future<String> _script() async {
    final mnemonic = await _mnemonic();
    final script = receiveScript != null
        ? await receiveScript!(mnemonic)
        : await core.addressScriptPubkey(
            address: await core.receiveAddress(mnemonic: mnemonic),
          );
    _current();
    return script;
  }

  Future<String> _scriptOf(String address) => scriptOf != null
      ? scriptOf!(address)
      : core.addressScriptPubkey(address: address);
  @override
  Future<Map<String, dynamic>?> moveQuote(
    List<Map<String, dynamic>> needs,
  ) async {
    final coins = await _coins();
    final fees = <Map<String, dynamic>>[];
    for (final n in needs) {
      final held = coins
          .where((c) => c['asset'] == n['hex'])
          .fold<BigInt>(BigInt.zero, (s, c) => s + restrictedBig(c['value']));
      final missing = restrictedBig(n['atoms']) - held;
      if (missing <= BigInt.zero) continue;
      final q =
          await LeafService.instance.pay(
                'offboard_quote',
                {
                  'asset': n['hex'],
                  if (n['quoteOnly'] == true) ...{
                    'value': '$missing',
                    'expiry': _now + 30 * 86400,
                  } else
                    'amount': '$missing',
                  'address': await address(),
                },
                true,
                false,
              )
              as Map;
      fees.add({
        'asset': (q['fee'] as Map)['asset'],
        'atoms': '${(q['fee'] as Map)['amount']}',
      });
    }
    return fees.isEmpty
        ? null
        : {
            'fees': fees,
            'minutes': LeafService.instance.moveOutMinutesNow() ?? 10,
          };
  }

  @override
  Future<void> ensure(
    List<Map<String, dynamic>> needs, {
    int? walletGeneration,
  }) async {
    LeafService.instance.keepOnChain(kMoveWait + kKeepOnChain);
    for (final n in needs) {
      final asset = '${n['hex']}';
      final label = SeqAssets.labelFor(asset);
      await ensureOnChain(
        checkCurrent: () {
          if (walletGeneration != null && walletGeneration != _generation) {
            throw StateError('Wallet changed. Try this trade again.');
          }
        },
        asset: asset,
        ticker: label.ticker,
        precision: label.precision,
        need: restrictedBig(n['atoms']),
        purpose: 'this trade',
        say: (_) {},
        maxFee: restrictedBig(n['maxMoveFee']),
        onChain: () async => (await _coins())
            .where((c) => c['asset'] == asset)
            .fold<BigInt>(BigInt.zero, (s, c) => s + restrictedBig(c['value'])),
      );
    }
  }

  @override
  Future<bool> moving() async =>
      (await (readMoves != null
                  ? readMoves!()
                  : LeafService.instance.run('offboards', const {}, LeafPriority.waiting))
              as List)
          .whereType<Map>()
          .any((o) => kMoveUnderWay.contains(o['state']));
  @override
  Future<bool> movingFor(Map rec) async {
    final destination = await address();
    final assets = rec['moveAssets'] as List? ?? [];
    return (await (readMoves != null
                ? readMoves!()
                : LeafService.instance.run('offboards', const {}, LeafPriority.waiting))
            as List)
        .whereType<Map>()
        .any(
          (o) =>
              assets.contains(o['asset']) &&
              o['address'] == destination &&
              kMoveUnderWay.contains(o['state']),
        );
  }

  @override
  Future<bool> unspent(Map outpoint) async {
    LeafService.instance.keepOnChain(kMoveWait + kKeepOnChain);
    final s = await _explorer(
      '/tx/${outpoint['txid']}/outspend/${outpoint['vout']}',
    );
    if (s == null) throw StateError('The explorer has not found the coin');
    return (s as Map)['spent'] == false;
  }

  @override
  Future<String> status(String txid) async {
    final t = await _explorer('/tx/$txid');
    if (t == null) return 'unknown';
    final st = (t as Map)['status'] as Map? ?? {};
    if (st['confirmed'] != true ||
        st['final'] == false ||
        st['certified'] == false ||
        st['anchor_buried'] == false) {
      return 'pending';
    }
    final evidence =
        await _json('${Backend.origin}/lsp/anchor?tx=$txid') as Map;
    return restrictedAnchorFinal(evidence, LeafService.instance.anchorDepth())
        ? 'final'
        : 'pending';
  }

  @override
  Future<BigInt> onItsWay(String asset) async =>
      LeafService.instance.arrivingAtoms()[asset] ?? BigInt.zero;
  @override
  Future<bool> cancelled(String txid, Map rec) async {
    for (final i in (rec['ownInputs'] as List? ?? []).whereType<Map>()) {
      final spent =
          await _explorer('/tx/${i['txid']}/outspend/${i['vout']}') as Map?;
      if (spent?['spent'] == true &&
          spent?['txid'] != null &&
          spent?['txid'] != txid &&
          await status('${spent!['txid']}') == 'final') {
        return true;
      }
    }
    return false;
  }

  Future<Map<String, dynamic>> _coin(Map at) async {
    final tx = await _explorer('/tx/${at['txid']}') as Map?;
    final outs = tx?['vout'] as List? ?? [];
    final v = (at['vout'] as num).toInt();
    if (v < 0 || v >= outs.length || !await unspent(at)) {
      throw StateError('refused: coin unavailable');
    }
    final o = outs[v] as Map;
    if (o['asset'] == null || o['value'] == null) {
      throw StateError('refused: coin is confidential');
    }
    return {
      'txid': at['txid'],
      'vout': v,
      'asset': o['asset'],
      'value': '${o['value']}',
      'script': o['scriptpubkey'],
    };
  }

  Future<List<Map<String, dynamic>>> _pick(
    String asset,
    BigInt amount,
    List<Map<String, dynamic>>? only,
  ) async {
    final candidates = (await _coins())
        .where(
          (c) =>
              c['asset'] == asset &&
              !_reserved.contains(_key(c)) &&
              (only == null ||
                  only.isEmpty ||
                  only.first['asset'] != asset ||
                  only.any((o) => _key(o) == _key(c))),
        )
        .toList();
    candidates.sort(
      (a, b) => restrictedBig(b['value']).compareTo(restrictedBig(a['value'])),
    );
    var sum = BigInt.zero;
    final result = <Map<String, dynamic>>[];
    for (final c in candidates) {
      if (sum >= amount) break;
      result.add(c);
      sum += restrictedBig(c['value']);
    }
    if (sum < amount) throw StateError('refused: not enough on hand to pay');
    _reserved.addAll(result.map(_key));
    return result;
  }

  Future<String> _sign(String hex, List<Map<String, dynamic>> coins) async {
    final mnemonic = await _mnemonic();
    _current();
    final signed = signInputs != null
        ? await signInputs!(mnemonic, hex, coins)
        : await core.coinjoinSignInputs(
            mnemonic: mnemonic,
            txHex: hex,
            inputs: [
              for (final c in coins)
                if (c['chain'] != null)
                  core.CoinjoinSignInput(
                    txid: '${c['txid']}',
                    vout: c['vout'] as int,
                    value: '${c['value']}',
                    spkHex: '${c['script']}',
                    chain: c['chain'] as int,
                    index: c['index'] as int,
                  ),
            ],
          );
    _current();
    return signed;
  }

  @override
  Future<String> take(
    RestrictedChoice choice,
    Future<void> Function(String, List<Map<String, dynamic>>) onTxid, {
    int? walletGeneration,
  }) async {
    if (_taking) throw StateError('Another trade is being signed.');
    _taking = true;
    _pinnedGeneration = walletGeneration ?? _generation;
    try {
      _current();
      _pinnedMnemonic = await _mnemonic();
      _current();
      return await _take(choice, onTxid);
    } finally {
      _pinnedMnemonic = null;
      _pinnedGeneration = null;
      _taking = false;
      _reserved.clear();
    }
  }

  Future<String> _take(
    RestrictedChoice c,
    Future<void> Function(String, List<Map<String, dynamic>>) onTxid,
  ) async {
    final o = c.entry.raw;
    final gated = c.entry.kind == 'gated';
    final terms =
        (gated
                ? restrictedField(o, 'gated_order', 'gatedOrder')
                : o['restricted'])
            as Map;
    final policyUrl =
        '${restrictedField(terms, 'policy_server', 'policyServer')}';
    // The configured backend proxies the policy server. Do not send account data to arbitrary offer URLs.
    if (![
      Backend.openamp,
      'https://sequentiatestnet.com/openamp',
    ].contains(policyUrl.replaceAll(RegExp(r'/+$'), ''))) {
      throw StateError('refused: this asset’s policy server is not configured');
    }
    final pair = o['pair'] as Map;
    final asset = '${restrictedField(pair, 'base_asset', 'baseAsset')}',
        assetB = '${restrictedField(pair, 'quote_asset', 'quoteAsset')}';
    if (c.feeAsset == asset || await fee(c.feeAsset) > c.fee) {
      throw StateError('refused: fee changed');
    }
    final listed = await _policy('/v1/assets/$asset') as Map;
    final px = '${listed['policy_pub']}'.toLowerCase();
    if ((listed['enforcement'] != null && listed['enforcement'] != 'cosign') ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(px) ||
        px !=
            '${restrictedField(terms, 'policy_x', 'policyX')}'.toLowerCase()) {
      throw StateError('refused: policy key mismatch');
    }
    final aid = account != null ? account!() : OpenAmpService.instance.aid;
    if (aid == null) throw StateError('refused: account is not enrolled');
    final mine = await (addressInfo ?? ApiClient.openampAddressInfo)(
      aid,
      asset,
    );
    _current();
    final mnemonic = _pinnedMnemonic!;
    final key = publicKey != null
        ? publicKey!(mnemonic)
        : core.openampXonlyPubkey(mnemonic: mnemonic);
    if (mine.userPubkey.toLowerCase() != key.toLowerCase() ||
        ((localKey != null ? localKey!() : OpenAmpService.instance.xonly)
                ?.toLowerCase() !=
            key.toLowerCase())) {
      throw StateError('refused: account belongs to another wallet');
    }
    final makerAid = '${restrictedField(terms, 'maker_aid', 'makerAid')}';
    final change = await _script();
    final owns = (await _coins()).map(_key).toSet();
    final same = c.feeAsset == assetB;
    final sells =
        gated ||
        '${restrictedField(o, 'trade_dir', 'tradeDir')}'.contains('SELL');
    CrossCourier? courier;
    final inputs = <Map<String, dynamic>>[],
        outputs = <Map<String, dynamic>>[],
        offered = <Map<String, dynamic>>[];
    final gives = <String, BigInt>{}, gets = <Map<String, dynamic>>[];
    final sellerInputs = <int>[];
    BigInt sum(List<Map<String, dynamic>> cs) =>
        cs.fold(BigInt.zero, (s, c) => s + restrictedBig(c['value']));
    void output(String a, BigInt n, String script) {
      if (n > BigInt.zero) {
        outputs.add({'asset': a, 'value': n, 'script': script});
      }
    }

    try {
      if (gated) {
        final order = await _coin({
          'txid': restrictedField(terms, 'covenant_txid', 'covenantTxid'),
          'vout': restrictedField(terms, 'covenant_vout', 'covenantVout') ?? 0,
        });
        if (order['asset'] != asset || owns.contains(_key(order))) {
          throw StateError('refused: invalid order coin');
        }
        if (gatedScript == null ||
            (await gatedScript!(terms)).toLowerCase() !=
                '${order['script']}'.toLowerCase()) {
          throw StateError('refused: order script could not be verified');
        }
        final expiry = restrictedBig(terms['expiry'] ?? terms['expires_at']);
        final blocks = await _explorer('/blocks') as List?;
        final chainTime = blocks == null || blocks.isEmpty
            ? 0
            : restrictedBig(
                (blocks.first as Map)['mediantime'] ??
                    (blocks.first as Map)['timestamp'],
              ).toInt();
        if (expiry <= BigInt.from(chainTime > _now ? chainTime : _now)) {
          throw StateError('refused: order expired');
        }
        final fill = gatedFill(terms, restrictedBig(order['value']), c.receive);
        if (fill.required != c.give) throw StateError('refused: price changed');
        final pay = await _pick(
          assetB,
          c.give + (same ? c.fee : BigInt.zero),
          c.only,
        );
        final fees = same
            ? <Map<String, dynamic>>[]
            : await _pick(c.feeAsset, c.fee, c.only);
        inputs.addAll([order, ...pay, ...fees]);
        offered.addAll([...pay, ...fees]);
        output(
          assetB,
          c.give,
          '5120${restrictedField(terms, 'maker_prog', 'makerProg')}',
        );
        final rest = <Map<String, dynamic>>[];
        final back = sum(pay) - c.give - (same ? c.fee : BigInt.zero);
        if (back > BigInt.zero) {
          rest.add({'asset': assetB, 'value': back, 'script': change});
        }
        if (!same && sum(fees) > c.fee) {
          rest.add({
            'asset': c.feeAsset,
            'value': sum(fees) - c.fee,
            'script': change,
          });
        }
        rest.add({'asset': c.feeAsset, 'value': c.fee, 'script': ''});
        if (fill.remainder > BigInt.zero) {
          output(asset, fill.remainder, '${order['script']}');
        } else {
          outputs.add(rest.removeAt(0));
        }
        output(asset, c.receive, mine.scriptPubkey);
        outputs.addAll(rest);
        gives[assetB] = c.give + (same ? c.fee : BigInt.zero);
        if (!same) gives[c.feeAsset] = c.fee;
        gets.add({
          'asset': asset,
          'value': c.receive,
          'script': mine.scriptPubkey,
        });
      } else {
        courier = openCourier != null
            ? await openCourier!(c.entry)
            : await CrossCourier.open(
                offerId: c.entry.id,
                makerPubHex:
                    '${restrictedField(o, 'maker_pubkey', 'makerPubkey')}',
                takeAmount: restrictedBig(
                  restrictedField(o, 'base_amount', 'baseAmount'),
                ),
              );
        await courier.send({
          'type': 'dvp_request',
          'taker_aid': aid,
          'seq_amount': (sells ? c.receive : c.give).toInt(),
        });
        final m = await courier.recv('dvp_coins');
        final theirs = <Map<String, dynamic>>[];
        for (final at in (m['dvp_coins'] as List? ?? []).whereType<Map>()) {
          final coin = await _coin({
            'txid': at['Txid'] ?? at['txid'],
            'vout': at['Vout'] ?? at['vout'],
          });
          if (owns.contains(_key(coin)) ||
              coin['script'] == mine.scriptPubkey) {
            throw StateError('refused: maker named our coin');
          }
          theirs.add(coin);
        }
        final maker =
            await _policy('/v1/users/$makerAid/address?asset=$asset') as Map;
        final makerScript = '${maker['script_pubkey']}';
        if (sells) {
          if (theirs.any(
                (t) => t['asset'] != asset || t['script'] != makerScript,
              ) ||
              sum(theirs) < c.receive) {
            throw StateError('refused: wrong maker coins');
          }
          final pay = await _pick(
            assetB,
            c.give + (same ? c.fee : BigInt.zero),
            c.only,
          );
          final fees = same
              ? <Map<String, dynamic>>[]
              : await _pick(c.feeAsset, c.fee, c.only);
          inputs.addAll([...theirs, ...pay, ...fees]);
          offered.addAll([...pay, ...fees]);
          sellerInputs.addAll(List.generate(theirs.length, (i) => i));
          output(asset, c.receive, mine.scriptPubkey);
          output(
            assetB,
            c.give,
            await _scriptOf(
              '${restrictedField(terms, 'maker_recv_address', 'makerRecvAddress')}',
            ),
          );
          output(asset, sum(theirs) - c.receive, makerScript);
          output(
            assetB,
            sum(pay) - c.give - (same ? c.fee : BigInt.zero),
            change,
          );
          if (!same) output(c.feeAsset, sum(fees) - c.fee, change);
          gives[assetB] = c.give + (same ? c.fee : BigInt.zero);
          if (!same) gives[c.feeAsset] = c.fee;
          gets.add({
            'asset': asset,
            'value': c.receive,
            'script': mine.scriptPubkey,
          });
        } else {
          if (theirs.any((t) => t['asset'] != assetB) ||
              sum(theirs) < c.receive ||
              m['dvp_change'] == null) {
            throw StateError('refused: wrong maker payment');
          }
          final scriptHash = sha256
              .convert(tradeHexBytes(mine.scriptPubkey))
              .toString();
          final us =
              await _explorer('/scripthash/$scriptHash/utxo') as List? ?? [];
          final sell = <Map<String, dynamic>>[];
          for (final u in us.whereType<Map>()) {
            if (sum(sell) >= c.give) break;
            final coin = await _coin(u);
            if (coin['asset'] == asset && coin['script'] == mine.scriptPubkey) {
              sell.add(coin);
            }
          }
          if (sum(sell) < c.give) {
            throw StateError('refused: not enough to sell');
          }
          final fees = await _pick(c.feeAsset, c.fee, c.only);
          inputs.addAll([...sell, ...theirs, ...fees]);
          offered.addAll([...sell, ...fees]);
          sellerInputs.addAll(List.generate(sell.length, (i) => i));
          output(asset, c.give, makerScript);
          output(assetB, c.receive, change);
          output(asset, sum(sell) - c.give, mine.scriptPubkey);
          output(assetB, sum(theirs) - c.receive, '${m['dvp_change']}');
          output(c.feeAsset, sum(fees) - c.fee, change);
          gives[asset] = c.give;
          gives[c.feeAsset] = c.fee;
          gets.add({'asset': assetB, 'value': c.receive, 'script': change});
        }
        output(c.feeAsset, c.fee, '');
      }
      final hex = buildRestrictedTx(inputs, outputs),
          tx = readRestrictedTx(buildRestrictedTx(inputs, outputs));
      final why = checkTrade(tx, inputs, {
        'offered': offered,
        'walletOwns': owns,
        'ours': [mine.scriptPubkey, change],
        'gives': gives,
        'gets': gets,
      });
      if (why != null) throw StateError('refused: $why');
      final body = <String, dynamic>{
        'tx': hex,
        'asset': asset,
        'sender_aid': sells ? makerAid : aid,
        if (gated)
          'order_inputs': [
            {'input': 0},
          ]
        else
          'inputs': sellerInputs,
      };
      final checked = await _policy('/v1/check', post: body) as Map;
      if (checked['ok'] == false) {
        throw StateError('refused: ${checked['reason']}');
      }
      Map? makerSigned;
      if (courier != null) {
        await courier.send({'type': 'dvp_tx', 'dvp_tx': hex});
        makerSigned = await courier.recv('dvp_signed');
      }
      var signed = await _sign(hex, offered);
      final allowed = {
        for (var i = 0; i < inputs.length; i++)
          if (offered.any((o) => _key(o) == _key(inputs[i])) &&
              inputs[i]['chain'] != null)
            i,
      };
      checkRestrictedSigned(hex, signed, allowed);
      var now = _now;
      final blocks = await _explorer('/blocks') as List?;
      if (blocks != null && blocks.isNotEmpty) {
        final mtp = restrictedBig(
          (blocks.first as Map)['mediantime'] ??
              (blocks.first as Map)['timestamp'],
        ).toInt();
        if (mtp > now) now = mtp;
      }
      if (!gated && sells) {
        if (restrictedBig(makerSigned?['expires_at']) <= BigInt.from(now)) {
          throw StateError('refused: maker signatures expired');
        }
        body.addAll({
          'user_sigs': makerSigned!['user_sigs'],
          'expires_at': makerSigned['expires_at'],
          'expiry_sig': makerSigned['expiry_sig'],
        });
      } else if (!gated) {
        final mt = readRestrictedTx('${makerSigned!['dvp_tx']}');
        if (mt['txid'] != tx['txid']) {
          throw StateError('refused: maker changed transaction');
        }
        final ours = readRestrictedTx(signed)['inputs'] as List;
        final mi = mt['inputs'] as List;
        signed = restrictedWitnesses(signed, [
          for (var i = 0; i < inputs.length; i++)
            List<String>.from(
              (!sellerInputs.contains(i) && !allowed.contains(i)
                      ? mi[i]
                      : ours[i])['witness']
                  as List,
            ),
        ]);
        final prevouts = [
          for (final i in inputs)
            core.EnclavePrevout(
              asset: '${i['asset']}',
              value: restrictedBig(i['value']),
              script: '${i['script']}',
            ),
        ];
        _current();
        final sigs = <String, String>{};
        for (final i in sellerInputs) {
          final digest = core.enclaveSighash(
            txHex: signed,
            inputIndex: i,
            prevouts: prevouts,
            leafScriptHex: mine.transferLeaf,
            controlBlockHex: mine.transferControl,
            genesisHex: core.sequentiaGenesisHash(),
          );
          sigs['$i'] = core.openampSignSighash(
            mnemonic: mnemonic,
            sighashHex: digest,
          );
        }
        final expires = now + 300;
        body.addAll({
          'user_sigs': sigs,
          'expires_at': expires,
          'expiry_sig': openampSignTagged(
            mnemonic: mnemonic,
            tag: 'openamp-dvp-v1',
            message: [
              ...tradeHexBytes('${tx['txid']}'),
              for (var i = 7; i >= 0; i--) (expires >> (8 * i)) & 255,
            ],
          ),
        });
      }
      body.addAll({'tx': signed, 'broadcast': true});
      final txid = '${tx['txid']}';
      await onTxid(txid, [
        for (final i in offered) {'txid': i['txid'], 'vout': i['vout']},
      ]);
      _current();
      final result = await _policy('/v1/cosign', post: body) as Map;
      if (result['txid'] != txid) {
        throw StateError('The broadcast response did not identify this trade.');
      }
      if (courier != null) {
        try {
          await courier.send({'type': 'dvp_done', 'settle_txid': txid});
        } catch (_) {}
      }
      return txid;
    } finally {
      await courier?.close();
    }
  }
}
