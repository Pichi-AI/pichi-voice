import os
@testable import PichiVoiceMobile
import UIKit
import XCTest

/// The recognizer may use the GPU only while the app is on screen. iOS says when that ends.
@MainActor
final class MobileScreenTimeTests: XCTestCase {
    private let center = NotificationCenter()

    private func post(_ name: Notification.Name) { self.center.post(name: name, object: nil) }

    func testEachTimeOnScreenHasItsOwnNumber() async throws {
        let time = PichiScreenTime(center: self.center, isActive: { false })
        XCTAssertNil(time.current)
        self.post(UIApplication.didBecomeActiveNotification)
        let first = try XCTUnwrap(time.current)
        self.post(UIApplication.didBecomeActiveNotification)
        XCTAssertEqual(time.current, first, "Nothing ended in between")
        self.post(UIApplication.willResignActiveNotification)
        XCTAssertNil(time.current)
        self.post(UIApplication.didBecomeActiveNotification)
        XCTAssertNotNil(time.current)
        XCTAssertNotEqual(time.current, first, "A reader sees that the app was away")
    }

    func testAnAppThatIsAlreadyOnScreenCounts() async throws {
        let time = PichiScreenTime(center: self.center, isActive: { true })
        for _ in 0..<100 where time.current == nil { await Task.yield() }
        XCTAssertNotNil(time.current)
    }

    func testOnlyTheBackgroundGivesTheMemoryBackAndAFinishedActionIsForgotten() async throws {
        let time = PichiScreenTime(center: self.center, isActive: { false })
        let runs = OSAllocatedUnfairLock(initialState: 0)
        time.atEnd { runs.withLock { $0 += 1; return $0 < 2 } }
        self.post(UIApplication.didBecomeActiveNotification)
        self.post(UIApplication.willResignActiveNotification)
        XCTAssertEqual(runs.withLock { $0 }, 0, "Control Center is no reason")
        for _ in 0..<4 { self.post(UIApplication.didEnterBackgroundNotification) }
        XCTAssertEqual(runs.withLock { $0 }, 2)
    }

    func testAShortageOfMemoryGivesItBackOnScreenToo() async throws {
        let time = PichiScreenTime(center: self.center, isActive: { false })
        let runs = OSAllocatedUnfairLock(initialState: 0)
        time.atEnd { runs.withLock { $0 += 1 }; return true }
        self.post(UIApplication.didBecomeActiveNotification)
        self.post(UIApplication.didReceiveMemoryWarningNotification)
        XCTAssertEqual(runs.withLock { $0 }, 1)
        XCTAssertNotNil(time.current)
    }
}
