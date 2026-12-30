import CryptoKit
import Foundation
import Network

public enum EngineEvent {
    case changed
    case clip(Clip)
    case connected(Peer), disconnected(Peer)
    case pairRequest(name: String, code: String), pairDone(Peer), pairFailed(String)
    case transferFinished(Transfer)
    case resumed(Int)
    case listening(UInt16), listenFailed(String)
}

public struct PeerInfo: Equatable {
    public var free: Int64 = 0, total: Int64 = 0, via = ""
    /// The other device knows the lock and wake requests (Tether 1.3 or later).
    public var screen = false
}

public struct Snapshot {
    public var peers: [Peer] = []
    public var online: [String: PeerInfo] = [:]
    public var transfers: [Transfer] = []
    public var clips: [Clip] = []
    public var folders: [SharedFolder] = []
    public var settings = Settings()
    public var relay: RelayConfig?
    /// nil while the relay works or is off; otherwise what is wrong.
    public var relayProblem: String?
    public init() {}
}

public struct PairLink {
    public var key: Data, secret: Data, hosts: [String], port: UInt16, name: String
    public var string: String {
        var c = URLComponents()
        c.scheme = "tether"; c.host = "pair"
        c.queryItems = [.init(name: "k", value: key.base64url), .init(name: "s", value: secret.base64url),
                        .init(name: "h", value: hosts.joined(separator: ",")), .init(name: "p", value: "\(port)"),
                        .init(name: "n", value: name)]
        return c.string!
    }
    public init(key: Data, secret: Data, hosts: [String], port: UInt16, name: String) {
        self.key = key; self.secret = secret; self.hosts = hosts; self.port = port; self.name = name
    }
    public init?(_ s: String) {
        guard let c = URLComponents(string: s), c.scheme == "tether", c.host == "pair" else { return nil }
        let q = Dictionary((c.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { a, _ in a }
        guard let k = Data(base64url: q["k"] ?? ""), k.count == 32, let s = Data(base64url: q["s"] ?? ""), s.count == 32,
              let p = UInt16(q["p"] ?? "") else { return nil }
        self.init(key: k, secret: s, hosts: (q["h"] ?? "").split(separator: ",").map(String.init), port: p, name: q["n"] ?? "Mac")
    }
}

/// Owns connections, pairing, clipboard history and transfers. All state is confined to `queue`.
public final class Engine: TransferHost, @unchecked Sendable {
    public let queue = DispatchQueue(label: "tether.engine", qos: .userInitiated)
    public let store: Store
    public let files: SharedFiles
    public private(set) var settings: Settings
    public private(set) var transfers: TransferManager!
    public var onEvent: ((EngineEvent) -> Void)?
    /// Carries out a lock or wake request from a paired device. The checks replace it, so they never lock the Mac they run on.
    public var onScreen: (ScreenAction, @escaping (Result<String?, Error>) -> Void) -> Void = ScreenControl.run

    private var peers: [Peer]
    private var clips: [Clip]
    private var sessions: [String: Session] = [:]
    private var info: [String: PeerInfo] = [:]
    private var pendingSessions: [ObjectIdentifier: Session] = [:]
    private var listener: NWListener?
    public private(set) var port: UInt16 = 0
    private var timer: DispatchSourceTimer?
    private var lastClip = ""
    private var requests: [Int: (peer: String, done: (Result<Message, Error>) -> Void)] = [:]
    private var nextRequest = 1
    private var relay: RelayConfig?
    private var relayClient: RelayClient?
    private var relayListener: RelayListener?
    private var relayProblem: String?
    private let io = DispatchQueue(label: "tether.files", qos: .userInitiated, attributes: .concurrent)

    private var pairSecret: Data?
    private var pairExpires = Date.distantPast
    private var pairSession: Session?
    private var pairName = ""
    private var pairPSK: Data?
    private var pairConfirmed = false

    public init(dir: URL, vault: KeyVault) throws {
        store = try Store(dir: dir, vault: vault)
        files = SharedFiles(store: store)
        settings = store.load("settings", Settings.self) ?? Settings()
        peers = store.load("peers", [Peer].self) ?? []
        clips = store.load("clips", [Clip].self) ?? []
        relay = store.load("relay", RelayConfig.self)
        transfers = TransferManager(host: self)
        pruneClips()
    }

    public var publicKey: Data { store.identity.publicKey.rawRepresentation }
    /// Short public tag used in Bonjour so the phone can recognise its Mac.
    public static func tag(_ key: Data) -> String { Data(SHA256.hash(data: Data("tether tag".utf8) + key)).prefix(6).hex }

    public func start() {
        queue.async { [self] in
            listen(NWEndpoint.Port(rawValue: settings.port) ?? .any)
            startRelay()
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 15, repeating: 15)
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            timer = t
        }
    }

    public func stop() {
        queue.async { [self] in
            listener?.cancel(); listener = nil
            timer?.cancel(); timer = nil
            relayListener?.stop(); relayListener = nil
            for s in sessions.values { s.close() }
        }
    }

    /// For checks: closes the local port so that only the relay can connect.
    public func setLAN(_ on: Bool) {
        queue.async { [self] in
            listener?.cancel(); listener = nil
            if on { listen(NWEndpoint.Port(rawValue: settings.port) ?? .any) }
            else { for s in sessions.values where s.transport.label != "Relay" { s.close() } }
        }
    }

    private func listen(_ p: NWEndpoint.Port) {
        do {
            let params = TCPTransport.parameters
            params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params, on: p)
            let tag = Self.tag(publicKey)
            l.service = .init(name: "Tether-\(tag)", type: "_tether._tcp")
            l.newConnectionHandler = { [weak self] c in
                guard let self else { return }
                self.accept(TCPTransport(c))
            }
            l.stateUpdateHandler = { [weak self, weak l] st in
                guard let self else { return }
                switch st {
                case .ready:
                    self.port = l?.port?.rawValue ?? 0
                    self.onEvent?(.listening(self.port))
                case .failed(let e):
                    l?.cancel()
                    if case .posix(.EADDRINUSE) = e, p != .any { self.listen(.any); return }
                    self.onEvent?(.listenFailed(e.localizedDescription))
                    self.queue.asyncAfter(deadline: .now() + 5) { if self.timer != nil { self.listen(p) } }
                default: break
                }
            }
            l.start(queue: queue)
            listener = l
        } catch { onEvent?(.listenFailed(error.localizedDescription)) }
    }

