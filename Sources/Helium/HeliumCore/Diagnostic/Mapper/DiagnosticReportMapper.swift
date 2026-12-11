//
//  DiagnosticReportMapper.swift
//  Helium
//

import Foundation

/// Projects diagnostic content onto the plain-text report a developer copies to the clipboard and
/// sends to Helium support.
///
/// The format is shared verbatim with the Android SDK, so support tooling can parse either. Every
/// line after the header is `key: value`; a key with no value still prints, as an empty `key:`
/// line, so a parser sees a fixed set of keys.
struct DiagnosticReportMapper {

    func map(_ content: DiagnosticContent, trigger: String, sdkVersion: String) -> String {
        """
        Helium paywall diagnostic
        trigger: \(escapingLineBreaks(in: trigger))
        reason: \(content.reasonCode) (\(content.category.reportName))
        sdk: helium-swift \(sdkVersion)
        \(escapingLineBreaks(in: content.title)) — \(escapingLineBreaks(in: content.body))
        """
    }

    /// The paywall-not-shown report with the identifiers appended. The first five lines are
    /// unchanged so existing parsers keep working.
    func map(_ content: DiagnosticContent, trigger: String, info: HeliumDiagnosticInfo) -> String {
        ([map(content, trigger: trigger, sdkVersion: info.sdkVersion)] + identityLines(info))
            .joined(separator: "\n")
    }

    /// The report from a surface with no reason to explain: Paywall Previews, or the public API.
    /// Carries the paywall it was opened from when there is one.
    func map(info: HeliumDiagnosticInfo, paywall: DiagnosticPaywallSummary?) -> String {
        var lines = [
            "Helium diagnostic",
            "sdk: \(info.sdk) \(info.sdkVersion)",
        ]
        if let paywall {
            lines += [
                line("trigger", paywall.trigger),
                line("paywall", paywall.paywallName),
                line("paywallSessionId", paywall.paywallSessionId),
            ]
        }
        return (lines + identityLines(info)).joined(separator: "\n")
    }

    private func identityLines(_ info: HeliumDiagnosticInfo) -> [String] {
        [
            line("userId", info.userId),
            line("heliumPersistentId", info.heliumPersistentId),
            line("heliumSessionId", info.heliumSessionId),
            line("heliumInitializeId", info.heliumInitializeId),
            line("appAccountToken", info.appAccountToken),
            line("revenueCatAppUserId", info.revenueCatAppUserId),
            line("thirdPartyAnalyticsAnonymousId", info.thirdPartyAnalyticsAnonymousId),
            line("paddleCustomerId", info.paddleCustomerId),
            line("stripeCustomerId", info.stripeCustomerId),
            line("organizationId", info.organizationId),
            line("fetchedConfigId", info.fetchedConfigId),
            line("configStatus", info.configStatus),
            line("configGeneratedAt", info.configGeneratedAt),
            line("app", "\(info.appBundleId) \(DiagnosticInfoRowsMapper.appVersionLabel(info))"),
            line("environment", info.environment),
            line("wrapperSdk", DiagnosticInfoRowsMapper.wrapperSdkLabel(info)),
            line("generatedAt", info.generatedAt),
        ]
    }

    private func line(_ key: String, _ value: String?) -> String {
        guard let value, !value.isEmpty else { return "\(key):" }
        return "\(key): \(escapingLineBreaks(in: value))"
    }

    /// Triggers are unrestricted developer strings, and body copy interpolates them, so both can
    /// carry line breaks — which would add rows to this line-oriented format and break the parsers
    /// behind it. Reason codes, category names and the SDK version are compile-time values and
    /// need no escaping.
    private func escapingLineBreaks(in value: String) -> String {
        value
            .replacingOccurrences(of: "\r\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\n")
            .replacingOccurrences(of: "\n", with: "\\n")
    }
}
