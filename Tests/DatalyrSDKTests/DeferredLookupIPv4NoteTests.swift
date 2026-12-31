import XCTest
@testable import DatalyrSDK

/// The IPv4 note: when the answer of an install lookup asks for it, the SDK makes one request
/// and puts what comes back in the event about that lookup, and in no other. The request is a
/// stand-in here, so nothing is contacted.
final class DeferredLookupIPv4NoteTests: XCTestCase {

    private static let note = "v2.bm90ZQ.c2ln"
    private static func body(_ token: Any = note) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: ["family": "v4", "token": token, "bound": true]), as: UTF8.self)
    }
    private static func ticket(_ n: Int = 1) -> String { "t1.dGlja2V0\(n).c2ln" }
    private static func asks(_ more: [String: Any] = [:]) -> [String: Any] {
        ["found": false, "reason": "no_candidates", "window_minutes": 180,
         "install_alt_ip_shadow": true, "install_alt_ip_ticket": ticket()].merging(more) { $1 }
    }

    /// The stand-in: writes down every request, and answers at once unless `holds`.
    private final class Notes {
        private let lock = NSLock()
        private var _asked: [(ask: IPv4Note.Ask, anonymousId: String)] = []
        private var _held: [(String?) -> Void] = []
        private var _answers: [String?]
        private let holds: Bool
        /// Runs when a request starts.
        var onRequest: (() -> Void)?

        /// The answers in order, the last one again and again.
        init(_ answers: String?..., holds: Bool = false) {
            _answers = answers
            self.holds = holds
        }
        var asked: [(ask: IPv4Note.Ask, anonymousId: String)] { lock.withLock { _asked } }
        var tickets: [String] { asked.map(\.ask.ticket) }

        func request(_ ask: IPv4Note.Ask, _ anonymousId: String, _ completion: @escaping (String?) -> Void) {
            onRequest?()
            let answer: String?? = lock.withLock {
                _asked.append((ask, anonymousId))
                if holds {
                    _held.append(completion)
                    return .none
                }
                return .some(_answers.count > 1 ? _answers.removeFirst() : _answers[0])
            }
            if case .some(let body) = answer { completion(body) }
        }
        /// Answers the held request with this 0-based index.
        func release(_ index: Int, _ body: String?) { lock.withLock { _held[index] }(body) }
    }

    private final class Box<T> {
        private let lock = NSLock()
        private var _value: T
        init(_ v: T) { _value = v }
        var value: T {
            get { lock.withLock { _value } }
            set { lock.withLock { _value = newValue } }
        }
        func append<E>(_ e: E) where T == [E] { lock.withLock { _value.append(e) } }
    }

    private var payloads = Box<[EventPayload]>([])
    private var att = Box<UInt>(3)
    private var folder: URL!
    private var queueFolder: URL { folder.appendingPathComponent("queue", isDirectory: true) }

    private static func clearStorage() async {
        await ATTDeferredLookupTests.clearLookupStorage()
        for key in [StorageKeys.userId, StorageKeys.userIdProvisional, StorageKeys.userProperties,
                    StorageKeys.lastIdentityKey, StorageKeys.anonymousId, StorageKeys.visitorId,
                    StorageKeys.attributionData, StorageKeys.firstLaunchTime] {
            await DatalyrStorage.shared.removeValue(key)
        }
    }

    override func setUp() async throws {
        try await super.setUp()
        URLProtocol.registerClass(DeferredLookupStub.self)
        DeferredLookupStub.reset()
        payloads = Box([])
        att = Box(3)
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("datalyr-ipv4-note-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        await Self.clearStorage()
    }

    override func tearDown() async throws {
        URLProtocol.unregisterClass(DeferredLookupStub.self)
        DeferredLookupStub.reset()
        try? FileManager.default.removeItem(at: folder)
        await Self.clearStorage()
        try await super.tearDown()
    }

    /// A "launch" over the same storage, with a real event queue that is offline.
    private func launch(_ notes: Notes, ipEchoHost: String? = nil) async -> DatalyrSDK {
        let manager = AttributionManager()
        await manager.initialize()
        let platform = PlatformIntegrationManager()
        let att = self.att, payloads = self.payloads
        platform.attStatusProvider = { att.value }
        let client = DatalyrHTTPClient(endpoint: "http://127.0.0.1:9/track",
                                       config: HTTPClientConfig(apiKey: "dk_test", workspaceId: "ws", useServerTracking: true))
        let queue = DatalyrEventQueue(httpClient: client, startsNetworkMonitor: false, store: QueueStore(folder: queueFolder))
        await queue.waitForInitialization()
        queue.setOnlineStatus(false)
        let sdk = DatalyrSDK()
        sdk.payloadObserverForTesting = { payloads.append($0) }
        sdk.configureForDeferredLookupTesting(
            config: DatalyrConfig(apiKey: "dk_test", ipEchoHost: ipEchoHost),
            attributionManager: manager, platformIntegrationManager: platform, eventQueue: queue
        )
        sdk.requestIPv4Note = notes.request
        await sdk.loadIdentityForTesting()
        return sdk
    }

    /// Asks the lookup, which answers `answer`, and waits for the event about it.
    private func look(_ sdk: DatalyrSDK, _ answer: [String: Any]) async {
        DeferredLookupStub.enqueue(answer)
        await sdk.runDeferredLookupIfEligible()
        await sdk.ipv4NoteTask?.value
    }

    private var events: [EventPayload] { payloads.value.filter { $0.eventName == "$attribution_match" } }
    private func text(_ event: EventPayload?, _ key: String) -> String? { event?.eventData?[key]?.value as? String }
    private var sentNotes: [String?] { events.map { text($0, IPv4Note.field) } }
    private var reasons: [String?] { events.map { text($0, "reason") } }
    private func requestsCounted() -> Double { DatalyrStorage.shared.getDoubleSync(StorageKeys.ipv4NoteRequests) ?? 0 }
    private func used() -> Bool { DatalyrStorage.shared.getDoubleSync(StorageKeys.ipv4NoteUsed) == 1 }

    private func waitUntil(_ timeout: TimeInterval = 20, _ done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !done() && Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    // MARK: - What counts as being asked

    func testAMissTheFlagAndAWellFormedTicket() {
        XCTAssertEqual(IPv4Note.ask(fromLookupAnswer: Self.asks()), IPv4Note.Ask(ticket: Self.ticket(), host: nil))
        let longest = "t1.\(String(repeating: "a", count: 505)).sig"
        XCTAssertEqual(longest.count, 512)
        XCTAssertNotNil(IPv4Note.ask(fromLookupAnswer: Self.asks(["install_alt_ip_ticket": longest])))
        let bad: [Any] = [NSNull(), "", 7, [:] as [String: Any], "t1", "t1.", "t1.a", "t1..b", "t1.a.", "t1.a.b.c", "t2.a.b",
                          "T1.a.b", "xt1.a.b", "t1.a b.c", "t1.a.b\n", "t1.a.b\r\nX: y", "t1.é.b", longest + "n"]
        for ticket in bad {
            XCTAssertNil(IPv4Note.ask(fromLookupAnswer: Self.asks(["install_alt_ip_ticket": ticket])), "\(ticket)")
        }
        for flag in [NSNull(), false, "true", 1] as [Any] {
            XCTAssertNil(IPv4Note.ask(fromLookupAnswer: Self.asks(["install_alt_ip_shadow": flag])), "\(flag)")
        }
        for found in [true, NSNull(), 0] as [Any] {
            XCTAssertNil(IPv4Note.ask(fromLookupAnswer: Self.asks(["found": found])), "\(found)")
        }
        // As they come from the server, a 1 or 0 can also be read as true or false.
        for text in [#"{"found":0,"install_alt_ip_shadow":true,"install_alt_ip_ticket":"t1.a.b"}"#,
                     #"{"found":false,"install_alt_ip_shadow":1,"install_alt_ip_ticket":"t1.a.b"}"#] {
            let answer = try! JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
            XCTAssertNil(IPv4Note.ask(fromLookupAnswer: answer), text)
        }
        for key in ["found", "install_alt_ip_shadow", "install_alt_ip_ticket"] {
            var answer = Self.asks()
            answer[key] = nil
            XCTAssertNil(IPv4Note.ask(fromLookupAnswer: answer), "without \(key)")
        }
    }

    func testANamedHostMustBeAPlainLowerCaseNameUnderDatalyrCom() {
        for host in ["v4.datalyr.com", "a-1.b.datalyr.com", String(repeating: "a", count: 88) + ".datalyr.com"] {
            XCTAssertEqual(IPv4Note.ask(fromLookupAnswer: Self.asks(["install_alt_ip_host": host])),
                           IPv4Note.Ask(ticket: Self.ticket(), host: host))
        }
        for host in ["", NSNull(), 7, "datalyr.com", ".datalyr.com", "v4.datalyr.com:443", "v4.datalyr.com/x", "V4.datalyr.com",
                     "v4.DATALYR.com", "v4.datalyr.com.", "datalyr.com.example.com", "v4.datalyr.com.example.com", "xdatalyr.com",
                     "user@v4.datalyr.com", "https://v4.datalyr.com", " v4.datalyr.com", "v4.datalyr.com\n", "v4..datalyr.com",
                     "v_4.datalyr.com", String(repeating: "a", count: 89) + ".datalyr.com"] as [Any] {
            XCTAssertNil(IPv4Note.ask(fromLookupAnswer: Self.asks(["install_alt_ip_host": host])), "\(host)")
        }
    }

    func testOnlyAWellFormedNoteIsTakenFromTheAnswer() {
        XCTAssertEqual(IPv4Note.note(fromBody: Self.body()), Self.note)
        let longest = "v2.\(String(repeating: "a", count: 505)).sig"
        XCTAssertEqual(IPv4Note.note(fromBody: Self.body(longest)), longest)
        for bad in ["v1.a.b", "v3.a.b", "v2.a", "v2.a.b.c", "v2.a.b\n", "", 7, NSNull(), longest + "n"] as [Any] {
            XCTAssertNil(IPv4Note.note(fromBody: Self.body(bad)), "\(bad)")
        }
        for bad in ["", "not json", "<html>", "null", "[]", "\"v2.a.b\"", "{}"] {
            XCTAssertNil(IPv4Note.note(fromBody: bad), bad)
        }
    }

    // MARK: - Asked

    func testOneRequestWithTheTicketAndTheIdOfTheLookupAndTheNoteInItsEvent() async {
        let notes = Notes(Self.body())
        let sdk = await launch(notes)
        await look(sdk, Self.asks())
        let asker = DeferredLookupStub.bodies.first?["anonymous_id"] as? String
        XCTAssertNotNil(asker)
        XCTAssertEqual(notes.asked.map(\.ask), [IPv4Note.Ask(ticket: Self.ticket(), host: nil)])
        XCTAssertEqual(notes.asked.map(\.anonymousId), [asker])
        XCTAssertEqual(sentNotes, [Self.note])
        XCTAssertEqual(reasons, ["no_candidates"])
        XCTAssertEqual(events.first?.anonymousId, asker)
        XCTAssertEqual(events.first?.eventData?["match_window_minutes"]?.value as? Int, 180)
        await waitUntil { self.used() }
        XCTAssertTrue(used())
        let stored = QueueStore(folder: queueFolder).load().filter { $0.payload.eventName == "$attribution_match" }
        XCTAssertEqual(stored.map { text($0.payload, IPv4Note.field) }, [Self.note])
        await sdk.track("later")
        XCTAssertNil(payloads.value.last?.eventData?[IPv4Note.field], "in no other event")
    }

    func testAnAcceptableHostIsHandedOver() async {
        let notes = Notes(Self.body())
        await look(launch(notes), Self.asks(["install_alt_ip_host": "v4.datalyr.com"]))
        XCTAssertEqual(notes.asked.map(\.ask.host), ["v4.datalyr.com"])
        XCTAssertEqual(sentNotes, [Self.note])
    }

    func testNoRequestUnlessTheServerAsks() async {
        for (name, answer) in [
            ("no ask", ["found": false, "reason": "no_candidates"]),
            ("no ticket", ["found": false, "reason": "no_candidates", "install_alt_ip_shadow": true]),
            ("a bad ticket", Self.asks(["install_alt_ip_ticket": "v1.a.b"])),
            ("a host that is not acceptable", Self.asks(["install_alt_ip_host": "v4.example.com"])),
            ("a match", Self.asks(["found": true, "attribution": ["visitor_id": "web", "fbclid": "click"]])),
        ] as [(String, [String: Any])] {
            await Self.clearStorage()
            payloads.value = []
            let notes = Notes(Self.body())
            // Also with the old option set: it is ignored.
            let sdk = await launch(notes, ipEchoHost: "v4.example.com")
            await look(sdk, answer)
            XCTAssertEqual(notes.asked.count, 0, name)
            XCTAssertNil(sdk.ipv4NoteTask, name)
            XCTAssertEqual(sentNotes, [nil], name)
        }
    }

    func testAnAskInAnAnswerThatIsNot200IsIgnored() async {
        let notes = Notes(Self.body())
        let sdk = await launch(notes)
        DeferredLookupStub.enqueue(status: 503, Self.asks())
        await sdk.runDeferredLookupIfEligible()
        XCTAssertEqual(notes.asked.count, 0)
        XCTAssertEqual(reasons, ["request_failed"])
    }

    func testTheReasonIsNotLookedAt() async {
        for reason in ["request_failed", "no_web_traffic", "att_not_authorized", "something_new"] {
            await Self.clearStorage()
            payloads.value = []
            let notes = Notes(Self.body())
            await look(launch(notes), Self.asks(["reason": reason]))
            XCTAssertEqual(notes.asked.count, 1, reason)
            XCTAssertEqual(sentNotes, [Self.note], reason)
            XCTAssertEqual(reasons, [reason])
        }
    }

    func testAPlatformWithoutTheRequestSendsTheEventAtOnce() async {
        let sdk = await launch(Notes(Self.body()))
        sdk.requestIPv4Note = nil
        await look(sdk, Self.asks())
        XCTAssertNil(sdk.ipv4NoteTask)
        XCTAssertEqual(sentNotes, [nil])
        XCTAssertEqual(requestsCounted(), 0)
        #if os(iOS)
        XCTAssertNotNil(IPv4Note.platformRequest)
        #else
        XCTAssertNil(IPv4Note.platformRequest)
        #endif
    }

    func testAppStartDoesNotWaitForTheNote() async {
        let notes = Notes(nil, holds: true)
        let sdk = await launch(notes)
        DeferredLookupStub.enqueue(Self.asks())
        await sdk.runDeferredLookupIfEligible()
        await waitUntil { notes.asked.count == 1 }
        XCTAssertEqual(events.count, 0, "the lookup is over while the note is still awaited")
        notes.release(0, Self.body())
        await sdk.ipv4NoteTask?.value
        XCTAssertEqual(sentNotes, [Self.note])
    }

    func testAFailureSendsTheEventAtOnceWithoutTheNote() async {
        for body in [nil, "not json", Self.body("v1.a.b")] {
            await Self.clearStorage()
            payloads.value = []
            let started = Date()
            await look(launch(Notes(body)), Self.asks())
            XCTAssertLessThan(Date().timeIntervalSince(started), 2.5)
            XCTAssertEqual(sentNotes, [nil])
            XCTAssertFalse(used())
        }
    }

    func testNoAnswerSendsTheEventAfterThreeSecondsOnce() async {
        let notes = Notes(nil, holds: true)
        let sdk = await launch(notes)
        let started = Date()
        await look(sdk, Self.asks())
        let seconds = Date().timeIntervalSince(started)
        XCTAssertGreaterThan(seconds, 2.9)
        XCTAssertLessThan(seconds, 6)
        XCTAssertEqual(sentNotes, [nil])
        notes.release(0, Self.body())
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(sentNotes, [nil], "an answer after the limit changes nothing")
        XCTAssertFalse(used())
    }

    func testNeitherTheTicketNorTheNoteIsInALogLine() async {
        let lines = Box<[String]>([])
        let write = DatalyrLogOutput.write, config = DatalyrSDK.shared.config
        DatalyrLogOutput.write = { lines.append($0) }
        DatalyrSDK.shared.config = DatalyrConfig(apiKey: "dk_test", debug: true)
        defer {
            DatalyrLogOutput.write = write
            DatalyrSDK.shared.config = config
        }
        await look(launch(Notes(Self.body())), Self.asks())
        await waitUntil { self.used() }
        XCTAssertEqual(sentNotes, [Self.note])
        let log = lines.value.joined(separator: "\n")
        XCTAssertTrue(log.contains("$attribution_match"), "debug lines are on")
        for secret in [Self.note, Self.ticket()] { XCTAssertFalse(log.contains(secret)) }
    }

    // MARK: - Background time

    /// Background time as iOS gives it, with the expiry in the test's hands.
    private final class Awake {
        private let lock = NSLock()
        private var expiry: (() -> Void)?
        private var _log: [String] = []
        var log: [String] { lock.withLock { _log } }
        /// What is looked at when the time is given back.
        var atEnd: () -> String = { "" }

        func begin(_ onExpiry: @escaping () -> Void) -> BackgroundTime? {
            BackgroundTime(begin: { expire in
                self.lock.withLock { self.expiry = expire }
                self.add("begin")
                return 7
            }, end: { self.add("end \($0) \(self.atEnd())") }, onExpiry: onExpiry)
        }
        func add(_ line: String) { lock.withLock { _log.append(line) } }
        /// iOS calls this when the time is over. Returns when the handler has.
        func expire() async {
            let expiry = lock.withLock { self.expiry }
            await withCheckedContinuation { done in
                DispatchQueue.global().async {
                    expiry?()
                    done.resume()
                }
            }
        }
    }

    private func savedEvents() -> [EventPayload] {
        QueueStore(folder: queueFolder).load().map(\.payload).filter { $0.eventName == "$attribution_match" }
    }

    /// Like launch(), with background time. It writes down how many events are saved at its end.
    private func launch(_ notes: Notes, _ awake: Awake) async -> DatalyrSDK {
        let sdk = await launch(notes)
        awake.atEnd = { "saved \(self.savedEvents().count)" }
        notes.onRequest = { awake.add("request") }
        sdk.noteBackgroundTime = awake.begin
        return sdk
    }

    func testTheAppStaysAwakeFromBeforeTheRequestUntilTheEventIsSaved() async {
        let notes = Notes(nil, holds: true), awake = Awake()
        let sdk = await launch(notes, awake)
        DeferredLookupStub.enqueue(Self.asks())
        await sdk.runDeferredLookupIfEligible()
        await waitUntil { notes.asked.count == 1 }
        XCTAssertEqual(awake.log, ["begin", "request"])
        notes.release(0, Self.body())
        await sdk.ipv4NoteTask?.value
        XCTAssertEqual(sentNotes, [Self.note])
        XCTAssertEqual(awake.log, ["begin", "request", "end 7 saved 1"])
        await awake.expire()
        XCTAssertEqual(awake.log.count, 3, "given back once")

        await look(sdk, ["found": false, "reason": "no_candidates"])
        XCTAssertEqual(awake.log.count, 3, "no request, no background time")
    }

    func testWhenTheTimeRunsOutTheEventIsSavedAtOnceWithoutTheNote() async {
        let notes = Notes(nil, holds: true), awake = Awake()
        let sdk = await launch(notes, awake)
        DeferredLookupStub.enqueue(Self.asks())
        await sdk.runDeferredLookupIfEligible()
        await waitUntil { notes.asked.count == 1 }
        XCTAssertEqual(savedEvents().count, 0)
        await awake.expire()
        XCTAssertEqual(awake.log, ["begin", "request", "end 7 saved 1"], "saved before iOS may suspend the app")
        XCTAssertEqual(savedEvents().map { text($0, "reason") }, ["no_candidates"])
        XCTAssertEqual(sentNotes, [nil])
        notes.release(0, Self.body())
        await sdk.ipv4NoteTask?.value
        XCTAssertEqual(sentNotes, [nil], "a later answer changes nothing")
        XCTAssertEqual(awake.log.count, 3)
        XCTAssertFalse(used())
    }

    func testTimeThatRunsOutBeforeTheWaitBeginsIsNotMissed() async {
        let stop = IPv4Note.Stop()
        stop.call()
        let started = Date()
        let note = await IPv4Note.fetch(IPv4Note.Ask(ticket: Self.ticket(), host: nil), anonymousId: "anon_12345",
                                        with: { _, _, _ in }, stop: stop)
        XCTAssertNil(note)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.5)
    }

    func testTheTimeIsGivenBackEvenIfSavingHangs() async {
        let notes = Notes(nil, holds: true), awake = Awake()
        let sdk = await launch(notes, awake)
        let hang = DispatchSemaphore(value: 0)
        sdk.payloadObserverForTesting = { _ in hang.wait() }
        DeferredLookupStub.enqueue(Self.asks())
        await sdk.runDeferredLookupIfEligible()
        await waitUntil { notes.asked.count == 1 }
        let started = Date()
        await awake.expire()
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertEqual(awake.log, ["begin", "request", "end 7 saved 0"])
        hang.signal()
        await sdk.ipv4NoteTask?.value
        XCTAssertEqual(awake.log.count, 3)
        XCTAssertEqual(savedEvents().count, 1)
    }

    // MARK: - How often

    func testNeverAgainOnceANoteIsInASavedEvent() async {
        let notes = Notes(Self.body())
        await look(launch(notes), Self.asks())
        await waitUntil { self.used() }
        await look(launch(notes), Self.asks(["install_alt_ip_ticket": Self.ticket(2)]))
        XCTAssertEqual(DeferredLookupStub.bodies.count, 2)
        XCTAssertEqual(notes.asked.count, 1)
        XCTAssertEqual(sentNotes, [Self.note, nil])
    }

    func testAfterAFailureANewTicketAsksAgainAndTheSameOneDoesNot() async {
        let notes = Notes(nil, Self.body())
        let sdk = await launch(notes)
        await look(sdk, Self.asks())
        await look(sdk, Self.asks())
        XCTAssertEqual(notes.tickets, [Self.ticket()], "the same ticket")
        await look(sdk, Self.asks(["install_alt_ip_ticket": Self.ticket(2)]))
        XCTAssertEqual(notes.tickets, [Self.ticket(), Self.ticket(2)])
        XCTAssertEqual(sentNotes, [nil, nil, Self.note])
    }

    func testNeverMoreThanThreeRequestsAcrossLaunchesCountedBeforeTheyStart() async {
        let notes = Notes(nil)
        let counted = Box<[Double]>([])
        notes.onRequest = { counted.append(self.requestsCounted()) }
        for n in 1...5 {
            await DatalyrStorage.shared.removeValue(StorageKeys.deferredLookupAttempts)
            await look(launch(notes), Self.asks(["install_alt_ip_ticket": Self.ticket(n)]))
        }
        XCTAssertEqual(DeferredLookupStub.bodies.count, 5)
        XCTAssertEqual(events.count, 5)
        XCTAssertEqual(notes.tickets, [1, 2, 3].map(Self.ticket))
        XCTAssertEqual(counted.value, [1, 2, 3])
    }

    func testTheLimitsHoldWhenStorageForgets() async {
        let manager = AttributionManager()
        await manager.initialize()
        let allowed: [Bool] = (1...5).map { n in
            DatalyrStorage.shared.removeValueSync(StorageKeys.ipv4NoteRequests)
            return manager.claimIPv4NoteRequest(ticket: Self.ticket(n))
        }
        XCTAssertEqual(allowed, [true, true, true, false, false])

        let other = AttributionManager()
        await other.initialize()
        other.markIPv4NoteUsed()
        DatalyrStorage.shared.removeValueSync(StorageKeys.ipv4NoteUsed)
        DatalyrStorage.shared.removeValueSync(StorageKeys.ipv4NoteRequests)
        XCTAssertFalse(other.claimIPv4NoteRequest(ticket: Self.ticket(9)))
    }

    func testClosedBeforeTheAnswerTheNextLaunchAsksAgain() async {
        let closed = Notes(nil, holds: true)
        let first = await launch(closed)
        DeferredLookupStub.enqueue(Self.asks())
        await first.runDeferredLookupIfEligible()
        await waitUntil { closed.asked.count == 1 }
        XCTAssertFalse(used())
        let notes = Notes(Self.body())
        await look(launch(notes), Self.asks(["install_alt_ip_ticket": Self.ticket(2)]))
        XCTAssertEqual(notes.tickets, [Self.ticket(2)])
        XCTAssertEqual(sentNotes, [Self.note])
        await first.ipv4NoteTask?.value
    }

    func testAnEventThatCouldNotBeSavedDoesNotCountAsUsed() async throws {
        // A file where the queue's folder should be: nothing can be saved.
        try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder)
        let notes = Notes(Self.body())
        await look(launch(notes), Self.asks())
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(sentNotes, [Self.note])
        XCTAssertFalse(used())
        await look(launch(notes), Self.asks(["install_alt_ip_ticket": Self.ticket(2)]))
        XCTAssertEqual(notes.asked.count, 2, "the next launch asks again")
    }

    // MARK: - Only in the event of its own lookup

    func testTwoLookupsCloseTogetherEachHaveTheirOwnNoteOrNone() async {
        for secondHasNote in [false, true] {
            await Self.clearStorage()
            payloads.value = []
            let notes = Notes(nil, holds: true)
            let sdk = await launch(notes)
            DeferredLookupStub.enqueue(Self.asks())
            await sdk.runDeferredLookupIfEligible()
            await waitUntil { notes.asked.count == 1 }
            let first = sdk.ipv4NoteTask
            DeferredLookupStub.enqueue(Self.asks(["reason": "no_web_traffic", "install_alt_ip_ticket": Self.ticket(2)]))
            await sdk.runDeferredLookupIfEligible()
            await waitUntil { notes.asked.count == 2 }
            notes.release(1, secondHasNote ? Self.body("v2.second.x") : nil)
            await sdk.ipv4NoteTask?.value
            if secondHasNote { await waitUntil { self.used() } }
            notes.release(0, Self.body("v2.first.x"))
            await first?.value
            XCTAssertEqual(reasons, ["no_web_traffic", "no_candidates"])
            XCTAssertEqual(sentNotes, secondHasNote ? ["v2.second.x", nil] : [nil, "v2.first.x"])
        }
    }

    func testResetOrAnAccountSwitchInBetweenDropsTheNoteAndKeepsTheEvent() async {
        let changes: [(String, (DatalyrSDK) async -> Void)] = [
            ("reset()", { await $0.reset() }),
            ("reset() of a signed-in user", { await $0.identify("user_a"); await $0.reset() }),
            ("an account switch", { await $0.identify("user_a"); await $0.identify("user_b") }),
        ]
        for (name, change) in changes {
            await Self.clearStorage()
            payloads.value = []
            let notes = Notes(nil, holds: true)
            let sdk = await launch(notes)
            DeferredLookupStub.enqueue(Self.asks())
            await sdk.runDeferredLookupIfEligible()
            await waitUntil { notes.asked.count == 1 }
            await change(sdk)
            notes.release(0, Self.body())
            await sdk.ipv4NoteTask?.value
            XCTAssertEqual(sentNotes, [nil], name)
            XCTAssertFalse(used(), name)
        }
    }

    /// Two lookups wait for their note when the signed-in user leaves: both events are theirs.
    func testALogoutWhileTwoLookupsWaitSendsBothEventsAsTheUserWhoAsked() async {
        let notes = Notes(nil, holds: true)
        let sdk = await launch(notes)
        await sdk.identify("user_a")
        let asker = sdk.getAnonymousId()
        DeferredLookupStub.enqueue(Self.asks())
        await sdk.runDeferredLookupIfEligible()
        await waitUntil { notes.asked.count == 1 }
        let first = sdk.ipv4NoteTask
        DeferredLookupStub.enqueue(Self.asks(["reason": "no_web_traffic", "install_alt_ip_ticket": Self.ticket(2)]))
        await sdk.runDeferredLookupIfEligible()
        await waitUntil { notes.asked.count == 2 }
        await sdk.reset()
        await sdk.identify("user_b")
        XCTAssertEqual(events.count, 0, "both were still waiting")
        notes.release(0, Self.body("v2.first.x"))
        await first?.value
        notes.release(1, Self.body("v2.second.x"))
        await sdk.ipv4NoteTask?.value
        XCTAssertEqual(reasons, ["no_candidates", "no_web_traffic"])
        XCTAssertEqual(events.map(\.userId), ["user_a", "user_a"])
        XCTAssertEqual(events.map(\.anonymousId), [asker, asker])
        XCTAssertEqual(sentNotes, [nil, nil])
        XCTAssertFalse(used())
    }

    func testResetWhileTheLookupIsInTheAirMakesNoRequest() async {
        let notes = Notes(Self.body())
        let sdk = await launch(notes)
        DeferredLookupStub.holdAnswers()
        DeferredLookupStub.enqueue(Self.asks())
        let lookup = Task { await sdk.runDeferredLookupIfEligible() }
        await waitUntil { DeferredLookupStub.bodies.count == 1 }
        await sdk.reset()
        DeferredLookupStub.releaseAnswers()
        await lookup.value
        XCTAssertEqual(notes.asked.count, 0)
        XCTAssertEqual(sentNotes, [nil])
    }

    func testTheNoteIsKeptWhenOnlyTheTrackingPermissionChangedOrTheUserSignedIn() async {
        let notes = Notes(nil, holds: true)
        let sdk = await launch(notes)
        DeferredLookupStub.enqueue(Self.asks())
        await sdk.runDeferredLookupIfEligible()
        await waitUntil { notes.asked.count == 1 }
        att.value = 2
        await sdk.refreshATTOnForeground()?.value
        await sdk.identify("user_a")
        notes.release(0, Self.body())
        await sdk.ipv4NoteTask?.value
        XCTAssertEqual(sentNotes, [Self.note])
        XCTAssertEqual(events.first?.eventData?["att_status"].map { "\($0.value)" }, "2")
    }

    // MARK: - The same facts about the phone

    func testEveryOutcomeNamesThePhoneAsItsLookupDid() async {
        let match: [String: Any] = ["found": true, "attribution": ["visitor_id": "web", "fbclid": "click"]]
        for (status, answer) in [(200, Self.asks()), (200, ["found": false, "reason": "no_web_traffic"]), (503, [:]), (200, match)] {
            await Self.clearStorage()
            payloads.value = []
            DeferredLookupStub.reset()
            let sdk = await launch(Notes(Self.body()))
            DeferredLookupStub.enqueue(status: status, answer)
            await sdk.runDeferredLookupIfEligible()
            await sdk.ipv4NoteTask?.value
            let lookup = DeferredLookupStub.bodies.first
            XCTAssertEqual(events.count, 1)
            for (asked, told) in [("platform", "platform"), ("os_version", "os_version"), ("device_model", "device_model"),
                                  ("timezone", "timezone"), ("language", "locale")] {
                XCTAssertNotNil(lookup?[asked] as? String, asked)
                XCTAssertEqual(text(events.first, told), lookup?[asked] as? String, asked)
            }
            await sdk.track("later")
            XCTAssertEqual(text(payloads.value.last, "locale"), Locale.current.identifier, "other events stay as they are")
        }
    }

    /// The language of the phone, not the one this app is shown in.
    func testTheEventCarriesTheLanguageOfTheLookup() async {
        let key = "AppleLanguages"
        let before = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        UserDefaults.standard.setVolatileDomain(before.merging([key: ["de-DE"]]) { $1 }, forName: UserDefaults.argumentDomain)
        defer { UserDefaults.standard.setVolatileDomain(before, forName: UserDefaults.argumentDomain) }
        await look(launch(Notes(Self.body())), Self.asks())
        let asked = DeferredLookupStub.bodies.first?["language"] as? String
        XCTAssertNotNil(asked)
        XCTAssertNotEqual(asked, Locale.current.identifier, "the two differ in form, or this test proves nothing")
        XCTAssertEqual(text(events.first, "locale"), asked)
    }
}
