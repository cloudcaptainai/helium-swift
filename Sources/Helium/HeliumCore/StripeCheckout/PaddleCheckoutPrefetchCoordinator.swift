import Foundation

struct PaddlePrefetchAwaitTimeout: LocalizedError {
    let priceId: String
    let timeout: TimeInterval

    var errorDescription: String? {
        return "Paddle prefetch await timed out after \(timeout)s for priceId \(priceId)"
    }
}

struct PaddleCaliforniaBlocked: LocalizedError {
    let postalCode: String

    var errorDescription: String? {
        return "Paddle prefetch blocked for California IP (postal \(postalCode))"
    }
}

struct PaddleNonUSBuyerBlocked: LocalizedError {
    let countryCode: String?

    var errorDescription: String? {
        let country = countryCode.map { " (detected country \($0))" } ?? " (country unavailable)"
        return "Paddle prefetch blocked for unsupported buyer country\(country)"
    }
}

enum PaddlePrefetchOutcome {
    case ready(
        bandit: PaddleCreateTransactionForPaywallResponse,
        paddle: PaddleTransactionCheckoutResult
    )
    case alreadyEntitled(code: String, message: String, existingSubscriptionId: String?)
    case failed(error: Error)
    case notStarted
}

enum PaddlePrefetchSurface: Hashable, Sendable {
    case primary
    case secondTry
}

@MainActor
final class PaddleCheckoutPrefetchCoordinator {

    static let shared = PaddleCheckoutPrefetchCoordinator()

    private let banditClient: HeliumPaymentAPIClient
    private let bffClient: PaddleBFFClient

    private var cache: [CacheKey: Task<PaddlePrefetchOutcome, Never>] = [:]
    private var completed: [CacheKey: PaddlePrefetchOutcome] = [:]
    private var generations: [CacheKey: UUID] = [:]

    private struct CacheKey: Hashable, Sendable {
        let sessionId: String
        let priceId: String
        let surface: PaddlePrefetchSurface
    }

    init(
        banditClient: HeliumPaymentAPIClient = .shared,
        bffClient: PaddleBFFClient = PaddleBFFClient()
    ) {
        self.banditClient = banditClient
        self.bffClient = bffClient
    }

    // MARK: - Paywall lifecycle hooks

    func startPrefetchIfReady(paywallSession: PaywallSession) {
        guard ActivePaywallSessions.isOpen(sessionId: paywallSession.sessionId),
              let traits = ActivePaywallSessions.traits(sessionId: paywallSession.sessionId),
              let info = paywallSession.paywallInfoWithBackups,
              let webProducts = info.webProductsOfferedPaddle, !webProducts.isEmpty else { return }
        prefetch(paywallSession: paywallSession, compositeKeys: webProducts, paywallTraits: traits)
        if let secondTry = info.webSecondTryConfig, secondTry.productsOfferedStripe.isEmpty, !secondTry.productsOfferedPaddle.isEmpty {
            prefetch(paywallSession: paywallSession, compositeKeys: secondTry.productsOfferedPaddle, surface: .secondTry, paywallTraits: traits)
        }
    }

    func prefetch(paywallSession: PaywallSession, compositeKeys: [String], surface: PaddlePrefetchSurface = .primary, paywallTraits: HeliumUserTraits? = nil) {
        guard let clientToken = HeliumFetchedConfigManager.shared.paddleClientToken,
              !clientToken.isEmpty else {
            return
        }
        let priceIds = Self.extractPriceIds(from: compositeKeys)
        guard !priceIds.isEmpty else { return }

        // Map each offered price to its creator-configured discount id and
        // forward it with the prefetch. The backend decides whether to apply
        // it, so we forward whenever a discount is configured.
        let discountIdByPriceId = Self.discountIdByPriceId(
            from: compositeKeys,
            priceMap: HeliumFetchedConfigManager.shared.getPaddleProductsPriceMap() ?? [:]
        )

        prefetch(
            paywallSession: paywallSession,
            priceIds: priceIds,
            discountIdByPriceId: discountIdByPriceId,
            paddleClientToken: clientToken,
            iosBundleId: Bundle.main.bundleIdentifier,
            surface: surface,
            paywallTraits: paywallTraits
        )
    }

    // MARK: - Primitives

