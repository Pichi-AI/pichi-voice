@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: the merged meeting list groups meetings by day in the interface language, searches titles,
/// apps and speakers, and renames a meeting from its row menu. Titles and names are user data.
@MainActor
final class PichiMeetingHomeListUITests: XCTestCase {
    private final class Recorder {
        var started = 0
        var renamed: [(MeetingSessionID, String)] = []
        var opened: [MeetingSessionID] = []
        var retried: [MeetingSessionID] = []
        var recordedAgain: [MeetingSessionID] = []
    }

    private var calendarSettings: (enabled: Bool, dismissed: Bool)?

    override func setUp() async throws {
        try await super.setUp()
        // The list reads Apple Calendar's status for its prompt; keep the prompt out of the way.
        self.calendarSettings = (SettingsStore.shared.meetingCalendarEnabled, SettingsStore.shared.meetingCalendarPromptDismissed)
        SettingsStore.shared.meetingCalendarEnabled = false
        SettingsStore.shared.meetingCalendarPromptDismissed = true
    }

    override func tearDown() async throws {
        if let settings = self.calendarSettings {
            SettingsStore.shared.meetingCalendarEnabled = settings.enabled
            SettingsStore.shared.meetingCalendarPromptDismissed = settings.dismissed
        }
        try await super.tearDown()
    }

    private func actions(_ recorder: Recorder) -> MeetingHomeActions {
        MeetingHomeActions(
            openMeeting: { recorder.opened.append($0) }, startRecording: { recorder.started += 1 },
            retry: { recorder.retried.append($0) }, revealAudio: { _ in }, exportAudio: { _ in }, exportTranscript: { _, _ in },
            requestAudioDeletion: { _ in }, requestDeletion: { _ in },
            rename: { recorder.renamed.append(($0, $1)) }, recordAgain: { recorder.recordedAgain.append($0.id) },
            openIntegrations: {}
        )
    }

    private func host(_ sessions: [MeetingSession], recorder: Recorder = Recorder(), canStartRecording: Bool = true,
                      dark: Bool = false) -> PichiMeetingUIHost {
        let list = MeetingHomeList(sessions: sessions, historyErrorMessage: nil, actionErrorMessage: nil, isLoading: false,
                                   isQuiescent: true, canStartRecording: canStartRecording, actions: self.actions(recorder))
        return PichiMeetingUIHost(list, size: NSSize(width: 900, height: 900), dark: dark)
    }

    /// The height of the scrolling list, which grows by one row per listed meeting and one header per day.
    private func listHeight(_ host: PichiMeetingUIHost) async -> CGFloat? {
        var height: CGFloat?
        var previous: CGFloat?
        await host.settle(timeout: 2) {
            height = host.descendants(NSScrollView.self).first?.documentView?.frame.height
            defer { previous = height }
            return height != nil && height == previous
        }
        return height
    }

    private func measure(_ sessions: [MeetingSession], dark: Bool) async throws -> CGFloat {
        let host = self.host(sessions, dark: dark)
        defer { host.close() }
        let height = await self.listHeight(host)
        return try XCTUnwrap(height, host.dump())
    }

    private static func calendarDay(_ offset: Int, from now: Date = Date()) -> Date {
        Calendar.current.date(byAdding: .day, value: offset, to: now) ?? now
    }

    func testRowActionsFollowEachMeetingsAvailabilityNotPageQuiescence() {
        let busy = PichiMeetingUIFixtures.session("Processing call", state: .processing, startedAt: Date())
        let saved = PichiMeetingUIFixtures.session("Planning", state: .completed, startedAt: Date())
        func list(isQuiescent: Bool, available: Set<MeetingSessionID>?) -> MeetingHomeList {
            MeetingHomeList(
                sessions: [busy, saved], historyErrorMessage: nil, actionErrorMessage: nil, isLoading: false,
                isQuiescent: isQuiescent, canStartRecording: true, actions: self.actions(Recorder()),
                canRenameSession: available.map { ids in { (id: MeetingSessionID) in ids.contains(id) } },
                canMutateSession: available.map { ids in { (id: MeetingSessionID) in ids.contains(id) } }
            )
        }
        let perMeeting = list(isQuiescent: false, available: [saved.id])
        XCTAssertTrue(perMeeting.isRenameEnabled(saved.id), "Processing another meeting must not lock this one")
        XCTAssertTrue(perMeeting.isMutationEnabled(saved.id))
        XCTAssertFalse(perMeeting.isRenameEnabled(busy.id))
        XCTAssertFalse(perMeeting.isMutationEnabled(busy.id))
        let legacy = list(isQuiescent: false, available: nil)
        XCTAssertFalse(legacy.isRenameEnabled(saved.id), "Without an availability source the page lock applies")
        XCTAssertTrue(list(isQuiescent: true, available: nil).isMutationEnabled(saved.id))
    }

