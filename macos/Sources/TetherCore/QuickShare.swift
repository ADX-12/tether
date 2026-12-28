import CommonCrypto
import CryptoKit
import Foundation
import Network

// Receives from Android's built-in Quick Share over the local network. Google publishes the message formats
// (github.com/google/nearby, github.com/google/ukey2) but no specification of the whole exchange; the order of
// messages follows the notes of the NearDrop project. See docs/PROTOCOL.md.

// MARK: Protocol buffers

/// Just enough of the wire format for the few messages used here.
struct Proto {
    private(set) var bytes = Data()
    private var ints: [Int: [UInt64]] = [:]
    private var blobs: [Int: [Data]] = [:]

    init() {}
    init?(_ d: Data?) {
        guard let d else { return nil }
        let b = [UInt8](d); var i = 0
        func varint() -> UInt64? {
            var v: UInt64 = 0, shift: UInt64 = 0
            while i < b.count, shift < 64 { let x = b[i]; i += 1; v |= UInt64(x & 0x7f) << shift; if x < 0x80 { return v }; shift += 7 }
            return nil
        }
        while i < b.count {
            guard let key = varint(), key >> 3 > 0, key >> 3 < 1 << 29 else { return nil }
            let f = Int(key >> 3)
            switch key & 7 {
            case 0: guard let v = varint() else { return nil }; ints[f, default: []].append(v)
            case 1: guard b.count - i >= 8 else { return nil }; i += 8
            case 2:
                guard let n = varint(), n <= UInt64(b.count - i) else { return nil }
                blobs[f, default: []].append(Data(b[i..<i + Int(n)])); i += Int(n)
            case 5: guard b.count - i >= 4 else { return nil }; i += 4
            default: return nil
            }
        }
        bytes = d
    }

    func int(_ f: Int) -> Int64 { Int64(bitPattern: ints[f]?.last ?? 0) }
    func data(_ f: Int) -> Data? { blobs[f]?.last }
    func all(_ f: Int) -> [Data] { blobs[f] ?? [] }
    func text(_ f: Int) -> String { data(f).map { String(decoding: $0, as: UTF8.self) } ?? "" }
    func sub(_ f: Int) -> Proto? { Proto(data(f)) }

    private mutating func varint(_ v: UInt64) {
        var v = v
        while v >= 0x80 { bytes.append(UInt8(v & 0x7f) | 0x80); v >>= 7 }
        bytes.append(UInt8(v))
    }
    func with(_ f: Int, _ v: Int64) -> Proto { var p = self; p.varint(UInt64(f) << 3); p.varint(UInt64(bitPattern: v)); return p }
    func with(_ f: Int, _ d: Data) -> Proto { var p = self; p.varint(UInt64(f) << 3 | 2); p.varint(UInt64(d.count)); p.bytes.append(d); return p }
    func with(_ f: Int, _ m: Proto) -> Proto { with(f, m.bytes) }
}

// MARK: Encryption

/// UKEY2 in the server role, then the "device to device" encryption that follows it.
struct QuickShareCrypto {
    static let nextProtocol = "AES_256_CBC-HMAC_SHA256"
    let pin: String
    private let sendKey, sendMac, receiveKey, receiveMac: SymmetricKey
    private var sent: Int64 = 0, received: Int64 = 0

    static func publicKey(_ k: P256.KeyAgreement.PublicKey) -> Data {
        // Coordinates are signed big-endian numbers, so a set top bit needs a zero in front.
        func number(_ d: Data) -> Data { d.first! >= 0x80 ? Data([0]) + d : Data(d) }
        let raw = k.rawRepresentation
        return Proto().with(1, 1).with(2, Proto().with(1, number(raw.prefix(32))).with(2, number(raw.suffix(32)))).bytes
    }

    static func parseKey(_ d: Data?) throws -> P256.KeyAgreement.PublicKey {
        guard let m = Proto(d), m.int(1) == 1, let p = m.sub(2), let x = p.data(1), let y = p.data(2) else { throw TetherError.message("Bad key") }
        func fixed(_ d: Data) throws -> Data {
            let t = Data(d.drop { $0 == 0 })
            guard t.count <= 32 else { throw TetherError.message("Bad key") }
            return Data(count: 32 - t.count) + t
        }
        return try .init(rawRepresentation: fixed(x) + fixed(y)) // Refuses points that are not on the curve.
    }

