import CryptoKit
import Foundation

public enum ConflictPolicy: String, Codable { case ask, overwrite, rename, skip }

public struct Transfer: Codable, Identifiable, Equatable {
    public enum State: String, Codable { case queued, active, conflict, done, skipped, failed, cancelled }
    public var id = UUID()
    public var peer: String
    public var outgoing: Bool
    /// True when this device asked for the transfer. That side owns the queue entry and restarts it.
    public var mine: Bool
    public var name: String
    public var size: Int64 = 0
    public var mtime: Int64 = 0
    public var done: Int64 = 0
    public var speed: Double = 0
    public var state: State = .queued
    public var note: String?
    public var policy: ConflictPolicy = .ask
    public var date = Date()
    public var source: Data?
    public var destRoot: String?
    public var destPath: String?
    public var rel: String?
    public var remoteRoot: String?
    public var remotePath: String?
    public var finalPath: String?

    public var finished: Bool { [.done, .skipped, .failed, .cancelled].contains(state) }
    public var secondsLeft: Double? { state == .active && speed > 1 ? Double(size - done) / speed : nil }
}

protocol TransferHost: AnyObject {
    var queue: DispatchQueue { get }
    var settings: Settings { get }
    var files: SharedFiles { get }
    var store: Store { get }
    func session(_ peer: String) -> Session?
    /// Largest file allowed on the current connection, or nil for no extra limit.
    func relayLimit(_ peer: String) -> Int64?
    func changed()
    func transferFinished(_ t: Transfer)
}

/// Runs on the engine queue. Slow disk work hops to `io` and comes back.
public final class TransferManager {
    static let window: Int64 = 4 << 20
    static let ackEvery: Int64 = 1 << 20
    /// Less data in flight over the relay, so clipboard messages are not stuck behind a file.
    static let relayWindow: Int64 = 1 << 20, relayAck: Int64 = 256 << 10
    static let slots = 3

    private final class Job {
        var url: URL
        var handle: FileHandle?
        var hash = SHA256()
        var position: Int64 = 0 // sent, or received
        var acked: Int64 = 0
        var temporary = false
        var scoped: URL?
        var dest: URL?
        var sampleAt = Date(), sampleBytes: Int64 = 0
        init(_ url: URL) { self.url = url }
        func close() {
            try? handle?.close(); handle = nil
            if temporary { try? FileManager.default.removeItem(at: url) }
            scoped?.stopAccessingSecurityScopedResource(); scoped = nil
        }
    }

    private unowned let host: TransferHost
    public private(set) var items: [Transfer]
    private var jobs: [UUID: Job] = [:]
    private let io = DispatchQueue(label: "tether.io", qos: .userInitiated, attributes: .concurrent)
    private let partials: URL
    private let temp: URL
    private var activity: NSObjectProtocol?

