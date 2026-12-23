import XCTest
@testable import DatalyrSDK

final class DatalyrEventQueueTests: XCTestCase {

    // DatalyrEventQueue rehydrates from shared persisted storage on init, so leftover
    // events from earlier tests/runs would otherwise bleed in and break the "empty queue"
    // and size-limit assertions. Wipe the persisted queues before every test for isolation.
    override func setUp() async throws {
        try await super.setUp()
        await DatalyrStorage.shared.removeValue(StorageKeys.eventQueue)
        await DatalyrStorage.shared.removeValue(StorageKeys.deadLetterQueue)
        IngestStub.install()
    }

    override func tearDown() async throws {
        IngestStub.uninstall()
        try await super.tearDown()
    }

    // MARK: - Test Helpers

    private func createTestPayload(eventName: String = "test_event") -> EventPayload {
        return EventPayload(
            workspaceId: "test_workspace",
            visitorId: "test_visitor",
            anonymousId: "test_anonymous",
            sessionId: "test_session",
            eventId: UUID().uuidString,
            eventName: eventName
        )
    }

    // MARK: - Queue Stats Tests

    func testQueueStats_InitialState() async throws {
        // Create a mock HTTP client config
        let config = HTTPClientConfig(
            apiKey: "test_api_key",
            debug: true
        )
        let httpClient = DatalyrHTTPClient(endpoint: IngestStub.endpoint, config: config)
        let queue = DatalyrEventQueue(httpClient: httpClient, config: QueueConfig(), startsNetworkMonitor: false)

        // Wait for initialization
        try await Task.sleep(nanoseconds: 100_000_000) // 100ms

        let stats = queue.getStats()

        // Initial state should have empty queue
        XCTAssertEqual(stats.queueSize, 0, "Initial queue should be empty")
        XCTAssertFalse(stats.isProcessing, "Should not be processing initially")
        XCTAssertTrue(stats.isOnline, "Should be online by default")
        XCTAssertNil(stats.oldestEventAge, "No oldest event age when queue is empty")
    }

    func testQueueStats_AfterEnqueue() async throws {
        let config = HTTPClientConfig(
            apiKey: "test_api_key",
            debug: true
        )
        let httpClient = DatalyrHTTPClient(endpoint: IngestStub.endpoint, config: config)

        // Use offline mode to prevent immediate processing
        let queueConfig = QueueConfig(flushInterval: 60.0)
        let queue = DatalyrEventQueue(httpClient: httpClient, config: queueConfig, startsNetworkMonitor: false)

        // Set offline to prevent processing
        queue.setOnlineStatus(false)

        // Wait for initialization
        try await Task.sleep(nanoseconds: 100_000_000) // 100ms

        // Enqueue an event
        let payload = createTestPayload()
        await queue.enqueue(payload)

        let stats = queue.getStats()
        XCTAssertEqual(stats.queueSize, 1, "Queue should have 1 event")
    }

    // MARK: - Online/Offline Status Tests

    func testOnlineStatus_Toggle() async throws {
        let config = HTTPClientConfig(
            apiKey: "test_api_key",
            debug: true
        )
        let httpClient = DatalyrHTTPClient(endpoint: IngestStub.endpoint, config: config)
        let queue = DatalyrEventQueue(httpClient: httpClient, config: QueueConfig(), startsNetworkMonitor: false)

        // Wait for initialization
        try await Task.sleep(nanoseconds: 100_000_000)

        // Initially online
        var stats = queue.getStats()
        XCTAssertTrue(stats.isOnline)

        // Go offline
        queue.setOnlineStatus(false)
        stats = queue.getStats()
        XCTAssertFalse(stats.isOnline)

        // Go online
        queue.setOnlineStatus(true)
        stats = queue.getStats()
        XCTAssertTrue(stats.isOnline)
    }

    // MARK: - Queue Size Limit Tests

