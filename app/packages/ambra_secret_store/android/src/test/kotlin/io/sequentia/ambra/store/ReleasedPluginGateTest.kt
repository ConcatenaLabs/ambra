package io.sequentia.ambra.store

import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.FlutterException
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.nio.ByteBuffer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/**
 * ambra#300: the earlier storage plugin's channel, closed. A messenger that keeps one handler per channel, the
 * last one set (as the engine's does), and delivers a call as Dart sends it.
 */
class ReleasedPluginGateTest {
    private class Messenger : BinaryMessenger {
        val handlers = LinkedHashMap<String, BinaryMessenger.BinaryMessageHandler>()

        override fun send(channel: String, message: ByteBuffer?) {}

        override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) {}

        override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {
            if (handler == null) handlers.remove(channel) else handlers[channel] = handler
        }

        /** A call as Dart sends it on [channel]; its reply as Dart reads it (a result, or a FlutterException). */
        fun call(channel: String, method: String, args: Any?): Any? {
            val message = StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method, args)).apply { flip() }
            var reply: ByteBuffer? = null
            handlers[channel]!!.onMessage(message) { reply = it }
            return StandardMethodCodec.INSTANCE.decodeEnvelope(reply!!.apply { flip() })
        }
    }

    /** What the plugin registers on its channel (FlutterSecureStoragePlugin.java:40-41), counting the calls it gets. */
    private class PluginStandIn(m: BinaryMessenger) {
        var reached = 0

        init {
            MethodChannel(m, ReleasedPluginGate.CHANNEL).setMethodCallHandler { _, r ->
                reached++
                r.success("the plugin ran: in its encrypted mode it would have moved every fallback entry")
            }
        }
    }

    private val esp = mapOf("encryptedSharedPreferences" to "true", "resetOnError" to "false")
    private val methods = listOf("read", "write", "readAll", "containsKey", "delete", "deleteAll")

    @Test fun every_call_of_the_plugin_is_refused_and_none_reaches_it() {
        val m = Messenger()
        val plugin = PluginStandIn(m) // registered first, as every engine registers its plugins
        ReleasedPluginGate.close(m)
        for (options in listOf(esp, mapOf("encryptedSharedPreferences" to "false"), emptyMap())) {
            for (method in methods) {
                try {
                    m.call(ReleasedPluginGate.CHANNEL, method, mapOf("key" to "ambra.mnemonic", "value" to "another phrase", "options" to options))
                    fail("$method was answered")
                } catch (e: FlutterException) {
                    assertEquals(ReleasedPluginGate.REFUSED, e.code)
                    assertEquals(method, e.details)
                }
            }
        }
        assertEquals("not one call reached the plugin", 0, plugin.reached)
    }

    @Test fun only_the_plugins_channel_is_closed() {
        val m = Messenger()
        var other = 0
        MethodChannel(m, "ambra/secret_store").setMethodCallHandler { _, r -> other++; r.success(null) }
        ReleasedPluginGate.close(m)
        assertEquals(setOf("ambra/secret_store", ReleasedPluginGate.CHANNEL), m.handlers.keys)
        assertEquals(null, m.call("ambra/secret_store", "read", mapOf("name" to "ambra.mnemonic")))
        assertEquals(1, other)
    }

    /** Why the gate is closed after the engine registers its plugins: a handler set later replaces it. */
    @Test fun a_gate_closed_before_the_plugin_registers_is_replaced_by_it() {
        val m = Messenger()
        ReleasedPluginGate.close(m)
        val plugin = PluginStandIn(m)
        assertTrue((m.call(ReleasedPluginGate.CHANNEL, "read", mapOf("key" to "k", "options" to esp)) as String).startsWith("the plugin ran"))
        assertEquals(1, plugin.reached)
        ReleasedPluginGate.close(m)
        try {
            m.call(ReleasedPluginGate.CHANNEL, "read", mapOf("key" to "k", "options" to esp))
            fail("answered after the gate")
        } catch (e: FlutterException) {
            assertEquals(ReleasedPluginGate.REFUSED, e.code)
        }
        assertEquals(1, plugin.reached)
    }
}
