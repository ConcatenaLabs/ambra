// Why a trade with a resting offer did not start, in words: the web wallet's trade-refusal.js, in the
// same words and order (its docs/MESSAGES.md explains each). The left side is what SeqDEX's relay and
// its makers say; nothing was committed in any of them.

final List<(String, RegExp, String)> _rules = [
  for (final (kind, re, text) in const [
    ('size', r'partly_taken|exceeds active_amount', 'Someone else has just taken part of this offer, so less is left than you asked for. Check the amount still on offer and try again.'),
    ('gone', r'offer_filled|already (?:filled|taken)', 'Someone else has just taken this offer. Choose another one.'),
    ('busy', r'lift in progress|another lift is in flight|\bbusy\b', 'This offer is taken by another trade until it settles, usually after one Bitcoin block. Try again then.'),
    ('changed', r"stale_offer|draining|offer not found|not open|terms didn't match", 'This offer is no longer there: someone else took it, or its price has changed. Look at what is on offer now and try again.'),
    ('small', r'below_min_fill|amount_too_small', 'This amount is smaller than the offer accepts. Enter a larger one.'),
    ('late', r'confirmed in time|the lift: expired\b', 'The time to confirm ran out. Try again to get a fresh price.'),
    ('service', r'took the refund', 'The service that keeps your asset safe did not answer, so the sale did not start. Try again in a minute.'),
    ('lock', r'lock_failed|could not lock the asset', 'The seller could not set the asset aside just now. Try again in a minute.'),
    ('relay', r'WebSocket|\brelay\b.*(?:connect|socket)', 'The order book cannot be reached just now. Check your connection and try again.'),
    ('explorer', r'explorer (?:answered|did not answer)|SocketException|Connection (?:refused|reset|closed)|EsploraHttp|error sending request', 'The wallet cannot read the network just now. Check your connection and try again in a minute.'),
    ('silent', r'timed? ?out|timeout|no response|closed before|respond in time', 'The other side did not answer. Try again in a moment, or choose another offer.'),
  ])
    (kind, RegExp(re, caseSensitive: false), text),
];

/// What the refusal [e] means, or null when it is none of these.
({String kind, String text})? tradeRefusal(Object? e) {
  final m = '$e';
  for (final (kind, re, text) in _rules) {
    if (re.hasMatch(m)) return (kind: kind, text: text);
  }
  return null;
}
