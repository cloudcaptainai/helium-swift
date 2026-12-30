import Foundation
import SwiftUI
import StoreKit

/// The main entry point for the Helium SDK.
///
/// - Latest docs: https://docs.tryhelium.com/sdk/quickstart-ios
public class Helium {
    init() {}
    
    @HeliumAtomic var controller: HeliumController?
    @HeliumAtomic private var initialized: Bool = false
    
    private func reset() {
        controller = nil
        initialized = false
        SdkApiCallTracker.shared.markReset()
    }
    
    public static let shared = Helium()
    public static let identify = HeliumIdentify()
    public static let config = HeliumConfig()
    public static let experiments = HeliumExperiments()
    public static let entitlements = HeliumEntitlements()
    public static let testing = HeliumTesting()
    @HeliumAtomic static var lastApiKeyUsed: String? = nil
    
    /// Initializes the Helium paywall system.
    /// - Set up user identification using Helium.identify, ideally before calling initialize().
    /// - Adjust Helium configuration using Helium.config, ideally before calling initialize().
    /// - Initialize as early as possible in your app’s lifecycle
    /// - Latest docs at https://docs.tryhelium.com/sdk/quickstart-ios
    ///
    /// - Parameters:
    ///   - apiKey: Your Helium API key from the dashboard https://app.tryhelium.com/profile
    ///
    public func initialize(
        apiKey: String
    ) {
        HeliumLogger.log(.info, category: .core, "Helium.initialize() called")
        let alreadyInitialized = _initialized.withValue { value in
            if value { return true }
            value = true
            return false
        }
        trackSdkApiCall(
            .initialize,
            initializeObservabilityProperties(ignoredAlreadyInitialized: alreadyInitialized),
            wasInitialized: alreadyInitialized
        )
        if alreadyInitialized {
            HeliumLogger.log(.warn, category: .core, "Helium already initialized, ignoring subsequent call. Use resetHelium if you need to initialize again.")
            return
        }
        SdkApiCallTracker.shared.markInitialized()

        ScreenInfoHelper.shared.warmUp()
        Task { await ApplePayHelper.shared.warmUp() }
        Task { _ = await ExternalPurchaseLinkManager.shared.refreshCustomLinkEligibility() }

        HeliumObservabilityManager.shared.setUp()

        // Start store country code fetch immediately
        _ = AppStoreCountryHelper.shared
        
        AppReceiptsHelper.shared.setUp()
        Helium.testing.lockWebCheckoutAccountForSession()
        
        HeliumFallbackViewManager.shared.setUpFallbackBundle()
        
        HeliumSdkConfig.shared.setInitializeConfig(
            purchaseDelegate: Helium.config.purchaseDelegate.delegateType,
            customAPIEndpoint: Helium.config.customAPIEndpoint
        )
        
        Helium.lastApiKeyUsed = apiKey
        Task { @MainActor in
            ExternalPurchaseTokenRegistrar.shared.start()
        }
        let fetchController = HeliumController(
            apiKey: apiKey
        )
        self.controller = fetchController
        fetchController.logInitializeEvent()
        fetchController.downloadConfig()
        
        Task {
            await WebViewManager.shared.preCreateFirstWebView()
        }

        Task {
            await HeliumEntitlementsManager.shared.configure()
            await HeliumTransactionManager.shared.configure()
        }
    }
    
    /// Presents a full-screen paywall for the specified trigger.
    ///
    /// You must have a trigger and workflow configured in the [Helium dashboard](https://app.tryhelium.com/workflows)
    /// in order to show a paywall.
    ///
    /// - Tip: Create a unique trigger for each location a paywall can show in your app (for example, `"onboarding"` and `"settings"`).
    ///   This gives you more flexibility with paywall variation and experiments, letting you take full advantage of Helium.
    ///
    /// - Parameters:
    ///   - trigger: The trigger configured in the Helium dashboard.
    ///   - config: Optional configuration for this paywall presentation. Defaults to `PaywallPresentationConfig()`.
    ///   - eventHandlers: Optional event handlers for paywall lifecycle events.
    ///   - onEntitled: (Optional) Called with the entitling event upon purchase success (`.purchased`), purchase restore (`.restored`),
    ///    or a purchase attempt resolving to an existing entitlement (`.alreadyEntitled`) — in these cases it is called when the paywall closes.
    ///    If you set `dontShowIfAlreadyEntitled` to true, this handler is also called immediately with `.skipped` when the paywall
    ///    is not shown to users who already have entitlement for a product in the paywall.
    ///   - onPaywallNotShown: Called if desired paywall and fallback paywall did not show for any reason.
    ///
    /// - Important: If user is already entitled and `config.dontShowIfAlreadyEntitled` is true,  `onEntitled` will be called if provided otherwise `onPaywallNotShown(.alreadyEntitled)` will be called.
    public func presentPaywall(
        trigger: String,
        config: PaywallPresentationConfig = PaywallPresentationConfig(),
        eventHandlers: PaywallEventHandlers? = nil,
        onEntitled: ((PaywallEntitledEvent) -> Void)? = nil,
        onPaywallNotShown: @escaping (PaywallNotShownReason) -> Void
    ) {
        presentPaywallFromEntryPoint(
            trigger: trigger,
            config: config,
            eventHandlers: eventHandlers,
            onEntitled: onEntitled,
            onPaywallNotShown: onPaywallNotShown,
            entryPoint: .presentPaywall
        )
    }

    private func presentPaywallFromEntryPoint(
        trigger: String,
        config: PaywallPresentationConfig,
        eventHandlers: PaywallEventHandlers?,
        onEntitled: ((PaywallEntitledEvent) -> Void)?,
        onPaywallNotShown: @escaping (PaywallNotShownReason) -> Void,
        entryPoint: SdkApiEntryPoint,
        deprecatedOverload: Bool = false
    ) {
        HeliumLogger.log(.info, category: .ui, "presentUpsell called", metadata: ["trigger": trigger])
        trackSdkApiCall(.presentPaywall, presentPaywallObservabilityProperties(
            trigger: trigger,
            config: config,
            entryPoint: entryPoint,
            deprecatedOverload: deprecatedOverload,
            hasEventHandlers: eventHandlers != nil,
            hasOnEntitled: onEntitled != nil,
            hasOnPaywallNotShown: true
        ))

        let presentationContext = PaywallPresentationContext(
            isPresentPaywall: true,
            config: config,
            eventHandlers: eventHandlers,
            onEntitled: onEntitled,
            onPaywallNotShown: onPaywallNotShown
        )
        if HeliumPaywallPresenter.shared.skipPaywallIfNeeded(trigger: trigger, presentationContext: presentationContext) {
            HeliumLogger.log(.debug, category: .ui, "Paywall skipped for trigger", metadata: ["trigger": trigger])
            return
        }

        HeliumPaywallPresenter.shared.presentUpsellWithLoadingBudget(trigger: trigger, presentationContext: presentationContext)
    }

    @available(*, deprecated, message: "Use onEntitled: ((PaywallEntitledEvent) -> Void) to receive the relevant purchase/restore/skip event.")
    public func presentPaywall(
        trigger: String,
        config: PaywallPresentationConfig = PaywallPresentationConfig(),
        eventHandlers: PaywallEventHandlers? = nil,
        onEntitled: @escaping () -> Void,
        onPaywallNotShown: @escaping (PaywallNotShownReason) -> Void
    ) {
        presentPaywallFromEntryPoint(
            trigger: trigger,
            config: config,
            eventHandlers: eventHandlers,
            onEntitled: { _ in onEntitled() },
            onPaywallNotShown: onPaywallNotShown,
            entryPoint: .presentPaywall,
            deprecatedOverload: true
        )
    }
    
    /// Hide the top-most paywall that was shown via presentPaywall, if any are currently displayed.
    ///
    /// Paywalls shown with `presentPaywall` hide themselves (for example after a purchase or when
    /// the user closes them), so a normal presentation flow does not need to call this.
    @discardableResult
    public func hidePaywall() -> Bool {
        let result = HeliumPaywallPresenter.shared.hideUpsell()
        trackSdkApiCall(.hidePaywall, ["result": result])
        return result
    }
    
