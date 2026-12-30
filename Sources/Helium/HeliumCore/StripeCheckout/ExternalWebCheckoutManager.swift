import UIKit
import SafariServices

public class StripeCheckoutManager {
    public static let shared = ExternalWebCheckoutManager(
        provider: .stripe,
        entitlementsSource: HeliumEntitlementsManager.shared.stripeEntitlementsSource
    )
}
public class PaddleCheckoutManager {
    public static let shared = ExternalWebCheckoutManager(
        provider: .paddle,
        entitlementsSource: HeliumEntitlementsManager.shared.paddleEntitlementsSource
    )
}

/// Outcome of an attempted external web checkout flow.
enum WebCheckoutOutcome {
    /// Browser was opened; observation is pending until the user returns.
    case opened
    /// Pre-checkout entitlement check found the user already owns the product;
    /// browser was not opened and the flow is fully resolved.
    case preCheckResolved
    /// User cancelled Apple's EU external purchase disclosure sheet; browser was not opened.
    case cancelled

    var transactionStatus: HeliumPaywallTransactionStatus {
        switch self {
        case .opened: return .pending
        case .preCheckResolved: return .restored
        case .cancelled: return .cancelled
        }
    }
}

/// Orchestrates the external web checkout flow (browser-based) for payment providers.
public class ExternalWebCheckoutManager: NSObject {

    let provider: PaymentProviderConfig
    typealias CheckoutPresenter = @MainActor (
        URL,
        WebCheckoutBrowserStyle,
        String,
        @escaping (WebCheckoutBrowserDismissal) -> Void
    ) async -> Bool

    private let entitlementsSource: HeliumPaymentEntitlementsSource
    private let externalPurchaseLinkManager: ExternalPurchaseLinkManager
    private let checkoutPresenter: CheckoutPresenter

    // Checkout state
    private var isShowingInAppBrowser = false
    private var foregroundObserver: NSObjectProtocol?
    private var foregroundCheckTask: Task<Void, Never>?
    private var pendingBackgroundObserver: NSObjectProtocol?

    // Server-managed checkout observation
    private struct CheckoutObservation {
        let paywallSession: PaywallSession
        let entitledProductIdsBeforeCheckout: Set<String>
        let secondTry: WebSecondTryConfig?
        let browserStyle: WebCheckoutBrowserStyle
        let addedAt: Date
    }
    // Usually there will only be one checkout per paywall but second try paywall would have
    // different paywall session and products, so track per session to be safer.
    private var activeCheckoutObservations: [String: CheckoutObservation] = [:]

    init(
        provider: PaymentProviderConfig,
        entitlementsSource: HeliumPaymentEntitlementsSource,
        externalPurchaseLinkManager: ExternalPurchaseLinkManager = .shared,
        checkoutPresenter: @escaping CheckoutPresenter = { url, style, paywallSessionId, onDismiss in
            await WebCheckoutPresenter.present(
                url,
                style: style,
                paywallSessionId: paywallSessionId,
                onBrowserDismissed: onDismiss
            )
        }
    ) {
        self.provider = provider
        self.entitlementsSource = entitlementsSource
        self.externalPurchaseLinkManager = externalPurchaseLinkManager
        self.checkoutPresenter = checkoutPresenter
        super.init()
    }

    // MARK: - Checkout Flow

    /// Builds the enriched checkout URL from the paywall's web bundle URL
    /// and opens it in an external browser, then starts observing for purchase completion.
    /// Returns `.opened` when the browser was launched, or `.preCheckResolved` if the
    /// pre-checkout entitlement check resolved the flow without opening the browser.
    @MainActor
    func startCheckoutFlow(
        for productKey: String,
        triggerName: String,
        paywallSession: PaywallSession,
        paywallTraits: HeliumUserTraits? = nil
    ) async throws -> WebCheckoutOutcome {
        try await withFlowTelemetry(productKey: productKey, paywallSession: paywallSession) {
            try await self.runCheckoutFlow(
                for: productKey,
                triggerName: triggerName,
                paywallSession: paywallSession,
                paywallTraits: paywallTraits
            )
        }
    }

