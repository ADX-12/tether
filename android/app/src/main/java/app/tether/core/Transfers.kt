package app.tether.core

import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.InputStream
import java.io.RandomAccessFile
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.Executors
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

enum class State { QUEUED, ACTIVE, CONFLICT, DONE, SKIPPED, FAILED, CANCELLED }

data class Transfer(
    val id: UUID = UUID.randomUUID(), val peer: String, val outgoing: Boolean,
    /** True when this device asked for the transfer. That side owns the queue entry and restarts it. */
    val mine: Boolean,
    val name: String, val size: Long = 0, val mtime: Long = 0, val done: Long = 0, val speed: Double = 0.0,
    val state: State = State.QUEUED, val note: String? = null, val policy: String = "ask", val date: Long = System.currentTimeMillis(),
    val source: String? = null, val temporary: Boolean = false,
    val destRoot: String? = null, val destPath: String? = null, val rel: String? = null,
    val remoteRoot: String? = null, val remotePath: String? = null, val finalUri: String? = null,
) {
    val finished get() = state in listOf(State.DONE, State.SKIPPED, State.FAILED, State.CANCELLED)
    val secondsLeft get() = if (state == State.ACTIVE && speed > 1) ((size - done) / speed).toLong() + 1 else null

    fun json() = JSONObject().put("id", id.toString()).put("peer", peer).put("out", outgoing).put("mine", mine).put("name", name)
        .put("size", size).put("mtime", mtime).put("done", done).put("state", state.name).put("note", note).put("policy", policy).put("date", date)
        .put("source", source).put("temp", temporary).put("dr", destRoot).put("dp", destPath).put("rel", rel)
        .put("rr", remoteRoot).put("rp", remotePath).put("final", finalUri)

    companion object {
        fun JSONObject.str(k: String): String? = if (has(k) && !isNull(k)) getString(k) else null
        fun of(j: JSONObject) = with(j) {
            Transfer(UUID.fromString(getString("id")), getString("peer"), getBoolean("out"), getBoolean("mine"), getString("name"),
                getLong("size"), getLong("mtime"), getLong("done"), 0.0,
                State.valueOf(getString("state")).let { if (it == State.ACTIVE) State.QUEUED else it },
                str("note"), getString("policy"), getLong("date"), str("source"), getBoolean("temp"), str("dr"), str("dp"), str("rel"),
                str("rr"), str("rp"), str("final"))
        }
    }
}

/** What the transfer code needs from its surroundings. */
interface TransferHost {
    val dir: File
    val maxTransferMb: Int
    /** Largest file allowed over the relay, in MB. 0 means no extra limit. */
    val relayMaxMb: Int
    fun post(f: () -> Unit)
    fun session(): Session?
    fun peerId(): String?
    fun roots(): List<Root>
    /** Folder for received files that name no destination. */
    fun downloads(): Node
    fun source(t: Transfer): Node
    fun loadText(name: String): String?
    fun saveText(name: String, text: String)
    fun changed()
    fun transferFinished(t: Transfer)
}

/** Mirrors TransferManager.swift. All methods run on the engine thread; slow disk work hops to `io` and back. */
class TransferManager(private val host: TransferHost) {
    private class Job(val node: Node?, val part: File?) {
        var input: InputStream? = null
        var output: RandomAccessFile? = null
        var hash: MessageDigest = MessageDigest.getInstance("SHA-256")
        var position = 0L
        var acked = 0L
        var temp: File? = null
        var dest: Node? = null
        var sampleAt = System.nanoTime(); var sampleBytes = 0L
        val buffer = ByteArray(Session.CHUNK)
        fun close() { runCatching { input?.close() }; runCatching { output?.close() }; input = null; output = null; temp?.delete() }
    }

    private val partials = File(host.dir, "partials").apply { mkdirs() }
    private val temp = File(host.dir, "temp").apply { deleteRecursively(); mkdirs() }
    private val io = Executors.newCachedThreadPool { Thread(it, "tether-io").apply { isDaemon = true } }
    private val jobs = HashMap<UUID, Job>()
    var items: List<Transfer> = runCatching {
        JSONArray(host.loadText("transfers") ?: "[]").let { a -> (0 until a.length()).map { Transfer.of(a.getJSONObject(it)) } }
    }.getOrDefault(emptyList()).filter { it.mine || it.finished }
        private set

    init {
        val old = System.currentTimeMillis() - 7 * 86_400_000L
        partials.listFiles()?.filter { it.lastModified() < old }?.forEach { it.delete() }
    }

