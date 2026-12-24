import XCTest
@testable import DatalyrSDK

/// iOS ends an app that still holds background time when it runs out, so the time must be
/// given back on expiry, and exactly once.
final class BackgroundTimeTests: XCTestCase {

    func testExpiryGivesTheTimeBackOnce() {
        var expire: (() -> Void)?
        var ended: [Int] = []
        let time = BackgroundTime(begin: { expire = $0; return 7 }, end: { ended.append($0) })
        XCTAssertEqual(ended, [])
        expire?()
        XCTAssertEqual(ended, [7])
        time.end() // the flush finishes later
        XCTAssertEqual(ended, [7])
    }

    func testFinishedWorkGivesTheTimeBackOnce() {
        var expire: (() -> Void)?
        var ended: [Int] = []
        let time = BackgroundTime(begin: { expire = $0; return 7 }, end: { ended.append($0) })
        time.end()
        expire?()
        XCTAssertEqual(ended, [7])
    }

    func testExpiryBeforeTheIdIsKnown() {
        var ended: [Int] = []
        _ = BackgroundTime(begin: { $0(); return 7 }, end: { ended.append($0) })
        XCTAssertEqual(ended, [7])
    }
}
