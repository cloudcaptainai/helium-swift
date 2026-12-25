import Foundation
import UIKit

/// Which browser an External Web Checkout URL opens in, and how, sent by the server per
/// paywall. Unrelated to `HeliumPresentationStyle`, which animates the paywall itself.
///
/// Raw values are the wire vocabulary, so they are fixed once a dashboard emits them.
/// Only `.externalBrowser` hands the user off to their default browser as the external
/// purchase link entitlement expects; the Safari styles keep checkout inside the app.
public enum WebCheckoutBrowserStyle: String, Codable, Sendable {
    case externalBrowser
    /// `SFSafariViewController` as a page sheet over the paywall.
    case safariSheet
    /// `SFSafariViewController` full screen.
    case safariFullScreen
    /// A `WKWebView` that opens full screen.
    case inAppWebView
}

/// What an in-app web checkout shows while its page loads. Does not apply to the
/// `.externalBrowser` ``WebCheckoutBrowserStyle``.
public enum InAppWebCheckoutLoadingCover {
    /// A loading spinner over the system background, following ``HeliumConfig/lightDarkModeOverride``.
    case standard
    /// Nothing over the page, so the browser paints white until the first byte arrives
    /// (in dark mode too). In the Safari styles, a page that fails to load also shows Safari's
    /// error page briefly as the browser closes.
    case disabled
    /// A loading spinner over this specified color. The spinner's color is black or white,
    /// whatever contrasts better. Should be opaque, since whatever is beneath shows through
    /// while the page loads.
    case color(UIColor)
}

extension InAppWebCheckoutLoadingCover {
    /// nil when disabled.
    var backgroundColor: UIColor? {
        switch self {
        case .standard: return .systemBackground
        case .disabled: return nil
        case .color(let color): return color
        }
    }

    /// nil keeps the spinner's own default.
    var spinnerColor: UIColor? {
        guard case .color(let background) = self else { return nil }
        return UIColor { traits in
            background.resolvedColor(with: traits).preferredContrastColor
        }
    }
}

extension KeyedDecodingContainer {
    /// A style this SDK version does not recognize is treated as unset rather than throwing,
    /// which would fail the entire paywall decode over one unknown string.
    func decodeIfPresent(
        _ type: WebCheckoutBrowserStyle.Type,
        forKey key: Key
    ) throws -> WebCheckoutBrowserStyle? {
        guard let rawValue = try? decodeIfPresent(String.self, forKey: key) else { return nil }
        return WebCheckoutBrowserStyle(rawValue: rawValue)
    }
}

/// Which of the configured checkout redirect URLs the user returned through.
public enum HeliumCheckoutRedirectType: String {
    case success
    case cancel
    case paymentFailure
}

// MARK: - URL Constants

enum WebCheckoutRedirect {
    /// Classifies an incoming URL forwarded via `Helium.shared.handleURL(_:)`.
    ///
    /// With a single configured redirect URL (the standard configuration), query
    /// params appended by our checkout flow determine the outcome; a matching URL
    /// with no query params at all means the user abandoned checkout, so it
    /// classifies as cancel. Legacy configs with distinct success and cancel URLs
    /// are matched by base URL alone, which is authoritative. Returns `nil` if the
    /// URL doesn't match, or if query params are present but inconclusive — those
    /// go to the didBecomeActive observer, which reconciles against real
    /// entitlement state.
    static func classify(_ url: URL) -> HeliumCheckoutRedirectType? {
        let matchesSuccess = matchesBase(url, configured: Helium.config.checkoutSuccessURL)
        let matchesCancel = matchesBase(url, configured: Helium.config.checkoutCancelURL)

        switch (matchesSuccess, matchesCancel) {
        case (false, false):
            return nil
        case (true, false):
            return .success
        case (false, true):
            return .cancel
        case (true, true):
            return classifyByQueryParams(url)
        }
    }

    private static func classifyByQueryParams(_ url: URL) -> HeliumCheckoutRedirectType? {
        let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? {
            queryItems.first(where: { $0.name == name })?.value
        }

        if let transactionId = value("transactionId"), !transactionId.isEmpty {
            return .success
        }
        if value("alreadySubscribed") == "true" {
            return .success
        }
        if let error = value("error"), !error.isEmpty {
            return .paymentFailure
        }
        if queryItems.isEmpty {
            return .cancel
        }
        return nil
    }

    private static func matchesBase(_ url: URL, configured: String?) -> Bool {
        guard let configured, let configuredURL = URL(string: configured) else { return false }
        guard url.scheme == configuredURL.scheme, url.host == configuredURL.host else { return false }

        let configPath = normalizedPath(configuredURL.path)
        let incomingPath = normalizedPath(url.path)

        // Stripe substitutes {CHECKOUT_SESSION_ID} in the URL server-side.
        // If the developer put the placeholder in the path, match the prefix up to it.
        if let marker = configPath.range(of: "{CHECKOUT_SESSION_ID}") {
            return incomingPath.hasPrefix(String(configPath[..<marker.lowerBound]))
        }
        return incomingPath == configPath
    }