    /// Hide all paywalls shown via ``presentPaywall()``, including any
    /// "second try" paywalls.
    ///
    /// Paywalls shown with `presentPaywall` hide themselves (for example after a purchase or when
    /// the user closes them), so a normal presentation flow does not need to call this.
    ///
    /// This does not dismiss `.heliumPaywall` modifier or embedded paywalls —
    /// those are driven by the host view's state (flip your `isPresented` binding
    /// or remove the view from the hierarchy).
    public func hideAllPaywalls() {
        HeliumPaywallPresenter.shared.hideAllUpsells()
        trackSdkApiCall(.hideAllPaywalls)
    }
    
    /// Checks whether a paywall can be displayed for the given trigger without actually presenting it.
    ///
    /// In most cases you don't need this — ``presentPaywall()`` already handles availability checks and fallback logic for you.
    ///
    /// - Parameter trigger: The trigger configured in the Helium dashboard.
    /// - Returns: A ``CanShowPaywallResult`` indicating whether a paywall can show, whether it would be a fallback, and the reason if it is not ready to be shown.
    ///
    /// - Note: This does not account for entitlement status or targeting holdouts. A result of `canShow == true` means the paywall content is available, not that it will necessarily be presented to the user.
    public func canShowPaywallFor(trigger: String) -> CanShowPaywallResult {
        let upsellResult = HeliumPaywallPresenter.shared.upsellViewResultFor(
            trigger: trigger, presentationContext: PaywallPresentationContext.empty)
        
        let canShow = upsellResult.viewAndSession?.view != nil
        let result = CanShowPaywallResult(
            canShow: canShow,
            isFallback: canShow ? upsellResult.isFallback : nil,
            paywallUnavailableReason: upsellResult.fallbackReason
        )
        trackSdkApiCall(.canShowPaywallFor, canShowPaywallObservabilityProperties(trigger: trigger, result: result))
        return result
    }
    
    /// Returns metadata about the paywall configured for a given trigger.
    ///
    /// Requires that paywalls have finished downloading (see ``paywallsLoaded()``).
    ///
    /// - Parameter trigger: The trigger configured in the Helium dashboard.
    /// - Returns: A ``PaywallInfo`` containing the paywall template name and whether it should show, or `nil` if paywalls haven't loaded or no paywall is configured for this trigger.
    public func getPaywallInfo(trigger: String) -> PaywallInfo? {
        let info = fetchedPaywallInfo(trigger: trigger)
        trackSdkApiCall(.getPaywallInfo, paywallInfoObservabilityProperties(trigger: trigger, info: info))
        return info
    }

    func fetchedPaywallInfo(trigger: String) -> PaywallInfo? {
        if !paywallsLoaded() {
            return nil
        }
        guard let paywallInfo = HeliumFetchedConfigManager.shared.getPaywallInfoForTrigger(trigger) else {
            return nil
        }
        return PaywallInfo(paywallTemplateName: paywallInfo.paywallTemplateName, shouldShow: paywallInfo.shouldShow ?? true)
    }
    
    /// Returns `true` if the Helium configuration has been successfully downloaded and paywalls are ready to present.
    public func paywallsLoaded() -> Bool {
        if case .downloadSuccess = HeliumFetchedConfigManager.shared.downloadStatus {
            return true;
        }
        return false;
    }
    
    /// Returns the current download status of the Helium paywall configuration.
    ///
    /// - SeeAlso: ``paywallsLoaded()``
    public func getDownloadStatus() -> HeliumFetchedConfigStatus {
        return HeliumFetchedConfigManager.shared.downloadStatus
    }

    /// Returns the identifiers that locate this user, session and configuration in Helium's
    /// systems, together with app and SDK facts. Attach the fields to your own feedback payload,
    /// or drop ``HeliumDiagnosticInfo/report`` into a support email, so Helium support can find
    /// what happened on this device.
    ///
    /// The returned snapshot and its `report` string contain account and payment-provider
    /// identifiers (`userId`, `appAccountToken`, `revenueCatAppUserId`, `paddleCustomerId`,
    /// `stripeCustomerId`, `organizationId`); only share them in private support channels.
    ///
    /// Available on every build, and before `initialize`; config fields are then empty and
    /// `configStatus` reports the config as not downloaded yet.
    public func getDiagnosticInfo() -> HeliumDiagnosticInfo {
        let info = HeliumDiagnosticInfo.live()
        trackSdkApiCall(.getDiagnosticInfo, [
            "hasUserId": info.userId != nil,
            "configStatus": info.configStatus,
        ])
        return info
    }

    /// Add a listener for all Helium events. Listeners are stored weakly, so if you create a listener inline it may not be retained.
    public func addHeliumEventListener(_ listener: HeliumEventListener) {
        trackSdkApiCall(.addHeliumEventListener)
        HeliumEventListeners.shared.addListener(listener)
    }
    
    /// Remove a specific Helium event listener.
    public func removeHeliumEventListener(_ listener: HeliumEventListener) {
        trackSdkApiCall(.removeHeliumEventListener)
        HeliumEventListeners.shared.removeListener(listener)
    }
    
    /// Remove all Helium event listeners.
    public func removeAllHeliumEventListeners() {
        trackSdkApiCall(.removeAllHeliumEventListeners)
        HeliumEventListeners.shared.removeAllListeners()
    }
    
    /// - Parameter url: Pass in a url like "helium-test://helium-test?trigger=trigger_name" or "helium-test://helium-test?puid=paywall_uuid"
    /// - Returns: Whether the deep link was handled.
    @available(*, deprecated, message: "Deep link handling is being replaced with paywall previews.")
    @discardableResult
    public func handleDeepLink(_ url: URL?) -> Bool {
        let handled = url.map(handleTestDeepLink) ?? false
        trackSdkApiCall(.handleDeepLink, handleDeepLinkObservabilityProperties(url: url, handled: handled))
        return handled
    }

    private func handleTestDeepLink(_ url: URL) -> Bool {
        // Only "test paywall" deep links handled at this time.
        guard url.host == "helium-test" else {
            return false
        }
        
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let queryItems = components.queryItems else {
            HeliumLogger.log(.warn, category: .core, "handleDeepLink - Invalid test URL format", metadata: ["url": url.absoluteString])
            return false
        }

        var triggerValue = queryItems.first(where: { $0.name == "trigger" })?.value
        let paywallUUID = queryItems.first(where: { $0.name == "puid" })?.value

        if triggerValue == nil && paywallUUID == nil {
            HeliumLogger.log(.warn, category: .core, "handleDeepLink - Test URL needs 'trigger' or 'puid'", metadata: ["url": url.absoluteString])
            return false
        }

        // Do not show fallbacks... check to see if the needed bundle is available
        if !paywallsLoaded() {
            HeliumLogger.log(.warn, category: .core, "handleDeepLink - Helium has not completed initialization")
            return false
        }

        if let paywallUUID, triggerValue == nil {
            triggerValue = HeliumFetchedConfigManager.shared.getTriggerFromPaywallUuid(paywallUUID)
            if triggerValue == nil {
                HeliumLogger.log(.warn, category: .core, "handleDeepLink - Could not find trigger for paywall UUID", metadata: ["uuid": paywallUUID])
            }
        }

        guard let trigger = triggerValue else {
            return false
        }

        if fetchedPaywallInfo(trigger: trigger) == nil {
            HeliumLogger.log(.warn, category: .core, "handleDeepLink - Bundle not available for trigger", metadata: ["trigger": trigger])
            return false
        }
        
        // hide any existing upsells
        HeliumPaywallPresenter.shared.hideAllUpsells()
        
        HeliumLogger.log(.info, category: .core, "handleDeepLink - Presenting paywall for trigger", metadata: ["trigger": trigger])
        presentPaywallFromEntryPoint(
            trigger: trigger,
            config: PaywallPresentationConfig(dontShowIfAlreadyEntitled: false),
            eventHandlers: nil,
            onEntitled: nil,
            onPaywallNotShown: { reason in
                HeliumLogger.log(.info, category: .core, "handleDeepLink - Could not show paywall", metadata: ["reason": reason.description])
            },
            entryPoint: .deepLink
        )
        return true
    }
    
