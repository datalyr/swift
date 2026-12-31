import XCTest
@testable import DatalyrSDK

/// A lookup that failed is asked again while the app is open, a match is never lost, and
/// what a reset() does to an open lookup. Drives the real wiring through DeferredLookupStub.
final class DeferredLookupAskAgainTests: XCTestCase {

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
    private var clock = Box<TimeInterval>(0)
    private var att = Box<UInt>(3)
    /// Runs once, when the lookup reads the ATT status: after it was allowed, before it is sent.
    private var beforeSending = Box<(() -> Void)?>(nil)
    private var folder: URL!

    private static let match: [String: Any] = ["found": true, "attribution": [
        "visitor_id": "web_vis_1", "fbclid": "fb_test_1", "utm_source": "facebook",
    ]]
    private static let identityKeys = [
        StorageKeys.userId, StorageKeys.userIdProvisional, StorageKeys.userProperties,
        StorageKeys.lastIdentityKey, StorageKeys.anonymousId, StorageKeys.visitorId,
        StorageKeys.attributionData, StorageKeys.firstLaunchTime,
        StorageKeys.searchAdsEventDropped, StorageKeys.searchAdsEventOwed, "datalyr_app_install_tracked",
    ]

    private static func clearStorage() async {
        await ATTDeferredLookupTests.clearLookupStorage()
        for key in identityKeys { await DatalyrStorage.shared.removeValue(key) }
    }

    override func setUp() async throws {
        try await super.setUp()
        URLProtocol.registerClass(DeferredLookupStub.self)
        DeferredLookupStub.reset()
        payloads = Box([])
        clock = Box(0)
        att = Box(3)
        beforeSending = Box(nil)
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("datalyr-ask-again-tests", isDirectory: true)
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

    /// A "launch" over the same storage. `queueFolder` gives it a real event queue that is
    /// offline, so its events stay on disk.
    private func launch(queueFolder: URL? = nil, searchAds: AppleSearchAdsIntegration? = nil,
                        ipEchoHost: String? = nil) async -> DatalyrSDK {
        let clock = self.clock, att = self.att, payloads = self.payloads, beforeSending = self.beforeSending
        let manager = AttributionManager()
        manager.now = { Date().addingTimeInterval(clock.value) }
        await manager.initialize()
        let platform = PlatformIntegrationManager()
        platform.attStatusProvider = {
            let hook = beforeSending.value
            beforeSending.value = nil
            hook?()
            return att.value
        }
        if let searchAds = searchAds { platform.setAppleSearchAdsForTesting(searchAds) }
        var queue: DatalyrEventQueue?
        if let queueFolder = queueFolder {
            let client = DatalyrHTTPClient(endpoint: "http://127.0.0.1:9/track",
                                           config: HTTPClientConfig(apiKey: "dk_test", workspaceId: "ws", useServerTracking: true))
            queue = DatalyrEventQueue(httpClient: client, startsNetworkMonitor: false, store: QueueStore(folder: queueFolder))
            await queue?.waitForInitialization()
            queue?.setOnlineStatus(false)
        }
        let sdk = DatalyrSDK()
        sdk.payloadObserverForTesting = { payloads.append($0) }
        sdk.configureForDeferredLookupTesting(
            config: DatalyrConfig(apiKey: "dk_test", ipEchoHost: ipEchoHost),
            attributionManager: manager,
            platformIntegrationManager: platform,
            eventQueue: queue
        )
        await sdk.loadIdentityForTesting()
        return sdk
    }

    private var requests: Int { DeferredLookupStub.bodies.count }
    private var askedIds: [String] { DeferredLookupStub.bodies.compactMap { $0["anonymous_id"] as? String } }
    private func sent(_ name: String) -> [EventPayload] { payloads.value.filter { $0.eventName == name } }
    private var matches: [EventPayload] { sent("$web_attribution_matched") }
    private var outcomes: [EventPayload] { sent("$attribution_match") }
    private var failures: Int {
        sent("$attribution_match").filter { ($0.eventData?["reason"]?.value as? String) == "request_failed" }.count
    }
    private func attempts() -> Double { DatalyrStorage.shared.getDoubleSync(StorageKeys.deferredLookupAttempts) ?? 0 }
    private func resolved() -> Bool { DatalyrStorage.shared.getDoubleSync(StorageKeys.deferredLookupResolved) == 1 }

    private func waitUntil(_ timeout: TimeInterval = 20, _ done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !done() && Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
    }
    /// Long enough for a request that must not happen.
    private func settle() async { try? await Task.sleep(nanoseconds: 300_000_000) }

    /// Runs the lookup, calls reset() while the request is under way, and waits for the answer.
    private func lookupWithResetInTheAir(_ sdk: DatalyrSDK) async {
        let before = requests
        DeferredLookupStub.holdAnswers()
        let lookup = Task { await sdk.runDeferredLookupIfEligible() }
        await waitUntil { self.requests > before }
        XCTAssertEqual(requests, before + 1, "the request is in the air")
        await sdk.reset()
        DeferredLookupStub.releaseAnswers()
        await lookup.value
    }

    /// Both chances to ask again, long after the last request.
    private func tryEverything(_ sdk: DatalyrSDK) async {
        clock.value += 60
        await sdk.askAgainIfLookupFailed()
        sdk.networkReturn.update(online: false)
        sdk.networkReturn.update(online: true)
        await settle()
    }

    // MARK: - Asking again

    /// A check that has nothing to ask must not take the lookup's place: the launch lookup
    /// would return before its answer, and app_install would go out without the match.
    func testAForegroundAtLaunchDoesNotDisturbTheLaunchLookup() async {
        for round in 0..<300 {
            await ATTDeferredLookupTests.clearLookupStorage()
            DeferredLookupStub.reset()
            let sdk = await launch()
            let foregrounds = (0..<4).map { _ in Task { for _ in 0..<20 { await sdk.askAgainIfLookupFailed() } } }
            await sdk.runDeferredLookupIfEligible()
            let answered = resolved()
            for task in foregrounds { await task.value }
            guard answered else { return XCTFail("the launch lookup was not waited for (round \(round))") }
        }
    }

    func testOfflineAtFirstOpenIsAskedWhenTheNetworkReturns() async {
        let sdk = await launch(queueFolder: folder)
        DeferredLookupStub.enqueueFailure(.notConnectedToInternet)
        DeferredLookupStub.enqueue(Self.match)
        await sdk.runDeferredLookupIfEligible()
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(attempts(), 0, "no network costs no try")

        clock.value = 5 * 60
        sdk.networkReturn.update(online: true)
        await waitUntil { self.resolved() }

        XCTAssertEqual(requests, 2)
        XCTAssertEqual(Set(askedIds), [sdk.getAnonymousId()], "the same id without a reset")
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(sdk.getAttributionData().fbclid, "fb_test_1")
        XCTAssertTrue(resolved())
        XCTAssertFalse(sdk.networkReturn.isWatching, "nothing left to wait for")
        XCTAssertEqual(QueueStore(folder: folder).load().filter { $0.payload.eventName == "$web_attribution_matched" }.count, 1)
    }

    func testNetworkThatReturnsTooSoonIsUsedWhenTheWaitIsOver() async {
        let sdk = await launch()
        sdk.askAgainGap = 1
        DeferredLookupStub.enqueueFailure(.notConnectedToInternet)
        let started = Date()
        await sdk.runDeferredLookupIfEligible()
        sdk.networkReturn.update(online: true)
        await waitUntil { self.requests == 2 }
        XCTAssertEqual(requests, 2)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 1, "not before the wait is over")
    }

