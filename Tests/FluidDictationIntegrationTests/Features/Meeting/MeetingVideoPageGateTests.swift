import CoreMedia
@testable import FluidVoice_Debug
import XCTest

final class MeetingVideoPageGateTests: XCTestCase {
    private typealias Gate = MeetingVideoPageGate<String>
    private static let window = CGSize(width: 1400, height: 900)
    private static let area = CGRect(x: 0, y: 87, width: 1400, height: 813)
    private static let page = MeetingCallPageReading.shown(windowSize: window, area: area)

    func testThePageIsCapturedOnlyAfterTwoChecksHalfASecondApart() {
        var gate = Gate()
        XCTAssertNil(gate.readyPlace)
        XCTAssertEqual(self.check(&gate, at: 1), "wait")
        XCTAssertNil(gate.readyPlace)
        XCTAssertEqual(self.check(&gate, at: 1.25), "wait")
        XCTAssertNil(gate.readyPlace)
        XCTAssertEqual(self.check(&gate, at: 1.52), "wait")
        XCTAssertEqual(gate.readyPlace, .init(windowSize: Self.window, area: Self.area))
    }

    func testAPictureNeedsThePageHalfASecondBeforeAndAfterIt() {
        var gate = self.openGate(through: 2)
        gate.hold("slide", at: self.time(2.1))
        XCTAssertEqual(self.check(&gate, at: 2.1), "wait")
        XCTAssertEqual(self.check(&gate, at: 2.35), "wait")
        XCTAssertEqual(self.check(&gate, at: 2.599), "wait")
        XCTAssertTrue(gate.isWaiting)
        XCTAssertEqual(self.check(&gate, at: 2.6), "slide")
        XCTAssertFalse(gate.isWaiting)

        var early = Gate()
        _ = self.check(&early, at: 1, lasting: 0.1)
        early.hold("early", at: self.time(1.55))
        XCTAssertEqual(self.check(&early, at: 1.6), "lost", "The first check could have seen the page as late as at 1.1")
    }

    func testAnotherTabLosesThePicturesOnBothSidesOfIt() {
        var gate = self.openGate(through: 2)
        gate.hold("before", at: self.time(2.1))
        gate.hold("other", at: self.time(2.3))
        XCTAssertEqual(self.check(&gate, .elsewhere, at: 2.35), "lost")
        XCTAssertFalse(gate.isWaiting)
        XCTAssertNil(gate.readyPlace)
        XCTAssertEqual(self.check(&gate, at: 3), "wait")
        gate.hold("other", at: self.time(3.1))
        XCTAssertEqual(self.check(&gate, at: 3.2), "lost", "The address is back before the picture is")
    }

    func testAPageThatIsStillIsCheckedRarelyAndItsNextPictureIsNotLost() {
        var gate = self.openGate(through: 2)
        for second in [3.0, 4, 5] { XCTAssertEqual(self.check(&gate, at: second), "wait") }
        gate.hold("slide", at: self.time(5.9))
        for time in [5.93, 6.18] { XCTAssertEqual(self.check(&gate, at: time), "wait") }
        XCTAssertEqual(self.check(&gate, at: 6.43), "slide")
        XCTAssertEqual(self.check(&gate, at: 9), "wait", "Longer than any schedule")
        XCTAssertNil(gate.readyPlace)
        gate.hold("doubt", at: self.time(9.2))
        XCTAssertEqual(self.check(&gate, at: 9.25), "lost")
    }

    func testNoAnswerLetsNothingOutAndHalfASecondOfItDropsThePictures() {
        var gate = self.openGate(through: 2)
        gate.hold("slide", at: self.time(2.1))
        XCTAssertEqual(self.check(&gate, at: 2.3), "wait")
        XCTAssertEqual(self.check(&gate, .unanswered, at: 2.7), "wait")
        XCTAssertEqual(self.check(&gate, at: 2.8), "slide", "A short silence costs nothing")
        gate.hold("lost", at: self.time(2.9))
        XCTAssertEqual(self.check(&gate, .unanswered, at: 3.1), "wait")
        XCTAssertEqual(self.check(&gate, .unanswered, at: 3.41), "lost")
        XCTAssertNil(gate.readyPlace)

        gate = self.openGate(through: 2)
        gate.hold("late", at: self.time(2.1))
        XCTAssertEqual(self.check(&gate, at: 2.61), "lost", "Nobody looked for half a second")
        XCTAssertFalse(gate.isWaiting)
    }

