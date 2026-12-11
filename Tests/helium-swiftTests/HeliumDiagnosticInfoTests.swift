import XCTest
@testable import Helium

final class HeliumDiagnosticInfoTests: XCTestCase {

    private let rowsMapper = DiagnosticInfoRowsMapper()

    func testLiveSnapshotCarriesTheIdentityAndAppFacts() {
        let now = Date(timeIntervalSince1970: 1_765_000_000)

        let info = HeliumDiagnosticInfo.live(now: now)

        XCTAssertEqual(info.heliumPersistentId, HeliumIdentityManager.shared.getHeliumPersistentId())
        XCTAssertEqual(info.heliumSessionId, HeliumIdentityManager.shared.getHeliumSessionId())
        XCTAssertEqual(info.appAccountToken, HeliumIdentityManager.shared.appAttributionToken.uuidString)
        XCTAssertEqual(info.sdk, "helium-swift")
        XCTAssertEqual(info.sdkVersion, BuildConstants.version)
        XCTAssertEqual(info.configStatus, HeliumFetchedConfigManager.shared.downloadStatus.rawValue)
        XCTAssertEqual(info.environment, AppReceiptsHelper.shared.environment.rawValue)
        XCTAssertEqual(info.generatedAt, formatAsTimestamp(date: now))
    }

    func testRoundTripsThroughJSON() throws {
        let info = DiagnosticInfoFixture.full

        let data = try JSONEncoder().encode(info)
        let decoded = try JSONDecoder().decode(HeliumDiagnosticInfo.self, from: data)

        XCTAssertEqual(decoded, info)
    }

    /// The modal's collapsed section shows only what support asks for first.
    func testSummaryIsTheFourSupportKeys() {
        XCTAssertEqual(
            rowsMapper.summary(DiagnosticInfoFixture.full).map(\.key),
            ["userId", "heliumPersistentId", "fetchedConfigId", "environment"]
        )
    }

    func testGroupsListEveryKeyOnceWithTheCurrentPaywallFirst() {
        let groups = rowsMapper.groups(DiagnosticInfoFixture.full, paywall: DiagnosticInfoFixture.paywall)

        XCTAssertEqual(groups.map(\.title), ["Current paywall", "User", "Config", "App", "SDK"])
        let keys = groups.flatMap(\.rows).map(\.key)
        XCTAssertEqual(keys.count, Set(keys).count)
        XCTAssertEqual(groups[0].rows.map(\.value), ["onboarding_complete", "Onboarding Annual v12", "D41B"])
        XCTAssertEqual(groups[3].rows.map(\.value), ["com.example.app", "3.4.1 (221)", "sandbox"])
        XCTAssertEqual(groups[4].rows.map(\.value), ["helium-swift 4.16.0", "expo 2.1.0"])
    }

    func testGroupsOmitTheCurrentPaywallWithoutOne() {
        let groups = rowsMapper.groups(DiagnosticInfoFixture.full, paywall: nil)

        XCTAssertEqual(groups.map(\.title), ["User", "Config", "App", "SDK"])
    }

    func testUnsetValuesStayAsRowsWithNoValue() {
        let groups = rowsMapper.groups(DiagnosticInfoFixture.minimal, paywall: nil)
        let user = groups[0]

        XCTAssertEqual(user.rows.first { $0.key == "userId" }?.value, nil)
        XCTAssertEqual(user.rows.first { $0.key == "revenueCatAppUserId" }?.value, nil)
        XCTAssertEqual(groups[3].rows.first { $0.key == "wrapperSdk" }?.value, nil)
        XCTAssertEqual(groups[2].rows.first { $0.key == "appVersion" }?.value, "1.0")
    }

    func testClearingRevenueCatAppUserIdRemovesItFromDiagnosticInfo() {
        let previous = Helium.identify.revenueCatAppUserId
        defer { Helium.identify.revenueCatAppUserId = previous }

        Helium.identify.revenueCatAppUserId = "rc_user_123"
        XCTAssertEqual(Helium.shared.getDiagnosticInfo().revenueCatAppUserId, "rc_user_123")

        Helium.identify.revenueCatAppUserId = nil
        let info = Helium.shared.getDiagnosticInfo()
        XCTAssertNil(info.revenueCatAppUserId)
        XCTAssertTrue(info.report.contains("\nrevenueCatAppUserId:\n"))
    }

