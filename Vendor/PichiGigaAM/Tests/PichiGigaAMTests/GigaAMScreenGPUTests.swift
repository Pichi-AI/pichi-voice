import Foundation
import os
@testable import PichiGigaAM
import XCTest

#if DEBUG
/// The GPU helps while the app is on screen. Whatever happens to it, the processor's words come out.
final class GigaAMScreenGPUTests: XCTestCase {
    private final class Stage: Sendable {
        let screen = OSAllocatedUnfairLock<Int?>(initialState: 1)
        let gpuPasses = OSAllocatedUnfairLock(initialState: 0)
        let cpuPasses = OSAllocatedUnfairLock(initialState: 0)
        let duringCPU = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let duringGPU = OSAllocatedUnfairLock<(@Sendable () throws -> Void)?>(initialState: nil)
    }

    private static let sound = [Float](repeating: 0.1, count: 3 * 16_000)

    private static func words(_ text: String) -> GigaAMTranscript {
        .init(text: text, confidence: 0, words: [.init(text: text, start: 1, end: 1.5, confidence: 0)],
              endOfUtteranceProbability: nil, processingDuration: 0)
    }

    private func runtime(_ stage: Stage, policy: GigaAMResourcePolicy? = nil, pays: Bool? = true) throws -> GigaAMRuntime {
        let policy = policy ?? .init(hasGPU: true, physicalMemory: 12_000_000_000, availableProcessMemory: 3_000_000_000,
                                     requiresBackgroundExecution: true, hasFastGPU: true)
        return try GigaAMRuntime(resources: { policy }, screen: { stage.screen.withLock { $0 } }, screenGPUPays: pays, screenInferenceForTesting: { _ in
            stage.gpuPasses.withLock { $0 += 1 }
            try stage.duringGPU.withLock { $0 }?()
            return Self.words("gpu")
        }, windowInferenceForTesting: { _, _ in
            stage.cpuPasses.withLock { $0 += 1 }
            stage.duringCPU.withLock { $0 }?()
            return Self.words("cpu")
        })
    }

    private func text(_ runtime: GigaAMRuntime, _ sound: [Float] = GigaAMScreenGPUTests.sound) async throws -> String {
        try await runtime.transcribe(sound).text
    }

    func testTheGPUWorksOnScreenAndTheProcessorOffScreen() async throws {
        let stage = Stage(), runtime = try self.runtime(stage)
        var text = try await self.text(runtime)
        XCTAssertEqual(text, "gpu")
        var status = await runtime.executionStatus
        XCTAssertEqual(status, .init(backend: .gpu))
        stage.screen.withLock { $0 = nil }
        text = try await self.text(runtime)
        XCTAssertEqual(text, "cpu")
        status = await runtime.executionStatus
        XCTAssertEqual(status, .init(backend: .cpu, fallbackReason: .backgroundExecution))
        stage.screen.withLock { $0 = 2 }
        text = try await self.text(runtime)
        XCTAssertEqual(text, "gpu")
        XCTAssertEqual(stage.cpuPasses.withLock { $0 }, 1)
    }

    func testAPassDuringWhichTheAppLeftTheScreenIsRepeatedOnTheProcessor() async throws {
        // Also when the app was back before the pass ended: the GPU may have been stopped in between.
        for after in [nil, 2] as [Int?] {
            let stage = Stage(), runtime = try self.runtime(stage)
            stage.duringGPU.withLock { $0 = { stage.screen.withLock { $0 = after } } }
            let text = try await self.text(runtime)
            XCTAssertEqual(text, "cpu")
            let work = await runtime.lastTranscriptionWork
            XCTAssertEqual(work.inferredWindows, 1, "The discarded pass does not count")
        }
    }

    func testNoGPUWorkStartsWhenTheAppLeftTheScreenWhileTheModelWasLoading() async throws {
        let stage = Stage(), runtime = try self.runtime(stage)
        await runtime.setDuringScreenGPULoadForTesting { stage.screen.withLock { $0 = nil } }
        let text = try await self.text(runtime)
        XCTAssertEqual(text, "cpu")
        XCTAssertEqual(stage.gpuPasses.withLock { $0 }, 0)
    }

    func testLeavingTheScreenIsReportedAtOnceAndTheGPUComesBack() async throws {
        let stage = Stage(), runtime = try self.runtime(stage)
        _ = try await self.text(runtime)
        stage.screen.withLock { $0 = nil }
        await runtime.leaveScreen()
        let status = await runtime.executionStatus
        XCTAssertEqual(status, .init(backend: .cpu, fallbackReason: .backgroundExecution))
        stage.screen.withLock { $0 = 2 }
        let text = try await self.text(runtime)
        XCTAssertEqual(text, "gpu")
    }

