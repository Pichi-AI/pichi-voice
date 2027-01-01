import AppKit
import Combine
@testable import FluidVoice_Debug
import QuartzCore
import XCTest

@MainActor
final class BottomOverlayIdleTests: XCTestCase {
    private func eventually(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testOverlayCommitHandlersKeepTheirOrderAndTheExistingCompletion() async throws {
        var calls = [String]()
        CATransaction.begin()
        CATransaction.setCompletionBlock { calls.append("owner") }
        CATransaction.appendCompletionBlock { calls.append("panel") }
        CATransaction.begin()
        CATransaction.appendCompletionBlock { calls.append("manager") }
        CATransaction.commit()
        CATransaction.appendCompletionBlock { calls.append("menu") }
        XCTAssertTrue(calls.isEmpty)
        CATransaction.commit()
        CATransaction.flush()
        try await self.eventually { calls.count >= 4 }
        XCTAssertEqual(calls.filter { $0 != "owner" }, ["panel", "manager", "menu"])
        XCTAssertEqual(calls.filter { $0 == "owner" }.count, 1)
    }

    func testOnlyPresentedPanelFollowsTheSharedCountdown() {
        let state = NotchContentState.shared
        let previousMode = state.mode
        let previousArmed = state.isAutoSendArmed
        let previousIndicator = state.spokenSendIndicatorState
        let previousPresentation = state.isBottomOverlayPresented
        defer {
            state.setBottomOverlayPresented(previousPresentation)
            state.setSpokenSendIndicatorState(previousIndicator)
            state.isAutoSendArmed = previousArmed
            state.mode = previousMode
        }
        state.mode = .dictation
        state.isAutoSendArmed = false
        state.setBottomOverlayPresented(false)
        state.setSpokenSendIndicatorState(.countingDown)
        XCTAssertEqual(state.bottomOverlaySendIndicatorState(spokenSendEnabled: true), .hidden)
        XCTAssertEqual(state.sendIndicatorState(spokenSendEnabled: true), .countingDown)
        state.setBottomOverlayPresented(true)
        XCTAssertEqual(state.bottomOverlaySendIndicatorState(spokenSendEnabled: true), .countingDown)
        XCTAssertEqual(state.bottomOverlaySendIndicatorState(spokenSendEnabled: false), .hidden)
        state.isAutoSendArmed = true
        XCTAssertEqual(state.bottomOverlaySendIndicatorState(spokenSendEnabled: false), .countingDown)
        state.setBottomOverlayPresented(false)
        XCTAssertEqual(state.bottomOverlaySendIndicatorState(spokenSendEnabled: false), .hidden)
        XCTAssertEqual(state.sendIndicatorState(spokenSendEnabled: false), .countingDown)
    }

    /// A later animation in the same run-loop pass can last the rest of the app's lifetime.
    /// The overlay must stop working and give clicks back while that animation is still running.
    func testImmediateHideReleasesPanelAndManagerBeforeUnrelatedAnimationEnds() async throws {
        let settings = SettingsStore.shared
        let previousPosition = settings.overlayPosition
        let manager = NotchOverlayManager.shared
        let controller = BottomOverlayWindowController.shared
        let state = NotchContentState.shared
        let decoration = CALayer()
        defer {
            decoration.removeAllAnimations()
            decoration.removeFromSuperlayer()
            if manager.isBottomOverlayVisible { manager.hideImmediately() }
            settings.overlayPosition = previousPosition
        }
        settings.overlayPosition = .bottom
        manager.show(audioLevelPublisher: Just(CGFloat.zero).eraseToAnyPublisher(), mode: .dictation)
        let host = try XCTUnwrap(controller.contentViewForTests)
        let panel = try XCTUnwrap(host.window)
        let root = try XCTUnwrap(host.layer)
        root.addSublayer(decoration)
        state.setSpokenSendIndicatorState(.countingDown)
        XCTAssertTrue(state.isBottomOverlayPresented)
        XCTAssertFalse(panel.ignoresMouseEvents)
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = 0.5
        animation.toValue = 1
        animation.duration = 60
        CATransaction.begin()
        manager.hideImmediately()
        decoration.add(animation, forKey: "unrelated")
        CATransaction.commit()
        CATransaction.flush()

        XCTAssertTrue(controller.isVisuallyHiddenForTests)
        try await self.eventually {
            !state.isBottomOverlayPresented && state.spokenSendIndicatorState == .hidden && panel.ignoresMouseEvents
        }
        XCTAssertNotNil(decoration.animation(forKey: "unrelated"))
        XCTAssertFalse(state.isBottomOverlayPresented)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertEqual(state.spokenSendIndicatorState, .hidden)
    }

    func testDeferredHideCannotClearARecordingRestartedInTheSameTurn() async throws {
        let settings = SettingsStore.shared
        let previousPosition = settings.overlayPosition
        let manager = NotchOverlayManager.shared
        let controller = BottomOverlayWindowController.shared
        let state = NotchContentState.shared
        defer {
            if manager.isBottomOverlayVisible { manager.hideImmediately() }
            settings.overlayPosition = previousPosition
        }
        settings.overlayPosition = .bottom
        let levels = Just(CGFloat.zero).eraseToAnyPublisher()
        manager.show(audioLevelPublisher: levels, mode: .dictation)
        manager.hideImmediately()
        var didRunCleanup = false
        CATransaction.appendCompletionBlock { didRunCleanup = true }
        manager.show(audioLevelPublisher: levels, mode: .dictation)
        state.setSpokenSendIndicatorState(.detected)
        let panel = try XCTUnwrap(controller.contentViewForTests?.window)
        try await self.eventually { didRunCleanup }
        XCTAssertTrue(didRunCleanup)
        XCTAssertTrue(state.isBottomOverlayPresented)
        XCTAssertEqual(state.spokenSendIndicatorState, .detected)
        XCTAssertFalse(controller.isVisuallyHiddenForTests)
        XCTAssertFalse(panel.ignoresMouseEvents)
        manager.hideImmediately()
        try await self.eventually { !state.isBottomOverlayPresented && panel.ignoresMouseEvents }
        XCTAssertFalse(state.isBottomOverlayPresented)
        XCTAssertEqual(state.spokenSendIndicatorState, .hidden)
    }
}