    private fun find(id: UUID) = items.firstOrNull { it.id == id }
    private fun edit(id: UUID, f: (Transfer) -> Transfer) { items = items.map { if (it.id == id) f(it) else it } }
    private fun save() { host.saveText("transfers", JSONArray(items.map { it.json() }).toString()); host.changed() }

    // Commands from this device

    fun add(new: List<Transfer>) { items = items + new; save(); schedule() }

    fun cancel(id: UUID) {
        if (find(id)?.finished != false) return
        host.session()?.send(msg("xfer.cancel", id))
        end(id, State.CANCELLED)
    }
    fun retry(id: UUID) {
        val t = find(id) ?: return
        if (!t.mine || !t.finished) return
        edit(id) { it.copy(state = State.QUEUED, note = null, done = 0) }; save(); schedule()
    }
    fun resolve(id: UUID, policy: String) {
        if (find(id)?.state != State.CONFLICT) return
        if (policy == "skip") return end(id, State.SKIPPED, "Skipped")
        edit(id) { it.copy(policy = policy, state = State.QUEUED, note = null) }; save(); schedule()
    }
    fun clearFinished() { items.filter { it.finished }.forEach(::cleanSource); items = items.filter { !it.finished }; save() }
    fun forget(peer: String) {
        items.filter { it.peer == peer }.forEach { drop(it.id); cleanSource(it) }
        items = items.filter { it.peer != peer }; save()
    }

    // Connection changes

    fun connected(): Int {
        val n = items.count { it.peer == host.peerId() && it.mine && it.state == State.QUEUED && it.size <= relayLimit() }
        schedule(); return n
    }
    fun disconnected() {
        items.filter { it.state == State.ACTIVE }.forEach { t ->
            drop(t.id); edit(t.id) { it.copy(state = State.QUEUED, speed = 0.0, note = "Waiting for connection") }
        }
        save()
    }

    private fun schedule() {
        val s = host.session() ?: return
        val peer = host.peerId()
        val running = items.count { it.mine && it.state == State.ACTIVE }
        val limit = relayLimit()
        items.filter { it.peer == peer && it.mine && it.state == State.QUEUED && it.size > limit }.forEach { t -> edit(t.id) { it.copy(note = "Waiting for Wi-Fi: larger than the relay limit") } }
        for (t in items.filter { it.peer == peer && it.mine && it.state == State.QUEUED && it.size <= limit }.take((SLOTS - running).coerceAtLeast(0))) {
            edit(t.id) { it.copy(state = State.ACTIVE, note = null) }
            if (!t.outgoing) s.send(msg("xfer.get", t.id).put("root", t.remoteRoot).put("path", t.remotePath))
            else background(t.id, s, { host.source(t).also { it.size } }) { offer(t.id, Job(it, null), s) }
        }
        host.changed()
    }

    /** Runs `work` off the engine thread, then `then` on it. Errors fail the transfer. */
    private fun <T> background(id: UUID, s: Session, work: () -> T, then: (T) -> Unit) {
        io.execute {
            val r = runCatching(work)
            host.post {
                if (host.session() !== s) return@post
                r.onSuccess { v -> runCatching { then(v) }.onFailure { fail(id, it, s) } }.onFailure { fail(id, it, s) }
            }
        }
    }

    // Messages

    fun handle(m: JSONObject, s: Session) {
        val id = runCatching { UUID.fromString(m.getString("xid")) }.getOrNull() ?: return
        val t = find(id)
        if (t != null && t.peer != host.peerId()) return
        when (m.getString("t")) {
            "xfer.get" -> serve(id, m, s)
            "xfer.offer" -> try { receiveOffer(id, m, s) } catch (e: Exception) { fail(id, e, s) }
            "xfer.exists" -> compareExisting(id, m, s)
            "xfer.conflict" -> conflict(id)
            "xfer.accept" -> accepted(id, m.optLong("offset"), s)
            "xfer.ack" -> {
                val j = jobs[id] ?: return
                j.acked = maxOf(j.acked, minOf(m.optLong("received"), j.position))
                progress(id, j, j.acked); pump(id, s)
            }
            "xfer.done" -> finishReceiving(id, m.optString("sha256"), s)
            "xfer.result" -> {
                val ok = m.optBoolean("ok"); val same = m.optBoolean("identical"); val skipped = m.optBoolean("skipped")
                if (ok) edit(id) { it.copy(done = it.size) }
                end(id, if (!ok) State.FAILED else if (skipped) State.SKIPPED else State.DONE,
                    if (same) SAME else if (skipped) SKIPPED else m.optString("error").ifEmpty { null })
            }
            "xfer.cancel" -> m.optString("error").let { e -> if (e.isEmpty()) end(id, State.CANCELLED, "Cancelled on the other device") else end(id, State.FAILED, e) }
        }
    }

