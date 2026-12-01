//
//  File.swift
//  
//
//  Created by Anish Doshi on 8/19/24.
//

import UIKit
import StoreKit

public enum HeliumPaywallTransactionStatus {
    case purchased
    case cancelled
    case failed(Error)
    case restored
    case pending
}

/// Delegate responsible for handling purchases and restores within Helium paywalls.
public protocol HeliumPaywallDelegate: AnyObject {

    /// The delegate type identifier used for SDK analytics.
    var delegateType: String { get }

    /// Execute a purchase for the given product. Return the transaction status.
    func makePurchase(productId: String) async -> HeliumPaywallTransactionStatus

    /// Execute a purchase for the given product, applying the App Store promotional
    /// offer identified by `promoOfferId`. `productId` is the plain App Store product
    /// identifier.
    func makePurchase(productId: String, promoOfferId: String) async -> HeliumPaywallTransactionStatus

    /// Whether `makePurchase(productId:promoOfferId:)` actually applies the offer. When `false`,
    /// paired promotional offers are reported as ineligible so the paywall shows the regular price.
    var supportsPromotionalOffers: Bool { get }

    /// Attempt to restore previous purchases. Return `true` if any were restored.
    func restorePurchases() async -> Bool

    /// Optional: called when any paywall-related event occurs.
    func onPaywallEvent(_ event: HeliumEvent)
}

// Extension to provide default implementation
public extension HeliumPaywallDelegate {
    var delegateType: String { "custom" }

    /// Default implementation for v2 typed events - does nothing
    func onPaywallEvent(_ event: HeliumEvent) {
        // Default implementation does nothing
    }
    
    func restorePurchases() async -> Bool {
        // Default implementation is a noop
        return false;
    }

    func makePurchase(productId: String, promoOfferId: String) async -> HeliumPaywallTransactionStatus {
        await makePurchase(productId: productId)
    }

    var supportsPromotionalOffers: Bool { false }
}


class HeliumPaywallDelegateWrapper {
    
    public static let shared = HeliumPaywallDelegateWrapper()

    /// Authored diagnostic copy, shared by the log lines and the diagnostic modal so the two can
    /// never describe the same reason differently.
    private static let diagnosticContentMapper = DiagnosticContentMapper()
    private static let diagnosticLogLineMapper = DiagnosticLogLineMapper()

    /// Tracks Transaction.updates observation tasks for pending purchases, keyed by product ID
    @HeliumAtomic private var pendingPurchaseTasks: [String: Task<Void, Never>] = [:]

    var storeTransactionLookup: StoreTransactionLookup = StoreKitTransactionLookup()
    
    private var delegate: HeliumPaywallDelegate {
        return Helium.config.purchaseDelegate
    }
    
