import XCTest
@testable import DatalyrSDK

/// State that the app, the timers and the SDK's own tasks touch at the same time.
final class SharedStateTests: XCTestCase {

    /// A deep link on the main thread while events read the attribution elsewhere.
    func testAttributionReadWhileItIsReplaced() async {
        let manager = AttributionManager()
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for i in 0..<5_000 {
                    var data = AttributionData()
                    data.utmSource = "a source with a name long enough to allocate \(i)"
                    await manager.setAttributionData(data)
                }
            }
            for _ in 0..<4 {
                group.addTask {
                    for _ in 0..<400_000 { _ = manager.getAttributionData().utmSource?.count }
                }
            }
        }
        XCTAssertNotNil(manager.getAttributionData().utmSource)
        await manager.clearAttributionData()
    }

    private final class Delegate: AutoEventsTrackingDelegate {
        func trackEvent(_ eventName: String, properties: EventData?) {}
        func autoEventsDidRotateSession(to sessionId: String) {}
    }

    /// Screens from several threads: none may be lost from the session's count, and
    /// restarting the session timer must not crash.
    func testScreensFromManyThreadsAreAllCounted() async {
        let delegate = Delegate()
        let manager = AutoEventsManager(trackingDelegate: delegate, config: AutoEventConfig())
        await manager.initialize()
        DispatchQueue.concurrentPerform(iterations: 4_000) { i in
            manager.recordScreenView("a screen with a name long enough to allocate \(i)")
        }
        XCTAssertEqual(manager.getScreenViewEnrichment()?["pageviews_in_session"] as? Int, 4_000)
        manager.destroy()
    }
}
