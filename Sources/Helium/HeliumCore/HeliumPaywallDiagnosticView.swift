//
//  HeliumPaywallDiagnosticView.swift
//  Helium
//
//  Diagnostic modal shown when a paywall fails to display or is skipped.
//
//  All displayed copy arrives as an authored `DiagnosticContent`, so nothing here has to infer
//  meaning — or a CTA destination — from message text.
//

import SwiftUI
import UIKit

// MARK: - SwiftUI View

struct HeliumPaywallDiagnosticView: View {
    let content: DiagnosticContent
    let triggerName: String

    /// True when a fallback paywall is on screen behind this modal, which makes the authored
    /// outcome inapplicable: it describes a user who got no paywall at all.
    let fallbackShown: Bool

    let onDismiss: () -> Void

    /// Snapshot taken when the modal is built, so what the developer reads, copies row by row and
    /// copies as the report are the same values.
    var info: HeliumDiagnosticInfo = .live()
    var includesDiagnosticIdentifiers: Bool = HeliumDiagnosticGate.allowsDiagnosticIdentifiers()

    @State private var doNotShowAgain: Bool = UserDefaults.standard.bool(forKey: HeliumDiagnosticGate.doNotShowAgainKey)
    @State private var diagnosticInfoExpanded = false
    @State private var copied: DiagnosticCopyConfirmation? = nil

    private var copiedRowId: String? {
        if case let .row(id) = copied?.target {
            return id
        }
        return nil
    }

    private let styleMapper = DiagnosticCategoryStyleMapper()
    private let reportMapper = DiagnosticReportMapper()
    private let promptMapper = DiagnosticPromptMapper()
    private let rowsMapper = DiagnosticInfoRowsMapper()

    private var style: DiagnosticCategoryStyle {
        styleMapper.map(content.category)
    }

    var report: String {
        if includesDiagnosticIdentifiers {
            return reportMapper.map(content, trigger: triggerName, info: info)
        }
        return reportMapper.map(content, trigger: triggerName, sdkVersion: info.sdkVersion)
    }

    var promptSurface: DiagnosticPromptMapper.Surface {
        if fallbackShown {
            return isForPreview ? .paywallPreviews : .fallbackShown
        }
        return .paywallNotShown
    }

    var aiPrompt: String {
        promptMapper.map(report: report, surface: promptSurface)
    }

    /// Collapsed, the four values support asks for first; expanded, every group. Either way the
    /// report carries everything when diagnostic identifiers are allowed on this build.
    func diagnosticInfoGroups(expanded: Bool) -> [DiagnosticInfoGroup] {
        guard includesDiagnosticIdentifiers else { return [] }
        if expanded {
            return rowsMapper.groups(info, paywall: nil)
        }
        return [DiagnosticInfoGroup(title: "Diagnostic info", rows: rowsMapper.summary(info))]
    }

