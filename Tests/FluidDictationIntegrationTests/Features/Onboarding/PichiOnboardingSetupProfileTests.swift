@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: signing in or out while the first-run setup loads its model. The admitted work is joined, nothing is
/// activated for the profile that left, and the setup opens again only for the new profile.
@MainActor
final class PichiOnboardingSetupProfileTests: XCTestCase {
    @MainActor
    private final class Setup {
        var loadContinuation: CheckedContinuation<Void, Never>?
        var progressCallback: (@Sendable (OnboardingAISetupController.Progress) async -> Void)?
        var readCount = 0

        func controller() -> OnboardingAISetupController {
            OnboardingAISetupController(dependencies: .init(
                recommend: {
                    self.readCount += 1
                    return .init(id: "fluid-1.1-ripple", name: "Ripple", byteCount: 100, installed: false)
                },
                prepare: { _, progress in
                    self.progressCallback = progress
                    await progress(.init(fraction: 0.5, status: "Downloading", bytes: "50 of 100"))
                },
                load: { _ in await withCheckedContinuation { self.loadContinuation = $0 } },
                readPendingDownload: { false },
                writePendingDownload: { _ in }
            ))
        }
    }

    private func waitUntil(_ what: String, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw WaitError.timedOut(what) }
            await Task.yield()
        }
    }

    private enum WaitError: Error { case timedOut(String) }

    func testProfileTransitionJoinsTheLoaderAndClosesTheSetupUntilTheNewProfile() async throws {
        let setup = Setup()
        let controller = setup.controller()
        controller.refresh()
        try await self.waitUntil("the offer") { controller.phase == .offered }
        controller.enable { _ in XCTFail("A retired profile must not activate") }
        try await self.waitUntil("the loader") { setup.loadContinuation != nil }

        var joined = false
        let join = Task { await controller.prepareForPrivateProfileTransition(); joined = true }
        try await self.waitUntil("the cancellation") { controller.phase == .cancelling }
        XCTAssertFalse(joined, "The transition must join the admitted loader")
        controller.refresh()
        controller.prefetch()
        controller.enable { _ in XCTFail("The transition must close setup admission") }
        XCTAssertFalse(controller.canEnable)
        setup.loadContinuation?.resume()
        await join.value
        XCTAssertTrue(joined)
        XCTAssertNil(controller.model)

        let previousReads = setup.readCount
        controller.refresh()
        XCTAssertEqual(setup.readCount, previousReads, "The setup stays closed until a profile is selected")
        await setup.progressCallback?(.init(fraction: 0.9, status: "retired", bytes: nil))
        XCTAssertNil(controller.progress)

        controller.privateProfileDidChange()
        controller.refresh()
        try await self.waitUntil("the offer of the new profile") { controller.phase == .offered }
        XCTAssertEqual(setup.readCount, previousReads + 1, "The new profile prepares on its own")
    }
}
