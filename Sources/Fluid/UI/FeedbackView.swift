import SwiftUI

/// One calm surface: what kind of note, the note, how to reach you, send. Extras live in a
/// single quiet footer line so nothing competes with the message itself.
struct FeedbackView: View {
    @Environment(\.theme) private var theme
    @StateObject private var model: FeedbackFormModel
    @FocusState private var messageFocused: Bool

    @MainActor init(model: FeedbackFormModel? = nil) {
        self._model = StateObject(wrappedValue: model ?? FeedbackFormModel())
    }

    private var delivery: FeedbackDelivery { self.model.delivery }

    private static let starURL: URL? = AppBrand.repositoryURL
    private static let sponsorURL: URL? = nil

    private var messageCount: Int { self.model.message.utf16.count }
    private var nearLimit: Bool { self.messageCount > FeedbackSubmission.messageLimit * 8 / 10 }
    private var overLimit: Bool { self.messageCount > FeedbackSubmission.messageLimit }
    private var emailLooksWrong: Bool { !self.model.email.isEmpty && !FeedbackSubmission.isValidEmail(self.model.email) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xl) {
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
                    Text(AppBrand.text("Make FluidVoice better."))
                        .font(self.theme.typography.title)
                        .foregroundStyle(self.theme.palette.primaryText)
                    Text("Something in your way? Have an idea? Tell us.")
                        .font(self.theme.typography.body)
                        .foregroundStyle(self.theme.palette.secondaryText)
                }

