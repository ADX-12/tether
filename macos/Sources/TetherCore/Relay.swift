import Foundation

/// Where the relay lives and how to sign in to it. The Mac shares this with paired phones over the encrypted channel.
public struct RelayConfig: Codable, Equatable {
    public var apiKey: String
    public var database: String
    public var uid: String
    public var refreshToken: String
    public var maxMB = 100
    /// Overrides Google's sign-in hosts. Only the automated checks set it.
    public var authBase: String?

    var message: Message {
        var m: Message = ["apiKey": apiKey, "db": database, "uid": uid, "refresh": refreshToken, "maxMB": maxMB]
        m["auth"] = authBase
        return m
    }

    /// Security rules that let only this account in. Shown in Settings so they can be pasted into the Firebase console.
    public var rules: String {
        """
        {
          "rules": {
            ".read": false,
            ".write": false,
            "relay": {
              "\(uid)": {
                ".read": "auth != null && auth.uid === '\(uid)'",
                ".write": "auth != null && auth.uid === '\(uid)'"
              }
            }
          }
        }
        """
    }
}

/// Minimal Firebase REST client: sign-in, token refresh, database writes and streaming. Confined to `queue`.
public final class RelayClient {
    public let config: RelayConfig
    let queue: DispatchQueue
    private let session: URLSession
    private var token: String?
    private var expires = Date.distantPast
    private var waiting: [(Result<String, Error>) -> Void] = []

    init(_ config: RelayConfig, queue: DispatchQueue) {
        self.config = config; self.queue = queue
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 30
        c.httpMaximumConnectionsPerHost = 8
        session = URLSession(configuration: c)
    }

    /// Exchanges an email and password for a refresh token. The password is not kept.
    public static func signIn(apiKey: String, database: String, email: String, password: String, authBase: String? = nil) async throws -> RelayConfig {
        guard let db = URL(string: database), db.host != nil, db.scheme == "https" || authBase != nil else {
            throw TetherError.message("The database address must start with https://")
        }
        let base = authBase.map { $0 + "/identity" } ?? "https://identitytoolkit.googleapis.com"
        var c = URLComponents(string: base + "/v1/accounts:signInWithPassword")!
        c.queryItems = [.init(name: "key", value: apiKey)]
        var r = URLRequest(url: c.url!)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: ["email": email, "password": password, "returnSecureToken": true])
        let (d, _) = try await URLSession(configuration: .ephemeral).data(for: r)
        let j = (try? JSONSerialization.jsonObject(with: d)) as? Message ?? [:]
        guard let uid = j["localId"] as? String, let refresh = j["refreshToken"] as? String else {
            let code = (j["error"] as? Message)?["message"] as? String ?? "no answer"
            throw TetherError.message(["INVALID_LOGIN_CREDENTIALS": "Wrong email or password", "INVALID_PASSWORD": "Wrong email or password", "EMAIL_NOT_FOUND": "Wrong email or password",
                                       "OPERATION_NOT_ALLOWED": "Turn on Email/Password sign-in in the Firebase console first"][code] ?? "Firebase refused the sign-in: \(code)")
        }
        return RelayConfig(apiKey: apiKey, database: database, uid: uid, refreshToken: refresh, authBase: authBase)
    }

    /// Reads and writes a scratch value, so setup mistakes show up in Settings and not later.
    public static func test(_ config: RelayConfig) async throws {
        let q = DispatchQueue(label: "tether.relay.test")
        let c = RelayClient(config, queue: q)
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            q.async {
                c.write("PUT", "test", ["at": 1]) { r in
                    if case .success = r { c.write("DELETE", "test", nil) { _ in } }
                    k.resume(with: r)
                }
            }
        }
    }

    func withToken(_ f: @escaping (Result<String, Error>) -> Void) {
        if let token, expires > Date() { f(.success(token)); return }
        waiting.append(f)
        guard waiting.count == 1 else { return }
        let base = config.authBase.map { $0 + "/token" } ?? "https://securetoken.googleapis.com"
        var c = URLComponents(string: base + "/v1/token")!
        c.queryItems = [.init(name: "key", value: config.apiKey)]
        var r = URLRequest(url: c.url!)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try? JSONSerialization.data(withJSONObject: ["grant_type": "refresh_token", "refresh_token": config.refreshToken])
        session.dataTask(with: r) { [self] d, _, e in
            queue.async { [self] in
                let j = d.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? Message
                let result: Result<String, Error>
                if let t = j?["id_token"] as? String {
                    token = t; expires = Date().addingTimeInterval((Double(j?["expires_in"] as? String ?? "") ?? 3600) - 300)
                    result = .success(t)
                } else {
                    result = .failure(e ?? TetherError.message("Firebase sign-in expired. Sign in to the relay again"))
                }
                let w = waiting; waiting = []
                w.forEach { $0(result) }
            }
        }.resume()
    }

    func forgetToken() { token = nil }

    /// `path` is relative to this account's private branch.
    func url(_ path: String, token: String, silent: Bool = false) -> URL {
        var c = URLComponents(string: config.database)!
        let root = c.path.hasSuffix("/") ? String(c.path.dropLast()) : c.path
        c.path = "\(root)/relay/\(config.uid)/\(path).json"
        // Firebase accepts ID tokens only as this query parameter. The connection itself is HTTPS.
        c.queryItems = (c.queryItems ?? []) + [.init(name: "auth", value: token)] + (silent ? [.init(name: "print", value: "silent")] : [])
        return c.url!
    }

    func write(_ method: String, _ path: String, _ body: Any?, _ done: @escaping (Result<Void, Error>) -> Void) {
        withToken { [self] t in
            guard case .success(let token) = t else { if case .failure(let e) = t { done(.failure(e)) }; return }
            var r = URLRequest(url: url(path, token: token, silent: true))
            r.httpMethod = method
            r.httpBody = body.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: .fragmentsAllowed) }
            session.dataTask(with: r) { [self] _, resp, e in
                queue.async { [self] in
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    if (200..<300).contains(code) { done(.success(())); return }
                    if code == 401 { forgetToken() }
                    done(.failure(e ?? TetherError.message(code == 401 ? "The database refused access. Check that the security rules are published" : "The database answered with error \(code)")))
                }
            }.resume()
        }
    }
}

