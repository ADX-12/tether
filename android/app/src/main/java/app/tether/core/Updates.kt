package app.tether.core

import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL

/** A published version on GitHub. */
data class Release(val version: String, val page: String, val apk: String? = null) {
    fun newerThan(v: String): Boolean {
        val a = numbers(version); val b = numbers(v)
        for (i in 0 until maxOf(a.size, b.size)) { val d = a.getOrElse(i) { 0 } - b.getOrElse(i) { 0 }; if (d != 0) return d > 0 }
        return false
    }
    private fun numbers(s: String) = s.split('.').map { it.takeWhile(Char::isDigit).toIntOrNull() ?: 0 }

    companion object {
        const val REPO = "ADX-12/tether"
        fun parse(text: String, site: String = "https://github.com/$REPO/"): Release = JSONObject(text).let {
            val page = it.getString("html_url")
            require(page.startsWith(site))
            val files = it.optJSONArray("assets")
            val apk = (0 until (files?.length() ?: 0)).map { i -> files!!.getJSONObject(i) }.firstOrNull { f -> f.optString("name") == "Tether.apk" }
                ?.optString("browser_download_url")?.takeIf { u -> u.startsWith(site) }
            Release(it.getString("tag_name").removePrefix("v"), page, apk)
        }
        /** Blocks. Throws when GitHub cannot be reached. A test server can stand in for GitHub. */
        fun latest(server: String = ""): Release {
            val c = open(if (server.isEmpty()) "https://api.github.com/repos/$REPO/releases/latest" else "$server/latest")
            c.setRequestProperty("Accept", "application/vnd.github+json")
            try {
                val text = c.inputStream.use { it.readBytes().decodeToString() }
                return if (server.isEmpty()) parse(text) else parse(text, "$server/")
            } finally { c.disconnect() }
        }
        fun open(url: String) = (URL(url).openConnection() as HttpURLConnection).apply {
            connectTimeout = 10_000; readTimeout = 20_000; setRequestProperty("User-Agent", "Tether")
        }
    }
}
