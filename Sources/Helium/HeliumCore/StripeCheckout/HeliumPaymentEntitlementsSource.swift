import Foundation

// MARK: - Cached Snapshot

private struct CachedSnapshot {
    let products: [ProductEntitlement]
    let introOfferEligible: Bool?
    let refreshAfter: Date

    var needsRefresh: Bool { Date() > refreshAfter }

    var activeHeliumProductIds: Set<String> {
        Set(products.filter { $0.isActive }.map { $0.heliumProductId })
    }

    var activeSubscriptionProductIds: Set<String> {
        Set(products.filter { $0.subscriptionExpiresAt != nil && $0.isActive }.map { $0.heliumProductId })
    }
}

// MARK: - HeliumPaymentEntitlementsSource

open class HeliumPaymentEntitlementsSource: ThirdPartyEntitlementsSource, @unchecked Sendable {

    let provider: PaymentProviderConfig

    private let lock = NSLock()
    private var cached: CachedSnapshot?
    private var persisted: [ProductEntitlement]?
    private var persistedProducts: [ProductEntitlement] { persisted ?? [] }
    private var currentFetchTask: Task<Void, Never>?
    private var fetchId: UInt = 0

    private static let cacheTTL: TimeInterval = 60 * 60

    init(provider: PaymentProviderConfig) {
        self.provider = provider
    }

    private var _isConfigured = false
    var isConfigured: Bool { lock.withLock { _isConfigured } }

    func setConfiguredForTesting(_ isConfigured: Bool) {
        lock.withLock { _isConfigured = isConfigured }
    }

    func configure(refresh: Bool = true) {
        guard prepareConfiguration() else { return }
        if refresh {
            Task { await fetchFromServer() }
        }
    }

    func configureAndRefreshIfMissing() async {
        if prepareConfiguration() || !hasEntitlementsSnapshot {
            await fetchFromServer()
        }
    }

    private func prepareConfiguration() -> Bool {
        lock.withLock {
            guard !_isConfigured else { return false }
            _isConfigured = true
            loadPersistedDataLocked()
            return true
        }
    }

    // MARK: - ThirdPartyEntitlementsSource

    open func purchasedHeliumProductIds() async -> Set<String> {
        await refreshIfNeeded()
        return lock.withLock { currentHeliumProductIds }
    }

    open func hasAnyActiveSubscription() async -> Bool {
        await refreshIfNeeded()
        return lock.withLock { !currentSubscriptionHeliumProductIds.isEmpty }
    }

    open func activeSubscriptions() async -> Set<String> {
        await refreshIfNeeded()
        return lock.withLock { currentSubscriptionHeliumProductIds }
    }

    open func refreshEntitlements() async {
        await fetchFromServer(forceNew: true)
    }

    var hasEntitlementsSnapshot: Bool {
        lock.withLock { cached != nil }
    }

    var hasKnownEntitlements: Bool {
        lock.withLock { cached != nil || persisted != nil }
    }

    var hasFreshEntitlementsCache: Bool {
        lock.withLock { cached.map { !$0.needsRefresh } ?? false }
    }

    func cachedHeliumProductIds() -> Set<String> {
        lock.withLock { currentHeliumProductIds }
    }

    func cachedSubscriptionHeliumProductIds() -> Set<String> {
        lock.withLock { currentSubscriptionHeliumProductIds }
    }

    func cachedIntroOfferEligible() -> Bool? {
        lock.withLock { cached?.introOfferEligible }
    }

    func refreshEntitlementsJoiningInFlightFetch() async {
        await fetchFromServer()
    }

    /// Latest server-reported intro-offer eligibility for this customer, or nil
    /// if unknown (no fetch yet, or server omitted the field on partial failure).
    open func introOfferEligible() async -> Bool? {
        await refreshIfNeeded()
        return lock.withLock { cached?.introOfferEligible }
    }

    open func didCompletePurchase(productId: String, priceId: String?, subscriptionExpiresAt: Date?) {
        guard !productId.isEmpty else { return }

        let newEntitlement = ProductEntitlement(
            productId: productId,
            priceId: priceId,
            subscriptionStartedAt: nil,
            subscriptionExpiresAt: subscriptionExpiresAt
        )
        lock.withLock {
            currentFetchTask?.cancel()
            currentFetchTask = nil
            var products = cached?.products ?? persistedProducts
            products.removeAll { $0.productId == productId }
            products.append(newEntitlement)
            cached = CachedSnapshot(
                products: products,
                // NOTE - this introOfferEligible flag is determined by ANY purchase, so can simply set false here
                introOfferEligible: false,
                refreshAfter: Date().addingTimeInterval(Self.cacheTTL)
            )
            persisted = products
            persistDataLocked()
        }
    }

    /// Marks the cache stale so the next read triggers a refresh. Keeps current
    /// data visible in the meantime.
    public func invalidateCache() {
        lock.withLock {
            guard let current = cached else { return }
            cached = CachedSnapshot(
                products: current.products,
                introOfferEligible: current.introOfferEligible,
                refreshAfter: .distantPast
            )
        }
    }

