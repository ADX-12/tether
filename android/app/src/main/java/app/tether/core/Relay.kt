package app.tether.core

import org.json.JSONObject
import org.json.JSONTokener
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI
import java.net.URL
import java.net.URLEncoder
import java.nio.ByteBuffer
import java.util.Base64
import java.util.concurrent.Executors
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.Semaphore
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

/** Received from the Mac over the encrypted channel. */
data class RelayConfig(val apiKey: String, val db: String, val uid: String, val refresh: String, val maxMb: Int, val auth: String?) {
    fun json() = JSONObject().put("apiKey", apiKey).put("db", db).put("uid", uid).put("refresh", refresh).put("maxMB", maxMb).put("auth", auth)
    companion object {
        fun of(j: JSONObject) = RelayConfig(j.getString("apiKey"), j.getString("db"), j.getString("uid"), j.getString("refresh"), j.optInt("maxMB", 100),
            if (j.isNull("auth")) null else j.getString("auth"))
    }
}

/** Minimal Firebase REST client. All calls block. */
class RelayClient(private val config: RelayConfig) {
    private var token: String? = null
    private var expires = 0L

    @Synchronized private fun token(): String {
        token?.let { if (System.currentTimeMillis() < expires) return it }
        val base = config.auth?.let { "$it/token" } ?: "https://securetoken.googleapis.com"
        val c = URL("$base/v1/token?key=" + enc(config.apiKey)).openConnection() as HttpURLConnection
        c.connectTimeout = 10_000; c.readTimeout = 20_000; c.requestMethod = "POST"; c.doOutput = true
        c.setRequestProperty("Content-Type", "application/json")
        c.outputStream.use { it.write(JSONObject().put("grant_type", "refresh_token").put("refresh_token", config.refresh).toString().toByteArray()) }
        if (c.responseCode != 200) { c.disconnect(); throw IOException("Firebase sign-in expired") }
        val j = JSONObject(c.inputStream.use { it.readBytes().decodeToString() })
        expires = System.currentTimeMillis() + (j.optString("expires_in", "3600").toLong() - 300) * 1000
        return j.getString("id_token").also { token = it }
    }
    @Synchronized fun forgetToken() { token = null }

    private fun url(path: String, silent: Boolean): URL {
        val u = URI(config.db)
        // Firebase accepts ID tokens only as this query parameter. The connection itself is HTTPS.
        val q = listOfNotNull(u.rawQuery, "auth=" + enc(token()), "print=silent".takeIf { silent }).joinToString("&")
        return URL("${u.scheme}://${u.rawAuthority}${u.rawPath.trimEnd('/')}/relay/${config.uid}/$path.json?$q")
    }

    fun write(method: String, path: String, body: String?) {
        val c = url(path, true).openConnection() as HttpURLConnection
        c.connectTimeout = 10_000; c.readTimeout = 30_000
        c.requestMethod = if (method == "PATCH") "POST" else method
        if (method == "PATCH") c.setRequestProperty("X-HTTP-Method-Override", "PATCH") // HttpURLConnection has no PATCH
        if (body != null) { val b = body.toByteArray(); c.doOutput = true; c.setFixedLengthStreamingMode(b.size); c.outputStream.use { it.write(b) } }
        val code = c.responseCode
        // Reading to the end lets the connection be reused.
        runCatching { (if (code < 400) c.inputStream else c.errorStream)?.use { it.readBytes() } }
        if (code == 401) forgetToken()
        if (code !in 200..299) throw IOException("The relay answered with error $code")
    }

    fun stream(path: String): HttpURLConnection = (url(path, false).openConnection() as HttpURLConnection).apply {
        connectTimeout = 10_000; readTimeout = 75_000 // Firebase sends keep-alive every 30 s
        setRequestProperty("Accept", "text/event-stream")
        if (responseCode == 401) forgetToken()
        if (responseCode != 200) { val r = responseCode; disconnect(); throw IOException("The relay answered with error $r") }
    }
    private fun enc(s: String) = URLEncoder.encode(s, "UTF-8")
}

/** Phone side of the relay: calls the Mac, then exchanges frames through two one-way mailboxes. */
class RelayTransport(private val client: RelayClient, private val tag: String) : Transport {
    override val label = Session.RELAY
    private val call = randomBytes(16).hex()
    private val base = "s/$tag/$call"
    private val inbox = LinkedBlockingQueue<ByteArray>()
    private val outbox = LinkedBlockingQueue<ByteArray>()
    private val pool = Executors.newFixedThreadPool(PARALLEL + 1) { Thread(it, "tether-relay").apply { isDaemon = true } }
    @Volatile private var closed = false
    @Volatile private var connection: HttpURLConnection? = null
    @Volatile private var wait = 0

