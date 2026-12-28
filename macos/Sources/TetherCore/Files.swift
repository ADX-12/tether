import Foundation

public struct Entry: Identifiable, Equatable, Hashable {
    public var name: String
    public var isDir: Bool
    public var size: Int64
    public var modified: Date
    public var id: String { name }

    public init(name: String, isDir: Bool, size: Int64, modified: Date) {
        self.name = name; self.isDir = isDir; self.size = size; self.modified = modified
    }
    public init?(_ m: Message) {
        guard let n = m["name"] as? String else { return nil }
        self.init(name: n, isDir: m["dir"] as? Bool ?? false, size: int(m["size"]),
                  modified: Date(timeIntervalSince1970: Double(int(m["mtime"])) / 1000))
    }
    var message: Message { ["name": name, "dir": isDir, "size": size, "mtime": millis(modified)] }
}

func int(_ v: Any?) -> Int64 { (v as? NSNumber)?.int64Value ?? 0 }
func millis(_ d: Date) -> Int64 { Int64((d.timeIntervalSince1970 * 1000).rounded()) }

/// All access to files on behalf of the other device goes through here.
public final class SharedFiles {
    public private(set) var folders: [SharedFolder]
    private let store: Store
    private var open: [String: URL] = [:]
    private let lock = NSLock()

    init(store: Store) {
        self.store = store
        folders = store.load("folders", [SharedFolder].self) ?? []
    }

    public func add(_ url: URL) throws {
        let bookmark = try Bookmarks.make(url)
        lock.withLock {
            guard !folders.contains(where: { Bookmarks.resolve($0.bookmark)?.standardizedFileURL == url.standardizedFileURL }) else { return }
            folders.append(SharedFolder(id: UUID().uuidString, name: url.lastPathComponent, bookmark: bookmark))
            store.save("folders", folders)
        }
    }

    public func remove(_ id: String) {
        lock.withLock {
            open.removeValue(forKey: id)?.stopAccessingSecurityScopedResource()
            folders.removeAll { $0.id == id }
            store.save("folders", folders)
        }
    }

    public func url(of id: String) throws -> URL {
        try lock.withLock {
            if let u = open[id] { return u }
            guard let f = folders.first(where: { $0.id == id }) else { throw TetherError.message("This folder is not shared") }
            guard let u = Bookmarks.resolve(f.bookmark) else { throw TetherError.message("The folder \(f.name) was moved or deleted") }
            _ = u.startAccessingSecurityScopedResource()
            open[id] = u
            return u
        }
    }

    public static func safeName(_ n: String) throws -> String {
        guard !n.isEmpty, n != ".", n != "..", !n.contains("/"), !n.contains("\0"), n.utf8.count <= 255 else {
            throw TetherError.message("Invalid file name")
        }
        return n
    }

    /// Splits a relative path, refusing anything that could climb out of the folder.
    public static func components(_ path: String) throws -> [String] {
        try path.split(separator: "/", omittingEmptySubsequences: true).map { try safeName(String($0)) }
    }

    /// Resolves a path inside `base`, and checks symlinks do not lead outside it.
    public static func resolve(_ base: URL, _ path: String) throws -> URL {
        let parts = try components(path)
        let target = parts.reduce(base) { $0.appendingPathComponent($1) }
        var probe = target
        // Resolve the deepest part that exists, so new files are checked through their parent folder.
        while (try? FileManager.default.attributesOfItem(atPath: probe.path)) == nil, probe.pathComponents.count > base.pathComponents.count {
            probe.deleteLastPathComponent()
        }
        let real = realPath(probe), root = realPath(base)
        guard real == root || real.hasPrefix(root == "/" ? "/" : root + "/") else { throw TetherError.message("That path is outside the shared folder") }
        return target
    }

    private static func realPath(_ u: URL) -> String {
        guard let p = realpath(u.path, nil) else { return "\0unresolvable" }
        defer { free(p) }
        return String(cString: p)
    }

