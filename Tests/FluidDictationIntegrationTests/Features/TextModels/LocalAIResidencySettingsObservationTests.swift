import Combine
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// The residency controller owns the settings observation that refreshes its route.
/// Profile retirement replaces the controller, so the observation must end with it:
/// profile switches must not multiply subscriptions or let a queued change reach it.
@MainActor
final class LocalAIResidencySettingsObservationTests: XCTestCase {
    private let subject = PassthroughSubject<Void, Never>()
    private var subscribers = 0

    /// A long-lived settings stream, debounced on the main thread like the app composition.
    private var changes: AnyPublisher<Void, Never> {
        self.subject
            .handleEvents(receiveSubscription: { [weak self] _ in self?.subscribers += 1 },
                          receiveCancel: { [weak self] in self?.subscribers -= 1 })
            .debounce(for: .milliseconds(20), scheduler: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    private func route(_ model: String) -> DictationProviderRoute {
        .init(providerID: "fixture", providerKey: "fixture", baseURL: "http://localhost:11434/v1", model: model, apiKey: "")
    }

    private func eventually(_ message: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail(message)
                return
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    /// Long enough for a debounced change to reach a subscriber that still exists.
    /// Used only to show that nothing happens; progress is awaited by its own signal.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(150)) }

    func testEachControllerOwnsOneObservationThatEndsWithIt() async throws {
        var reads = 0
        var reconciles = 0
        for cycle in 0..<6 {
            // With no selected route each reconciliation ends by asking whether it may warm.
            var controller: LocalAIModelResidencyController? = LocalAIModelResidencyController(dependencies: .init(
                selectedRoute: { reads += 1; return nil }, canWarm: { reconciles += 1; return false },
                warm: { _ in }, isReady: { _ in false }, release: { _ in true },
                changes: self.changes
            ), policy: LocalAIModelResidencyPolicy())
            weak let retired = controller
            let started = reconciles
            controller?.start()
            controller?.start()
            XCTAssertEqual(self.subscribers, 1, "A started controller owns exactly one settings observation, cycle \(cycle)")
            // The start reconciliation finishes first, so only the settings change can read again.
            try await self.eventually("The start reconciliation finished, cycle \(cycle)") { reconciles == started + 1 }
            let before = reads
            self.subject.send(())
            try await self.eventually("A settings change reconciles the current controller, cycle \(cycle)") {
                reads > before && reconciles == started + 2
            }
            await controller?.shutdown()
            XCTAssertEqual(self.subscribers, 0, "Retirement ends the settings observation, cycle \(cycle)")
            controller = nil
            try await self.eventually("A retired controller is released after its joined shutdown, cycle \(cycle)") { retired == nil }
        }
        let afterRetirement = reads
        self.subject.send(())
        try await self.settle()
        XCTAssertEqual(reads, afterRetirement, "No retired controller observes later settings changes")
    }

    func testQueuedChangeCannotReachARetiredController() async throws {
        var reads = 0
        var reconciles = 0
        let controller = LocalAIModelResidencyController(dependencies: .init(
            selectedRoute: { reads += 1; return nil }, canWarm: { reconciles += 1; return false },
            warm: { _ in }, isReady: { _ in false }, release: { _ in true },
            changes: self.changes
        ), policy: LocalAIModelResidencyPolicy())
        controller.start()
        try await self.eventually("The start reconciliation finished") { reconciles == 1 }
        let before = reads
        self.subject.send(())
        await controller.shutdown()
        try await self.settle()
        XCTAssertEqual(reads, before, "Retirement cancels a pending debounced change")
        XCTAssertEqual(reconciles, 1)
        XCTAssertEqual(self.subscribers, 0)
    }

    func testObservationEndsBeforeShutdownJoinsItsHandback() async throws {
        let selected = self.route("fixture")
        var reads = 0
        var warms = 0
        var handback: CheckedContinuation<Void, Never>?
        let controller = LocalAIModelResidencyController(dependencies: .init(
            selectedRoute: { reads += 1; return selected }, canWarm: { true },
            warm: { _ in warms += 1 }, isReady: { _ in true }, release: { _ in true },
            releaseForTermination: { _ in
                await withCheckedContinuation { handback = $0 }
                return true
            },
            changes: self.changes
        ), policy: LocalAIModelResidencyPolicy())
        controller.start()
        try await self.eventually("The selected route warmed once") { warms == 1 && !controller.hasPendingOperation }
        let retirement = Task { await controller.shutdown() }
        try await self.eventually("Shutdown reached its termination handback") { handback != nil }
        XCTAssertEqual(self.subscribers, 0, "The settings observation ends before shutdown joins its owned work")
        let before = reads
        self.subject.send(())
        try await self.settle()
        XCTAssertEqual(reads, before, "No settings change enters a controller while its shutdown is held")
        handback?.resume()
        await retirement.value
    }

    func testObservationDoesNotKeepAReleasedControllerAlive() async throws {
        var controller: LocalAIModelResidencyController? = LocalAIModelResidencyController(dependencies: .init(
            selectedRoute: { nil }, canWarm: { false },
            warm: { _ in }, isReady: { _ in false }, release: { _ in true },
            sleep: { _ in throw CancellationError() },
            changes: self.changes
        ), policy: LocalAIModelResidencyPolicy())
        weak let released = controller
        controller?.start()
        XCTAssertEqual(self.subscribers, 1)
        controller = nil
        try await self.eventually("The long-lived settings stream must not retain its controller") { released == nil }
        XCTAssertEqual(self.subscribers, 0, "Releasing a controller cancels its settings observation")
    }
}
