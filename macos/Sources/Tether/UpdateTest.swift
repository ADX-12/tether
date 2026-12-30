#if UPDATETEST
import AppKit
import SwiftUI
import TetherCore

/// Test-only build (`-Xswiftc -DUPDATETEST`): updates itself from a local server and reports to it. Never starts syncing.
@MainActor enum UpdateTest {
    static func run() {
        let base = Bundle.main.object(forInfoDictionaryKey: "TetherTestServer") as! String
        func tell(_ path: String, _ body: Data = Data()) async {
            var r = URLRequest(url: URL(string: base + path)!); r.httpMethod = "POST"; r.httpBody = body
            _ = try? await URLSession.shared.data(for: r)
        }
        let u = AppUpdate.shared
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: Form { AboutSection() }.formStyle(.grouped).frame(width: 640, height: 400))
        w.orderFront(nil)
        func shoot(_ name: String) async {
            try? await Task.sleep(for: .seconds(0.7))
            let v = w.contentView!, r = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
            v.cacheDisplay(in: v.bounds, to: r)
            await tell("/shot/\(name)", r.representation(using: .png, properties: [:])!)
        }
        Task {
            await tell("/started/\(u.version)")
            u.check(); while u.busy { try? await Task.sleep(for: .seconds(0.1)) }
            guard u.available != nil else { await tell("/latest/\(u.version)"); NSApp.terminate(nil); return }
            await shoot("available")
            u.install(); while u.busy { try? await Task.sleep(for: .seconds(0.1)) }
            await tell("/error", Data((u.error ?? "").utf8)); await shoot("error"); NSApp.terminate(nil)
        }
    }
}
#endif
