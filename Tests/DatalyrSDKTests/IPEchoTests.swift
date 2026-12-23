import XCTest
@testable import DatalyrSDK

/// Stubs GET /attribution/ip-echo for URLSession.shared.
final class IPEchoStub: URLProtocol {
    private static let lock = NSLock()
    private static var _requests: [URLRequest] = []
    private static var _status = 200
    private static var _body: [String: Any] = ["family": "v4", "token": IPEchoTests.token]
    private static var _delay: TimeInterval = 0

    static var requests: [URLRequest] { lock.withLock { _requests } }
    static func answer(status: Int = 200, _ body: [String: Any], delay: TimeInterval = 0) {
        lock.withLock { _status = status; _body = body; _delay = delay }
    }
    static func reset() {
        lock.withLock {
            _requests = []; _status = 200; _delay = 0
            _body = ["family": "v4", "token": IPEchoTests.token]
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.path == "/attribution/ip-echo"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (status, body, delay): (Int, [String: Any], TimeInterval) = Self.lock.withLock {
            Self._requests.append(request)
            return (Self._status, Self._body, Self._delay)
        }
        let respond = { [self] in
            let http = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: (try? JSONSerialization.data(withJSONObject: body)) ?? Data())
            client?.urlProtocolDidFinishLoading(self)
        }
        if delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: respond)
        } else {
            respond()
        }
    }
    override func stopLoading() {}
}

/// The IP echo: off by default; asked at most once per install, only when the host is
/// configured and the lookup's own miss answer turns it on; the token rides on the
/// `$attribution_match` miss event only.
final class IPEchoTests: XCTestCase {

    static let token = "v1.MS4yLjMuNHx2NHwxNzY1NzM0NDAwMDAw.c2lnbmF0dXJlLXNpZ25hdHVyZS1zaWduYXR1cmUtc2ln"
    private static let host = "v4.echo.example"

    private final class Box<T> {
        private let lock = NSLock()
        private var _value: T
        init(_ v: T) { _value = v }
        var value: T {
            get { lock.withLock { _value } }
            set { lock.withLock { _value = newValue } }
        }
    }

    private var events = Box<[(String, EventData?)]>([])

    override func setUp() async throws {
        try await super.setUp()
        URLProtocol.registerClass(DeferredLookupStub.self)
        URLProtocol.registerClass(IPEchoStub.self)
        DeferredLookupStub.reset()
        IPEchoStub.reset()
        events = Box([])
        await ATTDeferredLookupTests.clearLookupStorage()
        await DatalyrStorage.shared.removeValue(StorageKeys.firstLaunchTime)
    }

    override func tearDown() async throws {
        URLProtocol.unregisterClass(DeferredLookupStub.self)
        URLProtocol.unregisterClass(IPEchoStub.self)
        DeferredLookupStub.reset()
        IPEchoStub.reset()
        await ATTDeferredLookupTests.clearLookupStorage()
        try await super.tearDown()
    }

    private func launch(host: String? = IPEchoTests.host) async -> DatalyrSDK {
        let manager = AttributionManager()
        await manager.initialize()
        let platform = PlatformIntegrationManager()
        platform.attStatusProvider = { 3 }
        let sdk = DatalyrSDK()
        let events = self.events
        sdk.trackObserverForTesting = { name, data in events.value.append((name, data)) }
        sdk.configureForDeferredLookupTesting(
            config: DatalyrConfig(apiKey: "dk_test", ipEchoHost: host),
            attributionManager: manager,
            platformIntegrationManager: platform
        )
        return sdk
    }

    private var misses: [EventData] {
        events.value.filter { $0.0 == "$attribution_match" }.compactMap { $0.1 }
    }

    private func runLookup(_ sdk: DatalyrSDK) async {
        await sdk.runDeferredLookupIfEligible()
        await sdk.ipEchoMissTask?.value
    }

    // MARK: - Pure rules

    func testEchoURLNeedsABareHostname() {
        XCTAssertEqual(DeferredLookup.ipEchoURL(host: "v4.echo.example")?.absoluteString,
                       "https://v4.echo.example/attribution/ip-echo")
        XCTAssertEqual(DeferredLookup.ipEchoURL(host: "  v4.echo.example \n")?.host, "v4.echo.example")
        for bad in [nil, "", "   ", "https://v4.echo.example", "v4.echo.example/x", "v4.echo.example:443",
                    "user@v4.echo.example", "v4 echo.example", "localhost", ".echo.example", "-echo.example"] {
            XCTAssertNil(DeferredLookup.ipEchoURL(host: bad), String(describing: bad))
        }
    }