    /// Reset Helium entirely so you can call initialize again. Only for advanced use cases.
    ///
    /// - Parameters:
    ///   - clearUserId: Whether to clear custom user ID. Defaults to `false`.
    ///   - clearUserTraits: Whether to clear user traits set via `Helium.identify`. Defaults to `true`.
    ///   - clearHeliumEventListeners: Whether to remove all event listeners. Defaults to `false`.
    ///   - clearExperimentAllocations: Whether to clear experiment allocations. Defaults to `false`.
    ///   - clearCachedPaywalls: Whether to clear cached paywall bundle files from disk. Defaults to `false`.
    ///   - autoInitialize: If `true`, automatically re-initializes Helium with the last used API key after the reset completes.
    ///   - onComplete: Called when the reset has completed. If `autoInitialize` is true, `onComplete` will be called once Helium.shared.initialize has kicked
    ///   off.
    public static func resetHelium(
        clearUserId: Bool = false,
        clearUserTraits: Bool = true,
        clearHeliumEventListeners: Bool = false,
        clearExperimentAllocations: Bool = false,
        clearCachedPaywalls: Bool = false,
        autoInitialize: Bool = false,
        onComplete: (() -> Void)? = nil
    ) {
        trackSdkApiCall(.resetHelium, resetHeliumObservabilityProperties(
            clearUserId: clearUserId,
            clearUserTraits: clearUserTraits,
            clearHeliumEventListeners: clearHeliumEventListeners,
            clearExperimentAllocations: clearExperimentAllocations,
            clearCachedPaywalls: clearCachedPaywalls,
            autoInitialize: autoInitialize
        ))
        HeliumPaywallPresenter.shared.hideAllUpsells {
            if clearCachedPaywalls {
                HeliumAssetManager.shared.clearCache()
            }
            
            // Clear fetched configuration from memory
            HeliumFetchedConfigManager.reset()
            
            // Completely reset all fallback configurations
            HeliumFallbackViewManager.reset()
            
            if clearExperimentAllocations {
                ExperimentAllocationTracker.shared.reset()
            }
            
            let didClearUserId = clearUserId && HeliumIdentityManager.shared.getCustomUserId() != nil
            HeliumIdentityManager.reset(clearUserId: clearUserId, clearUserTraits: clearUserTraits)
            
            if clearHeliumEventListeners {
                HeliumEventListeners.shared.removeAllListeners()
            }
            
            Helium.shared.reset()
            
            if didClearUserId {
                HeliumEntitlementsManager.shared.clearWebEntitlements()
            }

            // Preserve StoreKit entitlements and the product, transaction, and bundle caches.
            
            if autoInitialize, let apiKey = Helium.lastApiKeyUsed {
                Helium.shared.initialize(apiKey: apiKey)
            }
            
            onComplete?()
        }
    }
    
    func isInitialized() -> Bool {
        return initialized
    }

    /// Marks the SDK as initialized without triggering side effects (config fetch, analytics, etc.).
    /// Accessible via @testable import for unit tests.
    func markInitializedForTesting() {
        initialized = true
    }
    
    @available(*, deprecated, message: "Use HeliumPaywall directly instead")
    public func upsellViewForTrigger(trigger: String, eventHandlers: PaywallEventHandlers? = nil, customPaywallTraits: HeliumUserTraits? = nil) -> AnyView? {
        let config = PaywallPresentationConfig(customPaywallTraits: customPaywallTraits)
        let presentationContext = PaywallPresentationContext(
            config: config,
            eventHandlers: eventHandlers,
            onEntitled: nil,
            onPaywallNotShown: nil
        )
        let view = HeliumPaywallPresenter.shared.upsellViewResultFor(
            trigger: trigger, presentationContext: presentationContext
        ).viewAndSession?.view
        trackSdkApiCall(.upsellViewForTrigger, upsellViewObservabilityProperties(
            trigger: trigger,
            customPaywallTraits: customPaywallTraits,
            hasEventHandlers: eventHandlers != nil,
            returnedView: view != nil
        ))
        return view
    }

    // MARK: - Stripe Checkout
    
    /// Creates a Stripe Customer Portal session and returns the portal URL.
    /// The host app can open this URL in a browser or in-app webview to let
    /// the user manage their subscriptions, payment methods, and invoices.
    ///
    /// - Parameter returnUrl: The URL Stripe redirects to after the user finishes in the portal.
    /// - Returns: The portal session URL.
    @available(*, deprecated, message: "Use getStripeCustomerId() and pass the ID to your server to generate a Stripe customer portal session instead.")
    public func createStripePortalSession(returnUrl: String) async throws -> URL {
        trackSdkApiCall(.createStripePortalSession)
        return try await StripeCheckoutManager.shared.createPortalSession(returnUrl: returnUrl)
    }

    /// Returns the Stripe customer ID for the current user, if one exists.
    ///
    /// Pass this ID to your server to generate a Stripe customer portal session,
    /// allowing the user to manage their subscriptions.
    ///
    /// - Returns: The Stripe customer ID, or `nil` if none has been assigned.
    public func getStripeCustomerId() async -> String? {
        let cachedId = HeliumIdentityManager.shared.getStripeCustomerId()
        trackSdkApiCall(.getStripeCustomerId, ["hadCachedId": cachedId != nil])
        if let cachedId {
            return cachedId
        }
        guard Helium.config.webCheckoutProcessors.contains(.stripe) else { return nil }
        await HeliumEntitlementsManager.shared.stripeEntitlementsSource.refreshIfNeeded()
        return HeliumIdentityManager.shared.getStripeCustomerId()
    }

    /// Clears any custom user ID you have set via `Helium.identify.userId` and associated Stripe entitlements.
    ///
    /// If a custom user ID was set (user was "logged in"), this returns the SDK to an anonymous user state.
    /// An anonymous user can have Stripe entitlements attached to it (for example via the
    /// device's app transaction ID), so a subsequent entitlement refresh may restore those entitlements.
    public func resetStripeEntitlements() {
        trackSdkApiCall(.resetStripeEntitlements)
        HeliumIdentityManager.shared.setCustomUserId(nil)
        HeliumEntitlementsManager.shared.stripeEntitlementsSource.clearEntitlements()
        HeliumIdentityManager.shared.setStripeCustomerId(nil)
    }
    
    // MARK: - Paddle Checkout

    /// Creates a Paddle Customer Portal session for the current user and returns the portal URL.
    /// The host app can open this URL in a browser or in-app webview to let
    /// the user manage their subscriptions.
    ///
    /// - Returns: The portal session URL.
    @available(*, deprecated, message: "Use getPaddleCustomerId() and pass the ID to your server to generate a Paddle customer portal session instead.")
    public func createPaddlePortalSession() async throws -> URL {
        trackSdkApiCall(.createPaddlePortalSession)
        return try await PaddleCheckoutManager.shared.createPortalSession()
    }

    /// Returns the Paddle customer ID for the current user, if one exists.
    ///
    /// Pass this ID to your server to generate a Paddle customer portal session,
    /// allowing the user to manage their subscriptions.
    ///
    /// - Returns: The Paddle customer ID, or `nil` if none has been assigned.
    public func getPaddleCustomerId() async -> String? {
        let cachedId = HeliumIdentityManager.shared.getPaddleCustomerId()
        trackSdkApiCall(.getPaddleCustomerId, ["hadCachedId": cachedId != nil])
        if let cachedId {
            return cachedId
        }
        guard Helium.config.webCheckoutProcessors.contains(.paddle) else { return nil }
        await HeliumEntitlementsManager.shared.paddleEntitlementsSource.refreshIfNeeded()
        return HeliumIdentityManager.shared.getPaddleCustomerId()
    }
    
    /// Clears any custom user ID you have set via `Helium.identify.userId` and associated Paddle entitlements.
    ///
    /// If a custom user ID was set (user was "logged in"), this returns the SDK to an anonymous user state.
    /// An anonymous user can have Paddle entitlements attached to it (for example via the
    /// device's app transaction ID), so a subsequent entitlement refresh may restore those entitlements.
    public func resetPaddleEntitlements() {
        trackSdkApiCall(.resetPaddleEntitlements)
        HeliumIdentityManager.shared.setCustomUserId(nil)
        HeliumEntitlementsManager.shared.paddleEntitlementsSource.clearEntitlements()
        HeliumIdentityManager.shared.setPaddleCustomerId(nil)
    }

    // MARK: - URL Handling