    public func resolve(_ root: String, _ path: String) throws -> URL { try Self.resolve(url(of: root), path) }

    static let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
    static func entry(_ u: URL, name: String? = nil) -> Entry? {
        guard let v = try? u.resourceValues(forKeys: keys) else { return nil }
        return Entry(name: name ?? u.lastPathComponent, isDir: v.isDirectory ?? false,
                     size: Int64(v.fileSize ?? 0), modified: v.contentModificationDate ?? .distantPast)
    }

    /// Runs a file request. Called off the engine queue because disks can be slow.
    func handle(_ m: Message) throws -> Message {
        let fm = FileManager.default
        let root = m["root"] as? String ?? "", path = m["path"] as? String ?? ""
        switch m["t"] as? String {
        case "fs.roots":
            return ["roots": lock.withLock { folders }.map { ["id": $0.id, "name": $0.name] }]
        case "fs.list":
            let u = try resolve(root, path)
            let items = try fm.contentsOfDirectory(at: u, includingPropertiesForKeys: Array(Self.keys), options: .skipsHiddenFiles)
            return ["entries": items.compactMap { Self.entry($0)?.message }]
        case "fs.search":
            let u = try resolve(root, path)
            let q = (m["query"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            guard !q.isEmpty else { return ["entries": []] }
            var out: [Message] = []
            let prefix = u.standardizedFileURL.path + "/"
            let e = fm.enumerator(at: u, includingPropertiesForKeys: Array(Self.keys), options: [.skipsHiddenFiles, .skipsPackageDescendants])
            while let f = e?.nextObject() as? URL, out.count < 500 {
                guard f.lastPathComponent.localizedCaseInsensitiveContains(q) else { continue }
                let p = f.standardizedFileURL.path
                if p.hasPrefix(prefix), let x = Self.entry(f, name: String(p.dropFirst(prefix.count))) { out.append(x.message) }
            }
            return ["entries": out]
        case "fs.mkdir":
            try fm.createDirectory(at: resolve(root, path), withIntermediateDirectories: false)
            return [:]
        case "fs.rename":
            let from = try resolve(root, try nonRoot(path))
            let to = from.deletingLastPathComponent().appendingPathComponent(try Self.safeName(m["newName"] as? String ?? ""))
            // On case-insensitive disks "a.txt" → "A.txt" is the same file, so it is allowed.
            if fm.fileExists(atPath: to.path), to.path.lowercased() != from.path.lowercased() {
                throw TetherError.message("An item named \(to.lastPathComponent) already exists")
            }
            try fm.moveItem(at: from, to: to)
            return [:]
        case "fs.delete":
            try fm.trashItem(at: resolve(root, try nonRoot(path)), resultingItemURL: nil)
            return [:]
        default: throw TetherError.message("Unknown request")
        }
    }

    private func nonRoot(_ path: String) throws -> String {
        guard try !Self.components(path).isEmpty else { throw TetherError.message("The shared folder itself cannot be changed") }
        return path
    }

    /// "photo.jpg" → "photo (1).jpg" until the name is free.
    static func freeName(_ u: URL) -> URL {
        var c = u, i = 1
        let ext = u.pathExtension, stem = u.deletingPathExtension().lastPathComponent
        while FileManager.default.fileExists(atPath: c.path) {
            c = u.deletingLastPathComponent().appendingPathComponent("\(stem) (\(i))" + (ext.isEmpty ? "" : ".\(ext)"))
            i += 1
        }
        return c
    }

    /// ZIPs a folder into `dir` using the system archiver.
    static func zip(_ folder: URL, into dir: URL) throws -> URL {
        var result: Result<URL, Error> = .failure(TetherError.message("Could not create the ZIP"))
        var coordError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &coordError) { tmp in
            result = Result {
                let out = dir.appendingPathComponent(UUID().uuidString + ".zip")
                try FileManager.default.copyItem(at: tmp, to: out)
                return out
            }
        }
        if let coordError { throw coordError }
        return try result.get()
    }
}