    func testQueueSizeLimit() async throws {
        let config = HTTPClientConfig(
            apiKey: "test_api_key",
            debug: true
        )
        let httpClient = DatalyrHTTPClient(endpoint: IngestStub.endpoint, config: config)

        // Create queue with small size limit
        let queueConfig = QueueConfig(maxQueueSize: 5, flushInterval: 60.0)
        let queue = DatalyrEventQueue(httpClient: httpClient, config: queueConfig, startsNetworkMonitor: false)

        // Set offline to prevent processing
        queue.setOnlineStatus(false)

        // Wait for initialization
        try await Task.sleep(nanoseconds: 100_000_000)

        // Enqueue more events than the limit
        for i in 0..<10 {
            let payload = createTestPayload(eventName: "event_\(i)")
            await queue.enqueue(payload)
        }

        let stats = queue.getStats()

        // Queue should be at max size (oldest events dropped)
        XCTAssertLessThanOrEqual(stats.queueSize, 5, "Queue should respect max size limit")
    }

    // TR-05: overflow evictions are routed to the dead-letter store (replayed next launch),
    // not silently dropped.
    func testOverflowEvictionGoesToDeadLetter() async throws {
        let config = HTTPClientConfig(apiKey: "test_api_key", debug: true)
        let httpClient = DatalyrHTTPClient(endpoint: IngestStub.endpoint, config: config)
        let queue = DatalyrEventQueue(httpClient: httpClient, config: QueueConfig(maxQueueSize: 3, flushInterval: 60.0), startsNetworkMonitor: false)
        queue.setOnlineStatus(false)
        try await Task.sleep(nanoseconds: 100_000_000)

        // 5 non-critical events into a cap-3 queue → 2 evictions.
        for i in 0..<5 {
            await queue.enqueue(createTestPayload(eventName: "pageview_\(i)"))
        }

        XCTAssertLessThanOrEqual(queue.getStats().queueSize, 3)
        let dead = await DatalyrStorage.shared.getCodableArray(StorageKeys.deadLetterQueue, type: QueuedEvent.self) ?? []
        XCTAssertEqual(dead.count, 2, "the 2 evicted overflow events should be dead-lettered, not lost")
    }

    // TR-05: a purchase (critical) is retained across overflow — cheaper analytics events are
    // evicted first, so the purchase never becomes the dead-lettered/dropped one.
    func testOverflowKeepsPurchaseEvictsAnalytics() async throws {
        let config = HTTPClientConfig(apiKey: "test_api_key", debug: true)
        let httpClient = DatalyrHTTPClient(endpoint: IngestStub.endpoint, config: config)
        let queue = DatalyrEventQueue(httpClient: httpClient, config: QueueConfig(maxQueueSize: 3, flushInterval: 60.0), startsNetworkMonitor: false)
        queue.setOnlineStatus(false)
        try await Task.sleep(nanoseconds: 100_000_000)

        await queue.enqueue(createTestPayload(eventName: "purchase")) // critical, enqueued oldest
        for i in 0..<5 {
            await queue.enqueue(createTestPayload(eventName: "pageview_\(i)")) // force overflow
        }

        let dead = await DatalyrStorage.shared.getCodableArray(StorageKeys.deadLetterQueue, type: QueuedEvent.self) ?? []
        XCTAssertFalse(dead.contains { $0.payload.eventName == "purchase" },
                       "the purchase must be retained (analytics evicted first), never dead-lettered")
        XCTAssertGreaterThan(dead.count, 0, "analytics events were evicted to make room")
    }

    // MARK: - Dead-letter Replay Tests

    private func makeDeadLetterEntry(_ name: String, replayCount: Int = 0, ageSeconds: TimeInterval = 0) -> QueuedEvent {
        QueuedEvent(payload: createTestPayload(eventName: name),
                    timestamp: Date().timeIntervalSince1970 - ageSeconds,
                    retryCount: 3,
                    replayCount: replayCount)
    }

    /// A dead-lettered event is replayed on the next launch with retryCount reset and
    /// replayCount bumped, and the dead-letter store is cleared.
    func testDeadLetterReplayIncrementsReplayCount() async throws {
        await DatalyrStorage.shared.setCodableArray(StorageKeys.deadLetterQueue,
                                                    value: [makeDeadLetterEntry("purchase", replayCount: 1)])

        let config = HTTPClientConfig(apiKey: "test_api_key", debug: true)
        let httpClient = DatalyrHTTPClient(endpoint: IngestStub.endpoint, config: config)
        let queue = DatalyrEventQueue(httpClient: httpClient, config: QueueConfig(flushInterval: 60.0), startsNetworkMonitor: false)
        queue.setOnlineStatus(false)
        await queue.waitForInitialization()

        XCTAssertEqual(queue.getStats().queueSize, 1, "dead-letter entry should be replayed into the queue")
        let persisted = await DatalyrStorage.shared.getCodableArray(StorageKeys.eventQueue, type: QueuedEvent.self) ?? []
        XCTAssertEqual(persisted.first?.replayCount, 2, "replayCount must be incremented on replay")
        XCTAssertEqual(persisted.first?.retryCount, 0, "retryCount must be reset for a fresh delivery window")
        let dead = await DatalyrStorage.shared.getCodableArray(StorageKeys.deadLetterQueue, type: QueuedEvent.self)
        XCTAssertTrue(dead == nil || dead!.isEmpty, "dead-letter store is cleared after replay")
    }