    init(mine: P256.KeyAgreement.PrivateKey, theirs: P256.KeyAgreement.PublicKey, clientInit: Data, serverInit: Data) throws {
        let secret = SymmetricKey(data: SHA256.hash(data: try mine.sharedSecretFromKeyAgreement(with: theirs).withUnsafeBytes { Data($0) }))
        func derive(_ k: SymmetricKey, _ salt: Data, _ info: Data) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: k, salt: salt, info: info, outputByteCount: 32)
        }
        func hash(_ s: String) -> Data { Data(SHA256.hash(data: Data(s.utf8))) }
        let info = clientInit + serverInit
        let auth = derive(secret, Data("UKEY2 v1 auth".utf8), info), next = derive(secret, Data("UKEY2 v1 next".utf8), info)
        let client = derive(next, hash("D2D"), Data("client".utf8)), server = derive(next, hash("D2D"), Data("server".utf8))
        let salt = hash("SecureMessage"), enc = Data("ENC:2".utf8), sig = Data("SIG:1".utf8)
        receiveKey = derive(client, salt, enc); receiveMac = derive(client, salt, sig)
        sendKey = derive(server, salt, enc); sendMac = derive(server, salt, sig)
        var h = 0, m = 1
        for b in auth.withUnsafeBytes({ Array($0) }) { h = (h + Int(Int8(bitPattern: b)) * m) % 9973; m = m * 31 % 9973 }
        pin = String(format: "%04d", abs(h))
    }

    mutating func seal(_ frame: Data) throws -> Data {
        sent += 1
        let iv = Data.random(16)
        let body = try Self.aes(kCCEncrypt, sendKey, iv, Proto().with(1, frame).with(2, sent).bytes)
        let header = Proto().with(1, 1).with(2, 2).with(5, iv).with(6, Proto().with(1, 13).with(2, 1))
        let hb = Proto().with(1, header).with(2, body).bytes
        return Proto().with(1, hb).with(2, Data(HMAC<SHA256>.authenticationCode(for: hb, using: sendMac))).bytes
    }

    mutating func open(_ d: Data) throws -> Data {
        guard let m = Proto(d), let hb = m.data(1), let sig = m.data(2),
              HMAC<SHA256>.isValidAuthenticationCode(sig, authenticating: hb, using: receiveMac),
              let p = Proto(hb), let h = p.sub(1), h.int(1) == 1, h.int(2) == 2, let iv = h.data(5), iv.count == 16, let body = p.data(2),
              let msg = Proto(try Self.aes(kCCDecrypt, receiveKey, iv, body)), let frame = msg.data(1) else { throw TetherError.message("Could not verify the data") }
        received += 1
        guard msg.int(2) == received else { throw TetherError.message("Data arrived out of order") }
        return frame
    }

    private static func aes(_ op: Int, _ key: SymmetricKey, _ iv: Data, _ input: Data) throws -> Data {
        var out = Data(count: input.count + 16), n = 0
        let room = out.count
        let st = out.withUnsafeMutableBytes { o in input.withUnsafeBytes { i in iv.withUnsafeBytes { v in key.withUnsafeBytes { k in
            CCCrypt(CCOperation(op), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding), k.baseAddress, k.count, v.baseAddress,
                    i.baseAddress, i.count, o.baseAddress, room, &n)
        } } } }
        guard st == kCCSuccess else { throw TetherError.message("Could not decrypt") }
        return Data(out.prefix(n))
    }
}

// MARK: Receiver

/// One incoming share, from the question to the result.
public struct QuickShareItem: Identifiable, Equatable {
    public enum State: Equatable { case asking, receiving, done, failed(String), withdrawn }
    public let id: UUID
    public let sender: String
    /// Also shown on the phone, so both people can check they are connected to each other.
    public let pin: String
    public let files: [String]
    public let texts: Int, links: Int
    public let total: Int64
    public var received: Int64 = 0
    public var state = State.asking
    public var saved: [URL] = []

