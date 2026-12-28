import SwiftUI
import TetherCore

struct RemoteRoot: Identifiable, Hashable { let id: String, name: String }

@MainActor
final class RemoteBrowser: ObservableObject {
    @Published var roots: [RemoteRoot] = []
    @Published var root: RemoteRoot?
    @Published var path: [String] = []
    @Published var entries: [Entry] = []
    @Published var loading = false
    @Published var error: String?
    @Published var query = ""
    private var generation = 0
    private var model: AppModel { .shared }

    func full(_ e: Entry) -> String { (path + [e.name]).joined(separator: "/") }

    private func ask(_ m: [String: Any]) async throws -> [String: Any] {
        guard let p = model.peer, let e = model.engine else { throw TetherError.message("Pair a device first") }
        return try await e.request(p.id, m)
    }

    func loadRoots() async {
        do {
            let r = try await ask(["t": "fs.roots"])
            roots = (r["roots"] as? [[String: Any]] ?? []).compactMap { d in
                (d["id"] as? String).map { RemoteRoot(id: $0, name: d["name"] as? String ?? "Folder") }
            }
            error = nil
            if let cur = root, !roots.contains(cur) { root = nil; path = []; entries = [] }
        } catch { self.error = error.localizedDescription }
    }

    func load() async {
        guard let root else { await loadRoots(); return }
        generation += 1
        let g = generation
        loading = true
        defer { if g == generation { loading = false } }
        do {
            var m: [String: Any] = ["t": query.isEmpty ? "fs.list" : "fs.search", "root": root.id, "path": path.joined(separator: "/")]
            if !query.isEmpty { m["query"] = query }
            let r = try await ask(m)
            guard g == generation else { return } // a newer request replaced this one
            entries = (r["entries"] as? [[String: Any]] ?? []).compactMap(Entry.init)
            error = nil
        } catch { if g == generation { self.error = error.localizedDescription; entries = [] } }
    }

    func change(_ m: [String: Any]) async {
        guard let root else { return }
        do { _ = try await ask(m.merging(["root": root.id]) { a, _ in a }); await load() } catch { self.error = error.localizedDescription }
    }
}

