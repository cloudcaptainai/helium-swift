import XCTest
@testable import Helium

/// The modal has two entry points: the paywall-not-shown path, where nothing rendered, and the
/// fallback banner, where a fallback paywall is on screen behind it. `usersWillSee` is authored for
/// the first, so the modal resolves it against the entry point it was opened from.
final class HeliumPaywallDiagnosticViewTests: XCTestCase {

    private let mapper = DiagnosticContentMapper()
    private let trigger = "onboarding_end"

    private func modal(
        for reason: PaywallUnavailableReason,
        fallbackShown: Bool
    ) -> HeliumPaywallDiagnosticView {
        HeliumPaywallDiagnosticView(
            content: mapper.mapUnavailable(reason, context: DiagnosticContext(trigger: trigger)),
            triggerName: trigger,
            fallbackShown: fallbackShown,
            onDismiss: {},
            info: DiagnosticInfoFixture.full
        )
    }

    /// Collapsed by default so the reason, the remediation button and the copy button stay on one
    /// screen; the four visible fields are the ones support asks for first.
    func testDiagnosticInfoStartsCollapsedToTheSummary() {
        let groups = modal(for: .triggerHasNoPaywall, fallbackShown: false).diagnosticInfoGroups(expanded: false)

        XCTAssertEqual(groups.map(\.title), ["Diagnostic info"])
        XCTAssertEqual(groups[0].rows.map(\.key), ["userId", "heliumPersistentId", "fetchedConfigId", "environment"])
    }

    func testExpandedDiagnosticInfoListsEveryGroupWithoutAPaywallBlock() {
        let groups = modal(for: .triggerHasNoPaywall, fallbackShown: false).diagnosticInfoGroups(expanded: true)

        XCTAssertEqual(groups.map(\.title), ["User", "Config", "App", "SDK"])
    }

    /// The report always carries everything, whatever the section shows.
    func testReportCarriesTheIdentifiersWhileCollapsed() {
        let report = modal(for: .triggerHasNoPaywall, fallbackShown: false).report

        XCTAssertTrue(report.hasPrefix("Helium paywall diagnostic\ntrigger: onboarding_end\n"))
        XCTAssertTrue(report.contains("\nheliumInitializeId: 51E0\n"))
        XCTAssertTrue(report.hasSuffix("\ngeneratedAt: 2026-12-04T18:02:11Z"))
    }

    func testOutcomeIsStatedWhenNothingRendered() {
        XCTAssertEqual(
            modal(for: .forceShowFallback, fallbackShown: false).usersWillSeeText,
            "The bundled fallback could not be rendered, so this user saw nothing."
        )
    }

    /// That same record reached from the banner would tell a developer their fallback failed to
    /// render while they are looking at it.
    func testOutcomeIsWithheldWhenAFallbackIsOnScreen() {
        XCTAssertNil(modal(for: .forceShowFallback, fallbackShown: true).usersWillSeeText)
    }

    /// No reason is exempt. Every authored outcome describes a user who got no paywall, so a
    /// rendered fallback disproves all of them.
    func testNoReasonStatesAnOutcomeOverAFallback() {
        for reason in PaywallUnavailableReason.allCases {
            XCTAssertNil(
                modal(for: reason, fallbackShown: true).usersWillSeeText,
                "\(reason.rawValue) states an outcome over a rendered fallback"
            )
        }
    }
}
