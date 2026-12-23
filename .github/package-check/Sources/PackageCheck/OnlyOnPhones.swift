import DatalyrSDK
import SwiftUI
import UIKit

// Public API that exists on iOS only. The job `public-api` builds for the Mac and cannot see
// it, so it is used here: if it disappears or changes its form, this no longer compiles.

struct CheckView: View {
    var body: some View {
        Text("Home").datalyrScreen("Home", properties: ["a": 1]).datalyrTrack("tap", properties: ["a": 1])
    }
}

func checkViewController(_ controller: UIViewController) {
    DatalyrSDK.enableAutomaticScreenTracking()
    controller.datalyrTrackScreenView()
    controller.datalyrTrack("tap", properties: ["a": 1])
}

@available(iOS 14.5, *)
func checkTrackingPrompt() async -> [UInt] {
    let a: UInt = await DatalyrSDK.shared.requestTrackingAuthorization()
    let b: UInt = await DatalyrSDK.requestTrackingAuthorization()
    return [a, b]
}

func checkConversionValues(_ encoder: ConversionValueEncoder, _ result: ConversionResult) async throws {
    let bridge: AdAttributionKitBridge = .shared
    let info: AttributionInfo = bridge.getAttributionInfo()
    let framework: AttributionFramework = info.framework
    let facts: [Bool] = [
        info.supportsReengagement, info.supportsOverlappingWindows, bridge.isAdAttributionKitAvailable,
        bridge.isSKAN4Available, bridge.isAttributionAvailable, bridge.supportsReengagement,
        bridge.supportsOverlappingWindows,
    ]
    let dictionary: [String: Any] = info.dictionary
    print(framework.rawValue as String, info.version as String, facts, dictionary)

    if #available(iOS 16.1, *) {
        print([SKANCoarseValue.low, .medium, .high].map { $0.rawValue as String })
    }

    do {
        try await bridge.registerForAttribution()
        for coarse in [CoarseConversionValue.low, .medium, .high] {
            try await bridge.updatePostbackConversionValue(fineValue: 1, coarseValue: coarse, lockWindow: false)
        }
        if #available(iOS 14.0, *) { bridge.updateConversionValue(1) }
        if #available(iOS 17.4, *) {
            try await bridge.updateReengagementConversionValue(fineValue: 1, coarseValue: .low, lockWindow: false)
        }
        try await bridge.updateFromConversionResult(result)
        try await bridge.trackConversion(encoder: encoder, event: "purchase", properties: ["revenue": 1])
    } catch AttributionError.unsupportedIOSVersion, AttributionError.invalidConversionValue {
        // Known.
    } catch AttributionError.updateFailed(underlying: let error) {
        print(error, AttributionError.updateFailed(underlying: error).errorDescription as String? ?? "")
    }
}