    public init(id: UUID = UUID(), sender: String, pin: String, files: [String], texts: Int, links: Int, total: Int64) {
        self.id = id; self.sender = sender; self.pin = pin; self.files = files; self.texts = texts; self.links = links; self.total = total
    }
}

public final class QuickShareReceiver {
    public var onChange: ((QuickShareItem) -> Void)?
    public var onText: ((_ text: String, _ isLink: Bool) -> Void)?
    public var onProblem: ((String?) -> Void)?
    /// Opens the folder to save in, and returns a function that ends the access.
    public var folder: () throws -> (URL, () -> Void) = {
        (try FileManager.default.url(for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: true), {})
    }
    public private(set) var port: UInt16 = 0

    let queue = DispatchQueue(label: "tether.quickshare")
    private var listener: NWListener?
    private var links: [UUID: QuickShareLink] = [:]
    private var name: String?

    public init() {}

    /// Makes this Mac appear in Quick Share under `name`. nil hides it and ends anything in progress.
    public func advertise(as name: String?) { queue.async { [self] in
        guard name != self.name else { return }
        self.name = name
        listener?.cancel(); listener = nil
        if name == nil { links.values.forEach { $0.close(.failed("Quick Share was turned off")) }; onProblem?(nil) } else { listen() }
    } }

    public func answer(_ id: UUID, accept: Bool) { queue.async { [self] in links[id]?.answer(accept) } }
    public func cancel(_ id: UUID) { queue.async { [self] in links[id]?.cancel() } }

    static func base64(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private func listen() {
        guard let name, let l = try? NWListener(using: .tcp, on: .any) else { retry("Quick Share could not start"); return }
        let id = Data((0..<4).map { _ in "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789".utf8.randomElement()! })
        var label = name
        while label.utf8.count > 120 { label.removeLast() }
        // Version 0, visible to everyone, a laptop.
        let info = Data([3 << 1]) + Data.random(16) + Data([UInt8(label.utf8.count)]) + Data(label.utf8)
        l.service = .init(name: Self.base64(Data([0x23]) + id + Data([0xFC, 0x9F, 0x5E, 0, 0])), type: "_FC9F5ED42C8A._tcp",
                          txtRecord: NWTXTRecord(["n": Self.base64(info)]))
        l.newConnectionHandler = { [weak self] c in
            guard let self, self.links.count < 4 else { c.cancel(); return }
            let link = QuickShareLink(c, self)
            self.links[link.id] = link
            link.start()
        }
        l.stateUpdateHandler = { [weak self, weak l] s in
            guard let self, let l, l === self.listener else { return }
            switch s {
            case .ready: self.port = l.port?.rawValue ?? 0; self.onProblem?(nil)
            case .failed(let e): l.cancel(); self.listener = nil; self.retry("Quick Share stopped: \(e.localizedDescription)")
            default: break
            }
        }
        listener = l
        l.start(queue: queue)
    }

    private func retry(_ problem: String) {
        onProblem?(problem)
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in if let self, self.name != nil, self.listener == nil { self.listen() } }
    }

    func ended(_ l: QuickShareLink) { links[l.id] = nil }
}

/// One phone's connection. Everything runs on the receiver's queue.
final class QuickShareLink {
    private enum Step { case request, clientInit, clientFinish, response, pairedKey, pairedResult, introduction, answer, payloads, closed }
    private struct Incoming { let name: String; let size: Int64; var got: Int64 = 0; var handle: FileHandle?; var temp: URL? }

    let id = UUID()
    private let c: NWConnection
    private unowned let owner: QuickShareReceiver
    private var step = Step.request
    private var sender = "Android device"
    private var clientInit = Data(), serverInit = Data(), commitment = Data()
    private let key = P256.KeyAgreement.PrivateKey()
    private var crypto: QuickShareCrypto?
    private var item: QuickShareItem?
    private var files: [Int64: Incoming] = [:], order: [Int64] = []
    private var texts: [Int64: Bool] = [:] // payload to "is a link"
    private var buffers: [Int64: Data] = [:]
    private var folder: (URL, () -> Void)?
    private var timer: DispatchSourceTimer?
    private var outcome: QuickShareItem.State? // Set once the goodbye is on its way.
    private var heard = Date(), pinged = Date(), began = Date(), lastReport = Date.distantPast

