import Foundation
import Network

// MARK: - Queue Configuration

/// Configuration for event queue
internal struct QueueConfig {
    let maxQueueSize: Int
    let batchSize: Int
    let flushInterval: TimeInterval
    /// Failed attempts (5xx, timeout, network; not 429/408) after which an event moves to
    /// the dead-letter store, where it is kept and replayed on the next launch.
    let maxRetryCount: Int
    /// First wait after a failed attempt; doubles per consecutive failure up to maxBackoff.
    let retryBaseDelay: TimeInterval

    /// The fewest attempts the SDK gives an event before dead-lettering it. With the
    /// doubling backoff (1 s … 300 s) ten attempts span about 8 to 10 minutes, so a short
    /// server outage loses nothing. DatalyrConfig.maxRetries can only raise it.
    static let minTransientAttempts = 10

    init(
        maxQueueSize: Int = 1000, // was 100 — an offline period producing >100 events lost everything beyond the newest 100
        batchSize: Int = 10,
        flushInterval: TimeInterval = 30.0,
        maxRetryCount: Int = QueueConfig.minTransientAttempts,
        retryBaseDelay: TimeInterval = 1.0
    ) {
        self.maxQueueSize = maxQueueSize
        self.batchSize = batchSize
        self.flushInterval = flushInterval
        self.maxRetryCount = maxRetryCount
        self.retryBaseDelay = retryBaseDelay
    }
}

// MARK: - Event Queue

/// Event queue for offline storage and batching
internal class DatalyrEventQueue {
    private let httpClient: DatalyrHTTPClient
    // var (was let): updateConfig() now actually applies the new config. Mutated only
    // under queueLock so concurrent reads on the processing path see a consistent value.
    private var config: QueueConfig
    private let storage = DatalyrStorage.shared
    /// The queue on disk (under saveLock).
    private let store: QueueStore
    private var queue: [QueuedEvent] = [] {
        didSet { revision += 1 }
    }
    /// Queue numbers for the next event added at the end and at the front. Never used twice: a
    /// number stands for one event in the store. Under queueLock.
    private var nextNumber = 0
    private var frontNumber = 0
    /// Counts changes of `queue`; under queueLock, like `queue` itself.
    private var revision = 0
    /// Held for the whole of a save, so saves run one after the other and a slower, older
    /// one can never replace a newer one. Taken before queueLock, never inside it.
    private let saveLock = NSLock()
    /// The `revision` on disk (under saveLock).
    private var savedRevision = 0
    /// Removes the other copy of events that were moved into the queue. Runs right after the
    /// next save that works, so a full disk or a kill leaves two copies, never none (under
    /// saveLock).
    private var onceSaved: [() -> Void] = []
    // DispatchSourceTimer (not Timer): the queue initializes on a cooperative-pool Task with
    // no running RunLoop, so a Timer.scheduledTimer registered there would NEVER fire. A
    // dispatch-source timer on processingQueue fires regardless of any run loop.
    private var flushTimer: DispatchSourceTimer?
    private var _isProcessing = false
    /// Queue numbers of the batch being sent.
    private var _sending: Set<Int> = []
    private var _isOnline = true

