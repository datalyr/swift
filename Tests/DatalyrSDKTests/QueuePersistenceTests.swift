import XCTest
@testable import DatalyrSDK

/// What is on disk is what survives when the app is closed, so it must match the queue in
/// memory after every call.
final class QueuePersistenceTests: XCTestCase {

    override func setUp() async throws {
        try await super.setUp()
        IngestStub.reset()
        DatalyrHTTPClient.protocolClassesForTesting = [IngestStub.self]
        await clearStorage()
    }

    override func tearDown() async throws {
        DatalyrHTTPClient.protocolClassesForTesting = nil
        IngestStub.reset()
        await clearStorage()
        try await super.tearDown()
    }

    private func clearStorage() async {
        await DatalyrStorage.shared.removeValue(StorageKeys.eventQueue)
        await DatalyrStorage.shared.removeValue(StorageKeys.deadLetterQueue)
    }

    private func offlineQueue() -> DatalyrEventQueue {
        let client = DatalyrHTTPClient(endpoint: "https://ingest.example.invalid/track",
                                       config: HTTPClientConfig(apiKey: "dk_fake"))
        let queue = DatalyrEventQueue(httpClient: client, config: QueueConfig(flushInterval: 3600),
                                      startsNetworkMonitor: false)
        queue.setOnlineStatus(false)
        return queue
    }

    private func payload(_ id: String = UUID().uuidString) -> EventPayload {
        EventPayload(workspaceId: "", visitorId: "v", anonymousId: "a", sessionId: "s",
                     eventId: id, eventName: "signup")
    }

    private func savedIds() async -> [String] {
        (await DatalyrStorage.shared.getCodableArray(StorageKeys.eventQueue, type: QueuedEvent.self) ?? [])
            .map(\.payload.eventId)
    }

    /// 200 events tracked at once: a slow save of an older queue must not land last.
    func testEveryEventIsOnDiskAfterManyEnqueuesAtOnce() async throws {
        for round in 0..<20 {
            await clearStorage()
            let queue = offlineQueue()
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<200 { group.addTask { await queue.enqueue(self.payload()) } }
            }
            let saved = await savedIds()
            XCTAssertEqual(saved.count, 200, "round \(round)")
            XCTAssertEqual(queue.getStats().queueSize, 200, "round \(round)")
        }
    }

    /// An event tracked while the saved queue is still being read must not replace it.
    func testAnEventTrackedDuringStartKeepsTheSavedQueue() async throws {
        let backlog = (0..<300).map { "backlog_\($0)" }
        for round in 0..<20 {
            await DatalyrStorage.shared.setCodableArray(StorageKeys.eventQueue,
                                                        value: backlog.map { QueuedEvent(payload: payload($0)) })
            let queue = offlineQueue()
            await queue.enqueue(payload("new"))

            let saved = await savedIds()
            XCTAssertEqual(saved, backlog + ["new"], "round \(round)")
            XCTAssertEqual(queue.getStats().queueSize, 301, "round \(round)")
        }
    }

    /// One entry that cannot be read costs that entry, not the queue.
    func testADamagedEntryDoesNotCostTheOthers() async throws {
        let good = try JSONEncoder().encode([payload("one"), payload("two")].map { QueuedEvent(payload: $0) })
        var entries = try XCTUnwrap(JSONSerialization.jsonObject(with: good) as? [Any])
        entries.insert(["payload": "damaged"], at: 1)
        await DatalyrStorage.shared.setData(StorageKeys.eventQueue,
                                            value: try JSONSerialization.data(withJSONObject: entries))
        let queue = offlineQueue()
        await queue.waitForInitialization()
        XCTAssertEqual(queue.getStats().queueSize, 2)
    }

    func testClearLeavesNothingOnDisk() async throws {
        let queue = offlineQueue()
        await queue.enqueue(payload())
        await queue.clear()
        let saved = await savedIds()
        XCTAssertEqual(saved, [])
    }
}
