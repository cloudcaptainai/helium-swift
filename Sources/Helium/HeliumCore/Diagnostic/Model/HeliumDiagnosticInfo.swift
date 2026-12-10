//
//  HeliumDiagnosticInfo.swift
//  Helium
//

import Foundation

/// The identifiers that locate this user, session and configuration in Helium's systems, plus the
/// app and SDK facts support asks for first. Every value already exists in the SDK; nothing new is
/// collected.
public struct HeliumDiagnosticInfo: Codable, Equatable {
    public let userId: String?
    public let heliumPersistentId: String
    public let heliumSessionId: String
    public let heliumInitializeId: String
    public let appAccountToken: String
    public let revenueCatAppUserId: String?
    public let thirdPartyAnalyticsAnonymousId: String?
    public let stripeCustomerId: String?
    public let paddleCustomerId: String?
    public let organizationId: String?
    public let fetchedConfigId: String?
    public let configStatus: String
    public let configGeneratedAt: String?
    public let sdk: String
    public let sdkVersion: String
    public let wrapperSdk: String?
    public let wrapperSdkVersion: String?
    public let appBundleId: String
    public let appVersion: String
    public let appBuild: String
    public let environment: String
    public let generatedAt: String

    /// The same fields as a plain-text block, one `key: value` per line, ready to drop into a
    /// support email or a feedback payload.
    public var report: String {
        DiagnosticReportMapper().map(info: self, paywall: nil)
    }
}

extension HeliumDiagnosticInfo {

    static let sdkName = "helium-swift"

    static func live(now: Date = Date()) -> HeliumDiagnosticInfo {
        let identity = HeliumIdentityManager.shared
        let configSnapshot = HeliumFetchedConfigManager.shared.diagnosticSnapshot()
        let sdkConfig = HeliumSdkConfig.shared
        let bundle = Bundle.main
        return HeliumDiagnosticInfo(
            userId: identity.getCustomUserId(),
            heliumPersistentId: identity.getHeliumPersistentId(),
            heliumSessionId: identity.getHeliumSessionId(),
            heliumInitializeId: identity.heliumInitializeId,
            appAccountToken: identity.appAttributionToken.uuidString,
            revenueCatAppUserId: identity.revenueCatAppUserId,
            thirdPartyAnalyticsAnonymousId: identity.getThirdPartyAnalyticsAnonymousId(),
            stripeCustomerId: identity.getStripeCustomerId(),
            paddleCustomerId: identity.getPaddleCustomerId(),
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
