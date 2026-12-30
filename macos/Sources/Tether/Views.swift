import CoreImage.CIFilterBuiltins
import ServiceManagement
import SwiftUI
import TetherCore

func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

struct StatusDot: View {
    let on: Bool
    var body: some View { Circle().fill(on ? .green : .secondary.opacity(0.5)).frame(width: 9, height: 9).accessibilityLabel(on ? "Online" : "Offline") }
}

struct Card<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            content
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .topLeading)
        .background(.background.secondary, in: .rect(cornerRadius: 12))
    }
}

struct ScreenButtons: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button { model.screen(.lock) } label: { Label("Lock Phone", systemImage: "lock") }
                Button { model.screen(.wake) } label: { Label("Wake Screen", systemImage: "sun.max") }
            }.disabled(!model.isOnline || model.screenBusy)
            if let n = model.screenNote { Text(n).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        }
    }
}

struct RootView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        NavigationSplitView {
            List(Page.allCases, selection: Binding(get: { model.page }, set: { if let p = $0 { model.page = p } })) { p in
                Label(p.rawValue, systemImage: p.icon).badge(p == .transfers ? model.active.count : 0).tag(p)
            }
            .navigationSplitViewColumnWidth(190)
        } detail: {
            VStack(spacing: 0) {
                if let p = model.problem {
                    Label(p, systemImage: "exclamationmark.triangle.fill").font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(10).background(.orange.opacity(0.18))
                }
                switch model.page {
                case .dashboard: DashboardView()
                case .clipboard: ClipboardView()
                case .files: BrowserView()
                case .transfers: TransfersView()
                case .folders: FoldersView()
                case .devices: DevicesView()
                case .settings: SettingsView()
                }
            }
            .navigationTitle(model.page.rawValue)
        }
        .sheet(isPresented: $model.showPairing, onDismiss: { model.engine?.endPairing(); model.pairing = .idle }) { PairingView() }
        .onAppear { model.openMain = { openWindow(id: "main") } }
    }
}

struct DashboardView: View {
    @EnvironmentObject var model: AppModel
    @State private var targeted = false

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                if let p = model.peer { device(p) } else { welcome }
                if model.peer != nil {
                    HStack(alignment: .top, spacing: 14) {
                        Card(title: "Recent clipboard") {
                            if model.snap.clips.isEmpty { hint("Text you copy on either device appears here.") }
                            ForEach(model.snap.clips.prefix(4)) { c in
                                Button { model.copy(c) } label: {
                                    HStack { Text(c.text.trimmingCharacters(in: .whitespacesAndNewlines)).lineLimit(1); Spacer(); Image(systemName: "doc.on.doc").foregroundStyle(.tertiary) }
                                        .contentShape(.rect)
                                }.buttonStyle(.plain).help("Copy again")
                            }
                        }
                        Card(title: model.active.isEmpty ? "Recent transfers" : "Transfers (\(model.active.count) pending)") {
                            if model.snap.transfers.isEmpty { hint("Drop files anywhere on this page to send them.") }
                            ForEach(Array((model.active + model.snap.transfers.filter(\.finished).reversed()).prefix(4))) { TransferRow(t: $0, compact: true) }
                        }
                    }
                }
            }.padding(20)
        }
        .overlay { if targeted { RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 3).padding(6) } }
        .dropDestination(for: URL.self) { u, _ in model.send(u); return true } isTargeted: { targeted = $0 && model.peer != nil }
    }

    private func hint(_ s: String) -> some View { Text(s).font(.callout).foregroundStyle(.secondary) }

    private var welcome: some View {
        VStack(spacing: 12) {
            Image(systemName: "laptopcomputer.and.iphone").font(.system(size: 52, weight: .light)).foregroundStyle(.tint)
            Text("Pair your Android phone").font(.title2.weight(.semibold))
            Text("Install Tether on the phone, join the same Wi-Fi, then scan a code. Nothing leaves your network.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 380)
            Button("Show Pairing Code") { model.beginPairing() }.buttonStyle(.borderedProminent).controlSize(.large)
        }.frame(maxWidth: .infinity).padding(.vertical, 90)
    }

    private func device(_ p: Peer) -> some View {
        let info = model.snap.online[p.id]
        return HStack(spacing: 16) {
            Image(systemName: "iphone").font(.system(size: 38, weight: .light)).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 4) {
                Text(p.name).font(.title2.weight(.semibold))
                HStack(spacing: 6) {
                    StatusDot(on: info != nil)
                    if let info { Text("Connected over \(info.via)") }
                    else if let d = p.lastSeen { Text("Offline, last connected \(d, format: .relative(presentation: .named))") }
                    else { Text("Offline") }
                }.foregroundStyle(.secondary)
                if let info, info.total > 0 {
                    ProgressView(value: Double(info.total - info.free), total: Double(info.total)).frame(maxWidth: 260)
                    Text("\(bytes(info.free)) free of \(bytes(info.total))").font(.caption).foregroundStyle(.secondary)
                }
                ScreenButtons().padding(.top, 6)
            }
            Spacer()
            VStack(alignment: .trailing) {
                Button { model.quickSend() } label: { Label("Quick Send", systemImage: "paperplane.fill") }.buttonStyle(.borderedProminent).controlSize(.large)
                Button("Send Clipboard") { model.sendClipboard() }.disabled(info == nil)
            }
        }.padding(20).background(.background.secondary, in: .rect(cornerRadius: 12))
    }
}

