<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/assets/banner-dark.png">
  <img alt="DATALYR iOS SDK" src=".github/assets/banner-light.png">
</picture>

<p align="center">
  <a href="https://swiftpackageindex.com/datalyr/swift"><img alt="Swift Package Manager" src="https://img.shields.io/badge/SPM-compatible-EA580C"></a>
  <a href="https://github.com/datalyr/swift/actions/workflows/ci.yml"><img alt="CI" src="https://github.com/datalyr/swift/actions/workflows/ci.yml/badge.svg"></a>
  <a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/badge/license-MIT-111111"></a>
  <a href="https://docs.datalyr.com/sdk-reference/ios"><img alt="Docs" src="https://img.shields.io/badge/docs-docs.datalyr.com-666666"></a>
</p>

# DATALYR iOS SDK

Track your iOS app with DATALYR and see which channel, campaign and ad drove every install and conversion.

- **Attribution.** Click IDs, UTMs, Apple Search Ads and SKAdNetwork data are captured and kept with the install.
- **One customer, every session.** Anonymous app activity joins the signed-in user when you call `identify()`.
- **Better ad signal.** Conversions reach your ad platforms with the data they need to optimize.
- **Privacy built in.** App Tracking Transparency is respected, and a privacy manifest ships with the SDK.

## Install

The SDK supports iOS 13 and later. The SwiftUI examples below use `App` and `onOpenURL` (iOS 14) and `.task` (iOS 15); the tracking permission prompt needs iOS 14.5.

**Swift Package Manager:**

1. In Xcode, open **File > Add Package Dependencies**.
2. Enter `https://github.com/datalyr/swift`.
3. Select version 2.5.0.
4. Add the `DatalyrSDK` product to your app target.

Or add it to `Package.swift`:

```swift
.package(url: "https://github.com/datalyr/swift", from: "2.5.0")
```

**CocoaPods:**

```ruby
pod 'DatalyrSDK', :git => 'https://github.com/datalyr/swift.git', :tag => '2.5.0'
```

CocoaPods no longer accepts new versions, so install 2.4.0 and later from the Git tag. The newest version on CocoaPods is 2.3.0.

Run `pod install`. Then open the generated `.xcworkspace`.

Find your API key in DATALYR under **Settings → API**. The key starts with `dk_`.

## Quick start

Start the SDK when the app launches. In a SwiftUI app:

```swift
import SwiftUI
import DatalyrSDK

@main
struct MyApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .task {
                    do {
                        try await DatalyrSDK.shared.initialize(config: DatalyrConfig(apiKey: "dk_your_api_key"))
                    } catch {
                        print("DATALYR did not start: \(error)")
                    }
                }
                .onOpenURL { url in
                    Task { await DatalyrSDK.shared.handleDeepLink(url) }
                }
        }
    }
}
```

In a UIKit app, call `initialize` in a `Task` in `application(_:didFinishLaunchingWithOptions:)`.

Then track what people do:

```swift
// An action
await DatalyrSDK.shared.track("signup_started", eventData: ["plan": "pro"])

// Tie the install to your user after sign-in
await DatalyrSDK.shared.identify("user_123", properties: ["email": "user@example.com"])

// A conversion with its value
await DatalyrSDK.shared.trackPurchase(value: 49.0, currency: "USD", productId: "pro_monthly")

// On logout only
await DatalyrSDK.shared.reset()
```

Events are saved on the phone first. Without a connection they wait there and are sent later.

### Links that open your app

Pass every link that opens the app to `handleDeepLink`, as `onOpenURL` does above. Otherwise the click IDs and UTMs in it are lost. In a UIKit app, call it for custom links and for universal links:

```swift
import UIKit
import DatalyrSDK

class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    // The app was closed
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        let links = options.urlContexts.map(\.url) + options.userActivities.compactMap(\.webpageURL)
        links.forEach(handle)
    }

    // The app was open: custom link
    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        contexts.map(\.url).forEach(handle)
    }

    // The app was open: universal link
    func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
        userActivity.webpageURL.map(handle)
    }

    private func handle(_ url: URL) {
        Task { await DatalyrSDK.shared.handleDeepLink(url) }
    }
}
```

### Tracking permission

The SDK never shows Apple's tracking prompt by itself. To show it, add `NSUserTrackingUsageDescription` to `Info.plist`, and call this at a moment of your choice:

```swift
let status = await DatalyrSDK.shared.requestTrackingAuthorization() // 3 = allowed
```

If your app shows the prompt itself, call `await DatalyrSDK.shared.updateTrackingAuthorization()` after the person has answered. The advertising ID is read only when tracking is allowed.

### Subscriptions

If your app uses RevenueCat or Superwall, connect their webhooks to DATALYR for subscription revenue. Do not send that revenue with `trackPurchase()`.

### StoreKit 2 purchases

If your app sells through StoreKit 2 directly, pass the SDK's app account token with each purchase. Apple returns the token with the sale, so the sale can be matched to the install that made it.

```swift
var options: Set<Product.PurchaseOption> = []
if let token = DatalyrSDK.shared.appAccountToken() {
    options.insert(.appAccountToken(token))
}
let result = try await product.purchase(options: options)
```

- The token is `nil` until `initialize()` has finished.
- `reset()` creates a new token. Read it again for each purchase; do not store it.
- Purchases started outside your app, such as a redeemed offer code, carry no token.
- Apple accepts one token per purchase. If you already send your own, keep it.

The SDK does not call StoreKit or change a purchase.

## Check it works

1. Delete the app from a test device or simulator.
2. Install and open the app.
3. In DATALYR, open **Events**.
4. Confirm that an `app_install` event arrives within 30 seconds.

If no event arrives, set `debug: true` in `DatalyrConfig`. Then read the `[Datalyr]` lines in the Xcode console.

## Set up with an AI agent

Your AI agent can install the SDK for you. Connect the agent to the DATALYR MCP server at `https://mcp.datalyr.com/mcp`. Then ask it to install tracking. See [DATALYR MCP](https://docs.datalyr.com/datalyr-mcp).

## Documentation

- [iOS SDK reference](https://docs.datalyr.com/sdk-reference/ios): every method, option and event
- [Changelog](CHANGELOG.md)
- Other SDKs: [Web](https://github.com/datalyr/web) · [React Native](https://github.com/datalyr/react-native) · [Node](https://github.com/datalyr/api)

## Support

- Bugs and feature requests: [open an issue](https://github.com/datalyr/swift/issues/new/choose)
- Security reports: see [SECURITY.md](SECURITY.md)
- Other questions: [datalyr.com](https://datalyr.com)

## License

MIT. See [LICENSE](LICENSE).
