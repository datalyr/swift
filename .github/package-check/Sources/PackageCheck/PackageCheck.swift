import DatalyrSDK
import Foundation

public enum PackageCheck {
    public static func start(apiKey: String) async throws {
        try await DatalyrSDK.shared.initialize(config: DatalyrConfig(apiKey: apiKey))
        await DatalyrSDK.shared.identify("user_1", properties: ["email": "user@example.com"])
        await DatalyrSDK.shared.screen("Home")
        await DatalyrSDK.shared.track("sign_up", eventData: ["plan": "pro", "at": Date()])
        await DatalyrSDK.shared.trackPurchase(value: 9.99, currency: "USD", productId: "pro_monthly")
        await DatalyrSDK.shared.flush()
    }

    public static func open(_ url: URL) async {
        await DatalyrSDK.shared.handleDeepLink(url)
    }
}
