package app.tether

import android.annotation.SuppressLint
import android.app.Application
import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.Uri
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.StatFs
import android.provider.Settings.Global
import android.util.Base64
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.tether.core.*
import app.tether.core.Transfer.Companion.str
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

data class Peer(val key: String, val psk: String, val name: String, val hosts: List<String>, val port: Int, val lastSeen: Long, val relay: RelayConfig? = null) {
    fun json() = JSONObject().put("key", key).put("psk", psk).put("name", name).put("hosts", JSONArray(hosts)).put("port", port).put("seen", lastSeen).put("relay", relay?.json())
    companion object {
        fun of(j: JSONObject) = Peer(j.getString("key"), j.getString("psk"), j.getString("name"), j.getJSONArray("hosts").strings(), j.getInt("port"), j.getLong("seen"), j.optJSONObject("relay")?.let(RelayConfig::of))
    }
}

fun JSONArray.strings() = (0 until length()).map { getString(it) }
fun JSONArray.objects() = (0 until length()).map { getJSONObject(it) }

data class Clip(val id: String, val text: String, val html: String?, val date: Long, val source: String)

data class Settings(
    val deviceName: String = Build.MODEL, val autoClipboard: Boolean = true, val clipLimit: Int = 100, val clipDays: Int = 7,
    val autoConnect: Boolean = true, val relay: Boolean = true, val wifiOnly: Boolean = true, val maxTransferMb: Int = 0, val downloadTree: String? = null,
    val theme: String = "system", val muted: Set<String> = setOf("clipboard"), val standard: Set<String> = emptySet(), val trees: List<String> = emptyList(),
    val activePeer: String? = null, val remoteWake: Boolean = true,
) {
    fun json() = JSONObject().put("name", deviceName).put("autoClip", autoClipboard).put("clipLimit", clipLimit).put("clipDays", clipDays).put("auto", autoConnect)
        .put("wifi", wifiOnly).put("max", maxTransferMb).put("down", downloadTree).put("theme", theme).put("muted", JSONArray(muted)).put("std", JSONArray(standard))
        .put("trees", JSONArray(trees)).put("peer", activePeer).put("relay", relay).put("wake", remoteWake)
    companion object {
        fun of(j: JSONObject) = Settings(j.getString("name"), j.getBoolean("autoClip"), j.getInt("clipLimit"), j.getInt("clipDays"), j.getBoolean("auto"), j.optBoolean("relay", true), j.getBoolean("wifi"),
            j.getInt("max"), j.str("down"), j.getString("theme"), j.getJSONArray("muted").strings().toSet(), j.getJSONArray("std").strings().toSet(), j.getJSONArray("trees").strings(), j.str("peer"), j.optBoolean("wake", true))
    }
}

data class Snapshot(
    val peers: List<Peer> = emptyList(), val peer: Peer? = null, val online: Boolean = false, val via: String = "", val free: Long = 0, val total: Long = 0,
    val transfers: List<Transfer> = emptyList(), val clips: List<Clip> = emptyList(), val settings: Settings = Settings(),
    val relayReady: Boolean = false, val screen: Boolean = false,
) { val pending get() = transfers.filter { !it.finished } }

sealed interface Pairing {
    data object Idle : Pairing
    data object Connecting : Pairing
    data class Confirm(val name: String, val code: String) : Pairing
    data class Waiting(val name: String) : Pairing
    data class Done(val name: String) : Pairing
    data class Failed(val reason: String) : Pairing
}

class App : Application() {
    override fun onCreate() { super.onCreate(); Notes.setup(this); Engine.init(this) }
}

/** Owns the connection, pairing, clipboard history and transfers. State is confined to one thread; the UI reads `snap`. */
@SuppressLint("StaticFieldLeak") // application context only
object Engine : TransferHost {
    var snap by mutableStateOf(Snapshot()); private set
    var pairing by mutableStateOf<Pairing>(Pairing.Idle)

    private lateinit var ctx: Context
    private lateinit var vault: Vault
    private val main = Handler(Looper.getMainLooper())
    private val exec = Executors.newSingleThreadScheduledExecutor { Thread(it, "tether-engine") }
    private val io = Executors.newCachedThreadPool { Thread(it, "tether-files").apply { isDaemon = true } }
    private lateinit var identity: ByteArray
    private lateinit var transfers: TransferManager