    // MARK: Relay

    /// Turns the relay on with a signed-in account, or off with nil. Connected phones learn about it right away.
    public func setRelay(_ c: RelayConfig?) {
        queue.async { [self] in
            relay = c
            if let c { store.save("relay", c) } else { try? FileManager.default.removeItem(at: store.dir.appendingPathComponent("relay")) }
            for s in sessions.values { sendRelay(s) }
            if c == nil { for s in sessions.values where s.transport.label == "Relay" { s.close() } }
            startRelay()
            changed()
        }
    }

    private func startRelay() {
        relayListener?.stop(); relayListener = nil; relayClient = nil; relayProblem = nil
        guard let relay else { return }
        let c = RelayClient(relay, queue: queue)
        relayClient = c
        relayListener = RelayListener(c, tag: Self.tag(publicKey), onState: { [weak self] e in
            guard let self, self.relayClient === c, self.relayProblem != e?.localizedDescription else { return }
            self.relayProblem = e?.localizedDescription
            self.changed()
        }, onCall: { [weak self] t in self?.accept(t) })
    }

    private func sendRelay(_ s: Session) { s.send(["t": "relay.config", "config": relay?.message ?? NSNull()]) }

    public func relayLimit(_ peer: String) -> Int64? {
        guard sessions[peer]?.transport.label == "Relay", let mb = relay?.maxMB, mb > 0 else { return nil }
        return Int64(mb) << 20
    }

    // MARK: Sessions