    private var isForPreview: Bool {
        HeliumFetchedConfigManager.isPreviewTrigger(triggerName)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                bannerStrip

                VStack(alignment: .leading, spacing: 0) {
                    overline
                    title
                    if !isForPreview {
                        triggerPill
                    }
                    bodyText
                    usersCallout
                    if includesDiagnosticIdentifiers {
                        diagnosticInfoSection
                    }
                    primaryAction
                    secondaryAction
                    copyPromptAction
                    if !isForPreview {
                        doNotShowAgainToggle
                    }
                    footer
                }
                .padding(.horizontal, 28)
                .padding(.top, 24)
                .padding(.bottom, 30)
            }
        }
        .diagnosticCopyConfirmation($copied)
    }

    // MARK: - Elements

    /// Full-width tinted row. The modal is classifiable before a single word of prose is read.
    private var bannerStrip: some View {
        HStack(spacing: 10) {
            Image(systemName: style.systemImageName)
                .font(.body)
            Text(content.category.bannerLabel)
                .font(.subheadline.weight(.bold))
                .kerning(0.8)
            Spacer()
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
            }
            .accessibilityLabel("Dismiss")
        }
        .foregroundColor(style.foreground)
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
        .background(style.background)
    }

    /// Branding demotes so the diagnosis can promote.
    private var overline: some View {
        Text("HELIUM PAYWALL DIAGNOSTIC")
            .font(.caption2.weight(.bold))
            .kerning(1)
            .foregroundColor(.secondary)
    }

    private var title: some View {
        Text(content.title)
            .font(.title.weight(.bold))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 10)
    }

    private var triggerPill: some View {
        Button(action: {
            UIPasteboard.general.string = triggerName
            copied = DiagnosticCopyConfirmation(.trigger)
        }) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Trigger")
                    .font(.subheadline)
                Text(triggerName)
                    .font(.title3.weight(.semibold))
                Text(copied?.target == .trigger ? "Copied" : "(tap to copy)")
                    .font(.caption2)
                    .opacity(0.7)
            }
            .foregroundColor(triggerTextColor)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(triggerBackgroundColor)
            .cornerRadius(12)
        }
        .padding(.top, 20)
    }

    private var bodyText: some View {
        Text(content.body)
            .font(.body)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 20)
    }

    /// The outcome this modal can honestly state, or nil when a rendered fallback paywall means the
    /// authored one does not apply.
    var usersWillSeeText: String? {
        fallbackShown ? nil : content.usersWillSee
    }

    /// A distinct element rather than body prose: it answers the tester's actual question, did real
    /// customers get a broken experience?
    ///
    /// Dropped whole, remediation link included, when there is no outcome to state. Advice to add a
    /// fallback paywall reads as nonsense next to one that is on screen.
    @ViewBuilder
    private var usersCallout: some View {
        if let outcome = usersWillSeeText {
            VStack(alignment: .leading, spacing: 6) {
                Text("WHAT REAL USERS SEE")
                    .font(.caption2.weight(.bold))
                    .kerning(0.8)
                    .foregroundColor(.secondary)
                Text(outcome)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                usersCalloutLink
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color(.secondarySystemBackground))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color(.separator), lineWidth: 1)
            )
            .padding(.top, 20)
        }
    }

    /// A `Button` rather than a `Link` so an unparseable URL still renders the remediation, inert,
    /// instead of dropping it from the callout entirely. Tinted with the modal's own blue rather
    /// than the host app's accent, which is arbitrary and can land illegibly on this background.
    @ViewBuilder
    private var usersCalloutLink: some View {
        if let link = content.usersWillSeeLink {
            Button(action: { open(link.url) }) {
                Text(link.label)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.blue)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
            }
            .accessibilityAddTraits(.isLink)
        }
    }

    private var diagnosticInfoSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                diagnosticInfoExpanded.toggle()
            } label: {
                HStack {
                    Text("DIAGNOSTIC INFO")
                        .font(.caption2.weight(.bold))
                        .kerning(0.8)
                        .foregroundColor(.secondary)
                    Spacer()
                    Image(systemName: diagnosticInfoExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Diagnostic info")
            .accessibilityValue(diagnosticInfoExpanded ? "Expanded" : "Collapsed")

            ForEach(diagnosticInfoGroups(expanded: diagnosticInfoExpanded)) { group in
                VStack(alignment: .leading, spacing: 4) {
                    if diagnosticInfoExpanded {
                        Text(group.title.uppercased())
                            .font(.caption2.weight(.semibold))
                            .kerning(0.6)
                            .foregroundColor(.secondary)
                            .padding(.top, 6)
                    }
                    DiagnosticInfoRowsView(rows: group.rows, copiedRowId: copiedRowId) { row in
                        copied = DiagnosticCopyConfirmation(.row(row.id))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(.secondarySystemBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color(.separator), lineWidth: 1)
        )
        .padding(.top, 20)
    }

    @ViewBuilder
    private var primaryAction: some View {
        switch content.cta {
        case let .openUrl(label, urlString):
            HStack(spacing: 12) {
                filledCtaButton(label) { open(urlString) }
                Button(action: {
                    UIPasteboard.general.string = urlString
                    copied = DiagnosticCopyConfirmation(.url)
                }) {
                    Image(systemName: copied?.target == .url ? "checkmark" : "doc.on.doc")
                        .font(.body)
                        .padding(14)
                        .background(Color(.systemGray5))
                        .cornerRadius(12)
                }
                .accessibilityLabel(copied?.target == .url ? "URL copied" : "Copy URL")
            }
            .padding(.top, 24)

        // The report is the only action worth offering — no support URL is invented for it.
        case .copyReport:
            filledCtaButton(
                copied?.target == .report ? "Copied" : "Copy Diagnostic Report",
                systemImage: copied?.target == .report ? "checkmark" : nil,
                action: copyReport
            )
            .padding(.top, 24)
        }
    }

    /// Hidden when copying the report is already the primary CTA.
    @ViewBuilder
    private var secondaryAction: some View {
        if case .openUrl = content.cta {
            Button(action: copyReport) {
                Group {
                    if copied?.target == .report {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark")
                            Text("Copied")
                        }
                        .foregroundColor(.green)
                    } else {
                        Text("Copy Diagnostic Report")
                            .foregroundColor(.secondary)
                    }
                }
                .font(.subheadline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .padding(.top, 4)
        }
    }

    private var copyPromptAction: some View {
        Button(action: copyPromptForAI) {
            Group {
                if copied?.target == .prompt {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark")
                        Text("Copied")
                    }
                    .foregroundColor(.green)
                } else {
                    Text("Copy prompt for AI")
                        .foregroundColor(.secondary)
                }
            }
            .font(.subheadline)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .padding(.top, 4)
    }

    private func filledCtaButton(
        _ label: String,
        systemImage: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let systemImage {
                    Image(systemName: systemImage)
                }
                Text(label)
            }
            .font(.body.weight(.semibold))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(Color.blue)
            .foregroundColor(.white)
            .cornerRadius(12)
        }
    }

    private func copyReport() {
        UIPasteboard.general.string = report
        copied = DiagnosticCopyConfirmation(.report)
    }

    private func copyPromptForAI() {
        UIPasteboard.general.string = aiPrompt
        copied = DiagnosticCopyConfirmation(.prompt)
        trackSdkApiCall(.copyDiagnosticPrompt, [
            "surface": promptSurface.rawValue,
        ])
    }

    private var doNotShowAgainToggle: some View {
        Toggle(isOn: $doNotShowAgain) {
            Text("Do not show again on this device")
                .font(.subheadline)
        }
        .toggleStyle(CheckboxToggleStyle())
        .onChange(of: doNotShowAgain) { newValue in
            UserDefaults.standard.set(newValue, forKey: HeliumDiagnosticGate.doNotShowAgainKey)
        }
        .padding(.top, 20)
    }

    /// The visibility disclaimer is only true on the non-preview path: dashboard previews bypass
    /// the display flag, so the claim may not render there.
    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !isForPreview {
                Text("Visible in debug builds, and in TestFlight builds unless disabled from the Helium dashboard. Production users never see this.\n\nYou can disable it by setting Helium.config.paywallNotShownDiagnosticDisplayEnabled to false.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            Text("Reason code: \(content.reasonCode)")
                .font(.caption2.monospaced())
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 28)
    }

    // MARK: - Colors

    private var triggerTextColor: Color {
        RGB.dynamicColor(light: RGB(r: 44, g: 112, b: 106), dark: RGB(r: 127, g: 216, b: 201))
    }

    private var triggerBackgroundColor: Color {
        RGB.dynamicColor(light: RGB(r: 213, g: 248, b: 239), dark: RGB(r: 18, g: 59, b: 53))
    }

    /// An unopenable link is not worth crashing or trapping over — the copy-URL affordance beside
    /// the CTA still gets the developer where they are going.
    private func open(_ urlString: String) {
        guard let url = URL(string: urlString) else { return }
        UIApplication.shared.open(url)
    }
}

// MARK: - Checkbox Toggle Style

struct CheckboxToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            Image(systemName: configuration.isOn ? "checkmark.square.fill" : "square")
                .foregroundColor(configuration.isOn ? .blue : .secondary)
                .font(.system(size: 20))
            configuration.label
        }
        .onTapGesture {
            configuration.isOn.toggle()
        }
    }
}