    /// The network went away after the request had left: the same error, but it may have arrived.
    func testNoNetworkAfterTheRequestLeftCostsATry() async {
        let sdk = await launch()
        sdk.lookupRequestStarted = { _ in true }
        DeferredLookupStub.enqueueFailure(.notConnectedToInternet)
        await sdk.runDeferredLookupIfEligible()
        XCTAssertEqual(attempts(), 1)
        await sdk.reset()
        XCTAssertTrue(resolved(), "and a reset closes the lookup")
    }

    func testOnlyARequestThatDidNotStartWasNeverSent() {
        let offline = URLError(.notConnectedToInternet)
        XCTAssertTrue(DeferredLookup.wasNeverSent(offline, requestStarted: false))
        XCTAssertFalse(DeferredLookup.wasNeverSent(offline, requestStarted: true))
        XCTAssertFalse(DeferredLookup.wasNeverSent(offline, requestStarted: nil), "not known")
        XCTAssertFalse(DeferredLookup.wasNeverSent(URLError(.timedOut), requestStarted: false))
    }

    func testOfflineFailuresCostNoTryAndAreReportedOncePerLaunch() async {
        var sdk = await launch()
        for _ in 0..<3 {
            DeferredLookupStub.enqueueFailure(.notConnectedToInternet)
            await sdk.runDeferredLookupIfEligible()
        }
        XCTAssertEqual(requests, 3)
        XCTAssertEqual(attempts(), 0)
        XCTAssertFalse(resolved())
        XCTAssertEqual(failures, 1)

        sdk = await launch()
        DeferredLookupStub.enqueueFailure(.dataNotAllowed)
        await sdk.runDeferredLookupIfEligible()
        XCTAssertEqual(attempts(), 0)
        XCTAssertEqual(failures, 2, "a new launch reports its first one")
    }

    func testALostConnectionCostsATry() async {
        let sdk = await launch()
        DeferredLookupStub.enqueueFailure(.networkConnectionLost)
        await sdk.runDeferredLookupIfEligible()
        XCTAssertEqual(attempts(), 1, "it may have reached the server")
    }

    func testForegroundAsksOnceAndNotTwiceWithin30Seconds() async {
        let sdk = await launch()
        XCTAssertEqual(sdk.askAgainGap, 30)
        DeferredLookupStub.enqueue(status: 503, [:])
        await sdk.runDeferredLookupIfEligible()
        await sdk.askAgainIfLookupFailed()
        XCTAssertEqual(requests, 1, "too soon after the first request")
        clock.value = 31
        await sdk.askAgainIfLookupFailed()
        XCTAssertEqual(requests, 2)
    }

