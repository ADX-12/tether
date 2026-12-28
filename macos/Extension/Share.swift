import AppKit
import UniformTypeIdentifiers

/// Runs inside Finder's Share menu and Quick Actions. Passes the chosen files to Tether, which does the sending.
@objc(TetherShareController)
final class TetherShareController: NSViewController {
    override func loadView() { view = NSView(frame: NSRect(x: 0, y: 0, width: 1, height: 1)) }
    override func beginRequest(with context: NSExtensionContext) { Handoff.run(context) }
}

/// The Quick Action has no window of its own.
@objc(TetherActionHandler)
final class TetherActionHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) { Handoff.run(context) }
}

enum Handoff {
    static func run(_ context: NSExtensionContext) {
        Task { @MainActor in
            do {
                var files: [URL] = []
                for p in (context.inputItems as? [NSExtensionItem] ?? []).flatMap({ $0.attachments ?? [] }) {
                    if let u = await file(p) { files.append(u) }
                }
                guard !files.isEmpty else { throw CocoaError(.fileNoSuchFile) }
                // …/Tether.app/Contents/PlugIns/TetherShare.appex
                let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                let how = NSWorkspace.OpenConfiguration()
                how.activates = false; how.addsToRecentItems = false
                _ = try await NSWorkspace.shared.open(files, withApplicationAt: app, configuration: how)
                await context.completeRequest(returningItems: nil)
            } catch { context.cancelRequest(withError: error) }
        }
    }

    private static func file(_ p: NSItemProvider) async -> URL? {
        await withCheckedContinuation { done in
            p.loadItem(forTypeIdentifier: UTType.fileURL.identifier) { item, _ in
                switch item {
                case let u as URL: done.resume(returning: u.isFileURL ? u : nil)
                case let d as Data: done.resume(returning: URL(dataRepresentation: d, relativeTo: nil).flatMap { $0.isFileURL ? $0 : nil })
                default: done.resume(returning: nil)
                }
            }
        }
    }
}