    private static func normalizedPath(_ path: String) -> String {
        let value = path.isEmpty ? "/" : path
        guard value.count > 1, value.hasSuffix("/") else { return value }
        return String(value.dropLast())
    }
}

// MARK: - Payment Success Response

public struct PaymentSuccessResponse: Sendable {
    public let priceId: String?
    public let expiresAt: Date?
    public let transactionId: String?

    public init(priceId: String? = nil, expiresAt: Date? = nil, transactionId: String? = nil) {
        self.priceId = priceId
        self.expiresAt = expiresAt
        self.transactionId = transactionId
    }
}

// MARK: - API Response Types

public struct ExecutePurchaseResponse: Decodable {
    let subscriptionId: String?
    let subscriptionItemId: String?
    let productId: String?
    let priceId: String?
    let paymentIntentId: String?
    let status: String?
    let expiresAt: String?
    let requestId: String?

    /// Canonical transaction ID derivation — used by both execute-purchase and confirm-checkout flows.
    var transactionId: String? {
        subscriptionItemId ?? subscriptionId ?? paymentIntentId
    }

    public func toPaymentSuccessResponse() -> PaymentSuccessResponse {
        PaymentSuccessResponse(
            priceId: priceId,
            expiresAt: parseISODate(expiresAt),
            transactionId: transactionId
        )
    }
}

struct PortalSessionResponse: Decodable {
    let portalUrl: String?
    let customerId: String?
    let requestId: String?
}

struct UpdateCustomerMetadataResponse: Decodable {
    let customerId: String?
    let updated: Bool?
    let subscriptionsSyncStatus: String?
    let requestId: String?
}

struct PaddleCreateTransactionForPaywallResponse: Decodable {
    let transactionId: String
    let paddleCustomerId: String?
    let isKnownCustomer: Bool
    let requestId: String
    var banditTransactionData: Data? = nil

    enum CodingKeys: String, CodingKey {
        case transactionId
        case paddleCustomerId
        case isKnownCustomer
        case requestId
    }
}

// MARK: - Entitlement Response Types

struct PaymentEntitlementResponse: Codable, Sendable {
    let hasActiveEntitlement: Bool
    let subscriptions: [PaymentSubscriptionInfo]
    let customerId: String?
    let customerExists: Bool?
    let introOfferEligibility: IntroOfferEligibility?
}

struct IntroOfferEligibility: Codable, Sendable {
    let introOfferEligible: Bool
    let hasConsumedAnyTrial: Bool?
    let hasConsumedAnyDiscount: Bool?
}

// MARK: - Error Envelope

struct PaymentAPIErrorEnvelope: Decodable {
    let error: Body
    let meta: ResponseMeta?

    struct Body: Decodable {
        let type: String?
        let code: String?
        let detail: String?
        let documentationUrl: String?
    }
}

struct ResponseMeta: Decodable {
    let requestId: String?
}

// Stripe and Paddle don't use identical keys for the same concepts. Subscription start comes as
// `createdAt` from Stripe and `startedAt` from Paddle; trial end as `trialEnd` from Stripe and
// `trialEndsAt` from Paddle. Fields only one provider sends (e.g. Stripe `cancelAtPeriodEnd`/
// `productName`, Paddle `nextBilledAt`/`scheduledChange`) are simply nil for the other.
struct PaymentSubscriptionInfo: Codable, Sendable {
    let subscriptionId: String
    let productId: String
    let status: String
    let priceId: String?
    let productName: String?
    let productDescription: String?
    let createdAt: String?
    let startedAt: String?
    let currentPeriodEnd: String?
    let cancelAtPeriodEnd: Bool?
    let trialEnd: String?
    let trialEndsAt: String?

    var isActive: Bool {
        ["active", "trialing"].contains(status)
    }
}

// MARK: - Product Entitlement

/// A product entitlement with its subscription expiration date.
struct ProductEntitlement: Codable {
    let productId: String
    let priceId: String?
    /// When the subscription started. Nil for one-time purchases, or when the server omits it.
    let subscriptionStartedAt: Date?
    /// When the subscription period actually ends.
    /// Nil for one-time purchases (permanent entitlement).
    let subscriptionExpiresAt: Date?

    var isActive: Bool {
        guard let subscriptionExpiresAt else { return true }
        return Date() < subscriptionExpiresAt
    }

    var heliumProductId: String {
        if let priceId { return "\(productId):\(priceId)" }
        return productId
    }
}

struct PersistedPaymentEntitlements: Codable {
    let products: [ProductEntitlement]
}

