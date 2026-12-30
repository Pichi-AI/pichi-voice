@testable import FluidVoice_Debug
import CoreMedia
import Foundation
import SwiftUI
import XCTest

@MainActor
final class MeetingCoordinatorReportingTests: XCTestCase {
    private var settings: SettingsStore!

    override func setUp() async throws {
        try await super.setUp()
        let suite = "MeetingCoordinatorReportingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(SettingsStore.SpeechModel.parakeetTDTv2.rawValue, forKey: SettingsStore.Keys.selectedSpeechModel)
        defaults.set(MeetingBackendID.productionDefault.rawValue, forKey: SettingsStore.Keys.meetingTranscriptionBackendID)
        self.settings = SettingsStore(defaults: defaults, initializeDesktop: false)
        self.addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    }

    func testStartFailureLogsCodeWithoutErrorDescription() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let capture = ReportingCapture()
        capture.preflightError = NSError(domain: "MeetingProbe", code: 7, userInfo: [NSLocalizedDescriptionKey: "Private /Users/someone/path"])
        var lines: [String] = []
        var reports: [MeetingFailureOperation] = []
        let coordinator = self.makeCoordinator(
            store: MeetingSessionStore(rootDirectory: dir),
            capture: capture,
            logger: { lines.append($0) },
            reporter: { operation, _ in reports.append(operation) }
        )
        do {
            _ = try await coordinator.startRecording(configuration: self.makeConfiguration())
            XCTFail("Expected the permission preflight to fail")
        } catch {
            XCTAssertEqual((error as NSError).code, 7)
        }
        XCTAssertEqual(lines.filter { $0.hasPrefix("Meeting start outcome=") },
                       ["Meeting start outcome=failed mode=inRoom recordAgain=false errorCode=other.7"])
        XCTAssertEqual(reports, [.start])
        XCTAssertFalse(lines.contains { $0.contains("Private") })
    }

    func testDefaultConfigurationFailureLogsCodeButNotCancellation() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var failure: Error = MeetingCaptureError.applicationUnavailable("Private App")
        var lines: [String] = []
        var reports: [MeetingFailureOperation] = []
        let coordinator = MeetingSessionCoordinator(
            store: MeetingSessionStore(rootDirectory: dir),
            capture: ReportingCapture(),
            processing: ReportingProcessing(),
            audioArbiter: ReportingArbiter(),
            settings: self.settings,
            defaultConfigurationResolver: { _, _ in throw failure },
            processingLogger: { lines.append($0) },
            failureReporter: { operation, _ in reports.append(operation) }
        )
        do {
            _ = try await coordinator.defaultConfiguration(
                mode: .onlineCall,
                title: "Private title",
                preferredBundleIdentifier: "us.zoom.xos",
                preferredWindowID: nil,
                requirePreferredApplication: true
            )
            XCTFail("Expected the configuration to fail")
        } catch {}
        let code = MeetingSessionFailure.diagnosticCode(for: failure)
        XCTAssertEqual(lines, ["Meeting start_configuration outcome=failed source=default mode=onlineCall requirePreferred=true errorCode=\(code)"])
        XCTAssertFalse(lines.contains { $0.contains("Private") })
        XCTAssertEqual(reports, [.startConfiguration])

        lines.removeAll()
        reports.removeAll()
        failure = CancellationError()
        do {
            _ = try await coordinator.defaultConfiguration(mode: .inRoom, title: "Private title")
            XCTFail("Expected the configuration to be cancelled")
        } catch {}
        XCTAssertEqual(lines, [])
        XCTAssertEqual(reports, [])
    }

    func testStartCancellationIsNotLoggedAsFailure() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let capture = ReportingCapture()
        capture.preflightError = CancellationError()
        var lines: [String] = []
        var reports: [MeetingFailureOperation] = []
        let coordinator = self.makeCoordinator(
            store: MeetingSessionStore(rootDirectory: dir),
            capture: capture,
            logger: { lines.append($0) },
            reporter: { operation, _ in reports.append(operation) }
        )
        do {
            _ = try await coordinator.startRecording(configuration: self.makeConfiguration())
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertFalse(lines.contains { $0.hasPrefix("Meeting start outcome=") })
        XCTAssertEqual(reports, [])
    }

    func testStartLogsStageWhenSpeechIsDeferred() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let capture = ReportingCapture()
        capture.preflightError = CancellationError()
        var lines: [String] = []
        let coordinator = self.makeCoordinator(
            store: MeetingSessionStore(rootDirectory: dir),
            capture: capture,
            logger: { lines.append($0) }
        )
        var configuration = self.makeConfiguration()
        configuration.audioStorageMode = .retainedFiles
        configuration.speakerProcessingMode = .afterRecording
        _ = try? await coordinator.startRecording(configuration: configuration)
        XCTAssertEqual(capture.preflightCount, 1, "A deferred speech model must not block recording admission")
        XCTAssertTrue(lines.contains("Meeting start speech_deferred stage=model_validation errorCode=other.9"))
    }

    func testStartLogsRedactorStagesWhenSpeechIsDeferred() async throws {
        let cases: [(provider: @MainActor () throws -> (any TranscriptTextRedacting)?, lines: [String])] = [
            ({ throw NSError(domain: "MeetingProbe", code: 13, userInfo: [NSLocalizedDescriptionKey: "Private redactor detail"]) }, [
                "Meeting start speech_deferred stage=redactor errorCode=other.13",
                "Meeting start speech_deferred stage=redactor_unavailable",
            ]),
            ({ nil }, ["Meeting start speech_deferred stage=redactor_unavailable"]),
        ]
        for testCase in cases {
            let dir = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let capture = ReportingCapture()
            capture.startResult = MeetingCaptureStartResult(tracks: [self.makeMicrophoneTrack(chunks: [])], firstPresentationTime: nil)
            var lines: [String] = []
            var reports: [MeetingFailureOperation] = []
            let coordinator = self.makeCoordinator(
                store: MeetingSessionStore(rootDirectory: dir),
                capture: capture,
                redactorProvider: testCase.provider,
                logger: { lines.append($0) },
                reporter: { operation, _ in reports.append(operation) }
            )
            var configuration = self.makeConfiguration()
            configuration.piiRedactionEnabled = true
            _ = try await coordinator.startRecording(configuration: configuration)

            XCTAssertEqual(capture.startCount, 1, "A missing redactor defers speech but keeps recording")
            XCTAssertEqual(lines.filter { $0.contains("stage=redactor") }, testCase.lines)
            XCTAssertEqual(reports, [], "Deferred speech is not an error report")
            XCTAssertFalse(lines.contains { $0.contains("Private") })
            await coordinator.shutdownForTermination()
        }
    }

    func testCaptureEventsAndMuteChangesAreLoggedWithoutDetail() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let capture = ReportingCapture()
        let track = self.makeMicrophoneTrack(chunks: [])
        capture.startResult = MeetingCaptureStartResult(tracks: [track], firstPresentationTime: nil)
        var lines: [String] = []
        let coordinator = self.makeCoordinator(
            store: MeetingSessionStore(rootDirectory: dir),
            capture: capture,
            logger: { lines.append($0) }
        )
        let session = try await coordinator.startRecording(configuration: self.makeConfiguration())
        XCTAssertEqual(coordinator.state, .recordingDegraded(session.id), "Deferred live transcription marks the recording degraded")
        lines.removeAll()
        capture.emit(.interrupted(kind: .sourceLost, trackID: track.id, detail: "Private device name"))
        capture.emit(.microphoneMuteStateChanged(.muted))
        capture.emit(.microphoneMuteStateChanged(.muted))
        await self.drainCaptureEvents()

        XCTAssertEqual(lines.filter { $0.hasPrefix("Meeting capture_event") },
                       ["Meeting capture_event kind=sourceLost track=microphone state=recordingDegraded"])
        XCTAssertEqual(lines.filter { $0.hasPrefix("Meeting microphone_mute") },
                       ["Meeting microphone_mute state=muted"], "Only mute transitions are logged")
        XCTAssertFalse(lines.contains { $0.contains("Private device name") })
        await coordinator.shutdownForTermination()
    }

    func testTrackHealthCaptureMethodAndEchoChangesAreLogged() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let capture = ReportingCapture()
        var microphone = self.makeMicrophoneTrack(chunks: [])
        microphone.health.status = .healthy
        microphone.health.silentForSeconds = 0
        var applicationAudio = self.makeMicrophoneTrack(chunks: [])
        applicationAudio.kind = .applicationAudio
        applicationAudio.health.status = .healthy
        applicationAudio.health.silentForSeconds = 0
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone, applicationAudio], firstPresentationTime: nil)
        var lines: [String] = []
        let coordinator = self.makeCoordinator(
            store: MeetingSessionStore(rootDirectory: dir),
            capture: capture,
            logger: { lines.append($0) }
        )
        _ = try await coordinator.startRecording(configuration: self.makeOnlineCallConfiguration())
        capture.emit(.microphoneMuteStateChanged(.unmuted))
        await self.drainCaptureEvents()
        var silentHealth = applicationAudio.health
        silentHealth.silentForSeconds = 100
        capture.emit(.trackHealth(trackID: applicationAudio.id, health: silentHealth))
        capture.emit(.trackHealth(trackID: applicationAudio.id, health: silentHealth))
        capture.emit(.trackHealth(trackID: applicationAudio.id, health: applicationAudio.health))
        capture.emit(.captureMethodChanged(trackID: microphone.id, method: .avCaptureSession, ack: nil))
        capture.emit(.microphoneEchoProtectionChanged(.unfiltered))
        capture.emit(.microphoneEchoProtectionChanged(.unfiltered))
        capture.emit(.microphoneEchoProtectionChanged(.softwareEchoCancelled))
        await self.drainCaptureEvents()

        XCTAssertEqual(lines.filter { $0.hasPrefix("Meeting track_health") }, [
            "Meeting track_health track=applicationAudio status=degraded silenceWatchdog=true",
            "Meeting track_health track=applicationAudio status=healthy silenceWatchdog=false",
        ], "Only status transitions are logged")
        XCTAssertEqual(lines.filter { $0.hasPrefix("Meeting capture_method") }, [
            "Meeting capture_method track=microphone method=avCaptureSession",
        ])
        XCTAssertEqual(lines.filter { $0.hasPrefix("Meeting echo_protection") }, [
            "Meeting echo_protection state=unfiltered",
            "Meeting echo_protection state=softwareEchoCancelled",
        ])
        await coordinator.shutdownForTermination()
    }

    func testFailedMicrophoneToggleIsLoggedWithCode() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let capture = ReportingCapture()
        var applicationAudio = self.makeMicrophoneTrack(chunks: [])
        applicationAudio.kind = .applicationAudio
        capture.startResult = MeetingCaptureStartResult(
            tracks: [self.makeMicrophoneTrack(chunks: []), applicationAudio],
            firstPresentationTime: nil
        )
        capture.manualMuteError = MeetingCaptureError.noActiveCapture
        var lines: [String] = []
        var reports: [MeetingFailureOperation] = []
        let coordinator = self.makeCoordinator(
            store: MeetingSessionStore(rootDirectory: dir),
            capture: capture,
            logger: { lines.append($0) },
            reporter: { operation, _ in reports.append(operation) }
        )
        let session = try await coordinator.startRecording(configuration: self.makeOnlineCallConfiguration())

        await coordinator.toggleMicrophoneRecording(expectedSessionID: session.id)

        XCTAssertEqual(capture.manualMuteRequests, [true])
        let domain = (MeetingCaptureError.noActiveCapture as NSError).domain
        XCTAssertEqual(lines.filter { $0.hasPrefix("Meeting microphone_toggle") },
                       ["Meeting microphone_toggle outcome=failed errorCode=\(domain).noActiveCapture"])
        XCTAssertEqual(reports, [.microphoneToggle])
        XCTAssertFalse(coordinator.isMicrophoneControlPending)
        await coordinator.shutdownForTermination()
    }

    func testStopFailuresAreLoggedOnceWithCode() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let capture = ReportingCapture()
        capture.startResult = MeetingCaptureStartResult(tracks: [self.makeMicrophoneTrack(chunks: [])], firstPresentationTime: nil)
        var lines: [String] = []
        var reports: [MeetingFailureOperation] = []
        let coordinator = self.makeCoordinator(
            store: MeetingSessionStore(rootDirectory: dir),
            capture: capture,
            logger: { lines.append($0) },
            reporter: { operation, _ in reports.append(operation) }
        )
        do {
            _ = try await coordinator.stopAndTranscribe()
            XCTFail("Stop without a recording must be refused")
        } catch {}
        XCTAssertEqual(lines.filter { $0.hasPrefix("Meeting stop outcome=failed") }.count, 1)
        XCTAssertEqual(reports, [.stop])

        lines.removeAll()
        reports.removeAll()
        _ = try await coordinator.startRecording(configuration: self.makeConfiguration())
        capture.stopError = NSError(domain: "MeetingProbe", code: 11, userInfo: [NSLocalizedDescriptionKey: "Private stop detail"])
        do {
            _ = try await coordinator.stopAndTranscribe()
            XCTFail("Expected the capture stop to fail")
        } catch {
            XCTAssertEqual((error as NSError).code, 11)
        }
        let stops = lines.filter { $0.hasPrefix("Meeting stop outcome=") }
        XCTAssertEqual(stops, ["Meeting stop outcome=failed errorCode=other.11"])
        XCTAssertEqual(reports, [.stop])
        XCTAssertFalse(lines.contains { $0.hasPrefix("Meeting processing outcome=") })
        XCTAssertFalse(lines.contains { $0.contains("Private") })
        await coordinator.shutdownForTermination()
    }

    func testStopDuringUnexpectedStopIsLoggedAsActivityInProgress() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let capture = ReportingCapture()
        capture.startResult = MeetingCaptureStartResult(tracks: [self.makeMicrophoneTrack(chunks: [])], firstPresentationTime: nil)
        var lines: [String] = []
        var reports: [MeetingFailureOperation] = []
        let coordinator = self.makeCoordinator(
            store: MeetingSessionStore(rootDirectory: dir),
            capture: capture,
            logger: { lines.append($0) },
            reporter: { operation, _ in reports.append(operation) }
        )
        _ = try await coordinator.startRecording(configuration: self.makeConfiguration())
        let stopReached = self.expectation(description: "The unexpected stop waits in capture")
        capture.holdStop(onReached: { stopReached.fulfill() })
        capture.emit(.interrupted(kind: .captureStoppedUnexpectedly, trackID: nil, detail: "Fixture stop"))
        await self.fulfillment(of: [stopReached], timeout: 5)
        lines.removeAll()
        reports.removeAll()

        do {
            _ = try await coordinator.stopAndTranscribe()
            XCTFail("Stop must be refused while the unexpected stop is finishing")
        } catch {
            XCTAssertEqual(error as? MeetingCoordinatorError, .activityInProgress)
        }
        let code = MeetingSessionFailure.diagnosticCode(for: MeetingCoordinatorError.activityInProgress)
        XCTAssertEqual(lines.filter { $0.hasPrefix("Meeting stop outcome=") },
                       ["Meeting stop outcome=failed errorCode=\(code)"])
        XCTAssertEqual(reports, [.stop])

        capture.releaseStop()
        await coordinator.shutdownForTermination()
    }

    func testRetryRefusalIsLoggedButProcessingFailureIsNotDuplicated() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeRecordedSession()
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)
        var lines: [String] = []
        var reports: [MeetingFailureOperation] = []
        let coordinator = self.makeCoordinator(
            store: store,
            processing: ReportingFailingProcessing(error: NSError(domain: "MeetingProbe", code: 42)),
            logger: { lines.append($0) },
            reporter: { operation, _ in reports.append(operation) }
        )
        await coordinator.ensureRestored()

        do {
            _ = try await coordinator.retryProcessing(sessionID: session.id, languageCode: "not a language")
            XCTFail("An unsupported language must be refused")
        } catch {}
        let refusalCode = MeetingSessionFailure.diagnosticCode(for: MeetingCoordinatorError.unsupportedRetranscriptionLanguage)
        XCTAssertEqual(lines.filter { $0.hasPrefix("Meeting retry outcome=") },
                       ["Meeting retry outcome=failed session=\(session.id) restarting=false languageChange=true errorCode=\(refusalCode)"])
        XCTAssertEqual(reports, [.retry])

        lines.removeAll()
        reports.removeAll()
        do {
            _ = try await coordinator.retryProcessing(sessionID: session.id)
            XCTFail("Expected the processing error")
        } catch {}
        XCTAssertEqual(lines.filter { $0.hasPrefix("Meeting processing outcome=failed") }.count, 1)
        XCTAssertFalse(lines.contains { $0.hasPrefix("Meeting retry outcome=") }, "The processing line already reports this failure")
        XCTAssertEqual(reports, [.processing])
    }

    func testRetryFailureOfARedactedSessionIsLoggedWithCode() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var session = self.makeRecordedSession()
        session.piiRedactionEnabled = true
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)
        var lines: [String] = []
        var reports: [MeetingFailureOperation] = []
        let coordinator = self.makeCoordinator(
            store: store,
            processing: ReportingFailingProcessing(
                error: NSError(domain: "MeetingProbe", code: 43, userInfo: [NSLocalizedDescriptionKey: "Private retry detail"])
            ),
            logger: { lines.append($0) },
            reporter: { operation, _ in reports.append(operation) }
        )
        await coordinator.ensureRestored()

        var thrown: Error?
        do {
            _ = try await coordinator.retryProcessing(sessionID: session.id)
            XCTFail("Expected the processing error")
        } catch { thrown = error }
        let processing = lines.filter { $0.hasPrefix("Meeting processing outcome=failed") }
        XCTAssertEqual(processing.count, 1)
        XCTAssertFalse(processing[0].contains("errorCode="), "A redacted session's processing line carries no code")
        let code = MeetingSessionFailure.diagnosticCode(for: try XCTUnwrap(thrown))
        XCTAssertEqual(lines.filter { $0.hasPrefix("Meeting retry outcome=") },
                       ["Meeting retry outcome=failed session=\(session.id) restarting=false languageChange=false errorCode=\(code)"])
        XCTAssertFalse(lines.contains { $0.contains("Private") })
        XCTAssertEqual(reports, [.processing], "Processing reports the failure even when its line carries no code")
    }

    func testFailedInitialSaveAtStartIsLoggedWithCode() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ReportingSaveFailingStore(inner: MeetingSessionStore(rootDirectory: dir))
        let capture = ReportingCapture()
        capture.startResult = MeetingCaptureStartResult(tracks: [self.makeMicrophoneTrack(chunks: [])], firstPresentationTime: nil)
        var lines: [String] = []
        var reports: [MeetingFailureOperation] = []
        let coordinator = self.makeCoordinator(
            store: store,
            capture: capture,
            logger: { lines.append($0) },
            reporter: { operation, _ in reports.append(operation) }
        )
        await store.failNextSave()

        let session = try await coordinator.startRecording(configuration: self.makeConfiguration())
        XCTAssertEqual(lines.filter { $0.hasPrefix("Meeting save outcome=") },
                       ["Meeting save outcome=failed context=start_initial session=\(session.id) errorCode=\(NSCocoaErrorDomain).\(CocoaError.fileWriteUnknown.rawValue)"])
        XCTAssertEqual(reports, [.save])
        await coordinator.shutdownForTermination()
    }

    func testFailedRecoveryResolutionSaveIsLoggedWithCode() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = self.makeSession(state: .failed, endedAt: Date())
        let store = ReportingSaveFailingStore(inner: MeetingSessionStore(rootDirectory: dir), recoverable: [session])
        await store.failNextSave()
        var lines: [String] = []
        var reports: [MeetingFailureOperation] = []
        let coordinator = self.makeCoordinator(
            store: store,
            logger: { lines.append($0) },
            reporter: { operation, _ in reports.append(operation) }
        )

        await coordinator.ensureRestored()

        XCTAssertEqual(lines.filter { $0.hasPrefix("Meeting save outcome=") },
                       ["Meeting save outcome=failed context=recovery_resolve session=\(session.id) errorCode=\(NSCocoaErrorDomain).\(CocoaError.fileWriteUnknown.rawValue)"])
        XCTAssertEqual(reports, [.save])
        XCTAssertEqual(lines.filter { $0.hasPrefix("Meeting recovery_scan") }, ["Meeting recovery_scan recoverable=1 viable=0"])
    }

    func testFailedStopReportsCallMuteFactsWithoutProcessing() async throws {
        self.settings.meetingFollowCallMicrophone = true
        for callMuteSeen in [false, true] {
            try await self.assertFailedStopReportsCallMuteFacts(callMuteSeen: callMuteSeen)
        }
    }

    func testBindingWarningFollowsTheSelectedPolicyForBothComputerAudioModes() async throws {
        for mode in [MeetingCaptureMode.onlineCall, .systemAudio, .inRoom] {
            for enabled in [true, false] {
                let dir = self.makeTempDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let capture = ReportingCapture()
                var tracks = [self.makeMicrophoneTrack(chunks: [])]
                if mode != .inRoom {
                    var remote = self.makeMicrophoneTrack(chunks: [])
                    remote.kind = .applicationAudio
                    tracks.append(remote)
                }
                capture.startResult = MeetingCaptureStartResult(tracks: tracks, firstPresentationTime: nil)
                let owner = self.makeCoordinator(store: MeetingSessionStore(rootDirectory: dir), capture: capture, logger: { _ in })
                var config = mode == .onlineCall ? self.makeOnlineCallConfiguration() : self.makeConfiguration()
                config.mode = mode
                self.settings.meetingFollowCallMicrophone = enabled
                XCTAssertFalse(owner.isWaitingForCallMicrophone)
                _ = try await owner.startRecording(configuration: config)
                XCTAssertEqual(owner.isWaitingForCallMicrophone, enabled && mode != .inRoom, "\(mode), sync=\(enabled)")
                capture.emit(.callMicrophoneObservationBound)
                await self.drainCaptureEvents()
                XCTAssertEqual(owner.isWaitingForCallMicrophone, enabled && mode != .inRoom, "Binding alone cannot read the control")
                capture.emit(.callMicrophoneSynchronizationChanged(true))
                await self.drainCaptureEvents()
                XCTAssertFalse(owner.isWaitingForCallMicrophone)
                capture.emit(.callMicrophoneSynchronizationChanged(false))
                await self.drainCaptureEvents()
                XCTAssertEqual(owner.isWaitingForCallMicrophone, enabled && mode != .inRoom)
                await owner.shutdownForTermination()
            }
        }
    }

    func testUnconfirmedCallIsDifferentFromReceivingMicrophoneAudio() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        for dark in [false, true] {
            let dir = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let capture = ReportingCapture()
            let mic = self.makeMicrophoneTrack(chunks: [])
            var remote = self.makeMicrophoneTrack(chunks: [])
            remote.kind = .applicationAudio
            capture.startResult = MeetingCaptureStartResult(tracks: [mic, remote], firstPresentationTime: nil)
            let owner = self.makeCoordinator(store: MeetingSessionStore(rootDirectory: dir), capture: capture, logger: { _ in })
            let config = self.makeOnlineCallConfiguration()
            self.settings.meetingFollowCallMicrophone = true
            let session = try await owner.startRecording(configuration: config)
            let notes = MeetingNotesModel { _, _ in throw CancellationError() }
            notes.show(session)
            let view = CallBindingCanvas(owner: owner, session: session, notes: notes)
            let host = PichiMeetingUIHost(view, size: NSSize(width: 760, height: 660), dark: dark)
            defer { host.close() }
            let warning = "meeting.microphone.awaiting-call"
            var health = mic.health
            health.status = .healthy
            capture.emit(.trackHealth(trackID: mic.id, health: health))
            let waiting = await host.settle { AccessibilityTree.element(warning, under: host.view) != nil }
            XCTAssertTrue(waiting, "Healthy audio is not proof of a bound call")
            XCTAssertTrue(owner.isWaitingForCallMicrophone)
            let button = try XCTUnwrap(AccessibilityTree.element("meeting.microphone.recording-toggle", under: host.view))
            AccessibilityTree.press(button)
            _ = await host.settle { !capture.manualMuteRequests.isEmpty }
            XCTAssertEqual(capture.manualMuteRequests, [true])
            capture.emit(.microphoneMuteStateChanged(.manuallyMuted))
            let paused = await host.settle { AccessibilityTree.element(warning, under: host.view) == nil }
            XCTAssertTrue(paused)
            capture.emit(.microphoneMuteStateChanged(.unmuted))
            let waitingAgain = await host.settle { AccessibilityTree.element(warning, under: host.view) != nil }
            XCTAssertTrue(waitingAgain)
            capture.emit(.callMicrophoneObservationBound)
            await self.drainCaptureEvents()
            XCTAssertNotNil(AccessibilityTree.element(warning, under: host.view))
            XCTAssertTrue(owner.isWaitingForCallMicrophone)
            capture.emit(.callMicrophoneSynchronizationChanged(true))
            let bound = await host.settle { AccessibilityTree.element(warning, under: host.view) == nil }
            XCTAssertTrue(bound)
            XCTAssertFalse(owner.isWaitingForCallMicrophone)
            capture.emit(.callMicrophoneSynchronizationChanged(false))
            let lost = await host.settle { AccessibilityTree.element(warning, under: host.view) != nil }
            XCTAssertTrue(lost)
            XCTAssertEqual(owner.microphoneMuteState, .unmuted)
            capture.emit(.microphoneMuteStateChanged(.muted))
            let callMuted = await host.settle { AccessibilityTree.element(warning, under: host.view) == nil }
            XCTAssertTrue(callMuted, "Do not claim the microphone is recording when the gate is closed")
            capture.emit(.microphoneMuteStateChanged(.unmuted))
            let reopened = await host.settle { AccessibilityTree.element(warning, under: host.view) != nil }
            XCTAssertTrue(reopened, "Opening the gate is not proof of a usable observation")
            capture.emit(.callMicrophoneSynchronizationChanged(true))
            let recovered = await host.settle { AccessibilityTree.element(warning, under: host.view) == nil }
            XCTAssertTrue(recovered)
            XCTAssertEqual(capture.manualMuteRequests, [true])
            XCTAssertEqual(owner.microphoneMuteState, .unmuted)
            await owner.shutdownForTermination()
        }
    }

    private struct CallBindingCanvas: View {
        @ObservedObject var owner: MeetingSessionCoordinator
        let session: MeetingSession
        let notes: MeetingNotesModel

        var body: some View {
            MeetingRecordingCanvas(
                session: self.session,
                trackHealth: self.owner.trackHealth,
                liveTranscript: .empty,
                microphoneMuteState: self.owner.microphoneMuteState,
                isWaitingForCallMicrophone: self.owner.isWaitingForCallMicrophone,
                onToggleMicrophone: { Task { await self.owner.toggleMicrophoneRecording(expectedSessionID: self.session.id) } },
                isStopping: false,
                notes: self.notes,
                onStop: {}
            )
        }
    }

    private func assertFailedStopReportsCallMuteFacts(callMuteSeen: Bool) async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let capture = ReportingCapture()
        var applicationAudio = self.makeMicrophoneTrack(chunks: [])
        applicationAudio.kind = .applicationAudio
        capture.startResult = MeetingCaptureStartResult(
            tracks: [self.makeMicrophoneTrack(chunks: []), applicationAudio],
            firstPresentationTime: nil
        )
        var reports: [MeetingActivityReport] = []
        let coordinator = self.makeCoordinator(
            store: MeetingSessionStore(rootDirectory: dir),
            capture: capture,
            logger: { _ in },
            activityReporter: { reports.append($0) }
        )
        _ = try await coordinator.startRecording(configuration: self.makeOnlineCallConfiguration())
        XCTAssertTrue(coordinator.isWaitingForCallMicrophone)
        capture.emit(.callMicrophoneObservationBound)
        capture.emit(.callMicrophoneSynchronizationChanged(true))
        await self.drainCaptureEvents()
        XCTAssertFalse(coordinator.isWaitingForCallMicrophone, "A readable microphone confirms live synchronization")
        capture.emit(.callMicrophoneSynchronizationChanged(false))
        if callMuteSeen { capture.emit(.callMicrophoneMuteSeen) }
        capture.emit(.microphoneMuteStateChanged(.muted))
        capture.emit(.microphoneMuteStateChanged(.unmuted))
        capture.emit(.microphoneMuteStateChanged(.manuallyMuted))
        await self.drainCaptureEvents()
        XCTAssertTrue(coordinator.isWaitingForCallMicrophone, "The report keeps the earlier binding even after live confirmation expires")
        XCTAssertEqual(coordinator.microphoneMuteState, .manuallyMuted, "Losing confirmation never opens the microphone")
        XCTAssertEqual(reports, [], "Nothing is reported while recording")

        capture.stopError = NSError(domain: "MeetingProbe", code: 11)
        do {
            _ = try await coordinator.stopAndTranscribe()
            XCTFail("Expected the capture stop to fail")
        } catch {}
        XCTAssertEqual(reports.count, 1, "A failed stop reports the recording and starts no processing")
        guard case let .recordingFinished(facts, stop, mute) = reports.first else {
            return XCTFail("Expected a finished recording, got \(reports)")
        }
        XCTAssertEqual(facts.communicationModuleID, "zoom")
        XCTAssertEqual(facts.mode, .onlineCall)
        XCTAssertNotNil(facts.duration)
        XCTAssertEqual(stop, .stopFailed)
        XCTAssertEqual(
            mute,
            MeetingRecordingMuteFacts(followsCallMicrophone: true, observation: .bound, callMuteSeen: callMuteSeen, manualMuteUsed: true),
            "A paused call microphone alone is not the person's mute"
        )
        await coordinator.shutdownForTermination()
    }

    func testCallTileNameSurvivesStopSaveCorrectionAndUndoWithoutLoggingParticipants() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = ReportingCapture()
        let processing = ReportingProcessing()
        let participantID = UUID()
        var remote = self.makeMicrophoneTrack(chunks: [])
        remote.kind = .applicationAudio
        let tracks = [self.makeMicrophoneTrack(chunks: []), remote]
        capture.startResult = .init(tracks: tracks, firstPresentationTime: nil)
        processing.speakers = [.init(
            id: participantID,
            displayName: "Speaker 1",
            diarizationClusterID: nil,
            trackKind: .applicationAudio,
            isLocalUser: false,
            identityCandidates: [],
            generatedParticipantNumber: 1
        )]
        processing.segments = [.init(
            id: UUID(),
            start: .init(value: 0, timescale: 1),
            end: .init(value: 5, timescale: 1),
            sourceTrackID: remote.id,
            speakerID: participantID,
            text: "Test",
            revision: 0,
            status: .final,
            overlap: .none,
            completeness: .complete
        )]
        var lines: [String] = []
        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: capture,
            processing: processing,
            audioArbiter: ReportingArbiter(),
            settings: self.settings,
            prepareRegisteredSpeakerResources: { _ in },
            registeredModelsExistOnDisk: { _ in true },
            processingLogger: { lines.append($0) },
            isCalendarEnabled: { false },
            readCallLink: { _ in nil }
        )
        self.settings.meetingUseCallSpeakerNames = true
        let started = try await coordinator.startRecording(configuration: self.makeOnlineCallConfiguration())
        XCTAssertEqual(capture.namesEnabled, true)
        let timebase = started.timebase
        let origin = Double(timebase.startedHostTime) * Double(timebase.machTimebaseNumerator)
            / Double(timebase.machTimebaseDenominator) / 1_000_000_000
        let clock = CallTileClock()
        let monitor = MeetingCallSpeakerMonitor(sessionID: started.id, ownership: started.profileOwnership, clock: { clock.now })
        for second in 0...5 {
            clock.set(origin + Double(second))
            monitor.request { [.init(name: "VisibleSpeaker", isSpeaking: true), .init(name: "SilentTile")] }
            await monitor.joinCurrentRead()
        }
        await monitor.stop()
        capture.stopResult = .init(
            tracks: tracks,
            stoppedAt: started.startedAt.addingTimeInterval(5),
            nameCallSpeakers: monitor.naming(for: started.id)
        )
        let completed = try await coordinator.stopAndTranscribe()
        XCTAssertEqual(completed.speakers.first?.displayName, "VisibleSpeaker")
        XCTAssertNil(monitor.takeTimeline())
        let stored = try await store.load(id: started.id)
        XCTAssertEqual(stored?.speakers.first?.displayName, "VisibleSpeaker")
        let saved = try JSONEncoder().encode(stored)
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("SilentTile"))
        let corrected = try await coordinator.renameSpeaker(sessionID: started.id, speakerID: participantID, to: "Corrected")
        XCTAssertEqual(corrected.speakers.first?.displayName, "Corrected")
        let undone = try await coordinator.undoTranscriptCorrection(sessionID: started.id)
        XCTAssertEqual(undone.speakers.first?.displayName, "VisibleSpeaker")
        XCTAssertFalse(lines.contains { $0.contains("VisibleSpeaker") || $0.contains("SilentTile") })
        await coordinator.shutdownForTermination()
    }

    func testStoppedRecordingReportsDurationAndItsProcessingOutcome() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let capture = ReportingCapture()
        let track = self.makeMicrophoneTrack(chunks: [])
        capture.startResult = MeetingCaptureStartResult(tracks: [track], firstPresentationTime: nil)
        var lines: [String] = []
        var reports: [MeetingActivityReport] = []
        let coordinator = MeetingSessionCoordinator(
            store: MeetingSessionStore(rootDirectory: dir),
            capture: capture,
            processing: ReportingFailingProcessing(error: NSError(domain: "MeetingProbe", code: 42)),
            audioArbiter: ReportingArbiter(),
            settings: self.settings,
            processingLogger: { lines.append($0) },
            activityReporter: { reports.append($0) }
        )
        let session = try await coordinator.startRecording(configuration: self.makeConfiguration())
        XCTAssertFalse(lines.contains { $0.hasPrefix("Meeting start speech_deferred") }, "\(lines)")
        capture.stopResult = MeetingCaptureStopResult(tracks: [track], stoppedAt: session.startedAt.addingTimeInterval(20 * 60))
        do {
            _ = try await coordinator.stopAndTranscribe()
            XCTFail("Expected the processing error")
        } catch {
            XCTAssertEqual((error as NSError).code, 42)
        }

        XCTAssertEqual(reports.count, 2)
        guard case let .recordingFinished(facts, stop, mute) = reports.first,
              case let .processingFinished(processed, outcome, stage, trigger) = reports.last else {
            return XCTFail("Expected the recording and then its processing, got \(reports)")
        }
        XCTAssertNil(facts.communicationModuleID)
        XCTAssertEqual(facts.mode, .inRoom)
        XCTAssertEqual(try XCTUnwrap(facts.duration), 20 * 60, accuracy: 0.001)
        XCTAssertEqual(stop, .stopped)
        XCTAssertEqual(mute, MeetingRecordingMuteFacts(), "An in-room recording has no call microphone to follow")
        XCTAssertEqual(processed, facts)
        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(stage, .transcribing)
        XCTAssertEqual(trigger, .afterRecording)
        await coordinator.shutdownForTermination()
    }

    func testUnexpectedStopReportsTheRecording() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let capture = ReportingCapture()
        capture.startResult = MeetingCaptureStartResult(tracks: [self.makeMicrophoneTrack(chunks: [])], firstPresentationTime: nil)
        var reports: [MeetingActivityReport] = []
        let reported = self.expectation(description: "The interrupted recording is reported")
        let coordinator = self.makeCoordinator(
            store: MeetingSessionStore(rootDirectory: dir),
            capture: capture,
            logger: { _ in },
            activityReporter: { reports.append($0); reported.fulfill() }
        )
        _ = try await coordinator.startRecording(configuration: self.makeConfiguration())
        capture.emit(.interrupted(kind: .captureStoppedUnexpectedly, trackID: nil, detail: "Fixture stop"))
        await self.fulfillment(of: [reported], timeout: 5)
        await coordinator.shutdownForTermination()
        XCTAssertEqual(reports.count, 1, "Termination after an unexpected stop reports the recording only once")
        guard case let .recordingFinished(facts, stop, _) = reports.first else {
            return XCTFail("Expected a finished recording, got \(reports)")
        }
        XCTAssertEqual(stop, .unexpected)
        XCTAssertEqual(facts.mode, .inRoom)
        XCTAssertNotNil(facts.duration)
    }

    func testFailedRetryReportsProcessingOutcomeAsRetry() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeRecordedSession()
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)
        var reports: [MeetingActivityReport] = []
        let coordinator = self.makeCoordinator(
            store: store,
            processing: ReportingFailingProcessing(error: NSError(domain: "MeetingProbe", code: 42)),
            logger: { _ in },
            activityReporter: { reports.append($0) }
        )
        await coordinator.ensureRestored()

        do {
            _ = try await coordinator.retryProcessing(sessionID: session.id)
            XCTFail("Expected the processing error")
        } catch {}
        XCTAssertEqual(reports.count, 1)
        guard case let .processingFinished(facts, outcome, _, trigger) = reports.first else {
            return XCTFail("Expected the processing outcome, got \(reports)")
        }
        XCTAssertEqual(facts, MeetingRecordingFacts(session))
        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(trigger, .retry)
    }

    func testDiagnosticCodeNamesSwiftErrorCasesWithoutPayloads() {
        let captureDomain = (MeetingCaptureError.microphoneUnavailable as NSError).domain
        XCTAssertEqual(MeetingSessionFailure.diagnosticCode(for: MeetingCaptureError.microphoneUnavailable),
                       "\(captureDomain).microphoneUnavailable")
        XCTAssertEqual(MeetingSessionFailure.diagnosticCode(for: MeetingCaptureError.applicationUnavailable("Private App")),
                       "\(captureDomain).applicationUnavailable")
        XCTAssertEqual(MeetingSessionFailure.diagnosticCode(for: NSError(domain: "MeetingProbe", code: 42)), "other.42")
        let described = DescribedProbeError.leak as NSError
        XCTAssertEqual(MeetingSessionFailure.diagnosticCode(for: DescribedProbeError.leak), "\(described.domain).\(described.code)")
    }

    func testPersistenceQueueLogsOnlyUnawaitedSaveFailures() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var lines: [String] = []
        var reports: [MeetingFailureOperation] = []
        let queued = MeetingSessionPersistenceQueue(
            store: ReportingSaveFailingStore(inner: MeetingSessionStore(rootDirectory: dir), rejectsCompleted: true),
            failureLogger: { lines.append($0) },
            failureReporter: { operation, _ in reports.append(operation) }
        )
        let session = self.makeSession(state: .completed)
        queued.enqueue(session)
        await queued.flush()
        XCTAssertEqual(lines, ["Meeting save outcome=failed context=queued session=\(session.id) errorCode=\(NSCocoaErrorDomain).\(CocoaError.fileWriteUnknown.rawValue)"])
        XCTAssertEqual(reports, [.save])

        lines.removeAll()
        reports.removeAll()
        let awaited = MeetingSessionPersistenceQueue(
            store: ReportingSaveFailingStore(inner: MeetingSessionStore(rootDirectory: dir), rejectsCompleted: true),
            failureLogger: { lines.append($0) },
            failureReporter: { operation, _ in reports.append(operation) }
        )
        do {
            try await awaited.save(session)
            XCTFail("Expected the synthetic save rejection")
        } catch {}
        XCTAssertTrue(lines.isEmpty, "An awaited save reports to its caller")
        XCTAssertEqual(reports, [])
    }

    func testRecoveryScanLogsFoundRecordings() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeRecordedSession()
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)
        var lines: [String] = []
        let coordinator = self.makeCoordinator(
            store: store,
            logger: { lines.append($0) }
        )
        await coordinator.ensureRestored()
        XCTAssertEqual(lines.filter { $0.hasPrefix("Meeting recovery_scan") }, ["Meeting recovery_scan recoverable=1 viable=1"])
        XCTAssertEqual(coordinator.state, .interrupted(session.id))
    }

    func testProcessingFailureLineCarriesTheCodeWithoutTheErrorDescription() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeRecordedSession()
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)
        let error = MeetingProcessingError.providerDoesNotSupportLanguage("Private /Users/someone/path")
        var lines: [String] = []
        let coordinator = self.makeCoordinator(
            store: store,
            processing: ReportingFailingProcessing(error: error),
            logger: { lines.append($0) }
        )
        await coordinator.ensureRestored()
        do {
            _ = try await coordinator.retryProcessing(sessionID: session.id)
            XCTFail("Expected the processing error")
        } catch {}
        let failures = lines.filter { $0.hasPrefix("Meeting processing outcome=failed") }
        XCTAssertEqual(failures.count, 1)
        XCTAssertTrue(failures.first?.hasSuffix(".MeetingProcessingError.providerDoesNotSupportLanguage") == true, "\(failures)")
        XCTAssertFalse(lines.contains { $0.contains("Private") || $0.contains("detail=") })
        let saved = try await store.load(id: session.id)
        XCTAssertEqual(saved?.failures.last?.message, error.localizedDescription, "The recording keeps the text the interface shows")
    }

    func testRecoveryScanReadFailureIsLoggedWithCodeOnly() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let number = Int.random(in: 10000000...99999999)
        let store = ReportingSaveFailingStore(inner: MeetingSessionStore(rootDirectory: dir))
        await store.failReads(self.makePrivateError(code: number))
        let coordinator = self.makeCoordinator(store: store, logger: { _ in })

        await coordinator.ensureRestored()

        await self.assertSingleLine(
            containing: "errorCode=other.\(number)",
            endsWith: "Meeting recovery scan failed; will retry next ensureRestored: errorCode=other.\(number)"
        )
    }

    func testRecoverySaveFailuresAreLoggedWithCodeOnly() async throws {
        var completed = self.makeRecordedSession()
        completed.processingAttempts = [MeetingProcessingAttempt(
            id: UUID(),
            startedAt: completed.startedAt,
            completedAt: completed.startedAt,
            stage: .completed,
            pipelineVersion: MeetingProcessingPipeline.pipelineVersion,
            asrProvider: nil,
            asrModel: nil,
            languageCode: "en",
            diarizationModel: nil,
            lastCompletedTrackID: nil,
            errorCode: nil
        )]
        let empty = self.makeSession(state: .interrupted, endedAt: Date())
        var deferred = self.makeRecordedSession()
        deferred.state = .processing
        deferred.startedAt = deferred.startedAt.addingTimeInterval(-3600)
        let scenarios: [(recoverable: [MeetingSession], failing: MeetingSession, message: String)] = [
            ([completed], completed, "Failed to persist retained meeting result for"),
            ([empty], empty, "Failed to persist non-viable recovery classification for"),
            ([deferred, self.makeRecordedSession()], deferred, "Failed to persist deferred recovery for"),
        ]
        for scenario in scenarios {
            let dir = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = ReportingSaveFailingStore(inner: MeetingSessionStore(rootDirectory: dir), recoverable: scenario.recoverable)
            await store.failSaving(scenario.failing.id)
            let coordinator = self.makeCoordinator(store: store, logger: { _ in })

            await coordinator.ensureRestored()

            await self.assertSingleLine(
                containing: "\(scenario.message) \(scenario.failing.id)",
                endsWith: ": errorCode=\(NSCocoaErrorDomain).\(CocoaError.fileWriteUnknown.rawValue)"
            )
        }
    }

    func testRetentionSweepFailuresAreLoggedWithCodeOnly() async throws {
        self.settings.meetingAudioRetentionPolicy = .afterTranscription
        let number = Int.random(in: 10000000...99999999)
        let error = self.makePrivateError(code: number)
        for failure in ["read", "save", "delete"] {
            let dir = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let inner = MeetingSessionStore(rootDirectory: dir)
            var session = self.makeRecordedSession()
            session.state = .completed
            try await inner.create(session)
            try await self.writeFinalizedChunkFiles(of: session, in: inner)
            let store = ReportingSaveFailingStore(inner: inner)
            let coordinator = self.makeCoordinator(store: store, logger: { _ in })
            switch failure {
            case "read":
                await store.failReads(error)
                await coordinator.sweepExpiredAudio()
                await self.assertSingleLine(
                    containing: "leaving the current timer as-is: errorCode=other.\(number)",
                    endsWith: "Retention sweep could not load sessions; leaving the current timer as-is: errorCode=other.\(number)"
                )
            case "save":
                await store.failSaving(session.id)
                await coordinator.sweepExpiredAudio()
                await self.assertSingleLine(
                    containing: "Retention sweep failed for \(session.id)",
                    endsWith: ": errorCode=\(NSCocoaErrorDomain).\(CocoaError.fileWriteUnknown.rawValue)"
                )
            default:
                await store.failAudioDeletion(error)
                await coordinator.sweepExpiredAudio()
                await self.assertSingleLine(
                    containing: "Failed to remove audio files for \(session.id)",
                    endsWith: " after save; sweep will heal it later: errorCode=other.\(number)"
                )
            }
            await coordinator.shutdownForTermination()
        }
    }

    func testFailedRecordAgainResolutionIsLoggedWithCodeOnly() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let inner = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeRecordedSession()
        try await inner.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: inner)
        let store = ReportingSaveFailingStore(inner: inner)
        let capture = ReportingCapture()
        capture.startResult = MeetingCaptureStartResult(tracks: [self.makeMicrophoneTrack(chunks: [])], firstPresentationTime: nil)
        let coordinator = self.makeCoordinator(store: store, capture: capture, logger: { _ in })
        await coordinator.ensureRestored()
        await store.failSaving(session.id)
        let message = "Record Again source resolution failed; previous audio remains recoverable: "
        let before = await MeetingDiagnosticsLog.lines(containing: message).last

        let recording = try await coordinator.recordAgain(from: session.id, configuration: self.makeConfiguration())

        XCTAssertNotEqual(recording.id, session.id)
        let lines = await MeetingDiagnosticsLog.lines(containing: message)
        XCTAssertNotEqual(lines.last, before, "A new line is logged")
        XCTAssertTrue(lines.last?.hasSuffix(message + "errorCode=\(NSCocoaErrorDomain).\(CocoaError.fileWriteUnknown.rawValue)") == true, "\(lines.suffix(1))")
        await coordinator.shutdownForTermination()
    }

    func testFailedCheckpointRemovalIsLoggedWithoutThePath() async throws {
        let dir = self.makeTempDirectory()
        let store = MeetingSessionStore(rootDirectory: dir)
        var session = self.makeRecordedSession()
        session.speakers = []
        session.transcriptSegments = []
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)
        let checkpoint = try await store.sessionDirectory(for: session.id).appendingPathComponent("checkpoint.json")
        try Data("{}".utf8).write(to: checkpoint)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: checkpoint.path)
        defer {
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: checkpoint.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let coordinator = self.makeCoordinator(store: store, logger: { _ in })
        await coordinator.ensureRestored()
        let message = "Failed to remove meeting checkpoint after completion: "
        let before = await MeetingDiagnosticsLog.lines(containing: message).last

        let result = try await coordinator.retryProcessing(sessionID: session.id)

        XCTAssertEqual(result.state, .completed)
        let lines = await MeetingDiagnosticsLog.lines(containing: message)
        XCTAssertNotEqual(lines.last, before, "A new line is logged")
        XCTAssertTrue(lines.last?.contains(message + "errorCode=\(NSCocoaErrorDomain).") == true, "\(lines.suffix(1))")
        XCTAssertFalse(lines.last?.contains("checkpoint.json") == true, "The path must stay out of the log")
    }

    private func makePrivateError(code: Int) -> NSError {
        NSError(domain: "PrivateDomain", code: code, userInfo: [NSLocalizedDescriptionKey: "Private /Users/someone/path"])
    }

    private func assertSingleLine(containing marker: String, endsWith suffix: String, file: StaticString = #filePath, line: UInt = #line) async {
        let lines = await MeetingDiagnosticsLog.lines(containing: marker)
        XCTAssertEqual(lines.count, 1, "\(lines)", file: file, line: line)
        XCTAssertTrue(lines.first?.hasSuffix(suffix) == true, "\(lines)", file: file, line: line)
    }

    private func makeCoordinator(
        store: any MeetingSessionStoring,
        capture: ReportingCapture? = nil,
        processing: (any MeetingProcessingControlling)? = nil,
        redactorProvider: @escaping @MainActor () throws -> (any TranscriptTextRedacting)? = { nil },
        logger: @escaping @MainActor (String) -> Void,
        reporter: @escaping @MainActor (MeetingFailureOperation, Error) -> Void = { _, _ in },
        activityReporter: @escaping @MainActor (MeetingActivityReport) -> Void = { _ in }
    ) -> MeetingSessionCoordinator {
        MeetingSessionCoordinator(
            store: store,
            capture: capture ?? ReportingCapture(),
            processing: processing ?? ReportingProcessing(),
            audioArbiter: ReportingArbiter(),
            settings: self.settings,
            redactorProvider: redactorProvider,
            validateRecordingModels: { throw NSError(domain: "MeetingProbe", code: 9) },
            registeredModelsExistOnDisk: { _ in false },
            processingLogger: logger,
            failureReporter: reporter,
            activityReporter: activityReporter
        )
    }

    private func drainCaptureEvents() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func makeTempDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingCoordinatorReportingTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeConfiguration() -> MeetingCaptureConfiguration {
        MeetingCaptureConfiguration(
            mode: .inRoom,
            title: "Test",
            microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")
        )
    }

    private func makeOnlineCallConfiguration() -> MeetingCaptureConfiguration {
        var configuration = self.makeConfiguration()
        configuration.mode = .onlineCall
        configuration.application = MeetingApplicationIdentity(bundleIdentifier: "us.zoom.xos", displayName: "Zoom")
        return configuration
    }

    private func makeMicrophoneTrack(chunks: [MeetingAudioChunk]) -> MeetingAudioTrack {
        MeetingAudioTrack(
            id: UUID(),
            kind: .microphone,
            sourceIdentifier: "mic-1",
            sourceDisplayName: "Mic",
            format: nil,
            timebase: MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil),
            health: .waiting,
            chunks: chunks
        )
    }

    private func makeSession(state: MeetingSessionState, endedAt: Date? = nil, audioTracks: [MeetingAudioTrack] = []) -> MeetingSession {
        let startedAt = Date(timeIntervalSinceNow: -3600)
        var session = MeetingSession(
            configuration: self.makeConfiguration(),
            startedAt: startedAt,
            timebase: MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
        )
        session.state = state
        session.endedAt = endedAt
        session.audioTracks = audioTracks
        session.updatedAt = startedAt
        return session
    }

    private func makeRecordedSession() -> MeetingSession {
        let chunk = MeetingAudioChunk(
            id: UUID(),
            sequence: 0,
            relativeFilePath: "tracks/microphone/chunk_0.caf",
            presentationStart: MeetingMediaTime(value: 0, timescale: 1000),
            presentationEnd: MeetingMediaTime(value: 1000, timescale: 1000),
            discontinuities: [],
            sha256: "abc123",
            byteCount: 128,
            finalizationState: .finalized
        )
        let track = self.makeMicrophoneTrack(chunks: [chunk])
        var session = self.makeSession(state: .interrupted, endedAt: Date(), audioTracks: [track])
        let speaker = MeetingSessionSpeaker(
            id: UUID(),
            displayName: "Speaker A",
            diarizationClusterID: nil,
            trackKind: .microphone,
            isLocalUser: false,
            identityCandidates: []
        )
        session.speakers = [speaker]
        session.transcriptSegments = [MeetingTranscriptSegment(
            id: UUID(),
            start: MeetingMediaTime(value: 0, timescale: 1000),
            end: MeetingMediaTime(value: 1000, timescale: 1000),
            sourceTrackID: track.id,
            speakerID: speaker.id,
            text: "Hello",
            revision: 1,
            status: .final,
            overlap: .none,
            completeness: .complete
        )]
        return session
    }

    private func writeFinalizedChunkFiles(of session: MeetingSession, in store: MeetingSessionStore) async throws {
        let directory = try await store.sessionDirectory(for: session.id)
        for track in session.audioTracks {
            for chunk in track.chunks where chunk.finalizationState == .finalized {
                let fileURL = chunk.fileURL(relativeTo: directory)
                try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(repeating: 7, count: Int(max(chunk.byteCount, 1))).write(to: fileURL)
            }
        }
    }
}

