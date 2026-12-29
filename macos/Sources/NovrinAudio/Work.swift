import AudioCore
import Foundation
import Observation

/// Tells a long work on another thread to stop, and tells how far it is.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var x = 0.0, stopped = false
    var part: Double { lock.withLock { x } }
    var isStopped: Bool { lock.withLock { stopped } }
    func stop() { lock.withLock { stopped = true } }
    /// False when it shall stop.
    func step(_ p: Double) -> Bool { lock.withLock { x = p; return !stopped } }
}
/// One long work that the window shows.
@MainActor @Observable final class Busy {
    let title: String
    var part = 0.0
    @ObservationIgnored let flag = Flag()
    init(_ title: String) { self.title = title }
}
func reason(_ e: any Error) -> String { (e as? Trouble)?.text ?? e.localizedDescription }
