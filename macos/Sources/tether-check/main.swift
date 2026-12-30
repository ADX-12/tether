import CryptoKit
import Foundation
import TetherCore

// End-to-end checks: two real engines talk over loopback TCP. Run with `swift run -c release tether-check`.
// Pass `core` or `large` to run one group; the groups are independent and can run at the same time.
setbuf(stdout, nil)
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "host" {
    try runHost(URL(fileURLWithPath: CommandLine.arguments[2])); exit(0)
}
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "quickshare" { runQuickShare(URL(fileURLWithPath: CommandLine.arguments[2])) }
let group = CommandLine.arguments.dropFirst().first ?? "all"
let portBase: UInt16 = group == "large" ? 47410 : 47310
var failures = 0
func check(_ name: String, _ ok: Bool) { print(ok ? "  ok   \(name)" : "  FAIL \(name)"); if !ok { failures += 1 } }
func wait(_ s: Double = 10, _ f: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(s)
    while Date() < end { if f() { return true }; usleep(20_000) }
    return f()
}
func await_<T>(_ f: @escaping () async throws -> T) -> Result<T, Error> {
    let g = DispatchSemaphore(value: 0); var r: Result<T, Error>!
    Task.detached { do { r = .success(try await f()) } catch { r = .failure(error) }; g.signal() }
    g.wait(); return r
}
func sha(_ u: URL) -> String { (try? Data(contentsOf: u, options: .mappedIfSafe)).map { Data(SHA256.hash(data: $0)).hex } ?? "missing" }

let fm = FileManager.default
let base = fm.temporaryDirectory.appendingPathComponent("tether-check-\(UUID().uuidString)")
defer { try? fm.removeItem(at: base) }

let src = base.appendingPathComponent("src"); try fm.createDirectory(at: src, withIntermediateDirectories: true)

final class Node {
    let engine: Engine, home: URL, down: URL, shared: URL, vault: MemoryVault
    var code = "", events: [String] = [], clips: [Clip] = []
    private let lock = NSLock()
    init(_ name: String, port: UInt16) throws {
        home = base.appendingPathComponent(name); down = home.appendingPathComponent("down"); shared = home.appendingPathComponent("shared")
        for d in [down, shared] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        vault = MemoryVault()
        engine = try Engine(dir: home.appendingPathComponent("state"), vault: vault)
        var s = Settings(); s.deviceName = name; s.port = port; s.downloadBookmark = try Bookmarks.make(down)
        engine.update(s)
        engine.onEvent = { [self] e in
            lock.withLock {
                switch e {
                case .pairRequest(_, let c): code = c
                case .pairDone: events.append("paired")
                case .pairFailed: events.append("pairFailed")
                case .connected: events.append("up")
                case .disconnected: events.append("down")
                case .clip(let c): clips.append(c)
                case .resumed: events.append("resumed")
                default: break
                }
            }
        }
        engine.start()
    }
    func has(_ e: String) -> Bool { lock.withLock { events.contains(e) } }
    func count(_ e: String) -> Int { lock.withLock { events.filter { $0 == e }.count } }
    var clipCount: Int { lock.withLock { clips.count } }
    var last: Transfer? { engine.snapshot().transfers.last }
    func dir(_ n: String) -> URL { down.appendingPathComponent(n) }
}