private enum DescribedProbeError: Error, CustomStringConvertible {
    case leak
    var description: String { "Private description" }
}

private final class ReportingCapture: MeetingCaptureControlling, @unchecked Sendable {
    var startResult = MeetingCaptureStartResult(tracks: [], firstPresentationTime: nil)
    var stopResult: MeetingCaptureStopResult?
    var stopError: Error?
    var preflightError: Error?
    var manualMuteError: Error?
    private(set) var namesEnabled: Bool?
    private(set) var preflightCount = 0
    private(set) var startCount = 0
    private(set) var manualMuteRequests: [Bool] = []
    private var eventHandler: (@Sendable (MeetingCaptureEvent) -> Void)?
    private var stopReached: (() -> Void)?
    private var heldStop: CheckedContinuation<Void, Never>?
    private var holdsStop = false

    func emit(_ event: MeetingCaptureEvent) { self.eventHandler?(event) }

    func holdStop(onReached: @escaping () -> Void) {
        self.holdsStop = true
        self.stopReached = onReached
    }

    func releaseStop() {
        self.holdsStop = false
        self.heldStop?.resume()
        self.heldStop = nil
    }

    func preflightPermissions() async throws {
        self.preflightCount += 1
        if let preflightError { throw preflightError }
    }

    func start(
        session: MeetingSession,
        configuration: MeetingCaptureConfiguration,
        sessionDirectory: URL,
        eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
        liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?
    ) async throws -> MeetingCaptureStartResult {
        self.startCount += 1
        self.namesEnabled = configuration.useCallSpeakerNames
        self.eventHandler = eventHandler
        return self.startResult
    }

