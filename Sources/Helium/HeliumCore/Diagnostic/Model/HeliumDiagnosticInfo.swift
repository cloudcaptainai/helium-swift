//
//  HeliumDiagnosticInfo.swift
//  Helium
//

import Foundation

extension HeliumDiagnosticInfo {

    static let sdkName = "helium-swift"

    static func live(now: Date = Date()) -> HeliumDiagnosticInfo {
        let identity = HeliumIdentityManager.shared.diagnosticIdentitySnapshot()
        let configSnapshot = HeliumFetchedConfigManager.shared.diagnosticSnapshot()
        let sdkConfig = HeliumSdkConfig.shared
        let bundle = Bundle.main
        return HeliumDiagnosticInfo(
            userId: identity.userId,
            heliumPersistentId: identity.heliumPersistentId,
            heliumSessionId: identity.heliumSessionId,
            heliumInitializeId: identity.heliumInitializeId,
            appAccountToken: identity.appAccountToken,
            revenueCatAppUserId: identity.revenueCatAppUserId,
            thirdPartyAnalyticsAnonymousId: identity.thirdPartyAnalyticsAnonymousId,
            stripeCustomerId: identity.stripeCustomerId,
            paddleCustomerId: identity.paddleCustomerId,
            organizationId: configSnapshot.organizationId,
            fetchedConfigId: configSnapshot.fetchedConfigId,
            configStatus: configSnapshot.configStatus,
            configGeneratedAt: configSnapshot.configGeneratedAt,
            sdk: sdkName,
            sdkVersion: BuildConstants.version,
            wrapperSdk: sdkConfig.wrapperSdkName,
            wrapperSdkVersion: sdkConfig.wrapperSdkVersionIfSet,
            appBundleId: bundle.bundleIdentifier ?? "",
            appVersion: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            appBuild: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
            environment: AppReceiptsHelper.shared.environment.rawValue,
            generatedAt: formatAsTimestamp(date: now)
        )
    }
}
