#if SNAPSHOT
import AppKit
import SwiftUI
import TetherCore

/// Test-only build (`-Xswiftc -DSNAPSHOT`): pairs by itself with a test phone and saves pictures of each page.
@MainActor enum Snapshots {
    static let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TETHER_SNAP"]!)
    static func engine() throws -> Engine { try Engine(dir: dir.appendingPathComponent("state"), vault: MemoryVault()) }

    static func run() {
        Task { @MainActor in
            let m = AppModel.shared
            func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
            func shoot(_ name: String) {
                guard let w = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true }) else { return }
                let v = (w.attachedSheet ?? w).contentView!
                let r = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
                NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: r)
                w.effectiveAppearance.performAsCurrentDrawingAppearance { NSColor.windowBackgroundColor.setFill(); v.bounds.fill() }
                NSGraphicsContext.restoreGraphicsState()
                v.cacheDisplay(in: v.bounds, to: r)
                try? r.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent(name + ".png"))
            }
            await pause(2); shoot("welcome")
            let about = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 330), styleMask: [.titled], backing: .buffered, defer: false)
            about.isReleasedWhenClosed = false
            about.contentView = NSHostingView(rootView: Form { AboutSection() }.formStyle(.grouped).frame(width: 640, height: 330))
            about.orderFront(nil); await pause(1)
            if let v = about.contentView, let r = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                v.cacheDisplay(in: v.bounds, to: r)
                try? r.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent("about.png"))
            }
            about.close()
            m.beginPairing(); await pause(1.5); shoot("pair")
            if case .showing(let l) = m.pairing { try? l.write(to: dir.appendingPathComponent("link"), atomically: true, encoding: .utf8) }
            while true { if case .confirm = m.pairing { break }; await pause(0.2) }
            await pause(0.5); shoot("confirm")
            m.engine?.confirmPairing(true)
            while !m.isOnline { await pause(0.2) }
            await pause(1); shoot("paired"); m.showPairing = false
            try? m.engine?.files.add(dir)
            for u in (try? FileManager.default.contentsOfDirectory(at: dir.appendingPathComponent("send"), includingPropertiesForKeys: nil)) ?? [] { m.send([u]) }
            await pause(2.5)
            for p in Page.allCases { m.page = p; await pause(1.3); shoot(p.rawValue) }
            m.page = .files; await pause(1); NotificationCenter.default.post(name: .init("SnapshotOpenRoot"), object: nil); await pause(1.5); shoot("browse")
            m.update { $0.theme = "dark" }; m.page = .dashboard; await pause(1); shoot("dark")
            try? "done".write(to: dir.appendingPathComponent("finished"), atomically: true, encoding: .utf8)
            await pause(1); NSApp.terminate(nil)
        }
    }
}
#endif
