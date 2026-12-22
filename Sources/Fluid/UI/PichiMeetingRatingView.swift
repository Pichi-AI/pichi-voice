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
    @ObservedObject var model: PichiMeetingRatingModel
    let onNotNow: () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.md) {
            HStack(spacing: self.theme.metrics.spacing.md) {
                Text(AppLocalization.text("How did the meeting recording turn out?"))
                    .font(self.theme.typography.bodyStrong)
                    .foregroundStyle(self.theme.palette.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                self.ratingButton(.good, title: AppLocalization.text("meetingRating.good", defaultValue: "Good"), symbol: "hand.thumbsup")
                self.ratingButton(.bad, title: AppLocalization.text("meetingRating.bad", defaultValue: "Bad"), symbol: "hand.thumbsdown")
            }
            if let rating = self.model.rating { self.commentField(for: rating) }
            self.actions
        }
        .disabled(self.model.sending)
    }

    private func ratingButton(_ rating: PichiMeetingRating, title: String, symbol: String) -> some View {
        let selected = self.model.rating == rating
        return Button { self.model.choose(rating) } label: {
            Image(systemName: selected ? "\(symbol).fill" : symbol)
        }
        .fluidGlassAction(quiet: !selected)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier(rating == .good ? "pichi-meeting-rating-good" : "pichi-meeting-rating-bad")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func commentField(for rating: PichiMeetingRating) -> some View {
        let label = rating == .good ? AppLocalization.text("What did you like, or what could be better?") : AppLocalization.text("What went wrong?")
        let hint = rating == .good
            ? AppLocalization.text("Leave out passwords and private information.")
            : AppLocalization.text("For example: words are missing, speakers are mixed up, there is no sound. Leave out private information.")
        let field = RoundedRectangle(cornerRadius: self.theme.metrics.corners.md, style: .continuous)
        return VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            HStack(spacing: self.theme.metrics.spacing.sm) {
                Text(label)
                    .font(self.theme.typography.bodyStrong)
                    .foregroundStyle(self.theme.palette.primaryText)
                Text(AppLocalization.text("optional"))
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.theme.palette.tertiaryText)
            }
            TextEditor(text: self.$model.comment)
                .font(self.theme.typography.body)
                .scrollContentBackground(.hidden)
                .padding(self.theme.metrics.spacing.sm)
                .frame(height: 72)
                .background(self.theme.palette.contentBackground, in: field)
                .overlay(field.strokeBorder(self.theme.palette.separator, lineWidth: 1))
                .accessibilityLabel(label)
                .accessibilityIdentifier("pichi-meeting-rating-comment")
            HStack(alignment: .firstTextBaseline, spacing: self.theme.metrics.spacing.sm) {
                Text(hint)
                    .foregroundStyle(self.theme.palette.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if self.model.answer?.isValid == false {
                    Text(verbatim: "\(self.model.answer?.trimmedComment.utf16.count ?? 0) / \(FeedbackSubmission.messageLimit)")
                        .monospacedDigit()
                        .foregroundStyle(self.theme.palette.warning)
                        .accessibilityIdentifier("pichi-meeting-rating-limit")
                }
            }
            .font(self.theme.typography.caption)
        }
    }

    private var actions: some View {
        HStack(alignment: .center, spacing: self.theme.metrics.spacing.lg) {
            if let error = self.model.error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.theme.palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(self.model.sending
                    ? AppLocalization.text("Sending…")
                    : AppLocalization.text("Sends your rating, comment and the call service anonymously. The recording and transcript are not sent."))
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.theme.palette.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button(AppLocalization.text("Not now")) { self.onNotNow() }
                .fluidGlassAction(quiet: true)
                .accessibilityIdentifier("pichi-meeting-rating-dismiss")
            if self.model.rating != nil {
                Button(self.model.error == nil ? AppLocalization.text("Send") : AppLocalization.text("Try again")) {
                    Task { await self.model.submit() }
                }
                .fluidGlassAction(prominent: true)
                .disabled(!self.model.canSend)
                .accessibilityIdentifier("pichi-meeting-rating-send")
            }
        }
    }
}
