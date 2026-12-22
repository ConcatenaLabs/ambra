import 'dart:io' show Platform;

import 'package:ambra_secret_store/ambra_secret_store.dart';
import 'package:flutter/foundation.dart';
import 'package:local_auth/local_auth.dart';

import '../rust/api.dart' as core;
import 'app_store.dart';
import 'leaf_service.dart';
import 'lsp_device_auth.dart';
import 'pool_state.dart';
import 'record_mirror.dart';
import 'secret_import/phrase_acts.dart';
import 'secret_import/secret_start.dart';
import 'secret_import/start_rows.dart';
import 'wallet_switch.dart';

/// Owns the non-custodial secret and the app-lock state.
///
/// On Android the mnemonic lives in Ambra's own store (packages/ambra_secret_store), sealed under a key
/// that stays in the phone's keystore; on iOS in the Keychain. It is read out transiently for derivation
/// and signing and never cached in this object.
class WalletRepository extends ChangeNotifier {
  WalletRepository._();
  static final WalletRepository instance = WalletRepository._();

  static const _kMnemonic = 'ambra.mnemonic';
  static const _kLockEnabled = 'ambra.lock.enabled';

  final LocalAuthentication _auth = LocalAuthentication();

  bool loading = true;
  bool hasWallet = false;
  bool lockEnabled = false; // opt-in app lock (off by default)

  bool _unlocked = false;
  int _unlockSession = 0;

  /// Whether the wallet is open now. Every change of it, a lock or an unlock, starts a new
  /// [unlockSession].
  bool get unlocked => _unlocked;
  set unlocked(bool on) {
    if (on != _unlocked) _unlockSession++;
    _unlocked = on;
  }

  /// Counts every lock and every unlock: what began in one unlock session (a site's request) is
  /// never carried into the next, even when the wallet is unlocked again meanwhile.
  int get unlockSession => _unlockSession;

  /// The app-lock setting could not be read: the lock stays on, and the lock screen says why.
  bool lockUnreadable = false;

  /// Whether Restore and Create ask the one gate (on Android; a test sets it on the host).
  static bool gateNewPhrase = Platform.isAndroid;

  /// Whether the store's Android start and commit lifecycle runs (a test sets it on the host).
  static bool useSecretStart = Platform.isAndroid;

  /// Derives the staking public key for a mnemonic when clearing a removed wallet's pool notes.
  /// Defaults to [core.stakerPublicKey]; a test sets its own to avoid loading the native library.
  static Future<String?> Function(String mnemonic)? stakerKeyOf;

  /// Opens the pool-note store when clearing a removed wallet's notes (a test sets its own).
  @visibleForTesting
  static Future<NoteStore> Function() openNotes = PrefsNoteStore.open;

  static Future<String?> _stakerKey(String mnemonic) async {
    try {
      final fn = stakerKeyOf;
      return fn != null ? await fn(mnemonic) : await core.stakerPublicKey(mnemonic: mnemonic);
    } catch (_) {
      return null;
    }
  }

  /// Android: what the store's start found and decided (design §6). Null elsewhere.
  StartOutcome? start;

  /// Android: settles the store before anything reads it: staging, the one import of the earlier
  /// storage, a fresh phone's first store. Call first, before the node settings or prices load.
  Future<void> prepareStore({bool continueWithout = false}) async {
    if (!useSecretStart) return;
    start = await SecretStart.runSafely(continueWithout: continueWithout, clearStoreLedger: false);
    debugPrint('[store] start: row ${start!.row.number} ${start!.row.acts.map((a) => a.name).join(',')}');
  }

  /// Whether the start leaves a screen of its own to the person (rows 4, 8, 9, 10, 12), before any wallet.
  bool get storageScreen => start != null && const {4, 8, 9, 10, 12}.contains(start!.row.number);

  Future<void> load() async {
    try {
      if (useSecretStart) {
        hasWallet = start?.row.number == 13;
      } else {
        start = null;
        try {
          hasWallet = (await AppStore.instance.read(_kMnemonic)) != null;
        } on StoreUnreadable {
          // Never "no wallet" (that would offer Create over a phrase the keychain holds): the storage screen.
          final two = await FailureLedger.failed('store');
          start = StartOutcome(
            StartRow(8, {Act.restart, if (two) Act.setUpAgain}),
            const StartFacts(secure: true, store: StoreState.unavailable),
          );
          hasWallet = false;
        }
      }
      lockUnreadable = false;
      try {
        lockEnabled = hasWallet && (await AppStore.instance.read(_kLockEnabled)) == '1';
      } on StoreUnreadable {
        lockEnabled = hasWallet; // a lock setting that cannot be read leaves the lock on
        lockUnreadable = hasWallet;
      }
      if (start?.row.number != 8) {
        await FailureLedger.cleared('store');
      }
      // Locked on cold start only if a wallet exists AND the user opted into the
      // app lock; otherwise the wallet opens directly.
      unlocked = !(hasWallet && lockEnabled);
    } catch (e) {
      debugPrint('[store] post-start load failed: $e');
      final two = await FailureLedger.failed('store');
      var opens = false;
      try {
        opens = await PhraseActs.storeOpens();
      } catch (_) {}
      start = StartOutcome(
        StartRow(8, {Act.restart, if (opens) Act.tryAgain, if (two && !opens) Act.setUpAgain}),
        StartFacts(secure: true, store: two ? StoreState.unavailableTwoBoots : StoreState.unavailable),
        importError: '$e',
      );
      hasWallet = false;
      lockEnabled = false;
      unlocked = false;
    }
    loading = false;
    notifyListeners();
  }