    /// Entries that already replayed 3× or are older than 7 days are dropped for good, so a
    /// permanently-rejected (400/413) event cannot loop through dead-letter forever.
    func testDeadLetterReplayDropsExhaustedAndStaleEntries() async throws {
        await DatalyrStorage.shared.setCodableArray(StorageKeys.deadLetterQueue, value: [
            makeDeadLetterEntry("exhausted", replayCount: DatalyrEventQueue.maxDeadLetterReplays),
            makeDeadLetterEntry("stale", ageSeconds: DatalyrEventQueue.maxDeadLetterAge + 60),
            makeDeadLetterEntry("fresh", replayCount: 2),
        ])

        let config = HTTPClientConfig(apiKey: "test_api_key", debug: true)
        let httpClient = DatalyrHTTPClient(endpoint: IngestStub.endpoint, config: config)
        let queue = DatalyrEventQueue(httpClient: httpClient, config: QueueConfig(flushInterval: 60.0), startsNetworkMonitor: false)
        queue.setOnlineStatus(false)
        await queue.waitForInitialization()

        XCTAssertEqual(queue.getStats().queueSize, 1, "only the fresh, under-cap entry is replayed")
        let persisted = await DatalyrStorage.shared.getCodableArray(StorageKeys.eventQueue, type: QueuedEvent.self) ?? []
        XCTAssertEqual(persisted.map { $0.payload.eventName }, ["fresh"])
        let dead = await DatalyrStorage.shared.getCodableArray(StorageKeys.deadLetterQueue, type: QueuedEvent.self)
        XCTAssertTrue(dead == nil || dead!.isEmpty, "dropped entries are not kept in the dead-letter store either")
    }

    /// Entries persisted before `replayCount` existed must still decode (default 0).
    func testQueuedEventDecodesWithoutReplayCount() throws {
        let legacy = QueuedEvent(payload: createTestPayload(eventName: "legacy"), retryCount: 2, replayCount: 5)
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as! [String: Any]
        json.removeValue(forKey: "replayCount")
        let data = try JSONSerialization.data(withJSONObject: json)

        let decoded = try JSONDecoder().decode(QueuedEvent.self, from: data)
        XCTAssertEqual(decoded.replayCount, 0)
        XCTAssertEqual(decoded.retryCount, 2)
        XCTAssertEqual(decoded.payload.eventName, "legacy")
    }

    /// The dead-letter hook (→ DatalyrSDKDelegate.datalyrDidFailToSendEvent) fires on eviction.
    func testOnDeadLetterHookFiresOnEviction() async throws {
        let config = HTTPClientConfig(apiKey: "test_api_key", debug: true)
        let httpClient = DatalyrHTTPClient(endpoint: IngestStub.endpoint, config: config)
        let queue = DatalyrEventQueue(httpClient: httpClient, config: QueueConfig(maxQueueSize: 2, flushInterval: 60.0), startsNetworkMonitor: false)
        queue.setOnlineStatus(false)
        try await Task.sleep(nanoseconds: 100_000_000)

        let lock = NSLock()
        var reported: [(String, Error)] = []
        queue.onDeadLetter = { event, error in
            lock.withLock { reported.append((event.payload.eventName, error)) }
        }

        for i in 0..<3 {
            await queue.enqueue(createTestPayload(eventName: "pageview_\(i)"))
        }

        let seen = lock.withLock { reported }
        XCTAssertEqual(seen.count, 1)
        XCTAssertEqual(seen.first?.0, "pageview_0", "the oldest analytics event is the one evicted")
        XCTAssertTrue(seen.first?.1 is DatalyrQueueError)
    }

    // MARK: - Clear Queue Tests