    private var settings = Settings()
    private var peers = emptyList<Peer>()
    private var clips = emptyList<Clip>()
    private var session: Session? = null
    private var free = 0L
    private var total = 0L
    private var screen = false // the Mac knows the lock and wake requests (Tether 1.3 or later)
    private var lastClip = ""
    private var refreshPending = false
    private val requests = HashMap<Int, (Result<JSONObject>) -> Unit>()
    private var nextRequest = 1
    private val openWhenDone = HashSet<UUID>()

    override lateinit var dir: File private set
    override val maxTransferMb get() = settings.maxTransferMb
    override val relayMaxMb get() = active()?.relay?.maxMb ?: 0

    fun init(context: Context) {
        ctx = context.applicationContext
        dir = File(ctx.noBackupFilesDir, "tether")
        vault = Vault(dir)
        identity = vault.load("identity") ?: randomBytes(32).also { vault.save("identity", it) }
        settings = loadText("settings")?.let { runCatching { Settings.of(JSONObject(it)) }.getOrNull() }
            ?: Settings(deviceName = Global.getString(ctx.contentResolver, Global.DEVICE_NAME) ?: Build.MODEL)
        peers = loadText("peers")?.let { JSONArray(it).objects().map(Peer::of) } ?: emptyList()
        clips = loadText("clips")?.let { a -> JSONArray(a).objects().map { Clip(it.getString("id"), it.getString("text"), it.str("html"), it.getLong("date"), it.getString("source")) } } ?: emptyList()
        transfers = TransferManager(this)
        snap = snapshot()
        exec.scheduleWithFixedDelay({ guarded { tick() } }, 15, 15, TimeUnit.SECONDS)
        Connector.start()
        watchNetwork()
        SyncService.sync(ctx)
    }

    private fun guarded(f: () -> Unit) { try { f() } catch (e: Exception) { android.util.Log.w("Tether", "Engine task failed: ${e.javaClass.simpleName}") } }
    override fun post(f: () -> Unit) { exec.execute { guarded(f) } }

    // ---- TransferHost
    override fun session() = session
    override fun peerId() = active()?.key
    override fun loadText(name: String) = vault.load(name)?.decodeToString()
    override fun saveText(name: String, text: String) = vault.save(name, text.toByteArray())
    override fun roots(): List<Root> {
        val s = settings
        val std = if (StandardFolder.allowed) StandardFolder.all.filter { it.id in s.standard && it.file.isDirectory }.map { Root(it.id, it.name, FileNode(it.file)) } else emptyList()
        return std + s.trees.mapNotNull { t -> runCatching { SafNode.tree(ctx, Uri.parse(t)).let { Root(treeId(t), it.name, it) } }.getOrNull() }
    }
    private fun treeId(t: String) = "tree:" + sha256(t.toByteArray()).hex().take(16)
    override fun downloads(): Node = settings.downloadTree?.let {
        try { SafNode.tree(ctx, Uri.parse(it)) } catch (_: Exception) { throw Refused("The phone's download folder is missing. Choose another in Settings") }
    } ?: DownloadsNode(ctx, "${Environment.DIRECTORY_DOWNLOADS}/Tether")
    override fun source(t: Transfer): Node {
        val s = t.source ?: throw Refused("The original file was moved or deleted")
        if (!t.temporary) return try { SafNode.single(ctx, Uri.parse(s)) } catch (_: SecurityException) { throw Refused("Android no longer allows access to this file. Send it again") }
        return File(s).takeIf { it.exists() }?.let { FileNode(it) } ?: throw Refused("The original file was moved or deleted")
    }
    override fun changed() {
        if (refreshPending) return
        refreshPending = true
        exec.schedule({ refreshPending = false; snap = snapshot(); SyncService.refresh(ctx, snap) }, 150, TimeUnit.MILLISECONDS)
    }
    override fun transferFinished(t: Transfer) {
        val open = openWhenDone.remove(t.id)
        when (t.state) {
            State.DONE -> if (open && t.finalUri != null) main.post { openFile(ctx, t) }
                else if (t.outgoing) notify("completed", "Sent ${t.name}", t.note ?: "") else notify("received", "Received ${t.name}", t.note ?: "Tap to open", t)
            State.FAILED -> notify("failed", "Could not transfer ${t.name}", t.note ?: "")
            else -> {}
        }
    }