    func handlePurchase(productKey: String, triggerName: String, paywallTemplateName: String, paywallSession: PaywallSession, paywallTraits: HeliumUserTraits? = nil) async -> HeliumPaywallTransactionStatus {
        // StoreKit APIs all take the bare product id; the composite suffix carries
        // the paired promo offer id.
        let keyParts = HeliumIosProductKey.split(productKey)
        let storeKitProductId = keyParts.productId
        let resolvedPromoOfferId = keyParts.promoOfferId

        let paymentProcessor = HeliumPaymentProcessor.resolve(for: productKey)
        let isPurchaseSimulationActive = Helium.testing.isPurchaseSimulationActive
        let canRecheckStore = paymentProcessor == .appStore
            && !HeliumPaymentProcessor.isWebProcessorCompositeKey(productKey)
            && !isPurchaseSimulationActive

        async let hadEntitlementLookup = withTimeoutOrNil(milliseconds: 500) {
            await HeliumEntitlementsManager.shared.hasPersonallyPurchased(productId: storeKitProductId)
        }
        async let baselineLookup = storeTransactionBaseline(productId: storeKitProductId, canRecheckStore: canRecheckStore)
        let hadEntitlementBeforePurchase = await hadEntitlementLookup ?? false
        let baseline = await baselineLookup

        StoreKit1Listener.ensureListening()

        var transactionStatus: HeliumPaywallTransactionStatus
        var isSimulatedPurchase = false

        var resolvedAlreadyOwnedViaWebCheckout = false

        if let simulated = await Helium.testing.simulatedPurchaseStatusIfActive(productId: storeKitProductId) {
            transactionStatus = simulated
            isSimulatedPurchase = true
        } else {
            let stripeApplePayFlowEnabled = ApplePayHelper.shared.getStripeApplePayAvailable()

            if paymentProcessor == .stripe && !stripeApplePayFlowEnabled {
                do {
                    let outcome = try await StripeCheckoutManager.shared.startCheckoutFlow(
                        for: productKey,
                        triggerName: triggerName,
                        paywallSession: paywallSession,
                        paywallTraits: paywallTraits
                    )
                    transactionStatus = outcome.transactionStatus
                    if case .preCheckResolved = outcome { resolvedAlreadyOwnedViaWebCheckout = true }
                } catch {
                    transactionStatus = .failed(error)
                }
            } else if paymentProcessor == .paddle {
                do {
                    let outcome = try await PaddleCheckoutManager.shared.startCheckoutFlow(
                        for: productKey,
                        triggerName: triggerName,
                        paywallSession: paywallSession,
                        paywallTraits: paywallTraits
                    )
                    transactionStatus = outcome.transactionStatus
                    if case .preCheckResolved = outcome { resolvedAlreadyOwnedViaWebCheckout = true }
                } catch {
                    transactionStatus = .failed(error)
                }
            } else if paymentProcessor == .appStore,
                      HeliumPaymentProcessor.isWebProcessorCompositeKey(productKey) {
                // The .appStore check is load-bearing: a registered Stripe key
                // reaches here whenever Apple Pay is available, since the first
                // branch requires !stripeApplePayFlowEnabled.
                transactionStatus = .failed(HeliumPaymentRoutingError.unregisteredWebProductKey(productKey))
            } else if let resolvedPromoOfferId {
                transactionStatus = await delegate.makePurchase(productId: storeKitProductId, promoOfferId: resolvedPromoOfferId)
            } else {
                transactionStatus = await delegate.makePurchase(productId: storeKitProductId)
            }
        }

        let recheckSkipReason: StoreRecheckSkipReason?
        if isSimulatedPurchase || isPurchaseSimulationActive {
            recheckSkipReason = .simulatedPurchase
        } else if HeliumPaymentProcessor.isWebProcessorCompositeKey(productKey) {
            recheckSkipReason = .webCheckoutKey
        } else if !canRecheckStore {
            recheckSkipReason = .notAppStore
        } else {
            recheckSkipReason = nil
        }
        let storeCompletedTransactionIds = await storeCompletedPurchase(
            after: transactionStatus,
            productId: storeKitProductId,
            baseline: baseline,
            skipReason: recheckSkipReason,
            paymentProcessor: paymentProcessor,
            paywallSession: paywallSession
        )
        if storeCompletedTransactionIds != nil {
            transactionStatus = .purchased
        }

        switch transactionStatus {
        case .cancelled:
            self.fireEvent(PurchaseCancelledEvent(productId: storeKitProductId, offerIdentifier: resolvedPromoOfferId, triggerName: triggerName, paywallName: paywallTemplateName, paymentProcessor: paymentProcessor, secondTry: paywallSession.isSecondTry), paywallSession: paywallSession)
        case .failed(let error):
            self.fireEvent(PurchaseFailedEvent(productId: storeKitProductId, offerIdentifier: resolvedPromoOfferId, triggerName: triggerName, paywallName: paywallTemplateName, error: error, paymentProcessor: paymentProcessor, secondTry: paywallSession.isSecondTry), paywallSession: paywallSession)
        case .restored:
            let dialogConfig = Helium.config.webCheckoutAlreadyPurchasedDialogConfig
            var fireRestoreEvent = true
            if resolvedAlreadyOwnedViaWebCheckout, dialogConfig.showHeliumDialog {
                let title = dialogConfig.title
                let buttonText = dialogConfig.closeButtonText
                let message = dialogConfig.alreadyOwnedMessage(
                    productKey: productKey,
                    paymentProcessor: paymentProcessor
                )
                // Show the alert and wait for it to resolve before firing the event, so an event
                // handler that dismisses the paywall can't tear the alert down before it's read. If the
                // host closes the paywall while the alert is up, treat the flow as cancelled and fire
                // neither the event nor the resulting onEntitled callback.
                let outcome = await withCheckedContinuation { continuation in
                    Task { @MainActor in
                        HeliumPaywallPresenter.shared.presentAlertOverPaywall(
                            paywallSession: paywallSession,
                            title: title,
                            message: message,
                            buttonText: buttonText,
                            completion: { continuation.resume(returning: $0) }
                        )
                    }
                }
                fireRestoreEvent = outcome != .dismissedWhilePresented
            }
            if fireRestoreEvent {
                self.fireEvent(PurchaseRestoredEvent(
                    productId: storeKitProductId,
                    triggerName: triggerName,
                    paywallName: paywallTemplateName,
                    restoreOrigin: .duringPurchase,
                    paymentProcessor: paymentProcessor,
                    secondTry: paywallSession.isSecondTry
                ), paywallSession: paywallSession)
            }
        case .purchased:
            let transactionRetrievalStartTime: DispatchTime = DispatchTime.now()
            var transactionIds: HeliumTransactionIdResult? = storeCompletedTransactionIds
            
            if transactionIds == nil,
               let transactionDelegate = delegate as? HeliumDelegateReturnsTransaction,
               let heliumTransactionIdResult = transactionDelegate.getLatestCompletedTransactionIdResult() {
                // Double-check to make sure correct transaction retrieved
                if heliumTransactionIdResult.productId == storeKitProductId {
                    transactionIds = heliumTransactionIdResult
                }
            }
            if transactionIds == nil {
                transactionIds = await TransactionTools.shared.retrieveTransactionIDs(productId: storeKitProductId)
            }
            
            if hadEntitlementBeforePurchase {
                fireEvent(PurchaseAlreadyEntitledEvent(productId: storeKitProductId, offerIdentifier: resolvedPromoOfferId, triggerName: triggerName, paywallName: paywallTemplateName, storeKitTransactionId: transactionIds?.transactionId, storeKitOriginalTransactionId: transactionIds?.originalTransactionId, secondTry: paywallSession.isSecondTry), paywallSession: paywallSession)
            } else {
                syncAfterPurchase(productId: storeKitProductId, transaction: transactionIds?.transaction)
                
                #if compiler(>=6.2)
                if let atID = transactionIds?.transaction?.appTransactionID {
                    HeliumIdentityManager.shared.appTransactionID = atID
                }
                #endif
                
                let skPostPurchaseTxnTimeMS = dispatchTimeDifferenceInMS(from: transactionRetrievalStartTime)
                let purchaseSucceededEvent = PurchaseSucceededEvent(
                    productId: storeKitProductId,
                    offerIdentifier: Self.appliedPromoOfferIdentifier(
                        transaction: transactionIds?.transaction,
                        requested: resolvedPromoOfferId
                    ),
                    triggerName: triggerName,
                    paywallName: paywallTemplateName,
                    storeKitTransactionId: transactionIds?.transactionId,
                    storeKitOriginalTransactionId: transactionIds?.originalTransactionId,
                    skPostPurchaseTxnTimeMS: skPostPurchaseTxnTimeMS,
                    paymentProcessor: paymentProcessor,
                    secondTry: paywallSession.isSecondTry
                )
                fireEvent(purchaseSucceededEvent, paywallSession: paywallSession)
            }
        case .pending:
            self.fireEvent(PurchasePendingEvent(productId: storeKitProductId, offerIdentifier: resolvedPromoOfferId, triggerName: triggerName, paywallName: paywallTemplateName, paymentProcessor: paymentProcessor, secondTry: paywallSession.isSecondTry), paywallSession: paywallSession)
            // Add a listener for pending appStore purchases.
            // Other processors have their own mechanisms for handling pending purchases.
            if paymentProcessor == .appStore {
                let detachedSession = paywallSession.withPresentationContext(.empty)
                observePendingPurchase(productId: storeKitProductId, offerIdentifier: resolvedPromoOfferId, triggerName: triggerName, paywallTemplateName: paywallTemplateName, paywallSession: detachedSession)
            }
        }
        return transactionStatus;
    }

