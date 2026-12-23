import Foundation
import WebKit
import Network

public enum HeliumFetchedConfigStatus: String, Codable, Equatable {
    case notDownloadedYet
    case inProgress
    case downloadSuccess
    case downloadFailure
}

enum PaywallsDownloadStep {
    case config
    case bundles
    case products
}

struct HeliumFetchError {
    private static let maxServerMessageLength = 60
    private static let maxDescriptionLength = 200
    
    let summary: String
    let lastHttpStatusCode: Int?
    let lastServerMessage: String?
    let failedBundlePath: String?
    
    init(
        summary: String,
        lastHttpStatusCode: Int? = nil,
        lastServerMessage: String? = nil,
        failedBundleUrl: String? = nil
    ) {
        self.summary = summary
        self.lastHttpStatusCode = lastHttpStatusCode
        self.lastServerMessage = lastServerMessage.map { String($0.prefix(Self.maxServerMessageLength)) }
        self.failedBundlePath = failedBundleUrl.flatMap { URL(string: $0)?.path }
    }
    
    var description: String {
        var parts = [summary]
        if let statusCode = lastHttpStatusCode {
            parts.append("HTTP \(statusCode)")
        }
        if let serverMessage = lastServerMessage, !serverMessage.isEmpty {
            parts.append(serverMessage)
        }
        if let path = failedBundlePath {
            parts.append(path)
        }
        let joined = parts.joined(separator: " | ")
        return String(joined.prefix(Self.maxDescriptionLength))
    }
}

enum HeliumFetchResult {
    case success(HeliumFetchedConfig, HeliumFetchMetrics)
    case failure(HeliumFetchError, HeliumFetchMetrics)
}

struct HeliumFetchMetrics {
    var numConfigAttempts: Int = 1
    var numBundleAttempts: Int = 0
    var configSuccess: Bool = true
    var numBundles: Int? = nil
    var numBundlesFromCache: Int? = nil
    var bundleFailCount: Int? = nil
    var configDownloadTimeMS: UInt64?
    var bundleDownloadTimeMS: UInt64?
    var localizedPriceTimeMS: UInt64?
    var localizedPriceSuccess: Bool? = nil
    var uncachedBundleSizeKB: Int? = nil
    var totalTimeMS: UInt64?
}

private struct BundlesRetrieveResult {
    let successMapBundleIdToHtml: [String : String]
    let triggersWithNoBundle: [String]
    let triggersWithSkippedBundleAndReason: [(trigger: String, reason: PaywallUnavailableReason)]
    let numBundles: Int
    let numBundlesFromCache: Int
    let numBundleAttempts: Int
    let failedBundleUrls: [String]
    let lastHttpStatusCode: Int?
    let lastServerMessage: String?
}

private struct BundlesFetchResult {
    let successMapBundleIdToHtml: [String : String]
    let bundleUrlsFailedToFetched: [String]
    let bundleUrlsSkipped: [(url: String, reason: PaywallUnavailableReason)]
    var numBundleAttempts: Int? = nil
    let lastHttpStatusCode: Int?
    let lastServerMessage: String?
}

private struct SingleBundleFetchResult {
    let url: String
    let html: String?
    let isPermanentFailure: Bool
    let failureReason: PaywallUnavailableReason?
    let lastHttpStatusCode: Int?
    let lastServerMessage: String?
}

struct PreviewServerProducts {
    var stripe: [String: ServerProductPrice] = [:]
    var paddle: [String: ServerProductPrice] = [:]
    var paddleClientToken: String?
}

enum BundleFetchError: Error {
    case permanentFailure(PaywallUnavailableReason)
    case httpError(statusCode: Int, serverMessage: String?)
}

struct ConfigFetchError: LocalizedError {
    let statusCode: Int?
    let serverMessage: String?
    let underlyingError: Error?

    var errorDescription: String {
        var parts: [String] = []
        if let statusCode = statusCode {
            parts.append("HTTP \(statusCode)")
        }
        if let serverMessage = serverMessage, !serverMessage.isEmpty {
            parts.append(serverMessage)
        }
        if let underlyingError = underlyingError {
            parts.append(underlyingError.localizedDescription)
        }
        return parts.isEmpty ? "Unknown error" : parts.joined(separator: " - ")
    }

    /// Checks if this error indicates an invalid API key (HTTP 400 with validation error message)
    var isInvalidApiKeyError: Bool {
        guard statusCode == 400,
              let message = serverMessage else {
            return false
        }
        return message.contains("OnLaunchRequest.ApiKey")
    }
}

class NetworkReachability {
    static let shared = NetworkReachability()
    private let monitor = NWPathMonitor()
    private var isOnWiFiValue = false
    
    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            self?.isOnWiFiValue = path.usesInterfaceType(.wifi)
        }
        monitor.start(queue: DispatchQueue.global())
    }
    
    var isOnWiFi: Bool {
        isOnWiFiValue
    }
    
    deinit {
        monitor.cancel()
    }
}

func fetchEndpoint(
    endpoint: String,
    params: [String: Any],
    timeoutInterval: TimeInterval? = nil
) async throws -> (HeliumFetchedConfig?, JSON?) {
    let urlString = endpoint
    guard let url = URL(string: urlString) else {
        throw URLError(.badURL)
    }
    
    let config = URLSessionConfiguration.default
    config.httpMaximumConnectionsPerHost = 5
    let session = URLSession(configuration: config)
    
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("gzip, deflate", forHTTPHeaderField: "Accept-Encoding")
    request.setValue("true", forHTTPHeaderField: "X-Helium-Skip-Bundles")
    
    request.timeoutInterval = timeoutInterval ?? 15
    
    let jsonData = try JSONSerialization.data(withJSONObject: params, options: [])
    request.httpBody = jsonData
    
    let (data, response) = try await session.data(for: request)
    
    guard let httpResponse = response as? HTTPURLResponse else {
        throw ConfigFetchError(statusCode: nil, serverMessage: nil, underlyingError: URLError(.badServerResponse))
    }
    
    guard (200...299).contains(httpResponse.statusCode) else {
        let truncatedData = data.prefix(100)
        let serverMessage = String(data: truncatedData, encoding: .utf8)
        throw ConfigFetchError(statusCode: httpResponse.statusCode, serverMessage: serverMessage, underlyingError: nil)
    }
    
    let decodedResponse = try JSONDecoder().decode(HeliumFetchedConfig.self, from: data)
    
    let json = try? JSON(data: data)
    return (decodedResponse, json)
}

public class HeliumFetchedConfigManager {
    public static let shared = HeliumFetchedConfigManager()
    static func reset() {
        shared._fetchLifecycle.withValue { lifecycle in
            lifecycle.resetCount += 1
            lifecycle.task?.cancel()
            lifecycle.task = nil
            shared._downloadStatus = .notDownloadedYet
            shared.downloadStep = .config
            shared.fetchedConfig = nil
            shared.fetchedConfigJSON = nil
            shared.triggersWithSkippedBundleAndReason = []
            shared.localizedPriceMap = [:]
            shared.previewServerProducts = PreviewServerProducts()
        }
        HeliumControlPanelService.shared.isFallbackPreviewArmed = false
    }

    /// Inject config for testing purposes only. Accessible via @testable import.
    func injectConfigForTesting(_ config: HeliumFetchedConfig, json: JSON? = nil) {
        _fetchLifecycle.withValue { _ in
            self.fetchedConfig = config
            self.fetchedConfigJSON = json
            self._downloadStatus = .downloadSuccess
        }
    }

    struct DiagnosticConfigSnapshot {
        let organizationId: String?
        let fetchedConfigId: String?
        let configStatus: String
        let configGeneratedAt: String?
    }

    /// Captures config fields and download status together under the fetch lifecycle lock so a
    /// concurrent fetch commit or reset cannot mix fields across two states.
    func diagnosticSnapshot() -> DiagnosticConfigSnapshot {
        _fetchLifecycle.withValue { _ in
            let config = self.fetchedConfig
            return DiagnosticConfigSnapshot(
                organizationId: config?.organizationID ?? HeliumFallbackViewManager.shared.getConfig()?.organizationID,
                fetchedConfigId: config?.fetchedConfigID.uuidString,
                configStatus: self._downloadStatus.rawValue,
                configGeneratedAt: config?.generatedAt
            )
        }
    }

