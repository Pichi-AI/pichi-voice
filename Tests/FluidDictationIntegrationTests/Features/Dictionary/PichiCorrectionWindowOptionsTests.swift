@testable import FluidVoice_Debug
import XCTest

/// Pichi: the window of corrections shows several of them with one countdown. A row can open the parent's options
/// screen, and the time spent there must not close the window or leave the other rows on screen for good.
@MainActor
final class PichiCorrectionWindowOptionsTests: XCTestCase {
    private let start = ContinuousClock.now
    private var elapsed = Duration.zero
    private lazy var controller = DictionaryCorrectionOverlayController(now: { [unowned self] in self.start.advanced(by: self.elapsed) })
    private let first = AutomaticDictionaryCorrectionCandidate(heardText: "Alhpa", correctedText: "Alpha")
    private let second = AutomaticDictionaryCorrectionCandidate(heardText: "Btea", correctedText: "Beta")

    override func tearDown() async throws {
        self.controller.concealPrivatePresentation()
        try await super.tearDown()
    }

    private func deadline(after duration: Duration) -> ContinuousClock.Instant { self.start.advanced(by: duration) }

    func testOptionsHoldTheWindowOpenAndGiveTheWholeTimeBack() throws {
        var outcomes: [AutomaticDictionarySuggestionOutcome] = []
        self.controller.show(candidate: self.first) { outcomes.append($0) }
        let row = try XCTUnwrap(self.controller.presentedSessions.first)
        let generation = self.controller.progressGeneration

        self.elapsed = .seconds(8)
        row.showOptions()
        XCTAssertEqual(row.screen, .options)
        XCTAssertEqual(self.controller.displayDeadline, self.deadline(after: .seconds(10)), "Looking at the options is no new correction")
        XCTAssertEqual(self.controller.progressGeneration, generation)

        self.elapsed = .seconds(40)
        self.controller.expireIfDue()
        XCTAssertEqual(self.controller.presentedCandidateIDs, [self.first.id], "The window waits for the reader")
        XCTAssertEqual(outcomes, [])

        row.returnToChoice()
        XCTAssertEqual(row.screen, .choice)
        XCTAssertEqual(self.controller.displayDeadline, self.deadline(after: .seconds(50)), "The choice has its whole time again")
        XCTAssertNotEqual(self.controller.progressGeneration, generation, "The bar starts over with it")
        self.controller.expireIfDue()
        XCTAssertEqual(self.controller.presentedCandidateIDs, [self.first.id])

        self.elapsed = .seconds(50)
        self.controller.expireIfDue()
        XCTAssertEqual(self.controller.presentedCandidateIDs, [])
        XCTAssertEqual(outcomes, [.timedOut])
    }

    func testARowClosedFromItsOptionsLeavesTheOthersACountdown() throws {
        self.controller.show(candidate: self.first) { _ in }
        self.controller.show(candidate: self.second) { _ in }
        try XCTUnwrap(self.controller.presentedSessions.first).showOptions()
        self.elapsed = .seconds(25)
        self.controller.expireIfDue()
        XCTAssertEqual(self.controller.presentedCandidateIDs, [self.first.id, self.second.id])

        self.controller.dismiss(id: self.first.id)
        XCTAssertEqual(self.controller.presentedCandidateIDs, [self.second.id])
        XCTAssertEqual(self.controller.displayDeadline, self.deadline(after: .seconds(35)))
        self.elapsed = .seconds(35)
        self.controller.expireIfDue()
        XCTAssertEqual(self.controller.presentedCandidateIDs, [], "Nothing stays without a countdown")
    }

    func testARowClosedInTimeKeepsTheSharedCountdown() {
        self.controller.show(candidate: self.first) { _ in }
        self.controller.show(candidate: self.second) { _ in }
        self.elapsed = .seconds(4)
        self.controller.dismiss(id: self.first.id)
        XCTAssertEqual(self.controller.displayDeadline, self.deadline(after: .seconds(10)))
    }

    func testARowOfAConcealedProfileStartsNoCountdown() throws {
        self.controller.show(candidate: self.first) { _ in }
        let row = try XCTUnwrap(self.controller.presentedSessions.first)
        self.controller.concealPrivatePresentation()
        XCTAssertEqual(self.controller.presentedCandidateIDs, [])
        XCTAssertNil(self.controller.displayDeadline)
        row.returnToChoice()
        XCTAssertNil(self.controller.displayDeadline, "A row that is gone starts no countdown")
    }
}