    // Sending

    private fun offer(id: UUID, job: Job, s: Session, name: String? = null) {
        val t = find(id)
        if (t == null || t.state != State.ACTIVE) { job.close(); return }
        drop(id); jobs[id] = job
        val n = job.node!!
        if (n.isDir) throw Refused("The original file was moved or deleted")
        if (n.size < 0) throw Refused("This item has no downloadable content")
        checkSize(n.size)
        edit(id) { it.copy(name = name ?: it.name, size = n.size, mtime = n.mtime) }
        val x = find(id)!!
        s.send(msg("xfer.offer", id).put("name", x.name).put("size", x.size).put("mtime", x.mtime).put("pull", !x.mine).put("conflict", x.policy)
            .put("root", x.destRoot).put("path", x.destPath).put("rel", x.rel))
        host.changed()
    }

    private fun serve(id: UUID, m: JSONObject, s: Session) {
        find(id)?.let { if (it.mine || !it.outgoing) return }
        drop(id); items = items.filter { it.id != id }
        items = items + Transfer(id, host.peerId()!!, true, false, m.optString("path").substringAfterLast('/').ifEmpty { "Folder" }, state = State.ACTIVE)
        background(id, s, {
            val root = host.roots().firstOrNull { it.id == m.optString("root") } ?: throw Refused("This folder is not shared")
            val n = root.node.walk(m.optString("path"))
            if (!n.isDir) Triple(n, n.name, null)
            else { val name = n.name.ifEmpty { root.name }; val z = File(temp, "$id.zip"); zip(n, z); Triple(FileNode(z) as Node, "$name.zip", z) }
        }) { (n, name, z) -> offer(id, Job(n, null).apply { temp = z }, s, name) }
    }

    private fun zip(n: Node, out: File) = ZipOutputStream(out.outputStream().buffered()).use { z ->
        fun add(d: Node, prefix: String) {
            z.putNextEntry(ZipEntry(prefix)); z.closeEntry()
            for (c in d.list()) {
                if (c.isDir) add(c, "$prefix${c.name}/")
                else { z.putNextEntry(ZipEntry(prefix + c.name).apply { time = c.mtime }); c.open().use { it.copyTo(z) }; z.closeEntry() }
            }
        }
        add(n, "${n.name}/")
    }

    private fun compareExisting(id: UUID, m: JSONObject, s: Session) {
        val job = jobs[id] ?: return
        val t = find(id) ?: return
        fun clash() {
            if (t.mine) conflict(id)
            else { s.send(msg("xfer.conflict", id)); drop(id); items = items.filter { it.id != id }; host.changed() }
        }
        val theirs = m.optString("sha256")
        if (theirs.isEmpty() || m.optLong("size") != t.size) return clash()
        background(id, s, { job.node!!.open().use(::hash) }) { mine ->
            if (jobs[id] !== job) return@background
            if (mine != theirs) return@background clash()
            s.send(msg("xfer.result", id).put("ok", true).put("identical", true))
            edit(id) { it.copy(done = it.size) }; end(id, State.DONE, SAME)
        }
    }

    private fun conflict(id: UUID) {
        if (find(id)?.mine != true) return
        drop(id)
        edit(id) { it.copy(state = State.CONFLICT, speed = 0.0, note = "A different file with this name already exists") }
        save(); schedule()
    }

    private fun accepted(id: UUID, offset: Long, s: Session) {
        val job = jobs[id] ?: return
        val t = find(id) ?: return
        if (!t.outgoing || job.input != null || offset !in 0..t.size) return
        background(id, s, {
            // Reading up to the offset both rebuilds the hash and positions the stream.
            val sha = MessageDigest.getInstance("SHA-256"); val i = job.node!!.open()
            try { feed(sha, i, offset) } catch (e: Exception) { i.close(); throw e }
            i to sha
        }) { (i, sha) ->
            if (jobs[id] !== job || job.input != null) { i.close(); return@background }
            job.input = i; job.hash = sha; job.position = offset; job.acked = offset; job.sampleBytes = offset; job.sampleAt = System.nanoTime()
            edit(id) { it.copy(done = offset) }
            pump(id, s)
        }
    }

