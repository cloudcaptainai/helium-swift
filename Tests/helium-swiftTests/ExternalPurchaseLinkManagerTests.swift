import XCTest
@testable import Helium

final class ExternalPurchaseLinkManagerTests: XCTestCase {

    // MARK: - Storefront detection

    func testIsEUStorefront_recognizesEU27CodesCaseInsensitively() {
        let expectedEU = [
            "AT", "BE", "BG", "HR", "CY", "CZ", "DK", "EE", "FI", "FR",
            "DE", "GR", "HU", "IE", "IT", "LV", "LT", "LU", "MT", "NL",
            "PL", "PT", "RO", "SK", "SI", "ES", "SE",
        ]
        for code in expectedEU {
            XCTAssertTrue(ExternalPurchaseLinkManager.isEUStorefront(code), "Expected \(code) to be EU")
            XCTAssertTrue(ExternalPurchaseLinkManager.isEUStorefront(" \(code.lowercased()) "), "Expected trimmed \(code.lowercased()) to be EU")
        }
    }

    func testIsEUStorefront_rejectsNonEUCodesAndEmptyValues() {
        for code in ["US", "GB", "CH", "IS", "LI", "NO", "CA", "JP", "AU", "", "   "] {
            XCTAssertFalse(ExternalPurchaseLinkManager.isEUStorefront(code), "Expected \(code) not to be EU")
        }
        XCTAssertFalse(ExternalPurchaseLinkManager.isEUStorefront(nil))
    }

    // MARK: - Notice style mapping

    func testNoticeStyleMapping_matchesBrowserPresentation() {
        XCTAssertEqual(ExternalPurchaseLinkNoticeStyle(browserStyle: .externalBrowser), .browser)
        XCTAssertEqual(ExternalPurchaseLinkNoticeStyle(browserStyle: .safariSheet), .withinApp)
        XCTAssertEqual(ExternalPurchaseLinkNoticeStyle(browserStyle: .safariFullScreen), .withinApp)
        XCTAssertEqual(ExternalPurchaseLinkNoticeStyle(browserStyle: .inAppWebView), .withinApp)
    }

    // MARK: - Authorization flow

    @MainActor
    func testAuthorizeLinkOut_nonEUStorefront_skipsStoreKitChecks() async throws {
        let provider = StubExternalPurchaseProvider(eligible: false)
        let manager = ExternalPurchaseLinkManager(
            provider: provider,
            storeCountryCodeProvider: { "US" }
        )

        let result = try await manager.authorizeLinkOut(browserStyle: .externalBrowser)

        XCTAssertEqual(result, .notRequired)
        XCTAssertEqual(provider.recordedCalls, [])
    }

    @MainActor
    func testAuthorizeLinkOut_previewRunInEU_skipsStoreKitChecks() async throws {
        let provider = StubExternalPurchaseProvider(eligible: false)
        let manager = ExternalPurchaseLinkManager(
            provider: provider,
            storeCountryCodeProvider: { "DE" }
        )

        let result = try await manager.authorizeLinkOut(
            browserStyle: .externalBrowser,
            isPreviewRun: true
        )

        XCTAssertEqual(result, .notRequired)
        XCTAssertEqual(provider.recordedCalls, [])
    }