    @MainActor
    private func runCheckoutFlow(
        for productKey: String,
        triggerName: String,
        paywallSession: PaywallSession,
        paywallTraits: HeliumUserTraits?
    ) async throws -> WebCheckoutOutcome {
        guard let resolvedSuccessURL = provider.getCheckoutSuccessURL(),
              let resolvedCancelURL = provider.getCheckoutCancelURL() else {
            throw WebCheckoutError.checkoutURLsNotConfigured
        }

        guard let bundleUrlString = paywallSession.paywallInfoWithBackups?.webPaywallBundleUrl,
              let baseURL = URL(string: bundleUrlString) else {
            throw WebCheckoutError.webPaywallBundleUrlMissing
        }

        let a2wEnabled = HeliumFetchedConfigManager.shared.isFeatureEnabled(.a2wAlreadyOwnedAllWebProducts)
        let offeredProductKeys: [String]
        if a2wEnabled,
           let paywallInfo = paywallSession.paywallInfoWithBackups,
           let offeredProducts = provider.getOfferedProducts(paywallInfo, false),
           !offeredProducts.isEmpty {
            offeredProductKeys = offeredProducts
        } else {
            offeredProductKeys = [productKey]
        }
        let entitledBefore = await entitledProductIdsBeforeCheckout(
            productKey: productKey,
            offeredProductKeys: offeredProductKeys,
            a2wEnabled: a2wEnabled
        )
        if Self.preCheckSkipsCheckout(
            entitledIds: entitledBefore,
            productKey: productKey,
            offeredProductKeys: offeredProductKeys,
            a2wEnabled: a2wEnabled
        ) {
            HeliumLogger.log(.debug, category: .entitlements, "\(provider.displayName) pre-checkout: user already entitled to \(productKey) — skipping browser")
            return .preCheckResolved
        }

        let templateEvent = PurchaseSucceededEvent(
            productId: "",
            triggerName: triggerName,
            paywallName: paywallSession.paywallInfoWithBackups?.paywallTemplateName ?? "",
            storeKitTransactionId: nil,
            storeKitOriginalTransactionId: nil,
            paymentProcessor: provider.kind,
            secondTry: paywallSession.isSecondTry
        )
        let loggedEvent = HeliumAnalyticsManager.shared.buildLoggedEvent(
            for: templateEvent,
            paywallSession: paywallSession
        )

        var paddleBootstrapsDict: [String: Any]? = nil
        var paddleAlreadyEntitledDict: [String: Any]? = nil
        if provider.kind == .paddle,
           let tappedPriceId = PaddleCheckoutPrefetchCoordinator.extractPriceId(from: productKey) {
            let allPriceIds = PaddleCheckoutPrefetchCoordinator.extractPriceIds(
                from: paywallSession.paywallInfoWithBackups?.webProductsOfferedPaddle ?? []
            )
            let priceIdsToAwait = Array(Set(allPriceIds + [tappedPriceId]))

            if a2wEnabled {
                PaddleCheckoutPrefetchCoordinator.shared.prefetch(
                    paywallSession: paywallSession,
                    compositeKeys: [productKey],
                    paywallTraits: paywallTraits
                )
            }

            let awaitStart = Date()
            let outcomes = await PaddleCheckoutPrefetchCoordinator.shared.collectPrefetchOutcomes(
                sessionId: paywallSession.sessionId,
                priceIds: priceIdsToAwait
            )
            let awaitDurationMs = msSince(awaitStart)

            guard ActivePaywallSessions.isOpen(sessionId: paywallSession.sessionId) else {
                HeliumLogger.log(
                    .info,
                    category: .entitlements,
                    "Paywall session closed while awaiting Paddle prefetch; cancelling checkout"
                )
                return .cancelled
            }

            let shortCircuit = a2wEnabled
                ? PaddleCheckoutPrefetchCoordinator.allOfferedShortCircuit(
                    in: outcomes,
                    offeredProductKeys: offeredProductKeys,
                    tappedProductKey: productKey
                )
                : PaddleCheckoutPrefetchCoordinator.tappedShortCircuit(
                    in: outcomes,
                    tappedPriceId: tappedPriceId
                )
            emitPaddleAwaitResolved(
                tappedPriceId: tappedPriceId,
                awaitDurationMs: awaitDurationMs,
                outcomes: outcomes,
                shortCircuited: shortCircuit != nil,
                paywallSession: paywallSession
            )

            if let shortCircuit {
                HeliumLogger.log(.debug, category: .entitlements,
                                 "\(provider.displayName) prefetch alreadyEntitled (\(shortCircuit.code)): \(shortCircuit.message) — skipping browser")
                entitlementsSource.invalidateCache()
                return .preCheckResolved
            }

            try Self.throwIfNonUSBuyerBlocked(in: outcomes)

            if let caPostal = PaddleCheckoutPrefetchCoordinator.californiaBlockedPostalCode(in: outcomes) {
                HeliumLogger.log(.debug, category: .entitlements,
                                 "\(provider.displayName) prefetch blocked for California IP (postal \(caPostal)) — failing checkout")
                throw WebCheckoutError.californiaBuyerBlocked(postalCode: caPostal)
            }

            // Every offered product must be in a renderable state, and a failed
            // prefetch for the tapped product blocks checkout (excluding await timeouts
            // for prices outside the offered list).
            let notReadyPriceIds = Self.notReadyPriceIds(
                allPriceIds: allPriceIds,
                tappedPriceId: tappedPriceId,
                outcomes: outcomes
            )
            if !notReadyPriceIds.isEmpty {
                let failureReason = Self.prefetchFailureReason(
                    in: outcomes,
                    tappedPriceId: tappedPriceId,
                    notReadyPriceIds: notReadyPriceIds
                )
                HeliumLogger.log(.debug, category: .entitlements,
                                 "\(provider.displayName) prefetch not ready for priceIds: \(notReadyPriceIds)\(failureReason.map { " (\($0))" } ?? "") — failing checkout")
                throw WebCheckoutError.paddlePrefetchNotReady(
                    priceIds: notReadyPriceIds,
                    failureReason: failureReason
                )
            }

            paddleBootstrapsDict = PaddleCheckoutPrefetchCoordinator.encodeBootstrapsToCtx(
                outcomesByPriceId: outcomes
            )
            paddleAlreadyEntitledDict = PaddleCheckoutPrefetchCoordinator.encodeAlreadyEntitledToCtx(
                outcomesByPriceId: outcomes
            )
        }

        let configuredBrowserStyle = resolvedBrowserStyle(for: paywallSession)
        let isSimulatedPreviewRun = HeliumFetchedConfigManager.isPreviewTrigger(triggerName) &&
            HeliumPreviewConfigurationStore.shared.configuration.purchaseMode == .simulated
        let effectiveBrowserStyle: WebCheckoutBrowserStyle
        let resolvedStoreCountryCode: String?
        let appleExternalPurchaseIds: [String: String]
        var appleExternalPurchaseTokenPending = false
        let analyticsData = try JSONEncoder().encode(loggedEvent)
        let analytics = try JSONSerialization.jsonObject(with: analyticsData) as? [String: Any] ?? [:]
        var continuedSecondTry: (config: WebSecondTryConfig, context: [String: Any])?
        var didContinue = false
        let checkoutApiKey = Helium.lastApiKeyUsed
        let checkoutAPIBaseURL = HeliumPaymentAPIClient.shared.heliumBaseURL
        let checkoutUserId = HeliumIdentityManager.shared.getResolvedUserId()
        let checkoutPersistentId = HeliumIdentityManager.shared.getHeliumPersistentId()

        if provider.kind == .paddle {
            let externalPurchaseAuth: ExternalPurchaseLinkAuthorizationResult
            do {
                externalPurchaseAuth = try await externalPurchaseLinkManager.authorizeLinkOut(
                    browserStyle: configuredBrowserStyle,
                    isSimulatedPreviewRun: isSimulatedPreviewRun,
                    onContinue: {
                        didContinue = true
                        continuedSecondTry = self.readySecondTry(
                            paywallSession: paywallSession, entitledBefore: entitledBefore, analytics: analytics
                        )
                        guard let bundleId = Bundle.main.bundleIdentifier,
                              let checkoutApiKey, checkoutApiKey == Helium.lastApiKeyUsed,
                              checkoutAPIBaseURL == HeliumPaymentAPIClient.shared.heliumBaseURL else { return nil }
                        let primary = PaddleCheckoutPrefetchCoordinator.transactionIdsByPrice(from: paddleBootstrapsDict)
                        let childContext = continuedSecondTry?.context["perPaywallCtx"] as? [String: Any]
                        let child = PaddleCheckoutPrefetchCoordinator.transactionIdsByPrice(
                            from: childContext?["paddleBootstraps"] as? [String: Any]
                        )
                        return ExternalPurchaseTokenRegistrar.shared.recordPendingTokenFetch(
                            bundleId: bundleId,
                            environment: AppReceiptsHelper.shared.environment == .production ? "production" : "sandbox",
                            userId: checkoutUserId,
                            persistentId: checkoutPersistentId,
                            paywallSessionId: paywallSession.sessionId,
                            paddleTransactionIds: Set(primary.values).union(child.values).sorted(),
                            apiKey: checkoutApiKey
                        )
                    }
                )
            } catch let authError as ExternalPurchaseLinkAuthorizationError {
                switch authError {
                case .showNoticeFailed(let storeCountryCode, let storefrontUnknown, let underlyingError):
                    HeliumObservabilityManager.shared.track(
                        ExternalPurchaseNoticeResolved(
                            provider: provider.providerSlug,
                            noticeStyle: ExternalPurchaseLinkNoticeStyle.browser.rawValue,
                            storeCountryCode: storeCountryCode,
                            outcome: .error,
                            ineligibilityReason: nil,
                            errorMessage: underlyingError.localizedDescription,
                            hasAcquisitionToken: false,
                            hasServicesToken: false,
                            storefrontUnknown: storefrontUnknown
                        ),
                        scope: paywallSession.observabilityScope
                    )
                    throw underlyingError
                }
            }
            switch externalPurchaseAuth {
            case .notRequired(let storeCountryCode, let storefrontUnknown):
                effectiveBrowserStyle = configuredBrowserStyle
                resolvedStoreCountryCode = storeCountryCode
                appleExternalPurchaseIds = [:]
                if storefrontUnknown {
                    HeliumObservabilityManager.shared.track(
                        ExternalPurchaseNoticeResolved(
                            provider: provider.providerSlug,
                            noticeStyle: ExternalPurchaseLinkNoticeStyle(browserStyle: configuredBrowserStyle).rawValue,
                            storeCountryCode: nil,
                            outcome: .unknownStorefrontNotEligible,
                            ineligibilityReason: nil,
                            errorMessage: nil,
                            hasAcquisitionToken: false,
                            hasServicesToken: false,
                            storefrontUnknown: true
                        ),
                        scope: paywallSession.observabilityScope
                    )
                }
            case .cancelled(let storeCountryCode, let storefrontUnknown):
                HeliumObservabilityManager.shared.track(
                    ExternalPurchaseNoticeResolved(
                        provider: provider.providerSlug,
                        noticeStyle: ExternalPurchaseLinkNoticeStyle.browser.rawValue,
                        storeCountryCode: storeCountryCode,
                        outcome: .cancelled,
                        ineligibilityReason: nil,
                        errorMessage: nil,
                        hasAcquisitionToken: false,
                        hasServicesToken: false,
                        storefrontUnknown: storefrontUnknown
                    ),
                    scope: paywallSession.observabilityScope
                )
                return .cancelled
            case .ineligible(let storeCountryCode, let reason):
                HeliumObservabilityManager.shared.track(
                    ExternalPurchaseNoticeResolved(
                        provider: provider.providerSlug,
                        noticeStyle: ExternalPurchaseLinkNoticeStyle.browser.rawValue,
                        storeCountryCode: storeCountryCode,
                        outcome: .ineligible,
                        ineligibilityReason: reason.rawValue,
                        errorMessage: nil,
                        hasAcquisitionToken: false,
                        hasServicesToken: false
                    ),
                    scope: paywallSession.observabilityScope
                )
                throw WebCheckoutError.externalPurchaseNotEligible(
                    storeCountryCode: storeCountryCode,
                    reason: reason
                )
            case .continued(let storeCountryCode, let tokens, let tokenFetchTimedOut, let storefrontUnknown):
                effectiveBrowserStyle = .externalBrowser
                resolvedStoreCountryCode = storeCountryCode
                let decodedTokens = tokens.decoded
                appleExternalPurchaseTokenPending = tokenFetchTimedOut
                appleExternalPurchaseIds = Dictionary(uniqueKeysWithValues: decodedTokens.map {
                    ($0.type.ctxKey, $0.claims.externalPurchaseId)
                })
                HeliumObservabilityManager.shared.track(
                    ExternalPurchaseNoticeResolved(
                        provider: provider.providerSlug,
                        noticeStyle: ExternalPurchaseLinkNoticeStyle.browser.rawValue,
                        storeCountryCode: storeCountryCode,
                        outcome: .continued,
                        ineligibilityReason: nil,
                        errorMessage: nil,
                        hasAcquisitionToken: tokens.acquisition != nil,
                        hasServicesToken: tokens.services != nil,
                        storefrontUnknown: storefrontUnknown,
                        tokenFetchTimedOut: tokenFetchTimedOut
                    ),
                    scope: paywallSession.observabilityScope
                )
                guard ActivePaywallSessions.isOpen(sessionId: paywallSession.sessionId) else {
                    HeliumLogger.log(
                        .info,
                        category: .entitlements,
                        "Paywall session closed while external purchase disclosure sheet was presented; skipping checkout open"
                    )
                    return .cancelled
                }
            }
        } else {
            effectiveBrowserStyle = configuredBrowserStyle
            resolvedStoreCountryCode = await externalPurchaseLinkManager.resolveLiveStoreCountryCode()
            appleExternalPurchaseIds = [:]
        }

        let secondTry = didContinue
            ? continuedSecondTry
            : readySecondTry(paywallSession: paywallSession, entitledBefore: entitledBefore, analytics: analytics)
        let enrichedURL = try buildEnrichedCheckoutURL(
            baseURL: baseURL,
            analyticsEvent: loggedEvent,
            productKey: productKey,
            triggerName: triggerName,
            successURL: resolvedSuccessURL,
            cancelURL: resolvedCancelURL,
            introOfferEligible: isIntroOfferEligibleForWebCheckout(paywallInfo: paywallSession.paywallInfoWithBackups),
            stripeOfferTerms: buildStripeOfferTerms(paywallInfo: paywallSession.paywallInfoWithBackups),
            paddleBootstraps: paddleBootstrapsDict,
            paddleAlreadyEntitled: paddleAlreadyEntitledDict,
            paywallTraits: paywallTraits,
            webSecondTryConfig: secondTry.map { $0.context },
            analytics: analytics,
            storeCountryCode: resolvedStoreCountryCode ?? AppStoreCountryHelper.shared.getStoreCountryCode(),
            appleExternalPurchaseIds: appleExternalPurchaseIds,
            appleExternalPurchaseTokenPending: appleExternalPurchaseTokenPending
        )

        return try await openEnrichedCheckoutURL(
            enrichedURL,
            entitledProductIdsBeforeCheckout: entitledBefore,
            paywallSession: paywallSession,
            secondTry: secondTry?.config,
            browserStyle: effectiveBrowserStyle
        )
    }

