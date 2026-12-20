import 'package:flutter/material.dart';
import 'pool_refusal.dart';
import 'pretty_error.dart';

/// Format an atom amount (integer string) to a human decimal string at the
/// given asset precision, with thousands separators and trimmed trailing zeros.
String formatAtoms(String atoms, int precision) {
  final neg = atoms.startsWith('-');
  final digits = neg ? atoms.substring(1) : atoms;
  final value = BigInt.tryParse(digits) ?? BigInt.zero;
  final sign = neg ? '-' : '';
  if (precision <= 0) return '$sign${groupThousands(value.toString())}';
  final base = BigInt.from(10).pow(precision);
  final whole = value ~/ base;
  final frac = (value % base).toString().padLeft(precision, '0').replaceFirst(RegExp(r'0+$'), '');
  final wholeStr = groupThousands(whole.toString());
  return frac.isEmpty ? '$sign$wholeStr' : '$sign$wholeStr.$frac';
}

/// How many decimals a human-readable summary shows for amounts of 1 or more.
const int kDisplayDecimals = 4;

/// An amount for people to READ (Balance rows, History rows, the Send "balance" line): amounts of
/// 1 or more are rounded to [kDisplayDecimals] places so trailing fee dust (249.99999997) reads
/// as 250. Amounts under 1 are kept exact, so a small balance never loses digits or shows as 0.
/// Never use this for an input field, Max fill, a spendable check or a review/confirmation:
/// those use [formatAtoms]. [displayIsExact] says whether the two agree (when not, offer the
/// exact figure in a tooltip).
String formatDisplayAtoms(String atoms, int precision) {
  if (precision <= kDisplayDecimals) return formatAtoms(atoms, precision);
  final neg = atoms.startsWith('-');
  final value = BigInt.tryParse(neg ? atoms.substring(1) : atoms) ?? BigInt.zero;
  final one = BigInt.from(10).pow(precision);
  if (value < one) return formatAtoms(atoms, precision);
  final step = BigInt.from(10).pow(precision - kDisplayDecimals);
  final rounded = ((value + step ~/ BigInt.two) ~/ step) * step;
  return formatAtoms('${neg ? '-' : ''}$rounded', precision);
}

/// True when [formatDisplayAtoms] shows the amount without rounding anything off.
bool displayIsExact(String atoms, int precision) =>
    formatDisplayAtoms(atoms, precision) == formatAtoms(atoms, precision);

/// Wraps [child] in a tooltip carrying the exact figure, only when the display rounded it.
/// Inside a tappable row pass [preserveRowTap] so a normal tap still reaches the row's own
/// handler; the exact figure is then shown on long-press (and in the row's opened detail).
Widget exactAmountTip(String atoms, int precision, String ticker, Widget child, {bool preserveRowTap = false}) {
  if (displayIsExact(atoms, precision)) return child;
  return Tooltip(
      message: 'Exact: ${formatAtoms(atoms, precision)} $ticker',
      triggerMode: preserveRowTap ? TooltipTriggerMode.longPress : TooltipTriggerMode.tap,
      child: child);
}

/// Parse a human decimal string to atoms at [precision]. Returns null on invalid
/// input or too many decimal places.
BigInt? parseAtoms(String input, int precision) {
  final s = input.trim().replaceAll(',', '');
  if (s.isEmpty || !RegExp(r'^\d*\.?\d*$').hasMatch(s)) return null;
  final parts = s.split('.');
  if (parts.length > 2) return null;
  final whole = parts[0].isEmpty ? '0' : parts[0];
  var frac = parts.length == 2 ? parts[1] : '';
  if (frac.length > precision) return null;
  frac = frac.padRight(precision, '0');
  return BigInt.tryParse(whole + frac);
}

/// Map a raw core/network error to a short, user-friendly message. Transient
/// connectivity failures (the common case on a flaky link) become a calm
/// "retry" message rather than a wall of Reqwest/hyper internals.
///
/// A refusal ([refusalText]) is shown as written, before anything else: it says why, in plain
/// words, and is never a connection fault. The bare word "network" is not taken for one either:
/// refusals speak of the network's fees.
String friendlyError(Object e, {bool pullToRefresh = true}) {
  final refused = refusalText(e);
  if (refused != null) return refused;
  final low = e.toString().toLowerCase();
  const net = ['reqwest', 'connectionaborted', 'connection abort', 'connectionreset',
    'connect', 'timed out', 'timeout', 'dns', 'network is unreachable', 'unreachable', 'broken pipe', 'os { code'];
  if (net.any(low.contains)) {
    return pullToRefresh
        ? "Couldn't reach the network. Check your connection and pull down to retry."
        : "Couldn't reach the network. Check your connection and try again.";
  }
  // Anything else as the web wallet's plainErr says it: a shortfall or a node's refusal in words.
  final s = plainErr(e);
  return s.length > 160 ? '${s.substring(0, 160)}…' : s;
}

String groupThousands(String intStr) {
  final out = StringBuffer();
  for (var i = 0; i < intStr.length; i++) {
    if (i > 0 && (intStr.length - i) % 3 == 0) out.write(',');
    out.write(intStr[i]);
  }
  return out.toString();
}
