import SwiftUI

/// Asks how a finished meeting turned out, above its transcript.
struct PichiMeetingRatingView: View {
    let session: MeetingSession
    var makeModel: @MainActor (MeetingSession) -> PichiMeetingRatingModel = { PichiMeetingRatingModels.model(for: $0) }
    var prompt: PichiMeetingRatingPromptController = .shared

    var body: some View {
        PichiMeetingRatingRow(sessionID: self.session.id, prompt: self.prompt, model: self.makeModel(self.session))
            .id([self.session.id.uuidString, self.session.state.rawValue])
    }
}

private struct PichiMeetingRatingRow: View {
    @StateObject private var model: PichiMeetingRatingModel
    @Environment(\.theme) private var theme

    private let sessionID: MeetingSessionID
    private let prompt: PichiMeetingRatingPromptController

    init(sessionID: MeetingSessionID, prompt: PichiMeetingRatingPromptController, model: @autoclosure @escaping () -> PichiMeetingRatingModel) {
        self.sessionID = sessionID
        self.prompt = prompt
        self._model = StateObject(wrappedValue: model())
    }

    var body: some View {
        switch self.model.phase {
        case .hidden: EmptyView()
        case .asking:
            self.card { PichiMeetingRatingQuestion(model: self.model, onNotNow: { self.model.dismiss() }) }
                .onAppear { self.prompt.rowAppeared(self.sessionID) }
                .onDisappear { self.prompt.rowDisappeared(self.sessionID) }
        case .thanked: self.card { PichiMeetingRatingThanks() }
        }
    }

    private func card(@ViewBuilder content: () -> some View) -> some View {
        let shape = RoundedRectangle(cornerRadius: self.theme.metrics.corners.md, style: .continuous)
        return content()
            .padding(self.theme.metrics.spacing.lg)
            .frame(maxWidth: 760, alignment: .leading)
            .background(self.theme.palette.cardBackground, in: shape)
            .overlay(shape.strokeBorder(self.theme.palette.separator, lineWidth: 1))
            .frame(maxWidth: .infinity, alignment: .center)
            .padding([.horizontal, .top], FluidPageLayout.inset)
    }
}

struct PichiMeetingRatingThanks: View {
    @Environment(\.theme) private var theme

    var body: some View {
        Label(AppLocalization.text("Thank you! This helps us make recordings better."), systemImage: "checkmark.circle")
            .font(self.theme.typography.body)
            .foregroundStyle(self.theme.palette.secondaryText)
            .accessibilityIdentifier("pichi-meeting-rating-thanks")
    }
}

struct PichiMeetingRatingQuestion: View {
    /// The floating window is narrow, so its rating buttons go under the question.
    enum Layout { case inline, stacked }

    @ObservedObject var model: PichiMeetingRatingModel
    var layout = Layout.inline
    let onNotNow: () -> Void
    @Environment(\.theme) private var theme
    @FocusState private var isCommentFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.md) {
            HStack(spacing: self.theme.metrics.spacing.md) {
                Text(AppLocalization.text("How did the meeting recording turn out?"))
                    .font(self.theme.typography.bodyStrong)
                    .foregroundStyle(self.theme.palette.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if self.layout == .inline { self.ratingButtons }
                self.closeButton
            }
            if self.layout == .stacked { self.ratingButtons }
            if let rating = self.model.rating {
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
                    self.commentField(for: rating)
                    self.footer
                }
            }
        }
        .disabled(self.model.sending)
    }

    private var ratingButtons: some View {
        HStack(spacing: self.theme.metrics.spacing.sm) {
            self.ratingButton(.good, title: AppLocalization.text("meetingRating.good", defaultValue: "Good"), symbol: "hand.thumbsup")
            self.ratingButton(.bad, title: AppLocalization.text("meetingRating.bad", defaultValue: "Bad"), symbol: "hand.thumbsdown")
        }
    }

    private func ratingButton(_ rating: PichiMeetingRating, title: String, symbol: String) -> some View {
        let selected = self.model.rating == rating
        let stacked = self.layout == .stacked
        return Button { self.model.choose(rating) } label: {
            Label(title, systemImage: selected ? "\(symbol).fill" : symbol)
        }
        .buttonStyle(FluidOutlinedButtonStyle(
            height: stacked ? 40 : 34,
            fillsWidth: stacked,
            foreground: selected ? self.theme.palette.accent : nil,
            borderColor: selected ? self.theme.palette.accent : nil
        ))
        .accessibilityLabel(title)
        .accessibilityIdentifier(rating == .good ? "pichi-meeting-rating-good" : "pichi-meeting-rating-bad")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var closeButton: some View {
        Button { self.onNotNow() } label: {
            Image(systemName: "xmark")
                .font(self.theme.typography.caption)
                .foregroundStyle(self.theme.palette.secondaryText)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(AppLocalization.text("Not now"))
        .accessibilityLabel(AppLocalization.text("Not now"))
        .accessibilityIdentifier("pichi-meeting-rating-dismiss")
    }

    private func commentField(for rating: PichiMeetingRating) -> some View {
        let label = rating == .good ? AppLocalization.text("What did you like, or what could be better?") : AppLocalization.text("What went wrong?")
        let field = RoundedRectangle(cornerRadius: self.theme.metrics.corners.md, style: .continuous)
        return TextEditor(text: self.$model.comment)
            .font(self.theme.typography.body)
            .scrollContentBackground(.hidden)
            .focused(self.$isCommentFocused)
            .accessibilityLabel(label)
            .accessibilityIdentifier("pichi-meeting-rating-comment")
            .overlay(alignment: .topLeading) {
                if self.model.comment.isEmpty {
                    Text(verbatim: "\(label) (\(AppLocalization.text("optional")))")
                        .font(self.theme.typography.body)
                        .foregroundStyle(self.theme.palette.secondaryText)
                        // Lines the text up with the insertion point of the editor.
                        .padding(.leading, 5)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .padding(self.theme.metrics.spacing.sm)
            .frame(height: 64)
            .background(self.theme.palette.contentBackground, in: field)
            .overlay(field.strokeBorder(self.theme.palette.separator, lineWidth: 1))
            .onAppear { self.isCommentFocused = true }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.md) {
            self.status
                .font(self.theme.typography.captionSmall)
                .fixedSize(horizontal: false, vertical: true)
            Button(self.model.error == nil ? AppLocalization.text("Send") : AppLocalization.text("Try again")) {
                Task { await self.model.submit() }
            }
            .fluidGlassAction(prominent: true)
            .disabled(!self.model.canSend)
            .accessibilityIdentifier("pichi-meeting-rating-send")
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    @ViewBuilder
    private var status: some View {
        if let answer = self.model.answer, !answer.isValid {
            Text(verbatim: "\(answer.trimmedComment.utf16.count) / \(FeedbackSubmission.messageLimit)")
                .monospacedDigit()
                .foregroundStyle(self.theme.palette.warning)
                .accessibilityIdentifier("pichi-meeting-rating-limit")
        } else if let error = self.model.error {
            Label(error, systemImage: "exclamationmark.circle")
                .foregroundStyle(self.theme.palette.warning)
        } else if self.model.sending {
            Text(AppLocalization.text("Sending…"))
                .foregroundStyle(self.theme.palette.secondaryText)
        } else {
            Text(AppLocalization.text("Anonymous, without the recording or transcript. Leave out private information."))
                .foregroundStyle(self.theme.palette.secondaryText)
                .help(AppLocalization.text("Sends your rating, comment and the call service anonymously. The recording and transcript are not sent."))
        }
    }
}
