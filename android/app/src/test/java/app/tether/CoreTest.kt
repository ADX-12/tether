package app.tether

import app.tether.core.*
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.nio.file.Files

class CoreTest {
    private fun fixed(b: Int) = ByteArray(32) { b.toByte() }

    /** Expected values come from the Swift implementation (`tether-check` prints them). */
    @Test fun handshakeMatchesMac() {
        val hs = NoiseInitiator("tether/1".toByteArray() + 0, fixed(1), NoiseInitiator.publicKey(fixed(2)), fixed(3))
        assertEquals("5dfedd3b6bd47f6fa28ee15d969d5bb0ea53774d488bdaf9df1c6e0124b3ef228b37661865ab5a0be621262d3168846be18fdd2b71b977a6748a6f96f20a76250d572f41665a557a8083a118ab5e6cda53306877f0d86463393b340f4e38b0cf", hs.writeMessage1().hex())
        hs.readMessage2("ac01b2209e86354fb853237b5de0f4fab13c7fcbf433a61c019369617fecf10b448f43a33bba0a39eceefa0972a52be2".unhex(), fixed(9))
        assertEquals("715241", hs.shortCode)
        assertEquals("c9e28ffa42f5a218906f4bed1b6458ab2a2d344e8c", hs.split().first.seal("hello".toByteArray()).hex())
    }

    @Test fun wrongSecretFails() {
        val hs = NoiseInitiator("tether/1".toByteArray() + 0, fixed(1), NoiseInitiator.publicKey(fixed(2)), fixed(3)); hs.writeMessage1()
        assertThrows(Exception::class.java) { hs.readMessage2("ac01b2209e86354fb853237b5de0f4fab13c7fcbf433a61c019369617fecf10b448f43a33bba0a39eceefa0972a52be2".unhex(), fixed(8)) }
    }

    @Test fun pathsStayInside() {
        val base = Files.createTempDirectory("tether").toFile()
        val shared = base.resolve("shared").apply { mkdir() }
        base.resolve("secret.txt").writeText("s"); shared.resolve("a.txt").writeText("a")
        Files.createSymbolicLink(shared.toPath().resolve("escape"), base.toPath())
        val roots = listOf(Root("r", "Shared", FileNode(shared)))
        fun ask(t: String, path: String, name: String = "") = runCatching { handleFileRequest(JSONObject().put("t", t).put("root", "r").put("path", path).put("newName", name), roots) }
        assertEquals(1, ask("fs.list", "").getOrThrow().getJSONArray("entries").length()) // the escaping link is hidden
        for (p in listOf("..", "../secret.txt", "escape", "escape/secret.txt")) assertTrue(p, ask("fs.list", p).isFailure)
        assertTrue(ask("fs.delete", "").isFailure)
        assertTrue(ask("fs.rename", "a.txt", "../b.txt").isFailure)
        assertTrue(ask("fs.rename", "a.txt", "b.txt").isSuccess)
        assertTrue(shared.resolve("b.txt").exists() && base.resolve("secret.txt").exists())
        base.deleteRecursively()
    }

    @Test fun updates() {
        val r = Release.parse("""{"tag_name":"v1.10","html_url":"https://github.com/${Release.REPO}/releases/tag/v1.10"}""")
        assertTrue(r.newerThan("1.9") && r.newerThan("1.1")); assertFalse(r.newerThan("1.10")); assertFalse(r.newerThan("2.0"))
        fun apk(u: String) = Release.parse("""{"tag_name":"v2","html_url":"https://github.com/${Release.REPO}/x","assets":[{"name":"other"},{"name":"Tether.apk","browser_download_url":"$u"}]}""").apk
        val good = "https://github.com/${Release.REPO}/releases/download/v2/Tether.apk"
        assertEquals(good, apk(good)); assertNull(apk("https://example.com/Tether.apk")); assertNull(r.apk)
        assertThrows(Exception::class.java) { Release.parse("""{"tag_name":"v9","html_url":"https://example.com/x"}""") }
    }

    @Test fun freeNames() {
        val d = Files.createTempDirectory("tether").toFile(); d.resolve("a.tar.gz").writeText(""); d.resolve("b").writeText("")
        assertEquals("a.tar (1).gz", FileNode(d).freeName("a.tar.gz")); assertEquals("b (1)", FileNode(d).freeName("b")); assertEquals("c", FileNode(d).freeName("c"))
        d.deleteRecursively()
    }
}