    private fun notify(kind: String, title: String, text: String, open: Transfer? = null) { if (kind !in settings.muted) Notes.event(ctx, title, text, open) }
    private fun active() = peers.firstOrNull { it.key == settings.activePeer } ?: peers.firstOrNull()
    private fun snapshot() = Snapshot(peers, active(), session != null, session?.label ?: "", free, total, transfers.items, clips, settings, active()?.relay != null, session != null && screen)

    fun update(f: (Settings) -> Settings) = post {
        val old = settings
        settings = f(settings)
        saveText("settings", settings.json().toString())
        prune()
        if (old.activePeer != settings.activePeer || !settings.autoConnect || !Connector.networkOk() || (!settings.relay && session?.label == Session.RELAY)) session?.close()
        if (old.deviceName != settings.deviceName) session?.send(hello())
        Connector.poke()
        changed()
    }

    // ---- Connection

    private fun hello(): JSONObject {
        val s = StatFs(Environment.getExternalStorageDirectory().path)
        return JSONObject().put("t", "hello").put("name", settings.deviceName).put("platform", "android").put("screen", true).put("free", s.availableBytes).put("total", s.totalBytes)
    }

    private fun opened(s: Session, p: Peer) {
        if (active()?.key != p.key) { s.close(); return }
        val old = session
        if (old != null) {
            if (old.label != Session.RELAY || s.label == Session.RELAY) { s.close(); return }
            // Back on the same Wi-Fi: move over from the relay without telling the user they were disconnected.
            session = null
            requests.values.toList().also { requests.clear() }.forEach { it(Result.failure(Refused("The connection changed. Try again"))) }
            transfers.disconnected()
            old.close()
        }
        session = s; screen = false
        savePeer((active() ?: p).copy(lastSeen = System.currentTimeMillis()))
        s.start({ m -> post { if (session === s) handle(m, s) } }, { id, off, d -> post { if (session === s) transfers.data(id, off, d, s) } }, { post { closed(s, p.key) } })
        s.send(hello())
        if (old == null) notify("connected", "Connected to ${p.name}", "")
        val n = transfers.connected()
        if (n > 0) notify("resumed", "Resuming $n transfer${if (n == 1) "" else "s"}", "")
        changed()
    }

    private fun closed(s: Session, key: String) {
        if (session !== s) return
        session = null
        peers.firstOrNull { it.key == key }?.let { savePeer(it.copy(lastSeen = System.currentTimeMillis())); notify("disconnected", "${it.name} disconnected", "Transfers continue when it is back.") }
        requests.values.toList().also { requests.clear() }.forEach { it(Result.failure(Refused("Mac went offline"))) }
        transfers.disconnected()
        changed()
        Connector.poke()
    }

    private fun savePeer(p: Peer) { peers = if (peers.any { it.key == p.key }) peers.map { if (it.key == p.key) p else it } else peers + p; savePeers() }
    private fun savePeers() = saveText("peers", JSONArray(peers.map { it.json() }).toString())

    private fun tick() {
        val s = session ?: return prune()
        val now = System.currentTimeMillis()
        if (now - s.lastHeard > 45_000) s.close()
        else if (now - s.openedAt > 86_400_000 && transfers.items.none { it.state == State.ACTIVE }) s.close() // fresh keys at least daily
        else s.send(JSONObject().put("t", "ping"))
        prune()
    }

