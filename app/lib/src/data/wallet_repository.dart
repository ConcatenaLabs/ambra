import 'package:flutter/foundation.dart';
import 'package:local_auth/local_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'secure_store.dart';

/// A marker, outside the secure store, that this phone holds a wallet. With it, a session in which
/// the secure store cannot be opened (the phrase reads as missing) is told apart from a phone with
/// no wallet.
const kWalletPresentKey = 'ambra.wallet.present';

/// Written only once a wallet has synced, and cleared when the wallet is removed: an install from
/// before [kWalletPresentKey] is known to hold a wallet by it.
const _kBalancesCache = 'ambra.cache.balances';

/// Owns the non-custodial secret and the app-lock state.
///
/// The mnemonic lives only in platform secure storage (Android Keystore-backed
/// EncryptedSharedPreferences / iOS Keychain). It is read out transiently for
/// derivation/signing and never cached in this object.
class WalletRepository extends ChangeNotifier {
  WalletRepository._();
  static final WalletRepository instance = WalletRepository._();

  static const _kMnemonic = 'ambra.mnemonic';
  static const _kLockEnabled = 'ambra.lock.enabled';

  final _storage = kSecureStorage;
  final LocalAuthentication _auth = LocalAuthentication();

  bool loading = true;
  bool hasWallet = false;
  bool unlocked = false;
  bool lockEnabled = false; // opt-in app lock (off by default)

  /// The phone holds a wallet (its marker says so) but the secure store cannot read the phrase: the
  /// app shows that, offers Retry and a restore from the phrase, and creates or overwrites nothing.
  bool storageUnavailable = false;

  /// Whether the marker (or, before it existed, the balances cache) says this phone holds a wallet.
  static Future<bool> walletMarked() async {
    final p = await SharedPreferences.getInstance();
    return p.getBool(kWalletPresentKey) == true || p.containsKey(_kBalancesCache);
  }

  /// True when a wallet is marked but its phrase cannot be read: the secure store did not open.
  static Future<bool> secureStorageUnavailable() async {
    if (!await walletMarked()) return false;
    try {
      return !await kSecureStorage.containsKey(key: _kMnemonic);
    } catch (_) {
      return true;
    }
  }

  Future<void> load() async {
    bool has;
    try {
      has = await _storage.containsKey(key: _kMnemonic);
    } catch (_) {
      has = false;
    }
    final marked = await walletMarked();
    if (has) await (await SharedPreferences.getInstance()).setBool(kWalletPresentKey, true);
    storageUnavailable = !has && marked;
    hasWallet = has;
    lockEnabled = has && (await _storage.read(key: _kLockEnabled)) == '1';
    // Locked on cold start only if a wallet exists AND the user opted into the
    // app lock; otherwise the wallet opens directly.
    unlocked = !(hasWallet && lockEnabled);
    loading = false;
    notifyListeners();
  }

  /// Enable/disable the app lock. Disabling opens the wallet immediately.
  Future<void> setLockEnabled(bool on) async {
    lockEnabled = on;
    await _storage.write(key: _kLockEnabled, value: on ? '1' : '0');
    if (!on) unlocked = true;
    notifyListeners();
  }

  /// Read the mnemonic transiently (for derivation/signing). Never cached.
  Future<String?> readMnemonic() => _storage.read(key: _kMnemonic);

  Future<void> persistNewWallet(String mnemonic) async {
    await _storage.write(key: _kMnemonic, value: mnemonic.trim());
    await (await SharedPreferences.getInstance()).setBool(kWalletPresentKey, true);
    storageUnavailable = false;
    hasWallet = true;
    unlocked = true;
    notifyListeners();
  }

  Future<void> removeWallet() async {
    await _storage.delete(key: _kMnemonic);
    await _storage.delete(key: _kLockEnabled);
    await (await SharedPreferences.getInstance()).remove(kWalletPresentKey);
    storageUnavailable = false;
    hasWallet = false;
    lockEnabled = false;
    unlocked = false;
    notifyListeners();
  }

  void lock() {
    if (hasWallet && lockEnabled) {
      unlocked = false;
      notifyListeners();
    }
  }

  /// Unlock with device biometrics/passcode. FAILS CLOSED: a cancelled prompt or
  /// an auth error leaves the wallet locked (the user retries) — the lock must
  /// never open itself. A device with NO screen lock at all has nothing to
  /// authenticate against, so it opens (keeps the testnet preview usable on a
  /// bare emulator); real protection requires the user to set a device lock.
  Future<bool> authenticate({String reason = 'Unlock Ambra'}) async {
    try {
      final supported = await _auth.isDeviceSupported();
      if (!supported) return _grant(); // no device credential to enforce
      final ok = await _auth.authenticate(
        localizedReason: reason,
        options: const AuthenticationOptions(stickyAuth: true, biometricOnly: false),
      );
      return ok ? _grant() : false; // cancelled/failed → stay locked
    } catch (_) {
      return false; // auth error → stay locked, never fail open
    }
  }

  /// Whether the device can enforce the app lock (has a biometric/PIN/pattern).
  Future<bool> canEnforceLock() async {
    try {
      return await _auth.isDeviceSupported();
    } catch (_) {
      return false;
    }
  }

  /// Authorize a money-moving action. Unlike [authenticate], this FAILS CLOSED:
  /// any auth error or user denial returns false — a payment must never be
  /// signed without real authentication. Does not touch the app-lock state.
  /// (A device with no enrolled credential at all — e.g. a bare emulator — is
  /// allowed through, as this is a testnet build.)
  Future<bool> requirePaymentAuth() async {
    try {
      final supported = await _auth.isDeviceSupported();
      if (!supported) return true;
      return await _auth.authenticate(
        localizedReason: 'Authorize this payment',
        options: const AuthenticationOptions(stickyAuth: true, biometricOnly: false),
      );
    } catch (_) {
      return false;
    }
  }

  bool _grant() {
    unlocked = true;
    notifyListeners();
    return true;
  }
}