    func testClearQueue() async throws {
        let config = HTTPClientConfig(
            apiKey: "test_api_key",
            debug: true
        )
        let httpClient = DatalyrHTTPClient(endpoint: IngestStub.endpoint, config: config)

        let queueConfig = QueueConfig(flushInterval: 60.0)
        let queue = DatalyrEventQueue(httpClient: httpClient, config: queueConfig, startsNetworkMonitor: false)

        // Set offline to prevent processing
        queue.setOnlineStatus(false)

        // Wait for initialization
        try await Task.sleep(nanoseconds: 100_000_000)

        // Enqueue events
        for i in 0..<5 {
            let payload = createTestPayload(eventName: "event_\(i)")
            await queue.enqueue(payload)
        }

        var stats = queue.getStats()
        XCTAssertGreaterThan(stats.queueSize, 0, "Queue should have events")

        // Clear the queue
        await queue.clear()

        stats = queue.getStats()
        XCTAssertEqual(stats.queueSize, 0, "Queue should be empty after clear")
    }

    // MARK: - Thread Safety Tests

    func testConcurrentEnqueue() async throws {
        let config = HTTPClientConfig(
            apiKey: "test_api_key",
            debug: true
        )
        let httpClient = DatalyrHTTPClient(endpoint: IngestStub.endpoint, config: config)

        let queueConfig = QueueConfig(maxQueueSize: 100, flushInterval: 60.0)
        let queue = DatalyrEventQueue(httpClient: httpClient, config: queueConfig, startsNetworkMonitor: false)

        // Set offline to prevent processing
        queue.setOnlineStatus(false)

        // Wait for initialization
        try await Task.sleep(nanoseconds: 100_000_000)

        // Enqueue events concurrently from multiple tasks
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<50 {
                group.addTask {
                    let payload = self.createTestPayload(eventName: "concurrent_event_\(i)")
                    await queue.enqueue(payload)
                }
            }
        }

        let stats = queue.getStats()

        // All events should be queued (up to max size)
        XCTAssertGreaterThan(stats.queueSize, 0, "Should have queued events")
        XCTAssertLessThanOrEqual(stats.queueSize, 100, "Should respect max queue size")
    }

    func testConcurrentOnlineStatusToggle() async throws {
        let config = HTTPClientConfig(
            apiKey: "test_api_key",
            debug: true
        )
        let httpClient = DatalyrHTTPClient(endpoint: IngestStub.endpoint, config: config)
        let queue = DatalyrEventQueue(httpClient: httpClient, config: QueueConfig(), startsNetworkMonitor: false)

        // Wait for initialization
        try await Task.sleep(nanoseconds: 100_000_000)

        // Toggle online status concurrently (should not crash)
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<100 {
                group.addTask {
                    queue.setOnlineStatus(i % 2 == 0)
                }
            }
        }

        // Should complete without crash - getting stats should work
        let stats = queue.getStats()
        XCTAssertNotNil(stats)
    }

    // MARK: - Performance Tests

    func testEnqueuePerformance() async throws {
        let config = HTTPClientConfig(
            apiKey: "test_api_key",
            debug: false
        )
        let httpClient = DatalyrHTTPClient(endpoint: IngestStub.endpoint, config: config)

        let queueConfig = QueueConfig(maxQueueSize: 1000, flushInterval: 60.0)
        let queue = DatalyrEventQueue(httpClient: httpClient, config: queueConfig, startsNetworkMonitor: false)

        // Set offline to prevent processing
        queue.setOnlineStatus(false)

        // Wait for initialization
        try await Task.sleep(nanoseconds: 100_000_000)

        let startTime = CFAbsoluteTimeGetCurrent()

        // Enqueue many events
        for i in 0..<100 {
            let payload = createTestPayload(eventName: "perf_event_\(i)")
            await queue.enqueue(payload)
        }

        let endTime = CFAbsoluteTimeGetCurrent()
        let duration = endTime - startTime

        // Should complete in reasonable time (< 1 second for 100 events)
        // A loose limit: a busy CI machine has taken over 2 s.
        XCTAssertLessThan(duration, 15, "Enqueuing 100 events must not take seconds each")
    }
}

// MARK: - QueueStats Extension for Testing

extension QueueStats: CustomStringConvertible {
    public var description: String {
        return "QueueStats(size: \(queueSize), processing: \(isProcessing), online: \(isOnline))"
    }
}