struct ClipboardView: View {
    @EnvironmentObject var model: AppModel
    @State private var confirmClear = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Toggle("Sync automatically", isOn: Binding(get: { model.snap.settings.autoClipboard }, set: { v in model.update { $0.autoClipboard = v } })).toggleStyle(.switch)
                Text(status).foregroundStyle(.secondary)
                Spacer()
                Button("Send Now") { model.sendClipboard() }.disabled(!model.isOnline)
                Button("Clear History") { confirmClear = true }.disabled(model.snap.clips.isEmpty)
            }.padding(14)
            if model.clipboardAccess != .allowed {
                HStack {
                    Text(model.clipboardAccess == .denied ? "macOS is blocking Tether from reading the clipboard." : "macOS asks each time Tether reads the clipboard. Choose Allow to sync quietly.")
                    Spacer()
                    Button("Open System Settings") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension")!) }
                }.padding(10).background(.orange.opacity(0.18))
            }
            Divider()
            if model.snap.clips.isEmpty {
                ContentUnavailableView("No clipboard history", systemImage: "doc.on.clipboard", description: Text("Copied text appears here and is stored encrypted on this Mac. Passwords marked private by password managers are skipped."))
            } else {
                List(model.snap.clips) { c in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(c.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(400)).lineLimit(3)
                            Text("\(c.source) · \(c.date, format: .relative(presentation: .named))\(c.html != nil ? " · formatted" : "")").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let u = URL(string: c.text), ["http", "https"].contains(u.scheme) { Button("Open") { NSWorkspace.shared.open(u) } }
                        Button("Copy") { model.copy(c) }
                        Button { model.engine?.removeClip(c.id) } label: { Image(systemName: "trash") }.help("Remove from history")
                    }.padding(.vertical, 4)
                }
            }
        }
        .confirmationDialog("Clear clipboard history on this Mac?", isPresented: $confirmClear) {
            Button("Clear History", role: .destructive) { model.engine?.removeClip(nil) }
        }
    }

    private var status: String {
        if !model.snap.settings.autoClipboard { return "Off" }
        return model.isOnline ? "Syncing with \(model.peer!.name)" : "Waiting for a connection"
    }
}