    private init() {}
    
    private struct FetchLifecycle {
        var resetCount = 0
        var task: Task<Void, Never>?
    }

    @HeliumAtomic private var fetchLifecycle = FetchLifecycle()
    
    @HeliumAtomic private var _downloadStatus: HeliumFetchedConfigStatus = .notDownloadedYet
    public var downloadStatus: HeliumFetchedConfigStatus { _downloadStatus }
    @HeliumAtomic private(set) var downloadStep: PaywallsDownloadStep = .config
    
    static let MAX_NUM_CONFIG_ATTEMPTS: Int = 6 // roughly 36 seconds of delays in between attempts
    static let MAX_NUM_BUNDLE_ATTEMPTS: Int = 4 // roughly 7 seconds of delays in between attempts
    
    @HeliumAtomic private(set) var fetchedConfig: HeliumFetchedConfig?
    @HeliumAtomic private(set) var fetchedConfigJSON: JSON?
    @HeliumAtomic private(set) var triggersWithSkippedBundleAndReason: [(trigger: String, reason: PaywallUnavailableReason)] = []
    @HeliumAtomic var localizedPriceMap: [String: LocalizedPrice] = [:]
    @HeliumAtomic private var previewServerProducts = PreviewServerProducts()

    func fetchConfig(
        endpoint: String,
        apiKey: String,
        completion: @escaping (HeliumFetchResult) -> Void
    ) {
        let resetCountAtStart: Int? = _fetchLifecycle.withValue { lifecycle in
            guard _downloadStatus != .inProgress else { return nil }
            _downloadStatus = .inProgress
            downloadStep = .config
            return lifecycle.resetCount
        }
        guard let resetCountAtStart else {
            HeliumLogger.log(.debug, category: .config, "Config download already in progress, skipping new request")
            return
        }
        HeliumLogger.log(.debug, category: .config, "Starting download of paywalls")
        let initializeStartTime = DispatchTime.now()
        let task = Task {
            // Pre-fetching
            async let storeCountryCode: Void = AppStoreCountryHelper.shared.fetchStoreCountryCode()
            async let applePay: Void? = withTimeoutAbandoningOperation(
                milliseconds: UInt64(ApplePayHelper.warmUpWaitBudget * 1_000)
            ) {
                await ApplePayHelper.shared.warmUp()
            }
            async let webApplePayReadiness: Void = WebApplePayAvailability.shared.prepareForRequest()
            async let screenInfo: Void = ScreenInfoHelper.shared.warmUpIfNeeded()
            async let externalPurchaseTokensWarmUp: Void? = withTimeoutAbandoningOperation(
                milliseconds: ExternalPurchaseLinkManager.warmUpWaitBudgetMs
            ) {
                await ExternalPurchaseLinkManager.shared.warmUpTokensIfEligible()
            }
            _ = await (storeCountryCode, applePay, webApplePayReadiness, screenInfo, externalPurchaseTokensWarmUp)
            
            let params = Self.buildOnLaunchParams(
                apiKey: apiKey,
                userId: HeliumIdentityManager.shared.getResolvedUserId(),
                userContextPayload: HeliumIdentityManager.shared.getUserContext().buildRequestPayload(),
                existingBundleIds: HeliumAssetManager.shared.getExistingBundleIDs()
            )
            
            let configStartTime = DispatchTime.now()
            await fetchConfigWithRetry(
                endpoint: endpoint,
                params: params,
                maxAttempts: HeliumFetchedConfigManager.MAX_NUM_CONFIG_ATTEMPTS,
                attemptCounter: 1,
                initializeStartTime: initializeStartTime,
                configStartTime: configStartTime,
                lastStatusCode: nil,
                lastServerMessage: nil,
                resetCountAtStart: resetCountAtStart,
                completion: completion
            )
        }
        _fetchLifecycle.withValue { lifecycle in
            if lifecycle.resetCount == resetCountAtStart {
                lifecycle.task = task
            } else {
                task.cancel()
            }
        }
    }

    static func buildOnLaunchParams(
        apiKey: String,
        userId: String,
        userContextPayload: [String: Any],
        existingBundleIds: [String],
        externalPurchaseTokens: ExternalPurchaseTokens? = ExternalPurchaseLinkManager.shared.latestTokens()
    ) -> [String: Any] {
        let params: [String: Any] = [
            "apiKey": apiKey,
            "userId": userId,
            "userContext": userContextPayload,
            "existingBundleIds": existingBundleIds
        ]
        return applyingExternalPurchaseTokens(to: params, externalPurchaseTokens: externalPurchaseTokens)
    }

    static func applyingExternalPurchaseTokens(
        to params: [String: Any],
        externalPurchaseTokens: ExternalPurchaseTokens? = ExternalPurchaseLinkManager.shared.latestTokens()
    ) -> [String: Any] {
        var updated = params
        if let tokenDict = externalPurchaseTokens?.ctxDictionary {
            updated["externalPurchaseTokens"] = tokenDict
        }
        return updated
    }

    @discardableResult
    private func commitUnlessReset(since resetCountAtStart: Int, _ write: () -> Void) -> Bool {
        _fetchLifecycle.withValue { lifecycle in
            guard lifecycle.resetCount == resetCountAtStart else { return false }
            write()
            return true
        }
    }

    private func hasReset(since resetCountAtStart: Int) -> Bool {
        fetchLifecycle.resetCount != resetCountAtStart
    }
    
