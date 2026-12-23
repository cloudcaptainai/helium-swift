import Foundation

/// Declaration of every server-driven feature flag the SDK understands.
///
/// The server delivers flags in the on-launch response's `featureFlags` map. Every
/// flag is off unless the server sends `true`.
enum HeliumFeatureFlag: String, CaseIterable {
    /// Gates the JS crash-detection path on a paywall: error-hook injection and with it
    /// probes and fallback recovery. Recovery from WebContent-process death runs regardless,
    /// and the telemetry for both stays unconditional.
    case jsCrashFallback

    /// Gates the SDK's California ip_geo ZIP block only. Off (default) blocks a
    /// CA-range postal; on lets the buyer reach the bundle's consent modal.
    case caConsentModalEnabled

    /// Gates emitting `customPaywallTraits` into the external web checkout ctx so a
    /// browser-opened paywall reads the same traits it would in-app. Off (default)
    /// omits the key while the web checkout bundle rolls out support for it.
    case webCheckoutPaywallTraits

    /// Gates the already-owned check across every offered Paddle and Stripe web price,
    /// and tap-time prefetch of the tapped Paddle price.
    case a2wAlreadyOwnedAllWebProducts

    /// Gates re-checking StoreKit after a purchase delegate reports cancelled. Off (default)
    /// reports the cancel immediately; failures are re-checked regardless.
    case storeRecheckAfterCancel

    /// Gates Apple's EU StoreKit `ExternalPurchaseCustomLink` disclosure sheet, token
    /// acquisition, and forced external-browser checkout for EU storefronts. Off (default)
    /// keeps existing web checkout behavior unchanged until an app rolls out Apple's EU
    /// external purchase entitlement.
    case euExternalPurchaseLinkOut
}

/// Immutable resolved view of the server's `featureFlags` map.
///
/// Coercion is strict: only JSON booleans count. Any other value (the string
/// `"true"`, numbers, null, structures) is logged and the flag stays off. Keys
/// the SDK doesn't declare are ignored.
struct HeliumFeatureFlags {
    private let resolved: [HeliumFeatureFlag: Bool]

    static let empty = HeliumFeatureFlags(resolved: [:])

    func isEnabled(_ flag: HeliumFeatureFlag) -> Bool {
        resolved[flag] ?? false
    }

    static func from(_ raw: JSON?) -> HeliumFeatureFlags {
        guard let dict = raw?.dictionary, !dict.isEmpty else { return .empty }
        var resolved: [HeliumFeatureFlag: Bool] = [:]
        for flag in HeliumFeatureFlag.allCases {
            guard let element = dict[flag.rawValue] else { continue }
            if element.type == .bool {
                resolved[flag] = element.boolValue
            } else {
                HeliumLogger.log(
                    .warn,
                    category: .config,
                    "Helium feature flag '\(flag.rawValue)' has non-boolean value (\(element)); treating it as off."
                )
            }
        }
        return HeliumFeatureFlags(resolved: resolved)
    }
}
