import 'site_link.dart';

/// Dependencies keep the paired approval flow testable without loading native code.
class SiteMessage {
  SiteMessage({
    required this.mnemonic,
    required this.isUnlocked,
    required this.address,
    required this.sign,
    required this.approve,
  });
  final Future<String?> Function() mnemonic;
  final bool Function() isUnlocked;
  final Future<String> Function(String) address;
  final Future<({String address, String signature})> Function(String, String)
  sign;
  final Future<bool> Function(SiteApproval) approve;

  static const invalid =
      'message must be one line of text of at most 1000 characters';
  static const explanation =
      'This proves the wallet is yours. It moves no coins.';

  Future<Map<String, String>> request(String site, Object? message, {String? claims}) async {
    if (message is! String ||
        message.trim().isEmpty ||
        message.length > 1000 ||
        RegExp(
          r'[\u0000-\u001f\u007f-\u009f\u200b-\u200f\u2028-\u202e\u2060-\u2069\ufeff]',
        ).hasMatch(message)) {
      throw StateError(invalid);
    }
    void requireUnlocked() {
      if (!isUnlocked()) throw StateError('the wallet is locked');
    }

    requireUnlocked();
    final phrase = await mnemonic();
    if (phrase == null || phrase.isEmpty) {
      throw StateError('the wallet is locked');
    }
    final displayed = await address(phrase);
    requireUnlocked();
    final approved = await approve(
      SiteApproval('Sign a message for $site?', explanation, [
        ('Site', site),
        (SiteLinkWords.saysItIs, claims == null || claims.isEmpty ? SiteLinkWords.noAddress : claims),
        ('Message', message),
        ('Address', displayed),
      ]),
    );
    requireUnlocked();
    if (!approved) {
      throw StateError(SiteLinkWords.rejected);
    }
    Future<void> check() async {
      requireUnlocked();
      if (await mnemonic() != phrase ||
          await address(phrase) != displayed ||
          await mnemonic() != phrase) {
        requireUnlocked();
        throw StateError('the wallet changed; request a new approval');
      }
      requireUnlocked();
    }

    await check();
    final signed = await sign(phrase, message);
    await check();
    if (signed.address != displayed) {
      throw StateError('the signing address changed');
    }
    return {'address': displayed, 'signature': signed.signature};
  }
}