    func testDiagnosticPaywallSummaryUsesBackupNameAfterRenderRecovery() {
        let session = makeTestSession(
            trigger: "onboarding_complete",
            paywallInfo: makeTestPaywallInfo(trigger: "onboarding_complete", paywallName: "Remote Paywall")
        )

        let original = DiagnosticPaywallSummary(session: session)
        XCTAssertEqual(original.trigger, "onboarding_complete")
        XCTAssertEqual(original.paywallName, "Remote Paywall")
        XCTAssertEqual(original.paywallSessionId, session.sessionId)

        let recovered = DiagnosticPaywallSummary(session: session, overridePaywallName: "Bundled Fallback")
        XCTAssertEqual(recovered.trigger, "onboarding_complete")
        XCTAssertEqual(recovered.paywallName, "Bundled Fallback")
        XCTAssertEqual(recovered.paywallSessionId, session.sessionId)
    }

    func testCopyConfirmationsCarryDistinctIdsForRepeatedTargets() {
        let first = DiagnosticCopyConfirmation(.row("userId"))
        let second = DiagnosticCopyConfirmation(.row("userId"))

        XCTAssertNotEqual(first, second)
        XCTAssertEqual(first.target, second.target)
    }

    func testDiagnosticSnapshotUsesBundledFallbackOrganizationIdWhenRemoteConfigIsAbsent() throws {
        HeliumFetchedConfigManager.reset()
        HeliumFallbackViewManager.reset()
        defer {
            HeliumFetchedConfigManager.reset()
            HeliumFallbackViewManager.reset()
        }

        let json = """
        {
            "fetchedConfigID": "00000000-0000-0000-0000-000000000001",
            "organizationID": "org_bundled_fallback",
            "triggerToPaywalls": {},
            "segmentBrowserWriteKey": "",
            "segmentAnalyticsEndpoint": "",
            "orgName": "Test",
            "bundles": {}
        }
        """
        let fallbackConfig = try JSONDecoder().decode(HeliumFetchedConfig.self, from: Data(json.utf8))
        HeliumFallbackViewManager.shared.injectFallbackConfigForTesting(fallbackConfig)

        let snapshot = HeliumFetchedConfigManager.shared.diagnosticSnapshot()
        XCTAssertEqual(snapshot.organizationId, "org_bundled_fallback")
        XCTAssertNil(snapshot.fetchedConfigId)
    }

    func testDiagnosticInfoCardIsHiddenInProductionReleaseBuilds() {
        XCTAssertFalse(HeliumDiagnosticGate.isDiagnosticInfoCardVisible(isDebugBuild: false, environment: .production))
        XCTAssertTrue(HeliumDiagnosticGate.isDiagnosticInfoCardVisible(isDebugBuild: false, environment: .sandbox))
        XCTAssertTrue(HeliumDiagnosticGate.isDiagnosticInfoCardVisible(isDebugBuild: false, environment: .debug))
        XCTAssertTrue(HeliumDiagnosticGate.isDiagnosticInfoCardVisible(isDebugBuild: true, environment: .production))
    }
}

enum DiagnosticInfoFixture {

    static let paywall = DiagnosticPaywallSummary(
        trigger: "onboarding_complete",
        paywallName: "Onboarding Annual v12",
        paywallSessionId: "D41B"
    )

    static let full = HeliumDiagnosticInfo(
        userId: "user_8f2a91",
        heliumPersistentId: "2F1C6A0E",
        heliumSessionId: "A902",
        heliumInitializeId: "51E0",
        appAccountToken: "2F1C6A0E",
        revenueCatAppUserId: "rc_1",
        thirdPartyAnalyticsAnonymousId: "anon_1",
        stripeCustomerId: "cus_1",
        paddleCustomerId: "ctm_1",
        organizationId: "org_1",
        fetchedConfigId: "7c0e4d12",
        configStatus: "downloadSuccess",
        configGeneratedAt: "2026-12-04T17:58:40Z",
        sdk: "helium-swift",
        sdkVersion: "4.16.0",
        wrapperSdk: "expo",
        wrapperSdkVersion: "2.1.0",
        appBundleId: "com.example.app",
        appVersion: "3.4.1",
        appBuild: "221",
        environment: "sandbox",
        generatedAt: "2026-12-04T18:02:11Z"
    )

    static let minimal = HeliumDiagnosticInfo(
        userId: nil,
        heliumPersistentId: "2F1C6A0E",
        heliumSessionId: "A902",
        heliumInitializeId: "51E0",
        appAccountToken: "2F1C6A0E",
        revenueCatAppUserId: nil,
        thirdPartyAnalyticsAnonymousId: nil,
        stripeCustomerId: nil,
        paddleCustomerId: nil,
        organizationId: nil,
        fetchedConfigId: nil,
        configStatus: "notDownloadedYet",
        configGeneratedAt: nil,
        sdk: "helium-swift",
        sdkVersion: "4.16.0",
        wrapperSdk: nil,
        wrapperSdkVersion: nil,
        appBundleId: "com.example.app",
        appVersion: "1.0",
        appBuild: "",
        environment: "debug",
        generatedAt: "2026-12-04T18:02:11Z"
    )
}
