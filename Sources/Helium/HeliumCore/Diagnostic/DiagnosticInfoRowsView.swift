//
//  DiagnosticInfoRowsView.swift
//  Helium
//

import SwiftUI
import UIKit

/// A card of `key  value` rows. Tapping a row copies its value and reports the key back, so the
/// host can confirm the copy; a row without a value is inert.
struct DiagnosticInfoRowsView: View {
    let rows: [DiagnosticInfoRow]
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
        let content = HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(row.key)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
            Spacer(minLength: 8)
            if let value = row.value, !value.isEmpty {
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
            .accessibilityLabel("\(row.key), \(value)")
            .accessibilityHint("Copies the value")
        } else {
            content
                .accessibilityElement(children: .combine)
        }
    }
}

/// A transient confirmation pinned to the bottom of the screen. Replacing the message restarts the
/// timer, so rapid taps read as one toast that keeps up.
struct DiagnosticCopyToast: ViewModifier {
    @Binding var message: String?
    @State private var hideTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        ZStack(alignment: .bottom) {
            content
            if let message {
                Text(message)
                    .font(.footnote.weight(.medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(Color.black.opacity(0.85)))
                    .padding(.bottom, 24)
                    .transition(.opacity)
                    .accessibilityAddTraits(.updatesFrequently)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: message)
        .onChange(of: message) { newValue in
            hideTask?.cancel()
            guard newValue != nil else { return }
            hideTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled else { return }
                message = nil
            }
        }
    }
}

extension View {
    func diagnosticCopyToast(_ message: Binding<String?>) -> some View {
        modifier(DiagnosticCopyToast(message: message))
    }
}