    /// Handles an incoming connection from any transport.
    public func accept(_ t: Transport) {
        guard pendingSessions.count < 8 else { t.close(); return }
        let s = Session(server: t, identity: store.identity)
        s.secretFor = { [weak self] mode, key in
            guard let self else { return nil }
            switch mode {
            case .connect: return self.settings.autoConnect ? self.peers.first { $0.key == key }?.psk : nil
            case .pair: return Date() < self.pairExpires && self.pairSession == nil ? self.pairSecret : nil
            }
        }
        attach(s)
    }

    /// Dials another Tether device. The phone normally dials; this is used by the checks and future Mac-to-Mac links.
    public func dial(host: String, port: UInt16, key: Data) {
        queue.async { [self] in
            guard let p = peers.first(where: { $0.key == key }) else { return }
            let c = NWConnection(host: .init(host), port: .init(rawValue: port)!, using: TCPTransport.parameters)
            attach(Session(client: TCPTransport(c), identity: store.identity, mode: .connect, remoteKey: key, psk: p.psk))
        }
    }

    public func pair(with link: PairLink, host: String) {
        queue.async { [self] in
            let c = NWConnection(host: .init(host), port: .init(rawValue: link.port)!, using: TCPTransport.parameters)
            attach(Session(client: TCPTransport(c), identity: store.identity, mode: .pair, remoteKey: link.key, psk: link.secret))
        }
    }

    private func attach(_ s: Session) {
        let ref = ObjectIdentifier(s)
        pendingSessions[ref] = s
        s.onReady = { [weak self, weak s] in
            guard let self, let s else { return }
            if s.mode == .pair { self.beginPairExchange(s) } else {
                self.pendingSessions[ref] = nil
                self.opened(s)
            }
        }
        s.onClose = { [weak self] _ in self?.pendingSessions[ref] = nil }
        s.start(on: queue)
    }

    private func opened(_ s: Session) {
        guard let i = peers.firstIndex(where: { $0.key == s.remoteKey }) else { s.close(); return }
        let id = peers[i].id
        if let old = sessions[id] {
            old.onClose = nil; old.close()
            transfers.disconnected(id)
            failRequests(id)
        }
        let isNew = sessions[id] == nil
        sessions[id] = s
        info[id] = PeerInfo(via: s.transport.label)
        peers[i].lastSeen = Date()
        store.save("peers", peers)
        s.onMessage = { [weak self, weak s] m in if let self, let s { self.handle(m, s, id) } }
        s.onData = { [weak self, weak s] x, off, d in if let self, let s { self.transfers.data(x, off, d, s, peer: id) } }
        s.onClose = { [weak self, weak s] _ in
            guard let self, self.sessions[id] === s else { return }
            self.sessions[id] = nil; self.info[id] = nil
            if let k = self.peers.firstIndex(where: { $0.id == id }) {
                self.peers[k].lastSeen = Date()
                self.store.save("peers", self.peers)
                self.onEvent?(.disconnected(self.peers[k]))
            }
            self.failRequests(id)
            self.transfers.disconnected(id)
            self.changed()
        }
        s.send(hello())
        sendRelay(s)
        if isNew { onEvent?(.connected(peers[i])) }
        let n = transfers.connected(id)
        if n > 0 { onEvent?(.resumed(n)) }
        changed()
    }

    private func hello() -> Message {
        let v = try? FileManager.default.homeDirectoryForCurrentUser.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
        return ["t": "hello", "name": settings.deviceName, "platform": "macos", "port": Int(port),
                "hosts": Self.addresses() + extra, "screen": true,
                "free": v?.volumeAvailableCapacityForImportantUsage ?? 0, "total": Int64(v?.volumeTotalCapacity ?? 0)]
    }
    private var extra: [String] {
        settings.extraAddress.split(whereSeparator: { ", ".contains($0) }).map(String.init)
    }

