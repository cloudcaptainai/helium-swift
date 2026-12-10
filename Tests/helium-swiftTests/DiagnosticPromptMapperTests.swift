import XCTest
@testable import Helium

final class DiagnosticPromptMapperTests: XCTestCase {

    private let contentMapper = DiagnosticContentMapper()
    private let reportMapper = DiagnosticReportMapper()
    private let mapper = DiagnosticPromptMapper()

    /// The prompt text is shared verbatim with the Android SDK so developers get the same prompt
    /// on both platforms.
    func testPromptMatchesTheCrossPlatformFormat() {
        let content = contentMapper.mapUnavailable(
            .triggerHasNoPaywall,
            context: DiagnosticContext(trigger: "onboarding_complete")
        )
        let notShownReport = reportMapper.map(
            content,
            trigger: "onboarding_complete",
            info: DiagnosticInfoFixture.full
        )

        XCTAssertEqual(
            mapper.map(report: notShownReport, surface: .paywallNotShown),
            """
            A Helium paywall was not shown in my app; explain why and what to change.

            Use the Helium MCP tools and the Helium docs to inspect this diagnostic report:

            ```
            \(notShownReport)
            ```

            Tell me the next concrete step to take in the Helium dashboard or in my app.
            """
        )

        XCTAssertEqual(
            mapper.map(report: notShownReport, surface: .fallbackShown),
            """
            The requested Helium paywall was not shown in my app; a bundled fallback paywall was shown instead. Explain why and what to change.

            Use the Helium MCP tools and the Helium docs to inspect this diagnostic report:

            ```
            \(notShownReport)
            ```

            Tell me the next concrete step to take in the Helium dashboard or in my app.
            """
        )

        let previewsReport = reportMapper.map(
            info: DiagnosticInfoFixture.full,
            paywall: DiagnosticInfoFixture.paywall
        )

        XCTAssertEqual(
            mapper.map(report: previewsReport, surface: .paywallPreviews),
            """
            A Helium paywall was shown in my app; explain why it was shown and what to change.

            Use the Helium MCP tools and the Helium docs to inspect this diagnostic report:

            ```
            \(previewsReport)
            ```

            Tell me the next concrete step to take in the Helium dashboard or in my app.
            """
        )
    }
}