    func testTwoForegroundsWithin30SecondsAskOnce() async {
        let sdk = await launch()
        DeferredLookupStub.enqueueFailure(.notConnectedToInternet) // costs no try, so tries stay free
        DeferredLookupStub.enqueue(status: 503, [:])
        DeferredLookupStub.enqueue(status: 503, [:])
        await sdk.runDeferredLookupIfEligible()
        sdk.networkReturn.stop() // the network is not known to be away
        clock.value = 31
        await sdk.askAgainIfLookupFailed()
        XCTAssertEqual(requests, 2)
        clock.value = 50
        await sdk.askAgainIfLookupFailed()
        XCTAssertEqual(requests, 2, "two foregrounds within 30 s: one request")
        clock.value = 62
        await sdk.askAgainIfLookupFailed()
        XCTAssertEqual(requests, 3)
    }

    func testNothingIsAskedAgainAfterTheFirstHour() async {
        let sdk = await launch()
        DeferredLookupStub.enqueue(status: 503, [:])
        await sdk.runDeferredLookupIfEligible()
        XCTAssertTrue(sdk.networkReturn.isWatching)
        clock.value = 3601
        await tryEverything(sdk)
        XCTAssertEqual(requests, 1)
        XCTAssertFalse(sdk.networkReturn.isWatching)
        XCTAssertFalse(resolved(), "a later launch still asks")
    }

    /// A network that leads nowhere (a hotel's login page) fails every request. The last try
    /// is kept for a later launch on a good network.
    func testAskingAgainLeavesOneTryForALaterLaunch() async {
        var sdk = await launch()
        for _ in 0..<2 { DeferredLookupStub.enqueueFailure(.timedOut) }
        await sdk.runDeferredLookupIfEligible()
        for _ in 0..<4 { await tryEverything(sdk) }
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(attempts(), 2)
        XCTAssertFalse(sdk.networkReturn.isWatching)

        sdk = await launch()
        DeferredLookupStub.enqueue(Self.match)
        await sdk.runDeferredLookupIfEligible()
        XCTAssertEqual(requests, 3)
        XCTAssertEqual(matches.count, 1)
    }

    /// The limits hold for this launch even when nothing can be stored.
    func testLimitsHoldWhenStorageFails() async {
        let loseStorage = { await ATTDeferredLookupTests.clearLookupStorage() }
        var sdk = await launch()
        DeferredLookupStub.enqueue(status: 503, [:])
        DeferredLookupStub.enqueue(status: 503, [:])
        await sdk.runDeferredLookupIfEligible()
        for _ in 0..<4 {
            await loseStorage()
            await tryEverything(sdk)
        }
        XCTAssertEqual(requests, 2, "tries")

        await Self.clearStorage()
        DeferredLookupStub.reset()
        clock.value = 0
        sdk = await launch()
        for _ in 0..<12 { DeferredLookupStub.enqueueFailure(.notConnectedToInternet) }
        await sdk.runDeferredLookupIfEligible()
        for _ in 0..<8 {
            await loseStorage()
            let before = requests
            await tryEverything(sdk)
            if before < 6 { await waitUntil { self.requests > before } }
            await settle()
        }
        XCTAssertEqual(requests, 6, "requests in the first hour")
    }

    func testResetRuleHoldsWhenStorageFails() async {
        let sdk = await launch()
        DeferredLookupStub.enqueue(status: 503, [:])
        await sdk.runDeferredLookupIfEligible()
        await ATTDeferredLookupTests.clearLookupStorage() // "sent" is gone
        await sdk.reset()
        await ATTDeferredLookupTests.clearLookupStorage() // "closed" is gone
        await tryEverything(sdk)
        await sdk.runDeferredLookupIfEligible()
        XCTAssertEqual(requests, 1)
    }

    func testAtMostSixRequestsInTheFirstHour() async {
        let sdk = await launch()
        for _ in 0..<12 { DeferredLookupStub.enqueueFailure(.notConnectedToInternet) }
        await sdk.runDeferredLookupIfEligible()
        for _ in 0..<9 {
            clock.value += 60
            let before = requests
            sdk.networkReturn.update(online: false)
            sdk.networkReturn.update(online: true)
            if before < 6 { await waitUntil { self.requests > before } }
            await settle()
        }
        XCTAssertEqual(requests, 6)
        XCTAssertEqual(attempts(), 0)
        XCTAssertFalse(sdk.networkReturn.isWatching)
    }

