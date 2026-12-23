import XCTest
@testable import DatalyrSDK

/// The type of a property must not depend on whether its event was sent at once or after
/// waiting on the phone.
final class ValueTypesTests: XCTestCase {

    private let properties: EventData = [
        "bool": true,
        "objcBool": NSNumber(value: true),
        "date": Date(timeIntervalSince1970: 1_798_000_000),
        "price": Decimal(string: "9.5")!,
        "int64": Int64(7),
        "cgFloat": CGFloat(1.5),
        "url": URL(string: "https://example.com/a?b=1")!,
        "uuid": UUID(uuidString: "6F9619FF-8B86-D011-B42D-00CF4FC964FF")!,
        "text": "9.99",
        "list": [NSNumber(value: false), Int8(2)] as [Any],
    ]

    private let expected: NSDictionary = [
        "bool": true,
        "objcBool": true,
        "date": "2026-12-23T04:26:40Z",
        "price": 9.5,
        "int64": 7,
        "cgFloat": 1.5,
        "url": "https://example.com/a?b=1",
        "uuid": "6F9619FF-8B86-D011-B42D-00CF4FC964FF",
        "text": "9.99",
        "list": [false, 2] as [Any],
    ]

    /// What the server reads, as JSON text: there `true` and `1` differ.
    private func sent(_ properties: EventData) throws -> String {
        let payload = EventPayload(workspaceId: "", visitorId: "v", anonymousId: "a", sessionId: "s",
                                   eventId: "e", eventName: "n", eventData: properties)
        let client = DatalyrHTTPClient(endpoint: "https://ingest.example.invalid/track", config: HTTPClientConfig(apiKey: "dk_fake"))
        let body = client.transformForServerAPI(payload)
        let all = try XCTUnwrap(body["properties"] as? [String: Any])
        return try json(all.filter { self.properties[$0.key] != nil })
    }

    private func json(_ object: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    func testSentAtOnce() throws {
        XCTAssertEqual(try sent(properties), try json(expected))
    }

    func testSentAfterWaitingOnThePhone() throws {
        let stored = try JSONEncoder().encode(AnyCodable(properties))
        let loaded = try XCTUnwrap(JSONDecoder().decode(AnyCodable.self, from: stored).value as? [String: Any])
        XCTAssertEqual(try sent(loaded), try json(expected))
    }

    func testStoredUserProperties() throws {
        XCTAssertEqual(try json(sanitizeForJSONObject(properties)), try json(expected))
    }
}
