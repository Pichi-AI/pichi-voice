@testable import FluidVoice_Debug
import Darwin
import Foundation
import XCTest

@MainActor
final class FluidServeTests: XCTestCase {
    private var root: URL!
    private var home: URL!
    /// Stands in for the app's "meetings are shared" setting, so tests never touch the real one.
    private let sharing = SharingBox()

    override func setUpWithError() throws {
        let physical = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(physical) }
        let base = URL(fileURLWithPath: String(cString: physical)).appendingPathComponent("FluidServeTests-\(UUID().uuidString)", isDirectory: true)
        self.root = base.appendingPathComponent("Meetings", isDirectory: true)
        self.home = base.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: self.home, withIntermediateDirectories: true)
        self.sharing.value = false
        self.sharing.otherAgents = false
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

        for arguments in [["meet", "list"], ["meet", "show", "latest"], ["meet", "search", "merged"], ["meet", "summary", "latest"]] {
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
        let skill = FluidServeSkill.document(toolPath: "/fixture/fluidvoice", ownerBundleIdentifier: "synthetic.voice.fixture", appName: "Fixture Voice")
        XCTAssertTrue(skill.contains("normal permission-approval flow"))
        XCTAssertTrue(skill.contains("Do not disable the sandbox"))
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

    // MARK: - Skill

    func testSkillIsAddedUpdatedAndRemovedOnlyWhereItBelongs() throws {
        let agent = FluidServeSkillInstaller.Agent.claudeCode
        let tool = "/Applications/FluidVoice.app/Contents/Helpers/fluidvoice"
        XCTAssertEqual(FluidServeSkillInstaller.status(for: agent, toolPath: tool, home: self.home), .agentNotFound)

        try FileManager.default.createDirectory(at: self.home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        XCTAssertEqual(FluidServeSkillInstaller.status(for: agent, toolPath: tool, home: self.home), .notInstalled)
        XCTAssertEqual(FluidServeSkillInstaller.status(for: .codex, toolPath: tool, home: self.home), .agentNotFound)

        try FluidServeSkillInstaller.install(for: agent, toolPath: tool, home: self.home)
        let file = FluidServeSkillInstaller.skillFile(for: agent, home: self.home)
        XCTAssertEqual(file.path, self.home.path + "/.claude/skills/pichimeet/SKILL.md")
        let written = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(written.hasPrefix("---\nname: pichimeet\ndescription: \""))
        let description = try XCTUnwrap(written.split(separator: "\n").dropFirst(2).first)
        XCTAssertTrue(description.hasSuffix("\""), "The description is one quoted line, so a colon inside it cannot break the header")
        XCTAssertEqual(description.filter { $0 == "\"" }.count, 2)
        XCTAssertEqual(written.split(separator: "\n", omittingEmptySubsequences: false)[3], "---")
        XCTAssertTrue(written.contains("'\(tool)' meet list"))
        XCTAssertEqual(FluidServeSkillInstaller.status(for: agent, toolPath: tool, home: self.home), .installed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: self.home.appendingPathComponent(".codex").path), "Adding one tool's skill must not create the other tool's folder")

        let moved = "/Users/someone/Apps/FluidVoice.app/Contents/Helpers/fluidvoice"
        XCTAssertEqual(FluidServeSkillInstaller.status(for: agent, toolPath: moved, home: self.home), .needsUpdate)
        try FluidServeSkillInstaller.install(for: agent, toolPath: moved, home: self.home)
        XCTAssertEqual(FluidServeSkillInstaller.status(for: agent, toolPath: moved, home: self.home), .installed)

        try FluidServeSkillInstaller.remove(for: agent, home: self.home)
        XCTAssertEqual(FluidServeSkillInstaller.status(for: agent, toolPath: moved, home: self.home), .notInstalled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNoThrow(try FluidServeSkillInstaller.remove(for: agent, home: self.home), "Removing twice is harmless")
    }

    func testASkillInstalledByAnEarlierBuildIsStillOursAndJustNeedsUpdating() throws {
        let file = FluidServeSkillInstaller.skillFile(for: .claudeCode, home: self.home)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let earlier = "---\nname: pichimeet\n---\n\(FluidServeSkillInstaller.marker)\n\nOld text.\n"
        try Data(earlier.utf8).write(to: file)

        XCTAssertEqual(FluidServeSkillInstaller.status(for: .claudeCode, toolPath: "/x/fluidvoice", home: self.home), .needsUpdate)
        try FluidServeSkillInstaller.install(for: .claudeCode, toolPath: "/x/fluidvoice", home: self.home)
        XCTAssertEqual(FluidServeSkillInstaller.status(for: .claudeCode, toolPath: "/x/fluidvoice", home: self.home), .installed)
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains(FluidServeSkillInstaller.marker))
    }

    func testTheSkillIsNamedPichimeetEverywhereItIsShown() throws {
        XCTAssertEqual(FluidServeSkill.name, "pichimeet")
        let document = FluidServeSkillInstaller.skillDocument(toolPath: "/x/fv-serve")
        XCTAssertTrue(document.hasPrefix("---\nname: pichimeet\n"))
        XCTAssertTrue(FluidServeSkill.agentInstructions(toolPath: "/x/fv-serve", appName: "Pichi Voice").contains("a skill named \"pichimeet\""))
        XCTAssertEqual(FluidServeSkillInstaller.starterPrompt, "Use the pichimeet skill to list my recent meetings.")
        for text in [document, FluidServeSkill.agentInstructions(toolPath: "/x/fv-serve", appName: "Pichi Voice")] {
            XCTAssertFalse(text.localizedCaseInsensitiveContains("fluid"), "No text an agent reads names the upstream product")
        }
    }

    func testTheSkillAnEarlierBuildAddedUnderTheOldNameIsReplacedNotDuplicated() throws {
        let agent = FluidServeSkillInstaller.Agent.claudeCode
        let tool = "/x/fv-serve"
        let legacy = FluidServeSkillInstaller.skillFile(for: agent, home: self.home, name: FluidServeSkill.legacyName)
        XCTAssertEqual(legacy.path, self.home.path + "/.claude/skills/fluidmeet/SKILL.md")
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("---\nname: fluidmeet\n---\n\(FluidServeSkillInstaller.marker)\n\nOld text.\n".utf8).write(to: legacy)

        XCTAssertEqual(FluidServeSkillInstaller.status(for: agent, toolPath: tool, home: self.home), .needsUpdate,
                       "The old copy shows as an update, not as missing")
        try FluidServeSkillInstaller.install(for: agent, toolPath: tool, home: self.home)
        XCTAssertEqual(FluidServeSkillInstaller.status(for: agent, toolPath: tool, home: self.home), .installed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path), "Only one skill answers to meetings")
        XCTAssertTrue(FileManager.default.fileExists(atPath: FluidServeSkillInstaller.skillFile(for: agent, home: self.home).path))
        let kept = try FileManager.default.contentsOfDirectory(atPath: legacy.deletingLastPathComponent().path)
        XCTAssertEqual(kept.count, 1, "The old text is parked for recovery, never deleted")
    }

    func testRemovingTheSkillAlsoRemovesTheOldNameButNeverSomeoneElsesCopy() throws {
        let agent = FluidServeSkillInstaller.Agent.codex
        let tool = "/x/fv-serve"
        let legacy = FluidServeSkillInstaller.skillFile(for: agent, home: self.home, name: FluidServeSkill.legacyName)
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        let theirs = "---\nname: fluidmeet\ndescription: mine\n---\nHand written.\n"
        try Data(theirs.utf8).write(to: legacy)

        XCTAssertEqual(FluidServeSkillInstaller.status(for: agent, toolPath: tool, home: self.home), .notInstalled,
                       "A hand-written skill under the old name is not ours to update")
        try FluidServeSkillInstaller.install(for: agent, toolPath: tool, home: self.home)
        try FluidServeSkillInstaller.remove(for: agent, home: self.home)
        XCTAssertEqual(try String(contentsOf: legacy, encoding: .utf8), theirs, "Install and removal leave it untouched")
    }

    func testASkillForThisAppsOldCommandNameIsMigrated() throws {
        let tool = "/Applications/FluidVoice.app/Contents/Helpers/fluidvoice"
        try FluidServeSkillInstaller.install(for: .claudeCode, toolPath: "/Applications/FluidVoice.app/Contents/Helpers/fv-serve", home: self.home)
        try FluidServeSkillInstaller.install(for: .codex, toolPath: "/Applications/FluidVoice Dev.app/Contents/Helpers/fv-serve", home: self.home)

        XCTAssertEqual(FluidServeSkillInstaller.migrateLegacySkills(toolPath: tool, home: self.home), [.claudeCode])
        XCTAssertEqual(FluidServeSkillInstaller.status(for: .claudeCode, toolPath: tool, home: self.home), .installed)
        XCTAssertEqual(
            FluidServeSkillInstaller.status(for: .codex, toolPath: "/Applications/FluidVoice Dev.app/Contents/Helpers/fv-serve", home: self.home),
            .installed,
            "Another copy of the app owns its own skill"
        )
    }

    func testMigrationLeavesSomeoneElsesSkillAlone() throws {
        let file = FluidServeSkillInstaller.skillFile(for: .claudeCode, home: self.home)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let theirs = "---\nname: fluidmeet\n---\n'/x/fv-serve' meet list\n"
        try Data(theirs.utf8).write(to: file)

        XCTAssertEqual(FluidServeSkillInstaller.migrateLegacySkills(toolPath: "/x/fluidvoice", home: self.home), [])
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), theirs)
    }

    func testSomeoneElsesSkillOfTheSameNameIsLeftAlone() throws {
        let agent = FluidServeSkillInstaller.Agent.codex
        let file = FluidServeSkillInstaller.skillFile(for: agent, home: self.home)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let theirs = "---\nname: pichimeet\ndescription: mine\n---\nHand written.\n"
        try Data(theirs.utf8).write(to: file)

        XCTAssertEqual(FluidServeSkillInstaller.status(for: agent, toolPath: "/x/fluidvoice", home: self.home), .foreign)
        XCTAssertThrowsError(try FluidServeSkillInstaller.install(for: agent, toolPath: "/x/fluidvoice", home: self.home))
        XCTAssertThrowsError(try FluidServeSkillInstaller.remove(for: agent, home: self.home))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), theirs)
    }

    func testSkillCommandPrintsExactlyWhatTheAppInstallsEvenWithAccessOff() throws {
        let tool = "/Applications/FluidVoice.app/Contents/Helpers/fluidvoice"
        try self.save(self.session(title: "Private planning"))
        let printed = FluidServeCommand.run(arguments: ["skill"], root: self.root, accessEnabled: false, toolPath: tool, ownerBundleIdentifier: AppBrand.bundleIdentifier, appName: AppBrand.appName)

        XCTAssertEqual(printed.exitCode, 0)
        XCTAssertEqual(printed.output + "\n", FluidServeSkillInstaller.skillDocument(toolPath: tool), "Saved to a file, it is the same skill the buttons install")
        XCTAssertFalse(printed.output.contains("Private planning"), "The skill text carries no meeting data")

        // Saved by an agent into a skills folder, the app recognises it as its own and up to date.
        let file = FluidServeSkillInstaller.skillFile(for: .claudeCode, home: self.home)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((printed.output + "\n").utf8).write(to: file)
        XCTAssertEqual(FluidServeSkillInstaller.status(for: .claudeCode, toolPath: tool, home: self.home), .installed)
    }

    func testCopyInstructionsGivesAnAgentTheCommandAndSaysCopiedOnlyIfItWas() {
        let tool = URL(fileURLWithPath: "/Applications/Fluid Voice.app/Contents/Helpers/fluidvoice")
        var clipboard: String?
        let model = self.model(tool: tool, check: { _ in .working(meetings: 0) }, copy: {
            clipboard = $0
            return true
        })
        XCTAssertFalse(model.copiedAgentInstructions)
        model.copyAgentInstructions()
        XCTAssertTrue(model.copiedAgentInstructions)
        XCTAssertNil(model.issue)
        XCTAssertTrue(self.sharing.value, "Copying instructions for another agent starts sharing too")
        XCTAssertEqual(clipboard, FluidServeSkill.agentInstructions(toolPath: tool.path, appName: AppBrand.appName))
        XCTAssertEqual(clipboard?.contains("'/Applications/Fluid Voice.app/Contents/Helpers/fluidvoice' skill"), true, "The path is quoted, so a space in it still works")
        XCTAssertEqual(clipboard?.contains("pichimeet"), true)

        let refused = self.model(tool: tool, check: { _ in .working(meetings: 0) }, copy: { _ in false })
        self.sharing.value = false
        refused.copyAgentInstructions()
        XCTAssertFalse(refused.copiedAgentInstructions)
        XCTAssertNotNil(refused.issue)
        XCTAssertFalse(self.sharing.value, "A failed copy must not start sharing")

        let missing = self.model(tool: nil, check: { _ in .working(meetings: 0) }, copy: { _ in true })
        missing.copyAgentInstructions()
        XCTAssertFalse(missing.copiedAgentInstructions, "Nothing to copy when this build has no fluidvoice")
    }

    func testAnOddlyNamedAppFolderCannotChangeWhatThePastedCommandRuns() {
        XCTAssertEqual(FluidServeSkill.shellQuoted("/Applications/FluidVoice.app/x"), "'/Applications/FluidVoice.app/x'")
        let nasty = "/Apps/It's \"mine\" $(touch /tmp/x) `id`/FluidVoice.app/Contents/Helpers/fluidvoice"
        let quoted = FluidServeSkill.shellQuoted(nasty)
        XCTAssertEqual(quoted, "'/Apps/It'\\''s \"mine\" $(touch /tmp/x) `id`/FluidVoice.app/Contents/Helpers/fluidvoice'")
        // Every single quote in the path is closed, escaped and reopened, so nothing sits outside quotes.
        XCTAssertEqual(quoted.components(separatedBy: "'\\''").joined().filter { $0 == "'" }.count, 2)
        XCTAssertTrue(FluidServeSkill.agentInstructions(toolPath: nasty, appName: AppBrand.appName).contains(quoted + " skill"))
        XCTAssertTrue(FluidServeSkill.document(toolPath: nasty, ownerBundleIdentifier: AppBrand.bundleIdentifier, appName: AppBrand.appName).contains(quoted + " meet list"))
    }

    func testOneRowsSuccessDoesNotWipeAnotherRowsError() async throws {
        try FileManager.default.createDirectory(at: self.home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        let theirs = FluidServeSkillInstaller.skillFile(for: .codex, home: self.home)
        try FileManager.default.createDirectory(at: theirs.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("---\nname: pichimeet\n---\nHand written.\n".utf8).write(to: theirs)
        let model = self.model(tool: URL(fileURLWithPath: "/x/fluidvoice"), check: { _ in .working(meetings: 0) }, copy: { _ in true })
        await model.refresh()

        await model.install(.codex)
        let problem = try XCTUnwrap(model.issue)
        await model.install(.claudeCode)
        XCTAssertEqual(model.notices[.claudeCode], .added)
        XCTAssertEqual(model.issue, problem, "Claude Code succeeding says nothing about Codex")
        model.copyAgentInstructions()
        XCTAssertEqual(model.issue, problem)
    }

    func testCodexLinkOpensANewChatWithThePromptTypedIn() throws {
        let url = try XCTUnwrap(FluidServeSkillInstaller.codexNewChatURL(prompt: "List my meetings & notes?"))
        XCTAssertEqual(url.scheme, "codex")
        XCTAssertEqual(url.host, "threads")
        XCTAssertEqual(url.path, "/new")
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(items.first { $0.name == "prompt" }?.value, "List my meetings & notes?", "The prompt survives encoding intact")
        XCTAssertEqual(items.first { $0.name == "mode" }?.value, "codex")
        XCTAssertEqual(url.absoluteString.components(separatedBy: "&").count, 2, "An ampersand in the prompt must not start a new parameter")
        XCTAssertTrue(FluidServeSkillInstaller.starterPrompt.contains(FluidServeSkillInstaller.skillName))
    }

    // MARK: - Settings feedback

    func testPressingAddConfirmsOnlyOnceTheFileIsThereAndRemoveSaysRemoved() async throws {
        try FileManager.default.createDirectory(at: self.home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        let tool = URL(fileURLWithPath: "/Applications/FluidVoice.app/Contents/Helpers/fluidvoice")
        let model = self.model(tool: tool, check: { _ in .working(meetings: 3) })
        let file = FluidServeSkillInstaller.skillFile(for: .claudeCode, home: self.home)

        await model.refresh()
        XCTAssertEqual(model.statuses[.claudeCode], .notInstalled)
        XCTAssertEqual(model.statuses[.codex], .agentNotFound)
        XCTAssertNil(model.check, "Nothing is shared, so the command is not even run")
        XCTAssertFalse(self.sharing.value)
        XCTAssertNil(model.notices[.claudeCode])

        await model.install(.claudeCode)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(model.statuses[.claudeCode], .installed)
        XCTAssertEqual(model.notices[.claudeCode], .added)
        XCTAssertNil(model.issue)
        XCTAssertNil(model.notices[.codex], "Adding one tool's skill says nothing about the other")
        XCTAssertTrue(self.sharing.value, "Adding an agent is what starts sharing; there is no separate switch")
        XCTAssertEqual(model.check, .working(meetings: 3))

        await model.remove(.claudeCode)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(model.statuses[.claudeCode], .notInstalled)
        XCTAssertEqual(model.notices[.claudeCode], .removed)
        XCTAssertFalse(self.sharing.value, "Removing the last skill stops sharing")
        XCTAssertNil(model.check)
    }

    func testAnAgentSetUpFromCopiedInstructionsKeepsAccessUntilTheUserStopsIt() async throws {
        try FileManager.default.createDirectory(at: self.home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        let model = self.model(tool: URL(fileURLWithPath: "/x/fluidvoice"))
        await model.install(.claudeCode)
        model.copyAgentInstructions()
        XCTAssertTrue(model.otherAgentsShared)
        XCTAssertFalse(
            model.sharedOnlyWithOtherAgents,
            "Access is one switch: with a skill installed, stopping other agents would stop nothing, so it is not offered"
        )

        // Removing the last skill FluidVoice can see must not cut off the agent it cannot see.
        await model.remove(.claudeCode)
        XCTAssertEqual(model.statuses[.claudeCode], .notInstalled)
        XCTAssertTrue(self.sharing.value)
        XCTAssertTrue(model.otherAgentsShared)
        XCTAssertTrue(model.sharedOnlyWithOtherAgents, "Now stopping them turns access off, so it is offered")

        await model.stopSharingWithOtherAgents()
        XCTAssertFalse(model.otherAgentsShared)
        XCTAssertFalse(self.sharing.otherAgents)
        XCTAssertFalse(self.sharing.value, "With no skill left and other agents stopped, nothing is shared")
        XCTAssertNil(model.check)
    }

    func testStoppingOtherAgentsLeavesSharingOnForAnAgentThatStillHasTheSkill() async throws {
        try FileManager.default.createDirectory(at: self.home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        let model = self.model(tool: URL(fileURLWithPath: "/x/fluidvoice"))
        await model.install(.claudeCode)
        model.copyAgentInstructions()

        await model.stopSharingWithOtherAgents()
        XCTAssertFalse(model.otherAgentsShared)
        XCTAssertTrue(self.sharing.value, "Claude Code still has the skill")
    }

    func testSharingLeftOnByAnEarlierBuildWithNoSkillsShowsAsOtherAgentsSoItCanBeStopped() async {
        self.sharing.value = true
        let model = self.model(tool: URL(fileURLWithPath: "/x/fluidvoice"))
        XCTAssertFalse(model.otherAgentsShared)

        await model.refresh()
        XCTAssertTrue(model.otherAgentsShared)
        XCTAssertTrue(self.sharing.otherAgents)

        await model.stopSharingWithOtherAgents()
        XCTAssertFalse(self.sharing.value)
    }

    func testASlowRemoveCannotSwitchSharingOffAfterAnotherAgentWasAdded() async throws {
        for folder in [".claude", ".codex"] {
            try FileManager.default.createDirectory(at: self.home.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        let tool = URL(fileURLWithPath: "/x/fluidvoice")
        try FluidServeSkillInstaller.install(for: .claudeCode, toolPath: tool.path, home: self.home)
        self.sharing.value = true
        let gate = FirstCallGate()
        let model = self.model(tool: tool, check: { _ in
            gate.holdFirstCall()
            return .working(meetings: 0)
        })

        // The remove has read "no skill anywhere" and is stuck waiting on the meeting reader.
        let remove = Task { await model.remove(.claudeCode) }
        while !gate.firstCallIsWaiting {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let add = Task { await model.install(.codex) }
        try await Task.sleep(nanoseconds: 200_000_000)
        gate.release()
        await remove.value
        await add.value

        XCTAssertEqual(model.statuses[.codex], .installed)
        XCTAssertTrue(self.sharing.value, "Codex has the skill, so meetings stay shared")
        XCTAssertFalse(model.otherAgentsShared, "A remove must not be read as another agent being set up")
        XCTAssertNotNil(model.check)
    }

    func testSharingStaysOnWhileAnyAgentStillHasTheSkill() async throws {
        for folder in [".claude", ".codex"] {
            try FileManager.default.createDirectory(at: self.home.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        let model = self.model(tool: URL(fileURLWithPath: "/x/fluidvoice"))
        await model.install(.claudeCode)
        await model.install(.codex)
        XCTAssertTrue(self.sharing.value)

        await model.remove(.claudeCode)
        XCTAssertTrue(self.sharing.value, "Codex still has the skill")
        XCTAssertEqual(model.statuses[.codex], .installed)

        await model.remove(.codex)
        XCTAssertFalse(self.sharing.value)
    }

    func testAnAddThatCannotHappenIsReportedAndNotConfirmed() async throws {
        let file = FluidServeSkillInstaller.skillFile(for: .codex, home: self.home)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let theirs = "---\nname: pichimeet\ndescription: mine\n---\nHand written.\n"
        try Data(theirs.utf8).write(to: file)
        let model = self.model(tool: URL(fileURLWithPath: "/x/fluidvoice"), check: { _ in .working(meetings: 0) })

        await model.refresh()
        XCTAssertEqual(model.statuses[.codex], .foreign)
        await model.install(.codex)

        XCTAssertEqual(model.statuses[.codex], .foreign)
        XCTAssertNil(model.notices[.codex])
        XCTAssertNotNil(model.issue)
        XCTAssertFalse(self.sharing.value, "A failed add must not start sharing")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), theirs)
    }

    func testASkillFromAMovedAppIsReportedAsUpdatedNotAdded() async throws {
        try FluidServeSkillInstaller.install(for: .claudeCode, toolPath: "/Old/FluidVoice.app/Contents/Helpers/fluidvoice", home: self.home)
        let model = self.model(tool: URL(fileURLWithPath: "/New/FluidVoice.app/Contents/Helpers/fluidvoice"), check: { _ in .working(meetings: 1) })

        await model.refresh()
        XCTAssertEqual(model.statuses[.claudeCode], .needsUpdate)
        await model.install(.claudeCode)

        XCTAssertEqual(model.statuses[.claudeCode], .installed)
        XCTAssertEqual(model.notices[.claudeCode], .updated)
    }

    func testASlowCheckThatFinishesLateDoesNotOverwriteANewerAnswer() async throws {
        try FileManager.default.createDirectory(at: self.home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        let tool = URL(fileURLWithPath: "/Applications/FluidVoice.app/Contents/Helpers/fluidvoice")
        let gate = FirstCallGate()
        let model = self.model(tool: tool, check: { _ in
            gate.holdFirstCall()
            return .working(meetings: 2)
        })

        // The first refresh reads "not added", then waits inside the check.
        self.sharing.value = true
        let slow = Task { await model.refresh() }
        while !gate.firstCallIsWaiting {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        // Meanwhile the skill is added and a second refresh completes.
        await model.install(.claudeCode)
        XCTAssertEqual(model.statuses[.claudeCode], .installed)
        XCTAssertEqual(model.notices[.claudeCode], .added)

        gate.release()
        _ = await slow.value
        XCTAssertEqual(model.statuses[.claudeCode], .installed, "The late, older answer must be dropped")
        XCTAssertFalse(model.isChecking)
    }

    func testTheCommandIsNotRunWhileAccessIsOff() async {
        let calls = CallCounter()
        let model = self.model(tool: URL(fileURLWithPath: "/x/fluidvoice"), check: { _ in
            calls.increment()
            return .working(meetings: 9)
        })

        await model.refresh()
        XCTAssertNil(model.check)
        XCTAssertEqual(calls.value, 0)

        self.sharing.value = true
        await model.refresh()
        XCTAssertEqual(model.check, .working(meetings: 9))
        XCTAssertEqual(calls.value, 1, "One run per refresh; nothing polls")
    }

    func testEachStateHasItsOwnWordAndNeverReadsLikeAButton() {
        let statuses: [FluidServeSkillInstaller.Status?] = [nil, .agentNotFound, .notInstalled, .installed, .needsUpdate, .foreign]
        let titles = statuses.map { MeetingAgentIntegrations.state(for: $0, language: .english).title }
        XCTAssertEqual(Set(titles).count, titles.count)
        XCTAssertEqual(MeetingAgentIntegrations.state(for: .installed, language: .english).title, "Skill added")
        XCTAssertEqual(MeetingAgentIntegrations.state(for: .notInstalled, language: .english).title, "Not added")
        for title in titles {
            XCTAssertFalse(title.hasPrefix("Remove"), title)
            XCTAssertFalse(title.hasPrefix("Add "), title)
        }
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

        // The real program reports its own real location, which is what a pasted command must contain.
        let printed = try self.runProcess(tool, ["skill"]).output
        XCTAssertEqual(printed, FluidServeSkillInstaller.skillDocument(
            toolPath: tool.resolvingSymlinksInPath().path, ownerBundleIdentifier: identity, appName: "Fixture voice app"))

        // Skills and pasted instructions from before the rename call the old name.
        // Pichi: the app's own alias is checked in place and then recreated beside the fixture copy,
        // so the old name runs under the fixture identity rather than the real app's.
        let bundledAlias = bundled.deletingLastPathComponent().appendingPathComponent(FluidServeSkillInstaller.legacyToolName)
        let aliasTarget = try FileManager.default.destinationOfSymbolicLink(atPath: bundledAlias.path)
        XCTAssertEqual(aliasTarget, FluidServeMeetings.toolName)
        let alias = tool.deletingLastPathComponent().appendingPathComponent(FluidServeSkillInstaller.legacyToolName)
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: aliasTarget)
        XCTAssertEqual(try self.runProcess(alias, ["skill"]).output, printed, "The old name runs the same program and prints the new path")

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
            XCTAssertEqual(FluidServeSkillInstaller.status(for: .codex, toolPath: "/x/pichivoice", home: self.home), .foreign)
            XCTAssertThrowsError(try FluidServeSkillInstaller.install(for: .codex, toolPath: "/x/pichivoice", home: self.home))
            XCTAssertThrowsError(try FluidServeSkillInstaller.remove(for: .codex, home: self.home))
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

    private final class SharingBox {
        var value = false
        var otherAgents = false
    }

    private func model(
        tool: URL?,
        check: @escaping @Sendable (URL) -> FluidServeSelfCheck.Outcome = { _ in .working(meetings: 0) },
        copy: @escaping (String) -> Bool = { _ in true }
    ) -> FluidServeSettingsModel {
        let sharing = self.sharing
        return FluidServeSettingsModel(
            home: self.home,
            toolURL: { tool },
            selfCheck: check,
            copyToClipboard: copy,
            isSharing: { sharing.value },
            setSharing: { sharing.value = $0 },
            isOtherAgentsShared: { sharing.otherAgents },
            setOtherAgentsShared: { sharing.otherAgents = $0 }
        )
    }

    /// Holds the first caller until released; later callers pass straight through.
    private final class FirstCallGate: @unchecked Sendable {
        private let lock = NSLock()
        private let released = DispatchSemaphore(value: 0)
        private var calls = 0
        private var waiting = false

        var firstCallIsWaiting: Bool {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.waiting
        }

        func holdFirstCall() {
            self.lock.lock()
            self.calls += 1
            let isFirst = self.calls == 1
            if isFirst { self.waiting = true }
            self.lock.unlock()
            if isFirst { self.released.wait() }
        }

        func release() {
            self.released.signal()
        }
    }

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
