import XCTest
@testable import DatalyrSDK

/// NaN and infinity (a price divided by a quantity of zero, say) have no JSON form.
/// JSONSerialization raises an Objective-C exception for them, which Swift cannot catch, so
/// one such value used to end the host app; and one in the queue stopped the whole queue
/// from being saved.
final class NonFiniteNumberTests: XCTestCase {

    private let odd: EventData = [
        "nan": Double.nan,
        "infinity": Double.infinity,
        "float": -Float.infinity,
        "number": NSNumber(value: Double.nan),
        "decimal": NSDecimalNumber.notANumber,
        "swiftDecimal": Decimal.nan,
        "cgFloat": CGFloat.nan,
        "nested": ["nan": Double.nan, "kept": 1] as [String: Any],
        "list": [1.5, Double.nan] as [Any],
        "price": 9.99,
        "currency": "USD",
    ]

    override func setUp() async throws {
        try await super.setUp()
        IngestStub.reset()
        DatalyrHTTPClient.protocolClassesForTesting = [IngestStub.self]
        await DatalyrStorage.shared.removeValue(StorageKeys.eventQueue)
        await DatalyrStorage.shared.removeValue(StorageKeys.deadLetterQueue)
    }

    override func tearDown() async throws {
        DatalyrHTTPClient.protocolClassesForTesting = nil
        IngestStub.reset()
        await DatalyrStorage.shared.removeValue(StorageKeys.eventQueue)
        await DatalyrStorage.shared.removeValue(StorageKeys.deadLetterQueue)
        try await super.tearDown()
    }

    private func payload(_ data: EventData?, userProperties: UserProperties? = nil) -> EventPayload {
        EventPayload(workspaceId: "", visitorId: "v", anonymousId: "a", sessionId: "s",
                     eventId: UUID().uuidString, eventName: "purchase", eventData: data,
                     userProperties: userProperties)
    }

    private func client() -> DatalyrHTTPClient {
        DatalyrHTTPClient(endpoint: "https://ingest.example.invalid/track", config: HTTPClientConfig(apiKey: "dk_fake"))
    }

    func testEventIsSentWithoutTheNumbersThatHaveNoJSONForm() async throws {
        XCTAssertTrue(validateEventData(odd))

        let response = await client().sendEvent(payload(odd, userProperties: ["ltv": Double.infinity, "plan": "pro"]))
        XCTAssertTrue(response.success)
        XCTAssertEqual(IngestStub.eventIds.count, 1)

        let wire = client().transformForServerAPI(payload(odd, userProperties: ["ltv": Double.infinity, "plan": "pro"]))
        let props = try XCTUnwrap(wire["properties"] as? [String: Any])
        for key in ["nan", "infinity", "float", "number", "decimal", "swiftDecimal", "cgFloat"] {
            XCTAssertNil(props[key], "\(key) must be left out")
        }
        XCTAssertEqual(props["price"] as? Double, 9.99)
        XCTAssertEqual(props["currency"] as? String, "USD")
        XCTAssertEqual((props["nested"] as? [String: Any])?.keys.sorted(), ["kept"])
        XCTAssertEqual((props["list"] as? [Any])?.count, 1)
        let context = try XCTUnwrap(wire["context"] as? [String: Any])
        XCTAssertEqual((context["userProperties"] as? [String: Any])?.keys.sorted(), ["plan"])
    }

    func testOneSuchValueDoesNotStopTheQueueFromBeingSaved() async throws {
        let queue = DatalyrEventQueue(httpClient: client(), config: QueueConfig(flushInterval: 3600),
                                      startsNetworkMonitor: false)
        await queue.waitForInitialization()
        queue.setOnlineStatus(false)
        await queue.enqueue(payload(["price": 1.0]))
        await queue.enqueue(payload(odd))
        await queue.enqueue(payload(["price": 2.0]))

        // What the next launch finds.
        let relaunched = DatalyrEventQueue(httpClient: client(), config: QueueConfig(flushInterval: 3600),
                                           startsNetworkMonitor: false)
        await relaunched.waitForInitialization()
        relaunched.setOnlineStatus(false)
        XCTAssertEqual(relaunched.getStats().queueSize, 3)
        await relaunched.clear()
    }
}
