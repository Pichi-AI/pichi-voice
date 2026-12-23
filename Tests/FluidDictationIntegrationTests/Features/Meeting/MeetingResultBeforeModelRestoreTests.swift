@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: a finished transcript is not held back while the models unloaded for it load again.
@MainActor
final class MeetingResultBeforeModelRestoreTests: XCTestCase {
    @MainActor
    private final class Latch {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            guard !self.isOpen else { return }
            await withCheckedContinuation { self.waiters.append($0) }
        }

        func open() {
            self.isOpen = true
            self.waiters.forEach { $0.resume() }
            self.waiters = []
        }
    }

    private func participant(restoring latch: Latch, events: @escaping @MainActor (String) -> Void) -> MeetingModelParticipant {
        MeetingModelParticipant(
            owner: "fluid",
            snapshot: { .init(id: "local-text", configuration: "original") },
            suspend: { events("unload") },
            restore: { _ in events("restoring"); await latch.wait(); events("restored") }
        )
    }

    func testResultArrivesBeforeTheUnloadedModelIsBackAndLaterWorkWaitsForIt() async throws {
        let owner = MeetingModelResidencyCoordinator()
        let latch = Latch()
        var events: [String] = []
        let participant = self.participant(restoring: latch) { events.append($0) }
        let text = try await MeetingModelContext.$deliversResultFirst.withValue(true) {
            try await owner.withExclusive(attemptID: UUID(), participants: [participant]) { "transcript" }
        }
        XCTAssertEqual(text, "transcript")
        XCTAssertFalse(events.contains("restored"), "The result must not wait for the model")
        XCTAssertTrue(owner.isExclusive, "Nothing else may load beside the returning model")

        let nextMeeting = Task {
            try await owner.withExclusive(attemptID: UUID(), participants: []) { events.append("next meeting") }
        }
        let handback = Task {
            await owner.joinRestoration()
            events.append("handback")
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(events, ["unload", "restoring"], "The next work waits instead of being refused as busy")

        latch.open()
        try await nextMeeting.value
        await handback.value
        XCTAssertEqual(events.prefix(3), ["unload", "restoring", "restored"])
        XCTAssertEqual(Set(events.suffix(2)), ["next meeting", "handback"])
        XCTAssertFalse(owner.isExclusive)
        let operation = try await owner.beginOperationRetiringIdle(owner: "fluid", modelID: "local-text")
        owner.endOperation(operation)
    }

    func testSummaryAdmissionWaitsForTheReturningModel() async throws {
        let owner = MeetingModelResidencyCoordinator()
        let latch = Latch()
        var events: [String] = []
        let participant = self.participant(restoring: latch) { events.append($0) }
        try await MeetingModelContext.$deliversResultFirst.withValue(true) {
            try await owner.withExclusive(attemptID: UUID(), participants: [participant]) {}
        }
        let summary = Task {
            let operation = try await owner.beginOperationRetiringIdle(owner: "fluid", modelID: "local-text")
            events.append("summary")
            owner.endOperation(operation)
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(events.contains("summary"))
        latch.open()
        try await summary.value
        XCTAssertEqual(events, ["unload", "restoring", "restored", "summary"])
    }

    func testWithoutTheMeetingContextAndOnFailureTheCallerStillWaits() async throws {
        let owner = MeetingModelResidencyCoordinator()
        let latch = Latch()
        latch.open()
        var events: [String] = []
        let participant = self.participant(restoring: latch) { events.append($0) }
        try await owner.withExclusive(attemptID: UUID(), participants: [participant]) {}
        XCTAssertEqual(events, ["unload", "restoring", "restored"])
        XCTAssertFalse(owner.isExclusive)

        events = []
        do {
            try await MeetingModelContext.$deliversResultFirst.withValue(true) {
                try await owner.withExclusive(attemptID: UUID(), participants: [participant]) { throw CocoaError(.fileReadCorruptFile) }
            }
            XCTFail("The failure must reach the caller")
        } catch { XCTAssertTrue(error is CocoaError) }
        XCTAssertEqual(events, ["unload", "restoring", "restored"], "A failed attempt leaves no model behind it")
        XCTAssertFalse(owner.isExclusive)
    }
}
