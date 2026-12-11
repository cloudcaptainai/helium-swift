//
//  DiagnosticInfoRow.swift
//  Helium
//

import Foundation

/// One copyable identifier on a diagnostic surface. A nil value renders as "not set" and copies
/// nothing.
struct DiagnosticInfoRow: Equatable, Identifiable {
    let key: String
    let value: String?
    var id: String { key }
}

struct DiagnosticInfoGroup: Equatable, Identifiable {
    let title: String
    let rows: [DiagnosticInfoRow]
    var id: String { title }
}

/// The paywall a diagnostic surface was opened from. Only in-SDK surfaces have one; the public
/// API is called from app code with no paywall on screen most of the time.
struct DiagnosticPaywallSummary: Equatable {
    let trigger: String
    let paywallName: String?
    let paywallSessionId: String
}

extension DiagnosticPaywallSummary {
    init(session: PaywallSession, overridePaywallName: String? = nil) {
        self.init(
            trigger: session.trigger,
            paywallName: overridePaywallName ?? session.paywallInfoWithBackups?.paywallTemplateName,
            paywallSessionId: session.sessionId
        )
    }
}
