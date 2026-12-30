import Foundation

/// Event for the observability pipeline. Per-event payload only — common
/// props (identity, paywall scope, platform) are attached by the manager.
protocol HeliumObservabilityEvent {
    var name: String { get }
    var tags: Set<HeliumObservabilityTag> { get }
    var properties: [String: Any] { get }
}

enum HeliumObservabilityTag: String, Comparable {
    case sdkApi = "sdk_api"
    case lifecycle
    case presentation
    case identity
    case entitlements
    case experiments
    case webCheckout = "web_checkout"
    case paddlePrefetch = "paddle_prefetch"
    case paywallRuntime = "paywall_runtime"
    case fallback
    case config
    case deprecatedApi = "deprecated_api"
    case anomaly

    static func < (lhs: HeliumObservabilityTag, rhs: HeliumObservabilityTag) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Truncates strings before they hit the wire so a stack-trace-heavy error
/// can't blow up payload size on a per-event basis.
func truncatedForObservability(_ s: String?, maxLength: Int = 500) -> String? {
    guard let s, s.count > maxLength else { return s }
    return String(s.prefix(maxLength)) + "…(truncated)"
}

/// Drops a URL's credentials, query, and fragment, which can carry user data.
func urlForObservability(_ url: URL) -> String {
    var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    components?.percentEncodedUser = nil
    components?.percentEncodedPassword = nil
    let withoutCredentials = components?.string ?? url.absoluteString
    return String(withoutCredentials.prefix { $0 != "?" && $0 != "#" })
}

/// Reports the trait key names only, never the trait values, since keys are fixed by the
/// integration's code while values can carry user data; the cap keeps a large map from
/// inflating the payload.
func keysForObservability(_ keys: [String], maxKeys: Int = 50, maxKeyLength: Int = 64) -> String {
    keys.sorted().prefix(maxKeys).map { String($0.prefix(maxKeyLength)) }.joined(separator: ",")
}

func msSince(_ start: Date) -> Int {
    Int(Date().timeIntervalSince(start) * 1000)
}

func decomposeError(_ error: Error) -> (httpStatus: Int?, errorClass: String, errorMessage: String?) {
    if let bff = error as? PaddleBFFError {
        switch bff {
        case .requestFailed(let statusCode, let rawBody):
            return (statusCode, "PaddleBFFError.requestFailed", rawBody)
        }
    }
    if let apiErr = error as? HeliumPaymentAPIError {
        switch apiErr {
        case .serverError(let statusCode, let message):
            return (statusCode, "HeliumPaymentAPIError.serverError", message)
        case .invalidEndpoint(let path):
            return (nil, "HeliumPaymentAPIError.invalidEndpoint", path)
        case .checkoutSessionNotCompleted:
            return (nil, "HeliumPaymentAPIError.checkoutSessionNotCompleted", nil)
        case .notInitialized:
            return (nil, "HeliumPaymentAPIError.notInitialized", nil)
        }
    }
    if let webErr = error as? WebCheckoutError {
        return (nil, "WebCheckoutError.\(webErr.caseName)", webErr.errorDescription)
    }
    let className = String(describing: type(of: error))
    let message = (error as? LocalizedError)?.errorDescription ?? "\(error)"
    return (nil, className, message)
}

func isCancellationError(_ error: Error) -> Bool {
    if error is CancellationError {
        return true
    }
    if let urlError = error as? URLError, urlError.code == .cancelled {
        return true
    }
    let nsError = error as NSError
    return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
}

/// Shared shape for any outbound API call we instrument.
struct EndpointCallTelemetry {
    let durationMs: Int
    let success: Bool
    let httpStatus: Int?
    let errorClass: String?
    let errorMessage: String?

    init(
        durationMs: Int,
        success: Bool,
        httpStatus: Int? = nil,
        errorClass: String? = nil,
        errorMessage: String? = nil
    ) {
        self.durationMs = durationMs
        self.success = success
        self.httpStatus = httpStatus
        self.errorClass = errorClass
        self.errorMessage = truncatedForObservability(errorMessage)
    }

