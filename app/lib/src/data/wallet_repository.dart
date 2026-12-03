import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:local_auth/local_auth.dart';
import 'package:path_provider/path_provider.dart';
import 'prefs.dart';
import 'hidden_assets.dart' show HiddenAssets;
import 'secure_store.dart';
import 'store_log.dart';
import 'stored_registry.dart';
import 'trade_slots.dart' show setAsideAllCopies, stampOwners;
export 'stored_registry.dart' show kWalletPresentKey;

/// A marker, outside the secure store, that this phone holds a wallet: written `true` when a wallet
/// is read or saved, `false` when it is removed. With it, a session in which the secure store cannot
/// be opened (the phrase reads as missing) is told apart from a phone with no wallet.

/// Written at every sync and cleared when a wallet is removed: on an install from before
/// [kWalletPresentKey], a wallet that synced is known by it.
const _kBalancesCache = kCacheBalancesKey;


/// Owns the non-custodial secret and the app-lock state.
///
/// The mnemonic lives only in platform secure storage (Android Keystore-backed
/// EncryptedSharedPreferences / iOS Keychain). It is read out transiently for
/// derivation/signing and never cached in this object.
class WalletRepository extends ChangeNotifier {
  WalletRepository._();
  static final WalletRepository instance = WalletRepository._();

  static const _kMnemonic = kMnemonicKey;
  static const _kLockEnabled = kLockEnabledKey;

  final _storage = kSecureStorage;
  final LocalAuthentication _auth = LocalAuthentication();

  bool loading = true;
  bool hasWallet = false;
  bool unlocked = false;
  bool lockEnabled = false; // opt-in app lock (off by default)

  /// This phone may hold a wallet whose phrase the secure store cannot read now: the app shows that
  /// ("Close Ambra and open it again", and a restore that warns it replaces the wallet), and creates or
  /// overwrites nothing.
  bool storageUnavailable = false;

  /// Whether the storage screen offers to set the wallet up again: earned by failed starts that span a
  /// phone restart ([FailureLedger]); until then it says to restart the phone.
  bool canSetUpAgain = false;

  /// The store opened but the phrase in it cannot be read: other values still read. Restoring from the
  /// phrase is the way out; nothing is set aside.
  bool phraseUnreadable = false;

  /// Closes the app (tests replace it).
  static void Function() exitApp = () => exit(0);

  /// Where the core keeps each wallet's scan store (`<support>/<network>/enc_cache/<id>/`); tests
  /// point it elsewhere.
  static Future<String> Function() supportDir = () async => (await getApplicationSupportDirectory()).path;

  /// Whether this phone may hold a wallet, from what is kept outside the secure store. The marker
  /// decides once written. Before it (every install from an earlier version): the balances cache,
  /// written at every sync; or a wallet scan store that was never synced, which the core creates the
  /// first time it builds a wallet, before any network answer (every version from 0.7.9). A wallet
  /// removed after syncing leaves files in its scan store and no cache, so it does not count.
  static Future<bool> walletMayExist() async {
    final p = await Prefs.getInstance();
    final marker = p.getBool(kWalletPresentKey);
    if (marker != null) return marker;
    if (p.containsKey(_kBalancesCache)) return true;
    return unsyncedScanStoreExists();
  }

  /// Any wallet scan store at all: a wallet was built on this phone at some time.
  static Future<bool> anyScanStoreExists() async {
    try {
      final root = Directory(await supportDir());
      if (!root.existsSync()) return false;
      for (final net in root.listSync().whereType<Directory>()) {
        final cache = Directory('${net.path}/enc_cache');
        if (cache.existsSync() && cache.listSync().whereType<Directory>().isNotEmpty) return true;
      }
    } catch (_) {}
    return false;
  }

  /// A wallet scan store that holds no file: a wallet built and never synced.
  static Future<bool> unsyncedScanStoreExists() async {
    try {
      final root = Directory(await supportDir());
      if (!root.existsSync()) return false;
      for (final net in root.listSync().whereType<Directory>()) {
        final cache = Directory('${net.path}/enc_cache');
        if (!cache.existsSync()) continue;
        for (final w in cache.listSync().whereType<Directory>()) {
          if (w.listSync(recursive: true).whereType<File>().isEmpty) return true;
        }
      }
    } catch (_) {}
    return false;
  }