    func testAChangeOfTheBrowserIsAnsweredAtOnceOrThePageIsLost() {
        var gate = self.openGate(through: 2)
        gate.hold("first", at: self.time(2.1))
        gate.noteChange(at: self.time(2.2), isTitle: true)
        XCTAssertEqual(self.check(&gate, at: 2.19), "wait", "A check that began earlier says nothing about it")
        XCTAssertEqual(self.check(&gate, at: 2.29), "wait")
        XCTAssertEqual(self.check(&gate, at: 2.6), "first", "The page renamed itself")
        gate.hold("second", at: self.time(2.7))
        gate.noteChange(at: self.time(2.75), isTitle: false)
        XCTAssertEqual(self.check(&gate, at: 2.87), "lost")

        gate = self.openGate(through: 2)
        gate.noteChange(at: self.time(2.1), isTitle: false)
        XCTAssertEqual(self.check(&gate, at: 2.3), "wait", "Nothing waited, so there is nothing to open anew")
        gate.hold("other", at: self.time(2.25))
        XCTAssertEqual(self.check(&gate, at: 2.4), "lost", "A picture of that moment came later")
    }

    func testATabOpenedAndLeftBeforeACheckIsNoticedByItsTwoTitles() {
        var gate = self.openGate(through: 2)
        gate.hold("other", at: self.time(2.1))
        gate.noteChange(at: self.time(2.2), isTitle: true)
        gate.noteChange(at: self.time(2.201), isTitle: true)
        XCTAssertEqual(self.check(&gate, at: 2.21), "lost")

        gate = self.openGate(through: 2)
        gate.hold("call", at: self.time(2.1))
        for (time, isTitle) in [(2.2, true), (2.21, false), (2.22, false)] { gate.noteChange(at: self.time(time), isTitle: isTitle) }
        XCTAssertEqual(self.check(&gate, at: 2.23), "wait")
        XCTAssertEqual(self.check(&gate, at: 2.6), "call", "A click in the page is not another tab")
        for (time, answer) in [(3.0, "wait"), (3.6, "wait")] {
            gate.noteChange(at: self.time(time), isTitle: true)
            XCTAssertEqual(self.check(&gate, at: time), answer)
        }
        XCTAssertNotNil(gate.readyPlace, "Titles far apart are not a tab that was left")
    }

    func testAWindowThatIsMovedKeepsItsPageButNotForLong() {
        let moved = MeetingCallPageReading.shown(windowSize: Self.window, area: Self.area.offsetBy(dx: 14, dy: -6))
        var gate = self.openGate(through: 2)
        gate.hold("slide", at: self.time(2.1))
        XCTAssertEqual(self.check(&gate, moved, at: 2.35), "wait")
        XCTAssertEqual(self.check(&gate, moved, at: 2.6), "wait", "Nothing is let out while the place is in doubt")
        XCTAssertEqual(self.check(&gate, at: 2.8), "slide")

        gate.hold("lost", at: self.time(2.9))
        for time in [2.95, 3.2] { XCTAssertEqual(self.check(&gate, moved, at: time), "wait") }
        XCTAssertEqual(self.check(&gate, moved, at: 3.45), "lost")
        XCTAssertNil(gate.readyPlace)

        gate = self.openGate(through: 2)
        gate.hold("other", at: self.time(2.1))
        XCTAssertEqual(self.check(&gate, moved, at: 2.2), "wait")
        XCTAssertEqual(self.check(&gate, .elsewhere, at: 2.4), "lost", "The address is asked for during a move too")
    }