    var properties: [String: Any] {
        var p: [String: Any] = [
            "durationMs": durationMs,
            "success": success,
        ]
        if let httpStatus { p["httpStatus"] = httpStatus }
        if let errorClass { p["errorClass"] = errorClass }
        if let errorMessage { p["errorMessage"] = errorMessage }
        return p
    }
}

// MARK: - Paddle prefetch

struct WebSecondTryConfigDecodeFailed: HeliumObservabilityEvent {
    let codingPath: String
    let errorType: String
    let errorDescription: String

    init(error: Error, defaultCodingPath: [CodingKey]) {
        let path: [CodingKey]
        switch error {
        case DecodingError.typeMismatch(_, let context):
            path = context.codingPath
            errorType = "typeMismatch"
        case DecodingError.valueNotFound(_, let context):
            path = context.codingPath
            errorType = "valueNotFound"
        case DecodingError.keyNotFound(let missingKey, let context):
            path = context.codingPath + [missingKey]
            errorType = "keyNotFound"
        case DecodingError.dataCorrupted(let context):
            path = context.codingPath
            errorType = "dataCorrupted"
        default:
            path = defaultCodingPath
            errorType = String(describing: Swift.type(of: error))
        }
        codingPath = path.map(\.stringValue).joined(separator: ".")
        errorDescription = String(describing: error)
    }

    var name: String { "web_second_try_config_decode_failed" }
    var tags: Set<HeliumObservabilityTag> { [.config, .webCheckout] }
    var properties: [String: Any] {
        ["codingPath": codingPath, "errorType": errorType, "errorDescription": truncatedForObservability(errorDescription) ?? ""]
    }
}

struct PaddlePrefetchStarted: HeliumObservabilityEvent {
    let priceIds: [String]
    var isSecondTry = false
    var name: String { "paddle_prefetch_started" }
    var tags: Set<HeliumObservabilityTag> { [.paddlePrefetch, .webCheckout] }
    var properties: [String: Any] {
        var p: [String: Any] = ["priceIds": priceIds, "priceCount": priceIds.count]
        if isSecondTry { p["isSecondTry"] = true }
        return p
    }
}

struct PaddlePrefetchBanditCompleted: HeliumObservabilityEvent {
    let priceId: String
    let discountId: String?
    let endpointCall: EndpointCallTelemetry
    let alreadyEntitledCode: String?
    var isSecondTry = false

    var name: String { "paddle_prefetch_bandit_completed" }
    var tags: Set<HeliumObservabilityTag> { [.paddlePrefetch, .webCheckout] }
    var properties: [String: Any] {
        var p = endpointCall.properties
        p["priceId"] = priceId
        if let discountId { p["discountId"] = discountId }
        if let alreadyEntitledCode { p["alreadyEntitledCode"] = alreadyEntitledCode }
        if isSecondTry { p["isSecondTry"] = true }
        return p
    }
}

struct PaddlePrefetchBffCompleted: HeliumObservabilityEvent {
    let priceId: String
    let transactionId: String?
    let endpointCall: EndpointCallTelemetry
    let outcome: PaddlePrefetchOutcomeKind
    var isSecondTry = false

    var name: String { "paddle_prefetch_bff_completed" }
    var tags: Set<HeliumObservabilityTag> { [.paddlePrefetch, .webCheckout] }
    var properties: [String: Any] {
        var p = endpointCall.properties
        p["outcome"] = outcome.rawValue
        p["priceId"] = priceId
        if let transactionId { p["transactionId"] = transactionId }
        if isSecondTry { p["isSecondTry"] = true }
        return p
    }
}

enum PaddlePrefetchOutcomeKind: String {
    case ready, alreadyEntitled, caBlocked, nonUSBlocked, failed, cancelled
}

struct PaddlePrefetchOutcomeFinalized: HeliumObservabilityEvent {
    let priceId: String
    let outcome: PaddlePrefetchOutcomeKind
    let errorClass: String?
    let totalDurationMs: Int
    let ipGeoCountry: String?
    let ipGeoRegion: String?
    let ipGeoPostal: String?
    let californiaDetected: Bool?
    let caConsentModalEnabled: Bool?
    // "true"/"false" as Paddle sent it, or nil when Paddle omitted the field.
    let consentRequired: String?
    var isSecondTry = false