    init(_ c: NWConnection, _ owner: QuickShareReceiver) { self.c = c; self.owner = owner }

    func start() {
        c.stateUpdateHandler = { [weak self] s in if case .failed = s { self?.lost() } }
        c.start(queue: owner.queue)
        let t = DispatchSource.makeTimerSource(queue: owner.queue)
        t.schedule(deadline: .now() + 2, repeating: 2)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume(); timer = t
        read()
    }

    private func tick() {
        let now = Date()
        if outcome != nil { if now.timeIntervalSince(heard) > 10 { lost() }; return }
        switch step {
        case .answer:
            if now.timeIntervalSince(began) > 60 { reply(5); bye(.failed("No answer")); return }
        case .payloads: break
        default: if now.timeIntervalSince(began) > 20 { lost(); return }
        }
        if now.timeIntervalSince(heard) > 40 { lost(); return }
        if crypto != nil, now.timeIntervalSince(pinged) >= 10 { pinged = now; keepAlive(ack: false) }
    }

    private func lost() { close(step == .answer ? .withdrawn : .failed("The connection was lost")) }

    /// Ends the connection and cleans up. Safe to call twice.
    func close(_ result: QuickShareItem.State) {
        guard step != .closed else { return }
        step = .closed
        timer?.cancel(); c.cancel()
        for f in files.values { try? f.handle?.close(); if let t = f.temp { try? FileManager.default.removeItem(at: t) } }
        files = [:]; buffers = [:]
        folder?.1(); folder = nil
        if item != nil { item!.state = outcome ?? result; report() }
        owner.ended(self)
    }

    private func report() { if let item { lastReport = Date(); owner.onChange?(item) } }

    // MARK: Frames