    private func tick() {
        for s in sessions.values {
            if Date().timeIntervalSince(s.lastHeard) > 45 { s.close("Timed out") }
            // Fresh keys at least once a day, unless a transfer is running.
            else if Date().timeIntervalSince(s.openedAt) > 86400, !transfers.items.contains(where: { $0.state == .active }) { s.close("Rekey") }
            else { s.send(["t": "ping"]) }
        }
        if pairSecret != nil, Date() > pairExpires { pairSecret = nil }
        if pruneClips() { changed() }
    }

    private func handle(_ m: Message, _ s: Session, _ peer: String) {
        let t = m["t"] as? String ?? ""
        switch t {
        case "ping": s.send(["t": "pong"])
        case "hello":
            info[peer] = PeerInfo(free: int(m["free"]), total: int(m["total"]), via: s.transport.label, screen: m["screen"] as? Bool ?? false)
            if let i = peers.firstIndex(where: { $0.id == peer }) {
                peers[i].name = String((m["name"] as? String ?? peers[i].name).prefix(64))
                peers[i].platform = m["platform"] as? String ?? peers[i].platform
                store.save("peers", peers)
            }
            changed()
        case "unpair": forget(peer, tell: false)
        case "clip":
            guard settings.autoClipboard || m["manual"] as? Bool == true,
                  let text = m["text"] as? String, !text.isEmpty else { return }
            let c = Clip(text: text, html: m["html"] as? String, source: peers.first { $0.id == peer }?.name ?? "Phone")
            guard c.id != lastClip || m["manual"] as? Bool == true else { return }
            lastClip = c.id
            remember(c)
            onEvent?(.clip(c))
        case "res":
            guard let r = requests[Int(int(m["id"]))], r.peer == peer else { return }
            requests[Int(int(m["id"]))] = nil
            r.done(m["ok"] as? Bool == true ? .success(m) : .failure(TetherError.message(m["error"] as? String ?? "Request failed")))
        case _ where t.hasPrefix("fs."):
            let id = m["id"] ?? 0
            io.async { [self] in
                var reply: Message = ["t": "res", "id": id, "ok": true]
                do { reply.merge(try files.handle(m)) { a, _ in a } } catch {
                    reply["ok"] = false; reply["error"] = error.localizedDescription
                }
                queue.async { s.send(reply) }
            }
        case "screen.lock", "screen.wake":
            let id = m["id"] ?? 0
            let reply = { [queue] (r: Result<String?, Error>) in
                var out: Message = ["t": "res", "id": id, "ok": true]
                switch r {
                case .success(let note): out["note"] = note
                case .failure(let e): out["ok"] = false; out["error"] = e.localizedDescription
                }
                queue.async { s.send(out) }
            }
            guard settings.remoteScreen ?? true else {
                reply(.failure(TetherError.message("Turned off in Tether's settings on \(settings.deviceName)"))); return
            }
            onScreen(t == "screen.lock" ? .lock : .wake, reply)
        case _ where t.hasPrefix("xfer."): transfers.handle(m, s, peer: peer)
        default: break
        }
    }

    // MARK: Pairing

    /// Returns the link shown as a QR code. It works once, for five minutes.
    public func beginPairing() -> PairLink {
        queue.sync {
            cancelPair()
            pairSecret = .random(32)
            pairExpires = Date().addingTimeInterval(300)
            return PairLink(key: publicKey, secret: pairSecret!, hosts: Self.addresses() + extra, port: port, name: settings.deviceName)
        }
    }

    public func endPairing() { queue.async { self.cancelPair() } }

    private func cancelPair() {
        pairSecret = nil
        let s = pairSession; pairSession = nil; pairPSK = nil; pairConfirmed = false
        s?.onClose = nil
        s?.send(["t": "pair.reject"])
        if let s { queue.asyncAfter(deadline: .now() + 0.3) { s.close() } }
    }

    private func beginPairExchange(_ s: Session) {
        pendingSessions[ObjectIdentifier(s)] = nil
        pairSession = s
        pairConfirmed = false; pairPSK = nil
        s.onClose = { [weak self, weak s] _ in
            guard let self, self.pairSession === s else { return }
            self.pairSession = nil
            self.onEvent?(.pairFailed("The other device disconnected"))
        }
        s.onMessage = { [weak self, weak s] m in if let self, let s { self.pairMessage(m, s) } }
        if !s.isServer {
            s.send(["t": "pair.request", "name": settings.deviceName, "platform": "macos"])
            onEvent?(.pairRequest(name: "Mac", code: s.code))
        }
    }

