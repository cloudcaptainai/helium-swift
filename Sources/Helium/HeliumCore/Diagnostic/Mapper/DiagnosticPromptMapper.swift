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

    func map(report: String, paywallShown: Bool) -> String {
        let opening = paywallShown
            ? "A Helium paywall was shown in my app; explain why it was shown and what to change."
            : "A Helium paywall was not shown in my app; explain why and what to change."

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
