import 'package:flutter/material.dart';
import '../data/api_client.dart';
import '../data/default_words.dart';
import '../theme/theme.dart';
import 'widgets.dart';

/// Each deposit address belongs to the selected asset. Never show a previous
/// asset's address while its replacement is loading or unavailable.
class RestrictedReceiveCard extends StatefulWidget {
  const RestrictedReceiveCard({
    super.key,
    required this.aid,
    required this.devMode,
    required this.assets,
    required this.depositAddress,
    required this.copy,
  });
  final String aid;
  final bool devMode;
  final List<OpenAmpAsset> assets;
  final Future<String?> Function(String) depositAddress;
  final void Function(String, String) copy;

  @override
  State<RestrictedReceiveCard> createState() => _RestrictedReceiveCardState();
}

class _RestrictedReceiveCardState extends State<RestrictedReceiveCard> {
  String? _asset, _address;
  bool _loading = false;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    _select(widget.assets.firstOrNull?.id);
  }

  @override
  void didUpdateWidget(RestrictedReceiveCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.aid != oldWidget.aid ||
        !widget.assets.any((a) => a.id == _asset)) {
      _select(widget.assets.firstOrNull?.id);
    }
  }

  Future<void> _select(String? id) async {
    final request = ++_request;
    setState(() {
      _asset = id;
      _address = null;
      _loading = id != null;
    });
    if (id == null) return;
    String? address;
    try {
      address = await widget.depositAddress(id);
    } catch (_) {
      /* show unavailable */
    }
    if (!mounted || request != _request) return;
    setState(() {
      _address = address;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final assets = {for (final a in widget.assets) a.id: a}.values.toList();
    final effectiveSelected = assets.any((a) => a.id == _asset) ? _asset : null;
    final asset = assets.where((a) => a.id == effectiveSelected).firstOrNull;
    return AmbraCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SectionLabel(widget.devMode ? 'Restricted assets (OpenAMP)' : DefaultWords.restrictedReceive),
          const SizedBox(height: 12),
          const Text(DefaultWords.restrictedLine, style: AmbraText.sub),
          const SizedBox(height: 12),
          const Text(DefaultWords.accountId, style: AmbraText.sub),
          SelectableText(
            widget.aid,
            style: AmbraText.mono.copyWith(fontSize: 14),
          ),
          SecondaryButton(
            label: widget.devMode ? 'Copy account id' : DefaultWords.copy,
            icon: Icons.copy,
            onPressed: () => widget.copy(widget.aid, widget.devMode ? 'Account id copied' : DefaultWords.addressCopied),
          ),
          if (assets.length > 1)
            DropdownButton<String>(
              key: const Key('restricted-asset-picker'),
              value: effectiveSelected,
              isExpanded: true,
              items: [
                for (final a in assets)
                  DropdownMenuItem(value: a.id, child: Text(a.ticker)),
              ],
              onChanged: _select,
            ),
          if (asset != null) ...[
            const SizedBox(height: 16),
            Text(DefaultWords.depositFor(asset.ticker), style: AmbraText.sub),
            if (_loading)
              const Text('Getting your deposit address…', style: AmbraText.sub)
            else if (_address == null) ...[
              const Text(
                'Deposit address unavailable. Try again.',
                style: AmbraText.sub,
              ),
              SecondaryButton(
                label: 'Try again',
                onPressed: () => _select(_asset),
              ),
            ] else ...[
              SelectableText(
                _address!,
                style: AmbraText.mono.copyWith(fontSize: 14),
              ),
              SecondaryButton(
                label: widget.devMode ? 'Copy deposit address' : DefaultWords.copy,
                icon: Icons.copy,
                onPressed: () => widget.copy(_address!, widget.devMode ? 'Deposit address copied' : DefaultWords.addressCopied),
              ),
            ],
          ],
        ],
      ),
    );
  }
}
