import XCTest
@testable import DatalyrSDK

/// The queue under load, against a stubbed server. Each test prints one `STRESS` line with
/// its figures and checks the books: every event is delivered once, or counted as dropped.
final class QueueStressTests: XCTestCase {

    private var queue: DatalyrEventQueue?

    override func setUp() async throws {
        try await super.setUp()
        IngestStub.reset()
        DatalyrHTTPClient.protocolClassesForTesting = [IngestStub.self]
        await clearStorage()
    }

    override func tearDown() async throws {
        queue = nil
        DatalyrHTTPClient.protocolClassesForTesting = nil
        IngestStub.reset()
        await clearStorage()
        try await super.tearDown()
    }

    private func clearStorage() async {
        QueueOnDisk.clear()
        await DatalyrStorage.shared.removeValue(StorageKeys.deadLetterQueue)
        for reason in DatalyrEventQueue.DropReason.allCases {
            await DatalyrStorage.shared.removeValue(DatalyrEventQueue.dropCountKey(reason))
        }
    }

    /// `limiter` is wide open: the 100-a-minute pacing is tested in ThreadSafetyTests.
    private func makeQueue(maxQueueSize: Int, online: Bool) async -> DatalyrEventQueue {
        let client = DatalyrHTTPClient(endpoint: "https://ingest.example.invalid/track",
                                       config: HTTPClientConfig(apiKey: "dk_fake"),
                                       rateLimiter: RateLimiter(maxRequestsPerWindow: .max))
        let queue = DatalyrEventQueue(httpClient: client,
                                      config: QueueConfig(maxQueueSize: maxQueueSize, flushInterval: 3600, retryBaseDelay: 0.1),
                                      startsNetworkMonitor: false)
        queue.setOnlineStatus(online)
        await queue.waitForInitialization()
        return queue
    }

    /// About 2.7 KB once encoded, like an event of a real app.
    private static let properties: EventData = Dictionary(uniqueKeysWithValues: (0..<40).map {
        ("property_\($0)", "a value of ordinary length, number \($0) 🙂" as Any)
    })

    private func payload(_ id: String, name: String = "item_viewed", data: EventData = QueueStressTests.properties) -> EventPayload {
        EventPayload(workspaceId: "", visitorId: "v", anonymousId: "a", sessionId: "s", eventId: id, eventName: name, eventData: data)
    }

    private func enqueue(_ count: Int, writers: Int, into queue: DatalyrEventQueue) async -> TimeInterval {
        let start = Date()
        await withTaskGroup(of: Void.self) { group in
            for writer in 0..<writers {
                group.addTask {
                    for i in stride(from: writer, to: count, by: writers) { await queue.enqueue(self.payload("e\(i)")) }
                }
            }
        }
        return Date().timeIntervalSince(start)
    }

