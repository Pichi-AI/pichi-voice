import SwiftUI

/// A note another screen fills in for the user. Everything in it stays visible and editable.
struct FeedbackDraft: Equatable {
    let category: FeedbackCategory
    let message: String
    let includeDetails: Bool
}

/// One calm surface: what kind of note, the note, how to reach you, send. Extras live in a
/// single quiet footer line so nothing competes with the message itself.
struct FeedbackView: View {
    @Environment(\.theme) private var theme
    /// Taken once when it arrives, then cleared, so later visits start empty.
    @Binding var pendingDraft: FeedbackDraft?
    @StateObject private var model: FeedbackFormModel
    @FocusState private var messageFocused: Bool
    @FocusState private var emailFocused: Bool

    @MainActor init(pendingDraft: Binding<FeedbackDraft?> = .constant(nil), model: FeedbackFormModel? = nil) {
        self._pendingDraft = pendingDraft
        self._model = StateObject(wrappedValue: model ?? FeedbackFormModel())
    }

    private var delivery: FeedbackDelivery {
        self.model.delivery
    }

    private static let starURL: URL? = AppBrand.repositoryURL
    private static let sponsorURL: URL? = nil

    private var messageCount: Int {
        self.model.message.utf16.count
    }

    private var nearLimit: Bool {
        self.messageCount > FeedbackSubmission.messageLimit * 8 / 10
    }

    private var overLimit: Bool {
        self.messageCount > FeedbackSubmission.messageLimit
    }