/// Follows one database location with server-sent events, reconnecting as needed.
final class EventStream: NSObject, URLSessionDataDelegate {
    enum Event { case put(String, Any?), patch(String, Message) }
    private let client: RelayClient
    private let path: String
    private let onEvent: (Event) -> Void
    private var session: URLSession!
    private var task: URLSessionDataTask?
    private var buffer = Data()
    private var stopped = false
    private var delay = 1.0
    /// True until the first event of each connection, which describes what is already there.
    private(set) var fresh = true
    var onState: ((Error?) -> Void)?

    init(_ client: RelayClient, _ path: String, _ onEvent: @escaping (Event) -> Void) {
        self.client = client; self.path = path; self.onEvent = onEvent
        super.init()
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 75 // Firebase sends keep-alive every 30 s
        c.timeoutIntervalForResource = .infinity
        let q = OperationQueue(); q.underlyingQueue = client.queue; q.maxConcurrentOperationCount = 1
        session = URLSession(configuration: c, delegate: self, delegateQueue: q)
        connect()
    }

    private func connect() {
        guard !stopped else { return }
        client.withToken { [weak self] t in
            guard let self, !self.stopped else { return }
            switch t {
            case .failure(let e): self.onState?(e); self.again()
            case .success(let token):
                self.buffer = Data(); self.fresh = true
                var r = URLRequest(url: self.client.url(self.path, token: token))
                r.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                self.task = self.session.dataTask(with: r)
                self.task?.resume()
            }
        }
    }

