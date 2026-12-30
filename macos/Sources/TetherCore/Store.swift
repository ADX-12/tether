import CryptoKit
import Foundation
import Security

public struct Settings: Codable, Equatable {
    public var deviceName = Host.current().localizedName ?? "Mac"
    public var autoClipboard = true
    public var clipLimit = 100
    public var clipDays = 7
    public var autoConnect = true
    public var maxTransferMB = 0 // 0 = no limit
    public var downloadBookmark: Data?
    public var theme = "system"
    public var mutedNotifications: Set<String> = ["clipboard"]
    public var port: UInt16 = 47110
    public var extraAddress = ""
    // Optional so settings saved by older versions still load. nil means on.
    public var quickShare: Bool?
    /// Whether paired devices may lock this Mac and turn on its screen. nil means yes.
    public var remoteScreen: Bool?
    public init() {}
}

public struct Peer: Codable, Identifiable, Equatable {
    public var key: Data
    public var psk: Data
    public var name: String
    public var platform: String
    public var lastSeen: Date?
    public var id: String { key.hex }
}

public struct SharedFolder: Codable, Identifiable, Equatable {
    public var id: String
    public var name: String
    public var bookmark: Data
}

public struct Clip: Codable, Identifiable, Equatable {
    public var id: String // hash of the content, so duplicates collapse
    public var text: String
    public var html: String?
    public var date: Date
    public var source: String

    public init(text: String, html: String?, source: String) {
        self.text = text; self.html = html; self.source = source
        date = Date()
        id = Data(SHA256.hash(data: Data(text.utf8))).hex
    }
}

public protocol KeyVault {
    func load(_ name: String) throws -> Data?
    func save(_ name: String, _ data: Data) throws
}

public struct KeychainVault: KeyVault {
    let service: String
    public init(service: String = "app.tether.mac") { self.service = service }

    private func query(_ name: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: name]
    }
    public func load(_ name: String) throws -> Data? {
        var q = query(name); q[kSecReturnData] = true
        var out: CFTypeRef?
        let st = SecItemCopyMatching(q as CFDictionary, &out)
        if st == errSecItemNotFound { return nil }
        // Never treat a refused read as "no key yet": that would silently replace the device's identity.
        guard st == errSecSuccess else { throw TetherError.message("Keychain access failed (\(st)). Allow Tether to use its key, then reopen it.") }
        return out as? Data
    }
    public func save(_ name: String, _ data: Data) throws {
        SecItemDelete(query(name) as CFDictionary)
        var q = query(name)
        q[kSecValueData] = data
        q[kSecAttrLabel] = "Tether device key"
        q[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let st = SecItemAdd(q as CFDictionary, nil)
        guard st == errSecSuccess else { throw TetherError.message("Could not save to Keychain (\(st))") }
    }
}

/// Used by automated checks only.
public final class MemoryVault: KeyVault {
    private var items: [String: Data] = [:]
    public init() {}
    public func load(_ name: String) -> Data? { items[name] }
    public func save(_ name: String, _ data: Data) { items[name] = data }
}

/// JSON files encrypted with a key that lives in the Keychain.
public final class Store {
    public let dir: URL
    private let key: SymmetricKey
    public let identity: NoiseHandshake.PrivateKey

    public init(dir: URL, vault: KeyVault) throws {
        self.dir = dir
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // A single Keychain item holds both secrets, so macOS asks at most once after an update.
        var secret = try vault.load("device")
        if secret == nil {
            secret = NoiseHandshake.PrivateKey().rawRepresentation + Data.random(32)
            try vault.save("device", secret!)
        }
        guard let s = secret, s.count == 64 else { throw TetherError.message("Damaged device key") }
        identity = try .init(rawRepresentation: s.prefix(32))
        key = SymmetricKey(data: s.suffix(32))
    }

    public func load<T: Decodable>(_ name: String, _ type: T.Type) -> T? {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent(name)),
              let box = try? AES.GCM.SealedBox(combined: d),
              let p = try? AES.GCM.open(box, using: key, authenticating: Data(name.utf8)) else { return nil }
        return try? JSONDecoder().decode(type, from: p)
    }

    public func save<T: Encodable>(_ name: String, _ value: T) {
        guard let p = try? JSONEncoder().encode(value),
              let c = try? AES.GCM.seal(p, using: key, authenticating: Data(name.utf8)).combined else { return }
        try? c.write(to: dir.appendingPathComponent(name), options: .atomic)
    }
}

public enum Bookmarks {
    public static func make(_ url: URL) throws -> Data {
        // Security-scoped bookmarks only exist inside the sandbox; the check tool runs outside it.
        if let d = try? url.bookmarkData(options: .withSecurityScope) { return d }
        return try url.bookmarkData()
    }
    public static func resolve(_ d: Data) -> URL? {
        var stale = false
        return (try? URL(resolvingBookmarkData: d, options: .withSecurityScope, bookmarkDataIsStale: &stale))
            ?? (try? URL(resolvingBookmarkData: d, bookmarkDataIsStale: &stale))
    }
}