    private fun pump(id: UUID, s: Session) {
        val j = jobs[id] ?: return
        val i = j.input ?: return
        val size = find(id)?.size ?: return
        val window = if (s.label == Session.RELAY) RELAY_WINDOW else WINDOW
        try {
            while (j.position < size && j.position - j.acked < window) {
                val want = minOf(j.buffer.size.toLong(), size - j.position).toInt()
                var n = 0
                while (n < want) { val r = i.read(j.buffer, n, want - n); if (r < 0) throw Refused(MOVED); n += r }
                j.hash.update(j.buffer, 0, n)
                s.sendData(id, j.position, j.buffer, n)
                j.position += n
            }
            if (j.position == size) {
                i.close(); j.input = null
                s.send(msg("xfer.done", id).put("sha256", j.hash.digest().hex()))
            }
        } catch (e: Exception) { fail(id, e, s) }
    }

    // Receiving

    private fun receiveOffer(id: UUID, m: JSONObject, s: Session) {
        val pull = m.optBoolean("pull"); val name = safeName(m.getString("name"))
        val size = m.getLong("size"); val mtime = m.getLong("mtime"); val asked = m.optString("conflict", "ask")
        if (size < 0) throw Refused("Bad size")
        val t = find(id)
        if (t != null) { if (t.outgoing || t.mine != pull || (pull && t.state != State.ACTIVE)) return }
        else { if (pull) return; items = items + Transfer(id, host.peerId()!!, false, false, name) }
        drop(id)
        edit(id) { it.copy(name = name, size = size, mtime = mtime, state = State.ACTIVE, note = null, policy = if (pull) it.policy else asked) }
        checkSize(size)
        val policy = find(id)!!.policy
        val rootId = if (pull || !m.has("root")) null else m.getString("root")
        val path = m.optString("path"); val rel = if (pull) "" else m.optString("rel")
        splitPath(path); splitPath(rel)
        val job = Job(null, File(partials, "$id-$size-$mtime.part"))
        jobs[id] = job; host.changed()

        background(id, s, {
            val base = if (rootId == null) host.downloads()
                else (host.roots().firstOrNull { it.id == rootId } ?: throw Refused("This folder is not shared")).node.walk(path)
            val dest = base.makeDirs(rel)
            val there = dest.child(name)
            if (there != null && policy == "skip") return@background { s.send(msg("xfer.result", id).put("ok", true).put("skipped", true)); end(id, State.SKIPPED, SKIPPED) }
            if (there != null && policy == "ask") {
                val r = msg("xfer.exists", id)
                if (!there.isDir) { r.put("size", there.size); if (there.size == size) r.put("sha256", there.open().use(::hash)) }
                return@background { s.send(r) }
            }
            val part = job.part!!
            val f = RandomAccessFile(part, "rw")
            try {
                val offset = if (f.length() <= size) f.length() else 0
                f.setLength(offset)
                // The verified file is copied out of private storage at the end, so both copies must fit briefly.
                if (partials.usableSpace < (size - offset) + size + (50L shl 20)) throw Refused("Not enough free space on the phone")
                val sha = MessageDigest.getInstance("SHA-256")
                part.inputStream().use { feed(sha, it, offset) }
                f.seek(offset)
                return@background {
                    if (jobs[id] !== job) f.close() else {
                        job.output = f; job.hash = sha; job.position = offset; job.acked = offset; job.dest = dest
                        job.sampleBytes = offset; job.sampleAt = System.nanoTime()
                        edit(id) { it.copy(done = offset) }
                        s.send(msg("xfer.accept", id).put("offset", offset))
                    }
                }
            } catch (e: Exception) { f.close(); throw e }
        }) { finish: () -> Unit -> finish() }
    }

    fun data(id: UUID, offset: Long, d: ByteArray, s: Session) {
        val t = find(id) ?: return
        val j = jobs[id] ?: return
        val f = j.output ?: return
        if (t.outgoing || t.peer != host.peerId()) return
        try {
            if (offset != j.position || j.position + d.size > t.size) throw Refused("Unexpected data")
            f.write(d); j.hash.update(d); j.position += d.size
            if (j.position - j.acked >= (if (s.label == Session.RELAY) RELAY_ACK else ACK_EVERY) || j.position == t.size) {
                j.acked = j.position
                progress(id, j, j.position)
                s.send(msg("xfer.ack", id).put("received", j.position))
            }
        } catch (e: Exception) { fail(id, e, s) }
    }

