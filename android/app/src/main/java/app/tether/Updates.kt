package app.tether

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.os.Build
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.tether.core.Release
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** Downloads an update straight into Android's installer, which only accepts a newer Tether signed with the same key. */
object Updates {
    var available by mutableStateOf<Release?>(null)
    var status by mutableStateOf("Tap to check")
    var busy by mutableStateOf(false)
    var progress by mutableFloatStateOf(0f)
    /** Android's own question, when it wants to ask one. */
    var confirm by mutableStateOf<Intent?>(null)
    private val scope: CoroutineScope = MainScope()
    private const val MAX = 200L shl 20

    fun check() {
        if (busy) return
        busy = true; status = "Checking"
        scope.launch {
            status = runCatching { withContext(Dispatchers.IO) { Release.latest(BuildConfig.UPDATE_SERVER) } }.fold({
                available = it.takeIf { r -> r.newerThan(BuildConfig.VERSION_NAME) }
                if (available != null) "Tap to install. Your pairing and settings stay" else "You have the latest version"
            }, { "Could not check. Try again later" })
            busy = false
        }
    }

    fun install(c: Context) {
        val url = available?.apk
        if (busy) return
        if (url == null) { status = "This version has no automatic update. Use the download page"; return }
        val app = c.applicationContext
        busy = true; progress = 0f; confirm = null; status = "Downloading"
        scope.launch {
            // The rest arrives in UpdateReceiver.
            runCatching { withContext(Dispatchers.IO) { download(app, url) } }.onSuccess { if (busy) status = "Installing" }.onFailure { fail("Could not download the update. Tap to try again") }
        }
    }

    private fun download(c: Context, url: String) {
        val pi = c.packageManager.packageInstaller
        pi.mySessions.forEach { runCatching { pi.abandonSession(it.sessionId) } }
        val conn = Release.open(url)
        conn.setRequestProperty("Accept-Encoding", "identity") // Compression would hide the size.
        try {
            val size = conn.contentLengthLong
            require(conn.responseCode == 200 && size in 1..MAX)
            val p = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
            p.setAppPackageName(c.packageName); p.setSize(size) // Any other app is refused.
            val id = pi.createSession(p)
            try {
                pi.openSession(id).use { s ->
                    s.openWrite("tether", 0, size).use { out ->
                        conn.inputStream.use { input ->
                            val b = ByteArray(1 shl 16); var done = 0L
                            while (true) {
                                val n = input.read(b); if (n < 0) break
                                out.write(b, 0, n); done += n; progress = done.toFloat() / size
                            }
                            require(done == size)
                        }
                        s.fsync(out)
                    }
                    // Mutable, because Android adds the result to it. It can only reach our own receiver.
                    val flags = PendingIntent.FLAG_UPDATE_CURRENT or if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0
                    s.commit(PendingIntent.getBroadcast(c, id, Intent(c, UpdateReceiver::class.java), flags).intentSender)
                }
            } catch (e: Exception) { runCatching { pi.abandonSession(id) }; throw e }
        } finally { conn.disconnect() }
    }

    fun askAndroid(c: Context) {
        val i = confirm ?: return
        runCatching { c.startActivity(Intent(i).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }.onFailure { fail("Android could not show its install question. Use the download page") }
    }

    fun fail(text: String) { busy = false; confirm = null; status = text }

    fun result(c: Context, i: Intent) {
        when (i.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)) {
            PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                @Suppress("DEPRECATION") val ask = i.getParcelableExtra<Intent>(Intent.EXTRA_INTENT) ?: return fail("Android refused the update. Use the download page")
                // Stays tappable: Android ignores the request below if you have left the app.
                busy = false; confirm = ask; status = "Choose Update when Android asks. Tether then closes, and a notification tells you when it is ready. Tap here to see the question again"; askAndroid(c)
            }
            PackageInstaller.STATUS_SUCCESS -> { busy = false; confirm = null; status = "Updated" }
            PackageInstaller.STATUS_FAILURE_ABORTED -> fail("Not installed. Tap to try again")
            PackageInstaller.STATUS_FAILURE_STORAGE -> fail("Not enough free space on the phone")
            PackageInstaller.STATUS_FAILURE_BLOCKED -> fail("Android or a security app blocked the update")
            else -> fail("The update is damaged or was not made by the developer. Nothing was changed")
        }
    }
}

class UpdateReceiver : BroadcastReceiver() {
    override fun onReceive(c: Context, i: Intent) = Updates.result(c, i)
}
