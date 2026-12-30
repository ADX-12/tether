package app.tether

import android.Manifest
import android.annotation.SuppressLint
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION
import android.provider.Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS
import android.text.format.DateUtils
import android.text.format.Formatter
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.clickable
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import app.tether.core.Session
import app.tether.core.State
import app.tether.core.Transfer
import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.MultiFormatReader
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.common.HybridBinarizer
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.util.concurrent.Executors

@SuppressLint("StaticFieldLeak") private lateinit var app: android.content.Context
fun size(n: Long): String = if (::app.isInitialized) Formatter.formatShortFileSize(app, n) else "${n shr 20} MB"
private fun ago(t: Long) = DateUtils.getRelativeTimeSpanString(t, System.currentTimeMillis(), DateUtils.MINUTE_IN_MILLIS).toString()

class MainActivity : ComponentActivity() {
    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        app = applicationContext
        enableEdgeToEdge()
        setContent {
            val dark = when (Engine.snap.settings.theme) { "dark" -> true; "light" -> false; else -> isSystemInDarkTheme() }
            LaunchedEffect(dark) {
                val s = if (dark) androidx.activity.SystemBarStyle.dark(0) else androidx.activity.SystemBarStyle.light(0, 0)
                enableEdgeToEdge(s, s)
            }
            MaterialTheme(if (dark) Dark else Light) { Surface(Modifier.fillMaxSize()) { Root() } }
        }
    }
    override fun onStart() { super.onStart(); SyncService.sync(this); Engine.reconnect() }
    /** The one moment Android allows an app to read the clipboard by itself. */
    override fun onWindowFocusChanged(has: Boolean) { super.onWindowFocusChanged(has); if (has) Engine.readClipboard(manual = false) }
}

private val Light = lightColorScheme(primary = Color(0xFF14606B), onPrimary = Color.White, primaryContainer = Color(0xFFCDE9ED), onPrimaryContainer = Color(0xFF062A30),
    secondaryContainer = Color(0xFFD9E7E9), onSecondaryContainer = Color(0xFF12282C), background = Color(0xFFF7FAFA), surface = Color(0xFFF7FAFA),
    surfaceContainer = Color(0xFFEDF2F2), surfaceContainerLow = Color(0xFFF1F5F5), surfaceContainerHigh = Color(0xFFE7EDED), surfaceContainerHighest = Color(0xFFE1E8E8))
private val Dark = darkColorScheme(primary = Color(0xFF82D0DC), onPrimary = Color(0xFF00363E), primaryContainer = Color(0xFF104A54), onPrimaryContainer = Color(0xFFCDE9ED),
    secondaryContainer = Color(0xFF263B3F), onSecondaryContainer = Color(0xFFD5E5E8), background = Color(0xFF0E1415), surface = Color(0xFF0E1415),
    surfaceContainer = Color(0xFF182021), surfaceContainerLow = Color(0xFF141B1C), surfaceContainerHigh = Color(0xFF20292B), surfaceContainerHighest = Color(0xFF293335))
private val Good = Color(0xFF2E9E6B)
private val Warn = Color(0xFFCB7A12)

private enum class Tab(val label: String, val icon: Int?) {
    Home("Home", null), Clipboard("Clipboard", R.drawable.ic_clipboard), Files("Files", R.drawable.ic_folder), Transfers("Transfers", R.drawable.ic_transfers), Settings("Settings", null)
}

@Composable private fun Root() {
    var tab by rememberSaveable { mutableStateOf(Tab.Home) }
    var pairing by rememberSaveable { mutableStateOf(false) }
    val s = Engine.snap
    if (Build.VERSION.SDK_INT >= 33) {
        val ask = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) {}
        LaunchedEffect(s.peers.isNotEmpty()) { if (s.peers.isNotEmpty()) ask.launch(Manifest.permission.POST_NOTIFICATIONS) }
    }
    if (pairing) { PairScreen { pairing = false }; return }
    BackHandler(tab != Tab.Home) { tab = Tab.Home }
    Scaffold(bottomBar = {
        NavigationBar {
            for (t in Tab.entries) NavigationBarItem(tab == t, { tab = t }, label = { Text(t.label, maxLines = 1) }, icon = {
                BadgedBox({ if (t == Tab.Transfers && s.pending.isNotEmpty()) Badge { Text("${s.pending.size}") } }) {
                    if (t.icon != null) Icon(painterResource(t.icon), null, Modifier.size(24.dp)) else Icon(if (t == Tab.Home) Icons.Default.Home else Icons.Default.Settings, null)
                }
            })
        }
    }) { pad ->
        Box(Modifier.padding(pad).consumeWindowInsets(pad).fillMaxSize()) {
            when (tab) {
                Tab.Home -> Home(s, { pairing = true }) { tab = it }
                Tab.Clipboard -> Clipboard(s)
                Tab.Files -> Files(s) { pairing = true }
                Tab.Transfers -> Transfers(s)
                Tab.Settings -> SettingsScreen(s) { pairing = true }
            }
        }
    }
}

