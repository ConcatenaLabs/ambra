package io.sequentia.ambra.store

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.system.Os
import android.system.OsConstants
import java.io.File
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * The stores' wrapping keys: keystore AES-256-GCM, with no user authentication, no StrongBox and no
 * unlocked-device requirement, because the background job runs while the phone is locked.
 */
object KeystoreKeys : KeyMaker {
    private fun keyStore() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    override fun get(alias: String): Wrapper? {
        val key = keyStore().getKey(alias, null) as? SecretKey ?: return null
        return GcmWrapper(key)
    }

    /** Called only when [get] gave none: the store never generates under an alias that exists. */
    override fun make(alias: String): Wrapper {
        check(!keyStore().containsAlias(alias)) { "a key is never made under an alias that exists" }
        val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        gen.init(
            KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build(),
        )
        return GcmWrapper(gen.generateKey())
    }

    class GcmWrapper(private val key: SecretKey) : Wrapper {
        override fun wrap(plain: ByteArray): ByteArray {
            val c = Cipher.getInstance("AES/GCM/NoPadding")
            c.init(Cipher.ENCRYPT_MODE, key)
            return c.iv + c.doFinal(plain)
        }

        override fun unwrap(blob: ByteArray): ByteArray {
            val c = Cipher.getInstance("AES/GCM/NoPadding")
            c.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, blob, 0, 12))
            return c.doFinal(blob, 12, blob.size - 12)
        }
    }
}

/** fsync(2) on a directory, as the platform offers it. */
val OsSyncer = Syncer { dir: File ->
    val fd = Os.open(dir.path, OsConstants.O_RDONLY, 0)
    try {
        Os.fsync(fd)
    } finally {
        Os.close(fd)
    }
}