                if self.delivery == .support {
                    ThemedCard {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Share feedback through the support page for this brand.")
                            Link("Open support", destination: AppBrand.supportURL)
                        }
                    }
                } else if self.model.sent {
                    self.confirmation
                } else {
                    self.categories
                    self.form
                }

                self.footer
            }
            .fluidPageContent(width: .form, alignment: .center)
        }
        .background(self.theme.palette.contentBackground)
        .task { await self.model.prefillMeetingPlatform() }
    }

    // MARK: - Category

    private var categories: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: self.theme.metrics.spacing.sm) { self.categoryChips }
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) { self.categoryChips }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AppLocalization.text("Feedback type"))
    }

    private var categoryChips: some View {
        ForEach(FeedbackCategory.allCases, id: \.self) { category in
            let selected = self.model.category == category
            Button {
                self.model.category = category
                self.messageFocused = true
            } label: {
                Label(AppLocalization.text(category.rawValue), systemImage: category.icon)
                    .font(self.theme.typography.bodySmallStrong)
                    .foregroundStyle(selected ? self.theme.palette.primaryText : self.theme.palette.secondaryText)
                    .padding(.horizontal, self.theme.metrics.spacing.lg)
                    .frame(height: 34)
                    .background(self.theme.palette.primaryText.opacity(selected ? 0.10 : 0.04), in: Capsule())
                    .overlay(Capsule().strokeBorder(self.theme.palette.separator.opacity(selected ? 0.9 : 0.5), lineWidth: 1))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .meetingHoverFeedback()
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }

    // MARK: - Form

    private var form: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xl) {
                self.messageField

                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
                    if self.model.showsEmailField { self.emailRow }
                    self.meetingRow
                    self.detailsRow
                    self.profileCodeRow
                }
            }
            .padding(self.theme.metrics.spacing.xl)

            Rectangle()
                .fill(self.theme.palette.separator)
                .frame(height: 1)

            self.sendRow
                .padding(.horizontal, self.theme.metrics.spacing.xl)
                .padding(.vertical, self.theme.metrics.spacing.lg)
        }
        .background(self.surface)
        .disabled(self.model.sending)
    }

    private var messageField: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            Text(AppLocalization.text(self.model.category.prompt))
                .font(self.theme.typography.bodyStrong)
                .foregroundStyle(self.theme.palette.primaryText)

            ZStack(alignment: .topLeading) {
                TextEditor(text: self.$model.message)
                    .font(self.theme.typography.body)
                    .scrollContentBackground(.hidden)
                    .focused(self.$messageFocused)
                    .padding(self.theme.metrics.spacing.sm)
                    .frame(minHeight: 168, maxHeight: 240)
                    .accessibilityLabel(AppLocalization.text(self.model.category.prompt))
                if self.model.message.isEmpty {
                    Text(AppLocalization.text(self.model.category.hint))
                        .font(self.theme.typography.body)
                        .foregroundStyle(self.theme.palette.tertiaryText)
                        .padding(.horizontal, self.theme.metrics.spacing.md + 1)
                        .padding(.vertical, self.theme.metrics.spacing.lg)
                        .allowsHitTesting(false)
                }
            }
            .background(self.fieldSurface(focused: self.messageFocused))

            HStack(alignment: .firstTextBaseline) {
                Text(AppLocalization.text(self.overLimit ? "Please shorten your message before sending." : "Leave out passwords and private information."))
                    .foregroundStyle(self.overLimit ? self.theme.palette.warning : self.theme.palette.tertiaryText)
                Spacer(minLength: self.theme.metrics.spacing.sm)
                if self.nearLimit {
                    Text("\(self.messageCount) / \(FeedbackSubmission.messageLimit)")
                        .monospacedDigit()
                        .foregroundStyle(self.overLimit ? self.theme.palette.warning : self.theme.palette.tertiaryText)
                }
            }
            .font(self.theme.typography.caption)
        }
    }

    private var emailRow: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            HStack(spacing: self.theme.metrics.spacing.sm) {
                Text("Email")
                    .font(self.theme.typography.bodyStrong)
                    .foregroundStyle(self.theme.palette.primaryText)
                Text("optional")
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.theme.palette.tertiaryText)
            }
            TextField("", text: self.$model.email, prompt: Text("you@example.com").foregroundColor(self.theme.palette.tertiaryText))
                .textFieldStyle(.plain)
                .font(self.theme.typography.body)
                .padding(.horizontal, self.theme.metrics.spacing.md)
                .frame(height: 38)
                .background(self.fieldSurface(focused: false))
                .accessibilityLabel(AppLocalization.text("Your email, optional"))
            if self.emailLooksWrong {
                Text("That doesn’t look like an email address.")
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.theme.palette.warning)
            }
        }
    }

    private var meetingRow: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            Picker(selection: self.$model.meetingPlatform) {
                Text("Not about a meeting").tag(FeedbackMeetingPlatform.notAboutMeeting)
                ForEach(self.model.meetingPlatforms) { platform in
                    Text(verbatim: platform.name).tag(FeedbackMeetingPlatform.module(platform.id))
                }
                Text("Other video call").tag(FeedbackMeetingPlatform.other)
            } label: {
                Text("Video call")
                    .font(self.theme.typography.bodySmall)
                    .foregroundStyle(self.theme.palette.primaryText)
            }
            .pickerStyle(.menu)
            .fixedSize()
            if self.model.recentMeeting != nil {
                Text("Filled in from today’s recording. Change it if it’s wrong.")
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.theme.palette.tertiaryText)
            }
            if let details = self.model.meetingDetails {
                Text(verbatim: details)
                    .font(self.theme.typography.codeCaption)
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .textSelection(.enabled)
            }
        }
    }

    private var detailsRow: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            Toggle(isOn: self.$model.includeDetails) {
                HStack(spacing: self.theme.metrics.spacing.sm) {
                    Text("Include app version, macOS and models")
                        .font(self.theme.typography.bodySmall)
                        .foregroundStyle(self.theme.palette.primaryText)
                    Text("No recordings or logs.")
                        .font(self.theme.typography.caption)
                        .foregroundStyle(self.theme.palette.tertiaryText)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            if self.model.includeDetails {
                Text(FeedbackSubmission.appDetails)
                    .font(self.theme.typography.codeCaption)
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private var profileCodeRow: some View {
        if let line = self.model.profileCodeLine {
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
                Toggle(isOn: self.$model.includeProfileCode) {
                    Text("Include a code for finding log entries")
                        .font(self.theme.typography.bodySmall)
                        .foregroundStyle(self.theme.palette.primaryText)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                Text("With this code the team can find technical log entries about your meetings and this app’s usage statistics. The log itself is not attached.")
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.theme.palette.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
                if self.model.includeProfileCode {
                    Text(verbatim: line)
                        .font(self.theme.typography.codeCaption)
                        .foregroundStyle(self.theme.palette.secondaryText)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private var sendRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: self.theme.metrics.spacing.lg) {
                self.deliveryNote
                Spacer(minLength: 0)
                self.sendButton
            }
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.md) {
                self.deliveryNote
                self.sendButton
            }
        }
    }

    @ViewBuilder private var deliveryNote: some View {
        if let recipient = self.model.recipient {
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
                if let error = self.model.error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .foregroundStyle(self.theme.palette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(AppLocalization.format("Review and send the draft to %@ in your mail app.", recipient))
                    .foregroundStyle(self.theme.palette.tertiaryText)
                    .textSelection(.enabled)
            }
            .font(self.theme.typography.caption)
        } else if let error = self.model.error {
            Label(error, systemImage: "exclamationmark.circle")
                .font(self.theme.typography.caption)
                .foregroundStyle(self.theme.palette.warning)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text(self.model.sending ? AppLocalization.text("Sending…") : AppBrand.text("Goes straight to the FluidVoice team."))
                .font(self.theme.typography.caption)
                .foregroundStyle(self.theme.palette.tertiaryText)
        }
    }

    private var sendButton: some View {
        Button { Task { await self.submit() } } label: {
            HStack(spacing: self.theme.metrics.spacing.sm) {
                if self.model.sending { ProgressView().controlSize(.small) }
                if self.model.sendsThroughMail {
                    Text("Open email draft")
                } else {
                    Text(AppLocalization.text(self.model.error == nil ? "Send feedback" : "Try again"))
                }
            }
        }
        .fluidGlassAction(prominent: true)
        .disabled(!self.model.canSend)
        .keyboardShortcut(.return, modifiers: .command)
    }

    // MARK: - Confirmation

    private var confirmation: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(self.theme.palette.success)
                .accessibilityHidden(true)
            Text("Thank you. It’s in.")
                .font(self.theme.typography.title)
                .foregroundStyle(self.theme.palette.primaryText)
            Button("Send another") { self.model.sent = false }
                .fluidGlassAction()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(self.theme.metrics.spacing.xxl)
        .background(self.surface)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: self.theme.metrics.spacing.sm) {
            Text(AppBrand.text("Enjoying FluidVoice?"))
            if let url = Self.starURL {
                Link("Star it on GitHub", destination: url)
            }
            if let url = Self.sponsorURL {
                Text("·").accessibilityHidden(true)
                Link("Support development", destination: url)
            }
        }
        .font(self.theme.typography.caption)
        .foregroundStyle(self.theme.palette.tertiaryText)
        .tint(self.theme.palette.secondaryText)
        .padding(.top, self.theme.metrics.spacing.sm)
    }

    // MARK: - Surfaces

    /// Flat: a hairline, no shadow, no material. The page stays quiet around the message.
    private var surface: some View {
        let shape = RoundedRectangle(cornerRadius: self.theme.metrics.corners.lg, style: .continuous)
        return shape
            .fill(self.theme.palette.cardBackground)
            .overlay(shape.strokeBorder(self.theme.palette.separator, lineWidth: 1))
    }

    private func fieldSurface(focused: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: self.theme.metrics.corners.md, style: .continuous)
        return shape
            .fill(self.theme.palette.contentBackground)
            .overlay(shape.strokeBorder(focused ? self.theme.palette.secondaryText.opacity(0.5) : self.theme.palette.separator, lineWidth: 1))
    }

    // MARK: - Submit

    @MainActor private func submit() async { await self.model.submit() }
}