    func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult {
        if self.holdsStop {
            await withCheckedContinuation { continuation in
                self.heldStop = continuation
                self.stopReached?()
            }
        }
        if let stopError { throw stopError }
        return self.stopResult ?? MeetingCaptureStopResult(tracks: [], stoppedAt: Date())
    }

    func setMicrophoneManuallyMuted(_ muted: Bool, sessionID: MeetingSessionID) async throws {
        self.manualMuteRequests.append(muted)
        if let manualMuteError { throw manualMuteError }
    }

    func shutdownForTermination() async {
        self.releaseStop()
    }
}

@MainActor
private final class ReportingProcessing: MeetingProcessingControlling {
    var speakers: [MeetingSessionSpeaker] = []
    var segments: [MeetingTranscriptSegment] = []

    func process(
        session: MeetingSession,
        sessionDirectory: URL,
        progress: @escaping @MainActor (MeetingProcessingStage) -> Void
    ) async throws -> MeetingProcessingResult {
        MeetingProcessingResult(
            speakers: self.speakers,
            segments: self.segments,
            attempt: MeetingProcessingAttempt(
                id: UUID(),
                startedAt: Date(),
                completedAt: Date(),
                stage: .completed,
                pipelineVersion: MeetingProcessingPipeline.pipelineVersion,
                asrProvider: nil,
                asrModel: nil,
                diarizationModel: nil,
                lastCompletedTrackID: nil,
                errorCode: nil
            )
        )
    }
}

