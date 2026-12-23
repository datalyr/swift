import Foundation
@testable import DatalyrSDK

/// The stored queue as a fresh launch would find it.
enum QueueOnDisk {
    static func events() -> [QueuedEvent] { QueueStore().load() }

    static func clear() {
        QueueStore.defaultFolder.map { try? FileManager.default.removeItem(at: $0) }
        DatalyrStorage.shared.removeValueSync(StorageKeys.eventQueue)
    }
}
