//
//  PaywallSession.swift
//  Helium
//
//  Represents a single paywall presentation session.
//

import Foundation

enum FallbackPaywallType {
    case notFallback
    case fallbackBundle
    case fallbackView
}

/// Presentation context for a single paywall presentation
struct PaywallPresentationContext {
    var isSecondTry: Bool = false
    var isPresentPaywall: Bool = false
    let config: PaywallPresentationConfig
    let eventHandlers: PaywallEventHandlers?
    let onEntitled: ((PaywallEntitledEvent) -> Void)?
    let onPaywallNotShown: ((PaywallNotShownReason) -> Void)?
    
    var customPaywallTraits: HeliumUserTraits? {
        return config.customPaywallTraits
    }
    
    static let empty: PaywallPresentationContext = PaywallPresentationContext(
        config: PaywallPresentationConfig(),
        eventHandlers: nil,
        onEntitled: nil,
        onPaywallNotShown: nil
    )
}

/// Represents a single paywall presentation session.
struct PaywallSession {
    let sessionId: String
    let trigger: String
    let isSecondTry: Bool
    let fallbackType: FallbackPaywallType
    let presentationContext: PaywallPresentationContext
    // Keep in-flight checkouts tied to one appearance, even when an embedded paywall reappears.
    private let presentationID: HeliumAtomic<UUID?>

    var activePresentationID: UUID? { presentationID.wrappedValue }

    func markOpened() {
        presentationID.withValue { id in
            if id == nil { id = UUID() }
        }
    }

    func markClosed() {
        presentationID.wrappedValue = nil
    }

    var isFallback: Bool {
        return fallbackType != .notFallback
    }
    
    let paywallInfo: HeliumPaywallInfo?
    var paywallInfoWithBackups: HeliumPaywallInfo? {
        if let paywallInfo {
            return paywallInfo
        }
        
        // If for some unexpected reason paywall info not set, try to grab directly
        switch fallbackType {
        case .notFallback, .fallbackView:
            return HeliumFetchedConfigManager.shared.getPaywallInfoForTrigger(trigger)
        case .fallbackBundle:
            return HeliumFallbackViewManager.shared.getFallbackInfo(trigger: trigger)
        }
    }
    
    init(trigger: String, paywallInfo: HeliumPaywallInfo?, fallbackType: FallbackPaywallType, presentationContext: PaywallPresentationContext) {
        self.sessionId = UUID().uuidString
        self.presentationID = HeliumAtomic(wrappedValue: UUID())
        self.trigger = trigger
        self.isSecondTry = presentationContext.isSecondTry
        self.fallbackType = fallbackType
        self.paywallInfo = paywallInfo
        self.presentationContext = presentationContext
    }

    /// Returns a copy of this session with the presentation context replaced.
    func withPresentationContext(_ context: PaywallPresentationContext) -> PaywallSession {
        PaywallSession(
            sessionId: self.sessionId,
            trigger: self.trigger,
            paywallInfo: self.paywallInfo,
            fallbackType: self.fallbackType,
            presentationContext: context,
            isSecondTry: self.isSecondTry,
            presentationID: presentationID
        )
    }

    private init(sessionId: String, trigger: String, paywallInfo: HeliumPaywallInfo?, fallbackType: FallbackPaywallType, presentationContext: PaywallPresentationContext, isSecondTry: Bool, presentationID: HeliumAtomic<UUID?>) {
        self.sessionId = sessionId
        self.presentationID = presentationID
        self.trigger = trigger
        self.isSecondTry = isSecondTry
        self.fallbackType = fallbackType
        self.paywallInfo = paywallInfo
        self.presentationContext = presentationContext
    }
}

@MainActor
enum ActivePaywallSessions {
    private static var openSessionIds: Set<String> = []
    private static var traitsBySessionId: [String: HeliumUserTraits] = [:]

    static func markOpen(sessionId: String) {
        openSessionIds.insert(sessionId)
    }

    static func isOpen(sessionId: String) -> Bool {
        openSessionIds.contains(sessionId)
    }

    static func publishTraits(_ traits: HeliumUserTraits, sessionId: String) {
        guard traitsBySessionId[sessionId] == nil else { return }
        traitsBySessionId[sessionId] = traits
    }

    static func traits(sessionId: String) -> HeliumUserTraits? {
        traitsBySessionId[sessionId]
    }

    static func remove(sessionId: String) {
        openSessionIds.remove(sessionId)
        traitsBySessionId.removeValue(forKey: sessionId)
    }
}