@Composable private fun Title(text: String, trailing: @Composable RowScope.() -> Unit = {}) =
    Row(Modifier.fillMaxWidth().padding(start = 20.dp, end = 8.dp, top = 12.dp, bottom = 8.dp).heightIn(min = 48.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(text, style = MaterialTheme.typography.headlineSmall, modifier = Modifier.weight(1f)); trailing()
    }
@Composable private fun Panel(title: String, content: @Composable ColumnScope.() -> Unit) =
    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(16.dp)).then(Modifier)) {
        Surface(color = MaterialTheme.colorScheme.surfaceContainer) {
            Column(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Text(title, style = MaterialTheme.typography.titleSmall, color = MaterialTheme.colorScheme.onSurfaceVariant); content()
            }
        }
    }
@Composable private fun Quiet(t: String, m: Modifier = Modifier) = Text(t, m, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
@Composable private fun Empty(title: String, text: String, action: @Composable () -> Unit = {}) =
    Column(Modifier.fillMaxSize().padding(36.dp), Arrangement.spacedBy(10.dp, Alignment.CenterVertically), Alignment.CenterHorizontally) {
        Text(title, style = MaterialTheme.typography.titleLarge, textAlign = TextAlign.Center)
        Text(text, textAlign = TextAlign.Center, color = MaterialTheme.colorScheme.onSurfaceVariant); action()
    }

@Composable private fun Home(s: Snapshot, pair: () -> Unit, go: (Tab) -> Unit) {
    val pick = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { if (it.isNotEmpty()) { Engine.send(it); go(Tab.Transfers) } }
    if (s.peer == null) return Empty("Pair your Mac", "Open Tether on the Mac and choose Show Pairing Code. Keep both devices on the same Wi-Fi.") { Button(pair) { Text("Scan pairing code") } }
    Column(Modifier.verticalScroll(rememberScrollState()).padding(horizontal = 16.dp).padding(bottom = 16.dp), Arrangement.spacedBy(14.dp)) {
        Spacer(Modifier.height(4.dp))
        Surface(shape = RoundedCornerShape(20.dp), color = MaterialTheme.colorScheme.primaryContainer, contentColor = MaterialTheme.colorScheme.onPrimaryContainer) {
            Column(Modifier.fillMaxWidth().padding(20.dp), Arrangement.spacedBy(8.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Icon(painterResource(R.drawable.ic_laptop), null, Modifier.size(34.dp)); Spacer(Modifier.width(14.dp))
                    Column(Modifier.weight(1f)) {
                        Text(s.peer.name, style = MaterialTheme.typography.titleLarge, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        Text(if (s.online) (if (s.via == Session.RELAY) "Connected through the relay" else "Connected over ${s.via}") else "Offline, last connected ${ago(s.peer.lastSeen)}", style = MaterialTheme.typography.bodyMedium)
                    }
                    if (!s.online) IconButton({ Engine.reconnect() }) { Icon(Icons.Default.Refresh, "Try again") }
                }
                if (s.online && s.total > 0) {
                    LinearProgressIndicator({ (s.total - s.free).toFloat() / s.total }, Modifier.fillMaxWidth(), trackColor = MaterialTheme.colorScheme.onPrimaryContainer.copy(alpha = .15f))
                    Text("${size(s.free)} free of ${size(s.total)}", style = MaterialTheme.typography.bodySmall)
                }
            }
        }
        Button({ pick.launch(arrayOf("*/*")) }, Modifier.fillMaxWidth().height(52.dp)) { Icon(painterResource(R.drawable.ic_upload), null); Spacer(Modifier.width(8.dp)); Text("Upload to Mac") }
        Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            FilledTonalButton({ go(Tab.Files) }, Modifier.weight(1f)) { Text("Browse Mac") }
            FilledTonalButton({ Engine.readClipboard(true) }, Modifier.weight(1f), enabled = s.online) { Text("Send clipboard") }
        }
        val scope = rememberCoroutineScope()
        val ctx = LocalContext.current
        var busy by remember { mutableStateOf(false) }
        fun ask(lock: Boolean) { busy = true; scope.launch { try { Toast.makeText(ctx, Engine.screen(lock), Toast.LENGTH_LONG).show() } finally { busy = false } } }
        Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            FilledTonalButton({ ask(true) }, Modifier.weight(1f), enabled = s.online && !busy) { Icon(Icons.Default.Lock, null, Modifier.size(18.dp)); Spacer(Modifier.width(8.dp)); Text("Lock Mac") }
            FilledTonalButton({ ask(false) }, Modifier.weight(1f), enabled = s.online && !busy) { Text("Wake screen") }
        }
        Panel("Recent files") {
            if (s.transfers.isEmpty()) Quiet("Files you send or download appear here.")
            (s.pending + s.transfers.filter { it.finished }.reversed()).take(4).forEach { TransferRow(it) }
        }
        Panel("Recent clipboard") {
            if (s.clips.isEmpty()) Quiet("Text copied on the Mac appears here.")
            s.clips.take(3).forEach { c -> Text(c.text.trim(), Modifier.fillMaxWidth().clickable { Engine.copy(c) }.padding(vertical = 4.dp), maxLines = 1, overflow = TextOverflow.Ellipsis) }
        }
    }
}