    private func storeTransactionBaseline(productId: String, canRecheckStore: Bool) async -> StoreTransactionBaseline? {
        guard canRecheckStore else { return nil }
        let startedAt = Date()
        let outcome = await withTimeoutAbandoningOperation(milliseconds: 500) { [lookup = storeTransactionLookup] in
            await lookup.latestTransaction(productId: productId)
        }
        let durationMs = msSince(startedAt)
        switch outcome {
        case nil:
            return StoreTransactionBaseline(state: .timedOut, transactionId: nil, durationMs: durationMs)
        case .noTransaction?:
            return StoreTransactionBaseline(state: .noTransaction, transactionId: nil, durationMs: durationMs)
        case .unverified?:
            return StoreTransactionBaseline(state: .unverified, transactionId: nil, durationMs: durationMs)
        case .verified(let snapshot)?:
            return StoreTransactionBaseline(state: .transactionFound, transactionId: snapshot.ids.transactionId, durationMs: durationMs)
        }
    }

    /// A delegate can report cancelled or failed after the App Store already completed the
    /// purchase, e.g. when a purchase SDK's server call times out after StoreKit succeeded.
    /// Returns the store transaction when one was completed during this attempt.
    private func storeCompletedPurchase(
        after status: HeliumPaywallTransactionStatus,
        productId: String,
        baseline: StoreTransactionBaseline?,
        skipReason initialSkipReason: StoreRecheckSkipReason?,
        paymentProcessor: HeliumPaymentProcessor,
        paywallSession: PaywallSession
    ) async -> HeliumTransactionIdResult? {
        let delegateResult: StoreRecheckDelegateResult
        switch status {
        case .failed:
            delegateResult = .failed
        case .cancelled:
            delegateResult = .cancelled
        default:
            return nil
        }

        var skipReason = initialSkipReason
        // Cancels are common and the paywall waits on this check, so it is opt-in.
        if skipReason == nil, delegateResult == .cancelled,
           !HeliumFetchedConfigManager.shared.isFeatureEnabled(.storeRecheckAfterCancel) {
            skipReason = .cancelRecheckDisabled
        }
        // Without knowing what the store held before the attempt, an earlier purchase could be
        // mistaken for this one.
        if skipReason == nil {
            if baseline?.state == .timedOut {
                skipReason = .baselineTimedOut
            } else if baseline?.isUsable != true {
                skipReason = .baselineUnverified
            }
        }

        var recheckTimedOut = false
        var recheckDurationMs: Int? = nil
        var recovered: StoreTransactionSnapshot? = nil
        if skipReason == nil, let baseline {
            let startedAt = Date()
            let outcome = await withTimeoutAbandoningOperation(milliseconds: 2000) { [lookup = storeTransactionLookup] in
                await lookup.latestTransaction(productId: productId)
            }
            recheckDurationMs = msSince(startedAt)
            recheckTimedOut = outcome == nil
            if case .verified(let latest)? = outcome,
               StoreCompletedPurchaseCheck.isCompletedDuringAttempt(latest, baselineTransactionId: baseline.transactionId) {
                recovered = latest
            }
        }

        HeliumObservabilityManager.shared.track(
            PurchaseStoreRecheckCompleted(
                productId: productId,
                paymentProcessor: paymentProcessor.rawValue,
                delegateResult: delegateResult,
                skipReason: skipReason,
                baselineState: baseline?.state,
                baselineDurationMs: baseline?.durationMs,
                recheckDurationMs: recheckDurationMs,
                recheckTimedOut: recheckTimedOut,
                recoveredTransactionId: recovered?.ids.transactionId
            ),
            scope: paywallSession.observabilityScope
        )
        guard let recovered else { return nil }
        HeliumLogger.log(.warn, category: .core, "Purchase delegate reported cancelled or failed but the App Store completed the purchase. Reporting it as purchased.", metadata: ["productId": productId])
        return recovered.ids
    }

