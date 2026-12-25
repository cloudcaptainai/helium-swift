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

    var decoded: [DecodedExternalPurchaseToken] {
        [(ExternalPurchaseTokenType.acquisition, acquisition), (.services, services)].compactMap { type, token in
            guard let token, let claims = ExternalPurchaseTokenClaims.decode(token) else { return nil }
            return DecodedExternalPurchaseToken(type: type, token: token, claims: claims)
        }
    }
}

enum ExternalPurchaseTokenType: String, Codable, Sendable {
    case acquisition = "ACQUISITION"
    case services = "SERVICES"

    var ctxKey: String { rawValue.lowercased() }
}

struct DecodedExternalPurchaseToken: Sendable {
    let type: ExternalPurchaseTokenType
    let token: String
    let claims: ExternalPurchaseTokenClaims
}

struct ExternalPurchaseTokenClaims: Decodable, Equatable, Sendable {
    let externalPurchaseId: String
    let tokenCreationDate: Int64?
    let tokenExpirationDate: Int64?

    init(externalPurchaseId: String, tokenCreationDate: Int64?, tokenExpirationDate: Int64? = nil) {
        self.externalPurchaseId = externalPurchaseId
        self.tokenCreationDate = tokenCreationDate
        self.tokenExpirationDate = tokenExpirationDate
    }

    static func decode(_ token: String) -> Self? {
        var base64 = token.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.utf8.count % 4
        guard remainder != 1 else { return nil }
        if remainder != 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: base64),
              let claims = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        let id = claims.externalPurchaseId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return nil }
        return Self(externalPurchaseId: id, tokenCreationDate: claims.tokenCreationDate, tokenExpirationDate: claims.tokenExpirationDate)
    }
}

struct ExternalPurchaseTokenFetchResult: Equatable, Sendable {
    let tokens: ExternalPurchaseTokens
    let timedOut: Bool
}

enum ExternalPurchaseLinkAuthorizationResult: Equatable, Sendable {
    /// Non-EU storefront, preview run, or unknown storefront where StoreKit reports not eligible.
    case notRequired(storeCountryCode: String?, storefrontUnknown: Bool = false)
    /// User accepted Apple's disclosure sheet; tokens were requested for reporting.
    case continued(
        storeCountryCode: String?,
        tokens: ExternalPurchaseTokens,
        tokenFetchTimedOut: Bool = false,
        storefrontUnknown: Bool = false
    )
    /// User dismissed or cancelled Apple's disclosure sheet.
    case cancelled(storeCountryCode: String?, storefrontUnknown: Bool = false)
    /// Storefront is in the EU, but the device or app is not eligible for ExternalPurchaseCustomLink.
    case ineligible(storeCountryCode: String, reason: ExternalPurchaseIneligibilityReason)
}

enum ExternalPurchaseLinkAuthorizationError: Error {
    case showNoticeFailed(storeCountryCode: String?, storefrontUnknown: Bool = false, underlyingError: Error)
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
        // `showNotice(type:)` is the API available through the iOS 26.x SDK and requires
        // `SKExternalPurchaseCustomLinkRegions` in Info.plist. Switch to
        // `showNotice(for: .outOfApp(destinationURL:))` on iOS 27.2+ once the iOS 27.2 SDK ships.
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

/// Manages Apple's StoreKit 2 `ExternalPurchaseCustomLink` lifecycle for EU storefronts.
final class ExternalPurchaseLinkManager: @unchecked Sendable {

    static let shared = ExternalPurchaseLinkManager()

    /// ISO 3166-1 alpha-2 country codes for the 27 EU member state App Store storefronts
    /// covered by Apple's EU External Purchase Link entitlement.
    static let euStorefrontCountryCodes: Set<String> = [
        "AT", "BE", "BG", "HR", "CY", "CZ", "DK", "EE", "FI", "FR",
        "DE", "GR", "HU", "IE", "IT", "LV", "LT", "LU", "MT", "NL",
        "PL", "PT", "RO", "SK", "SI", "ES", "SE",
    ]

    static let defaultTokenFetchTimeoutMs: UInt64 = 1_000

    private let provider: ExternalPurchaseCustomLinkProviding
    private let storeCountryCodeProvider: @Sendable () async -> String?
    private let tokenFetchTimeoutMs: UInt64

    private struct EligibilityCacheState {
        var value: Bool = false
        var generation: UInt64 = 0
        var inFlightTask: Task<Bool, Never>? = nil
    }

    @HeliumAtomic private var eligibilityState = EligibilityCacheState()