    private func fetchConfigWithRetry(
        endpoint: String,
        params: [String: Any],
        maxAttempts: Int,
        attemptCounter: Int,
        initializeStartTime: DispatchTime,
        configStartTime: DispatchTime,
        lastStatusCode: Int?,
        lastServerMessage: String?,
        resetCountAtStart: Int,
        completion: @escaping (HeliumFetchResult) -> Void
    ) async {
        guard !Task.isCancelled, !hasReset(since: resetCountAtStart) else { return }
        do {
            // Increase timeout if on last attempt
            let timeoutInterval: TimeInterval? = attemptCounter == maxAttempts ? 30 : nil
            let requestParams = Self.applyingExternalPurchaseTokens(to: params)
            let response = try await fetchEndpoint(endpoint: endpoint, params: requestParams, timeoutInterval: timeoutInterval)
            
            // Ensure we have data
            guard let newConfig = response.0, let newConfigJSON = response.1 else {
                guard !Task.isCancelled else { return }
                if attemptCounter < maxAttempts {
                    let delaySeconds = calculateBackoffDelay(attempt: attemptCounter)
                    HeliumLogger.log(.warn, category: .network, "Config fetch failed (no data), retrying", metadata: [
                        "attempt": String(attemptCounter),
                        "delaySeconds": String(delaySeconds)
                    ])
                    try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
                    await fetchConfigWithRetry(
                        endpoint: endpoint,
                        params: params,
                        maxAttempts: maxAttempts,
                        attemptCounter: attemptCounter + 1,
                        initializeStartTime: initializeStartTime,
                        configStartTime: configStartTime,
                        lastStatusCode: lastStatusCode,
                        lastServerMessage: lastServerMessage,
                        resetCountAtStart: resetCountAtStart,
                        completion: completion
                    )
                } else {
                    HeliumLogger.log(.error, category: .network, "Config fetch reached max retries", metadata: [
                        "maxAttempts": String(maxAttempts)
                    ])
                    let configDownloadTimeMS = dispatchTimeDifferenceInMS(from: configStartTime)
                    let totalTimeMS = dispatchTimeDifferenceInMS(from: initializeStartTime)
                    guard updateDownloadState(.downloadFailure, resetCountAtStart: resetCountAtStart) else { return }
                    completion(.failure(
                        HeliumFetchError(
                            summary: "config_fetch",
                            lastHttpStatusCode: lastStatusCode,
                            lastServerMessage: lastServerMessage
                        ),
                        HeliumFetchMetrics(
                            numConfigAttempts: attemptCounter,
                            numBundleAttempts: 0,
                            configSuccess: false,
                            configDownloadTimeMS: configDownloadTimeMS,
                            totalTimeMS: totalTimeMS
                        )
                    ))
                }
                return
            }
            HeliumLogger.log(.debug, category: .config, "Config data received successfully")
            let configDownloadTimeMS = dispatchTimeDifferenceInMS(from: configStartTime)
            
            // Update the fetched config
            let didStoreConfig = commitUnlessReset(since: resetCountAtStart) {
                self.fetchedConfig = newConfig
                self.fetchedConfigJSON = newConfigJSON
                triggersWithSkippedBundleAndReason = []
            }
            guard didStoreConfig else { return }
            
            if let stripeCustomerId = newConfig.stripeCustomerId {
                applyCustomerIdFromConfig(stripeCustomerId, provider: .stripe)
            }

            if let paddleCustomerId = newConfig.paddleCustomerId {
                applyCustomerIdFromConfig(paddleCustomerId, provider: .paddle)
            }
            
            // Download assets
            
            let preloadedBundles = newConfig.bundles
            if let preloadedBundles, !preloadedBundles.isEmpty {
                // Start price fetch async (with timing), then do sync bundle save, then await price
                async let priceTask: (UInt64, Bool) = {
                    let start = DispatchTime.now()
                    let success = await self.buildLocalizedPriceMap(config: newConfig)
                    return (dispatchTimeDifferenceInMS(from: start), success)
                }()

                let bytesWritten = saveBundleAssets(bundles: preloadedBundles)
                let sizeKB = Int(round(Double(bytesWritten) / 1024.0))

                // Bundles saved, switch to products step
                commitUnlessReset(since: resetCountAtStart) { downloadStep = .products }

                let (localizedPriceTimeMS, localizedPriceSuccess) = await priceTask
                let totalTimeMS = dispatchTimeDifferenceInMS(from: initializeStartTime)

                let metrics = HeliumFetchMetrics(
                    numConfigAttempts: attemptCounter,
                    numBundles: preloadedBundles.count,
                    numBundlesFromCache: 0,
                    bundleFailCount: 0,
                    configDownloadTimeMS: configDownloadTimeMS,
                    localizedPriceTimeMS: localizedPriceTimeMS,
                    localizedPriceSuccess: localizedPriceSuccess,
                    uncachedBundleSizeKB: sizeKB,
                    totalTimeMS: totalTimeMS
                )
                await handleConfigFetchSuccess(
                    newConfig: newConfig,
                    metrics: metrics,
                    resetCountAtStart: resetCountAtStart,
                    completion: completion
                )
            } else {
                commitUnlessReset(since: resetCountAtStart) { downloadStep = .bundles }
                
                // Start both operations in parallel, each tracking its own time
                async let bundlesTask: (BundlesRetrieveResult, UInt64) = {
                    let start = DispatchTime.now()
                    let result = await retrieveBundles(config: newConfig)
                    let timeMS = dispatchTimeDifferenceInMS(from: start)
                    // Bundles are fetched, switch to products step
                    commitUnlessReset(since: resetCountAtStart) { downloadStep = .products }
                    return (result, timeMS)
                }()
                
                async let priceTask: (UInt64, Bool) = {
                    let start = DispatchTime.now()
                    let success = await buildLocalizedPriceMap(config: newConfig)
                    return (dispatchTimeDifferenceInMS(from: start), success)
                }()
                
                // Wait for both to complete
                let (bundlesResult, bundleDownloadTimeMS) = await bundlesTask
                let (localizedPriceTimeMS, localizedPriceSuccess) = await priceTask
                
                let bundles = bundlesResult.successMapBundleIdToHtml
                let didStoreBundles = commitUnlessReset(since: resetCountAtStart) {
                    _fetchedConfig.withValue { $0?.bundles = bundles }
                    triggersWithSkippedBundleAndReason = bundlesResult.triggersWithSkippedBundleAndReason
                }
                guard didStoreBundles else { return }
                let bytesWritten = saveBundleAssets(bundles: bundles)
                let sizeKB = Int(round(Double(bytesWritten) / 1024.0))
                
                let totalTimeMS = dispatchTimeDifferenceInMS(from: initializeStartTime)
                
                if !bundlesResult.triggersWithNoBundle.isEmpty {
                    guard updateDownloadState(.downloadFailure, resetCountAtStart: resetCountAtStart) else { return }
                    completion(.failure(
                        HeliumFetchError(
                            summary: "bundle_fetch",
                            lastHttpStatusCode: bundlesResult.lastHttpStatusCode,
                            lastServerMessage: bundlesResult.lastServerMessage,
                            failedBundleUrl: bundlesResult.failedBundleUrls.sorted().first
                        ),
                        HeliumFetchMetrics(
                            numConfigAttempts: attemptCounter,
                            numBundleAttempts: bundlesResult.numBundleAttempts,
                            configSuccess: true,
                            numBundles: bundlesResult.numBundles,
                            bundleFailCount: bundlesResult.triggersWithNoBundle.count,
                            configDownloadTimeMS: configDownloadTimeMS,
                            bundleDownloadTimeMS: bundleDownloadTimeMS,
                            totalTimeMS: totalTimeMS
                        )
                    ))
                } else {
                    let metrics = HeliumFetchMetrics(
                        numConfigAttempts: attemptCounter,
                        numBundleAttempts: bundlesResult.numBundleAttempts,
                        numBundles: bundlesResult.numBundles,
                        numBundlesFromCache: bundlesResult.numBundlesFromCache,
                        bundleFailCount: 0,
                        configDownloadTimeMS: configDownloadTimeMS,
                        bundleDownloadTimeMS: bundleDownloadTimeMS,
                        localizedPriceTimeMS: localizedPriceTimeMS,
                        localizedPriceSuccess: localizedPriceSuccess,
                        uncachedBundleSizeKB: sizeKB,
                        totalTimeMS: totalTimeMS
                    )
                    await handleConfigFetchSuccess(
                        newConfig: newConfig,
                        metrics: metrics,
                        resetCountAtStart: resetCountAtStart,
                        completion: completion
                    )
                }
            }
        } catch {
            // resetHelium cancels the in-flight fetch; the next initialize starts a new one.
            guard !Task.isCancelled else { return }

            // Extract error details
            let (errorStatusCode, errorServerMessage, errorDesc): (Int?, String?, String)
            let configError = error as? ConfigFetchError
            if let configError {
                errorStatusCode = configError.statusCode
                errorServerMessage = configError.serverMessage
                errorDesc = configError.localizedDescription
            } else {
                errorStatusCode = nil
                errorServerMessage = nil
                errorDesc = error.localizedDescription
            }

            let newLastStatusCode = errorStatusCode ?? lastStatusCode
            let newLastServerMessage = errorServerMessage ?? lastServerMessage

            // Check for invalid API key error - this is non-retryable
            if let configError, configError.isInvalidApiKeyError {
                HeliumLogger.log(.error, category: .config, "Invalid API key detected. Get your Helium API key at https://app.tryhelium.com/profile")
                guard updateDownloadState(.downloadFailure, resetCountAtStart: resetCountAtStart) else { return }
                let configDownloadTimeMS = dispatchTimeDifferenceInMS(from: configStartTime)
                let totalTimeMS = dispatchTimeDifferenceInMS(from: initializeStartTime)
                completion(.failure(
                    HeliumFetchError(
                        summary: "config_fetch_invalid_api_key",
                        lastHttpStatusCode: newLastStatusCode,
                        lastServerMessage: newLastServerMessage
                    ),
                    HeliumFetchMetrics(
                        numConfigAttempts: attemptCounter,
                        numBundleAttempts: 0,
                        configSuccess: false,
                        configDownloadTimeMS: configDownloadTimeMS,
                        totalTimeMS: totalTimeMS
                    )
                ))
                return
            }

            // Retry on network/fetch failure
            if attemptCounter < maxAttempts {
                let delaySeconds = calculateBackoffDelay(attempt: attemptCounter)
                HeliumLogger.log(.warn, category: .network, "Config fetch error, retrying", metadata: [
                    "attempt": String(attemptCounter),
                    "error": errorDesc,
                    "delaySeconds": String(delaySeconds)
                ])
                
                try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
                
                await fetchConfigWithRetry(
                    endpoint: endpoint,
                    params: params,
                    maxAttempts: maxAttempts,
                    attemptCounter: attemptCounter + 1,
                    initializeStartTime: initializeStartTime,
                    configStartTime: configStartTime,
                    lastStatusCode: newLastStatusCode,
                    lastServerMessage: newLastServerMessage,
                    resetCountAtStart: resetCountAtStart,
                    completion: completion
                )
            } else {
                HeliumLogger.log(.error, category: .network, "Config fetch failed after all retries", metadata: [
                    "error": errorDesc,
                    "attempts": String(attemptCounter)
                ])
                guard updateDownloadState(.downloadFailure, resetCountAtStart: resetCountAtStart) else { return }
                let configDownloadTimeMS = dispatchTimeDifferenceInMS(from: configStartTime)
                let totalTimeMS = dispatchTimeDifferenceInMS(from: initializeStartTime)
                completion(.failure(
                    HeliumFetchError(
                        summary: "config_fetch",
                        lastHttpStatusCode: newLastStatusCode,
                        lastServerMessage: newLastServerMessage
                    ),
                    HeliumFetchMetrics(
                        numConfigAttempts: attemptCounter,
                        numBundleAttempts: 0,
                        configSuccess: false,
                        configDownloadTimeMS: configDownloadTimeMS,
                        totalTimeMS: totalTimeMS
                    )
                ))
            }
        }
    }
    
