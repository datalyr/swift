import XCTest

final class PrivacyManifestTests: XCTestCase {

    /// identify() sends these traits when the app passes them, so the manifest names them.
    func testTheTraitsIdentifySendsAreDeclared() throws {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/DatalyrSDK/PrivacyInfo.xcprivacy")
        let manifest = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Any])
        let collected = try XCTUnwrap(manifest["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
        let types = Set(collected.compactMap { $0["NSPrivacyCollectedDataType"] as? String })
        for name in ["Name", "EmailAddress", "PhoneNumber", "UserID"] {
            XCTAssertTrue(types.contains("NSPrivacyCollectedDataType\(name)"), name)
        }
    }
}
