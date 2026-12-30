import AVKit
import PichiTextPrivacy
import SwiftUI

struct RecordingShareSheet: View {
    let presentation: RecordingSharePresentation
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var profiles = PrivateProfileService.shared

    var body: some View {
        Group {
            if profiles.isPrivateDataVisible, let flow = presentation.flow {
                RecordingSharePanel(flow: flow)
            } else {
                VStack(spacing: 16) {
                    Text(AppLocalization.text("Sign in and choose the workspace that owns this recording. Guest recordings stay on this device."))
                    Button(AppLocalization.text("Close")) { dismiss() }
                        .accessibilityIdentifier("recordingShare.closeGuest")
                }.padding()
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 520, maxWidth: 640)
        .pichiSheetHeight(min: 300, ideal: 540, max: 720)
        #endif
        .onChange(of: profiles.projectionRevision) { _, _ in dismiss() }
        .onDisappear { Task { await presentation.flow?.close() } }
    }
}

struct RecordingSharePanel: View {
    @ObservedObject var flow: RecordingShareFlow
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var asksToDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: theme.metrics.spacing.md) {
            HStack {
                Text(AppLocalization.text("Save to Pichi")).font(theme.typography.bodyStrong)
                Spacer()
                Button(AppLocalization.text("Close")) { dismiss() }
                    .disabled(flow.busy)
                    .accessibilityIdentifier("recordingShare.close")
            }
            Text(verbatim: flow.workspace).foregroundStyle(theme.palette.secondaryText)
            ScrollView {
                VStack(alignment: .leading, spacing: theme.metrics.spacing.md) {
                    if let problem = flow.problem {
                        HStack(alignment: .firstTextBaseline, spacing: theme.metrics.spacing.sm) {
                            Image(systemName: "exclamationmark.triangle")
                                .foregroundStyle(theme.palette.readableText(theme.palette.warning))
                                .accessibilityHidden(true)
                            Text(problem.message)
                                .foregroundStyle(theme.palette.readableText(theme.palette.warning, minimumContrast: 4.5))
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("recordingShare.error")
                        }
                    }
                    if let activity = flow.activity {
                        ProgressView(activity.message)
                    } else if flow.hasAttempt {
                        Button(AppLocalization.text("Retry")) { flow.retry() }
                            .accessibilityIdentifier("recordingShare.retry")
                    } else {
                        content
                    }
                    if flow.canCancel {
                        Button(AppLocalization.text("Cancel")) { flow.cancel() }
                            .accessibilityIdentifier("recordingShare.cancel")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, theme.metrics.spacing.sm)
            }
        }
        .padding()
        .font(theme.typography.body)
        .interactiveDismissDisabled(flow.busy)
        .onAppear { flow.open() }
        .onChange(of: flow.step) { _, step in if step == .closed { dismiss() } }
        .confirmationDialog(
            AppLocalization.text("Delete the Pichi copy and all its links? The local recording will stay on this device."),
            isPresented: $asksToDelete,
            titleVisibility: .visible
        ) {
            Button(AppLocalization.text("Delete from Pichi"), role: .destructive) { flow.deleteSaved() }
        }
    }

