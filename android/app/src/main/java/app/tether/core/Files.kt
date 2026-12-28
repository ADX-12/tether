package app.tether.core

import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.InputStream
import java.io.OutputStream

class Refused(message: String) : Exception(message)

class Created(val out: OutputStream, val node: Node)

/** A file or folder, whichever Android API it lives behind. */
interface Node {
    val name: String
    val isDir: Boolean
    val size: Long
    val mtime: Long
    /** content: or file: address used to open it later. */
    val uri: String
    fun list(): List<Node>
    fun child(name: String): Node? = list().firstOrNull { it.name == name }
    fun open(): InputStream
    fun mkdir(name: String): Node
    fun create(name: String): Created
    fun rename(name: String): Node
    fun delete()
}

class Root(val id: String, val name: String, val node: Node)

fun safeName(n: String): String {
    if (n.isEmpty() || n == "." || n == ".." || '/' in n || '\u0000' in n || n.toByteArray().size > 255) throw Refused("Invalid file name")
    return n
}

fun splitPath(p: String): List<String> = p.split('/').filter { it.isNotEmpty() }.map(::safeName)

fun Node.walk(path: String): Node = splitPath(path).fold(this) { n, part -> n.child(part) ?: throw Refused("File not found") }

fun Node.makeDirs(path: String): Node = splitPath(path).fold(this) { n, part ->
    n.child(part)?.also { if (!it.isDir) throw Refused("$part is a file, not a folder") } ?: n.mkdir(part)
}

fun Node.freeName(name: String): String {
    val taken = list().map { it.name.lowercase() }.toSet()
    val dot = name.lastIndexOf('.').takeIf { it > 0 } ?: name.length
    return generateSequence(0) { it + 1 }.map { if (it == 0) name else "${name.substring(0, dot)} ($it)${name.substring(dot)}" }
        .first { it.lowercase() !in taken }
}

/** Plain files. `base` is the canonical path of the shared folder; anything resolving outside it is refused. */
class FileNode(private val file: File, private val base: String = file.canonicalPath) : Node {
    override val name: String get() = file.name
    override val isDir get() = file.isDirectory
    override val size get() = file.length()
    override val mtime get() = file.lastModified()
    override val uri: String get() = file.toURI().toString()
    private fun at(n: String): FileNode {
        val f = File(file, safeName(n)); val c = f.canonicalPath
        if (c != base && !c.startsWith("$base/")) throw Refused("That path is outside the shared folder")
        return FileNode(f, base)
    }
    override fun list(): List<Node> = (file.listFiles() ?: throw Refused("Android did not allow reading this folder"))
        .filter { !it.isHidden }.mapNotNull { runCatching { at(it.name) }.getOrNull() }
    override fun child(name: String): Node? = at(name).takeIf { it.file.exists() }
    override fun open(): InputStream = file.inputStream()
    override fun mkdir(name: String): Node = at(name).also { if (!it.file.mkdir()) throw Refused("Could not create the folder") }
    override fun create(name: String): Created = at(name).let { Created(it.file.outputStream(), it) }
    override fun rename(name: String): Node {
        val to = File(file.parentFile, safeName(name))
        if (to.exists() && !to.name.equals(file.name, true)) throw Refused("An item named $name already exists")
        if (!file.renameTo(to)) throw Refused("Could not rename")
        return FileNode(to, base)
    }
    override fun delete() { if (!file.deleteRecursively()) throw Refused("Could not delete") }
}

/** Answers file requests from the Mac. Runs off the engine thread. */
fun handleFileRequest(m: JSONObject, roots: List<Root>): JSONObject {
    val path = m.optString("path")
    fun root() = roots.firstOrNull { it.id == m.optString("root") }?.node ?: throw Refused("This folder is not shared")
    fun item() = if (splitPath(path).isEmpty()) throw Refused("The shared folder itself cannot be changed") else root().walk(path)
    fun entry(n: Node, name: String = n.name) = JSONObject().put("name", name).put("dir", n.isDir).put("size", if (n.isDir) 0 else n.size).put("mtime", n.mtime)
    val out = JSONObject()
    when (m.getString("t")) {
        "fs.roots" -> out.put("roots", JSONArray(roots.map { JSONObject().put("id", it.id).put("name", it.name) }))
        "fs.list" -> out.put("entries", JSONArray(root().walk(path).list().map { entry(it) }))
        "fs.search" -> {
            val q = m.optString("query").trim(); val found = JSONArray()
            fun scan(n: Node, prefix: String) {
                for (c in runCatching { n.list() }.getOrDefault(emptyList())) {
                    if (found.length() >= 500) return
                    if (c.name.contains(q, true)) found.put(entry(c, prefix + c.name))
                    if (c.isDir) scan(c, prefix + c.name + "/")
                }
            }
            if (q.isNotEmpty()) scan(root().walk(path), "")
            out.put("entries", found)
        }
        "fs.mkdir" -> {
            val parts = splitPath(path); if (parts.isEmpty()) throw Refused("Invalid file name")
            val parent = root().walk(parts.dropLast(1).joinToString("/"))
            if (parent.child(parts.last()) != null) throw Refused("An item named ${parts.last()} already exists")
            parent.mkdir(parts.last())
        }
        "fs.rename" -> item().rename(safeName(m.optString("newName")))
        "fs.delete" -> item().delete()
        else -> throw Refused("Unknown request")
    }
    return out
}
