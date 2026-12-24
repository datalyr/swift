Pod::Spec.new do |s|
  s.name             = 'DatalyrSDK'
  s.version          = '2.5.0'
  s.summary          = 'Server-side attribution tracking SDK for iOS'
  s.description      = <<-DESC
    DATALYR SDK for iOS with server-side tracking.
    Features include attribution tracking, SKAdNetwork integration,
    Apple Search Ads attribution, offline event queuing, and automatic
    session management.
  DESC

  s.homepage         = 'https://datalyr.com'
  s.license          = { :type => 'MIT', :file => 'LICENSE' }
  s.author           = { 'DATALYR' => 'sdk@datalyr.com' }
  s.source           = {
    :git => 'https://github.com/datalyr/swift.git',
    :tag => s.version.to_s
  }

  s.ios.deployment_target = '13.0'
  s.swift_version    = '5.0'

  s.source_files     = 'Sources/DatalyrSDK/**/*.swift', 'Sources/DatalyrSDKLaunch/**/*.{h,m}'
  # Reads the ATT status when the SDK is loaded (before main()); see TrackingStatusAtStart.swift.
  s.public_header_files = 'Sources/DatalyrSDKLaunch/include/*.h'
  # Ship the privacy manifest to CocoaPods installs (SPM already does via Package.swift).
  s.resource_bundles = { 'DatalyrSDK' => ['Sources/DatalyrSDK/PrivacyInfo.xcprivacy'] }
  s.frameworks       = 'Foundation', 'UIKit', 'StoreKit'
  s.weak_frameworks  = 'AdServices', 'AdAttributionKit', 'AppTrackingTransparency'

  s.requires_arc     = true
end