    init(host: TransferHost) {
        self.host = host
        let fm = FileManager.default
        partials = host.store.dir.appendingPathComponent("partials")
        temp = host.store.dir.appendingPathComponent("temp")
        try? fm.removeItem(at: temp)
        for d in [partials, temp] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
        items = (host.store.load("transfers", [Transfer].self) ?? []).map {
            var t = $0
            if t.state == .active { t.state = .queued; t.speed = 0 }
            return t
        }
        items.removeAll { !$0.mine && !$0.finished } // the other side restarts these
        let old = Date().addingTimeInterval(-7 * 86400)
        for f in (try? fm.contentsOfDirectory(at: partials, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        where ((try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? old) <= old {
            try? fm.removeItem(at: f)
        }
    }

    // MARK: Commands from this device

    /// Queues files. Folders are expanded so each file can resume on its own.
    func send(_ urls: [URL], to peer: String, root: String?, path: String?, policy: ConflictPolicy = .ask) {
        io.async { [self] in
            var new: [Transfer] = []
            func add(_ u: URL, rel: String?) {
                var t = Transfer(peer: peer, outgoing: true, mine: true, name: u.lastPathComponent)
                t.policy = policy; t.destRoot = root; t.destPath = path; t.rel = rel
                do {
                    t.source = try Bookmarks.make(u)
                    if let e = SharedFiles.entry(u) { t.size = e.size; t.mtime = millis(e.modified) }
                } catch { t.state = .failed; t.note = error.localizedDescription }
                new.append(t)
            }
            for u in urls {
                let scoped = u.startAccessingSecurityScopedResource()
                defer { if scoped { u.stopAccessingSecurityScopedResource() } }
                guard SharedFiles.entry(u)?.isDir == true else { add(u, rel: nil); continue }
                let base = u.standardizedFileURL.path + "/"
                let e = FileManager.default.enumerator(at: u, includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles)
                while let f = e?.nextObject() as? URL {
                    guard (try? f.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
                    let inner = f.deletingLastPathComponent().standardizedFileURL.path + "/"
                    let sub = inner.hasPrefix(base) ? String(inner.dropFirst(base.count)) : ""
                    add(f, rel: u.lastPathComponent + "/" + sub)
                }
            }
            host.queue.async { self.items.append(contentsOf: new); self.save(); self.schedule(peer) }
        }
    }

    func pull(_ root: String, _ path: String, name: String, size: Int64, from peer: String, id: UUID) {
        var t = Transfer(peer: peer, outgoing: false, mine: true, name: name)
        t.id = id
        t.size = size; t.remoteRoot = root; t.remotePath = path
        items.append(t)
        save(); schedule(peer)
    }

    func cancel(_ id: UUID) {
        guard let i = index(id), !items[i].finished else { return }
        host.session(items[i].peer)?.send(["t": "xfer.cancel", "xid": id.uuidString])
        end(id, .cancelled)
    }

    func retry(_ id: UUID) {
        guard let i = index(id), items[i].mine, items[i].finished else { return }
        items[i].state = .queued; items[i].note = nil; items[i].done = 0
        save(); schedule(items[i].peer)
    }

    func resolve(_ id: UUID, _ policy: ConflictPolicy) {
        guard let i = index(id), items[i].state == .conflict else { return }
        if policy == .skip { end(id, .skipped, "Skipped"); return }
        items[i].policy = policy; items[i].state = .queued; items[i].note = nil
        save(); schedule(items[i].peer)
    }

    func clearFinished() { items.removeAll(where: \.finished); save() }

    func forget(_ peer: String) {
        for t in items where t.peer == peer { drop(t.id) }
        items.removeAll { $0.peer == peer }
        save()
    }

    // MARK: Connection changes

    /// Returns how many waiting transfers can now continue.
    func connected(_ peer: String) -> Int {
        let limit = host.relayLimit(peer) ?? .max
        let n = items.filter { $0.peer == peer && $0.mine && $0.state == .queued && $0.size <= limit }.count
        schedule(peer)
        return n
    }

    func disconnected(_ peer: String) {
        for i in items.indices where items[i].peer == peer && items[i].state == .active {
            drop(items[i].id)
            items[i].state = .queued; items[i].speed = 0
            items[i].note = "Waiting for connection"
        }
        save()
    }

    private func schedule(_ peer: String) {
        guard let s = host.session(peer) else { return }
        var free = Self.slots - items.filter { $0.peer == peer && $0.mine && $0.state == .active }.count
        for i in items.indices where free > 0 && items[i].peer == peer && items[i].mine && items[i].state == .queued {
            if let limit = host.relayLimit(peer), items[i].size > limit {
                items[i].note = "Waiting for Wi-Fi: larger than the relay limit"
                continue
            }
            items[i].state = .active; items[i].note = nil
            free -= 1
            let t = items[i]
            if t.outgoing { offerMine(t, s) } else {
                s.send(["t": "xfer.get", "xid": t.id.uuidString, "root": t.remoteRoot ?? "", "path": t.remotePath ?? ""])
            }
        }
        host.changed()
    }

    // MARK: Messages

    func handle(_ m: Message, _ s: Session, peer: String) {
        guard let id = UUID(uuidString: m["xid"] as? String ?? "") else { return }
        if let i = index(id), items[i].peer != peer { return }
        switch m["t"] as? String {
        case "xfer.get": serve(id, m, s, peer)
        case "xfer.offer":
            do { try receiveOffer(id, m, s, peer) } catch { fail(id, error, s) }
        case "xfer.exists": compareExisting(id, m, s)
        case "xfer.conflict": conflict(id)
        case "xfer.accept": accepted(id, int(m["offset"]), s)
        case "xfer.ack":
            guard let i = index(id), let j = jobs[id] else { return }
            j.acked = max(j.acked, min(int(m["received"]), j.position))
            items[i].done = j.acked
            sample(j, i, j.acked)
            pump(id, s)
        case "xfer.done": finishReceiving(id, m["sha256"] as? String ?? "", s)
        case "xfer.result":
            let ok = m["ok"] as? Bool ?? false, identical = m["identical"] as? Bool ?? false
            if ok, let i = index(id) { items[i].done = items[i].size }
            let skipped = m["skipped"] as? Bool ?? false
            end(id, ok ? (skipped ? .skipped : .done) : .failed,
                identical ? "Already there (identical file)" : skipped ? "Skipped: a file with this name exists" : m["error"] as? String)
        case "xfer.cancel":
            if let e = m["error"] as? String { end(id, .failed, e) } else { end(id, .cancelled, "Cancelled on the other device") }
        default: break
        }
    }

    // MARK: Sending

    private func offerMine(_ t: Transfer, _ s: Session) {
        guard let u = t.source.flatMap(Bookmarks.resolve) else {
            return fail(t.id, TetherError.message("The original file was moved or deleted"), s)
        }
        let job = Job(u)
        if u.startAccessingSecurityScopedResource() { job.scoped = u }
        offer(t.id, job, s)
    }

    private func offer(_ id: UUID, _ job: Job, _ s: Session, name: String? = nil) {
        guard let i = index(id) else { job.close(); return }
        drop(id)
        jobs[id] = job
        job.url.removeAllCachedResourceValues()
        guard let e = SharedFiles.entry(job.url), !e.isDir else {
            return fail(id, TetherError.message("The original file was moved or deleted"), s)
        }
        items[i].name = name ?? items[i].name
        items[i].size = e.size; items[i].mtime = millis(e.modified)
        do { try checkSize(e.size, items[i].peer) } catch { return fail(id, error, s) }
        let t = items[i]
        var m: Message = ["t": "xfer.offer", "xid": id.uuidString, "name": t.name, "size": t.size, "mtime": t.mtime,
                          "pull": !t.mine, "conflict": t.policy.rawValue]
        m["root"] = t.destRoot; m["path"] = t.destPath; m["rel"] = t.rel
        s.send(m)
        updateActivity(); host.changed()
    }

    private func serve(_ id: UUID, _ m: Message, _ s: Session, _ peer: String) {
        // Only the device that owns a transfer can ask for it again.
        if let i = index(id), items[i].mine || !items[i].outgoing { return }
        drop(id)
        items.removeAll { $0.id == id }
        io.async { [self] in
            let r = Result { () -> (URL, String, Bool) in
                let u = try host.files.resolve(m["root"] as? String ?? "", m["path"] as? String ?? "")
                guard let e = SharedFiles.entry(u) else { throw TetherError.message("File not found") }
                return e.isDir ? (try SharedFiles.zip(u, into: temp), e.name + ".zip", true) : (u, e.name, false)
            }
            host.queue.async { [self] in
                switch r {
                case .failure(let e): s.send(["t": "xfer.cancel", "xid": id.uuidString, "error": e.localizedDescription])
                case .success(let (u, name, temporary)):
                    let job = Job(u); job.temporary = temporary
                    guard host.session(peer) === s else { job.close(); return }
                    var t = Transfer(peer: peer, outgoing: true, mine: false, name: name)
                    t.id = id; t.state = .active
                    items.append(t)
                    offer(id, job, s)
                }
            }
        }
    }

    private func compareExisting(_ id: UUID, _ m: Message, _ s: Session) {
        guard let i = index(id), let job = jobs[id] else { return }
        let conflictHere = { [self] in
            if items[index(id) ?? i].mine { conflict(id) } else {
                s.send(["t": "xfer.conflict", "xid": id.uuidString])
                drop(id); items.removeAll { $0.id == id }; host.changed()
            }
        }
        guard let theirs = m["sha256"] as? String, int(m["size"]) == items[i].size else { return conflictHere() }
        let url = job.url
        io.async { [self] in
            let mine = try? Self.hash(url).hex
            host.queue.async { [self] in
                guard jobs[id] === job else { return }
                guard mine == theirs else { return conflictHere() }
                s.send(["t": "xfer.result", "xid": id.uuidString, "ok": true, "identical": true])
                if let k = index(id) { items[k].done = items[k].size }
                end(id, .done, "Already there (identical file)")
            }
        }
    }

    private func conflict(_ id: UUID) {
        guard let i = index(id), items[i].mine else { return }
        drop(id)
        items[i].state = .conflict; items[i].speed = 0
        items[i].note = "A different file with this name already exists"
        save(); schedule(items[i].peer)
    }

    private func accepted(_ id: UUID, _ offset: Int64, _ s: Session) {
        guard let i = index(id), let job = jobs[id], items[i].outgoing, job.handle == nil,
              offset >= 0, offset <= items[i].size else { return }
        let url = job.url
        io.async { [self] in
            let r = Result { () -> (FileHandle, SHA256) in
                let h = try FileHandle(forReadingFrom: url)
                var sha = SHA256()
                try Self.feed(&sha, h, offset)
                return (h, sha)
            }
            host.queue.async { [self] in
                guard jobs[id] === job else { try? (try? r.get())?.0.close(); return }
                do {
                    (job.handle, job.hash) = try r.get()
                    job.position = offset; job.acked = offset; job.sampleBytes = offset; job.sampleAt = Date()
                    if let k = index(id) { items[k].done = offset }
                    pump(id, s)
                } catch { fail(id, error, s) }
            }
        }
    }

    private func pump(_ id: UUID, _ s: Session) {
        guard let i = index(id), let j = jobs[id], let h = j.handle else { return }
        let size = items[i].size
        let window = s.transport.label == "Relay" ? Self.relayWindow : Self.window
        do {
            while j.position < size, j.position - j.acked < window {
                let want = Int(min(Int64(Session.chunk), size - j.position))
                guard let d = try h.read(upToCount: want), d.count == want else { throw TetherError.message("The file changed while sending") }
                j.hash.update(data: d)
                s.sendData(id, UInt64(j.position), d)
                j.position += Int64(d.count)
            }
            if j.position == size {
                try h.close(); j.handle = nil // also stops a second "done"
                s.send(["t": "xfer.done", "xid": id.uuidString, "sha256": Data(j.hash.finalize()).hex])
            }
        } catch { fail(id, error, s) }
    }

    // MARK: Receiving

    private func receiveOffer(_ id: UUID, _ m: Message, _ s: Session, _ peer: String) throws {
        let isPull = m["pull"] as? Bool ?? false
        let name = try SharedFiles.safeName(m["name"] as? String ?? "")
        let size = int(m["size"]), mtime = int(m["mtime"])
        guard size >= 0 else { throw TetherError.message("Bad size") }

        if let i = index(id) {
            guard !items[i].outgoing, items[i].mine == isPull, !isPull || items[i].state == .active else { return }
        } else {
            guard !isPull else { return } // nobody here asked for this file
            var t = Transfer(peer: peer, outgoing: false, mine: false, name: name)
            t.id = id; t.date = Date()
            t.policy = ConflictPolicy(rawValue: m["conflict"] as? String ?? "") ?? .ask
            items.append(t)
        }
        drop(id)
        let i = index(id)!
        items[i].name = name; items[i].size = size; items[i].mtime = mtime
        items[i].state = .active; items[i].note = nil
        if !isPull { items[i].policy = ConflictPolicy(rawValue: m["conflict"] as? String ?? "") ?? .ask }
        try checkSize(size, peer)

        // Where it will end up.
        var dir: URL, scoped: URL?
        if !isPull, let root = m["root"] as? String {
            dir = try host.files.resolve(root, m["path"] as? String ?? "")
        } else {
            (dir, scoped) = try downloadFolder()
        }
        if !isPull, let rel = m["rel"] as? String, !rel.isEmpty {
            dir = try SharedFiles.resolve(dir, rel)
        }
        let dest = try SharedFiles.resolve(dir, name)
        let part = partials.appendingPathComponent("\(id.uuidString)-\(size)-\(mtime).part")
        let job = Job(part)
        job.dest = dest; job.scoped = scoped
        jobs[id] = job
        updateActivity(); host.changed()

        let policy = items[i].policy
        io.async { [self] in
            let fm = FileManager.default
            enum Outcome { case ready(FileHandle, SHA256, Int64), exists(Message), skip }
            let r = Result { () -> Outcome in
                if fm.fileExists(atPath: dest.path) {
                    if policy == .skip { return .skip }
                    if policy == .ask {
                        var reply: Message = ["t": "xfer.exists", "xid": id.uuidString]
                        if let e = SharedFiles.entry(dest), !e.isDir {
                            reply["size"] = e.size
                            if e.size == size { reply["sha256"] = try Self.hash(dest).hex }
                        }
                        return .exists(reply)
                    }
                }
                if !fm.fileExists(atPath: part.path) {
                    fm.createFile(atPath: part.path, contents: nil, attributes: [.posixPermissions: 0o600])
                }
                let h = try FileHandle(forUpdating: part)
                let have = Int64(try h.seekToEnd())
                let offset = have <= size ? have : 0
                try h.truncate(atOffset: UInt64(offset))
                if let free = try? partials.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
                   free > 0, free < size - offset + 50 << 20 { throw TetherError.message("Not enough free space on the Mac") }
                try h.seek(toOffset: 0)
                var sha = SHA256()
                try Self.feed(&sha, h, offset)
                return .ready(h, sha, offset)
            }
            host.queue.async { [self] in
                guard jobs[id] === job else {
                    if case .success(.ready(let h, _, _)) = r { try? h.close() }
                    return
                }
                switch r {
                case .failure(let e): fail(id, e, s)
                case .success(.exists(let reply)): s.send(reply)
                case .success(.skip):
                    s.send(["t": "xfer.result", "xid": id.uuidString, "ok": true, "skipped": true])
                    end(id, .skipped, "Skipped: a file with this name exists")
                case .success(.ready(let h, let sha, let offset)):
                    job.handle = h; job.hash = sha; job.position = offset; job.acked = offset
                    job.sampleBytes = offset; job.sampleAt = Date()
                    if let k = index(id) { items[k].done = offset }
                    s.send(["t": "xfer.accept", "xid": id.uuidString, "offset": offset])
                }
            }
        }
    }

    func data(_ id: UUID, _ offset: UInt64, _ d: Data, _ s: Session, peer: String) {
        guard let i = index(id), items[i].peer == peer, !items[i].outgoing, let j = jobs[id], let h = j.handle else { return }
        do {
            guard Int64(offset) == j.position, j.position + Int64(d.count) <= items[i].size else { throw TetherError.message("Unexpected data") }
            try h.write(contentsOf: d)
            j.hash.update(data: d)
            j.position += Int64(d.count)
            if j.position - j.acked >= (s.transport.label == "Relay" ? Self.relayAck : Self.ackEvery) || j.position == items[i].size {
                j.acked = j.position
                items[i].done = j.position
                sample(j, i, j.position)
                s.send(["t": "xfer.ack", "xid": id.uuidString, "received": j.position])
            }
        } catch { fail(id, error, s) }
    }

    private func finishReceiving(_ id: UUID, _ expected: String, _ s: Session) {
        guard let i = index(id), !items[i].outgoing, let j = jobs[id], let h = j.handle, let dest = j.dest else { return }
        try? h.close(); j.handle = nil
        guard j.position == items[i].size, Data(j.hash.finalize()).hex == expected else {
            try? FileManager.default.removeItem(at: j.url)
            return fail(id, TetherError.message("Integrity check failed. Please send it again"), s)
        }
        let policy = items[i].policy, mtime = items[i].mtime, part = j.url
        io.async { [self] in
            let r = Result { () -> URL in
                let fm = FileManager.default
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(mtime) / 1000), .posixPermissions: 0o644], ofItemAtPath: part.path)
                Self.quarantine(part)
                if policy == .overwrite, SharedFiles.entry(dest)?.isDir == false {
                    return try fm.replaceItemAt(dest, withItemAt: part) ?? dest
                }
                let final = SharedFiles.freeName(dest)
                try fm.moveItem(at: part, to: final)
                return final
            }
            host.queue.async { [self] in
                switch r {
                case .success(let u):
                    if let k = index(id) { items[k].finalPath = u.path; items[k].name = u.lastPathComponent; items[k].done = items[k].size }
                    s.send(["t": "xfer.result", "xid": id.uuidString, "ok": true])
                    end(id, .done)
                case .failure(let e): fail(id, e, s)
                }
            }
        }
    }

    /// Same marker browsers set, so Gatekeeper checks received apps before they first run.
    private static func quarantine(_ u: URL) {
        let v = "0081;\(String(Int(Date().timeIntervalSince1970), radix: 16));Tether;"
        _ = v.withCString { setxattr(u.path, "com.apple.quarantine", $0, strlen($0), 0, 0) }
    }

    public func downloadFolder() throws -> (URL, URL?) {
        if let b = host.settings.downloadBookmark {
            guard let u = Bookmarks.resolve(b) else { throw TetherError.message("The download folder is missing. Choose another in Settings") }
            return (u, u.startAccessingSecurityScopedResource() ? u : nil)
        }
        let u = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0].appendingPathComponent("Tether")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return (u, nil)
    }

