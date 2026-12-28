package app.tether.core

import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.ByteBuffer
import java.util.UUID
import java.util.concurrent.LinkedBlockingQueue
import kotlin.concurrent.thread

/** A pipe for opaque frames. */
interface Transport {
    val label: String
    fun send(frame: ByteArray)
    /** Blocks for the next frame. Throws when closed. */
    fun receive(): ByteArray
    /** Longest wait in `receive`, or 0 to wait forever. */
    fun timeout(ms: Int)
    fun close()
}

class TcpTransport(host: String, port: Int, timeoutMs: Int = 3000) : Transport {
    override val label = "Wi-Fi"
    private val socket = Socket().apply { tcpNoDelay = true; connect(InetSocketAddress(host, port), timeoutMs) }
    private val input = DataInputStream(socket.getInputStream().buffered(1 shl 17))
    private val outbox = LinkedBlockingQueue<ByteArray>()

    init {
        // Writing on its own thread means a slow network never blocks reading. Transfer windows bound the queue.
        thread(name = "tether-write", isDaemon = true) {
            try {
                val out = socket.getOutputStream().buffered(1 shl 17)
                while (true) {
                    val f = outbox.take()
                    if (f.isEmpty()) break
                    out.write(ByteBuffer.allocate(4).putInt(f.size).array()); out.write(f)
                    if (outbox.isEmpty()) out.flush()
                }
            } catch (_: IOException) { }
            runCatching { socket.close() }
        }
    }
    override fun send(frame: ByteArray) { outbox.put(frame) }
    override fun receive(): ByteArray {
        val n = input.readInt()
        if (n !in 1..65535) throw IOException("Bad frame")
        return ByteArray(n).also { input.readFully(it) }
    }
    override fun close() { outbox.put(ByteArray(0)); runCatching { socket.close() } }
    override fun timeout(ms: Int) { socket.soTimeout = ms }
}

/** An authenticated, encrypted session. `send*` must be called from one thread (the engine's). */
class Session(private val transport: Transport, identity: ByteArray, mode: Int, remoteKey: ByteArray, psk: ByteArray) {
    val label get() = transport.label
    val code: String
    val openedAt = System.currentTimeMillis()
    @Volatile var lastHeard = openedAt
    private val tx: CipherState
    private val rx: CipherState
    @Volatile private var closed = false

    init {
        try {
            transport.timeout(if (label == RELAY) 20_000 else 10_000)
            val hs = NoiseInitiator("tether/1".toByteArray() + mode.toByte(), identity, remoteKey)
            transport.send(byteArrayOf(mode.toByte()) + hs.writeMessage1())
            hs.readMessage2(transport.receive(), psk)
            code = hs.shortCode
            hs.split().let { tx = it.first; rx = it.second }
            transport.timeout(0)
        } catch (e: Exception) { transport.close(); throw e }
    }

    fun start(onMessage: (JSONObject) -> Unit, onData: (UUID, Long, ByteArray) -> Unit, onClose: () -> Unit) {
        thread(name = "tether-read", isDaemon = true) {
            val partial = ByteArrayOutputStream()
            try {
                while (!closed) {
                    val p = rx.open(transport.receive())
                    lastHeard = System.currentTimeMillis()
                    when (p[0].toInt()) {
                        0, 1 -> {
                            partial.write(p, 1, p.size - 1)
                            if (partial.size() > 32 shl 20) throw IOException("Message too large")
                            if (p[0].toInt() == 0) {
                                val text = partial.toString("UTF-8"); partial.reset()
                                onMessage(JSONObject(text))
                            }
                        }
                        2 -> {
                            val b = ByteBuffer.wrap(p, 1, p.size - 1)
                            val id = UUID(b.long, b.long); val off = b.long
                            onData(id, off, p.copyOfRange(25, p.size))
                        }
                        else -> throw IOException("Unknown frame")
                    }
                }
            } catch (_: Exception) { }
            close(); onClose()
        }
    }

    fun send(m: JSONObject) {
        if (closed) return
        val d = m.toString().toByteArray()
        var i = 0
        do {
            val n = minOf(MAX_PLAIN - 1, d.size - i)
            val f = ByteArray(n + 1)
            f[0] = if (i + n == d.size) 0 else 1
            d.copyInto(f, 1, i, i + n)
            transport.send(tx.seal(f))
            i += n
        } while (i < d.size)
    }

    fun sendData(id: UUID, offset: Long, d: ByteArray, n: Int) {
        if (closed) return
        transport.send(tx.seal(ByteBuffer.allocate(n + 25).put(2).putLong(id.mostSignificantBits).putLong(id.leastSignificantBits)
            .putLong(offset).put(d, 0, n).array()))
    }

    fun close() { closed = true; transport.close() }

    companion object {
        const val CONNECT = 0
        const val PAIR = 1
        const val RELAY = "Relay"
        const val CHUNK = 60 * 1024
        private const val MAX_PLAIN = 65535 - 16
    }
}
