// swift-tools-version: 5.7
import PackageDescription

let package = Package(
    name: "DatalyrSDK",
    // iOS is the platform the SDK is for. macOS is listed so that packages using the SDK can
    // be built and tested on a Mac (`swift build`, `swift test`). tvOS and watchOS are not:
    // the sources use UIKit classes and frameworks that do not exist there.
    platforms: [
        .iOS(.v13),
        .macOS(.v10_15)
    ],
    products: [
        .library(
            name: "DatalyrSDK",
            targets: ["DatalyrSDK"]
        ),
    ],
    dependencies: [],
    targets: [
        // Reads the ATT status when the SDK is loaded into the app process (before main()).
        .target(
            name: "DatalyrSDKLaunch",
            path: "Sources/DatalyrSDKLaunch"
        ),
        .target(
            name: "DatalyrSDK",
            dependencies: ["DatalyrSDKLaunch"],
            path: "Sources/DatalyrSDK",
            resources: [
                .copy("PrivacyInfo.xcprivacy")
            ]
        ),
        .testTarget(
            name: "DatalyrSDKTests",
            dependencies: ["DatalyrSDK"],
            path: "Tests/DatalyrSDKTests"
        ),
    ]
)
