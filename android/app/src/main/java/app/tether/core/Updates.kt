package app.tether.core

import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL

/** A published version on GitHub. */
data class Release(val version: String, val page: String) {
    fun newerThan(v: String): Boolean {
        val a = numbers(version); val b = numbers(v)
        for (i in 0 until maxOf(a.size, b.size)) { val d = a.getOrElse(i) { 0 } - b.getOrElse(i) { 0 }; if (d != 0) return d > 0 }
        return false
    }
    private fun numbers(s: String) = s.split('.').map { it.takeWhile(Char::isDigit).toIntOrNull() ?: 0 }

    companion object {
        const val REPO = "ADX-12/tether"
        fun parse(text: String): Release = JSONObject(text).let {
            val page = it.getString("html_url")
            require(page.startsWith("https://github.com/$REPO/"))
            Release(it.getString("tag_name").removePrefix("v"), page)
        }
        /** Blocks. Throws when GitHub cannot be reached. */
        fun latest(): Release {
            val c = URL("https://api.github.com/repos/$REPO/releases/latest").openConnection() as HttpURLConnection
            c.connectTimeout = 10_000; c.readTimeout = 10_000
            c.setRequestProperty("Accept", "application/vnd.github+json"); c.setRequestProperty("User-Agent", "Tether")
            try { return parse(c.inputStream.use { it.readBytes().decodeToString() }) } finally { c.disconnect() }
        }
    }
}
