@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: the template summary view keeps a running job's summary type for its meeting, Generate starts a
/// job through the verified provider it resolves at the click, and the summary format picker saves the
/// chosen workflow. Saved summaries are synthetic files in a temporary store; no provider is called.
@MainActor
final class PichiMeetingSummaryUITests: XCTestCase {
    private static let preferenceKeys = ["MeetingSummaryKind", "MeetingSummarySelection", "MeetingSummaryCustomPrompt",
                                         "MeetingSummaryThinksFirst"]
    private var preferences: PichiDefaultsSnapshot?
    private var workflow: PichiDefaultsSnapshot?
    private var profile: PichiMeetingGuestProfile?
    private var directory: URL?

    override func setUp() async throws {
        try await super.setUp()
        self.profile = try PichiMeetingGuestProfile()
        self.preferences = PichiDefaultsSnapshot(.standard, keys: Self.preferenceKeys)
        self.workflow = PichiDefaultsSnapshot(PrivateProfileDefaults.shared, keys: ["MeetingSummaryWorkflow"])
    }

    override func tearDown() async throws {
        let generation = AppServices.shared.meetingSummaryGeneration
        await self.waitUntil(timeout: 5) { !generation.isRunning }
        try? await generation.prepareForPrivateProfileTransition()
        self.preferences?.restore()
        self.workflow?.restore()
        self.profile?.restore()
        if let directory { try? FileManager.default.removeItem(at: directory) }
        try await super.tearDown()
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func savedSummary(_ text: String) -> MeetingSavedSummary {
        MeetingSavedSummary(transcriptHash: "synthetic", modelID: "synthetic-model", text: text,
                            providerID: "synthetic-provider", providerName: "Synthetic", configurationHash: "synthetic")
    }

    // MARK: - A point of the summary with sources

    private func summaryFacts(_ item: PichiMeetingSummaryItem, isAction: Bool = false, isQuestion: Bool = false,
                              language: PichiInterfaceLanguage = .english) -> String {
        let row = PichiMeetingSummaryItemRow(item: item, isAction: isAction, isQuestion: isQuestion, language: language) { _ in EmptyView() }
        return String(row.facts(AppTheme.light.palette).characters)
    }

    /// A point says what the meeting stated, on one line, and nothing about what it left out.
    func testASummaryPointNamesOnlyWhatTheMeetingStated() {
        let evidence = [PichiMeetingSummaryEvidence(segmentID: UUID(), quote: "Synthetic")]
        var task = PichiMeetingSummaryItem(text: "Send the report", evidence: evidence, urgency: .unspecified)
        XCTAssertEqual(self.summaryFacts(task, isAction: true), "", "No status, urgency, owner or date was stated")
        XCTAssertEqual(self.summaryFacts(task, isQuestion: true), "", "The section already says that it is a question")
        task.status = .agreed
        task.owner = "Ada"
        task.deadline = "Friday"
        XCTAssertEqual(self.summaryFacts(task, isAction: true), "Status: Agreed · Owner: Ada · Due: Friday")
        XCTAssertEqual(self.summaryFacts(task, isAction: true, language: .russian), "Статус: Согласована · Ответственный: Ada · Срок: Friday")
        task.urgency = .urgent
        task.superseded = true
        XCTAssertEqual(self.summaryFacts(task, isAction: true), "Updated later · Urgency: Urgent · Owner: Ada · Due: Friday",
                       "A replaced task does not advertise its old status")
        task.status = .completed
        XCTAssertTrue(self.summaryFacts(task, isAction: true).hasPrefix("Completed later · "))
        XCTAssertEqual(self.summaryFacts(.init(text: "When?", evidence: evidence, resolved: true), isQuestion: true), "Answered later")
    }

    /// The sources open and close from the button beside the text; closed, they take no line of their own.
    func testTheSourcesOfASummaryPointOpenFromItsButton() async throws {
        final class Shown { var quotes: Set<String> = [] }
        let evidence = [PichiMeetingSummaryEvidence(segmentID: UUID(), quote: "First quote"),
                        PichiMeetingSummaryEvidence(segmentID: UUID(), quote: "Second quote")]
        for dark in [false, true] {
            let shown = Shown()
            func row(_ source: @escaping (PichiMeetingSummaryEvidence) -> Text) -> some View {
                PichiMeetingSummaryItemRow(item: .init(text: "Point", evidence: evidence), language: .english, source: source)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            let host = PichiMeetingUIHost(row { evidence in
                shown.quotes.insert(evidence.quote)
                return Text(verbatim: evidence.quote)
            }, size: NSSize(width: 500, height: 300), dark: dark)
            defer { host.close() }
            await host.settle(timeout: 0.4)
            /// Whether something is drawn below the first line.
            func sourcesAreDrawn() -> Bool { (try? host.hasInk(in: NSRect(x: 0, y: 0, width: 500, height: 260))) ?? false }
            XCTAssertEqual(shown.quotes, [], "dark \(dark): closed")
            XCTAssertFalse(sourcesAreDrawn(), "dark \(dark): one line of text and nothing below it")

            // The button is the only control, at the end of the first line.
            var button: NSPoint?
            for point in host.candidatePoints(in: NSRect(x: 460, y: 270, width: 40, height: 30), step: 8) where button == nil {
                host.click(point)
                await host.settle(timeout: 0.3) { !shown.quotes.isEmpty }
                if !shown.quotes.isEmpty { button = point }
            }
            XCTAssertEqual(shown.quotes, ["First quote", "Second quote"], "dark \(dark): every source is shown")
            let opened = await host.settle(timeout: 2) { sourcesAreDrawn() }
            XCTAssertTrue(opened, "dark \(dark): the sources are drawn")
            host.click(try XCTUnwrap(button))
            let closed = await host.settle(timeout: 2) { !sourcesAreDrawn() }
            XCTAssertTrue(closed, "dark \(dark): closed again")
        }
    }

    func testShowingARunningJobsTypeKeepsTheSavedTypeUntilTheUserChooses() {
        UserDefaults.standard.set(MeetingSummaryKind.executive.rawValue, forKey: "MeetingSummaryKind")
        let shown = MeetingSummaryPreferences()
        shown.showRunning(.decisions)
        XCTAssertEqual(shown.kind, .decisions, "The page shows the running job's type")
        XCTAssertEqual(UserDefaults.standard.string(forKey: "MeetingSummaryKind"), MeetingSummaryKind.executive.rawValue)
        XCTAssertEqual(MeetingSummaryPreferences().kind, .executive, "Other pages keep the saved type")

        shown.kind = .actions
        XCTAssertEqual(UserDefaults.standard.string(forKey: "MeetingSummaryKind"), MeetingSummaryKind.actions.rawValue,
                       "A type the user picks on that page is saved")
    }

    func testRunningJobKeepsItsSummaryTypeForItsMeeting() async throws {
        let directory = PichiMeetingUIFixtures.temporaryDirectory("PichiMeetingSummaryUITests")
        self.directory = directory
        let store = MeetingSessionStore(rootDirectory: directory)
        // Only blank paragraphs: the job refuses its input before any provider is asked.
        let session = PichiMeetingUIFixtures.withTranscript(
            PichiMeetingUIFixtures.withFinalizedAudio(PichiMeetingUIFixtures.session("Summary meeting", state: .completed)),
            texts: ["   "])
        try await store.create(session)
        let stored = try await store.existingSessionDirectory(for: session.id)
        let sessionDirectory = try XCTUnwrap(stored)
        let encoder = JSONEncoder()
        try encoder.encode(self.savedSummary("Executive synthetic summary"))
            .write(to: sessionDirectory.appendingPathComponent("manual-summary-executive.json"))
        try encoder.encode(self.savedSummary("Decisions synthetic summary"))
            .write(to: sessionDirectory.appendingPathComponent("manual-summary-decisions.json"))
        UserDefaults.standard.set(MeetingSummaryKind.executive.rawValue, forKey: "MeetingSummaryKind")
        let generation = AppServices.shared.meetingSummaryGeneration
        XCTAssertFalse(generation.isRunning, "No other summary job runs")

        for dark in [false, true] {
            // Without a job the saved summary type decides which summary is shown.
            UserDefaults.standard.set(MeetingSummaryKind.executive.rawValue, forKey: "MeetingSummaryKind")
            let idle = MeetingSummaryController(store: store, summaryGeneration: generation)
            let idleHost = PichiMeetingUIHost(MeetingSummaryView(session: session, isQuiescent: true, controller: idle),
                                              size: NSSize(width: 900, height: 700), dark: dark)
            let showsSaved = await idleHost.settle(timeout: 2) { idle.output == "Executive synthetic summary" }
            idleHost.close()
            XCTAssertTrue(showsSaved, "dark \(dark): the saved type's summary is shown, not \(idle.output)")

            // A job for this meeting, started from another window with another type, is running.
            generation.summarize(session: session, kind: .decisions, route: MeetingSummaryRoute(
                providerID: "synthetic-provider", providerName: "Synthetic", modelID: "synthetic-model",
                baseURL: "https://summary.invalid/v1", apiKey: "", reasoning: nil, supportsTemperature: false
            ), customPrompt: "")
            XCTAssertTrue(generation.isRunning)
            XCTAssertEqual(generation.request?.sessionID, session.id)
            let running = MeetingSummaryController(store: store, summaryGeneration: generation)
            let host = PichiMeetingUIHost(MeetingSummaryView(session: session, isQuiescent: true, controller: running),
                                          size: NSSize(width: 900, height: 700), dark: dark)
            defer { host.close() }
            let showsJobType = await host.settle(timeout: 2) { running.output == "Decisions synthetic summary" }
            XCTAssertTrue(showsJobType, "dark \(dark): the running job's type is shown, not \(running.output)")
            XCTAssertEqual(UserDefaults.standard.string(forKey: "MeetingSummaryKind"), MeetingSummaryKind.executive.rawValue,
                           "dark \(dark): showing the running job's type keeps the type the user saved")

            await self.waitUntil(timeout: 5) { !generation.isRunning }
            XCTAssertFalse(generation.isRunning)
            XCTAssertEqual(generation.request?.kind, .decisions)
            XCTAssertNotNil(generation.error, "Blank paragraphs fail the job before a provider is asked")
            await host.settle(timeout: 0.3)
            XCTAssertEqual(running.output, "Decisions synthetic summary", "The view keeps the job's type after it ends")
        }
    }

    func testGenerateStartsThisMeetingsSummaryThroughTheVerifiedProvider() async throws {
        let directory = PichiMeetingUIFixtures.temporaryDirectory("PichiMeetingSummaryUITests")
        self.directory = directory
        let store = MeetingSessionStore(rootDirectory: directory)
        // Only blank paragraphs: the job refuses its input before the provider is asked.
        let session = PichiMeetingUIFixtures.withTranscript(
            PichiMeetingUIFixtures.withFinalizedAudio(PichiMeetingUIFixtures.session("Generate meeting", state: .completed)),
            texts: ["   "])
        try await store.create(session)

        // A keyless provider verified in AI Settings, the only one, at a host that never resolves.
        let settings = SettingsStore.shared
        let savedProviders = settings.savedProviders
        let verified = settings.verifiedProviderFingerprints
        defer {
            settings.savedProviders = savedProviders
            settings.verifiedProviderFingerprints = verified
        }
        let providerID = "summary-generate-\(UUID().uuidString)"
        let baseURL = "https://summary-generate.invalid/v1"
        let fingerprint = try XCTUnwrap(CloudTextProvider.connectionFingerprint(baseURL: baseURL, apiKey: "", options: [:]))
        settings.savedProviders = [SettingsStore.SavedProvider(id: providerID, name: "Synthetic", baseURL: baseURL,
                                                               models: ["synthetic-summary"])]
        settings.verifiedProviderFingerprints = [ModelRepository.shared.providerKey(for: providerID): fingerprint]
        UserDefaults.standard.removeObject(forKey: "MeetingSummarySelection")
        let generation = AppServices.shared.meetingSummaryGeneration
        XCTAssertFalse(generation.isRunning, "No other summary job runs")

        for (dark, kind) in [(false, MeetingSummaryKind.decisions), (true, .actions)] {
            UserDefaults.standard.set(kind.rawValue, forKey: "MeetingSummaryKind")
            let controller = MeetingSummaryController(store: store, summaryGeneration: generation)
            let host = PichiMeetingUIHost(MeetingSummaryView(session: session, isQuiescent: true, controller: controller),
                                          size: NSSize(width: 900, height: 700), dark: dark)
            defer { host.close() }
            // The view chooses the only verified provider and its model for summaries.
            let chosen = await host.settle(timeout: 2) {
                let selection = MeetingSummaryPreferences().selection
                return selection.providerID == providerID
                    && selection.modelsByProvider[ModelRepository.shared.providerKey(for: providerID)] == "synthetic-summary"
            }
            XCTAssertTrue(chosen, "dark \(dark): the verified provider is chosen for summaries\n\(host.dump())")
            await host.settle(timeout: 0.3)

            // Generate is the lowest control of the panel, below the provider and type pickers.
            let pickers = host.popUpButtons().map { host.frameInWindow($0) }
            let generate = try XCTUnwrap(host.focusableFrames().filter { frame in
                !pickers.contains { $0.intersects(frame) }
            }.min { $0.minY < $1.minY }, "dark \(dark): the panel has a Generate button\n\(host.dump())")
            XCTAssertTrue(host.click(NSPoint(x: generate.midX, y: generate.midY)))
            let started = await host.settle(timeout: 2) {
                generation.request?.sessionID == session.id && generation.request?.kind == kind
            }
            XCTAssertTrue(started, "dark \(dark): Generate starts this meeting's \(kind.rawValue) summary\n\(host.dump())")
            await self.waitUntil(timeout: 5) { !generation.isRunning }
            XCTAssertFalse(generation.isRunning)
            XCTAssertNotNil(generation.error, "dark \(dark): blank paragraphs end the job before the provider is asked")
        }
    }

    func testFormatPickerSavesTheChosenWorkflow() async throws {
        PrivateProfileDefaults.shared.removeObject(forKey: "MeetingSummaryWorkflow")
        for dark in [false, true] {
            let host = PichiMeetingUIHost(MeetingSummaryWorkflowView(session: nil), size: NSSize(width: 900, height: 700), dark: dark)
            defer { host.close() }
            // The format picker is the topmost pop-up; the templates view below it has its own.
            var picker: NSPopUpButton?
            await host.settle(timeout: 2) {
                picker = host.popUpButtons().filter { !$0.pullsDown && $0.numberOfItems == MeetingSummaryWorkflow.allCases.count }
                    .max { host.frameInWindow($0).maxY < host.frameInWindow($1).maxY }
                return picker?.isEnabled == true
            }
            guard let picker else {
                if PichiMeetingUIHost.menusMayBeDrawnInSwiftUI { continue }
                return XCTFail("dark \(dark): the summary format is a menu picker\n\(host.dump())")
            }
            let target = dark ? MeetingSummaryWorkflow.grounded : .templates
            let index = try XCTUnwrap(MeetingSummaryWorkflow.allCases.firstIndex(of: target))
            // Choose it as a user does, from the open menu; its items follow the workflow order.
            let titles = host.chooseFromMenu(at: host.center(of: picker)) { items in items.indices.contains(index) ? index : nil }
            XCTAssertEqual(titles?.count, MeetingSummaryWorkflow.allCases.count, "dark \(dark): one item per workflow")
            let saved = await host.settle(timeout: 1) {
                PrivateProfileDefaults.shared.string(forKey: "MeetingSummaryWorkflow") == target.rawValue
            }
            XCTAssertTrue(saved, "dark \(dark): choosing \(target.rawValue) saves it for this profile")
        }
    }
}
