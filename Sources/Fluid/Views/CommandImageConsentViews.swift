import AppKit
import SwiftUI

/// Pichi: images of the user's screen leave the device only after the profile allowed it, as with the screen
/// consents of Dictation and Edit Mode. While the profile has not answered, a command that would send its capture
/// shows this card in place of the parent's command review. The answer is kept and can be changed in the approval
/// menu. Without consent the command still runs, and the model gets only its text result.
struct CommandImageConsentCard: View {
    nonisolated enum Answer: CaseIterable {
        case cancel
        case runWithoutImages
        case allow
    }

    @ObservedObject var service: CommandModeService
    let pending: CommandModeService.PendingCommand
    /// Reports each answer's frame in `layoutSpace` in debug builds; only tests read it.
    var onLayout: ((Answer, CGRect) -> Void)?
    static let layoutSpace = "CommandImageConsentCard.layout"
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Allow Command Mode to send images?", systemImage: "photo.on.rectangle")
                .font(self.theme.typography.bodyStrong)
            Text("This command saves a screenshot or an image for the model to look at. Command Mode sends it to the selected model, which may be a cloud service. Your answer is kept; change it in the approval menu.")
                .font(self.theme.typography.bodySmall)
                .foregroundStyle(self.theme.palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            if let purpose = self.pending.purpose {
                Text(purpose).font(self.theme.typography.bodySmall).foregroundStyle(self.theme.palette.secondaryText)
            }
            FluidScrollView {
                Text(self.pending.command)
                    .font(.fluidSystem(size: 13, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 88)
            if let directory = self.pending.workingDirectory {
                Text(directory).font(self.theme.typography.caption).foregroundStyle(self.theme.palette.secondaryText).lineLimit(1)
            }
            FluidGlassControlGroup {
                HStack(spacing: 8) {
                    Spacer()
                    Button("Cancel") {
                        guard self.isCurrent else { return }
                        self.service.cancelPendingCommand()
                    }
                    .fluidGlassAction(quiet: true)
                    .commandImageConsentLayout(.cancel, self.onLayout)
                    Button("Run without images") { self.run(sendingImages: false) }
                        .fluidGlassAction(quiet: true)
                        .commandImageConsentLayout(.runWithoutImages, self.onLayout)
                    Button { self.run(sendingImages: true) } label: {
                        Label("Allow and run", systemImage: "play.fill")
                    }
                    .fluidGlassAction(prominent: true)
                    .commandImageConsentLayout(.allow, self.onLayout)
                }
            }
        }
        .padding(16)
        .background(self.theme.palette.elevatedCardBackground, in: RoundedRectangle(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(self.theme.palette.warning.opacity(0.45)) }
    }

    private var isCurrent: Bool {
        self.service.pendingCommand?.id == self.pending.id && !self.service.isProcessing
    }

    private func run(sendingImages: Bool) {
        let id = self.pending.id
        Task { await self.service.runPendingCommand(id, sendingImages: sendingImages) }
    }
}

extension View {
    /// Shows the image consent in place of the parent's command review until the profile has answered.
    @ViewBuilder
    func commandImageConsent(_ pending: CommandModeService.PendingCommand, service: CommandModeService,
                             onLayout: ((CommandImageConsentCard.Answer, CGRect) -> Void)? = nil) -> some View {
        if service.awaitsImageConsent(for: pending.imagePath) {
            CommandImageConsentCard(service: service, pending: pending, onLayout: onLayout)
        } else {
            self
        }
    }

    fileprivate func commandImageConsentLayout(_ answer: CommandImageConsentCard.Answer,
                                               _ onLayout: ((CommandImageConsentCard.Answer, CGRect) -> Void)?) -> some View {
        #if DEBUG
        let space = CommandImageConsentCard.layoutSpace
        return self.onGeometryChange(for: CGRect.self) { $0.frame(in: .named(space)) } action: { frame in
            onLayout?(answer, frame)
        }
        #else
        return self
        #endif
    }
}

/// Pichi: the same consent as a switch in Command Mode's approval menu. Off is an answer: the model is not asked
/// to look at the screen, and no image is sent.
struct CommandImageSharingToggle: View {
    @ObservedObject var settings: SettingsStore

    var isOn: Binding<Bool> {
        Binding(get: { self.settings.commandModeImageSharing == true }, set: { self.settings.commandModeImageSharing = $0 })
    }

    var body: some View {
        Divider()
        Toggle("Send screenshots and images", isOn: self.isOn)
    }
}

/// Pichi: asks before an image the user attaches is sent, until the profile has allowed it.
@MainActor
enum CommandImageSharingPrompt {
    /// Whether the image may be attached and sent. Attaching is an explicit request, so it can also turn a
    /// declined answer into consent; cancelling the question leaves the answer as it was.
    static func allowsSending(settings: SettingsStore? = nil, ask: (() async -> Bool)? = nil) async -> Bool {
        let settings = settings ?? .shared
        if settings.commandModeImageSharing == true { return true }
        let allowed = if let ask { await ask() } else { await self.askWithAlert() }
        guard allowed else { return false }
        settings.commandModeImageSharing = true
        return settings.commandModeImageSharing == true
    }

    static func askWithAlert() async -> Bool {
        let alert = NSAlert()
        alert.messageText = AppLocalization.text("Allow Command Mode to send images?")
        alert.informativeText = AppLocalization.text(
            "Command Mode sends the attached image to the selected model, which may be a cloud service. Your answer is kept; change it in the approval menu."
        )
        alert.addButton(withTitle: AppLocalization.text("Allow"))
        alert.addButton(withTitle: AppLocalization.text("Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }
}