    // MARK: Helpers

    private func index(_ id: UUID) -> Int? { items.firstIndex { $0.id == id } }

    private func checkSize(_ n: Int64, _ peer: String) throws {
        if let limit = host.relayLimit(peer), n > limit { throw TetherError.message("Larger than the relay limit. Try again on the same Wi-Fi") }
        let mb = host.settings.maxTransferMB
        if mb > 0, n > Int64(mb) << 20 { throw TetherError.message("Larger than the \(mb) MB limit set on \(host.settings.deviceName)") }
    }

    private func sample(_ j: Job, _ i: Int, _ bytes: Int64) {
        let dt = Date().timeIntervalSince(j.sampleAt)
        guard dt >= 0.5 else { return }
        let now = Double(bytes - j.sampleBytes) / dt
        items[i].speed = items[i].speed == 0 ? now : items[i].speed * 0.7 + now * 0.3
        j.sampleAt = Date(); j.sampleBytes = bytes
        host.changed()
    }

    private func fail(_ id: UUID, _ e: Error, _ s: Session) {
        s.send(["t": "xfer.cancel", "xid": id.uuidString, "error": e.localizedDescription])
        end(id, .failed, e.localizedDescription)
    }

    private func end(_ id: UUID, _ state: Transfer.State, _ note: String? = nil) {
        drop(id)
        guard let i = index(id), !items[i].finished else { return }
        items[i].state = state; items[i].speed = 0; items[i].note = note
        if state == .cancelled, !items[i].outgoing { removePartials(id) }
        host.transferFinished(items[i])
        let peer = items[i].peer
        let old = items.filter(\.finished).dropLast(200).map(\.id)
        if !old.isEmpty { items.removeAll { old.contains($0.id) } }
        save(); schedule(peer)
    }

