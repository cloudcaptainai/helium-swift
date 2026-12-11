import XCTest
@testable import Helium

final class DiagnosticReportMapperTests: XCTestCase {

    private let contentMapper = DiagnosticContentMapper()
    private let mapper = DiagnosticReportMapper()

    /// The format is shared verbatim with the Android SDK so support tooling can parse either.
    func testReportMatchesTheCrossPlatformFormat() {
        let content = contentMapper.mapUnavailable(
            .webviewRenderFail,
            context: DiagnosticContext(trigger: "onboarding_end")
        )

        XCTAssertEqual(
            mapper.map(content, trigger: "onboarding_end", sdkVersion: "1.2.3"),
            """
            Helium paywall diagnostic
            trigger: onboarding_end
            reason: webviewRenderFail (integrationError)
            sdk: helium-swift 1.2.3
            The paywall failed to render — The paywall's web view failed to render, or could not communicate with the SDK. Retry once; if it reproduces, copy the diagnostic report and contact Helium.
            """
        )
    }

    /// Trigger names are unrestricted strings and the body copy interpolates them, so a line
    /// break in a trigger must not add rows to the line-oriented format.
    func testTriggerLineBreaksAreEscaped() {
        let multilineTrigger = "onboarding\nend\r\nnow"
        let content = contentMapper.mapUnavailable(
            .triggerHasNoPaywall,
            context: DiagnosticContext(trigger: multilineTrigger)
        )

        let report = mapper.map(content, trigger: multilineTrigger, sdkVersion: "1.2.3")

        XCTAssertEqual(report.components(separatedBy: "\n").count, 5)
        XCTAssertTrue(report.contains(#"trigger: onboarding\nend\nnow"#))
    }

    /// The identifiers follow the five existing lines, one `key: value` per line, so parsers of
    /// the original format keep working and new ones see a fixed set of keys.
    func testIdentifiersAreAppendedAfterTheOriginalLines() {
        let content = contentMapper.mapUnavailable(
            .triggerHasNoPaywall,
            context: DiagnosticContext(trigger: "onboarding_complete")
        )

        let report = mapper.map(content, trigger: "onboarding_complete", info: DiagnosticInfoFixture.full)
        let lines = report.components(separatedBy: "\n")

        XCTAssertEqual(Array(lines.prefix(4)), [
            "Helium paywall diagnostic",
            "trigger: onboarding_complete",
            "reason: triggerHasNoPaywall (setup)",
            "sdk: helium-swift 4.16.0",
        ])
        XCTAssertEqual(Array(lines.dropFirst(5)), [
            "userId: user_8f2a91",
            "heliumPersistentId: 2F1C6A0E",
            "heliumSessionId: A902",
            "heliumInitializeId: 51E0",
            "appAccountToken: 2F1C6A0E",
            "revenueCatAppUserId: rc_1",
            "thirdPartyAnalyticsAnonymousId: anon_1",
            "paddleCustomerId: ctm_1",
            "stripeCustomerId: cus_1",
            "organizationId: org_1",
            "fetchedConfigId: 7c0e4d12",
            "configStatus: downloadSuccess",
            "configGeneratedAt: 2026-12-04T17:58:40Z",
            "app: com.example.app 3.4.1 (221)",
            "environment: sandbox",
            "wrapperSdk: expo 2.1.0",
            "generatedAt: 2026-12-04T18:02:11Z",
        ])
    }

    func testUnsetValuesPrintAsEmptyKeys() {
        let report = mapper.map(info: DiagnosticInfoFixture.minimal, paywall: nil)

        XCTAssertEqual(report, """
        Helium diagnostic
        sdk: helium-swift 4.16.0
        userId:
        heliumPersistentId: 2F1C6A0E
        heliumSessionId: A902
        heliumInitializeId: 51E0
        appAccountToken: 2F1C6A0E
        revenueCatAppUserId:
        thirdPartyAnalyticsAnonymousId:
        paddleCustomerId:
        stripeCustomerId:
        organizationId:
        fetchedConfigId:
        configStatus: notDownloadedYet
        configGeneratedAt:
        app: com.example.app 1.0
        environment: debug
        wrapperSdk:
        generatedAt: 2026-12-04T18:02:11Z
        """)
    }

    /// A report from Paywall Previews has no reason to explain, so it leads with the paywall it was
    /// opened from instead.
    func testPreviewsReportCarriesTheCurrentPaywallBlock() {
        let report = mapper.map(info: DiagnosticInfoFixture.full, paywall: DiagnosticInfoFixture.paywall)
        let lines = report.components(separatedBy: "\n")

        XCTAssertEqual(Array(lines.prefix(6)), [
            "Helium diagnostic",
            "sdk: helium-swift 4.16.0",
            "trigger: onboarding_complete",
            "paywall: Onboarding Annual v12",
            "paywallSessionId: D41B",
            "userId: user_8f2a91",
        ])
        XCTAssertEqual(lines.count, 22)
    }

    /// Developer-supplied identifiers are escaped like triggers, so a user id with a line break
    /// cannot add rows.
    func testUserIdLineBreaksAreEscaped() {
        let info = HeliumDiagnosticInfo(
            userId: "user\n1",
            heliumPersistentId: "p", heliumSessionId: "s", heliumInitializeId: "i", appAccountToken: "t",
            revenueCatAppUserId: nil, thirdPartyAnalyticsAnonymousId: nil, stripeCustomerId: nil,
            paddleCustomerId: nil, organizationId: nil, fetchedConfigId: nil, configStatus: "inProgress",
            configGeneratedAt: nil, sdk: "helium-swift", sdkVersion: "1.0.0", wrapperSdk: nil,
            wrapperSdkVersion: nil, appBundleId: "b", appVersion: "1", appBuild: "1", environment: "debug",
            generatedAt: "now"
        )

        let report = mapper.map(info: info, paywall: nil)

        XCTAssertTrue(report.contains(#"userId: user\n1"#))
        XCTAssertEqual(report.components(separatedBy: "\n").count, 19)
    }

    func testReportNamesTheNetworkCategory() {
        let content = contentMapper.mapUnavailable(
            .paywallsDownloadFail,
            context: DiagnosticContext(trigger: "checkout")
        )

        XCTAssertEqual(
            mapper.map(content, trigger: "checkout", sdkVersion: "9.9.9"),
            """
            Helium paywall diagnostic
            trigger: checkout
            reason: paywallsDownloadFail (network)
            sdk: helium-swift 9.9.9
            Paywalls failed to download — Paywalls failed to download. Check this device's connection and your Helium API key.
            """
        )
    }
}