    var name: String { "paddle_prefetch_outcome_finalized" }
    var tags: Set<HeliumObservabilityTag> { [.paddlePrefetch, .webCheckout] }
    var properties: [String: Any] {
        var p: [String: Any] = [
            "priceId": priceId,
            "outcome": outcome.rawValue,
            "totalDurationMs": totalDurationMs,
        ]
        if let errorClass { p["errorClass"] = errorClass }
        if let ipGeoCountry { p["ipGeoCountry"] = ipGeoCountry }
        if let ipGeoRegion { p["ipGeoRegion"] = ipGeoRegion }
        if let ipGeoPostal { p["ipGeoPostal"] = ipGeoPostal }
        if let californiaDetected { p["californiaDetected"] = californiaDetected }
        if let caConsentModalEnabled { p["caConsentModalEnabled"] = caConsentModalEnabled }
        if let consentRequired { p["consentRequired"] = consentRequired }
        if isSecondTry { p["isSecondTry"] = true }
        return p
    }
}

struct PaddlePrefetchAwaitResolved: HeliumObservabilityEvent {
    let tappedPriceId: String
    let awaitDurationMs: Int
    let readyCount: Int
    let alreadyEntitledCount: Int
    let failedCount: Int
    let caBlockedCount: Int
    let nonUSBlockedCount: Int
    let timedOutCount: Int
    let notStartedCount: Int
    let shortCircuited: Bool

    var name: String { "paddle_prefetch_await_resolved" }
    var tags: Set<HeliumObservabilityTag> { [.paddlePrefetch, .webCheckout] }
    var properties: [String: Any] {
        [
            "tappedPriceId": tappedPriceId,
            "awaitDurationMs": awaitDurationMs,
            "readyCount": readyCount,
            "alreadyEntitledCount": alreadyEntitledCount,
            "failedCount": failedCount,
            "caBlockedCount": caBlockedCount,
            "nonUSBlockedCount": nonUSBlockedCount,
            "timedOutCount": timedOutCount,
            "notStartedCount": notStartedCount,
            "shortCircuited": shortCircuited,
        ]
    }
}

// MARK: - Web checkout flow

enum WebCheckoutFlowOutcomeKind: String {
    case opened, preCheckResolved, cancelled, error
}

enum ExternalPurchaseNoticeOutcomeKind: String {
    case continued, cancelled, ineligible, error, unknownStorefrontNotEligible
}

struct ExternalPurchaseNoticeResolved: HeliumObservabilityEvent {
    let provider: String
    let noticeStyle: String
    let storeCountryCode: String?
    let outcome: ExternalPurchaseNoticeOutcomeKind
    let ineligibilityReason: String?
    let errorMessage: String?
    let hasAcquisitionToken: Bool
    let hasServicesToken: Bool
    let storefrontUnknown: Bool
    let tokenFetchTimedOut: Bool

    init(
        provider: String,
        noticeStyle: String,
        storeCountryCode: String?,
        outcome: ExternalPurchaseNoticeOutcomeKind,
        ineligibilityReason: String?,
        errorMessage: String?,
        hasAcquisitionToken: Bool,
        hasServicesToken: Bool,
        storefrontUnknown: Bool = false,
        tokenFetchTimedOut: Bool = false
    ) {
        self.provider = provider
        self.noticeStyle = noticeStyle
        self.storeCountryCode = storeCountryCode
        self.outcome = outcome
        self.ineligibilityReason = ineligibilityReason
        self.errorMessage = errorMessage
        self.hasAcquisitionToken = hasAcquisitionToken
        self.hasServicesToken = hasServicesToken
        self.storefrontUnknown = storefrontUnknown
        self.tokenFetchTimedOut = tokenFetchTimedOut
    }