    private func calculateBackoffDelay(attempt: Int) -> Double {
        // Simple exponential backoff
        let retryNumber = attempt - 1
        guard retryNumber >= 0 else {
            return 5.0
        }
        return pow(2.0, Double(retryNumber))
    }
    
    private func saveBundleAssets(bundles: [String: String]) -> Int {
        return HeliumAssetManager.shared.writeBundles(bundles: bundles)
    }
    
    private func retrieveBundles(config: HeliumFetchedConfig) async -> BundlesRetrieveResult {
        if config.triggerToPaywalls.isEmpty {
            // this will be treated as a success... assumes no workflows are set up
            return BundlesRetrieveResult(
                successMapBundleIdToHtml: [:],
                triggersWithNoBundle: [],
                triggersWithSkippedBundleAndReason: [],
                numBundles: 0,
                numBundlesFromCache: 0,
                numBundleAttempts: 0,
                failedBundleUrls: [],
                lastHttpStatusCode: nil,
                lastServerMessage: nil
            )
        }
        
        var bundleUrlToTriggersMap: [String : [String]] = [:]
        var triggersWithNoBundle: [String] = []
        var triggersWithSkippedBundle: [(trigger: String, reason: PaywallUnavailableReason)] = []

        let cachedBundleIDs = HeliumAssetManager.shared.getExistingBundleIDs()
        var cachedBundleIdToHtmlMap: [String : String] = [:]
        
        for (trigger, paywallInfo) in config.triggerToPaywalls {
            if let bundleUrl = paywallInfo.extractedBundleUrl {
                let bundleId = HeliumAssetManager.shared.getBundleIdFromURL(bundleUrl) ?? ""
                if cachedBundleIDs.contains(bundleId) {
                    // No need to fetch if already cached. Note that every time paywall is saved it will get new
                    // bundle url/id, so won't miss out on new changes by having this check.
                    // But read the html just to keep config.bundles value in sync
                    if let cachedUrl = HeliumAssetManager.shared.localPathForURL(bundleURL: bundleUrl),
                       let cachedHtml = try? String(contentsOf: URL(fileURLWithPath: cachedUrl), encoding: .utf8) {
                        cachedBundleIdToHtmlMap[bundleId] = cachedHtml
                        continue
                    } else {
                        // Something is wrong with the cached file, fetch it again
                    }
                }
                
                // Validate URL before processing - skip silently if invalid (don't fail entire download)
                guard isValidURL(bundleUrl) else {
                    HeliumLogger.log(.warn, category: .network, "Invalid URL format for trigger", metadata: ["trigger": trigger, "url": bundleUrl])
                    triggersWithSkippedBundle.append((trigger, .bundleFetchInvalidUrlDetected))
                    continue
                }

                if bundleUrlToTriggersMap[bundleUrl] == nil {
                    bundleUrlToTriggersMap[bundleUrl] = []
                }
                bundleUrlToTriggersMap[bundleUrl]?.append(trigger)
            } else if paywallInfo.shouldShow != false {
                triggersWithNoBundle.append(trigger)
            }
        }
        
        let fetchResult = await retrieveBundlesWithRetry(
            bundleUrlToTriggersMap: bundleUrlToTriggersMap,
            maxAttempts: HeliumFetchedConfigManager.MAX_NUM_BUNDLE_ATTEMPTS,
            attemptCounter: 1
        )
        let additionalTriggersNotFetchedFor = fetchResult.bundleUrlsFailedToFetched.flatMap {
            bundleUrlToTriggersMap[$0] ?? []
        }
        let additionalTriggersWithSkippedBundle = fetchResult.bundleUrlsSkipped.flatMap { urlAndReason in
            (bundleUrlToTriggersMap[urlAndReason.url] ?? []).map { ($0, urlAndReason.reason) }
        }
        
        let finalResult = fetchResult.successMapBundleIdToHtml.merging(cachedBundleIdToHtmlMap) { lhs, rhs in lhs }
        return BundlesRetrieveResult(
            successMapBundleIdToHtml: finalResult,
            triggersWithNoBundle: triggersWithNoBundle + additionalTriggersNotFetchedFor,
            triggersWithSkippedBundleAndReason: triggersWithSkippedBundle + additionalTriggersWithSkippedBundle,
            numBundles: bundleUrlToTriggersMap.count + cachedBundleIdToHtmlMap.count,
            numBundlesFromCache: cachedBundleIdToHtmlMap.count,
            numBundleAttempts: fetchResult.numBundleAttempts ?? 0,
            failedBundleUrls: fetchResult.bundleUrlsFailedToFetched,
            lastHttpStatusCode: fetchResult.lastHttpStatusCode,
            lastServerMessage: fetchResult.lastServerMessage
        )
    }
    
    private func retrieveBundlesWithRetry(
        bundleUrlToTriggersMap: [String : [String]],
        maxAttempts: Int,
        attemptCounter: Int
    ) async -> BundlesFetchResult {
        // shorter timeout on first bundle attempt, longer on last attempt
        var timeoutInterval: TimeInterval? = attemptCounter == 1 ? 5 : nil
        if attemptCounter == maxAttempts {
            timeoutInterval = 15
        }
        let result = await fetchBundles(bundleUrlToTriggersMap: bundleUrlToTriggersMap, timeoutInterval: timeoutInterval)
        
        if !result.bundleUrlsFailedToFetched.isEmpty {
            let missingTriggers = result.bundleUrlsFailedToFetched.flatMap {
                bundleUrlToTriggersMap[$0] ?? []
            }
            HeliumLogger.log(.warn, category: .network, "Failed to fetch some bundles", metadata: ["triggers": missingTriggers.joined(separator: ", ")])
            if attemptCounter < maxAttempts {
                let delaySeconds = calculateBackoffDelay(attempt: attemptCounter)
                HeliumLogger.log(.debug, category: .network, "Bundles fetch incomplete, retrying", metadata: [
                    "attempt": String(attemptCounter),
                    "delaySeconds": String(delaySeconds)
                ])
                
                try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
                
                let retryMap = bundleUrlToTriggersMap.filter { result.bundleUrlsFailedToFetched.contains($0.key) }
                let retryResult = await retrieveBundlesWithRetry(
                    bundleUrlToTriggersMap: retryMap,
                    maxAttempts: maxAttempts,
                    attemptCounter: attemptCounter + 1
                )
                let fullSuccessMap = result.successMapBundleIdToHtml.merging(retryResult.successMapBundleIdToHtml, uniquingKeysWith: { lhs, rhs in lhs })
                return BundlesFetchResult(
                    successMapBundleIdToHtml: fullSuccessMap,
                    bundleUrlsFailedToFetched: retryResult.bundleUrlsFailedToFetched,
                    bundleUrlsSkipped: result.bundleUrlsSkipped + retryResult.bundleUrlsSkipped,
                    numBundleAttempts: retryResult.numBundleAttempts,
                    lastHttpStatusCode: retryResult.lastHttpStatusCode ?? result.lastHttpStatusCode,
                    lastServerMessage: retryResult.lastServerMessage ?? result.lastServerMessage
                )
            } else {
                return BundlesFetchResult(
                    successMapBundleIdToHtml: result.successMapBundleIdToHtml,
                    bundleUrlsFailedToFetched: result.bundleUrlsFailedToFetched,
                    bundleUrlsSkipped: result.bundleUrlsSkipped,
                    numBundleAttempts: attemptCounter,
                    lastHttpStatusCode: result.lastHttpStatusCode,
                    lastServerMessage: result.lastServerMessage
                )
            }
        } else {
            return BundlesFetchResult(
                successMapBundleIdToHtml: result.successMapBundleIdToHtml,
                bundleUrlsFailedToFetched: result.bundleUrlsFailedToFetched,
                bundleUrlsSkipped: result.bundleUrlsSkipped,
                numBundleAttempts: attemptCounter,
                lastHttpStatusCode: result.lastHttpStatusCode,
                lastServerMessage: result.lastServerMessage
            )
        }
    }
    