  /// Decides this session's secure store ([SecureSession.state]) and whether a wallet is here, before
  /// any write of the session. Never throws. The store opened this session when, in this order:
  /// 1. the phrase reads back; or the upgrade's check value reads back (only the encrypted store holds
  ///    either);
  /// 2. it did NOT open when the check value was confirmed at an earlier start and does not read now;
  /// 3. with no check value ever confirmed, the plugin's file decides ([StoreFile]): encrypted entries
  ///    on disk that the plugin did not return mean it did not open;
  /// 4. with no verdict from the file, a wallet that may be here ([walletMayExist]) and does not read
  ///    means it did not open.
  /// The storage screen needs positive evidence of a store that did not open, or a refused read; with
  /// none, there is no wallet here and the welcome screen offers Create.
  Future<void> load() async {
    var refused = false;
    var has = false;
    try {
      has = ((await _storage.read(key: _kMnemonic)) ?? '').isNotEmpty;
    } catch (_) {
      refused = true;
    }
    var lock = false;
    if (has) {
      try {
        lock = (await _storage.read(key: _kLockEnabled)) == '1';
      } catch (_) {
        refused = true;
        lock = true; // fail closed: the app lock is asked for
      }
    }
    bool? opened = has ? true : null;
    var fileOnly = false;
    // Proof that the ENCRYPTED store opened this session: the upgrade's check value, which only it holds,
    // reads back, or the plugin's file shows the encrypted entries were returned ([StoreFile]). A value
    // that merely reads proves nothing: a store that did not open falls back to the plugin's plain mode,
    // whose stale values can read with their own key.
    var encryptedOpened = false;
    if (refused || has) {
      try {
        encryptedOpened = await _storage.read(key: kOneModeCheckKey) == kOneModeCheckValue;
      } catch (_) {}
    }
    if (opened == null && !refused) {
      try {
        if (await _storage.read(key: kOneModeCheckKey) == kOneModeCheckValue) opened = encryptedOpened = true;
      } catch (_) {
        refused = true;
      }
    }
    if (opened == null && !refused) {
      final prefs = await Prefs.getInstance();
      if (prefs.getBool(kOneModeUpgradedKey) == true) {
        opened = false; // the check value was confirmed before and is not readable now
      } else {
        Set<String>? returned;
        try {
          returned = (await _storage.readAll()).keys.toSet();
        } catch (_) {
          refused = true;
        }
        if (returned != null) {
          switch (await StoreFile.check(returned)) {
            case StoreFileVerdict.didNotOpen:
              opened = false;
              // With no other sign of a wallet, the file alone may still be catching up with the
              // plugin's own move: such a start does not count toward the way out.
              fileOnly = !await walletMayExist();
            case StoreFileVerdict.opened:
              opened = encryptedOpened = true;
            case StoreFileVerdict.unknown:
              opened = await walletMayExist() ? false : null;
          }
        }
      }
    }
    // The open wallet is the one whose phrase reads; with none, no wallet is open.
    SecureSession.walletFp = null;
    if (has) {
      try {
        await (await Prefs.getInstance()).setBool(kWalletPresentKey, true);
        final phrase = await _storage.read(key: _kMnemonic);
        if (phrase != null) SecureSession.walletFp = HiddenAssets.fingerprintOf(phrase);
      } catch (_) {}
    }
    // A refused read leaves open whether the store opened: a store that did not open falls back to the
    // plugin's plain mode, whose old values can throw, or read. Only proof from the encrypted store itself
    // shows the phrase alone is lost to this session, and only then can a restore be written.
    phraseUnreadable = refused && !has && encryptedOpened;
    SecureSession.openedProven = encryptedOpened;
    SecureSession.state = refused
        ? SecureState.refused
        : opened == false
            ? SecureState.unavailable
            : SecureState.healthy;
    storageUnavailable = !has && SecureSession.state != SecureState.healthy;
    try {
      if (!storageUnavailable) {
        await FailureLedger.cleared('store');
        canSetUpAgain = false;
      } else if (phraseUnreadable) {
        canSetUpAgain = false;
      } else {
        canSetUpAgain = fileOnly ? await FailureLedger.earned('store') : await FailureLedger.failed('store');
      }
    } catch (_) {}
    hasWallet = has;
    lockEnabled = has && lock;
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
    await _storage.writePhrase(key: _kMnemonic, value: mnemonic.trim());
    final prefs = await Prefs.getInstance();
    await prefs.setBool(kWalletPresentKey, true);
    SecureSession.walletFp = HiddenAssets.fingerprintOf(mnemonic);
    // Another wallet's trades left on this phone are listed as that wallet's, never as this one's.
    try {
      await stampOwners(phrase: mnemonic.trim());
    } catch (e) {
      storeLog('owners: not sorted at the restore ($e) - the next start sorts them');
    }
    storageUnavailable = false;
    hasWallet = true;
    unlocked = true;
    notifyListeners();
  }

  /// The way out of a secure store that does not open again (a lost keystore key, a phone moved to
  /// another). Every trade record's file copy is set aside, where it is listed and can be resumed only
  /// by the person, and only into the wallet it belongs to; the plugin's file is moved aside (renamed,
  /// never deleted); everything the secure layer keeps outside the store is cleared; and the app closes,
  /// so the plugin cannot write its old map back. The next start finds an empty store, as on a fresh
  /// phone. Without the phrase, nothing on this phone can open the old wallet again.
  Future<void> setUpAgain() async {
    await setAsideAllCopies();
    final path = await StoreFile.path();
    if (path != null) {
      final stamp = utcStamp();
      for (final p in [path, '$path.bak']) {
        final f = File(p);
        if (f.existsSync()) f.renameSync('$p.set-aside-$stamp');
      }
    }
    await clearSecureLayerPrefs();
    storeLog('set up again: the secure store is set aside; Ambra closes');
    exitApp();
  }

  Future<void> removeWallet() async {
    await _storage.delete(key: _kMnemonic);
    await _storage.delete(key: _kLockEnabled);
    await (await Prefs.getInstance()).setBool(kWalletPresentKey, false);
    SecureSession.walletFp = null;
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