    func testABarAboveThePageGivesItAnotherPlace() {
        let lower = CGRect(x: 0, y: 143, width: 1400, height: 757)
        var gate = self.openGate(through: 2)
        gate.hold("old place", at: self.time(2.1))
        XCTAssertEqual(self.check(&gate, .shown(windowSize: Self.window, area: lower), at: 2.2), "lost")
        XCTAssertNil(gate.readyPlace)
        XCTAssertFalse(gate.isWaiting)
        XCTAssertEqual(self.check(&gate, .shown(windowSize: Self.window, area: lower), at: 2.71), "wait")
        XCTAssertEqual(gate.readyPlace?.area, lower)

        let larger = CGSize(width: 1500, height: 900)
        XCTAssertEqual(self.check(&gate, .shown(windowSize: larger, area: lower), at: 3), "lost")
        XCTAssertNil(gate.readyPlace)
    }

    /// Seen in Chrome when a tab begins and stops being shared: sizes in between for part of a second.
    func testTheSharingBarOfTheBrowserOnlyMovesThePage() {
        let window = CGSize(width: 981, height: 913)
        let steps: [(before: CGRect, between: [CGRect], after: CGRect)] = [
            (.init(x: 0, y: 87, width: 981, height: 826), [.init(x: 0, y: 143, width: 981, height: 820), .init(x: 0, y: 140, width: 981, height: 773)],
             .init(x: 0, y: 143, width: 981, height: 770)),
            (.init(x: 0, y: 143, width: 981, height: 770), [.init(x: 0, y: 87, width: 981, height: 770)], .init(x: 0, y: 87, width: 981, height: 826)),
        ]
        for step in steps {
            var gate = Gate()
            for time in [1.0, 1.25, 1.5] { _ = self.check(&gate, .shown(windowSize: window, area: step.before), at: time) }
            XCTAssertEqual(gate.readyPlace?.area, step.before)
            var time = 1.75
            for area in step.between {
                gate.hold("moving", at: self.time(time - 0.05))
                XCTAssertNotEqual(self.check(&gate, .shown(windowSize: window, area: area), at: time), "moving")
                XCTAssertNil(gate.readyPlace)
                time += 0.25
            }
            XCTAssertEqual(self.check(&gate, .unanswered, at: time), "wait")
            for wait in [0.25, 0.5, 0.75] { _ = self.check(&gate, .shown(windowSize: window, area: step.after), at: time + wait) }
            XCTAssertEqual(gate.readyPlace?.area, step.after)
            gate.hold("again", at: self.time(time + 0.85))
            _ = self.check(&gate, .shown(windowSize: window, area: step.after), at: time + 1.1)
            XCTAssertEqual(self.check(&gate, .shown(windowSize: window, area: step.after), at: time + 1.36), "again")
        }
    }

    func testAPlaceOutsideTheWindowIsNeverCaptured() {
        for area in [CGRect(x: 0, y: -40, width: 1400, height: 813), .init(x: 100, y: 87, width: 1400, height: 813), .zero] {
            var gate = Gate()
            for time in [1.0, 1.5, 2, 2.5] { _ = self.check(&gate, .shown(windowSize: Self.window, area: area), at: time) }
            XCTAssertNil(gate.readyPlace, "\(area)")
        }
    }

    func testAFullQueueKeepsTheOldestAndTheLastPicture() {
        var gate = self.openGate(through: 2)
        for index in 0..<8 { gate.hold("\(index)", at: self.time(2.1 + Double(index) * 0.01)) }
        _ = self.check(&gate, at: 2.4)
        XCTAssertEqual(self.check(&gate, at: 2.7), "0 1 2 7")
    }

    func testAMovingPictureLosesNothingOnTheOrdinarySchedule() {
        var gate = self.openGate(through: 2), shown: [String] = [], largest = 0, waiting = 0
        for millisecond in stride(from: 2000, through: 62000, by: 1) {
            let time = Double(millisecond) / 1000
            if millisecond % 200 == 0 {
                gate.hold("\(millisecond / 200)", at: self.time(time))
                waiting += 1
                largest = max(largest, waiting)
            }
            if millisecond % 253 == 0 {
                let answer = self.check(&gate, at: time, lasting: 0.011)
                XCTAssertNotEqual(answer, "lost")
                if answer != "wait", answer != "lost" {
                    shown += answer.split(separator: " ").map(String.init)
                    waiting -= answer.split(separator: " ").count
                }
            }
        }
        XCTAssertEqual(largest, Gate.capacity)
        XCTAssertEqual(shown, (10..<(10 + shown.count)).map(String.init))
        XCTAssertGreaterThan(shown.count, 295)
    }

