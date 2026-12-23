@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: the panel of the summary with sources as a person meets it: an address it refuses, the choices of a local model,
/// and a saved summary that stays while the next attempt runs, is cancelled and fails. A port that never answers stands in
/// for the model.
@MainActor
final class PichiMeetingSummaryPanelTests: XCTestCase {
    private static let address = "PichiMeetingSummaryBaseURL"
    private static let language = "PichiMeetingSummaryLanguage"
    private static let keys = [address, language, "PichiMeetingSummaryMode", "PichiMeetingSummaryModelID", "PichiMeetingSummaryTimeBudget"]

    private var profile: PichiMeetingGuestProfile?
    private var choices: PichiDefaultsSnapshot?
    private var host: PichiMeetingUIHost?
    private var savedMeeting: MeetingSessionID?

    override func setUp() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        self.choices = PichiDefaultsSnapshot(.standard, keys: Self.keys)
        Self.keys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        UserDefaults.standard.set("fixture-model", forKey: "PichiMeetingSummaryModelID")
        self.profile = try PichiMeetingGuestProfile()
    }

    override func tearDown() async throws {
        self.host?.close()
        if let savedMeeting { try? await MeetingSessionStore.shared.delete(id: savedMeeting) }
        self.profile?.restore()
        self.choices?.restore()
    }

    private func show(_ session: MeetingSession?, address: String, asr: ASRService? = nil) -> PichiMeetingUIHost {
        UserDefaults.standard.set(address, forKey: Self.address)
        let host = PichiMeetingUIHost(PichiMeetingSummaryView(session: session, asrService: asr, isQuiescent: true).padding(),
                                      size: NSSize(width: 900, height: 1200))
        self.host = host
        return host
    }

    private func says(_ words: String, in host: PichiMeetingUIHost) -> Bool {
        AccessibilityTree.texts(under: host.view).contains { $0.contains(words) }
    }

    private func expect(_ words: String, in host: PichiMeetingUIHost, line: UInt = #line) async {
        let isSaid = await host.settle(timeout: 8) { self.says(words, in: host) }
        XCTAssertTrue(isSaid, "The panel does not say \(words): \(AccessibilityTree.texts(under: host.view).sorted())", line: line)
    }

    private func isEnabled(_ name: String, in host: PichiMeetingUIHost) -> Bool? {
        AccessibilityTree.elements(labelled: AppLocalization.text(name), under: host.view).first.flatMap(AccessibilityTree.isEnabled)
    }

    private func press(_ name: String, in host: PichiMeetingUIHost, line: UInt = #line) async {
        await host.settle(timeout: 10) { self.isEnabled(name, in: host) == true }
        XCTAssertEqual(self.isEnabled(name, in: host), true, "\(name) can be pressed", line: line)
        await host.press(AppLocalization.text(name), line: line)
    }

    /// The items of a drop-down below its name, and what `choose` picks among them.
    private func items(of name: String, in host: PichiMeetingUIHost, choose: @escaping ([NSMenuItem]) -> Int? = { _ in nil }) async throws -> [String] {
        let title = AppLocalization.text(name)
        func menu() -> NSObject? { AccessibilityTree.menus(under: host.view).first { $0.name == title }?.menu }
        await host.settle(timeout: 8) { menu() != nil }
        let frame = host.window.convertFromScreen(AccessibilityTree.frame(of: try XCTUnwrap(menu(), "No \(title)\n\(host.dump())")))
        let titles = try XCTUnwrap(host.chooseFromMenu(at: NSPoint(x: frame.midX, y: frame.midY), choose: choose), "\(title) does not open")
        return titles.filter { $0 != title }
    }

    func testAnAddressOutsideThisMacIsRefusedAndTheChoicesOpen() async throws {
        let host = self.show(nil, address: "https://models.example.invalid/v1")
        await self.expect(PichiMeetingSummaryError.localEndpointRequired.localizedDescription, in: host)
        await self.expect(AppLocalization.text("Refresh models"), in: host)
        XCTAssertEqual(self.isEnabled("Generate summary", in: host), false, "Nothing leaves this Mac")

        let languages = try await self.items(of: "Summary language", in: host) { items in items.firstIndex { $0.title == "English" } }
        XCTAssertEqual(languages, ["Русский", "English", AppLocalization.text("Transcript language")])
        let isKept = await host.settle(timeout: 2) { UserDefaults.standard.string(forKey: Self.language) == "en" }
        XCTAssertTrue(isKept)
    }

    func testASavedSummaryStaysWhileTheNextAttemptRunsIsCancelledAndFails() async throws {
        let port = try SilentPort()
        defer { port.close() }
        let recorded = PichiMeetingUIFixtures.withFinalizedAudio(PichiMeetingUIFixtures.session("Planning", state: .completed))
        var session = PichiMeetingUIFixtures.withTranscript(recorded)
        session.profileOwnership = .guest
        session.transcriptCoverageGaps = [MeetingTranscriptCoverageGap(trackID: session.transcriptSegments[0].sourceTrackID,
                                                                      start: 8, end: 12, reason: .processingFailed)]
        let store = MeetingSessionStore.shared
        try await store.create(session)
        self.savedMeeting = session.id
        UserDefaults.standard.set(port.address, forKey: Self.address)
        try await self.save("The team starts at once.", for: session)
        let asr = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        asr.meetingModelParticipantsForTesting = []

        let host = self.show(session, address: port.address, asr: asr)
        await self.expect("The team starts at once.", in: host)
        await self.expect(AppLocalization.text("The transcript has gaps. Conclusions cover only the captured speech."), in: host)

        await self.press("Regenerate", in: host)
        await self.press("Cancel", in: host)
        await host.settle(timeout: 10) { self.isEnabled("Regenerate", in: host) == true }
        let controller = AppServices.shared.meetingSummaryController(for: session.id)
        XCTAssertNil(controller.error, "Cancelling is no failure")
        XCTAssertTrue(self.says("The team starts at once.", in: host))

        port.close()
        await self.press("Regenerate", in: host)
        await host.settle(timeout: 15) { controller.error != nil }
        await self.expect(try XCTUnwrap(controller.error, "Nobody answers any more"), in: host)
        XCTAssertTrue(self.says("The team starts at once.", in: host), "The last good summary stays")
        // The app keeps a failure until the next attempt, so take it back.
        await controller.refresh(session: nil, configuration: nil)
    }

    private func save(_ point: String, for session: MeetingSession) async throws {
        let configuration = try PichiMeetingSummarySettings().configuration(sessionLanguage: "en")
        let evidence = [PichiMeetingSummaryEvidence(segmentID: session.transcriptSegments[1].id, quote: "Let us start.")]
        let document = PichiMeetingSummaryDocument(summary: [.init(text: point, evidence: evidence)], decisions: [], actions: [], openQuestions: [])
        let artifact = PichiMeetingSummaryArtifact(version: 6, transcriptHash: PichiMeetingSummaryInput.fingerprint(session),
                                                  configurationIdentity: configuration.cacheIdentity, generatedAt: Date(), document: document,
                                                  baseConfigurationIdentity: configuration.baseCacheIdentity)
        let directory = try await MeetingSessionStore.shared.existingSessionDirectory(for: session.id)
        try JSONEncoder().encode(artifact).write(to: XCTUnwrap(directory).appendingPathComponent("pichi-meeting-summary.json"))
    }
}

/// A port of this Mac that takes connections and never answers.
private final class SilentPort {
    let address: String
    private var descriptor: Int32

    init() throws {
        self.descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var place = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        place.sin_len = UInt8(size)
        place.sin_family = sa_family_t(AF_INET)
        place.sin_addr.s_addr = inet_addr("127.0.0.1")
        let descriptor = self.descriptor
        let isListening = withUnsafeMutablePointer(to: &place) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, size) == 0 && listen(descriptor, 8) == 0 && getsockname(descriptor, $0, &size) == 0
            }
        }
        self.address = "http://127.0.0.1:\(UInt16(bigEndian: place.sin_port))/v1"
        guard isListening else { throw POSIXError(.EADDRNOTAVAIL) }
    }

    func close() {
        guard self.descriptor >= 0 else { return }
        Darwin.close(self.descriptor)
        self.descriptor = -1
    }
}
