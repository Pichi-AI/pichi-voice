@testable import FluidVoice_Debug
import Darwin
import Foundation
import XCTest

@MainActor
final class FluidServeTests: XCTestCase {
    private var root: URL!
    private var home: URL!

    override func setUpWithError() throws {
        let physical = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(physical) }
        let base = URL(fileURLWithPath: String(cString: physical)).appendingPathComponent("FluidServeTests-\(UUID().uuidString)", isDirectory: true)
        self.root = base.appendingPathComponent("Meetings", isDirectory: true)
        self.home = base.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: self.home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: self.root.deletingLastPathComponent())
    }

    // MARK: - Reader

    func testReaderPrintsTheSameTranscriptAsTheApp() throws {
        let session = self.session(title: "Weekly sync")
        try self.save(session)

        let entries = FluidServeMeetings.entries(root: self.root)
        XCTAssertEqual(entries.count, 1)
        let meeting = try XCTUnwrap(entries.first).meeting
        XCTAssertEqual(meeting.id, session.id)
        XCTAssertEqual(meeting.title, "Weekly sync")
        XCTAssertEqual(meeting.activeSpeakers.map(\.displayName), session.activeSpeakers.map(\.displayName))
        XCTAssertEqual(FluidServeMeetings.transcript(for: meeting), MeetingTranscriptExporter.text(for: session))
        XCTAssertFalse(FluidServeMeetings.transcript(for: meeting).contains("echo of the far side"))
        XCTAssertTrue(FluidServeMeetings.transcript(for: meeting).contains("[00:20] Priya: merged speaker keeps the name"))
        XCTAssertTrue(FluidServeMeetings.transcript(for: meeting).contains("[00:20] Priya: merged speaker keeps the name two people at once"))
    }

    func testMeetingsStillRecordingEmptyOrUnreadableAreNotServed() throws {
        var recording = self.session(title: "Still recording")
        recording.state = .recording
        recording.endedAt = nil
        try self.save(recording)
        var empty = self.session(title: "No words")
        empty.transcriptSegments = []
        try self.save(empty)
        let broken = self.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: broken.appendingPathComponent("session.json"))
        try self.save(self.session(title: "Finished"))

        XCTAssertEqual(FluidServeMeetings.entries(root: self.root).map(\.meeting.title), ["Finished"])
    }

    func testNewestMeetingIsFirstAndSinceLeavesOlderOnesOut() throws {
        try self.save(self.session(title: "Old", startedAt: Date(timeIntervalSince1970: 1_700_000_000)))
        try self.save(self.session(title: "New", startedAt: Date(timeIntervalSince1970: 1_700_500_000)))

        XCTAssertEqual(FluidServeMeetings.entries(root: self.root).map(\.meeting.title), ["New", "Old"])
        let since = Date(timeIntervalSince1970: 1_700_400_000)
        XCTAssertEqual(FluidServeMeetings.entries(root: self.root, since: since).map(\.meeting.title), ["New"])
    }

    func testArgumentParsing() {
        XCTAssertEqual(FluidServeMeetings.seconds(fromClock: "90"), 90)
        XCTAssertEqual(FluidServeMeetings.seconds(fromClock: "12:30"), 750)
        XCTAssertEqual(FluidServeMeetings.seconds(fromClock: "1:02:03"), 3723)
        XCTAssertNil(FluidServeMeetings.seconds(fromClock: "soon"))
        XCTAssertNil(FluidServeMeetings.seconds(fromClock: "1:2:3:4"))
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(FluidServeMeetings.sinceDate(from: "7d", now: now), now.addingTimeInterval(-7 * 86_400))
        XCTAssertEqual(FluidServeMeetings.sinceDate(from: "24h", now: now), now.addingTimeInterval(-86_400))
        XCTAssertNotNil(FluidServeMeetings.sinceDate(from: "2026-10-01", now: now))
        XCTAssertNil(FluidServeMeetings.sinceDate(from: "last week", now: now))
    }

    func testClockArgumentsRejectIntegerOverflow() {
        XCTAssertNil(FluidServeMeetings.seconds(fromClock: "\(Int.max):59"))
        XCTAssertNil(FluidServeMeetings.seconds(fromClock: "\(Int.max / 60):\(Int.max % 60 + 1)"))
        XCTAssertEqual(FluidServeMeetings.seconds(fromClock: "\(Int.max)"), TimeInterval(Int.max))
        XCTAssertEqual(FluidServeMeetings.seconds(fromClock: "\(Int.max / 60):\(Int.max % 60)"), TimeInterval(Int.max))
    }

    // MARK: - Command

    func testCommandStaysClosedUntilAccessIsOn() throws {
        try self.save(self.session(title: "Private planning"))

        for arguments in [["meet", "list"], ["meet", "show", "latest"], ["meet", "search", "merged"], ["meet", "summary", "latest"], ["meet", "live"]] {
            let result = FluidServeCommand.run(arguments: arguments, root: self.root, accessEnabled: false)
            XCTAssertEqual(result.exitCode, 2, "\(arguments)")
            XCTAssertFalse(result.output.contains("Private planning"), "\(arguments)")
            XCTAssertFalse(result.output.contains("merged speaker"), "\(arguments)")
        }
        let status = FluidServeCommand.run(arguments: ["status"], root: self.root, accessEnabled: false)
        XCTAssertEqual(status.exitCode, 0)
        XCTAssertTrue(status.output.contains("Meeting access: off"))
        XCTAssertFalse(status.output.contains("Meetings available"))
    }

    func testUnknownPermissionStaysClosedWithoutClaimingSharingIsOff() throws {
        try self.save(self.session(title: "Private planning"))
        for arguments in [["meet", "list"], ["meet", "show", "latest"], ["meet", "search", "merged"], ["meet", "summary", "latest"]] {
            let result = FluidServeCommand.run(arguments: arguments, root: self.root, accessEnabled: nil)
            XCTAssertEqual(result.exitCode, 2)
            XCTAssertTrue(result.output.contains("Could not verify"))
            XCTAssertTrue(result.output.contains("sandbox"))
            XCTAssertFalse(result.output.contains("not sharing meetings"))
            XCTAssertFalse(result.output.contains("Private planning"))
            XCTAssertFalse(result.output.contains("merged speaker"))
        }
        let status = FluidServeCommand.run(arguments: ["status"], root: self.root, accessEnabled: nil)
        XCTAssertTrue(status.output.contains("Meeting access: unknown"))
        XCTAssertFalse(status.output.contains("Meetings available"))
        let json = FluidServeCommand.run(arguments: ["status", "--json"], root: self.root, accessEnabled: nil)
        let data = Data(json.output.utf8)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertTrue(object["access"] is NSNull)
        XCTAssertEqual(object["meetings"] as? Int, 0)
        XCTAssertEqual(FluidServeSelfCheck.outcome(fromStatusJSON: data), .failed(FluidServeMeetings.ReadError.accessUnavailable.localizedDescription))
    }

    func testAccessSwitchDistinguishesUnknownFromExplicitConsent() throws {
        let suite = "FluidServeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertNil(FluidServeMeetings.isAccessEnabled(bundleIdentifier: suite))
        defaults.set(false, forKey: FluidServeMeetings.accessDefaultsKey)
        XCTAssertEqual(FluidServeMeetings.isAccessEnabled(bundleIdentifier: suite), false)
        defaults.set(true, forKey: FluidServeMeetings.accessDefaultsKey)
        XCTAssertEqual(FluidServeMeetings.isAccessEnabled(bundleIdentifier: suite), true)
        defaults.set("invalid", forKey: FluidServeMeetings.accessDefaultsKey)
        XCTAssertNil(FluidServeMeetings.isAccessEnabled(bundleIdentifier: suite))
    }

    func testCommandListsShowsSearchesAndReadsSavedSummaries() throws {
        let session = self.session(title: "Weekly sync")
        try self.save(session)
        try self.saveSummary("## Overview\nShort and clear.", style: "executive", for: session)
        let prefix = String(session.id.uuidString.prefix(8))

        let list = self.run("meet", "list")
        XCTAssertEqual(list.exitCode, 0)
        XCTAssertTrue(list.output.contains(prefix))
        XCTAssertTrue(list.output.contains("Weekly sync"))
        XCTAssertTrue(list.output.hasSuffix("executive"))

        let show = self.run("meet", "show", prefix)
        XCTAssertEqual(show.exitCode, 0)
        XCTAssertTrue(show.output.contains("Title: Weekly sync"))
        XCTAssertTrue(show.output.hasSuffix(MeetingTranscriptExporter.text(for: session)))
        XCTAssertEqual(self.run("meet", "show").output, show.output, "No id means the newest meeting")

        let range = self.run("meet", "show", "latest", "--from", "0:15", "--to", "0:25")
        XCTAssertTrue(range.output.contains("merged speaker keeps the name"))
        XCTAssertFalse(range.output.contains("first words"))
        XCTAssertFalse(range.output.contains("two people at once"))

        let search = self.run("meet", "search", "MERGED")
        XCTAssertEqual(search.exitCode, 0)
        XCTAssertTrue(search.output.contains("[00:20] Priya: merged speaker keeps the name"))
        XCTAssertEqual(self.run("meet", "search", "speaker", "keeps").output, search.output, "Unquoted words are one phrase")
        XCTAssertTrue(self.run("meet", "search", "zebra").output.contains("No transcript mentions"))

        let summary = self.run("meet", "summary", "latest")
        XCTAssertEqual(summary.exitCode, 0)
        XCTAssertTrue(summary.output.contains("Style: executive"))
        XCTAssertTrue(summary.output.contains("Written by: Qwen3.5 9B"))
        XCTAssertTrue(summary.output.hasSuffix("## Overview\nShort and clear."))
        XCTAssertEqual(self.run("meet", "summary", "latest", "--style", "actions").exitCode, 1)

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(self.run("meet", "show", "latest", "--json").output.utf8)) as? [String: Any])
        XCTAssertEqual(json["title"] as? String, "Weekly sync")
        XCTAssertEqual((json["turns"] as? [[String: Any]])?.count, 3)
    }

    func testCommandExplainsBadInput() throws {
        try self.save(self.session(title: "Weekly sync"))
        XCTAssertEqual(self.run("meet", "show", "ffffffff").exitCode, 1)
        XCTAssertTrue(self.run("meet", "show", "ffffffff").output.contains("No meeting matches"))
        XCTAssertEqual(self.run("meet", "list", "--since", "whenever").exitCode, 1)
        XCTAssertEqual(self.run("meet", "list", "--limit", "0").exitCode, 1)
        XCTAssertEqual(self.run("meet", "erase", "latest").exitCode, 1)
        XCTAssertEqual(self.run("meet", "search").exitCode, 1)
        XCTAssertEqual(self.run("meet", "show", "latest", "--from", "0:30", "--to", "0:10").exitCode, 1, "A backwards range is a mistake, not an empty answer")
        XCTAssertEqual(self.run("meet", "list", "--since", "26-1-1").exitCode, 1, "A two-digit year must not quietly mean the year 26")
        XCTAssertEqual(self.run("meet", "search", "--force").exitCode, 1)
        XCTAssertEqual(self.run("meet", "search", "--", "--force").exitCode, 0, "-- lets a search begin with a dash")
        XCTAssertEqual(self.run("meet", "live", "latest").exitCode, 1)
        XCTAssertEqual(self.run("dictate").exitCode, 1)
        XCTAssertEqual(self.run().exitCode, 0)
    }

    func testASingleDashArgumentCannotSwitchAccessOn() throws {
        try self.save(self.session(title: "Private planning"))
        // Parser-level: access is already decided before options are parsed, so a dash argument never
        // flips the injected gate. The process-level argument-domain case is covered by
        // testTheBundledCommandReallyRunsAndObeysTheSwitch.
        for value in ["YES", "<true/>", "1"] {
            let sneaky = FluidServeCommand.run(
                arguments: ["meet", "list", "-\(FluidServeMeetings.accessDefaultsKey)", value],
                root: self.root,
                accessEnabled: false
            )
            XCTAssertEqual(sneaky.exitCode, 2, value)
            XCTAssertFalse(sneaky.output.contains("Private planning"), value)
        }
        XCTAssertEqual(self.run("meet", "list", "-\(FluidServeMeetings.accessDefaultsKey)", "YES").exitCode, 1, "Even with access on, a stray dash option is an error")
    }

    func testSummariesTheAppShowsAreServedWithOutdatedOnesMarked() throws {
        var session = self.session(title: "Weekly sync")
        try self.save(session)
        let entry = try XCTUnwrap(FluidServeMeetings.entries(root: self.root).first)
        XCTAssertEqual(FluidServeMeetings.summaryInput(for: entry.meeting), MeetingSummaryInput.transcript(for: session), "Same text the app summarizes, so the same fingerprint")

        try self.saveSummary("Current.", style: "executive", for: session)
        try self.saveSummary("From a withdrawn model.", style: "topics", for: session, providerID: nil)
        try self.saveSummary("For an older transcript.", style: "actions", for: session, transcriptHash: "stale")
        XCTAssertEqual(FluidServeMeetings.savedSummaries(for: entry).map(\.style), ["actions", "executive"])
        XCTAssertEqual(FluidServeMeetings.savedSummaries(for: entry).filter(\.isOutdated).map(\.style), ["actions"])

        // The prompt a custom summary was written with does not affect whether it is current.
        try self.saveSummary("Risks only.", style: "custom", for: session, promptHash: MeetingSummaryInput.fingerprint("Focus on risks"))
        XCTAssertEqual(FluidServeMeetings.savedSummaries(for: entry).filter(\.isOutdated).map(\.style), ["actions"])

        // Renaming a speaker changes the transcript: the summary is still served, marked outdated.
        session.speakers[0].displayName = "Priya R."
        try self.save(session)
        let renamed = try XCTUnwrap(FluidServeMeetings.entries(root: self.root).first)
        let executive = try XCTUnwrap(FluidServeMeetings.savedSummaries(for: renamed).first { $0.style == "executive" })
        XCTAssertTrue(executive.isOutdated)
        let printed = self.run("meet", "summary", "latest", "--style", "executive")
        XCTAssertEqual(printed.exitCode, 0)
        XCTAssertTrue(printed.output.contains("Outdated:"))
        XCTAssertTrue(printed.output.hasSuffix("Current."))
        XCTAssertTrue(self.run("meet", "list").output.contains("executive (outdated)"))
    }

    func testTemplateSummaryVersionsFollowTheAppCachePolicyWithoutDeletingStoredText() throws {
        let session = self.session(title: "Template cache versions")
        try self.save(session)
        let entry = try XCTUnwrap(FluidServeMeetings.entries(root: self.root).first)
        for hashVersion in [nil, 2, 99] as [Int?] {
            let transcriptHash = hashVersion == 2
                ? MeetingSummaryInput.contentFingerprint(for: session)
                : MeetingSummaryInput.fingerprint(MeetingSummaryInput.transcript(for: session))
            for version in [nil, 1, MeetingSummaryInput.currentPromptVersion + 1, MeetingSummaryInput.currentPromptVersion] as [Int?] {
                try self.saveSummary("Versioned synthetic output.", style: "executive", for: session,
                    transcriptHash: transcriptHash, promptVersion: version, transcriptHashVersion: hashVersion)
                let file = self.directory(for: session).appendingPathComponent("manual-summary-executive.json")
                let before = try Data(contentsOf: file)
                let saved = try JSONDecoder().decode(MeetingSummaryController.SavedSummary.self, from: before)
                // Since #1356 a summary written before the transcript changed is still shown, marked outdated.
                let appWouldShow = saved.isShown
                XCTAssertEqual(appWouldShow, version == MeetingSummaryInput.currentPromptVersion)
                XCTAssertEqual(FluidServeMeetings.savedSummaries(for: entry).map(\.style), appWouldShow ? ["executive"] : [])
                let result = self.run("meet", "summary", "latest", "--style", "executive")
                XCTAssertEqual(result.exitCode, appWouldShow ? 0 : 1)
                XCTAssertEqual(result.output.contains("Versioned synthetic output."), appWouldShow)
                XCTAssertEqual(result.output.contains("Outdated:"), appWouldShow && hashVersion == 99)
                XCTAssertEqual(try Data(contentsOf: file), before, "Invalidating an old template must not delete its stored text")
            }
        }
    }

    func testTemplateSummaryCacheMatchesAppLanguageAndWholeSecondPersistence() throws {
        for language in ["en", "ru", "auto", "invalid-code"] {
            var session = self.session(title: "Template language \(language)")
            session.languageCode = language
            session.startedAt = Date(timeIntervalSince1970: 1_700_000_000.7)
            session.endedAt = Date(timeIntervalSince1970: 1_700_001_800.3)
            try self.save(session)
            try self.saveSummary("Current \(language) template.", style: "executive", for: session)
            let prefix = String(session.id.uuidString.prefix(8))
            let saved = try JSONDecoder().decode(MeetingSummaryController.SavedSummary.self, from: Data(contentsOf:
                self.directory(for: session).appendingPathComponent("manual-summary-executive.json")))
            XCTAssertTrue(saved.isShown && !saved.isOutdated(for: session))
            XCTAssertTrue(MeetingSummaryInput.transcript(for: session).contains("Duration: 30 minutes"))
            for displayTimeZone in [try XCTUnwrap(TimeZone(secondsFromGMT: 0)), try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))] {
                let result = FluidServeCommand.run(arguments: ["meet", "summary", prefix, "--style", "executive"],
                    root: self.root, accessEnabled: true, timeZone: displayTimeZone)
                XCTAssertEqual(result.exitCode, 0, "Persisted dates and the listing time zone must not hide a current \(language) template")
                XCTAssertTrue(result.output.contains("Current \(language) template."))
            }
            session.languageCode = language == "ru" ? "fr" : "ru"
            try self.save(session)
            // Since #1356 the template is still shown after the capture language changes, marked outdated.
            XCTAssertTrue(saved.isShown && saved.isOutdated(for: session))
            let changed = self.run("meet", "summary", prefix, "--style", "executive")
            XCTAssertEqual(changed.exitCode, 0)
            XCTAssertTrue(changed.output.contains("Current \(language) template."))
            XCTAssertTrue(changed.output.contains("Outdated:"), "Changing capture language marks the template outdated")
        }
    }

    func testShowAndListIncludeNotes() throws {
        let bare = self.session(title: "No notes", startedAt: Date(timeIntervalSince1970: 1_600_000_000))
        try self.save(bare)
        let barePrefix = String(bare.id.uuidString.prefix(8))
        XCTAssertFalse(self.run("meet", "show", barePrefix).output.contains("Notes written by the user"))
        let plainJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(self.run("meet", "show", barePrefix, "--json").output.utf8)) as? [String: Any])
        XCTAssertTrue(plainJSON["notes"] is NSNull)
        XCTAssertEqual(plainJSON["hasNotes"] as? Bool, false)

        var session = self.session(title: "Weekly sync")
        session.notes = "- [x] Ship it"
        try self.save(session)
        let prefix = String(session.id.uuidString.prefix(8))
        let show = self.run("meet", "show", prefix)
        XCTAssertEqual(show.exitCode, 0)
        XCTAssertTrue(show.output.contains("----------\nNotes written by the user:\n- [x] Ship it\n----------\n"))
        XCTAssertTrue(show.output.hasSuffix(MeetingTranscriptExporter.text(for: session)), "Notes come before the transcript")

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(self.run("meet", "show", prefix, "--json").output.utf8)) as? [String: Any])
        XCTAssertEqual(json["notes"] as? String, "- [x] Ship it")
        XCTAssertEqual(json["hasNotes"] as? Bool, true)
        let list = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(self.run("meet", "list", "--json").output.utf8)) as? [[String: Any]])
        XCTAssertEqual(Set(list.compactMap { $0["hasNotes"] as? Bool }), [true, false])
    }

    func testSummaryInputParityIncludesNotes() throws {
        var session = self.session(title: "Weekly sync")
        session.notes = "- [x] Ship it"
        try self.save(session)
        let entry = try XCTUnwrap(FluidServeMeetings.entries(root: self.root).first)
        XCTAssertEqual(FluidServeMeetings.summaryInput(for: entry.meeting), MeetingSummaryInput.transcript(for: session))

        try self.saveSummary(
            "Shipped.",
            style: "detailed",
            for: session,
            transcriptHash: MeetingSummaryInput.contentFingerprint(for: session),
            transcriptHashVersion: MeetingSummaryController.SavedSummary.currentTranscriptHashVersion
        )
        let detailed = try XCTUnwrap(FluidServeMeetings.savedSummaries(for: entry).first { $0.style == "detailed" })
        XCTAssertFalse(detailed.isOutdated)
    }

    func testListKeepsLongAndEmojiTitlesWholeAndMeasuresAnInterruptedMeeting() throws {
        var interrupted = self.session(title: "Sync 🚀🚀 with a much longer title than the heading")
        interrupted.state = .interrupted
        interrupted.endedAt = nil
        try self.save(interrupted)

        let list = self.run("meet", "list")
        XCTAssertTrue(list.output.contains("Sync 🚀🚀 with a much longer title than the heading"))
        let row = try XCTUnwrap(list.output.split(separator: "\n").last)
        XCTAssertTrue(row.contains("  1 min  "), "With no end time the length comes from the last turn (35 s), not from zero or from now: \(row)")
        XCTAssertEqual(try XCTUnwrap(FluidServeMeetings.entries(root: self.root).first).meeting.durationSeconds, 35)
    }

    func testVersionedSummariesStayCurrentAfterTitleChangesButNotTranscriptChanges() throws {
        var session = self.session(title: "Weekly sync")
        try self.save(session)
        let hash = MeetingSummaryInput.contentFingerprint(for: session)
        try self.saveSummary("Detailed recap.", style: "detailed", for: session, transcriptHash: hash, transcriptHashVersion: 2)
        try self.saveSummary("Custom recap.", style: "custom", for: session, transcriptHash: hash, promptHash: MeetingSummaryInput.fingerprint("Focus on risks"), transcriptHashVersion: 2)
        try self.saveSummary("Unknown format.", style: "topics", for: session, transcriptHash: hash, transcriptHashVersion: 99)
        try self.saveSummary("Legacy recap.", style: "executive", for: session)
        let original = try XCTUnwrap(FluidServeMeetings.entries(root: self.root).first)
        let current = { (entry: FluidServeMeetings.Entry) in
            FluidServeMeetings.savedSummaries(for: entry).filter { !$0.isOutdated }.map(\.style)
        }
        XCTAssertEqual(FluidServeMeetings.savedSummaries(for: original).map(\.style), ["custom", "detailed", "executive", "topics"])
        XCTAssertEqual(current(original), ["custom", "detailed", "executive"])

        session.title = "Renamed weekly sync"
        try self.save(session)
        let renamed = try XCTUnwrap(FluidServeMeetings.entries(root: self.root).first)
        XCTAssertEqual(current(renamed), ["custom", "detailed"])
        let detailed = self.run("meet", "summary", "latest", "--style", "detailed").output
        XCTAssertTrue(detailed.hasSuffix("Detailed recap."))
        XCTAssertFalse(detailed.contains("Outdated:"))

        session.transcriptSegments[0].text = "Corrected transcript"
        try self.save(session)
        let corrected = try XCTUnwrap(FluidServeMeetings.entries(root: self.root).first)
        XCTAssertEqual(current(corrected), [])
        XCTAssertEqual(FluidServeMeetings.savedSummaries(for: corrected).count, 4)
    }

    func testCommandNeverChangesTheMeetingsFolder() throws {
        let session = self.session(title: "Weekly sync")
        try self.save(session)
        let before = try self.snapshot()

        _ = self.run("meet", "list")
        _ = self.run("meet", "show", "latest", "--json")
        _ = self.run("meet", "search", "merged")
        _ = self.run("meet", "summary", "latest")
        _ = self.run("status")

        XCTAssertEqual(try self.snapshot(), before)
    }

    func testStatusAnswersInAFormTheAppCanRead() throws {
        try self.save(self.session(title: "Weekly sync"))
        let on = FluidServeCommand.run(arguments: ["status", "--json"], root: self.root, accessEnabled: true)
        XCTAssertEqual(on.exitCode, 0)
        XCTAssertEqual(FluidServeSelfCheck.outcome(fromStatusJSON: Data(on.output.utf8)), .working(meetings: 1))
        let off = FluidServeCommand.run(arguments: ["status", "--json"], root: self.root, accessEnabled: false)
        XCTAssertEqual(FluidServeSelfCheck.outcome(fromStatusJSON: Data(off.output.utf8)), .accessOff)
        XCTAssertFalse(off.output.contains("Weekly sync"))
        guard case .failed = FluidServeSelfCheck.outcome(fromStatusJSON: Data("not json".utf8)) else {
            return XCTFail("An unreadable answer must not count as working")
        }
    }

    /// End to end: the real `fluidvoice` inside this app is started as its own process and must obey
    /// the same switch the settings page writes.
    func testLivePrintsEachUtteranceWhileTheMeetingRuns() async throws {
        let meeting = ScriptedLiveTranscript()
        meeting.say("Shall we start?", speaker: .them, at: 2)
        try await self.withLiveSocket(MeetingLiveEventStream(provider: meeting, interval: .milliseconds(10))) { path in
            let printed = LineLog()
            let result = await self.runLive([], socketPath: path) { line in
                // The next words are only spoken once the previous line was printed.
                if printed.append(line) == 1 { meeting.say("Hi there", speaker: .you, at: 65) } else { meeting.end() }
            }
            XCTAssertEqual(result, FluidServeCommand.Result(output: "", exitCode: 0))
            XCTAssertEqual(printed.lines, ["[00:02] Them: Shall we start?\n", "[01:05] You: Hi there\n"])

            let after = await self.runLive([], socketPath: path) { _ in XCTFail("The meeting is over") }
            XCTAssertEqual(after.exitCode, 1)
        }
    }

    func testLivePrintsWordsBeforeTheTurnIsFinal() async throws {
        let meeting = ScriptedLiveTranscript()
        let turn = UUID()
        meeting.hear("we should", id: turn, speaker: .them, at: 2)
        try await self.withLiveSocket(MeetingLiveEventStream(provider: meeting, interval: .milliseconds(10))) { path in
            let printed = LineLog()
            let result = await self.runLive([], socketPath: path) { text in
                // The turn is never finalized, so waiting for that would hang here.
                switch printed.append(text) {
                case 1: meeting.hear("we should ship", id: turn, speaker: .them, at: 2)
                case 2: meeting.end()
                default: break
                }
            }
            XCTAssertEqual(result.exitCode, 0)
            XCTAssertEqual(printed.lines.joined(), "[00:02] Them: we should ship\n")
        }
    }

    func testLivePrinterKeepsOverlappingSpeakersReadable() {
        var printer = FluidServeLivePrinter()
        func them(_ text: String, final: Bool = false, now: TimeInterval) -> String {
            printer.update(id: "t", speaker: "Them", start: 1, text: text, isFinal: final, now: now)
        }
        func you(_ text: String, final: Bool = false, now: TimeInterval) -> String {
            printer.update(id: "y", speaker: "You", start: 2, text: text, isFinal: final, now: now)
        }
        XCTAssertEqual(them("so the", now: 0), "[00:01] Them: so the")
        XCTAssertEqual(you("yes", now: 0.2), "", "Held while the other side is still talking")
        XCTAssertEqual(them("so the plan", now: 0.4), " plan")
        XCTAssertEqual(printer.advance(now: 1), "")
        XCTAssertEqual(printer.advance(now: 1.5), "\n[00:02] You: yes")
        XCTAssertEqual(you("yes ok", final: true, now: 1.6), " ok\n")
        XCTAssertEqual(them("so the plan is", now: 1.7), "[00:01] Them: … is")
        XCTAssertEqual(them("so the plan is", final: true, now: 1.8), "\n")
    }

    func testLivePrinterNeverHoldsASpeakerForever() {
        var printer = FluidServeLivePrinter()
        _ = printer.update(id: "t", speaker: "Them", start: 0, text: "a", isFinal: false, now: 0)
        var output = printer.update(id: "y", speaker: "You", start: 0, text: "wait", isFinal: false, now: 0)
        for step in 1...7 {
            output += printer.update(id: "t", speaker: "Them", start: 0, text: "a" + String(repeating: " b", count: step), isFinal: false, now: Double(step) / 2)
        }
        XCTAssertTrue(output.contains("You: wait"), output)
    }

    func testRevisedFinalsPrintOnlyTheUnseenSuffix() {
        var printer = FluidServeLivePrinter()
        func final(_ text: String, id: String = "t") -> String {
            printer.update(id: id, speaker: "Them", start: 0, text: text, isFinal: true, now: 0)
        }
        XCTAssertTrue(final("we should ship").contains("we should ship"))
        XCTAssertEqual(final("we should ship"), "")
        XCTAssertEqual(final("we might"), "")
        XCTAssertTrue(final("other", id: "u").contains("other"))
        let revision = final("we might ship today")
        XCTAssertTrue(revision.hasSuffix(" today\n"))
        XCTAssertFalse(revision.contains("ship"))
        XCTAssertEqual(final("we might ship today"), "")
    }

    func testLivePrinterContinuesAfterARevisedWord() {
        var printer = FluidServeLivePrinter()
        _ = printer.update(id: "t", speaker: "Them", start: 0, text: "their going", isFinal: false, now: 0)
        XCTAssertEqual(printer.update(id: "t", speaker: "Them", start: 0, text: "they're going home", isFinal: false, now: 0.1), " home")
    }

    func testLivePrinterDoesNotRepeatWordsWhenTextShrinksThenGrows() {
        var printer = FluidServeLivePrinter()
        func them(_ text: String, now: TimeInterval) -> String {
            printer.update(id: "t", speaker: "Them", start: 0, text: text, isFinal: false, now: now)
        }
        _ = them("we should ship", now: 0)
        XCTAssertEqual(them("we should", now: 0.1), "")
        XCTAssertEqual(them("we should ship today", now: 0.2), " today")
    }

    func testLiveJSONPrintsOneEventPerLine() async throws {
        let meeting = ScriptedLiveTranscript()
        meeting.say("Line one\nline two", speaker: .them, at: 0)
        try await self.withLiveSocket(MeetingLiveEventStream(provider: meeting, interval: .milliseconds(10))) { path in
            let printed = LineLog()
            let result = await self.runLive(["--json"], socketPath: path) { line in
                if printed.append(line) == 3 { meeting.stopWithLastWords("Last words") }
            }
            XCTAssertEqual(result.exitCode, 0)
            let events = try printed.lines.map {
                try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
            }
            XCTAssertEqual(events.compactMap { $0["type"] as? String }, ["started", "status", "utterance", "utterance", "ended"])
            XCTAssertEqual(events[3]["text"] as? String, "Last words")
            XCTAssertEqual(events[2]["text"] as? String, "Line one\nline two")
        }
    }

    func testLiveSocketPreservesActiveListenerAndUnrelatedFiles() throws {
        let path = "/tmp/fv-\(UUID().uuidString.prefix(8)).sock"
        defer { _ = Darwin.unlink(path) }
        try Data("unrelated".utf8).write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
        XCTAssertThrowsError(try MeetingLiveSocketServer.bindPrivateSocket(at: path))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data("unrelated".utf8))
        XCTAssertEqual(Darwin.unlink(path), 0)
        let listener = try MeetingLiveSocketServer.bindPrivateSocket(at: path)
        defer { close(listener) }
        XCTAssertEqual(Darwin.listen(listener, 4), 0)
        XCTAssertThrowsError(try MeetingLiveSocketServer.bindPrivateSocket(at: path))
        let client = try FluidServeLive.openSocket(at: path, Darwin.connect).get()
        close(client)
    }

    func testLiveSocketIsPrivateBeforeItAcceptsConnections() throws {
        let path = "/tmp/fv-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: path) }
        // The second bind replaces the file a previous run left behind.
        for _ in 1...2 {
            let descriptor = try MeetingLiveSocketServer.bindPrivateSocket(at: path)
            defer { close(descriptor) }
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
            XCTAssertThrowsError(try FluidServeLive.openSocket(at: path, Darwin.connect).get()) { error in
                XCTAssertEqual((error as? POSIXError)?.code, .ECONNREFUSED)
            }
        }
    }

    func testLiveStopsWhenSharingIsTurnedOffDuringTheMeeting() async throws {
        let meeting = ScriptedLiveTranscript()
        meeting.say("Shared", speaker: .them, at: 0)
        let revoked = CallCounter()
        let stream = MeetingLiveEventStream(provider: meeting, interval: .milliseconds(10), isAllowed: { revoked.value == 0 })
        try await self.withLiveSocket(stream) { path in
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)

            let printed = LineLog()
            let result = await self.runLive([], socketPath: path) { line in
                _ = printed.append(line)
                revoked.increment()
            }
            XCTAssertEqual(result.exitCode, 2)
            XCTAssertEqual(printed.lines.count, 1)

            let refused = await self.runLive([], socketPath: path) { _ in XCTFail("Nothing may be printed without permission") }
            XCTAssertEqual(refused.exitCode, 2)
        }
    }

    func testLiveServerRequiresAnExplicitSharingGrant() async throws {
        let bundle = "test.live.\(UUID().uuidString.prefix(12))"
        let path = "/tmp/\(UUID().uuidString).sock"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let server = MeetingLiveSocketServer()
        let listening = expectation(description: "Listening under the synthetic app identity")
        server.start(bundleIdentifier: nil) { XCTFail("Missing app identity cannot serve meetings") }
        server.start(bundleIdentifier: bundle, socketPath: path) { listening.fulfill() }
        server.start(bundleIdentifier: bundle, socketPath: path) { XCTFail("Duplicate listener") }
        await fulfillment(of: [listening], timeout: 5)
        let refusal = await self.runLive([], socketPath: path) { _ in XCTFail("No sharing grant") }
        await server.stop()?.value
        XCTAssertEqual(refusal, .failure(FluidServeMeetings.ReadError.accessOff.localizedDescription, code: 2))
        let stopped = await self.runLive([], socketPath: path) { _ in XCTFail("Already stopped") }
        XCTAssertEqual(stopped.exitCode, 1)
    }

    func testLiveExplainsPermissionAndAddressFailuresWithoutPrintingText() async throws {
        let path = "/tmp/\(UUID().uuidString).sock"
        let descriptor = try MeetingLiveSocketServer.bindPrivateSocket(at: path)
        defer {
            close(descriptor)
            try? FileManager.default.removeItem(atPath: path)
        }
        XCTAssertEqual(chmod(path, 0), 0)
        let denied = await self.runLive([], socketPath: path) { _ in XCTFail("Private socket") }
        XCTAssertEqual(denied.exitCode, 1)
        XCTAssertTrue(denied.output.contains("sandbox"), denied.output)
        let invalid = await self.runLive([], socketPath: path + String(repeating: "x", count: 104)) { _ in XCTFail("Invalid address") }
        XCTAssertEqual(invalid.exitCode, 1)
        XCTAssertTrue(invalid.output.contains(String(cString: strerror(ENAMETOOLONG))), invalid.output)
    }

    func testLiveDoesNotReportSuccessOnAnInterruptedStream() async throws {
        let path = "/tmp/\(UUID().uuidString).sock"
        let descriptor = try MeetingLiveSocketServer.bindPrivateSocket(at: path)
        defer {
            close(descriptor)
            try? FileManager.default.removeItem(atPath: path)
        }
        guard listen(descriptor, 1) == 0 else { return XCTFail("Could not listen") }
        let client = Task { await self.runLive(["--json"], socketPath: path) { _ in XCTFail("Interrupted before the first event") } }
        let connected = await Task.detached {
            var ready = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 5000) > 0 else { return false }
            let peer = accept(descriptor, nil, nil)
            guard peer >= 0 else { return false }
            close(peer)
            return true
        }.value
        XCTAssertTrue(connected)
        let result = await client.value
        XCTAssertEqual(result, .failure("The app closed the live transcript before the meeting ended."))
    }

    func testLiveFailsWhenTheAppIsNotRunning() async {
        let result = await self.runLive([], socketPath: "/tmp/\(UUID().uuidString).sock") { _ in XCTFail("Nothing to print") }
        XCTAssertEqual(result.exitCode, 1)
    }

    /// Run a copied bundled helper in its own application identity and fixture namespace.
    /// No real application preference domain or meeting directory is read or changed.
    func testTheBundledCommandReallyRunsAndObeysTheSwitch() throws {
        let bundled = try XCTUnwrap(FluidServeSkillInstaller.bundledToolURL(), "The app under test must contain pichivoice in Contents/Helpers")
        let identity = "ai.pichi.fluidserve-fixture." + UUID().uuidString.lowercased()
        let fixtureApp = self.home.appendingPathComponent("Fixture.app/Contents", isDirectory: true)
        let tool = fixtureApp.appendingPathComponent("Helpers/pichivoice")
        try FileManager.default.createDirectory(at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: bundled, to: tool)
        let info: [String: String] = ["CFBundleIdentifier": identity, "CFBundleDisplayName": "Fixture voice app"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: fixtureApp.appendingPathComponent("Info.plist"))
        let fixtureRoot = FluidServeMeetings.defaultRoot(storageNamespace: identity)
        let namespace = fixtureRoot.deletingLastPathComponent()
        XCTAssertFalse(FileManager.default.fileExists(atPath: namespace.path))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: identity))
        defer {
            defaults.removePersistentDomain(forName: identity)
            CFPreferencesAppSynchronize(identity as CFString)
            try? FileManager.default.removeItem(at: namespace)
        }
        try FileManager.default.createDirectory(at: fixtureRoot, withIntermediateDirectories: true)
        try self.save(self.session(title: "Isolated fixture meeting"))
        for entry in try FileManager.default.contentsOfDirectory(at: self.root, includingPropertiesForKeys: nil) {
            try FileManager.default.copyItem(at: entry, to: fixtureRoot.appendingPathComponent(entry.lastPathComponent))
        }
        let key = FluidServeMeetings.accessDefaultsKey
        defaults.set(false, forKey: key)
        CFPreferencesAppSynchronize(identity as CFString)
        XCTAssertEqual(FluidServeSelfCheck.run(tool: tool), .accessOff)
        // CFPreferencesCopyAppValue also searches the process argument domain. A plist boolean such as
        // <true/> reads as Bool true (unlike the strings YES/1), so those forms must be rejected too.
        // After `--` the parser treats the flag as text, which is how a caller can still pass it through.
        let accessOffMessage = FluidServeMeetings.ReadError.accessOff.localizedDescription
        for value in ["YES", "<true/>", "1"] {
            let status = try self.runProcess(tool, ["status", "-\(key)", value])
            XCTAssertFalse(status.output.contains("Meeting access: on"), "status -\(key) \(value): \(status.output)")
            XCTAssertTrue(status.output.contains("Meeting access: off"), "status -\(key) \(value): \(status.output)")
            XCTAssertFalse(status.output.contains("Meetings available"), "status -\(key) \(value): \(status.output)")

            let listed = try self.runProcess(tool, ["meet", "list", "--", "-\(key)", value])
            XCTAssertEqual(listed.exitCode, 2, "meet list -- -\(key) \(value): \(listed.output)")
            XCTAssertTrue(listed.output.contains(accessOffMessage), listed.output)

            let shown = try self.runProcess(tool, ["meet", "show", "latest", "--", "-\(key)", value])
            XCTAssertEqual(shown.exitCode, 2, "meet show latest -- -\(key) \(value): \(shown.output)")
            XCTAssertTrue(shown.output.contains(accessOffMessage), shown.output)
        }

        defaults.set(true, forKey: key)
        CFPreferencesAppSynchronize(identity as CFString)
        XCTAssertEqual(FluidServeSelfCheck.run(tool: tool), .working(meetings: 1))

        // Pichi: the old command name is still shipped as a link to the same program, so a skill that was installed
        // earlier keeps working. It is checked in place and then recreated beside the fixture copy, so the old
        // name runs under the fixture identity rather than the real app's.
        let bundledAlias = bundled.deletingLastPathComponent().appendingPathComponent("fv-serve")
        let aliasTarget = try FileManager.default.destinationOfSymbolicLink(atPath: bundledAlias.path)
        XCTAssertEqual(aliasTarget, FluidServeMeetings.toolName)
        let alias = tool.deletingLastPathComponent().appendingPathComponent("fv-serve")
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: aliasTarget)
        XCTAssertEqual(try self.runProcess(alias, ["status", "--json"]).output,
                       try self.runProcess(tool, ["status", "--json"]).output, "The old name runs the same program")

        guard case .failed = FluidServeSelfCheck.run(tool: URL(fileURLWithPath: "/nonexistent/fluidvoice")) else {
            return XCTFail("A missing command must be reported as a failure")
        }
    }

    func testOtherInstallationsAndOriginalGenericMarkersAreForeign() throws {
        let file = FluidServeSkillInstaller.skillFile(for: .codex, home: self.home)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        for marker in ["<!-- Installed by FluidVoice. Remove it in FluidVoice: FluidMeet settings > Integrations. -->",
                       "<!-- Installed by FluidVoice. Remove it in FluidVoice: Settings > Experimental > Fluid Server. -->",
                       FluidServeSkill.marker(ownerBundleIdentifier: "com.FluidApp.app"),
                       FluidServeSkill.marker(ownerBundleIdentifier: "ai.pichi.voice.other")] {
            let bytes = Data(("---\nname: pichimeet\n---\n" + marker + "\nForeign skill\n").utf8)
            try bytes.write(to: file)
            XCTAssertThrowsError(try FluidServeSkillInstaller.remove(for: .codex, home: self.home))
            XCTAssertNil(AgentPluginLegacySkill.retire(for: .codex, home: self.home), "Someone else's skill is not ours to retire")
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
    }

    func testActualGroundedArtifactIsServedOnlyWithCurrentTranscriptAndValidCitations() throws {
        var session = self.session(title: "Grounded fixture")
        try self.save(session)
        let turn = try XCTUnwrap(PichiMeetingSummaryInput.turns(for: session).first)
        let document = PichiMeetingSummaryDocument(summary: [.init(text: "Fixture summary", evidence: [.init(segmentID: turn.id, quote: turn.text)])],
                                                  decisions: [], actions: [], openQuestions: [])
        func saveArtifact(_ document: PichiMeetingSummaryDocument, hash: String) throws {
            let artifact = PichiMeetingSummaryArtifact(version: 6, transcriptHash: hash, configurationIdentity: "fixture",
                generatedAt: Date(timeIntervalSince1970: 1_700_000_500), document: document)
            try JSONEncoder().encode(artifact).write(to: self.directory(for: session).appendingPathComponent("pichi-meeting-summary.json"))
        }
        try saveArtifact(document, hash: PichiMeetingSummaryInput.fingerprint(session))
        let before = try self.snapshot()
        let result = self.run("meet", "summary", "latest")
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertTrue(result.output.contains("Fixture summary"))
        XCTAssertTrue(result.output.contains(document.copyMarkdown(language: .english, sources: PichiMeetingSummaryInput.turns(for: session))))
        XCTAssertEqual(try self.snapshot(), before, "The read-only helper never rewrites saved sources")
        session.title = "Renamed fixture"
        try self.save(session)
        // Renaming changes no words, so the summary is still served. New words outdate it.
        XCTAssertEqual(FluidServeMeetings.savedSummaries(for: try XCTUnwrap(FluidServeMeetings.entries(root: self.root).first)).count, 1)
        var corrected = session
        corrected.transcriptSegments[0].text += " Another sentence."
        try self.save(corrected)
        XCTAssertTrue(FluidServeMeetings.savedSummaries(for: try XCTUnwrap(FluidServeMeetings.entries(root: self.root).first)).isEmpty)
        try self.save(session)
        var invalid = document
        invalid.summary[0].evidence = [.init(segmentID: UUID(), quote: "Invented quote")]
        try saveArtifact(invalid, hash: PichiMeetingSummaryInput.fingerprint(session))
        XCTAssertTrue(FluidServeMeetings.savedSummaries(for: try XCTUnwrap(FluidServeMeetings.entries(root: self.root).first)).isEmpty)
    }

    // MARK: - Fixtures

    private final class CallCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        var value: Int {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.count
        }

        func increment() {
            self.lock.lock()
            self.count += 1
            self.lock.unlock()
        }
    }

    private final class LineLog: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []

        var lines: [String] {
            self.lock.withLock { self.stored }
        }

        /// Returns how many lines there are now.
        func append(_ line: String) -> Int {
            self.lock.withLock {
                self.stored.append(line)
                return self.stored.count
            }
        }
    }

    /// Socket paths are limited to 104 bytes, so this uses /tmp rather than the long temporary directory.
    private func withLiveSocket(_ stream: MeetingLiveEventStream, _ body: (String) async throws -> Void) async throws {
        let path = "/tmp/fv-\(UUID().uuidString.prefix(8)).sock"
        let (listening, didListen) = AsyncStream.makeStream(of: Void.self)
        let server = Task {
            defer { didListen.finish() }
            try await MeetingLiveSocketServer.run(path: path, stream: stream, onListening: { didListen.finish() })
        }
        defer {
            server.cancel()
            try? FileManager.default.removeItem(atPath: path)
        }
        for await _ in listening {}
        try await body(path)
    }

    /// The command blocks while it streams, so it runs on its own thread.
    private func runLive(
        _ arguments: [String],
        socketPath: String,
        write: @escaping @Sendable (String) -> Void
    ) async -> FluidServeCommand.Result {
        let root: URL = self.root
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: FluidServeCommand.run(
                    arguments: ["meet", "live"] + arguments,
                    root: root,
                    accessEnabled: true,
                    liveSocketPath: socketPath,
                    write: write
                ))
            }
        }
    }

    private func run(_ arguments: String...) -> FluidServeCommand.Result {
        FluidServeCommand.run(
            arguments: arguments,
            root: self.root,
            accessEnabled: true,
            timeZone: TimeZone(secondsFromGMT: 0) ?? .current
        )
    }

    /// Writes a summary the way the app does. By default it is one the app would still show.
    private func saveSummary(
        _ text: String,
        style: String,
        for session: MeetingSession,
        providerID: String? = "on-device",
        transcriptHash: String? = nil,
        promptHash: String? = nil,
        promptVersion: Int? = MeetingSummaryInput.currentPromptVersion,
        transcriptHashVersion: Int? = nil
    ) throws {
        let saved = MeetingSummaryController.SavedSummary(
            transcriptHash: transcriptHash ?? MeetingSummaryInput.fingerprint(MeetingSummaryInput.transcript(for: session)),
            modelID: "model",
            text: text,
            providerID: providerID,
            promptVersion: promptVersion,
            generatedAt: Date(timeIntervalSince1970: 1_700_000_500),
            promptHash: promptHash,
            modelName: "Qwen3.5 9B",
            transcriptHashVersion: transcriptHashVersion
        )
        try JSONEncoder().encode(saved).write(to: self.directory(for: session).appendingPathComponent("manual-summary-\(style).json"))
    }

    private func runProcess(_ tool: URL, _ arguments: [String]) throws -> (output: String, exitCode: Int32) {
        let process = Process()
        let outputURL = self.home.appendingPathComponent("cli-output-\(UUID().uuidString).txt")
        let manager = FileManager.default
        guard manager.createFile(atPath: outputURL.path, contents: nil,
                                 attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        defer { try? manager.removeItem(at: outputURL) }
        let output = try FileHandle(forWritingTo: outputURL)
        defer { try? output.close() }
        process.executableURL = tool
        process.arguments = arguments
        // The native fixture must not wait for exit while a small Pipe blocks the
        // child's output. Keep the complete synthetic reply in its owned directory.
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        if process.isRunning {
            process.terminate()
            let grace = ProcessInfo.processInfo.systemUptime + 1
            while process.isRunning && ProcessInfo.processInfo.systemUptime < grace {
                Thread.sleep(forTimeInterval: 0.01)
            }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            throw NSError(domain: "FluidServeTestOutput", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Synthetic CLI fixture did not finish within ten seconds"])
        }
        process.waitUntilExit()
        // Pichi: an exit status is returned rather than thrown, so tests can check refusals (exit 2).
        guard process.terminationReason == .exit else {
            throw NSError(domain: "FluidServeTestOutput", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Synthetic CLI fixture did not exit normally"])
        }
        let reader = try FileHandle(forReadingFrom: outputURL)
        defer { try? reader.close() }
        let limit = 8 * 1024 * 1024
        var captured = Data()
        while let bytes = try reader.read(upToCount: min(65_536, limit + 1 - captured.count)), !bytes.isEmpty {
            captured.append(bytes)
            guard captured.count <= limit else { throw CocoaError(.fileReadTooLarge) }
        }
        return (String(data: captured, encoding: .utf8) ?? "", process.terminationStatus)
    }

    private func directory(for session: MeetingSession) -> URL {
        self.root.appendingPathComponent(session.id.uuidString, isDirectory: true)
    }

    /// Writes the session the way the app's store does: ISO 8601 dates in `<id>/session.json`.
    private func save(_ session: MeetingSession) throws {
        let directory = self.directory(for: session)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(session).write(to: directory.appendingPathComponent("session.json"))
    }

    private func snapshot() throws -> [String: Date] {
        var result: [String: Date] = [:]
        let enumerator = FileManager.default.enumerator(at: self.root, includingPropertiesForKeys: [.contentModificationDateKey])
        while let url = enumerator?.nextObject() as? URL {
            result[url.path] = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }
        return result
    }

    private func mediaTime(_ seconds: TimeInterval) -> MeetingMediaTime {
        MeetingMediaTime(value: Int64(seconds * 1000), timescale: 1000)
    }

    /// Three kept turns and one echo. One speaker was merged into Priya, and one turn has two voices.
    private func session(title: String, startedAt: Date = Date(timeIntervalSince1970: 1_700_000_000)) -> MeetingSession {
        var session = MeetingSession(
            configuration: MeetingCaptureConfiguration(
                mode: .inRoom,
                title: title,
                microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic", displayName: "Mic")
            ),
            startedAt: startedAt,
            timebase: MeetingTimebaseMetadata(
                startedHostTime: 1,
                machTimebaseNumerator: 1,
                machTimebaseDenominator: 1,
                firstPresentationTime: self.mediaTime(0)
            )
        )
        let trackID = UUID()
        session.audioTracks = [.init(id: trackID, kind: .microphone, sourceIdentifier: "fixture", sourceDisplayName: "Fixture microphone",
                                     format: nil, timebase: session.timebase, health: .waiting, chunks: [])]
        let priya = UUID()
        let marcus = UUID()
        let mergedAway = UUID()
        func speaker(_ id: UUID, _ name: String, mergedInto: UUID? = nil) -> MeetingSessionSpeaker {
            var speaker = MeetingSessionSpeaker(
                id: id,
                displayName: name,
                diarizationClusterID: nil,
                trackKind: .microphone,
                isLocalUser: false,
                identityCandidates: []
            )
            speaker.mergedIntoSpeakerID = mergedInto
            return speaker
        }
        func turn(_ start: TimeInterval, _ speakerID: UUID?, _ text: String) -> MeetingTranscriptSegment {
            MeetingTranscriptSegment(
                id: UUID(),
                start: self.mediaTime(start),
                end: self.mediaTime(start + 5),
                sourceTrackID: trackID,
                speakerID: speakerID,
                text: text,
                revision: 0,
                status: .final,
                overlap: .none,
                completeness: .complete
            )
        }
        session.speakers = [speaker(priya, "Priya"), speaker(marcus, "Marcus"), speaker(mergedAway, "Speaker 3", mergedInto: priya)]
        var echo = turn(12, marcus, "echo of the far side")
        echo.isLikelyEcho = true
        var overlapping = turn(30, nil, "two people at once")
        overlapping.attributionState = .overlappingSpeakers
        var assigned = turn(20, mergedAway, "merged speaker keeps the name")
        assigned.attributionState = .assigned
        session.transcriptSegments = [overlapping, turn(10, marcus, "first words"), echo, assigned]
        session.state = .completed
        session.endedAt = startedAt.addingTimeInterval(600)
        return session
    }
}
