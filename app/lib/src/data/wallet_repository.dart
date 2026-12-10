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

  /// The storage screen shows and no file of the plugin's is there (neither its main file nor its
  /// backup, or the path is unknown): such a start never counts toward Set up again, which renames
  /// those files aside and would have nothing to move. A file that is there but cannot be read is an
  /// ordinary failed start, which counts.
  bool storageUnchecked = false;

  /// The wallet marker says a wallet was here, the store holds no phrase, and nothing says the store
  /// did not open: the welcome screen offers Restore first, and says the wallet is no longer there.
  bool walletWasHere = false;

  /// A new or restored phrase was not saved because the store could not be proven open first
  /// ([persistNewWallet]): the storage screen says so.
  bool phraseNotSaved = false;

  /// A value proved the encrypted store open, and the phrase in it cannot be read. Restoring from the
  /// phrase is the way out, written over it; nothing is set aside.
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
  /// any write of the session. Never throws.
  ///
  /// The proof that the encrypted store is open: a value read back whose key has no entry in the
  /// plugin's plain store ([StoreFile.plainNames]). The plugin answers a read from its encrypted store
  /// or, where that did not open, from its plain store, and there only under a key with a plain entry
  /// (`FlutterSecureStorage.java:72-79`, `FlutterSecureStoragePlugin.java:144-153`). A value whose key
  /// has a plain entry proves nothing. Once the encrypted store fails to open, the plugin stays in its
  /// plain store for its life (`FlutterSecureStorage.java:56-58`, `:168-176`), so a read that proves it
  /// open shows that every read before it was answered by the encrypted store too. The phrase is read
  /// first, so with a proof, the phrase as read (a value, refused, or absent) is the encrypted store's.
  /// - Proven: a phrase that reads is the wallet; a refused phrase is offered a restore, written over
  ///   it; no phrase is no wallet, and the welcome screen offers Create. Writes are allowed.
  /// - Not proven, with nothing read, nothing refused, and no sign of a store that did not open (a check
  ///   value confirmed at an earlier start, the plugin's file, [walletMayExist]): nothing is kept that a
  ///   write could replace, and the welcome screen offers Create.
  /// - Otherwise not proven: nothing read is kept, nothing is written, and the storage screen asks to
  ///   close Ambra, then, once that has failed in two boots, offers Set up again.
  Future<void> load() async {
    var refused = false;
    var phraseRefused = false;
    String? phrase;
    try {
      phrase = await _storage.read(key: _kMnemonic);
    } catch (_) {
      refused = phraseRefused = true;
    }
    final plain = await StoreFile.plainNames();
    var proven = false;
    var readSome = false;
    void saw(String key, String? value) {
      if ((value ?? '').isEmpty) return;
      readSome = true;
      if (plain != null && !plain.contains(key)) proven = true;
    }

    saw(_kMnemonic.name, phrase);
    final phraseReads = (phrase ?? '').isNotEmpty;
    var lock = false;
    if (phraseReads) {
      try {
        final v = await _storage.read(key: _kLockEnabled);
        lock = v == '1';
        saw(_kLockEnabled.name, v);
      } catch (_) {
        refused = true;
        lock = true; // fail closed: the app lock is asked for
      }
    }
    try {
      saw(kOneModeCheckKey.name, await _storage.read(key: kOneModeCheckKey));
    } catch (_) {
      refused = true;
    }
    // Any other value of the store; where one cannot be read, every key of the registry alone.
    Map<String, String>? all;
    if (!proven) {
      try {
        all = await _storage.readAll();
      } catch (_) {
        refused = true;
        for (final k in kSecureKeysBesidesPhrase) {
          try {
            saw(k.name, await _storage.read(key: k));
          } catch (_) {}
          if (proven) break;
        }
      }
      all?.forEach(saw);
    }
    bool? opened = proven ? true : null;
    if (!proven && !refused) {
      if (readSome) {
        // Values read, each under a key the plain store also holds, or the file could not be read:
        // they may all be the plain store's.
        opened = false;
      } else if ((await Prefs.getInstance()).getBool(kOneModeUpgradedKey) == true) {
        opened = false; // the check value was confirmed before and is not readable now
      } else {
        switch (await StoreFile.check((all ?? const {}).keys.toSet())) {
          case StoreFileVerdict.didNotOpen:
            opened = false;
          case StoreFileVerdict.opened:
            opened = true;
          case StoreFileVerdict.unknown:
            opened = await walletMayExist() ? false : null;
        }
      }
    }
    // The open wallet is the one whose phrase reads from a store proved open; with none, no wallet is open.
    final has = proven && phraseReads;
    SecureSession.walletFp = null;
    if (has) {
      try {
        SecureSession.walletFp = HiddenAssets.fingerprintOf(phrase!);
        await (await Prefs.getInstance()).setBool(kWalletPresentKey, true);
      } catch (_) {}
    }
    phraseUnreadable = proven && phraseRefused;
    SecureSession.openedProven = proven;
    SecureSession.state = refused
        ? SecureState.refused
        : opened == false
            ? SecureState.unavailable
            : SecureState.healthy;
    storageUnavailable = !has && (phraseUnreadable || !proven && SecureSession.state != SecureState.healthy);
    storageUnchecked = storageUnavailable && !await StoreFile.exists();
    try {
      if (!storageUnavailable) {
        await FailureLedger.cleared('store');
        canSetUpAgain = false;
      } else if (phraseUnreadable || storageUnchecked) {
        canSetUpAgain = false;
      } else {
        canSetUpAgain = await FailureLedger.failed('store');
      }
    } catch (_) {}
    hasWallet = has;
    phraseNotSaved = false;
    try {
      walletWasHere = !has && !storageUnavailable && (await Prefs.getInstance()).getBool(kWalletPresentKey) == true;
    } catch (_) {
      walletWasHere = false;
    }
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

  /// Saves a new or restored wallet's phrase.
  /// On a store that no value proved open at this start (one that keeps nothing), the first write is
  /// never the phrase: the check value is written first, and only once it reads back and has reached
  /// the disk in the encrypted store, not as a plain entry ([StoreFile.landed]), is the store proven
  /// open and the phrase written. Otherwise the check value is removed, nothing more is written, the
  /// storage screen shows, and [StoreNotProven] is thrown.
  /// The wallet is reported saved, and the marker set, only once the phrase's write is durable on disk
  /// ([StoreFile.durable]); otherwise [WalletNotSavedYet] is thrown and the marker is left as it was.
  Future<void> persistNewWallet(String mnemonic) async {
    if (!SecureSession.openedProven) {
      final before = await StoreFile.snapshot();
      await _storage.write(key: kOneModeCheckKey, value: kOneModeCheckValue);
      String? back;
      try {
        back = await _storage.read(key: kOneModeCheckKey);
      } catch (_) {}
      if (back != kOneModeCheckValue || !await StoreFile.landed(kOneModeCheckKey.name, before)) {
        try {
          await _storage.delete(key: kOneModeCheckKey);
        } catch (_) {}
        SecureSession.state = SecureState.unavailable;
        storageUnavailable = true;
        phraseNotSaved = true;
        canSetUpAgain = false;
        storageUnchecked = false;
        storeLog('restore: the secure store could not be proven open - the phrase was not written');
        notifyListeners();
        throw const StoreNotProven();
      }
      SecureSession.openedProven = true;
    }
    final before = await StoreFile.snapshot();
    await _storage.writePhrase(key: _kMnemonic, value: mnemonic.trim());
    if (!await StoreFile.durable(before)) {
      storeLog('restore: the phrase did not reach the disk durably in time - not reported saved');
      throw const WalletNotSavedYet();
    }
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
    walletWasHere = false;
    hasWallet = true;
    unlocked = true;
    notifyListeners();
  }

  /// The way out of a secure store that does not open again (a lost keystore key, a phone moved to
  /// another). Every trade record's file copy is set aside, where it is listed and can be resumed only
  /// by the person, and only into the wallet it belongs to; the plugin's file is moved aside (renamed,
  /// never deleted); everything the secure layer keeps outside the store is cleared; and the app closes,
  /// so the plugin cannot write its old map back. The next start finds an empty store, as on a fresh
  /// phone. Without the phrase, Ambra cannot open the old wallet again.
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
    // No wallet is here now: the next start is a fresh phone's, whatever an earlier install's balances
    // cache or scan store says.
    await (await Prefs.getInstance()).setBool(kWalletPresentKey, false);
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

/// A new or restored phrase was not written: the store could not be proven open first.
class StoreNotProven implements Exception {
  const StoreNotProven();
  @override
  String toString() => kPhraseNotSavedMessage;
}

/// The phrase was written but has not reached the disk durably yet: the wallet is not reported saved.
class WalletNotSavedYet implements Exception {
  const WalletNotSavedYet();
  @override
  String toString() => kWalletNotSavedYetMessage;
}

/// Said where the store could not be proven open before the phrase ([StoreNotProven]).
const kPhraseNotSavedMessage =
    'In this session Ambra cannot confirm that its secure storage opened, so it did not save your recovery '
    'phrase. Keep the phrase, close Ambra and open it again.';

/// Said where the phrase's write has not become durable yet ([WalletNotSavedYet]).
const kWalletNotSavedYetMessage =
    'This wallet is not saved on this phone yet. Keep the recovery phrase you were shown, close Ambra and '
    'open it again.';
