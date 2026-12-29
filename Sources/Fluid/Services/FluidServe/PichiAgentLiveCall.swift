import CryptoKit
import Foundation

/// The words of the call that is recording now, as an agent is shown them.
///
/// The application sends the whole finished transcript every time, with the lines in the order of their time, and a
/// late line can land between earlier ones. So what the agent has already seen is named by a short fingerprint of the
/// lines it covered, never by a count alone.
nonisolated struct PichiAgentLiveCall {
    let reply: PichiAgentAppBridge.LiveReply
    /// Only the lines that carry words.
    let lines: [PichiAgentAppBridge.LiveReply.Utterance]

    init(_ reply: PichiAgentAppBridge.LiveReply) {
        self.reply = reply
        self.lines = reply.utterances.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// Names the first `count` lines. It changes when one of them is replaced, or another one is put before them.
    func fingerprint(through count: Int) -> String {
        Self.digest(self.lines.prefix(count).map(\.id.uuidString).joined(separator: ","))
    }

    /// The first line that starts at or after `seconds`, or the end when there is none.
    func firstIndex(startingAt seconds: TimeInterval) -> Int {
        self.lines.firstIndex { $0.start >= seconds } ?? self.lines.count
    }

    /// The lines from `first` up to `last`, one for each, with the time they began and who said them.
    func text(from first: Int, to last: Int) -> String {
        guard first < last, self.lines.indices.contains(first), last <= self.lines.count else { return "" }
        return self.lines[first..<last].map { Self.line(time: $0.start, speaker: $0.speaker, text: $0.text) }.joined(separator: "\n")
    }

    /// The words that are still being spoken. Nil when nobody is mid-sentence.
    var draft: String? {
        let partials = self.reply.partials.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return partials.isEmpty ? nil : partials.map { Self.line(time: $0.start, speaker: $0.speaker, text: $0.text) }.joined(separator: "\n")
    }

    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func line(time: TimeInterval, speaker: String, text: String) -> String {
        let words = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return "[\(FluidServeMeetings.timestampText(time))] \(speaker == "you" ? "You" : "Others"): \(words)"
    }
}
