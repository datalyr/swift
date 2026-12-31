import Foundation

/// One period of background time asked of iOS, given back exactly once.
///
/// iOS ends an app that still holds background time when it runs out (about 30 seconds), so
/// the expiry handler gives it back even if the work is not done. `onExpiry` runs just before
/// that, for work that has to be finished first. It must be short: iOS is waiting.
internal final class BackgroundTime {
    private let lock = NSLock()
    private let endTask: (Int) -> Void
    private var taskId: Int?
    private var ended = false

    /// `begin` receives the expiry handler and returns the task id; `end` receives that id.
    init(begin: (@escaping () -> Void) -> Int, end: @escaping (Int) -> Void, onExpiry: @escaping () -> Void = {}) {
        endTask = end
        let id = begin {
            onExpiry()
            self.end()
        }
        // Expired before `begin` returned: end() had no id to give back yet.
        let alreadyEnded: Bool = lock.withLock {
            taskId = id
            return ended
        }
        if alreadyEnded { endTask(id) }
    }

    func end() {
        let id: Int? = lock.withLock {
            guard !ended else { return nil }
            ended = true
            return taskId
        }
        if let id = id { endTask(id) }
    }
}
