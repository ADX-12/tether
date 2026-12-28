package app.tether

import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Environment
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.webkit.MimeTypeMap
import app.tether.core.*
import java.io.File
import java.io.InputStream
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Files encrypted with a key that never leaves Android Keystore. */
class Vault(private val dir: File) {
    private val key: SecretKey by lazy {
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (ks.getKey("tether", null) as? SecretKey) ?: KeyGenerator.getInstance("AES", "AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder("tether", KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).setKeySize(256).build())
            generateKey()
        }
    }
    init { dir.mkdirs() }

    @Synchronized fun save(name: String, data: ByteArray) {
        val c = Cipher.getInstance("AES/GCM/NoPadding").apply { init(Cipher.ENCRYPT_MODE, key); updateAAD(name.toByteArray()) }
        val tmp = File(dir, "$name.tmp")
        tmp.writeBytes(c.iv + c.doFinal(data))
        tmp.renameTo(File(dir, name))
    }
    @Synchronized fun load(name: String): ByteArray? {
        val f = File(dir, name); if (!f.exists()) return null
        return runCatching {
            val d = f.readBytes()
            Cipher.getInstance("AES/GCM/NoPadding").run { init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, d, 0, 12)); updateAAD(name.toByteArray()); doFinal(d, 12, d.size - 12) }
        }.getOrNull()
    }
}

fun mimeOf(name: String): String =
    MimeTypeMap.getSingleton().getMimeTypeFromExtension(name.substringAfterLast('.', "").lowercase()) ?: "application/octet-stream"

/** A document reached through the Storage Access Framework, inside a folder the user picked. */
class SafNode(private val ctx: Context, private val doc: Uri, override val name: String, private val mime: String,
              override val size: Long, override val mtime: Long) : Node {
    override val isDir get() = mime == Document.MIME_TYPE_DIR
    override val uri get() = doc.toString()
    private val cr get() = ctx.contentResolver

    override fun list(): List<Node> {
        val kids = DocumentsContract.buildChildDocumentsUriUsingTree(doc, DocumentsContract.getDocumentId(doc))
        val out = ArrayList<Node>()
        cr.query(kids, COLS, null, null, null)?.use { c ->
            while (c.moveToNext()) {
                val n = c.getString(1) ?: continue
                if (!n.startsWith(".")) out += SafNode(ctx, DocumentsContract.buildDocumentUriUsingTree(doc, c.getString(0)), n, c.getString(2) ?: "",
                    if (c.isNull(3)) -1 else c.getLong(3), c.getLong(4))
            }
        } ?: throw Refused("Android did not allow reading this folder")
        return out
    }
    override fun open(): InputStream = cr.openInputStream(doc) ?: throw Refused("Could not open $name")
    private fun make(mime: String, n: String): SafNode =
        single(ctx, DocumentsContract.createDocument(cr, doc, mime, safeName(n)) ?: throw Refused("Could not create $n"))
    override fun mkdir(name: String): Node = make(Document.MIME_TYPE_DIR, name)
    override fun create(name: String): Created = make(mimeOf(name), name).let { Created(cr.openOutputStream(it.doc) ?: throw Refused("Could not write $name"), it) }
    override fun rename(name: String): Node =
        single(ctx, DocumentsContract.renameDocument(cr, doc, safeName(name)) ?: doc)
    override fun delete() { if (!DocumentsContract.deleteDocument(cr, doc)) throw Refused("Could not delete $name") }

    companion object {
        private val COLS = arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME, Document.COLUMN_MIME_TYPE, Document.COLUMN_SIZE, Document.COLUMN_LAST_MODIFIED)
        fun tree(ctx: Context, tree: Uri) = single(ctx, DocumentsContract.buildDocumentUriUsingTree(tree, DocumentsContract.getTreeDocumentId(tree)))
        fun single(ctx: Context, doc: Uri): SafNode = ctx.contentResolver.query(doc, COLS, null, null, null)?.use { c ->
            if (!c.moveToFirst()) null else SafNode(ctx, doc, c.getString(1) ?: "File", c.getString(2) ?: "", if (c.isNull(3)) -1 else c.getLong(3), c.getLong(4))
        } ?: throw Refused("The original file was moved or deleted")
    }
}

/** Download/Tether through MediaStore, which needs no permission for files this app creates. */
class DownloadsNode(private val ctx: Context, private val path: String, private val row: Uri? = null, override val name: String = path.substringAfterLast('/'),
                    override val size: Long = 0, override val mtime: Long = 0) : Node {
    override val isDir get() = row == null
    override val uri get() = (row ?: "").toString()
    private val cr get() = ctx.contentResolver
    private val table = MediaStore.Downloads.EXTERNAL_CONTENT_URI

    override fun list(): List<Node> {
        val out = ArrayList<Node>()
        cr.query(table, arrayOf("_id", "_display_name", "_size", "date_modified"), "relative_path = ?", arrayOf("$path/"), null)?.use { c ->
            while (c.moveToNext()) out += DownloadsNode(ctx, path, Uri.withAppendedPath(table, c.getString(0)), c.getString(1) ?: continue, c.getLong(2), c.getLong(3) * 1000)
        }
        return out
    }
    override fun open(): InputStream = cr.openInputStream(row!!) ?: throw Refused("Could not open $name")
    override fun mkdir(name: String): Node = DownloadsNode(ctx, "$path/${safeName(name)}") // MediaStore makes folders with their first file
    override fun create(name: String): Created {
        val v = ContentValues().apply { put("_display_name", safeName(name)); put("mime_type", mimeOf(name)); put("relative_path", path) }
        val u = cr.insert(table, v) ?: throw Refused("Could not create $name")
        return Created(cr.openOutputStream(u) ?: throw Refused("Could not write $name"), at(u))
    }
    override fun rename(name: String): Node { cr.update(row!!, ContentValues().apply { put("_display_name", safeName(name)) }, null, null); return at(row) }
    override fun delete() { cr.delete(row!!, null, null) }
    /** MediaStore may adjust a name that is taken by another app's file, so read back what it used. */
    private fun at(u: Uri) = DownloadsNode(ctx, path, u, cr.query(u, arrayOf("_display_name"), null, null, null)?.use { if (it.moveToFirst()) it.getString(0) else null } ?: name)
}

/** Name and size of a shared content address. */
fun describe(ctx: Context, u: Uri): Pair<String, Long> =
    ctx.contentResolver.query(u, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use {
        if (it.moveToFirst()) (it.getString(0) ?: "File") to (if (it.isNull(1)) -1L else it.getLong(1)) else null
    } ?: ((u.lastPathSegment ?: "File").substringAfterLast('/') to -1L)

class StandardFolder(val id: String, val name: String, dir: String) {
    val file: File = Environment.getExternalStoragePublicDirectory(dir)
    companion object {
        val all = listOf(
            StandardFolder("std:downloads", "Downloads", Environment.DIRECTORY_DOWNLOADS), StandardFolder("std:documents", "Documents", Environment.DIRECTORY_DOCUMENTS),
            StandardFolder("std:pictures", "Pictures", Environment.DIRECTORY_PICTURES), StandardFolder("std:camera", "Camera", Environment.DIRECTORY_DCIM),
            StandardFolder("std:videos", "Videos", Environment.DIRECTORY_MOVIES), StandardFolder("std:music", "Music", Environment.DIRECTORY_MUSIC))
        val allowed get() = Environment.isExternalStorageManager()
    }
}