    /// Re-calling for the same `(sessionId, priceId)` is a no-op unless the
    /// previous attempt completed with a retryable failure.
    func prefetch(
        paywallSession: PaywallSession,
        priceIds: [String],
        discountIdByPriceId: [String: String] = [:],
        paddleClientToken: String,
        iosBundleId: String?,
        surface: PaddlePrefetchSurface = .primary,
        paywallTraits: HeliumUserTraits? = nil
    ) {
        let sessionId = paywallSession.sessionId
        let scope = paywallSession.observabilityScope
        let paywallUUID = surface == .secondTry
            ? paywallSession.paywallInfoWithBackups?.webSecondTryConfig?.paywallUUID
            : paywallSession.paywallInfoWithBackups?.paywallUUID
        let triggerName = paywallSession.trigger
        let isPreviewRun = HeliumFetchedConfigManager.isPreviewTrigger(paywallSession.trigger)
        let isSimulatedPreviewRun = isPreviewRun &&
            HeliumPreviewConfigurationStore.shared.configuration.purchaseMode == .simulated
        let traits = paywallTraits ?? ActivePaywallSessions.traits(sessionId: sessionId)
        let traitsData = traits.flatMap { try? JSONEncoder().encode($0) }
        var startedPriceIds: [String] = []
        for priceId in priceIds {
            let key = CacheKey(sessionId: sessionId, priceId: priceId, surface: surface)
            if cache[key] != nil {
                if case .failed(let error) = completed[key], Self.isRetryableFailure(error) {
                    cache.removeValue(forKey: key)
                    completed.removeValue(forKey: key)
                } else {
                    continue
                }
            }

            let bandit = banditClient
            let bff = bffClient
            let discountId = discountIdByPriceId[priceId]
            let generation = UUID()
            generations[key] = generation

            let task = Task.detached(priority: .userInitiated) { [weak self] in
                let outcome = await Self.runPrefetchChain(
                    priceId: priceId,
                    discountId: discountId,
                    paywallUUID: paywallUUID,
                    triggerName: triggerName,
                    customPaywallTraitsJSON: traitsData,
                    paddleClientToken: paddleClientToken,
                    iosBundleId: iosBundleId,
                    isPreviewRun: isPreviewRun,
                    isSimulatedPreviewRun: isSimulatedPreviewRun,
                    banditClient: bandit,
                    bffClient: bff,
                    scope: scope,
                    isSecondTry: surface == .secondTry
                )
                await MainActor.run {
                    guard let self, self.generations[key] == generation else { return }
                    self.completed[key] = outcome
                }
                return outcome
            }
            cache[key] = task
            startedPriceIds.append(priceId)
        }
        if !startedPriceIds.isEmpty {
            HeliumObservabilityManager.shared.track(
                PaddlePrefetchStarted(priceIds: startedPriceIds, isSecondTry: surface == .secondTry),
                scope: scope
            )
        }
    }

    func retryFailedPrefetches(
        paywallSession: PaywallSession,
        compositeKeys: [String],
        surface: PaddlePrefetchSurface = .primary,
        paywallTraits: HeliumUserTraits? = nil
    ) {
        let retryableKeys = compositeKeys.filter { compositeKey in
            guard let priceId = Self.extractPriceId(from: compositeKey) else { return false }
            let key = CacheKey(sessionId: paywallSession.sessionId, priceId: priceId, surface: surface)
            if case .failed(let error) = completed[key] {
                return Self.isRetryableFailure(error)
            }
            return false
        }
        guard !retryableKeys.isEmpty else { return }
        prefetch(
            paywallSession: paywallSession,
            compositeKeys: retryableKeys,
            surface: surface,
            paywallTraits: paywallTraits
        )
    }

    nonisolated static func isRetryableFailure(_ error: Error) -> Bool {
        if error is PaddleCaliforniaBlocked || error is PaddleNonUSBuyerBlocked {
            return false
        }
        if let apiError = error as? HeliumPaymentAPIError {
            switch apiError {
            case .serverError(let statusCode, _):
                return !(400...499).contains(statusCode)
            case .invalidEndpoint, .notInitialized:
                return false
            case .checkoutSessionNotCompleted:
                return true
            }
        }
        if let bffError = error as? PaddleBFFError {
            switch bffError {
            case .requestFailed(let statusCode, _):
                return !(400...499).contains(statusCode)
            }
        }
        return true
    }