    // Drives _isOnline from real connectivity so the offline queue actually holds events
    // during an outage instead of burning the retry budget toward dead-letter.
    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "com.datalyr.network-monitor")

    /// Called (off the lock) whenever an event is moved to the dead-letter store — retry
    /// budget exhausted or evicted by queue overflow. The SDK forwards it to
    /// `DatalyrSDKDelegate.datalyrDidFailToSendEvent`.
    var onDeadLetter: ((QueuedEvent, Error) -> Void)?

    // retry gate: after a failed attempt nothing is sent before `_retryNotBefore`
    // (seconds since 1970). `_consecutiveFailures` drives the doubling backoff and is reset
    // by any delivered event. Both under queueLock.
    private var _retryNotBefore: TimeInterval = 0
    /// When `_retryNotBefore` was set. A clock now earlier than this was moved back, so the
    /// wait can no longer be measured and is over.
    private var _retryGateSetAt: TimeInterval = 0
    private var _consecutiveFailures = 0
    /// Dead-letter store and drop counts, serialized process-wide (see QueueLedger).
    var ledger = QueueLedger.shared

    /// Longest wait between attempts.
    static let maxBackoff: TimeInterval = 300
    /// How long an event refused with 401, 403 or 404 is kept and retried (a revoked key
    /// being fixed, or a 404 from an edge misroute: ingest itself never answers 404).
    static let refusalWindow: TimeInterval = 600
    /// Dead-letter store capacity.
    static let maxDeadLetter = 100
    /// Room on disk and in memory per place in the queue. An event can be larger than this,
    /// so the queue is also limited by its total size, not only by its number of events.
    static let bytesPerEvent = 32 * 1024
    static let minQueueBytes = 1_000_000

    /// Drop reasons (keys of QueueStats.droppedEventsByReason).
    enum DropReason: String, CaseIterable {
        case rejected            // final 4xx or an unencodable payload
        case refused = "refused"                    // 401/403/404 for longer than refusalWindow
        case deadLetterFull = "dead_letter_full"    // dead-letter store over maxDeadLetter
        case deadLetterExpired = "dead_letter_expired" // replayed maxDeadLetterReplays times or older than 7 days
    }

    /// Test hook: runs after the replayed dead letters are saved in the queue and before
    /// they are removed from the dead-letter store.
    var afterReplayPersistForTesting: (() -> Void)?

    /// Clock (seconds since 1970). Tests replace it to move time without waiting.
    var now: () -> TimeInterval = { Date().timeIntervalSince1970 }
    /// Wakes the queue `delay` seconds from now to retry. Tests replace it.
    lazy var scheduleRetry: (TimeInterval) -> Void = { [weak self] delay in
        self?.processingQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self else { return }
            Task { await self.processQueue() }
        }
    }

    // Thread-safe queue management - all mutable state protected by queueLock
    private let queueLock = NSLock()
    private let processingQueue = DispatchQueue(label: "com.datalyr.eventqueue", qos: .utility)

    // Thread-safe accessors for state flags
    private var isProcessing: Bool {
        get { queueLock.withLock { _isProcessing } }
        set { queueLock.withLock { _isProcessing = newValue } }
    }

    private var isOnline: Bool {
        get { queueLock.withLock { _isOnline } }
        set { queueLock.withLock { _isOnline = newValue } }
    }
    
    /// Whether this queue follows real network reachability (NWPathMonitor). Always true in
    /// the SDK; unit tests pass false and drive online/offline with setOnlineStatus().
    private let startsNetworkMonitor: Bool

    init(httpClient: DatalyrHTTPClient, config: QueueConfig = QueueConfig(), startsNetworkMonitor: Bool = true,
         store: QueueStore = QueueStore()) {
        self.store = store
        self.startsNetworkMonitor = startsNetworkMonitor
        self.httpClient = httpClient
        self.config = config
        
        initTask = Task { [weak self] in
            await self?.initializeQueue()
        }
    }
    
    /// The load of the persisted queue and dead-letter replay started by init.
    private var initTask: Task<Void, Never>?

    /// Waits until init's load and replay have finished (tests wait on this instead of sleeping).
    func waitForInitialization() async {
        await initTask?.value
    }

        // MARK: - Public Methods
    
    /// Saves an event and returns. Sending happens in the background, so the caller never
    /// waits for the network; the returned task is that send (tests await it).
    @discardableResult
    func enqueue(_ payload: EventPayload) async -> Task<Void, Never>? {
        var queuedEvent = QueuedEvent(payload: payload)
        // A save made before the stored events are loaded would replace them.
        await waitForInitialization()
        var evicted: QueuedEvent? = nil

        // Add to queue under lock
        let shouldFlush: Bool = queueLock.withLock {
            // Check queue size limit
            if queue.count >= config.maxQueueSize {
                // an overflow used to removeFirst() (the OLDEST event — i.e. the head of
                // the offline backlog, often a purchase) and silently drop it. Evict the oldest
                // NON-critical event instead (keep revenue/conversion events), and dead-letter
                // the evicted one so it's replayed on the next launch rather than lost forever.
                // All-critical → evict the oldest (still dead-lettered, capped at 100).
                // An event being sent now stays: set aside, it would be sent twice.
                // If all of them are being sent, the queue is one longer until they are gone.
                if let idx = indexToEvict() {
                    let removed = queue.remove(at: idx)
                    evicted = removed
                    debugLog("Queue full (\(config.maxQueueSize)); evicting \(removed.payload.eventName) → dead-letter")
                }
            }

            queuedEvent.queueNumber = nextNumber
            nextNumber += 1
            queue.append(queuedEvent)
            debugLog("Event queued: \(payload.eventName) (queue size: \(queue.count))")

            // Check if we should flush (while still holding lock)
            return _isOnline && !_isProcessing && _holdDepth == 0
        }

        // Dead-letter the evicted event (outside the lock — deadLetter is async).
        if let evicted = evicted {
            await deadLetter(evicted, reason: DatalyrQueueError.evicted(queueSize: config.maxQueueSize))
        }

        // Persist to storage (outside lock)
        persistQueue()
        await makeRoomForLargeEvents()

        // Send right away if online
        guard shouldFlush else { return nil }
        return Task { [weak self] in await self?.processQueue() }
    }

    /// The oldest event that is not being sent, revenue and installs last. Under queueLock.
    private func indexToEvict() -> Int? {
        queue.firstIndex(where: { !_sending.contains($0.queueNumber) && !Self.isCriticalEvent($0) })
            ?? queue.firstIndex(where: { !_sending.contains($0.queueNumber) })
    }

    /// Sets the oldest events aside while the queue takes more room than it may.
    private func makeRoomForLargeEvents() async {
        let limit = max(config.maxQueueSize * Self.bytesPerEvent, Self.minQueueBytes)
        let evicted: [QueuedEvent] = saveLock.withLock {
            guard store.totalSize > limit else { return [] }
            return queueLock.withLock {
                var bytes = queue.reduce(0) { $0 + (store.sizes[$1.queueNumber] ?? 0) }
                var out: [QueuedEvent] = []
                while bytes > limit, queue.count > 1, let idx = indexToEvict() {
                    let event = queue.remove(at: idx)
                    bytes -= store.sizes[event.queueNumber] ?? 0
                    out.append(event)
                }
                return out
            }
        }
        guard !evicted.isEmpty else { return }
        debugLog("Queue over \(limit) bytes; evicting \(evicted.count) event(s) → dead-letter")
        for event in evicted {
            await deadLetter(event, reason: DatalyrQueueError.evicted(queueSize: config.maxQueueSize))
        }
        persistQueue()
    }

    /// revenue/conversion events protected from queue-overflow eviction — the offline
    /// queue exists precisely to hold these, so evict cheaper analytics events first. Matches
    /// on the canonical revenue event names or any value/revenue-bearing eventData.
    private static func isCriticalEvent(_ event: QueuedEvent) -> Bool {
        let name = event.payload.eventName.lowercased()
        // Track-3 review P2: `app_install` carries no value/revenue key, so it was classified
        // NON-critical and could be evicted from a large first-launch offline backlog (then
        // pushed out of deadLetter's suffix(100)) — permanently losing install attribution, the
        // exact loss the overflow guard targets. Protect the install family alongside revenue events.
        if name.contains("purchase") || name.contains("subscribe") || name.contains("checkout") || name.contains("install") {
            return true
        }
        if let data = event.payload.eventData {
            for key in ["value", "revenue", "amount", "price"] where data[key] != nil {
                return true
            }
        }
        return false
    }
    
    /// While held, enqueue() saves the event and returns without sending it: SDK start-up
    /// holds the queue so initialize() never waits on the event endpoint. flush(), the timer
    /// and the reachability monitor still send. Under queueLock.
    private var _holdDepth = 0

    func holdImmediateFlush() {
        queueLock.withLock { _holdDepth += 1 }
    }

    /// Ends a hold. Returns the background send of what was saved during it (tests await it).
    @discardableResult
    func releaseImmediateFlush() -> Task<Void, Never>? {
        let shouldProcess: Bool = queueLock.withLock {
            _holdDepth = max(_holdDepth - 1, 0)
            return _holdDepth == 0 && _isOnline && !_isProcessing && !queue.isEmpty
        }
        guard shouldProcess else { return nil }
        return Task { [weak self] in await self?.processQueue() }
    }

    /// Sends what is queued and returns when that is done, or when sending has to wait
    /// (offline, or a pause after a failed send). A send already under way is waited for: the
    /// app asks for background time until flush() returns.
    func flush() async {
        debugLog("Manual flush requested")
        await waitForInitialization()
        await processQueue()
        await waitForSendInProgress()
    }

    /// Resumed when the send in progress ends. Under queueLock.
    private var sendWaiters: [CheckedContinuation<Void, Never>] = []

    private func waitForSendInProgress() async {
        await withCheckedContinuation { continuation in
            let sending: Bool = queueLock.withLock {
                if _isProcessing { sendWaiters.append(continuation) }
                return _isProcessing
            }
            if !sending { continuation.resume() }
        }
    }
    
    /// Set online/offline status
    func setOnlineStatus(_ online: Bool) {
        let shouldProcess: Bool = queueLock.withLock {
            let wasOnline = _isOnline
            _isOnline = online
            // Return true if we just came online and aren't already processing
            return !wasOnline && online && !_isProcessing
        }

        debugLog("Network status changed: \(online ? "online" : "offline")")

        // If we just came online, try to process the queue
        if shouldProcess {
            Task {
                await processQueue()
            }
        }
    }
    
    /// Get queue statistics
    func getStats() -> QueueStats {
        return queueLock.withLock {
            let oldestEventAge: TimeInterval? = queue.first.map { queuedEvent in
                Date().timeIntervalSince1970 - queuedEvent.timestamp
            }
            return QueueStats(
                queueSize: queue.count,
                isProcessing: _isProcessing,
                isOnline: _isOnline,
                oldestEventAge: oldestEventAge,
                droppedEventsByReason: ledger.dropCounts()
            )
        }
    }

    /// Clear the queue
    func clear() async {
        await waitForInitialization()
        queueLock.withLock { queue.removeAll() }
        saveLock.withLock { store.removeUnreadable() }
        persistQueue()
        debugLog("Event queue cleared")
    }
    
    /// Update queue configuration
    func updateConfig(_ newConfig: QueueConfig) {
        // actually APPLY newConfig — the old body ignored its argument and just
        // restarted the timer with the SAME (old) interval, so flush interval / batch size /
        // retry budget never changed. Assign under the lock so the processing path sees it
        // consistently, then restart the timer to pick up the new flush interval.
        queueLock.withLock { config = newConfig }

        stopFlushTimer()
        startFlushTimer()

        debugLog("Queue configuration updated")
    }
    
    /// Destroy the queue (cleanup)
    func destroy() {
        stopFlushTimer()
        pathMonitor.cancel()

        // Save current queue state
        persistQueue()

        debugLog("Event queue destroyed")
    }
    
    // MARK: - Private Methods

    /// Dead-letter replay bounds (kept in lockstep with the RN SDK's event-queue.ts).
    static let maxDeadLetterReplays = 3
    static let maxDeadLetterAge: TimeInterval = 7 * 24 * 60 * 60

    /// Initialize the queue by loading persisted events
    private func initializeQueue() async {
        // enqueue() and clear() wait for this load, so `queue` is still empty here.
        let (stored, usedNumbers) = saveLock.withLock { (store.load(), store.usedNumbers) }
        queueLock.withLock {
            nextNumber = usedNumbers.upperBound + 1
            frontNumber = usedNumbers.lowerBound - 1
            if !stored.isEmpty { queue = stored }
        }
        if !stored.isEmpty {
            debugLog("Loaded \(stored.count) events from storage")
        }
        importQueueFromUserDefaults()

        // replay the dead-letter store ONCE per launch. deadLetter() previously only
        // wrote to StorageKeys.deadLetterQueue and nothing ever read it ("recoverable for
        // replay" was false) — so an event that exhausted 3 retries (transient outage / temporary
        // 401) was permanently lost. Re-enqueue with retryCount reset and clear the store, giving
        // failed revenue/conversion events one fresh delivery attempt on the next app start.
        // Bounded (mirrors the RN SDK's replayDeadLetter): each replay bumps replayCount, and
        // entries that already replayed maxDeadLetterReplays times or are older than
        // maxDeadLetterAge are dropped for good — a permanently-rejected payload (400/413)
        // would otherwise loop through dead-letter → replay → dead-letter on every launch.
        //
        // Order (review): the replayed events are saved in the queue FIRST and only
        // then removed from the dead-letter store, so a kill in between leaves them in both
        // places (sent once more, deduplicated by event id on the server), never in neither.
        var dead = ledger.deadLetterEntries()
        if !dead.isEmpty {
            let now = Date().timeIntervalSince1970
            var replays: [QueuedEvent] = []
            var dropped = 0
            let queuedIds: Set<String> = queueLock.withLock { Set(queue.map { $0.payload.eventId }) }
            // In both places (earlier kill): the queue has it on disk, so this copy goes now.
            // Later it could be mistaken for one that was set aside again in the meantime.
            ledger.removeDeadLetters(dead.filter { queuedIds.contains($0.payload.eventId) })
            dead.removeAll { queuedIds.contains($0.payload.eventId) }
            for event in dead {
                let age = now - event.timestamp
                if event.replayCount >= Self.maxDeadLetterReplays || age > Self.maxDeadLetterAge {
                    dropped += 1
                    continue
                }
                replays.append(QueuedEvent(payload: event.payload, timestamp: event.timestamp,
                                           retryCount: 0, replayCount: event.replayCount + 1))
            }
            if !replays.isEmpty {
                queueLock.withLock { putInFront(replays) }
            }
            persistQueue { [dead, ledger, afterReplayPersistForTesting] in
                afterReplayPersistForTesting?()
                if dropped > 0 {
                    ledger.countDrop(.deadLetterExpired, dropped)
                    errorLog("Dropped \(dropped) undeliverable dead-letter event(s) (replayed \(Self.maxDeadLetterReplays)× or older than 7 days)")
                }
                ledger.removeDeadLetters(dead)
            }
            debugLog("Replayed \(replays.count) dead-letter event(s) for one more delivery attempt")
        }

        startFlushTimer()
        startNetworkMonitor()
    }

    /// Adds events before the first one, in their order. Caller holds queueLock.
    private func putInFront(_ events: [QueuedEvent]) {
        guard !events.isEmpty else { return }
        var numbered = events
        for i in numbered.indices.reversed() {
            numbered[i].queueNumber = frontNumber
            frontNumber -= 1
        }
        queue = numbered + queue
    }

    /// Releases up to 2.4.0 kept the queue as one UserDefaults value. Its events are moved to
    /// the new store once; the old value goes only after they are saved there.
    private func importQueueFromUserDefaults() {
        guard let old = storage.getCodableArraySync(StorageKeys.eventQueue, type: QueuedEvent.self) else { return }
        queueLock.withLock {
            // Already here: moved by a launch that was killed half-way. Taken again, in order.
            let ids = Set(old.map { $0.payload.eventId })
            queue.removeAll { ids.contains($0.payload.eventId) }
            putInFront(old)
        }
        persistQueue { [storage] in storage.removeValueSync(StorageKeys.eventQueue) }
        debugLog("Moved \(old.count) event(s) from the previous queue storage")
    }

    /// Drive online/offline from real network reachability.
    private func startNetworkMonitor() {
        // Don't run a live reachability monitor under XCTest — tests drive online/offline
        // explicitly via setOnlineStatus(), and a monitor flipping the flag back to online
        // would non-deterministically trigger real network sends mid-test.
        // `swift test` on macOS does not set XCTestConfigurationFilePath, so unit tests also
        // construct the queue with startsNetworkMonitor: false.
        if !startsNetworkMonitor { return }
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return }

        pathMonitor.pathUpdateHandler = { [weak self] path in
            self?.setOnlineStatus(path.status == .satisfied)
        }
        pathMonitor.start(queue: monitorQueue)
    }

    /// Process the queue and send events
    private func processQueue() async {
        // Atomic check-and-set to prevent concurrent processing
        let canProcess: Bool = queueLock.withLock {
            guard !_isProcessing && !queue.isEmpty else { return false }
            _isProcessing = true
            return true
        }

        guard canProcess else { return }

        debugLog("Processing queue with \(queueLock.withLock { queue.count }) events")

        // Drain in batches until the queue is empty or a batch makes no forward progress.
        // processQueueInternal sends only one batchSize-sized batch; without this loop a
        // manual flush() of a 100-event backlog would send just the first 10.
        // Progress check (a batch must actually remove events) prevents a busy-loop when
        // events are failing-and-requeued (transient outage) — successes and dead-letters both
        // remove events, retried-but-not-dropped events don't, so we stop and let the timer
        // retry. Counts removals directly rather than comparing before/after queue length:
        // an enqueue landing mid-batch used to make `after >= before` true and stop the drain
        // even though the batch had delivered fine.
        var madeProgress = true
        while true {
            let current = now()
            // "Nothing left" and "no longer sending" are decided together: an event added in
            // between would be left for the flush timer.
            let finished: [CheckedContinuation<Void, Never>]? = queueLock.withLock {
                let gateOpen = current >= _retryNotBefore || current < _retryGateSetAt
                if madeProgress && _isOnline && !queue.isEmpty && gateOpen { return nil }
                _isProcessing = false
                defer { sendWaiters = [] }
                return sendWaiters
            }
            if let finished = finished {
                finished.forEach { $0.resume() }
                return
            }
            madeProgress = await processQueueInternal() > 0
        }
    }
    
    /// Internal queue processing logic. Returns the number of events removed from the queue
    /// by this batch (delivered, dropped or dead-lettered).
    ///
    /// an event leaves the queue only when the server stored it (2xx), refused it
    /// as final (4xx other than 401/403/408/429: dropped and counted), kept answering 401/403/404
    /// past refusalWindow (dropped and counted), or failed maxRetryCount attempts
    /// (moved to the dead-letter store, replayed next launch). The first attempt that does
    /// not deliver ends the batch and closes the gate until the backoff or Retry-After has
    /// passed: one probe per wait while the server is down, never a burst. Every retry
    /// resends the same payload, so the same event id.
    @discardableResult
    private func processQueueInternal() async -> Int {
        // Get events to process (up to batch size)
        let eventsToProcess: [QueuedEvent] = queueLock.withLock {
            let batchSize = min(config.batchSize, queue.count)
            let batch = Array(queue.prefix(batchSize))
            _sending = Set(batch.map(\.queueNumber))
            return batch
        }

        var removed: [QueuedEvent] = []
        var updated: QueuedEvent? = nil
        var waitHint: TimeInterval? = nil
        var countsAsFailure = false
        var paused = false

        for queuedEvent in eventsToProcess {
            let response = await httpClient.sendEvent(queuedEvent.payload)

            switch response.disposition {
            case .delivered:
                debugLog("Event sent successfully: \(queuedEvent.payload.eventName)")
                removed.append(queuedEvent)
                queueLock.withLock { _consecutiveFailures = 0 }
                continue

            case .rejected:
                errorLog("Event refused by the server (HTTP \(response.statusCode)); dropped: \(queuedEvent.payload.eventName)")
                ledger.countDrop(.rejected)
                removed.append(queuedEvent)
                onDeadLetter?(queuedEvent, response.error ?? DatalyrQueueError.maxRetriesExceeded(statusCode: response.statusCode, retries: queuedEvent.retryCount + 1))
                continue

            case .refused:
                var event = queuedEvent
                let current = now()
                // A time in the future was stored before the clock was moved back: start again.
                let since = event.authRefusedSince.flatMap { $0 <= current ? $0 : nil } ?? current
                event.authRefusedSince = since
                if current - since >= Self.refusalWindow {
                    errorLog("Event refused (HTTP \(response.statusCode)) for \(Int(Self.refusalWindow / 60)) minutes; dropped: \(queuedEvent.payload.eventName)")
                    ledger.countDrop(.refused)
                    removed.append(queuedEvent)
                    onDeadLetter?(queuedEvent, response.error ?? HTTPError.authenticationFailed)
                    continue
                }
                updated = event
                countsAsFailure = true

            case .throttled(let after):
                // Backpressure, not failure: spends no attempt.
                waitHint = after
                countsAsFailure = after == nil

            case .retry(let after):
                var event = queuedEvent
                event.retryCount += 1
                waitHint = after
                countsAsFailure = true
                if event.retryCount >= config.maxRetryCount {
                    errorLog("Event failed \(config.maxRetryCount) attempts; moved to dead-letter: \(queuedEvent.payload.eventName)")
                    let reason = response.error ?? DatalyrQueueError.maxRetriesExceeded(statusCode: response.statusCode, retries: config.maxRetryCount)
                    await deadLetter(event, reason: reason)
                    removed.append(queuedEvent)
                } else {
                    debugLog("Event failed, kept for retry: \(queuedEvent.payload.eventName) (attempt \(event.retryCount))")
                    updated = event
                }
            }
            paused = true
            break // not delivered: stop this batch and wait
        }

        // Apply the outcome under the lock.
        let delay: TimeInterval? = queueLock.withLock {
            if let updated = updated, let index = queue.firstIndex(where: { $0.queueNumber == updated.queueNumber }) {
                queue[index] = updated
            }
            let numbers = Set(removed.map(\.queueNumber))
            if !numbers.isEmpty { queue.removeAll { numbers.contains($0.queueNumber) } }
            _sending = []
            guard paused else { return nil }
            if countsAsFailure { _consecutiveFailures += 1 }
            let wait = waitHint.map { Self.retryAfterWait($0) }
                ?? Self.backoff(failures: max(_consecutiveFailures, 1), base: config.retryBaseDelay)
            let current = now()
            _retryGateSetAt = current
            _retryNotBefore = current + wait
            return wait
        }

        if !removed.isEmpty || updated != nil {
            persistQueue()
        }
        if let delay = delay {
            debugLog("Delivery paused for \(String(format: "%.1f", delay))s")
            scheduleRetry(delay)
        }
        return removed.count
    }

    /// Doubling backoff from `base`, capped at maxBackoff, plus up to 25% jitter so many
    /// devices coming back from one outage do not retry in step.
    static func backoff(failures: Int, base: TimeInterval) -> TimeInterval {
        let exponent = Double(min(max(failures - 1, 0), 30))
        let raw = min(max(base, 0.1) * pow(2.0, exponent), maxBackoff)
        return min(raw * (1 + Double.random(in: 0...0.25)), maxBackoff)
    }

    /// Retry-After honoured as a minimum: the server's wait plus 0–25% jitter (so phones
    /// told the same Retry-After do not return in step), capped at maxBackoff.
    static func retryAfterWait(_ retryAfter: TimeInterval) -> TimeInterval {
        let base = min(max(retryAfter, 0), maxBackoff)
        return min(base * (1 + Double.random(in: 0...0.25)), maxBackoff)
    }

    /// Earliest time the next attempt may go out (seconds since 1970). Tests read it.
    var retryNotBefore: TimeInterval { queueLock.withLock { _retryNotBefore } }

    static func dropCountKey(_ reason: DropReason) -> String { QueueLedger.dropCountKey(reason) }

    /// Persist queue to storage. `then` runs once the queue as it is now is saved: right
    /// away, or after a later save if this one fails.
    private func persistQueue(then: (() -> Void)? = nil) {
        saveLock.withLock {
            if let then = then { onceSaved.append(then) }
            let (current, currentRevision) = queueLock.withLock { (queue, revision) }
            // Otherwise already saved by a call that got here first.
            if currentRevision != savedRevision {
                guard store.save(current) else { return }
                savedRevision = currentRevision
            }
            onceSaved.forEach { $0() }
            onceSaved = []
        }
    }

    /// Park a retry-exhausted event in a capped dead-letter store instead of silently
    /// dropping it — visible (errorLog above) and replayed once on the next launch by
    /// initializeQueue(), so a transient outage that beats the retry budget gets
    /// another delivery attempt rather than being lost.
    private func deadLetter(_ event: QueuedEvent, reason: Error) async {
        // Over capacity: the oldest non-critical entry goes first (a purchase or install
        // outlives analytics events), and every drop is counted — all under the ledger lock.
        let overflow = ledger.appendDeadLetter(event, capacity: Self.maxDeadLetter,
                                               maxBytes: Self.maxDeadLetter * Self.bytesPerEvent, isCritical: Self.isCriticalEvent)
        if overflow > 0 {
            errorLog("Dead-letter store full; dropped \(overflow) event(s)")
        }
        onDeadLetter?(event, reason)
    }
    
    /// Start the periodic flush timer (dispatch-source based so it fires without a RunLoop).
    private func startFlushTimer() {
        stopFlushTimer() // Stop any existing timer

        let timer = DispatchSource.makeTimerSource(queue: processingQueue)
        timer.schedule(deadline: .now() + config.flushInterval,
                       repeating: config.flushInterval,
                       leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }

            // Thread-safe check of state
            let shouldFlush = self.queueLock.withLock {
                self._isOnline && !self.queue.isEmpty
            }

            if shouldFlush {
                Task {
                    await self.processQueue()
                }
            }
        }
        timer.resume()
        flushTimer = timer

        debugLog("Flush timer started with interval: \(config.flushInterval)s")
    }

    /// Stop the flush timer
    private func stopFlushTimer() {
        flushTimer?.cancel()
        flushTimer = nil
        debugLog("Flush timer stopped")
    }
}

// MARK: - Queue Errors

/// Reasons an event lands in the dead-letter store, surfaced through
/// `DatalyrSDKDelegate.datalyrDidFailToSendEvent` as `.networkError`.
public enum DatalyrQueueError: LocalizedError {
    case maxRetriesExceeded(statusCode: Int, retries: Int)
    case evicted(queueSize: Int)

    public var errorDescription: String? {
        switch self {
        case .maxRetriesExceeded(let status, let retries):
            return "Event exceeded \(retries) delivery attempts (last status \(status)); moved to dead-letter"
        case .evicted(let size):
            return "Event evicted from a full offline queue (\(size)); moved to dead-letter"
        }
    }
}

// MARK: - DispatchQueue Extension

extension DispatchQueue {
    func asyncTask(_ task: @escaping () async -> Void) {
        self.async {
            Task {
                await task()
            }
        }
    }
} 