    open func clearEntitlements() {
        lock.withLock {
            currentFetchTask?.cancel()
            currentFetchTask = nil
            cached = nil
            persisted = nil
            if let fileURL = persistenceFileURL {
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
    }

    /// All currently held entitlements for the given product id, ignoring price. Web checkout
    /// entitlements are product-level (a product can be owned under any of its prices), so callers
    /// match on the product rather than the full `product:price` composite. Reads existing state
    /// without triggering a fetch.
    func entitlements(forProductId productId: String) -> [ProductEntitlement] {
        lock.withLock {
            let products = cached?.products ?? persistedProducts
            return products.filter { $0.productId == productId }
        }
    }

    private var currentHeliumProductIds: Set<String> {
        if let cached {
            return cached.activeHeliumProductIds
        }
        return Set(persistedProducts.filter { $0.isActive }.map { $0.heliumProductId })
    }

    private var currentSubscriptionHeliumProductIds: Set<String> {
        if let cached {
            return cached.activeSubscriptionProductIds
        }
        return Set(persistedProducts.filter { $0.subscriptionExpiresAt != nil && $0.isActive }.map { $0.heliumProductId })
    }

    func refreshIfNeeded() async {
        let needsRefresh: Bool = lock.withLock {
            guard let cached else { return true }
            return cached.needsRefresh
        }
        if needsRefresh {
            await fetchFromServer()
        }
    }

    private func fetchFromServer(forceNew: Bool = false) async {
        let (task, myId): (Task<Void, Never>, UInt) = lock.withLock {
            if !forceNew, let existing = currentFetchTask {
                return (existing, fetchId)
            }
            currentFetchTask?.cancel()
            fetchId += 1
            let id = fetchId
            let t = Task { [self] in await performFetch() }
            currentFetchTask = t
            return (t, id)
        }
        await task.value
        lock.withLock {
            if fetchId == myId {
                currentFetchTask = nil
            }
        }
    }

    private func performFetch() async {
        do {
            let body = try HeliumPaymentAPIClient.shared.baseRequestBody(provider: provider)
            guard let resolvedUserIdAtRequestStart = body["userId"] as? String else { return }
            let response: PaymentEntitlementResponse = try await HeliumPaymentAPIClient.shared.post(provider.checkEntitlementPath, body: body)

            let activeSubscriptions = response.subscriptions.filter { $0.isActive }

            let productEntitlements: [ProductEntitlement] = activeSubscriptions.map { sub in
                let expiresAt = parseISODate(sub.currentPeriodEnd ?? sub.trialEnd ?? sub.trialEndsAt)
                let startedAt = parseISODate(sub.startedAt ?? sub.createdAt)
                return ProductEntitlement(productId: sub.productId, priceId: sub.priceId, subscriptionStartedAt: startedAt, subscriptionExpiresAt: expiresAt)
            }

            lock.withLock {
                guard !Task.isCancelled,
                      HeliumIdentityManager.shared.getResolvedUserId() == resolvedUserIdAtRequestStart else { return }
                if let customerId = response.customerId, !customerId.isEmpty {
                    provider.setCustomerId(customerId)
                }
                cached = CachedSnapshot(
                    products: productEntitlements,
                    introOfferEligible: response.introOfferEligibility?.introOfferEligible,
                    refreshAfter: Date().addingTimeInterval(Self.cacheTTL)
                )
                persisted = productEntitlements
                persistDataLocked()
            }
        } catch {
            // Silently fail — cached/persisted data remains available
        }
    }

    // MARK: - Persistence

    private var persistenceFileURL: URL? {
        heliumAppSupportDirectory?.appendingPathComponent(provider.entitlementsPersistenceFileName)
    }

    private func loadPersistedDataLocked() {
        guard let fileURL = persistenceFileURL,
              let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(PersistedPaymentEntitlements.self, from: data) else {
            return
        }
        let active = decoded.products.filter { $0.isActive }
        // Saved subscriptions that have all expired may have renewed since, so wait for a lookup.
        let allSavedExpired = active.isEmpty && !decoded.products.isEmpty
        persisted = allSavedExpired ? nil : active
    }

    private func persistDataLocked() {
        guard let fileURL = persistenceFileURL else { return }
        let snapshot = PersistedPaymentEntitlements(products: persistedProducts)
        guard let encoded = try? JSONEncoder().encode(snapshot) else { return }

        do {
            let directory = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try encoded.write(to: fileURL, options: .atomic)
        } catch {
            // Silently fail
        }
    }
}

// MARK: - Provider-specific implementations

public class StripeEntitlementsSource: HeliumPaymentEntitlementsSource {
    public init() {
        super.init(provider: .stripe)
    }
}

public class PaddleEntitlementsSource: HeliumPaymentEntitlementsSource {
    public init() {
        super.init(provider: .paddle)
    }
}
