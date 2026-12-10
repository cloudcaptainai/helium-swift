import SwiftUI
import UIKit

/// The Diagnostic info screen pushed from Paywall Previews: every identifier grouped, each row
/// copyable, and the full report one tap away.
struct HeliumDiagnosticInfoView: View {
    let info: HeliumDiagnosticInfo
    let paywall: DiagnosticPaywallSummary?

    @State private var toast: DiagnosticCopyToastEvent? = nil

    private let rowsMapper = DiagnosticInfoRowsMapper()
    private let reportMapper = DiagnosticReportMapper()

    var groups: [DiagnosticInfoGroup] {
        rowsMapper.groups(info, paywall: paywall)
    }

    var report: String {
        reportMapper.map(info: info, paywall: paywall)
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

                    Button(action: copyReport) {
                        Text("Copy Diagnostic Report")
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Color.blue)
                            .foregroundColor(.white)
                            .cornerRadius(12)
                    }
                    .padding(.top, 4)
                }
                .padding()
            }
        }
        .navigationTitle("Diagnostic Info")
        .navigationBarTitleDisplayMode(.inline)
        .diagnosticCopyToast($toast)
    }

    private func groupCard(_ group: DiagnosticInfoGroup) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(group.title.uppercased())
                .font(.caption2.weight(.bold))
                .kerning(0.8)
                .foregroundColor(.secondary)
            DiagnosticInfoRowsView(rows: group.rows) { row in
                toast = DiagnosticCopyToastEvent("Copied \(row.key)")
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
        toast = DiagnosticCopyToastEvent("Diagnostic report copied")
    }
}