    init(
        provider: ExternalPurchaseCustomLinkProviding = StoreKitExternalPurchaseCustomLinkProvider(),
        storeCountryCodeProvider: @escaping @Sendable () async -> String? = {
            if let storefront = await Storefront.current,
               let alpha2 = convertAlpha3ToAlpha2(storefront.countryCode) {
                return alpha2
            }
            await AppStoreCountryHelper.shared.fetchStoreCountryCode()
            return AppStoreCountryHelper.shared.getStoreCountryCode()
        },
        tokenFetchTimeoutMs: UInt64 = ExternalPurchaseLinkManager.defaultTokenFetchTimeoutMs
    ) {
        self.provider = provider
        self.storeCountryCodeProvider = storeCountryCodeProvider
        self.tokenFetchTimeoutMs = tokenFetchTimeoutMs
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

    func resolveLiveStoreCountryCode() async -> String? {
        Self.normalizedCountryCode(await storeCountryCodeProvider())
    }

    /// Maximum time on-launch pre-fetch waits for StoreKit custom-link eligibility warm-up.
    static let eligibilityWarmUpWaitBudget: TimeInterval = 2.0

    /// Resolves the checkout browser style allowed for the given storefront.
    /// Apple's EU External Purchase Link-Out terms (Attachment 14, section 3.3(B))
    /// require link-out offers to open in the device's default external browser rather
    /// than an in-app web view or Safari sheet. Non-EU storefronts and simulated preview
    /// runs keep the server-configured style unchanged.
    static func effectiveBrowserStyle(
        configuredStyle: WebCheckoutBrowserStyle,
        storeCountryCode: String?,
        isSimulatedPreviewRun: Bool = false
    ) -> WebCheckoutBrowserStyle {
        if !isSimulatedPreviewRun && isEUStorefront(storeCountryCode) {
            return .externalBrowser
        }
        return configuredStyle
    }

    /// Synchronous read of the latest `ExternalPurchaseCustomLink.isEligible` check.
    /// Defaults to `false` (fail closed) until `refreshCustomLinkEligibility()` completes.
    func isCustomLinkEligible() -> Bool {
        _eligibilityState.withValue { $0.value }
    }

    private func recordEligibility(_ eligible: Bool, minGeneration: UInt64? = nil) {
        _eligibilityState.withValue { state in
            if let minGeneration {
                guard state.generation == minGeneration else { return }
                state.value = eligible
                state.inFlightTask = nil
            } else {
                state.generation &+= 1
                state.value = eligible
                state.inFlightTask = nil
            }
        }
    }

    /// Queries StoreKit's `ExternalPurchaseCustomLink.isEligible` (after checking OS version and
    /// `AppStore.canMakePayments`) and caches the result for on-launch `userContext`.
    /// Concurrent callers share a single in-flight StoreKit query, and a generation guard
    /// prevents an older refresh from overwriting a newer eligibility measurement.
    @discardableResult
    func refreshCustomLinkEligibility() async -> Bool {
        guard provider.isAPIAvailable, provider.canMakePayments() else {
            recordEligibility(false)
            return false
        }
        let task: Task<Bool, Never> = _eligibilityState.withValue { state in
            if let existing = state.inFlightTask {
                return existing
            }
            state.generation &+= 1
            let generation = state.generation
            let newTask = Task<Bool, Never> { [self] in
                let eligible = await self.provider.isEligible()
                self.recordEligibility(eligible, minGeneration: generation)
                return eligible
            }
            state.inFlightTask = newTask
            return newTask
        }
        return await task.value
    }

    /// Requests fresh `ACQUISITION` and `SERVICES` tokens from StoreKit in parallel under
    /// a bounded timeout so a StoreKit stall never prevents checkout from opening.
    /// A nil token for either type is expected once its active period expires.
    @discardableResult
    @MainActor
    private func fetchTokens(onTokenFetched: TokenFetchCompletion?) async -> ExternalPurchaseTokenFetchResult {
        let timeoutMs = tokenFetchTimeoutMs
        let acquisitionTask = beginTokenFetch(.acquisition, completion: onTokenFetched)
        let servicesTask = beginTokenFetch(.services, completion: onTokenFetched)
        async let acquisitionResult: String?? = withTimeoutAbandoningOperation(milliseconds: timeoutMs) {
            await acquisitionTask.value
        }
        async let servicesResult: String?? = withTimeoutAbandoningOperation(milliseconds: timeoutMs) {
            await servicesTask.value
        }
        let (acqOutcome, svcOutcome) = await (acquisitionResult, servicesResult)
        let timedOut = (acqOutcome == nil) || (svcOutcome == nil)
        let acquisition: String? = acqOutcome ?? nil
        let services: String? = svcOutcome ?? nil
        if timedOut {
            HeliumLogger.log(
                .warn,
                category: .entitlements,
                "ExternalPurchaseCustomLink token fetch timed out after \(timeoutMs)ms (acquisition: \(acqOutcome != nil), services: \(svcOutcome != nil))"
            )
        }
        let tokens = ExternalPurchaseTokens(acquisition: acquisition, services: services)
        return ExternalPurchaseTokenFetchResult(tokens: tokens, timedOut: timedOut)
    }

    typealias TokenFetchCompletion = @MainActor (ExternalPurchaseTokenType, Result<String?, Error>) -> Void

    @MainActor
    func beginTokenFetch(_ type: ExternalPurchaseTokenType, completion: TokenFetchCompletion?) -> Task<String?, Never> {
        ExternalPurchaseRegistrationBackgroundTask().run {
            do {
                let token = try await self.provider.token(for: type.rawValue)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let value = token?.isEmpty == false ? token : nil
                completion?(type, .success(value))
                return value
            } catch {
                completion?(type, .failure(error))
                HeliumLogger.log(
                    .warn,
                    category: .entitlements,
                    "ExternalPurchaseCustomLink token(\(type.rawValue)) failed: \(error.localizedDescription)"
                )
                return nil
            }
        }
    }

    /// Enforces StoreKit's EU external purchase link-out flow before opening web checkout.
    ///
    /// Confirmed non-EU storefronts and simulated preview runs return `.notRequired`
    /// immediately without invoking StoreKit. Confirmed EU storefronts (including non-simulated
    /// Control Panel previews) require OS support, `AppStore.canMakePayments`,
    /// `ExternalPurchaseCustomLink.isEligible`, and user confirmation on Apple's `.browser`
    /// disclosure sheet. When the storefront is unknown (nil), StoreKit eligibility is checked:
    /// if eligible, the `.browser` disclosure sheet and token fetch run; otherwise
    /// `.notRequired(..., storefrontUnknown: true)` is returned.
    @MainActor
    func authorizeLinkOut(
        browserStyle: WebCheckoutBrowserStyle,
        storeCountryCodeOverride: String? = nil,
        isSimulatedPreviewRun: Bool = false,
        onContinue: (@MainActor () -> TokenFetchCompletion?)? = nil
    ) async throws -> ExternalPurchaseLinkAuthorizationResult {
        let rawCountryCode: String?
        if let storeCountryCodeOverride {
            rawCountryCode = storeCountryCodeOverride
        } else {
            rawCountryCode = await storeCountryCodeProvider()
        }

        let normalizedCountry = Self.normalizedCountryCode(rawCountryCode)

        if isSimulatedPreviewRun {
            return .notRequired(storeCountryCode: normalizedCountry)
        }

        if let normalizedCountry {
            guard Self.euStorefrontCountryCodes.contains(normalizedCountry) else {
                return .notRequired(storeCountryCode: normalizedCountry)
            }

            guard provider.isAPIAvailable else {
                recordEligibility(false)
                return .ineligible(storeCountryCode: normalizedCountry, reason: .unsupportedOSVersion)
            }

            guard provider.canMakePayments() else {
                recordEligibility(false)
                return .ineligible(storeCountryCode: normalizedCountry, reason: .paymentsDisabled)
            }

            let eligible = await provider.isEligible()
            recordEligibility(eligible)
            guard eligible else {
                return .ineligible(storeCountryCode: normalizedCountry, reason: .storeKitIneligible)
            }

            let effectiveStyle = Self.effectiveBrowserStyle(
                configuredStyle: browserStyle,
                storeCountryCode: normalizedCountry,
                isSimulatedPreviewRun: false
            )
            return try await presentNoticeAndFetchTokens(
                noticeStyle: ExternalPurchaseLinkNoticeStyle(browserStyle: effectiveStyle),
                storeCountryCode: normalizedCountry,
                storefrontUnknown: false,
                onContinue: onContinue
            )
        }

        // Unknown storefront (nil): probe StoreKit eligibility so an EU buyer with an
        // unavailable storefront lookup still receives Apple's disclosure sheet and
        // external-browser handoff when StoreKit reports eligible.
        guard provider.isAPIAvailable, provider.canMakePayments() else {
            recordEligibility(false)
            return .notRequired(storeCountryCode: nil, storefrontUnknown: true)
        }
        let eligible = await provider.isEligible()
        recordEligibility(eligible)
        guard eligible else {
            return .notRequired(storeCountryCode: nil, storefrontUnknown: true)
        }

        return try await presentNoticeAndFetchTokens(
            noticeStyle: .browser,
            storeCountryCode: nil,
            storefrontUnknown: true,
            onContinue: onContinue
        )
    }

    @MainActor
    private func presentNoticeAndFetchTokens(
        noticeStyle: ExternalPurchaseLinkNoticeStyle,
        storeCountryCode: String?,
        storefrontUnknown: Bool,
        onContinue: (@MainActor () -> TokenFetchCompletion?)?
    ) async throws -> ExternalPurchaseLinkAuthorizationResult {
        let outcome: ExternalPurchaseNoticeOutcome
        do {
            outcome = try await provider.showNotice(style: noticeStyle)
        } catch {
            throw ExternalPurchaseLinkAuthorizationError.showNoticeFailed(
                storeCountryCode: storeCountryCode,
                storefrontUnknown: storefrontUnknown,
                underlyingError: error
            )
        }
        switch outcome {
        case .cancelled:
            return .cancelled(storeCountryCode: storeCountryCode, storefrontUnknown: storefrontUnknown)
        case .continued:
            let tokenResult = await fetchTokens(onTokenFetched: onContinue?())
            return .continued(
                storeCountryCode: storeCountryCode,
                tokens: tokenResult.tokens,
                tokenFetchTimedOut: tokenResult.timedOut,
                storefrontUnknown: storefrontUnknown
            )
        }
    }
}
