import Foundation
import Network

public typealias Message = [String: Any]

/// A pipe for opaque frames. LAN uses TCP; the cloud relay implements the same protocol.
public protocol Transport: AnyObject {
    var onFrame: ((Data) -> Void)? { get set }
    var onClose: ((String?) -> Void)? { get set }
    var label: String { get }
    func start(on queue: DispatchQueue)
    func send(_ frame: Data)
    func close()
}

public final class TCPTransport: Transport {
    public var onFrame: ((Data) -> Void)?
    public var onClose: ((String?) -> Void)?
    public let label = "Wi-Fi"
    private let connection: NWConnection
    private var closed = false

    public init(_ connection: NWConnection) { self.connection = connection }

    public static var parameters: NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 20
        let p = NWParameters(tls: nil, tcp: tcp)
        p.includePeerToPeer = false
        return p
    }

    public func start(on queue: DispatchQueue) {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.readHeader()
            case .failed(let e): self?.finish(e.localizedDescription)
            case .cancelled: self?.finish(nil)
            default: break
            }
        }
        connection.start(queue: queue)
    }

    private func readHeader() {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] d, _, _, e in
            guard let self, let d, d.count == 4 else { self?.finish(e?.localizedDescription); return }
            let n = d.reduce(0) { $0 << 8 | Int($1) }
            guard n > 0, n <= 65535 else { self.finish("Bad frame"); return }
            self.connection.receive(minimumIncompleteLength: n, maximumLength: n) { [weak self] b, _, _, e in
                guard let self, let b, b.count == n else { self?.finish(e?.localizedDescription); return }
                self.onFrame?(b)
                if !self.closed { self.readHeader() }
            }
        }
    }

    public func send(_ frame: Data) {
        guard !closed else { return }
        var out = Data(capacity: frame.count + 4)
        withUnsafeBytes(of: UInt32(frame.count).bigEndian) { out.append(contentsOf: $0) }
        out.append(frame)
        connection.send(content: out, completion: .contentProcessed { [weak self] e in
            if let e { self?.finish(e.localizedDescription) }
        })
    }

    public func close() { finish(nil) }

    private func finish(_ reason: String?) {
        guard !closed else { return }
        closed = true
        connection.cancel()
        onClose?(reason)
        onClose = nil; onFrame = nil
    }
}

/// Handshake plus encrypted messaging on top of a Transport. Confined to the engine queue.
public final class Session {
    public enum Mode: UInt8 { case connect = 0, pair = 1 }
    static let maxPlain = 65535 - 16
    static let chunk = 60 * 1024

    let transport: Transport
    let isServer: Bool
    public private(set) var mode: Mode
    public private(set) var remoteKey: Data
    public private(set) var code = ""
    public private(set) var ready = false
    let openedAt = Date()
    var lastHeard = Date()

    /// Server side: returns the pre-shared secret for this client, or nil to refuse it.
    var secretFor: ((Mode, Data) -> Data?)?
    var onReady: (() -> Void)?
    var onMessage: ((Message) -> Void)?
    var onData: ((UUID, UInt64, Data) -> Void)?
    var onClose: ((String?) -> Void)?

    private let identity: NoiseHandshake.PrivateKey
    private var hs: NoiseHandshake?
    private var psk: Data?
    private var tx: CipherState?
    private var rx: CipherState?
    private var partial = Data()
    private var closed = false

    init(server transport: Transport, identity: NoiseHandshake.PrivateKey) {
        self.transport = transport; self.identity = identity
        isServer = true; mode = .connect; remoteKey = Data()
    }

    init(client transport: Transport, identity: NoiseHandshake.PrivateKey, mode: Mode, remoteKey: Data, psk: Data) {
        self.transport = transport; self.identity = identity
        isServer = false; self.mode = mode; self.remoteKey = remoteKey; self.psk = psk
    }

    static func prologue(_ mode: Mode) -> Data { Data("tether/1".utf8) + [mode.rawValue] }

    func start(on queue: DispatchQueue) {
        transport.onFrame = { [weak self] in self?.receive($0) }
        transport.onClose = { [weak self] in self?.finish($0) }
        transport.start(on: queue)
        if !isServer {
            do {
                hs = try NoiseHandshake(prologue: Self.prologue(mode), s: identity, remoteStatic: remoteKey)
                transport.send(Data([mode.rawValue]) + (try hs!.writeMessage1()))
            } catch { close(error.localizedDescription) }
        }
        queue.asyncAfter(deadline: .now() + (transport.label == "Relay" ? 25 : 10)) { [weak self] in
            if let self, !self.ready { self.close("Handshake timed out") }
        }
    }

    private func receive(_ frame: Data) {
        do {
            if ready { try receiveSecure(frame); return }
            if isServer {
                guard let first = frame.first, let m = Mode(rawValue: first) else { throw TetherError.message("Bad hello") }
                mode = m
                let hs = try NoiseHandshake(prologue: Self.prologue(m), s: identity, remoteStatic: nil)
                try hs.readMessage1(Data(frame.dropFirst()))
                remoteKey = hs.remoteStatic!
                guard let psk = secretFor?(m, remoteKey) else { throw TetherError.message("Unknown device") }
                transport.send(try hs.writeMessage2(psk: psk))
                let (a, b) = hs.split()
                rx = a; tx = b; self.hs = hs
            } else {
                try hs!.readMessage2(frame, psk: psk!)
                let (a, b) = hs!.split()
                tx = a; rx = b
            }
            code = hs!.shortCode
            ready = true
            onReady?()
        } catch { close(error.localizedDescription) }
    }

    private func receiveSecure(_ frame: Data) throws {
        let plain = Data(try rx!.open(frame))
        lastHeard = Date()
        guard let kind = plain.first else { return }
        let body = plain.dropFirst()
        switch kind {
        case 0, 1:
            partial.append(body)
            guard partial.count <= 32 << 20 else { throw TetherError.message("Message too large") }
            if kind == 0 {
                let whole = partial; partial = Data()
                if let m = try JSONSerialization.jsonObject(with: whole) as? Message { onMessage?(m) }
            }
        case 2 where body.count >= 24:
            let b = Data(body)
            let id = b.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
            let off = b[16..<24].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            onData?(id, off, b.subdata(in: 24..<b.count))
        default: throw TetherError.message("Unknown frame")
        }
    }

    public func send(_ m: Message) {
        guard ready, let json = try? JSONSerialization.data(withJSONObject: m) else { return }
        var i = 0
        repeat {
            let n = min(Self.maxPlain - 1, json.count - i)
            sealed(Data([i + n == json.count ? 0 : 1]) + json[i..<(i + n)])
            i += n
        } while i < json.count
    }

    func sendData(_ id: UUID, _ offset: UInt64, _ d: Data) {
        var f = Data(capacity: d.count + 41)
        f.append(2)
        withUnsafeBytes(of: id.uuid) { f.append(contentsOf: $0) }
        withUnsafeBytes(of: offset.bigEndian) { f.append(contentsOf: $0) }
        f.append(d)
        sealed(f)
    }

    private func sealed(_ plain: Data) {
        guard !closed else { return }
        do { transport.send(try tx!.seal(plain)) } catch { close(error.localizedDescription) }
    }

    public func close(_ reason: String? = nil) {
        let t = transport
        finish(reason)
        t.close()
    }

    private func finish(_ reason: String?) {
        guard !closed else { return }
        closed = true
        transport.onFrame = nil; transport.onClose = nil
        transport.close()
        onClose?(reason)
    }
}
