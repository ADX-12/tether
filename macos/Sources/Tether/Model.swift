import AppKit
import Carbon.HIToolbox
import SwiftUI
import TetherCore
import UserNotifications

enum Page: String, CaseIterable, Identifiable {
    case dashboard = "Dashboard", clipboard = "Clipboard", files = "File Explorer", transfers = "Transfers"
    case folders = "Shared Folders", devices = "Devices", settings = "Settings"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .dashboard: "square.grid.2x2"; case .clipboard: "doc.on.clipboard"; case .files: "folder"
        case .transfers: "arrow.up.arrow.down"; case .folders: "folder.badge.person.crop"
        case .devices: "iphone"; case .settings: "gearshape"
        }
    }
}

enum PairStep: Equatable { case idle, showing(String), confirm(name: String, code: String), waiting(String), done(String), failed(String) }

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published var snap = Snapshot()
    @Published var page: Page = .dashboard
    @Published var pairing: PairStep = .idle
    @Published var showPairing = false
    @Published var problem: String?
    @Published var clipboardAccess = ClipboardAccess.allowed
    @Published var chosenPeer: String?
    @Published private(set) var engine: Engine?
    private(set) var pasteboard = PasteboardWatcher()
    @Published var quickShares: [QuickShareItem] = []
    @Published var quickShareProblem: String?
    /// Result of the last lock or wake request, shown for a few seconds.
    @Published var screenNote: String?
    @Published var screenBusy = false
    let quickShare = QuickShareReceiver()
    private let sharePanel = QuickSharePanel()
    private var openWhenDone: Set<UUID> = []
    private var refreshPending = false
    private var hotKeys: [EventHotKeyRef?] = []

    /// The device that commands go to: the chosen one, else whichever is online, else the first paired.
    var peer: Peer? {
        snap.peers.first { $0.id == chosenPeer } ?? snap.peers.first { snap.online[$0.id] != nil } ?? snap.peers.first
    }
    var isOnline: Bool { peer.map { snap.online[$0.id] != nil } ?? false }
    var active: [Transfer] { snap.transfers.filter { !$0.finished } }

    func start() {
        guard engine == nil else { return }
        do {
            let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Tether")
            #if SNAPSHOT
            _ = dir
            let e = try Snapshots.engine()
            Snapshots.run()
            #else
            let e = try Engine(dir: dir, vault: KeychainVault())
            #endif
            e.onEvent = { ev in Task { @MainActor in AppModel.shared.handle(ev) } }
            engine = e
            snap = e.snapshot()
            applyTheme()
            e.start()
            pasteboard.onChange = { [weak e] text, html in e?.localClip(text, html: html) }
            pasteboard.onAccess = { [weak self] in self?.clipboardAccess = $0 }
            pasteboard.enabled = snap.settings.autoClipboard
            pasteboard.start()
            startQuickShare()
        } catch { problem = error.localizedDescription }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        registerHotKeys()
    }

    private func handle(_ e: EngineEvent) {
        switch e {
        case .changed: refresh()
        case .clip(let c):
            pasteboard.write(c.text, html: c.html)
            notify("clipboard", "Clipboard received", "From \(c.source)")
        case .connected(let p): notify("connected", "\(p.name) connected", "")
        case .disconnected(let p): notify("disconnected", "\(p.name) disconnected", "Transfers continue when it is back.")
        case .pairRequest(let name, let code): pairing = .confirm(name: name, code: code)
        case .pairDone(let p): pairing = .done(p.name); chosenPeer = p.id
        case .pairFailed(let m): if showPairing { pairing = .failed(m) }
        case .resumed(let n): notify("resumed", "Resuming \(n) transfer\(n == 1 ? "" : "s")", "")
        case .listening: problem = nil
        case .listenFailed(let m): problem = "Cannot accept connections: \(m)"
        case .transferFinished(let t): finished(t)
        }
    }

    private func finished(_ t: Transfer) {
        switch t.state {
        case .done where !t.outgoing: notify("received", "Received \(t.name)", t.note ?? "Saved to your Mac")
        case .done: notify("completed", "Sent \(t.name)", t.note ?? "")
        case .failed: notify("failed", "Could not transfer \(t.name)", t.note ?? "")
        default: break
        }
        if openWhenDone.remove(t.id) != nil, t.state == .done, let p = t.finalPath {
            NSWorkspace.shared.open(URL(fileURLWithPath: p))
        }
    }

    /// Coalesces bursts of progress updates into a few redraws a second.
    private func refresh() {
        guard !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [self] in
            refreshPending = false
            if let s = engine?.snapshot() { snap = s }
        }
    }

    private func notify(_ kind: String, _ title: String, _ body: String) {
        guard !snap.settings.mutedNotifications.contains(kind) else { return }
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    func update(_ change: (inout TetherCore.Settings) -> Void) {
        change(&snap.settings)
        engine?.update(snap.settings)
        pasteboard.enabled = snap.settings.autoClipboard
        applyTheme()
        applyQuickShare()
    }

    // MARK: Quick Share

    private func startQuickShare() {
        quickShare.onChange = { i in Task { @MainActor in AppModel.shared.quickShareChanged(i) } }
        quickShare.onText = { t, link in Task { @MainActor in AppModel.shared.quickShareText(t, link) } }
        quickShare.onProblem = { m in Task { @MainActor in AppModel.shared.quickShareProblem = m } }
        let engine = engine
        quickShare.folder = {
            // The folder chosen in Settings, else Downloads itself.
            guard let b = engine?.snapshot().settings.downloadBookmark else {
                return (FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0], {})
            }
            guard let u = Bookmarks.resolve(b) else { throw TetherError.message("The download folder is missing. Choose another in Settings") }
            let scoped = u.startAccessingSecurityScopedResource()
            return (u, { if scoped { u.stopAccessingSecurityScopedResource() } })
        }
        applyQuickShare()
    }

    private func applyQuickShare() { quickShare.advertise(as: snap.settings.quickShare ?? true ? snap.settings.deviceName : nil) }

    func quickShareChanged(_ i: QuickShareItem) {
        if i.state == .withdrawn { quickShares.removeAll { $0.id == i.id } }
        else if let k = quickShares.firstIndex(where: { $0.id == i.id }) { quickShares[k] = i }
        else { quickShares.append(i) }
        if i.state == .done {
            if !i.files.isEmpty { notify("received", "Received \(i.files.count == 1 ? i.saved.first?.lastPathComponent ?? i.files[0] : "\(i.files.count) files")", "From \(i.sender)") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [self] in dismissQuickShare(i.id) }
        }
        sharePanel.update(self)
    }

    func dismissQuickShare(_ id: UUID) { quickShares.removeAll { $0.id == id }; sharePanel.update(self) }

    private func quickShareText(_ text: String, _ link: Bool) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Only web links open; anything else could start another app, so it goes to the clipboard.
        if link, let u = URL(string: t), ["http", "https"].contains(u.scheme?.lowercased()), u.host != nil { NSWorkspace.shared.open(u) }
        else { pasteboard.write(text, html: nil) }
    }

    private func applyTheme() {
        NSApp.appearance = switch snap.settings.theme {
        case "dark": NSAppearance(named: .darkAqua); case "light": NSAppearance(named: .aqua); default: nil
        }
    }

    // MARK: Actions

    func beginPairing() {
        guard let e = engine else { return }
        pairing = .showing(e.beginPairing().string)
        showPairing = true
    }

    func quickSend() {
        guard peer != nil else { showWindow(); beginPairing(); return }
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true; p.canChooseDirectories = true
        p.prompt = "Send"; p.message = "Choose files or folders to send to \(peer!.name)"
        NSApp.activate()
        if p.runModal() == .OK { send(p.urls) }
    }

    func send(_ urls: [URL], root: String? = nil, path: String? = nil) {
        guard let p = peer else { showWindow(); beginPairing(); return }
        guard !urls.isEmpty else { return }
        engine?.send(urls, to: p.id, root: root, path: path)
    }

    func sendClipboard() {
        guard let (t, h) = pasteboard.read() else { NSSound.beep(); return }
        engine?.localClip(t, html: h, manual: true)
    }

    func screen(_ a: ScreenAction) {
        guard let p = peer, let e = engine, !screenBusy else { return }
        screenBusy = true; screenNote = nil
        Task {
            let text: String
            do { text = try await e.screen(a, on: p.id) ?? (a == .lock ? "\(p.name) is locked" : "\(p.name)'s screen is on") }
            catch { text = error.localizedDescription }
            screenNote = text; screenBusy = false
            try? await Task.sleep(for: .seconds(8))
            if screenNote == text { screenNote = nil }
        }
    }

    func copy(_ c: Clip) { pasteboard.write(c.text, html: c.html) }

    func download(_ root: String, _ path: String, _ e: Entry, open: Bool = false) {
        guard let p = peer else { return }
        let id = UUID()
        if open { openWhenDone.insert(id) }
        engine?.pull(root, path, name: e.name, size: e.size, from: p.id, id: id)
    }

    func addSharedFolder() {
        let p = NSOpenPanel()
        p.canChooseFiles = false; p.canChooseDirectories = true; p.allowsMultipleSelection = true
        p.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        p.prompt = "Share"; p.message = "Your paired devices will be able to browse and change what is in this folder."
        guard p.runModal() == .OK else { return }
        for u in p.urls {
            do { try engine?.files.add(u) } catch { problem = error.localizedDescription }
        }
        refresh()
    }

    func removeSharedFolder(_ id: String) { engine?.files.remove(id); refresh() }

    func chooseDownloadFolder() {
        let p = NSOpenPanel()
        p.canChooseFiles = false; p.canChooseDirectories = true; p.canCreateDirectories = true; p.prompt = "Use Folder"
        guard p.runModal() == .OK, let u = p.url else { return }
        do { let b = try Bookmarks.make(u); update { $0.downloadBookmark = b } } catch { problem = error.localizedDescription }
    }

    func reveal(_ t: Transfer) {
        if let p = t.finalPath { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)]) }
    }

    func showWindow() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        if let w = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true }) { w.makeKeyAndOrderFront(nil) }
        else { openMain?() }
    }
    var openMain: (() -> Void)?

    // MARK: Global shortcuts: ⌃⌥⌘C sends the clipboard, ⌃⌥⌘S picks files.

    private func registerHotKeys() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, ev, _ in
            var id = EventHotKeyID()
            GetEventParameter(ev, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &id)
            let which = id.id
            Task { @MainActor in which == 1 ? AppModel.shared.sendClipboard() : AppModel.shared.quickSend() }
            return noErr
        }, 1, &spec, nil, nil)
        for (n, code) in [(1, kVK_ANSI_C), (2, kVK_ANSI_S)] {
            var ref: EventHotKeyRef?
            RegisterEventHotKey(UInt32(code), UInt32(controlKey | optionKey | cmdKey), EventHotKeyID(signature: 0x54455448, id: UInt32(n)),
                                GetApplicationEventTarget(), 0, &ref)
            hotKeys.append(ref)
        }
    }
}