    /// Forward incoming deep links / universal links to Helium so the SDK can react to
    /// external web checkout redirects.
    ///
    /// This is not required, but encouraged for smoother post-purchase experience.
    ///
    /// Safe to call with unrelated URLs — returns `nil` if external web checkout is
    /// disabled or the URL does not match a redirect URL configured via
    /// ``HeliumConfig/enableExternalWebCheckout(redirectURL:paymentProcessors:)``.
    ///
    /// Call this from `.onOpenURL`, `SceneDelegate.scene(_:openURLContexts:)`, or
    /// `AppDelegate.application(_:open:options:)`.
    ///
    /// ## Example
    /// ```swift
    /// .onOpenURL { url in
    ///     if Helium.shared.handleURL(url) == nil {
    ///         // your own deep link handling
    ///     }
    /// }
    /// ```
    ///
    /// - Parameter url: The URL the host app received.
    /// - Returns: The matched redirect type when the URL is a Helium checkout redirect; otherwise `nil`.
    @discardableResult
    public func handleURL(_ url: URL) -> HeliumCheckoutRedirectType? {
        let webCheckoutEnabled = Helium.config.webCheckoutEnabled
        let redirectKind = webCheckoutEnabled ? WebCheckoutRedirect.classify(url) : nil
        trackSdkApiCall(.handleURL, handleURLObservabilityProperties(url: url, webCheckoutEnabled: webCheckoutEnabled, redirectKind: redirectKind))
        return routeCheckoutReturnURL(url, redirectKind: redirectKind)
    }

    @discardableResult
    func routeCheckoutReturnURL(_ url: URL) -> HeliumCheckoutRedirectType? {
        let redirectKind = Helium.config.webCheckoutEnabled ? WebCheckoutRedirect.classify(url) : nil
        return routeCheckoutReturnURL(url, redirectKind: redirectKind)
    }

    private func routeCheckoutReturnURL(_ url: URL, redirectKind: HeliumCheckoutRedirectType?) -> HeliumCheckoutRedirectType? {
        guard let redirectKind else {
            return nil
        }
        
        HeliumLogger.log(.debug, category: .core, "Handling return URL from external checkout.", metadata: [
            "type": redirectKind.rawValue,
            "url": url.absoluteString
        ])

        Task { @MainActor in
            await PaddleCheckoutManager.shared.handleExternalReturn(redirectKind: redirectKind)
            await StripeCheckoutManager.shared.handleExternalReturn(redirectKind: redirectKind)
        }
        return redirectKind
    }

}

/// The animation used when Helium presents a paywall.
public enum HeliumPresentationStyle: String, Codable, Sendable {
    /// Slides up from the bottom on entry and back down on exit. This is the standard iOS
    /// modal presentation.
    case slideUp

    /// Slides in from the trailing edge on entry and back out on exit, matching a navigation push.
    case slideLeft
}

/// Configuration options for presenting a paywall.
public struct PaywallPresentationConfig {
    var presentFromViewController: UIViewController?
    var customPaywallTraits: HeliumUserTraits?
    var dontShowIfAlreadyEntitled: Bool
    var presentationStyle: HeliumPresentationStyle?
    var loadingBudget: TimeInterval?

    /// Creates a new paywall presentation configuration.
    /// - Parameters:
    ///   - presentFromViewController: View controller to present from. Defaults to current top view controller. Ignored for `HeliumPaywall` embedded view and the `.heliumPaywall` modifier.
    ///   - customPaywallTraits: Custom traits to send to the paywall. Note that user traits are automatically included as paywall traits, as is "trigger". If duplicate keys
    ///   exist, the value from customPaywallTraits will be used.
    ///   - dontShowIfAlreadyEntitled: If `true`, the paywall is skipped when the user already has an active entitlement for a
    ///   product in the paywall. Defaults to `false`, which is right for most paywalls: user-initiated paywalls (e.g. "Upgrade
    ///   to Premium") and onboarding paywalls should almost always show, and entitled users can still use "Restore Purchases".
    ///   Enable it only where a paying user must never see a paywall, such as one presented automatically on app open. If your
    ///   app already tracks entitlement, keep it `false` and use your existing entitlement logic instead.
    ///   See https://docs.tryhelium.com/sdk/quickstart-ios#checking-subscription-status-%26-entitlements
    ///   - presentationStyle: Animation used to present the paywall. Defaults to `nil`, which lets your Helium dashboard
    ///   configuration decide (slide up if unconfigured). Setting this overrides the dashboard. Ignored for `HeliumPaywall`
    ///   embedded view and the `.heliumPaywall` modifier.
    ///   - loadingBudget: Maximum time (in seconds) to show loading state before switching to fallback logic. Use zero or negative to disable loading state. Defaults to `Helium.config.defaultLoadingBudget`.
    public init(
        presentFromViewController: UIViewController? = nil,
        customPaywallTraits: HeliumUserTraits? = nil,
        dontShowIfAlreadyEntitled: Bool = false,
        presentationStyle: HeliumPresentationStyle? = nil,
        loadingBudget: TimeInterval? = nil
    ) {
        self.presentFromViewController = presentFromViewController
        self.customPaywallTraits = customPaywallTraits
        self.dontShowIfAlreadyEntitled = dontShowIfAlreadyEntitled
        self.presentationStyle = presentationStyle
        self.loadingBudget = loadingBudget
    }
}

/// Configuration object for user identification settings.
/// Set properties on `Helium.identify` before calling `Helium.shared.initialize()`.
///
/// Example:
/// ```swift
/// Helium.identify.userId = "user-123"
/// Helium.identify.setUserTraits(HeliumUserTraits(["plan": "premium"]))
/// Helium.shared.initialize(apiKey: "your-api-key")
/// ```
public class HeliumIdentify {
    
    init() {}
    
    /// Your application's user ID for this user. Used for targeting and analytics.
    ///
    /// Set this before calling `Helium.shared.initialize()` for best results. Can also be updated after initialization.
    public var userId: String? {
        get {
            HeliumIdentityManager.shared.getCustomUserId()
        }
        set {
            let userIdChanged = newValue != HeliumIdentityManager.shared.getCustomUserId()
            trackSdkApiCall(.identitySetUserId, ["hasValue": newValue != nil, "changed": userIdChanged])
            if !userIdChanged && HeliumIdentityManager.shared.hasCustomUserId() {
                return
            }
            HeliumIdentityManager.shared.setCustomUserId(newValue)
            if newValue == nil && userIdChanged {
                HeliumEntitlementsManager.shared.clearWebEntitlements()
                Self.refreshWebEntitlementsAfterLogout()
            }
            if newValue != nil && userIdChanged {
                HeliumAnalyticsManager.shared.identify()
                
                // Sync Stripe/Paddle customer metadata if web checkout is configured
                if Helium.config.webCheckoutEnabled,
                   Helium.shared.isInitialized() {
                    let processors = Helium.config.webCheckoutProcessors
                    Task {
                        if processors.contains(.paddle) {
                            if HeliumIdentityManager.shared.getPaddleCustomerId() == nil {
                                await HeliumEntitlementsManager.shared.paddleEntitlementsSource.refreshEntitlements()
                            } else {
                                try? await PaddleCheckoutManager.shared.updateCustomerMetadata()
                            }
                        }
                        if processors.contains(.stripe) {
                            if HeliumIdentityManager.shared.getStripeCustomerId() == nil {
                                await HeliumEntitlementsManager.shared.stripeEntitlementsSource.refreshEntitlements()
                            } else {
                                try? await StripeCheckoutManager.shared.updateCustomerMetadata()
                            }
                        }
                    }
                }
            }
        }
    }

    private static func refreshWebEntitlementsAfterLogout() {
        guard Helium.config.webCheckoutEnabled, Helium.shared.isInitialized() else { return }
        let sources = HeliumEntitlementsManager.shared.enabledWebEntitlementsSources
        Task {
            for source in sources {
                guard Helium.config.webCheckoutEnabled, Helium.shared.isInitialized(),
                      HeliumIdentityManager.shared.getCustomUserId() == nil else { return }
                await source.refreshEntitlements()
            }
        }
    }
    
    /// Custom `appAccountToken` for StoreKit purchases. If not set, Helium will generate one automatically.
    ///
    /// Only set this if you use this value in App Store Server Notifications or your app makes non-Helium purchases with StoreKit.
    public var appAccountToken: UUID {
        get {
            HeliumIdentityManager.shared.appAttributionToken
        }
        set {
            trackSdkApiCall(.identitySetAppAccountToken)
            HeliumIdentityManager.shared.setCustomAppAccountToken(newValue)
        }
    }
    
