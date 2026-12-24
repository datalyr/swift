import XCTest
@testable import DatalyrSDK

/// Stubs POST /track for DatalyrHTTPClient sessions created while it is installed
/// (DatalyrHTTPClient.protocolClassesForTesting). Each request is answered by `handler`
/// and its `eventId` recorded.
final class IngestStub: URLProtocol {
    enum Answer {
        case status(Int, headers: [String: String])
        case failure(URLError.Code)
        static func status(_ code: Int) -> Answer { .status(code, headers: [:]) }
    }

    private static let lock = NSLock()
    private static var _eventIds: [String] = []
    private static var _handler: (String) -> Answer = { _ in .status(200) }

    static var eventIds: [String] { lock.withLock { _eventIds } }
    static var handler: (String) -> Answer {
        get { lock.withLock { _handler } }
        set { lock.withLock { _handler = newValue } }
    }
    /// Answer the next requests in this order; after the list, 200.
    static func script(_ answers: [Answer]) {
        let box = ScriptBox(answers)
        handler = { _ in box.next() }
    }
    /// A host that never resolves, so a request that misses the stub cannot reach a live one.
    static let endpoint = "https://ingest.example.invalid/track"
    static func install() {
        reset()
        DatalyrHTTPClient.protocolClassesForTesting = [IngestStub.self]
    }
    static func uninstall() {
        DatalyrHTTPClient.protocolClassesForTesting = nil
        reset()
    }
    static func reset() {
        lock.withLock { _eventIds = []; _handler = { _ in .status(200) } }
    }

