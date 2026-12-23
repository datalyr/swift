import XCTest

/// Package.swift lists only platforms the sources compile for.
final class PackageManifestTests: XCTestCase {

    private func manifest() throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Package.swift")
        return try String(contentsOf: url, encoding: .utf8)
    }

    func testPackageListsIOSAndMacOnly() throws {
        let text = try manifest()
        XCTAssertTrue(text.contains(".iOS(.v13)"))
        XCTAssertTrue(text.contains(".macOS(.v10_15)"), "without it the package does not build on a Mac")
        for other in [".tvOS(", ".watchOS(", ".visionOS(", ".macCatalyst("] {
            XCTAssertFalse(text.contains(other), "the sources do not compile for \(other)")
        }
    }

    func testPodspecIsIOSOnlyToo() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("DatalyrSDK.podspec")
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("s.ios.deployment_target = '13.0'"))
        for other in ["s.osx.", "s.tvos.", "s.watchos.", "s.visionos."] {
            XCTAssertFalse(text.contains(other))
        }
    }
}