    func testNeverTwoAtOnce() async {
        let sdk = await launch()
        DeferredLookupStub.enqueueFailure(.notConnectedToInternet)
        DeferredLookupStub.enqueue(status: 503, [:])
        await sdk.runDeferredLookupIfEligible()
        sdk.networkReturn.stop() // the network is not known to be away
        clock.value = 31
        DeferredLookupStub.holdAnswers()
        let first = Task { await sdk.askAgainIfLookupFailed() }
        await waitUntil { self.requests == 2 }
        clock.value = 90
        await sdk.askAgainIfLookupFailed()
        DeferredLookupStub.releaseAnswers()
        await first.value
        XCTAssertEqual(requests, 2, "the second call neither runs nor waits in line")
        XCTAssertEqual(attempts(), 1, "tries were left, so only the request under way stopped it")
    }

    func testAnAnswerIsNotAskedAgain() async {
        for reason in ["no_candidates", "no_web_traffic"] {
            await Self.clearStorage()
            DeferredLookupStub.reset()
            let sdk = await launch()
            DeferredLookupStub.enqueue(["found": false, "reason": reason])
            await sdk.runDeferredLookupIfEligible()
            await tryEverything(sdk)
            XCTAssertEqual(requests, 1, reason)
        }
    }

    func testATimeoutThatWasAskedAgainOwesNoRetryOfItsOwn() async {
        let sdk = await launch()
        DeferredLookupStub.enqueue(status: 503, [:])
        DeferredLookupStub.enqueueFailure(.timedOut)
        await sdk.runDeferredLookupIfEligible()
        clock.value = 31
        await sdk.askAgainIfLookupFailed()
        XCTAssertEqual(requests, 2)
        XCTAssertNil(sdk.startOwedTimeoutRetry())
    }

    // MARK: - ATT

    func testATTRefusalIsNotAskedAgainByTheNetworkOrTheForeground() async {
        att.value = 2
        let sdk = await launch()
        DeferredLookupStub.enqueue(["found": false, "reason": "att_not_authorized"])
        await sdk.runDeferredLookupIfEligible()
        await tryEverything(sdk)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(attempts(), 0)

        att.value = 3
        await sdk.refreshATTOnForeground()?.value
        XCTAssertEqual(requests, 2, "a grant asks at once, as before")
    }

    // MARK: - Keeping the answer

    func testAMatchThatCouldNotBeSavedLeavesTheLookupOpen() async throws {
        // A file where the queue's folder should be: nothing can be saved.
        try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder)
        let queueFolder = folder.appendingPathComponent("queue", isDirectory: true)
        let sdk = await launch(queueFolder: queueFolder)
        DeferredLookupStub.enqueue(Self.match)
        await sdk.runDeferredLookupIfEligible()
        XCTAssertEqual(matches.count, 1)
        XCTAssertFalse(resolved(), "not on disk: a later launch asks again")
        await tryEverything(sdk)
        XCTAssertEqual(requests, 1, "the event is still in memory, so this launch does not ask")

