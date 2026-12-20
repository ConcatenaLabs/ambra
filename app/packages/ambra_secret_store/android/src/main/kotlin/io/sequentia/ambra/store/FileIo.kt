package io.sequentia.ambra.store

import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import java.io.File
import java.io.IOException

/**
 * File access that tells "no such file" from every other failure, so no error is ever taken for absence.
 * `java.nio.file` says it exactly but exists on Android only from API 26; below that the errno of a stat
 * says it ([PosixIo]). The JVM of the host tests uses [NioIo].
 */
interface FileIo {
    /** The bytes, or null when the file does not exist; any other failure throws [StoreUnavailable]. */
    fun readOrNull(f: File): ByteArray?

    /** The entries, or none when the directory does not exist; any other failure throws [StoreUnavailable]. */
    fun listOrEmpty(dir: File): List<String>

    /** Removes the file or the empty directory when it exists; a failure throws [StoreUnavailable]. */
    fun deleteIfExists(f: File)
}

internal object Io {
    val impl: FileIo by lazy {
        val art = System.getProperty("java.vm.name") == "Dalvik"
        if (art && android.os.Build.VERSION.SDK_INT < 26) PosixIo else NioIo
    }
}

internal fun readOrNull(f: File): ByteArray? = Io.impl.readOrNull(f)

internal fun listOrEmpty(dir: File): List<String> = Io.impl.listOrEmpty(dir)

internal fun deleteIfExists(f: File) = Io.impl.deleteIfExists(f)

/** `java.nio.file`: the host's JVM, and Android from API 26. */
internal object NioIo : FileIo {
    override fun readOrNull(f: File): ByteArray? = try {
        java.nio.file.Files.readAllBytes(f.toPath())
    } catch (_: java.nio.file.NoSuchFileException) {
        null
    } catch (e: IOException) {
        throw StoreUnavailable("${f.name} does not read: ${e.javaClass.simpleName}")
    }

    override fun listOrEmpty(dir: File): List<String> = try {
        java.nio.file.Files.newDirectoryStream(dir.toPath()).use { s -> s.map { it.fileName.toString() } }
    } catch (_: java.nio.file.NoSuchFileException) {
        emptyList()
    } catch (e: IOException) {
        throw StoreUnavailable("${dir.name} does not list: ${e.javaClass.simpleName}")
    }

    override fun deleteIfExists(f: File) {
        try {
            java.nio.file.Files.deleteIfExists(f.toPath())
        } catch (e: IOException) {
            throw StoreUnavailable("${f.name} is not removed: ${e.javaClass.simpleName}")
        }
    }
}

/** Android below API 26: a stat's errno tells a missing file from every other failure. */
internal object PosixIo : FileIo {
    /** True when the path exists, false when it does not (ENOENT); any other errno throws. */
    private fun exists(f: File): Boolean = try {
        Os.stat(f.path)
        true
    } catch (e: ErrnoException) {
        if (e.errno == OsConstants.ENOENT) false else throw StoreUnavailable("${f.name}: stat fails, errno ${e.errno}")
    }

    override fun readOrNull(f: File): ByteArray? {
        if (!exists(f)) return null
        return try {
            f.readBytes()
        } catch (e: IOException) {
            throw StoreUnavailable("${f.name} does not read: ${e.javaClass.simpleName}")
        }
    }

    override fun listOrEmpty(dir: File): List<String> {
        if (!exists(dir)) return emptyList()
        return dir.list()?.toList() ?: throw StoreUnavailable("${dir.name} does not list")
    }

    override fun deleteIfExists(f: File) {
        if (exists(f) && !f.delete()) throw StoreUnavailable("${f.name} is not removed")
    }
}
