import Foundation
@testable import DatalyrSDK

/// The stored queue as a fresh launch would find it.
enum QueueOnDisk {
    static func events() -> [QueuedEvent] { QueueStore().load() }

    /// Queues made from here on start empty. They get a folder of their own: a queue left from
    /// an earlier test may still be sending, and its files have the same numbers.
    static func clear() {
        QueueStore.defaultFolder.map { try? FileManager.default.removeItem(at: $0) }
        QueueStore.folderForTesting = FileManager.default.temporaryDirectory
            .appendingPathComponent("datalyr-queue-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        DatalyrStorage.shared.removeValueSync(StorageKeys.eventQueue)
    }
}
