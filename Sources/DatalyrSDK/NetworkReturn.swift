import Foundation
import Network

/// Tells when the phone's network comes back. Runs only while a failed install look-up is
/// waiting to be asked again; otherwise nothing is watched.
internal final class NetworkReturn {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.datalyr.network-return")
    /// Which start() is current, so a late callback of an earlier one is ignored. 0 = stopped.
    private var run = 0
    private var runs = 0
    private var monitor: NWPathMonitor?
    /// nil = not known yet.
    private var online: Bool?
    private var onReturn: (() -> Void)?

    /// Whether start() watches the real network. Tests turn it off and call update(online:).
    var watchesRealNetwork = true

    /// Starts watching, for at most `seconds`. `offline` says that the last request failed
    /// because there was no network: a network that is there now has then come back already.
    /// `onReturn` is called every time the network comes back.
    func start(offline: Bool, seconds: TimeInterval, onReturn: @escaping () -> Void) {
        let (started, isBack): (Int?, Bool) = lock.withLock {
            self.onReturn = onReturn
            // Already watching: no new report will come for a network that is already there.
            if run != 0 { return (nil, offline && online == true) }
            runs += 1
            run = runs
            online = offline ? false : nil
            return (run, false)
        }
        if isBack { onReturn() }
        guard let current = started else { return }
        queue.asyncAfter(wallDeadline: .now() + seconds) { [weak self] in self?.stop(onlyRun: current) }
        guard watchesRealNetwork else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            self?.update(online: path.status == .satisfied, run: current)
        }
        let isCurrent: Bool = lock.withLock {
            guard run == current else { return false }
            self.monitor = monitor
            return true
        }
        if isCurrent { monitor.start(queue: queue) }
    }

    func stop() { stop(onlyRun: nil) }

    private func stop(onlyRun: Int?) {
        let stopped: NWPathMonitor? = lock.withLock {
            if let onlyRun = onlyRun, onlyRun != run { return nil }
            run = 0
            online = nil
            onReturn = nil
            defer { monitor = nil }
            return monitor
        }
        stopped?.cancel()
    }

    /// The network's state as just reported. Ignored while stopped.
    func update(online isOnline: Bool) { update(online: isOnline, run: nil) }

    private func update(online isOnline: Bool, run reporting: Int?) {
        let call: (() -> Void)? = lock.withLock {
            guard run != 0, reporting == nil || reporting == run else { return nil }
            let cameBack = isOnline && online == false
            online = isOnline
            return cameBack ? onReturn : nil
        }
        call?()
    }

    var isWatching: Bool { lock.withLock { run != 0 } }

    /// True only when the network is known to be away.
    var isKnownOffline: Bool { lock.withLock { online == false } }
}