    var name: String { "external_purchase_notice_resolved" }
    var tags: Set<HeliumObservabilityTag> { [.webCheckout] }
    var properties: [String: Any] {
        var p: [String: Any] = [
            "provider": provider,
            "noticeStyle": noticeStyle,
            "outcome": outcome.rawValue,
            "hasAcquisitionToken": hasAcquisitionToken,
            "hasServicesToken": hasServicesToken,
        ]
        if let storeCountryCode { p["storeCountryCode"] = storeCountryCode }
        if let ineligibilityReason { p["ineligibilityReason"] = ineligibilityReason }
        if let msg = truncatedForObservability(errorMessage) { p["errorMessage"] = msg }
        if storefrontUnknown { p["storefrontUnknown"] = true }
        if tokenFetchTimedOut { p["tokenFetchTimedOut"] = true }
        return p
    }
}

enum ExternalPurchaseTokenRegistrationOutcomeKind: String {
    case succeeded, dropped
    case queuedRetry = "queued_retry"
}

struct ExternalPurchaseTokenRegistrationCompleted: HeliumObservabilityEvent {
    let tokenType: ExternalPurchaseTokenType
    let outcome: ExternalPurchaseTokenRegistrationOutcomeKind
    let httpStatus: Int?
    let isRetry: Bool
    let transactionIdCount: Int

    var name: String { "external_purchase_token_registration_completed" }
    var tags: Set<HeliumObservabilityTag> { [.webCheckout] }
    var properties: [String: Any] {
        var p: [String: Any] = [
            "tokenType": tokenType.rawValue,
            "outcome": outcome.rawValue,
            "isRetry": isRetry,
            "transactionIdCount": transactionIdCount,
        ]
        if let httpStatus { p["httpStatus"] = httpStatus }
        return p
    }
}

struct WebCheckoutFlowStarted: HeliumObservabilityEvent {
    let provider: String
    let productKey: String

    var name: String { "web_checkout_flow_started" }
    var tags: Set<HeliumObservabilityTag> { [.webCheckout] }
    var properties: [String: Any] {
        ["provider": provider, "productKey": productKey]
    }
}

struct WebCheckoutFlowResolved: HeliumObservabilityEvent {
    let provider: String
    let productKey: String
    let outcome: WebCheckoutFlowOutcomeKind
    let errorClass: String?
    let errorMessage: String?
    let totalDurationMs: Int

    var name: String { "web_checkout_flow_resolved" }
    var tags: Set<HeliumObservabilityTag> { [.webCheckout] }
    var properties: [String: Any] {
        var p: [String: Any] = [
            "provider": provider,
            "productKey": productKey,
            "outcome": outcome.rawValue,
            "totalDurationMs": totalDurationMs,
        ]
        if let errorClass { p["errorClass"] = errorClass }
        if let msg = truncatedForObservability(errorMessage) { p["errorMessage"] = msg }
        return p
    }
}

struct WebCheckoutBrowserOpenAttempted: HeliumObservabilityEvent {
    let provider: String
    let success: Bool
    let browserStyle: String

    var name: String { "web_checkout_browser_open_attempted" }
    var tags: Set<HeliumObservabilityTag> { [.webCheckout] }
    var properties: [String: Any] {
        ["provider": provider, "success": success, "browserStyle": browserStyle]
    }
}

/// How a paywall link was requested: the paywall's explicit navigate action, or a tapped
/// HTML anchor. Only navigate links may open in-app.
enum PaywallLinkSource: String {
    case navigate, anchor
}

/// A link in paywall content was handed off to an in-app browser
/// (`SFSafariViewController`) or an external app — in-app when the source is navigate,
/// `openPaywallLinksInApp` is enabled, and the URL is a web URL; external otherwise
/// (including non-web schemes like `mailto:` and `tel:`). The reported URL is
/// cut at its query/fragment, which can carry user data.
struct PaywallLinkOpenAttempted: HeliumObservabilityEvent {
    let source: PaywallLinkSource
    let openedInApp: Bool
    let success: Bool
    let scheme: String?
    let url: String?

