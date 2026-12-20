import '../rust/api.dart';

/// Fail closed before review and again before signing.
void verifyRestrictedEffects(EnclaveSpendEffects effects) {
  if (effects.anyConfidential ||
      effects.outputs.any((o) => o.asset == null || o.value == null)) {
    throw StateError(
      'This transfer cannot be signed because it contains confidential outputs whose asset or amount cannot be verified.',
    );
  }
  final balances = <String, BigInt>{};
  void add(String? asset, BigInt? value, bool input) {
    if (asset == null ||
        asset.isEmpty ||
        value == null ||
        value < BigInt.zero) {
      throw StateError(
        'This transfer cannot be signed: an asset or amount cannot be verified.',
      );
    }
    balances[asset] =
        (balances[asset] ?? BigInt.zero) + (input ? value : -value);
  }

  if (effects.inputs.isEmpty || effects.outputs.isEmpty) {
    throw StateError(
      'This transfer cannot be signed: missing inputs or outputs.',
    );
  }
  for (final i in effects.inputs) {
    add(i.asset, i.value, true);
  }
  for (final o in effects.outputs) {
    add(o.asset, o.value, false);
  }
  if (balances.values.any((v) => v != BigInt.zero)) {
    throw StateError(
      'This transfer cannot be signed: input and output amounts do not balance.',
    );
  }
}