@Composable private fun Clipboard(s: Snapshot) {
    var clear by remember { mutableStateOf(false) }
    Column {
        Title("Clipboard") { if (s.clips.isNotEmpty()) TextButton({ clear = true }) { Text("Clear") } }
        Row(Modifier.padding(horizontal = 20.dp), verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) { Text("Sync automatically"); Quiet(if (!s.settings.autoClipboard) "Off" else if (s.online) "Syncing with ${s.peer?.name}" else "Waiting for a connection") }
            Switch(s.settings.autoClipboard, { v -> Engine.update { it.copy(autoClipboard = v) } })
        }
        Surface(Modifier.padding(16.dp), RoundedCornerShape(14.dp), MaterialTheme.colorScheme.surfaceContainer) {
            Column(Modifier.padding(14.dp)) {
                Quiet("Text from the Mac arrives by itself. Android lets apps read the clipboard only while they are open, so to send text from another app use the Clipboard to Mac tile, the notification button, or Send to Mac on selected text.")
                TextButton({ Engine.readClipboard(true) }, enabled = s.online) { Text("Send clipboard now") }
            }
        }
        LazyColumn {
            items(s.clips, { it.id }) { c ->
                ListItem({ Text(c.text.trim().take(400), maxLines = 3, overflow = TextOverflow.Ellipsis) }, Modifier.clickable { Engine.copy(c) },
                    supportingContent = { Text("${c.source} · ${ago(c.date)}${if (c.html != null) " · formatted" else ""}") },
                    trailingContent = { IconButton({ Engine.removeClip(c.id) }) { Icon(Icons.Default.Close, "Remove from history") } })
            }
        }
    }
    if (clear) Confirm("Clear clipboard history on this phone?", null, "Clear", { clear = false }) { Engine.removeClip(null) }
}

@Composable private fun Confirm(title: String, text: String?, action: String, close: () -> Unit, run: () -> Unit) =
    AlertDialog(close, { TextButton({ close(); run() }) { Text(action) } }, dismissButton = { TextButton(close) { Text("Cancel") } }, title = { Text(title) }, text = text?.let { { Text(it) } })

@Composable private fun Ask(title: String, initial: String, action: String, close: () -> Unit, run: (String) -> Unit) {
    var v by remember { mutableStateOf(initial) }
    AlertDialog(close, { TextButton({ close(); run(v.trim()) }, enabled = v.isNotBlank()) { Text(action) } }, dismissButton = { TextButton(close) { Text("Cancel") } },
        title = { Text(title) }, text = { OutlinedTextField(v, { v = it }, singleLine = true) })
}

// ---- Files

private data class Remote(val name: String, val dir: Boolean, val size: Long, val time: Long) { val short get() = name.substringAfterLast('/') }