    private final class ScriptBox {
        private let lock = NSLock()
        private var answers: [Answer]
        init(_ a: [Answer]) { answers = a }
        func next() -> Answer { lock.withLock { answers.isEmpty ? .status(200) : answers.removeFirst() } }
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.path == "/track" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buf = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buf, maxLength: buf.count)
                if n <= 0 { break }
                data.append(buf, count: n)
            }
            stream.close()
        }
        let body = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        let eventId = body["eventId"] as? String ?? ""
        let handler: (String) -> Answer = Self.lock.withLock {
            Self._eventIds.append(eventId)
            return Self._handler
        }
        switch handler(eventId) {
        case .failure(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case .status(let code, let headers):
            let http = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"].merging(headers) { $1 })!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{}".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

/// events are kept on 5xx, 503, 429, timeouts and network errors and
/// retried with backoff and the same event id; only a final 4xx drops them; Retry-After is
/// honoured; the dead-letter cap is tested and what it drops is counted.
///
/// Time is a fake clock (DatalyrEventQueue.now) and retries are driven by flush(), so no
/// test waits for a real backoff.
final class EventDeliveryRetryTests: XCTestCase {

    private final class Clock {
        private let lock = NSLock()
        private var t: TimeInterval = 1_800_000_000
        var now: TimeInterval { lock.withLock { t } }
        func advance(_ s: TimeInterval) { lock.withLock { t += s } }
        func set(_ v: TimeInterval) { lock.withLock { t = v } }
    }

    private var clock = Clock()
    private var queues: [DatalyrEventQueue] = []

    override func setUp() async throws {
        try await super.setUp()
        IngestStub.install()
        clock = Clock()
        await clearStorage()
    }

    override func tearDown() async throws {
        queues = [] // not destroy(): its detached persist could land in the next test's storage
        IngestStub.uninstall()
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

    private func makeQueue(maxQueueSize: Int = 1000, maxRetryCount: Int = QueueConfig.minTransientAttempts) async -> DatalyrEventQueue {
        let client = DatalyrHTTPClient(endpoint: IngestStub.endpoint,
                                       config: HTTPClientConfig(apiKey: "dk_fake_test_key"))
        let queue = DatalyrEventQueue(httpClient: client, config: QueueConfig(
            maxQueueSize: maxQueueSize, batchSize: 10, flushInterval: 3600, maxRetryCount: maxRetryCount), startsNetworkMonitor: false)
        let clock = self.clock
        queue.now = { clock.now }
        queue.scheduleRetry = { _ in }   // the test drives every retry
        queues.append(queue)
        await queue.waitForInitialization()
        return queue
    }

    private func payload(_ name: String = "signup", id: String = UUID().uuidString) -> EventPayload {
        EventPayload(workspaceId: "ws_test", visitorId: "vis_test", anonymousId: "anon_test",
                     sessionId: "sess_test", eventId: id, eventName: name)
    }

    /// Move the clock to the queue's gate and flush.
    private func retryNow(_ queue: DatalyrEventQueue) async {
        clock.set(max(clock.now, queue.retryNotBefore) + 0.001)
        await queue.flush()
    }

    private func deadLetter() async -> [QueuedEvent] {
        await DatalyrStorage.shared.getCodableArray(StorageKeys.deadLetterQueue, type: QueuedEvent.self) ?? []
    }

    // MARK: - what counts as delivered

    func testAny2xxIsDeliveredAndNeverSentAgain() async {
        for code in [200, 201, 202, 204] {
            IngestStub.reset()
            await clearStorage()
            IngestStub.script([.status(code)])
            let queue = await makeQueue()
            await queue.enqueue(payload(id: "evt_2xx_\(code)"))?.value
            XCTAssertEqual(queue.getStats().queueSize, 0, "HTTP \(code) is stored")
            clock.advance(3600)
            await queue.flush()
            XCTAssertEqual(IngestStub.eventIds, ["evt_2xx_\(code)"], "an accepted event is never re-sent (HTTP \(code))")
        }
    }

    func testDuplicateAnswerIsDelivered() async {
        // Ingest answers a repeated event id with 200 {success:false, error:"Duplicate event detected"}.
        IngestStub.script([.status(200)])
        let queue = await makeQueue()
        await queue.enqueue(payload(id: "evt_dup"))?.value
        XCTAssertEqual(queue.getStats().queueSize, 0)
    }

    // MARK: - kept and retried with the same event id

    func testServerErrorKeepsEventAndRetriesSameEventId() async {
        IngestStub.script([.status(500), .status(502), .status(200)])
        let queue = await makeQueue()
        await queue.enqueue(payload(id: "evt_5xx"))?.value
        XCTAssertEqual(queue.getStats().queueSize, 1, "kept after a 500")

        await queue.flush() // before the backoff: nothing is sent
        XCTAssertEqual(IngestStub.eventIds.count, 1, "no retry before the backoff has passed")

        await retryNow(queue)
        XCTAssertEqual(queue.getStats().queueSize, 1, "kept after a 502")
        await retryNow(queue)
        XCTAssertEqual(queue.getStats().queueSize, 0)
        XCTAssertEqual(IngestStub.eventIds, ["evt_5xx", "evt_5xx", "evt_5xx"], "every retry carries the same event id")
        let dead = await deadLetter()
        XCTAssertTrue(dead.isEmpty)
        XCTAssertEqual(queue.getStats().droppedEvents, 0)

        clock.advance(3600)
        await queue.flush()
        XCTAssertEqual(IngestStub.eventIds.count, 3, "never re-sent after the 200")
    }

    func testBackoffDoublesAndIsCapped() async {
        IngestStub.handler = { _ in .status(500) }
        let queue = await makeQueue(maxRetryCount: 50)
        await queue.enqueue(payload(id: "evt_backoff"))?.value
        var waits: [TimeInterval] = []
        for _ in 0..<12 {
            waits.append(queue.retryNotBefore - clock.now)
            await retryNow(queue)
        }
        for (i, wait) in waits.enumerated() {
            let base = min(pow(2.0, Double(i)), DatalyrEventQueue.maxBackoff)
            XCTAssertGreaterThanOrEqual(wait, base - 0.01, "wait \(i)")
            XCTAssertLessThanOrEqual(wait, min(base * 1.25, DatalyrEventQueue.maxBackoff) + 0.01, "wait \(i)")
        }
        XCTAssertEqual(waits.last ?? 0, DatalyrEventQueue.maxBackoff, accuracy: 0.01, "capped at 5 minutes")
    }

    func test503HonoursRetryAfter() async {
        IngestStub.script([.status(503, headers: ["Retry-After": "5"]), .status(200)])
        let queue = await makeQueue()
        await queue.enqueue(payload(id: "evt_503"))?.value
        let wait = queue.retryNotBefore - clock.now
        XCTAssertGreaterThanOrEqual(wait, 5 - 0.001, "never earlier than Retry-After")
        XCTAssertLessThanOrEqual(wait, 5 * 1.25 + 0.001, "at most 25% jitter")

        clock.advance(4.9)
        await queue.flush()
        XCTAssertEqual(IngestStub.eventIds.count, 1, "not before Retry-After")
        await retryNow(queue)
        XCTAssertEqual(IngestStub.eventIds, ["evt_503", "evt_503"])
        XCTAssertEqual(queue.getStats().queueSize, 0)
    }

    func test429HonoursRetryAfterAndSpendsNoAttempt() async {
        let maxRetry = 3
        IngestStub.script(Array(repeating: .status(429, headers: ["Retry-After": "60"]), count: maxRetry + 2) + [.status(200)])
        let queue = await makeQueue(maxRetryCount: maxRetry)
        await queue.enqueue(payload(id: "evt_429"))?.value
        for _ in 0..<(maxRetry + 1) {
            let wait = queue.retryNotBefore - clock.now
            XCTAssertGreaterThanOrEqual(wait, 60 - 0.001)
            XCTAssertLessThanOrEqual(wait, 75 + 0.001)
            await retryNow(queue)
        }
        await retryNow(queue)
        XCTAssertEqual(queue.getStats().queueSize, 0, "delivered once the throttle lifts")
        XCTAssertEqual(Set(IngestStub.eventIds), ["evt_429"])
        let dead = await deadLetter()
        XCTAssertFalse(dead.contains { $0.payload.eventId == "evt_429" }, "429 never spends the attempts that lead to dead-letter")
    }

    func testTimeoutsAndNetworkErrorsKeepTheEvent() async {
        // Timeout, offline, DNS, TLS and a cancelled request are connectivity, not a verdict.
        let codes: [URLError.Code] = [.timedOut, .notConnectedToInternet, .cannotFindHost,
                                      .dnsLookupFailed, .secureConnectionFailed, .cancelled, .networkConnectionLost]
        IngestStub.script(codes.map { .failure($0) } + [.status(200)])
        let queue = await makeQueue(maxRetryCount: 50)
        await queue.enqueue(payload(id: "evt_net"))?.value
        for _ in codes {
            XCTAssertEqual(queue.getStats().queueSize, 1)
            await retryNow(queue)
        }
        XCTAssertEqual(queue.getStats().queueSize, 0)
        XCTAssertEqual(IngestStub.eventIds, Array(repeating: "evt_net", count: codes.count + 1))
        XCTAssertEqual(queue.getStats().droppedEvents, 0)
    }

    func testFailureStopsTheBatchSoAnOutageIsProbedOnce() async {
        IngestStub.handler = { _ in .status(503) }
        let queue = await makeQueue()
        queue.setOnlineStatus(false)
        for i in 0..<5 { await queue.enqueue(payload(id: "evt_batch_\(i)"))?.value }
        queue.setOnlineStatus(true)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(IngestStub.eventIds, ["evt_batch_0"], "one request while the server is failing, not one per event")
        XCTAssertEqual(queue.getStats().queueSize, 5)
    }

    /// a 2-minute 5xx outage loses nothing, and nothing is sent twice
    /// after it was stored.
    func testTwoMinuteOutageLosesNothing() async {
        let clock = self.clock
        let outageEnds = clock.now + 120
        IngestStub.handler = { _ in clock.now < outageEnds ? .status(503) : .status(200) }
        let queue = await makeQueue()
        let ids = (0..<25).map { "evt_outage_\($0)" }
        for id in ids { await queue.enqueue(payload(id: id))?.value }

        var rounds = 0
        while queue.getStats().queueSize > 0 && rounds < 100 {
            await retryNow(queue)
            rounds += 1
        }
        XCTAssertEqual(queue.getStats().queueSize, 0, "everything delivered after the outage")
        XCTAssertGreaterThan(clock.now, outageEnds)
        XCTAssertEqual(Set(IngestStub.eventIds), Set(ids), "every event reached the server")
        // Each event was stored exactly once: after the outage every id is sent once.
        let afterOutage = Array(IngestStub.eventIds.suffix(ids.count))
        XCTAssertEqual(afterOutage.sorted(), ids.sorted(), "no event sent again after a 200")
        let dead = await deadLetter()
        XCTAssertTrue(dead.isEmpty, "nothing dead-lettered by a 2-minute outage")
        XCTAssertEqual(queue.getStats().droppedEvents, 0)
    }

    func testAttemptCapMovesToDeadLetterNotDropped() async {
        IngestStub.handler = { _ in .status(500) }
        let queue = await makeQueue(maxRetryCount: 3)
        await queue.enqueue(payload("purchase", id: "evt_cap"))?.value
        await retryNow(queue)
        await retryNow(queue)
        XCTAssertEqual(queue.getStats().queueSize, 0)
        XCTAssertEqual(IngestStub.eventIds, ["evt_cap", "evt_cap", "evt_cap"])
        let dead = await deadLetter()
        XCTAssertTrue(dead.contains { $0.payload.eventId == "evt_cap" }, "kept in the dead-letter store, replayed next launch")
        XCTAssertEqual(queue.getStats().droppedEvents, 0, "dead-lettered is not dropped")
    }

    // MARK: - only a final 4xx drops

    func testFinal4xxIsDroppedAtOnceAndCounted() async {
        for code in [400, 405, 413, 415, 422] {
            IngestStub.reset()
            await clearStorage()
            IngestStub.script([.status(code)])
            let queue = await makeQueue()
            let failed = NSLock()
            var hookCalls = 0
            queue.onDeadLetter = { _, _ in failed.withLock { hookCalls += 1 } }
            await queue.enqueue(payload(id: "evt_final_\(code)"))?.value
            XCTAssertEqual(queue.getStats().queueSize, 0, "HTTP \(code) is final")
            XCTAssertEqual(queue.getStats().droppedEventsByReason["rejected"], 1, "HTTP \(code) is counted")
            XCTAssertEqual(failed.withLock { hookCalls }, 1, "the app's delegate hears about it")
            clock.advance(3600)
            await queue.flush()
            XCTAssertEqual(IngestStub.eventIds, ["evt_final_\(code)"], "a refused event is never sent again")
            let dead = await deadLetter()
            XCTAssertFalse(dead.contains { $0.payload.eventId == "evt_final_\(code)" }, "not parked for replay")
        }
    }

    func testRefusedKeyOr404IsRetriedForTenMinutesThenDroppedAndCounted() async {
        // 404: ingest never answers it; an edge misroute must not wipe events on every phone.
        for code in [401, 403, 404] {
            IngestStub.reset()
            await clearStorage()
            IngestStub.handler = { _ in .status(code) }
            let queue = await makeQueue()
            await queue.enqueue(payload(id: "evt_auth_\(code)"))?.value
            XCTAssertEqual(queue.getStats().queueSize, 1, "kept: the key may be fixed")
            clock.advance(5 * 60)
            await queue.flush()
            XCTAssertEqual(queue.getStats().queueSize, 1, "still kept after 5 minutes")
            clock.advance(5 * 60)
            await queue.flush()
            XCTAssertEqual(queue.getStats().queueSize, 0, "dropped after 10 minutes of refusals")
            XCTAssertEqual(queue.getStats().droppedEventsByReason["refused"], 1)
            XCTAssertEqual(Set(IngestStub.eventIds), ["evt_auth_\(code)"])
        }
    }

    func test404IsNotReportedAsAnAuthenticationFailure() async {
        IngestStub.script([.status(404), .status(401)])
        let client = DatalyrHTTPClient(endpoint: IngestStub.endpoint,
                                       config: HTTPClientConfig(apiKey: "dk_fake_test_key"))
        let notFound = await client.sendEvent(payload(id: "evt_404_msg"))
        XCTAssertEqual(notFound.disposition, .refused)
        XCTAssertFalse(notFound.error is HTTPError && notFound.error?.localizedDescription == HTTPError.authenticationFailed.localizedDescription)
        XCTAssertTrue(notFound.error?.localizedDescription.contains("404") == true)
        let unauthorized = await client.sendEvent(payload(id: "evt_401_msg"))
        XCTAssertEqual(unauthorized.error?.localizedDescription, HTTPError.authenticationFailed.localizedDescription)
    }

    func testRefusedKeyThatIsFixedDeliversTheEvent() async {
        IngestStub.script([.status(401), .status(200)])
        let queue = await makeQueue()
        await queue.enqueue(payload(id: "evt_auth_fixed"))?.value
        await retryNow(queue)
        XCTAssertEqual(queue.getStats().queueSize, 0)
        XCTAssertEqual(queue.getStats().droppedEvents, 0)
    }

    // MARK: - caps and counting

    func testDeadLetterCapDropsAnalyticsFirstAndCounts() async {
        let queue = await makeQueue(maxQueueSize: 1)
        queue.setOnlineStatus(false)
        // A full dead-letter store: one purchase (oldest) and 99 analytics events.
        let full = [QueuedEvent(payload: payload("purchase", id: "evt_dl_purchase"))]
            + (0..<(DatalyrEventQueue.maxDeadLetter - 1)).map { QueuedEvent(payload: payload("pageview", id: "evt_dl_\($0)")) }
        await DatalyrStorage.shared.setCodableArray(StorageKeys.deadLetterQueue, value: full)

        await queue.enqueue(payload("pageview", id: "evt_live_1"))?.value
        await queue.enqueue(payload("pageview", id: "evt_live_2"))?.value // evicts evt_live_1 into the full store

        let dead = await deadLetter()
        XCTAssertEqual(dead.count, DatalyrEventQueue.maxDeadLetter, "the store stays capped")
        XCTAssertTrue(dead.contains { $0.payload.eventId == "evt_dl_purchase" }, "the purchase is kept")
        XCTAssertFalse(dead.contains { $0.payload.eventId == "evt_dl_0" }, "the oldest analytics event goes")
        XCTAssertTrue(dead.contains { $0.payload.eventId == "evt_live_1" })
        XCTAssertEqual(queue.getStats().droppedEventsByReason["dead_letter_full"], 1, "what the cap drops is counted")
    }

    func testExpiredDeadLetterEntriesAreCounted() async {
        await DatalyrStorage.shared.setCodableArray(StorageKeys.deadLetterQueue, value: [
            QueuedEvent(payload: payload(id: "evt_exhausted"), retryCount: 3, replayCount: DatalyrEventQueue.maxDeadLetterReplays),
            QueuedEvent(payload: payload(id: "evt_stale"), timestamp: Date().timeIntervalSince1970 - DatalyrEventQueue.maxDeadLetterAge - 60, retryCount: 3),
        ])
        let queue = await makeQueue()
        XCTAssertEqual(queue.getStats().droppedEventsByReason["dead_letter_expired"], 2)
    }

    func testDropCountsSurviveARelaunch() async {
        IngestStub.script([.status(400)])
        let first = await makeQueue()
        await first.enqueue(payload(id: "evt_count"))?.value
        XCTAssertEqual(first.getStats().droppedEvents, 1)
        let second = await makeQueue()
        XCTAssertGreaterThanOrEqual(second.getStats().droppedEventsByReason["rejected"] ?? 0, 1)
    }

    // MARK: - classification and storage compatibility

    func testAnswerClassification() {
        typealias C = DatalyrHTTPClient
        XCTAssertEqual(C.disposition(forStatus: 200, retryAfter: nil), .delivered)
        XCTAssertEqual(C.disposition(forStatus: 204, retryAfter: nil), .delivered)
        XCTAssertEqual(C.disposition(forStatus: 503, retryAfter: 5), .retry(after: 5))
        XCTAssertEqual(C.disposition(forStatus: 500, retryAfter: nil), .retry(after: nil))
        XCTAssertEqual(C.disposition(forStatus: 429, retryAfter: 1), .throttled(after: 1))
        XCTAssertEqual(C.disposition(forStatus: 408, retryAfter: nil), .throttled(after: nil))
        XCTAssertEqual(C.disposition(forStatus: 401, retryAfter: nil), .refused)
        XCTAssertEqual(C.disposition(forStatus: 403, retryAfter: nil), .refused)
        XCTAssertEqual(C.disposition(forStatus: 404, retryAfter: nil), .refused)
        XCTAssertEqual(C.disposition(forStatus: 400, retryAfter: nil), .rejected)
        XCTAssertEqual(C.disposition(forStatus: 413, retryAfter: nil), .rejected)
        XCTAssertEqual(C.disposition(forError: URLError(.timedOut)), .retry(after: nil))
        XCTAssertEqual(C.disposition(forError: URLError(.cannotFindHost)), .retry(after: nil))
        XCTAssertEqual(C.disposition(forError: URLError(.serverCertificateUntrusted)), .retry(after: nil))
        XCTAssertEqual(C.disposition(forError: URLError(.cancelled)), .retry(after: nil))
        XCTAssertEqual(C.disposition(forError: URLError(.badURL)), .rejected)
    }

    func testRetryAfterIsClampedToFiveMinutes() async {
        IngestStub.script([.status(503, headers: ["Retry-After": "86400"])])
        let queue = await makeQueue()
        await queue.enqueue(payload(id: "evt_clamp"))?.value
        XCTAssertEqual(queue.retryNotBefore - clock.now, DatalyrEventQueue.maxBackoff, accuracy: 0.01)
    }

    func testRetryAfterGetsZeroTo25PercentJitterCappedAt300() {
        var waits: [TimeInterval] = []
        for _ in 0..<500 { waits.append(DatalyrEventQueue.retryAfterWait(60)) }
        XCTAssertGreaterThanOrEqual(waits.min() ?? 0, 60)
        XCTAssertLessThanOrEqual(waits.max() ?? 0, 75)
        XCTAssertGreaterThan(Set(waits).count, 1, "jittered, not a fixed value")
        for _ in 0..<200 {
            let w = DatalyrEventQueue.retryAfterWait(280)
            XCTAssertGreaterThanOrEqual(w, 280)
            XCTAssertLessThanOrEqual(w, DatalyrEventQueue.maxBackoff)
        }
    }

    func testBatchThatDeliversSomeThenFailsKeepsOnlyTheUndelivered() async {
        IngestStub.script([.status(200), .status(200), .status(503)])
        let queue = await makeQueue()
        queue.setOnlineStatus(false)
        let ids = (0..<5).map { "evt_part_\($0)" }
        for id in ids { await queue.enqueue(payload(id: id))?.value }
        queue.setOnlineStatus(true)
        await queue.flush()
        XCTAssertEqual(IngestStub.eventIds, Array(ids.prefix(3)), "two delivered, the third failed, the batch stopped")
        let persisted = QueueOnDisk.events()
        XCTAssertEqual(queue.getStats().queueSize, 3)
        XCTAssertEqual(persisted.map { $0.payload.eventId }, Array(ids.suffix(3)), "delivered events are not re-queued")
        XCTAssertEqual(persisted.first?.retryCount, 1, "the failed event keeps its own record, not a new one")

        await retryNow(queue)
        XCTAssertEqual(queue.getStats().queueSize, 0)
        var sends: [String: Int] = [:]
        for id in IngestStub.eventIds { sends[id, default: 0] += 1 }
        XCTAssertEqual(sends, ["evt_part_0": 1, "evt_part_1": 1, "evt_part_2": 2, "evt_part_3": 1, "evt_part_4": 1])
    }

    // MARK: - ledger: one lock for the dead-letter store and the counts

    func testConcurrentDeadLetterWritesLoseNothing() async {
        let ledger = QueueLedger()
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<60 {
                group.addTask {
                    ledger.appendDeadLetter(QueuedEvent(payload: self.payload(id: "evt_conc_\(i)")),
                                            capacity: 100, isCritical: { _ in false })
                }
            }
        }
        let ids = Set(ledger.deadLetterEntries().map { $0.payload.eventId })
        XCTAssertEqual(ids, Set((0..<60).map { "evt_conc_\($0)" }), "every concurrent write is kept")
    }

    func testConcurrentOverflowIsCountedExactly() async {
        let ledger = QueueLedger()
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<150 {
                group.addTask {
                    ledger.appendDeadLetter(QueuedEvent(payload: self.payload(id: "evt_ovf_\(i)")),
                                            capacity: 100, isCritical: { _ in false })
                }
            }
        }
        XCTAssertEqual(ledger.deadLetterEntries().count, 100)
        XCTAssertEqual(ledger.dropCounts()["dead_letter_full"], 50, "every overflow drop counted once")
    }

    func testConcurrentCountsNeverGoDown() async {
        let ledger = QueueLedger()
        let totals: [Int] = await withTaskGroup(of: Int.self) { group in
            for _ in 0..<300 { group.addTask { ledger.countDrop(.rejected) } }
            var all: [Int] = []
            for await t in group { all.append(t) }
            return all
        }
        XCTAssertEqual(Set(totals).count, 300, "each count saw its own new total")
        XCTAssertEqual(totals.max(), 300)
        XCTAssertEqual(ledger.dropCounts()["rejected"], 300, "the stored total is the last, highest one")
    }

    // MARK: - launch order

    func testReplayedDeadLettersAreSavedBeforeTheStoreIsCleared() async {
        await DatalyrStorage.shared.setCodableArray(StorageKeys.deadLetterQueue, value: [
            QueuedEvent(payload: payload("purchase", id: "evt_replay_order"), retryCount: 3),
        ])
        let client = DatalyrHTTPClient(endpoint: IngestStub.endpoint,
                                       config: HTTPClientConfig(apiKey: "dk_fake_test_key"))
        let seen = NSLock()
        var inQueueAtHook = false
        var inDeadLetterAtHook = false
        // The hook must be set before initializeQueue runs, so build the queue offline and
        // set it straight away; initializeQueue starts on a Task after init returns.
        let queue = DatalyrEventQueue(httpClient: client, config: QueueConfig(flushInterval: 3600), startsNetworkMonitor: false)
        queue.afterReplayPersistForTesting = {
            let q = QueueOnDisk.events()
            let d = DatalyrStorage.shared.getCodableArraySync(StorageKeys.deadLetterQueue, type: QueuedEvent.self) ?? []
            seen.withLock {
                inQueueAtHook = q.contains { $0.payload.eventId == "evt_replay_order" }
                inDeadLetterAtHook = d.contains { $0.payload.eventId == "evt_replay_order" }
            }
        }
        queue.setOnlineStatus(false)
        queues.append(queue)
        await queue.waitForInitialization()
        seen.withLock {
            XCTAssertTrue(inQueueAtHook, "saved in the queue first")
            XCTAssertTrue(inDeadLetterAtHook, "still in the dead-letter store at that moment: a kill here loses nothing")
        }
        let dead = await deadLetter()
        XCTAssertFalse(dead.contains { $0.payload.eventId == "evt_replay_order" }, "removed afterwards")
    }

    func testDeadLetterAlreadyInTheQueueIsNotReplayedTwice() async {
        let event = QueuedEvent(payload: payload("purchase", id: "evt_both"), retryCount: 3)
        await DatalyrStorage.shared.setCodableArray(StorageKeys.eventQueue, value: [event])
        await DatalyrStorage.shared.setCodableArray(StorageKeys.deadLetterQueue, value: [event])
        let queue = await makeQueue()
        queue.setOnlineStatus(false)
        let persisted = QueueOnDisk.events()
        XCTAssertEqual(persisted.filter { $0.payload.eventId == "evt_both" }.count, 1)
    }

    func testQueuedEventDecodesWithoutAuthRefusedSince() throws {
        var event = QueuedEvent(payload: payload(id: "evt_legacy"), retryCount: 2)
        event.authRefusedSince = 123
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as! [String: Any]
        XCTAssertEqual(json["authRefusedSince"] as? Double, 123, "persisted")
        json.removeValue(forKey: "authRefusedSince")
        let decoded = try JSONDecoder().decode(QueuedEvent.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(decoded.authRefusedSince)
        XCTAssertEqual(decoded.retryCount, 2)
    }

    // MARK: - The device clock moves back

    /// The wait is kept as a time of day. Set back by a day, the clock would otherwise stop
    /// all sending for that day.
    func testClockSetBackDoesNotStopDelivery() async throws {
        IngestStub.script([.status(503)])
        let queue = await makeQueue()
        await queue.enqueue(payload(id: "first"))?.value
        XCTAssertEqual(IngestStub.eventIds, ["first"])

        clock.advance(-24 * 60 * 60)
        await queue.flush()
        XCTAssertEqual(IngestStub.eventIds, ["first", "first"])
        XCTAssertEqual(queue.getStats().queueSize, 0)
    }

    /// A refusal stored with a time that is now in the future must not keep the event forever.
    func testClockSetBackRestartsTheRefusalWindow() async throws {
        IngestStub.handler = { _ in .status(401) }
        let queue = await makeQueue()
        await queue.enqueue(payload(id: "refused"))?.value

        clock.advance(-24 * 60 * 60)
        await queue.flush()
        XCTAssertEqual(queue.getStats().queueSize, 1)

        clock.advance(DatalyrEventQueue.refusalWindow + 1)
        await retryNow(queue)
        XCTAssertEqual(queue.getStats().queueSize, 0)
        XCTAssertEqual(queue.getStats().droppedEventsByReason["refused"], 1)
    }

    // MARK: - Sending happens in the background

    /// An endpoint that takes 4 s must not hold the caller of track().
    func testEnqueueReturnsOnceSavedNotOnceSent() async throws {
        IngestStub.handler = { _ in Thread.sleep(forTimeInterval: 4); return .status(200) }
        let queue = await makeQueue()

        let start = Date()
        let send = await queue.enqueue(payload(id: "slow"))
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        let saved = QueueOnDisk.events()
        XCTAssertEqual(saved.map(\.payload.eventId), ["slow"])

        await send?.value
        XCTAssertEqual(queue.getStats().queueSize, 0)
    }

    /// The app holds background time until flush() returns, so flush() must wait for a send
    /// that something else started.
    func testFlushWaitsForTheSendAlreadyUnderWay() async throws {
        IngestStub.handler = { _ in Thread.sleep(forTimeInterval: 0.3); return .status(200) }
        let queue = await makeQueue()
        await queue.enqueue(payload(id: "one"))
        await queue.enqueue(payload(id: "two"))
        await queue.flush()
        XCTAssertEqual(IngestStub.eventIds, ["one", "two"])
        XCTAssertEqual(queue.getStats().queueSize, 0)
        XCTAssertFalse(queue.getStats().isProcessing)
    }

    /// A retry that starts the moment it is planned still sends: it must not find the queue
    /// "still sending" and leave the event for the flush timer.
    func testARetryThatStartsAtOnceIsNotMissed() async throws {
        IngestStub.script([.status(503, headers: ["Retry-After": "0"])])
        let queue = await makeQueue()
        queue.scheduleRetry = { [weak queue] _ in
            Task { await queue?.flush() }
            Thread.sleep(forTimeInterval: 0.2)
        }
        await queue.enqueue(payload(id: "a"))
        let deadline = Date().addingTimeInterval(10)
        while queue.getStats().queueSize > 0, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(queue.getStats().queueSize, 0)
        XCTAssertEqual(IngestStub.eventIds, ["a", "a"])
    }

    /// The same when something else (a new event) starts sending just as the wait ends: it read
    /// the clock before the end of the wait, the retry came after it.
    func testARetryDuringAnotherCheckOfTheWaitIsNotMissed() async throws {
        IngestStub.script([.status(503)])
        let queue = await makeQueue()
        await queue.enqueue(payload(id: "a"))?.value
        XCTAssertEqual(queue.getStats().queueSize, 1)

        let clock = self.clock, waitEnds = queue.retryNotBefore
        let armed = Counter()
        queue.now = { [weak queue] in
            let time = clock.now
            if armed.next() == 1 {
                clock.set(waitEnds + 0.001)
                Task { await queue?.flush() }
                Thread.sleep(forTimeInterval: 0.2)
            }
            return time
        }
        await queue.flush()
        let deadline = Date().addingTimeInterval(10)
        while queue.getStats().queueSize > 0, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(queue.getStats().queueSize, 0)
        XCTAssertEqual(IngestStub.eventIds, ["a", "a"])
    }

    private final class Counter {
        private let lock = NSLock()
        private var count = 0
        func next() -> Int { lock.withLock { count += 1; return count } }
    }

    /// An event added just as a send ends is sent too, not left for the flush timer (an hour
    /// away in this test).
    func testEventsAddedWhileASendEndsAreNotLeftBehind() async throws {
        let queue = await makeQueue()
        for i in 0..<90 {
            let send = await queue.enqueue(payload(id: "evt_\(i)"))
            if i % 3 == 0 { await send?.value }
        }
        await queue.flush()
        XCTAssertEqual(IngestStub.eventIds.sorted(), (0..<90).map { "evt_\($0)" }.sorted())
        XCTAssertEqual(queue.getStats().queueSize, 0)
    }

    /// Waits until the server has been asked `count` times.
    private func waitForRequests(_ count: Int) async {
        while IngestStub.eventIds.count < count { try? await Task.sleep(nanoseconds: 2_000_000) }
    }

    /// A full queue makes room, but not by setting aside the event that is on its way: it
    /// would be delivered now and sent again at the next launch.
    func testAFullQueueDoesNotSetAsideTheEventBeingSent() async throws {
        IngestStub.handler = { _ in Thread.sleep(forTimeInterval: 0.2); return .status(200) }
        let queue = await makeQueue(maxQueueSize: 12)
        queue.setOnlineStatus(false)
        for i in 0..<12 { await queue.enqueue(payload(id: "evt_\(i)")) }
        queue.setOnlineStatus(true)
        await waitForRequests(1)
        await queue.enqueue(payload(id: "extra"))
        await queue.flush()

        XCTAssertEqual(QueueLedger.shared.deadLetterEntries().map(\.payload.eventId), ["evt_10"])
        XCTAssertEqual(IngestStub.eventIds, (0..<10).map { "evt_\($0)" } + ["evt_11", "extra"])
    }

    /// The same with a queue so small that all of it is being sent.
    func testASmallFullQueueDoesNotSetAsideAnEventBeingSent() async throws {
        IngestStub.handler = { _ in Thread.sleep(forTimeInterval: 0.2); return .status(200) }
        let queue = await makeQueue(maxQueueSize: 3)
        queue.setOnlineStatus(false)
        for i in 0..<3 { await queue.enqueue(payload(id: "evt_\(i)")) }
        queue.setOnlineStatus(true)
        await waitForRequests(1)
        await queue.enqueue(payload(id: "extra"))
        await queue.flush()

        XCTAssertEqual(QueueLedger.shared.deadLetterEntries().count, 0)
        XCTAssertEqual(IngestStub.eventIds, ["evt_0", "evt_1", "evt_2", "extra"])
    }

    /// Two events with one id (set by the app): the answer to the first says nothing about
    /// the second, which was not sent yet.
    func testTheAnswerToOneEventDoesNotRemoveAnotherWithTheSameId() async throws {
        IngestStub.handler = { _ in
            Thread.sleep(forTimeInterval: 0.2)
            return .status(IngestStub.eventIds.count > 1 ? 200 : 400)
        }
        let queue = await makeQueue()
        await queue.enqueue(payload(id: "order_1"))
        await waitForRequests(1)
        await queue.enqueue(payload(id: "order_1"))
        await queue.flush()
        XCTAssertEqual(IngestStub.eventIds, ["order_1", "order_1"])
    }
}