    private var emailLooksWrong: Bool {
        !self.model.email.isEmpty && !FeedbackSubmission.isValidEmail(self.model.email)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xl) {
                FluidPageHeader(title: "Make FluidVoice better.", subtitle: "Something in your way? Have an idea? Tell us.")

                if self.delivery == .support {
                    FluidSurfaceCard {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Share feedback through the support page for this brand.")
                                .fluidText(.body)
                                .foregroundStyle(self.theme.look.text)
                            Link("Open support", destination: AppBrand.supportURL)
                                .fluidAction()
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
            .fluidPageContent(width: .form)
        }
        .fluidCanvas()
        .onAppear(perform: self.takePendingDraft)
        .onChange(of: self.pendingDraft) { _, _ in self.takePendingDraft() }
        .task { await self.model.prefillMeetingPlatform() }
    }

    private func takePendingDraft() {
        guard let draft = self.pendingDraft else { return }
        self.pendingDraft = nil
        self.model.take(draft)
    }

    private var filledInNote: some View {
        Text("We filled this in for you. Add anything you noticed, or just send it.")
            .fluidText(.label)
            .foregroundStyle(self.theme.look.highlightText)
            .padding(.horizontal, self.theme.metrics.spacing.md)
            .padding(.vertical, self.theme.metrics.spacing.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(self.theme.look.highlightFill, in: RoundedRectangle(cornerRadius: self.theme.metrics.corners.md, style: .continuous))
    }

    // MARK: - Category

    private var categories: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: self.theme.metrics.spacing.sm) { self.categoryChips }
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) { self.categoryChips }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Feedback type")
    }

    private var categoryChips: some View {
        ForEach(FeedbackCategory.allCases, id: \.self) { category in
            let selected = self.model.category == category
            Button {
                self.model.category = category
                self.messageFocused = true
            } label: {
                Label(AppLocalization.text(category.rawValue), systemImage: category.icon)
                    .fluidText(.rowTitle)
                    .foregroundStyle(selected ? self.theme.look.text : self.theme.look.secondaryText)
                    .padding(.horizontal, self.theme.metrics.spacing.lg)
                    .frame(height: 34)
                    .background(self.theme.look.quietFill, in: Capsule())
                    .contentShape(Capsule())
            }
            .fluidSelectableRow(isSelected: selected, cornerRadius: 999, fillsWidth: false)
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }

    // MARK: - Form

    private var form: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xl) {
                if self.model.showsFilledInNote {
                    self.filledInNote
                }
                self.messageField

                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
                    if self.model.showsEmailField { self.emailRow }
                    self.meetingRow
                    self.detailsRow
                    self.profileCodeRow
                }
            }
            .padding(self.theme.metrics.spacing.xl)

            FluidHairline()

            self.sendRow
                .padding(.horizontal, self.theme.metrics.spacing.xl)
                .padding(.vertical, self.theme.metrics.spacing.lg)
        }
        .background(self.surface)
        .fluidLeadGlow()
        .disabled(self.model.sending)
    }

    private var messageField: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            Text(AppLocalization.text(self.model.category.prompt))
                .fluidText(.rowTitle)
                .foregroundStyle(self.theme.look.text)

            ZStack(alignment: .topLeading) {
                TextEditor(text: self.$model.message)
                    .fluidText(.body)
                    .foregroundStyle(self.theme.look.text)
                    .scrollContentBackground(.hidden)
                    .background(DictationTextTarget())
                    .focused(self.$messageFocused)
                    .padding(self.theme.metrics.spacing.sm)
                    .frame(minHeight: 168, maxHeight: 240)
                    .accessibilityLabel(AppLocalization.text(self.model.category.prompt))
                if self.model.message.isEmpty {
                    Text(AppLocalization.text(self.model.category.hint))
                        .fluidText(.body)
                        .foregroundStyle(self.theme.look.tertiaryText)
                        .padding(.horizontal, self.theme.metrics.spacing.md + 1)
                        .padding(.vertical, self.theme.metrics.spacing.lg)
                        .allowsHitTesting(false)
                }
            }
            .fluidFieldChrome(isFocused: self.messageFocused, padding: 0)

            HStack(alignment: .firstTextBaseline) {
                Text(self.overLimit ? "Please shorten your message before sending." : "Leave out passwords and private information.")
                    .foregroundStyle(self.overLimit ? self.theme.look.text : self.theme.look.tertiaryText)
                Spacer(minLength: self.theme.metrics.spacing.sm)
                if self.nearLimit {
                    Text("\(self.messageCount) / \(FeedbackSubmission.messageLimit)")
                        .fluidMonospacedDigit()
                        .foregroundStyle(self.overLimit ? self.theme.look.text : self.theme.look.tertiaryText)
                }
            }
            .fluidText(.label)
        }
    }

    private var emailRow: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            HStack(spacing: self.theme.metrics.spacing.sm) {
                Text("Email")
                    .fluidText(.rowTitle)
                    .foregroundStyle(self.theme.look.text)
                Text("optional")
                    .fluidText(.label)
                    .foregroundStyle(self.theme.look.tertiaryText)
            }
            TextField("", text: self.$model.email, prompt: Text(verbatim: "you@example.com").foregroundColor(self.theme.look.tertiaryText))
                .textFieldStyle(.plain)
                .fluidText(.body)
                .foregroundStyle(self.theme.look.text)
                .focused(self.$emailFocused)
                .padding(.horizontal, self.theme.metrics.spacing.md)
                .frame(height: 38)
                .fluidFieldChrome(isFocused: self.emailFocused, padding: 0)
                .accessibilityLabel("Your email, optional")
            if self.emailLooksWrong {
                Label("That doesn’t look like an email address.", systemImage: "exclamationmark.triangle")
                    .fluidText(.label)
                    .foregroundStyle(self.theme.look.text)
            }
        }
    }

    private var meetingRow: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            HStack(spacing: self.theme.metrics.spacing.sm) {
                Text("Video call")
                    .fluidText(.body)
                    .foregroundStyle(self.theme.look.text)
                Spacer(minLength: self.theme.metrics.spacing.sm)
                FluidDropdownPicker("Video call", selectedTitle: self.meetingPlatformTitle, selection: self.$model.meetingPlatform) {
                    Text("Not about a meeting").tag(FeedbackMeetingPlatform.notAboutMeeting)
                    ForEach(self.model.meetingPlatforms) { platform in
                        Text(verbatim: platform.name).tag(FeedbackMeetingPlatform.module(platform.id))
                    }
                    Text("Other video call").tag(FeedbackMeetingPlatform.other)
                }
            }
            if self.model.meetingPlatform != .notAboutMeeting {
                Text("The selected service goes with your message. Choose “Not about a meeting” to leave it out.")
                    .fluidText(.label)
                    .foregroundStyle(self.theme.look.tertiaryText)
            }
        }
    }

    private var meetingPlatformTitle: String {
        switch self.model.meetingPlatform {
        case .notAboutMeeting: AppLocalization.text("Not about a meeting")
        case let .module(id): self.model.meetingPlatforms.first { $0.id == id }?.name ?? id
        case .other: AppLocalization.text("Other video call")
        }
    }

    private var detailsRow: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            HStack(spacing: self.theme.metrics.spacing.sm) {
                Text("Include app version, macOS and models")
                    .fluidText(.body)
                    .foregroundStyle(self.theme.look.text)
                Text("No recordings or logs.")
                    .fluidText(.label)
                    .foregroundStyle(self.theme.look.tertiaryText)
                Spacer(minLength: self.theme.metrics.spacing.sm)
                Toggle("Include app version, macOS and models", isOn: self.$model.includeDetails)
                    .fluidSettingsSwitch()
            }
            if self.model.includeDetails {
                if let detected = self.model.detectedDetails {
                    Text(AppLocalization.format("Detected service and recording mode today: %@", detected))
                        .fluidText(.label)
                        .foregroundStyle(self.theme.look.secondaryText)
                }
                Text(FeedbackSubmission.appDetails)
                    .font(self.theme.typography.codeCaption)
                    .foregroundStyle(self.theme.look.secondaryText)
                    .textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private var profileCodeRow: some View {
        if let code = self.model.profileCode {
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
                HStack(spacing: self.theme.metrics.spacing.sm) {
                    Text("Include profile code")
                        .fluidText(.body)
                        .foregroundStyle(self.theme.look.text)
                    Text(verbatim: code)
                        .font(self.theme.typography.codeCaption)
                        .foregroundStyle(self.theme.look.secondaryText)
                        .textSelection(.enabled)
                    Spacer(minLength: self.theme.metrics.spacing.sm)
                    Toggle("Include profile code", isOn: self.$model.includeProfileCode)
                        .fluidSettingsSwitch()
                }
                Text("The team can use this code to find your detailed analytics in PostHog. No logs are attached.")
                    .fluidText(.label)
                    .foregroundStyle(self.theme.look.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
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

    private var deliveryNote: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
            if let error = self.model.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(self.theme.look.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if case .analytics = self.delivery {
                Text("Send shares this message with PostHog and may forward it to the team in Slack.")
                    .foregroundStyle(self.theme.look.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let recipient = self.model.recipient {
                Text(AppLocalization.format("Review and send the draft to %@ in your mail app.", recipient))
                    .foregroundStyle(self.theme.look.tertiaryText)
                    .textSelection(.enabled)
            } else if self.model.error == nil {
                Text(self.model.sending ? AppLocalization.text("Sending…") : AppBrand.text("Goes straight to the FluidVoice team."))
                    .foregroundStyle(self.theme.look.tertiaryText)
            }
        }
        .fluidText(.label)
    }

    private var sendButton: some View {
        Button { Task { await self.submit() } } label: {
            HStack(spacing: self.theme.metrics.spacing.sm) {
                if self.model.sending { ProgressView().controlSize(.small) }
                if self.model.sendsThroughMail {
                    Text("Open email draft")
                } else {
                    Text(self.model.error == nil ? "Send feedback" : "Try again")
                }
            }
        }
        .fluidAction(.primary)
        .disabled(!self.model.canSend)
        .keyboardShortcut(.return, modifiers: .command)
    }

    // MARK: - Confirmation

    private var confirmation: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
            Text("Thank you. It’s in.")
                .fluidText(.detailTitle)
                .foregroundStyle(self.theme.look.text)
            Button("Send another") { self.model.sent = false }
                .fluidAction()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(self.theme.metrics.spacing.xxl)
        .background(self.surface)
        .fluidLeadGlow()
        .accessibilityElement(children: .combine)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: self.theme.metrics.spacing.sm) {
            Text(AppBrand.text("Enjoying FluidVoice?"))
            if let url = Self.starURL {
                Link("Star it on GitHub", destination: url)
                    .fluidAction(quiet: true)
            }
            if let url = Self.sponsorURL {
                Link("Support development", destination: url)
                    .fluidAction(quiet: true)
            }
        }
        .fluidText(.label)
        .foregroundStyle(self.theme.look.tertiaryText)
        .padding(.top, self.theme.metrics.spacing.sm)
    }

    // MARK: - Surfaces

    private var surface: some View {
        Color.clear.fluidLit(
            self.theme.look.card,
            in: RoundedRectangle(cornerRadius: FluidSurfaceCard<EmptyView>.cornerRadius, style: .continuous)
        )
    }

    // MARK: - Submit

    @MainActor private func submit() async {
        await self.model.submit()
    }
}