    /// RevenueCat app user ID. Set this if you use RevenueCat alongside Helium to keep user identity in sync.
    ///
    /// Update this whenever the RevenueCat user ID changes (e.g., after login/logout).
    public var revenueCatAppUserId: String? {
        get {
            HeliumIdentityManager.shared.revenueCatAppUserId
        }
        set {
            trackSdkApiCall(.identitySetRevenueCatAppUserId, ["hasValue": newValue != nil])
            HeliumIdentityManager.shared.setRevenueCatAppUserId(newValue)
        }
    }
    
    /// An optional anonymous ID from your third-party analytics provider, sent alongside every Helium analytics event
    /// so you can correlate Helium data with your own analytics before `userId` is set.
    ///
    /// - Amplitude: pass device ID
    /// - Mixpanel: pass anonymous ID
    /// - PostHog: pass anonymous ID
    /// - Statsig: pass stable ID
    ///
    /// Set this before calling `Helium.shared.initialize()` for best results. Can also be updated after initialization.
    public var thirdPartyAnalyticsAnonymousId: String? {
        get {
            HeliumIdentityManager.shared.getThirdPartyAnalyticsAnonymousId()
        }
        set {
            trackSdkApiCall(.identitySetThirdPartyAnalyticsAnonymousId, ["hasValue": newValue != nil])
            HeliumIdentityManager.shared.setThirdPartyAnalyticsAnonymousId(newValue)
        }
    }

    /// Replaces all custom user traits with the provided traits. Used for audience targeting and analytics.
    ///
    /// Traits are persisted across app sessions. They are applied immediately for analytics, but paywall
    /// targeting is evaluated at initialization time. To use updated traits for targeting, reset Helium and initialize again.
    ///
    /// - Parameter traits: The new set of user traits.
    /// - SeeAlso: ``addUserTraits(_:)``
    public func setUserTraits(_ traits: HeliumUserTraits) {
        trackSdkApiCall(.identitySetUserTraits, userTraitsObservabilityProperties(traits, viaMap: false))
        HeliumIdentityManager.shared.setCustomUserTraits(traits)
    }
    /// Replaces all custom user traits with the provided dictionary.
    ///
    /// - Parameter traits: A dictionary of traits. Supports JSON-compatible types: String, Int, Double, Bool, Array, Dictionary.
    public func setUserTraits(_ traits: [String: Any]) {
        let userTraits = HeliumUserTraits(traits)
        trackSdkApiCall(.identitySetUserTraits, userTraitsObservabilityProperties(userTraits, viaMap: true))
        HeliumIdentityManager.shared.setCustomUserTraits(userTraits)
    }
    /// Merges the provided traits into the existing custom user traits, overwriting any matching keys.
    ///
    /// Traits are persisted across app sessions. They are applied immediately for analytics, but paywall
    /// targeting is evaluated at initialization time. To use updated traits for targeting, reset Helium and initialize again.
    ///
    /// - Parameter traits: The traits to add or update.
    /// - SeeAlso: ``setUserTraits(_:)``
    public func addUserTraits(_ traits: HeliumUserTraits) {
        trackSdkApiCall(.identityAddUserTraits, userTraitsObservabilityProperties(traits, viaMap: false))
        HeliumIdentityManager.shared.addToCustomUserTraits(traits)
    }
    /// Merges the provided dictionary into the existing custom user traits, overwriting any matching keys.
    ///
    /// - Parameter traits: A dictionary of traits. Supports JSON-compatible types: String, Int, Double, Bool, Array, Dictionary.
    public func addUserTraits(_ traits: [String: Any]) {
        let userTraits = HeliumUserTraits(traits)
        trackSdkApiCall(.identityAddUserTraits, userTraitsObservabilityProperties(userTraits, viaMap: true))
        HeliumIdentityManager.shared.addToCustomUserTraits(userTraits)
    }
    /// Returns the current custom user traits as a dictionary.
    ///
    /// - Note: Numeric values that were set as `Int` may be returned as `Double` after an app restart
    ///   due to JSON serialization. Use `as? Double` when reading numeric traits.
    public func getUserTraits() -> [String : Any] {
        HeliumIdentityManager.shared.getUserTraits().dictionaryRepresentation
    }
    
}

public class HeliumConfig {

    init() {}
    
    /// Sets the Helium SDK log level.
    ///
    /// Defaults to `.info` if DEBUG otherwise `.error`
    ///
    public var logLevel: HeliumLogLevel {
        get {
            HeliumLogger.getLogLevel()
        }
        set {
            HeliumLogger.setLogLevel(newValue)
        }
    }
    
    /// Adjust to RevenueCatDelegate() if using RevenueCat or if you want to handle your own purchase logic, create a custom implementation. You can also subclass
    /// StoreKitDelegate or RevenueCatDelegate for custom implementations.
    public var purchaseDelegate: HeliumPaywallDelegate = StoreKitDelegate()
    
    /// By default, Helium will look for a file named "helium-fallbacks.json". Override by setting this.
    /// See https://docs.tryhelium.com/guides/fallback-bundle
    public var customFallbacksURL: URL? = nil
    
    /// Set a custom Helium API endpoint to use. Only set this if told to do so by Helium.
    public var customAPIEndpoint: String? = nil
    
    /// Maximum time (in seconds) to show the loading state before displaying fallback.
    /// After this timeout, even if the paywall is still downloading, a fallback will be shown if available.
    /// A value of 0 or less will disable the loading state.
    public var defaultLoadingBudget: TimeInterval = 7.0
    
    /// Custom loading view to display while fetching paywall configuration.
    /// If nil, a default shimmer animation will be shown.
    /// Default: nil (uses default shimmer)
    public var defaultLoadingView: AnyView? = nil
    
    /// Sets the light/dark mode override for Helium paywalls.
    /// - Parameter mode: The desired appearance mode (.light, .dark, or .system)
    /// - Note: .system respects the device's current appearance setting (default)
    public var lightDarkModeOverride: HeliumLightDarkMode = .system
    
    /// Registers a third-party entitlements source.
    /// The entitlements manager will query this source alongside StoreKit using OR-logic.
    /// Set this before calling `Helium.shared.initialize()`.
    /// Note: if you set this, Helium will not handle Stripe entitlements for you.
    public var thirdPartyEntitlementsSource: ThirdPartyEntitlementsSource? = nil
    
    /// Adjust the text copy for the dialog that shows when a user attempts to restore purchases but does not have any to restore. You can also disable the dialog from showing.
    public let restorePurchasesDialog = RestorePurchaseConfig()

    /// Configuration for the dialog that shows when a web checkout (Paddle or Stripe) purchase attempt resolves as already owned because the user already owns the product.
    /// Typically you want to avoid reaching this state at all by checking entitlements before showing a paywall.
    /// You can disable this dialog and, if desired, present your own UI by listening for `PurchaseRestoredEvent` (its `restoreOrigin` is `.duringPurchase` for this case).
    public let webCheckoutAlreadyPurchasedDialogConfig = WebCheckoutAlreadyPurchasedConfig()
    
    /// Whether a diagnostic view may appear explaining why a paywall failed to display or was
    /// skipped. Defaults to `true`; set to `false` to turn it off entirely.
    ///
    /// The view can appear in DEBUG builds, and in TestFlight unless disabled from the Helium
    /// dashboard. Production users never see it.
    ///
    /// The view's "Do not show again" checkbox silences unprompted appearances per device via
    /// UserDefaults; deleting the app resets it.
    public var paywallNotShownDiagnosticDisplayEnabled: Bool = true

    /// Controls whether the triple-tap paywall previews gesture is enabled in DEBUG and TestFlight builds.
    ///
    /// Defaults to `true`.
    public var paywallPreviewsAutoEnabledInDevBuilds: Bool = true

    /// Opens http/https links that paywalls request via their navigate action in an in-app browser
    /// (`SFSafariViewController`) presented over the paywall, instead of in an external browser.
    ///
    /// Links with other schemes (e.g. `mailto:`, `tel:`, custom app schemes) always open
    /// externally, as does direct HTML navigation in paywall content.
    ///
    /// Defaults to `false`. Set to `true` to open navigate links in an in-app browser instead.
    public var openPaywallLinksInApp: Bool = false

    // MARK: - External Web Checkout Configuration