        // The disk works again: the next save keeps the match, and the lookup is done.
        try FileManager.default.removeItem(at: folder)
        await sdk.track("later")
        XCTAssertTrue(resolved())
        XCTAssertEqual(QueueStore(folder: queueFolder).load().filter { $0.payload.eventName == "$web_attribution_matched" }.count, 1)
    }

    /// Sent again after a failed save, or after the app was closed: one event for the server.
    func testAMatchSentTwiceHasTheSameEventId() async throws {
        try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder)
        for _ in 0..<2 {
            let sdk = await launch(queueFolder: folder.appendingPathComponent("queue", isDirectory: true))
            DeferredLookupStub.enqueue(Self.match)
            await sdk.runDeferredLookupIfEligible()
        }
        XCTAssertEqual(matches.count, 2)
        XCTAssertEqual(Set(matches.map(\.eventId)).count, 1)
        let id = try XCTUnwrap(matches.first?.eventId)
        XCTAssertEqual(outcomes.count, 2)
        XCTAssertEqual(Set(outcomes.map(\.eventId)).count, 1, "its report too")
        XCTAssertNotEqual(outcomes.first?.eventId, id)
        XCTAssertNotNil(UUID(uuidString: id))
        XCTAssertNil(matches.first?.eventData?["event_id"], "it is the event's id, not a property")
        XCTAssertNotEqual(id, DeferredLookup.fixedEventId("$web_attribution_matched", anonymousId: "anon_other"))
        XCTAssertNil(DeferredLookup.fixedEventId("$web_attribution_matched", anonymousId: ""))
    }

    // MARK: - reset() and a Search Ads answer that comes later

    private let searchAds = AppleSearchAdsAttribution(attribution: true, campaignId: 7)
    private func installWasSent() async {
        await DatalyrStorage.shared.setString("datalyr_app_install_tracked", value: "2026-12-31T00:00:00.000Z")
    }

    func testSearchAdsAnswerAfterASignedInUserLeftIsDropped() async {
        await installWasSent()
        for leave: (DatalyrSDK) async -> Void in [{ await $0.reset() }, { await $0.identify("user_2") }] {
            await DatalyrStorage.shared.removeValue(StorageKeys.searchAdsEventDropped)
            await DatalyrStorage.shared.removeValue(StorageKeys.userId)
            var sdk = await launch()
            await sdk.identify("user_1")
            await leave(sdk)
            await DatalyrStorage.shared.removeValue(StorageKeys.searchAdsEventDropped) // storage failed
            await sdk.sendSearchAdsFollowUp(searchAds)
            XCTAssertEqual(sent("$asa_attribution").count, 0, "in this launch")

            await DatalyrStorage.shared.removeValue(StorageKeys.userId)
            sdk = await launch()
            await sdk.identify("user_1")
            await leave(sdk)
            sdk = await launch() // closed before Apple answered: the next launch asks Apple again
            await sdk.sendSearchAdsFollowUp(searchAds)
            XCTAssertEqual(sent("$asa_attribution").count, 0, "after a relaunch")
        }
    }

    private final class SearchAdsStub: AppleSearchAdsIntegration {
        private let answer: AppleSearchAdsAttribution?
        init(_ answer: AppleSearchAdsAttribution?) { self.answer = answer }
        override func isAvailable() -> Bool { true }
        override func hasFetched() -> Bool { answer != nil }
        override func getAttributionData() -> AppleSearchAdsAttribution? { answer }
        override func toDictionary() -> [String: Any]? { answer.flatMap(Self.toDictionary) }
    }

    /// Apple answered and the app was closed before the event was saved.
    func testAnOwedSearchAdsEventIsSentByTheNextLaunchOnce() async throws {
        try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder)
        let queueFolder = folder.appendingPathComponent("queue", isDirectory: true)
        await launch(searchAds: SearchAdsStub(nil)).runLaunchLookupAndInstall()
        XCTAssertEqual(sent("app_install").count, 1)
        XCTAssertNil(sent("app_install").first?.eventData?["asa_campaign_id"])
        XCTAssertEqual(sent("$asa_attribution").count, 0)

        await launch(queueFolder: queueFolder, searchAds: SearchAdsStub(searchAds)).runLaunchLookupAndInstall()
        XCTAssertEqual(sent("$asa_attribution").count, 1, "not on disk: still owed")
        try FileManager.default.removeItem(at: folder)
        for _ in 0..<2 {
            await launch(queueFolder: queueFolder, searchAds: SearchAdsStub(searchAds)).runLaunchLookupAndInstall()
        }
        XCTAssertEqual(sent("$asa_attribution").count, 2, "saved: no longer owed")
        XCTAssertEqual(Set(sent("$asa_attribution").map(\.eventId)).count, 1)
        XCTAssertEqual(sent("app_install").count, 1)
    }

    func testNoSearchAdsEventIsOwedWhenTheInstallCarriedTheAnswerOrTheUserLeft() async {
        await launch(searchAds: SearchAdsStub(searchAds)).runLaunchLookupAndInstall()
        XCTAssertEqual(sent("app_install").first?.eventData?["asa_campaign_id"]?.value as? Int, 7)
        await launch(searchAds: SearchAdsStub(searchAds)).runLaunchLookupAndInstall()
        XCTAssertEqual(sent("$asa_attribution").count, 0, "app_install carried it")

        await Self.clearStorage()
        let sdk = await launch(searchAds: SearchAdsStub(nil))
        await sdk.runLaunchLookupAndInstall()
        await sdk.identify("user_1")
        await sdk.reset()
        await launch(searchAds: SearchAdsStub(searchAds)).runLaunchLookupAndInstall()
        XCTAssertEqual(sent("$asa_attribution").count, 0, "the user left")
    }

    func testSearchAdsAnswerIsKeptWhenNobodySignedOut() async {
        await installWasSent()
        let sdk = await launch()
        await sdk.identify("guest", provisional: true)
        await sdk.reset()
        await sdk.sendSearchAdsFollowUp(searchAds)
        XCTAssertEqual(sent("$asa_attribution").map(\.anonymousId), [sdk.getAnonymousId()])
        await sdk.sendSearchAdsFollowUp(searchAds)
        XCTAssertEqual(sent("$asa_attribution").count, 1, "once per launch")
        XCTAssertEqual(sent("$asa_attribution").first?.eventData?["asa_campaign_id"]?.value as? Int, 7)
    }

    // MARK: - reset()

    func testResetAfterAnAnswerNeverAsksAgain() async {
        for answer: [String: Any] in [Self.match, ["found": false, "reason": "no_candidates"],
                                      ["found": false, "reason": "no_web_traffic"]] {
            await Self.clearStorage()
            DeferredLookupStub.reset()
            var sdk = await launch()
            DeferredLookupStub.enqueue(answer)
            await sdk.runDeferredLookupIfEligible()
            await sdk.reset()
            await tryEverything(sdk)
            sdk = await launch()
            await sdk.runDeferredLookupIfEligible()
            XCTAssertEqual(requests, 1, "\(answer["reason"] ?? "match")")
        }
    }

    /// The lookup was allowed, and reset() closed it before the request went out.
    func testResetBetweenTheCheckAndTheRequestSendsNothing() async {
        let sdk = await launch()
        await sdk.identify("user_1")
        DeferredLookupStub.enqueue(status: 503, [:])
        DeferredLookupStub.enqueue(Self.match)
        await sdk.runDeferredLookupIfEligible()
        clock.value = 31
        let reset = Box<Task<Void, Never>?>(nil)
        beforeSending.value = {
            reset.value = Task.detached { await sdk.reset() }
            let deadline = Date().addingTimeInterval(20)
            while DatalyrStorage.shared.getDoubleSync(StorageKeys.deferredLookupResolved) != 1, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        await sdk.askAgainIfLookupFailed()
        await reset.value?.value
        XCTAssertNotNil(reset.value, "the reset ran after the lookup was allowed")
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(matches.count, 0)
        XCTAssertNil(sdk.getAttributionData().fbclid)
    }

    /// Not only a match: every outcome belongs to the ids that asked once a user signed out.
    func testEveryOutcomeAfterAResetInTheAirGoesToWhoeverAsked() async {
        let ownId = Box("")
        let answers: [(reason: String, enqueue: () -> Void)] = [
            ("no_candidates", { DeferredLookupStub.enqueue(["found": false, "reason": "no_candidates"]) }),
            ("no_web_traffic", { DeferredLookupStub.enqueue(["found": false, "reason": "no_web_traffic"]) }),
            ("att_not_authorized", { DeferredLookupStub.enqueue(["found": false, "reason": "att_not_authorized"]) }),
            ("identity_only", { DeferredLookupStub.enqueue(["found": true, "attribution": ["identity_only": true]]) }),
            ("self_match", { DeferredLookupStub.enqueue(["found": true, "attribution": ["visitor_id": ownId.value]]) }),
            ("matched", { DeferredLookupStub.enqueue(Self.match) }),
            ("request_failed", { DeferredLookupStub.enqueue(status: 503, [:]) }),
            ("request_failed", { DeferredLookupStub.enqueue(status: 401, [:]) }),
            ("request_failed", { DeferredLookupStub.enqueueUnparseable() }),
            ("request_failed", { DeferredLookupStub.enqueueNonHTTP() }),
            ("request_failed", { DeferredLookupStub.enqueueFailure(.timedOut) }),
            ("request_failed", { DeferredLookupStub.enqueueFailure(.notConnectedToInternet) }),
        ]
        for signedIn in [true, false] {
            for (index, answer) in answers.enumerated() {
                await Self.clearStorage()
                DeferredLookupStub.reset()
                payloads.value = []
                let sdk = await launch()
                if signedIn { await sdk.identify("user_1") }
                let before = sdk.getAnonymousId()
                ownId.value = before
                answer.enqueue()
                DeferredLookupStub.holdAnswers()
                let lookup = Task { await sdk.runDeferredLookupIfEligible() }
                await waitUntil { self.requests == 1 }
                await sdk.reset()
                await sdk.identify("user_2")
                DeferredLookupStub.releaseAnswers()
                await lookup.value
                let label = "\(answer.reason) (\(index)), signed in: \(signedIn)"
                XCTAssertEqual(outcomes.map { $0.eventData?["reason"]?.value as? String }, [answer.reason], label)
                XCTAssertEqual(outcomes.first?.anonymousId, signedIn ? before : sdk.getAnonymousId(), label)
                XCTAssertEqual(outcomes.first?.userId, signedIn ? "user_1" : "user_2", label)
            }
        }
    }

    func testAMissThatWaitedForTheIPEchoGoesToWhoeverAsked() async {
        URLProtocol.registerClass(IPEchoStub.self)
        IPEchoStub.reset()
        defer {
            URLProtocol.unregisterClass(IPEchoStub.self)
            IPEchoStub.reset()
        }
        IPEchoStub.answer(status: 404, ["error": "Not found"], delay: 1)
        let sdk = await launch(ipEchoHost: "v4.echo.example")
        await sdk.identify("user_1")
        let before = sdk.getAnonymousId()
        DeferredLookupStub.enqueue(["found": false, "reason": "no_web_traffic", "install_alt_ip_shadow": true])
        await sdk.runDeferredLookupIfEligible()
        await sdk.reset()
        await sdk.identify("user_2")
        await sdk.ipEchoMissTask?.value
        XCTAssertEqual(outcomes.map(\.anonymousId), [before])
        XCTAssertEqual(outcomes.first?.userId, "user_1")
    }

    /// reset() while a match is being saved: its report stays with the match.
    func testResetWhileAMatchIsSavedKeepsItsReportWithIt() async {
        for _ in 0..<10 {
            await Self.clearStorage()
            DeferredLookupStub.reset()
            payloads.value = []
            let sdk = await launch(queueFolder: folder.appendingPathComponent(UUID().uuidString))
            await sdk.identify("user_1")
            let before = sdk.getAnonymousId()
            let payloads = self.payloads, reset = Box<Task<Void, Never>?>(nil)
            sdk.payloadObserverForTesting = { payload in
                payloads.append(payload)
                guard payload.eventName == "$web_attribution_matched" else { return }
                reset.value = Task.detached { await sdk.reset() }
                Thread.sleep(forTimeInterval: 0.02) // the reset waits for the identity lock now
            }
            DeferredLookupStub.enqueue(Self.match)
            await sdk.runDeferredLookupIfEligible()
            await reset.value?.value
            XCTAssertNotEqual(sdk.getAnonymousId(), before, "the reset ran")
            XCTAssertEqual(matches.map(\.anonymousId), [before])
            XCTAssertEqual(outcomes.map(\.anonymousId), [before])
            XCTAssertEqual(outcomes.first?.eventData?["fbclid"]?.value as? String, "fb_test_1", "the report carries the merged match")
        }
    }

    func testResetAfterAnATTRefusalLeavesTheLookupOpen() async {
        att.value = 2
        var sdk = await launch()
        DeferredLookupStub.enqueue(["found": false, "reason": "att_not_authorized"])
        await sdk.runDeferredLookupIfEligible()
        await sdk.reset()
        XCTAssertFalse(resolved())
        await tryEverything(sdk)
        XCTAssertEqual(requests, 1)
        sdk = await launch()
        await sdk.runDeferredLookupIfEligible()
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(askedIds.last, sdk.getAnonymousId())
        XCTAssertNotEqual(askedIds.first, askedIds.last, "asked with the new id")
    }

    func testResetAfterARequestThatMayHaveArrivedNeverAsksAgain() async {
        let failures: [() -> Void] = [
            { DeferredLookupStub.enqueueFailure(.timedOut) },
            { DeferredLookupStub.enqueueFailure(.networkConnectionLost) },
            { DeferredLookupStub.enqueue(status: 503, [:]) },
            { DeferredLookupStub.enqueue(status: 429, [:]) },
            { DeferredLookupStub.enqueueUnparseable() },
        ]
        for (index, fail) in failures.enumerated() {
            await Self.clearStorage()
            DeferredLookupStub.reset()
            var sdk = await launch()
            fail()
            await sdk.runDeferredLookupIfEligible()
            XCTAssertFalse(resolved(), "open without a reset (\(index))")
            await sdk.reset()
            await tryEverything(sdk)
            await sdk.startOwedTimeoutRetry()?.value
            sdk = await launch()
            await sdk.runDeferredLookupIfEligible()
            XCTAssertEqual(requests, 1, "failure \(index)")
        }
    }

    /// An earlier request may have arrived, a later one certainly did not: still closed.
    func testAnOfflineFailureDoesNotForgetAnEarlierRequest() async {
        let sdk = await launch()
        DeferredLookupStub.enqueue(status: 503, [:])
        DeferredLookupStub.enqueueFailure(.notConnectedToInternet)
        await sdk.runDeferredLookupIfEligible()
        await sdk.runDeferredLookupIfEligible()
        XCTAssertEqual(requests, 2)
        await sdk.reset()
        XCTAssertTrue(resolved())
    }

    /// The app was closed in the middle of a request.
    func testResetAfterARequestThatNeverReturnedClosesTheLookup() async {
        let manager = AttributionManager()
        await manager.initialize()
        _ = manager.markDeferredLookupSent()
        let sdk = await launch()
        await sdk.reset()
        XCTAssertTrue(resolved())
    }

    /// Versions before this one only counted tries.
    func testResetAfterATryOfAnOlderVersionClosesTheLookup() async {
        await DatalyrStorage.shared.setDouble(StorageKeys.deferredLookupAttempts, value: 1)
        let sdk = await launch()
        await sdk.reset()
        XCTAssertTrue(resolved())
    }

    func testResetAfterOnlyOfflineFailuresAsksWithTheNewId() async {
        let sdk = await launch()
        let before = sdk.getAnonymousId()
        DeferredLookupStub.enqueueFailure(.notConnectedToInternet)
        DeferredLookupStub.enqueue(Self.match)
        await sdk.runDeferredLookupIfEligible()
        await sdk.reset()
        XCTAssertFalse(resolved())
        clock.value = 60
        sdk.networkReturn.update(online: true)
        await waitUntil { self.resolved() }
        XCTAssertEqual(askedIds, [before, sdk.getAnonymousId()])
        XCTAssertEqual(matches.map(\.anonymousId), [sdk.getAnonymousId()])
    }

    func testResetInTheAirWithAUserSignedInSendsUnderTheIdsThatAsked() async {
        let sdk = await launch(queueFolder: folder)
        await sdk.identify("user_1")
        let before = sdk.getAnonymousId()
        DeferredLookupStub.enqueue(Self.match)
        await lookupWithResetInTheAir(sdk)
        XCTAssertEqual(matches.map(\.anonymousId), [before])
        XCTAssertEqual(matches.first?.userId, "user_1")
        XCTAssertNil(sdk.getAttributionData().fbclid, "nothing merged")
        XCTAssertTrue(resolved())
        await tryEverything(sdk)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(matches.count, 1)
    }

    /// Signed in only after the request went out: the match is still not the next user's.
    func testSignInAndResetInTheAirSendsUnderTheIdsThatAsked() async {
        let sdk = await launch()
        let before = sdk.getAnonymousId()
        DeferredLookupStub.holdAnswers()
        DeferredLookupStub.enqueue(Self.match)
        let lookup = Task { await sdk.runDeferredLookupIfEligible() }
        await waitUntil { self.requests == 1 }
        await sdk.identify("user_1")
        await sdk.reset()
        DeferredLookupStub.releaseAnswers()
        await lookup.value
        XCTAssertEqual(matches.map(\.anonymousId), [before])
        XCTAssertNil(matches.first?.userId)
        XCTAssertNil(sdk.getAttributionData().fbclid)
    }

    func testResetInTheAirWithNobodySignedInSendsUnderTheNewIds() async {
        let sdk = await launch(queueFolder: folder)
        let before = sdk.getAnonymousId()
        DeferredLookupStub.enqueue(Self.match)
        await lookupWithResetInTheAir(sdk)
        XCTAssertNotEqual(before, sdk.getAnonymousId())
        XCTAssertEqual(matches.map(\.anonymousId), [sdk.getAnonymousId()])
        XCTAssertEqual(sdk.getAttributionData().fbclid, "fb_test_1", "merged")
        XCTAssertTrue(resolved())
        await tryEverything(sdk)
        XCTAssertEqual(requests, 1)
    }

    /// Our own id reflected back is no web visit, also when a reset has replaced it since.
    func testOwnIdFromBeforeTheResetIsNotAMatch() async {
        let sdk = await launch()
        DeferredLookupStub.enqueue(["found": true, "attribution": ["visitor_id": sdk.getAnonymousId()]])
        await lookupWithResetInTheAir(sdk)
        XCTAssertEqual(matches.count, 0)
    }

    func testResetInTheAirThenAMissOrAFailureNeverAsksAgain() async {
        let answers: [() -> Void] = [
            { DeferredLookupStub.enqueue(["found": false, "reason": "no_candidates"]) },
            { DeferredLookupStub.enqueueFailure(.timedOut) },
            { DeferredLookupStub.enqueue(status: 503, [:]) },
        ]
        for (index, answer) in answers.enumerated() {
            await Self.clearStorage()
            DeferredLookupStub.reset()
            let sdk = await launch()
            answer()
            await lookupWithResetInTheAir(sdk)
            await tryEverything(sdk)
            XCTAssertTrue(resolved(), "answer \(index)")
            XCTAssertEqual(requests, 1, "answer \(index)")
        }
    }

    func testResetInTheAirThenNeverSentStaysOpen() async {
        let sdk = await launch()
        DeferredLookupStub.enqueueFailure(.notConnectedToInternet)
        await lookupWithResetInTheAir(sdk)
        XCTAssertFalse(resolved())
        await tryEverything(sdk)
        await waitUntil { self.requests == 2 }
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(askedIds.last, sdk.getAnonymousId())
    }

    func testStorageHoldsNoEarlierIdAfterAReset() async {
        let answers: [() -> Void] = [
            { DeferredLookupStub.enqueue(Self.match) },
            { DeferredLookupStub.enqueueFailure(.timedOut) },
            { DeferredLookupStub.enqueueFailure(.notConnectedToInternet) },
        ]
        for (index, answer) in answers.enumerated() {
            await Self.clearStorage()
            DeferredLookupStub.reset()
            let sdk = await launch()
            await sdk.identify("user_1")
            let earlier = [sdk.getAnonymousId(), sdk.getStatus().visitorId]
            answer()
            await lookupWithResetInTheAir(sdk)
            for (key, value) in UserDefaults.standard.dictionaryRepresentation() where key.hasPrefix("datalyr_") {
                let text = (value as? Data).map { String(decoding: $0, as: UTF8.self) } ?? "\(value)"
                for id in earlier { XCTAssertFalse(text.contains(id), "\(key) (\(index))") }
            }
        }
    }

    // MARK: - NetworkReturn

    func testNetworkReturnReportsOnlyAReturn() {
        let network = NetworkReturn()
        network.watchesRealNetwork = false
        var returns = 0
        network.update(online: false)
        network.update(online: true)
        XCTAssertEqual(returns, 0, "not started")

        network.start(offline: false, seconds: 60) { returns += 1 }
        XCTAssertFalse(network.isKnownOffline)
        network.update(online: true)
        XCTAssertEqual(returns, 0, "it was never away")
        network.update(online: false)
        XCTAssertTrue(network.isKnownOffline)
        network.update(online: true)
        network.update(online: true)
        XCTAssertEqual(returns, 1)

        network.start(offline: true, seconds: 60) { returns += 1 }
        XCTAssertEqual(returns, 2, "the request found no network, but it is there now")
        network.stop()
        network.update(online: false)
        network.update(online: true)
        XCTAssertEqual(returns, 2)
        XCTAssertFalse(network.isWatching)
    }

    func testNetworkReturnStopsByItself() async {
        let network = NetworkReturn()
        network.watchesRealNetwork = false
        network.start(offline: true, seconds: 0.1) {}
        XCTAssertTrue(network.isWatching)
        await waitUntil { !network.isWatching }
        XCTAssertFalse(network.isWatching)
    }
}