    private func again() {
        guard !stopped else { return }
        client.queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.connect() }
        delay = min(delay * 2, 60)
    }

    func stop() { stopped = true; session.invalidateAndCancel() }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive r: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let code = (r as? HTTPURLResponse)?.statusCode ?? 0
        if code == 200 { delay = 1; onState?(nil); completionHandler(.allow); return }
        if code == 401 { client.forgetToken() }
        onState?(TetherError.message(code == 401 ? "The database refused access. Check that the security rules are published" : "The database answered with error \(code)"))
        completionHandler(.cancel)
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive d: Data) {
        guard dataTask === task else { return }
        let from = max(buffer.startIndex, buffer.endIndex - 1)
        buffer.append(d)
        var search = from, start = buffer.startIndex
        while !stopped, let r = buffer.range(of: Data("\n\n".utf8), in: search..<buffer.endIndex) {
            let block = buffer[start..<r.lowerBound]
            start = r.upperBound; search = start
            handle(block)
        }
        buffer = Data(buffer[start...])
    }

    private func handle(_ block: Data) {
        var name = "", data = Data()
        for line in block.split(separator: 0x0a) {
            if line.starts(with: Data("event: ".utf8)) { name = String(decoding: line.dropFirst(7), as: UTF8.self) }
            if line.starts(with: Data("data: ".utf8)) { data = Data(line.dropFirst(6)) }
        }
        switch name {
        case "put", "patch":
            guard let j = try? JSONSerialization.jsonObject(with: data) as? Message, let p = j["path"] as? String else { return }
            let v = j["data"] is NSNull ? nil : j["data"]
            if name == "put" { onEvent(.put(p, v)) } else { onEvent(.patch(p, v as? Message ?? [:])) }
            fresh = false
        case "auth_revoked", "cancel":
            client.forgetToken()
            task?.cancel()
        default: break // keep-alive
        }
    }

    func urlSession(_ s: URLSession, task t: URLSessionTask, didCompleteWithError e: Error?) {
        guard t === task, !stopped else { return }
        if let e, (e as NSError).code != NSURLErrorCancelled { onState?(e) }
        again()
    }
}

/// Carries frames through two one-way mailboxes. Everything stored is already encrypted by the session above.
final class RelayTransport: Transport {
    var onFrame: ((Data) -> Void)?
    var onClose: ((String?) -> Void)?
    let label = "Relay"
    static let batch = 256 * 1024, parallel = 4
    /// Firebase allows 64 MB of writes a minute. Staying below it avoids errors halfway through a file.
    static let rate = 900_000.0, burst = 4_000_000.0
    private var budget = burst, budgetAt = Date(), paused = false

    private let client: RelayClient
    private let base: String, inbox: String, outbox: String
    private var stream: EventStream?
    private var out = Data()
    private var inflight = 0
    private var nextOut = 0, nextIn = 0
    private var early: [Int: String] = [:]
    private var used: [String] = []
    private var deleteScheduled = false
    private var closed = false

    /// The Mac reads "up" and writes "down"; the phone does the opposite.
    init(_ client: RelayClient, tag: String, call: String, isMac: Bool) {
        self.client = client
        base = "s/\(tag)/\(call)"
        inbox = base + (isMac ? "/up" : "/down"); outbox = base + (isMac ? "/down" : "/up")
    }

    func start(on queue: DispatchQueue) {
        stream = EventStream(client, inbox) { [weak self] e in self?.receive(e) }
    }

    private static func key(_ n: Int) -> String { String(format: "%010d", n) }

    private func receive(_ e: EventStream.Event) {
        guard !closed else { return }
        switch e {
        case .put("/", nil): if stream?.fresh == false { finish("The other device left", tidy: false) } // it deleted the mailbox
        case .put("/", let v): for (k, x) in v as? Message ?? [:] { store(k, x) }
        case .put(let p, let v): store(String(p.dropFirst()), v)
        case .patch(_, let m): for (k, x) in m { store(k, x) }
        }
        while let s = early.removeValue(forKey: nextIn) {
            used.append(Self.key(nextIn)); nextIn += 1
            guard let d = Data(base64Encoded: s) else { finish("Bad relay data"); return }
            var i = 0
            while i + 4 <= d.count {
                let n = d[i..<(i + 4)].reduce(0) { $0 << 8 | Int($1) }
                guard n > 0, n <= 65535, i + 4 + n <= d.count else { finish("Bad relay data"); return }
                onFrame?(d.subdata(in: (i + 4)..<(i + 4 + n)))
                if closed { return }
                i += 4 + n
            }
        }
        scheduleDelete()
    }