    /// What an in-app web checkout shows while its page loads. Read when checkout opens, so a
    /// change applies to the next one. Defaults to `.standard`.
    public var inAppWebCheckoutLoadingCover: InAppWebCheckoutLoadingCover = .standard

    /// Which External Web Checkout payment processors are enabled. Empty means disabled.
    @HeliumAtomic private(set) var webCheckoutProcessors: WebCheckoutProcessors = []

    /// True if any External Web Checkout payment processor is enabled.
    var webCheckoutEnabled: Bool { !webCheckoutProcessors.isEmpty }

    /// Custom success redirect URL for External Checkout Flow.
    @HeliumAtomic private(set) var checkoutSuccessURL: String? = nil

    /// Custom cancel redirect URL for External Checkout Flow.
    @HeliumAtomic private(set) var checkoutCancelURL: String? = nil

    /// Enables External Web Checkout Flow for any Paddle or Stripe products in your paywalls. If not enabled, paywalls with Paddle/Stripe products
    /// will not show. Your fallback paywall/s, if provided, will show instead.
    ///
    /// You must provide a redirect URL so Helium knows where to send the user back after checkout,
    /// whether it succeeded, was cancelled, or failed. If a user returns to the app manually
    /// without the redirect URL, then the SDK will look at the latest entitlement state to
    /// determine if a purchase was made.
    ///
    /// Register the URL as a deep link (custom scheme or universal link) and forward it to
    /// ``Helium/handleURL(_:)`` from your URL handler.
    ///
    /// - Parameters:
    ///   - redirectURL: The URL checkout redirects back to when the user is done.
    ///   - paymentProcessors: Which payment processors to enable. Paddle, Stripe, or both.
    public func enableExternalWebCheckout(
        redirectURL: String,
        paymentProcessors: WebCheckoutProcessors
    ) {
        let accepted: Bool
        if URL(string: redirectURL)?.scheme != nil {
            accepted = setExternalWebCheckout(successURL: redirectURL, cancelURL: redirectURL, paymentProcessors: paymentProcessors)
        } else {
            HeliumLogger.log(.error, category: .core, "enableExternalWebCheckout: invalid redirectURL. It must be a valid URL with a scheme (e.g. https://example.com or myapp://path).")
            accepted = false
        }
        trackSdkApiCall(.enableExternalWebCheckout, webCheckoutObservabilityProperties(
            processors: paymentProcessors,
            hasRedirectUrl: !redirectURL.isEmpty,
            accepted: accepted,
            deprecatedOverload: false
        ))
    }

    /// Enables External Web Checkout Flow with separate success and cancel URLs.
    ///
    /// Prefer ``enableExternalWebCheckout(redirectURL:paymentProcessors:)`` — a single redirect
    /// URL covers all checkout outcomes.
    @available(*, deprecated, message: "Use enableExternalWebCheckout(redirectURL:paymentProcessors:) instead. A single redirect URL covers success, cancel, and payment failure; the SDK determines the outcome itself.")
    public func enableExternalWebCheckout(
        successURL: String,
        cancelURL: String,
        paymentProcessors: WebCheckoutProcessors
    ) {
        let accepted: Bool
        if URL(string: successURL)?.scheme != nil, URL(string: cancelURL)?.scheme != nil {
            accepted = setExternalWebCheckout(successURL: successURL, cancelURL: cancelURL, paymentProcessors: paymentProcessors)
        } else {
            HeliumLogger.log(.error, category: .core, "enableExternalWebCheckout: invalid URLs provided. Both successURL and cancelURL must be valid URLs with a scheme (e.g. https://example.com or myapp://path).")
            accepted = false
        }
        trackSdkApiCall(.enableExternalWebCheckout, webCheckoutObservabilityProperties(
            processors: paymentProcessors,
            hasRedirectUrl: !successURL.isEmpty,
            accepted: accepted,
            deprecatedOverload: true
        ))
    }

    private func setExternalWebCheckout(
        successURL: String,
        cancelURL: String,
        paymentProcessors: WebCheckoutProcessors
    ) -> Bool {
        guard !paymentProcessors.isEmpty else {
            HeliumLogger.log(.error, category: .core, "enableExternalWebCheckout: paymentProcessors must not be empty. Pass .all, .paddle, or .stripe.")
            return false
        }
        checkoutSuccessURL = successURL
        checkoutCancelURL = cancelURL
        webCheckoutProcessors = paymentProcessors
        return true
    }

    /// Disables External Web Checkout Flow. Paywalls with Paddle or Stripe products
    /// will not show. Your fallback paywall/s, if provided, will show instead.
    /// NOTE - if you have existing Paddle/Stripe customers, Helium will attempt to continue respecting their entitlements but is
    /// not guaranteed to do so.
    public func disableExternalWebCheckout() {
        trackSdkApiCall(.disableExternalWebCheckout)
        webCheckoutProcessors = []
        checkoutSuccessURL = nil
        checkoutCancelURL = nil
    }

    /// Allows Web Checkout paywalls (Paddle/Stripe) to show even when no custom user ID
    /// has been set via `Helium.identify.userId`.
    ///
    /// By default, paywalls with Paddle or Stripe products will not show if user ID is not set.
    /// Your fallback paywall/s, if provided, will show instead.
    /// Set this to `true` if your app supports purchase-before-signup flows. Once `Helium.identify.userId`
    /// is set later, Helium will automatically link the Paddle/Stripe customer to that user ID.
    ///
    /// - Warning: Use with caution. If the user purchases via web checkout and your app never sets a
    ///   `userId` (or uninstalls the app before doing so), the purchase may be unrecoverable for that user.
    ///   Only enable this if your app has a clear path for the user to set
    ///   `Helium.identify.userId` post-purchase.
    ///
    /// Defaults to `false`.
    public var allowWebCheckoutWithoutUserId: Bool = false

    /// Measures whether Apple Pay reports a card it can pay with at the origin external web
    /// checkout is served from, and reports it to Helium so a workflow can target on it.
    ///
    /// The measurement is an optimization signal rather than a guarantee. It is taken in an
    /// offscreen web view owned by the app, not in the browser the user is handed off to, and
    /// the Wallet can change between the measurement and checkout.
    ///
    /// The first launch after install delays the config request by up to two seconds so the
    /// measurement can be reported; later launches report the stored measurement immediately
    /// and re-measure in the background. Nothing about presentation waits on it.
    ///
    /// Measured only when external web checkout is configured. Defaults to `true`. Set to
    /// `false` to stop measuring; the launch request then reports `unknown:notMeasured`.
    /// Apps that declare `WKAppBoundDomains` must list `bundles.clickthrough.to` for it to be
    /// measured; otherwise it reports `unknown:probeFailed`.
    public var enableWebApplePayReadiness: Bool = true

}

public class HeliumExperiments {
    init() {}
    
    /// Get experiment allocation info for a specific trigger
    ///
    /// - Parameter trigger: The trigger to get experiment info for
    /// - Returns: ExperimentInfo if the trigger has experiment data, nil otherwise
    ///
    /// ## Example Usage
    /// ```swift
    /// if let experimentInfo = Helium.experiments.infoForTrigger("onboarding") {
    ///     print("Experiment: \(experimentInfo.experimentName ?? "unknown")")
    ///     print("Variant: \(experimentInfo.chosenVariantDetails?.allocationIndex ?? 0)")
    /// }
    /// ```
    ///
    /// - SeeAlso: `ExperimentInfo`, `getHeliumExperimentInfo()`
    public func infoForTrigger(_ trigger: String) -> ExperimentInfo? {
        return HeliumFetchedConfigManager.shared.extractExperimentInfo(trigger: trigger)
    }
    
