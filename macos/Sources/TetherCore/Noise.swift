import CryptoKit
import Foundation

public enum TetherError: LocalizedError {
    case message(String)
    public var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
}

/// One direction of an encrypted channel (Noise CipherState with AES-256-GCM).
public struct CipherState {
    private let key: SymmetricKey
    private var counter: UInt64 = 0

    init(_ key: SymmetricKey) { self.key = key }

    private mutating func nonce() throws -> AES.GCM.Nonce {
        guard counter < UInt64.max else { throw TetherError.message("Channel exhausted") }
        var bytes = Data(count: 4)
        withUnsafeBytes(of: counter.bigEndian) { bytes.append(contentsOf: $0) }
        counter += 1
        return try AES.GCM.Nonce(data: bytes)
    }

    public mutating func seal(_ plain: Data, aad: Data = Data()) throws -> Data {
        let box = try AES.GCM.seal(plain, using: key, nonce: nonce(), authenticating: aad)
        return Data(box.ciphertext + box.tag) // re-based: CryptoKit returns slices
    }

    public mutating func open(_ data: Data, aad: Data = Data()) throws -> Data {
        guard data.count >= 16 else { throw TetherError.message("Short ciphertext") }
        let box = try AES.GCM.SealedBox(nonce: nonce(), ciphertext: data.dropLast(16), tag: data.suffix(16))
        return try AES.GCM.open(box, using: key, authenticating: aad)
    }
}

/// Noise_IKpsk2_25519_AESGCM_SHA256. See noiseprotocol.org, sections 5 and 9.
public final class NoiseHandshake {
    public typealias PrivateKey = Curve25519.KeyAgreement.PrivateKey
    public typealias PublicKey = Curve25519.KeyAgreement.PublicKey

    private var h: Data
    private var ck: Data
    private var cipher: CipherState?
    private let s: PrivateKey
    private let e: PrivateKey
    private var rs: PublicKey?
    private var re: PublicKey?

    public var remoteStatic: Data? { rs?.rawRepresentation }
    public var handshakeHash: Data { h }

    /// The initiator passes the responder's public key; the responder passes nil.
    public init(prologue: Data, s: PrivateKey, remoteStatic: Data?, ephemeral: PrivateKey = PrivateKey()) throws {
        self.s = s
        self.e = ephemeral
        h = Data("Noise_IKpsk2_25519_AESGCM_SHA256".utf8) // exactly 32 bytes, so it is used unhashed
        ck = h
        rs = try remoteStatic.map { try PublicKey(rawRepresentation: $0) }
        mixHash(prologue)
        mixHash(rs?.rawRepresentation ?? s.publicKey.rawRepresentation)
    }

    public func writeMessage1() throws -> Data {
        guard let rs else { throw TetherError.message("Missing remote key") }
        let ePub = e.publicKey.rawRepresentation
        mixHash(ePub); mixKey(ePub)
        try mixDH(e, rs)
        let encS = try encryptAndHash(s.publicKey.rawRepresentation)
        try mixDH(s, rs)
        return ePub + encS + (try encryptAndHash(Data()))
    }

    public func readMessage1(_ m: Data) throws {
        let m = Data(m)
        guard m.count == 96 else { throw TetherError.message("Bad handshake") }
        let ePub = m[0..<32]
        re = try PublicKey(rawRepresentation: ePub)
        mixHash(ePub); mixKey(ePub)
        try mixDH(s, re!)
        rs = try PublicKey(rawRepresentation: decryptAndHash(m[32..<80]))
        try mixDH(s, rs!)
        _ = try decryptAndHash(m[80..<96])
    }

    public func writeMessage2(psk: Data) throws -> Data {
        let ePub = e.publicKey.rawRepresentation
        mixHash(ePub); mixKey(ePub)
        try mixDH(e, re!)
        try mixDH(e, rs!)
        mixKeyAndHash(psk)
        return ePub + (try encryptAndHash(Data()))
    }

    public func readMessage2(_ m: Data, psk: Data) throws {
        let m = Data(m)
        guard m.count == 48 else { throw TetherError.message("Bad handshake") }
        let ePub = m[0..<32]
        re = try PublicKey(rawRepresentation: ePub)
        mixHash(ePub); mixKey(ePub)
        try mixDH(e, re!)
        try mixDH(s, re!)
        mixKeyAndHash(psk)
        _ = try decryptAndHash(m[32..<48])
    }

    /// (initiator→responder, responder→initiator)
    public func split() -> (CipherState, CipherState) {
        let k = hkdf(Data(), 2)
        return (CipherState(SymmetricKey(data: k[0])), CipherState(SymmetricKey(data: k[1])))
    }

    /// Six digits both people compare while pairing.
    public var shortCode: String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data("tether pairing code".utf8), using: SymmetricKey(data: h))
        let n = Data(mac).prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return String(format: "%06d", n % 1_000_000)
    }

    private func hkdf(_ ikm: Data, _ outputs: Int) -> [Data] {
        let temp = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: ikm, using: SymmetricKey(data: ck))))
        var out: [Data] = []
        for i in 1...outputs {
            out.append(Data(HMAC<SHA256>.authenticationCode(for: (out.last ?? Data()) + [UInt8(i)], using: temp)))
        }
        return out
    }

    private func mixHash(_ d: Data) { h = Data(SHA256.hash(data: h + d)) }
    private func mixKey(_ ikm: Data) {
        let k = hkdf(ikm, 2)
        ck = k[0]; cipher = CipherState(SymmetricKey(data: k[1]))
    }
    private func mixKeyAndHash(_ ikm: Data) {
        let k = hkdf(ikm, 3)
        ck = k[0]; mixHash(k[1]); cipher = CipherState(SymmetricKey(data: k[2]))
    }
    private func mixDH(_ a: PrivateKey, _ b: PublicKey) throws {
        mixKey(try a.sharedSecretFromKeyAgreement(with: b).withUnsafeBytes { Data($0) })
    }
    private func encryptAndHash(_ d: Data) throws -> Data {
        let c = try cipher!.seal(d, aad: h); mixHash(c); return c
    }
    private func decryptAndHash(_ d: Data) throws -> Data {
        let p = try cipher!.open(Data(d), aad: h); mixHash(Data(d)); return p
    }
}

public extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
    var base64url: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    init?(base64url s: String) {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        self.init(base64Encoded: t)
    }
    static func random(_ n: Int) -> Data { SymmetricKey(size: .init(bitCount: n * 8)).withUnsafeBytes { Data($0) } }
}