@Composable private fun Files(s: Snapshot, pair: () -> Unit) {
    var mine by rememberSaveable { mutableStateOf(false) }
    Column {
        Title("Files")
        SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth().padding(horizontal = 16.dp)) {
            SegmentedButton(!mine, { mine = false }, SegmentedButtonDefaults.itemShape(0, 2)) { Text(s.peer?.name ?: "Mac", maxLines = 1, overflow = TextOverflow.Ellipsis) }
            SegmentedButton(mine, { mine = true }, SegmentedButtonDefaults.itemShape(1, 2)) { Text("This phone") }
        }
        if (mine) PhoneFolders(s)
        else if (s.peer == null) Empty("No Mac paired", "Pair your Mac to browse its folders.") { Button(pair) { Text("Scan pairing code") } }
        else if (!s.online) Empty("Mac is offline", "Wake the Mac, and check that both devices are on the same Wi-Fi or that the relay is on.") { OutlinedButton({ Engine.reconnect() }) { Text("Try again") } }
        else Browser()
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable private fun Browser() {
    val scope = rememberCoroutineScope()
    var roots by remember { mutableStateOf<List<Pair<String, String>>?>(null) }
    var root by remember { mutableStateOf<Pair<String, String>?>(null) }
    var path by remember { mutableStateOf(emptyList<String>()) }
    var entries by remember { mutableStateOf<List<Remote>?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    var query by remember { mutableStateOf("") }
    var searching by remember { mutableStateOf(false) }
    var sort by rememberSaveable { mutableStateOf("Name") }
    var picked by remember { mutableStateOf(emptySet<String>()) }
    var reload by remember { mutableIntStateOf(0) }
    var menu by remember { mutableStateOf(false) }
    var newFolder by remember { mutableStateOf(false) }
    var renaming by remember { mutableStateOf<Remote?>(null) }
    var deleting by remember { mutableStateOf(emptyList<Remote>()) }
    val here = path.joinToString("/")
    fun full(e: Remote) = (path + e.name).joinToString("/")
    fun change(m: JSONObject) = scope.launch { try { Engine.request(m.put("root", root!!.first)); reload++ } catch (e: Exception) { error = e.message } }
    fun leave() { picked = emptySet(); query = ""; searching = false; entries = null }

    LaunchedEffect(root, path, query, reload) {
        error = null
        try {
            val r = root
            if (r == null) roots = Engine.request(JSONObject().put("t", "fs.roots")).getJSONArray("roots").objects().map { it.getString("id") to it.getString("name") }
            else {
                if (query.isNotBlank()) delay(350)
                val m = JSONObject().put("t", if (query.isBlank()) "fs.list" else "fs.search").put("root", r.first).put("path", here).put("query", query)
                entries = Engine.request(m).getJSONArray("entries").objects().map { Remote(it.getString("name"), it.getBoolean("dir"), it.getLong("size"), it.getLong("mtime")) }
            }
        } catch (e: kotlinx.coroutines.CancellationException) { throw e } catch (e: Exception) { error = e.message; entries = entries ?: emptyList(); roots = roots ?: emptyList() }
    }
    BackHandler(root != null) {
        if (picked.isNotEmpty()) picked = emptySet()
        else if (searching) { searching = false; query = "" }
        else { leave(); if (path.isEmpty()) root = null else path = path.dropLast(1) }
    }
    val upload = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { if (it.isNotEmpty()) Engine.send(it, root?.first, here) }
    val uploadFolder = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocumentTree()) { if (it != null) Engine.sendFolder(it, root?.first, here) }

    val r = root
    if (r == null) {
        val list = roots
        if (list == null) Box(Modifier.fillMaxSize(), Alignment.Center) { CircularProgressIndicator() }
        else if (list.isEmpty()) Empty(if (error == null) "Nothing is shared yet" else "Could not load folders", error ?: "On the Mac, open Shared Folders in Tether and add Downloads or any other folder.") { OutlinedButton({ reload++ }) { Text("Reload") } }
        else LazyColumn(Modifier.padding(top = 8.dp)) {
            items(list) { ListItem({ Text(it.second) }, Modifier.clickable { leave(); root = it; path = emptyList() }, leadingContent = { Icon(painterResource(R.drawable.ic_folder), null, tint = MaterialTheme.colorScheme.primary) }) }
        }
        return
    }
    val shown = entries.orEmpty().sortedWith(compareByDescending<Remote> { it.dir }.then(when (sort) {
        "Date" -> compareByDescending { it.time }; "Size" -> compareByDescending { it.size }; else -> compareBy(String.CASE_INSENSITIVE_ORDER) { it.name } }))
    val chosen = shown.filter { it.name in picked }
    Scaffold(contentWindowInsets = WindowInsets(0), floatingActionButton = {
        if (picked.isEmpty()) Box {
            FloatingActionButton({ menu = true }) { Icon(Icons.Default.Add, "Add") }
            DropdownMenu(menu, { menu = false }) {
                DropdownMenuItem({ Text("Upload files") }, { menu = false; upload.launch(arrayOf("*/*")) })
                DropdownMenuItem({ Text("Upload folder") }, { menu = false; uploadFolder.launch(null) })
                DropdownMenuItem({ Text("New folder") }, { menu = false; newFolder = true })
            }
        }
    }) { pad ->
        Column(Modifier.padding(pad)) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 4.dp).height(56.dp), verticalAlignment = Alignment.CenterVertically) {
                if (picked.isNotEmpty()) {
                    IconButton({ picked = emptySet() }) { Icon(Icons.Default.Close, "Clear selection") }
                    Text("${picked.size} selected", Modifier.weight(1f))
                    if (chosen.size == 1 && query.isBlank()) IconButton({ renaming = chosen[0] }) { Icon(Icons.Default.Edit, "Rename") }
                    IconButton({ chosen.forEach { Engine.pull(r.first, full(it), it.short, it.size) }; picked = emptySet() }) { Icon(painterResource(R.drawable.ic_download), "Download") }
                    IconButton({ deleting = chosen }) { Icon(Icons.Default.Delete, "Delete") }
                } else {
                    IconButton({ leave(); if (path.isEmpty()) root = null else path = path.dropLast(1) }) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back") }
                    if (searching) OutlinedTextField(query, { query = it }, Modifier.weight(1f), singleLine = true, placeholder = { Text("Search by name") })
                    else Text(path.lastOrNull() ?: r.second, Modifier.weight(1f), style = MaterialTheme.typography.titleMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    IconButton({ searching = !searching; query = "" }) { Icon(if (searching) Icons.Default.Close else Icons.Default.Search, if (searching) "Close search" else "Search") }
                    var sorting by remember { mutableStateOf(false) }
                    Box { TextButton({ sorting = true }) { Text(sort) }
                        DropdownMenu(sorting, { sorting = false }) { for (k in listOf("Name", "Date", "Size")) DropdownMenuItem({ Text("Sort by ${k.lowercase()}") }, { sort = k; sorting = false }) } }
                }
            }
            error?.let { Text(it, Modifier.padding(horizontal = 20.dp, vertical = 6.dp), color = MaterialTheme.colorScheme.error) }
            if (entries == null) LinearProgressIndicator(Modifier.fillMaxWidth())
            else if (shown.isEmpty() && error == null) Quiet(if (query.isBlank()) "This folder is empty." else "No matches", Modifier.padding(20.dp))
            LazyColumn(contentPadding = PaddingValues(bottom = 88.dp)) {
                items(shown, { it.name }) { e ->
                    fun toggle() { picked = if (e.name in picked) picked - e.name else picked + e.name }
                    ListItem({ Text(e.name, maxLines = 2, overflow = TextOverflow.Ellipsis) }, Modifier.combinedClickable(onLongClick = ::toggle, onClickLabel = if (e.dir) "Open" else "Download and open", onLongClickLabel = "Select") {
                        if (picked.isNotEmpty()) toggle()
                        else if (e.dir) { val to = path + e.name.split('/'); leave(); path = to }
                        else Engine.pull(r.first, full(e), e.short, e.size, open = true)
                    }, supportingContent = { Text(if (e.dir) ago(e.time) else "${size(e.size)} · ${ago(e.time)}") },
                        leadingContent = { Icon(painterResource(if (e.dir) R.drawable.ic_folder else R.drawable.ic_file), null, tint = if (e.dir) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant) },
                        trailingContent = { if (picked.isNotEmpty()) Checkbox(e.name in picked, { toggle() }) else if (!e.dir) IconButton({ Engine.pull(r.first, full(e), e.short, e.size) }) { Icon(painterResource(R.drawable.ic_download), "Download ${e.short}") } })
                }
            }
        }
    }
    if (newFolder) Ask("New folder", "", "Create", { newFolder = false }) { change(JSONObject().put("t", "fs.mkdir").put("path", (path + it).joinToString("/"))) }
    renaming?.let { e -> Ask("Rename", e.name, "Rename", { renaming = null }) { change(JSONObject().put("t", "fs.rename").put("path", full(e)).put("newName", it)); picked = emptySet() } }
    if (deleting.isNotEmpty()) { val d = deleting
        Confirm(if (d.size == 1) "Delete ${d[0].short}?" else "Delete ${d.size} items?", "They move to the Trash on the Mac.", "Delete", { deleting = emptyList() }) { d.forEach { change(JSONObject().put("t", "fs.delete").put("path", full(it))) }; picked = emptySet() } }
}