struct BrowserView: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var b = RemoteBrowser()
    @State private var selection: Set<Entry.ID> = []
    @State private var sort = [KeyPathComparator(\Entry.name, comparator: .localizedStandard)]
    @State private var deleting: [Entry] = []
    @State private var renaming: Entry?
    @State private var newFolder = false
    @State private var text = ""

    private var rows: [Entry] {
        let s = b.entries.sorted(using: sort)
        return s.filter(\.isDir) + s.filter { !$0.isDir }
    }
    private var chosen: [Entry] { b.entries.filter { selection.contains($0.id) } }

    var body: some View {
        Group {
            if !model.isOnline {
                ContentUnavailableView("Phone is offline", systemImage: "wifi.slash", description: Text("Open Tether on your phone to browse its folders."))
            } else if b.root == nil { rootList } else { table }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: "\(model.isOnline)\(model.peer?.id ?? "")") { if model.isOnline { await b.load() } }
        #if SNAPSHOT
        .onReceive(NotificationCenter.default.publisher(for: .init("SnapshotOpenRoot"))) { _ in b.root = b.roots.first; Task { await b.load() } }
        #endif
        .alert("New Folder", isPresented: $newFolder) {
            TextField("Name", text: $text)
            Button("Create") { let n = text; Task { await b.change(["t": "fs.mkdir", "path": (b.path + [n]).joined(separator: "/")]) } }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { e in
            TextField("Name", text: $text)
            Button("Rename") { let n = text; Task { await b.change(["t": "fs.rename", "path": b.full(e), "newName": n]) } }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(deleting.count == 1 ? "Delete \(deleting[0].name) from the phone?" : "Delete \(deleting.count) items from the phone?",
                            isPresented: Binding(get: { !deleting.isEmpty }, set: { if !$0 { deleting = [] } }), presenting: deleting) { items in
            Button("Delete", role: .destructive) { Task { for e in items { await b.change(["t": "fs.delete", "path": b.full(e)]) } } }
        } message: { _ in Text("Android has no Trash for these files, so this cannot be undone.") }
    }

    private var rootList: some View {
        VStack(spacing: 0) {
            if b.roots.isEmpty {
                ContentUnavailableView {
                    Label(b.error == nil ? "No shared folders on the phone" : "Could not load folders", systemImage: "folder")
                } description: { Text(b.error ?? "On the phone, open Tether › Files › This phone and choose what to share.") }
                actions: { Button("Reload") { Task { await b.loadRoots() } } }
            } else {
                List(b.roots) { r in
                    Button { b.root = r; b.path = []; Task { await b.load() } } label: {
                        HStack { Label(r.name, systemImage: "folder.fill"); Spacer(); Image(systemName: "chevron.right").foregroundStyle(.tertiary) }
                            .contentShape(.rect).padding(.vertical, 5)
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    private var table: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button(model.peer?.name ?? "Phone") { b.root = nil; b.path = []; b.query = ""; selection = []; Task { await b.loadRoots() } }
                crumb(b.root!.name, 0)
                ForEach(Array(b.path.enumerated()), id: \.offset) { i, p in crumb(p, i + 1) }
                Spacer()
                if b.loading { ProgressView().controlSize(.small) }
            }.buttonStyle(.link).lineLimit(1).padding(.horizontal, 14).padding(.vertical, 8)
            if let e = b.error { Text(e).foregroundStyle(.red).padding(6) }
            Table(rows, selection: $selection, sortOrder: $sort) {
                TableColumn("Name", value: \.name, comparator: .localizedStandard) { e in
                    Label(e.name, systemImage: e.isDir ? "folder.fill" : "doc").lineLimit(1)
                }
                TableColumn("Date Modified", value: \.modified) { Text($0.modified, format: .dateTime.day().month().year().hour().minute()).foregroundStyle(.secondary) }.width(150)
                TableColumn("Size", value: \.size) { Text($0.isDir ? "" : bytes($0.size)).foregroundStyle(.secondary).monospacedDigit() }.width(80)
            }
            .contextMenu(forSelectionType: Entry.ID.self) { ids in
                let items = b.entries.filter { ids.contains($0.id) }
                if let e = items.first, items.count == 1 {
                    Button(e.isDir ? "Open" : "Download and Open") { open(e) }
                    if b.query.isEmpty { Button("Rename…") { text = e.name; renaming = e } }
                }
                if !items.isEmpty {
                    Button("Download") { download(items) }
                    Button("Delete…", role: .destructive) { deleting = items }
                }
            } primaryAction: { ids in if let e = b.entries.first(where: { ids.contains($0.id) }) { open(e) } }
            .overlay { if b.entries.isEmpty, !b.loading, b.error == nil { Text(b.query.isEmpty ? "This folder is empty. Drop files here to upload." : "No matches").foregroundStyle(.secondary) } }
        }
        .dropDestination(for: URL.self) { u, _ in upload(u); return true }
        .searchable(text: $b.query, prompt: "Search this folder")
        .task(id: b.query) { try? await Task.sleep(for: .milliseconds(350)); if !Task.isCancelled { await b.load() } }
        .toolbar {
            Button { download(chosen) } label: { Label("Download", systemImage: "arrow.down.circle") }.disabled(chosen.isEmpty)
            Button { pickUpload() } label: { Label("Upload", systemImage: "arrow.up.circle") }
            Button { text = ""; newFolder = true } label: { Label("New Folder", systemImage: "folder.badge.plus") }
            Button { deleting = chosen } label: { Label("Delete", systemImage: "trash") }.disabled(chosen.isEmpty)
            Button { Task { await b.load() } } label: { Label("Reload", systemImage: "arrow.clockwise") }
        }
    }

    private func crumb(_ name: String, _ depth: Int) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
            Button(name) { go(Array(b.path.prefix(depth))) }
        }
    }
    private func go(_ p: [String]) { b.path = p; b.query = ""; selection = []; Task { await b.load() } }
    private func open(_ e: Entry) {
        if e.isDir { go(b.path + e.name.split(separator: "/").map(String.init)) }
        else { model.download(b.root!.id, b.full(e), named(e), open: true) }
    }
    /// Search results are named by relative path; the saved file uses only the last part.
    private func named(_ e: Entry) -> Entry { var x = e; x.name = (e.name as NSString).lastPathComponent; return x }
    private func download(_ items: [Entry]) { for e in items { model.download(b.root!.id, b.full(e), named(e)) } }
    private func upload(_ u: [URL]) { model.send(u, root: b.root!.id, path: b.path.joined(separator: "/")) }
    private func pickUpload() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true; p.canChooseDirectories = true; p.prompt = "Upload"
        if p.runModal() == .OK { upload(p.urls) }
    }
}
