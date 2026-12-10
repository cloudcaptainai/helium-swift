import SwiftUI
import UIKit

/// The Diagnostic info screen pushed from Paywall Previews: every identifier grouped, each row
/// copyable, and the full report one tap away.
struct HeliumDiagnosticInfoView: View {
    let info: HeliumDiagnosticInfo
    let paywall: DiagnosticPaywallSummary?

    @State private var copied: DiagnosticCopyConfirmation? = nil

    private var copiedRowId: String? {
        if case let .row(id) = copied?.target {
            return id
        }
        return nil
    }

    private let rowsMapper = DiagnosticInfoRowsMapper()
    private let reportMapper = DiagnosticReportMapper()
    private let promptMapper = DiagnosticPromptMapper()

    var groups: [DiagnosticInfoGroup] {
        rowsMapper.groups(info, paywall: paywall)
    }

    var report: String {
        reportMapper.map(info: info, paywall: paywall)
    }

    var aiPrompt: String {
        promptMapper.map(report: report, surface: .paywallPreviews)
    }

    var body: some View {
        ZStack {
            Color(UIColor { traitCollection in
                traitCollection.userInterfaceStyle == .dark ? .black : .systemGroupedBackground
            })
            .ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Tap any value to copy it. The report includes every field below.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    ForEach(groups) { group in
                        groupCard(group)
                    }

                    VStack(spacing: 8) {
                        Button(action: copyReport) {
                            Group {
                                if copied?.target == .report {
                                    HStack(spacing: 6) {
                                        Image(systemName: "checkmark")
                                        Text("Copied")
                                    }
                                } else {
                                    Text("Copy Diagnostic Report")
                                }
                            }
                            .font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Color.blue)
                            .foregroundColor(.white)
                            .cornerRadius(12)
                        }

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
                    }
                    .padding(.top, 4)
                }
                .padding()
            }
        }
        .navigationTitle("Diagnostic Info")
        .navigationBarTitleDisplayMode(.inline)
        .diagnosticCopyConfirmation($copied)
    }

    private func groupCard(_ group: DiagnosticInfoGroup) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(group.title.uppercased())
                .font(.caption2.weight(.bold))
                .kerning(0.8)
                .foregroundColor(.secondary)
            DiagnosticInfoRowsView(rows: group.rows, copiedRowId: copiedRowId) { row in
                copied = DiagnosticCopyConfirmation(.row(row.id))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(Color(UIColor { traitCollection in
                traitCollection.userInterfaceStyle == .dark ? .systemGroupedBackground : .white
            }))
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
            "surface": DiagnosticPromptMapper.Surface.paywallPreviews.rawValue,
        ])
    }
}
