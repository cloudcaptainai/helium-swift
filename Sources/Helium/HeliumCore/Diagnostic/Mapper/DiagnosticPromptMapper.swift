//
//  DiagnosticPromptMapper.swift
//  Helium
//

import Foundation

/// Wraps a diagnostic report in a ready-to-paste prompt for AI assistants connected to the Helium
/// MCP.
///
/// The text is shared verbatim with the Android SDK so developers get the same prompt on both
/// platforms.
struct DiagnosticPromptMapper {

    enum Surface: String {
        case paywallNotShown = "paywall_not_shown"
        case paywallPreviews = "paywall_previews"
        case fallbackShown = "fallback_shown"
    }

    func map(report: String, surface: Surface) -> String {
        let opening: String
        switch surface {
        case .paywallPreviews:
            opening = "A Helium paywall was shown in my app; explain why it was shown and what to change."
        case .paywallNotShown:
            opening = "A Helium paywall was not shown in my app; explain why and what to change."
        case .fallbackShown:
            opening = "The requested Helium paywall was not shown in my app; a bundled fallback paywall was shown instead. Explain why and what to change."
        }

        return """
        \(opening)

        Use the Helium MCP tools and the Helium docs to inspect this diagnostic report:

        ```
        \(report)
        ```

        Tell me the next concrete step to take in the Helium dashboard or in my app.
        """
    }
}