    @MainActor
    func readySecondTry(paywallSession: PaywallSession, entitledBefore: Set<String>, analytics: [String: Any]) -> (config: WebSecondTryConfig, context: [String: Any])? {
        guard let original = paywallSession.paywallInfoWithBackups,
              let second = original.webSecondTryConfig,
              let paywallID = second.paywallID, paywallID > 0,
              let paywallTemplateName = second.paywallTemplateName, !paywallTemplateName.isEmpty else { return nil }

        let paddleKeys = second.productsOfferedPaddle
        let stripeKeys = second.productsOfferedStripe
        let offered: [String]
        let selected: String
        if provider.kind == .paddle {
            guard stripeKeys.isEmpty, let first = paddleKeys.first else { return nil }
            offered = paddleKeys
            selected = first
        } else {
            guard paddleKeys.isEmpty, let first = stripeKeys.first else { return nil }
            offered = stripeKeys
            selected = first
        }
        guard !Self.containsEntitledProduct(offered, entitledIds: entitledBefore) else { return nil }
        let paddlePriceIds = PaddleCheckoutPrefetchCoordinator.extractPriceIds(from: paddleKeys)
        guard paddlePriceIds.count == paddleKeys.count else { return nil }
        let outcomes = PaddleCheckoutPrefetchCoordinator.shared.completedOutcomes(
            sessionId: paywallSession.sessionId, priceIds: paddlePriceIds
        )
        for priceId in paddlePriceIds {
            guard case .ready = outcomes[priceId] ?? .notStarted else { return nil }
        }

        let prices = provider.getProductsPriceMap() ?? [:]
        guard offered.allSatisfy({ prices[$0] != nil }) else { return nil }

        var info = original
        info.webProductsOfferedPaddle = paddleKeys
        info.webProductsOfferedStripe = stripeKeys
        let terms = buildStripeOfferTerms(paywallInfo: info)
        var analytics = analytics
        guard var event = analytics["heliumEvent"] as? [String: Any] else { return nil }
        analytics["paywallID"] = paywallID
        analytics["paywallUUID"] = second.paywallUUID
        analytics["paywallVersionUUID"] = second.paywallVersionUUID
        analytics["heliumPaywallSessionId"] = UUID().uuidString
        analytics["parentPaywallSessionId"] = paywallSession.sessionId
        if var fields = analytics["additionalPaywallFields"] as? [String: Any] {
            fields.removeValue(forKey: "paywallBundleUrl")
            fields.removeValue(forKey: "webPaywallBundleUrl")
            analytics["additionalPaywallFields"] = fields
        }
        event["paywallTemplateName"] = paywallTemplateName
        event["isSecondTry"] = true
        analytics["heliumEvent"] = event
        var perPaywall = perPaywallContext(
            productKey: selected,
            introOfferEligible: isIntroOfferEligibleForWebCheckout(paywallInfo: info),
            stripeOfferTerms: terms,
            paddleBootstraps: PaddleCheckoutPrefetchCoordinator.encodeBootstrapsToCtx(outcomesByPriceId: outcomes),
            paddleAlreadyEntitled: nil,
            offeredPaddle: paddleKeys,
            offeredStripe: stripeKeys,
            completeForChild: true
        )
        perPaywall["analytics"] = analytics
        return (second, ["bundleUrl": second.bundleUrl, "showOn": second.showOn,
                         "paywallUUID": second.paywallUUID, "paywallVersionUUID": second.paywallVersionUUID,
                         "perPaywallCtx": perPaywall])
    }

