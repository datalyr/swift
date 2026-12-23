import Foundation

/// The one place the SDK version is written.
///
/// Everything that reports a version (`context.version`, `sdk_version`, the `User-Agent`
/// header) reads `DatalyrVersion.current`.
/// `scripts/validate.sh` fails the build if this constant and
/// `DatalyrSDK.podspec` disagree, so a release cannot half-bump again.
///
/// **When releasing: change this line and `DatalyrSDK.podspec` together.**
/// There is no build-time injection — SwiftPM has no equivalent of rollup's
/// `@rollup/plugin-replace`, and reading `Bundle`/Info.plist would report the
/// *host app's* version, not the SDK's.
public enum DatalyrVersion {
    /// Semantic version of this SDK build. Must equal `DatalyrSDK.podspec`.
    public static let current = "2.4.0"

    /// Library identifier sent as `context.library`. The server recognises
    /// the platform by this exact string: do not change it here alone.
    public static let libraryName = "@datalyr/swift"

    /// `User-Agent` header value, e.g. `@datalyr/swift/2.1.11`.
    public static var userAgent: String { "\(libraryName)/\(current)" }
}