    private func pairMessage(_ m: Message, _ s: Session) {
        guard pairSession === s else { return }
        switch m["t"] as? String {
        case "pair.request" where s.isServer:
            pairSecret = nil // used up
            pairName = String((m["name"] as? String ?? "Android").prefix(64))
            onEvent?(.pairRequest(name: pairName, code: s.code))
        case "pair.accept" where !s.isServer:
            guard let k = Data(base64Encoded: m["psk"] as? String ?? ""), k.count == 32 else { return }
            pairPSK = k; pairName = m["name"] as? String ?? "Mac"
            if pairConfirmed { finishPair(s) }
        case "pair.done" where s.isServer && pairConfirmed: finishPair(s)
        case "pair.reject":
            pairSession = nil; s.onClose = nil; s.close()
            onEvent?(.pairFailed("Pairing was cancelled on the other device"))
        default: break
        }
    }

    /// The person confirmed that both codes match.
    public func confirmPairing(_ ok: Bool) {
        queue.async { [self] in
            guard let s = pairSession else { return }
            guard ok else { cancelPair(); return }
            pairConfirmed = true
            if s.isServer {
                pairPSK = .random(32)
                s.send(["t": "pair.accept", "psk": pairPSK!.base64EncodedString(), "name": settings.deviceName])
            } else if pairPSK != nil { finishPair(s) }
        }
    }

    private func finishPair(_ s: Session) {
        guard let psk = pairPSK else { return }
        let p = Peer(key: s.remoteKey, psk: psk, name: pairName, platform: s.isServer ? "android" : "macos", lastSeen: Date())
        sessions[p.id]?.close()
        peers.removeAll { $0.key == p.key }
        peers.append(p)
        store.save("peers", peers)
        pairSession = nil; pairPSK = nil; pairSecret = nil
        s.onClose = nil
        if !s.isServer { s.send(["t": "pair.done"]) }
        queue.asyncAfter(deadline: .now() + 0.5) { s.close() }
        onEvent?(.pairDone(p))
        changed()
    }

    public func forget(_ peer: String) { queue.async { self.forget(peer, tell: true) } }

    private func forget(_ peer: String, tell: Bool) {
        if tell { sessions[peer]?.send(["t": "unpair"]) }
        let s = sessions[peer]
        peers.removeAll { $0.id == peer }
        store.save("peers", peers)
        transfers.forget(peer)
        if let s { queue.asyncAfter(deadline: .now() + 0.2) { s.close() } }
        changed()
    }

    // MARK: Clipboard

    /// Called when the Mac's clipboard changes. Text that just arrived from the phone is ignored, which prevents loops.
    public func localClip(_ text: String, html: String?, manual: Bool = false) {
        queue.async { [self] in
            guard !text.isEmpty, text.utf8.count <= 1 << 20 else { return }
            let c = Clip(text: text, html: (html?.utf8.count ?? 0) <= 1 << 20 ? html : nil, source: settings.deviceName)
            guard c.id != lastClip || manual else { return }
            lastClip = c.id
            remember(c)
            guard settings.autoClipboard || manual else { return }
            var m: Message = ["t": "clip", "text": text, "manual": manual]
            m["html"] = c.html
            for s in sessions.values { s.send(m) }
        }
    }

    public func removeClip(_ id: String?) {
        queue.async { [self] in
            clips.removeAll { id == nil || $0.id == id }
            store.save("clips", clips); changed()
        }
    }

    private func remember(_ c: Clip) {
        clips.removeAll { $0.id == c.id }
        clips.insert(c, at: 0)
        pruneClips()
        store.save("clips", clips); changed()
    }

