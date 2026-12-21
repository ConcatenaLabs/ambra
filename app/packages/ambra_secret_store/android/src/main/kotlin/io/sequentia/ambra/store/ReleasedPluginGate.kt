package io.sequentia.ambra.store

import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * The earlier storage plugin (flutter_secure_storage 9.2.4) stays registered in every engine, because the
 * plugin list is the same on iOS, where it is still the store. On Android Ambra never calls it, and it must
 * never run there (ambra#300): every call of it, in either mode, first runs its `ensureInitialized`, which
 * loads its preference file through SharedPreferences, and in its encrypted mode then runs
 * `checkAndMigrateToEncrypted` (FlutterSecureStorage.java:149-171, 219-236). That move puts every
 * readable-name entry into the encrypted store with `target.edit().putString(key, value)`, over whatever the
 * encrypted store holds under that name, and deletes the readable one: a value an earlier version left in
 * the fallback store would replace the encrypted one, the recovery phrase included. In its other mode a call
 * may re-encrypt and rewrite the readable entries.
 *
 * Ambra reads those files only as text ([AndroidReader]); its import decides in Dart which copy is live and
 * keeps every other one. [close] answers every call on the plugin's channel with an error instead, so the
 * plugin never loads its preferences, never moves an entry and never writes a file or makes a key. Nothing is
 * moved, so nothing can be half moved: a kill at any point leaves both stores exactly as they were.
 *
 * [close] must run after the engine's plugins are registered (the plugin sets its own handler then; the last
 * handler set on a channel is the one called). `MainActivity` installs it in `configureFlutterEngine`, right
 * after `super.configureFlutterEngine` has run `GeneratedPluginRegistrant.registerWith(flutterEngine)`;
 * `LeafSyncWorker` installs it right after making its engine, before it calls `executeDartEntrypoint`.
 */
object ReleasedPluginGate {
    /** The plugin's channel (FlutterSecureStoragePlugin.java:40). */
    const val CHANNEL = "plugins.it_nomads.com/flutter_secure_storage"

    /** The error code every call is answered with. */
    const val REFUSED = "refused"

    const val WHY = "Ambra does not use the earlier storage plugin on Android; it reads its files only as text"

    /** Every call on the plugin's channel answered with [REFUSED]; nothing reaches the plugin. */
    object Refuse : MethodChannel.MethodCallHandler {
        override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
            result.error(REFUSED, WHY, call.method)
        }
    }

    /** Closes the plugin's channel on [messenger]: the plugin's own handler is replaced by [Refuse]. */
    fun close(messenger: BinaryMessenger) {
        MethodChannel(messenger, CHANNEL).setMethodCallHandler(Refuse)
    }
}
