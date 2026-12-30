import SwiftUI
import TetherCore
import UserNotifications

@main
struct TetherApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        Window("Tether", id: "main") {
            RootView().environmentObject(model).frame(minWidth: 820, minHeight: 540)
        }
        .defaultSize(width: 1000, height: 660)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Quick Send…") { model.quickSend() }.keyboardShortcut("o")
                Button("Send Clipboard") { model.sendClipboard() }.keyboardShortcut("c", modifiers: [.command, .shift])
                Button("Pair a Device…") { model.beginPairing() }.keyboardShortcut("n")
            }
        }
        MenuBarExtra {
            MenuBarView().environmentObject(model)
        } label: {
            Image(systemName: !model.active.filter { $0.state == .active }.isEmpty ? "arrow.up.arrow.down.circle.fill"
                  : model.isOnline ? "link.circle.fill" : "link.circle")
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        #if UPDATETEST
        UpdateTest.run(); return
        #endif
        UNUserNotificationCenter.current().delegate = self
        NSApp.servicesProvider = self
        AppModel.shared.start()
    }

    // Closing the window keeps syncing from the menu bar.
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ n: Notification) { AppModel.shared.engine?.stop() }

    /// Files dropped on the Dock icon, or opened with Tether from Finder.
    func application(_ app: NSApplication, open urls: [URL]) {
        AppModel.shared.start()
        AppModel.shared.send(urls.filter(\.isFileURL))
    }

    /// Finder › right-click › Services › Send with Tether.
    @objc func sendFiles(_ pb: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        guard let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty else {
            error.pointee = "No files were selected."; return
        }
        AppModel.shared.start()
        AppModel.shared.send(urls)
    }

    nonisolated func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification) async -> UNNotificationPresentationOptions { [.banner] }
    nonisolated func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse) async {
        await MainActor.run { AppModel.shared.page = .transfers; AppModel.shared.showWindow() }
    }
}

struct MenuBarView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @State private var targeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                StatusDot(on: model.isOnline)
                VStack(alignment: .leading, spacing: 0) {
                    Text(model.peer?.name ?? "No device paired").font(.headline)
                    Text(model.peer == nil ? "Pair your phone to start" : model.isOnline ? "Connected" : "Offline").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            if model.peer == nil {
                Button("Pair a Device…") { open(); model.beginPairing() }.buttonStyle(.borderedProminent)
            } else {
                Label(targeted ? "Drop to send" : "Drop files here", systemImage: "tray.and.arrow.up")
                    .frame(maxWidth: .infinity, minHeight: 64)
                    .background(targeted ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05), in: .rect(cornerRadius: 10))
                    .foregroundStyle(.secondary)
                    .dropDestination(for: URL.self) { u, _ in model.send(u); return true } isTargeted: { targeted = $0 }
                HStack {
                    Button("Quick Send…") { model.quickSend() }.help("Control-Option-Command-S")
                    Button("Send Clipboard") { model.sendClipboard() }.help("Control-Option-Command-C")
                }
                ScreenButtons()
                ForEach(model.active.prefix(3)) { TransferRow(t: $0, compact: true) }
                if let c = model.snap.clips.first {
                    Divider()
                    Button { model.copy(c) } label: {
                        Label(c.text.trimmingCharacters(in: .whitespacesAndNewlines), systemImage: "doc.on.clipboard").lineLimit(1)
                    }.buttonStyle(.plain).help("Copy again")
                }
            }
            Divider()
            HStack {
                Button("Open Tether") { open() }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }.buttonStyle(.plain)
        }
        .padding(14).frame(width: 290)
        .onAppear { model.openMain = { openWindow(id: "main") } }
    }

    private func open() { openWindow(id: "main"); NSApp.activate() }
}