    private func removePartials(_ id: UUID) {
        for f in (try? FileManager.default.contentsOfDirectory(at: partials, includingPropertiesForKeys: nil)) ?? []
        where f.lastPathComponent.hasPrefix(id.uuidString) { try? FileManager.default.removeItem(at: f) }
    }

    private func drop(_ id: UUID) {
        jobs.removeValue(forKey: id)?.close()
        updateActivity()
    }

    /// Keeps the Mac awake only while something is moving.
    private func updateActivity() {
        if jobs.isEmpty, let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
        if !jobs.isEmpty, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated], reason: "Transferring files")
        }
    }

    private func save() { host.store.save("transfers", items); host.changed() }

    static func hash(_ u: URL) throws -> Data {
        let h = try FileHandle(forReadingFrom: u)
        defer { try? h.close() }
        var sha = SHA256()
        while try autoreleasepool(invoking: {
            guard let d = try h.read(upToCount: 1 << 20), !d.isEmpty else { return false }
            sha.update(data: d); return true
        }) {}
        return Data(sha.finalize())
    }

    private static func feed(_ sha: inout SHA256, _ h: FileHandle, _ count: Int64) throws {
        var left = count
        while left > 0 {
            guard let d = try h.read(upToCount: Int(min(left, 1 << 20))), !d.isEmpty else { throw TetherError.message("The file changed while sending") }
            sha.update(data: d); left -= Int64(d.count)
        }
    }
}
