import Foundation
import StoreKit

/// Notice style mapped from `WebCheckoutBrowserStyle` for StoreKit's
/// `ExternalPurchaseCustomLink.showNotice(type:)`.
enum ExternalPurchaseLinkNoticeStyle: String, Equatable, Sendable {
    case browser
    case withinApp

    init(browserStyle: WebCheckoutBrowserStyle) {
        switch browserStyle {
        case .externalBrowser:
            self = .browser
        case .safariSheet, .safariFullScreen, .inAppWebView:
            self = .withinApp
        }
    }
}

enum ExternalPurchaseNoticeOutcome: Equatable, Sendable {
    case continued
    case cancelled
}

enum ExternalPurchaseIneligibilityReason: String, Equatable, Sendable {
    case unsupportedOSVersion
    case paymentsDisabled
    case storeKitIneligible
}

/// External purchase tokens returned by StoreKit for EU commission reporting.
struct ExternalPurchaseTokens: Equatable, Sendable {
    let acquisition: String?
    let services: String?

    var isEmpty: Bool {
        ctxDictionary == nil
    }

    var ctxDictionary: [String: String]? {
        var dict: [String: String] = [:]
        if let acquisition = Self.normalized(acquisition) {
            dict["acquisition"] = acquisition
        }
        if let services = Self.normalized(services) {
            dict["services"] = services
        }
        return dict.isEmpty ? nil : dict
    }

    private static func normalized(_ token: String?) -> String? {
        guard let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

enum ExternalPurchaseLinkAuthorizationResult: Equatable, Sendable {
    /// Non-EU storefront or preview run: StoreKit EU external purchase flow does not apply.
    case notRequired
    /// User accepted Apple's disclosure sheet; tokens were requested for reporting.
    case continued(storeCountryCode: String, tokens: ExternalPurchaseTokens)
    /// User dismissed or cancelled Apple's disclosure sheet.
    case cancelled(storeCountryCode: String)
    /// Storefront is in the EU/EEA, but the device or app is not eligible for ExternalPurchaseCustomLink.
    case ineligible(storeCountryCode: String, reason: ExternalPurchaseIneligibilityReason)
}

enum ExternalPurchaseLinkAuthorizationError: Error {
    case showNoticeFailed(storeCountryCode: String, underlyingError: Error)
}

protocol ExternalPurchaseCustomLinkProviding: Sendable {
    var isAPIAvailable: Bool { get }
    func canMakePayments() -> Bool
    func isEligible() async -> Bool
    @MainActor func showNotice(style: ExternalPurchaseLinkNoticeStyle) async throws -> ExternalPurchaseNoticeOutcome
    func token(for tokenType: String) async throws -> String?
}

struct StoreKitExternalPurchaseCustomLinkProvider: ExternalPurchaseCustomLinkProviding {
    var isAPIAvailable: Bool {
        if #available(iOS 18.1, *) {
            return true
        }
        return false
    }

    func canMakePayments() -> Bool {
        AppStore.canMakePayments
    }

    func isEligible() async -> Bool {
        guard #available(iOS 18.1, *) else { return false }
        return await ExternalPurchaseCustomLink.isEligible
    }

    @MainActor
    func showNotice(style: ExternalPurchaseLinkNoticeStyle) async throws -> ExternalPurchaseNoticeOutcome {
        guard #available(iOS 18.1, *) else {
            throw WebCheckoutError.externalPurchaseNotEligible(
                storeCountryCode: nil,
                reason: .unsupportedOSVersion
            )
        }
        let noticeType: ExternalPurchaseCustomLink.NoticeType = (style == .browser) ? .browser : .withinApp
        let result = try await ExternalPurchaseCustomLink.showNotice(type: noticeType)
        switch result {
        case .continued:
            return .continued
        case .cancelled:
            return .cancelled
        @unknown default:
            return .cancelled
        }
    }

    func token(for tokenType: String) async throws -> String? {
        guard #available(iOS 18.1, *) else { return nil }
        return try await ExternalPurchaseCustomLink.token(for: tokenType)?.value
    }
}

/// Manages Apple's StoreKit 2 `ExternalPurchaseCustomLink` lifecycle for EU/EEA storefronts:
/// runtime eligibility checks, system disclosure sheet presentation, and `ACQUISITION` /
/// `SERVICES` token acquisition at launch and prior to each external checkout handoff.
final class ExternalPurchaseLinkManager: @unchecked Sendable {

    static let shared = ExternalPurchaseLinkManager()

    static let acquisitionTokenType = "ACQUISITION"
    static let servicesTokenType = "SERVICES"

    /// ISO 3166-1 alpha-2 country codes for the 27 EU member state App Store storefronts
    /// covered by Apple's EU External Purchase Link entitlement.
    static let euStorefrontCountryCodes: Set<String> = [
        "AT", "BE", "BG", "HR", "CY", "CZ", "DK", "EE", "FI", "FR",
        "DE", "GR", "HU", "IE", "IT", "LV", "LT", "LU", "MT", "NL",
        "PL", "PT", "RO", "SK", "SI", "ES", "SE",
    ]

    static let warmUpWaitBudgetMs: UInt64 = 500

    private let provider: ExternalPurchaseCustomLinkProviding
    private let storeCountryCodeProvider: @Sendable () async -> String?

    @HeliumAtomic private var cachedTokens: ExternalPurchaseTokens? = nil
    @HeliumAtomic private var activeWarmUp: (id: UUID, task: Task<Void, Never>)? = nil

