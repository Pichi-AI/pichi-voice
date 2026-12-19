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
                Text(self.isNPS ? AppLocalization.text("Your answer helps us decide what to improve.") : AppLocalization.text("A short note helps us find the cause. It’s optional."))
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
        .disabled(self.model.sending)
        .onExitCommand { self.model.close() }
    }

    private var scores: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
            HStack(spacing: 6) {
                ForEach(0...10, id: \.self) { score in
                    let selected = self.model.score == score
                    Button { self.model.score = score } label: {
                        Text(verbatim: "\(score)")
                            .font(self.theme.typography.bodySmallStrong)
                            .monospacedDigit()
                            .foregroundStyle(selected ? self.theme.palette.accentForeground : self.theme.palette.primaryText)
                            .frame(width: 38, height: 34)
                            .background(
                                selected ? self.theme.palette.accent : self.theme.palette.primaryText.opacity(0.05),
                                in: RoundedRectangle(cornerRadius: self.theme.metrics.corners.sm, style: .continuous)
                            )
                            .overlay(RoundedRectangle(cornerRadius: self.theme.metrics.corners.sm, style: .continuous)
                                .strokeBorder(self.theme.palette.separator.opacity(selected ? 0 : 0.6), lineWidth: 1))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("pichi-survey-score-\(score)")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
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

    private var textField: some View {
        let label = self.isNPS ? AppLocalization.text("What is the main reason?") : AppBrand.text("What were you doing when FluidVoice stopped working?")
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
                .padding(self.theme.metrics.spacing.sm)
                .frame(height: 96)
                .background(
                    RoundedRectangle(cornerRadius: self.theme.metrics.corners.md, style: .continuous)
                        .fill(self.theme.palette.cardBackground)
                        .overlay(RoundedRectangle(cornerRadius: self.theme.metrics.corners.md, style: .continuous)
                            .strokeBorder(self.theme.palette.separator, lineWidth: 1))
                )
                .accessibilityLabel(label)
                .accessibilityIdentifier("pichi-survey-text")
            Text(AppLocalization.text("Leave out passwords and private information."))
                .font(self.theme.typography.caption)
                .foregroundStyle(self.theme.palette.tertiaryText)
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
                Text(self.model.sending ? AppLocalization.text("Sending…") : AppLocalization.text("Sent anonymously, only when you press Send."))
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.theme.palette.tertiaryText)
            }
            Spacer(minLength: 0)
            Button(AppLocalization.text("Not now")) { self.model.close() }
                .fluidGlassAction(quiet: true)
                .accessibilityIdentifier("pichi-survey-dismiss")
            Button {
                Task { await self.model.submit() }
            } label: {
                HStack(spacing: self.theme.metrics.spacing.sm) {
                    if self.model.sending { ProgressView().controlSize(.small) }
                    Text(self.model.error == nil ? AppLocalization.text("Send") : AppLocalization.text("Try again"))
                }
            }
            .fluidGlassAction(prominent: true)
            .disabled(!self.model.canSend)
            .keyboardShortcut(.return, modifiers: .command)
            .accessibilityIdentifier("pichi-survey-send")
        }
    }
}

/// Shows a due survey prompt as a sheet of the main window, under the same conditions as the release
/// highlights: never during onboarding, a recording or processing, and never over another sheet.
struct PichiSurveyPresenter: ViewModifier {
    let isEligible: Bool
    var coordinator: PichiSurveyCoordinator = .shared
    /// Lets the release highlights, which wait for the same moment, attach their sheet first.
    var settleDelay: Duration = .seconds(1)
    @Environment(\.scenePhase) private var scenePhase
    @State private var host = WindowReference()
    @State private var visible = false
    @State private var model: PichiSurveyPromptModel?

    private final class WindowReference {
        weak var window: NSWindow?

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
            .onAppear { self.visible = true; self.presentWhenSettled() }
            .onDisappear {
                self.visible = false
                self.model?.close()
            }
            .onChange(of: self.isEligible) { _, _ in self.presentWhenSettled() }
            .onChange(of: self.scenePhase) { _, phase in
                if phase == .active { self.presentWhenSettled() }
            }
            .onReceive(self.coordinator.$pendingCrash.removeDuplicates()) { _ in self.presentWhenSettled() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in self.presentWhenSettled() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { _ in self.presentWhenSettled() }
            .onReceive(NotificationCenter.default.publisher(for: PrivateProfileService.willConceal)) { _ in self.model?.close() }
    }

    private var canPresent: Bool {
        guard self.visible, self.isEligible, self.model == nil, let window = self.host.window,
              window.isKeyWindow, window.attachedSheet == nil, NSApp.isActive, NSApp.modalWindow == nil else { return false }
        return !NotchContentState.shared.isProcessing && !MeetingSummaryActivityCoordinator.shared.isProcessing
    }

    private func presentWhenSettled() {
        guard self.canPresent, self.coordinator.nextPrompt() != nil else { return }
        let delay = self.settleDelay
        Task { @MainActor in
            try? await Task.sleep(for: delay)
            self.present()
        }
    }

    private func present() {
        guard self.canPresent, let prompt = self.coordinator.nextPrompt() else { return }
        self.coordinator.didShow(prompt)
        self.model = PichiSurveyPromptModel(prompt: prompt, onClose: { self.model = nil })
    }
}