    static let defaultAwaitTimeoutSeconds: TimeInterval = 3.0

    /// Returns `.notStarted` if no prefetch was scheduled; `.failed` with
    /// `PaddlePrefetchAwaitTimeout` on timeout.
    func awaitOutcome(
        sessionId: String,
        priceId: String,
        timeout: TimeInterval = PaddleCheckoutPrefetchCoordinator.defaultAwaitTimeoutSeconds,
        surface: PaddlePrefetchSurface = .primary
    ) async -> PaddlePrefetchOutcome {
        let key = CacheKey(sessionId: sessionId, priceId: priceId, surface: surface)
        guard let task = cache[key] else {
            return .notStarted
        }

        let timeoutNanos = UInt64(timeout * 1_000_000_000)

        // Continuation, not withTaskGroup: the group waits for ALL children
        // before returning, and `await task.value` ignores cancellation.
        return await withCheckedContinuation { (continuation: CheckedContinuation<PaddlePrefetchOutcome, Never>) in
            let resumeGuard = ResumeGuard()

            Task.detached(priority: .userInitiated) {
                let outcome = await task.value
                if resumeGuard.tryResume() {
                    continuation.resume(returning: outcome)
                }
            }

            Task.detached(priority: .userInitiated) {
                try? await Task.sleep(nanoseconds: timeoutNanos)
                if resumeGuard.tryResume() {
                    continuation.resume(returning: .failed(
                        error: PaddlePrefetchAwaitTimeout(priceId: priceId, timeout: timeout)
                    ))
                }
            }
        }
    }

    func collectPrefetchOutcomes(
        sessionId: String,
        priceIds: [String]
    ) async -> [String: PaddlePrefetchOutcome] {
        guard !priceIds.isEmpty else { return [:] }
        return await withTaskGroup(of: (String, PaddlePrefetchOutcome).self) { group in
            for priceId in priceIds {
                group.addTask { @MainActor in
                    let outcome = await self.awaitOutcome(
                        sessionId: sessionId, priceId: priceId
                    )
                    return (priceId, outcome)
                }
            }
            var result: [String: PaddlePrefetchOutcome] = [:]
            for await (priceId, outcome) in group {
                result[priceId] = outcome
            }
            return result
        }
    }

    func cancelForSession(sessionId: String) {
        for key in Array(cache.keys) where key.sessionId == sessionId {
            if let task = cache.removeValue(forKey: key) {
                task.cancel()
            }
        }
        completed = completed.filter { $0.key.sessionId != sessionId }
        generations = generations.filter { $0.key.sessionId != sessionId }
    }

    func completedOutcomes(sessionId: String, priceIds: [String]) -> [String: PaddlePrefetchOutcome] {
        var result: [String: PaddlePrefetchOutcome] = [:]
        for priceId in priceIds {
            result[priceId] = completed[CacheKey(sessionId: sessionId, priceId: priceId, surface: .secondTry)] ?? .notStarted
        }
        return result
    }

    func cancelAll() {
        completed.removeAll()
        generations.removeAll()
        for (_, task) in cache {
            task.cancel()
        }
        cache.removeAll()
    }

    /// Like `cancelAll`, but waits for each Task to finish. Use as a hard
    /// barrier before mutating shared state in-flight Tasks could touch.
    func cancelAllAndAwait() async {
        let tasks = Array(cache.values)
        cache.removeAll()
        completed.removeAll()
        generations.removeAll()
        for task in tasks {
            task.cancel()
        }
        for task in tasks {
            _ = await task.value
        }
    }

    // MARK: - ctx encoding

    /// Returns nil when no outcome is `.ready` so callers can omit the
    /// field entirely.
    nonisolated static func encodeBootstrapsToCtx(
        outcomesByPriceId: [String: PaddlePrefetchOutcome]
    ) -> [String: Any]? {
        return encodeFilteredOutcomes(outcomesByPriceId: outcomesByPriceId) { outcome in
            guard case let .ready(bandit, paddle) = outcome else { return nil }
            return encodeReadyBootstrap(bandit: bandit, paddle: paddle)
        }
    }

