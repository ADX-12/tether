import Foundation

// Runs outside the sandbox, because a sandboxed app cannot replace itself. Only the app that contains this service can reach it.
// It takes nothing on trust from that app: it checks the signature itself and only ever replaces the app it sits in.
final class Updater: NSObject, NSXPCListenerDelegate, UpdaterService {
    func listener(_ l: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        c.exportedInterface = NSXPCInterface(with: UpdaterService.self); c.exportedObject = self; c.resume(); return true
    }

    func install(_ zip: FileHandle, version: String, signature: Data, reply: @escaping (String?) -> Void) {
        let caller = NSXPCConnection.current()?.processIdentifier ?? 0
        // Tether.app/Contents/XPCServices/Updater.xpc
        let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        do {
            guard caller > 0, app.pathExtension == "app" else { throw UpdateError("The updater is not inside Tether") }
            guard let d = try zip.read(upToCount: UpdatePackage.maxSize + 1), d.count <= UpdatePackage.maxSize else { throw UpdateError("The update could not be read") }
            try UpdatePackage.install(d, version: version, signature: signature, over: app)
            reopen(app, after: caller); reply(nil)
        } catch { reply(error.localizedDescription) }
    }

    /// In its own session, so it outlives this service.
    private func reopen(_ app: URL, after pid: pid_t) {
        let script = "i=0; while kill -0 \"$1\" 2>/dev/null && [ $i -lt 100 ]; do sleep 0.2; i=$((i+1)); done; exec /usr/bin/open \"$2\""
        let words: [String] = ["/bin/sh", "-c", script, "sh", String(pid), app.path]
        var args: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
        defer { args.forEach { free($0) } }
        var attr: posix_spawnattr_t?; posix_spawnattr_init(&attr); defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var child: pid_t = 0
        posix_spawn(&child, "/bin/sh", nil, &attr, &args, environ)
    }
}

let updater = Updater(), listener = NSXPCListener.service()
listener.delegate = updater
listener.resume()
