import UIKit
import XCTest
@testable import Helium

final class ControlPanelPreviewRequestTests: XCTestCase {

    func testPreviewUserContextCarriesLocaleSdkIdentityAndDeviceSystemVersion() {
        let locale: [String: Any] = ["currentCountry": "US", "storeCountryCode": "USA"]

        let context = HeliumControlPanelService.previewUserContext(locale: locale)

        let sentLocale = context["locale"] as? [String: Any]
        XCTAssertEqual(sentLocale?["currentCountry"] as? String, "US")
        XCTAssertEqual(sentLocale?["storeCountryCode"] as? String, "USA")

        let appInfo = context["applicationInfo"] as? [String: Any]
        XCTAssertEqual(appInfo?["platform"] as? String, "ios")
        XCTAssertEqual(appInfo?["heliumSdkVersion"] as? String, BuildConstants.version)
        XCTAssertEqual(appInfo?["heliumSdk"] as? String, HeliumSdkConfig.shared.heliumSdk)
        XCTAssertEqual(appInfo?["heliumWrapperSdkVersion"] as? String, HeliumSdkConfig.shared.heliumWrapperSdkVersion)
        XCTAssertEqual(appInfo?["environment"] as? String, AppReceiptsHelper.shared.getEnvironment())

        let deviceInfo = context["deviceInfo"] as? [String: Any]
        XCTAssertEqual(deviceInfo?["systemVersion"] as? String, UIDevice.current.systemVersion)
        XCTAssertFalse((deviceInfo?["systemVersion"] as? String ?? "").isEmpty)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(context))
    }
}