    /// Returns nil when no outcome is `.alreadyEntitled` so callers can
    /// omit the field entirely.
    nonisolated static func encodeAlreadyEntitledToCtx(
        outcomesByPriceId: [String: PaddlePrefetchOutcome]
    ) -> [String: Any]? {
        return encodeFilteredOutcomes(outcomesByPriceId: outcomesByPriceId) { outcome in
            guard case let .alreadyEntitled(code, message, existingSubscriptionId) = outcome else { return nil }
            var entry: [String: Any] = ["code": code, "message": message]
            if let subId = existingSubscriptionId, !subId.isEmpty {
                entry["existingSubscriptionId"] = subId
            }
            return entry
        }
    }

    private nonisolated static func encodeFilteredOutcomes(
        outcomesByPriceId: [String: PaddlePrefetchOutcome],
        transform: (PaddlePrefetchOutcome) -> [String: Any]?
    ) -> [String: Any]? {
        var result: [String: Any] = [:]
        for (priceId, outcome) in outcomesByPriceId {
            if let entry = transform(outcome) {
                result[priceId] = entry
            }
        }
        return result.isEmpty ? nil : result
    }

    private nonisolated static func encodeReadyBootstrap(
        bandit: PaddleCreateTransactionForPaywallResponse,
        paddle: PaddleTransactionCheckoutResult
    ) -> [String: Any] {
        var banditDict: [String: Any] = [
            "transactionId": bandit.transactionId,
            "isKnownCustomer": bandit.isKnownCustomer,
            "requestId": bandit.requestId,
        ]
        if let customerId = bandit.paddleCustomerId, !customerId.isEmpty {
            banditDict["paddleCustomerId"] = customerId
        }
        if let transactionData = bandit.banditTransactionData,
           let banditTransactionData = (try? JSONSerialization.jsonObject(with: transactionData)) as? [String: Any] {
            banditDict["banditTransactionData"] = banditTransactionData
        }

        let trimmedPaddleResponse = trimPaddleCheckoutResponse(rawBody: paddle.rawBody)

        return [
            "banditResponse": banditDict,
            "paddleCheckoutResponse": trimmedPaddleResponse,
            "sandbox": paddle.sandbox,
        ]
    }

    /// Allow-list trim of the Paddle BFF response. On parse failure
    /// returns `{ "data": [:] }` rather than throwing.
    private nonisolated static func trimPaddleCheckoutResponse(rawBody: Data) -> [String: Any] {
        guard let parsed = (try? JSONSerialization.jsonObject(with: rawBody)) as? [String: Any],
              let rawData = parsed["data"] as? [String: Any] else {
            return ["data": [String: Any]()]
        }
        return ["data": trimPaddleCheckoutData(rawData)]
    }

    private nonisolated static func trimPaddleCheckoutData(_ raw: [String: Any]) -> [String: Any] {
        var trimmed: [String: Any] = [:]

        for key in [
            "id", "transaction_id", "status", "currency_code",
            "ip_geo_country_code", "ip_geo_postal_code",
            // Paddle's California affirmative-consent signal, passed through so
            // the checkout can prompt for consent when it's required.
            "consent_required",
            "created_at",
        ] {
            if let value = raw[key] { trimmed[key] = value }
        }

        if let customer = raw["customer"] as? [String: Any] {
            var c: [String: Any] = [:]
            if let id = customer["id"] { c["id"] = id }
            if let email = customer["email"] { c["email"] = email }
            if !c.isEmpty { trimmed["customer"] = c }
        }

        if let seller = raw["seller"] as? [String: Any], let name = seller["name"] {
            trimmed["seller"] = ["name": name]
        }

        if let rawItems = raw["items"] as? [[String: Any]] {
            trimmed["items"] = rawItems.map(trimPaddleItem)
        }

        for key in ["recurring_totals", "totals"] {
            if let dict = raw[key] as? [String: Any] {
                var trimmedTotals: [String: Any] = [:]
                if let total = dict["total"] { trimmedTotals["total"] = total }
                if let subtotal = dict["subtotal"] { trimmedTotals["subtotal"] = subtotal }
                if !trimmedTotals.isEmpty { trimmed[key] = trimmedTotals }
            }
        }

        if let discount = raw["discount"] {
            trimmed["discount"] = discount
        }

        if let payments = raw["payments"] as? [String: Any],
           let methods = payments["methods_available"] as? [[String: Any]] {
            let applePayMethods = methods.compactMap(trimApplePayMethod)
            if !applePayMethods.isEmpty {
                trimmed["payments"] = ["methods_available": applePayMethods]
            }
        }

        return trimmed
    }