print("Noise")
do {
    typealias K = NoiseHandshake.PrivateKey
    func fixed(_ b: UInt8) -> K { try! K(rawRepresentation: Data(repeating: b, count: 32)) }
    let psk = Data(repeating: 9, count: 32), pro = Data("tether/1".utf8) + [0]
    let i = try NoiseHandshake(prologue: pro, s: fixed(1), remoteStatic: fixed(2).publicKey.rawRepresentation, ephemeral: fixed(3))
    let r = try NoiseHandshake(prologue: pro, s: fixed(2), remoteStatic: nil, ephemeral: fixed(4))
    let m1 = try i.writeMessage1(); try r.readMessage1(m1)
    let m2 = try r.writeMessage2(psk: psk); try i.readMessage2(m2, psk: psk)
    var a = i.split().0, b = r.split().0
    let c = try a.seal(Data("hello".utf8))
    check("handshake agrees", try b.open(c) == Data("hello".utf8) && i.shortCode == r.shortCode)
    // The Android unit test asserts these same values, so the two implementations cannot drift apart.
    print("  vector m1=\(m1.hex)\n  vector m2=\(m2.hex)\n  vector ct=\(c.hex) code=\(i.shortCode)")
    let r2 = try NoiseHandshake(prologue: pro, s: fixed(2), remoteStatic: nil); try r2.readMessage1(m1)
    let i2 = try NoiseHandshake(prologue: pro, s: fixed(1), remoteStatic: fixed(2).publicKey.rawRepresentation, ephemeral: fixed(3)); _ = try i2.writeMessage1()
    let bad = try r2.writeMessage2(psk: Data(repeating: 8, count: 32))
    check("wrong secret is refused", (try? i2.readMessage2(bad, psk: psk)) == nil)
    var t = try a.seal(Data("x".utf8)); t[0] ^= 1
    check("tampering is detected", (try? b.open(t)) == nil)
}

print("Paths")
let mac = try Node("mac", port: portBase), phone = try Node("phone", port: portBase + 1)
let outside = base.appendingPathComponent("secret.txt"); try Data("secret".utf8).write(to: outside)
try fm.createSymbolicLink(at: mac.shared.appendingPathComponent("escape"), withDestinationURL: base)
for p in ["../secret.txt", "a/../../secret.txt", "escape/secret.txt", "..", "escape/new.txt"] {
    check("refuses \(p)", (try? SharedFiles.resolve(mac.shared, p)) == nil)
}
check("allows a new nested path", (try? SharedFiles.resolve(mac.shared, "new/inner.txt")) != nil)

print("Pairing")
check("listening", wait { mac.engine.port != 0 && phone.engine.port != 0 })
let link = mac.engine.beginPairing()
check("link round-trips", PairLink(link.string)?.secret == link.secret && PairLink(link.string)?.key == link.key)
var wrong = link; wrong.secret = .random(32)
phone.engine.pair(with: wrong, host: "127.0.0.1")
usleep(500_000)
check("wrong QR secret gets nowhere", phone.code.isEmpty)
phone.engine.pair(with: link, host: "127.0.0.1")
check("both show the same code", wait { !mac.code.isEmpty && mac.code == phone.code })
mac.engine.confirmPairing(true)
usleep(300_000)
check("one confirmation is not enough", !mac.has("paired") && !phone.has("paired"))
phone.engine.confirmPairing(true)
check("paired after both confirm", wait { mac.has("paired") && phone.has("paired") })
let P = phone.engine.publicKey.hex, M = mac.engine.publicKey.hex
func connect() { phone.engine.dial(host: "127.0.0.1", port: mac.engine.port, key: mac.engine.publicKey) }
connect()
check("connected", wait { mac.has("up") && phone.has("up") })
let stranger = try Node("stranger", port: portBase + 2)
_ = wait { stranger.engine.port != 0 }
stranger.engine.pair(with: link, host: "127.0.0.1")
usleep(500_000)
check("used QR code cannot be reused", stranger.code.isEmpty)