    private static func containsEntitledProduct(_ offered: [String], entitledIds: Set<String>) -> Bool {
        let entitledProducts = Set(entitledIds.map { $0.split(separator: ":", maxSplits: 1).first.map { String($0) } ?? "" })
        return offered.contains { key in
            guard let product = key.split(separator: ":", maxSplits: 1).first else { return false }
            return entitledProducts.contains(String(product))
        }
    }

    static func throwIfNonUSBuyerBlocked(in outcomes: [String: PaddlePrefetchOutcome]) throws {
        guard let blocked = PaddleCheckoutPrefetchCoordinator.nonUSBuyerBlockedError(in: outcomes) else {
            return
        }
        HeliumLogger.log(.debug, category: .entitlements,
                         "\(PaymentProviderConfig.paddle.displayName) prefetch blocked for non-US IP country \(blocked.countryCode ?? "unknown") — failing checkout")
        throw WebCheckoutError.nonUSBuyerBlocked(countryCode: blocked.countryCode)
    }

    static func notReadyPriceIds(
        allPriceIds: [String],
        tappedPriceId: String,
        outcomes: [String: PaddlePrefetchOutcome]
    ) -> [String] {
        var notReady = allPriceIds.filter { priceId in
            switch outcomes[priceId] ?? .notStarted {
            case .ready, .alreadyEntitled: return false
            case .failed, .notStarted: return true
            }
        }
        if !allPriceIds.contains(tappedPriceId),
           case .failed(let error) = outcomes[tappedPriceId],
           !(error is PaddlePrefetchAwaitTimeout) {
            notReady.append(tappedPriceId)
        }
        return notReady
    }

    static func prefetchFailureReason(
        in outcomes: [String: PaddlePrefetchOutcome],
        tappedPriceId: String,
        notReadyPriceIds: [String]
    ) -> String? {
        let orderedPriceIds: [String]
        if notReadyPriceIds.contains(tappedPriceId) {
            orderedPriceIds = [tappedPriceId] + notReadyPriceIds.filter { $0 != tappedPriceId }
        } else {
            orderedPriceIds = notReadyPriceIds
        }
        for priceId in orderedPriceIds {
            if case .failed(let error) = outcomes[priceId] {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                if !message.isEmpty {
                    return truncatedForObservability(message)
                }
            }
        }
        return nil
    }

    /// Whether this customer is deemed intro-offer eligible for the web paywall.
    ///
    /// Prefers the server's per-customer signal from `/check-entitlement` when
    /// available — the local price map can go stale.
    private func isIntroOfferEligibleForWebCheckout(paywallInfo: HeliumPaywallInfo?) -> Bool {
        guard let paywallInfo,
              let products = provider.getOfferedProducts(paywallInfo, false),
              !products.isEmpty else {
            return false
        }
        if let serverValue = entitlementsSource.cachedIntroOfferEligible() {
            return serverValue
        }
        return Self.blanketIntroOfferEligibility(
            products: products,
            priceMap: provider.getProductsPriceMap() ?? [:]
        )
    }

    /// Derives the intro-offer signal from the price map when
    /// `/check-entitlement` returns no eligibility value.
    ///
    /// Only offer-bearing prices count. A price's `introOfferEligible` is false
    /// both when it carries no trial and when the customer already consumed
    /// one, so requiring it of every offered product let a plain monthly plan
    /// sitting beside a yearly trial report the customer ineligible.
    static func blanketIntroOfferEligibility(
        products: [String],
        priceMap: [String: ServerProductPrice]
    ) -> Bool {
        let offerBearing = products
            .compactMap { priceMap[$0]?.subscription }
            .filter { !($0.introOffers ?? []).isEmpty }
        guard !offerBearing.isEmpty else { return false }
        return offerBearing.allSatisfy { $0.introOfferEligible == true }
    }

    /// Projects every offered Stripe product's subscription detail into a map
    /// keyed by product key. The standalone paywall is interactive, so the user
    /// can re-select before authorizing — a single tapped-product block would go
    /// stale. Keys mirror the injected `subscription` price shape.
    ///
    /// The per-product `introOfferEligible` here is the on-launch snapshot and
    /// can lag the live per-customer signal; the authoritative eligibility gate
    /// is the top-level `introOfferEligible` in ctx. This block carries the
    /// offer terms, not the gate.
    private func buildStripeOfferTerms(paywallInfo: HeliumPaywallInfo?) -> [String: Any]? {
        guard provider.kind == .stripe,
              let paywallInfo,
              let offered = provider.getOfferedProducts(paywallInfo, false),
              !offered.isEmpty else {
            return nil
        }
        let priceMap = provider.getProductsPriceMap() ?? [:]

        var byProductKey: [String: Any] = [:]
        for productKey in offered {
            guard let sub = priceMap[productKey]?.subscription else { continue }

            var terms: [String: Any] = [:]
            if let unit = sub.periodUnit { terms["periodUnit"] = unit }
            if let value = sub.periodValue { terms["periodValue"] = value }
            if let eligible = sub.introOfferEligible { terms["introOfferEligible"] = eligible }

            // Stripe emits at most one intro offer.
            if let offer = sub.introOffers?.first {
                var offerDict: [String: Any] = [:]
                if let type = offer.type { offerDict["type"] = type }
                if let mode = offer.paymentMode { offerDict["paymentMode"] = mode }
                if let unit = offer.periodUnit { offerDict["periodUnit"] = unit }
                if let value = offer.periodValue { offerDict["periodValue"] = value }
                if let periodCount = offer.periodCount { offerDict["periodCount"] = periodCount }
                if let price = offer.price { offerDict["price"] = NSDecimalNumber(decimal: price).doubleValue }
                if let displayPrice = offer.displayPrice { offerDict["displayPrice"] = displayPrice }
                terms["introOffer"] = offerDict
            }

            byProductKey[productKey] = terms
        }

        return byProductKey.isEmpty ? nil : byProductKey
    }

    private func perPaywallContext(
        productKey: String,
        introOfferEligible: Bool,
        stripeOfferTerms: [String: Any]?,
        paddleBootstraps: [String: Any]?,
        paddleAlreadyEntitled: [String: Any]?,
        offeredPaddle: [String]?,
        offeredStripe: [String]?,
        completeForChild: Bool = false
    ) -> [String: Any] {
        var fields: [String: Any] = [provider.initialProductKey: productKey, "introOfferEligible": introOfferEligible]
        if let offeredPaddle { fields["productsOfferedPaddle"] = offeredPaddle }
        if let offeredStripe { fields["productsOfferedStripe"] = offeredStripe }
        if completeForChild {
            fields[provider.kind == .paddle ? "initialStripeSelection" : "initialPaddleProduct"] = NSNull()
            fields["stripeOfferTerms"] = stripeOfferTerms.map { $0 as Any } ?? NSNull()
            fields["paddleBootstraps"] = paddleBootstraps.map { $0 as Any } ?? NSNull()
            fields["paddleAlreadyEntitled"] = paddleAlreadyEntitled.map { $0 as Any } ?? NSNull()
        } else {
            if let stripeOfferTerms { fields["stripeOfferTerms"] = stripeOfferTerms }
            if let paddleBootstraps { fields["paddleBootstraps"] = paddleBootstraps }
            if let paddleAlreadyEntitled { fields["paddleAlreadyEntitled"] = paddleAlreadyEntitled }
        }
        return fields
    }