    @ViewBuilder private var content: some View {
        switch flow.step {
        case .opening:
            if flow.problem != nil { Button(AppLocalization.text("Retry")) { flow.open() } }
        case .choose:
            Text(AppLocalization.text("Choose what to save privately. This does not start analysis or grant anyone access."))
            choices(flow.options)
            if !flow.options.transcript {
                Text(AppLocalization.text("Only a protected transcript can be sent.")).font(theme.typography.caption)
            }
            if flow.selection.transcript {
                Text(AppLocalization.text("Only the transcript is redacted on this device. Check it before sending. Audio and video may identify people."))
                    .font(theme.typography.caption)
            }
            if flow.problem == .needsModel && flow.selection.transcript {
                Button(AppLocalization.text("Download privacy model and preview")) { flow.prepare(downloadAllowed: true) }
                    .disabled(!flow.canPrepare).accessibilityIdentifier("recordingShare.download")
            } else {
                Button(AppLocalization.text("Preview")) { flow.prepare() }
                    .disabled(!flow.canPrepare).accessibilityIdentifier("recordingShare.preview")
            }
        case .preview:
            if let preview = flow.preview {
                summary(preview.selection)
                Text(verbatim: size(preview.totalBytes)).font(theme.typography.bodyStrong)
                if let end = preview.export.earlyVideoEnd {
                    let time = Duration.seconds(end).formatted(.time(pattern: .hourMinuteSecond))
                    Text(verbatim: AppLocalization.format("Video ends at %@. The full audio mix is included.", time))
                        .font(theme.typography.bodySmall)
                        .accessibilityIdentifier("recordingShare.videoEnd")
                }
                if let url = preview.export.mediaURL {
                    RecordingSharePlayer(url: url).frame(height: preview.selection.video ? 210 : 90)
                }
                if let text = preview.text {
                    if preview.export.sourceFingerprint != nil {
                        Text(verbatim: text).font(theme.typography.bodySmall).frame(maxWidth: .infinity, alignment: .leading)
                        Toggle(AppLocalization.text("I reviewed the protected transcript and approve sending this copy."), isOn: $flow.reviewedText)
                            .accessibilityIdentifier("recordingShare.reviewed")
                    } else {
                        DisclosureGroup(AppLocalization.text("Preview protected transcript")) {
                            Text(verbatim: text).font(theme.typography.bodySmall).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                HStack {
                    Button(AppLocalization.text("Back")) { flow.back() }
                        .accessibilityIdentifier("recordingShare.backToSelection")
                    Spacer()
                    Button(AppLocalization.text("Save to Pichi")) { flow.save() }
                        .disabled(!flow.canSave)
                        .shareAction(theme).accessibilityIdentifier("recordingShare.save")
                }
            }
        case .saved:
            if let saved = flow.saved, let url = flow.ownerURL {
                if flow.savedBeforeCancel {
                    Text(AppLocalization.text("Pichi saved the recording before cancellation. It remains in your history."))
                        .accessibilityIdentifier("recordingShare.savedBeforeCancel")
                }
                Label(AppLocalization.text("Saved in your Pichi history"), systemImage: "checkmark.circle")
                if let title = saved.title { Text(verbatim: title) }
                summary(saved.content)
                if let bytes = saved.media?.size { Text(verbatim: size(bytes)) }
                Link(AppLocalization.text("Open in Pichi"), destination: url)
                Button(AppLocalization.text("Share via Pichi")) { flow.manage() }
                    .shareAction(theme).accessibilityIdentifier("recordingShare.manage")
                Divider()
                Button(AppLocalization.text("Delete from Pichi"), role: .destructive) { asksToDelete = true }
                    .accessibilityIdentifier("recordingShare.delete")
            }
        case .sharing, .revoked:
            share
        case .confirmGrant:
            if let grant = flow.grant {
                Text(verbatim: grant.recipient.label).font(theme.typography.bodyStrong)
                summary(grant.content)
                Text(AppLocalization.format("Access until %@", date(grant.expires)))
                Text(AppLocalization.text("Only this member can open the link. Send it to them after it is ready."))
                HStack {
                    Button(AppLocalization.text("Back")) { flow.back() }
                    Spacer()
                    Button(AppLocalization.text("Grant access")) { flow.share() }
                        .shareAction(theme).accessibilityIdentifier("recordingShare.grant")
                }
            }
        case .deleted: Text(AppLocalization.text("The Pichi copy and its links were deleted."))
        case .closed: EmptyView()
        }
    }

    @ViewBuilder private var share: some View {
        Button(AppLocalization.text("Back")) { flow.back() }
        if flow.step == .revoked {
            Text(AppLocalization.text("Access revoked. Your Pichi recording is still saved."))
        }
        ForEach(flow.links) { link in
            VStack(alignment: .leading, spacing: theme.metrics.spacing.sm) {
                if link.id == flow.readyID { Label(AppLocalization.text("Link ready"), systemImage: "checkmark.circle") }
                Text(verbatim: flow.members.first { $0.id == link.recipient }?.label ?? "#\(link.recipient)")
                summary(link.content)
                Text(AppLocalization.format("Access until %@", date(link.expiry)))
                HStack {
                    Button(flow.copiedID == link.id ? AppLocalization.text("Copied") : AppLocalization.text("Copy link")) {
                        flow.copy(link) { url in
                            #if os(macOS)
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(url.absoluteString, forType: .string)
                            #else
                            UIPasteboard.general.string = url.absoluteString
                            #endif
                        }
                    }.accessibilityIdentifier("recordingShare.copy")
                    Spacer()
                    Button(AppLocalization.text("Revoke access"), role: .destructive) { flow.revoke(link) }
                        .accessibilityIdentifier("recordingShare.revoke")
                }
                Divider()
            }
        }
        if flow.members.isEmpty {
            Text(AppLocalization.text("No eligible recipients in this workspace."))
        } else if let saved = flow.saved {
            Picker(AppLocalization.text("Recipient"), selection: $flow.recipient) {
                Text(AppLocalization.text("Choose a member")).tag(Int?.none)
                ForEach(flow.members) { member in Text(verbatim: member.label).tag(Optional(member.id)) }
            }.accessibilityIdentifier("recordingShare.recipient")
            Picker(AppLocalization.text("Access duration"), selection: $flow.days) {
                Text(AppLocalization.text("1 day")).tag(1)
                Text(AppLocalization.text("7 days")).tag(7)
                Text(AppLocalization.text("30 days")).tag(30)
            }
            choices(saved.content)
            Button(AppLocalization.text("Review access")) { flow.reviewGrant() }
                .disabled(!flow.canGrant).accessibilityIdentifier("recordingShare.review")
        }
    }

    @ViewBuilder private func choices(_ options: RecordingShare.Content) -> some View {
        Toggle(AppLocalization.text("Protected transcript"), isOn: $flow.selection.transcript)
            .disabled(!options.transcript).accessibilityIdentifier("recordingShare.transcript")
        Toggle(AppLocalization.text("Mixed audio"), isOn: $flow.selection.audio)
            .disabled(!options.audio).accessibilityIdentifier("recordingShare.audio")
            .onChange(of: flow.selection.audio) { _, audio in if !audio { flow.selection.video = false } }
        if options.video {
            Toggle(AppLocalization.text("Window video with mixed audio"), isOn: $flow.selection.video)
                .disabled(!flow.selection.audio).accessibilityIdentifier("recordingShare.video")
        }
        if flow.selection.audio || flow.selection.transcript {
            Text(AppLocalization.text("Review the content. Voices, screen, title and participant names may identify people."))
                .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
        }
    }

    @ViewBuilder private func summary(_ content: RecordingShare.Content) -> some View {
        if content.transcript { Label(AppLocalization.text("Protected transcript"), systemImage: "doc.text") }
        if content.audio { Label(AppLocalization.text("Mixed audio"), systemImage: "waveform") }
        if content.video { Label(AppLocalization.text("Window video"), systemImage: "video") }
    }

    private func size(_ bytes: Int) -> String {
        Int64(bytes).formatted(.byteCount(style: .file).locale(AppLocalization.locale))
    }
    private func date(_ date: Date) -> String {
        date.formatted(.dateTime.locale(AppLocalization.locale).day().month().year().hour().minute())
    }
}

private struct RecordingSharePlayer: View {
    let url: URL
    @State private var player: AVPlayer?
    var body: some View {
        VideoPlayer(player: player)
            .onAppear {
                let player = AVPlayer(url: url)
                player.allowsExternalPlayback = false
                self.player = player
            }
            .onDisappear { player?.pause(); player?.replaceCurrentItem(with: nil); player = nil }
    }
}

private extension RecordingShareFlow.Problem {
    var message: String {
        switch self {
        case .access: AppLocalization.text("Check your Pichi account, workspace and sharing permissions.")
        case .changed: AppLocalization.text("This recording changed or was removed. Reopen it before saving.")
        case .invalid: AppLocalization.text("Pichi could not verify this recording or access request.")
        case .tooLarge: AppLocalization.text("The media file exceeds the 500 MB limit.")
        case .quota: AppLocalization.text("Not enough storage in your organization. Go back to change the selection or ask an administrator for more space.")
        case .unavailable: AppLocalization.text("Could not complete this action. Try again.")
        case .uncertain: AppLocalization.text("No confirmation received. Retry the same request or cancel it. Check Pichi before starting over.")
        case .cancellation: AppLocalization.text("Cancellation is unconfirmed. Retry cancellation or check Pichi.")
        case .recovering: AppLocalization.text("Pichi confirmed the save. Retry checking your history to find this recording.")
        case .privacy: AppLocalization.text("Could not protect the transcript. No text was sent. Try again or turn off the transcript.")
        case .needsModel:
            AppLocalization.format("A local privacy model (%@) is needed for the transcript. You can continue without text.",
                                   PichiTranscriptPrivacyModelStore.descriptor.byteCount.formatted(.byteCount(style: .file).locale(AppLocalization.locale)))
        }
    }
}

private extension RecordingShareFlow.Activity {
    var message: String {
        switch self {
        case .loading: AppLocalization.text("Checking workspace access")
        case .preparing: AppLocalization.text("Preparing a local preview")
        case .saving: AppLocalization.text("Saving to Pichi")
        case .granting: AppLocalization.text("Creating a private link")
        case .cancelling: AppLocalization.text("Cancelling")
        case .checking: AppLocalization.text("Checking link access")
        case .revoking: AppLocalization.text("Revoking access")
        case .deleting: AppLocalization.text("Deleting the Pichi copy")
        }
    }
}

private extension View {
    /// The Mac draws the main button like every other one in the app; the phone keeps the system's.
    @ViewBuilder func shareAction(_ theme: AppTheme) -> some View {
        #if os(macOS)
        self.fluidAction(.primary)
        #else
        self.buttonStyle(.borderedProminent)
            .tint(theme.palette.accent)
            .foregroundStyle(theme.palette.accentForeground)
        #endif
    }
}