enum ClipboardAccess { case allowed, asks, denied }

/// macOS has no clipboard-change notification, so this compares a counter; contents are read only when it moves.
@MainActor
final class PasteboardWatcher {
    var onChange: ((String, String?) -> Void)?
    var onAccess: ((ClipboardAccess) -> Void)?
    var enabled = true { didSet { if enabled != oldValue { count = pb.changeCount } } }
    private let pb = NSPasteboard.general
    private var count = NSPasteboard.general.changeCount
    private var timer: Timer?
    private var access: ClipboardAccess?
    /// Markers password managers and similar tools put on private items. See nspasteboard.org.
    private let privateTypes = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType",
                                "com.agilebits.onepassword"].map { NSPasteboard.PasteboardType($0) }

    func start() {
        let t = Timer(timeInterval: 0.7, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.poll() } }
        t.tolerance = 0.3
        RunLoop.main.add(t, forMode: .common)
        timer = t
        poll()
    }

    private func poll() {
        if #available(macOS 15.4, *) {
            let now: ClipboardAccess = switch pb.accessBehavior { case .alwaysDeny: .denied; case .ask: .asks; default: .allowed }
            if now != access { access = now; onAccess?(now) }
        }
        guard enabled, pb.changeCount != count else { return }
        count = pb.changeCount
        if access != .denied, let (t, h) = read() { onChange?(t, h) }
    }

    func read() -> (String, String?)? {
        guard let types = pb.types, !types.contains(where: privateTypes.contains), !types.contains(.fileURL),
              let text = pb.string(forType: .string), !text.isEmpty else { return nil }
        if let html = pb.string(forType: .html) { return (text, html) }
        if let rtf = pb.data(forType: .rtf), let a = NSAttributedString(rtf: rtf, documentAttributes: nil),
           let d = try? a.data(from: NSRange(location: 0, length: a.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.html]) {
            return (text, String(data: d, encoding: .utf8))
        }
        return (text, nil)
    }

    func write(_ text: String, html: String?) {
        pb.clearContents()
        if let html { pb.setString(html, forType: .html) }
        pb.setString(text, forType: .string)
        count = pb.changeCount
    }
}