struct TransferRow: View {
    @EnvironmentObject var model: AppModel
    let t: Transfer
    var compact = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(color).frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(t.name).lineLimit(1).truncationMode(.middle)
                if t.state == .active, t.size > 0 { ProgressView(value: Double(min(t.done, t.size)), total: Double(t.size)) }
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(compact ? 1 : 2)
            }
            Spacer(minLength: 4)
            if t.state == .conflict {
                Menu("Choose") {
                    Button("Replace") { model.engine?.resolve(t.id, .overwrite) }
                    Button("Keep Both") { model.engine?.resolve(t.id, .rename) }
                    Button("Skip") { model.engine?.resolve(t.id, .skip) }
                }.fixedSize()
            } else if !t.finished {
                Button { model.engine?.cancel(t.id) } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(.secondary).help("Cancel")
            } else if !compact {
                if t.finalPath != nil { Button("Show in Finder") { model.reveal(t) } }
                if t.mine, t.state == .failed || t.state == .cancelled { Button("Retry") { model.engine?.retry(t.id) } }
            }
        }
    }

    private var icon: String {
        switch t.state {
        case .done: "checkmark.circle.fill"; case .failed: "exclamationmark.circle.fill"; case .conflict: "questionmark.circle.fill"
        case .cancelled, .skipped: "minus.circle"; case .queued: "clock"
        case .active: t.outgoing ? "arrow.up.circle" : "arrow.down.circle"
        }
    }
    private var color: Color { switch t.state { case .done: .green; case .failed: .red; case .conflict: .orange; default: .secondary } }
    private var detail: String {
        switch t.state {
        case .active:
            var s = "\(bytes(t.done)) of \(bytes(t.size))"
            if t.speed > 0 { s += " · \(bytes(Int64(t.speed)))/s" }
            if let l = t.secondsLeft { s += " · \(Duration.seconds(l.rounded(.up)).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow))) left" }
            return s
        case .queued: return t.note ?? "Waiting"
        case .done: return t.note ?? "\(t.outgoing ? "Sent" : "Received") · \(bytes(t.size))"
        case .conflict: return t.note ?? "Needs a decision"
        case .failed: return t.note ?? "Failed"
        case .cancelled: return t.note ?? "Cancelled"
        case .skipped: return t.note ?? "Skipped"
        }
    }
}

struct TransfersView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Group {
            if model.snap.transfers.isEmpty {
                ContentUnavailableView("No transfers", systemImage: "arrow.up.arrow.down", description: Text("Drop files here or use Quick Send."))
            } else {
                List {
                    if !model.active.isEmpty { Section("Pending") { ForEach(model.active) { TransferRow(t: $0).padding(.vertical, 3) } } }
                    let done = model.snap.transfers.filter(\.finished)
                    if !done.isEmpty { Section("Finished") { ForEach(done.reversed()) { TransferRow(t: $0).padding(.vertical, 3) } } }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .dropDestination(for: URL.self) { u, _ in model.send(u); return true }
        .toolbar {
            Button("Clear Finished") { model.engine?.clearFinished() }.disabled(!model.snap.transfers.contains(where: \.finished))
            Button { model.quickSend() } label: { Label("Quick Send", systemImage: "paperplane") }
        }
    }
}

struct FoldersView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Group {
            if model.snap.folders.isEmpty {
                ContentUnavailableView {
                    Label("Nothing is shared", systemImage: "folder.badge.plus")
                } description: { Text("Add Downloads, Documents or any other folder. Paired devices can browse, change and delete files inside it, and nothing else.") }
                actions: { Button("Add Folder…") { model.addSharedFolder() }.buttonStyle(.borderedProminent) }
            } else {
                List(model.snap.folders) { f in
                    HStack {
                        Label(f.name, systemImage: "folder.fill")
                        Spacer()
                        Text((try? model.engine?.files.url(of: f.id).path) ?? "Missing").foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                        Button("Stop Sharing") { model.removeSharedFolder(f.id) }
                    }.padding(.vertical, 3)
                }
            }
        }
        .toolbar { Button { model.addSharedFolder() } label: { Label("Add Folder", systemImage: "plus") } }
    }
}