    private fun finishReceiving(id: UUID, expected: String, s: Session) {
        val t = find(id) ?: return
        val j = jobs[id] ?: return
        val f = j.output ?: return
        val dest = j.dest ?: return
        f.close(); j.output = null
        val part = j.part!!
        if (j.position != t.size || j.hash.digest().hex() != expected) { part.delete(); return fail(id, Refused("Integrity check failed. Please send it again"), s) }
        background(id, s, { publish(dest, t.name, part, t.policy).also { part.delete() } }) { n ->
            edit(id) { it.copy(name = n.name, finalUri = n.uri, done = it.size) }
            s.send(msg("xfer.result", id).put("ok", true)); end(id, State.DONE)
        }
    }

    /** Copies a verified file to its folder. A replaced file is deleted only once the new one is completely written. */
    private fun publish(dir: Node, name: String, part: File, policy: String): Node {
        val old = dir.child(name)
        val c = dir.create(dir.freeName(name))
        try { c.out.use { o -> part.inputStream().use { it.copyTo(o, 1 shl 18) } } } catch (e: Exception) { runCatching { c.node.delete() }; throw e }
        if (old == null || old.isDir || policy != "overwrite") return c.node
        old.delete()
        return c.node.rename(name)
    }

    // Helpers

    private fun relayLimit() = if (host.session()?.label == Session.RELAY && host.relayMaxMb > 0) host.relayMaxMb.toLong() shl 20 else Long.MAX_VALUE

    private fun checkSize(n: Long) {
        if (n > relayLimit()) throw Refused("Larger than the relay limit. Try again on the same Wi-Fi")
        val mb = host.maxTransferMb; if (mb > 0 && n > mb.toLong() shl 20) throw Refused("Larger than the $mb MB limit set on the phone") }

    private fun progress(id: UUID, j: Job, bytes: Long) {
        val dt = (System.nanoTime() - j.sampleAt) / 1e9
        val now = if (dt >= 0.5) (bytes - j.sampleBytes) / dt else null
        if (now != null) { j.sampleAt = System.nanoTime(); j.sampleBytes = bytes }
        edit(id) { it.copy(done = bytes, speed = if (now == null) it.speed else if (it.speed == 0.0) now else it.speed * 0.7 + now * 0.3) }
        if (now != null) host.changed()
    }

    private fun fail(id: UUID, e: Throwable, s: Session) {
        val text = e.message ?: "Something went wrong"
        s.send(msg("xfer.cancel", id).put("error", text)); end(id, State.FAILED, text)
    }

    private fun end(id: UUID, state: State, note: String? = null) {
        drop(id)
        val t = find(id) ?: return
        if (t.finished) return
        edit(id) { it.copy(state = state, speed = 0.0, note = note) }
        if (state == State.CANCELLED) partials.listFiles()?.filter { it.name.startsWith(id.toString()) }?.forEach { it.delete() }
        // Failed and cancelled items keep their spooled copy so Retry works.
        if (state == State.DONE || state == State.SKIPPED) cleanSource(t)
        val done = find(id)!!
        host.transferFinished(done)
        val old = items.filter { it.finished }.dropLast(200)
        if (old.isNotEmpty()) { old.forEach(::cleanSource); items = items - old.toSet() }
        save(); schedule()
    }

    private fun cleanSource(t: Transfer) { if (t.temporary) t.source?.let { File(it).delete() } }
    private fun drop(id: UUID) { jobs.remove(id)?.close() }

    companion object {
        const val WINDOW = 4L shl 20
        const val ACK_EVERY = 1L shl 20
        const val RELAY_WINDOW = 1L shl 20
        const val RELAY_ACK = 256L shl 10
        const val SLOTS = 3
        private const val SAME = "Already there (identical file)"
        private const val SKIPPED = "Skipped: a file with this name exists"
        private const val MOVED = "The file changed while sending"
        fun msg(t: String, id: UUID): JSONObject = JSONObject().put("t", t).put("xid", id.toString())
        fun hash(i: InputStream): String {
            val sha = MessageDigest.getInstance("SHA-256"); val b = ByteArray(1 shl 18)
            while (true) { val n = i.read(b); if (n < 0) break; sha.update(b, 0, n) }
            return sha.digest().hex()
        }
        private fun feed(sha: MessageDigest, i: InputStream, count: Long) {
            val b = ByteArray(1 shl 18); var left = count
            while (left > 0) { val n = i.read(b, 0, minOf(left, b.size.toLong()).toInt()); if (n < 0) throw Refused(MOVED); sha.update(b, 0, n); left -= n }
        }
    }
}
