@preconcurrency import AVFoundation
import CoreMedia
import CryptoKit
import Foundation
@testable import PichiVoiceMobile
import SwiftUI
import UIKit
import XCTest

/// The recording screen and the finished transcript inside the production root, driven by the
/// production coordinator with invented speech. With `PICHI_LAYOUT_SHOTS` set to a host directory
/// the test also waits at each state for the host to photograph the simulator. `PICHI_LAYOUT_PICTURES`
/// names a host directory for the pictures that the tests take of their own window.
@MainActor
final class MobileRecordingPagesLayoutTests: XCTestCase {
    func testRecordingPagesRenderThroughTheProductionRoot() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("The synthetic recording window belongs on a task-owned simulator")
        #else
        let environment = ProcessInfo.processInfo.environment
        let variants = (environment["PICHI_LAYOUT_VARIANTS"] ?? "en-light").split(separator: ",").map(String.init)
        let previousLanguage = environment["PICHI_INTERFACE_LANGUAGE"]
        addTeardownBlock {
            if let previousLanguage {
                setenv("PICHI_INTERFACE_LANGUAGE", previousLanguage, 1)
            } else {
                unsetenv("PICHI_INTERFACE_LANGUAGE")
            }
        }
        for variant in variants {
            try await self.render(Variant(variant), shots: environment["PICHI_LAYOUT_SHOTS"].map { URL(fileURLWithPath: $0) })
        }
        #endif
    }

    func testTwoWindowsCanAnnounceTheSameStopOnlyOnce() {
        let session = UUID()
        XCTAssertFalse(MobileMeetingOperations.claimStopAnnouncement(for: session, in: .background))
        XCTAssertFalse(MobileMeetingOperations.claimStopAnnouncement(for: session, in: .inactive))
        XCTAssertTrue(MobileMeetingOperations.claimStopAnnouncement(for: session, in: .active))
        XCTAssertFalse(MobileMeetingOperations.claimStopAnnouncement(for: session, in: .active))
        XCTAssertTrue(MobileMeetingOperations.claimStopAnnouncement(for: UUID(), in: .active))
    }

    func testTheStoppedPageHoldsEveryWordAndNothingToSave() throws {
        let speech = InventedSpeech(russian: false)
        let fixture = try Fixture(speech: speech, storage: .retainedFiles)
        addTeardownBlock { await fixture.cleanup() }
        var session = MeetingSession(configuration: fixture.configuration, timebase: fixture.capture.track.timebase)
        session.audioTracks = [fixture.capture.track]
        session.speakers = speech.speakers
        session.transcriptSegments = Array(speech.segments.prefix(3))
        let rows = session.transcriptSegments
        var heard = MeetingLiveTranscriptSnapshot.empty
        heard.utterances = rows.prefix(2).map {
            .init(id: $0.id, speaker: .you, text: $0.text, start: $0.start.seconds, end: $0.end.seconds)
        }
        let draft = MeetingLivePartial(id: UUID(), text: "invented end", start: 2, end: 3)
        heard.partials[.you] = draft
        var written = heard
        written.utterances = [heard.utterances[0]]
        written.utterances[0].text = "Joined words"

        let page = MobileStoppedText.page(of: session, heard: heard, written: written, lasted: 5)
        XCTAssertEqual(page.transcriptSegments.map(\.text), ["Joined words", "", rows[2].text, "invented end"],
                       "Spelled by the dictionary, and a word that came later stays as it was heard")
        XCTAssertEqual(page.transcriptSegments.map(\.id), rows.map(\.id) + [draft.id])
        XCTAssertEqual(page.transcriptSegments.last?.speakerID, rows[2].speakerID, "The last words go on with the speaker before them")
        let paragraphs = MeetingTranscriptExporter.displayParagraphs(for: page.transcriptSegments, in: page)
        XCTAssertEqual(paragraphs.count, 1, "and in the same paragraph")
        XCTAssertEqual(page.duration, 5, accuracy: 0.01)
        XCTAssertTrue(page.processingAttempts.isEmpty, "The finished transcription is another text")
        XCTAssertEqual(session.transcriptSegments, rows)

        var ahead = session
        ahead.transcriptSegments[2].start.value = 2000
        ahead.transcriptSegments[2].end.value = 2280
        XCTAssertEqual(MobileStoppedText.page(of: ahead, heard: heard, written: written, lasted: 5).transcriptSegments.count, 3,
                       "Words that the recording already holds are not shown twice")
        var renamed = session
        renamed.title = "Renamed"
        XCTAssertEqual(page.titled(as: renamed).title, "Renamed")
        XCTAssertEqual(page.titled(as: renamed).transcriptSegments, page.transcriptSegments)
        XCTAssertEqual(page.titled(as: nil), page)

        var opened = MobileStoppedText(sessionID: session.id, live: heard)
        XCTAssertEqual(opened.longestWait, .seconds(2))
        opened.page = page
        XCTAssertGreaterThan(opened.longestWait, .seconds(2))
        XCTAssertEqual(MobileStoppedText.following(opened, live: written, of: session.id)?.page, page, "Newer words do not close the page")
        XCTAssertNil(MobileStoppedText.following(opened, live: written, of: UUID())?.page)
    }

    func testOnlyOneExplanationShowsAboveStop() {
        func notice(
            paused: Bool = false,
            availability: MeetingLiveAvailability = .available,
            hasText: Bool = false,
            quicker: String? = nil,
            waits: Bool = false,
            speakers: MeetingSpeakerProcessingMode? = .streaming,
            compact: Bool = false,
            shows: Bool = true
        ) -> MobileRecordingNotice? {
            MobileRecordingNotice.current(
                isPaused: paused,
                availability: availability,
                hasText: hasText,
                quickerModel: quicker,
                waitsForPhrases: waits,
                speakerLabels: speakers,
                isCompactHeight: compact,
                showsContent: shows
            )
        }
        XCTAssertEqual(
            notice(paused: true, availability: .degraded(reason: "Behind")),
            .paused,
            "A pause explains itself before anything about captions"
        )
        XCTAssertEqual(notice(availability: .unavailable(reason: "No model")), .captions("No model"))
        XCTAssertEqual(notice(availability: .degraded(reason: "Behind"), hasText: true), .captions("Behind"))
        XCTAssertEqual(notice(), .speakerLabels(whileRecording: true))
        XCTAssertEqual(notice(speakers: .afterRecording), .speakerLabels(whileRecording: false))
        XCTAssertNil(notice(hasText: true), "The hint about names leaves with the first words")
        XCTAssertNil(notice(speakers: nil))
        XCTAssertNil(notice(compact: true))
        XCTAssertNil(notice(availability: .unavailable(reason: "No model"), shows: false))
        XCTAssertEqual(notice(paused: true, shows: false), .paused)
        for hasText in [false, true] {
            XCTAssertEqual(notice(hasText: hasText, quicker: "GigaAM"), .slowModel(quicker: "GigaAM"), "Late text explains itself all along")
        }
        XCTAssertEqual(notice(paused: true, quicker: "GigaAM"), .paused)
        XCTAssertEqual(notice(availability: .degraded(reason: "Behind"), quicker: "GigaAM"), .captions("Behind"))
        XCTAssertNil(notice(quicker: "GigaAM", compact: true), "Short screens keep their room for the text")
        XCTAssertEqual(notice(waits: true), .waitsForPhrases, "No words yet explains itself before names do")
        XCTAssertEqual(notice(waits: true, speakers: nil), .waitsForPhrases)
        XCTAssertEqual(notice(quicker: "GigaAM", waits: true), .slowModel(quicker: "GigaAM"))
        XCTAssertNil(notice(hasText: true, waits: true), "The first phrase shows how it works")
        XCTAssertNil(notice(waits: true, compact: true))
        let text = "Low Power Mode is on, so the text appears after each phrase."
        XCTAssertEqual(AppLocalization.text(text, language: .english, bundle: .main), text)
        XCTAssertEqual(AppLocalization.text(text, language: .russian, bundle: .main),
                       "Включён режим энергосбережения, поэтому текст появляется после каждой фразы.")
    }

    func testShareChoicesFollowWhatTheRecordingStillHas() {
        let full = MobileTranscriptExportOptions(hasText: true, canProtect: true, hasAudio: true, masksVoices: false)
        XCTAssertEqual(MobileTranscriptExport.allCases.filter(full.allows), MobileTranscriptExport.allCases)
        let audioOnly = MobileTranscriptExportOptions(hasText: false, canProtect: true, hasAudio: true, masksVoices: false)
        XCTAssertEqual(MobileTranscriptExport.allCases.filter(audioOnly.allows), [.audio])
        XCTAssertTrue(audioOnly.offersAnything)
        let unprotected = MobileTranscriptExportOptions(hasText: true, canProtect: false, hasAudio: false, masksVoices: false)
        XCTAssertEqual(MobileTranscriptExport.allCases.filter(unprotected.allows), [.text, .json])
        XCTAssertFalse(MobileTranscriptExportOptions(
            hasText: false,
            canProtect: false,
            hasAudio: false,
            masksVoices: false
        ).offersAnything)
        let masked = MobileTranscriptExportOptions(hasText: true, canProtect: true, hasAudio: true, masksVoices: true)
        XCTAssertNotEqual(masked.audioCaution, full.audioCaution, "Changed voices are cautioned differently")
        XCTAssertFalse(full.textCaution.isEmpty)
        for export in MobileTranscriptExport.allCases {
            XCTAssertTrue(export.identifier.hasPrefix("transcript.export"))
            XCTAssertFalse(export.title.isEmpty)
        }
    }

    /// A visit started by another app can replace the page under open choices: the next page must not show them.
    func testShareChoicesShowOnlyOnThePageThatAskedForThem() {
        let first = MeetingSessionID(), second = MeetingSessionID()
        var open: MobileTranscriptExportRequest? = .init(id: first)
        let request = Binding(get: { open }, set: { open = $0 })
        let firstSheet = MobileTranscriptExportRequest.of(first, in: request)
        let secondSheet = MobileTranscriptExportRequest.of(second, in: request)
        XCTAssertEqual(firstSheet.wrappedValue?.id, first)
        XCTAssertNil(secondSheet.wrappedValue)
        secondSheet.wrappedValue = nil
        XCTAssertEqual(open?.id, first, "Another page cannot close this sheet")
        firstSheet.wrappedValue = nil
        XCTAssertNil(open, "Closing the choices ends the request")

        open = .init(id: second)
        firstSheet.wrappedValue = .init(id: first, choice: .audio)
        XCTAssertEqual(secondSheet.wrappedValue?.id, second, "A late tap cannot replace the next recording's request")
        secondSheet.wrappedValue = .init(id: first, choice: .text)
        XCTAssertEqual(secondSheet.wrappedValue?.id, second, "The sheet can only choose for its own recording")
        XCTAssertNil(MobileTranscriptExportRequest.takeChoice(for: second, in: request))
        secondSheet.wrappedValue = .init(id: second, choice: .protectedText)
        XCTAssertNil(secondSheet.wrappedValue, "Choosing dismisses the sheet")
        secondSheet.wrappedValue = nil
        XCTAssertNil(MobileTranscriptExportRequest.takeChoice(for: first, in: request))
        XCTAssertEqual(MobileTranscriptExportRequest.takeChoice(for: second, in: request), .protectedText)
        XCTAssertNil(MobileTranscriptExportRequest.takeChoice(for: second, in: request), "Dismissal must only export once")
        XCTAssertNil(open)
    }

    /// The window is never busy with an export, so a recording can start, and a late end cannot hide the next sign.
    func testAudioExportShowsItsSignOnlyWhenItTakesLongAndCanBeStopped() async throws {
        let publications = MobilePrivatePublicationTasks.visibleProfile(.shared)
        let export = MobileAudioExport(signAfter: .milliseconds(50)), first = MeetingSessionID(), second = MeetingSessionID()
        var reports = 0, published: [MeetingSessionID] = []
        var gates: [MeetingSessionID: CheckedContinuation<Void, Never>] = [:]
        func start(_ id: MeetingSessionID, waits: Bool = true, fails: Bool = false) {
            export.start(id, owner: .guest, in: publications, report: { _ in reports += 1 }) { admission in
                if waits { await withCheckedContinuation { gates[id] = $0 } }
                if fails { throw CocoaError(.fileNoSuchFile) }
                if publications.canPublish(admission) { published.append(id) }
            }
        }
        start(first, waits: false)
        XCTAssertEqual(export.sessionID, first)
        try await self.waitUntil { export.sessionID == nil }
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertFalse(export.showsSign, "A quick export shows nothing")
        XCTAssertEqual(published, [first])

        start(first)
        XCTAssertFalse(export.showsSign)
        try await self.waitUntil { export.showsSign && gates[first] != nil }
        XCTAssertEqual(publications.busyCount, 0, "A recording can start during an export")
        start(second)
        XCTAssertEqual(export.sessionID, first, "One export at a time")
        export.cancel(ifExporting: second, owner: .guest)
        XCTAssertEqual(export.sessionID, first, "Deleting another recording leaves this export alone")
        XCTAssertTrue(export.showsSign)
        export.cancel(ifExporting: first, owner: .guest)
        XCTAssertNil(export.sessionID)
        XCTAssertFalse(export.showsSign, "The sign leaves at once, also when the work needs a moment to end")

        start(second)
        try await self.waitUntil { export.showsSign && gates[second] != nil }
        gates[first]?.resume()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(export.sessionID, second)
        XCTAssertTrue(export.showsSign, "The end of the stopped export belongs to the stopped export")
        gates[second]?.resume()
        try await self.waitUntil { export.sessionID == nil }
        XCTAssertEqual(published, [first, second], "A stopped export opens nothing")
        XCTAssertEqual(reports, 0)

        start(first, waits: false, fails: true)
        try await self.waitUntil { reports == 1 }
        XCTAssertNil(export.sessionID)
        XCTAssertFalse(export.showsSign)
    }

    func testReadySoundWaitsForItsTurnAndAStoppedExportDoesNotWait() async throws {
        var occupied = true, turns: [Bool] = []
        func wait() -> Task<Void, Never> {
            Task { await turns.append(MobileAudioExport.turn(after: { occupied }, while: { true })) }
        }
        let waiting = wait()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(turns, [], "Another sheet is open")
        occupied = false
        await waiting.value
        XCTAssertEqual(turns, [true])

        occupied = true
        let stopped = wait()
        try await Task.sleep(for: .milliseconds(50))
        stopped.cancel()
        await stopped.value
        XCTAssertEqual(turns, [true, false], "A stopped export ends although the other sheet is still open")
    }

    /// Reading the saved recording before sharing takes a moment, and the page can be used meanwhile.
    func testASheetOpenedDuringTheLastCheckIsWaitedForToo() async {
        var occupied = false, checks = 0
        let isItsTurn = await MobileAudioExport.turn(after: { occupied }, while: {
            checks += 1
            guard checks == 1 else { return true }
            occupied = true
            Task { try? await Task.sleep(for: .milliseconds(150)); occupied = false }
            return true
        })
        XCTAssertTrue(isItsTurn)
        XCTAssertFalse(occupied, "The other sheet is still open")
        XCTAssertEqual(checks, 2, "What was checked before the other sheet closed is checked again")
    }

    func testReadySoundThatIsDeletedStopsWaitingBehindAnotherSheet() async {
        var checks = 0
        let isItsTurn = await MobileAudioExport.turn(after: { true }, while: { checks += 1; return checks == 1 })
        XCTAssertFalse(isItsTurn)
        XCTAssertEqual(checks, 2)
    }

    /// The production page with half an hour of real sound: the sign, its cancel button, then the system share sheet.
    /// Sound that is deleted meanwhile is not offered.
    func testALongAudioExportSaysSoOnItsPage() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("The synthetic recording window belongs on a task-owned simulator")
        #else
        let stopReading = AccessiblePage.startReading()
        defer { stopReading() }
        let fixture = try Fixture(speech: InventedSpeech(russian: false), storage: .retainedFiles)
        addTeardownBlock { await fixture.cleanup() }
        let session = try await self.soundOnly(minutes: 30, in: fixture)
        let host = try RootWindow(fixture: fixture, variant: Variant("en-light"))
        defer { host.close() }
        func element(_ name: String) -> NSObject? {
            host.window.subviews.lazy.compactMap { AccessiblePage.element(name, in: $0) }.first
        }
        func tap(_ name: String) async throws {
            try await self.waitUntil { element(name) != nil }
            // A sheet that is still arriving does not take a tap.
            try await self.pause()
            let found = element(name)
            XCTAssertTrue(found?.accessibilityActivate() == true || found.map(self.pressBarButton) == true, "\(name) \(String(describing: found))")
        }
        func exportAudio() async throws {
            try await tap("transcript.share")
            try await tap("transcript.exportAudio")
            try await self.waitUntil { element("transcript.exporting") != nil }
        }
        try await tap("history.session.\(session.id)")
        try await exportAudio()
        self.keepPicture("audio-export", of: host.window)
        XCTAssertEqual(element("transcript.exporting.cancel")?.accessibilityActivate(), true)
        try await self.waitUntil { element("transcript.exporting") == nil }
        XCTAssertNil(host.window.rootViewController?.presentedViewController)

        try await exportAudio()
        // Encoding took 2 s alone and 34 s beside many other jobs on the same Mac.
        try await self.waitUntil(within: .seconds(120)) { host.window.rootViewController?.presentedViewController != nil }
        XCTAssertNil(element("transcript.exporting"))
        // A person closes it once it is there, and only then does it tell the page that it has gone.
        try await self.waitUntil { host.window.rootViewController?.presentedViewController?.isBeingPresented == false }
        host.window.rootViewController?.dismiss(animated: false)
        try await self.waitUntil { host.window.rootViewController?.presentedViewController == nil }
        try await Task.sleep(for: .seconds(1))

        try await exportAudio()
        let deleted = try await fixture.coordinator.deleteAudio(sessionID: session.id)
        let reason = AppLocalization.text(try XCTUnwrap(deleted.missingTranscriptReason))
        try await self.waitUntil { element("transcript.exporting") == nil && AccessiblePage.shows(reason, in: host.window) }
        self.keepPicture("audio-deleted", of: host.window)
        try await Task.sleep(for: .seconds(3))
        XCTAssertNil(host.window.rootViewController?.presentedViewController, "Deleted sound is not shared")
        #endif
    }

    /// A button of a navigation bar answers a tap through the control around it.
    private func pressBarButton(_ element: NSObject) -> Bool {
        var view = element as? UIView
        while let current = view {
            if let control = current as? UIControl, !control.allControlEvents.isEmpty {
                control.sendActions(for: control.allControlEvents.contains(.primaryActionTriggered) ? .primaryActionTriggered : .touchUpInside)
                return true
            }
            view = current.superview
        }
        return false
    }

    /// A tone written by the real recorder, faster than it would be spoken.
    private func soundOnly(minutes: Int, in fixture: Fixture) async throws -> MeetingSession {
        let timebase = MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
        var session = MeetingSession(configuration: fixture.configuration, timebase: timebase)
        try await fixture.store.create(session)
        let track = MeetingAudioTrack(id: UUID(), kind: .microphone, sourceIdentifier: "synthetic-mic", sourceDisplayName: "Synthetic microphone",
                                      format: nil, timebase: timebase, health: .waiting, chunks: [])
        let writer = try await MeetingAudioChunkWriter(track: track, sessionDirectory: fixture.store.sessionDirectory(for: session.id),
                                                       chunkDuration: 60) { _ in }
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let second = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        second.frameLength = 16_000
        let samples = try XCTUnwrap(second.floatChannelData?[0])
        for frame in 0..<16_000 { samples[frame] = 0.2 * sin(Float(frame) * 2 * .pi * 440 / 16_000) }
        // Sound that fits the clock is copied as it is stored, in a moment. The clock of this microphone is slow by 2 ms
        // a second, so every part has to be moved, and that takes the encoder.
        for index in 0..<(minutes * 60) {
            while writer.retainedPCMBytes > 200_000 { try await Task.sleep(for: .milliseconds(1)) }
            XCTAssertTrue(writer.enqueue(try MeetingCapturePCMConverter.sampleBuffer(buffer: second, presentationTime: CMTime(value: Int64(index) * 1002, timescale: 1000))))
        }
        session.audioTracks = [await writer.stop()]
        session.state = .completed
        session.endedAt = session.startedAt.addingTimeInterval(Double(minutes * 60) * 1.002)
        try await fixture.store.save(session)
        return session
    }

    /// One capture source is not named on every turn; two sources still say which one spoke.
    func testLiveLabelNamesTheSourceOnlyWhenThereAreTwo() {
        let named = Self.liveRow(speaker: .you, participant: "Invented Person")
        let microphone = AppLocalization.text("Microphone", language: .english, bundle: .main)
        let meetingAudio = AppLocalization.text("Meeting audio", language: .english, bundle: .main)

        XCTAssertEqual(named.captionLabel(language: .english, namesSource: false), "00:07 Invented Person")
        XCTAssertEqual(Self.liveRow(speaker: .you).captionLabel(language: .english, namesSource: false), "")
        XCTAssertEqual(named.captionLabel(language: .english, namesSource: true), "00:07 Invented Person · \(microphone)")
        XCTAssertEqual(Self.liveRow(speaker: .you).captionLabel(language: .english, namesSource: true), microphone)
        XCTAssertEqual(Self.liveRow(speaker: .them).captionLabel(language: .english, namesSource: true), meetingAudio)
        XCTAssertFalse(MeetingLiveParagraphRow.recordsTwoSources, "iPhone and iPad record the microphone only")
    }

    /// The draft phrase keeps its place when it gets a time and a name.
    func testDraftAndNamedTurnsAreTheSameHeight() throws {
        func height(_ row: MeetingLiveBubbleComposer.Row) throws -> CGFloat {
            let paragraph = try XCTUnwrap(MeetingLiveCaptionParagraphs.compose([row]).first)
            let view = MeetingLiveParagraphRow(
                paragraph: paragraph,
                hidesPartialFromAccessibility: false,
                interfaceLanguageID: "en"
            )
            return UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 360, height: 2000)).height
        }
        let draft = try height(Self.liveRow(speaker: .you))
        XCTAssertGreaterThanOrEqual(draft, 44)
        XCTAssertEqual(draft, try height(Self.liveRow(speaker: .you, participant: "Invented Person")), accuracy: 0.5)
    }

    private static func liveRow(speaker: MeetingLiveSpeaker, participant: String? = nil) -> MeetingLiveBubbleComposer.Row {
        let id = UUID()
        return .init(
            id: id, speaker: speaker, text: "Invented phrase.", isPartial: participant == nil, showsLabel: true,
            participant: participant.map {
                MeetingSpeakerPresentation(
                    identity: "invented-participant",
                    label: .identified(.init(
                        displayName: $0,
                        isLocalUser: false,
                        usesCustomDisplayName: true,
                        isProvisional: false
                    ))
                )
            },
            readingTurnStart: 7
        )
    }

    /// Finished text keeps the line spacing of the live text it replaces.
    func testFinishedTextKeepsTheLiveLineSpacing() {
        XCTAssertEqual(MeetingLiveParagraphRow.lineSpacing, 5)
        XCTAssertEqual(MobileMeetingPage.readingWidth, 720)
    }

    /// `ru-dark-ax3-landscape`: language, appearance, then optional text size and window shape.
    private struct Variant {
        let name: String
        let language: String
        let style: UIUserInterfaceStyle
        let size: UIContentSizeCategory
        let landscape: Bool
        let halfWidth: Bool

        init(_ name: String) {
            self.name = name
            let parts = Set(name.split(separator: "-").map(String.init))
            self.language = parts.contains("ru") ? "ru" : "en"
            self.style = parts.contains("dark") ? .dark : .light
            self.size = parts.contains("ax3") ? .accessibilityExtraLarge : parts.contains("xl") ? .extraExtraLarge : .large
            self.landscape = parts.contains("landscape")
            self.halfWidth = parts.contains("half")
        }
    }

    private func render(_ variant: Variant, shots: URL?) async throws {
        setenv("PICHI_INTERFACE_LANGUAGE", variant.language, 1)
        let speech = InventedSpeech(russian: variant.language == "ru")
        // Invented live text needs a recording without audio files; playback needs one with them.
        try await self.renderLive(variant, speech: speech, shots: shots)
        try await self.renderSaved(variant, speech: speech, shots: shots)
    }

    private func renderLive(_ variant: Variant, speech: InventedSpeech, shots: URL?) async throws {
        print("LAYOUT_STEP \(variant.name) live start")
        let fixture = try Fixture(speech: speech, storage: .memoryOnly)
        addTeardownBlock { await fixture.cleanup() }
        let started = try await fixture.coordinator.startRecording(configuration: fixture.configuration)
        let stopReading = AccessiblePage.startReading()
        defer { stopReading() }
        let host = try RootWindow(fixture: fixture, variant: variant)
        defer { host.close() }

        print("LAYOUT_STEP \(variant.name) live text")
        try await fixture.processing.publishHistory()
        try await self.pause()
        try await self.shot("\(variant.name)-1-recording", to: shots, window: host.window)

        print("LAYOUT_STEP \(variant.name) paused")
        await fixture.capture.emit(.interrupted(kind: .sourceLost, trackID: fixture.capture.track.id, detail: "Synthetic"))
        try await self.waitUntil { fixture.coordinator.isCapturePaused }
        try await self.pause()
        try await self.shot("\(variant.name)-2-paused", to: shots, window: host.window)
        await fixture.capture.emit(.interrupted(kind: .sourceRecovered, trackID: fixture.capture.track.id, detail: "Synthetic"))
        try await self.waitUntil { !fixture.coordinator.isCapturePaused }

        print("LAYOUT_STEP \(variant.name) stopping")
        let (barrier, release) = AsyncStream<Void>.makeStream()
        await fixture.capture.holdStop(until: barrier)
        let prior = fixture.coordinator.liveTranscript.utterances.map(\.text)
        XCTAssertFalse(prior.isEmpty)
        let stop = Task { try await fixture.coordinator.stopAndTranscribe() }
        do {
            try await self.waitUntil { fixture.coordinator.state == .stopping(started.id) }
            let frozen = fixture.coordinator.elapsedTime
            try await self.pause()
            XCTAssertEqual(fixture.coordinator.elapsedTime, frozen)
            XCTAssertEqual(fixture.coordinator.liveTranscript.utterances.map(\.text), prior)
            try await self.shot("\(variant.name)-2b-stopping", to: shots, window: host.window)
            let finishing = AppLocalization.text("Finishing recording…"), preparing = AppLocalization.text("Preparing your transcript")
            XCTAssertTrue(AccessiblePage.shows(finishing, in: host.window))
            XCTAssertNil(self.finishedPage(in: host.window))
            print("LAYOUT_STEP \(variant.name) all text")
            try await fixture.processing.publishEnd()
            try await self.waitUntil { self.finishedPage(in: host.window) != nil && self.captions(in: host.window) == nil }
            XCTAssertEqual(fixture.coordinator.state, .stopping(started.id), "The page does not wait for the end of the work")
            XCTAssertFalse(AccessiblePage.shows(finishing, in: host.window))
            XCTAssertTrue(AccessiblePage.shows(speech.draft, in: host.window), "The last words are on the page")
            try await self.pause()
            self.keepPicture("\(variant.name)-all-text", of: host.window)
            try await self.shot("\(variant.name)-2c-all-text", to: shots, window: host.window)
            release.finish()
            print("LAYOUT_STEP \(variant.name) processing")
            try await self.waitUntil { fixture.processing.isHolding }
            try await Task.sleep(for: .seconds(3))
            XCTAssertNotNil(self.finishedPage(in: host.window))
            XCTAssertFalse(AccessiblePage.shows(preparing, in: host.window), "Nothing is told while only the speakers are missing")
            try await self.shot("\(variant.name)-3-processing", to: shots, window: host.window)
        } catch {
            release.finish()
            fixture.processing.release()
            stop.cancel()
            _ = await stop.result
            throw error
        }
        fixture.processing.release()
        _ = try await stop.value
        let calls = await fixture.capture.stopCount
        XCTAssertEqual(calls, 1)
    }

    private func renderSaved(_ variant: Variant, speech: InventedSpeech, shots: URL?) async throws {
        print("LAYOUT_STEP \(variant.name) saved start")
        let fixture = try Fixture(speech: speech, storage: .retainedFiles)
        addTeardownBlock { await fixture.cleanup() }
        let started = try await fixture.coordinator.startRecording(configuration: fixture.configuration)
        XCTAssertEqual(started.effectiveSpeakerProcessingMode, .streaming)
        XCTAssertFalse(started.events.contains { $0.kind == .liveTranscriptionDeferred })
        let host = try RootWindow(fixture: fixture, variant: variant)
        defer { host.close() }
        try await self.pause()

        print("LAYOUT_STEP \(variant.name) transcript")
        let stop = Task { try await fixture.coordinator.stopAndTranscribe() }
        try await self.waitUntil { fixture.processing.isHolding }
        fixture.processing.release()
        _ = try await stop.value
        try await self.pause()
        try await self.shot("\(variant.name)-4-transcript", to: shots, window: host.window)

        if let scroll = tallestScrollView(in: host.window) {
            let end = max(
                -scroll.adjustedContentInset.top,
                scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
            )
            scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: end), animated: false)
            try await self.pause()
            try await self.shot("\(variant.name)-5-transcript-end", to: shots, window: host.window)
        }

        // The share sheet's content, in the same theme as the page that presents it.
        let options = MobileTranscriptExportOptions(hasText: true, canProtect: true, hasAudio: true, masksVoices: false)
        let sheet = try RootWindow(fixture: fixture, variant: variant, content: AnyView(
            MobileTranscriptExportSheet(options: options, choose: { _ in }, close: {})
        ))
        defer { sheet.close() }
        try await self.pause()
        try await self.shot("\(variant.name)-6-share", to: shots, window: sheet.window)
    }

    private func keepPicture(_ name: String, of window: UIWindow) {
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        if let folder = ProcessInfo.processInfo.environment["PICHI_LAYOUT_PICTURES"] {
            try? image.pngData()?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(device)-\(name).png"))
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "\(device)-\(name)"
        attachment.lifetime = .keepAlways
        self.add(attachment)
    }

    private func pause() async throws { try await Task.sleep(for: .milliseconds(700)) }

    func testStoppedTextStaysUntilTheFinishedPageShowsItsNewestWords() async throws {
        try await self.stopWhileReading(earlier: false)
    }

    func testReaderKeepsThePlaceThroughNamesAndTheFinishedPage() async throws {
        try await self.stopWhileReading(earlier: true)
    }

    func testWithoutTheLastWordsLongerWorkTellsItsProgress() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("The synthetic recording window belongs on a task-owned simulator")
        #else
        let speech = InventedSpeech(russian: false)
        let stopReading = AccessiblePage.startReading()
        defer { stopReading() }
        let fixture = try Fixture(speech: speech, storage: .memoryOnly)
        addTeardownBlock { await fixture.cleanup() }
        _ = try await fixture.coordinator.startRecording(configuration: fixture.configuration)
        let host = try RootWindow(fixture: fixture, variant: Variant("en-light"))
        defer { host.close() }
        try await fixture.processing.publishHistory()
        try await self.waitUntil { self.captions(in: host.window).map { $0.numberOfRows(inSection: 0) > 0 } == true }
        self.keepPicture("without-last-words", of: host.window)
        let stop = Task { try await fixture.coordinator.stopAndTranscribe() }
        try await self.waitUntil { fixture.processing.isHolding }
        try await self.waitUntil { AccessiblePage.shows(AppLocalization.text("Preparing your transcript"), in: host.window) }
        fixture.processing.release()
        _ = try await stop.value
        try await self.waitUntil { !AccessiblePage.shows(AppLocalization.text("Preparing your transcript"), in: host.window) }
        XCTAssertNotNil(self.finishedPage(in: host.window))
        #endif
    }

    func testAnotherSpeakerOfTheLastWordsFollowsOnTheOpenPage() async throws {
        try await self.finish(lastSpeaker: 1)
    }

    func testTheSameSpeakerOfTheLastWordsChangesNothingOnTheOpenPage() async throws {
        try await self.finish(lastSpeaker: 0)
    }

    /// A large dictionary takes a moment to read, and only a tap on a word needs it.
    func testThePageAfterStopDoesNotWaitForTheDictionaries() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("The synthetic recording window belongs on a task-owned simulator")
        #else
        let speech = InventedSpeech(russian: false, rounds: 4)
        let fixture = try Fixture(speech: speech, storage: .memoryOnly)
        addTeardownBlock { await fixture.cleanup() }
        // The index of all dictionaries is made under its lock, so whoever holds the lock keeps it from being ready.
        let dictionary = MobileWordDictionary.shared
        XCTAssertFalse(dictionary.active === dictionary.everything, "A recording needs only the dictionaries that are on")
        let lock = try XCTUnwrap(Mirror(reflecting: dictionary.everything).descendant("lock") as? NSLock)
        lock.lock()
        var isHeld = true
        func finishReading() {
            if isHeld { lock.unlock() }
            isHeld = false
        }
        defer { finishReading() }

        let started = try await fixture.coordinator.startRecording(configuration: fixture.configuration)
        let host = try RootWindow(fixture: fixture, variant: Variant("en-light"))
        defer { host.close() }
        try await fixture.processing.publishHistory()
        try await self.waitUntil { self.captions(in: host.window).map { $0.numberOfRows(inSection: 0) > 0 } == true }
        let (barrier, release) = AsyncStream<Void>.makeStream()
        await fixture.capture.holdStop(until: barrier)
        fixture.processing.release()
        let stop = Task { try await fixture.coordinator.stopAndTranscribe() }
        defer { release.finish() }
        try await self.waitUntil { fixture.coordinator.state == .stopping(started.id) }
        try await fixture.processing.publishEnd()
        try await self.waitUntil { self.paragraph(saying: speech.draft, in: host.window) != nil && self.captions(in: host.window) == nil }
        XCTAssertEqual(fixture.coordinator.state, .stopping(started.id))
        var isPrepared = false
        let reading = Task { _ = await dictionary.everything.prepared(); isPrepared = true }
        try await self.pause()
        XCTAssertFalse(isPrepared, "The page opened while the dictionary was still being read")

        finishReading()
        await reading.value
        release.finish()
        _ = try await stop.value
        try await self.waitUntil { fixture.coordinator.canMutateSession(started.id) }
        XCTAssertNotNil(self.paragraph(saying: speech.draft, in: host.window))
        #endif
    }

    /// The first speaker is the last one before the end, so the last words are first shown as theirs.
    private func finish(lastSpeaker: Int) async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("The synthetic recording window belongs on a task-owned simulator")
        #else
        let speech = InventedSpeech(russian: false, rounds: 4)
        let stopReading = AccessiblePage.startReading()
        defer { stopReading() }
        let fixture = try Fixture(speech: speech, storage: .memoryOnly)
        addTeardownBlock { await fixture.cleanup() }
        let started = try await fixture.coordinator.startRecording(configuration: fixture.configuration)
        let host = try RootWindow(fixture: fixture, variant: Variant("en-light"))
        defer { host.close() }
        try await fixture.processing.publishHistory()
        try await self.waitUntil { self.captions(in: host.window).map { $0.numberOfRows(inSection: 0) > 0 } == true }
        let (barrier, release) = AsyncStream<Void>.makeStream()
        await fixture.capture.holdStop(until: barrier)
        fixture.processing.lastSpeaker = speech.speakers[lastSpeaker].id
        fixture.processing.release()
        let stop = Task { try await fixture.coordinator.stopAndTranscribe() }
        defer { release.finish() }
        try await self.waitUntil { fixture.coordinator.state == .stopping(started.id) }
        try await fixture.processing.publishEnd()
        try await self.waitUntil { self.finishedPage(in: host.window) != nil && self.captions(in: host.window) == nil }
        try await Task.sleep(for: .seconds(1))
        let page = try XCTUnwrap(self.finishedPage(in: host.window))
        let before = try XCTUnwrap(self.paragraph(saying: speech.draft, in: host.window))
        let stoppedWords = before.words
        let said = before.textView.text, place = before.convert(before.bounds, to: nil).minY
        XCTAssertNotEqual(said, speech.draft, "The last words go on with the speaker before them")
        self.keepPicture("last-words-before-\(lastSpeaker)", of: host.window)

        release.finish()
        _ = try await stop.value
        try await self.waitUntil { fixture.coordinator.canMutateSession(started.id) }
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(self.finishedPage(in: host.window) === page, "The page is not opened a second time")
        let after = try XCTUnwrap(self.paragraph(saying: speech.draft, in: host.window))
        // The paragraph that stayed on the page answers a tap with the saved text too.
        let kept = try XCTUnwrap(self.paragraph(saying: "Turn 20.", in: host.window))
        XCTAssertFalse(kept.words === stoppedWords)
        XCTAssertTrue(kept.words === after.words)
        XCTAssertTrue(kept.words.isReady())
        XCTAssertEqual(after.textView.text, lastSpeaker == 0 ? said : speech.draft)
        let shown = after.convert(after.bounds, to: nil)
        if lastSpeaker == 0 { XCTAssertEqual(shown.minY, place, accuracy: 1) }
        let sight = page.convert(page.bounds.inset(by: page.adjustedContentInset), to: nil)
        XCTAssertLessThanOrEqual(shown.maxY, sight.maxY + 1, "The last words stay in sight")
        self.keepPicture("last-words-after-\(lastSpeaker)", of: host.window)
        #endif
    }

    private func paragraph(saying words: String, in view: UIView) -> MobileTranscriptTextView? {
        if let paragraph = view as? MobileTranscriptTextView { return paragraph.textView.text.contains(words) ? paragraph : nil }
        return view.subviews.lazy.compactMap { self.paragraph(saying: words, in: $0) }.first
    }

    /// Reads a long recording at its end or higher up, stops it and follows the text frame by frame.
    private func stopWhileReading(earlier: Bool) async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("The synthetic recording window belongs on a task-owned simulator")
        #else
        let speech = InventedSpeech(russian: false, rounds: 8)
        let stopReading = AccessiblePage.startReading()
        defer { stopReading() }
        let fixture = try Fixture(speech: speech, storage: .memoryOnly)
        addTeardownBlock { await fixture.cleanup() }
        let started = try await fixture.coordinator.startRecording(configuration: fixture.configuration)
        let host = try RootWindow(fixture: fixture, variant: Variant("en-light"))
        defer { host.close() }
        try await fixture.processing.publishHistory()
        try await self.waitUntil { self.captions(in: host.window).map { $0.contentSize.height > $0.bounds.height * 2 } == true }
        let table = try XCTUnwrap(self.captions(in: host.window))
        try await self.pause()

        if earlier {
            table.delegate?.scrollViewWillBeginDragging?(table)
            table.setContentOffset(CGPoint(x: 0, y: table.contentSize.height / 3), animated: false)
            table.delegate?.scrollViewDidEndDragging?(table, willDecelerate: false)
            try await self.pause()
        }
        let (barrier, release) = AsyncStream<Void>.makeStream()
        await fixture.capture.holdStop(until: barrier)
        fixture.processing.release()
        let stop = Task { try await fixture.coordinator.stopAndTranscribe() }
        defer { release.finish() }
        try await self.waitUntil { fixture.coordinator.state == .stopping(started.id) }
        try await self.pause()

        // A late answer about who spoke changes a name above the words that are being read.
        let visible = (table.indexPathsForVisibleRows ?? []).sorted()
        // Read by its words: a joined paragraph moves every row number after it.
        let read = try XCTUnwrap(visible.dropFirst().lazy.compactMap { self.saidRound(in: table.cellForRow(at: $0)) }.first)
        let place = try XCTUnwrap(self.top(of: read, in: table))
        let end = table.contentSize.height - table.contentOffset.y
        try await fixture.processing.publishOtherSpeakers()
        try await self.pause()
        if earlier {
            XCTAssertEqual(try XCTUnwrap(self.top(of: read, in: table)), place, accuracy: 1)
        } else {
            XCTAssertEqual(table.contentSize.height - table.contentOffset.y, end, accuracy: 1)
        }

        try await fixture.processing.publishEnd()
        var empty = 0
        let deadline = ContinuousClock.now + .seconds(10)
        while self.finishedPage(in: host.window) == nil, ContinuousClock.now < deadline {
            if self.captions(in: host.window).map({ $0.numberOfRows(inSection: 0) == 0 }) ?? true { empty += 1 }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(empty, 0, "The page had no text on its way to its own page")
        XCTAssertEqual(fixture.coordinator.state, .stopping(started.id))
        try await self.pause()
        let opened = try XCTUnwrap(self.finishedPage(in: host.window))
        let line = self.paragraph(saying: read, in: host.window).map { $0.convert($0.bounds, to: nil).minY }
        self.keepPicture("opened-\(earlier ? "earlier" : "newest")", of: host.window)
        release.finish()
        _ = try await stop.value
        let until = ContinuousClock.now + .seconds(1.5)
        while ContinuousClock.now < until {
            if self.finishedPage(in: host.window) == nil { empty += 1 }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(empty, 0, "The page lost its text when the recording was saved")
        let page = try XCTUnwrap(self.finishedPage(in: host.window))
        XCTAssertTrue(page === opened, "The page is not opened a second time")
        if earlier {
            // The first turn gets its first speaker back, which adds a paragraph far above the reader.
            let after = try XCTUnwrap(self.paragraph(saying: read, in: host.window))
            XCTAssertEqual(after.convert(after.bounds, to: nil).minY, try XCTUnwrap(line), accuracy: 1, "Nothing moves under the reader")
        }
        let bottom = page.contentSize.height - page.bounds.height + page.adjustedContentInset.bottom
        XCTAssertGreaterThan(bottom, page.bounds.height / 2)
        if earlier {
            XCTAssertTrue(AccessiblePage.shows(read, in: host.window), "\(read) is no longer on the page")
            XCTAssertGreaterThan(page.contentOffset.y, page.bounds.height / 4)
            XCTAssertLessThan(page.contentOffset.y, bottom - page.bounds.height / 4)
        } else {
            XCTAssertEqual(page.contentOffset.y, bottom, accuracy: 60)
        }
        self.keepPicture("finished-\(earlier ? "earlier" : "newest")", of: host.window)
        #endif
    }

    func testStoppedTextOutlivesTheEmptiedLiveText() {
        let id = UUID(), other = UUID()
        var live = MeetingLiveTranscriptSnapshot.empty
        XCTAssertNil(MobileStoppedText.following(nil, live: live, of: id))
        live.utterances = [.init(id: UUID(), speaker: .you, text: "Invented", start: 1, end: 2)]
        let kept = MobileStoppedText.following(nil, live: live, of: id)
        XCTAssertEqual(kept?.live, live)
        XCTAssertEqual(MobileStoppedText.following(kept, live: .empty, of: id), kept)
        XCTAssertNil(MobileStoppedText.following(kept, live: .empty, of: other), "Never the words of another recording")

        XCTAssertEqual(MobileStoppedText.Wait(id, in: .stopping(id)), .capture)
        XCTAssertEqual(MobileStoppedText.Wait(id, in: .processing(id, .finalizing)), .processing)
        XCTAssertEqual(MobileStoppedText.Wait(id, in: .completed(id)), .words)
        for state in [MeetingCoordinatorState.idle, .interrupted(id), .preparing(other), .processing(other, .pending)] {
            XCTAssertEqual(MobileStoppedText.Wait(id, in: state), .over)
        }
    }

    func testReadingPlaceFindsItsParagraph() {
        let segments = InventedSpeech(russian: false).segments
        let paragraphs = [segments[0], segments[10], segments[20]].map { MeetingTranscriptExporter.DisplayParagraph(segments: [$0]) }
        func place(_ start: TimeInterval?) -> MeetingTranscriptSegmentID? {
            MobileReadingPlace(sessionID: UUID(), start: start).paragraph(in: paragraphs)
        }
        XCTAssertEqual(place(nil), segments[20].id)
        XCTAssertEqual(place(segments[15].start.seconds), segments[10].id)
        XCTAssertEqual(place(-1), segments[0].id)
        XCTAssertNil(MobileReadingPlace(sessionID: UUID(), start: nil).paragraph(in: []))
    }

    /// The words that name one turn, like "Turn 12.", in what a cell says.
    private func saidRound(in cell: UITableViewCell?) -> String? {
        guard let cell else { return nil }
        return (1...99).lazy.map { "Turn \($0)." }.first { AccessiblePage.shows($0, in: cell) }
    }

    private func top(of words: String, in table: UITableView) -> CGFloat? {
        table.visibleCells.first { AccessiblePage.shows(words, in: $0) }.map { $0.frame.minY - table.contentOffset.y }
    }

    private func captions(in view: UIView) -> UITableView? {
        (view as? UITableView).flatMap { $0.accessibilityIdentifier == "meeting.liveTranscript.viewport" ? $0 : nil }
            ?? view.subviews.lazy.compactMap(self.captions(in:)).first
    }

    /// The scroll view that holds the finished paragraphs, once there are any.
    private func finishedPage(in window: UIWindow) -> UIScrollView? {
        func paragraph(in view: UIView) -> MobileTranscriptTextView? {
            (view as? MobileTranscriptTextView) ?? view.subviews.lazy.compactMap(paragraph(in:)).first
        }
        return paragraph(in: window)?.page
    }

    /// The host loop photographs the simulator for `<name>.ready` and answers with `<name>.done`.
    private func shot(_ name: String, to directory: URL?, window: UIWindow) async throws {
        window.layoutIfNeeded()
        guard let directory else { return }
        try Data().write(to: directory.appendingPathComponent("\(name).ready"))
        let done = directory.appendingPathComponent("\(name).done").path
        let deadline = ContinuousClock.now + .seconds(30)
        while !FileManager.default.fileExists(atPath: done), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func tallestScrollView(in view: UIView) -> UIScrollView? {
        let own = (view as? UIScrollView).flatMap { $0 is UITextView || $0.bounds.height < 100 ? nil : $0 }
        return ([own] + view.subviews.map(self.tallestScrollView(in:))).compactMap { $0 }
            .max { $0.contentSize.height < $1.contentSize.height }
    }

    private func waitUntil(
        within limit: Duration = .seconds(30),
        _ condition: @MainActor () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        // What happens is checked here, not how fast: a loaded Mac in Low Power Mode needs twice its usual time.
        let deadline = ContinuousClock.now + limit
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Condition not reached", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private nonisolated enum SyntheticFailure: Error { case notPrepared }

    /// Two invented participants who plan a demo week. No real names or recordings.
    private struct InventedSpeech {
        let russian: Bool
        let trackID = UUID()

        var title: String { self.russian ? "План демонстрационной недели" : "Demo week planning" }

        private var turns: [(owner: Bool, text: String)] {
            self.russian ? [
                (true, "Давайте начнём с плана на следующую неделю. Мне важно, чтобы демонстрацию можно было показать без подготовки: открыл приложение, нажал одну кнопку и сразу увидел живой текст на экране."),
                (false, "Согласен. Тогда в понедельник проверяем запись на старом планшете, во вторник смотрим, как выглядит готовая расшифровка, а в среду собираем замечания и решаем, что переносим на потом."),
                (true, "Отдельно про крупный шрифт. Если человек увеличил размер текста в настройках, всё должно переноситься на новую строку, а кнопки оставаться под пальцем и не наезжать друг на друга."),
                (false, "Хорошо. Я подготовлю короткий список проверок: светлая и тёмная тема, горизонтальный телефон, половина экрана на планшете. В пятницу пройдём его вместе за полчаса и закроем вопросы."),
                (true, "И последнее: после остановки записи текст не должен прыгать. Человек читает абзац, нажимает стоп и продолжает читать с того же места."),
            ] : [
                (true, "Let's start with the plan for next week. I want the demo to work without any preparation: you open the app, press one button and see the live text on screen right away."),
                (false, "Agreed. On Monday we check recording on the old tablet, on Tuesday we look at the finished transcript, and on Wednesday we collect notes and decide what waits until later."),
                (true, "About large type. If someone made the text bigger in Settings, everything has to wrap onto new lines while the buttons stay under the thumb and never overlap."),
                (false, "Fine. I will write a short checklist: light and dark appearance, the phone held sideways, half of the tablet screen. On Friday we walk through it together in half an hour."),
                (true, "One last thing: the text must not jump after the recording stops. You read a paragraph, press stop and keep reading from the same place."),
            ]
        }

        var draft: String {
            self.russian ? "Тогда записываю это первым пунктом и отправляю всем до вечера"
                : "Then I will write that down as the first item and send it to everyone before"
        }

        let speakers: [MeetingSessionSpeaker]

        init(russian: Bool, rounds: Int = 1) {
            self.russian = russian
            self.rounds = rounds
            self.speakers = [true, false].map { owner in
                MeetingSessionSpeaker(
                    id: UUID(),
                    displayName: owner ? "You" : russian ? "Участник 1" : "Participant 1",
                    diarizationClusterID: nil,
                    trackKind: .microphone,
                    isLocalUser: owner,
                    identityCandidates: [],
                    generatedParticipantNumber: owner ? 0 : 1
                )
            }
        }

        /// How often the same turns are said, for a text longer than the page.
        let rounds: Int

        /// One word per segment, as a recognizer with word timings delivers them.
        var segments: [MeetingTranscriptSegment] {
            var result: [MeetingTranscriptSegment] = []
            var clock: Int64 = 0
            for (index, turn) in (0..<self.rounds).flatMap({ _ in self.turns }).enumerated() {
                // A long text names its turns, so a test can find one again.
                let text = self.rounds > 1 ? "Turn \(index + 1). " + turn.text : turn.text
                for word in text.split(separator: " ") {
                    result.append(MeetingTranscriptSegment(
                        id: UUID(),
                        start: .init(value: clock, timescale: 1000),
                        end: .init(value: clock + 280, timescale: 1000),
                        sourceTrackID: self.trackID,
                        speakerID: self.speakers[turn.owner ? 0 : 1].id,
                        text: String(word),
                        revision: 0,
                        status: .final,
                        overlap: .none,
                        completeness: .complete,
                        attributionState: .assigned,
                        nativePrecision: .word
                    ))
                    clock += 300
                }
                clock += 2000
            }
            return result
        }
    }

    private final class Fixture {
        let suite = "MobileRecordingPagesLayoutTests.\(UUID().uuidString)"
        let root: URL
        let defaults: UserDefaults
        let store: MeetingSessionStore
        let processing: InventedProcessing
        let capture: InventedCapture
        let coordinator: MeetingSessionCoordinator
        let configuration: MeetingCaptureConfiguration
        let settings: SettingsStore

        init(speech: InventedSpeech, storage: MeetingAudioStorageMode) throws {
            self.root = FileManager.default.temporaryDirectory.appendingPathComponent(self.suite)
            self.defaults = try XCTUnwrap(UserDefaults(suiteName: self.suite))
            self.settings = SettingsStore(defaults: self.defaults)
            self.settings.selectedSpeechModel = storage == .memoryOnly ? .parakeetTDTv2 : .parakeetTDT
            self.settings.meetingTranscriptionBackendID = .productionDefault
            let track = MeetingAudioTrack(
                id: speech.trackID,
                kind: .microphone,
                sourceIdentifier: "synthetic-mic",
                sourceDisplayName: "Synthetic microphone",
                format: nil,
                timebase: .init(
                    startedHostTime: 0,
                    machTimebaseNumerator: 1,
                    machTimebaseDenominator: 1,
                    firstPresentationTime: nil
                ),
                health: .waiting,
                chunks: []
            )
            self.processing = InventedProcessing(speech: speech)
            self.capture = InventedCapture(track: track)
            self.store = MeetingSessionStore(rootDirectory: self.root)
            self.coordinator = MeetingSessionCoordinator(
                store: self.store,
                capture: self.capture,
                processing: self.processing,
                audioArbiter: InventedArbiter(),
                settings: self.settings,
                registeredModelsExistOnDisk: { _ in true }
            )
            var configuration = MeetingCaptureConfiguration(
                mode: .inRoom,
                title: speech.title,
                microphone: .init(captureDeviceID: "synthetic-mic", displayName: "Synthetic microphone")
            )
            configuration.languageCode = speech.russian ? "ru" : "en"
            configuration.audioStorageMode = storage
            if storage == .memoryOnly {
                configuration.transcriptionBackendID = MeetingBackendID.productionDefault.rawValue
            } else {
                // InventedProcessing owns both routes. The independent caption worker would
                // otherwise download a real recognizer for the saved-page fixture.
                configuration.speakerProcessingMode = .streaming
                configuration.speakerLabelsEnabled = false
            }
            self.configuration = configuration
        }

        func cleanup() async {
            await self.coordinator.shutdownForTermination()
            self.defaults.removePersistentDomain(forName: self.suite)
            try? FileManager.default.removeItem(at: self.root)
        }
    }

    private final class InventedProcessing: MeetingProcessingControlling {
        private let speech: InventedSpeech
        private var checkpoint: (@MainActor (MeetingPCMTranscriptBatch) async throws -> Void)?
        private var preview: (@MainActor @Sendable (MeetingLivePartial?) async throws -> Void)?
        private var published: [MeetingTranscriptSegment] = []
        private var held: CheckedContinuation<Void, Never>?
        private var released = false
        /// Who said the words after Stop, once that is known.
        var lastSpeaker: SessionSpeakerID?
        var isHolding: Bool { self.held != nil }

        init(speech: InventedSpeech) { self.speech = speech }

        func release() {
            self.released = true
            self.held?.resume()
            self.held = nil
        }

        func validateMemoryAudioInput(
            configuration: MeetingCaptureConfiguration,
            backendID: MeetingBackendID
        ) throws -> MeetingBackendDescriptor {
            try XCTUnwrap(MeetingTranscriptionBackendRegistry.makeDefault().descriptor(for: backendID))
        }

        func prepareMemoryAudio(
            session: MeetingSession,
            sessionDirectory: URL,
            checkpoint: @escaping @MainActor (MeetingPCMTranscriptBatch) async throws -> Void,
            preview: @escaping @MainActor @Sendable (MeetingLivePartial?) async throws -> Void
        ) async throws {
            self.checkpoint = checkpoint
            self.preview = preview
        }

        /// The committed paragraphs first, then the words still being recognized.
        func publishHistory() async throws {
            guard let checkpoint, let preview else { throw SyntheticFailure.notPrepared }
            let segments = self.speech.segments
            self.published = segments
            try await checkpoint(.init(segments: segments, speakers: self.speech.speakers))
            let end = segments.last?.end.seconds ?? 0
            try await preview(MeetingLivePartial(id: UUID(), text: self.speech.draft, start: end + 1, end: end + 5))
        }

        /// The same words, with the first turn given to the other speaker.
        func publishOtherSpeakers() async throws {
            guard let checkpoint, let first = published.first else { throw SyntheticFailure.notPrepared }
            let changed = self.published.prefix { $0.speakerID == first.speakerID }.map { segment in
                var segment = segment
                segment.speakerID = self.speech.speakers.first { $0.id != first.speakerID }?.id
                segment.revision += 1
                return segment
            }
            try await checkpoint(.init(segments: changed, speakers: self.speech.speakers))
        }

        /// The words recognized after Stop, up to the end of the sound.
        func publishEnd() async throws {
            guard let preview else { throw SyntheticFailure.notPrepared }
            let end = self.speech.segments.last?.end.seconds ?? 0
            var last = MeetingLivePartial(id: UUID(), text: self.speech.draft, start: end + 1, end: end + 5)
            last.endsRecording = true
            try await preview(last)
        }

        func cancelMemoryAudio(sessionID: MeetingSessionID) async { self.checkpoint = nil; self.preview = nil }

        func process(
            session: MeetingSession,
            sessionDirectory: URL,
            progress: @escaping @MainActor (MeetingProcessingStage) -> Void
        ) async throws -> MeetingProcessingResult {
            progress(.transcribing)
            if !self.released { await withCheckedContinuation { self.held = $0 } }
            var attempt = try XCTUnwrap(session.processingAttempts.last)
            attempt.stage = .completed
            attempt.completedAt = Date()
            var segments = self.published.isEmpty ? self.speech.segments : self.published
            if let lastSpeaker, var clock = segments.last?.end.value.advanced(by: 1000) {
                for word in self.speech.draft.split(separator: " ") {
                    var segment = segments[0]
                    segment.id = UUID()
                    segment.start.value = clock
                    segment.end.value = clock + 280
                    segment.speakerID = lastSpeaker
                    segment.text = String(word)
                    segments.append(segment)
                    clock += 300
                }
            }
            return .init(speakers: self.speech.speakers, segments: segments, attempt: attempt)
        }
    }

    /// Writes a few seconds of silence, so the finished page offers playback.
    private actor InventedCapture: MeetingCaptureControlling {
        nonisolated let track: MeetingAudioTrack
        private var chunk: MeetingAudioChunk?

        init(track: MeetingAudioTrack) { self.track = track }

        func preflightPermissions() async throws {}

        func start(
            session: MeetingSession,
            configuration: MeetingCaptureConfiguration,
            sessionDirectory: URL,
            eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
            liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?
        ) async throws -> MeetingCaptureStartResult {
            self.eventHandler = eventHandler
            let data = Self.silence(seconds: 90)
            let directory = sessionDirectory.appendingPathComponent("tracks")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appendingPathComponent("synthetic.wav"))
            self.chunk = MeetingAudioChunk(
                id: UUID(),
                sequence: 0,
                relativeFilePath: "tracks/synthetic.wav",
                presentationStart: .init(value: 0, timescale: 16_000),
                presentationEnd: .init(value: 90 * 16_000, timescale: 16_000),
                discontinuities: [],
                sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
                byteCount: Int64(data.count),
                finalizationState: .finalized
            )
            return .init(tracks: [self.track], firstPresentationTime: nil)
        }

        private var eventHandler: (@Sendable (MeetingCaptureEvent) -> Void)?

        func emit(_ event: MeetingCaptureEvent) { self.eventHandler?(event) }

        private var stopBarrier: AsyncStream<Void>?
        private(set) var stopCount = 0

        func holdStop(until barrier: AsyncStream<Void>) { self.stopBarrier = barrier }

        func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult {
            self.stopCount += 1
            if let stopBarrier { for await _ in stopBarrier {} }
            self.eventHandler = nil
            var finished = self.track
            finished.chunks = self.chunk.map { [$0] } ?? []
            return .init(tracks: [finished], stoppedAt: Date())
        }

        func shutdownForTermination() async { self.eventHandler = nil }

        private static func silence(seconds: Int) -> Data {
            let sampleBytes = UInt32(seconds * 16_000 * 2)
            var data = Data()
            func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
            data.append(contentsOf: Array("RIFF".utf8)); append(36 + sampleBytes)
            data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
            append(UInt32(16_000)); append(UInt32(32_000)); append(UInt16(2)); append(UInt16(16))
            data.append(contentsOf: Array("data".utf8)); append(sampleBytes)
            data.append(Data(count: Int(sampleBytes)))
            return data
        }
    }

    private final class InventedArbiter: MeetingAudioActivityArbitrating {
        func acquireMeetingCapture() async throws -> MeetingAudioActivityLease { .init(id: UUID()) }
        func release(_ lease: MeetingAudioActivityLease) async {}
    }

    /// The production root in its own window, with the scene phase a hosted window lacks.
    private final class RootWindow {
        let window: UIWindow
        private weak var previous: UIWindow?
        private let scene: UIWindowScene
        private let rotated: Bool

        init(fixture: Fixture, variant: Variant, content: AnyView? = nil) throws {
            self.scene = try XCTUnwrap(
                UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                    .first { $0.activationState == .foregroundActive }
            )
            let services = AppServices.shared
            self.previous = self.scene.windows.first { $0.isKeyWindow }
            self.window = UIWindow(windowScene: self.scene)
            self.window.windowLevel = .init(rawValue: UIWindow.Level.normal.rawValue + 1)
            self.window.overrideUserInterfaceStyle = variant.style
            self.window.traitOverrides.preferredContentSizeCategory = variant.size
            if variant.halfWidth {
                self.window.frame.size.width = self.window.frame.width / 2
                self.window.traitOverrides.horizontalSizeClass = .compact
            }
            self.rotated = variant.landscape
            let screen = content ?? AnyView(
                MobileMeetingRoot(
                    coordinator: fixture.coordinator,
                    asr: services.asr,
                    store: fixture.store,
                    privacy: services.transcriptPrivacy,
                    required: services.requiredResources,
                    privacyActivation: services.privacyActivation,
                    microphones: { .init(identities: [], defaultCoreAudioUID: nil) }
                )
                .environment(\.scenePhase, .active)
            )
            self.window.rootViewController = UIHostingController(rootView: AdaptiveAppTheme(accent: fixture.settings.accentColor) {
                screen
            })
            self.window.makeKeyAndVisible()
            if self.rotated { self.scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) }
            self.window.layoutIfNeeded()
        }

        func close() {
            if self.rotated { self.scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) }
            self.window.isHidden = true
            self.window.rootViewController = nil
            self.previous?.makeKeyAndVisible()
        }
    }
}