struct DevicesView: View {
    @EnvironmentObject var model: AppModel
    @State private var removing: Peer?
    var body: some View {
        Group {
            if model.snap.peers.isEmpty {
                ContentUnavailableView { Label("No devices", systemImage: "iphone") } description: { Text("Pair your phone to get started.") }
                actions: { Button("Show Pairing Code") { model.beginPairing() }.buttonStyle(.borderedProminent) }
            } else {
                List(model.snap.peers) { p in
                    HStack {
                        StatusDot(on: model.snap.online[p.id] != nil)
                        VStack(alignment: .leading) {
                            Text(p.name)
                            if model.snap.online[p.id] != nil { Text("Online").font(.caption).foregroundStyle(.secondary) }
                            else if let d = p.lastSeen { Text("Last connected \(d, format: .relative(presentation: .named))").font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        if model.snap.peers.count > 1 {
                            Button(model.peer?.id == p.id ? "Selected" : "Select") { model.chosenPeer = p.id }.disabled(model.peer?.id == p.id)
                        }
                        Button("Remove…") { removing = p }
                    }.padding(.vertical, 4)
                }
            }
        }
        .toolbar { Button { model.beginPairing() } label: { Label("Pair a Device", systemImage: "plus") } }
        .confirmationDialog("Remove \(removing?.name ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { p in
            Button("Remove Device", role: .destructive) { model.engine?.forget(p.id) }
        } message: { _ in
            Text("Its access ends now and its pending transfers are deleted. To use it again, pair it again."
                 + (model.snap.relay == nil ? "" : " If the device was lost, also change the relay account's password in Firebase and set up the relay again."))
        }
    }
}

struct PairingView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        VStack(spacing: 16) {
            switch model.pairing {
            case .showing(let link):
                Text("Scan with Tether on your phone").font(.title3.weight(.semibold))
                if let q = qr(link) {
                    Image(nsImage: q).interpolation(.none).resizable().frame(width: 230, height: 230).padding(12).background(.white, in: .rect(cornerRadius: 12))
                }
                Text("Both devices must be on the same Wi-Fi. The code works once, for 5 minutes.").font(.callout).foregroundStyle(.secondary)
                HStack {
                    Button(copied ? "Copied" : "Copy as Text") {
                        // Marked private so this app and clipboard managers leave the secret alone.
                        let pb = NSPasteboard.general
                        pb.clearContents(); pb.setString(link, forType: .string)
                        pb.setString("", forType: .init("org.nspasteboard.ConcealedType")); copied = true
                    }
                    Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                }
            case .confirm(let name, let code):
                Text("Pair with \(name)?").font(.title3.weight(.semibold))
                Text(code.prefix(3) + " " + code.suffix(3)).font(.system(size: 42, weight: .medium, design: .rounded).monospacedDigit())
                Text("Check that your phone shows the same number, and confirm there too.").foregroundStyle(.secondary).multilineTextAlignment(.center)
                HStack {
                    Button("Cancel", role: .cancel) { model.engine?.confirmPairing(false); dismiss() }.keyboardShortcut(.cancelAction)
                    Button("The Numbers Match") { model.pairing = .waiting(name); model.engine?.confirmPairing(true) }.buttonStyle(.borderedProminent)
                }
            case .waiting(let name):
                ProgressView()
                Text("Confirm on \(name)").font(.title3.weight(.semibold))
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            case .done(let name):
                Image(systemName: "checkmark.circle.fill").font(.system(size: 46)).foregroundStyle(.green)
                Text("\(name) is paired").font(.title3.weight(.semibold))
                Text(model.snap.folders.isEmpty ? "Next, choose which Mac folders it can browse." : "You can now copy, send and browse between both devices.").foregroundStyle(.secondary)
                HStack {
                    if model.snap.folders.isEmpty { Button("Choose Folders…") { model.page = .folders; dismiss() } }
                    Button("Done") { dismiss() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                }
            case .failed(let m):
                Image(systemName: "xmark.circle.fill").font(.system(size: 46)).foregroundStyle(.red)
                Text("Not paired").font(.title3.weight(.semibold)); Text(m).foregroundStyle(.secondary)
                HStack { Button("Close") { dismiss() }; Button("Try Again") { model.beginPairing() }.buttonStyle(.borderedProminent) }
            case .idle: ProgressView()
            }
        }.padding(28).frame(width: 400).frame(minHeight: 250)
    }

    private func qr(_ s: String) -> NSImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(s.utf8); f.correctionLevel = "M"
        guard let o = f.outputImage else { return nil }
        let rep = NSCIImageRep(ciImage: o), img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }
}

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @State private var name = ""
    @State private var address = ""
    @State private var relaySetup = false
    @State private var login = SMAppService.mainApp.status == .enabled
    private let kinds = [("received", "File received"), ("completed", "File sent"), ("failed", "Transfer failed"), ("connected", "Device connected"),
                         ("disconnected", "Device disconnected"), ("clipboard", "Clipboard received"), ("resumed", "Transfers resumed")]

    private func bind<T>(_ k: WritableKeyPath<TetherCore.Settings, T>) -> Binding<T> {
        Binding(get: { model.snap.settings[keyPath: k] }, set: { v in model.update { $0[keyPath: k] = v } })
    }

    var body: some View {
        Form {
            Section("General") {
                TextField("This Mac's name", text: $name).onSubmit { let n = name.trimmingCharacters(in: .whitespaces); if !n.isEmpty { model.update { $0.deviceName = n } } }
                Picker("Appearance", selection: bind(\.theme)) { Text("System").tag("system"); Text("Light").tag("light"); Text("Dark").tag("dark") }
                Toggle("Open at login", isOn: Binding(get: { login }, set: { on in
                    do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch { model.problem = error.localizedDescription }
                    login = SMAppService.mainApp.status == .enabled
                }))
            }
            Section("Clipboard") {
                Toggle("Sync automatically", isOn: bind(\.autoClipboard))
                Picker("Keep at most", selection: bind(\.clipLimit)) { ForEach([10, 50, 100, 500], id: \.self) { Text("\($0) items").tag($0) } }
                Picker("Delete after", selection: bind(\.clipDays)) { Text("1 day").tag(1); Text("7 days").tag(7); Text("30 days").tag(30); Text("Never").tag(0) }
            }
            Section("Transfers") {
                LabeledContent("Save received files to") {
                    HStack {
                        Text(model.snap.settings.downloadBookmark.flatMap(Bookmarks.resolve)?.lastPathComponent ?? "Downloads/Tether").foregroundStyle(.secondary)
                        Button("Change…") { model.chooseDownloadFolder() }
                    }
                }
                Picker("Largest file", selection: bind(\.maxTransferMB)) { Text("No limit").tag(0); Text("100 MB").tag(100); Text("1 GB").tag(1024); Text("10 GB").tag(10240) }
            }
            Section("Quick Share") {
                Toggle("Receive from Android's Quick Share", isOn: Binding(get: { model.snap.settings.quickShare ?? true }, set: { v in model.update { $0.quickShare = v } }))
                Text("On the phone, choose Share > Quick Share and pick \(model.snap.settings.deviceName). Both must be on the same Wi-Fi. Anyone on it can see this Mac's name, but nothing is saved until you accept.")
                    .font(.caption).foregroundStyle(.secondary)
                if let p = model.quickShareProblem { Text(p).foregroundStyle(.red) }
            }
            Section("Finder") {
                LabeledContent("Share menu and Quick Actions") {
                    Button("Open System Settings…") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!) }
                }
                Text("If Tether is missing when you right-click a file, turn it on there under Extensions.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Connection") {
                Toggle("Let paired devices connect automatically", isOn: bind(\.autoConnect))
                TextField("Extra address", text: $address, prompt: Text("VPN address, optional"))
                    .onSubmit { model.update { $0.extraAddress = address } }
                Text("The phone also tries this address when Wi-Fi discovery fails, for example over a VPN such as Tailscale.").font(.caption).foregroundStyle(.secondary)
                LabeledContent("Listening on port", value: "\(model.engine?.port ?? 0)")
            }
            Section("Lock and wake") {
                Toggle("Let paired devices lock this Mac and turn on its screen", isOn: Binding(get: { model.snap.settings.remoteScreen ?? true }, set: { v in model.update { $0.remoteScreen = v } }))
                Text("Unlocking always needs your password or Touch ID here. A Mac that is asleep cannot be reached. To stay reachable while plugged in, turn on Prevent automatic sleeping when the display is off in System Settings > Battery > Options.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Relay for different networks") {
                if let r = model.snap.relay {
                    LabeledContent("Status") {
                        Text(model.snap.relayProblem ?? "Ready").foregroundStyle(model.snap.relayProblem == nil ? Color.secondary : .red)
                    }
                    Picker("Largest file over the relay", selection: Binding(get: { r.maxMB }, set: { v in var c = r; c.maxMB = v; model.engine?.setRelay(c) })) {
                        Text("10 MB").tag(10); Text("100 MB").tag(100); Text("500 MB").tag(500); Text("No limit").tag(0)
                    }
                    Button("Turn Off Relay") { model.engine?.setRelay(nil) }
                } else {
                    Text("Off. When on, encrypted data passes through your own Firebase project whenever the devices are on different networks.").foregroundStyle(.secondary)
                    Button("Set Up Relay…") { relaySetup = true }
                }
            }
            Section("Notifications") {
                ForEach(kinds, id: \.0) { k, label in
                    Toggle(label, isOn: Binding(get: { !model.snap.settings.mutedNotifications.contains(k) },
                                                set: { on in model.update { if on { $0.mutedNotifications.remove(k) } else { $0.mutedNotifications.insert(k) } } }))
                }
            }
            Section("Shortcuts") {
                LabeledContent("Send clipboard from anywhere", value: "⌃⌥⌘C")
                LabeledContent("Quick Send from anywhere", value: "⌃⌥⌘S")
            }
            AboutSection()
        }
        .formStyle(.grouped)
        .sheet(isPresented: $relaySetup) { RelaySetupView() }
        .onAppear { name = model.snap.settings.deviceName; address = model.snap.settings.extraAddress }
    }
}

