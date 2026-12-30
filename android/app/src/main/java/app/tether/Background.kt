package app.tether

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.IBinder
import android.os.PowerManager
import android.service.quicksettings.TileService
import android.widget.Toast
import app.tether.core.State
import app.tether.core.Transfer
import java.util.concurrent.atomic.AtomicInteger

object Notes {
    private val next = AtomicInteger(100)
    private fun nm(c: Context) = c.getSystemService(NotificationManager::class.java)
    fun setup(c: Context) = nm(c).createNotificationChannels(listOf(
        NotificationChannel("link", "Connection and progress", NotificationManager.IMPORTANCE_LOW),
        NotificationChannel("events", "Transfers and devices", NotificationManager.IMPORTANCE_DEFAULT)))

    private fun activity(c: Context, i: Intent, code: Int) = PendingIntent.getActivity(c, code, i, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)

    fun event(c: Context, title: String, text: String, open: Transfer?) {
        val id = next.incrementAndGet()
        val i = open?.let { Engine.openIntent(it) } ?: Intent(c, MainActivity::class.java)
        nm(c).notify(id, Notification.Builder(c, "events").setSmallIcon(R.drawable.ic_link).setContentTitle(title).setContentText(text)
            .setAutoCancel(true).setContentIntent(activity(c, i, id)).build())
    }

    fun ongoing(c: Context, s: Snapshot): Notification {
        val moving = s.transfers.filter { it.state == State.ACTIVE }
        val b = Notification.Builder(c, "link").setSmallIcon(R.drawable.ic_link).setOngoing(true).setOnlyAlertOnce(true)
            .setContentIntent(activity(c, Intent(c, MainActivity::class.java), 1))
        val name = s.peer?.name ?: "your Mac"
        if (moving.isNotEmpty()) {
            val total = moving.sumOf { it.size }; val done = moving.sumOf { it.done }
            b.setContentTitle(if (moving.size == 1) moving[0].name else "${moving.size} files").setContentText("${size(done)} of ${size(total)} · ${size(moving.sumOf { it.speed }.toLong())}/s")
            b.setProgress(1000, if (total > 0) (done * 1000 / total).toInt() else 0, total == 0L)
        } else {
            b.setContentTitle(if (s.online) "Connected to $name" else "Looking for $name")
            if (s.pending.isNotEmpty()) b.setContentText("${s.pending.size} waiting to transfer")
            if (s.online) b.addAction(Notification.Action.Builder(null, "Send clipboard", activity(c, Intent(c, ClipActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK), 2)).build())
        }
        return b.build()
    }
    fun update(c: Context, s: Snapshot) = nm(c).notify(SyncService.ID, ongoing(c, s))
}

/** Keeps the connection alive while the app is closed. Runs only when a Mac is paired. */
class SyncService : Service() {
    override fun onBind(i: Intent?): IBinder? = null
    override fun onStartCommand(i: Intent?, flags: Int, id: Int): Int {
        startForeground(ID, Notes.ongoing(this, Engine.snap), ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
        running = true
        return START_STICKY
    }
    override fun onDestroy() { running = false; super.onDestroy() }

    companion object {
        const val ID = 1
        @Volatile private var running = false
        private var wake: PowerManager.WakeLock? = null
        private var wifi: WifiManager.WifiLock? = null

        fun sync(c: Context) {
            val i = Intent(c, SyncService::class.java)
            // Starting is refused when the app is launched in the background; opening the app starts it then.
            if (Engine.snap.peers.isNotEmpty() || Engine.pairing is Pairing.Done) runCatching { c.startForegroundService(i) } else c.stopService(i)
        }

        /** Holds the CPU and Wi-Fi awake only while data moves. */
        @Synchronized fun refresh(c: Context, s: Snapshot) {
            if (s.peers.isEmpty()) c.stopService(Intent(c, SyncService::class.java))
            if (running) Notes.update(c, s)
            val busy = s.transfers.any { it.state == State.ACTIVE }
            if (busy && wake == null) {
                wake = c.getSystemService(PowerManager::class.java).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "tether:transfer").apply { setReferenceCounted(false) }
                @Suppress("DEPRECATION")
                wifi = c.getSystemService(WifiManager::class.java).createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "tether:transfer").apply { acquire() }
            }
            if (busy) wake?.acquire(10 * 60_000L)
            if (!busy && wake != null) { wake?.release(); wifi?.release(); wake = null; wifi = null }
        }
    }
}

class BootReceiver : BroadcastReceiver() {
    // Creating the process already ran App.onCreate, which loads everything; this makes sure the service is up.
    override fun onReceive(c: Context, i: Intent) {
        SyncService.sync(c)
        // Android closes the app to update it, so say when it is done.
        if (i.action == Intent.ACTION_MY_PACKAGE_REPLACED) Notes.event(c, "Tether was updated", "Now version ${BuildConfig.VERSION_NAME}. Tap to open", null)
    }
}

/** Android lets only the focused window read the clipboard, so this invisible one takes focus, reads, sends and closes. */
class ClipActivity : Activity() {
    override fun onWindowFocusChanged(has: Boolean) {
        super.onWindowFocusChanged(has)
        if (!has || isFinishing) return
        val ok = Engine.readClipboard(manual = true)
        Toast.makeText(this, if (!ok) "The clipboard has no text" else if (Engine.snap.online) "Sent to ${Engine.snap.peer?.name}" else "Mac is offline. Saved to history only", Toast.LENGTH_SHORT).show()
        finish()
    }
}

class ClipTile : TileService() {
    override fun onClick() {
        val i = Intent(this, ClipActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        if (Build.VERSION.SDK_INT >= 34) startActivityAndCollapse(PendingIntent.getActivity(this, 3, i, PendingIntent.FLAG_IMMUTABLE))
        else @Suppress("DEPRECATION") startActivityAndCollapse(i)
    }
}

/** Target of the Share sheet and of "Send to Mac" on selected text. */
class ShareActivity : Activity() {
    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        if (b != null) { finish(); return }
        if (Engine.snap.peer == null) { say("Pair your Mac first"); startActivity(Intent(this, MainActivity::class.java)); finish(); return }
        val name = Engine.snap.peer!!.name
        val uris = @Suppress("DEPRECATION") when (intent.action) {
            Intent.ACTION_SEND -> listOfNotNull(intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM))
            Intent.ACTION_SEND_MULTIPLE -> intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM).orEmpty().filterNotNull()
            else -> emptyList()
        }.filter { it.scheme == "content" } // a file: address could point at this app's own private data
            .filter { it.authority?.startsWith(packageName) != true }
        val text = (intent.getCharSequenceExtra(Intent.EXTRA_PROCESS_TEXT) ?: intent.getCharSequenceExtra(Intent.EXTRA_TEXT))?.toString()
        if (uris.isNotEmpty()) {
            say(if (Engine.snap.online) "Sending to $name" else "Will send when $name is back")
            // Stay open until the files are read: the permission to read them ends with this window.
            Engine.send(uris) { e -> runOnUiThread { e?.let(::say); finish() } }
        } else {
            if (!text.isNullOrEmpty()) { Engine.sendClip(text, null, true); say(if (Engine.snap.online) "Copied to $name" else "$name is offline. Saved to history only") } else say("Nothing to send")
            finish()
        }
    }
    private fun say(s: String) = Toast.makeText(this, s, Toast.LENGTH_SHORT).show()
}
