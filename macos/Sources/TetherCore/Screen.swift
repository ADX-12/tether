import CoreGraphics
import Foundation
import IOKit.pwr_mgt

public enum ScreenAction: String { case lock, wake }

/// Locks this Mac or turns its display on. Each call checks the outcome, so the other device is told what really happened.
public enum ScreenControl {
    private static let queue = DispatchQueue(label: "tether.screen", qos: .userInitiated)

    public static func run(_ a: ScreenAction, done: @escaping (Result<String?, Error>) -> Void) {
        queue.async { done(Result { try a == .lock ? lock() : wake(); return nil }) }
    }

    public static var isLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    /// macOS has no public call for this. The lookup happens at run time, so if Apple removes it the phone gets an error instead of a crash.
    private static func lock() throws {
        if isLocked { return }
        let path = "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login"
        guard let lib = dlopen(path, RTLD_NOW), let f = dlsym(lib, "SACLockScreenImmediate") else {
            throw TetherError.message("This version of macOS does not let Tether lock the Mac")
        }
        _ = unsafeBitCast(f, to: (@convention(c) () -> Int32).self)()
        guard wait({ isLocked }) else { throw TetherError.message("The Mac did not lock") }
    }

    private static func wake() throws {
        var id = IOPMAssertionID(0)
        IOPMAssertionDeclareUserActivity("Tether: screen turned on from the phone" as CFString, kIOPMUserActiveLocal, &id)
        guard wait({ CGDisplayIsAsleep(CGMainDisplayID()) == 0 }) else { throw TetherError.message("The Mac's screen did not turn on") }
    }

    private static func wait(_ test: () -> Bool) -> Bool {
        for _ in 0..<30 { if test() { return true }; usleep(100_000) }
        return test()
    }
}
