import Foundation
import TetherCore

/// `tether-check host <folder>`: a scriptable Mac for testing the Android app. Commands arrive on stdin, one per line.
/// It confirms pairing by itself, so it is only for test devices.
func runHost(_ dir: URL) throws {
    let fm = FileManager.default
    let down = dir.appendingPathComponent("down"), shared = dir.appendingPathComponent("shared")
    for d in [down, shared] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
    let e = try Engine(dir: dir.appendingPathComponent("state"), vault: MemoryVault())
    var s = Settings(); s.deviceName = "Test Mac"; s.port = 47510; s.downloadBookmark = try Bookmarks.make(down)
    e.update(s)
    try e.files.add(shared)
    e.onEvent = { ev in
        switch ev {
        case .changed: break
        case .pairRequest(let n, let c): print("PAIR \(n) \(c)"); e.confirmPairing(true)
        case .clip(let c): print("CLIP \(c.text) html=\(c.html != nil)")
        case .transferFinished(let t): print("FINISHED \(t.name) \(t.state) \(t.note ?? "")")
        default: print("EVENT \(ev)".prefix(90))
        }
    }
    var locked = false // stands in for the real screen
    e.onScreen = { a, done in locked = a == .lock; print("SCREEN \(a) locked=\(locked)"); done(.success(nil)) }
    e.start()
    while let line = readLine() {
        let a = line.split(separator: " ", maxSplits: 3).map(String.init)
        let snap = e.snapshot()
        let peer = snap.online.keys.first ?? snap.peers.first?.id ?? ""
        switch a.first {
        case "pair": print("LINK \(e.beginPairing().string)")
        case "clip": e.localClip(String(line.dropFirst(5)), html: "<b>\(line.dropFirst(5))</b>", manual: true)
        case "send": e.send([URL(fileURLWithPath: String(line.dropFirst(5)))], to: peer)
        case "put": e.send([URL(fileURLWithPath: a[3])], to: peer, root: a[1], path: a[2] == "." ? "" : a[2])
        case "lan": e.setLAN(a[1] == "on")
        case "relay": // relay <test server> <password> [max MB]
            if a[1] == "off" { e.setRelay(nil); break }
            Task {
                do {
                    var c = try await RelayClient.signIn(apiKey: "test-key", database: a[1], email: "me@example.com", password: a[2], authBase: a[1])
                    c.maxMB = a.count > 3 ? Int(a[3])! : 100
                    try await RelayClient.test(c); e.setRelay(c); print("RELAY ready")
                } catch { print("RELAY ERROR \(error.localizedDescription)") }
            }
        case "lock", "wake":
            let act = ScreenAction(rawValue: a[0])!
            Task { do { print("SCREEN OK \(try await e.screen(act, on: peer) ?? "-")") } catch { print("SCREEN ERROR \(error.localizedDescription)") } }
        case "allow": var x = snap.settings; x.remoteScreen = a[1] == "on"; e.update(x)
        case "drop": e.disconnectAll()
        case "resolve": if let t = snap.transfers.last(where: { $0.state == .conflict }) { e.resolve(t.id, ConflictPolicy(rawValue: a[1])!) }
        case "pull": e.pull(a[1], a[2], name: (a[2] as NSString).lastPathComponent, size: 0, from: peer)
        case "fs": // fs <verb> <root> <path> ; "." means the folder itself
            let extra = (a.count > 3 ? a[3] : ".").components(separatedBy: " => ")
            var m: Message = ["t": "fs.\(a[1])", "root": a.count > 2 ? a[2] : "", "path": extra[0] == "." ? "" : extra[0]]
            if extra.count > 1 { m["newName"] = extra[1]; m["query"] = extra[1] }
            let msg = m
            Task { do { print("FS \(try await e.request(peer, msg))".replacingOccurrences(of: "\n", with: " ")) } catch { print("FS ERROR \(error.localizedDescription)") } }
        case "status": print("STATUS online=\(snap.online.count) via=\(snap.online.values.first?.via ?? "-") problem=\(snap.relayProblem ?? "none") " + snap.transfers.map { "\($0.name):\($0.state):\($0.done)/\($0.size):\(Int($0.speed / 1e6))MB/s" }.joined(separator: ", "))
        default: print("?")
        }
    }
}