    var name: String { "paywall_link_open_attempted" }
    var tags: Set<HeliumObservabilityTag> { [.paywallRuntime] }
    var properties: [String: Any] {
        var p: [String: Any] = ["source": source.rawValue, "openedInApp": openedInApp, "success": success]
        if let scheme { p["scheme"] = scheme }
        if let url { p["url"] = url }
        return p
    }
}

struct WebCheckoutRedirectReceived: HeliumObservabilityEvent {
    let provider: String
    let redirectKind: String
    let msSinceOpen: Int?
    let observationCount: Int
    let browserStyle: String

    var name: String { "web_checkout_redirect_received" }
    var tags: Set<HeliumObservabilityTag> { [.webCheckout] }
    var properties: [String: Any] {
        var p: [String: Any] = [
            "provider": provider,
            "redirectKind": redirectKind,
            "observationCount": observationCount,
            "browserStyle": browserStyle,
        ]
        if let msSinceOpen { p["msSinceOpen"] = msSinceOpen }
        return p
    }
}

enum WebCheckoutPurchaseDetectionSource: String {
    case foregroundObserver, successRedirect
}

struct WebCheckoutPurchaseDetected: HeliumObservabilityEvent {
    let provider: String
    let productId: String
    let source: WebCheckoutPurchaseDetectionSource
    let retryAttempt: Int
    let msSinceOpen: Int?
    let wasRestore: Bool
    let browserStyle: String

    var name: String { "web_checkout_purchase_detected" }
    var tags: Set<HeliumObservabilityTag> { [.webCheckout] }
    var properties: [String: Any] {
        var p: [String: Any] = [
            "provider": provider,
            "productId": productId,
            "source": source.rawValue,
            "retryAttempt": retryAttempt,
            "wasRestore": wasRestore,
            "browserStyle": browserStyle,
        ]
        if let msSinceOpen { p["msSinceOpen"] = msSinceOpen }
        return p
    }
}

struct WebCheckoutPurchaseCheckExhausted: HeliumObservabilityEvent {
    let provider: String
    let retries: Int
    let msSinceOpen: Int?
    let fromSuccessRedirect: Bool
    let browserStyle: String

    var name: String { "web_checkout_purchase_check_exhausted" }
    var tags: Set<HeliumObservabilityTag> { [.webCheckout] }
    var properties: [String: Any] {
        var p: [String: Any] = [
            "provider": provider,
            "retries": retries,
            "fromSuccessRedirect": fromSuccessRedirect,
            "browserStyle": browserStyle,
        ]
        if let msSinceOpen { p["msSinceOpen"] = msSinceOpen }
        return p
    }
}

// MARK: - Web Apple Pay

/// Result of running Apple Pay's web API on the origin external web checkout is served
/// from. `deviceCanMakePayments` is the native PassKit answer, which stays true on a
/// device with an empty Wallet, so the two together separate "no Apple Pay here" from
/// "Apple Pay but nothing to pay with".
struct WebApplePayProbeCompleted: HeliumObservabilityEvent {
    let readiness: WebApplePayReadiness
    let durationMs: Int
    let timedOut: Bool
    let failureReason: String?
    let deviceCanMakePayments: Bool
    /// How long the launch request was held waiting on a measurement, absent when it was
    /// not held at all. Capped by the launch wait budget, so it is below `durationMs`
    /// whenever the probe outlived the launch that started it.
    let launchWaitMs: Int?
    /// Readiness served from the persisted cache while this probe ran, if any, and whether
    /// it matched what the probe then measured.
    let servedFromCache: String?
    let cacheWasCorrect: Bool?