// MARK: - Presentation

extension HeliumPaywallDiagnosticView {

    private static var isCurrentlyPresented = false
    private static weak var presentedController: UIViewController?
    private static var diagnosticWindow: UIWindow?

    /// Dismisses the diagnostic view if it is currently presented.
    @MainActor
    static func dismissIfPresented() {
        guard isCurrentlyPresented, let controller = presentedController else { return }
        controller.dismiss(animated: false)
        tearDown()
    }

    private static func tearDown() {
        isCurrentlyPresented = false
        presentedController = nil
        diagnosticWindow?.isHidden = true
        diagnosticWindow = nil
    }

    /// Last line of defense: re-checks only availability (the display flag, build and environment,
    /// the server permission) because callers reach the main actor asynchronously and those flags
    /// can change on the way. Whether the outcome deserves an unprompted modal remains the caller's
    /// judgement and is not re-verified here.
    ///
    /// - Parameter fallbackShown: true when a fallback paywall is on screen behind the diagnostic.
    @MainActor
    static func presentIfNeeded(trigger: String, content: DiagnosticContent, fallbackShown: Bool) {
        guard !isCurrentlyPresented else { return }
        guard HeliumDiagnosticGate.isEnabledNow(trigger: trigger) else { return }
        present(content: content, triggerName: trigger, fallbackShown: fallbackShown)
    }

    @MainActor
    private static func present(content: DiagnosticContent, triggerName: String, fallbackShown: Bool) {
        guard let windowScene = UIWindowHelper.findActiveWindow()?.windowScene else { return }

        isCurrentlyPresented = true

        let diagnosticView = HeliumPaywallDiagnosticView(
            content: content,
            triggerName: triggerName,
            fallbackShown: fallbackShown,
            onDismiss: {
                presentedController?.dismiss(animated: true) {
                    tearDown()
                }
            }
        )

        let hostingController = UIHostingController(rootView: diagnosticView)
        hostingController.modalPresentationStyle = .fullScreen

        let window = UIWindow(windowScene: windowScene)
        let containerVC = UIViewController()
        window.rootViewController = containerVC
        window.windowLevel = .alert + 1
        window.makeKeyAndVisible()

        diagnosticWindow = window
        presentedController = hostingController

        containerVC.present(hostingController, animated: true)
    }
}