    @MainActor
    func testAuthorizeLinkOut_ineligibilityReasons() async throws {
        let unsupportedOS = ExternalPurchaseLinkManager(
            provider: StubExternalPurchaseProvider(apiAvailable: false, canPay: true, eligible: true),
            storeCountryCodeProvider: { "FR" }
        )
        let osResult = try await unsupportedOS.authorizeLinkOut(browserStyle: .externalBrowser)
        XCTAssertEqual(osResult, .ineligible(storeCountryCode: "FR", reason: .unsupportedOSVersion))

        let paymentsDisabled = ExternalPurchaseLinkManager(
            provider: StubExternalPurchaseProvider(apiAvailable: true, canPay: false, eligible: true),
            storeCountryCodeProvider: { "DE" }
        )
        let payResult = try await paymentsDisabled.authorizeLinkOut(browserStyle: .externalBrowser)
        XCTAssertEqual(payResult, .ineligible(storeCountryCode: "DE", reason: .paymentsDisabled))

        let storeKitIneligible = ExternalPurchaseLinkManager(
            provider: StubExternalPurchaseProvider(apiAvailable: true, canPay: true, eligible: false),
            storeCountryCodeProvider: { "ES" }
        )
        let skResult = try await storeKitIneligible.authorizeLinkOut(browserStyle: .externalBrowser)
        XCTAssertEqual(skResult, .ineligible(storeCountryCode: "ES", reason: .storeKitIneligible))
    }

    @MainActor
    func testAuthorizeLinkOut_userCancelsNotice_doesNotRequestTokens() async throws {
        let provider = StubExternalPurchaseProvider(
            eligible: true,
            noticeOutcome: .cancelled,
            tokensByType: ["ACQUISITION": "acq_123", "SERVICES": "svc_456"]
        )
        let manager = ExternalPurchaseLinkManager(
            provider: provider,
            storeCountryCodeProvider: { "NL" }
        )

        let result = try await manager.authorizeLinkOut(browserStyle: .safariSheet)

        XCTAssertEqual(result, .cancelled(storeCountryCode: "NL"))
        XCTAssertEqual(provider.recordedCalls, ["isEligible", "showNotice(browser)"])
        XCTAssertNil(manager.latestTokens())
    }

    @MainActor
    func testAuthorizeLinkOut_userContinues_fetchesAndCachesTokens() async throws {
        let provider = StubExternalPurchaseProvider(
            eligible: true,
            noticeOutcome: .continued,
            tokensByType: [
                "ACQUISITION": "eyJleHRlcm5hbFB1cmNoYXNlSWQiOiJhY3EifQ",
                "SERVICES": "eyJleHRlcm5hbFB1cmNoYXNlSWQiOiJzdmMifQ",
            ]
        )
        let manager = ExternalPurchaseLinkManager(
            provider: provider,
            storeCountryCodeProvider: { "DE" }
        )

        let result = try await manager.authorizeLinkOut(browserStyle: .externalBrowser)

        let expectedTokens = ExternalPurchaseTokens(
            acquisition: "eyJleHRlcm5hbFB1cmNoYXNlSWQiOiJhY3EifQ",
            services: "eyJleHRlcm5hbFB1cmNoYXNlSWQiOiJzdmMifQ"
        )
        XCTAssertEqual(result, .continued(storeCountryCode: "DE", tokens: expectedTokens))
        XCTAssertEqual(manager.latestTokens(), expectedTokens)
        XCTAssertEqual(
            provider.recordedCalls,
            ["isEligible", "showNotice(browser)", "token(ACQUISITION)", "token(SERVICES)"]
        )
    }

    @MainActor
    func testAuthorizeLinkOut_singleTokenFailure_returnsAvailableTokenWithoutFailing() async throws {
        struct StubTokenError: Error {}
        let provider = StubExternalPurchaseProvider(
            eligible: true,
            noticeOutcome: .continued,
            tokensByType: ["SERVICES": "svc_token_only"],
            failingTokenTypes: ["ACQUISITION": StubTokenError()]
        )
        let manager = ExternalPurchaseLinkManager(
            provider: provider,
            storeCountryCodeProvider: { "IT" }
        )

        let result = try await manager.authorizeLinkOut(browserStyle: .inAppWebView)

        XCTAssertEqual(
            result,
            .continued(
                storeCountryCode: "IT",
                tokens: ExternalPurchaseTokens(acquisition: nil, services: "svc_token_only")
            )
        )
        XCTAssertEqual(
            provider.recordedCalls,
            ["isEligible", "showNotice(browser)", "token(ACQUISITION)", "token(SERVICES)"]
        )
    }