    private nonisolated static func trimPaddleItem(_ item: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        if let billing = item["billing_cycle"] { out["billing_cycle"] = billing }
        if let trial = item["trial_period"] { out["trial_period"] = trial }
        if let taxRate = item["tax_rate"] { out["tax_rate"] = taxRate }
        if let price = item["price"] as? [String: Any], let unit = price["unit_price"] {
            out["price"] = ["unit_price": unit]
        }
        return out
    }

    private nonisolated static func trimApplePayMethod(_ method: [String: Any]) -> [String: Any]? {
        guard let type = method["type"] as? String, type == "PI_APPLE_PAY" else { return nil }
        var out: [String: Any] = ["type": type]
        if let stripeOpts = method["stripe_options"] as? [String: Any] {
            var trimmedStripe: [String: Any] = [:]
            for key in ["api_key", "country_code"] {
                if let v = stripeOpts[key] { trimmedStripe[key] = v }
            }
            if !trimmedStripe.isEmpty { out["stripe_options"] = trimmedStripe }
        }
        return out
    }

    // MARK: - Tapped-product short-circuit decision

    /// Returns `(code, message)` only when the *tapped* priceId is
    /// alreadyEntitled with a restorable code. Other priceIds being
    /// entitled, or non-restorable codes, return nil.
    nonisolated static func tappedShortCircuit(
        in outcomes: [String: PaddlePrefetchOutcome],
        tappedPriceId: String
    ) -> (code: String, message: String)? {
        if case let .alreadyEntitled(code, message, _) = outcomes[tappedPriceId] ?? .notStarted,
           PaddleErrorCodes.isRestorable(code) {
            return (code, message)
        }
        return nil
    }

    /// Returns the tapped price's restorable outcome only when it and every offered price have one.
    nonisolated static func allOfferedShortCircuit(
        in outcomes: [String: PaddlePrefetchOutcome],
        offeredProductKeys: [String],
        tappedProductKey: String
    ) -> (code: String, message: String)? {
        func restorable(_ key: String) -> (code: String, message: String)? {
            extractPriceId(from: key).flatMap { tappedShortCircuit(in: outcomes, tappedPriceId: $0) }
        }
        let requiredKeys = offeredProductKeys + [tappedProductKey]
        guard requiredKeys.allSatisfy({ restorable($0) != nil }) else { return nil }
        return restorable(tappedProductKey)
    }

    nonisolated static func californiaBlockedPostalCode(
        in outcomes: [String: PaddlePrefetchOutcome]
    ) -> String? {
        for outcome in outcomes.values {
            if case let .failed(error) = outcome, let ca = error as? PaddleCaliforniaBlocked {
                return ca.postalCode
            }
        }
        return nil
    }

    nonisolated static func nonUSBuyerBlockedError(
        in outcomes: [String: PaddlePrefetchOutcome]
    ) -> PaddleNonUSBuyerBlocked? {
        for outcome in outcomes.values {
            if case let .failed(error) = outcome, let blocked = error as? PaddleNonUSBuyerBlocked {
                return blocked
            }
        }
        return nil
    }

    // MARK: - Composite key helpers

    /// "pro_xxx:pri_yyy" → "pri_yyy". Returns nil for malformed input.
    nonisolated static func extractPriceId(from compositeKey: String) -> String? {
        let parts = compositeKey.split(
            separator: ":",
            omittingEmptySubsequences: false
        ).map(String.init)
        guard parts.count == 2,
              !parts[0].isEmpty,
              !parts[1].isEmpty,
              parts[1].hasPrefix("pri_") else {
            return nil
        }
        return parts[1]
    }

    nonisolated static func extractPriceIds(from composites: [String]) -> [String] {
        return composites.compactMap(extractPriceId)
    }

