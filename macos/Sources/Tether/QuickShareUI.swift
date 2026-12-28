import SwiftUI
import TetherCore

/// A small window in the corner that asks before anything is received, then shows progress.
/// It is not a notification because Do Not Disturb would hide the question.
@MainActor
final class QuickSharePanel {
    private var panel: NSPanel?

    func update(_ model: AppModel) {
        guard !model.quickShares.isEmpty else { panel?.orderOut(nil); panel = nil; return }
        if panel == nil {
            let p = NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView], backing: .buffered, defer: false)
            p.titleVisibility = .hidden; p.titlebarAppearsTransparent = true
            p.level = .floating; p.isFloatingPanel = true; p.hidesOnDeactivate = false; p.isReleasedWhenClosed = false
            p.isMovableByWindowBackground = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { p.standardWindowButton(b)?.isHidden = true }
            p.contentView = NSHostingView(rootView: QuickShareList().environmentObject(model))
            panel = p
        }
        // SwiftUI lays out on the next turn of the run loop.
        DispatchQueue.main.async { [weak self] in
            guard let p = self?.panel, let v = p.contentView, let screen = NSScreen.main?.visibleFrame else { return }
            let s = v.fittingSize
            p.setFrame(NSRect(x: screen.maxX - s.width - 14, y: screen.maxY - s.height - 14, width: s.width, height: s.height), display: true)
            p.orderFrontRegardless()
        }
    }
}

struct QuickShareList: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(spacing: 0) {
            ForEach(model.quickShares) { i in
                if i.id != model.quickShares.first?.id { Divider() }
                QuickShareRow(item: i).padding(16)
            }
        }.frame(width: 340).fixedSize().ignoresSafeArea()
    }
}

struct QuickShareRow: View {
    @EnvironmentObject var model: AppModel
    let item: QuickShareItem

    private var what: String {
        var parts: [String] = []
        if item.files.count == 1 { parts.append(item.files[0]) } else if item.files.count > 1 { parts.append("\(item.files.count) files") }
        if item.texts > 0 { parts.append("text") }
        if item.links > 0 { parts.append(item.links == 1 ? "a link" : "\(item.links) links") }
        return parts.joined(separator: ", ")
    }
    private var size: String { item.files.isEmpty ? "" : " (\(item.total.formatted(.byteCount(style: .file))))" }
    private var effect: String {
        var parts: [String] = []
        if !item.files.isEmpty { parts.append("Files are saved to \(model.snap.settings.downloadBookmark.flatMap(Bookmarks.resolve)?.lastPathComponent ?? "Downloads").") }
        if item.texts > 0 { parts.append("Text goes to the clipboard.") }
        if item.links > 0 { parts.append("Links open in your browser.") }
        return parts.joined(separator: " ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch item.state {
            case .asking:
                Text("\(item.sender) wants to share").font(.headline)
                Text(what + size).lineLimit(2).truncationMode(.middle)
                Text(effect).font(.caption).foregroundStyle(.secondary)
                HStack {
                    Text("Code \(item.pin)").font(.callout.monospacedDigit()).foregroundStyle(.secondary).help("The phone shows the same code")
                    Spacer()
                    Button("Decline") { model.quickShare.answer(item.id, accept: false) }
                    Button("Accept") { model.quickShare.answer(item.id, accept: true) }.buttonStyle(.borderedProminent)
                }
            case .receiving:
                Text("Receiving from \(item.sender)").font(.headline)
                ProgressView(value: Double(item.received), total: Double(max(item.total, 1)))
                HStack {
                    Text("\(item.received.formatted(.byteCount(style: .file))) of \(item.total.formatted(.byteCount(style: .file)))").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { model.quickShare.cancel(item.id) }
                }
            case .done:
                Text("Received from \(item.sender)").font(.headline)
                HStack {
                    Text(what).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    Spacer()
                    if !item.saved.isEmpty { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(item.saved); model.dismissQuickShare(item.id) } }
                    Button("Done") { model.dismissQuickShare(item.id) }
                }
            case .failed(let m):
                Text("Could not receive from \(item.sender)").font(.headline)
                HStack { Text(m).foregroundStyle(.secondary); Spacer(); Button("OK") { model.dismissQuickShare(item.id) } }
            case .withdrawn: EmptyView()
            }
        }
    }
}
