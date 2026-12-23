// swift-tools-version: 5.7
import PackageDescription

// A small library that uses the SDK the way an app does: as a dependency, with public API
// only. CI builds it for iOS devices.
let package = Package(
    name: "PackageCheck",
    platforms: [.iOS(.v13)],
    products: [.library(name: "PackageCheck", targets: ["PackageCheck"])],
    dependencies: [.package(name: "DatalyrSDK", path: "../..")],
    targets: [
        .target(name: "PackageCheck", dependencies: [.product(name: "DatalyrSDK", package: "DatalyrSDK")])
    ]
)
