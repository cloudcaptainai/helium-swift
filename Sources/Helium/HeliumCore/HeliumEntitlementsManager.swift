//
//  HeliumEntitlementsManager.swift
//  helium-swift
//
//  Created by Kyle Gorlick on 9/24/25.
//

import StoreKit

final class StoreKitEntitlementsSnapshot: @unchecked Sendable {
    private let lock = NSLock()
    private var productIds: Set<String> = []
    private var subscriptionProductIds: Set<String> = []

    func update(productIds: Set<String>, subscriptionProductIds: Set<String>) {
        lock.withLock {
            self.productIds = productIds
            self.subscriptionProductIds = subscriptionProductIds
        }
    }

    func cachedProductIds() -> Set<String> {
        lock.withLock { productIds }
    }

    func cachedSubscriptionProductIds() -> Set<String> {
        lock.withLock { subscriptionProductIds }
    }
}

actor HeliumEntitlementsManager {
    
    static let shared = HeliumEntitlementsManager()
    
    nonisolated let storeKitSnapshot = StoreKitEntitlementsSnapshot()
    nonisolated let paddleEntitlementsSource = PaddleEntitlementsSource()
    nonisolated let stripeEntitlementsSource = StripeEntitlementsSource()

    nonisolated var enabledWebEntitlementsSources: [HeliumPaymentEntitlementsSource] {
        let processors = Helium.config.webCheckoutProcessors
        var sources: [HeliumPaymentEntitlementsSource] = []
        if processors.contains(.paddle) {
            sources.append(paddleEntitlementsSource)
        }
        if processors.contains(.stripe) {
            sources.append(stripeEntitlementsSource)
        }
        return sources
    }

    private nonisolated func refreshEnabledWebEntitlementsIfMissing() async {
        for source in enabledWebEntitlementsSources {
            guard Helium.config.webCheckoutEnabled, Helium.shared.isInitialized() else { return }
            await source.configureAndRefreshIfMissing()
        }
    }

    nonisolated func clearWebEntitlements() {
        paddleEntitlementsSource.clearEntitlements()
        stripeEntitlementsSource.clearEntitlements()
    }

    private var labeledThirdPartySources: [(label: EntitledProductSource, source: ThirdPartyEntitlementsSource)] {
        var sources: [(EntitledProductSource, ThirdPartyEntitlementsSource)] = []
        if let thirdParty = Helium.config.thirdPartyEntitlementsSource {
            sources.append((.thirdParty, thirdParty))
        }
        if paddleEntitlementsSource.isConfigured {
            sources.append((.paddle, paddleEntitlementsSource))
        }
        if stripeEntitlementsSource.isConfigured {
            sources.append((.stripe, stripeEntitlementsSource))
        }
        return sources
    }

    private var allThirdPartySources: [ThirdPartyEntitlementsSource] {
        labeledThirdPartySources.map { $0.source }
    }

    private func allThirdPartyEntitledProductIds() async -> Set<String> {
        var result = Set<String>()
        for source in allThirdPartySources {
            result.formUnion(await source.purchasedHeliumProductIds())
        }
        return result
    }
    
    /// How long until the cache should be considered stale, in seconds.
    private var cacheResetInterval: TimeInterval {
        let isProduction = AppReceiptsHelper.shared.environment == .production
        let numMinutes: TimeInterval = isProduction ? 30 : 3
        return 60 * numMinutes
    }
    
    /// Debounce interval for transaction updates in seconds
    private let debounceInterval: TimeInterval = 1
    
    private struct SubscriptionStatusCache {
        let status: Product.SubscriptionInfo.Status
        let syncTime: Date
    }
    
    // MARK: - Cache Structure
    private struct EntitlementsCache {
        var transactions: [Transaction] = []
        var subscriptionStatuses: [String: SubscriptionStatusCache] = [:] // productID is key

        var lastTransactionsLoadedTime: Date?

        /// Entitlements from persisted data, used before real transactions are loaded
        var persistedEntitlements: [PersistedEntitlement] = []

        /// Cached entitlement status per trigger, persisted for use before paywalls load.
        /// Only holds strict-mode results (considerAssociatedSubscriptions == false).
        var entitledForTrigger: [String: Bool] = [:]

        func needsTransactionsSync(resetInterval: TimeInterval) -> Bool {
            guard let lastSyncTime = lastTransactionsLoadedTime else { return true }
            return Date().timeIntervalSince(lastSyncTime) > resetInterval
        }
    }
    
    // MARK: - Persistence Constants

    private let entitlementsFileName = "helium_entitlements.json"
    private var cache = EntitlementsCache() {
        didSet {
            let persisted = cache.persistedEntitlements.filter { $0.appearsValid() }
            if cache.lastTransactionsLoadedTime == nil, !persisted.isEmpty {
                storeKitSnapshot.update(
                    productIds: Set(persisted.map(\.productID)),
                    subscriptionProductIds: Set(persisted.filter(\.isAutoRenewable).map(\.productID))
                )
            } else {
                storeKitSnapshot.update(
                    productIds: Set(cache.transactions.map(\.productID)),
                    subscriptionProductIds: Set(cache.transactions.filter { $0.productType == .autoRenewable }.map(\.productID))
                )
            }
        }
    }
    private var updateListenerTask: Task<Void, Never>?
    private var debounceTask: Task<Void, Never>?
    private var configDownloadObserver: NSObjectProtocol?
    
    // MARK: - Persistence
    
    /// File URL for entitlements storage.
    private nonisolated var entitlementsFileURL: URL? {
        heliumAppSupportDirectory?.appendingPathComponent(entitlementsFileName)
    }
    
    /// Loads persisted entitlements from file storage
    private func loadPersistedEntitlements() {
        guard let fileURL = entitlementsFileURL,
              let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(PersistedEntitlementsData.self, from: data) else {
            return
        }
        applyPersistedData(decoded)
    }

    /// Applies persisted data to the cache
    private func applyPersistedData(_ data: PersistedEntitlementsData) {
        // Filter to only valid, non-consumable entitlements
        cache.persistedEntitlements = data.entitlements.filter { $0.appearsValid() && !$0.isConsumable }
        cache.entitledForTrigger = data.entitledForTrigger
        HeliumLogger.log(.debug, category: .entitlements, "Loaded \(cache.persistedEntitlements.count) persisted entitlements, \(cache.entitledForTrigger.count) trigger entitlements")
    }

    /// Persists current entitlements to file storage
    private func saveEntitlements() {
        guard let fileURL = entitlementsFileURL else { return }

        // Filter out consumables - they don't represent ongoing entitlements
        let entitlements = cache.transactions
            .filter { $0.productType != .consumable }
            .map { PersistedEntitlement(from: $0) }
        let data = PersistedEntitlementsData(
            entitlements: entitlements,
            entitledForTrigger: cache.entitledForTrigger
        )

        guard let encoded = try? JSONEncoder().encode(data) else {
            HeliumLogger.log(.warn, category: .entitlements, "Failed to encode entitlements for persistence")
            return
        }

        do {
            let directory = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try encoded.write(to: fileURL, options: .atomic)
            HeliumLogger.log(.debug, category: .entitlements, "Persisted \(entitlements.count) entitlements")
        } catch {
            HeliumLogger.log(.warn, category: .entitlements, "Failed to persist entitlements to file", metadata: ["error": error.localizedDescription])
        }
    }

    deinit {
        updateListenerTask?.cancel()
        debounceTask?.cancel()
        if let observer = configDownloadObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }
    
    // MARK: - Transaction Update Listener
    
    private func startTransactionListener() {
        updateListenerTask = Task {
            for await _ in Transaction.updates {
                // Cancel any existing debounce task
                debounceTask?.cancel()
                
                // Create new debounced refresh task
                debounceTask = Task {
                    try? await Task.sleep(nanoseconds: UInt64(debounceInterval * 1_000_000_000))
                    
                    if !Task.isCancelled {
                        cache.lastTransactionsLoadedTime = nil
                        await loadEntitlementsIfNeeded()
                    }
                }
            }
        }
    }
    
    private var isConfigured = false
    /// Configures the entitlements manager by starting the transaction listener
    /// and loading entitlements during initialization.
    func configure() async {
        guard !isConfigured else {
            Task { await refreshEnabledWebEntitlementsIfMissing() }
            return
        }
        isConfigured = true
        // Load persisted entitlements first for immediate availability
        loadPersistedEntitlements()
        startTransactionListener()
        await loadEntitlementsIfNeeded()

        let processors = Helium.config.webCheckoutProcessors
        let enabledSources = enabledWebEntitlementsSources
        for source in enabledSources {
            source.configure(refresh: false)
        }
        if !enabledSources.isEmpty {
            Task { await refreshEnabledWebEntitlementsIfMissing() }
        }
        if !processors.contains(.paddle), HeliumIdentityManager.shared.getPaddleCustomerId() != nil {
            paddleEntitlementsSource.configure()
        }
        if !processors.contains(.stripe), HeliumIdentityManager.shared.getStripeCustomerId() != nil {
            stripeEntitlementsSource.configure()
        }

        // Refresh trigger entitlement cache now or when config finishes downloading
        if Helium.shared.paywallsLoaded() {
            await refreshEntitledForTriggerCache()
        } else {
            setupConfigDownloadObserver()
        }
    }
    
    private func loadEntitlementsIfNeeded() async {
        // Check if cache is still valid
        if !cache.needsTransactionsSync(resetInterval: cacheResetInterval) {
            return
        }

        var transactions: [Transaction] = []
        for await result in Transaction.currentEntitlements {
            if case .verified(let transaction) = result {
                // Skip consumables - they don't represent ongoing entitlements
                if transaction.productType == .consumable {
                    continue
                }
                if transaction.productType == .nonRenewable {
                    let nonRenewingExpired = transaction.expirationDate != nil && transaction.expirationDate! < Date()
                    if nonRenewingExpired {
                        continue
                    }
                }
                transactions.append(transaction)
            }
        }

        // If StoreKit returned transactions, use them and update persistence
        if !transactions.isEmpty {
            cache.transactions = transactions
            cache.lastTransactionsLoadedTime = Date()
            cache.subscriptionStatuses.removeAll()
            cache.persistedEntitlements.removeAll()
            saveEntitlements()
            return
        }

        // StoreKit returned empty - check if we should trust this result
        // If persisted entitlements have all expired, trust the empty result
        let hasValidPersistedEntitlements = cache.persistedEntitlements.contains { $0.appearsValid() }

        if hasValidPersistedEntitlements {
            // We have non-expired persisted entitlements but StoreKit returned empty
            // This could be a StoreKit sync issue (offline, not ready, etc.)
            // Keep persisted data and don't mark as loaded so we retry next time
            HeliumLogger.log(.warn, category: .entitlements,
                "StoreKit returned no transactions but valid persisted entitlements exist - keeping persisted data")
        } else {
            // All persisted entitlements are expired or none exist - trust empty result
            cache.transactions = []
            cache.lastTransactionsLoadedTime = Date()
            cache.subscriptionStatuses.removeAll()
            cache.persistedEntitlements.removeAll()
            saveEntitlements()
        }
    }
    
    private func getCachedEntitlements() async -> [Transaction] {
        await loadEntitlementsIfNeeded()
        return cache.transactions
    }
    
    // MARK: - Public Methods
    
    func hasEntitlementForPaywall(
        trigger: String,
        considerAssociatedSubscriptions: Bool
    ) async -> Bool? {
        // If paywalls haven't loaded yet, use persisted trigger entitlement if available (which cached should reflect)
        if !Helium.shared.paywallsLoaded() {
            let cachedResult = cache.entitledForTrigger[trigger]
            if !considerAssociatedSubscriptions {
                return cachedResult
            } else {
                if cachedResult == true {
                    return true
                }
                // We do not know for sure since we cannot look at associated subscriptions, so return nil
                return nil
            }
        }

        let paywallInfo = HeliumFetchedConfigManager.shared.getPaywallInfoForTrigger(trigger) ?? HeliumFallbackViewManager.shared.getFallbackInfo(trigger: trigger)

        let productIds = paywallInfo?.productIdsIncludingWebProductIds ?? []

        var result: Bool

        // Just see if any of the paywall products are purchased/active
        if !considerAssociatedSubscriptions {
            result = await purchasedProductIds().contains { productIds.contains($0) }
        } else {
            // Check products and associated subscription groups
            let thirdPartyIds = await allThirdPartyEntitledProductIds()
            result = false
            for productId in productIds {
                if await hasActiveEntitlementFor(productId: productId, thirdPartyIds: thirdPartyIds) {
                    result = true
                    break
                }
            }
        }

        // Only cache the strict (false) mode result.
        if !considerAssociatedSubscriptions, cache.entitledForTrigger[trigger] != result {
            cache.entitledForTrigger[trigger] = result
            saveEntitlements()
        }

        return result
    }
    
    func entitledProductDetails(trigger: String) async -> (matching: [EntitledProductDetail], other: [EntitledProductDetail]) {
        let all = await allEntitledProductDetails()
        guard Helium.shared.paywallsLoaded() else { return ([], all) }
        let paywallInfo = HeliumFetchedConfigManager.shared.getPaywallInfoForTrigger(trigger)
            ?? HeliumFallbackViewManager.shared.getFallbackInfo(trigger: trigger)
        let productKeys = paywallInfo?.productIdsIncludingWebProductIds ?? []
        guard !productKeys.isEmpty else { return ([], all) }

        let matching = all.filter { productKeys.contains($0.heliumProductKey) }
        let other = all.filter { !matching.contains($0) }
        return (matching, other)
    }

    func allEntitledProductDetails() async -> [EntitledProductDetail] {
        var entitledProducts: [EntitledProductDetail] = []

        if cache.lastTransactionsLoadedTime == nil {
            for persisted in cache.persistedEntitlements where persisted.appearsValid() {
                entitledProducts.append(EntitledProductDetail(
                    heliumProductKey: persisted.productID,
                    source: .appStore,
                    expirationDate: persisted.expirationDate
                ))
            }
        }
        if entitledProducts.isEmpty {
            let entitlements = await getCachedEntitlements()
            for transaction in entitlements {
                entitledProducts.append(EntitledProductDetail(
                    heliumProductKey: transaction.productID,
                    source: .appStore,
                    expirationDate: transaction.expirationDate
                ))
            }
        }

        for (label, source) in labeledThirdPartySources {
            let entitledIds = await source.purchasedHeliumProductIds()
            for productKey in entitledIds
            where !entitledProducts.contains(where: { $0.heliumProductKey == productKey }) {
                entitledProducts.append(EntitledProductDetail(
                    heliumProductKey: productKey,
                    source: label,
                    expirationDate: nil
                ))
            }
        }

        return entitledProducts
    }

    func hasAnyActiveSubscription(includeNonRenewing: Bool) async -> Bool {
        for source in allThirdPartySources {
            if await source.hasAnyActiveSubscription() {
                return true
            }
        }
        
        // If transactions haven't loaded yet, use persisted data immediately for faster response
        if cache.lastTransactionsLoadedTime == nil {
            for persisted in cache.persistedEntitlements where persisted.appearsValid() {
                if persisted.isAutoRenewable {
                    return true
                } else if includeNonRenewing && persisted.isNonRenewable {
                    return true
                }
            }
        }

        let entitlements = await getCachedEntitlements()

        for transaction in entitlements {
            if transaction.productType == .autoRenewable {
                return true
            } else if includeNonRenewing && transaction.productType == .nonRenewable {
                return true
            }
        }
        return false
    }
    
    func restoreStoreKitPurchases() async -> Bool {
        cache.lastTransactionsLoadedTime = nil
        await loadEntitlementsIfNeeded()

        if cache.transactions.isEmpty {
            // Avoid the App Store sign-in prompt for users already entitled through another source.
            if await allThirdPartyEntitledProductIds().isEmpty {
                do {
                    try await AppStore.sync()
                } catch {
                    HeliumLogger.log(.warn, category: .entitlements, "StoreKit restore sync failed", metadata: ["error": error.localizedDescription])
                }

                cache.lastTransactionsLoadedTime = nil
                await loadEntitlementsIfNeeded()
            }
        }

        if Helium.shared.paywallsLoaded() {
            await refreshEntitledForTriggerCache()
        }

        return !cache.transactions.isEmpty || (cache.lastTransactionsLoadedTime == nil
            && cache.persistedEntitlements.contains { $0.appearsValid() })
    }

    func hasAnyEntitlement() async -> Bool {
        if await !allThirdPartyEntitledProductIds().isEmpty { return true }
        
        // If transactions haven't loaded yet, use persisted data immediately for faster response
        if cache.lastTransactionsLoadedTime == nil {
            if cache.persistedEntitlements.contains(where: { $0.appearsValid() }) {
                return true
            }
        }
        let entitlements = await getCachedEntitlements()
        return !entitlements.isEmpty
    }
    
    func purchasedProductIds() async -> [String] {
        // If transactions haven't loaded yet, use persisted data immediately for faster response
        if cache.lastTransactionsLoadedTime == nil {
            let validPersisted = cache.persistedEntitlements.filter { $0.appearsValid() }
            if !validPersisted.isEmpty {
                return await purchaseProductIdsWithThirdPartyIncluded(Set(validPersisted.map { $0.productID }))
            }
        }
        let entitlements = await getCachedEntitlements()
        return await purchaseProductIdsWithThirdPartyIncluded(Set(entitlements.map { $0.productID }))
    }

    func hasActiveSubscriptionFor(subscriptionGroupID: String) async -> Bool {
        // If transactions haven't loaded yet, use persisted data immediately for faster response
        if cache.lastTransactionsLoadedTime == nil {
            for persisted in cache.persistedEntitlements where persisted.isAutoRenewable && persisted.appearsValid() {
                if persisted.subscriptionGroupID == subscriptionGroupID {
                    return true
                }
            }
        }

        let entitlements = await getCachedEntitlements()

        for transaction in entitlements where transaction.productType == .autoRenewable {
            if transaction.subscriptionGroupID == subscriptionGroupID {
                return true
            }
        }
        return false
    }
    
    func subscriptionStatusFor(subscriptionGroupID: String) async -> Product.SubscriptionInfo.Status? {
        let entitlements = await getCachedEntitlements()
        
        for transaction in entitlements where transaction.productType == .autoRenewable {
            if transaction.subscriptionGroupID == subscriptionGroupID {
                // Get status from cache or load it
                let status = await getSubscriptionStatus(for: transaction.productID)
                return status
            }
        }
        return nil
    }
    
    func hasActiveEntitlementFor(productId: String, thirdPartyIds: Set<String>? = nil) async -> Bool {
        let ids: Set<String>
        if let thirdPartyIds {
            ids = thirdPartyIds
        } else {
            ids = await allThirdPartyEntitledProductIds()
        }
        if Self.thirdPartyIdsContain(productId: productId, in: ids) {
            return true
        }

        // If transactions haven't loaded yet, use persisted data immediately for faster response
        if cache.lastTransactionsLoadedTime == nil {
            if cache.persistedEntitlements.contains(where: { $0.productID == productId && $0.appearsValid() }) {
                return true
            }
        }
        let entitlements = await getCachedEntitlements()
        for transaction in entitlements {
            if transaction.productID == productId {
                return true
            }
        }
        return await hasActiveSubscriptionFor(productId: productId)
    }

    /// Checks if user has personally purchased this exact product (excludes family sharing).
    /// Note: This checks the exact productId only, not subscription group membership.
    /// Note: StoreKit-only — does not consult third-party payment sources (Stripe, Paddle).
    /// For web-checkout entitlement checks, use the provider's `entitlementsSource` directly.
    func hasPersonallyPurchased(productId: String) async -> Bool {
        // If transactions haven't loaded yet, use persisted data immediately for faster response
        if cache.lastTransactionsLoadedTime == nil {
            if cache.persistedEntitlements.contains(where: { $0.productID == productId && $0.appearsValid() && $0.isPersonalPurchase }) {
                return true
            }
        }
        let entitlements = await getCachedEntitlements()
        for transaction in entitlements {
            if transaction.productID == productId && transaction.ownershipType == .purchased {
                return true
            }
        }
        return false
    }
    
    // Note that this should return true if user has purchased product OR a different subscription within same subscription group as supplied product.
    func hasActiveSubscriptionFor(productId: String) async -> Bool {
        for source in allThirdPartySources {
            let subs = await source.activeSubscriptions()
            if Self.thirdPartyIdsContain(productId: productId, in: subs) { return true }
        }

        let entitlements = await getCachedEntitlements()
        for transaction in entitlements {
            if transaction.productID == productId
                && (transaction.productType == .autoRenewable || transaction.productType == .nonRenewable) {
                return true
            }
        }

        let status = await subscriptionStatusFor(productId: productId)
        return isSubscriptionStateActive(status?.state)
    }
    
    func subscriptionStatusFor(productId: String) async -> Product.SubscriptionInfo.Status? {
        return await getSubscriptionStatus(for: productId)
    }
    
    func activeSubscriptions() async -> [String: Product.SubscriptionInfo] {
        let entitlements = await getCachedEntitlements()
        var subscriptions: [String: Product.SubscriptionInfo] = [:]
        
        for transaction in entitlements {
            if transaction.productType == .autoRenewable,
               let product = try? await ProductsCache.shared.getProduct(id: transaction.productID),
               let subscription = product.subscription {
                subscriptions[transaction.productID] = subscription
            }
        }
        
        return subscriptions
    }
    
    /// Marks caches stale so the next access refetches.
    func invalidateCache() async {
        cache.lastTransactionsLoadedTime = nil
        cache.subscriptionStatuses.removeAll()
        for source in allThirdPartySources {
            source.invalidateCache()
        }
    }
    
    func updateAfterPurchase(productID: String, transaction: Transaction?) async {
        // Skip consumables - they don't represent ongoing entitlements
        if transaction?.productType == .consumable {
            return
        }
        
        var storeKitNotInSyncYet: Bool = false
        if !cache.transactions.contains(where: { $0.productID == productID }) {
            cache.lastTransactionsLoadedTime = nil
            await loadEntitlementsIfNeeded()
            if !cache.transactions.contains(where: { $0.productID == productID }) {
                storeKitNotInSyncYet = true
                if let transaction {
                    // StoreKit is lagging — append the just-purchased transaction so
                    // the trigger cache refresh below sees the correct purchased set.
                    cache.transactions.append(transaction)
                    saveEntitlements()
                }
            }
        }

        // Check if paywalls downloaded before updating per-trigger entitlements.
        // If non-fallback, paywalls should be downloaded. If fallback, paywalls
        // may or may not be downloaded.
        if Helium.shared.paywallsLoaded() {
            await refreshEntitledForTriggerCache(justPurchasedProductId: storeKitNotInSyncYet ? productID : nil)
        }
        
        // Mark subscription status stale for this product
        cache.subscriptionStatuses[productID] = nil

        if storeKitNotInSyncYet {
            // Force a fresh StoreKit sync on next external access; by then StoreKit
            // should have caught up. The transaction listener should also cause a refresh.
            cache.lastTransactionsLoadedTime = nil
        }
    }

    /// Sets up a one-time observer for config download completion
    private func setupConfigDownloadObserver() {
        // Remove any existing observer first
        if let existingObserver = configDownloadObserver {
            NotificationCenter.default.removeObserver(existingObserver)
            configDownloadObserver = nil
        }

        configDownloadObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name("HeliumConfigDownloadComplete"),
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task {
                await self.removeConfigDownloadObserver()
                await self.refreshEntitledForTriggerCache()
            }
        }
    }

    /// Removes the config download observer
    private func removeConfigDownloadObserver() {
        if let observer = configDownloadObserver {
            NotificationCenter.default.removeObserver(observer)
            configDownloadObserver = nil
        }
    }

    /// Refreshes the entitledForTrigger cache for all known triggers.
    private func refreshEntitledForTriggerCache(justPurchasedProductId: String? = nil) async {
        let triggers = HeliumFetchedConfigManager.shared.getFetchedTriggerNames()
        var purchasedIds = Set(await purchasedProductIds())
        if let justPurchasedProductId {
            purchasedIds.insert(justPurchasedProductId)
        }
        var anyChanged = false
        for trigger in triggers {
            guard let paywallInfo = HeliumFetchedConfigManager.shared.getPaywallInfoForTrigger(trigger) else {
                continue
            }
            let productIds = paywallInfo.productIdsIncludingWebProductIds
            let result = productIds.contains { purchasedIds.contains($0) }
            if cache.entitledForTrigger[trigger] != result {
                cache.entitledForTrigger[trigger] = result
                anyChanged = true
            }
        }
        if anyChanged {
            saveEntitlements()
        }
    }
    
    private func purchaseProductIdsWithThirdPartyIncluded(_ ids: Set<String>) async -> [String] {
        var result = ids
        for source in allThirdPartySources {
            let thirdPartyIds = await source.purchasedHeliumProductIds()
            result.formUnion(thirdPartyIds)
        }
        return Array(result)
    }

    // MARK: - Private Helper Methods

    /// Third-party IDs (e.g. Stripe) use helium format ("prod_id:price_id"), but callers could in theory
    /// just pass a product ID. Prefix match so both "prod_123" and "prod_123:price_456" work.
    static func thirdPartyIdsContain(productId: String, in ids: Set<String>) -> Bool {
        let prefix = String(productId.prefix(while: { $0 != ":" }))
        return ids.contains(where: { String($0.prefix(while: { $0 != ":" })) == prefix })
    }

    /// Lazily loads and caches (auto-renewable) subscription status for a product
    private func getSubscriptionStatus(for productId: String) async -> Product.SubscriptionInfo.Status? {
        // Check cache first
        if let cachedStatus = cache.subscriptionStatuses[productId] {
            if Date().timeIntervalSince(cachedStatus.syncTime) < cacheResetInterval {
                return cachedStatus.status
            }
        }
        
        // Load and cache
        guard let product = try? await ProductsCache.shared.getProduct(id: productId) else {
            return nil
        }
        
        guard let statusList = try? await product.subscription?.status else {
            return nil
        }
        var latestStatus: Product.SubscriptionInfo.Status?
        for statusOption in statusList {
            if isSubscriptionStateActive(statusOption.state) {
                if latestStatus == nil {
                    latestStatus = statusOption
                } else {
                    // Compare expiration dates and set latestStatus to the later expiration date
                    let currentExpiration: Date?
                    let newExpiration: Date?

                    // Extract expiration dates from verified renewal info
                    if case .verified(let currentRenewalInfo) = latestStatus?.renewalInfo {
                        currentExpiration = currentRenewalInfo.renewalDate
                    } else {
                        currentExpiration = nil
                    }

                    if case .verified(let newRenewalInfo) = statusOption.renewalInfo {
                        newExpiration = newRenewalInfo.renewalDate
                    } else {
                        newExpiration = nil
                    }

                    // If new status has no expiration or expires later, use it
                    if let newExp = newExpiration {
                        if let currentExp = currentExpiration {
                            // Both have expiration dates, keep the later one
                            if newExp > currentExp {
                                latestStatus = statusOption
                            }
                        } else {
                            // Current has no expiration but new does, keep current (lifetime)
                        }
                    } else {
                        // New has no expiration, prefer it
                        latestStatus = statusOption
                    }
                }
            }
        }
        
        guard let status = latestStatus else {
            return nil
        }
        // Cache the status
        cache.subscriptionStatuses[productId] = SubscriptionStatusCache(status: status, syncTime: Date())
        return status
    }
    
    /// Checks if a subscription state is considered active
    private func isSubscriptionStateActive(_ state: Product.SubscriptionInfo.RenewalState?) -> Bool {
        guard let state = state else { return false }
        // including inBillingRetryPeriod as true but note that Transaction.currentEntitlements does not seem to include inBillingRetryPeriod
        switch state {
        case .subscribed, .inBillingRetryPeriod, .inGracePeriod:
            return true
        case .expired, .revoked:
            return false
        default:
            return false
        }
    }
}
