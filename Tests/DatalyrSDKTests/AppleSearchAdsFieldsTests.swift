import XCTest
@testable import DatalyrSDK

final class AppleSearchAdsFieldsTests: XCTestCase {

    /// The example answer in Apple's AdServices documentation.
    private let answer = """
    {"attribution":true,"orgId":40669820,"campaignId":542370539,"conversionType":"Download",
     "clickDate":"2026-04-08T17:17Z","adGroupId":542317095,"countryOrRegion":"US",
     "keywordId":87675432,"adId":542317136,"claimType":"Click"}
    """

    func testCountryAndAdOfAppleAnswerAreSent() throws {
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(answer.utf8)) as? [String: Any])
        let attribution = AppleSearchAdsAttribution(json: json)
        let sent = try XCTUnwrap(AppleSearchAdsIntegration.toDictionary(attribution))

        XCTAssertEqual(sent["asa_country_or_region"] as? String, "US")
        XCTAssertEqual(sent["asa_region"] as? String, "US")
        XCTAssertEqual(sent["asa_ad_id"] as? Int, 542317136)
        XCTAssertEqual(sent["asa_campaign_id"] as? Int, 542370539)
        XCTAssertEqual(sent["asa_keyword_id"] as? Int, 87675432)
    }

    /// The copy saved by an earlier release has no ad id.
    func testAnAnswerSavedByAnEarlierReleaseStillLoads() throws {
        let saved = Data(#"{"attribution":true,"campaignId":542370539}"#.utf8)
        let attribution = try JSONDecoder().decode(AppleSearchAdsAttribution.self, from: saved)
        XCTAssertEqual(attribution.campaignId, 542370539)
        XCTAssertNil(attribution.adId)
    }
}