    func restorePurchases(triggerName: String, paywallTemplateName: String, paywallSession: PaywallSession) async -> Bool {
        var result: Bool
        var restoringProcessor: HeliumPaymentProcessor = .appStore

        if let simulated = await Helium.testing.simulatedRestoreResultIfActive() {
            result = simulated
        } else {
            result = await delegate.restorePurchases()

            let processors = Helium.config.webCheckoutProcessors
            if !result && processors.contains(.paddle) {
                await HeliumEntitlementsManager.shared.paddleEntitlementsSource.refreshEntitlements()
                result = await !HeliumEntitlementsManager.shared.paddleEntitlementsSource.purchasedHeliumProductIds().isEmpty
                if result { restoringProcessor = .paddle }
            }
            if !result && processors.contains(.stripe) {
                await HeliumEntitlementsManager.shared.stripeEntitlementsSource.refreshEntitlements()
                result = await !HeliumEntitlementsManager.shared.stripeEntitlementsSource.purchasedHeliumProductIds().isEmpty
                if result { restoringProcessor = .stripe }
            }
            if !result, let thirdPartySource = Helium.config.thirdPartyEntitlementsSource {
                result = await !thirdPartySource.purchasedHeliumProductIds().isEmpty
            }
        }
        if result {
            self.fireEvent(PurchaseRestoredEvent(productId: "HELIUM_GENERIC_PRODUCT", triggerName: triggerName, paywallName: paywallTemplateName, restoreOrigin: .restorePurchases, paymentProcessor: restoringProcessor, secondTry: paywallSession.isSecondTry), paywallSession: paywallSession)
        } else {
            self.fireEvent(PurchaseRestoreFailedEvent(triggerName: triggerName, paywallName: paywallTemplateName, secondTry: paywallSession.isSecondTry), paywallSession: paywallSession)
            if Helium.config.restorePurchasesDialog.showHeliumDialog {
                Task { @MainActor in
                    let alert = UIAlertController(
                        title: Helium.config.restorePurchasesDialog.restoreFailedTitle,
                        message: Helium.config.restorePurchasesDialog.restoreFailedMessage,
                        preferredStyle: .alert
                    )
                    
                    // Add a single OK button
                    alert.addAction(UIAlertAction(
                        title: Helium.config.restorePurchasesDialog.restoreFailedCloseButtonText,
                        style: .default
                    ))
                    
                    let topMostVC = UIWindowHelper.findTopMostViewController()
                    topMostVC?.present(alert, animated: true)
                }
            }
        }
        return result;
    }
    