    private func read() {
        c.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] d, _, _, _ in
            guard let self, self.step != .closed else { return }
            guard let d, d.count == 4 else { self.lost(); return }
            let n = d.reduce(0) { $0 << 8 | Int($1) }
            guard n > 0, n <= (self.crypto == nil ? 1 << 18 : 5 << 20) else { self.close(.failed("Unexpected data")); return }
            self.c.receive(minimumIncompleteLength: n, maximumLength: n) { [weak self] d, _, _, _ in
                guard let self, self.step != .closed else { return }
                guard let d, d.count == n else { self.lost(); return }
                self.heard = Date()
                do { try self.handle(d) } catch { self.close(.failed(error.localizedDescription)) }
                if self.step != .closed { self.read() }
            }
        }
    }

    private func write(_ d: Data, last: Bool = false, _ result: QuickShareItem.State = .done) {
        var n = UInt32(d.count).bigEndian
        c.send(content: Data(bytes: &n, count: 4) + d, completion: .contentProcessed { [weak self] _ in if last { self?.close(result) } })
    }

    private func secure(_ type: Int64, _ field: Int, _ m: Proto, last: Bool = false, _ result: QuickShareItem.State = .done) {
        guard let d = try? crypto?.seal(Proto().with(1, 1).with(2, Proto().with(1, type).with(field, m)).bytes) else { return }
        write(d, last: last, result)
    }

    private func keepAlive(ack: Bool) { secure(5, 6, Proto().with(1, ack ? 1 : 0)) }

    /// Sharing messages travel as a small payload, closed by an empty last chunk.
    private func share(_ type: Int64, _ field: Int? = nil, _ m: Proto = Proto()) {
        var v = Proto().with(1, type)
        if let field { v = v.with(field, m) }
        let body = Proto().with(1, 1).with(2, v).bytes
        let header = Proto().with(1, Int64.random(in: 1...Int64.max)).with(2, 1).with(3, Int64(body.count))
        for chunk in [Proto().with(1, 0).with(2, 0).with(3, body), Proto().with(1, 1).with(2, Int64(body.count))] {
            secure(3, 4, Proto().with(1, 1).with(2, header).with(3, chunk))
        }
    }

    private func reply(_ status: Int64) { share(2, 3, Proto().with(1, status)) }
    private func bye(_ result: QuickShareItem.State) {
        guard outcome == nil else { return }
        outcome = result; secure(6, 7, Proto(), last: true, result)
    }

    // MARK: Conversation

    private func handle(_ d: Data) throws {
        guard outcome == nil else { return }
        let bad = TetherError.message("Unexpected message")
        switch step {
        case .request:
            guard let v = Proto(d)?.sub(2), v.int(1) == 1, let r = v.sub(2) else { throw bad }
            if let e = r.data(6), e.count > 18, e[e.startIndex] & 0x10 == 0 {
                let n = Int(e[e.startIndex + 17])
                if n > 0, e.count >= 18 + n { sender = Self.clean(String(decoding: e.dropFirst(18).prefix(n), as: UTF8.self), 60) ?? sender }
            }
            step = .clientInit
        case .clientInit:
            guard let m = Proto(d), m.int(1) == 2, let i = m.sub(2), i.int(1) == 1, i.data(2)?.count == 32,
                  let choice = i.all(3).compactMap({ Proto($0) }).first(where: { $0.int(1) == 100 }), let hash = choice.data(2),
                  i.text(4) == QuickShareCrypto.nextProtocol else { throw bad }
            clientInit = d; commitment = hash
            let s = Proto().with(1, 1).with(2, Data.random(32)).with(3, 100).with(4, QuickShareCrypto.publicKey(key.publicKey))
            serverInit = Proto().with(1, 3).with(2, s).bytes
            write(serverInit)
            step = .clientFinish
        case .clientFinish:
            // The phone committed to this message before it saw our key, which stops someone in the middle steering the code.
            guard Data(SHA512.hash(data: d)) == commitment, let m = Proto(d), m.int(1) == 4 else { throw bad }
            crypto = try QuickShareCrypto(mine: key, theirs: QuickShareCrypto.parseKey(m.sub(2)?.data(1)), clientInit: clientInit, serverInit: serverInit)
            step = .response
        case .response:
            guard let v = Proto(d)?.sub(2) else { throw bad }
            if v.int(1) == 5 { return }
            guard v.int(1) == 2, v.sub(3)?.int(3) == 1 else { throw bad }
            write(Proto().with(1, 1).with(2, Proto().with(1, 2).with(3, Proto().with(1, 0).with(3, 1).with(4, Proto().with(1, 4)))).bytes)
            step = .pairedKey
            share(3, 4, Proto().with(1, Data.random(72)).with(2, Data.random(6)))
        case .closed: return
        default:
            guard let v = Proto(try crypto!.open(d))?.sub(2) else { throw bad }
            switch v.int(1) {
            case 3: if let p = v.sub(4) { try payload(p) }
            case 5: if v.sub(6)?.int(1) != 1 { keepAlive(ack: true) }
            case 6: lost()
            default: break // For example an offer to move to another kind of connection.
            }
        }
    }

    private func payload(_ p: Proto) throws {
        guard let h = p.sub(2) else { return }
        let id = h.int(1)
        if p.int(1) == 2 {
            if files[id] != nil { throw TetherError.message("Cancelled on the phone") }
            return
        }
        guard p.int(1) == 1, let chunk = p.sub(3) else { return }
        let body = chunk.data(3) ?? Data(), last = chunk.int(1) & 1 == 1
        if h.int(2) == 2 {
            guard step == .payloads, var f = files[id], let out = f.handle, chunk.int(2) == f.got, Int64(body.count) <= f.size - f.got else {
                throw TetherError.message("Unexpected file data")
            }
            try out.write(contentsOf: body)
            f.got += Int64(body.count); item!.received += Int64(body.count)
            if last {
                guard f.got == f.size else { throw TetherError.message("\(f.name) arrived incomplete") }
                try out.close(); f.handle = nil
                try save(f); f.temp = nil
            }
            files[id] = f
            if last { files[id] = nil; try finishIfDone() } else if Date().timeIntervalSince(lastReport) > 0.2 { report() }
        } else if h.int(2) == 1 {
            var b = buffers[id] ?? Data()
            guard chunk.int(2) == b.count, b.count + body.count <= 5 << 20, buffers.count < 8 || buffers[id] != nil else { throw TetherError.message("Unexpected data") }
            b.append(body)
            guard last else { buffers[id] = b; return }
            buffers[id] = nil
            if let link = texts[id] {
                guard step == .payloads else { throw TetherError.message("Unexpected data") }
                texts[id] = nil
                owner.onText?(String(decoding: b, as: UTF8.self), link)
                try finishIfDone()
            } else if let v = Proto(b)?.sub(2) { try sharing(v) }
        }
    }

    private func sharing(_ v: Proto) throws {
        switch (v.int(1), step) {
        case (6, _): close(step == .answer ? .withdrawn : .failed("Cancelled on the phone"))
        case (3, .pairedKey):
            share(4, 5, Proto().with(1, 3)) // No Google account here to recognise the phone by.
            step = .pairedResult
        case (4, .pairedResult): step = .introduction; began = Date()
        case (1, .introduction): if let i = v.sub(2) { try introduction(i) }
        default: break
        }
    }

    private func introduction(_ i: Proto) throws {
        let fs = i.all(1).compactMap { Proto($0) }, ts = i.all(2).compactMap { Proto($0) }
        guard fs.count + ts.count > 0, fs.count <= 1000, ts.count <= 20, i.all(4).isEmpty else { reply(4); bye(.withdrawn); return }
        var total: Int64 = 0
        for f in fs {
            let size = f.int(4)
            let (sum, over) = total.addingReportingOverflow(size)
            guard size >= 0, !over, files[f.int(3)] == nil else { throw TetherError.message("Unexpected message") }
            total = sum
            let name = Self.clean(f.text(1).replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-"), 200)
            files[f.int(3)] = Incoming(name: name ?? "Shared file", size: size); order.append(f.int(3))
        }
        for t in ts { texts[t.int(4)] = t.int(3) == 2 }
        item = QuickShareItem(id: id, sender: sender, pin: crypto!.pin, files: order.map { files[$0]!.name }, texts: texts.values.filter { !$0 }.count,
                              links: texts.values.filter { $0 }.count, total: total)
        let free = try? FileManager.default.temporaryDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        if let free, total > free - 200 << 20 { reply(3); bye(.failed("Not enough free space on this Mac")); return }
        step = .answer; began = Date()
        report()
    }

    func answer(_ accept: Bool) {
        guard step == .answer, outcome == nil else { return }
        guard accept else { reply(2); bye(.withdrawn); return }
        do {
            folder = try owner.folder()
            for id in order {
                let t = FileManager.default.temporaryDirectory.appendingPathComponent("quickshare-\(UUID().uuidString)")
                guard FileManager.default.createFile(atPath: t.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw TetherError.message("Could not create a file") }
                files[id]!.temp = t
                files[id]!.handle = try FileHandle(forWritingTo: t)
            }
        } catch { reply(2); bye(.failed(error.localizedDescription)); return }
        step = .payloads
        item!.state = .receiving; report()
        reply(1)
    }

    func cancel() {
        guard step == .payloads else { answer(false); return }
        share(6); bye(.failed("Cancelled"))
    }

    private func save(_ f: Incoming) throws {
        TransferManager.quarantine(f.temp!)
        let to = SharedFiles.freeName(folder!.0.appendingPathComponent(f.name))
        try FileManager.default.moveItem(at: f.temp!, to: to)
        try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: to.path)
        item!.saved.append(to)
    }

    private func finishIfDone() throws { if files.isEmpty, texts.isEmpty { bye(.done) } else { report() } }

    /// Names come from strangers: drops characters that could disguise them, leading dots, and excess length.
    static func clean(_ s: String, _ max: Int) -> String? {
        var t = String(String.UnicodeScalarView(s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format }))
        t = String(t.trimmingCharacters(in: .whitespacesAndNewlines).drop { $0 == "." })
        let ext = (t as NSString).pathExtension
        if t.utf8.count > max {
            var stem = (t as NSString).deletingPathExtension
            let tail = ext.isEmpty || ext.utf8.count > 20 ? "" : "." + ext
            while !stem.isEmpty, stem.utf8.count + tail.utf8.count > max { stem.removeLast() }
            t = stem + tail
        }
        return t.isEmpty ? nil : t
    }
}
