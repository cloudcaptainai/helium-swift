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

        XCTAssertEqual(result, .notRequired(storeCountryCode: "US"))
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

        XCTAssertEqual(result, .notRequired(storeCountryCode: "DE"))
        XCTAssertEqual(provider.recordedCalls, [])
    }

    @MainActor
    func testAuthorizeLinkOut_unknownStorefront_whenEligible_showsBrowserNoticeAndFetchesTokens() async throws {
        let provider = StubExternalPurchaseProvider(
            eligible: true,
            noticeOutcome: .continued,
            tokensByType: ["ACQUISITION": "acq_unknown", "SERVICES": "svc_unknown"]
        )
        let manager = ExternalPurchaseLinkManager(
            provider: provider,
            storeCountryCodeProvider: { nil }
        )

        let result = try await manager.authorizeLinkOut(browserStyle: .safariSheet)

        XCTAssertEqual(
            result,
            .continued(
                storeCountryCode: nil,
                tokens: ExternalPurchaseTokens(acquisition: "acq_unknown", services: "svc_unknown"),
                tokenFetchTimedOut: false,
                storefrontUnknown: true
            )
        )
        XCTAssertEqual(Array(provider.recordedCalls.prefix(2)), ["isEligible", "showNotice(browser)"])
        XCTAssertEqual(Set(provider.recordedCalls.dropFirst(2)), Set(["token(ACQUISITION)", "token(SERVICES)"]))
    }

    @MainActor
    func testAuthorizeLinkOut_unknownStorefront_whenIneligible_returnsNotRequiredWithUnknownFlag() async throws {
        let provider = StubExternalPurchaseProvider(eligible: false)
        let manager = ExternalPurchaseLinkManager(
            provider: provider,
            storeCountryCodeProvider: { nil }
        )

        let result = try await manager.authorizeLinkOut(browserStyle: .safariSheet)

        XCTAssertEqual(result, .notRequired(storeCountryCode: nil, storefrontUnknown: true))
        XCTAssertEqual(provider.recordedCalls, ["isEligible"])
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
        XCTAssertEqual(Array(provider.recordedCalls.prefix(2)), ["isEligible", "showNotice(browser)"])
        XCTAssertEqual(Set(provider.recordedCalls.dropFirst(2)), Set(["token(ACQUISITION)", "token(SERVICES)"]))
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
        XCTAssertEqual(Array(provider.recordedCalls.prefix(2)), ["isEligible", "showNotice(browser)"])
        XCTAssertEqual(Set(provider.recordedCalls.dropFirst(2)), Set(["token(ACQUISITION)", "token(SERVICES)"]))
    }

    @MainActor
    func testAuthorizeLinkOut_tokenFetchTimeout_returnsArrivedTokenAndFlagsTimeout() async throws {
        let provider = StubExternalPurchaseProvider(
            eligible: true,
            noticeOutcome: .continued,
            tokensByType: ["ACQUISITION": "acq_fast", "SERVICES": "svc_stalled"],
            tokenDelaysMs: ["SERVICES": 500]
        )
        let manager = ExternalPurchaseLinkManager(
            provider: provider,
            storeCountryCodeProvider: { "DE" },
            tokenFetchTimeoutMs: 50
        )

        let result = try await manager.authorizeLinkOut(browserStyle: .externalBrowser)

        XCTAssertEqual(
            result,
            .continued(
                storeCountryCode: "DE",
                tokens: ExternalPurchaseTokens(acquisition: "acq_fast", services: nil),
                tokenFetchTimedOut: true,
                storefrontUnknown: false
            )
        )
    }

    @MainActor
    func testAuthorizeLinkOut_clearsCachedTokensOnCancelAndNonEUStorefront() async throws {
        let continuedProvider = StubExternalPurchaseProvider(
            eligible: true,
            noticeOutcome: .continued,
            tokensByType: ["ACQUISITION": "acq_cached"]
        )
        let manager = ExternalPurchaseLinkManager(
            provider: continuedProvider,
            storeCountryCodeProvider: { "DE" }
        )
        _ = try await manager.authorizeLinkOut(browserStyle: .externalBrowser)
        XCTAssertEqual(manager.latestTokens(), ExternalPurchaseTokens(acquisition: "acq_cached", services: nil))

        let nonEUResult = try await manager.authorizeLinkOut(
            browserStyle: .externalBrowser,
            storeCountryCodeOverride: "US"
        )
        XCTAssertEqual(nonEUResult, .notRequired(storeCountryCode: "US"))
        XCTAssertNil(manager.latestTokens())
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
                },
                isEUExternalPurchaseLinkOutEnabled: { true }
            )

            var info = makeTestPaywallInfo()
            info.webCheckoutBrowserStyle = configuredStyle
            info.additionalPaywallFields = JSON(["webPaywallBundleUrl": "https://checkout.example.com/eu"])
            let session = makeTestSession(paywallInfo: info)
            ActivePaywallSessions.markOpen(sessionId: session.sessionId)
            defer { ActivePaywallSessions.remove(sessionId: session.sessionId) }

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
                Array(provider.recordedCalls.prefix(2)),
                ["isEligible", "showNotice(browser)"],
                "Expected EU checkout with configured style \(configuredStyle) to show .browser notice"
            )
            XCTAssertEqual(
                Set(provider.recordedCalls.dropFirst(2)),
                Set(["token(ACQUISITION)", "token(SERVICES)"])
            )
            checkoutManager.stopObserving(paywallSession: session)
        }
    }

    @MainActor
    func testStartCheckoutFlow_euStorefront_whenFeatureFlagDisabled_preservesConfiguredStyleWithNoStoreKitCalls() async throws {
        Helium.lastApiKeyUsed = "test_api_key_eu_flag_off"
        Helium.config.enableExternalWebCheckout(redirectURL: "myapp://checkout-return", paymentProcessors: .stripe)
        defer {
            Helium.lastApiKeyUsed = nil
            Helium.config.disableExternalWebCheckout()
        }

        let provider = StubExternalPurchaseProvider(apiAvailable: false, eligible: false)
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
            },
            isEUExternalPurchaseLinkOutEnabled: { false }
        )

        var info = makeTestPaywallInfo()
        info.webCheckoutBrowserStyle = .safariSheet
        info.additionalPaywallFields = JSON(["webPaywallBundleUrl": "https://checkout.example.com/eu"])
        let session = makeTestSession(paywallInfo: info)

        let outcome = try await checkoutManager.startCheckoutFlow(
            for: "prod_a:price_a",
            triggerName: "test_trigger",
            paywallSession: session
        )

        XCTAssertEqual(outcome, .opened)
        XCTAssertEqual(presentedStyles, [.safariSheet])
        XCTAssertEqual(provider.recordedCalls, [])
        checkoutManager.stopObserving(paywallSession: session)
    }

    @MainActor
    func testStartCheckoutFlow_unknownStorefront_whenEligible_forcesExternalBrowserAndBrowserNotice() async throws {
        Helium.lastApiKeyUsed = "test_api_key_unknown_eligible"
        Helium.config.enableExternalWebCheckout(redirectURL: "myapp://checkout-return", paymentProcessors: .stripe)
        defer {
            Helium.lastApiKeyUsed = nil
            Helium.config.disableExternalWebCheckout()
        }

        let provider = StubExternalPurchaseProvider(
            eligible: true,
            noticeOutcome: .continued,
            tokensByType: ["ACQUISITION": "acq_u"]
        )
        let linkManager = ExternalPurchaseLinkManager(
            provider: provider,
            storeCountryCodeProvider: { nil }
        )
        var presentedStyles: [WebCheckoutBrowserStyle] = []
        let checkoutManager = ExternalWebCheckoutManager(
            provider: .stripe,
            entitlementsSource: EmptyWebEntitlementsSource(provider: .stripe),
            externalPurchaseLinkManager: linkManager,
            checkoutPresenter: { _, style, _, _ in
                presentedStyles.append(style)
                return true
            },
            isEUExternalPurchaseLinkOutEnabled: { true }
        )

        var info = makeTestPaywallInfo()
        info.webCheckoutBrowserStyle = .inAppWebView
        info.additionalPaywallFields = JSON(["webPaywallBundleUrl": "https://checkout.example.com/unknown"])
        let session = makeTestSession(paywallInfo: info)
        ActivePaywallSessions.markOpen(sessionId: session.sessionId)
        defer { ActivePaywallSessions.remove(sessionId: session.sessionId) }

        let outcome = try await checkoutManager.startCheckoutFlow(
            for: "prod_a:price_a",
            triggerName: "test_trigger",
            paywallSession: session
        )

        XCTAssertEqual(outcome, .opened)
        XCTAssertEqual(presentedStyles, [.externalBrowser])
        XCTAssertEqual(Array(provider.recordedCalls.prefix(2)), ["isEligible", "showNotice(browser)"])
        checkoutManager.stopObserving(paywallSession: session)
    }

    @MainActor
    func testStartCheckoutFlow_euStorefront_paywallClosedDuringNotice_returnsCancelledWithoutOpeningBrowser() async throws {
        Helium.lastApiKeyUsed = "test_api_key_eu_closed_during_notice"
        Helium.config.enableExternalWebCheckout(redirectURL: "myapp://checkout-return", paymentProcessors: .stripe)
        defer {
            Helium.lastApiKeyUsed = nil
            Helium.config.disableExternalWebCheckout()
        }

        let provider = StubExternalPurchaseProvider(
            eligible: true,
            noticeOutcome: .continued,
            tokensByType: ["ACQUISITION": "acq_closed"]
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
            },
            isEUExternalPurchaseLinkOutEnabled: { true }
        )

        var info = makeTestPaywallInfo()
        info.webCheckoutBrowserStyle = .externalBrowser
        info.additionalPaywallFields = JSON(["webPaywallBundleUrl": "https://checkout.example.com/eu"])
        let session = makeTestSession(paywallInfo: info)
        ActivePaywallSessions.remove(sessionId: session.sessionId)

        let outcome = try await checkoutManager.startCheckoutFlow(
            for: "prod_a:price_a",
            triggerName: "test_trigger",
            paywallSession: session
        )

        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(presentedStyles, [])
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
                },
                isEUExternalPurchaseLinkOutEnabled: { true }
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
            guard case .showNoticeFailed(let countryCode, let storefrontUnknown, let underlyingError) = error else {
                XCTFail("Unexpected authorization error: \(error)")
                return
            }
            XCTAssertEqual(countryCode, "FR")
            XCTAssertFalse(storefrontUnknown)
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
            hasServicesToken: false,
            storefrontUnknown: true,
            tokenFetchTimedOut: true
        )
        let props = event.properties
        XCTAssertEqual(event.name, "external_purchase_notice_resolved")
        XCTAssertEqual(props["storeCountryCode"] as? String, "DE")
        XCTAssertEqual(props["outcome"] as? String, "error")
        XCTAssertEqual(props["errorMessage"] as? String, "StoreKit sheet failed")
        XCTAssertEqual(props["storefrontUnknown"] as? Bool, true)
        XCTAssertEqual(props["tokenFetchTimedOut"] as? Bool, true)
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

        let defaultBody = try HeliumPaymentAPIClient.shared.baseRequestBody(provider: .paddle)
        XCTAssertNil(defaultBody["externalPurchaseTokens"])
    }

    // MARK: - Launch eligibility reporting

    func testRefreshCustomLinkEligibility_cachesResultAndFailsClosed() async {
        let eligibleProvider = StubExternalPurchaseProvider(eligible: true)
        let eligibleManager = ExternalPurchaseLinkManager(provider: eligibleProvider)
        XCTAssertFalse(eligibleManager.isCustomLinkEligible())

        let refreshedEligible = await eligibleManager.refreshCustomLinkEligibility()
        XCTAssertTrue(refreshedEligible)
        XCTAssertTrue(eligibleManager.isCustomLinkEligible())
        XCTAssertEqual(eligibleProvider.recordedCalls, ["isEligible"])

        let ineligibleProvider = StubExternalPurchaseProvider(eligible: false)
        let ineligibleManager = ExternalPurchaseLinkManager(provider: ineligibleProvider)
        let refreshedIneligible = await ineligibleManager.refreshCustomLinkEligibility()
        XCTAssertFalse(refreshedIneligible)
        XCTAssertFalse(ineligibleManager.isCustomLinkEligible())
        XCTAssertEqual(ineligibleProvider.recordedCalls, ["isEligible"])

        let paymentsDisabledProvider = StubExternalPurchaseProvider(canPay: false, eligible: true)
        let paymentsDisabledManager = ExternalPurchaseLinkManager(provider: paymentsDisabledProvider)
        let refreshedPaymentsDisabled = await paymentsDisabledManager.refreshCustomLinkEligibility()
        XCTAssertFalse(refreshedPaymentsDisabled)
        XCTAssertFalse(paymentsDisabledManager.isCustomLinkEligible())
        XCTAssertEqual(paymentsDisabledProvider.recordedCalls, [])

        let oldOSProvider = StubExternalPurchaseProvider(apiAvailable: false, eligible: true)
        let oldOSManager = ExternalPurchaseLinkManager(provider: oldOSProvider)
        let refreshedOldOS = await oldOSManager.refreshCustomLinkEligibility()
        XCTAssertFalse(refreshedOldOS)
        XCTAssertFalse(oldOSManager.isCustomLinkEligible())
        XCTAssertEqual(oldOSProvider.recordedCalls, [])
    }

    func testUserContextPayload_includesIsExternalPurchaseCustomLinkEligibleBoolean() {
        let payload = CodableUserContext.create(userTraits: nil).buildRequestPayload()
        XCTAssertEqual(
            payload["isExternalPurchaseCustomLinkEligible"] as? Bool,
            ExternalPurchaseLinkManager.shared.isCustomLinkEligible()
        )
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
    private let tokenDelaysMs: [String: UInt64]
    private let lock = NSLock()
    private var calls: [String] = []

    init(
        apiAvailable: Bool = true,
        canPay: Bool = true,
        eligible: Bool,
        noticeOutcome: ExternalPurchaseNoticeOutcome = .continued,
        noticeError: Error? = nil,
        tokensByType: [String: String] = [:],
        failingTokenTypes: [String: Error] = [:],
        tokenDelaysMs: [String: UInt64] = [:]
    ) {
        self.isAPIAvailable = apiAvailable
        self.canPay = canPay
        self.eligible = eligible
        self.noticeOutcome = noticeOutcome
        self.noticeError = noticeError
        self.tokensByType = tokensByType
        self.failingTokenTypes = failingTokenTypes
        self.tokenDelaysMs = tokenDelaysMs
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
        if let delayMs = tokenDelaysMs[tokenType] {
            try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
        }
        if let error = failingTokenTypes[tokenType] {
            throw error
        }
        return tokensByType[tokenType]
    }
}