    /// The switches of the trials in Chrome: the title runs 20–100 ms ahead of the picture, when leaving and when coming back.
    func testNoPictureOfAnotherTabLeavesInAnySequenceOfTheTrials() {
        let trials: [[Double]] = [
            Array(repeating: 1.5, count: 6) + Array(repeating: 0.12, count: 4),
            [1.5, 1.5, 1.5] + Array(repeating: 0.08, count: 14),
            [0.03, 0.3, 0.45, 0.55, 0.9, 0.25, 0.26, 2.2, 0.05],
        ]
        var other = 0
        for (number, trial) in trials.enumerated() {
            for lag in [0.02, 0.06, 0.1] {
                for late in [0, 0.09, 0.2] {
                    for stay in [0.3, 0.8, 1.9, 2.6] {
                        var browser = Browser(trial: trial, stay: stay, lag: lag, noticeDelay: late)
                        browser.run()
                        let label = "trial \(number), lag \(lag), late \(late), stay \(stay)"
                        XCTAssertEqual(browser.shown.filter { $0 == "other" }.count, 0, label)
                        other += browser.taken.filter { $0 == "other" }.count
                        if stay > 1.5 { XCTAssertGreaterThan(browser.shown.count, trial.count, label) }
                    }
                }
            }
        }
        XCTAssertGreaterThan(other, 0, "Nothing had to be kept back")
    }

    /// A picture every 50 ms, a check four times a second and after each new title.
    private struct Browser {
        private let end: Int
        private var other: [Range<Int>] = []
        private let lag: Int
        private let noticeDelay: Int
        private(set) var shown: [String] = []
        private(set) var taken: [String] = []

        init(trial: [Double], stay: Double, lag: Double, noticeDelay: Double) {
            var time = 3000
            for length in trial {
                self.other.append(time..<(time + Int(length * 1000)))
                time += Int((length + stay) * 1000)
            }
            self.end = time + 3000
            self.lag = Int(lag * 1000)
            self.noticeDelay = Int(noticeDelay * 1000)
        }

        mutating func run() {
            var gate = Gate(), isOpen = false, nextCheck = 0
            let changes = Set(self.other.flatMap { [$0.lowerBound + self.noticeDelay, $0.upperBound + self.noticeDelay] })
            for now in 0..<self.end {
                let time = CMTime(value: CMTimeValue(now), timescale: 1000)
                if isOpen, now % 50 == 0 {
                    let picture = self.isOther(at: now - self.lag) ? "other" : "call"
                    self.taken.append(picture)
                    gate.hold(picture, at: time)
                }
                if changes.contains(now) { gate.noteChange(at: time, isTitle: true) }
                guard changes.contains(now) || now >= nextCheck else { continue }
                nextCheck = now + 250
                let reading = self.isOther(at: now) ? MeetingCallPageReading.elsewhere : page
                switch gate.accept(.init(reading: reading, begunAt: time, endedAt: time + CMTime(value: 11, timescale: 1000))) {
                case .wait: break
                case .lost: isOpen = false
                case let .release(pictures): self.shown += pictures.map(\.picture)
                }
                if gate.readyPlace != nil { isOpen = true }
            }
        }

        private func isOther(at time: Int) -> Bool { self.other.contains { $0.contains(time) } }
    }

    private func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 1000) }

    private func openGate(through end: Double) -> Gate {
        var gate = Gate()
        for step in stride(from: end - 1, through: end, by: 0.25) { _ = self.check(&gate, at: step) }
        XCTAssertNotNil(gate.readyPlace)
        return gate
    }

    private func check(_ gate: inout Gate, _ reading: MeetingCallPageReading = page, at begun: Double, lasting: Double = 0) -> String {
        switch gate.accept(.init(reading: reading, begunAt: self.time(begun), endedAt: self.time(begun + lasting))) {
        case .wait: "wait"
        case .lost: "lost"
        case let .release(pictures): pictures.map(\.picture).joined(separator: " ")
        }
    }
}