if group != "large" {
print("Clipboard")
mac.engine.localClip("from mac", html: "<b>from mac</b>")
check("mac to phone with formatting", wait { phone.clips.last?.html == "<b>from mac</b>" })
phone.engine.localClip("from mac", html: nil) // what the OS reports after we set the clipboard
usleep(300_000)
check("no echo loop", mac.clipCount == 0)
phone.engine.localClip("from phone 👋", html: nil)
check("phone to mac", wait { mac.clips.last?.text == "from phone 👋" })
let big = String(repeating: "é", count: 200_000)
mac.engine.localClip(big, html: nil)
check("400 KB text is reassembled", wait { phone.clips.last?.text == big })
mac.engine.localClip("dup", html: nil); mac.engine.localClip("other", html: nil); mac.engine.localClip("dup", html: nil)
check("history has no duplicates", wait { mac.engine.snapshot().clips.filter { $0.text == "dup" }.count == 1 && mac.engine.snapshot().clips.first?.text == "dup" })
let raw = (try? Data(contentsOf: mac.home.appendingPathComponent("state/clips"))) ?? Data()
check("history is encrypted on disk", !raw.isEmpty && raw.range(of: Data("from phone".utf8)) == nil)

print("Browsing")
try mac.engine.files.add(mac.shared)
let root = mac.engine.files.folders[0].id
try Data("hello".utf8).write(to: mac.shared.appendingPathComponent("notes.txt"))
try fm.createDirectory(at: mac.shared.appendingPathComponent("sub/deep"), withIntermediateDirectories: true)
try Data("deep".utf8).write(to: mac.shared.appendingPathComponent("sub/deep/Notes2.txt"))
func fs(_ t: String, _ path: String, _ more: Message = [:]) -> Result<Message, Error> {
    let m = (["t": t, "root": root, "path": path] as Message).merging(more) { a, _ in a }
    return await_ { try await phone.engine.request(M, m) }
}
func names(_ r: Result<Message, Error>) -> [String] { ((try? r.get())?["entries"] as? [Message] ?? []).compactMap { $0["name"] as? String }.sorted() }
func ok(_ r: Result<Message, Error>) -> Bool { if case .success = r { return true }; return false }
check("list", names(fs("fs.list", "")).contains("notes.txt"))
check("search is recursive", names(fs("fs.search", "", ["query": "notes"])) == ["notes.txt", "sub/deep/Notes2.txt"])
check("make folder", ok(fs("fs.mkdir", "made")))
check("rename", ok(fs("fs.rename", "made", ["newName": "renamed"])) && fm.fileExists(atPath: mac.shared.appendingPathComponent("renamed").path))
check("rename refuses a taken name", !ok(fs("fs.rename", "renamed", ["newName": "sub"])))
check("rename refuses a path", !ok(fs("fs.rename", "renamed", ["newName": "../x"])))
check("list refuses ..", !ok(fs("fs.list", "../")))
check("list refuses symlink escape", !ok(fs("fs.list", "escape")))
check("shared folder itself is protected", !ok(fs("fs.delete", "")))
check("unknown folder refused", !ok(await_ { try await phone.engine.request(M, ["t": "fs.list", "root": "/", "path": "etc"]) }))

print("Transfers")
let small = src.appendingPathComponent("résumé 1.pdf"); try Data.random(300_000).write(to: small)
let empty = src.appendingPathComponent("empty.txt"); try Data().write(to: empty)
mac.engine.send([small, empty], to: P)
check("two files incl. empty", wait { sha(phone.dir("résumé 1.pdf")) == sha(small) && sha(phone.dir("empty.txt")) == sha(empty) })
check("sender sees completion", wait { mac.engine.snapshot().transfers.allSatisfy { $0.state == .done } })
mac.engine.send([small], to: P)
check("identical file is detected", wait { mac.last?.note?.contains("identical") == true })
try Data.random(300_000).write(to: small)
mac.engine.send([small], to: P)
check("different file asks first", wait { mac.last?.state == .conflict })
mac.engine.resolve(mac.last!.id, .rename)
check("keep both", wait { sha(phone.dir("résumé 1 (1).pdf")) == sha(small) })
mac.engine.send([small], to: P, policy: .overwrite)
check("replace", wait { sha(phone.dir("résumé 1.pdf")) == sha(small) })
try Data.random(1000).write(to: small)
mac.engine.send([small], to: P, policy: .skip)
check("skip", wait { mac.last?.state == .skipped })
phone.engine.pull(root, "notes.txt", name: "notes.txt", size: 5, from: M)
check("pull a file", wait { (try? String(contentsOf: phone.dir("notes.txt"), encoding: .utf8)) == "hello" })
phone.engine.pull(root, "sub", name: "sub", size: 0, from: M)
check("pull a folder as ZIP", wait { (try? Data(contentsOf: phone.dir("sub.zip")))?.prefix(2) == Data("PK".utf8) })
try Data("changed".utf8).write(to: mac.shared.appendingPathComponent("notes.txt"))
phone.engine.pull(root, "notes.txt", name: "notes.txt", size: 7, from: M)
check("pull conflict asks the person who pulled", wait { phone.last?.state == .conflict })
phone.engine.resolve(phone.last!.id, .overwrite)
check("then replaces", wait { (try? String(contentsOf: phone.dir("notes.txt"), encoding: .utf8)) == "changed" })
phone.engine.pull(root, "../../secret.txt", name: "x", size: 1, from: M)
check("pull outside the folder fails", wait { phone.last?.state == .failed })
let tree = src.appendingPathComponent("tree"); try fm.createDirectory(at: tree.appendingPathComponent("a/b"), withIntermediateDirectories: true)
try Data("1".utf8).write(to: tree.appendingPathComponent("top.txt")); try Data("2".utf8).write(to: tree.appendingPathComponent("a/b/leaf.txt"))
phone.engine.send([tree], to: M, root: root, path: "renamed")
check("upload a folder into a shared folder", wait { fm.fileExists(atPath: mac.shared.appendingPathComponent("renamed/tree/a/b/leaf.txt").path) && fm.fileExists(atPath: mac.shared.appendingPathComponent("renamed/tree/top.txt").path) })

}

