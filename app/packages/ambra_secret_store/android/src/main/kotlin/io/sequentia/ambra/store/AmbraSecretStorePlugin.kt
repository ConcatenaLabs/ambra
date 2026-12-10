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
 * share [StoreLock] and the one opened store, and the file lock holds across processes. Attaching does
 * nothing on disk: the store is touched only when Dart calls it. Calls run off the main thread, because a
 * write waits for the disk. An engine that declares itself read-only (the background job's) is refused
 * every call that changes the store.
 */
class AmbraSecretStorePlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    companion object {
        const val CHANNEL = "ambra/secret_store"

        /** The store opened in this process, shared by every engine. */
        private var opened: EnvelopeStore? = null

        fun root(context: Context) = File(context.filesDir, "secret_store")

        private val WRITES = setOf("build", "write", "delete", "setValueAside", "setStoreAside", "recoverAtStart", "importCommit")
    }

    private lateinit var channel: MethodChannel
    private lateinit var stores: StoreRoot
    private lateinit var worker: ExecutorService
    private lateinit var context: Context
    private val main = Handler(Looper.getMainLooper())

    /** Set by the engine that declares itself read-only; it then cannot change the store. */
    @Volatile private var readOnly = false

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        BuildHooks.attach(context)
        stores = StoreRoot(root(context), KeystoreKeys, OsSyncer, step = BuildHooks::step)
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
            } catch (e: ImportFailed) {
                ({ result.error("import_failed", e.message, null) })
            } catch (e: Throwable) {
                ({ result.error("failed", "${e.javaClass.simpleName}: ${e.message}", null) })
            }
            main.post(reply)
        }
    }

    private class Damaged(name: String) : Exception("$name is damaged")
    private class NoStore : Exception("no store has been built")

    /** The current store: opened once per process, and answered not ready while the import runs. */
    private fun current(): EnvelopeStore = locked(File(stores.root, "lock")) {
        if (stores.importing()) throw NotReady()
        opened ?: (stores.openCurrent() ?: throw NoStore()).also { opened = it }
    }

    private fun name(call: MethodCall): String = call.argument<String>("name") ?: throw IllegalArgumentException("no name")

    private fun handle(call: MethodCall): Any? {
        if (readOnly && call.method in WRITES) throw Refused("this engine is read-only")
        return when (call.method) {
            "declareReadOnly" -> {
                readOnly = true
                null
            }
            "layout" -> locked(File(stores.root, "lock")) {
                Kind.entries.associate { it.name.lowercase() to stores.dirs(it) } + ("importing" to listOf(if (stores.importing()) 1 else 0))
            }
            "open" -> {
                current()
                null
            }
            "recoverAtStart" -> locked(File(stores.root, "lock")) {
                stores.recoverAtStart()
                opened = null
                null
            }
            "build" -> locked(File(stores.root, "lock")) {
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
            "entries" -> current().entries().map {
                mapOf("name" to it.name, "file" to it.file, "asideAt" to it.asideAt, "damaged" to it.damaged)
            }
            "setValueAside" -> {
                current().setValueAside(name(call))
                null
            }
            "setStoreAside" -> locked(File(stores.root, "lock")) {
                val n = stores.setCurrentAside()
                opened = null
                n
            }
            "readPluginFiles" -> {
                // Read-only: what the released app left, for the value rule in Dart.
                val r = AndroidReader.read(context)
                mapOf(
                    "present" to r.present,
                    "source" to r.source?.name,
                    "values" to r.found.filterIsInstance<Found.Value>().map { mapOf("name" to it.name, "esp" to it.esp, "value" to it.value) },
                    "unread" to r.found.filterIsInstance<Found.Unread>().map {
                        mapOf("name" to it.name, "stored" to it.storedName, "esp" to it.esp, "raw" to it.raw, "mayBePhrase" to it.mayBePhrase, "why" to it.why)
                    },
                    "mirrors" to r.mirrors,
                    "files" to r.files,
                )
            }
            "importCommit" -> locked(File(stores.root, "lock")) {
                // The import's writes: a new store built through staging with every value, `import.done` last,
                // under the importing state; the rename is the commit. A kill at any step leaves a staging
                // directory that the next start discards, and the import runs again (it only reads).
                @Suppress("UNCHECKED_CAST")
                val values = call.argument<Map<String, String>>("values") ?: throw IllegalArgumentException("no values")
                val done = call.argument<String>("done") ?: throw IllegalArgumentException("no done")
                stores.recoverAtStart()
                stores.beginImport()
                BuildHooks.step("importing")
                opened = stores.build(asImport = true) { s ->
                    for ((n, v) in values) {
                        s.write(n, v.toByteArray(Charsets.UTF_8))
                        BuildHooks.step("value written")
                    }
                    s.write("import.done", done.toByteArray(Charsets.UTF_8))
                    BuildHooks.step("done written")
                }
                stores.endImport()
                null
            }
            else -> throw IllegalArgumentException("no method ${call.method}")
        }
    }
}