    private fun handle(m: JSONObject, s: Session) {
        val t = m.optString("t")
        when {
            t == "ping" -> s.send(JSONObject().put("t", "pong"))
            t == "hello" -> {
                free = m.optLong("free"); total = m.optLong("total"); screen = m.optBoolean("screen")
                active()?.let { p ->
                    val hosts = m.optJSONArray("hosts")?.strings().orEmpty()
                    savePeer(p.copy(name = m.optString("name", p.name).take(64), hosts = (hosts + p.hosts).distinct().take(12), port = m.optInt("port", p.port)))
                }
                changed()
            }
            t == "relay.config" -> active()?.let { savePeer(it.copy(relay = m.optJSONObject("config")?.let { c -> runCatching { RelayConfig.of(c) }.getOrNull() })); changed() }
            t == "unpair" -> active()?.let { removePeer(it.key, false) }
            t == "clip" -> {
                if (!settings.autoClipboard && !m.optBoolean("manual")) return
                val text = m.optString("text"); if (text.isEmpty()) return
                val c = Clip(sha256(text.toByteArray()).hex(), text, m.str("html"), System.currentTimeMillis(), active()?.name ?: "Mac")
                if (c.id == lastClip && !m.optBoolean("manual")) return
                lastClip = c.id; remember(c); copy(c)
                notify("clipboard", "Clipboard received", "From ${c.source}")
            }
            t == "res" -> requests.remove(m.optInt("id"))?.invoke(if (m.optBoolean("ok")) Result.success(m) else Result.failure(Refused(m.optString("error", "Request failed"))))
            t == "screen.lock" || t == "screen.wake" -> io.execute {
                val r = JSONObject().put("t", "res").put("id", m.opt("id"))
                try {
                    if (t == "screen.lock") r.put("note", Screen.lock(ctx))
                    else if (settings.remoteWake) Screen.wake(ctx) else throw Refused("Turned off in Tether's settings on the phone")
                    r.put("ok", true)
                } catch (e: Exception) { r.put("ok", false).put("error", e.message ?: "Request failed") }
                post { if (session === s) s.send(r) }
            }
            t.startsWith("fs.") -> io.execute {
                val r = try { handleFileRequest(m, roots()).put("ok", true) } catch (e: Exception) { JSONObject().put("ok", false).put("error", e.message ?: "Request failed") }
                post { if (session === s) s.send(r.put("t", "res").put("id", m.opt("id"))) }
            }
            t.startsWith("xfer.") -> transfers.handle(m, s)
        }
    }

    /** Locks the Mac or turns its screen on, and says how it went. */
    suspend fun screen(lock: Boolean): String {
        val s = snap
        if (!s.online) return "Mac is offline"
        if (!s.screen) return "Update Tether on the Mac to version 1.3 or later"
        return try { request(JSONObject().put("t", if (lock) "screen.lock" else "screen.wake")).str("note") ?: if (lock) "${s.peer?.name} is locked" else "${s.peer?.name}'s screen is on" }
        catch (e: Refused) { e.message ?: "Request failed" }
    }

    suspend fun request(m: JSONObject): JSONObject = withTimeoutOrNull(60_000) {
        suspendCancellableCoroutine { c ->
            post {
                val s = session
                if (s == null) { c.resumeWithException(Refused("Mac is offline")); return@post }
                val id = nextRequest++
                requests[id] = { r -> if (c.isActive) r.fold({ c.resume(it) }, { c.resumeWithException(it) }) }
                s.send(m.put("id", id))
            }
        }
    } ?: throw Refused("The Mac did not answer")

    /** Keeps one connection to the active Mac alive: Bonjour first, then its last known addresses, backing off while unreachable. */
    private object Connector {
        private val lock = Object()
        private var poked = false
        @Volatile private var found: Pair<String, Int>? = null
        private var discovery: NsdManager.DiscoveryListener? = null
        private val cm get() = ctx.getSystemService(ConnectivityManager::class.java)
        private val nsd get() = ctx.getSystemService(NsdManager::class.java)

        fun poke() = synchronized(lock) { poked = true; lock.notifyAll() }
        fun networkOk(): Boolean {
            val c = cm.getNetworkCapabilities(cm.activeNetwork) ?: return false
            return !settings.wifiOnly || c.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) || c.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
        }

        fun start() = thread(name = "tether-connect", isDaemon = true) {
            var delay = 2_000L
            while (true) {
                val p = snapPeer()
                val current = session
                val want = p != null && (current == null || current.label == Session.RELAY) && settings.autoConnect && networkOk()
                discover(if (want) p else null)
                if (want && (attempt(p!!) || (current == null && viaRelay(p)))) { delay = 2_000L; synchronized(lock) { poked = false }; if (session == null) Thread.sleep(1_000); continue }
                synchronized(lock) {
                    if (!poked) lock.wait(if (!want) 0 else if (current != null) 300_000 else delay)
                    delay = if (poked) 2_000L else (delay * 2).coerceAtMost(60_000)
                    poked = false
                }
            }
        }

        private fun snapPeer(): Peer? = exec.submit<Peer?> { active() }.get()

        private var client: Pair<RelayConfig, RelayClient>? = null
        private fun viaRelay(p: Peer): Boolean {
            val c = p.relay?.takeIf { settings.relay } ?: return false
            if (client?.first != c) client = c to RelayClient(c)
            val tag = sha256("tether tag".toByteArray(), p.key.unhex()).hex().take(12)
            val s = try { Session(RelayTransport(client!!.second, tag), identity, Session.CONNECT, p.key.unhex(), p.psk.unhex()) } catch (_: Exception) { return false }
            exec.submit { guarded { opened(s, p) } }.get()
            return true
        }

