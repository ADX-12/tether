import Foundation

/// A published version on GitHub.
public struct Release: Equatable {
    public let version: String, notes: String, date: Date?, page: URL
    /// The Mac download and its signature. Missing when a release has no signed Mac package.
    public let package: URL?, signature: URL?
    public static let repo = "ADX-12/tether"
    #if UPDATETEST
    static let server = Bundle.main.object(forInfoDictionaryKey: "TetherTestServer") as! String
    static let api = server + "/latest", site = server + "/"
    #else
    static let api = "https://api.github.com/repos/\(repo)/releases/latest", site = "https://github.com/\(repo)/"
    #endif

    public init?(_ d: Data) {
        guard let j = (try? JSONSerialization.jsonObject(with: d)) as? Message, let tag = j["tag_name"] as? String,
              let link = j["html_url"] as? String, link.hasPrefix(Self.site), let u = URL(string: link) else { return nil }
        version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        notes = j["body"] as? String ?? ""
        date = (j["published_at"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
        page = u
        let files = j["assets"] as? [Message] ?? []
        func asset(_ name: String) -> URL? {
            files.first { $0["name"] as? String == name }.flatMap { $0["browser_download_url"] as? String }.flatMap { $0.hasPrefix(Self.site) ? URL(string: $0) : nil }
        }
        package = asset("Tether-mac.zip"); signature = asset("Tether-mac.zip.sig")
    }

    public func isNewer(than v: String) -> Bool { version.compare(v, options: .numeric) == .orderedDescending }

    public static func latest() async throws -> Release {
        guard let x = Release(try await get(URL(string: api)!, accept: "application/vnd.github+json")) else { throw TetherError.message("Could not check for updates") }
        return x
    }

    /// Downloads the package and has the updater service check and install it. The caller quits afterwards; the new version then opens.
    public func install() async throws {
        guard let package, let signature else { throw TetherError.message("This version has no automatic update") }
        async let s = Self.get(signature), z = Self.get(package)
        let (sig, zip) = try await (s, z)
        // The service checks again. Checking here gives an early answer.
        guard UpdatePackage.isSigned(zip, version: version, signature: sig) else { throw TetherError.message("The update is damaged or was not made by the developer. Nothing was changed") }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("update-\(UUID().uuidString).zip")
        try zip.write(to: file); defer { try? FileManager.default.removeItem(at: file) }
        let handle = try FileHandle(forReadingFrom: file)
        let c = NSXPCConnection(serviceName: UpdatePackage.service)
        c.remoteObjectInterface = NSXPCInterface(with: UpdaterService.self)
        c.resume(); defer { c.invalidate() }
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            let p = c.remoteObjectProxyWithErrorHandler { _ in k.resume(throwing: TetherError.message("The updater stopped. Try again, or download the update yourself")) } as! UpdaterService
            p.install(handle, version: version, signature: sig) { e in if let e { k.resume(throwing: TetherError.message(e)) } else { k.resume() } }
        }
    }

    private static func get(_ u: URL, accept: String? = nil) async throws -> Data {
        var r = URLRequest(url: u)
        if let accept { r.setValue(accept, forHTTPHeaderField: "Accept") }
        r.setValue("Tether", forHTTPHeaderField: "User-Agent")
        let s = URLSession(configuration: .ephemeral); defer { s.finishTasksAndInvalidate() }
        let (d, resp) = try await s.data(for: r)
        guard (resp as? HTTPURLResponse)?.statusCode == 200, d.count <= UpdatePackage.maxSize else { throw TetherError.message("Could not download from GitHub. Try again later") }
        return d
    }
}
