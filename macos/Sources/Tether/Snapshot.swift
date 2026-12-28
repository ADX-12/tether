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
            func item(_ files: [String], _ links: Int, _ state: QuickShareItem.State, _ got: Int64 = 0) -> QuickShareItem {
                var i = QuickShareItem(sender: "Pixel 9", pin: "4821", files: files, texts: 0, links: links, total: files.isEmpty ? 0 : 48_200_000)
                i.state = state; i.received = got; i.saved = files.map { URL(fileURLWithPath: "/tmp/" + $0) }; return i
            }
            AppModel.shared.quickShares = [item(["Holiday at the beach 2026.mp4"], 0, .asking), item([], 1, .asking), item(["a", "b"], 0, .receiving, 21_000_000),
                                           item(["IMG_2041.jpg"], 0, .done), item(["a"], 0, .failed("The connection was lost"))]
            let shares = NSHostingView(rootView: QuickShareList().environmentObject(AppModel.shared).background(Color(nsColor: .windowBackgroundColor)))
            shares.frame.size = shares.fittingSize
            let sw = NSWindow(contentRect: shares.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            sw.isReleasedWhenClosed = false; sw.contentView = shares; sw.orderFront(nil); await pause(1)
            if let r = shares.bitmapImageRepForCachingDisplay(in: shares.bounds) {
                shares.cacheDisplay(in: shares.bounds, to: r)
                try? r.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent("shares.png"))
            }
            sw.close(); AppModel.shared.quickShares = []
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