struct RelaySetupView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var database = ""
    @State private var email = ""
    @State private var password = ""
    @State private var config: RelayConfig?
    @State private var busy = false
    @State private var copied = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(config == nil ? "Sign in to your Firebase project" : "Publish the security rules").font(.title3.weight(.semibold))
            if let config {
                Text("Paste these rules in the Firebase console under Realtime Database > Rules, and choose Publish. They allow only this account.").foregroundStyle(.secondary)
                ScrollView { Text(config.rules).font(.system(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(10) }
                    .frame(height: 190).background(.background.secondary, in: .rect(cornerRadius: 8))
                Button(copied ? "Copied" : "Copy Rules") { model.pasteboard.write(config.rules, html: nil); copied = true }
            } else {
                Text("The setup guide in docs/FIREBASE.md shows where to find each value. The password is used once and not stored.").foregroundStyle(.secondary)
                Form {
                    TextField("Web API key", text: $key)
                    TextField("Database URL", text: $database, prompt: Text("https://….firebaseio.com"))
                    TextField("Account email", text: $email)
                    SecureField("Account password", text: $password)
                }
            }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(config == nil ? "Sign In" : "Test and Turn On") { next() }.keyboardShortcut(.defaultAction)
                    .disabled(busy || (config == nil && [key, database, email, password].contains { $0.trimmingCharacters(in: .whitespaces).isEmpty }))
            }
        }.padding(24).frame(width: 480)
    }

    private func next() {
        busy = true; error = nil
        Task {
            do {
                if let config {
                    try await RelayClient.test(config)
                    model.engine?.setRelay(config)
                    dismiss()
                } else {
                    func t(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
                    config = try await RelayClient.signIn(apiKey: t(key), database: t(database), email: t(email), password: password)
                    password = ""
                }
            } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}

struct AboutSection: View {
    @ObservedObject var updates = AppUpdate.shared
    private let published = Bundle.main.object(forInfoDictionaryKey: "TetherPublished") as? String ?? ""
    private let news = Bundle.main.object(forInfoDictionaryKey: "TetherNews") as? String ?? ""

    var body: some View {
        Section("About") {
            LabeledContent("Version", value: updates.version)
            LabeledContent("Published") {
                if let d = try? Date(published, strategy: .iso8601.year().month().day()) { Text(d, format: .dateTime.day().month(.wide).year()) } else { Text(published) }
            }
            LabeledContent("What's new") { Text(news).multilineTextAlignment(.trailing) }
            LabeledContent("Updates") {
                HStack {
                    if updates.busy { ProgressView().controlSize(.small) }
                    if let r = updates.available {
                        Text(updates.busy ? "Installing version \(r.version)" : "Version \(r.version) is available")
                        if r.package == nil { Button("Download…") { NSWorkspace.shared.open(r.page) }.buttonStyle(.borderedProminent) }
                        else { Button("Install and Reopen") { updates.install() }.buttonStyle(.borderedProminent).disabled(updates.busy) }
                    } else {
                        Text(updates.status).foregroundStyle(.secondary)
                        Button("Check Now") { updates.check() }.disabled(updates.busy)
                    }
                }
            }
            if let r = updates.available, let e = updates.error {
                HStack(alignment: .firstTextBaseline) {
                    Label(e, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Spacer()
                    Button("Download Instead…") { NSWorkspace.shared.open(r.page) }
                }
            }
            Text("Developed by Apurva Donde").foregroundStyle(.secondary).frame(maxWidth: .infinity)
        }
    }
}

@MainActor final class AppUpdate: ObservableObject {
    static let shared = AppUpdate()
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    @Published var available: Release?
    @Published var status = ""
    @Published var error: String?
    @Published var busy = false

    func check() {
        busy = true; status = ""; error = nil
        Task {
            do { let r = try await Release.latest(); available = r.isNewer(than: version) ? r : nil; status = "You have the latest version" }
            catch { status = "Could not check. Try again later" }
            busy = false
        }
    }

    func install() {
        guard let r = available else { return }
        busy = true; error = nil
        Task {
            do { try await r.install(); NSApp.terminate(nil) }
            catch { self.error = error.localizedDescription; busy = false }
        }
    }
}