    private func fetchBundles(
        bundleUrlToTriggersMap: [String : [String]],
        timeoutInterval: TimeInterval? = nil
    ) async -> BundlesFetchResult {
        var bundleUrlsNotFetched: [String] = []
        var bundleUrlsSkipped: [(String, PaywallUnavailableReason)] = []
        var lastHttpStatusCode: Int? = nil
        var lastServerMessage: String? = nil

        let sessionConfig = URLSessionConfiguration.default
        sessionConfig.httpMaximumConnectionsPerHost = 15
        let session = URLSession(configuration: sessionConfig)

        // Fetch all URLs concurrently and collect results
        var results: [String: String] = [:]

        await withTaskGroup(of: SingleBundleFetchResult.self) { group in
            for (url, triggers) in bundleUrlToTriggersMap {
                group.addTask {
                    do {
                        let html = try await self.fetchBundleHTML(from: url, using: session, timeoutInterval: timeoutInterval)
                        HeliumLogger.log(.trace, category: .network, "Bundle fetched successfully", metadata: ["url": url])
                        return SingleBundleFetchResult(url: url, html: html, isPermanentFailure: false, failureReason: nil, lastHttpStatusCode: nil, lastServerMessage: nil)
                    } catch {
                        if case let BundleFetchError.permanentFailure(reason) = error {
                            HeliumLogger.log(.error, category: .network, "Permanent bundle fetch failure", metadata: [
                                "triggers": triggers.joined(separator: ", "),
                                "reason": reason.rawValue
                            ])
                            return SingleBundleFetchResult(url: url, html: nil, isPermanentFailure: true, failureReason: reason, lastHttpStatusCode: nil, lastServerMessage: nil)
                        } else if case let BundleFetchError.httpError(statusCode, serverMessage) = error {
                            HeliumLogger.log(.debug, category: .network, "Bundle fetch error (will retry)", metadata: ["url": url, "statusCode": String(statusCode)])
                            return SingleBundleFetchResult(url: url, html: nil, isPermanentFailure: false, failureReason: nil, lastHttpStatusCode: statusCode, lastServerMessage: serverMessage)
                        } else {
                            HeliumLogger.log(.debug, category: .network, "Bundle fetch error (will retry)", metadata: ["url": url, "error": error.localizedDescription])
                            return SingleBundleFetchResult(url: url, html: nil, isPermanentFailure: false, failureReason: nil, lastHttpStatusCode: nil, lastServerMessage: nil)
                        }
                    }
                }
            }

            for await result in group {
                if let html = result.html,
                   let bundleId = HeliumAssetManager.shared.getBundleIdFromURL(result.url) {
                    // bundleId should NOT be nil
                    results[bundleId] = html
                } else {
                    if result.isPermanentFailure {
                        if let reason = result.failureReason {
                            bundleUrlsSkipped.append((result.url, reason))
                        }
                    } else {
                        bundleUrlsNotFetched.append(result.url)
                        if let statusCode = result.lastHttpStatusCode {
                            lastHttpStatusCode = statusCode
                            lastServerMessage = result.lastServerMessage
                        }
                    }
                }
            }
        }

        return BundlesFetchResult(
            successMapBundleIdToHtml: results,
            bundleUrlsFailedToFetched: bundleUrlsNotFetched,
            bundleUrlsSkipped: bundleUrlsSkipped,
            lastHttpStatusCode: lastHttpStatusCode,
            lastServerMessage: lastServerMessage
        )
    }

    private func fetchBundleHTML(
        from urlString: String,
        using session: URLSession,
        timeoutInterval: TimeInterval? = nil
    ) async throws -> String {
        guard let url = URL(string: urlString) else {
            throw BundleFetchError.permanentFailure(.bundleFetchInvalidUrl)
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = timeoutInterval ?? 7

        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }

        let statusCode = httpResponse.statusCode

        // Check if response is successful
        guard (200...299).contains(statusCode) else {
            // Treat specific client errors as permanent failures (non-retryable)
            // 403 = Forbidden, 404 = Not Found, 410 = Gone (permanently deleted)
            if statusCode == 403 {
                HeliumLogger.log(.error, category: .network, "Non-retryable HTTP error", metadata: ["statusCode": String(statusCode), "url": urlString])
                throw BundleFetchError.permanentFailure(.bundleFetch403)
            } else if statusCode == 404 {
                HeliumLogger.log(.error, category: .network, "Non-retryable HTTP error", metadata: ["statusCode": String(statusCode), "url": urlString])
                throw BundleFetchError.permanentFailure(.bundleFetch404)
            } else if statusCode == 410 {
                HeliumLogger.log(.error, category: .network, "Non-retryable HTTP error", metadata: ["statusCode": String(statusCode), "url": urlString])
                throw BundleFetchError.permanentFailure(.bundleFetch410)
            }
            // All other errors (5xx server errors, etc.) are retryable
            let serverMessage = String(data: data.prefix(100), encoding: .utf8)
            throw BundleFetchError.httpError(statusCode: statusCode, serverMessage: serverMessage)
        }

        guard let html = String(data: data, encoding: .utf8) else {
            throw BundleFetchError.permanentFailure(.bundleFetchCannotDecodeContent)
        }

        return html
    }
    
    private func handleConfigFetchSuccess(
        newConfig: HeliumFetchedConfig,
        metrics: HeliumFetchMetrics,
        resetCountAtStart: Int,
        completion: @escaping (HeliumFetchResult) -> Void
    ) async {
        guard !hasReset(since: resetCountAtStart) else { return }
        completion(.success(newConfig, metrics))
        guard updateDownloadState(.downloadSuccess, resetCountAtStart: resetCountAtStart) else { return }
        
        let triggersMissingProducts = newConfig.getTriggersWithMissingProducts().filter {
            newConfig.triggerToPaywalls[$0]?.shouldShow != false
        }
        if !triggersMissingProducts.isEmpty {
            HeliumLogger.log(.error, category: .config, "‼️⚠️‼️ Some triggers have missing iOS products ‼️⚠️‼️", metadata: ["triggers": triggersMissingProducts.joined(separator: ", ")])
        }
        
        Task { @MainActor in
            NotificationCenter.default.post(
                name: NSNotification.Name("HeliumConfigDownloadComplete"),
                object: nil
            )
        }
    }
    
    private func getAllProductIdsIos(config: HeliumFetchedConfig?) -> [String] {
        // Get all unique product IDs from all paywalls
        var allProductIds: [String] = []
        if let config {
            for paywall in config.triggerToPaywalls.values {
                allProductIds.append(contentsOf: paywall.productIdsIOS)
            }
        }
        return Array(Set(allProductIds))
    }
    