    @discardableResult private func pruneClips() -> Bool {
        let n = clips.count
        let cutoff = Date().addingTimeInterval(-Double(settings.clipDays) * 86400)
        clips = Array(clips.prefix(settings.clipLimit)).filter { settings.clipDays == 0 || $0.date > cutoff }
        if clips.count != n { store.save("clips", clips) }
        return clips.count != n
    }

    // MARK: Files

    public func request(_ peer: String, _ m: Message) async throws -> Message {
        try await withCheckedThrowingContinuation { cont in
            queue.async { [self] in
                guard let s = sessions[peer] else { cont.resume(throwing: TetherError.message("Device is offline")); return }
                let id = nextRequest; nextRequest += 1
                requests[id] = (peer, { cont.resume(with: $0) })
                var m = m; m["id"] = id
                s.send(m)
                queue.asyncAfter(deadline: .now() + 60) { [self] in
                    requests.removeValue(forKey: id)?.done(.failure(TetherError.message("The device did not answer")))
                }
            }
        }
    }

    /// Locks the other device or turns its screen on. Returns an extra remark from it, if any.
    @discardableResult public func screen(_ a: ScreenAction, on peer: String) async throws -> String? {
        guard let i = snapshot().online[peer] else { throw TetherError.message("Device is offline") }
        guard i.screen else { throw TetherError.message("Update Tether on the other device to version 1.3 or later") }
        return try await request(peer, ["t": "screen.\(a.rawValue)"])["note"] as? String
    }

    private func failRequests(_ peer: String) {
        for (id, r) in requests where r.peer == peer {
            requests[id] = nil
            r.done(.failure(TetherError.message("Device went offline")))
        }
    }

    public func send(_ urls: [URL], to peer: String, root: String? = nil, path: String? = nil, policy: ConflictPolicy = .ask) {
        transfers.send(urls, to: peer, root: root, path: path, policy: policy)
    }
    public func pull(_ root: String, _ path: String, name: String, size: Int64, from peer: String, id: UUID = UUID()) {
        queue.async { self.transfers.pull(root, path, name: name, size: size, from: peer, id: id) }
    }
    public func cancel(_ id: UUID) { queue.async { self.transfers.cancel(id) } }
    public func retry(_ id: UUID) { queue.async { self.transfers.retry(id) } }
    public func resolve(_ id: UUID, _ p: ConflictPolicy) { queue.async { self.transfers.resolve(id, p) } }
    public func clearFinished() { queue.async { self.transfers.clearFinished() } }

    public func update(_ s: Settings) {
        queue.async { [self] in
            let old = settings
            settings = s
            store.save("settings", s)
            pruneClips()
            if old.deviceName != s.deviceName || old.extraAddress != s.extraAddress { for x in sessions.values { x.send(hello()) } }
            if !s.autoConnect { for x in sessions.values { x.close() } }
            changed()
        }
    }

    public func disconnectAll() { queue.async { for s in self.sessions.values { s.close() } } }

    // MARK: Host

    func session(_ peer: String) -> Session? { sessions[peer] }
    func changed() { onEvent?(.changed) }
    func transferFinished(_ t: Transfer) { onEvent?(.transferFinished(t)) }

    public func snapshot() -> Snapshot {
        queue.sync {
            var s = Snapshot()
            s.peers = peers; s.online = info; s.transfers = transfers.items
            s.clips = clips; s.folders = files.folders; s.settings = settings
            s.relay = relay; s.relayProblem = relayProblem
            return s
        }
    }

    public static func addresses() -> [String] {
        var out: [String] = [], list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        for p in sequence(first: list, next: { $0?.pointee.ifa_next }) {
            guard let a = p?.pointee, let sa = a.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  a.ifa_flags & UInt32(IFF_UP) != 0, a.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            let ip = String(cString: host)
            if !ip.hasPrefix("169.254."), !out.contains(ip) {
                // Physical interfaces first, VPNs after.
                if String(cString: a.ifa_name).hasPrefix("en") { out.insert(ip, at: 0) } else { out.append(ip) }
            }
        }
        return out
    }
}
