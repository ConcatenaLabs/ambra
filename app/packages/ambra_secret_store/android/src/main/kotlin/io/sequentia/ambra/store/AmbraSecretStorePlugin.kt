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
        internal var opened: EnvelopeStore? = null

        fun root(context: Context) = File(context.filesDir, "secret_store")

        private val WRITES = setOf("build", "write", "delete", "setValueAside", "setStoreAside", "recoverAtStart", "importCommit", "removeWallet", "commit")
    }

    private lateinit var channel: MethodChannel
    internal lateinit var stores: StoreRoot
    private lateinit var worker: ExecutorService
    private lateinit var context: Context
    private lateinit var main: Handler

    /** Set by the engine that declares itself read-only; it then cannot change the store. */
    @Volatile private var readOnly = false

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        main = Handler(Looper.getMainLooper())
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
            } catch (e: CommitPending) {
                ({ result.error("commit_pending", e.message, null) })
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
    internal class NoStore : Exception("no store has been built")

    /** The current store: opened once per process, and answered not ready while the import runs. */
    private fun current(): EnvelopeStore = locked(File(stores.root, "lock")) {
        if (stores.importing()) throw NotReady()
        opened?.takeIf { it.isOpen } ?: (stores.openCurrent() ?: throw NoStore()).also { opened = it }
    }

    private fun name(call: MethodCall): String = call.argument<String>("name") ?: throw IllegalArgumentException("no name")

    internal fun handle(call: MethodCall): Any? {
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
            "commit" -> {
                // Several writes and deletes as one commit (EnvelopeStore.commit).
                val writes = call.argument<Map<String, String>>("writes") ?: emptyMap()
                val deletes = call.argument<List<String>>("deletes") ?: emptyList()
                current().commit(writes.mapValues { it.value.toByteArray(Charsets.UTF_8) }, deletes)
                null
            }
            "readOtherStore" -> locked(File(stores.root, "lock")) {
                // The values of a lower secure.* or an aside.* store that opens (for the start to bring
                // what it holds into the current store); null when it does not open.
                val dir = call.argument<String>("dir") ?: throw IllegalArgumentException("no dir")
                // values: what reads; unread: every value of it that does not (a damaged file, a name whose
                // read fails), so it is never marked brought in while something of it is not.
                val s = stores.others().firstOrNull { it.first == dir }?.second ?: return@locked null
                val values = LinkedHashMap<String, String>()
                val unread = ArrayList<String>()
                for (e in s.entries().filter { it.asideAt == null }) {
                    val n = e.name
                    if (n == null) {
                        unread += e.file
                        continue
                    }
                    when (val r = s.read(n)) {
                        is Read.Value -> values[n] = String(r.bytes, Charsets.UTF_8)
                        else -> unread += n
                    }
                }
                mapOf("values" to values, "unread" to unread)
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
                try {
                    stores.setCurrentAside()
                } finally {
                    opened = null
                }
            }
            "startFacts" -> locked(File(stores.root, "lock")) {
                // What the start reads from the store's own directories, every one opened when it can be.
                fun holds(store: EnvelopeStore): Map<String, Any?> {
                    val names = store.entries()
                    return mapOf(
                        "names" to names.filter { it.asideAt == null }.mapNotNull { it.name },
                        "asides" to names.filter { it.asideAt != null }.map { it.name ?: "" },
                        "damaged" to names.filter { it.damaged }.map { it.file },
                    )
                }
                val secure = stores.dirs(Kind.SECURE)
                val current: Map<String, Any?>? = if (secure.isEmpty()) null else try {
                    val s = current()
                    mapOf("opens" to true) + holds(s)
                } catch (e: NotReady) {
                    throw e
                } catch (e: Exception) {
                    // Any failure to open or list it: the current store does not open (row 8).
                    opened = null
                    mapOf("opens" to false, "why" to e.javaClass.simpleName)
                }
                mapOf(
                    "staging" to stores.dirs(Kind.STAGING).isNotEmpty(),
                    "secure" to secure.isNotEmpty(),
                    "aside" to stores.dirs(Kind.ASIDE).isNotEmpty(),
                    "importing" to stores.importing(),
                    "current" to current,
                    "others" to stores.others().map { (dir, s) ->
                        // A store that opens and then does not list is one that does not open.
                        val held = s?.let {
                            try {
                                holds(it)
                            } catch (_: Exception) {
                                null
                            }
                        }
                        if (held == null) mapOf("dir" to dir, "opens" to false) else mapOf("dir" to dir, "opens" to true) + held
                    },
                )
            }
            "removeWallet" -> locked(File(stores.root, "lock")) {
                // The CURRENT phrase and its lock setting, in one commit. Nothing else that may hold a phrase
                // is touched: kept phrases, the unread part, aside stores stay. The released app's files go
                // only where the store holds exactly their bytes. The marker is Dart's, after this.
                val s = current()
                s.commit(emptyMap(), listOf("ambra.mnemonic", "ambra.lock.enabled"))
                try {
                    KeptFiles.removeKept(s, AndroidReader.files(context))
                } catch (e: Exception) {
                    throw CommitPending("an earlier file could not be removed yet: ${e.javaClass.simpleName}")
                }
            }
            "pluginFileCount" -> AndroidReader.bytes(context).size
            "pluginFingerprints" -> AndroidReader.files(context).mapValues { fingerprint(readOrNull(it.value)) }
            "readPluginFiles" -> {
                // Read-only: what the released app left, for the value rule in Dart; from the files on the
                // phone, or [fromStore]: from the copies the current store keeps (KeptFiles).
                val r = if (call.argument<Boolean>("fromStore") == true) {
                    AndroidReader.read(context.packageName, KeptFiles.read(current()))
                } else {
                    AndroidReader.read(context)
                }
                mapOf(
                    "espOpens" to r.espOpens,
                    "present" to r.present,
                    "source" to r.source?.name,
                    "values" to r.found.filterIsInstance<Found.Value>().map { mapOf("name" to it.name, "esp" to it.esp, "value" to it.value, "moved" to it.moved) },
                    "unread" to r.found.filterIsInstance<Found.Unread>().map {
                        mapOf("name" to it.name, "stored" to it.storedName, "esp" to it.esp, "raw" to it.raw, "mayBePhrase" to it.mayBePhrase, "why" to it.why, "moved" to it.moved)
                    },
                    "mirrors" to r.mirrors,
                    "files" to r.files,
                )
            }
            "importCommit" -> locked(File(stores.root, "lock")) {
                // The import's writes: a new store built through staging with every value, `import.done` last,
                // under the importing state; the rename is the commit. A kill at any step leaves a staging
                // directory that the next start discards, and the import runs again (it only reads).
                // Every file of the released app's storage is kept whole in the store first (KeptFiles).
                @Suppress("UNCHECKED_CAST")
                val values = call.argument<Map<String, String>>("values") ?: throw IllegalArgumentException("no values")
                val done = call.argument<String>("done") ?: throw IllegalArgumentException("no done")
                stores.recoverAtStart()
                val files = AndroidReader.bytes(context)
                stores.beginImport()
                BuildHooks.step("importing")
                opened = stores.build(asImport = true) { s ->
                    for ((n, v) in KeptFiles.values(files)) {
                        s.write(n, v)
                        BuildHooks.step("file kept")
                    }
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