        private fun attempt(p: Peer): Boolean {
            // All addresses at once: away from home none answers, and waiting for each in turn would delay the relay.
            val targets = (listOfNotNull(found) + p.hosts.map { it to p.port }).distinct()
            val answers = LinkedBlockingQueue<Result<TcpTransport>>()
            targets.forEach { (h, port) -> io.execute { answers.put(runCatching { TcpTransport(h, port, 2_500) }) } }
            var done = false
            repeat(targets.size) {
                val t = answers.take().getOrNull() ?: return@repeat
                if (done) { t.close(); return@repeat }
                val s = try { Session(t, identity, Session.CONNECT, p.key.unhex(), p.psk.unhex()) } catch (_: Exception) { return@repeat }
                exec.submit { guarded { opened(s, p) } }.get()
                done = true
            }
            return done
        }

        private fun discover(p: Peer?) {
            if (p == null) { discovery?.let { runCatching { nsd.stopServiceDiscovery(it) } }; discovery = null; return }
            if (discovery != null) return
            val name = "Tether-" + sha256("tether tag".toByteArray(), p.key.unhex()).hex().take(12)
            val l = object : NsdManager.DiscoveryListener {
                override fun onServiceFound(i: NsdServiceInfo) {
                    if (!i.serviceName.startsWith(name)) return
                    @Suppress("DEPRECATION") nsd.resolveService(i, object : NsdManager.ResolveListener {
                        override fun onServiceResolved(r: NsdServiceInfo) {
                            @Suppress("DEPRECATION") r.host?.hostAddress?.let { found = it to r.port; poke() }
                        }
                        override fun onResolveFailed(i: NsdServiceInfo, e: Int) {}
                    })
                }
                override fun onServiceLost(i: NsdServiceInfo) {}
                override fun onDiscoveryStarted(t: String) {}
                override fun onDiscoveryStopped(t: String) {}
                override fun onStartDiscoveryFailed(t: String, e: Int) {}
                override fun onStopDiscoveryFailed(t: String, e: Int) {}
            }
            discovery = l
            runCatching { nsd.discoverServices("_tether._tcp", NsdManager.PROTOCOL_DNS_SD, l) }.onFailure { discovery = null }
        }
    }

    fun reconnect() = Connector.poke()

    private fun watchNetwork() {
        ctx.getSystemService(ConnectivityManager::class.java).registerDefaultNetworkCallback(object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(n: Network) = Connector.poke()
            override fun onLost(n: Network) { post { session?.close() } }
            override fun onCapabilitiesChanged(n: Network, c: NetworkCapabilities) { post { if (session != null && !Connector.networkOk()) session?.close() } }
        })
    }

    // ---- Pairing

    private var pairSession: Session? = null
    private var pairPeer: Peer? = null
    private var pairConfirmed = false

    fun pair(text: String) {
        val u = Uri.parse(text.trim())
        val key = runCatching { Base64.decode(u.getQueryParameter("k"), Base64.URL_SAFE) }.getOrNull()
        val secret = runCatching { Base64.decode(u.getQueryParameter("s"), Base64.URL_SAFE) }.getOrNull()
        val port = u.takeIf { it.isHierarchical }?.getQueryParameter("p")?.toIntOrNull()
        if (u.scheme != "tether" || key?.size != 32 || secret?.size != 32 || port !in 1..65535) { pairing = Pairing.Failed("That is not a Tether pairing code"); return }
        val hosts = u.getQueryParameter("h").orEmpty().split(',').filter { it.isNotEmpty() }
        val name = u.getQueryParameter("n") ?: "Mac"
        pairing = Pairing.Connecting
        io.execute {
            val s = hosts.firstNotNullOfOrNull { h -> runCatching { Session(TcpTransport(h, port!!), identity, Session.PAIR, key, secret) }.getOrNull() }
            if (s == null) { pairing = Pairing.Failed("Could not reach the Mac. Check that both devices are on the same Wi-Fi and that the code is still on screen."); return@execute }
            post {
                pairSession = s; pairPeer = null; pairConfirmed = false
                s.start({ m -> post { pairMessage(m, s, key, name, hosts, port!!) } }, { _, _, _ -> }, {
                    post { if (pairSession === s) { pairSession = null; pairing = Pairing.Failed("The Mac disconnected") } }
                })
                s.send(JSONObject().put("t", "pair.request").put("name", settings.deviceName).put("platform", "android"))
                pairing = Pairing.Confirm(name, s.code)
            }
        }
    }

    private fun pairMessage(m: JSONObject, s: Session, key: ByteArray, name: String, hosts: List<String>, port: Int) {
        if (pairSession !== s) return
        when (m.optString("t")) {
            "pair.accept" -> {
                val psk = Base64.decode(m.getString("psk"), Base64.DEFAULT); if (psk.size != 32) return
                pairPeer = Peer(key.hex(), psk.hex(), m.optString("name", name), hosts, port, System.currentTimeMillis())
                if (pairConfirmed) finishPair(s)
            }
            "pair.reject" -> { pairSession = null; s.close(); pairing = Pairing.Failed("Pairing was cancelled on the Mac") }
        }
    }

    fun confirmPairing(ok: Boolean) = post {
        val s = pairSession ?: return@post
        if (!ok) { s.send(JSONObject().put("t", "pair.reject")); pairSession = null; pairing = Pairing.Idle; exec.schedule({ s.close() }, 300, TimeUnit.MILLISECONDS); return@post }
        pairConfirmed = true
        if (pairPeer != null) finishPair(s) else pairing = Pairing.Waiting((pairing as? Pairing.Confirm)?.name ?: "your Mac")
    }

    private fun finishPair(s: Session) {
        val p = pairPeer ?: return
        s.send(JSONObject().put("t", "pair.done"))
        pairSession = null
        session?.close()
        savePeer(p)
        settings = settings.copy(activePeer = p.key); saveText("settings", settings.json().toString())
        pairing = Pairing.Done(p.name)
        SyncService.sync(ctx)
        // Give the Mac a moment to store this phone before the first normal connection.
        exec.schedule({ s.close(); Connector.poke() }, 700, TimeUnit.MILLISECONDS)
        changed()
    }

    fun removePeer(key: String) = post { removePeer(key, true) }
    private fun removePeer(key: String, tell: Boolean) {
        if (active()?.key == key) session?.let { s ->
            if (tell) s.send(JSONObject().put("t", "unpair"))
            exec.schedule({ s.close() }, 200, TimeUnit.MILLISECONDS)
        }
        peers = peers.filter { it.key != key }; savePeers(); transfers.forget(key)
        SyncService.sync(ctx); changed()
    }

    // ---- Clipboard

    private val clipboard get() = ctx.getSystemService(ClipboardManager::class.java)

    fun copy(c: Clip) = main.post {
        lastClipCopied(c.id)
        clipboard.setPrimaryClip(if (c.html != null) ClipData.newHtmlText(LABEL, c.text, c.html) else ClipData.newPlainText(LABEL, c.text))
    }.let { }
    /** Marks clips this app placed, so they are never sent back to the Mac they came from. */
    private const val LABEL = "Tether"
    private fun lastClipCopied(id: String) = post { lastClip = id }

    /** Only works while one of our windows has focus; Android returns nothing otherwise. */
    fun readClipboard(manual: Boolean): Boolean {
        val d = clipboard.primaryClipDescription ?: return false
        // Checking the timestamp first avoids Android's "pasted from clipboard" message when nothing changed.
        val prefs = ctx.getSharedPreferences("clip", 0)
        if (!manual && (!settings.autoClipboard || peers.isEmpty() || d.timestamp == prefs.getLong("seen", 0))) return false
        prefs.edit().putLong("seen", d.timestamp).apply()
        if (!manual && d.label == LABEL) return false
        if (!manual && Build.VERSION.SDK_INT >= 33 && d.extras?.getBoolean(ClipDescription.EXTRA_IS_SENSITIVE) == true) return false
        val item = clipboard.primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0) ?: return false
        val text = item.text?.toString() ?: item.uri?.takeIf { it.scheme?.startsWith("http") == true }?.toString() ?: return false
        sendClip(text, item.htmlText, manual)
        return text.isNotEmpty()
    }

    fun sendClip(text: String, html: String?, manual: Boolean) = post {
        if (text.isEmpty() || text.toByteArray().size > 1 shl 20) return@post
        val c = Clip(sha256(text.toByteArray()).hex(), text, html?.takeIf { it.length <= 1 shl 20 }, System.currentTimeMillis(), settings.deviceName)
        if (c.id == lastClip && !manual) return@post
        lastClip = c.id; remember(c)
        if (settings.autoClipboard || manual) session?.send(JSONObject().put("t", "clip").put("text", text).put("html", c.html).put("manual", manual))
    }

    fun removeClip(id: String?) = post { clips = if (id == null) emptyList() else clips.filter { it.id != id }; saveClips(); changed() }
    private fun remember(c: Clip) { clips = listOf(c) + clips.filter { it.id != c.id }; prune(); saveClips(); changed() }
    private fun saveClips() = saveText("clips", JSONArray(clips.map { JSONObject().put("id", it.id).put("text", it.text).put("html", it.html).put("date", it.date).put("source", it.source) }).toString())
    private fun prune() {
        val cut = System.currentTimeMillis() - settings.clipDays * 86_400_000L
        val kept = clips.take(settings.clipLimit).filter { settings.clipDays == 0 || it.date > cut }
        if (kept.size != clips.size) { clips = kept; saveClips(); changed() }
    }

    // ---- Transfers

    /** Queues picked or shared items. Items Android only lends us briefly are copied to private storage first. */
    fun send(uris: List<Uri>, root: String? = null, path: String? = null, done: (String?) -> Unit = {}) = io.execute {
        val peer = snap.peer?.key ?: return@execute done("Pair your Mac first")
        var error: String? = null
        val list = uris.mapNotNull { u ->
            try {
                val (name, size) = describe(ctx, u)
                val clean = safeName(name.replace('/', '_'))
                val lasting = runCatching { ctx.contentResolver.takePersistableUriPermission(u, Intent.FLAG_GRANT_READ_URI_PERMISSION) }.isSuccess
                val t = Transfer(peer = peer, outgoing = true, mine = true, name = clean, size = maxOf(size, 0), destRoot = root, destPath = path)
                if (lasting && size >= 0) t.copy(source = u.toString())
                else {
                    val f = File(File(ctx.noBackupFilesDir, "outbox").apply { mkdirs() }, t.id.toString())
                    try { ctx.contentResolver.openInputStream(u)!!.use { i -> f.outputStream().use { i.copyTo(it, 1 shl 18) } } } catch (e: Exception) { f.delete(); throw e }
                    t.copy(source = f.path, temporary = true, size = f.length())
                }
            } catch (e: Exception) { error = "Could not read one of the files"; null }
        }
        post { transfers.add(list) }
        done(error)
    }

    fun sendFolder(tree: Uri, root: String?, path: String?) = io.execute {
        val peer = snap.peer?.key ?: return@execute
        runCatching { ctx.contentResolver.takePersistableUriPermission(tree, Intent.FLAG_GRANT_READ_URI_PERMISSION) }
        val top = runCatching { SafNode.tree(ctx, tree) }.getOrNull() ?: return@execute
        val out = ArrayList<Transfer>()
        fun walk(n: Node, rel: String) {
            for (c in n.list()) if (c.isDir) walk(c, "$rel/${c.name}")
                else out += Transfer(peer = peer, outgoing = true, mine = true, name = c.name, size = maxOf(c.size, 0), source = c.uri, destRoot = root, destPath = path, rel = rel)
        }
        runCatching { walk(top, top.name) }
        post { transfers.add(out) }
    }

    fun pull(root: String, path: String, name: String, size: Long, open: Boolean = false) = post {
        val t = Transfer(peer = active()?.key ?: return@post, outgoing = false, mine = true, name = name, size = size, remoteRoot = root, remotePath = path)
        if (open) openWhenDone += t.id
        transfers.add(listOf(t))
    }
    fun cancel(id: UUID) = post { transfers.cancel(id) }
    fun retry(id: UUID) = post { transfers.retry(id) }
    fun resolve(id: UUID, policy: String) = post { transfers.resolve(id, policy) }
    fun clearFinished() = post { transfers.clearFinished() }

    fun openIntent(t: Transfer): Intent? = t.finalUri?.takeIf { it.startsWith("content:") }?.let {
        Intent(Intent.ACTION_VIEW).setDataAndType(Uri.parse(it), mimeOf(t.name)).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
    }
    fun openFile(c: Context, t: Transfer) {
        val i = openIntent(t) ?: return
        runCatching { c.startActivity(i) }.onFailure { android.widget.Toast.makeText(c, "No app on this phone opens ${t.name}", android.widget.Toast.LENGTH_LONG).show() }
    }
}