if group != "core" {
print("Large file, interruption and resume")
let mb = Int(ProcessInfo.processInfo.environment["CHECK_MB"] ?? "") ?? 300
let large = src.appendingPathComponent("large.bin")
fm.createFile(atPath: large.path, contents: nil)
do { let h = try FileHandle(forWritingTo: large); for _ in 0..<mb { try h.write(contentsOf: Data.random(1 << 20)) }; try h.close() }
mac.engine.send([large], to: P)
let half = Int64(mb) << 19
check("starts", wait(60) { (mac.last?.done ?? 0) > half })
phone.engine.disconnectAll()
check("returns to the queue", wait { mac.last?.state == .queued })
let before = mac.last!.done
let ups = mac.count("up")
connect()
check("resumes on reconnect", wait { mac.count("up") > ups && mac.has("resumed") })
var sawResume = false
let t0 = Date()
let finished = wait(120) { if let t = mac.last, t.state == .active, t.done >= before / 2 { sawResume = true }; return mac.last?.state == .done }
check("continued instead of restarting", sawResume)
check("finished with matching SHA-256", finished && sha(phone.dir("large.bin")) == sha(large))
print(String(format: "  resumed half (%d MB) in %.1f s", mb / 2, Date().timeIntervalSince(t0)))
check("no partial files left", (try? fm.contentsOfDirectory(atPath: phone.home.appendingPathComponent("state/partials").path))?.isEmpty == true)

}

