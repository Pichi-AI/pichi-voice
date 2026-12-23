@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: Fast mode uses more battery and may bring a large download, so it asks first. The question says which of the
/// two cases this is, and only its own button turns the mode on.
@MainActor
final class CohereFastModeConfirmationTests: XCTestCase {
    private final class Question: ObservableObject {
        @Published var offer: CohereFastModeOffer?
        var cancelled = 0
        var accepted: [CohereFastModeOffer] = []
    }

    private struct Page: View {
        @ObservedObject var question: Question

        var body: some View {
            Color.clear.cohereFastModeConfirmation(self.$question.offer, cancel: { self.question.cancelled += 1 }) {
                self.question.accepted.append($0)
            }
        }
    }

    private let question = Question()
    private var host: PichiMeetingUIHost!

    override func setUp() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        self.host = PichiMeetingUIHost(Page(question: self.question), size: NSSize(width: 900, height: 700))
    }

    override func tearDown() async throws {
        self.question.offer = nil
        await self.host.settle(timeout: 2) { self.host.window.attachedSheet == nil }
        self.host.close()
    }

    private func offer(bytes: Int64?) -> CohereFastModeOffer {
        CohereFastModeOffer(model: .cohereV2Nano, selection: .gigaam, saved: nil, bytes: bytes)
    }

    /// Opens the question, presses the button in it and waits until the question is gone.
    private func answer(_ offer: CohereFastModeOffer, with button: String, expecting words: [String]) async throws {
        self.question.offer = offer
        let opened = await self.host.openedWindow()
        let view = try XCTUnwrap(opened?.contentView, "The question opens")
        await self.host.settle(timeout: 5) { !AccessibilityTree.elements(labelled: button, under: view).isEmpty }
        let texts = AccessibilityTree.texts(under: view)
        for word in words { XCTAssertTrue(texts.contains(word), "The question does not say \(word): \(texts.sorted())") }
        AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.elements(labelled: button, under: view).first))
        await self.host.settle(timeout: 5) { self.question.offer == nil && self.host.window.attachedSheet == nil }
    }

    func testCancelLeavesFastModeOff() async throws {
        let offer = self.offer(bytes: 1_500_000_000)
        try await self.answer(offer, with: "Cancel", expecting: ["Turn on Fast mode?", "Extra download", offer.downloadSize])
        XCTAssertNil(self.question.offer)
        XCTAssertEqual(self.question.cancelled, 1)
        XCTAssertEqual(self.question.accepted, [], "Nothing is downloaded without a yes")
    }

    func testAYesHandsOverTheOfferThatWasShown() async throws {
        let downloaded = self.offer(bytes: 1_500_000_000)
        try await self.answer(downloaded, with: "Download & Activate", expecting: ["Extra download"])
        await self.host.settle(timeout: 5) { !self.question.accepted.isEmpty }
        XCTAssertEqual(self.question.accepted, [downloaded])

        let present = self.offer(bytes: nil)
        try await self.answer(present, with: "Activate", expecting: ["Model files", "Already on this Mac"])
        await self.host.settle(timeout: 5) { self.question.accepted.count == 2 }
        XCTAssertEqual(self.question.accepted, [downloaded, present])
        XCTAssertEqual(self.question.cancelled, 0)
    }
}