    @MainActor
    func testStartCheckoutFlow_euStorefront_forcesExternalBrowserAndBrowserNoticeForEveryInAppStyle() async throws {
        Helium.lastApiKeyUsed = "test_api_key_eu_browser_style"
        Helium.config.enableExternalWebCheckout(redirectURL: "myapp://checkout-return", paymentProcessors: .stripe)
        defer {
            Helium.lastApiKeyUsed = nil
            Helium.config.disableExternalWebCheckout()
        }

        let inAppStyles: [WebCheckoutBrowserStyle] = [.safariSheet, .safariFullScreen, .inAppWebView]
        for configuredStyle in inAppStyles {
            let provider = StubExternalPurchaseProvider(
                eligible: true,
                noticeOutcome: .continued,
                tokensByType: ["ACQUISITION": "acq_eu", "SERVICES": "svc_eu"]
            )
            let linkManager = ExternalPurchaseLinkManager(
                provider: provider,
                storeCountryCodeProvider: { "DE" }
            )
            var presentedStyles: [WebCheckoutBrowserStyle] = []
            let checkoutManager = ExternalWebCheckoutManager(
                provider: .stripe,
                entitlementsSource: EmptyWebEntitlementsSource(provider: .stripe),
                externalPurchaseLinkManager: linkManager,
                checkoutPresenter: { _, style, _, _ in
                    presentedStyles.append(style)
                    return true
                }
            )

            var info = makeTestPaywallInfo()
            info.webCheckoutBrowserStyle = configuredStyle
            info.additionalPaywallFields = JSON(["webPaywallBundleUrl": "https://checkout.example.com/eu"])
            let session = makeTestSession(paywallInfo: info)

            let outcome = try await checkoutManager.startCheckoutFlow(
                for: "prod_a:price_a",
                triggerName: "test_trigger",
                paywallSession: session
            )

            XCTAssertEqual(outcome, .opened, "Expected EU checkout with configured style \(configuredStyle) to open")
            XCTAssertEqual(
                presentedStyles,
                [.externalBrowser],
                "Expected EU checkout with configured style \(configuredStyle) to open in external browser"
            )
            XCTAssertEqual(
                provider.recordedCalls,
                ["isEligible", "showNotice(browser)", "token(ACQUISITION)", "token(SERVICES)"],
                "Expected EU checkout with configured style \(configuredStyle) to show .browser notice"
            )
            checkoutManager.stopObserving(paywallSession: session)
        }
    }

    @MainActor
    func testStartCheckoutFlow_usStorefront_preservesConfiguredInAppStyleWithNoStoreKitCalls() async throws {
        Helium.lastApiKeyUsed = "test_api_key_us_browser_style"
        Helium.config.enableExternalWebCheckout(redirectURL: "myapp://checkout-return", paymentProcessors: .stripe)
        defer {
            Helium.lastApiKeyUsed = nil
            Helium.config.disableExternalWebCheckout()
        }

        let inAppStyles: [WebCheckoutBrowserStyle] = [.safariSheet, .safariFullScreen, .inAppWebView]
        for configuredStyle in inAppStyles {
            let provider = StubExternalPurchaseProvider(
                eligible: true,
                noticeOutcome: .continued,
                tokensByType: ["ACQUISITION": "acq_unused", "SERVICES": "svc_unused"]
            )
            let linkManager = ExternalPurchaseLinkManager(
                provider: provider,
                storeCountryCodeProvider: { "US" }
            )
            var presentedStyles: [WebCheckoutBrowserStyle] = []
            let checkoutManager = ExternalWebCheckoutManager(
                provider: .stripe,
                entitlementsSource: EmptyWebEntitlementsSource(provider: .stripe),
                externalPurchaseLinkManager: linkManager,
                checkoutPresenter: { _, style, _, _ in
                    presentedStyles.append(style)
                    return true
                }
            )

            var info = makeTestPaywallInfo()
            info.webCheckoutBrowserStyle = configuredStyle
            info.additionalPaywallFields = JSON(["webPaywallBundleUrl": "https://checkout.example.com/us"])
            let session = makeTestSession(paywallInfo: info)

            let outcome = try await checkoutManager.startCheckoutFlow(
                for: "prod_a:price_a",
                triggerName: "test_trigger",
                paywallSession: session
            )

            XCTAssertEqual(outcome, .opened, "Expected US checkout with configured style \(configuredStyle) to open")
            XCTAssertEqual(
                presentedStyles,
                [configuredStyle],
                "Expected US checkout to preserve configured style \(configuredStyle)"
            )
            XCTAssertEqual(
                provider.recordedCalls,
                [],
                "Expected US checkout with configured style \(configuredStyle) to make no StoreKit external purchase calls"
            )
            checkoutManager.stopObserving(paywallSession: session)
        }
    }