    func testOnlyAPermittedMissWithTheSwitchOnOpensTheEcho() {
        let on: [String: Any] = ["found": false, "reason": "no_candidates", "install_alt_ip_shadow": true]
        XCTAssertTrue(DeferredLookup.shouldFetchIPEchoToken(responseBody: on, host: Self.host))
        XCTAssertFalse(DeferredLookup.shouldFetchIPEchoToken(responseBody: on, host: nil), "no host: off")
        XCTAssertFalse(DeferredLookup.shouldFetchIPEchoToken(responseBody: on, host: ""), "empty host: off")
        var noSwitch = on; noSwitch.removeValue(forKey: "install_alt_ip_shadow")
        XCTAssertFalse(DeferredLookup.shouldFetchIPEchoToken(responseBody: noSwitch, host: Self.host), "default off")
        var notTrue = on; notTrue["install_alt_ip_shadow"] = "true"
        XCTAssertFalse(DeferredLookup.shouldFetchIPEchoToken(responseBody: notTrue, host: Self.host))
        var att = on; att["reason"] = "att_not_authorized"
        XCTAssertFalse(DeferredLookup.shouldFetchIPEchoToken(responseBody: att, host: Self.host),
                       "the workspace's ATT rule refused the lookup: no echo")
        var found = on; found["found"] = true
        XCTAssertFalse(DeferredLookup.shouldFetchIPEchoToken(responseBody: found, host: Self.host), "a match: no echo")
    }

    func testTokenParsing() {
        XCTAssertEqual(DeferredLookup.ipV4Token(fromEchoBody: ["family": "v4", "token": Self.token]), Self.token)
        XCTAssertNil(DeferredLookup.ipV4Token(fromEchoBody: ["family": "v6", "token": Self.token]))
        XCTAssertNil(DeferredLookup.ipV4Token(fromEchoBody: ["family": "v4", "token": "1.2.3.4"]))
        XCTAssertNil(DeferredLookup.ipV4Token(fromEchoBody: ["family": "v4", "token": "v1." + String(repeating: "a", count: 600)]))
        XCTAssertNil(DeferredLookup.ipV4Token(fromEchoBody: ["family": "v4"]))
        XCTAssertNil(DeferredLookup.ipV4Token(fromEchoBody: ["error": "IPv4 only"]))
    }

    // MARK: - Wiring

    func testSwitchOnAttachesTheTokenToTheMissOnceAndSendsNoIdentifier() async {
        DeferredLookupStub.enqueue(["found": false, "reason": "no_web_traffic", "window_minutes": 180,
                                    "install_alt_ip_shadow": true])
        let sdk = await launch()
        await runLookup(sdk)
        XCTAssertEqual(IPEchoStub.requests.count, 1)
        let request = IPEchoStub.requests[0]
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.host, Self.host)
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Datalyr-API-Key"), "no API key to the echo")
        XCTAssertNil(request.url?.query, "nothing in the URL")
        XCTAssertEqual(misses.count, 1)
        XCTAssertEqual(misses[0]["ip_v4_token"] as? String, Self.token)
        XCTAssertEqual(misses[0]["reason"] as? String, "no_web_traffic")
        XCTAssertEqual(misses[0]["match_window_minutes"] as? Int, 180)

