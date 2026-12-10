package io.sequentia.ambra.store

import android.content.Context
import com.google.crypto.tink.Aead
import com.google.crypto.tink.integration.android.AndroidKeystoreAesGcm
import java.io.File
import java.security.KeyStore
import java.security.PrivateKey
import javax.crypto.Cipher
import javax.crypto.SecretKey

/**
 * Reads, on the phone, what the released app left: the storage plugin's two preference files (as text, with
 * their backups), the keystore keys they were sealed with (used, never made), and the six trade lists' plain
 * files. It writes nothing anywhere: no SharedPreferences, no plugin class, no key generation, no directory.
 */
object AndroidReader {
    private fun keyStore(): KeyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    fun prefs(context: Context, name: String) = File(context.dataDir, "shared_prefs/$name.xml")

    /** Where the released app's trade lists kept their plain files (path_provider's documents directory). */
    fun mirrorDir(context: Context) = File(context.dataDir, "app_flutter/trade-mirror")

    /** ESP's master key as Tink's Aead; when its alias is absent the ESP entries stay unread. */
    private fun espMaster(): Aead {
        if (!keyStore().containsAlias(PluginFormat.MASTER_ALIAS)) throw KeysetsUnread("the master key's alias is missing")
        return AndroidKeystoreAesGcm(PluginFormat.MASTER_ALIAS)
    }

    /** The older cipher's AES key: the wrapped key from the key file, unwrapped by the existing RSA key. */
    private fun legacyKey(packageName: String, wrappedB64: String): SecretKey {
        val key = keyStore().getKey(PluginFormat.rsaAlias(packageName), null) as? PrivateKey ?: throw LegacyUnread("the RSA key is missing")
        try {
            val c = Cipher.getInstance("RSA/ECB/PKCS1Padding", "AndroidKeyStoreBCWorkaround")
            c.init(Cipher.UNWRAP_MODE, key)
            return c.unwrap(PluginFormat.b64(wrappedB64), "AES", Cipher.SECRET_KEY) as SecretKey
        } catch (e: java.security.GeneralSecurityException) {
            throw LegacyUnread("the AES key does not unwrap: ${e.javaClass.simpleName}")
        }
    }

    /**
     * Everything the import needs. Throws [ImportFailed] when a plugin file is present and none parses; a
     * keystore error that is neither a missing key nor a failed decryption propagates (the import fails as a
     * whole and is tried again at the next start).
     */
    fun read(context: Context): PluginRead {
        val data = prefs(context, PluginFormat.DATA_FILE)
        val key = prefs(context, PluginFormat.KEY_FILE)
        val paths = listOf(data, File(data.path + ".bak"), key, File(key.path + ".bak"))
        val files = LinkedHashMap<String, String>()
        for (p in paths) files[p.name] = fingerprint(readOrNull(p))
        val mirrors = LinkedHashMap<String, String>()
        val dir = mirrorDir(context)
        for (f in listOrEmpty(dir).filter { it.endsWith(".json") }.sorted()) {
            val bytes = readOrNull(File(dir, f)) ?: continue
            files["trade-mirror/$f"] = fingerprint(bytes)
            mirrors[f.removeSuffix(".json")] = try {
                PluginFormat.utf8(bytes)
            } catch (_: Exception) {
                String(bytes, Charsets.ISO_8859_1) // kept as it is; it will not decode as a list
            }
        }
        val present = paths.any { files[it.name] != "absent" }
        if (!present) return PluginRead(false, null, emptyList(), mirrors, files)
        val chosen = PluginFiles.choose(data) ?: run {
            // Only the key file, or nothing that parses: nothing to read from the data file.
            if (files[data.name] == "absent" && files["${data.name}.bak"] == "absent") return PluginRead(true, null, emptyList(), mirrors, files)
            throw ImportFailed("the plugin's file does not parse")
        }
        val prefix = PluginFormat.PREFIX + "_"
        val hasEsp = chosen.doc.strings.keys.any { !it.startsWith(prefix) && it !in PluginFormat.ALGORITHM_NAMES }
        var espWhy = "no ESP entries"
        val esp = if (!hasEsp) null else try {
            EspDecoder(chosen.doc.strings, espMaster())
        } catch (e: KeysetsUnread) {
            espWhy = e.message ?: "the keysets do not open"
            null
        }
        var legacyWhy = "the wrapped AES key is missing"
        val wrapped = PluginFiles.choose(key)?.doc?.strings?.get(PluginFormat.WRAPPED_AES_NAME)
        val legacy = wrapped?.let {
            try {
                LegacyDecoder(legacyKey(context.packageName, it))
            } catch (e: LegacyUnread) {
                legacyWhy = e.message ?: "the older cipher's key is not available"
                null
            }
        }
        return PluginRead(true, chosen.source, ImportReader.read(chosen.doc, esp, legacy, espWhy, legacyWhy), mirrors, files)
    }
}