if group != "large" {
print("Lock and wake")
func ask(_ a: ScreenAction) -> String {
    let sem = DispatchSemaphore(value: 0); var out = ""
    Task { do { out = try await phone.engine.screen(a, on: M) ?? "ok" } catch { out = error.localizedDescription }; sem.signal() }
    return sem.wait(timeout: .now() + 10) == .success ? out : "no answer"
}
var asked: [ScreenAction] = []
mac.engine.onScreen = { a, done in asked.append(a); done(.success(a == .lock ? "remark" : nil)) }
_ = wait { phone.engine.snapshot().online[M]?.screen == true }
check("lock request arrives, with its remark", ask(.lock) == "remark" && asked == [.lock])
check("wake request arrives", ask(.wake) == "ok" && asked == [.lock, .wake])
mac.engine.onScreen = { _, done in done(.failure(TetherError.message("did not lock"))) }
check("a failure is reported", ask(.lock) == "did not lock")
var off = mac.engine.snapshot().settings; off.remoteScreen = false; mac.engine.update(off)
asked = []; mac.engine.onScreen = { a, done in asked.append(a); done(.success(nil)) }
check("refused when switched off", ask(.lock).hasPrefix("Turned off") && asked.isEmpty)

print("Updates")
func updates() throws {
    let private_ = SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary, nil)!
    let key = SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(private_)!, nil)! as Data
    func run(_ tool: String, _ a: String...) throws { let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = a; p.standardError = FileHandle.nullDevice; try p.run(); p.waitUntilExit() }
    func app(_ folder: String, _ version: String, id: String = "app.tether.updatecheck", minimum: String = "14.0") throws -> URL {
        let a = base.appendingPathComponent("updates/\(folder)/Tether.app"), c = a.appendingPathComponent("Contents")
        try fm.createDirectory(at: c.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        try fm.copyItem(atPath: "/usr/bin/true", toPath: c.appendingPathComponent("MacOS/Tether").path)
        let i = ["CFBundleIdentifier": id, "CFBundleShortVersionString": version, "CFBundleExecutable": "Tether", "CFBundlePackageType": "APPL", "LSMinimumSystemVersion": minimum]
        try PropertyListSerialization.data(fromPropertyList: i, format: .xml, options: 0).write(to: c.appendingPathComponent("Info.plist"))
        try run("/usr/bin/codesign", "--force", "--sign", "-", a.path); return a
    }
    func zip(_ a: URL) throws -> Data { let z = a.deletingLastPathComponent().appendingPathComponent("a.zip"); try run("/usr/bin/ditto", "-c", "-k", "--keepParent", a.path, z.path); return try Data(contentsOf: z) }
    func sign(_ d: Data, _ v: String) -> Data {
        SecKeyCreateSignature(private_, .rsaSignatureMessagePKCS1v15SHA256, UpdatePackage.message(version: v, sha256: Data(SHA256.hash(data: d)).hex) as CFData, nil)! as Data
    }
    let old = try app("old", "1.9")
    func now() -> String { (NSDictionary(contentsOf: old.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String) ?? "missing" }
    func refused(_ d: Data, _ v: String, _ s: Data, _ k: Data = key) -> Bool { do { try UpdatePackage.install(d, version: v, signature: s, over: old, key: k); return false } catch { return now() == "1.9" } }
    let good = try zip(app("new", "1.10"))
    var bad = good; bad[bad.count / 2] ^= 1
    check("a changed package is refused", refused(bad, "1.10", sign(good, "1.10")))
    check("another key is refused", refused(good, "1.10", sign(good, "1.10"), UpdatePackage.key))
    check("a signature for another version is refused", refused(good, "1.11", sign(good, "1.10")))
    check("a wrong version label is refused", refused(good, "1.11", sign(good, "1.11")))
    let older = try zip(app("older", "1.8")); check("an older version is refused", refused(older, "1.8", sign(older, "1.8")))
    let other = try zip(app("other", "1.10", id: "com.example.other")); check("another app is refused", refused(other, "1.10", sign(other, "1.10")))
    let future = try zip(app("future", "1.10", minimum: "99.0")); check("a version for a newer macOS is refused", refused(future, "1.10", sign(future, "1.10")))
    let broken = try app("broken", "1.10"); try Data("x".utf8).write(to: broken.appendingPathComponent("Contents/MacOS/Tether"))
    let b = try zip(broken); check("a damaged app is refused", refused(b, "1.10", sign(b, "1.10")))
    try UpdatePackage.install(good, version: "1.10", signature: sign(good, "1.10"), over: old, key: key)
    check("a signed newer version is installed", now() == "1.10")
    let asset = "https://github.com/\(Release.repo)/releases/download/v2/Tether-mac.zip"
    func parse(_ u: String) -> Release? { Release(Data(#"{"tag_name":"v2","html_url":"https://github.com/\#(Release.repo)/releases/tag/v2","assets":[{"name":"Tether-mac.zip","browser_download_url":"\#(u)"}]}"#.utf8)) }
    check("finds the download, on this repository only", parse(asset)?.package != nil && parse("https://example.com/Tether-mac.zip")?.package == nil)
}
try updates()

print("Offline queue")
phone.engine.disconnectAll()
_ = wait { mac.engine.snapshot().online.isEmpty }
let later = src.appendingPathComponent("later.txt"); try Data("later".utf8).write(to: later)
mac.engine.send([later], to: P)
check("waits while offline", wait { mac.last?.name == "later.txt" && mac.last?.state == .queued })
connect()
check("sent on reconnect", wait { fm.fileExists(atPath: phone.dir("later.txt").path) })

print("Revoking")
mac.engine.forget(P)
check("phone is told", wait { phone.engine.snapshot().peers.isEmpty })
connect(); usleep(500_000)
check("no longer connects", mac.engine.snapshot().online.isEmpty)

}

print(failures == 0 ? "\nAll checks passed" : "\n\(failures) FAILED")
try? fm.removeItem(at: base)
exit(failures == 0 ? 0 : 1)
