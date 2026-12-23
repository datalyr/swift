import Foundation

/// The dead-letter store and the dropped-event counts, behind ONE lock (review).
///
/// Both are read-modify-write over UserDefaults. Before, two concurrent dead-letter writes
/// could each read the same list and the second write would lose the first's event, and a
/// slower count write could store an older total last. Every operation here runs whole
/// under `lock` with synchronous storage access, so nothing is lost and a count never goes
/// down. One instance per process, because the storage keys are process-wide.
internal final class QueueLedger {
    static let shared = QueueLedger()

    private let lock = NSLock()
    private let storage = DatalyrStorage.shared

    init() {}

    /// Under the lock, and freeing what decoding the store leaves behind: with a full queue
    /// this runs for every event, on threads that may not free it by themselves for a while.
    private func locked<T>(_ body: () -> T) -> T {
        lock.withLock { autoreleasepool(invoking: body) }
    }

    static func dropCountKey(_ reason: DatalyrEventQueue.DropReason) -> String {
        "dropped_events_\(reason.rawValue)"
    }

    // MARK: Drop counts

    /// Adds `n` to the stored count for `reason` and returns the new total.
    @discardableResult
    func countDrop(_ reason: DatalyrEventQueue.DropReason, _ n: Int = 1) -> Int {
        locked {
            let key = Self.dropCountKey(reason)
            let total = Int(storage.getDoubleSync(key) ?? 0) + max(n, 0)
            storage.setDoubleSync(key, value: Double(total))
            return total
        }
    }

    func dropCounts() -> [String: Int] {
        locked {
            var out: [String: Int] = [:]
            for reason in DatalyrEventQueue.DropReason.allCases {
                if let n = storage.getDoubleSync(Self.dropCountKey(reason)), n > 0 { out[reason.rawValue] = Int(n) }
            }
            return out
        }
    }

    // MARK: Dead-letter store

    /// Appends `event`. Over `capacity` or `maxBytes`, drops the oldest entry for which
    /// `isCritical` is false (else the oldest), and counts each drop as `dead_letter_full`. Returns how many
    /// entries were dropped.
    @discardableResult
    func appendDeadLetter(_ event: QueuedEvent, capacity: Int, maxBytes: Int = .max, isCritical: (QueuedEvent) -> Bool) -> Int {
        locked {
            var dl = storage.getCodableArraySync(StorageKeys.deadLetterQueue, type: QueuedEvent.self) ?? []
            dl.append(event)
            let encoder = JSONEncoder()
            var entries = dl.map { (event: $0, data: (try? encoder.encode($0)) ?? Data()) }
            var bytes = entries.reduce(0) { $0 + $1.data.count }
            var overflow = 0
            while entries.count > capacity || (bytes > maxBytes && entries.count > 1) {
                let idx = entries.firstIndex(where: { !isCritical($0.event) }) ?? 0
                bytes -= entries.remove(at: idx).data.count
                overflow += 1
            }
            // An event that has no stored form cannot be kept (it is empty here).
            storage.setEncodedArraySync(StorageKeys.deadLetterQueue, elements: entries.map(\.data).filter { !$0.isEmpty })
            if overflow > 0 {
                let key = Self.dropCountKey(.deadLetterFull)
                storage.setDoubleSync(key, value: Double(Int(storage.getDoubleSync(key) ?? 0) + overflow))
            }
            return overflow
        }
    }

    func deadLetterEntries() -> [QueuedEvent] {
        locked { storage.getCodableArraySync(StorageKeys.deadLetterQueue, type: QueuedEvent.self) ?? [] }
    }

    /// Removes these entries, keeping any added since they were read, also one that is back
    /// for the same event (it carries a higher replay count).
    func removeDeadLetters(_ entries: [QueuedEvent]) {
        guard !entries.isEmpty else { return }
        let replays = Dictionary(entries.map { ($0.payload.eventId, $0.replayCount) }, uniquingKeysWith: max)
        locked {
            var dl = storage.getCodableArraySync(StorageKeys.deadLetterQueue, type: QueuedEvent.self) ?? []
            dl.removeAll { entry in replays[entry.payload.eventId].map { entry.replayCount <= $0 } ?? false }
            storage.setCodableArraySync(StorageKeys.deadLetterQueue, value: dl)
        }
    }
}