    func testAFailureUsesTheProcessorUntilTheAppComesBack() async throws {
        let stage = Stage(), runtime = try self.runtime(stage)
        stage.duringGPU.withLock { $0 = { throw GigaAMError.invalidOutput } }
        for _ in 0..<3 {
            let text = try await self.text(runtime)
            XCTAssertEqual(text, "cpu")
        }
        XCTAssertEqual(stage.gpuPasses.withLock { $0 }, 1, "It is not tried again at once")
        stage.duringGPU.withLock { $0 = nil }
        stage.screen.withLock { $0 = 2 }
        let text = try await self.text(runtime)
        XCTAssertEqual(text, "gpu")
    }

    func testACancelledPassIsNotRepeated() async throws {
        let stage = Stage(), runtime = try self.runtime(stage)
        stage.duringGPU.withLock { $0 = { throw CancellationError() } }
        do { _ = try await self.text(runtime); XCTFail("It has to end as cancelled") } catch is CancellationError {}
        XCTAssertEqual(stage.cpuPasses.withLock { $0 }, 0)
        stage.duringGPU.withLock { $0 = nil }
        let text = try await self.text(runtime)
        XCTAssertEqual(text, "gpu", "A cancelled pass says nothing against the GPU")
    }

    func testTheGPUTakesOverOnlyAfterItWasFasterOnTheSameSound() async throws {
        let stage = Stage(), runtime = try self.runtime(stage, pays: nil)
        stage.duringCPU.withLock { $0 = { Thread.sleep(forTimeInterval: 0.1) } }
        var text = try await self.text(runtime, [Float](repeating: 0.1, count: 25_600))
        XCTAssertEqual(text, "cpu")
        XCTAssertEqual(stage.gpuPasses.withLock { $0 }, 0, "A short piece says little about the speed")
        text = try await self.text(runtime)
        XCTAssertEqual(text, "cpu", "While both are compared, the processor's words count")
        let work = await runtime.lastTranscriptionWork
        XCTAssertEqual(work.inferredWindows, 1)
        let status = await runtime.executionStatus
        XCTAssertNotEqual(status?.backend, .gpu)
        text = try await self.text(runtime)
        XCTAssertEqual(text, "gpu")
        XCTAssertEqual(stage.cpuPasses.withLock { $0 }, 2)
    }

    func testAGPUThatIsNotFasterIsGivenUpAfterThreeComparisons() async throws {
        let stage = Stage(), runtime = try self.runtime(stage, pays: nil)
        stage.duringGPU.withLock { $0 = { Thread.sleep(forTimeInterval: 0.05) } }
        for pass in 1...5 {
            stage.screen.withLock { $0 = pass }
            let text = try await self.text(runtime)
            XCTAssertEqual(text, "cpu")
        }
        XCTAssertEqual(stage.gpuPasses.withLock { $0 }, 6)
        XCTAssertEqual(stage.cpuPasses.withLock { $0 }, 5)
    }

    func testAComparisonThatFailsOrLosesTheScreenKeepsTheProcessorsWords() async throws {
        for action in [{ _ in throw GigaAMError.invalidOutput }, { $0.screen.withLock { $0 = nil } }] as [@Sendable (Stage) throws -> Void] {
            let stage = Stage(), runtime = try self.runtime(stage, pays: nil)
            stage.duringGPU.withLock { $0 = { [unowned stage] in try action(stage) } }
            let text = try await self.text(runtime)
            XCTAssertEqual(text, "cpu")
            XCTAssertEqual(stage.cpuPasses.withLock { $0 }, 1)
        }
    }

    func testLongSoundAndUnfitDevicesStayOnTheProcessor() async throws {
        let stage = Stage(), runtime = try self.runtime(stage)
        _ = try await self.text(runtime, [Float](repeating: 0.1, count: 21 * 16_000))
        XCTAssertEqual(stage.gpuPasses.withLock { $0 }, 0, "The words of both engines are never mixed")
        func policy(memory: UInt64 = 12_000_000_000, free: UInt64 = 3_000_000_000, background: Bool = true, fast: Bool = true) -> GigaAMResourcePolicy {
            .init(hasGPU: true, physicalMemory: memory, availableProcessMemory: free, requiresBackgroundExecution: background, hasFastGPU: fast)
        }
        XCTAssertTrue(policy().admitsScreenGPU)
        for unfit in [policy(fast: false), policy(memory: 4_000_000_000), policy(free: 700_000_000), policy(background: false)] {
            XCTAssertFalse(unfit.admitsScreenGPU)
            let text = try await self.text(self.runtime(stage, policy: unfit))
            XCTAssertEqual(text, "cpu")
        }
        XCTAssertEqual(stage.gpuPasses.withLock { $0 }, 0)
    }
}
#endif
