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

    /// Tests make many queues; an app has one. One left over from an earlier test, still
    /// sending, must not touch the files of the next test.
    func testAQueueLeftFromAnEarlierTestDoesNotTouchTheNextOne() async throws {
        let earlier = offlineQueue()
        await earlier.enqueue(payload("earlier"))
        await clearStorage()

        let queue = offlineQueue()
        await queue.enqueue(payload("new"))
        await earlier.clear() // as when its event was sent
        XCTAssertEqual(savedIds(), ["new"])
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

        // Killed while the files were being written: c is missing, the old value is there.
        try FileManager.default.removeItem(at: file(QueueOnDisk.events()[2]))
        await DatalyrStorage.shared.setCodableArray(StorageKeys.eventQueue,
                                                    value: ["a", "b", "c", "d"].map { QueuedEvent(payload: payload($0)) })
        let queue = offlineQueue()
        await queue.waitForInitialization()
        XCTAssertEqual(savedIds(), ["a", "b", "c", "d"])
        XCTAssertEqual(queue.getStats().queueSize, 4)
    }

    // MARK: - A disk that takes nothing (full)

    /// A folder below a plain file cannot be made, so every save fails until `repair()`.
    private func brokenDisk() throws -> (store: () -> QueueStore, repair: () throws -> Void) {
        let blocker = FileManager.default.temporaryDirectory.appendingPathComponent("datalyr-\(UUID().uuidString)")
        try Data().write(to: blocker)
        addTeardownBlock { try? FileManager.default.removeItem(at: blocker) }
        return ({ QueueStore(folder: blocker.appendingPathComponent("queue")) },
                { try FileManager.default.removeItem(at: blocker) })
    }

    private func offlineQueue(store: QueueStore) -> DatalyrEventQueue {
        let client = DatalyrHTTPClient(endpoint: "https://ingest.example.invalid/track", config: HTTPClientConfig(apiKey: "dk_fake"))
        let queue = DatalyrEventQueue(httpClient: client, config: QueueConfig(flushInterval: 3600), startsNetworkMonitor: false, store: store)
        queue.setOnlineStatus(false)
        return queue
    }

    /// Undeliverable events go back into the queue at launch. They stay in their own store
    /// until the queue holding them is saved.
    func testUndeliverableEventsAreKeptUntilTheQueueIsSaved() async throws {
        let ledger = QueueLedger.shared
        ledger.appendDeadLetter(QueuedEvent(payload: payload("purchase_1")), capacity: 100, isCritical: { _ in true })
        let disk = try brokenDisk()
        await offlineQueue(store: disk.store()).waitForInitialization()
        XCTAssertEqual(ledger.deadLetterEntries().map(\.payload.eventId), ["purchase_1"])

        try disk.repair()
        let store = disk.store()
        await offlineQueue(store: store).waitForInitialization()
        XCTAssertEqual(ledger.deadLetterEntries().count, 0)
        XCTAssertEqual(disk.store().load().map(\.payload.eventId), ["purchase_1"])
    }

    /// An event can be in both stores after the app was closed half-way. Set aside again while
    /// nothing can be saved, it must not be taken for the old copy and removed.
    func testAnEventSetAsideAgainIsNotTakenForItsOldCopy() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        func readOnly(_ on: Bool) throws {
            try FileManager.default.setAttributes([.posixPermissions: on ? 0o500 : 0o700], ofItemAtPath: folder.path)
        }
        defer { try? readOnly(false); try? FileManager.default.removeItem(at: folder) }
        let ledger = QueueLedger.shared
        let both = QueuedEvent(payload: payload("both"))
        var queued = both
        queued.queueNumber = 1_000_000_001
        XCTAssertTrue(QueueStore(folder: folder).save([queued]))
        for event in [both, QueuedEvent(payload: payload("aside"))] {
            ledger.appendDeadLetter(event, capacity: 100, isCritical: { _ in true })
        }

        try readOnly(true)
        let queue = offlineQueue(store: QueueStore(folder: folder))
        await queue.waitForInitialization()
        ledger.appendDeadLetter(both, capacity: 100, isCritical: { _ in true })
        try readOnly(false)
        await queue.enqueue(payload("later"))

        XCTAssertEqual(ledger.deadLetterEntries().map(\.payload.eventId), ["both"])
    }

    /// The old release's queue stays until its events are saved, and goes with the first save
    /// that works: a later launch must not send them again.
    func testTheOldQueueGoesWithTheFirstSaveThatWorks() async throws {
        let old = ["a", "b"].map { QueuedEvent(payload: payload($0)) }
        await DatalyrStorage.shared.setCodableArray(StorageKeys.eventQueue, value: old)
        let disk = try brokenDisk()
        let queue = offlineQueue(store: disk.store())
        await queue.waitForInitialization()
        var left = await DatalyrStorage.shared.getData(StorageKeys.eventQueue)
        XCTAssertNotNil(left, "nothing is saved yet")

        try disk.repair()
        queue.setOnlineStatus(true)
        await queue.flush()
        XCTAssertEqual(IngestStub.eventIds, ["a", "b"])
        left = await DatalyrStorage.shared.getData(StorageKeys.eventQueue)
        XCTAssertNil(left, "delivered, so the next launch must not find them")
    }

    /// Large events take the room of several: the queue and the list of events set aside stay
    /// within the size that their number of places had with events of 32 KB, and every event is
    /// waiting, set aside or counted.
    func testLargeEventsAreLimitedByTheirTotalSize() async throws {
        let client = DatalyrHTTPClient(endpoint: "https://ingest.example.invalid/track", config: HTTPClientConfig(apiKey: "dk_fake"))
        let queue = DatalyrEventQueue(httpClient: client, config: QueueConfig(maxQueueSize: 100, flushInterval: 3600), startsNetworkMonitor: false)
        queue.setOnlineStatus(false)
        let before = QueueLedger.shared.dropCounts()["dead_letter_full"] ?? 0
        let large = String(repeating: "x", count: 190_000)
        for i in 0..<40 {
            await queue.enqueue(EventPayload(workspaceId: "", visitorId: "v", anonymousId: "a", sessionId: "s", eventId: "e\(i)",
                                             eventName: i == 0 ? "purchase" : "view", eventData: ["cart": large]))
        }

        let folder = try XCTUnwrap(QueueStore.defaultFolder)
        let onDisk = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
            .reduce(0) { $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
        let limit = 100 * 32 * 1024
        XCTAssertLessThanOrEqual(onDisk, limit)
        XCTAssertGreaterThan(onDisk, limit - 200_000)
        let stored = await DatalyrStorage.shared.getData(StorageKeys.deadLetterQueue)
        let aside = try XCTUnwrap(stored)
        XCTAssertLessThanOrEqual(aside.count, limit + 100)
        XCTAssertEqual(savedIds().first, "e0", "the purchase stays")
        XCTAssertEqual(savedIds().last, "e39")
        let dropped = (QueueLedger.shared.dropCounts()["dead_letter_full"] ?? 0) - before
        XCTAssertEqual(savedIds().count + QueueLedger.shared.deadLetterEntries().count + dropped, 40)
    }

    /// With a full disk the events wait in memory only. They count for the size too.
    func testLargeEventsThatCannotBeSavedAreLimitedToo() async throws {
        let store = try brokenDisk().store()
        let client = DatalyrHTTPClient(endpoint: "https://ingest.example.invalid/track", config: HTTPClientConfig(apiKey: "dk_fake"))
        let queue = DatalyrEventQueue(httpClient: client, config: QueueConfig(maxQueueSize: 100, flushInterval: 3600), startsNetworkMonitor: false, store: store)
        queue.setOnlineStatus(false)
        let large = String(repeating: "x", count: 190_000)
        for i in 0..<40 {
            await queue.enqueue(EventPayload(workspaceId: "", visitorId: "v", anonymousId: "a", sessionId: "s", eventId: "e\(i)",
                                             eventName: "view", eventData: ["cart": large]))
        }
        let limit = 100 * 32 * 1024
        XCTAssertLessThanOrEqual(store.totalSize, limit)
        XCTAssertGreaterThan(store.totalSize, limit - 200_000)
        XCTAssertLessThan(queue.getStats().queueSize, 20)
        await queue.clear()
        XCTAssertEqual(store.totalSize, 0)
    }

    /// clear() also removes a file that could not be read at launch.
    func testClearRemovesFilesThatCouldNotBeRead() async throws {
        let folder = try XCTUnwrap(QueueStore.defaultFolder)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("1000000005.json"), withIntermediateDirectories: true)
        let queue = offlineQueue()
        await queue.enqueue(payload("a"))
        await queue.clear()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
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
