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
        fallbackShown: Bool,
        triggerName: String? = nil,
        includesDiagnosticIdentifiers: Bool = true
    ) -> HeliumPaywallDiagnosticView {
        let resolvedTrigger = triggerName ?? trigger
        return HeliumPaywallDiagnosticView(
            content: mapper.mapUnavailable(reason, context: DiagnosticContext(trigger: resolvedTrigger)),
            triggerName: resolvedTrigger,
            fallbackShown: fallbackShown,
            onDismiss: {},
            info: DiagnosticInfoFixture.full,
            includesDiagnosticIdentifiers: includesDiagnosticIdentifiers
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

    func testProductionReleasePreviewWithholdsIdentifiersFromRowsAndReport() {
        let previewModal = modal(
            for: .triggerHasNoPaywall,
            fallbackShown: false,
            triggerName: "helium_preview_trigger_demo",
            includesDiagnosticIdentifiers: false
        )

        XCTAssertTrue(previewModal.diagnosticInfoGroups(expanded: false).isEmpty)
        XCTAssertTrue(previewModal.diagnosticInfoGroups(expanded: true).isEmpty)
        XCTAssertTrue(previewModal.report.hasPrefix("Helium paywall diagnostic\ntrigger: helium_preview_trigger_demo\n"))
        XCTAssertTrue(previewModal.report.contains(previewModal.content.title))
        XCTAssertTrue(previewModal.report.contains(previewModal.content.body))
        XCTAssertFalse(previewModal.report.contains("userId:"))
        XCTAssertFalse(previewModal.report.contains("heliumPersistentId:"))
        XCTAssertFalse(previewModal.report.contains("paddleCustomerId:"))
        XCTAssertFalse(previewModal.report.contains("stripeCustomerId:"))
        XCTAssertFalse(previewModal.report.contains("organizationId:"))
        XCTAssertTrue(previewModal.aiPrompt.contains(previewModal.content.title))
        XCTAssertFalse(previewModal.aiPrompt.contains("userId:"))
        XCTAssertFalse(previewModal.aiPrompt.contains("heliumPersistentId:"))
        XCTAssertFalse(previewModal.aiPrompt.contains("paddleCustomerId:"))
        XCTAssertFalse(previewModal.aiPrompt.contains("stripeCustomerId:"))
        XCTAssertFalse(previewModal.aiPrompt.contains("organizationId:"))
    }

    func testAiPromptWrapsTheSurfaceReport() {
        let modalView = modal(for: .triggerHasNoPaywall, fallbackShown: false)
        XCTAssertEqual(modalView.promptSurface, .paywallNotShown)
        XCTAssertTrue(modalView.aiPrompt.hasPrefix("A Helium paywall was not shown in my app;"))
        XCTAssertTrue(modalView.aiPrompt.contains("```\n\(modalView.report)\n```"))

        let fallbackModalView = modal(for: .forceShowFallback, fallbackShown: true)
        XCTAssertEqual(fallbackModalView.promptSurface, .fallbackShown)
        XCTAssertTrue(
            fallbackModalView.aiPrompt.hasPrefix(
                "The requested Helium paywall was not shown in my app; a bundled fallback paywall was shown instead. Explain why and what to change."
            )
        )
        XCTAssertTrue(fallbackModalView.aiPrompt.contains("```\n\(fallbackModalView.report)\n```"))

        let previewFallbackModalView = modal(
            for: .forceShowFallback,
            fallbackShown: true,
            triggerName: HeliumFetchedConfigManager.HELIUM_PREVIEW_TRIGGER
        )
        XCTAssertEqual(previewFallbackModalView.promptSurface, .paywallPreviews)
        XCTAssertTrue(previewFallbackModalView.aiPrompt.hasPrefix("A Helium paywall was shown in my app;"))

        let infoView = HeliumDiagnosticInfoView(
            info: DiagnosticInfoFixture.full,
            paywall: DiagnosticInfoFixture.paywall
        )
        XCTAssertTrue(infoView.aiPrompt.hasPrefix("A Helium paywall was shown in my app;"))
        XCTAssertTrue(infoView.aiPrompt.contains("```\n\(infoView.report)\n```"))
    }

    func testCopyPromptActionWritesPromptTracksSurfaceAndConfirms() {
        var copiedStrings: [String] = []
        var trackedSurfaces: [DiagnosticPromptMapper.Surface] = []
        let action = DiagnosticPromptCopyAction(
            writeToPasteboard: { copiedStrings.append($0) },
            trackCopy: { trackedSurfaces.append($0) }
        )

        let modalView = modal(for: .triggerHasNoPaywall, fallbackShown: false)
        let first = action.copy(prompt: modalView.aiPrompt, surface: modalView.promptSurface)
        let second = action.copy(prompt: modalView.aiPrompt, surface: modalView.promptSurface)

        let fallbackModalView = modal(for: .forceShowFallback, fallbackShown: true)
        _ = action.copy(prompt: fallbackModalView.aiPrompt, surface: fallbackModalView.promptSurface)

        let infoView = HeliumDiagnosticInfoView(
            info: DiagnosticInfoFixture.full,
            paywall: DiagnosticInfoFixture.paywall
        )
        _ = action.copy(prompt: infoView.aiPrompt, surface: .paywallPreviews)

        XCTAssertEqual(copiedStrings, [modalView.aiPrompt, modalView.aiPrompt, fallbackModalView.aiPrompt, infoView.aiPrompt])
        XCTAssertEqual(trackedSurfaces, [.paywallNotShown, .paywallNotShown, .fallbackShown, .paywallPreviews])
        XCTAssertEqual(first.target, .prompt)
        XCTAssertEqual(second.target, .prompt)
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(
            DiagnosticPromptCopyAction.notice(includesIdentifiers: true),
            "Contains account and payment IDs. Share only in private channels. Copied text is available on your other Apple devices."
        )
        XCTAssertEqual(
            DiagnosticPromptCopyAction.notice(includesIdentifiers: false),
            "Copied text is available on your other Apple devices."
        )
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
