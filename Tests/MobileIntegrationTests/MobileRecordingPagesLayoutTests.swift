import CoreMedia
import CryptoKit
import Foundation
@testable import PichiVoiceMobile
import SwiftUI
import UIKit
import XCTest

/// The recording screen and the finished transcript inside the production root, driven by the
/// production coordinator with invented speech. With `PICHI_LAYOUT_SHOTS` set to a host directory
/// the test also waits at each state for the host to photograph the simulator.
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

    func testOnlyOneExplanationShowsAboveStop() {
        func notice(
            paused: Bool = false,
            availability: MeetingLiveAvailability = .available,
            hasText: Bool = false,
            speakers: MeetingSpeakerProcessingMode? = .streaming,
            compact: Bool = false,
            shows: Bool = true
        ) -> MobileRecordingNotice? {
            MobileRecordingNotice.current(
                isPaused: paused,
                availability: availability,
                hasText: hasText,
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
            release.finish()
            print("LAYOUT_STEP \(variant.name) processing")
            try await self.waitUntil { fixture.processing.isHolding }
            try await self.pause()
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

    private func pause() async throws { try await Task.sleep(for: .milliseconds(700)) }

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
        _ condition: @MainActor () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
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

        init(russian: Bool) {
            self.russian = russian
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

        /// One word per segment, as a recognizer with word timings delivers them.
        var segments: [MeetingTranscriptSegment] {
            var result: [MeetingTranscriptSegment] = []
            var clock: Int64 = 0
            for turn in self.turns {
                for word in turn.text.split(separator: " ") {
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
        private var held: CheckedContinuation<Void, Never>?
        private var released = false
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
            try await checkpoint(.init(segments: segments, speakers: self.speech.speakers, isComplete: false))
            let end = segments.last?.end.seconds ?? 0
            try await preview(MeetingLivePartial(id: UUID(), text: self.speech.draft, start: end + 1, end: end + 5))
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
            return .init(speakers: self.speech.speakers, segments: self.speech.segments, attempt: attempt)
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
