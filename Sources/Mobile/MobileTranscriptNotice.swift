import SwiftUI

/// What was just corrected and the way back, below the text.
struct MobileTranscriptNotice: View {
    @ObservedObject var words: MobileTranscriptWords
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverOn
    @Environment(\.accessibilitySwitchControlEnabled) private var isSwitchControlOn
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @GestureState private var isPressing = false

    /// The page stops explaining the word menu once a correction was made.
    static let wordHintSeenKey = "MobileTranscriptWordHintSeen"

    var body: some View {
        let dismissal = Self.dismissal(
            for: self.words.notice,
            voiceOver: self.isVoiceOverOn,
            switchControl: self.isSwitchControlOn,
            typeSize: self.typeSize,
            pressing: self.isPressing
        )
        VStack(spacing: 0) {
            if let notice = self.words.notice {
                self.line(notice, showsClose: dismissal.showsClose)
                    .simultaneousGesture(DragGesture(minimumDistance: 0).updating(self.$isPressing) { _, down, _ in down = true })
                    .transition(self.reduceMotion ? .identity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(self.reduceMotion ? nil : .easeOut(duration: 0.2), value: self.words.notice?.id)
        .onChange(of: self.words.notice?.id, initial: true) {
            guard let notice = self.words.notice else { return }
            UserDefaults.standard.set(true, forKey: Self.wordHintSeenKey)
            AccessibilityNotification.Announcement(self.message(notice)).post()
        }
        .task(id: dismissal.timerID) {
            guard let id = dismissal.timerID else { return }
            #if DEBUG && targetEnvironment(simulator)
            // A native screenshot review can take longer than the notice.
            // Pause its timer only for the interactive review fixture.
            if ProcessInfo.processInfo.environment["PICHI_REVIEW_WORD_NOTICES"] == "1" { return }
            #endif
            guard (try? await Task.sleep(for: .seconds(10))) != nil, !Task.isCancelled else { return }
            if self.words.notice?.id == id { self.words.notice = nil }
        }
        // Whoever comes back to the recording is past that correction.
        .onDisappear { self.words.notice = nil }
    }

    /// A press pauses dismissal without moving the buttons. Changing accessibility settings while
    /// the line is visible also cancels or restarts its timer, without repeating the announcement.
    static func dismissal(for notice: MobileTranscriptWords.Notice?, voiceOver: Bool, switchControl: Bool,
                          typeSize: DynamicTypeSize, pressing: Bool) -> (showsClose: Bool, timerID: UUID?) {
        guard let notice else { return (false, nil) }
        let manual = (voiceOver || switchControl || typeSize.isAccessibilitySize)
            && (notice.canUndo || notice.others != nil || notice.list != nil)
        return (manual, manual || pressing ? nil : notice.id)
    }

    /// A dictionary name can be an imported file name. Leave room for its actions. What the app says itself is read in full,
    /// also in the largest text.
    static func lineLimit(for notice: MobileTranscriptWords.Notice) -> Int? {
        if case .turnedOn = notice.kind { return 3 }
        return notice.canUndo ? 8 : nil
    }

    private func line(_ notice: MobileTranscriptWords.Notice, showsClose: Bool) -> some View {
        let message = Text(self.message(notice)).lineLimit(Self.lineLimit(for: notice))
        let undo = self.undo(notice, showsClose: showsClose)
        let offer = self.offer(notice)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: self.theme.metrics.spacing.lg) {
                message
                Spacer(minLength: 0)
                offer
                undo
            }
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: self.theme.metrics.spacing.lg) {
                    message
                    Spacer(minLength: 0)
                    undo
                }
                offer
            }
            VStack(alignment: .leading, spacing: 0) {
                message
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: self.theme.metrics.spacing.lg) { undo }
                    VStack(alignment: .leading, spacing: 0) { undo }
                }
                offer
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(self.theme.typography.bodySmall).foregroundStyle(self.theme.palette.primaryText)
        .buttonStyle(.borderless)
        .frame(minHeight: 44)
        .padding(.horizontal, self.theme.metrics.spacing.lg).padding(.vertical, self.theme.metrics.spacing.xs)
        .frame(maxWidth: MobileMeetingPage.readingWidth).frame(maxWidth: .infinity)
        .background(self.theme.palette.toolbarBackground)
        .overlay(alignment: .top) { Divider() }
        .accessibilityElement(children: .contain).accessibilityIdentifier("transcript.notice")
    }

    @ViewBuilder private func offer(_ notice: MobileTranscriptWords.Notice) -> some View {
        if let others = notice.others {
            self.button(AppLocalization.format("transcript.word.others", Int64(others.count)), "others") { self.words.correctOthers() }
        } else if let list = notice.list {
            self.button(AppLocalization.format("transcript.word.enable", list.title), "enable") { self.words.turnOn(list) }
        }
    }

    @ViewBuilder private func undo(_ notice: MobileTranscriptWords.Notice, showsClose: Bool) -> some View {
        if notice.canUndo { self.button(AppLocalization.text("transcript.word.undo"), "undo") { self.words.undoNotice() } }
        if showsClose { self.button(AppLocalization.text("Close"), "close") { self.words.notice = nil } }
    }

    private func button(_ title: String, _ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                .font(self.theme.typography.bodySmallStrong)
                .foregroundStyle(self.theme.palette.accentText)
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        .accessibilityIdentifier("transcript.notice.\(name)")
    }

    private func message(_ notice: MobileTranscriptWords.Notice) -> String {
        func counted(_ text: String, _ places: Int) -> String {
            places > 1 ? text + " · " + AppLocalization.format("transcript.word.places", Int64(places)) : text
        }
        switch notice.kind {
        case .corrected(_, _, isHidden: true): return AppLocalization.text("transcript.word.hidden")
        case let .corrected(places, outcome, _): return counted(Self.message(outcome, hasSound: notice.hasSound), places)
        case let .turnedOn(list, places): return counted(AppLocalization.format("transcript.word.enabled", list.title), places)
        case .nothingToCorrect: return AppLocalization.text("transcript.word.nothing")
        case let .failed(message): return message
        }
    }

    static func message(_ outcome: MobileWordDictionary.Outcome?, hasSound: Bool = false) -> String {
        switch outcome {
        case .saved: AppLocalization.text(hasSound ? "transcript.word.saved.sound" : "Saved to Dictionary")
        case let .savedWithout(heard): AppLocalization.format("transcript.word.saved.alone", heard)
        case .known: AppLocalization.text(hasSound ? "transcript.word.known.sound" : "transcript.word.known")
        case .ordinary: AppLocalization.text("transcript.word.ordinary")
        case .unsuitable: AppLocalization.text("transcript.word.unsuitable")
        case .failed: AppLocalization.text("transcript.word.unsaved")
        case nil: AppLocalization.text("transcript.word.corrected")
        }
    }
}
