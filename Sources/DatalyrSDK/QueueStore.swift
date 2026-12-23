import Foundation

/// The events waiting to be sent, one small file each, in Application Support.
///
/// Saving costs the same however long the queue is: only events that were added, changed or
/// removed since the last save are touched. (Up to 2.4.0 the whole queue was one UserDefaults
/// value, rewritten for every event.) A file that cannot be read costs one event, not all.
///
/// Not thread-safe: DatalyrEventQueue calls it under its save lock.
internal final class QueueStore {
    static let folderName = "com.datalyr.sdk"

    /// The part of an event that changes while it waits.
    private struct Mark: Equatable {
        let retryCount: Int
        let replayCount: Int
        let authRefusedSince: TimeInterval?
        init(_ event: QueuedEvent) {
            retryCount = event.retryCount
            replayCount = event.replayCount
            authRefusedSince = event.authRefusedSince
        }
    }

    private let folder: URL
    /// What is on disk, by queue number.
    private var saved: [Int: Mark] = [:]
    /// Bytes of each event, by queue number: of one that could not be written too, because
    /// it waits in memory.
    private(set) var sizes: [Int: Int] = [:]
    private(set) var totalSize = 0
    /// Files load() could not read.
    private var unreadable: [URL] = []
    /// The range of numbers seen by load(), files that could not be read included.
    private(set) var usedNumbers = QueueStore.firstNumber...QueueStore.firstNumber

    /// Test support: used in place of the folder in Application Support.
    static var folderForTesting: URL?

    static var defaultFolder: URL? {
        folderForTesting ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(folderName, isDirectory: true)
            // On a Mac, Application Support can be shared by several apps.
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "app", isDirectory: true)
            .appendingPathComponent("queue", isDirectory: true)
    }

    init(folder: URL? = QueueStore.defaultFolder) {
        self.folder = folder ?? FileManager.default.temporaryDirectory.appendingPathComponent("datalyr-queue", isDirectory: true)
    }

    /// The stored events in queue order.
    func load() -> [QueuedEvent] {
        saved = [:]
        sizes = [:]
        totalSize = 0
        unreadable = []
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        } catch {
            if FileManager.default.fileExists(atPath: folder.path) {
                // What is in there is unknown: far away from it, so nothing is overwritten.
                let free = Self.firstNumber + Int(Date().timeIntervalSince1970)
                usedNumbers = free...free
            }
            return []
        }
        let numbered = files.compactMap { file in Self.number(of: file).map { (number: $0, file: file) } }
        if let lowest = numbered.map(\.number).min(), let highest = numbered.map(\.number).max() {
            usedNumbers = lowest...highest
        }
        var events: [QueuedEvent] = []
        let decoder = JSONDecoder()
        for (number, file) in numbered.sorted(by: { $0.number < $1.number }) {
            guard let data = try? Data(contentsOf: file) else {
                unreadable.append(file) // now, maybe not at the next launch
                continue
            }
            guard var event = try? decoder.decode(QueuedEvent.self, from: data) else {
                try? FileManager.default.removeItem(at: file)
                continue
            }
            event.queueNumber = number
            saved[number] = Mark(event)
            setSize(data.count, number: number)
            events.append(event)
        }
        return events
    }

    /// Makes the disk match `queue`. Returns false if something could not be written; the
    /// next save tries it again.
    @discardableResult
    func save(_ queue: [QueuedEvent]) -> Bool {
        var complete = true
        var current = Set<Int>()
        current.reserveCapacity(queue.count)
        let encoder = JSONEncoder()
        for event in queue {
            current.insert(event.queueNumber)
            let mark = Mark(event)
            guard saved[event.queueNumber] != mark else { continue }
            // Foundation leaves temporary objects behind that a busy thread never frees.
            autoreleasepool {
                // An event that has no stored form is sent from memory; it does not make the
                // save incomplete, trying again would not help.
                guard let data = try? encoder.encode(event) else { return }
                setSize(data.count, number: event.queueNumber)
                if write(data, number: event.queueNumber) {
                    saved[event.queueNumber] = mark
                } else {
                    complete = false
                }
            }
        }
        for number in saved.keys where !current.contains(number) {
            try? FileManager.default.removeItem(at: url(number))
            if FileManager.default.fileExists(atPath: url(number).path) {
                complete = false
            } else {
                saved[number] = nil
            }
        }
        for number in sizes.keys where !current.contains(number) && saved[number] == nil {
            setSize(nil, number: number)
        }
        return complete
    }

    func removeUnreadable() {
        unreadable.forEach { try? FileManager.default.removeItem(at: $0) }
        unreadable = []
    }

    private func setSize(_ size: Int?, number: Int) {
        totalSize += (size ?? 0) - (sizes[number] ?? 0)
        sizes[number] = size
    }

    private func write(_ data: Data, number: Int) -> Bool {
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS) || os(tvOS) || os(watchOS)
        // Readable when iOS starts the app in the background while the phone is locked.
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        if (try? data.write(to: url(number), options: options)) != nil { return true }
        guard makeFolder() else { return false }
        return (try? data.write(to: url(number), options: options)) != nil
    }

    private func makeFolder() -> Bool {
        guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else { return false }
        // A phone restored from a backup must not send events this phone already sent.
        var root = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
        return true
    }

    // File names count up from here, so an event put back in front of the first still gets a
    // positive number.
    private static let firstNumber = 1_000_000_000

    private func url(_ number: Int) -> URL {
        folder.appendingPathComponent("\(number).json", isDirectory: false)
    }

    private static func number(of file: URL) -> Int? {
        guard file.pathExtension == "json" else { return nil }
        return Int(file.deletingPathExtension().lastPathComponent)
    }
}