    var name: String { "web_apple_pay_probe_completed" }
    var tags: Set<HeliumObservabilityTag> { [.webCheckout] }
    var properties: [String: Any] {
        var p: [String: Any] = [
            "readiness": readiness.rawValue,
            "durationMs": durationMs,
            "timedOut": timedOut,
            "deviceCanMakePayments": deviceCanMakePayments,
            "cacheHit": servedFromCache != nil,
        ]
        if let reason = truncatedForObservability(failureReason) { p["failureReason"] = reason }
        if let launchWaitMs { p["launchWaitMs"] = launchWaitMs }
        if let servedFromCache { p["servedFromCache"] = servedFromCache }
        if let cacheWasCorrect { p["cacheWasCorrect"] = cacheWasCorrect }
        return p
    }
}

// MARK: - Paywall webview render

enum PaywallJSErrorOutcome: String {
    /// Screen confirmed blank; routed into the load ladder.
    case fatalBlankScreen
    /// Content was visible, or the error came too late to act on.
    case benign
    /// Probe failed; treated as content so a working paywall is never replaced.
    case probeInconclusive
    /// The probe was abandoned mid-flight — the load attempt changed underneath it.
    case abandoned
}

/// An uncaught error or unhandled rejection in a paywall bundle. Emitted for
/// every report so broken bundles are queryable even when nothing went blank.
struct PaywallJSErrorDetected: HeliumObservabilityEvent {
    let source: String
    let errorMessage: String?
    let errorStack: String?
    let loadAttempt: String
    let outcome: PaywallJSErrorOutcome
    let msSinceLoadStart: Int?

    var name: String { "paywall_js_error_detected" }
    var tags: Set<HeliumObservabilityTag> { [.paywallRuntime, .anomaly] }
    var properties: [String: Any] {
        var p: [String: Any] = [
            "source": source,
            "loadAttempt": loadAttempt,
            "outcome": outcome.rawValue,
        ]
        if let m = truncatedForObservability(errorMessage) { p["errorMessage"] = m }
        if let s = truncatedForObservability(errorStack, maxLength: 1000) { p["errorStack"] = s }
        if let msSinceLoadStart { p["msSinceLoadStart"] = msSinceLoadStart }
        return p
    }
}

struct PaywallWebProcessTerminated: HeliumObservabilityEvent {
    let loadAttempt: String
    let wasContentLoaded: Bool
    let recovery: ProcessTerminationRecovery
    let reloadCount: Int

    var name: String { "paywall_web_process_terminated" }
    var tags: Set<HeliumObservabilityTag> { [.paywallRuntime, .anomaly] }
    var properties: [String: Any] {
        [
            "loadAttempt": loadAttempt,
            "wasContentLoaded": wasContentLoaded,
            "recovery": recovery.rawValue,
            "reloadCount": reloadCount,
        ]
    }
}

struct PaywallWebProcessRecovered: HeliumObservabilityEvent {
    let reloadCount: Int
    let msSinceReloadStart: Int

    var name: String { "paywall_web_process_recovered" }
    var tags: Set<HeliumObservabilityTag> { [.paywallRuntime] }
    var properties: [String: Any] {
        ["reloadCount": reloadCount, "msSinceReloadStart": msSinceReloadStart]
    }
}

/// The paywall webview freezes the fully assembled traits at display time, and that
/// always runs before a purchase can be triggered. A miss at purchase time therefore
/// means that invariant broke, so the traits get reconstructed as a safety net (some
/// traits over none) and this event flags the defect for investigation.
struct PaywallTraitsFreezeMissingAtMakePurchase: HeliumObservabilityEvent {
    let productId: String