@Composable private fun PhoneFolders(s: Snapshot) {
    val ctx = LocalContext.current
    var allowed by remember { mutableStateOf(StandardFolder.allowed) }
    val grant = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { allowed = StandardFolder.allowed }
    val add = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocumentTree()) { u ->
        if (u != null) { ctx.contentResolver.takePersistableUriPermission(u, Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
            Engine.update { it.copy(trees = (it.trees + u.toString()).distinct()) } }
    }
    LazyColumn(contentPadding = PaddingValues(vertical = 12.dp)) {
        item { Quiet("The Mac can browse, change and delete files in the folders you switch on, and nowhere else.", Modifier.padding(horizontal = 20.dp, vertical = 4.dp)) }
        if (!allowed) item {
            Surface(Modifier.padding(16.dp), RoundedCornerShape(14.dp), MaterialTheme.colorScheme.surfaceContainer) {
                Column(Modifier.padding(14.dp)) {
                    Text("Standard folders need one permission"); Quiet("Android shares Downloads and similar folders only with apps that have All files access. You can skip this and add single folders below.")
                    TextButton({ grant.launch(Intent(ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION, Uri.parse("package:${ctx.packageName}"))) }) { Text("Open permission settings") }
                }
            }
        }
        items(StandardFolder.all) { f -> SwitchRow(f.name, null, allowed && f.id in s.settings.standard, allowed) { on -> Engine.update { it.copy(standard = if (on) it.standard + f.id else it.standard - f.id) } } }
        items(s.settings.trees) { t ->
            ListItem({ Text(Uri.decode(t.substringAfterLast('/')).substringAfter(':').ifEmpty { "Folder" }) }, supportingContent = { Text("Added folder") },
                trailingContent = { TextButton({ Engine.update { it.copy(trees = it.trees - t) }; runCatching { ctx.contentResolver.releasePersistableUriPermission(Uri.parse(t), Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION) } }) { Text("Stop sharing") } })
        }
        item { OutlinedButton({ add.launch(null) }, Modifier.padding(horizontal = 20.dp, vertical = 8.dp)) { Text("Add another folder") } }
    }
}

// ---- Transfers

@Composable private fun Transfers(s: Snapshot) = Column {
    Title("Transfers") { if (s.transfers.any { it.finished }) TextButton({ Engine.clearFinished() }) { Text("Clear finished") } }
    if (s.transfers.isEmpty()) Empty("No transfers", "Share files to Tether from any app, or upload them from Home.")
    else LazyColumn(contentPadding = PaddingValues(horizontal = 20.dp, vertical = 8.dp), verticalArrangement = Arrangement.spacedBy(18.dp)) {
        items(s.pending + s.transfers.filter { it.finished }.reversed(), { it.id }) { TransferRow(it) }
    }
}

