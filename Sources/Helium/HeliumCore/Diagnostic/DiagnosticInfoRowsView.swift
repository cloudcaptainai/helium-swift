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

/// One copy confirmation with a unique id so repeating the same copy still restarts the toast timer.
struct DiagnosticCopyToastEvent: Equatable {
    let id: UUID
    let message: String

    init(_ message: String, id: UUID = UUID()) {
        self.id = id
        self.message = message
    }
}

/// A transient confirmation pinned to the bottom of the screen. Replacing the event restarts the
/// timer, so rapid or repeated taps read as one toast that keeps up.
struct DiagnosticCopyToast: ViewModifier {
    @Binding var event: DiagnosticCopyToastEvent?
    @State private var hideTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        ZStack(alignment: .bottom) {
            content
            if let event {
                Text(event.message)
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
        .animation(.easeInOut(duration: 0.2), value: event)
        .onChange(of: event) { newValue in
            hideTask?.cancel()
            guard let newValue else { return }
            hideTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled, event?.id == newValue.id else { return }
                event = nil
            }
        }
    }
}

extension View {
    func diagnosticCopyToast(_ event: Binding<DiagnosticCopyToastEvent?>) -> some View {
        modifier(DiagnosticCopyToast(event: event))
    }
}