        // A later miss on the same install: no second echo, no token, sent at once.
        DeferredLookupStub.enqueue(["found": false, "reason": "no_candidates", "install_alt_ip_shadow": true])
        await DatalyrStorage.shared.removeValue(StorageKeys.deferredLookupResolved)
        let relaunched = await launch()
        await runLookup(relaunched)
        XCTAssertEqual(IPEchoStub.requests.count, 1, "at most once per install")
        XCTAssertNil(relaunched.ipEchoMissTask)
        XCTAssertEqual(misses.count, 2)
        XCTAssertNil(misses[1]["ip_v4_token"])
    }

    func testSwitchAbsentMakesNoEchoRequest() async {
        DeferredLookupStub.enqueue(["found": false, "reason": "no_web_traffic"])
        let sdk = await launch()
        await runLookup(sdk)
        XCTAssertEqual(IPEchoStub.requests.count, 0)
        XCTAssertNil(sdk.ipEchoMissTask)
        XCTAssertEqual(misses.count, 1)
        XCTAssertNil(misses[0]["ip_v4_token"])
    }

    func testNoHostMakesNoEchoRequestEvenWithTheSwitchOn() async {
        DeferredLookupStub.enqueue(["found": false, "reason": "no_web_traffic", "install_alt_ip_shadow": true])
        let sdk = await launch(host: nil)
        await runLookup(sdk)
        XCTAssertEqual(IPEchoStub.requests.count, 0)
        XCTAssertEqual(misses.count, 1)
        XCTAssertNil(misses[0]["ip_v4_token"])
        let attempted = await DatalyrStorage.shared.getBool(StorageKeys.ipEchoAttempted)
        XCTAssertNotEqual(attempted, true, "nothing spent while off")
    }

    func testEchoRefusedOrUnreachableSendsTheMissWithoutAToken() async {
        IPEchoStub.answer(status: 404, ["error": "Not found"])
        DeferredLookupStub.enqueue(["found": false, "reason": "no_web_traffic", "install_alt_ip_shadow": true])
        let sdk = await launch()
        await runLookup(sdk)
        XCTAssertEqual(IPEchoStub.requests.count, 1)
        XCTAssertEqual(misses.count, 1)
        XCTAssertNil(misses[0]["ip_v4_token"])
        XCTAssertEqual(misses[0]["reason"] as? String, "no_web_traffic")
    }

    func testEchoTimeoutIsShortAndTheMissStillGoesOut() async {
        IPEchoStub.answer(["family": "v4", "token": Self.token], delay: DeferredLookup.ipEchoTimeout + 2)
        DeferredLookupStub.enqueue(["found": false, "reason": "no_web_traffic", "install_alt_ip_shadow": true])
        let sdk = await launch()
        let started = Date()
        await runLookup(sdk)
        XCTAssertLessThan(Date().timeIntervalSince(started), DeferredLookup.ipEchoTimeout + 1.5)
        XCTAssertEqual(misses.count, 1)
        XCTAssertNil(misses[0]["ip_v4_token"])
    }

    func testLookupDoesNotWaitForTheEcho() async {
        IPEchoStub.answer(["family": "v4", "token": Self.token], delay: 1.5)
        DeferredLookupStub.enqueue(["found": false, "reason": "no_web_traffic", "install_alt_ip_shadow": true])
        let sdk = await launch()
        let started = Date()
        await sdk.runDeferredLookupIfEligible()
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0, "the lookup returns before the echo answers")
        let spentEarly = await DatalyrStorage.shared.getBool(StorageKeys.ipEchoAttempted)
        XCTAssertNotEqual(spentEarly, true, "the once-per-install mark waits for the miss event")
        await sdk.ipEchoMissTask?.value
        XCTAssertEqual(misses.count, 1)
        XCTAssertEqual(misses[0]["ip_v4_token"] as? String, Self.token)
        let spent = await DatalyrStorage.shared.getBool(StorageKeys.ipEchoAttempted)
        XCTAssertEqual(spent, true, "marked once the miss is sent")
    }

    func testEchoMissPassesWindowMinutesThroughLikeThePlainMiss() async {
        DeferredLookupStub.enqueue(["found": false, "reason": "no_web_traffic", "window_minutes": "180",
                                    "install_alt_ip_shadow": true])
        let sdk = await launch()
        await runLookup(sdk)
        XCTAssertEqual(misses.count, 1)
        XCTAssertEqual(misses[0]["match_window_minutes"] as? String, "180", "same value as the plain miss path")
    }

    func testATTRefusalNeverAsksTheEcho() async {
        DeferredLookupStub.enqueue(["found": false, "reason": "att_not_authorized", "install_alt_ip_shadow": true])
        let sdk = await launch()
        await runLookup(sdk)
        XCTAssertEqual(IPEchoStub.requests.count, 0)
    }

    func testAMatchNeverAsksTheEcho() async {
        DeferredLookupStub.enqueue(["found": true, "install_alt_ip_shadow": true,
                                    "attribution": ["visitor_id": "web_visitor_1", "fbclid": "fb.1"]])
        let sdk = await launch()
        await runLookup(sdk)
        XCTAssertEqual(IPEchoStub.requests.count, 0)
    }
}