  /// Runs the store's start again (Try again, a pick made, a phrase restored) and reloads. Never leaves the
  /// spinner up: a start that fails is the storage screen's row 8.
  Future<void> restart({bool continueWithout = false}) async {
    loading = true;
    hasWallet = false;
    notifyListeners();
    try {
      await prepareStore(continueWithout: continueWithout);
      await load();
    } catch (e) {
      debugPrint('[store] restart failed: $e');
      final two = await FailureLedger.failed('store');
      var opens = false;
      try {
        opens = await PhraseActs.storeOpens();
      } catch (_) {}
      start = StartOutcome(
        StartRow(8, {Act.restart, if (opens) Act.tryAgain, if (two && !opens) Act.setUpAgain}),
        StartFacts(secure: true, store: two ? StoreState.unavailableTwoBoots : StoreState.unavailable),
        importError: '$e',
      );
      hasWallet = false;
      lockEnabled = false;
      unlocked = false;
      loading = false;
      notifyListeners();
    }
  }

  /// Enable/disable the app lock. Disabling opens the wallet immediately.
  Future<void> setLockEnabled(bool on) async {
    if (lockUnreadable) {
      await AppStore.instance.setAside(_kLockEnabled);
      lockUnreadable = false;
    }
    await AppStore.instance.write(_kLockEnabled, on ? '1' : '0');
    lockEnabled = on;
    if (!on) unlocked = true;
    notifyListeners();
  }

  /// Read the mnemonic transiently (for derivation/signing). Never cached.
  Future<String?> readMnemonic() => AppStore.instance.read(_kMnemonic);

  /// A wallet is reported created, and the marker set, once the phrase's write has returned (on Android it
  /// is then on the disk).
  Future<void> persistNewWallet(String mnemonic) async {
    // Restore and Create change the phrase that drives the records: they ask the one gate first.
    if (gateNewPhrase) await PhraseActs.gate(PhraseAct.newPhrase, target: mnemonic);
    walletGeneration++;
    await AppStore.instance.write(_kMnemonic, mnemonic.trim());
    if (useSecretStart) {
      try {
        await WalletMarker.set();
      } catch (_) {
        // The phrase write has returned on disk; a marker failure does not undo it.
      }
      start = StartOutcome(const StartRow(13, {Act.openWallet}), start?.facts ?? const StartFacts());
    }
    try {
      await forgetOpenWallet();
    } catch (_) {}
    hasWallet = true;
    unlocked = true;
    notifyListeners();
  }

  /// Removing the wallet: its current phrase and lock setting. On Android every phrase kept on this phone
  /// stays (the screen says how many), and the next start shows them.
  Future<void> removeWallet() async {
    walletGeneration++;
    // Named now, while it can be read: its kept leaf figures and boards go once it is gone.
    String? removed;
    try {
      removed = (await readMnemonic())?.trim();
    } catch (_) {}
    if (useSecretStart) {
      String? removedKey;
      try {
        final phrase = (await readMnemonic()) ??
            (AppStore.instance is SecretStoreAppStore ? null : await SecretStore.read(_kMnemonic));
        if (phrase != null && phrase.trim().isNotEmpty) {
          removedKey = await _stakerKey(phrase.trim());
        }
      } catch (_) {}
      await PhraseActs.removeWallet();
      if (removedKey != null && removedKey.isNotEmpty) {
        try {
          await clearNotesForKey(await openNotes(), removedKey);
        } catch (_) {
          // The phrase removal has committed; a note-clear failure does not undo it.
        }
      }
    } else {
      await AppStore.instance.delete(_kMnemonic);
      await AppStore.instance.delete(_kLockEnabled);
      // Nothing of the removed wallet's pool steps stays for the next one.
      try {
        await clearNotes(await openNotes());
      } catch (_) {
        // The phrase removal has committed; a note-clear failure does not undo it.
      }
    }
    // The phrase is gone and the gate saw no funds in flight: no copy of a swap secret stays behind.
    try {
      await RecordMirror.wipeAll();
    } catch (_) {}
    try {
      await forgetOpenWallet();
    } catch (_) {}
    // After the leaf wallet closed, so nothing it was still reading is written back.
    try {
      await LeafService.wipeKept(removed);
    } catch (_) {}
    hasWallet = false;
    lockEnabled = false;
    unlocked = false;
    notifyListeners();
    if (useSecretStart) await restart();
  }

  void lock() {
    if (hasWallet && lockEnabled) {
      unlocked = false;
      // The keys that sign hosted-node requests are not kept across the lock.
      LspDeviceAuth.forget();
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
