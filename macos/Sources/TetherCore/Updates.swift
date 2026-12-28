import Foundation

/// A published version on GitHub.
public struct Release: Equatable {
    public let version: String, notes: String, date: Date?, page: URL
    public static let repo = "ADX-12/tether"

    public init?(_ d: Data) {
        guard let j = (try? JSONSerialization.jsonObject(with: d)) as? Message, let tag = j["tag_name"] as? String,
              let link = j["html_url"] as? String, link.hasPrefix("https://github.com/\(Self.repo)/"), let u = URL(string: link) else { return nil }
        version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        notes = j["body"] as? String ?? ""
        date = (j["published_at"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
        page = u
    }

    public func isNewer(than v: String) -> Bool { version.compare(v, options: .numeric) == .orderedDescending }

    public static func latest() async throws -> Release {
        var r = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!)
        r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        r.setValue("Tether", forHTTPHeaderField: "User-Agent")
        let (d, resp) = try await URLSession(configuration: .ephemeral).data(for: r)
        guard (resp as? HTTPURLResponse)?.statusCode == 200, let x = Release(d) else { throw TetherError.message("Could not check for updates") }
        return x
    }
}
