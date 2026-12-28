import Foundation
import TetherCore

/// Receives for scripts/quick-share-check.mjs. The sender's name says how to answer.
func runQuickShare(_ dir: URL) -> Never {
    let r = QuickShareReceiver()
    r.folder = { (dir, {}) }
    r.onText = { t, link in print("TEXT \(link ? "link" : "text") \(t)") }
    r.onProblem = { if let p = $0 { print("PROBLEM \(p)") } else { print("PORT \(r.port)") } }
    r.onChange = { i in
        switch i.state {
        case .asking: print("ASK \(i.pin) \(i.total) \(i.sender)"); if !i.sender.contains("ignore") { r.answer(i.id, accept: !i.sender.contains("decline")) }
        case .receiving: if i.sender.contains("stop"), i.received > 0 { r.cancel(i.id) }
        case .done: print("DONE \(i.saved.map(\.lastPathComponent).joined(separator: "|"))")
        case .failed(let m): print("FAILED \(m)")
        case .withdrawn: print("WITHDRAWN")
        }
    }
    r.advertise(as: "Test Mac é")
    dispatchMain()
}