    private func syncAfterPurchase(productId: String, transaction: Transaction?) {
        Task {
            await HeliumEntitlementsManager.shared.updateAfterPurchase(productID: productId, transaction: transaction)
            
            await HeliumTransactionManager.shared.updateAfterPurchase(transaction: transaction)
            
            // update localized products (and offer eligibility) after purchase
            await HeliumFetchedConfigManager.shared.refreshLocalizedPriceMap()
        }

    }
    
    
    /// Fire a v2 typed event - main entry point for all SDK events
    /// Convenience for firing events when only the paywall session ID is available (e.g. recovery from app termination).
    func fireEvent(
        _ event: HeliumEvent,
        paywallSessionId: String?
    ) {
        fireEvent(event, paywallSession: nil, overridePaywallSessionId: paywallSessionId)
    }

    func fireEvent(
        _ event: HeliumEvent,
        paywallSession: PaywallSession?,
        overridePresentationContext: PaywallPresentationContext? = nil,
        overridePaywallSessionId: String? = nil,
        sendToAnalytics: Bool = true
    ) {
        if event is PaywallCloseEvent {
            paywallSession?.markClosed()
        } else if event is PaywallOpenEvent {
            paywallSession?.markOpened()
        }

        Task { @MainActor in
            let context = overridePresentationContext ?? paywallSession?.presentationContext
            
            // First, call the event service if configured (from session context)
            context?.eventHandlers?.handleEvent(event)
            
            // Then fire the new typed event to delegate
            delegate.onPaywallEvent(event)
            
            // Global event handlers
            HeliumEventListeners.shared.dispatchEvent(event)
            
            if let openFailEvent = event as? PaywallOpenFailedEvent, !openFailEvent.isSecondTry {
                context?.onPaywallNotShown?(.error(unavailableReason: openFailEvent.paywallUnavailableReason))
            }
        }
        
        var metadata: [String: String] = [:]
        if let paywallEvent = event as? PaywallContextEvent {
            metadata["trigger"] = paywallEvent.triggerName
        } else if let skipEvent = event as? PaywallSkippedEvent {
            metadata["trigger"] = skipEvent.triggerName
        }
        if let productEvent = event as? ProductEvent {
            metadata["productId"] = productEvent.productId
        }
        if let purchaseFailError = (event as? PurchaseFailedEvent)?.error {
            metadata["error"] = purchaseFailError.localizedDescription
        }
        if paywallSession?.isFallback == true {
            metadata["fallback"] = "true"
        }
        HeliumLogger.log(.info, category: .events, "Helium event - \(event.eventName)", metadata: metadata)
        
        if let openFailEvent = event as? PaywallOpenFailedEvent {
            logPaywallUnavailable(
                trigger: openFailEvent.triggerName,
                paywallUnavailableReason: openFailEvent.paywallUnavailableReason,
                fallbackShown: false, logMetadata: metadata
            )
        }
        if let openEvent = event as? PaywallOpenEvent,
           let paywallUnavailableReason = openEvent.paywallUnavailableReason {
            logPaywallUnavailable(
                trigger: openEvent.triggerName,
                paywallUnavailableReason: paywallUnavailableReason,
                fallbackShown: true, logMetadata: metadata
            )
        }
        if let skipEvent = event as? PaywallSkippedEvent {
            logPaywallSkip(trigger: skipEvent.triggerName, skipReason: skipEvent.skipReason, logMetadata: metadata)
        }
        
        if sendToAnalytics {
            HeliumAnalyticsManager.shared.trackPaywallEvent(event, paywallSession: paywallSession, overridePaywallSessionId: overridePaywallSessionId)
        }
        
        // Mark session for onEntitled callback on purchase/restore success
        if let sessionId = overridePaywallSessionId ?? paywallSession?.sessionId,
           (overridePresentationContext ?? paywallSession?.presentationContext)?.onEntitled != nil,
           let entitledEvent = PaywallEntitledEvent(entitlingEvent: event) {
            HeliumPaywallPresenter.shared.markSessionAsEntitled(sessionId: sessionId, event: entitledEvent)
        }

        if (event is PaywallCloseEvent || event is PaywallOpenFailedEvent), let paywallSession {
            Task { @MainActor in
                if event is PaywallCloseEvent {
                    PaddleCheckoutManager.shared.stopObserving(paywallSession: paywallSession)
                    StripeCheckoutManager.shared.stopObserving(paywallSession: paywallSession)
                    WebCheckoutPresenter.closeCheckout(forClosedPaywallSessionId: paywallSession.sessionId)
                }
                ActivePaywallSessions.remove(sessionId: paywallSession.sessionId)
                PaddleCheckoutPrefetchCoordinator.shared.cancelForSession(sessionId: paywallSession.sessionId)
            }
        }

        if event is PaywallOpenEvent, let paywallSession {
            Task { @MainActor in
                ActivePaywallSessions.markOpen(sessionId: paywallSession.sessionId)
                PaddleCheckoutPrefetchCoordinator.shared.startPrefetchIfReady(paywallSession: paywallSession)
            }
        }
    }
    
