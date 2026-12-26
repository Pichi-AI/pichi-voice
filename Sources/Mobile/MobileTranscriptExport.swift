import SwiftUI

/// What one recording can be shared as.
enum MobileTranscriptExport: String, CaseIterable {
    case text, json, protectedText, audio

    var title: String {
        switch self {
        case .text: return "Export as Text"
        case .json: return "Export as JSON"
        case .protectedText: return "Export Protected Transcript"
        case .audio: return "Export Audio"
        }
    }

    var identifier: String {
        switch self {
        case .text: return "transcript.exportText"
        case .json: return "transcript.exportJSON"
        case .protectedText: return "transcript.exportProtected"
        case .audio: return "transcript.exportAudio"
        }
    }
}

/// The format stays with its recording while the choices close and before the system share sheet opens.
struct MobileTranscriptExportRequest: Identifiable, Equatable {
    let id: MeetingSessionID
    var choice: MobileTranscriptExport?

    /// A late dismissal must neither close another recording's choices nor erase an accepted choice.
    static func of(_ id: MeetingSessionID, in request: Binding<Self?>) -> Binding<Self?> {
        func visible() -> Self? {
            guard let current = request.wrappedValue, current.id == id, current.choice == nil else { return nil }
            return current
        }
        return Binding(get: visible, set: { next in
            guard visible() != nil, next == nil || next?.id == id else { return }
            request.wrappedValue = next
        })
    }

    static func takeChoice(for id: MeetingSessionID, in request: Binding<Self?>) -> MobileTranscriptExport? {
        guard let current = request.wrappedValue, current.id == id, let choice = current.choice else { return nil }
        request.wrappedValue = nil
        return choice
    }
}

/// The choices that fit a recording, and which of them can run now.
struct MobileTranscriptExportOptions: Equatable {
    let hasText: Bool
    let canProtect: Bool
    let hasAudio: Bool
    /// Saved audio whose voices were changed needs its own caution.
    let masksVoices: Bool

    init(hasText: Bool, canProtect: Bool, hasAudio: Bool, masksVoices: Bool) {
        self.hasText = hasText
        self.canProtect = canProtect
        self.hasAudio = hasAudio
        self.masksVoices = masksVoices
    }

    init(_ session: MeetingSession) {
        self.init(
            hasText: session.hasTranscriptText,
            canProtect: MeetingTranscriptExporter.canExportProtectedTranscript(session),
            hasAudio: session.hasFinalizedAudio && session.retention.audioDeletedAt == nil,
            masksVoices: session.maskSavedVoices == true
        )
    }

    var offersAnything: Bool { self.hasText || self.hasAudio }

    func allows(_ export: MobileTranscriptExport) -> Bool {
        switch export {
        case .text, .json: return self.hasText
        case .protectedText: return self.hasText && self.canProtect
        case .audio: return self.hasAudio
        }
    }

    var textCaution: String {
        AppBrand.text("Exported transcripts are outside FluidVoice's retention controls and may be indexed or synced by other apps.")
    }

    var audioCaution: String {
        AppLocalization.text(
            self.masksVoices
                ? "Voices in this recording were changed. Shared audio may still contain sensitive information and is outside app retention controls."
                : "Exported audio includes the original voices and sensitive information. It is outside app retention controls."
        )
    }
}

/// Sharing starts here, so each privacy caution is read at the moment it applies.
struct MobileTranscriptExportSheet: View {
    let options: MobileTranscriptExportOptions
    let choose: (MobileTranscriptExport) -> Void
    let close: () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        NavigationStack {
            List {
                if self.options.hasText {
                    Section {
                        self.row(.text); self.row(.json); self.row(.protectedText)
                    } footer: {
                        self.caution(self.options.textCaution)
                    }
                }
                if self.options.hasAudio {
                    Section {
                        self.row(.audio)
                    } footer: {
                        self.caution(self.options.audioCaution)
                    }
                }
            }
            .navigationTitle(AppLocalization.text("Export"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalization.text("Close"), action: self.close).accessibilityIdentifier("transcript.export.close")
                }
            }
        }
        // System list rows and a system Close button, not the app's outlined buttons.
        .buttonStyle(.automatic)
        .presentationDetents([.medium, .large])
    }

    private func row(_ export: MobileTranscriptExport) -> some View {
        Button { self.choose(export) } label: {
            Text(AppLocalization.text(export.title)).font(self.theme.typography.body)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .disabled(!self.options.allows(export))
        .accessibilityIdentifier(export.identifier)
    }

    private func caution(_ text: String) -> some View {
        Text(text).font(self.theme.typography.caption).foregroundStyle(self.theme.palette.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }
}