    /// Builds the enriched checkout URL: existing query items are preserved,
    /// the compressed `ctx` payload is written to the URL fragment.
    func buildEnrichedCheckoutURL(
        baseURL: URL,
        analyticsEvent: HeliumPaywallLoggedEvent,
        productKey: String,
        triggerName: String,
        successURL: String,
        cancelURL: String,
        introOfferEligible: Bool,
        stripeOfferTerms: [String: Any]? = nil,
        paddleBootstraps: [String: Any]? = nil,
        paddleAlreadyEntitled: [String: Any]? = nil,
        paywallTraits: HeliumUserTraits? = nil,
        webSecondTryConfig: [String: Any]? = nil,
        analytics: [String: Any]? = nil,
        preferredLanguages: [String] = Locale.preferredLanguages,
        storeCountryCode: String? = AppStoreCountryHelper.shared.getStoreCountryCode(),
        appleExternalPurchaseIds: [String: String] = [:],
        appleExternalPurchaseTokenPending: Bool = false
    ) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw WebCheckoutError.invalidBaseURLForComponents
        }

        var ctx: [String: Any] = [:]

        if let analytics {
            ctx["analytics"] = analytics
        } else {
            let analyticsData = try JSONEncoder().encode(analyticsEvent)
            ctx["analytics"] = try JSONSerialization.jsonObject(with: analyticsData)
        }
        
        var analyticsTopFields: [String: Any] = [:]
        if let userId = Helium.identify.userId {
            analyticsTopFields["userId"] = userId
        }
        if let segmentAnonymousId = HeliumAnalyticsManager.shared.getActiveAnalyticsInstance()?.anonymousId {
            analyticsTopFields["anonymousId"] = segmentAnonymousId
        }
        analyticsTopFields["context"] = SegmentContext.staticContextData()
        ctx["analyticsTopFields"] = analyticsTopFields

        ctx.merge(perPaywallContext(productKey: productKey, introOfferEligible: introOfferEligible,
                                    stripeOfferTerms: stripeOfferTerms, paddleBootstraps: paddleBootstraps,
                                    paddleAlreadyEntitled: paddleAlreadyEntitled, offeredPaddle: nil,
                                    offeredStripe: nil)) { _, new in new }
        if let webSecondTryConfig { ctx["webSecondTryConfig"] = webSecondTryConfig }
        ctx["successUrl"] = successURL
        ctx["cancelUrl"] = cancelURL
        ctx["paymentFailureUrl"] = cancelURL // We currently do nothing special with paymentFailureUrl
        if let organizationId = HeliumFetchedConfigManager.shared.getOrganizationID() {
            ctx["organizationId"] = organizationId
        }
        ctx["iosBundleId"] = Bundle.main.bundleIdentifier ?? "unknown"

        ctx["environment"] = AppReceiptsHelper.shared.getEnvironment()
        ctx["trigger"] = triggerName

        let normalizedLanguages = preferredLanguages
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !normalizedLanguages.isEmpty {
            ctx["locale"] = ["preferredLanguages": normalizedLanguages]
        }
        if let normalizedCountry = storeCountryCode?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased(),
           !normalizedCountry.isEmpty {
            ctx["countryCode"] = normalizedCountry
        }
        if !appleExternalPurchaseIds.isEmpty {
            ctx["appleExternalPurchaseIds"] = appleExternalPurchaseIds
        }
        if appleExternalPurchaseTokenPending {
            ctx["appleExternalPurchaseTokenPending"] = true
        }

        // Emit the exact traits the in-app paywall injected (frozen at display time), so a
        // paywall opened in the external browser reads the same customPaywallTraits.
        if HeliumFetchedConfigManager.shared.isFeatureEnabled(.webCheckoutPaywallTraits),
           let paywallTraits {
            ctx["customPaywallTraits"] = try paywallTraits.jsonObject()
        }

        let isPreviewRun = HeliumFetchedConfigManager.isPreviewTrigger(triggerName)
        let previewConfiguration = isPreviewRun ? HeliumPreviewConfigurationStore.shared.configuration : nil
        if let previewConfiguration {
            ctx["forceSimulatedFlow"] = previewConfiguration.purchaseMode == .simulated
        }

        let baseBody = try HeliumPaymentAPIClient.shared.baseRequestBody(provider: provider)
        for (key, value) in baseBody where key != "apiKey" {
            if let stringValue = value as? String {
                ctx[key] = stringValue
            }
        }

        let ctxData = try JSONSerialization.data(withJSONObject: ctx)

        guard let compressed = CtxCompression.deflateRaw(ctxData) else {
            throw WebCheckoutError.failedToCompressCtx
        }

        var queryItems = components.queryItems ?? []
        if !queryItems.contains(where: { $0.name == "helium_ios_bundle_id" }) {
            let bundleId = Bundle.main.bundleIdentifier ?? "unknown"
            queryItems.append(URLQueryItem(name: "helium_ios_bundle_id", value: bundleId))
        }
        if let previewConfiguration,
           previewConfiguration.showCaliforniaConsentModal,
           provider.kind == .paddle {
            queryItems.append(URLQueryItem(name: "helium_force_california", value: "true"))
        }
        // Cache-bust per open: a fragment-only change doesn't reload the page,
        // so if the bundle is already open from a prior tap it would render
        // stale ctx (wrong selected product, stale entitled-banner state).
        // A unique query item forces a fresh navigation each time.
        queryItems.removeAll { $0.name == "hlm_ts" }
        queryItems.append(URLQueryItem(name: "hlm_ts", value: String(Int64(Date().timeIntervalSince1970 * 1000))))
        components.queryItems = queryItems

        components.fragment = "ctx=" + compressed.base64URLEncodedString()

        guard let url = components.url else {
            throw WebCheckoutError.failedToAssembleEnrichedURL
        }
        return url
    }

    static let preCheckRefreshTimeoutMilliseconds: UInt64 = 3_000

    /// Opens the enriched checkout URL in the configured browser and starts observing
    /// for purchase completion via entitlements when the user returns to the app.
    @MainActor
    func openEnrichedCheckoutURL(
        _ url: URL,
        entitledProductIdsBeforeCheckout: Set<String>,
        paywallSession: PaywallSession,
        secondTry: WebSecondTryConfig? = nil,
        browserStyle: WebCheckoutBrowserStyle? = nil
    ) async throws -> WebCheckoutOutcome {
        let effectiveStyle = browserStyle ?? resolvedBrowserStyle(for: paywallSession)
        observeCheckout(
            paywallSession: paywallSession,
            entitledProductIdsBeforeCheckout: entitledProductIdsBeforeCheckout,
            secondTry: secondTry,
            browserStyle: effectiveStyle
        )

        let opened = await checkoutPresenter(
            url,
            effectiveStyle,
            paywallSession.sessionId
        ) { [weak self] reason in
            self?.onInAppBrowserDismissed(reason, paywallSession: paywallSession)
        }
        HeliumObservabilityManager.shared.track(
            WebCheckoutBrowserOpenAttempted(
                provider: provider.providerSlug,
                success: opened,
                browserStyle: effectiveStyle.rawValue
            ),
            scope: paywallSession.observabilityScope
        )
        guard opened else {
            activeCheckoutObservations.removeValue(forKey: paywallSession.sessionId)
            throw WebCheckoutError.failedToOpenEnrichedURL
        }
        isShowingInAppBrowser = effectiveStyle != .externalBrowser
        startForegroundObserver()
        return .opened
    }

    @MainActor
    func observeCheckout(
        paywallSession: PaywallSession,
        entitledProductIdsBeforeCheckout: Set<String>,
        secondTry: WebSecondTryConfig?,
        browserStyle: WebCheckoutBrowserStyle? = nil
    ) {
        let observation = CheckoutObservation(
            paywallSession: paywallSession,
            entitledProductIdsBeforeCheckout: entitledProductIdsBeforeCheckout,
            secondTry: secondTry,
            browserStyle: browserStyle ?? resolvedBrowserStyle(for: paywallSession),
            addedAt: Date()
        )
        activeCheckoutObservations[paywallSession.sessionId] = observation
    }

    func entitledProductIdsBeforeCheckout(
        productKey: String,
        offeredProductKeys: [String] = [],
        a2wEnabled: Bool = false,
        refreshTimeoutMilliseconds: UInt64 = ExternalWebCheckoutManager.preCheckRefreshTimeoutMilliseconds
    ) async -> Set<String> {
        let source = entitlementsSource
        func skipsCheckout(_ ids: Set<String>) -> Bool {
            Self.preCheckSkipsCheckout(
                entitledIds: ids,
                productKey: productKey,
                offeredProductKeys: offeredProductKeys,
                a2wEnabled: a2wEnabled
            )
        }
        guard source.hasEntitlementsSnapshot else {
            return await source.purchasedHeliumProductIds()
        }
        let cachedIds = source.cachedHeliumProductIds()
        guard !source.hasFreshEntitlementsCache || skipsCheckout(cachedIds) else { return cachedIds }

        let refreshedIds = await withTimeoutAbandoningOperation(milliseconds: refreshTimeoutMilliseconds) {
            await source.refreshEntitlementsJoiningInFlightFetch()
            return source.cachedHeliumProductIds()
        }
        guard let refreshedIds else {
            HeliumLogger.log(.debug, category: .entitlements, "\(provider.displayName) pre-checkout: entitlement refresh for \(productKey) timed out — keeping cached answer")
            return cachedIds
        }
        if !skipsCheckout(refreshedIds) {
            HeliumLogger.log(.debug, category: .entitlements, "\(provider.displayName) pre-checkout: refresh shows \(productKey) no longer owned — continuing to checkout")
        }
        return refreshedIds
    }

    static func preCheckSkipsCheckout(
        entitledIds: Set<String>,
        productKey: String,
        offeredProductKeys: [String],
        a2wEnabled: Bool
    ) -> Bool {
        guard a2wEnabled else { return entitledIds.contains(productKey) }
        return (offeredProductKeys + [productKey]).allSatisfy { entitledIds.contains($0) }
    }

    /// Server-controlled only, so checkout presentation can be changed or reverted without
    /// an app update.
    private func resolvedBrowserStyle(for paywallSession: PaywallSession) -> WebCheckoutBrowserStyle {
        paywallSession.paywallInfoWithBackups?.webCheckoutBrowserStyle ?? .externalBrowser
    }

    /// Stops observing for purchase completion if the session matches.
    @MainActor
    func stopObserving(paywallSession: PaywallSession) {
        let removed = activeCheckoutObservations.removeValue(forKey: paywallSession.sessionId)
        if activeCheckoutObservations.isEmpty {
            foregroundCheckTask?.cancel()
            foregroundCheckTask = nil
            stopForegroundObserver()
            stopPendingBackgroundObserver()
        }
        // We're no longer auto-refreshing entitlements on foreground return for
        // this session, so a purchase that completed without us seeing it would
        // sit behind a stale cache. Force the next read to refetch.
        if removed != nil {
            entitlementsSource.invalidateCache()
        }
    }

    // MARK: - Foreground Observer

    private func startForegroundObserver() {
        stopForegroundObserver()
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            onReturnedToForeground()
        }
    }

    private func stopForegroundObserver() {
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
        }
        foregroundObserver = nil
    }

    /// Arms the foreground observer only once the app next enters the background.
    /// Used after a redirect lands while the app is still foregrounded — the
    /// already-scheduled didBecomeActive must not kick off a check, and we can't
    /// rely on URL-vs-didBecomeActive ordering. didEnterBackground is an
    /// unambiguous "user left the app" signal.
    @MainActor
    private func armForegroundObserverAfterBackground() {
        stopPendingBackgroundObserver()
        // If the app is already backgrounded (e.g. user backgrounded while we
        // were awaiting the post-redirect purchase check), didEnterBackground
        // won't fire again until they go foreground first — which is exactly
        // what we want to observe. Skip the indirection and arm the foreground
        // observer directly.
        if UIApplication.shared.applicationState == .background {
            guard !activeCheckoutObservations.isEmpty else { return }
            startForegroundObserver()
            return
        }
        pendingBackgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.stopPendingBackgroundObserver()
            guard !self.activeCheckoutObservations.isEmpty else { return }
            self.startForegroundObserver()
        }
    }

    private func stopPendingBackgroundObserver() {
        if let pendingBackgroundObserver {
            NotificationCenter.default.removeObserver(pendingBackgroundObserver)
        }
        pendingBackgroundObserver = nil
    }

    private func onReturnedToForeground() {
        guard !activeCheckoutObservations.isEmpty else { return }
        guard foregroundObserver != nil else { return }
        // Checkout is still mid-flight behind our own browser, so the app coming back says
        // nothing about it. Left armed deliberately: a wrong read here costs one skipped
        // check rather than every future one.
        guard !isShowingInAppBrowser else { return }
        stopForegroundObserver()
        checkForPurchaseAfterReturn(reason: "Returned to foreground")
    }

    /// Closing it ourselves suppresses the dismissal report, so the flag has to be cleared
    /// alongside.
    ///
    /// The presenter holds one browser for the whole SDK, and a redirect means that checkout
    /// concluded, so the manager handling it closes the browser whether or not it opened it.
    @MainActor
    private func closeInAppBrowser() {
        isShowingInAppBrowser = false
        WebCheckoutPresenter.dismissInAppBrowser()
    }

    /// An in-app browser never backgrounds the app, so its closing is the only signal that
    /// checkout ended.
    ///
    /// Nothing needs checking when the page never rendered, since there was nothing to buy
    /// in, or when the paywall that opened it closed, since checkout ended with it. The
    /// session is dropped rather than left able to claim an entitlement that arrives from
    /// somewhere else later.
    @MainActor
    private func onInAppBrowserDismissed(_ reason: WebCheckoutBrowserDismissal, paywallSession: PaywallSession) {
        isShowingInAppBrowser = false
        switch reason {
        case .neverLoaded, .paywallClosed:
            stopObserving(paywallSession: paywallSession)
        case .closed:
            checkForPurchaseAfterReturn(reason: "In-app browser dismissed")
        }
    }

    /// Both ways a user comes back from checkout: the app returning to the foreground, and
    /// an in-app browser closing.
    private func checkForPurchaseAfterReturn(reason: String) {
        guard !activeCheckoutObservations.isEmpty else { return }

        HeliumLogger.log(.debug, category: .entitlements, "\(reason) — checking for new \(provider.displayName) entitlements...")

        foregroundCheckTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.foregroundCheckTask = nil }

            let purchaseDetected = await checkForNewPurchaseWithRetry()
            if Task.isCancelled { return }

            // Retries exhausted, so watch for the next return. A no-op unless an
            // observation is on the external browser.
            if !purchaseDetected && !activeCheckoutObservations.isEmpty {
                startForegroundObserver()
            }
        }
    }

    /// Runs `checkForNewPurchase` with a retry — entitlements may not be
    /// immediately available after an external purchase. Returns true if a
    /// purchase was detected.
    @MainActor
    private func checkForNewPurchaseWithRetry(fromSuccessRedirect: Bool = false) async -> Bool {
        guard let newestObservation = activeCheckoutObservations.values.max(by: { $0.addedAt < $1.addedAt }) else {
            return false
        }
        let delays = Self.purchaseCheckDelays(
            fromSuccessRedirect: fromSuccessRedirect,
            inAppBrowser: newestObservation.browserStyle != .externalBrowser
        )
        let oldestOpenedAt = activeCheckoutObservations.values.min(by: { $0.addedAt < $1.addedAt })?.addedAt

        for (i, delay) in delays.enumerated() {
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            if Task.isCancelled { return false }
            guard !activeCheckoutObservations.isEmpty else { return false }

            let purchaseDetected = await checkForNewPurchase(
                fromSuccessRedirect: fromSuccessRedirect,
                retryAttempt: i + 1
            )
            if Task.isCancelled { return false }
            HeliumLogger.log(.debug, category: .entitlements, "Detected new \(provider.displayName) purchase? \(purchaseDetected) (attempt #\(i + 1))")
            if purchaseDetected { return true }
        }
        HeliumObservabilityManager.shared.track(
            WebCheckoutPurchaseCheckExhausted(
                provider: provider.providerSlug,
                retries: delays.count,
                msSinceOpen: oldestOpenedAt.map { msSince($0) },
                fromSuccessRedirect: fromSuccessRedirect,
                browserStyle: newestObservation.browserStyle.rawValue
            ),
            scope: newestObservation.paywallSession.observabilityScope
        )
        return false
    }

    /// Nanoseconds to wait before each check. The entitlement lands only once the processor's
    /// webhook reaches the server, so the wait is for that.
    ///
    /// A success redirect is evidence the user paid, which earns it more checks. An in-app
    /// browser hands the redirect over the instant the page navigates, so its first check
    /// waits a beat that the switch back from an external browser already provides.
    static func purchaseCheckDelays(fromSuccessRedirect: Bool, inAppBrowser: Bool) -> [UInt64] {
        guard fromSuccessRedirect else { return [0, 2_000_000_000] }
        return [inAppBrowser ? 750_000_000 : 0, 2_000_000_000, 2_000_000_000, 3_000_000_000]
    }

    /// Refreshes entitlements once and scans active observations (newest-first).
    /// A newly-entitled offered product always fires `PurchaseSucceededEvent`.
    /// An already-entitled offered product fires `PurchaseRestoredEvent` only
    /// when `fromSuccessRedirect` is true (success-redirect path —
    /// positive evidence a checkout completed). On a generic foreground
    /// return, the restored path is suppressed to avoid spurious events when
    /// the user opens checkout for one product while already owning another
    /// offered on the same paywall. In either case, observations are cleared
    /// and paywalls hidden. Succeeded wins over Restored across all sessions.
    @MainActor
    func checkForNewPurchase(fromSuccessRedirect: Bool = false, retryAttempt: Int = 1) async -> Bool {
        await entitlementsSource.refreshEntitlements()
        let currentEntitledIds = await entitlementsSource.purchasedHeliumProductIds()
        HeliumLogger.log(.debug, category: .entitlements, "\(provider.displayName) checkForNewPurchase", metadata: [
            "observations": "\(activeCheckoutObservations.count)",
            "currentEntitledIds": "\(currentEntitledIds)"
        ])

        let observationsSnapshot = activeCheckoutObservations
            .sorted { $0.value.addedAt > $1.value.addedAt }

        var restoredCandidate: (productId: String, observation: CheckoutObservation, paywall: (name: String, isSecondTry: Bool))?

        for (sessionId, observation) in observationsSnapshot {
            let primaryProducts = observation.paywallSession.paywallInfoWithBackups.flatMap({ provider.getOfferedProducts($0, fromSuccessRedirect) }) ?? []
            let second = observation.secondTry
            let ownSecond = provider.kind == .paddle ? (second?.productsOfferedPaddle ?? []) : (second?.productsOfferedStripe ?? [])
            let offeredProducts = primaryProducts + ownSecond
            func paywallForProduct(_ productId: String) -> (name: String, isSecondTry: Bool) {
                let isWebSecondTry = ownSecond.contains(productId) && !primaryProducts.contains(productId)
                return ((isWebSecondTry ? second?.paywallTemplateName : nil) ?? observation.paywallSession.paywallInfoWithBackups?.paywallTemplateName ?? "",
                        isWebSecondTry || observation.paywallSession.isSecondTry)
            }
            guard !offeredProducts.isEmpty else { continue }
            let newlyEntitledIds = currentEntitledIds.subtracting(observation.entitledProductIdsBeforeCheckout)
            HeliumLogger.log(.debug, category: .entitlements, "\(provider.displayName) checkForNewPurchase session", metadata: [
                "sessionId": sessionId,
                "offered": "\(offeredProducts)",
                "newlyEntitled": "\(newlyEntitledIds)"
            ])

            // If multiple sessions offer the same product, attribute to the most
            // recently added session (likely the one the user just interacted with).
            // In practice, second-try paywalls offer different products.
            if let purchasedProductId = newlyEntitledIds.first(where: { offeredProducts.contains($0) }) {
                let paywall = paywallForProduct(purchasedProductId)
                let event = PurchaseSucceededEvent(
                    productId: purchasedProductId,
                    triggerName: observation.paywallSession.trigger,
                    paywallName: paywall.name,
                    storeKitTransactionId: nil,
                    storeKitOriginalTransactionId: nil,
                    paymentProcessor: provider.kind,
                    secondTry: paywall.isSecondTry
                )
                HeliumPaywallDelegateWrapper.shared.fireEvent(
                    event,
                    paywallSession: observation.paywallSession,
                    sendToAnalytics: false
                )
                HeliumObservabilityManager.shared.track(
                    WebCheckoutPurchaseDetected(
                        provider: provider.providerSlug,
                        productId: purchasedProductId,
                        source: fromSuccessRedirect ? .successRedirect : .foregroundObserver,
                        retryAttempt: retryAttempt,
                        msSinceOpen: msSince(observation.addedAt),
                        wasRestore: false,
                        browserStyle: observation.browserStyle.rawValue
                    ),
                    scope: observation.paywallSession.observabilityScope
                )
                activeCheckoutObservations.removeAll()
                HeliumPaywallPresenter.shared.hideAllUpsells()
                InlinePaywallDismissRegistry.dismissAll()
                return true
            }

            // Record newest session with an already-entitled offered product as a
            // restored candidate. Only fires if no session produces a Succeeded match
            // and the caller has positive evidence of checkout completion.
            if fromSuccessRedirect,
               restoredCandidate == nil,
               let entitledProductId = currentEntitledIds.first(where: { offeredProducts.contains($0) }) {
                restoredCandidate = (entitledProductId, observation, paywallForProduct(entitledProductId))
            }
        }

        if let restored = restoredCandidate {
            let event = PurchaseRestoredEvent(
                productId: restored.productId,
                triggerName: restored.observation.paywallSession.trigger,
                paywallName: restored.paywall.name,
                restoreOrigin: .detectedPostWebCheckout,
                paymentProcessor: provider.kind,
                secondTry: restored.paywall.isSecondTry
            )
            HeliumPaywallDelegateWrapper.shared.fireEvent(
                event,
                paywallSession: restored.observation.paywallSession,
                sendToAnalytics: false
            )
            HeliumObservabilityManager.shared.track(
                WebCheckoutPurchaseDetected(
                    provider: provider.providerSlug,
                    productId: restored.productId,
                    source: fromSuccessRedirect ? .successRedirect : .foregroundObserver,
                    retryAttempt: retryAttempt,
                    msSinceOpen: msSince(restored.observation.addedAt),
                    wasRestore: true,
                    browserStyle: restored.observation.browserStyle.rawValue
                ),
                scope: restored.observation.paywallSession.observabilityScope
            )
            activeCheckoutObservations.removeAll()
            HeliumPaywallPresenter.shared.hideAllUpsells()
            InlinePaywallDismissRegistry.dismissAll()
            return true
        }

        return false
    }

    /// Called when the host app forwards a Helium-tagged success/cancel redirect URL.
    /// Success: run `checkForNewPurchaseWithRetry` to handle both the newly-entitled
    /// and already-entitled cases, then re-arm the foreground observer for the next
    /// app return. Cancel: no-op on entitlements — the browser tab may still be open,
    /// so observations are kept and the foreground observer is re-armed so a later
    /// purchase still gets picked up on the next app return.
    @MainActor
    func handleExternalReturn(redirectKind: HeliumCheckoutRedirectType) async {
        // A redirect means the checkout on screen concluded, so its browser closes even when
        // nothing is watching it. On success it also uncovers the paywall the processing
        // overlay shows on.
        closeInAppBrowser()

        guard let newest = activeCheckoutObservations.values.max(by: { $0.addedAt < $1.addedAt }) else {
            return
        }

        HeliumObservabilityManager.shared.track(
            WebCheckoutRedirectReceived(
                provider: provider.providerSlug,
                redirectKind: redirectKind.rawValue,
                msSinceOpen: msSince(newest.addedAt),
                observationCount: activeCheckoutObservations.count,
                browserStyle: newest.browserStyle.rawValue
            ),
            scope: newest.paywallSession.observabilityScope
        )

        // Redirect is authoritative — suppress the foreground-observer safety net
        // while we run explicit logic for this redirect.
        foregroundCheckTask?.cancel()
        foregroundCheckTask = nil
        stopForegroundObserver()

        switch redirectKind {
        case .success:
            HeliumLogger.log(.debug, category: .entitlements, "\(provider.displayName) success redirect handled — checking for new purchase")
            NotificationCenter.default.post(name: .heliumWebCheckoutProcessingChanged, object: nil, userInfo: ["visible": true])
            // Cap the spinner — a slow network call could leave app in unusable state.
            let overlayTimeoutTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                if Task.isCancelled { return }
                NotificationCenter.default.post(name: .heliumWebCheckoutProcessingChanged, object: nil, userInfo: ["visible": false])
            }
            defer {
                overlayTimeoutTask.cancel()
                NotificationCenter.default.post(name: .heliumWebCheckoutProcessingChanged, object: nil, userInfo: ["visible": false])
            }
            _ = await checkForNewPurchaseWithRetry(fromSuccessRedirect: true)
            if !activeCheckoutObservations.isEmpty {
                armForegroundObserverAfterBackground()
            }
        case .cancel, .paymentFailure:
            HeliumLogger.log(.debug, category: .entitlements, "\(provider.displayName) \(redirectKind.rawValue) redirect handled — external browser observations kept in case user resumes checkout")
            // Only an external browser leaves a tab the user can go back and finish in. An
            // in-app checkout is over once its browser closes, and an observation kept past
            // that would let an entitlement arriving from anywhere else land as a purchase
            // on this abandoned session.
            //
            // The SFSafariViewController styles are the imperfect case: their toolbar can
            // hand the page off to the user's own browser, and that tab outlives the
            // cancel. Dropping the observation means a purchase finished there reports
            // nothing until the next entitlement read, which is preferred over every
            // cancelled session staying able to claim an unrelated purchase.
            let abandoned = activeCheckoutObservations.values
                .filter { $0.browserStyle != .externalBrowser }
                .map(\.paywallSession)
            for paywallSession in abandoned {
                stopObserving(paywallSession: paywallSession)
            }
            if !activeCheckoutObservations.isEmpty {
                armForegroundObserverAfterBackground()
            }
        }
    }

    // Used by Stripe one-tap Apple Pay flow (so must be public)
    public func handleNewPurchase(productId: String, priceId: String?, subscriptionExpiresAt: Date?) {
        entitlementsSource.didCompletePurchase(productId: productId, priceId: priceId, subscriptionExpiresAt: subscriptionExpiresAt)
    }

    // MARK: - API Calls

    /// Syncs customer metadata with the current user identity.
    func syncCustomerMetadataForCurrentUser() async throws -> String? {
        guard HeliumIdentityManager.shared.getCustomUserId() != nil else { return nil }
        guard provider.getCustomerId() != nil else {
            await entitlementsSource.refreshEntitlements()
            return nil
        }
        return try await updateCustomerMetadata().subscriptionsSyncStatus
    }

    func updateCustomerMetadata() async throws -> UpdateCustomerMetadataResponse {
        var body = try HeliumPaymentAPIClient.shared.baseRequestBody(provider: provider)
        let sentUserId = body["userId"] as? String
        body["metadata"] = [
            "userId": sentUserId ?? "",
            "rcUserId": body["rcUserId"] as? String ?? "",
            "heliumPersistentId": body["heliumPersistentId"] as? String ?? "",
            "appTransactionId": body["appTransactionId"] as? String ?? ""
        ]

        let response: UpdateCustomerMetadataResponse = try await HeliumPaymentAPIClient.shared.post(provider.updateCustomerMetadataPath, body: body)
        if let customerId = response.customerId,
           HeliumIdentityManager.shared.getResolvedUserId() == sentUserId,
           provider.getCustomerId() == nil {
            provider.setCustomerId(customerId)
        }
        return response
    }

    /// Creates a Customer Portal session and returns the portal URL.
    func createPortalSession(returnUrl: String? = nil) async throws -> URL {
        var body = try HeliumPaymentAPIClient.shared.baseRequestBody(provider: provider)
        if let returnUrl {
            body["returnUrl"] = returnUrl
        }

        let response: PortalSessionResponse = try await HeliumPaymentAPIClient.shared.post(provider.createPortalSessionPath, body: body)
        guard let portalUrl = response.portalUrl, let url = URL(string: portalUrl) else {
            throw HeliumPaymentAPIError.serverError(statusCode: 200, message: "No portal URL returned from the server.")
        }
        return url
    }
}

// MARK: - Base64URL

extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }
}
