@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// The list of meetings asks every meeting for its speakers, so the answer stops at the last speaker's first word.
/// It must stay the answer of a walk over the whole transcript.
@MainActor
final class MeetingReadableSpeakersTests: XCTestCase {
    /// The rule spelled out over every segment, without stopping early.
    private func expected(_ session: MeetingSession) -> [SessionSpeakerID] {
        let aliases = Dictionary(session.speakers.compactMap { speaker in
            speaker.mergedIntoSpeakerID.map { (speaker.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
        var heard = Set<SessionSpeakerID>()
        for segment in session.transcriptSegments where !segment.isEcho && segment.hasReadableContent {
            guard var id = segment.speakerID else { continue }
            var visited = Set<SessionSpeakerID>()
            while let target = aliases[id], visited.insert(id).inserted { id = target }
            heard.insert(id)
        }
        return session.speakers.filter {
            $0.mergedIntoSpeakerID == nil && (heard.contains($0.id) || $0.usesCustomDisplayName == true
                || ($0.generatedParticipantNumber == nil && $0.identityIsProvisional == nil))
        }.map(\.id)
    }

    private func segment(_ index: Int, speaker: SessionSpeakerID?, text: String, isEcho: Bool = false) -> MeetingTranscriptSegment {
        var segment = MeetingTranscriptSegment(
            id: UUID(), start: MeetingMediaTime(value: Int64(index * 400), timescale: 1000),
            end: MeetingMediaTime(value: Int64(index * 400 + 350), timescale: 1000),
            sourceTrackID: UUID(), speakerID: speaker, text: text, revision: 0, status: .final,
            overlap: .none, completeness: .complete, attributionState: .assigned)
        segment.isLikelyEcho = isEcho ? true : nil
        return segment
    }

    private func speaker(number: Int?, custom: Bool = false, provisional: Bool? = nil) -> MeetingSessionSpeaker {
        var speaker = MeetingSessionSpeaker(id: UUID(), displayName: "Speaker", trackKind: .microphone, isLocalUser: false, identityCandidates: [])
        speaker.generatedParticipantNumber = number
        speaker.usesCustomDisplayName = custom ? true : nil
        speaker.identityIsProvisional = provisional
        return speaker
    }

    func testStoppingEarlyGivesTheAnswerOfTheWholeTranscript() {
        var random = SystemRandomNumberGenerator()
        let texts = ["слово", "word", "42", "…", " ", ""]
        for round in 0..<300 {
            var session = PichiMeetingUIFixtures.session("Round \(round)", state: .completed)
            var speakers = (1...5).map { number in
                self.speaker(number: Bool.random(using: &random) ? number : nil, custom: Int.random(in: 0..<5, using: &random) == 0,
                             provisional: Bool.random(using: &random) ? true : nil)
            }
            // Aliases, chains of them and even a loop occur in saved meetings.
            for index in speakers.indices where Int.random(in: 0..<3, using: &random) == 0 {
                speakers[index].mergedIntoSpeakerID = speakers.randomElement(using: &random)?.id
            }
            session.speakers = speakers
            session.transcriptSegments = (0..<Int.random(in: 0..<14, using: &random)).map { index in
                self.segment(index, speaker: Int.random(in: 0..<6, using: &random) == 0 ? nil : speakers.randomElement(using: &random)?.id,
                             text: texts.randomElement(using: &random) ?? "", isEcho: Int.random(in: 0..<4, using: &random) == 0)
            }
            XCTAssertEqual(session.readableSpeakers.map(\.id), self.expected(session), "round \(round)")
        }
    }

    func testASpeakerWithoutReadableWordsStaysHidden() {
        let heard = self.speaker(number: 1), echoed = self.speaker(number: 2), silent = self.speaker(number: 3)
        var session = PichiMeetingUIFixtures.session("Quiet", state: .completed)
        session.speakers = [heard, echoed, silent]
        session.transcriptSegments = [
            self.segment(0, speaker: echoed.id, text: "echo", isEcho: true), self.segment(1, speaker: silent.id, text: "…"),
            self.segment(2, speaker: nil, text: "nobody"), self.segment(3, speaker: heard.id, text: "words")
        ]
        XCTAssertEqual(session.readableSpeakers.map(\.id), [heard.id])
    }

    func testOpeningADetailLeavesTimeWithin200Milliseconds() {
        XCTAssertLessThanOrEqual(FluidPageLayout.detailTransitionDuration, 0.15)
        XCTAssertNil(FluidPageLayout.detailAnimation(reduceMotion: true))
        XCTAssertNotNil(FluidPageLayout.detailAnimation(reduceMotion: false))
    }
}