    func testDayGroupsPreserveInputOrderAcrossMidnightAndInterleavedRows() {
        let midnight = Calendar.current.startOfDay(for: Date())
        let rows = [1.0, -1.0, 0.0].map {
            PichiMeetingUIFixtures.session("Planning", state: .completed, startedAt: midnight.addingTimeInterval($0))
        }
        let groups = MeetingHomeList.groupedSessions(rows)
        XCTAssertEqual(groups.map { $0.sessions.map(\.id) }, [[rows[0].id, rows[2].id], [rows[1].id]])
        XCTAssertEqual(Set(groups.map(\.key)).count, 2)
        XCTAssertTrue(MeetingHomeList.groupedSessions([]).isEmpty)
    }

    func testRowRenameCommandHasBothInterfaceLanguages() {
        XCTAssertEqual(AppLocalization.text("Rename…", language: .english, bundle: .main), "Rename…")
        XCTAssertEqual(AppLocalization.text("Rename…", language: .russian, bundle: .main), "Переименовать…")
    }

    func testOneClickOpensTheListedMeetingWithoutStartingARename() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let row = PichiMeetingUIFixtures.session("Planning", state: .completed)
        let recorder = Recorder()
        let host = self.host([row], recorder: recorder)
        defer { host.close() }
        _ = await self.listHeight(host)
        let actions = AppLocalization.format("Actions for %@", "Planning")
        let menus = AccessibilityTree.menus(under: host.view)
        XCTAssertTrue(menus.contains { $0.name.contains(actions) }, "Menu names: \(menus.map(\.name))")
        let button = try XCTUnwrap(AccessibilityTree.controls(naming: "Planning", under: host.view).first)
        let frame = host.window.convertFromScreen(AccessibilityTree.frame(of: button))
        XCTAssertTrue(host.click(NSPoint(x: frame.midX, y: frame.midY)))
        let opened = await host.settle(timeout: 2) { !recorder.opened.isEmpty }
        XCTAssertTrue(opened)
        XCTAssertEqual(recorder.opened, [row.id])
        XCTAssertTrue(recorder.renamed.isEmpty)
    }

    func testRowsGroupByDayAndSearchMatchesTitlesAndSpeakers() async throws {
        let now = Date()
        var planning = PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.session("Planning", state: .completed, startedAt: now))
        planning.location = MeetingLocation(latitude: 51.5, longitude: -0.1, horizontalAccuracy: 25, capturedAt: now,
                                            addresses: ["en": "10 Example Street", "ru": "Примерная улица, 10"])
        let standup = PichiMeetingUIFixtures.session("Standup", state: .recording, startedAt: now)
        let processing = PichiMeetingUIFixtures.session("Processing call", state: .processing, startedAt: now)
        let interrupted = PichiMeetingUIFixtures.withFinalizedAudio(
            PichiMeetingUIFixtures.session("Interrupted call", state: .interrupted, startedAt: Self.calendarDay(-1)))
        let failed = PichiMeetingUIFixtures.session("Failed call", state: .failed, startedAt: Self.calendarDay(-5))
        let all = [planning, standup, processing, interrupted, failed]

        for dark in [false, true] {
            let onlyPlanning = try await self.measure([planning], dark: dark)
            let onlyFailed = try await self.measure([failed], dark: dark)
            let withoutRecording = try await self.measure([planning, processing, interrupted, failed], dark: dark)

            let host = self.host(all, dark: dark)
            defer { host.close() }
            let measured = await self.listHeight(host)
            let full = try XCTUnwrap(measured, host.dump())
            XCTAssertGreaterThan(full, withoutRecording, "dark \(dark): a meeting still recording is listed too")
            let search = try XCTUnwrap(host.descendants(NSTextField.self).first { $0.isEditable }, host.dump())

            try host.type("grace", into: search)
            let bySpeaker = await self.listHeight(host)
            XCTAssertEqual(bySpeaker, onlyPlanning, "dark \(dark): a speaker's name finds their meeting")

            try host.type("FAILED CALL", into: search)
            let byTitle = await self.listHeight(host)
            XCTAssertEqual(byTitle, onlyFailed, "dark \(dark): titles match regardless of case")

            try host.type("no such meeting", into: search)
            let cleared = await host.settle(timeout: 2) { host.descendants(NSScrollView.self).isEmpty }
            XCTAssertTrue(cleared, "dark \(dark): a search without matches replaces the list with its empty state")
        }

        // One header per day: three meetings on three days are taller than three on one day.
        let sameDay = (0..<3).map { PichiMeetingUIFixtures.session("Same day \($0)", state: .completed, startedAt: now) }
        let threeDays = (0..<3).map {
            PichiMeetingUIFixtures.session("Day \($0)", state: .completed, startedAt: Self.calendarDay([0, -1, -9][$0], from: now))
        }
        let oneHeader = try await self.measure(sameDay, dark: false)
        let threeHeaders = try await self.measure(threeDays, dark: false)
        XCTAssertGreaterThan(threeHeaders, oneHeader, "Today, Yesterday and an older date each get a header")
    }

    /// The row's button hides its texts from assistive apps, so the test compares what is drawn.
    func testAFinishedRowDrawsItsLengthAndSpeakersInOneLine() async throws {
        // The row is the subject of this pixel comparison. The canvas positions seasonal particles randomly.
        let seasonal = SettingsStore.shared.seasonalThemeEnabled
        defer { SettingsStore.shared.seasonalThemeEnabled = seasonal }
        SettingsStore.shared.seasonalThemeEnabled = false
        let short = PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.session("Planning", state: .completed, startedAt: Date()))
        var long = short
        long.endedAt = short.startedAt.addingTimeInterval(2 * 3600 + 5 * 60)
        var alone = short
        alone.speakers.removeLast()
        // All of them stay open together, so a change of the system's appearance reaches every picture.
        let hosts = [short, short, long, alone].map { self.host([$0]) }
        defer { hosts.forEach { $0.close() } }
        var pictures: [Data] = []
        for host in hosts { _ = await self.listHeight(host) }
        for host in hosts { pictures.append(try self.picture(of: host)) }
        XCTAssertEqual(pictures[0], pictures[1], "The same meeting looks the same twice")
        XCTAssertNotEqual(pictures[0], pictures[2], "Two meetings that differ only in their length")
        XCTAssertNotEqual(pictures[0], pictures[3], "Two meetings that differ only in who spoke")

        let finished = try await self.measure([long], dark: false)
        let processing = try await self.measure([PichiMeetingUIFixtures.session("Planning", state: .processing, startedAt: Date())], dark: false)
        XCTAssertEqual(finished, processing, "The second line stays one line")
    }

    private func picture(of host: PichiMeetingUIHost) throws -> Data {
        let list = try XCTUnwrap(host.descendants(NSScrollView.self).first, host.dump())
        let area = host.view.convert(list.bounds, from: list)
        let image = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: area))
        host.view.cacheDisplay(in: area, to: image)
        return try XCTUnwrap(image.representation(using: .png, properties: [:]))
    }

    func testEmptyHistoryShowsNoList() async throws {
        for dark in [false, true] {
            let host = self.host([], dark: dark)
            defer { host.close() }
            await host.settle(timeout: 0.5)
            XCTAssertTrue(host.descendants(NSScrollView.self).isEmpty, "No meetings yet shows the empty state")
        }
    }

    func testRowMenuRenamesTheListedMeetingWithItsTitleAsTheDraft() async throws {
        let failed = PichiMeetingUIFixtures.session("Quarterly review", state: .failed, startedAt: Self.calendarDay(-3))
        let planning = PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.session("Planning", state: .completed))
        let recorder = Recorder()
        let watchdog = PichiModalWatchdog()
        defer { watchdog.stop() }
        let host = self.host([planning, failed], recorder: recorder)
        defer { host.close() }
        _ = await self.listHeight(host)

        // The row's own menu (not the title's single Rename item) is reachable beside the row's action.
        // The second time the field used to open empty.
        let width = host.view.bounds.width
        var renamed: [MeetingSessionID] = []
        for title in ["Renamed review", "Renamed again"] {
            var rowMenu: NSMenu?
            for y in stride(from: CGFloat(20), to: host.view.bounds.height - 200, by: 6) {
                if let menu = host.contextMenu(at: NSPoint(x: width * 0.3, y: y)), menu.items.count > 3 { rowMenu = menu; break }
            }
            let menu = try XCTUnwrap(rowMenu, "A row offers its actions in a context menu\n\(host.dump())")
            XCTAssertTrue(menu.items[0].isEnabled)
            XCTAssertEqual(menu.items[0].title, AppLocalization.text("Rename…"))
            menu.performActionForItem(at: 0)

            let sheet = await host.presentedSheet()
            let alert = try XCTUnwrap(sheet, "Rename opens an alert on the list's window")
            let field = try XCTUnwrap(PichiMeetingUIHost.allDescendants(NSTextField.self, in: alert.contentView).first { $0.isEditable })
            let session = try XCTUnwrap([planning, failed].first { $0.displayTitle == field.stringValue },
                                        "The draft starts as the meeting's title, not \(field.stringValue)")
            renamed.append(session.id)
            try host.type(title, into: field)
            let rename = try XCTUnwrap(PichiMeetingUIHost.actionButton(in: alert), PichiMeetingUIHost.describeButtons(in: alert))
            rename.performClick(nil)
            await host.settle(timeout: 2) { recorder.renamed.count == renamed.count && host.window.attachedSheet == nil }
        }
        XCTAssertEqual(recorder.renamed.map(\.0), renamed, "Only the meeting whose menu was used is renamed")
        XCTAssertEqual(recorder.renamed.map(\.1), ["Renamed review", "Renamed again"])
    }

    func testRowOffersSavedAudioBeforeANewRecording() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        for state in [MeetingSessionState.failed, .interrupted] {
            let withAudio = PichiMeetingUIFixtures.withFinalizedAudio(PichiMeetingUIFixtures.session("Saved call", state: state))
            let recorder = Recorder()
            // Transcription may wait in the queue while a new recording cannot start.
            let host = self.host([withAudio], recorder: recorder, canStartRecording: false)
            defer { host.close() }
            _ = await self.listHeight(host)
            let action = AccessibilityTree.element("meeting.history.action.\(withAudio.id)", under: host.view)
            AccessibilityTree.press(try XCTUnwrap(action, "\(state): the row has an action\n\(host.dump())"))
            await host.settle(timeout: 1) { !recorder.retried.isEmpty }
            XCTAssertEqual(recorder.retried, [withAudio.id], "\(state)")
            XCTAssertEqual(recorder.recordedAgain, [], "\(state): the saved audio comes first")
        }

        let withoutAudio = PichiMeetingUIFixtures.session("Lost call", state: .failed)
        let recorder = Recorder()
        let host = self.host([withoutAudio], recorder: recorder)
        defer { host.close() }
        _ = await self.listHeight(host)
        let action = AccessibilityTree.element("meeting.history.action.\(withoutAudio.id)", under: host.view)
        AccessibilityTree.press(try XCTUnwrap(action, host.dump()))
        await host.settle(timeout: 1) { !recorder.recordedAgain.isEmpty }
        XCTAssertEqual(recorder.recordedAgain, [withoutAudio.id], "Nothing is left to transcribe")
        XCTAssertEqual(recorder.retried, [])
    }

    /// A meeting recorded without saving audio used to answer that its audio "has been deleted".
    func testRowOffersItsAudioOnlyWhenSomethingWasSaved() async throws {
        let titles = Set([PichiInterfaceLanguage.english, .russian].map {
            AppLocalization.text("Reveal Audio", language: $0, bundle: .main)
        })
        let unsaved = PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.session("Not saved", state: .completed))
        for (session, isOffered) in [(unsaved, false), (PichiMeetingUIFixtures.withFinalizedAudio(unsaved), true)] {
            let host = self.host([session])
            defer { host.close() }
            _ = await self.listHeight(host)
            var rowMenu: NSMenu?
            // Up to the heading of the first day, which stands under the search field.
            for y in stride(from: CGFloat(20), to: host.view.bounds.height - 100, by: 6) where rowMenu == nil {
                if let menu = host.contextMenu(at: NSPoint(x: host.view.bounds.width * 0.3, y: y)), menu.items.count > 3 { rowMenu = menu }
            }
            let items = host.populate(try XCTUnwrap(rowMenu, "A row offers its actions in a context menu\n\(host.dump())"))
            // Rename, a divider, the audio. The titles can stay empty until the menu is on screen.
            XCTAssertTrue(items[1].isSeparatorItem, "\(items.map(\.title))")
            XCTAssertTrue(items[2].title.isEmpty || titles.contains(items[2].title), "\(items.map(\.title))")
            XCTAssertEqual(items[2].isEnabled, isOffered)
        }
    }

    func testStartRecordingShortcutFollowsItsAvailability() async throws {
        let planning = PichiMeetingUIFixtures.session("Planning", state: .completed)
        for canStart in [true, false] {
            let recorder = Recorder()
            let host = self.host([planning], recorder: recorder, canStartRecording: canStart)
            defer { host.close() }
            await host.settle(timeout: 0.5)
            host.keyEquivalent("n", keyCode: 45)
            await host.settle(timeout: 0.3) { recorder.started > 0 }
            XCTAssertEqual(recorder.started, canStart ? 1 : 0, "Command-N starts a recording only when one can start")
        }
    }
}