    private func store(_ key: String, _ v: Any?) {
        if let n = Int(key), n >= nextIn, let s = v as? String { early[n] = s }
    }

    private func scheduleDelete() {
        guard !used.isEmpty, !deleteScheduled else { return }
        deleteScheduled = true
        client.queue.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            self.deleteScheduled = false
            guard !self.closed, !self.used.isEmpty else { return }
            let gone = Dictionary(uniqueKeysWithValues: self.used.map { ($0, NSNull()) })
            self.used = []
            self.client.write("PATCH", self.inbox, gone) { _ in }
        }
    }

    func send(_ frame: Data) {
        guard !closed else { return }
        withUnsafeBytes(of: UInt32(frame.count).bigEndian) { out.append(contentsOf: $0) }
        out.append(frame)
        // Waiting for the end of this turn lets frames sent together share one request.
        client.queue.async { [weak self] in self?.flush() }
    }

    private func flush() {
        while inflight < Self.parallel, !out.isEmpty {
            let now = Date()
            budget = min(Self.burst, budget + now.timeIntervalSince(budgetAt) * Self.rate); budgetAt = now
            if budget <= 0, !closed {
                guard !paused else { return }
                paused = true
                client.queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.paused = false; self?.flush() }
                return
            }
            var n = 0
            while n < out.count {
                let size = 4 + out[(out.startIndex + n)..<(out.startIndex + n + 4)].reduce(0) { $0 << 8 | Int($1) }
                if n > 0, n + size > Self.batch { break }
                n += size
            }
            let body = Data(out.prefix(n)).base64EncodedString()
            out = Data(out.dropFirst(n))
            inflight += 1
            budget -= Double(body.utf8.count)
            put(Self.key(nextOut), body, tries: 0)
            nextOut += 1
        }
    }

    private func put(_ key: String, _ body: String, tries: Int) {
        client.write("PUT", "\(outbox)/\(key)", body) { [self] r in
            switch r {
            case .success: inflight -= 1; flush()
            case .failure(let e):
                if tries >= 4 || closed { inflight -= 1; finish(e.localizedDescription); return }
                client.queue.asyncAfter(deadline: .now() + pow(2, Double(tries)) * 0.5) { self.put(key, body, tries: tries + 1) }
            }
        }
    }

    func close() { finish(nil) }

    private func finish(_ reason: String?, tidy: Bool = true) {
        guard !closed else { return }
        flush()
        closed = true
        stream?.stop()
        // Leaves time for a last message to be read before the mailbox disappears.
        if tidy { client.queue.asyncAfter(deadline: .now() + 2.5) { [client, base] in client.write("DELETE", base, nil) { _ in } } }
        onClose?(reason)
        onClose = nil; onFrame = nil
    }
}

/// On the Mac: waits for phones to call through the relay.
final class RelayListener {
    private var stream: EventStream?
    private let client: RelayClient
    private let started = Date()
    private var seen: Set<String> = []

    init(_ client: RelayClient, tag: String, onState: @escaping (Error?) -> Void, onCall: @escaping (Transport) -> Void) {
        self.client = client
        // Leftovers from a crash are useless: their keys are gone.
        client.write("DELETE", "calls/\(tag)", nil) { [weak self] r in
            guard let self else { return }
            if case .failure(let e) = r { onState(e) }
            client.write("DELETE", "s/\(tag)", nil) { _ in }
            let answer = { [weak self] (id: String) in
                guard let self, id.count == 32, id.allSatisfy(\.isHexDigit), self.seen.insert(id).inserted else { return }
                client.write("DELETE", "calls/\(tag)/\(id)", nil) { _ in }
                onCall(RelayTransport(client, tag: tag, call: id, isMac: true))
            }
            self.stream = EventStream(client, "calls/\(tag)") { e in
                switch e {
                case .put("/", let v): (v as? Message)?.keys.forEach(answer)
                case .put(let p, .some): answer(String(p.dropFirst()))
                case .patch(_, let m): m.keys.forEach(answer)
                default: break
                }
            }
            self.stream?.onState = onState
        }
    }

    func stop() { stream?.stop(); stream = nil }
}