    init {
        thread(name = "tether-relay-read", isDaemon = true) { read() }
        thread(name = "tether-relay-write", isDaemon = true) { write() }
        try { client.write("PUT", "calls/$tag/$call", "true") } catch (e: Exception) { close(); throw e }
    }

    override fun send(frame: ByteArray) { if (!closed) outbox.put(frame) }
    override fun timeout(ms: Int) { wait = ms }
    override fun receive(): ByteArray {
        val f = if (wait == 0) inbox.take() else inbox.poll(wait.toLong(), TimeUnit.MILLISECONDS) ?: throw IOException("The Mac did not answer")
        if (f.isEmpty()) { inbox.put(f); throw IOException("Relay closed") }
        return f
    }

    private fun write() {
        val slots = Semaphore(PARALLEL)
        var n = 0
        var budget = BURST; var at = System.nanoTime()
        while (true) {
            var f = outbox.take()
            val b = ByteArrayOutputStream()
            while (f.isNotEmpty()) {
                b.write(ByteBuffer.allocate(4).putInt(f.size).array()); b.write(f)
                if (b.size() >= BATCH) break
                f = outbox.poll() ?: break
            }
            if (b.size() > 0) {
                // Firebase allows 64 MB of writes a minute. Staying below it avoids errors halfway through a file.
                while (true) {
                    val now = System.nanoTime(); budget = minOf(BURST, budget + (now - at) / 1e9 * RATE); at = now
                    if (budget > 0 || closed) break
                    Thread.sleep(100)
                }
                val body = "\"" + Base64.getEncoder().encodeToString(b.toByteArray()) + "\""
                budget -= body.length
                val key = "%010d".format(n++)
                slots.acquire()
                pool.execute { try { put(key, body) } finally { slots.release() } }
            }
            if (f.isEmpty()) break
        }
        // Closing: let writes land and the Mac read them, then remove the mailbox.
        slots.acquire(PARALLEL)
        Thread.sleep(2_500)
        runCatching { client.write("DELETE", base, null) }
        runCatching { client.write("DELETE", "calls/$tag/$call", null) }
        pool.shutdown()
    }

    private fun put(key: String, body: String) {
        for (i in 0..4) {
            try { return client.write("PUT", "$base/up/$key", body) } catch (_: Exception) { if (closed) return; Thread.sleep(500L shl i) }
        }
        close()
    }

    private fun read() {
        val early = HashMap<Int, String>()
        var next = 0
        var delay = 1_000L
        while (!closed) {
            try {
                val c = client.stream("$base/down"); connection = c
                delay = 1_000L
                var fresh = true // the first event describes what is already there
                var event = ""
                c.inputStream.bufferedReader().use { r ->
                    while (!closed) {
                        val line = r.readLine() ?: break
                        if (line.startsWith("event: ")) event = line.substring(7)
                        if (!line.startsWith("data: ")) continue
                        if (event == "auth_revoked" || event == "cancel") { client.forgetToken(); break }
                        if (event != "put" && event != "patch") continue
                        val j = JSONTokener(line.substring(6)).nextValue() as? JSONObject ?: continue
                        val path = j.getString("path"); val data = j.opt("data")
                        if (event == "put" && path == "/" && j.isNull("data")) { if (!fresh) { close(); break } }
                        else if (data is JSONObject) data.keys().forEach { k -> k.toIntOrNull()?.let { n -> if (n >= next) (data.opt(k) as? String)?.let { early[n] = it } } }
                        else if (data is String) path.drop(1).toIntOrNull()?.let { n -> if (n >= next) early[n] = data }
                        fresh = false
                        val used = JSONObject()
                        while (true) {
                            val s = early.remove(next) ?: break
                            val b = ByteBuffer.wrap(Base64.getDecoder().decode(s))
                            while (b.remaining() >= 4) {
                                val n = b.int
                                if (n !in 1..65535 || n > b.remaining()) throw IllegalStateException("Bad relay data")
                                inbox.put(ByteArray(n).also { b.get(it) })
                            }
                            used.put("%010d".format(next++), JSONObject.NULL)
                        }
                        if (used.length() > 0) runCatching { pool.execute { runCatching { client.write("PATCH", "$base/down", used.toString()) } } }
                    }
                }
            } catch (_: IllegalStateException) { close() } catch (_: Exception) { }
            if (!closed) { Thread.sleep(delay); delay = (delay * 2).coerceAtMost(30_000) }
        }
    }

    override fun close() {
        if (closed) return
        closed = true
        inbox.put(ByteArray(0)); outbox.put(ByteArray(0))
        thread(isDaemon = true) { runCatching { connection?.disconnect() } } // may touch the network, so never on the caller's thread
    }

    private companion object { const val PARALLEL = 4; const val BATCH = 200 * 1024; const val RATE = 900_000.0; const val BURST = 4_000_000.0 }
}