    init(
        provider: ExternalPurchaseCustomLinkProviding = StoreKitExternalPurchaseCustomLinkProvider(),
        storeCountryCodeProvider: @escaping @Sendable () async -> String? = {
            if let storefront = await Storefront.current,
               let alpha2 = convertAlpha3ToAlpha2(storefront.countryCode) {
                return alpha2
            }
            await AppStoreCountryHelper.shared.fetchStoreCountryCode()
            return AppStoreCountryHelper.shared.getStoreCountryCode()
        }
    ) {
        self.provider = provider
        self.storeCountryCodeProvider = storeCountryCodeProvider
    }

    static func normalizedCountryCode(_ countryCode: String?) -> String? {
        guard let trimmed = countryCode?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed.uppercased()
    }

    static func isEUStorefront(_ countryCode: String?) -> Bool {
        guard let normalized = normalizedCountryCode(countryCode) else { return false }
        return euStorefrontCountryCodes.contains(normalized)
    }

    /// Resolves the checkout browser style allowed for the given storefront.
    /// Apple's EU External Purchase Link-Out terms (Attachment 14, section 3.3(B))
    /// require link-out offers to open in the device's default external browser rather
    /// than an in-app web view or Safari sheet. Non-EU storefronts and preview runs
    /// keep the server-configured style unchanged.
    static func effectiveBrowserStyle(
        configuredStyle: WebCheckoutBrowserStyle,
        storeCountryCode: String?,
        isPreviewRun: Bool = false
    ) -> WebCheckoutBrowserStyle {
        guard !isPreviewRun, isEUStorefront(storeCountryCode) else {
            return configuredStyle
        }
        return .externalBrowser
    }

    func latestTokens() -> ExternalPurchaseTokens? {
        cachedTokens
    }

    /// Requests EU external purchase tokens on app launch when the app and storefront are eligible.
    /// Concurrent launch callers share the same in-flight task.
    /// Safe no-op on non-EU storefronts or apps without the external purchase entitlement.
    func warmUpTokensIfEligible() async {
        let entry: (id: UUID, task: Task<Void, Never>) = _activeWarmUp.withValue { existing in
            if let existing {
                return existing
            }
            let id = UUID()
            let task = Task {
                guard self.provider.isAPIAvailable, self.provider.canMakePayments() else { return }
                guard await self.provider.isEligible() else { return }
                _ = await self.fetchTokens()
            }
            let created = (id: id, task: task)
            existing = created
            return created
        }
        await entry.task.value
        _activeWarmUp.withValue { current in
            if current?.id == entry.id {
                current = nil
            }
        }
    }

    /// Requests fresh `ACQUISITION` and `SERVICES` tokens from StoreKit.
    /// A nil token for either type is expected once its active period expires.
    @discardableResult
    func fetchTokens() async -> ExternalPurchaseTokens {
        let acquisition = await fetchSingleToken(type: Self.acquisitionTokenType)
        let services = await fetchSingleToken(type: Self.servicesTokenType)
        let tokens = ExternalPurchaseTokens(acquisition: acquisition, services: services)
        cachedTokens = tokens.isEmpty ? nil : tokens
        return tokens
    }

    private func fetchSingleToken(type tokenType: String) async -> String? {
        do {
            let value = try await provider.token(for: tokenType)
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        } catch {
            HeliumLogger.log(
                .warn,
                category: .entitlements,
                "ExternalPurchaseCustomLink token(\(tokenType)) failed: \(error.localizedDescription)"
            )
            return nil
        }
    }

    /// Enforces StoreKit's EU external purchase link-out flow before opening web checkout.
    ///
    /// Non-EU storefronts and preview triggers return `.notRequired` immediately.
    /// EU/EEA storefronts require OS support, `AppStore.canMakePayments`,
    /// `ExternalPurchaseCustomLink.isEligible`, and user confirmation on Apple's
    /// system disclosure sheet before checkout may open.
    @MainActor
    func authorizeLinkOut(
        browserStyle: WebCheckoutBrowserStyle,
        storeCountryCodeOverride: String? = nil,
        isPreviewRun: Bool = false
    ) async throws -> ExternalPurchaseLinkAuthorizationResult {
        let rawCountryCode: String?
        if let storeCountryCodeOverride {
            rawCountryCode = storeCountryCodeOverride
        } else {
            rawCountryCode = await storeCountryCodeProvider()
        }

        guard let normalizedCountry = Self.normalizedCountryCode(rawCountryCode),
              Self.euStorefrontCountryCodes.contains(normalizedCountry) else {
            return .notRequired
        }

        if isPreviewRun {
            return .notRequired
        }

        guard provider.isAPIAvailable else {
            return .ineligible(storeCountryCode: normalizedCountry, reason: .unsupportedOSVersion)
        }

        guard provider.canMakePayments() else {
            return .ineligible(storeCountryCode: normalizedCountry, reason: .paymentsDisabled)
        }

        guard await provider.isEligible() else {
            return .ineligible(storeCountryCode: normalizedCountry, reason: .storeKitIneligible)
        }

        let effectiveStyle = Self.effectiveBrowserStyle(
            configuredStyle: browserStyle,
            storeCountryCode: normalizedCountry,
            isPreviewRun: isPreviewRun
        )
        let noticeStyle = ExternalPurchaseLinkNoticeStyle(browserStyle: effectiveStyle)
        let outcome: ExternalPurchaseNoticeOutcome
        do {
            outcome = try await provider.showNotice(style: noticeStyle)
        } catch {
            throw ExternalPurchaseLinkAuthorizationError.showNoticeFailed(
                storeCountryCode: normalizedCountry,
                underlyingError: error
            )
        }
        switch outcome {
        case .cancelled:
            return .cancelled(storeCountryCode: normalizedCountry)
        case .continued:
            let tokens = await fetchTokens()
            return .continued(storeCountryCode: normalizedCountry, tokens: tokens)
        }
    }
}