    @discardableResult
    func buildLocalizedPriceMap(config: HeliumFetchedConfig?) async -> Bool {
        let configuredProductIds = getAllProductIdsIos(config: config)
        await buildLocalizedPriceMap(configuredProductIds)

        // Merge server-provided prices (favoring StoreKit values on collision)
        if let serverPrices = config?.stripeProducts {
            let converted = serverPrices.mapValues { $0.toLocalizedPrice() }
            _localizedPriceMap.withValue { map in
                map.merge(converted) { storeKitValue, _ in storeKitValue }
            }
        }
        if let serverPrices = config?.paddleProducts {
            let converted = serverPrices.mapValues { $0.toLocalizedPrice() }
            _localizedPriceMap.withValue { map in
                map.merge(converted) { storeKitValue, _ in storeKitValue }
            }
        }

        var allFound = false
        _localizedPriceMap.withValue { map in
            allFound = configuredProductIds.allSatisfy { configuredId in
                let bareProductId = HeliumIosProductKey.productId(configuredId)
                return map[bareProductId] != nil
            }
        }
        return allFound
    }
    
    /// Replaces the products served for paywall previews, held apart from the fetched config
    /// so on-launch's values win regardless of which arrives first.
    func setPreviewServerProducts(
        stripeProducts: [String: ServerProductPrice]?,
        paddleProducts: [String: ServerProductPrice]?,
        paddleClientToken: String?
    ) {
        previewServerProducts = PreviewServerProducts(
            stripe: stripeProducts ?? [:],
            paddle: paddleProducts ?? [:],
            paddleClientToken: paddleClientToken
        )
    }

    /// Preview values fill only the keys `live` does not already carry.
    private static func overlayingPreview<Value>(
        on live: [String: Value]?,
        _ preview: [String: Value]
    ) -> [String: Value]? {
        guard !preview.isEmpty else { return live }
        return preview.merging(live ?? [:]) { _, liveValue in liveValue }
    }

    private var previewLocalizedPrices: [String: LocalizedPrice] {
        let preview = previewServerProducts
        guard !preview.stripe.isEmpty || !preview.paddle.isEmpty else { return [:] }
        return preview.stripe
            .merging(preview.paddle) { current, _ in current }
            .mapValues { $0.toLocalizedPrice() }
    }

    func buildLocalizedPriceMap(_ productIds: [String], fetchPrices: ([String]) async -> [String: LocalizedPrice] = PriceFetcher.localizedPricing(for:)) async {
        if !productIds.isEmpty {
            let newProductToPriceMap = await fetchPrices(productIds)

            // Merge the new prices into the existing map; atomic read-modify-write using withValue
            _localizedPriceMap.withValue { map in
                map.merge(newProductToPriceMap) { _, new in new }
            }
        }
    }

    /// Product keys of a paywall that have no entry in the localized price map yet.
    func productIdsMissingLocalizedPrices(_ productIds: [String]) -> [String] {
        let known = Set(localizedPriceMap.keys)
        return Array(Set(productIds)).filter { !known.contains($0) }.sorted()
    }

    func refreshLocalizedPriceMap(fetchPrices: ([String]) async -> [String: LocalizedPrice] = PriceFetcher.localizedPricing(for:)) async {
        let productIds = localizedProductKeysToRefresh()
        await buildLocalizedPriceMap(productIds, fetchPrices: fetchPrices)
    }

    func localizedProductKeysToRefresh() -> [String] {
        localizedPriceMap.keys.filter { !HeliumPaymentProcessor.isWebProcessorCompositeKey($0) }
    }
    
    // NOTE - be careful about removing the public declaration here because this is in use
    // by some sdk integrations.
    public func getLocalizedPriceMap() -> [String: LocalizedPrice] {
        return Self.overlayingPreview(on: localizedPriceMap, previewLocalizedPrices) ?? [:]
    }

    // NOTE - be careful about removing the public declaration here because this is in use
    // by some sdk integrations.
    public func getStripeProductsPriceMap() -> [String: ServerProductPrice]? {
        return Self.overlayingPreview(on: fetchedConfig?.stripeProducts, previewServerProducts.stripe)
    }
    public func getPaddleProductsPriceMap() -> [String: ServerProductPrice]? {
        return Self.overlayingPreview(on: fetchedConfig?.paddleProducts, previewServerProducts.paddle)
    }

    /// On-launch's token wins; a preview's fills in when there is none.
    var paddleClientToken: String? {
        if let token = fetchedConfig?.paddleClientToken, !token.isEmpty {
            return token
        }
        return previewServerProducts.paddleClientToken
    }

    /// When config fetch returns a customerId for a payment provider, persist it and
    /// ensure entitlements reflect the new value. If the source was already configured
    /// before this customerId landed, force a refresh on change; otherwise configure()'s
    /// initial fetch will pick up the newly-set value.
    private func applyCustomerIdFromConfig(_ customerId: String, provider: PaymentProviderConfig) {
        let previousCustomerId = provider.getCustomerId()
        provider.setCustomerId(customerId)
        let source = provider.getEntitlementsSource()
        if source.isConfigured {
            if previousCustomerId != customerId {
                Task { await source.refreshEntitlements() }
            }
        } else {
            source.configure()
        }
    }

    /// Get localized prices filtered by a specific trigger's product IDs
    /// - Parameter triggerName: The trigger name to get products for
    /// - Returns: Dictionary containing only prices for products in the specified trigger
    func getLocalizedPriceMapForTrigger(_ triggerName: String?) -> [String: LocalizedPrice] {
        guard let triggerName = triggerName,
                let productIDs = getProductIDsForTrigger(triggerName) else {
            return [:]
        }
        
        // The map carries bare ids plus one entry per configured composite; match
        // either the configured key itself or the bare id of a composite.
        var acceptedProductIds = Set(productIDs)
        acceptedProductIds.formUnion(productIDs.map { HeliumIosProductKey.productId($0) })
        return getLocalizedPriceMap().filter { acceptedProductIds.contains($0.key) }
    }
    
    @discardableResult
    private func updateDownloadState(_ status: HeliumFetchedConfigStatus, resetCountAtStart: Int) -> Bool {
        commitUnlessReset(since: resetCountAtStart) { _downloadStatus = status }
    }
    
    public func getConfig() -> HeliumFetchedConfig? {
        return fetchedConfig
    }
    
    public func getConfigId() -> UUID? {
        return fetchedConfig?.fetchedConfigID
    }
    
    public func getPaywallInfoForTrigger(_ trigger: String) -> HeliumPaywallInfo? {
        return fetchedConfig?.triggerToPaywalls[trigger]
    }

    /// Returns Bandit's explanation for why this trigger did not resolve, when supplied.
    func getBanditReasonForTrigger(_ trigger: String) -> String? {
        nonBlank(fetchedConfig?.triggerToPaywallReasons?[trigger]?.message)
    }

    func getBanditReasonCodeForTrigger(_ trigger: String) -> String? {
        nonBlank(fetchedConfig?.triggerToPaywallReasons?[trigger]?.code)
    }