    private func memoryMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }

    /// A long time offline: more events than the queue holds. Nothing may vanish uncounted.
    func testLongOfflineTimeKeepsTheBooks() async throws {
        let total = 1500, limit = 1000
        let before = memoryMB()
        let queue = await makeQueue(maxQueueSize: limit, online: false)
        let first = await enqueue(limit, writers: 8, into: queue)
        let start = Date()
        await withTaskGroup(of: Void.self) { group in
            for writer in 0..<8 {
                group.addTask {
                    for i in stride(from: limit + writer, to: total, by: 8) { await queue.enqueue(self.payload("e\(i)")) }
                }
            }
        }
        let rest = Date().timeIntervalSince(start)

        let stats = queue.getStats()
        let waiting = QueueStoreCount.files, dead = QueueLedger.shared.deadLetterEntries().count
        print(String(format: "STRESS offline: %d events, %.2f ms each up to %d, %.2f ms each beyond; memory +%.1f MB; queue %d, dead-letter %d, counted as dropped %d",
                     total, first / Double(limit) * 1000, limit, rest / Double(total - limit) * 1000,
                     memoryMB() - before, stats.queueSize, dead, stats.droppedEvents))
        XCTAssertEqual(stats.queueSize, limit)
        XCTAssertEqual(waiting, limit)
        XCTAssertEqual(stats.queueSize + dead + stats.droppedEvents, total)
    }

    /// Back online with a backlog, against a server that fails, throttles and drops
    /// connections, while the clock jumps and more events arrive.
    func testEveryEventArrivesOnceFromAFailingServerWithAJumpingClock() async throws {
        let backlog = 1500, during = 500
        let server = FlakyServer()
        IngestStub.handler = { server.answer($0) }

        let offline = await makeQueue(maxQueueSize: 5000, online: false)
        _ = await enqueue(backlog, writers: 8, into: offline)

        // Relaunch: a new queue finds the backlog on disk.
        let queue = await makeQueue(maxQueueSize: 5000, online: false)
        XCTAssertEqual(queue.getStats().queueSize, backlog)
        let clock = JumpingClock()
        queue.now = { clock.now() }
        queue.scheduleRetry = { [weak queue] delay in
            DispatchQueue.global().asyncAfter(deadline: .now() + min(delay, 0.02)) {
                clock.skip(delay) // the wait is over without sitting through it
                Task { await queue?.flush() }
            }
        }
        let start = Date()
        queue.setOnlineStatus(true)
        await withTaskGroup(of: Void.self) { group in
            for writer in 0..<8 {
                group.addTask {
                    for i in stride(from: writer, to: during, by: 8) { await queue.enqueue(self.payload("late\(i)")) }
                }
            }
        }
        while queue.getStats().queueSize > 0, Date().timeIntervalSince(start) < 120 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let expected = Set((0..<backlog).map { "e\($0)" } + (0..<during).map { "late\($0)" })
        let (stored, requests) = server.books()
        print(String(format: "STRESS failing server: %d events, %d requests, %.1f s; stored once %d, stored twice %d, missing %d",
                     expected.count, requests, Date().timeIntervalSince(start),
                     stored.values.filter { $0 == 1 }.count, stored.values.filter { $0 > 1 }.count,
                     expected.subtracting(stored.keys).count))
        XCTAssertEqual(Set(stored.keys), expected)
        XCTAssertTrue(stored.values.allSatisfy { $0 == 1 })
        XCTAssertEqual(queue.getStats().droppedEvents, 0)
        XCTAssertEqual(QueueStoreCount.files, 0)
    }

    /// Payloads an app can produce by accident.
    func testOddPayloads() async throws {
        var nested: [String: Any] = ["end": true]
        for _ in 0..<100 { nested = ["next": nested] }
        let odd: [EventData] = [
            [:],
            ["": "", " ": " "],
            ["text": String(repeating: "é🙂\u{0}\u{202e}", count: 3000)],
            ["nested": nested],
            ["list": (0..<5000).map { $0 as Any }],
            ["int": Int.max, "min": Int.min, "uint": UInt.max, "tiny": Double.leastNonzeroMagnitude],
            ["date": Date.distantFuture, "url": URL(string: "https://example.com/ü?q=1#x") as Any, "data": Data([1, 2])],
            ["optional": Optional<String>.none as Any, "null": NSNull()],
        ]
        let queue = await makeQueue(maxQueueSize: 100, online: false)
        for (i, data) in odd.enumerated() {
            _ = validateEventData(data)
            await queue.enqueue(payload("odd\(i)", data: data))
        }
        let relaunched = await makeQueue(maxQueueSize: 100, online: true)
        await relaunched.flush()
        print("STRESS odd payloads: \(odd.count) sent, \(IngestStub.eventIds.count) arrived")
        XCTAssertEqual(IngestStub.eventIds, odd.indices.map { "odd\($0)" })
    }
}

private enum QueueStoreCount {
    static var files: Int {
        guard let folder = QueueStore.defaultFolder else { return -1 }
        return (try? FileManager.default.contentsOfDirectory(atPath: folder.path).count) ?? 0
    }
}

/// One request in seven fails: server errors, throttling, lost connections.
private final class FlakyServer: @unchecked Sendable {
    private let lock = NSLock()
    private var requests = 0
    private var stored: [String: Int] = [:]

    func answer(_ eventId: String) -> IngestStub.Answer {
        lock.withLock {
            requests += 1
            switch requests % 28 {
            case 0: return .status(503, headers: ["Retry-After": "5"])
            case 7: return .status(429, headers: ["Retry-After": "1"])
            case 14: return .failure(.networkConnectionLost)
            case 21: return .failure(.timedOut)
            default:
                stored[eventId, default: 0] += 1
                return .status(200)
            }
        }
    }

    func books() -> ([String: Int], Int) { lock.withLock { (stored, requests) } }
}

/// Now and then moves a day forward or back.
private final class JumpingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var offset: TimeInterval = 0
    private var reads = 0

    func now() -> TimeInterval {
        lock.withLock {
            reads += 1
            if reads % 50 == 0 { offset += (reads % 100 == 0 ? 1 : -1) * 86_400 }
            return Date().timeIntervalSince1970 + offset
        }
    }
    func skip(_ seconds: TimeInterval) { lock.withLock { offset += seconds } }
}