@MainActor
private final class ReportingFailingProcessing: MeetingProcessingControlling {
    private let error: Error

    init(error: Error) { self.error = error }

    func process(
        session: MeetingSession,
        sessionDirectory: URL,
        progress: @escaping @MainActor (MeetingProcessingStage) -> Void
    ) async throws -> MeetingProcessingResult {
        progress(.identifyingSpeakers)
        progress(.transcribing)
        throw self.error
    }
}

private final class ReportingArbiter: MeetingAudioActivityArbitrating {
    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease { MeetingAudioActivityLease(id: UUID()) }
    func release(_ lease: MeetingAudioActivityLease) async {}
}

actor ReportingSaveFailingStore: MeetingSessionStoring {
    private let inner: MeetingSessionStore
    private let rejectsCompleted: Bool
    private let rejectsSpeakerLabels: Bool
    private let recoverable: [MeetingSession]?
    private var failsNextSave = false
    private var failsSavingID: MeetingSessionID?
    private var readError: Error?
    private var audioDeletionError: Error?

    init(inner: MeetingSessionStore, rejectsCompleted: Bool = false, rejectsSpeakerLabels: Bool = false, recoverable: [MeetingSession]? = nil) {
        self.inner = inner
        self.rejectsCompleted = rejectsCompleted
        self.rejectsSpeakerLabels = rejectsSpeakerLabels
        self.recoverable = recoverable
    }

    func failNextSave() { self.failsNextSave = true }
    func failSaving(_ id: MeetingSessionID) { self.failsSavingID = id }
    func failReads(_ error: Error) { self.readError = error }
    func failAudioDeletion(_ error: Error) { self.audioDeletionError = error }

    func create(_ session: MeetingSession) async throws { try await self.inner.create(session) }
    func save(_ session: MeetingSession) async throws {
        if self.failsNextSave || self.failsSavingID == session.id || (self.rejectsCompleted && session.state == .completed)
            || (self.rejectsSpeakerLabels && session.speakerLabelsEnabled == true) {
            self.failsNextSave = false
            throw CocoaError(.fileWriteUnknown)
        }
        try await self.inner.save(session)
    }
    func load(id: MeetingSessionID) async throws -> MeetingSession? { try await self.inner.load(id: id) }
    func loadAll() async throws -> [MeetingSession] {
        if let readError { throw readError }
        return try await self.inner.loadAll()
    }
    func loadRecoverable() async throws -> [MeetingSession] {
        if let readError { throw readError }
        if let recoverable { return recoverable }
        return try await self.inner.loadRecoverable()
    }
    func sessionDirectory(for id: MeetingSessionID) async throws -> URL { try await self.inner.sessionDirectory(for: id) }
    func existingSessionDirectory(for id: MeetingSessionID) async throws -> URL? { try await self.inner.existingSessionDirectory(for: id) }
    func delete(id: MeetingSessionID) async throws { try await self.inner.delete(id: id) }
    func deleteAudioFiles(for id: MeetingSessionID) async throws {
        if let audioDeletionError { throw audioDeletionError }
        try await self.inner.deleteAudioFiles(for: id)
    }
}