// MARK: - Error

public enum HeliumPaymentAPIError: LocalizedError {
    case serverError(statusCode: Int, message: String)
    case invalidEndpoint(path: String)
    case checkoutSessionNotCompleted
    case notInitialized

    public var errorDescription: String? {
        switch self {
        case .serverError(let statusCode, let message):
            return "Helium Payment API error (\(statusCode)): \(message)"
        case .invalidEndpoint(let path):
            return "Invalid endpoint \(path)"
        case .checkoutSessionNotCompleted:
            return "Checkout session has not been completed"
        case .notInitialized:
            return "Helium has not been initialized. Call Helium.shared.initialize(apiKey:) before making payment API calls."
        }
    }
}

public enum PaddlePrefetchError: LocalizedError {
    case alreadyEntitled(code: String, message: String, existingSubscriptionId: String?)

    public var errorDescription: String? {
        switch self {
        case .alreadyEntitled(_, let message, _):
            return message
        }
    }
}

/// Raised when a purchase cannot be routed to any payment processor.
enum HeliumPaymentRoutingError: LocalizedError {
    /// A Paddle/Stripe composite product key absent from both server price maps.
    case unregisteredWebProductKey(String)

    var errorDescription: String? {
        switch self {
        case .unregisteredWebProductKey(let key):
            return "\(key) is not set up as a purchasable product on this paywall. Add it to the paywall's products in the Helium dashboard and republish, or remove it from the paywall."
        }
    }
}

enum WebCheckoutError: LocalizedError {
    case cannotPresentCheckout
    case checkoutURLsNotConfigured
    case invalidBaseURLForComponents
    case failedToCompressCtx
    case failedToAssembleEnrichedURL
    case failedToOpenEnrichedURL
    case webPaywallBundleUrlMissing
    case californiaBuyerBlocked(postalCode: String)
    case nonUSBuyerBlocked(countryCode: String?)
    case paddlePrefetchNotReady(priceIds: [String], failureReason: String? = nil)
    case externalPurchaseNotEligible(storeCountryCode: String?, reason: ExternalPurchaseIneligibilityReason)

    var errorDescription: String? {
        switch self {
        case .cannotPresentCheckout:
            return "Could not present the checkout view"
        case .checkoutURLsNotConfigured:
            return "Checkout redirect URL not configured. Call Helium.config.enableExternalWebCheckout(redirectURL:paymentProcessors:) before presenting a paywall."
        case .invalidBaseURLForComponents:
            return "Web paywall bundle URL could not be parsed into URLComponents."
        case .failedToCompressCtx:
            return "Failed to compress the ctx payload for the enriched checkout URL."
        case .failedToAssembleEnrichedURL:
            return "Failed to assemble the final enriched checkout URL from its components."
        case .failedToOpenEnrichedURL:
            return "Could not open enriched checkout URL in browser."
        case .webPaywallBundleUrlMissing:
            return "No web paywall bundle URL available for this paywall."
        case .californiaBuyerBlocked(let postalCode):
            return "Checkout not available for California buyers (detected ZIP \(postalCode))."
        case .nonUSBuyerBlocked(let countryCode):
            let country = countryCode.map { " (detected IP country \($0))" } ?? ""
            return "Paddle checkout is not available in this country\(country)."
        case .paddlePrefetchNotReady(let priceIds, let failureReason):
            let base = "Paddle prefetch did not complete successfully for priceIds: \(priceIds.joined(separator: ", "))."
            if let failureReason, !failureReason.isEmpty {
                return "\(base) \(failureReason)"
            }
            return base
        case .externalPurchaseNotEligible(let storeCountryCode, let reason):
            let country = storeCountryCode.map { " (storefront \($0))" } ?? ""
            return "External purchase link-out is not eligible\(country): \(reason.rawValue)."
        }
    }

    /// Stable case name for observability.
    var caseName: String {
        switch self {
        case .cannotPresentCheckout: return "cannotPresentCheckout"
        case .checkoutURLsNotConfigured: return "checkoutURLsNotConfigured"
        case .invalidBaseURLForComponents: return "invalidBaseURLForComponents"
        case .failedToCompressCtx: return "failedToCompressCtx"
        case .failedToAssembleEnrichedURL: return "failedToAssembleEnrichedURL"
        case .failedToOpenEnrichedURL: return "failedToOpenEnrichedURL"
        case .webPaywallBundleUrlMissing: return "webPaywallBundleUrlMissing"
        case .californiaBuyerBlocked: return "californiaBuyerBlocked"
        case .nonUSBuyerBlocked: return "nonUSBuyerBlocked"
        case .paddlePrefetchNotReady: return "paddlePrefetchNotReady"
        case .externalPurchaseNotEligible: return "externalPurchaseNotEligible"
        }
    }
}
