//
//  DiagnosticInfoRowsMapper.swift
//  Helium
//

import Foundation

/// Projects a diagnostic snapshot onto the grouped rows the modal and the Paywall Previews screen
/// render, so both surfaces list the same keys in the same order.
struct DiagnosticInfoRowsMapper {

    /// The four values support asks for first; what the collapsed modal section shows.
    func summary(_ info: HeliumDiagnosticInfo) -> [DiagnosticInfoRow] {
        [
            DiagnosticInfoRow(key: "userId", value: info.userId),
            DiagnosticInfoRow(key: "heliumPersistentId", value: info.heliumPersistentId),
            DiagnosticInfoRow(key: "fetchedConfigId", value: info.fetchedConfigId),
            DiagnosticInfoRow(key: "environment", value: info.environment),
        ]
    }

    func groups(_ info: HeliumDiagnosticInfo, paywall: DiagnosticPaywallSummary?) -> [DiagnosticInfoGroup] {
        var groups: [DiagnosticInfoGroup] = []
        if let paywall {
            groups.append(DiagnosticInfoGroup(title: "Current paywall", rows: [
                DiagnosticInfoRow(key: "trigger", value: paywall.trigger),
                DiagnosticInfoRow(key: "paywall", value: paywall.paywallName),
                DiagnosticInfoRow(key: "paywallSessionId", value: paywall.paywallSessionId),
            ]))
        }
        groups.append(DiagnosticInfoGroup(title: "User", rows: [
            DiagnosticInfoRow(key: "userId", value: info.userId),
            DiagnosticInfoRow(key: "heliumPersistentId", value: info.heliumPersistentId),
            DiagnosticInfoRow(key: "heliumSessionId", value: info.heliumSessionId),
            DiagnosticInfoRow(key: "heliumInitializeId", value: info.heliumInitializeId),
            DiagnosticInfoRow(key: "appAccountToken", value: info.appAccountToken),
            DiagnosticInfoRow(key: "revenueCatAppUserId", value: info.revenueCatAppUserId),
            DiagnosticInfoRow(key: "thirdPartyAnalyticsAnonymousId", value: info.thirdPartyAnalyticsAnonymousId),
            DiagnosticInfoRow(key: "paddleCustomerId", value: info.paddleCustomerId),
            DiagnosticInfoRow(key: "stripeCustomerId", value: info.stripeCustomerId),
        ]))
        groups.append(DiagnosticInfoGroup(title: "Config", rows: [
            DiagnosticInfoRow(key: "fetchedConfigId", value: info.fetchedConfigId),
            DiagnosticInfoRow(key: "organizationId", value: info.organizationId),
            DiagnosticInfoRow(key: "configStatus", value: info.configStatus),
            DiagnosticInfoRow(key: "configGeneratedAt", value: info.configGeneratedAt),
        ]))
        groups.append(DiagnosticInfoGroup(title: "App", rows: [
            DiagnosticInfoRow(key: "appBundleId", value: info.appBundleId),
            DiagnosticInfoRow(key: "appVersion", value: Self.appVersionLabel(info)),
            DiagnosticInfoRow(key: "environment", value: info.environment),
        ]))
        groups.append(DiagnosticInfoGroup(title: "SDK", rows: [
            DiagnosticInfoRow(key: "sdk", value: "\(info.sdk) \(info.sdkVersion)"),
            DiagnosticInfoRow(key: "wrapperSdk", value: Self.wrapperSdkLabel(info)),
        ]))
        return groups
    }

    static func appVersionLabel(_ info: HeliumDiagnosticInfo) -> String {
        info.appBuild.isEmpty ? info.appVersion : "\(info.appVersion) (\(info.appBuild))"
    }

    static func wrapperSdkLabel(_ info: HeliumDiagnosticInfo) -> String? {
        guard let wrapperSdk = info.wrapperSdk else { return nil }
        guard let version = info.wrapperSdkVersion else { return wrapperSdk }
        return "\(wrapperSdk) \(version)"
    }
}
