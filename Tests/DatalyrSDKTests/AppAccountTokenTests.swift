import XCTest
@testable import DatalyrSDK

/// appAccountToken(): the UUID inside the install's anonymous id, for StoreKit 2's
/// `appAccountToken` purchase option. Read-only: no purchase or event changes.
final class AppAccountTokenTests: XCTestCase {

    func testTokenIsTheUUIDInsideTheAnonymousId() {
        let uuid = UUID()
        XCTAssertEqual(DatalyrSDK.appAccountToken(fromAnonymousId: "anon_\(uuid.uuidString)"), uuid)
        // Lower-case UUIDs (other SDKs' format) read the same.
        XCTAssertEqual(DatalyrSDK.appAccountToken(fromAnonymousId: "anon_\(uuid.uuidString.lowercased())"), uuid)
        // Reversible: "anon_" + token is the anonymous id again (upper-case, as this SDK writes it).
        let token = DatalyrSDK.appAccountToken(fromAnonymousId: "anon_\(uuid.uuidString)")
        XCTAssertEqual(token.map { "anon_\($0.uuidString)" }, "anon_\(uuid.uuidString)")
    }

    func testAnythingElseIsNil() {
        for id in ["", "anon_", "anon_not-a-uuid", uuidWithoutPrefix(), "user_\(UUID().uuidString)", "ANON_\(UUID().uuidString)"] {
            XCTAssertNil(DatalyrSDK.appAccountToken(fromAnonymousId: id), id)
        }
    }

    func testInstanceReadsItsOwnAnonymousId() async {
        let key = StorageKeys.anonymousId
        let saved = await DatalyrStorage.shared.getString(key)
        let uuid = UUID()
        await DatalyrStorage.shared.setString(key, value: "anon_\(uuid.uuidString)")
        let sdk = DatalyrSDK()
        XCTAssertNil(sdk.appAccountToken(), "nil before the ids are loaded")
        await sdk.loadIdentityForTesting()
        XCTAssertEqual(sdk.appAccountToken(), uuid)
        XCTAssertEqual(sdk.appAccountToken(), sdk.appAccountToken(), "stable across calls")
        if let saved = saved {
            await DatalyrStorage.shared.setString(key, value: saved)
        } else {
            await DatalyrStorage.shared.removeValue(key)
        }
    }

    private func uuidWithoutPrefix() -> String { UUID().uuidString }
}