    private func nonBlank(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
    
    /// Extract experiment info for a specific trigger
    /// - Parameter trigger: The trigger name to extract experiment info for
    /// - Returns: ExperimentInfo if experiment data is available
    public func extractExperimentInfo(trigger: String) -> ExperimentInfo? {
        return fetchedConfig?.extractExperimentInfo(trigger: trigger)
    }
    
    // Be careful with this as there can be multiple triggers using the same paywall (and associated uuid.)
    func getTriggerFromPaywallUuid(_ uuid: String) -> String? {
        return fetchedConfig?.triggerToPaywalls
            .first { $1.paywallUUID == uuid }?.key
    }
    
    public func getOrganizationID() -> String? {
        return fetchedConfig?.organizationID;
    }
    
    func getResolvedConfigJSONForTrigger(_ trigger: String) -> JSON? {
        return fetchedConfigJSON?["triggerToPaywalls"][trigger]["resolvedConfig"]
    }
    
    public func getExperimentIDForTrigger(_ trigger: String) -> String? {
        return fetchedConfig?.triggerToPaywalls[trigger]?.experimentID;
    }
    
    public func getModelIDForTrigger(_ trigger: String) -> String? {
        return fetchedConfig?.triggerToPaywalls[trigger]?.modelID;
    }
    
    public func getProductIDsForTrigger(_ trigger: String) -> [String]? {
        // While a fallback preview is armed, the paywall under the preview trigger is the
        // bundled fallback entry, which only the fallback manager knows about.
        if trigger == Self.HELIUM_PREVIEW_TRIGGER, HeliumControlPanelService.shared.isFallbackPreviewArmed {
            return HeliumFallbackViewManager.shared.getFallbackInfo(trigger: trigger)?.productIds
        }
        return fetchedConfig?.triggerToPaywalls[trigger]?.productIds
    }
    
    public func getFetchedTriggerNames() -> [String] {
        guard let config = fetchedConfig else {
            return []
        }
        return Array(config.triggerToPaywalls.keys)
    }
    
    public func getClientName() -> String? {
        return fetchedConfig?.orgName
    }
    
    func isValidURL(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              url.host != nil else {
            return false
        }
        return true
    }
    
    // MARK: - Feature Flags
    
    /// Resolved on access from the current config so every set/reset path is covered.
    func isFeatureEnabled(_ flag: HeliumFeatureFlag) -> Bool {
        HeliumFeatureFlags.from(fetchedConfig?.featureFlags).isEnabled(flag)
    }
    
    /// Set just the resolved feature-flags map for testing, preserving any
    /// injected config. Accessible via @testable import; cleared by `reset()`.
    func setFeatureFlagsForTesting(_ raw: JSON?) {
        var config = fetchedConfig ?? HeliumFetchedConfig(
            triggerToPaywalls: [:],
            segmentBrowserWriteKey: "",
            segmentAnalyticsEndpoint: "",
            fetchedConfigID: UUID()
        )
        config.featureFlags = raw
        self.fetchedConfig = config
    }

    // MARK: - Preview Control Panel

    static let HELIUM_PREVIEW_TRIGGER = "helium_preview_trigger"
    /// Derived with the same `_second_try` suffix the actions delegate appends to a presenting
    /// trigger, so a preview paywall's second try request resolves to this entry.
    static let HELIUM_PREVIEW_SECOND_TRY_TRIGGER = HELIUM_PREVIEW_TRIGGER + "_second_try"

    /// True for both synthetic control-panel triggers. Preview-only behaviors (no silent
    /// fallback substitution, diagnostics always allowed, triple-tap returns to the panel)
    /// apply to the second try preview the same as to the main one.
    static func isPreviewTrigger(_ trigger: String?) -> Bool {
        trigger == HELIUM_PREVIEW_TRIGGER || trigger == HELIUM_PREVIEW_SECOND_TRY_TRIGGER
    }

    struct PreviewPaywallIdentity {
        let paywallId: Int?
        let paywallUuid: String
        let templateName: String
    }

    /// The bundle and products for a preview's second try paywall, resolved by the control
    /// panel before the preview presents.
    struct PreviewSecondTryBundle {
        let bundleId: String
        let bundleUrl: String
        let bundleHtml: String
        let productIds: [String]
        let productIdsStripe: [String]
        let productIdsPaddle: [String]
        let shouldEnableScroll: Bool?
        var identity: PreviewPaywallIdentity? = nil
    }

    /// True when a bundled default fallback paywall is available to preview on this device.
    /// Requires the same resolvable bundle path presentation requires, so a default entry that
    /// exists but cannot render never offers a preview.
    func hasConfiguredFallbackPreview() -> Bool {
        HeliumFallbackViewManager.shared.getFallbackInfo(
            trigger: HeliumFallbackViewManager.defaultFallbackTrigger
        )?.localBundlePath != nil
    }

    /// Arms the preview trigger to render the bundled default fallback. The fallback bundle and
    /// its resolved config are loaded at initialize, so arming needs no fetched config or
    /// network. Returns false when no default fallback is configured.
    func setFallbackPreviewTrigger() -> Bool {
        guard hasConfiguredFallbackPreview() else { return false }
        // An entry left by an earlier paywall version preview would feed its experiment and
        // model IDs into this trigger's analytics while the fallback renders, so drop it from
        // the typed config and keep the JSON mirror agreeing that no entry exists.
        _fetchedConfig.withValue {
            $0?.triggerToPaywalls.removeValue(forKey: Self.HELIUM_PREVIEW_TRIGGER)
            $0?.triggerToPaywalls.removeValue(forKey: Self.HELIUM_PREVIEW_SECOND_TRY_TRIGGER)
        }
        _fetchedConfigJSON.withValue { json in
            guard var triggers = json?["triggerToPaywalls"].dictionaryObject else { return }
            let removedPreview = triggers.removeValue(forKey: Self.HELIUM_PREVIEW_TRIGGER) != nil
            let removedSecondTry = triggers.removeValue(forKey: Self.HELIUM_PREVIEW_SECOND_TRY_TRIGGER) != nil
            guard removedPreview || removedSecondTry else { return }
            json?["triggerToPaywalls"].dictionaryObject = triggers
        }
        HeliumControlPanelService.shared.isFallbackPreviewArmed = true
        return true
    }

    /// Sets up a preview trigger configuration for the control panel.
    /// Clones an existing trigger's config and updates it to use the specified bundle.
    func setPreviewTriggerConfig(
        bundleId: String,
        bundleUrl: String,
        bundleHtml: String,
        productIds: [String],
        productIdsStripe: [String],
        productIdsPaddle: [String],
        productIdsPaddleWeb: [String],
        productIdsStripeWeb: [String],
        webSecondTryConfig: WebSecondTryConfig? = nil,
        webPaywallBundleUrl: String? = nil,
        shouldEnableScroll: Bool? = nil,
        webCheckoutBrowserStyle: WebCheckoutBrowserStyle? = nil,
        identity: PreviewPaywallIdentity? = nil,
        secondTry: PreviewSecondTryBundle? = nil
    ) throws {
        // Read-modify-write under the lock, so a fetch landing mid-update is not clobbered by the
        // write-back of a copy taken before it.
        let sourceTrigger = try _fetchedConfig.withValue { stored -> String in
            guard var config = stored else {
                throw HeliumControlPanelError.noConfigAvailable
            }
            let sourceTrigger = try Self.installPreviewTrigger(
                in: &config,
                bundleId: bundleId,
                bundleUrl: bundleUrl,
                bundleHtml: bundleHtml,
                productIds: productIds,
                productIdsStripe: productIdsStripe,
                productIdsPaddle: productIdsPaddle,
                productIdsPaddleWeb: productIdsPaddleWeb,
                productIdsStripeWeb: productIdsStripeWeb,
                webSecondTryConfig: webSecondTryConfig,
                webPaywallBundleUrl: webPaywallBundleUrl,
                shouldEnableScroll: shouldEnableScroll,
                webCheckoutBrowserStyle: webCheckoutBrowserStyle,
                identity: identity,
                secondTry: secondTry
            )
            stored = config
            return sourceTrigger
        }

        _fetchedConfigJSON.withValue { json in
            guard let configJSON = json else { return }
            json = Self.withPreviewTrigger(
                configJSON,
                clonedFrom: sourceTrigger,
                bundleUrl: bundleUrl,
                shouldEnableScroll: shouldEnableScroll,
                webSecondTryConfig: webSecondTryConfig,
                secondTry: secondTry
            )
        }

        HeliumControlPanelService.shared.isFallbackPreviewArmed = false
    }

    /// Returns the trigger the preview was cloned from: the JSON mirror has to clone the same
    /// entry, and only this transform knows which one it picked.
    private static func installPreviewTrigger(
        in config: inout HeliumFetchedConfig,
        bundleId: String,
        bundleUrl: String,
        bundleHtml: String,
        productIds: [String],
        productIdsStripe: [String],
        productIdsPaddle: [String],
        productIdsPaddleWeb: [String],
        productIdsStripeWeb: [String],
        webSecondTryConfig: WebSecondTryConfig?,
        webPaywallBundleUrl: String?,
        shouldEnableScroll: Bool?,
        webCheckoutBrowserStyle: WebCheckoutBrowserStyle?,
        identity: PreviewPaywallIdentity?,
        secondTry: PreviewSecondTryBundle?
    ) throws -> String {
        guard let sourceTrigger = config.triggerToPaywalls.keys
            .filter({ !isPreviewTrigger($0) })
            .sorted()
            .first,
              let donorPaywallInfo = config.triggerToPaywalls[sourceTrigger] else {
            throw HeliumControlPanelError.noSourceTrigger
        }

        config.triggerToPaywalls[HELIUM_PREVIEW_TRIGGER] = try previewEntry(
            clonedFrom: donorPaywallInfo,
            bundleUrl: bundleUrl,
            productIds: productIds,
            productIdsStripe: productIdsStripe,
            productIdsPaddle: productIdsPaddle,
            productIdsPaddleWeb: productIdsPaddleWeb,
            productIdsStripeWeb: productIdsStripeWeb,
            webSecondTryConfig: webSecondTryConfig,
            webPaywallBundleUrl: webPaywallBundleUrl,
            shouldEnableScroll: shouldEnableScroll,
            webCheckoutBrowserStyle: webCheckoutBrowserStyle,
            identity: identity
        )

        // A second try entry from an earlier preview must not survive into a preview of a
        // paywall that has none.
        if let secondTry {
            config.triggerToPaywalls[HELIUM_PREVIEW_SECOND_TRY_TRIGGER] = try previewEntry(
                clonedFrom: donorPaywallInfo,
                bundleUrl: secondTry.bundleUrl,
                productIds: secondTry.productIds,
                productIdsStripe: secondTry.productIdsStripe,
                productIdsPaddle: secondTry.productIdsPaddle,
                productIdsPaddleWeb: [],
                productIdsStripeWeb: [],
                webSecondTryConfig: nil,
                webPaywallBundleUrl: nil,
                shouldEnableScroll: secondTry.shouldEnableScroll,
                webCheckoutBrowserStyle: nil,
                identity: secondTry.identity
            )
        } else {
            config.triggerToPaywalls.removeValue(forKey: HELIUM_PREVIEW_SECOND_TRY_TRIGGER)
        }

        if config.bundles == nil {
            config.bundles = [:]
        }
        config.bundles?[bundleId] = bundleHtml
        if let secondTry {
            config.bundles?[secondTry.bundleId] = secondTry.bundleHtml
        }

        return sourceTrigger
    }

    /// Clones a donor trigger's paywall info and overrides everything specific to the previewed
    /// version, so nothing of the donor's own paywall leaks into the preview.
    private static func previewEntry(
        clonedFrom donorPaywallInfo: HeliumPaywallInfo,
        bundleUrl: String,
        productIds: [String],
        productIdsStripe: [String],
        productIdsPaddle: [String],
        productIdsPaddleWeb: [String],
        productIdsStripeWeb: [String],
        webSecondTryConfig: WebSecondTryConfig?,
        webPaywallBundleUrl: String?,
        shouldEnableScroll: Bool?,
        webCheckoutBrowserStyle: WebCheckoutBrowserStyle?,
        identity: PreviewPaywallIdentity?
    ) throws -> HeliumPaywallInfo {
        var previewPaywallInfo = donorPaywallInfo
        previewPaywallInfo.shouldShow = true

        if let identity {
            previewPaywallInfo.paywallID = identity.paywallId ?? 0
            previewPaywallInfo.paywallUUID = identity.paywallUuid
            previewPaywallInfo.paywallTemplateName = identity.templateName
        }

        // A paywall's bundle URL is resolved from this nested config before any other field, so a
        // donor URL left in place here would win over the preview's own.
        guard var resolvedConfigDict = previewPaywallInfo.resolvedConfig.value as? [String: Any],
              var baseStack = resolvedConfigDict["baseStack"] as? [String: Any],
              var componentProps = baseStack["componentProps"] as? [String: Any] else {
            throw HeliumControlPanelError.invalidResolvedConfig
        }
        componentProps["bundleURL"] = bundleUrl
        // The donor's scroll setting has no relation to the previewed paywall. Use the
        // previewed version's own setting; when the preview response doesn't provide one,
        // use the platform default (scroll enabled) rather than the donor's value.
        componentProps["shouldEnableScroll"] = shouldEnableScroll ?? true
        baseStack["componentProps"] = componentProps
        resolvedConfigDict["baseStack"] = baseStack
        previewPaywallInfo.resolvedConfig = AnyCodable(resolvedConfigDict)

        var additionalFields = previewPaywallInfo.additionalPaywallFields ?? JSON([:])
        additionalFields["paywallBundleUrl"] = JSON(bundleUrl)
        // Use the previewed version's own web checkout URL. When the preview response
        // doesn't provide one, the value inherited from the source trigger would open the
        // wrong web paywall at checkout, so null it and let app2web checkout fail
        // explicitly (webPaywallBundleUrlMissing) instead.
        if let webPaywallBundleUrl, !webPaywallBundleUrl.isEmpty {
            additionalFields["webPaywallBundleUrl"] = JSON(webPaywallBundleUrl)
        } else {
            additionalFields["webPaywallBundleUrl"] = JSON.null
        }
        previewPaywallInfo.additionalPaywallFields = additionalFields

        previewPaywallInfo.webCheckoutBrowserStyle = webCheckoutBrowserStyle

        previewPaywallInfo.productsOfferedIOS = productIds
        previewPaywallInfo.productsOfferedStripe = productIdsStripe
        previewPaywallInfo.productsOfferedPaddle = productIdsPaddle
        previewPaywallInfo.webProductsOfferedPaddle = productIdsPaddleWeb
        previewPaywallInfo.webProductsOfferedStripe = productIdsStripeWeb
        previewPaywallInfo.webSecondTryConfig = webSecondTryConfig

        // Inherited from the source trigger, where it would send the preview to a fallback paywall
        // instead of the version the developer picked.
        previewPaywallInfo.forceShowFallback = nil

        return previewPaywallInfo
    }

    private static func withPreviewTrigger(
        _ configJSON: JSON,
        clonedFrom sourceTrigger: String,
        bundleUrl: String,
        shouldEnableScroll: Bool?,
        webSecondTryConfig: WebSecondTryConfig?,
        secondTry: PreviewSecondTryBundle?
    ) -> JSON {
        var configJSON = configJSON
        let sourceJSON = configJSON["triggerToPaywalls"][sourceTrigger]
        configJSON["triggerToPaywalls"][HELIUM_PREVIEW_TRIGGER] = previewEntryJSON(
            clonedFrom: sourceJSON, bundleUrl: bundleUrl, shouldEnableScroll: shouldEnableScroll,
            webSecondTryConfig: webSecondTryConfig
        )

        if let secondTry {
            configJSON["triggerToPaywalls"][HELIUM_PREVIEW_SECOND_TRY_TRIGGER] = previewEntryJSON(
                clonedFrom: sourceJSON, bundleUrl: secondTry.bundleUrl, shouldEnableScroll: secondTry.shouldEnableScroll
            )
        } else if var triggers = configJSON["triggerToPaywalls"].dictionaryObject,
                  triggers.removeValue(forKey: HELIUM_PREVIEW_SECOND_TRY_TRIGGER) != nil {
            configJSON["triggerToPaywalls"].dictionaryObject = triggers
        }
        return configJSON
    }

    private static func previewEntryJSON(clonedFrom sourceJSON: JSON, bundleUrl: String, shouldEnableScroll: Bool?, webSecondTryConfig: WebSecondTryConfig? = nil) -> JSON {
        var entryJSON = sourceJSON
        entryJSON["shouldShow"] = JSON(true)
        entryJSON["resolvedConfig"]["baseStack"]["componentProps"]["bundleURL"] = JSON(bundleUrl)
        entryJSON["resolvedConfig"]["baseStack"]["componentProps"]["shouldEnableScroll"] = JSON(shouldEnableScroll ?? true)
        if let webSecondTryConfig, let data = try? JSONEncoder().encode(webSecondTryConfig), let value = try? JSON(data: data) {
            entryJSON["webSecondTryConfig"] = value
        } else {
            entryJSON["webSecondTryConfig"] = JSON.null
        }
        return entryJSON
    }
}

enum FetchError: LocalizedError {
    case couldNotFetchForAllTriggers
    
    public var errorDescription: String? {
        switch self {
        case .couldNotFetchForAllTriggers:
            return "Failed to fetch bundles for all triggers."
        }
    }
}
