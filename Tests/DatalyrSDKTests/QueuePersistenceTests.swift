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
        QueueOnDisk.clear()
        await DatalyrStorage.shared.removeValue(StorageKeys.deadLetterQueue)
    }

    private func savedIds() -> [String] { QueueOnDisk.events().map(\.payload.eventId) }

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

    /// 200 events tracked at once: a slow save of an older queue must not land last.
    func testEveryEventIsOnDiskAfterManyEnqueuesAtOnce() async throws {
        for round in 0..<20 {
            await clearStorage()
            let queue = offlineQueue()
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<200 { group.addTask { await queue.enqueue(self.payload()) } }
            }
            let saved = savedIds()
            XCTAssertEqual(saved.count, 200, "round \(round)")
            XCTAssertEqual(queue.getStats().queueSize, 200, "round \(round)")
        }
    }

    /// An event tracked while the saved queue is still being read must not replace it.
    /// The saved queue here is the one UserDefaults value that releases up to 2.4.0 wrote.
    func testAnEventTrackedDuringStartKeepsTheSavedQueue() async throws {
        let backlog = (0..<300).map { "backlog_\($0)" }
        for round in 0..<5 {
            await clearStorage()
            await DatalyrStorage.shared.setCodableArray(StorageKeys.eventQueue,
                                                        value: backlog.map { QueuedEvent(payload: payload($0)) })
            let queue = offlineQueue()
            await queue.enqueue(payload("new"))

            let saved = savedIds()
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
        let saved = savedIds()
        XCTAssertEqual(saved, [])
    }

    // MARK: - One file per event

    private func file(_ event: QueuedEvent) throws -> URL {
        try XCTUnwrap(QueueStore.defaultFolder).appendingPathComponent("\(event.queueNumber).json")
    }

    func testTheQueueOfAnOlderReleaseIsMovedOnce() async throws {
        await DatalyrStorage.shared.setCodableArray(StorageKeys.eventQueue,
                                                    value: ["a", "b", "c"].map { QueuedEvent(payload: payload($0)) })
        await offlineQueue().waitForInitialization()
        XCTAssertEqual(savedIds(), ["a", "b", "c"])
        let old = await DatalyrStorage.shared.getData(StorageKeys.eventQueue)
        XCTAssertNil(old)

        // Killed after the files were written but before the old value was removed.
        await DatalyrStorage.shared.setCodableArray(StorageKeys.eventQueue,
                                                    value: ["a", "b", "c", "d"].map { QueuedEvent(payload: payload($0)) })
        let queue = offlineQueue()
        await queue.waitForInitialization()
        XCTAssertEqual(savedIds().sorted(), ["a", "b", "c", "d"])
        XCTAssertEqual(queue.getStats().queueSize, 4)
    }

    /// Order and the retry state survive a relaunch.
    func testOrderAndRetryStateSurviveARelaunch() async throws {
        IngestStub.handler = { $0 == "e1" ? .status(503) : .status(200) }
        let queue = offlineQueue()
        for i in 0..<12 { await queue.enqueue(payload("e\(i)")) }
        queue.setOnlineStatus(true)
        await queue.flush()
        XCTAssertEqual(IngestStub.eventIds, ["e0", "e1"])

        let stored = QueueOnDisk.events()
        XCTAssertEqual(stored.map(\.payload.eventId), (1..<12).map { "e\($0)" })
        XCTAssertEqual(stored.first?.retryCount, 1)
    }

    /// Adding or removing an event leaves the files of the others alone.
    func testASaveTouchesOnlyWhatChanged() async throws {
        let store = QueueStore()
        var events = (0..<50).map { i -> QueuedEvent in
            var event = QueuedEvent(payload: payload("e\(i)")); event.queueNumber = 100 + i; return event
        }
        XCTAssertTrue(store.save(events))
        let marker = Data("untouched".utf8)
        for event in events { try marker.write(to: file(event)) }

        let removed = events.removeFirst()
        events[3].retryCount = 1
        var added = QueuedEvent(payload: payload("new")); added.queueNumber = 150
        events.append(added)
        XCTAssertTrue(store.save(events))

        XCTAssertFalse(FileManager.default.fileExists(atPath: try file(removed).path))
        let rewritten = try events.filter { try Data(contentsOf: file($0)) != marker }
        XCTAssertEqual(rewritten.map(\.payload.eventId), ["e4", "new"])
    }

    func testADamagedFileCostsOnlyItsEvent() async throws {
        let queue = offlineQueue()
        for id in ["a", "b", "c"] { await queue.enqueue(payload(id)) }
        try Data("{".utf8).write(to: file(QueueOnDisk.events()[1]))
        XCTAssertEqual(savedIds(), ["a", "c"])
    }

    /// An emptied queue starts again with a new number: a file name never stands for two events.
    func testEventsAfterAnEmptiedQueueAreSaved() async throws {
        let queue = offlineQueue()
        for id in ["a", "b", "c"] {
            await queue.enqueue(payload(id))
            XCTAssertEqual(savedIds(), [id])
            await queue.clear()
            XCTAssertEqual(savedIds(), [])
        }
    }
}