    /// Builds a `priceId → discountId` map by looking up each composite key
    /// ("pro_xxx:pri_yyy") in the Paddle products price map and reading its
    /// `defaultDiscountId`. Keys with no configured discount are omitted.
    ///
    /// The price map is keyed by the same "pro:pri" composite the on-launch
    /// `paddleProducts` object uses, so we look up by composite first and
    /// otherwise use the bare priceId for resilience to key-shape drift.
    /// Pure: no SDK / network. Returns priceId-keyed so callers can index by
    /// the bare priceId they already iterate.
    nonisolated static func discountIdByPriceId(
        from composites: [String],
        priceMap: [String: ServerProductPrice] = [:]
    ) -> [String: String] {
        guard !priceMap.isEmpty else { return [:] }
        var result: [String: String] = [:]
        for composite in composites {
            guard let priceId = extractPriceId(from: composite) else { continue }
            let entry = priceMap[composite] ?? priceMap[priceId]
            if let discountId = entry?.defaultDiscountId, !discountId.isEmpty {
                result[priceId] = discountId
            }
        }
        return result
    }

    // MARK: - Internal chain runner

    /// `nonisolated` is load-bearing: without it, this static method
    /// inherits MainActor isolation and `Task.detached` hops back to
    /// the main actor, defeating off-actor URLSession dispatch.
    private nonisolated static func runPrefetchChain(
        priceId: String,
        discountId: String?,
        paywallUUID: String?,
        triggerName: String,
        customPaywallTraitsJSON: Data?,
        paddleClientToken: String,
        iosBundleId: String?,
        isPreviewRun: Bool,
        isSimulatedPreviewRun: Bool,
        banditClient: HeliumPaymentAPIClient,
        bffClient: PaddleBFFClient,
        scope: PaywallObservabilityScope,
        isSecondTry: Bool
    ) async -> PaddlePrefetchOutcome {
        let chainStart = Date()
        let banditStart = Date()
        let banditResponse: PaddleCreateTransactionForPaywallResponse
        do {
            banditResponse = try await banditClient.createPaddleTransactionForPaywall(
                priceId: priceId,
                discountId: discountId,
                paywallUUID: paywallUUID,
                triggerName: triggerName,
                customPaywallTraitsJSON: customPaywallTraitsJSON
            )
            if let customerId = banditResponse.paddleCustomerId, !customerId.isEmpty {
                PaymentProviderConfig.paddle.setCustomerId(customerId)
            }
            
            trackBanditCompletion(priceId: priceId, discountId: discountId, scope: scope, startedAt: banditStart, chainStartedAt: chainStart, result: .success, isSecondTry: isSecondTry)
        } catch let PaddlePrefetchError.alreadyEntitled(code, message, existingSubscriptionId) {
            trackBanditCompletion(priceId: priceId, discountId: discountId, scope: scope, startedAt: banditStart, chainStartedAt: chainStart, result: .alreadyEntitled(code: code, message: message), isSecondTry: isSecondTry)
            return .alreadyEntitled(code: code, message: message, existingSubscriptionId: existingSubscriptionId)
        } catch {
            trackBanditCompletion(priceId: priceId, discountId: discountId, scope: scope, startedAt: banditStart, chainStartedAt: chainStart, result: .failed(error), isSecondTry: isSecondTry)
            return .failed(error: error)
        }

        let bffStart = Date()
        // Read once so the block branch and the emitted flag state can't disagree.
        let caModalEnabled = HeliumFetchedConfigManager.shared.isFeatureEnabled(.caConsentModalEnabled)
        let supportedCountries = Self.normalizedSupportedCountries(
            HeliumFetchedConfigManager.shared.fetchedConfig?.paddleSupportedCountries
        )
        do {
            let paddleResult = try await bffClient.createTransactionCheckout(
                transactionId: banditResponse.transactionId,
                paddleClientToken: paddleClientToken,
                iosBundleId: iosBundleId
            )
            let isSandboxCheckout = paddleResult.sandbox
            if !isSimulatedPreviewRun, !isSandboxCheckout, !Self.isEligibleBuyer(in: paddleResult.rawBody, supportedCountries: supportedCountries) {
                trackBffCompletion(priceId: priceId, transactionId: banditResponse.transactionId, scope: scope, startedAt: bffStart, chainStartedAt: chainStart, result: .nonUSBlocked(rawBody: paddleResult.rawBody), caConsentModalEnabled: caModalEnabled, isSecondTry: isSecondTry)
                return .failed(error: PaddleNonUSBuyerBlocked(countryCode: Self.ipGeoCountryCode(in: paddleResult.rawBody)))
            }
            // While the consent modal is disabled, block California buyers by ip_geo
            // ZIP before checkout. When the flag is on, they proceed to the modal.
            // Previews and sandbox checkouts always proceed so testers can exercise the modal and checkout.
            if !caModalEnabled, !isPreviewRun, !isSandboxCheckout,
               let caPostal = Self.californiaPostalCode(in: paddleResult.rawBody) {
                trackBffCompletion(priceId: priceId, transactionId: banditResponse.transactionId, scope: scope, startedAt: bffStart, chainStartedAt: chainStart, result: .caBlocked(rawBody: paddleResult.rawBody), caConsentModalEnabled: caModalEnabled, isSecondTry: isSecondTry)
                return .failed(error: PaddleCaliforniaBlocked(postalCode: caPostal))
            }
            trackBffCompletion(priceId: priceId, transactionId: banditResponse.transactionId, scope: scope, startedAt: bffStart, chainStartedAt: chainStart, result: .success(rawBody: paddleResult.rawBody), caConsentModalEnabled: caModalEnabled, isSecondTry: isSecondTry)
            return .ready(bandit: banditResponse, paddle: paddleResult)
        } catch {
            trackBffCompletion(priceId: priceId, transactionId: banditResponse.transactionId, scope: scope, startedAt: bffStart, chainStartedAt: chainStart, result: .failed(error), caConsentModalEnabled: caModalEnabled, isSecondTry: isSecondTry)
            return .failed(error: error)
        }
    }