    private func logPaywallUnavailable(
        trigger: String,
        paywallUnavailableReason: PaywallUnavailableReason?,
        fallbackShown: Bool,
        logMetadata: [String: String]
    ) {
        let content = Self.diagnosticContentMapper.mapUnavailable(
            paywallUnavailableReason,
            context: .live(trigger: trigger)
        )
        let logPrefix = fallbackShown ? "Fallback paywall shown!" : "Paywall not shown!"
        HeliumLogger.log(
            .error,
            category: .fallback,
            "\(logPrefix) \(Self.diagnosticLogLineMapper.map(content))",
            metadata: logMetadata
        )

        presentDiagnosticIfNeeded(
            trigger: trigger,
            content: content,
            outcome: .unavailable(paywallUnavailableReason),
            fallbackShown: fallbackShown
        )
    }

    private func logPaywallSkip(
        trigger: String,
        skipReason: PaywallSkippedReason,
        logMetadata: [String: String]
    ) {
        guard skipReason == .alreadyEntitled else {
            emitSkipDiagnostic(trigger: trigger, skipReason: skipReason, entitledProducts: [], otherEntitlements: [], logMetadata: logMetadata)
            return
        }
        Task {
            let (entitledProducts, otherEntitlements) = await HeliumEntitlementsManager.shared.entitledProductDetails(trigger: trigger)
            self.emitSkipDiagnostic(trigger: trigger, skipReason: skipReason, entitledProducts: entitledProducts, otherEntitlements: otherEntitlements, logMetadata: logMetadata)
        }
    }

