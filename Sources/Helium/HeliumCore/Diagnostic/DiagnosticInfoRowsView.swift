//
//  DiagnosticInfoRowsView.swift
//  Helium
//

import SwiftUI
import UIKit

/// A card of `key  value` rows. Tapping a row copies its value and reports the key back, so the
/// host can show an inline "Copied" confirmation in the tapped row; a row without a value is inert.
struct DiagnosticInfoRowsView: View {
    let rows: [DiagnosticInfoRow]
    var copiedRowId: String? = nil
    let onCopied: (DiagnosticInfoRow) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 {
                    Divider()
                }
                rowView(row)
            }
        }
    }

    @ViewBuilder
    private func rowView(_ row: DiagnosticInfoRow) -> some View {
        let isCopied = copiedRowId == row.id
        let content = HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(row.key)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
            Spacer(minLength: 8)
            if isCopied {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                    Text("Copied")
                        .font(.caption.weight(.semibold))
                }
                .foregroundColor(.green)
            } else if let value = row.value, !value.isEmpty {
                Text(value)
                    .font(.caption.monospaced())
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else {
                Text("not set")
                    .font(.caption.italic())
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 9)
        .contentShape(Rectangle())

        if let value = row.value, !value.isEmpty {
            Button {
                UIPasteboard.general.string = value
                onCopied(row)
            } label: {
                content
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(row.key), \(isCopied ? "Copied" : value)")
            .accessibilityHint("Copies the value")
        } else {
            content
                .accessibilityElement(children: .combine)
        }
    }
}

/// Identifies which copyable field or action is currently showing its inline "Copied" confirmation.
enum DiagnosticCopyTarget: Equatable {
    case row(String)
    case report
    case prompt
    case trigger
    case url
}

/// One inline copy confirmation with a unique id so repeating the same copy still restarts the
/// timer.
struct DiagnosticCopyConfirmation: Equatable {
    let id: UUID
    let target: DiagnosticCopyTarget

    init(_ target: DiagnosticCopyTarget, id: UUID = UUID()) {
        self.id = id
        self.target = target
    }
}

/// Auto-clears the active inline copy confirmation after a short interval, restarting the timer
/// whenever a new confirmation arrives (even for the same target).
struct DiagnosticCopyConfirmationReset: ViewModifier {
    @Binding var confirmation: DiagnosticCopyConfirmation?
    @State private var hideTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .animation(.easeInOut(duration: 0.2), value: confirmation)
            .onChange(of: confirmation) { newValue in
                hideTask?.cancel()
                guard let newValue else { return }
                hideTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    guard !Task.isCancelled, confirmation?.id == newValue.id else { return }
                    confirmation = nil
                }
            }
    }
}

extension View {
    func diagnosticCopyConfirmation(_ confirmation: Binding<DiagnosticCopyConfirmation?>) -> some View {
        modifier(DiagnosticCopyConfirmationReset(confirmation: confirmation))
    }
}