    /// Normalizes server-configured ISO 3166-1 alpha-2 country codes eligible for live
    /// Paddle checkout prefetch. Defaults to `["US"]` when absent, empty, or all-invalid.
    nonisolated static func normalizedSupportedCountries(_ raw: [String]?) -> Set<String> {
        guard let raw, !raw.isEmpty else { return ["US"] }
        let normalized = Set(
            raw.compactMap { entry -> String? in
                let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                guard trimmed.count == 2,
                      trimmed.unicodeScalars.allSatisfy({ $0.value >= 65 && $0.value <= 90 }) else {
                    return nil
                }
                return trimmed
            }
        )
        return normalized.isEmpty ? ["US"] : normalized
    }

    nonisolated static func isUSBuyer(in rawBody: Data) -> Bool {
        return ipGeoCountryCode(in: rawBody) == "US"
    }

    nonisolated static func isEligibleBuyerCountry(_ countryCode: String?, supportedCountries: Set<String>) -> Bool {
        guard let countryCode else { return false }
        return supportedCountries.contains(countryCode)
    }

    nonisolated static func isEligibleBuyer(in rawBody: Data, supportedCountries: Set<String>) -> Bool {
        return isEligibleBuyerCountry(ipGeoCountryCode(in: rawBody), supportedCountries: supportedCountries)
    }

    nonisolated static func ipGeoCountryCode(in rawBody: Data) -> String? {
        guard let parsed = (try? JSONSerialization.jsonObject(with: rawBody)) as? [String: Any],
              let data = parsed["data"] as? [String: Any] else {
            return nil
        }
        return normalizedCountryCode(in: data)
    }

    nonisolated static func normalizedCountryCode(in data: [String: Any]) -> String? {
        guard let countryCode = data["ip_geo_country_code"] as? String else {
            return nil
        }
        let normalized = countryCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return normalized.isEmpty ? nil : normalized
    }

    /// Returns the postal code when the response's IP-geo is a US California
    /// ZIP (90001–96162, contiguous; HI starts at 96701). Nil otherwise.
    nonisolated static func californiaPostalCode(in rawBody: Data) -> String? {
        guard let parsed = (try? JSONSerialization.jsonObject(with: rawBody)) as? [String: Any],
              let data = parsed["data"] as? [String: Any],
              normalizedCountryCode(in: data) == "US",
              let postal = data["ip_geo_postal_code"] as? String,
              let zip = Int(postal.prefix(5)),
              (90001...96162).contains(zip) else {
            return nil
        }
        return postal
    }
}