    private func emitSkipDiagnostic(
        trigger: String,
        skipReason: PaywallSkippedReason,
        entitledProducts: [EntitledProductDetail],
        otherEntitlements: [EntitledProductDetail],
        logMetadata: [String: String]
    ) {
        var metadata = logMetadata
        if !entitledProducts.isEmpty {
            metadata["entitledProducts"] = entitledProducts
                .map { $0.heliumProductKey }
                .joined(separator: ",")
        }
        let content = Self.diagnosticContentMapper.mapSkip(skipReason, entitledProducts: entitledProducts, otherEntitlements: otherEntitlements)
        HeliumLogger.log(
            .warn,
            category: .ui,
            Self.diagnosticLogLineMapper.map(content),
            metadata: metadata
        )

        presentDiagnosticIfNeeded(
            trigger: trigger,
            content: content,
            outcome: .skipped(skipReason),
            fallbackShown: false
        )
    }

    private func presentDiagnosticIfNeeded(
        trigger: String,
        content: DiagnosticContent,
        outcome: DiagnosticOutcome,
        fallbackShown: Bool
    ) {
        guard HeliumDiagnosticGate.shouldShowNow(
            outcome: outcome,
            fallbackShown: fallbackShown,
            trigger: trigger
        ) else { return }

        Task { @MainActor in
            HeliumPaywallDiagnosticView.presentIfNeeded(
                trigger: trigger,
                content: content,
                fallbackShown: fallbackShown
            )
        }
    }

    // MARK: - Pending Purchase Observation

    /// How long to wait for a pending purchase (e.g., Ask to Buy) before giving up.
    private static let pendingPurchaseTimeoutNanoseconds: UInt64 = 24 * 60 * 60 * 1_000_000_000 // 24 hours

