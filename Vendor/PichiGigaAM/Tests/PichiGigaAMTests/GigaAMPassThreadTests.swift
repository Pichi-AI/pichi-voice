import Foundation
import XCTest
@testable import PichiGigaAM

/// iOS counts processor time per thread, so the thread that asks for a pass must not pay for it.
final class GigaAMPassThreadTests: XCTestCase {
    private enum Failure: Error, Equatable { case pass }

    func testThePassReturnsItsResultAndItsError() throws {
        XCTAssertEqual(try GigaAMPassThread.run { [1, 2, 3] }, [1, 2, 3])
        XCTAssertNil(try GigaAMPassThread.run { () -> Int? in nil })
        XCTAssertThrowsError(try GigaAMPassThread.run { () throws -> Int in throw Failure.pass }) {
            XCTAssertEqual($0 as? Failure, .pass)
        }
    }

    func testTheCallerDoesNotSpendTheProcessorTimeOfThePass() throws {
        let caller = pthread_self(), before = Self.threadSeconds()
        let spent = try (0..<3).map { _ in
            try GigaAMPassThread.run { () -> Double in
                XCTAssertEqual(pthread_equal(caller, pthread_self()), 0)
                let start = Self.threadSeconds()
                XCTAssertLessThan(start, 0.05, "every pass begins with a new count")
                while Self.threadSeconds() - start < 0.1 {}
                return Self.threadSeconds()
            }
        }
        XCTAssertTrue(spent.allSatisfy { $0 >= 0.1 })
        XCTAssertLessThan(Self.threadSeconds() - before, 0.1, "three passes took 0.3 s")
    }

    func testThePassKeepsThePriorityOfTheCaller() throws {
        for quality in [DispatchQoS.QoSClass.userInitiated, .utility] {
            let done = expectation(description: "\(quality)")
            DispatchQueue.global(qos: quality).async {
                let own = qos_class_self()
                XCTAssertEqual(try? GigaAMPassThread.run { qos_class_self() }.rawValue, own.rawValue)
                done.fulfill()
            }
            wait(for: [done], timeout: 5)
        }
    }

    func testTheEngineHasRoomOnTheStack() throws {
        let bytes = try GigaAMPassThread.run { pthread_get_stacksize_np(pthread_self()) }
        XCTAssertGreaterThanOrEqual(bytes, 1_024 * 1_024)
    }

    private static func threadSeconds() -> Double {
        var time = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
    }
}