    /// Get all experiments this user has already been enrolled in, for which the experiment is running.
    ///
    /// Returns experiments that:
    /// - User has hit the trigger and been allocated
    /// - Experiment is currently running
    ///
    /// - Returns: Array of ExperimentInfo for active enrollments, or nil if there was an issue (e.g., SDK not initialized)
    ///
    /// ## Example Usage
    /// ```swift
    /// if let activeExperiments = Helium.experiments.enrolled() {
    ///     for experiment in activeExperiments {
    ///         print("Active: \(experiment.trigger) - \(experiment.experimentName ?? "unknown")")
    ///         print("Enrolled at: \(experiment.enrolledAt?.description ?? "unknown")")
    ///         print("Variant: \(experiment.chosenVariantDetails?.allocationName ?? "unknown")")
    ///     }
    /// }
    /// ```
    /// - SeeAlso: `allExperiments()`, `ExperimentInfo`, `ExperimentEnrollmentStatus`
    public func enrolled() -> [ExperimentInfo]? {
        guard HeliumFetchedConfigManager.shared.getConfig() != nil else {
            return nil
        }
        
        let triggers = HeliumFetchedConfigManager.shared.getFetchedTriggerNames()
        var activeExperiments: [ExperimentInfo] = []
        
        for trigger in triggers {
            if let experimentInfo = infoForTrigger(trigger),
               experimentInfo.enrollmentStatus == .activeEnrollment {
                if experimentInfo.enrolledTrigger == trigger {
                    // favor experiment with trigger where actually enrolled
                    // although technically they should be the same exact experiment data
                    activeExperiments.removeAll { $0.experimentId == experimentInfo.experimentId }
                }
                if !activeExperiments.contains(where: { $0.experimentId == experimentInfo.experimentId }) {
                    activeExperiments.append(experimentInfo)
                }
            }
        }
        
        return activeExperiments
    }
    
    /// Get all experiment info for this user (both predicted and active enrollments).
    ///
    /// - Returns: Array of all ExperimentInfo (predicted + active), or nil if there was an issue (e.g., SDK not initialized)
    ///
    /// ## Example Usage
    /// ```swift
    /// if let allExperiments = Helium.experiments.all() {
    ///     for experiment in allExperiments {
    ///         print("\(experiment.trigger): \(experiment.enrollmentStatus)")
    ///         if experiment.enrollmentStatus == .activeEnrollment {
    ///             print("  Enrolled at: \(experiment.enrolledAt?.description ?? "unknown")")
    ///         }
    ///     }
    /// }
    /// ```
    ///
    /// - SeeAlso: `enrolledExperiments()`, `ExperimentInfo`, `ExperimentEnrollmentStatus`
    public func all() -> [ExperimentInfo]? {
        guard HeliumFetchedConfigManager.shared.getConfig() != nil else {
            return nil
        }
        
        let triggers = HeliumFetchedConfigManager.shared.getFetchedTriggerNames()
        var allExperiments: [ExperimentInfo] = []
        
        for trigger in triggers {
            if let experimentInfo = infoForTrigger(trigger),
               experimentInfo.experimentId != nil && !experimentInfo.experimentId!.isEmpty {
                if experimentInfo.enrolledTrigger == trigger {
                    // favor experiment with trigger where actually enrolled
                    // although technically they should be the same exact experiment data
                    allExperiments.removeAll { $0.experimentId == experimentInfo.experimentId }
                }
                if !allExperiments.contains(where: { $0.experimentId == experimentInfo.experimentId }) {
                    allExperiments.append(experimentInfo)
                }
            }
        }
        
        return allExperiments
    }
}

public class HeliumEntitlements {
    init() {}
    
    /// Checks if the user has an active entitlement for any product attached to the paywall that will show for provided trigger.
    /// - Parameter trigger: Trigger that would be used to show the paywall.
    /// - Parameter considerAssociatedSubscriptions: If true, look at subscription groups associated with products in the paywall, otherwise just look at exact products in the paywall.
    /// - Returns: `true` if the user has bought one of the products on the paywall or is actively subscribed to a subscription group that includes one of the products. `false` if not. Returns `nil` if not known (i.e. the paywall is not downloaded yet).
    public func hasEntitlementForPaywall(
        trigger: String,
        considerAssociatedSubscriptions: Bool = false
    ) async -> Bool? {
        return await HeliumEntitlementsManager.shared.hasEntitlementForPaywall(trigger: trigger, considerAssociatedSubscriptions: considerAssociatedSubscriptions)
    }
    
    /// Checks if the user has any active subscription (auto-renewable or optionally non-renewing).
    /// - Parameter includeNonRenewing: Whether to include non-renewing subscriptions in the check (default: true)
    /// - Returns: `true` if the user has at least one active subscription, `false` otherwise
    public func hasAnyActiveSubscription(includeNonRenewing: Bool = true) async -> Bool {
        return await HeliumEntitlementsManager.shared.hasAnyActiveSubscription(includeNonRenewing: includeNonRenewing)
    }
    
    /// Checks if the user has any entitlement (any non-consumable purchase or subscription).
    /// - Returns: `true` if the user has at least one entitlement, `false` otherwise
    /// - Note: This method does not include consumable purchases
    public func hasAny() async -> Bool {
        return await HeliumEntitlementsManager.shared.hasAnyEntitlement()
    }
    
    /// Checks if the user has entitlement for this product (any non-consumable purchase or subscription).
    /// - Parameter productId: The product ID to check
    /// - Returns: `true` if the user has an active entitlement for the product, `false` otherwise
    /// - Note: This method does not work for consumable purchases
    public func hasActiveEntitlementFor(productId: String) async -> Bool {
        return await HeliumEntitlementsManager.shared.hasActiveEntitlementFor(productId: productId)
    }
    
    /// Checks if the user has an active subscription for a specific product.
    /// - Parameter productId: The product ID to check
    /// - Returns: `true` if the user has an active subscription for the product, `false` otherwise
    public func hasActiveSubscriptionFor(productId: String) async -> Bool {
        return await HeliumEntitlementsManager.shared.hasActiveSubscriptionFor(productId: productId)
    }
    
    /// Checks if the user has an active entitlement for a specific subscription group.
    /// - Parameter subscriptionGroupID: The subscription group ID to check
    /// - Returns: `true` if the user has an active subscription in the specified group, `false` otherwise
    public func hasActiveSubscriptionFor(subscriptionGroupID: String) async -> Bool {
        return await HeliumEntitlementsManager.shared.hasActiveSubscriptionFor(subscriptionGroupID: subscriptionGroupID)
    }
    
    /// Returns a dictionary of all active auto-renewable subscriptions with their current subscription info.
    /// - Returns: Dictionary mapping product IDs to their subscription info
    public func activeSubscriptions() async -> [String: Product.SubscriptionInfo] {
        return await HeliumEntitlementsManager.shared.activeSubscriptions()
    }
    
    /// Returns an array of all purchased product IDs that the user currently has access to.
    /// - Returns: Array of product ID strings for all current entitlements
    /// - Note: This method does not include consumable purchases
    public func purchasedProductIds() async -> [String] {
        return await HeliumEntitlementsManager.shared.purchasedProductIds()
    }
    
    /// Gets the subscription status for a specific subscription group.
    /// - Parameter subscriptionGroupID: The subscription group ID to check
    /// - Returns: The subscription status if found, `nil` otherwise
    public func subscriptionStatusFor(subscriptionGroupID: String) async -> Product.SubscriptionInfo.Status? {
        return await HeliumEntitlementsManager.shared.subscriptionStatusFor(subscriptionGroupID: subscriptionGroupID)
    }
    
    /// Gets the subscription status for a specific product.
    /// - Parameter productId: The product ID to check
    /// - Returns: The subscription status if found, `nil` otherwise
    public func subscriptionStatusFor(productId: String) async -> Product.SubscriptionInfo.Status? {
        return await HeliumEntitlementsManager.shared.subscriptionStatusFor(productId: productId)
    }
    
    /// Returns `true` if the user has any active Stripe entitlement.
    public func hasActiveStripeEntitlement() async -> Bool {
        let productIds = await HeliumEntitlementsManager.shared.stripeEntitlementsSource.purchasedHeliumProductIds()
        return !productIds.isEmpty
    }
    
    /// Returns `true` if the user has any active Paddle entitlement.
    public func hasActivePaddleEntitlement() async -> Bool {
        let productIds = await HeliumEntitlementsManager.shared.paddleEntitlementsSource.purchasedHeliumProductIds()
        return !productIds.isEmpty
    }
    
    /// Invalidates cached entitlements data and forces a refresh on next entitlements call.
    public func invalidateCache() async {
        await HeliumEntitlementsManager.shared.invalidateCache()
    }
    
}

/// Helpers for stubbing purchase and restore actions in automated tests.
///
/// DO NOT ship a production build with test handlers set. (If a production environment is detected,
/// Helium will use the normal purchase flows, but best not to rely on that.)
///
/// ## Example
/// ```swift
/// Helium.testing.purchaseHandler = { productId in
///     productId.contains("trial") ? .purchased : .cancelled
/// }
/// ```
public class HeliumTesting {