    /// The promotional offer actually applied to a completed transaction. On OS versions that
    /// expose `Transaction.offer`, the transaction is authoritative (nil when the store completed
    /// a plain or introductory purchase); otherwise the requested offer id is reported.
    static func appliedPromoOfferIdentifier(transaction: Transaction?, requested: String?) -> String? {
        guard let transaction else { return requested }
        if #available(iOS 17.2, macOS 14.2, macCatalyst 17.2, *) {
            let offer = transaction.offer
            return offer?.type == .promotional ? offer?.id : nil
        }
        return requested
    }

    /// Observes Transaction.updates for a pending purchase (e.g., Ask to Buy) to complete.
    /// When the transaction is approved, finishes it, updates entitlements, and fires events.
    /// Automatically cancels after a timeout if no verified transaction arrives.
    /// `productId` is the bare App Store id used for transaction matching; it is also
    /// what fired events report, with `offerIdentifier` carrying the paired promo offer.
    private func observePendingPurchase(productId: String, offerIdentifier: String?, triggerName: String, paywallTemplateName: String, paywallSession: PaywallSession) {
        let task = Task { [weak self] in
            // Race the transaction listener against a timeout
            await withTaskGroup(of: Void.self) { group in
                // Timeout child task
                group.addTask {
                    try? await Task.sleep(nanoseconds: Self.pendingPurchaseTimeoutNanoseconds)
                    // If we wake up naturally (not cancelled), the timeout has elapsed
                }

                // Transaction listener child task
                group.addTask { [weak self] in
                    for await verificationResult in Transaction.updates {
                        guard !Task.isCancelled else { return }

                        guard case .verified(let transaction) = verificationResult else {
                            continue
                        }
                        guard transaction.productID == productId else {
                            continue
                        }

                        // Revoked transaction (e.g., Ask to Buy declined) — clean up and stop observing
                        if transaction.revocationDate != nil {
                            HeliumLogger.log(.info, category: .core, "Pending purchase revoked for product: \(productId)")
                            self?._pendingPurchaseTasks.withValue { tasks in
                                tasks.removeValue(forKey: productId)
                            }
                            return
                        }

                        HeliumLogger.log(.info, category: .core, "Pending purchase approved for product: \(productId)")

                        // Only finish the transaction if Helium owns StoreKit (StoreKitDelegate);
                        // custom delegates are responsible for finishing transactions themselves.
                        if self?.delegate is StoreKitDelegate {
                            await transaction.finish()
                        }

                        let transactionIds = HeliumTransactionIdResult(transaction: transaction)
                        self?.syncAfterPurchase(productId: productId, transaction: transaction)

                        let appliedOfferIdentifier = Self.appliedPromoOfferIdentifier(
                            transaction: transaction,
                            requested: offerIdentifier
                        )

                        // Fire purchase success event
                        self?.fireEvent(
                            PurchaseSucceededEvent(
                                productId: productId,
                                offerIdentifier: appliedOfferIdentifier,
                                triggerName: triggerName,
                                paywallName: paywallTemplateName,
                                storeKitTransactionId: transactionIds.transactionId,
                                storeKitOriginalTransactionId: transactionIds.originalTransactionId,
                                skPostPurchaseTxnTimeMS: nil,
                                secondTry: paywallSession.isSecondTry
                            ),
                            paywallSession: paywallSession
                        )

                        // Clean up this observer
                        self?._pendingPurchaseTasks.withValue { tasks in
                            tasks.removeValue(forKey: productId)
                        }
                        return
                    }
                }

                // Wait for whichever child finishes first (approval, revocation, or timeout),
                // then cancel the other.
                _ = await group.next()
                group.cancelAll()
            }

            // If we got here via timeout, clean up the pending task entry
            self?._pendingPurchaseTasks.withValue { tasks in
                tasks.removeValue(forKey: productId)
            }

            if Task.isCancelled {
                HeliumLogger.log(.info, category: .core, "Pending purchase observer cancelled for product: \(productId)")
            }
        }

        // Cancel any existing observation and store the new one atomically
        _pendingPurchaseTasks.withValue { tasks in
            tasks[productId]?.cancel()
            tasks[productId] = task
        }
    }
}