    @MainActor
    func testAuthorizeLinkOut_showNoticeThrows_wrapsCountryCodeAndUnderlyingError() async {
        struct StubNoticeError: Error, Equatable {}
        let provider = StubExternalPurchaseProvider(
            eligible: true,
            noticeError: StubNoticeError()
        )
        let manager = ExternalPurchaseLinkManager(
            provider: provider,
            storeCountryCodeProvider: { "fr" }
        )

        do {
            _ = try await manager.authorizeLinkOut(browserStyle: .externalBrowser)
            XCTFail("Expected authorizeLinkOut to throw when showNotice fails")
        } catch let error as ExternalPurchaseLinkAuthorizationError {
            guard case .showNoticeFailed(let countryCode, let underlyingError) = error else {
                XCTFail("Unexpected authorization error: \(error)")
                return
            }
            XCTAssertEqual(countryCode, "FR")
            XCTAssertEqual(underlyingError as? StubNoticeError, StubNoticeError())
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    func testExternalPurchaseNoticeResolved_includesStoreCountryCodeAndErrorOutcome() {
        let event = ExternalPurchaseNoticeResolved(
            provider: "paddle",
            noticeStyle: "browser",
            storeCountryCode: "DE",
            outcome: .error,
            ineligibilityReason: nil,
            errorMessage: "StoreKit sheet failed",
            hasAcquisitionToken: false,
            hasServicesToken: false
        )
        let props = event.properties
        XCTAssertEqual(event.name, "external_purchase_notice_resolved")
        XCTAssertEqual(props["storeCountryCode"] as? String, "DE")
        XCTAssertEqual(props["outcome"] as? String, "error")
        XCTAssertEqual(props["errorMessage"] as? String, "StoreKit sheet failed")
    }

    // MARK: - Launch warm-up

    func testWarmUpTokensIfEligible_fetchesTokensOnlyWhenEligible() async {
        let ineligibleProvider = StubExternalPurchaseProvider(eligible: false)
        let ineligibleManager = ExternalPurchaseLinkManager(
            provider: ineligibleProvider,
            storeCountryCodeProvider: { "DE" }
        )
        await ineligibleManager.warmUpTokensIfEligible()
        XCTAssertEqual(ineligibleProvider.recordedCalls, ["isEligible"])
        XCTAssertNil(ineligibleManager.latestTokens())

        let eligibleProvider = StubExternalPurchaseProvider(
            eligible: true,
            tokensByType: ["ACQUISITION": "acq_launch", "SERVICES": "svc_launch"]
        )
        let eligibleManager = ExternalPurchaseLinkManager(
            provider: eligibleProvider,
            storeCountryCodeProvider: { "DE" }
        )
        await eligibleManager.warmUpTokensIfEligible()
        XCTAssertEqual(
            eligibleProvider.recordedCalls,
            ["isEligible", "token(ACQUISITION)", "token(SERVICES)"]
        )
        XCTAssertEqual(
            eligibleManager.latestTokens(),
            ExternalPurchaseTokens(acquisition: "acq_launch", services: "svc_launch")
        )
    }

    // MARK: - Token ctx dictionary normalization

    func testExternalPurchaseTokens_ctxDictionaryOmitsEmptyAndWhitespaceValues() {
        XCTAssertNil(ExternalPurchaseTokens(acquisition: nil, services: nil).ctxDictionary)
        XCTAssertNil(ExternalPurchaseTokens(acquisition: "  ", services: "").ctxDictionary)
        XCTAssertEqual(
            ExternalPurchaseTokens(acquisition: " acq_1 ", services: nil).ctxDictionary,
            ["acquisition": "acq_1"]
        )
        XCTAssertEqual(
            ExternalPurchaseTokens(acquisition: "acq_1", services: "svc_2").ctxDictionary,
            ["acquisition": "acq_1", "services": "svc_2"]
        )
    }

    // MARK: - Payment payload forwarding

    func testPaymentBaseRequestBody_forwardsExternalPurchaseTokensWhenPresent() throws {
        Helium.lastApiKeyUsed = "test_api_key_ext_purchase"
        defer { Helium.lastApiKeyUsed = nil }

        let tokens = ExternalPurchaseTokens(acquisition: "acq_pay_1", services: "svc_pay_2")
        let withTokens = try HeliumPaymentAPIClient.shared.baseRequestBody(
            provider: .paddle,
            externalPurchaseTokens: tokens
        )
        let forwarded = try XCTUnwrap(withTokens["externalPurchaseTokens"] as? [String: String])
        XCTAssertEqual(forwarded["acquisition"], "acq_pay_1")
        XCTAssertEqual(forwarded["services"], "svc_pay_2")

        let withoutTokens = try HeliumPaymentAPIClient.shared.baseRequestBody(
            provider: .paddle,
            externalPurchaseTokens: nil
        )
        XCTAssertNil(withoutTokens["externalPurchaseTokens"])
    }
}

private final class EmptyWebEntitlementsSource: HeliumPaymentEntitlementsSource, @unchecked Sendable {
    override func refreshEntitlements() async {}
    override func purchasedHeliumProductIds() async -> Set<String> { [] }
}

private final class StubExternalPurchaseProvider: ExternalPurchaseCustomLinkProviding, @unchecked Sendable {
    let isAPIAvailable: Bool
    private let canPay: Bool
    private let eligible: Bool
    private let noticeOutcome: ExternalPurchaseNoticeOutcome
    private let noticeError: Error?
    private let tokensByType: [String: String]
    private let failingTokenTypes: [String: Error]
    private let lock = NSLock()
    private var calls: [String] = []

    init(
        apiAvailable: Bool = true,
        canPay: Bool = true,
        eligible: Bool,
        noticeOutcome: ExternalPurchaseNoticeOutcome = .continued,
        noticeError: Error? = nil,
        tokensByType: [String: String] = [:],
        failingTokenTypes: [String: Error] = [:]
    ) {
        self.isAPIAvailable = apiAvailable
        self.canPay = canPay
        self.eligible = eligible
        self.noticeOutcome = noticeOutcome
        self.noticeError = noticeError
        self.tokensByType = tokensByType
        self.failingTokenTypes = failingTokenTypes
    }

    var recordedCalls: [String] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    private func record(_ entry: String) {
        lock.lock()
        calls.append(entry)
        lock.unlock()
    }

    func canMakePayments() -> Bool {
        canPay
    }

    func isEligible() async -> Bool {
        record("isEligible")
        return eligible
    }

    @MainActor
    func showNotice(style: ExternalPurchaseLinkNoticeStyle) async throws -> ExternalPurchaseNoticeOutcome {
        record("showNotice(\(style.rawValue))")
        if let noticeError {
            throw noticeError
        }
        return noticeOutcome
    }

    func token(for tokenType: String) async throws -> String? {
        record("token(\(tokenType))")
        if let error = failingTokenTypes[tokenType] {
            throw error
        }
        return tokensByType[tokenType]
    }
}