    init() {}

    /// Checks a debug or TestFlight build out on your live Paddle account.
    ///
    /// Test builds check out on your Paddle sandbox account when your organization has one connected.
    /// Call this to keep the production experience instead: live prices and a real checkout that
    /// charges the card. This is a per-build setting: distribute separate TestFlight builds to test
    /// live and sandbox accounts. App Store builds always use the live account and are unaffected.
    ///
    /// Applies to Paddle only. Stripe web checkout always uses the one Stripe account you've configured.
    ///
    /// - Important: Call this *before* you call `Helium.shared.initialize(...)`. Later calls are
    ///   ignored, and the account stays the same until the app relaunches, including across `resetHelium`.
    public func useLiveWebCheckoutAccount() {
        guard !webCheckoutAccountLocked else {
            HeliumLogger.log(.warn, category: .core, "useLiveWebCheckoutAccount() called after initialize, ignoring it until the app relaunches.")
            return
        }
        usesLiveWebCheckoutAccount = true
    }

    /// Returns a stubbed transaction status for the given product ID.
    /// When set, replaces the real purchase flow.
    public var purchaseHandler: ((String) async -> HeliumPaywallTransactionStatus)?

    /// Returns a stubbed restore result. When set, replaces the real restore flow.
    public var restoreHandler: (() async -> Bool)?

    /// Returns a stubbed intro-offer eligibility for the given product ID.
    /// When set, overrides StoreKit's real eligibility check.
    ///
    /// - Important: Set this *before* you call `Helium.shared.initialize(...)`
    public var introOfferEligibility: ((String) async -> Bool)?

    /// Returns a stubbed promo-offer eligibility for the given product ID.
    /// When set, overrides the StoreKit transaction-history check.
    ///
    /// - Important: Set this *before* you call `Helium.shared.initialize(...)`
    public var promoOfferEligibility: ((String) async -> Bool)?

    /// Clears all configured test handlers.
    public func reset() {
        purchaseHandler = nil
        restoreHandler = nil
        introOfferEligibility = nil
        promoOfferEligibility = nil
    }

    var usesLiveWebCheckoutAccount = false
    var webCheckoutAccountLocked = false

    /// Locks the web checkout account override for this app launch, so entitlements cannot change within an app launch.
    /// Re-initializing (see `resetHelium`) keeps the locked override until the app relaunches.
    func lockWebCheckoutAccountForSession() {
        webCheckoutAccountLocked = true
    }

    /// The `applicationInfo.webCheckoutAccountOverride` request value; nil leaves the key out.
    var webCheckoutAccountOverrideRequestValue: String? {
        usesLiveWebCheckoutAccount ? "live" : nil
    }

    /// True when `purchaseHandler` will replace the real purchase flow.
    var isPurchaseSimulationActive: Bool {
        purchaseHandler != nil && !isProductionEnvironment
    }

    func simulatedPurchaseStatusIfActive(productId: String) async -> HeliumPaywallTransactionStatus? {
        guard let handler = purchaseHandler else { return nil }
        guard !isProductionEnvironment else {
            HeliumLogger.log(.warn, category: .core, "Production environment detected. Ignoring Helium.testing.purchaseHandler.")
            return nil
        }

        let priceMap = HeliumFetchedConfigManager.shared.getLocalizedPriceMap()
        if priceMap[productId] == nil {
            return .failed(HeliumPurchaseError.testingProductNotFound)
        }

        HeliumLogger.log(.info, category: .core, "Helium.testing.purchaseHandler active — returning a test transaction status, no real purchase will occur.", metadata: ["productId": productId])
        return await handler(productId)
    }

    func simulatedIntroOfferEligibilityIfActive(productId: String) async -> Bool? {
        guard let handler = introOfferEligibility else { return nil }
        guard !isProductionEnvironment else {
            HeliumLogger.log(.warn, category: .core, "Production environment detected. Ignoring Helium.testing.introOfferEligibility.")
            return nil
        }
        return await handler(productId)
    }

    func simulatedPromoOfferEligibilityIfActive(productId: String) async -> Bool? {
        guard let handler = promoOfferEligibility else { return nil }
        guard !isProductionEnvironment else {
            HeliumLogger.log(.warn, category: .core, "Production environment detected. Ignoring Helium.testing.promoOfferEligibility.")
            return nil
        }
        return await handler(productId)
    }

    func simulatedRestoreResultIfActive() async -> Bool? {
        guard let handler = restoreHandler else { return nil }
        guard !isProductionEnvironment else {
            HeliumLogger.log(.warn, category: .core, "Production environment detected. Ignoring Helium.testing.restoreHandler.")
            return nil
        }
        HeliumLogger.log(.info, category: .core, "Helium.testing.restoreHandler active — returning a test restore result, no real restore will occur.")
        return await handler()
    }

    private var isProductionEnvironment: Bool {
        AppReceiptsHelper.shared.environment == .production
    }
}

@available(iOS 15.0, *)
extension Product {
    /// Initiates a product purchase with specific configuration to support Helium analytics.
    /// This method provides a wrapper around the standard purchase flow.
    /// Typically only used for advanced custom purchase delegate implementations.
    ///
    /// - Parameter options: A set of options to configure the purchase.
    /// - Returns: The result of the purchase.
    /// - Throws: A `PurchaseError` or `StoreKitError` or `HeliumPurchaseError` if an issue with appAccountToken.
    @MainActor public func heliumPurchase(
        options: Set<Product.PurchaseOption> = []
    ) async throws -> Product.PurchaseResult {
        var newOptions: Set<Product.PurchaseOption> = options
        
        let appAccountToken = HeliumIdentityManager.shared.appAttributionToken
        
        let existingTokenOption = newOptions.first { option in
            return String(describing: option).contains("appAccountToken")
        }
        
        if let existingTokenOption {
            let stringDescribingToken = String(describing: existingTokenOption)
            if !stringDescribingToken.contains(appAccountToken.uuidString.lowercased()) && !stringDescribingToken.contains(appAccountToken.uuidString.uppercased()) {
                throw HeliumPurchaseError.appAccountTokenMismatch
            }
        }
        
        newOptions.insert(.appAccountToken(appAccountToken))
        
        return try await purchase(options: newOptions)
    }
}

public enum HeliumPurchaseError: LocalizedError {
    case appAccountTokenMismatch
    case testingProductNotFound

    public var errorDescription: String? {
        switch self {
        case .appAccountTokenMismatch:
            return "If providing appAccountToken, it MUST match Helium's appAccountToken. Set via Helium.identify.appAccountToken = <UUID>, ideally before initializing Helium."
        case .testingProductNotFound:
            return "Could not find product. Please ensure products are properly configured in the Helium dashboard. Returning .failed to surface the misconfiguration."
        }
    }
}

/// The identifiers that locate this user, session and configuration in Helium's systems, plus the
/// app and SDK facts support asks for first. Every value already exists in the SDK; nothing new is
/// collected.
public struct HeliumDiagnosticInfo: Codable, Equatable {
    public let userId: String?
    public let heliumPersistentId: String
    public let heliumSessionId: String
    public let heliumInitializeId: String
    public let appAccountToken: String
    public let revenueCatAppUserId: String?
    public let thirdPartyAnalyticsAnonymousId: String?
    public let stripeCustomerId: String?
    public let paddleCustomerId: String?
    public let organizationId: String?
    public let fetchedConfigId: String?
    public let configStatus: String
    public let configGeneratedAt: String?
    public let sdk: String
    public let sdkVersion: String
    public let wrapperSdk: String?
    public let wrapperSdkVersion: String?
    public let appBundleId: String
    public let appVersion: String
    public let appBuild: String
    public let environment: String
    public let generatedAt: String

    /// The same fields as a plain-text block, one `key: value` per line, ready to drop into a
    /// support email or a feedback payload.
    ///
    /// Contains account and payment-provider identifiers (`userId`, `appAccountToken`,
    /// `revenueCatAppUserId`, `paddleCustomerId`, `stripeCustomerId`, `organizationId`); only
    /// share in private support channels.
    public var report: String {
        DiagnosticReportMapper().map(info: self, paywall: nil)
    }
}
