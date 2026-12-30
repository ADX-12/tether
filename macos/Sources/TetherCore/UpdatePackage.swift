import CryptoKit
import Foundation
import Security

// Compiled into both the app and the updater service, which has no other dependencies.

/// What the sandboxed app may ask of the updater service inside its bundle.
@objc(TetherUpdaterService) public protocol UpdaterService {
    /// Replaces the app and starts the new one once the caller has quit. Replies with an error message, or nil.
    func install(_ zip: FileHandle, version: String, signature: Data, reply: @escaping (String?) -> Void)
}

public struct UpdateError: LocalizedError {
    let text: String
    public init(_ t: String) { text = t }
    public var errorDescription: String? { text }
}

public enum UpdatePackage {
    public static let service = "app.tether.mac.updater"
    public static let maxSize = 200 << 20
    /// Public half of the release key, which also signs the Android app. See scripts/sign-update.sh.
    public static let key = Data(base64Encoded: "MIICCgKCAgEA1+qI0J6MWbtZzmCI7fnhB9IE0MZrSe7RCoUxonQFy6stMR1ii5K0D0D8nagN/Vu7y1P7O10ScS8vX8rCQfV55L9D5YpHnDXZUyI6idDpO0bE5ipw7PRrdlU7WxNL0vLKHPw3wD+R8VNGoK+fXg+nBz1gO6+9xwmpk+e1Nci3y+ws1aSPdLkOxNs56rEE50iMuGfGxndegFpVuhbqDYL4EIN4uT9RlIQFh+ZCrLNf9iDmL+3d7/PQA8DDadRi3d9CzHDoVaaJzxBShxrqpB6Djlp2YEFKV6RWB6iwGvpATSfHban16lSB2bTlSozPO/bm1k1pC4I/zNA2K+xpwzXxqba970LN5XWlaGtynlnrGlSYPnf+1Uz0io5XLsq+w7+zw7VPyrXa9diRvcGN7KWjlzplJLmOTRHKp9JItkB0PoZ19MJQ+/+Hk5dwtohdbRnNSaEBSe1xy3HOUjKgVcBfGfxJkUoGU81dyRF2+tfUJnecSCMKljrF527Qxuyj8IDffDNPS/ky4YXkeq8AT1ZF+BBtibz2wxCJPyA1zbj3UO1hpM3j1R0WRaiiPwi0F6DwiXKeXk8CxZzN2Ovt/SWWWQ5w/VE/blHbqYOwXA2TtOJFh5eSAixPe4KieDS4gYr9VaVhz9L020692naIqY6b0wBkbcW6OTNhWXY4+pZJrI0CAwEAAQ==")!

    /// The signature covers the version too, so an old package cannot be passed off as a new one.
    public static func message(version: String, sha256: String) -> Data { Data("tether-mac-update \(version) \(sha256)".utf8) }

    public static func isSigned(_ zip: Data, version: String, signature: Data, key: Data = key) -> Bool {
        let a: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        guard let k = SecKeyCreateWithData(key as CFData, a as CFDictionary, nil) else { return false }
        let sha = SHA256.hash(data: zip).map { String(format: "%02x", $0) }.joined()
        return SecKeyVerifySignature(k, .rsaSignatureMessagePKCS1v15SHA256, message(version: version, sha256: sha) as CFData, signature as CFData, nil)
    }

    /// Checks the package, then swaps it with `app` in one step, so a failure at any point leaves the old app working.
    public static func install(_ zip: Data, version: String, signature: Data, over app: URL, key: Data = key) throws {
        guard isSigned(zip, version: version, signature: signature, key: key) else { throw UpdateError("The update is damaged or was not made by the developer. Nothing was changed") }
        guard let old = info(app), let id = old["CFBundleIdentifier"] as? String, let current = old["CFBundleShortVersionString"] as? String else { throw UpdateError("Tether could not read its own version") }
        guard version.compare(current, options: .numeric) == .orderedDescending else { throw UpdateError("Version \(version) is not newer than this one") }
        let fm = FileManager.default
        guard !app.path.contains("/AppTranslocation/") else { throw UpdateError("Move Tether to the Applications folder first, then open it from there") }

        let dir = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("update.zip"), out = dir.appendingPathComponent("out")
        try zip.write(to: file)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto"); p.arguments = ["-x", "-k", file.path, out.path]
        try p.run(); p.waitUntilExit()
        let new = out.appendingPathComponent("Tether.app")
        guard p.terminationStatus == 0, let i = info(new) else { throw UpdateError("The update could not be unpacked. Check that the Mac has free space") }
        guard i["CFBundleIdentifier"] as? String == id, i["CFBundleShortVersionString"] as? String == version, intact(new) else { throw UpdateError("The update is not a valid copy of Tether. Nothing was changed") }
        if let min = i["LSMinimumSystemVersion"] as? String {
            let v = ProcessInfo.processInfo.operatingSystemVersion
            guard min.compare("\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)", options: .numeric) != .orderedDescending else { throw UpdateError("This version needs macOS \(min) or later") }
        }
        guard renamex_np(new.path, app.path, UInt32(RENAME_SWAP)) == 0 else {
            throw UpdateError(errno == EPERM || errno == EACCES
                ? "macOS did not let Tether replace itself. Allow Tether in System Settings > Privacy & Security > App Management, then try again"
                : "Could not replace the app: \(String(cString: strerror(errno)))")
        }
    }

    private static func info(_ app: URL) -> [String: Any]? {
        (try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
    }

    private static func intact(_ app: URL) -> Bool {
        var c: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &c) == errSecSuccess, let c else { return false }
        return SecStaticCodeCheckValidity(c, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate), nil) == errSecSuccess
    }
}
