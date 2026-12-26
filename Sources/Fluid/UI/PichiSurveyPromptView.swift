import AppKit
import Combine
import SwiftUI

/// What one survey prompt shows and sends. Nothing leaves the Mac until the person presses Send;
/// Not now and Esc close it without sending.
final class PichiSurveyPromptModel: ObservableObject {
    typealias Sender = @MainActor (PichiSurveyAnswer) async throws -> Void

    let prompt: PichiSurveyPrompt
    @Published var score: Int?
    @Published var text = ""
    @Published private(set) var sending = false
    @Published private(set) var error: String?
    @Published private(set) var closed = false
    private let sender: Sender
    private let reportError: @MainActor (Error) -> Void
    private let onClose: @MainActor () -> Void

    init(
        prompt: PichiSurveyPrompt,
        sender: @escaping Sender = { try await $0.send() },
        reportError: @escaping @MainActor (Error) -> Void = { AnalyticsService.shared.recordError($0, area: .feedback) },
        onClose: @escaping @MainActor () -> Void = {}
    ) {
        self.prompt = prompt
        self.sender = sender
        self.reportError = reportError
        self.onClose = onClose
    }

    var answer: PichiSurveyAnswer { PichiSurveyAnswer(prompt: self.prompt, score: self.score, text: self.text) }
    var canSend: Bool { !self.sending && !self.closed && self.answer.isValid }

    /// Sends the answer and closes; a failure keeps the answer and shows the error.
    func submit() async {
        guard self.canSend else { return }
        self.sending = true
        self.error = nil
        defer { self.sending = false }
        do {
            try await self.sender(self.answer)
            self.close()
        } catch is CancellationError {
            // A cancelled send keeps the prompt and the answer without showing an error.
        } catch {
            DebugLogger.shared.info(
                "Survey delivery outcome=failed prompt=\(self.prompt.rawValue) errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))",
                source: "Feedback"
            )
            self.reportError(error)
            self.error = error.localizedDescription
        }
    }

    /// Closes the prompt. Without a successful Send nothing is sent.
    func close() {
        guard !self.closed else { return }
        self.closed = true
        self.onClose()
    }
}

struct PichiSurveyPromptView: View {
    @ObservedObject var model: PichiSurveyPromptModel
    @Environment(\.theme) private var theme

