import SwiftUI

/// What was just corrected and the way back, on a line below the text. It never covers the text and
/// leaves by itself.
struct MobileTranscriptNotice: View {
    @ObservedObject var words: MobileTranscriptWords
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverOn
    @Environment(\.accessibilitySwitchControlEnabled) private var isSwitchControlOn

    /// The page stops explaining the word menu once a correction was made.
    static let wordHintSeenKey = "MobileTranscriptWordHintSeen"

    var body: some View {
        VStack(spacing: 0) {
            if let notice = self.words.notice {
                self.line(notice).transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: self.words.notice?.id)
        .task(id: self.words.notice?.id) {
            guard let notice = self.words.notice else { return }
            UserDefaults.standard.set(true, forKey: Self.wordHintSeenKey)
            AccessibilityNotification.Announcement(self.message(notice)).post()
            #if DEBUG && targetEnvironment(simulator)
            // A native screenshot review can take longer than the notice.
            // Pause its timer only for the interactive review fixture.
            if ProcessInfo.processInfo.environment["PICHI_REVIEW_WORD_NOTICES"] == "1" { return }
            #endif
            guard !self.stays(notice), (try? await Task.sleep(for: .seconds(10))) != nil else { return }
            if self.words.notice?.id == notice.id { self.words.notice = nil }
        }
        // Whoever comes back to the recording is past that correction.
        .onDisappear { self.words.notice = nil }
    }

    /// Someone who gets to a button step by step needs it to stay, and closes the line when done.
    private func stays(_ notice: MobileTranscriptWords.Notice) -> Bool {
        (self.isVoiceOverOn || self.isSwitchControlOn) && (notice.canUndo || notice.others != nil || notice.list != nil)
    }

    private func line(_ notice: MobileTranscriptWords.Notice) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: self.theme.metrics.spacing.lg) {
                Text(self.message(notice))
                Spacer(minLength: 0)
                self.offer(notice)
                self.undo(notice)
            }
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: self.theme.metrics.spacing.lg) {
                    Text(self.message(notice))
                    Spacer(minLength: 0)
                    self.undo(notice)
                }
                self.offer(notice)
            }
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

    @ViewBuilder private func undo(_ notice: MobileTranscriptWords.Notice) -> some View {
        if notice.canUndo { self.button(AppLocalization.text("transcript.word.undo"), "undo") { self.words.undoNotice() } }
        if self.stays(notice) { self.button(AppLocalization.text("Close"), "close") { self.words.notice = nil } }
    }

    private func button(_ title: String, _ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).lineLimit(1).frame(minHeight: 44).contentShape(Rectangle()) }
            .accessibilityIdentifier("transcript.notice.\(name)")
    }

    private func message(_ notice: MobileTranscriptWords.Notice) -> String {
        func counted(_ text: String, _ places: Int) -> String {
            places > 1 ? text + " · " + AppLocalization.format("transcript.word.places", Int64(places)) : text
        }
        switch notice.kind {
        case .corrected(_, _, isHidden: true): return AppLocalization.text("transcript.word.hidden")
        case let .corrected(places, isRemembered, _):
            return counted(AppLocalization.text(isRemembered ? "Saved to Dictionary" : "transcript.word.corrected"), places)
        case let .turnedOn(list, places): return counted(AppLocalization.format("transcript.word.enabled", list.title), places)
        case .nothingToCorrect: return AppLocalization.text("transcript.word.nothing")
        case let .failed(message): return message
        }
    }
}
