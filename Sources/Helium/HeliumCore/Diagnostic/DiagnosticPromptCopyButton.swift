//
//  DiagnosticPromptCopyButton.swift
//  Helium
//

import SwiftUI
import UIKit

/// Shared clipboard + telemetry wiring for copying an AI diagnostic prompt across both diagnostic
/// surfaces.
struct DiagnosticPromptCopyAction {
    static let sharingNotice = "Contains account and payment IDs. Share only in private channels. Copied text is available on your other Apple devices."
    static let universalClipboardNotice = "Copied text is available on your other Apple devices."

    static func notice(includesIdentifiers: Bool) -> String {
        includesIdentifiers ? sharingNotice : universalClipboardNotice
    }

    let writeToPasteboard: (String) -> Void
    let trackCopy: (DiagnosticPromptMapper.Surface) -> Void

    init(
        writeToPasteboard: @escaping (String) -> Void = { UIPasteboard.general.string = $0 },
        trackCopy: @escaping (DiagnosticPromptMapper.Surface) -> Void = { surface in
            trackSdkApiCall(.copyDiagnosticPrompt, [
                "surface": surface.rawValue,
            ])
        }
    ) {
        self.writeToPasteboard = writeToPasteboard
        self.trackCopy = trackCopy
    }

    @discardableResult
    func copy(prompt: String, surface: DiagnosticPromptMapper.Surface) -> DiagnosticCopyConfirmation {
        writeToPasteboard(prompt)
        trackCopy(surface)
        return DiagnosticCopyConfirmation(.prompt)
    }
}

/// Shared "Copy prompt for AI" secondary action and private-sharing notice used by both
/// `HeliumPaywallDiagnosticView` and `HeliumDiagnosticInfoView`.
struct DiagnosticPromptCopyButton: View {
    let prompt: String
    let surface: DiagnosticPromptMapper.Surface
    @Binding var copied: DiagnosticCopyConfirmation?
    var includesIdentifiers: Bool = true
    var copyAction: DiagnosticPromptCopyAction = DiagnosticPromptCopyAction()

    var body: some View {
        VStack(spacing: 4) {
            Button {
                copied = copyAction.copy(prompt: prompt, surface: surface)
            } label: {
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

            Text(DiagnosticPromptCopyAction.notice(includesIdentifiers: includesIdentifiers))
                .font(.caption2)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        }
    }
}