    private var isNPS: Bool { self.model.prompt == .nps }

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xl) {
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
                Text(self.isNPS ? AppBrand.text("How likely are you to recommend FluidVoice?") : AppBrand.text("FluidVoice stopped working unexpectedly"))
                    .font(self.theme.typography.title)
                    .foregroundStyle(self.theme.palette.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text(self.isNPS ? AppLocalization.text("Your answer helps us decide what to improve.") : AppLocalization.text("A short note helps us find the cause. You can skip this question."))
                    .font(self.theme.typography.body)
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if self.isNPS { self.scores }
            self.textField
            self.actions
        }
        .padding(28)
        .frame(width: 560)
        .background(self.theme.palette.contentBackground)
        .environment(\.locale, AppLocalization.locale)
        .environment(\.layoutDirection, AppLocalization.language.usesRightToLeftLayout ? .rightToLeft : .leftToRight)
        .disabled(self.model.sending)
        .onExitCommand { self.model.close() }
    }

    private var scores: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
            HStack(spacing: 6) {
                ForEach(0...10, id: \.self) { score in self.scoreButton(score) }
            }
            HStack {
                Text(AppLocalization.text("Not likely"))
                Spacer()
                Text(AppLocalization.text("Very likely"))
            }
            .font(self.theme.typography.caption)
            .foregroundStyle(self.theme.palette.tertiaryText)
        }
    }

    private func scoreButton(_ score: Int) -> some View {
        let selected = self.model.score == score
        let shape = RoundedRectangle(cornerRadius: self.theme.metrics.corners.sm, style: .continuous)
        let label: Color = selected ? self.theme.palette.accentForeground : self.theme.palette.primaryText
        let fill: Color = selected ? self.theme.palette.accent : self.theme.palette.primaryText.opacity(0.05)
        let border: Color = self.theme.palette.separator.opacity(selected ? 0 : 0.6)
        return Button { self.model.score = score } label: {
            Text(verbatim: "\(score)")
                .font(self.theme.typography.bodySmallStrong)
                .monospacedDigit()
                .foregroundStyle(label)
                .frame(height: 34)
                .frame(maxWidth: .infinity)
                .background(fill, in: shape)
                .overlay(shape.strokeBorder(border, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("pichi-survey-score-\(score)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var textField: some View {
        let label = self.isNPS ? AppLocalization.text("What is the main reason?") : AppBrand.text("What were you doing when FluidVoice stopped working?")
        let field = RoundedRectangle(cornerRadius: self.theme.metrics.corners.md, style: .continuous)
        return VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            HStack(spacing: self.theme.metrics.spacing.sm) {
                Text(label)
                    .font(self.theme.typography.bodyStrong)
                    .foregroundStyle(self.theme.palette.primaryText)
                if self.isNPS {
                    Text(AppLocalization.text("optional"))
                        .font(self.theme.typography.caption)
                        .foregroundStyle(self.theme.palette.tertiaryText)
                }
            }
            TextEditor(text: self.$model.text)
                .font(self.theme.typography.body)
                .scrollContentBackground(.hidden)
                .background(DictationTextTarget())
                .padding(self.theme.metrics.spacing.sm)
                .frame(height: 96)
                .background(self.theme.palette.cardBackground, in: field)
                .overlay(field.strokeBorder(self.theme.palette.separator, lineWidth: 1))
                .accessibilityLabel(label)
                .accessibilityIdentifier("pichi-survey-text")
            HStack(alignment: .firstTextBaseline, spacing: self.theme.metrics.spacing.sm) {
                let length = self.model.answer.messageLength
                Text(AppLocalization.text("Leave out passwords and private information."))
                    .foregroundStyle(self.theme.palette.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
                if length > FeedbackSubmission.messageLimit * 8 / 10 {
                    Spacer(minLength: 0)
                    Text(verbatim: "\(length) / \(FeedbackSubmission.messageLimit)")
                        .monospacedDigit()
                        .foregroundStyle(self.model.answer.exceedsMessageLimit ? self.theme.palette.primaryText : self.theme.palette.secondaryText)
                        .fixedSize()
                        .accessibilityIdentifier("pichi-survey-limit")
                }
            }
            .font(self.theme.typography.caption)
        }
    }

    private var actions: some View {
        HStack(alignment: .center, spacing: self.theme.metrics.spacing.lg) {
            if self.model.answer.exceedsMessageLimit {
                FluidWarningLabel("Please shorten your message before sending.")
            } else if let error = self.model.error {
                FluidWarningLabel(error)
            } else {
                Text(self.model.sending ? AppLocalization.text("Sending…") : AppLocalization.text("Sent anonymously, only when you press Send."))
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.theme.palette.tertiaryText)
            }
            Spacer(minLength: 0)
            Button(AppLocalization.text("Not now")) { self.model.close() }
                .fluidAction(quiet: true)
                .accessibilityIdentifier("pichi-survey-dismiss")
            Button {
                Task { await self.model.submit() }
            } label: {
                HStack(spacing: self.theme.metrics.spacing.sm) {
                    if self.model.sending { ProgressView().controlSize(.small) }
                    Text(self.model.error == nil ? AppLocalization.text("Send") : AppLocalization.text("Try again"))
                }
            }
            .fluidAction(.primary)
            .disabled(!self.model.canSend)
            .keyboardShortcut(.return, modifiers: .command)
            .accessibilityIdentifier("pichi-survey-send")
        }
    }
}

/// Shows a due survey prompt as a sheet of the main window, under the same conditions as the release
/// highlights: never during onboarding, a recording or processing, and never over another sheet.
/// An unanswered prompt that is open when one of those starts closes without sending and returns at the next
/// free moment. Dictation leaves it open: the dictated words may be the answer.
struct PichiSurveyPresenter: ViewModifier {
    let isEligible: Bool
    var isDictating = false
    var coordinator: PichiSurveyCoordinator = .shared
    /// Lets the release highlights, which wait for the same moment, attach their sheet first.
    var settleDelay: Duration = .seconds(1)
    /// Whether the window is the one the person is using now. Tests host the presenter in a window of an inactive app.
    var isFrontmost: @MainActor (NSWindow) -> Bool = { $0.isKeyWindow && NSApp.isActive }
    @Environment(\.scenePhase) private var scenePhase
    @State private var host = PresenterState()
    @State private var model: PichiSurveyPromptModel?

    /// The current state, read when a delayed check runs rather than the values the view had when it was scheduled.
    private final class PresenterState {
        weak var window: NSWindow?
        var visible = false
        var isEligible = false
        var processing = false
        var refining = false
        var settling: Task<Void, Never>?
        var launchDelayWake: Task<Void, Never>?

        // Explicitly nonisolated: on macOS 15.4+ the synthesized main-actor deinit can abort until the OS runtime has the fix (swiftlang/swift#88036).
        nonisolated deinit {}
    }

    func body(content: Content) -> some View {
        content
            .background(ReleaseHighlightsWindowReader { window in
                self.host.window = window
                self.presentWhenSettled()
            })
            .sheet(isPresented: Binding(get: { self.model != nil }, set: { if !$0 { self.model = nil } })) {
                if let model = self.model { PichiSurveyPromptView(model: model) }
            }
            .onAppear {
                self.host.visible = true
                self.host.isEligible = self.isEligible
                self.presentWhenSettled()
            }
            .onDisappear {
                self.host.visible = false
                self.cancelSettling()
                self.host.launchDelayWake?.cancel()
                self.host.launchDelayWake = nil
                self.model?.close()
            }
            .onChange(of: self.isEligible) { _, eligible in
                self.host.isEligible = eligible
                self.eligibilityChanged()
            }
            // The emitted values, because a published property still holds the old one while it publishes.
            .onReceive(NotchContentState.shared.$isProcessing.removeDuplicates()) { processing in
                self.host.processing = processing
                self.eligibilityChanged()
            }
            .onReceive(MeetingSummaryActivityCoordinator.shared.$isProcessing.removeDuplicates()) { refining in
                self.host.refining = refining
                self.eligibilityChanged()
            }
            .onChange(of: self.scenePhase) { _, phase in
                if phase == .active { self.presentWhenSettled() }
            }
            // Checked on the next turn of the main queue, once the coordinator has stored the crash.
            .onReceive(self.coordinator.$pendingCrash.removeDuplicates().receive(on: DispatchQueue.main)) { _ in self.presentWhenSettled() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in self.presentWhenSettled() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { _ in self.presentWhenSettled() }
            .onReceive(NotificationCenter.default.publisher(for: PrivateProfileService.willConceal)) { _ in self.model?.close() }
    }

    /// No onboarding, recording, error or processing.
    private var isFree: Bool { self.host.isEligible && !self.host.processing && !self.host.refining }

    private var canPresent: Bool {
        guard self.host.visible, self.isFree, self.model == nil, let window = self.host.window,
              self.isFrontmost(window), window.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
        return true
    }

    private func eligibilityChanged() {
        if self.isFree {
            self.presentWhenSettled()
            return
        }
        self.cancelSettling()
        guard let model = self.model else { return }
        // The person is answering, possibly by dictation: closing would drop the answer and the dictated words.
        if model.score != nil || !model.text.isEmpty || self.isDictating || self.host.processing { return }
        // Interrupted before an answer, it was not asked; an answer already being sent still counts.
        if !model.sending { self.coordinator.didInterrupt(model.prompt) }
        model.close()
    }

    private func presentWhenSettled() {
        self.wakeWhenLaunchDelayEnds()
        guard self.canPresent, self.coordinator.nextPrompt() != nil else {
            self.cancelSettling()
            return
        }
        guard self.host.settling == nil else { return }
        let delay = self.settleDelay
        self.host.settling = Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self.host.settling = nil
            self.present()
        }
    }

    private func cancelSettling() {
        self.host.settling?.cancel()
        self.host.settling = nil
    }

    /// A due NPS question waits a minute after launch; nothing else may happen when that minute ends.
    private func wakeWhenLaunchDelayEnds() {
        guard self.host.visible, self.host.launchDelayWake == nil, let end = self.coordinator.npsLaunchDelayEnds else { return }
        let wait = max(0, end.timeIntervalSince(self.coordinator.schedule.now()))
        self.host.launchDelayWake = Task { @MainActor in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self.host.launchDelayWake = nil
            self.presentWhenSettled()
        }
    }

    private func present() {
        guard self.canPresent, let prompt = self.coordinator.nextPrompt() else { return }
        self.coordinator.didShow(prompt)
        self.model = PichiSurveyPromptModel(prompt: prompt, onClose: { self.model = nil })
    }
}