    var name: String { "paywall_traits_freeze_missing_at_make_purchase" }
    var tags: Set<HeliumObservabilityTag> { [.paywallRuntime, .anomaly] }
    var properties: [String: Any] {
        ["productId": productId]
    }
}

/// Emitted when an embedded `HeliumPaywall` opens with `.manual` dismissal; its presence is the
/// signal, as automatic opens emit nothing.
struct EmbeddedPaywallManualDismissalEnabled: HeliumObservabilityEvent {
    var name: String { "embedded_paywall_manual_dismissal_enabled" }
    var tags: Set<HeliumObservabilityTag> { [.presentation, .config] }
    var properties: [String: Any] { [:] }
}

/// Reports the fallback bundle an app ships. The event's presence in the stream is
/// itself the "this app has fallbacks configured" signal, so it is only emitted when
/// a bundle was found and parsed.
///
/// A trigger maps to nil when it has no resolved paywall. Such triggers count toward
/// `triggerCount` but are absent from `triggerPaywallUUIDs`, so the two can disagree.
struct FallbackPaywallsConfigured: HeliumObservabilityEvent {
    let generatedAt: String?
    let organizationID: String?
    let triggerToPaywallUUID: [String: String?]

    var name: String { "fallback_paywalls_configured" }
    var tags: Set<HeliumObservabilityTag> { [.fallback, .config, .lifecycle] }
    var properties: [String: Any] {
        let resolvedUUIDs = triggerToPaywallUUID.compactMapValues { $0 }
        var p: [String: Any] = [
            "triggerCount": triggerToPaywallUUID.count,
            "triggerPaywallUUIDs": resolvedUUIDs,
        ]
        if let generatedAt { p["generatedAt"] = generatedAt }
        if let organizationID { p["organizationId"] = organizationID }
        // Surfaced separately so consumers don't need to know the per-platform
        // default trigger name; the enriched `platform` property disambiguates.
        if let defaultUUID = resolvedUUIDs[HeliumFallbackViewManager.defaultFallbackTrigger] {
            p["defaultPaywallUUID"] = defaultUUID
        }
        return p
    }
}

enum StoreRecheckDelegateResult: String {
    case failed, cancelled
}

enum StoreRecheckBaselineState: String {
    case transactionFound, noTransaction, unverified, timedOut
}

enum StoreRecheckSkipReason: String {
    case simulatedPurchase, notAppStore, webCheckoutKey, cancelRecheckDisabled, baselineTimedOut, baselineUnverified
}

/// Emitted when a purchase delegate reports failed or cancelled, whether or not the SDK then
/// re-checked StoreKit (`skipReason` says why not). `recoveredTransactionId` is set when the App
/// Store had completed the purchase, and matches the `storeKitTransactionId` of the resulting
/// purchase success event.
struct PurchaseStoreRecheckCompleted: HeliumObservabilityEvent {
    let productId: String
    let paymentProcessor: String
    let delegateResult: StoreRecheckDelegateResult
    let skipReason: StoreRecheckSkipReason?
    /// Nil when no baseline was taken, i.e. for simulated and non-App-Store purchases.
    let baselineState: StoreRecheckBaselineState?
    let baselineDurationMs: Int?
    let recheckDurationMs: Int?
    let recheckTimedOut: Bool
    let recoveredTransactionId: String?

    var name: String { "purchase_store_recheck_completed" }
    var tags: Set<HeliumObservabilityTag> { [.entitlements] }
    var properties: [String: Any] {
        var p: [String: Any] = [
            "productId": productId,
            "paymentProcessor": paymentProcessor,
            "delegateResult": delegateResult.rawValue,
            "recheckState": skipReason == nil ? "ran" : "skipped",
            "recheckTimedOut": recheckTimedOut,
            "recovered": recoveredTransactionId != nil,
        ]
        if let skipReason { p["skipReason"] = skipReason.rawValue }
        if let baselineState { p["baselineState"] = baselineState.rawValue }
        if let baselineDurationMs { p["baselineDurationMs"] = baselineDurationMs }
        if let recheckDurationMs { p["recheckDurationMs"] = recheckDurationMs }
        if let recoveredTransactionId { p["recoveredTransactionId"] = recoveredTransactionId }
        return p
    }
}