@Composable private fun TransferRow(t: Transfer) {
    val ctx = LocalContext.current
    Column {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Icon(painterResource(if (t.outgoing) R.drawable.ic_upload else R.drawable.ic_download), if (t.outgoing) "To Mac" else "From Mac", Modifier.size(20.dp),
                when (t.state) { State.DONE -> Good; State.FAILED -> MaterialTheme.colorScheme.error; State.CONFLICT -> Warn; else -> MaterialTheme.colorScheme.onSurfaceVariant })
            Spacer(Modifier.width(12.dp))
            Column(Modifier.weight(1f)) {
                Text(t.name, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
                if (t.state == State.ACTIVE && t.size > 0) LinearProgressIndicator({ t.done.toFloat() / t.size }, Modifier.fillMaxWidth().padding(vertical = 5.dp))
                Text(when (t.state) {
                    State.ACTIVE -> "${size(t.done)} of ${size(t.size)}" + (if (t.speed > 0) " · ${size(t.speed.toLong())}/s" else "") + (t.secondsLeft?.let { " · ${DateUtils.formatElapsedTime(it)} left" } ?: "")
                    State.QUEUED -> t.note ?: "Waiting"
                    State.DONE -> t.note ?: "${if (t.outgoing) "Sent" else "Received"} · ${size(t.size)}"
                    else -> t.note ?: t.state.name.lowercase().replaceFirstChar { it.uppercase() }
                }, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            if (!t.finished && t.state != State.CONFLICT) IconButton({ Engine.cancel(t.id) }) { Icon(Icons.Default.Close, "Cancel") }
            else if (t.state == State.DONE && t.finalUri?.startsWith("content:") == true) TextButton({ Engine.openFile(ctx, t) }) { Text("Open") }
            else if (t.mine && (t.state == State.FAILED || t.state == State.CANCELLED)) TextButton({ Engine.retry(t.id) }) { Text("Retry") }
        }
        if (t.state == State.CONFLICT) Row { for ((p, l) in listOf("overwrite" to "Replace", "rename" to "Keep both", "skip" to "Skip")) TextButton({ Engine.resolve(t.id, p) }) { Text(l) } }
    }
}

// ---- Settings

@Composable private fun SwitchRow(title: String, sub: String?, on: Boolean, enabled: Boolean = true, set: (Boolean) -> Unit) =
    ListItem({ Text(title) }, Modifier.clickable(enabled) { set(!on) }, supportingContent = sub?.let { { Text(it) } }, trailingContent = { Switch(on, set, enabled = enabled) })

@Composable private fun <T> Choice(title: String, value: T, options: List<Pair<T, String>>, set: (T) -> Unit) {
    var open by remember { mutableStateOf(false) }
    ListItem({ Text(title) }, Modifier.clickable { open = true }, trailingContent = {
        Text(options.firstOrNull { it.first == value }?.second ?: "$value", color = MaterialTheme.colorScheme.primary)
        DropdownMenu(open, { open = false }) { for ((v, l) in options) DropdownMenuItem({ Text(l) }, { open = false; set(v) }) }
    })
}

@SuppressLint("BatteryLife")
@Composable private fun SettingsScreen(s: Snapshot, pair: () -> Unit) {
    val ctx = LocalContext.current
    val c = s.settings
    var naming by remember { mutableStateOf(false) }
    var removing by remember { mutableStateOf<Peer?>(null) }
    val folder = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocumentTree()) { u ->
        if (u != null) { ctx.contentResolver.takePersistableUriPermission(u, Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION); Engine.update { it.copy(downloadTree = u.toString()) } }
    }
    val power = ctx.getSystemService(PowerManager::class.java)
    var exempt by remember { mutableStateOf(power.isIgnoringBatteryOptimizations(ctx.packageName)) }
    val battery = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { exempt = power.isIgnoringBatteryOptimizations(ctx.packageName) }
    var canLock by remember { mutableStateOf(Screen.canLock(ctx)) }
    val admin = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { canLock = Screen.canLock(ctx) }
    @Composable fun Head(t: String) = Text(t, Modifier.padding(start = 16.dp, top = 20.dp, bottom = 4.dp), style = MaterialTheme.typography.titleSmall, color = MaterialTheme.colorScheme.primary)

    Column(Modifier.verticalScroll(rememberScrollState())) {
        Title("Settings")
        Head("Devices")
        s.peers.forEach { p ->
            ListItem({ Text(p.name) }, Modifier.clickable { Engine.update { it.copy(activePeer = p.key) } },
                supportingContent = { Text(if (p.key == s.peer?.key && s.online) "Online" else "Last connected ${ago(p.lastSeen)}") }, trailingContent = { TextButton({ removing = p }) { Text("Remove") } })
        }
        ListItem({ Text(if (s.peers.isEmpty()) "Pair a Mac" else "Pair another Mac") }, Modifier.clickable(onClick = pair), leadingContent = { Icon(Icons.Default.Add, null) })
        ListItem({ Text("This phone's name") }, Modifier.clickable { naming = true }, supportingContent = { Text(c.deviceName) })
        Head("Connection")
        SwitchRow("Connect automatically", null, c.autoConnect) { v -> Engine.update { it.copy(autoConnect = v) } }
        if (s.relayReady) SwitchRow("Use relay when apart", if (c.wifiOnly) "Works on other Wi-Fi networks. Turn off Wi-Fi only to use it on mobile data" else "Connects through your Firebase project", c.relay) { v -> Engine.update { it.copy(relay = v) } }
        SwitchRow("Wi-Fi only", "Turn off to connect on mobile data too", c.wifiOnly) { v -> Engine.update { it.copy(wifiOnly = v) } }
        SwitchRow("Keep running in the background", "Exempts Tether from battery optimisation", exempt, !exempt) { battery.launch(Intent(ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:${ctx.packageName}"))) }
        Head("Lock and wake")
        SwitchRow("Let the Mac lock this phone", if (canLock) "Turn this off before uninstalling Tether" else "Android asks you to make Tether a device admin app. After the Mac locks it, the phone wants your PIN, pattern or password, not a fingerprint", canLock) { on ->
            if (on) admin.launch(Screen.askToLock(ctx)) else { Screen.stopLocking(ctx); canLock = false }
        }
        SwitchRow("Let the Mac turn on the screen", "The phone stays locked", c.remoteWake) { v -> Engine.update { it.copy(remoteWake = v) } }
        Head("Clipboard")
        SwitchRow("Sync automatically", null, c.autoClipboard) { v -> Engine.update { it.copy(autoClipboard = v) } }
        Choice("Keep at most", c.clipLimit, listOf(10, 50, 100, 500).map { it to "$it items" }) { v -> Engine.update { it.copy(clipLimit = v) } }
        Choice("Delete after", c.clipDays, listOf(1 to "1 day", 7 to "7 days", 30 to "30 days", 0 to "Never")) { v -> Engine.update { it.copy(clipDays = v) } }
        Head("Transfers")
        ListItem({ Text("Save received files to") }, Modifier.clickable { folder.launch(null) }, supportingContent = { Text(c.downloadTree?.let { Uri.decode(it.substringAfterLast('/')).substringAfter(':') } ?: "Download/Tether") },
            trailingContent = { if (c.downloadTree != null) TextButton({ Engine.update { it.copy(downloadTree = null) } }) { Text("Reset") } })
        Choice("Largest file", c.maxTransferMb, listOf(0 to "No limit", 100 to "100 MB", 1024 to "1 GB", 10240 to "10 GB")) { v -> Engine.update { it.copy(maxTransferMb = v) } }
        Head("Notifications")
        for ((k, l) in listOf("received" to "File received", "completed" to "File sent", "failed" to "Transfer failed", "connected" to "Mac connected", "disconnected" to "Mac disconnected", "clipboard" to "Clipboard received", "resumed" to "Transfers resumed"))
            SwitchRow(l, null, k !in c.muted) { on -> Engine.update { it.copy(muted = if (on) it.muted - k else it.muted + k) } }
        Head("Appearance")
        Choice("Theme", c.theme, listOf("system" to "System", "light" to "Light", "dark" to "Dark")) { v -> Engine.update { it.copy(theme = v) } }
        Head("About")
        About()
        Spacer(Modifier.height(24.dp))
    }
    if (naming) Ask("This phone's name", c.deviceName, "Save", { naming = false }) { n -> Engine.update { it.copy(deviceName = n.take(64)) } }
    removing?.let { p -> Confirm("Remove ${p.name}?", "Its access ends now and pending transfers are deleted. To use it again, pair it again.", "Remove", { removing = null }) { Engine.removePeer(p.key) } }
}

@Composable private fun About() {
    val ctx = LocalContext.current
    val update = Updates.available
    val allow = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) {
        if (ctx.packageManager.canRequestPackageInstalls()) Updates.install(ctx) else Updates.status = "Android needs that permission before Tether can install the update. Tap to try again"
    }
    ListItem({ Text("Version") }, trailingContent = { Text(BuildConfig.VERSION_NAME) })
    ListItem({ Text("Published") }, trailingContent = {
        Text(java.time.LocalDate.parse(BuildConfig.PUBLISHED).format(java.time.format.DateTimeFormatter.ofLocalizedDate(java.time.format.FormatStyle.LONG)))
    })
    ListItem({ Text("What's new") }, supportingContent = { Text(BuildConfig.NEWS) })
    ListItem({ Text(if (update != null) "Version ${update.version} is available" else "Check for updates") }, Modifier.clickable {
        when {
            Updates.busy -> {}
            update == null -> Updates.check()
            Updates.confirm != null -> Updates.askAndroid(ctx)
            ctx.packageManager.canRequestPackageInstalls() -> Updates.install(ctx)
            else -> allow.launch(Intent(android.provider.Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:${ctx.packageName}")))
        }
    }, supportingContent = {
        Column {
            Text(Updates.status)
            if (Updates.busy && update != null) LinearProgressIndicator({ Updates.progress }, Modifier.fillMaxWidth().padding(top = 8.dp))
        }
    })
    if (update != null && !Updates.busy) ListItem({ Text("Open the download page instead") }, Modifier.clickable { runCatching { ctx.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(update.page))) } })
    ListItem({ Text("Developed by Apurva Donde") })
}

// ---- Pairing

@Composable private fun PairScreen(close: () -> Unit) {
    val ctx = LocalContext.current
    var camera by remember { mutableStateOf(ContextCompat.checkSelfPermission(ctx, Manifest.permission.CAMERA) == android.content.pm.PackageManager.PERMISSION_GRANTED) }
    val ask = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { camera = it }
    var typing by remember { mutableStateOf(false) }
    val leave = { Engine.confirmPairing(false); Engine.pairing = Pairing.Idle; close() }
    LaunchedEffect(Unit) { Engine.pairing = Pairing.Idle; if (!camera) ask.launch(Manifest.permission.CAMERA) }
    BackHandler { if (Engine.pairing is Pairing.Done) { Engine.pairing = Pairing.Idle; close() } else leave() }
    Column(Modifier.fillMaxSize().systemBarsPadding().padding(24.dp), Arrangement.spacedBy(18.dp, Alignment.CenterVertically), Alignment.CenterHorizontally) {
        val big = MaterialTheme.typography.headlineSmall
        when (val p = Engine.pairing) {
            Pairing.Idle -> {
                Text("Scan the code on your Mac", style = big, textAlign = TextAlign.Center)
                if (camera) Scanner(Modifier.size(300.dp).clip(RoundedCornerShape(20.dp))) { Engine.pair(it) }
                else { Quiet("Allow the camera to scan the code, or paste it as text."); Button({ ask.launch(Manifest.permission.CAMERA) }) { Text("Allow camera") } }
                TextButton({ typing = true }) { Text("Paste code as text") }
                TextButton(leave) { Text("Cancel") }
            }
            Pairing.Connecting -> { CircularProgressIndicator(); Text("Connecting to your Mac") }
            is Pairing.Confirm -> {
                Text("Pair with ${p.name}?", style = big, textAlign = TextAlign.Center)
                Text(p.code.take(3) + " " + p.code.drop(3), fontSize = 46.sp)
                Text("Check that your Mac shows the same number, and confirm there too.", textAlign = TextAlign.Center)
                Button({ Engine.confirmPairing(true) }) { Text("The numbers match") }
                TextButton(leave) { Text("Cancel") }
            }
            is Pairing.Waiting -> { CircularProgressIndicator(); Text("Confirm on ${p.name}", style = big); TextButton(leave) { Text("Cancel") } }
            is Pairing.Done -> {
                Icon(Icons.Default.CheckCircle, null, Modifier.size(56.dp), Good); Text("${p.name} is paired", style = big, textAlign = TextAlign.Center)
                Button({ Engine.pairing = Pairing.Idle; close() }) { Text("Done") }
            }
            is Pairing.Failed -> {
                Text("Not paired", style = big); Text(p.reason, textAlign = TextAlign.Center)
                Button({ Engine.pairing = Pairing.Idle }) { Text("Try again") }; TextButton(leave) { Text("Cancel") }
            }
        }
    }
    if (typing) Ask("Paste the pairing code", "", "Pair", { typing = false }) { Engine.pair(it) }
}

@Composable private fun Scanner(modifier: Modifier, found: (String) -> Unit) {
    val owner = LocalLifecycleOwner.current
    val exec = remember { Executors.newSingleThreadExecutor() }
    var provider by remember { mutableStateOf<ProcessCameraProvider?>(null) }
    DisposableEffect(Unit) { onDispose { provider?.unbindAll(); exec.shutdown() } }
    AndroidView({ c ->
        PreviewView(c).also { view ->
            view.implementationMode = PreviewView.ImplementationMode.COMPATIBLE
            val f = ProcessCameraProvider.getInstance(c)
            f.addListener({
                val reader = MultiFormatReader().apply { setHints(mapOf(DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE))) }
                val analysis = ImageAnalysis.Builder().setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST).build()
                var hit = false
                analysis.setAnalyzer(exec) { img ->
                    img.use {
                        val y = it.planes[0]; val d = ByteArray(y.buffer.remaining()).also(y.buffer::get)
                        val text = runCatching { reader.decodeWithState(BinaryBitmap(HybridBinarizer(PlanarYUVLuminanceSource(d, y.rowStride, it.height, 0, 0, it.width, it.height, false)))).text }.getOrNull()
                        if (!hit && text?.startsWith("tether://") == true) { hit = true; view.post { found(text) } }
                    }
                }
                runCatching {
                    provider = f.get().apply { unbindAll(); bindToLifecycle(owner, CameraSelector.DEFAULT_BACK_CAMERA, Preview.Builder().build().apply { surfaceProvider = view.surfaceProvider }, analysis) }
                }
            }, ContextCompat.getMainExecutor(c))
        }
    }, modifier)
}
