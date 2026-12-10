package io.sequentia.ambra.store

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * The store as a Flutter plugin. Every engine registers it, the background job's included; the engines
 * are threads of one process and share [StoreLock] and the one opened store. Attaching does nothing on
 * disk: the store is touched only when Dart calls it. Calls run off the main thread, because a write
 * waits for the disk.
 */
class AmbraSecretStorePlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    companion object {
        const val CHANNEL = "ambra/secret_store"

        /** The store opened in this process, shared by every engine. */
        private var opened: EnvelopeStore? = null

        fun root(context: Context) = File(context.filesDir, "secret_store")
    }

    private lateinit var channel: MethodChannel
    private lateinit var stores: StoreRoot
    private lateinit var worker: ExecutorService
    private val main = Handler(Looper.getMainLooper())

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        stores = StoreRoot(root(binding.applicationContext), KeystoreKeys, OsSyncer)
        worker = Executors.newSingleThreadExecutor()
        channel = MethodChannel(binding.binaryMessenger, CHANNEL)
        channel.setMethodCallHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        worker.shutdown()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        worker.execute {
            val reply: () -> Unit = try {
                val value = handle(call)
                ({ result.success(value) })
            } catch (e: NotReady) {
                ({ result.error("not_ready", e.message, null) })
            } catch (e: StoreUnavailable) {
                ({ result.error("unavailable", e.message, null) })
            } catch (e: Refused) {
                ({ result.error("refused", e.message, null) })
            } catch (e: Damaged) {
                ({ result.error("damaged", e.message, null) })
            } catch (e: NoStore) {
                ({ result.error("no_store", e.message, null) })
            } catch (e: Throwable) {
                ({ result.error("failed", "${e.javaClass.simpleName}: ${e.message}", null) })
            }
            main.post(reply)
        }
    }

    private class Damaged(name: String) : Exception("$name is damaged")
    private class NoStore : Exception("no store has been built")

    private fun current(): EnvelopeStore = locked {
        if (StoreRoot.importing) throw NotReady()
        opened ?: (stores.openCurrent() ?: throw NoStore()).also { opened = it }
    }

    private fun name(call: MethodCall): String = call.argument<String>("name") ?: throw IllegalArgumentException("no name")

    private fun handle(call: MethodCall): Any? = when (call.method) {
        "layout" -> locked { Kind.entries.associate { it.name.lowercase() to stores.dirs(it) } }
        "open" -> {
            current()
            null
        }
        "build" -> locked {
            if (StoreRoot.importing) throw NotReady()
            stores.discardStaging()
            opened = stores.build()
            null
        }
        "read" -> when (val r = current().read(name(call))) {
            is Read.Value -> String(r.bytes, Charsets.UTF_8)
            Read.NoSuchValue -> null
            Read.Unavailable -> throw StoreUnavailable("${name(call)} does not read")
            Read.Damaged -> throw Damaged(name(call))
        }
        "write" -> {
            current().write(name(call), (call.argument<String>("value") ?: throw IllegalArgumentException("no value")).toByteArray(Charsets.UTF_8))
            null
        }
        "delete" -> {
            current().delete(name(call))
            null
        }
        "names" -> current().names()
        "setValueAside" -> {
            current().setValueAside(name(call))
            null
        }
        "setStoreAside" -> locked {
            val n = stores.setCurrentAside()
            opened = null
            n
        }
        else -> throw IllegalArgumentException("no method ${call.method}")
    }
}
