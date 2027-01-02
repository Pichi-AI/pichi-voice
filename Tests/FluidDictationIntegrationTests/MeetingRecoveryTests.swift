// Existing end-to-end fixture suite is kept together to share its setup and helpers.
// swiftlint:disable file_length
import AppKit
import AVFoundation
import Combine
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import SwiftUI
import XCTest

@MainActor
// Existing recovery suite shares setup across crash and corruption scenarios.
// swiftlint:disable:next type_body_length
final class MeetingRecoveryTests: XCTestCase {
    func testMicrophoneButtonActionRoutesThroughCoordinatorAndAttemptControl() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let capture = StubCaptureController()
        capture.recordingTimePolicy = .hostMonotonicV1
        capture.usesMicrophoneControl = true
        let microphone = self.makeMicrophoneTrack(chunks: [])
        var application = self.makeMicrophoneTrack(chunks: [])
        application.kind = .applicationAudio
        capture.startResult = .init(tracks: [microphone, application], firstPresentationTime: nil)
        let coordinator = MeetingSessionCoordinator(store: MeetingSessionStore(rootDirectory: dir), capture: capture,
            processing: StubProcessingController(), audioArbiter: StubArbiter())
        var configuration = self.makeConfiguration()
        configuration.mode = .onlineCall
        // Exercise controls without starting the upstream English caption model.
        configuration.languageCode = "es"
        configuration.application = .init(bundleIdentifier: "us.zoom.xos", displayName: "Synthetic Zoom")
        let session = try await coordinator.startRecording(configuration: configuration)
        XCTAssertEqual(session.timebase.recordingTimePolicy, .hostMonotonicV1)
        let origin = Double(session.timebase.startedHostTime) * Double(session.timebase.machTimebaseNumerator)
            / Double(session.timebase.machTimebaseDenominator) / 1_000_000_000
        XCTAssertEqual(try XCTUnwrap(session.transcriptPresentationOrigin).seconds, origin, accuracy: 1e-9)
        await self.drainCaptureEvents()
        // Invoke the actual native surface's bound action, then verify the real coordinator
        // and attempt control composition. Physical native event routing is a separate check.
        let indicator = MeetingRecordingPillContent(coordinator: coordinator).microphoneIndicator
        let applied = self.expectation(description: "The capture owner published the button's manual pause")
        let publication = coordinator.$microphoneMuteState.filter { $0 == .manuallyMuted }.first().sink { _ in applied.fulfill() }
        defer { publication.cancel() }
        try XCTUnwrap(indicator.onToggle)()
        await fulfillment(of: [applied], timeout: 2)
        XCTAssertEqual(coordinator.microphoneMuteState, .manuallyMuted)
        capture.observeMeetingMute(.unmuted)
        await self.drainCaptureEvents()
        XCTAssertEqual(coordinator.microphoneMuteState, .manuallyMuted)
        capture.observeMeetingMute(.muted)
        await self.drainCaptureEvents()
        await coordinator.toggleMicrophoneRecording(expectedSessionID: session.id)
        await self.drainCaptureEvents()
        XCTAssertEqual(coordinator.microphoneMuteState, .muted, "Local enable cannot override the meeting mute")
        capture.observeMeetingMute(.unmuted)
        await self.drainCaptureEvents()
        XCTAssertEqual(coordinator.microphoneMuteState, .unmuted)
        await coordinator.toggleMicrophoneRecording(expectedSessionID: UUID())
        XCTAssertEqual(coordinator.microphoneMuteState, .unmuted, "A retired surface cannot toggle another attempt")
        XCTAssertEqual(capture.startCount, 1)
        XCTAssertTrue(coordinator.isRecording)
        await coordinator.shutdownForTermination()
        let nextCoordinator = MeetingSessionCoordinator(store: MeetingSessionStore(rootDirectory: dir), capture: capture,
            processing: StubProcessingController(), audioArbiter: StubArbiter())
        let next = try await nextCoordinator.startRecording(configuration: configuration)
        await self.drainCaptureEvents()
        XCTAssertEqual(nextCoordinator.microphoneMuteState, .unmuted)
        try XCTUnwrap(indicator.onToggle)()
        await self.drainCaptureEvents(); await self.drainCaptureEvents()
        XCTAssertEqual(nextCoordinator.microphoneMuteState, .unmuted)
        XCTAssertNotEqual(next.id, session.id)
        await nextCoordinator.shutdownForTermination()
    }

    func testProtectedIntervalCheckpointsRetireOnlyTheirSourceWavesAfterRouteGaps() async throws {
        let suite = "WaveformIntervals.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.fluidMeetEnabled = true
        settings.selectedSpeechModel = .parakeetTDTv2
        settings.meetingTranscriptionBackendID = .productionDefault
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let microphone = self.makeMicrophoneTrack(chunks: [])
        var application = self.makeMicrophoneTrack(chunks: [])
        application.kind = .applicationAudio
        let capture = StubCaptureController()
        capture.startResult = .init(tracks: [microphone, application], firstPresentationTime: nil)
        let processing = MemoryCheckpointProcessingController()
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: processing,
            audioArbiter: StubArbiter(), settings: settings)
        self.addTeardownBlock { @MainActor in await coordinator.shutdownForTermination() }
        var configuration = self.makeConfiguration()
        configuration.mode = .onlineCall
        configuration.application = .init(bundleIdentifier: "us.zoom.xos", displayName: "Synthetic Zoom")
        configuration.audioStorageMode = .memoryOnly
        configuration.languageCode = "en"
        configuration.speakerLabelsEnabled = false
        let session = try await coordinator.startRecording(configuration: configuration)
        capture.stopResult = .init(tracks: [microphone, application], stoppedAt: session.startedAt.addingTimeInterval(20))
        let clock = Double(session.timebase.startedHostTime) * Double(session.timebase.machTimebaseNumerator)
            / Double(session.timebase.machTimebaseDenominator) / 1_000_000_000
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                                channels: 1, interleaved: false))
        for track in [microphone, application] {
            for base in [0.0, 4.0, 10.0] {
                for frame in 0..<100 {
                    let start = base + Double(frame) * 0.02
                    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 320))
                    buffer.frameLength = 320
                    try XCTUnwrap(buffer.floatChannelData?[0]).update(
                        repeating: 0.018 + 0.011 * Float(sin(start * 6 * .pi)), count: 320)
                    capture.emitLive(kind: track.kind, sampleBuffer: try XCTUnwrap(meetingMicrophoneSynthesizeSampleBuffer(
                        from: buffer, presentationTime: CMTime(seconds: clock + start, preferredTimescale: 1_000_000_000))))
                }
            }
        }
        var batch = MeetingPCMTranscriptBatch(segments: [])
        batch.sourceTrack = microphone
        try await processing.checkpoint(batch)
        XCTAssertTrue(coordinator.pendingSpeech.tokens.contains { $0.source == .you })
        XCTAssertTrue(coordinator.pendingSpeech.tokens.contains { $0.source == .them })
        batch.protectedSourceIntervals = [0..<2, 4..<6]
        try await processing.checkpoint(batch)
        XCTAssertTrue(coordinator.pendingSpeech.tokens.filter { $0.source == .you }.allSatisfy { $0.start >= 10 - 0.000_001 })
        XCTAssertTrue(coordinator.pendingSpeech.tokens.contains { $0.source == .them && $0.start < 2 })
        batch.sourceTrack = application
        try await processing.checkpoint(batch)
        XCTAssertTrue(coordinator.pendingSpeech.tokens.allSatisfy { $0.start >= 10 - 0.000_001 })
        let loaded = try await store.load(id: session.id)
        let persisted = try XCTUnwrap(loaded)
        XCTAssertTrue(persisted.transcriptSegments.isEmpty, "Source processing metadata cannot invent transcript words")
        XCTAssertGreaterThan(coordinator.liveTranscript.revision, 0)
    }

    func testFloatingCaptionCornersStayTransparentAcrossAppearanceAndNativeResizing() async throws {
        let directory = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = SettingsStore.shared
        let originalTheme = settings.themePreference
        let originalThemeValue = settings.defaults.object(forKey: SettingsStore.Keys.themePreference)
        let originalAppearance = NSApplication.shared.appearance
        defer {
            settings.themePreference = originalTheme
            settings.defaults.set(originalThemeValue, forKey: SettingsStore.Keys.themePreference)
            NSApplication.shared.appearance = originalAppearance
        }
        let coordinator = MeetingSessionCoordinator(
            store: MeetingSessionStore(rootDirectory: directory), capture: StubCaptureController(),
            processing: StubProcessingController(), audioArbiter: StubArbiter()
        )
        for scheme in [ColorScheme.light, .dark] {
            settings.themePreference = scheme == .light ? .light : .dark
            let content = AnyView(AdaptiveAppTheme(accent: settings.accentColor) {
                MeetingFloatingCaptionsContent(coordinator: coordinator)
            })
            let panel = MeetingFloatingPanelFactory.make(
                size: NSSize(width: 400, height: 480), resizable: true, content: content
            )
            panel.isReleasedWhenClosed = false
            defer { panel.contentView = nil; panel.close() }
            XCTAssertTrue(panel.styleMask.contains(.resizable), "Keep the existing native resize boundary")
            XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
            XCTAssertFalse(panel.canBecomeKey)
            XCTAssertEqual(panel.sharingType, .none, "Caption privacy is unchanged")
            let host = try XCTUnwrap(panel.contentView as? MeetingFloatingHostingView)
            for size in [NSSize(width: 400, height: 480), NSSize(width: 560, height: 340), NSSize(width: 320, height: 240)] {
                panel.setContentSize(size)
                try await Task.sleep(for: .milliseconds(30))
                host.layoutSubtreeIfNeeded()
                host.displayIfNeeded()
                XCTAssertEqual(host.bounds.size, size, "The actual caption surface follows the resized window")
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                for (x, y) in [(0, 0), (bitmap.pixelsWide - 1, 0), (0, bitmap.pixelsHigh - 1),
                               (bitmap.pixelsWide - 1, bitmap.pixelsHigh - 1)] {
                    XCTAssertLessThan(try XCTUnwrap(bitmap.colorAt(x: x, y: y)).alphaComponent, 0.01,
                                      "Rounded outer corners must contain neither a backing fill nor a clipped shadow")
                }
                XCTAssertGreaterThan(try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2,
                    y: bitmap.pixelsHigh / 2)).alphaComponent, 0.8, "A blank capture cannot satisfy transparency")
                XCTAssertFalse(panel.isVisible)
                XCTAssertFalse(panel.isKeyWindow)
            }
            // Prove that the same native raster path detects an opaque rectangular backing.
            host.rootView = AnyView(content.background(Color.red))
            try await Task.sleep(for: .milliseconds(30))
            host.layoutSubtreeIfNeeded()
            let opaque = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: opaque)
            XCTAssertGreaterThan(try XCTUnwrap(opaque.colorAt(x: 0, y: 0)).alphaComponent, 0.95)
        }
    }

    func testComparisonProbeRefusesFrozenPrivatePoliciesBeforeCreatingFiles() throws {
        for (storage, redact) in [(MeetingAudioStorageMode.memoryOnly, false), (.retainedFiles, true)] {
            let root = self.makeTempDirectory().appendingPathComponent("never-created")
            defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
            var session = self.makeSession(state: .preparing)
            session.audioStorageMode = storage
            session.piiRedactionEnabled = redact
            XCTAssertThrowsError(try MeetingAudioComparisonProbe(session: session, directory: root))
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        }
    }

    func testDisabledPrewarmLeavesHistoryUnloadedAndAllowsImmediateEnable() async throws {
        let defaults = SettingsStore.shared.defaults
        let original = defaults.object(forKey: "FluidMeetEnabled")
        defer { defaults.set(original, forKey: "FluidMeetEnabled") }
        SettingsStore.shared.fluidMeetEnabled = false
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let saved = self.makeSession(state: .completed, audioTracks: [self.makeMicrophoneTrack(chunks: [])])
        try await store.create(saved)
        let snapshot = MeetingHistorySnapshot { try await store.loadHistory() }
        let capture = StubCaptureController()
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: capture, processing: StubProcessingController(), audioArbiter: StubArbiter()
        )
        let prewarm = FluidPagePrewarmState()
        prewarm.begin()
        let page = MeetingTranscriptionView(
            coordinator: coordinator,
            asrService: ASRService(),
            historySnapshot: snapshot,
            onOpenVoiceEngine: {},
            onOpenSettings: { _ in }
        )
        .appTheme(.adaptive(accent: FluidBrandColors.blue, colorScheme: .dark))
        .environment(\.fluidPagePrewarmState, prewarm)
        let host = NSHostingView(rootView: page)
        let frame = NSRect(x: 0, y: 0, width: 1100, height: 768)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let container = NSView(frame: frame)
        window.contentView = container
        host.frame = frame
        container.addSubview(host)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        host.removeFromSuperview()
        try await Task.sleep(for: .milliseconds(50))
        prewarm.end(presented: false)
        XCTAssertFalse(snapshot.hasLoaded)
        XCTAssertTrue(snapshot.sessions.isEmpty)

        // Keep presentation-only model downloads out of the test on reattachment.
        SettingsStore.shared.fluidMeetEnabled = true
        prewarm.begin()
        defer { prewarm.end(presented: false) }
        let loaded = self.expectation(description: "First enabled attachment reads saved meetings")
        let observation = snapshot.$hasLoaded.first(where: { $0 }).sink { _ in loaded.fulfill() }
        defer { observation.cancel() }
        container.addSubview(host)
        host.layoutSubtreeIfNeeded()
        await self.fulfillment(of: [loaded], timeout: 3)
        XCTAssertEqual(snapshot.sessions.map(\.id), [saved.id])
        XCTAssertEqual(capture.startCount, 0)
    }

    func testDisabledFluidMeetRejectsRecordingBeforeTouchingCaptureOrStorage() async throws {
        let settings = SettingsStore.shared
        let original = UserDefaults.standard.object(forKey: "FluidMeetEnabled")
        defer { UserDefaults.standard.set(original, forKey: "FluidMeetEnabled") }
        settings.fluidMeetEnabled = false
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let track = self.makeMicrophoneTrack(chunks: [])
        var saved = self.makeSession(state: .completed, audioTracks: [track])
        saved.transcriptSegments = [self.makeTranscriptSegment(sourceTrackID: track.id, speakerID: nil)]
        try await store.create(saved)
        let capture = StubCaptureController()
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: capture, processing: StubProcessingController(), audioArbiter: StubArbiter()
        )
        do {
            _ = try await coordinator.startRecording(configuration: self.makeConfiguration())
            XCTFail("Disabled FluidMeet must reject recording")
        } catch {
            guard case MeetingCoordinatorError.featureDisabled = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertEqual(capture.startCount, 0)
        XCTAssertEqual(capture.preflightCount, 0)
        XCTAssertFalse(coordinator.hasPendingStart)
        let sessions = try await store.loadAll()
        XCTAssertEqual(sessions.map(\.id), [saved.id])
        XCTAssertEqual(sessions.first?.transcriptSegments, saved.transcriptSegments)
    }

    func testDisablingFluidMeetDuringModelPreparationDoesNotStartCapture() async throws {
        let original = UserDefaults.standard.object(forKey: "FluidMeetEnabled")
        defer { UserDefaults.standard.set(original, forKey: "FluidMeetEnabled") }
        SettingsStore.shared.fluidMeetEnabled = true
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let capture = StubCaptureController()
        let coordinator = MeetingSessionCoordinator(
            store: MeetingSessionStore(rootDirectory: dir),
            capture: capture,
            processing: StubProcessingController(),
            audioArbiter: StubArbiter(),
            validateRecordingModels: { SettingsStore.shared.fluidMeetEnabled = false }
        )
        do {
            _ = try await coordinator.startRecording(configuration: self.makeConfiguration())
            XCTFail("A stale start must not revive FluidMeet")
        } catch {
            guard case MeetingCoordinatorError.featureDisabled = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertEqual(capture.preflightCount, 0)
        XCTAssertEqual(capture.startCount, 0)
        XCTAssertFalse(coordinator.hasPendingStart)
    }

    func testLateWriterLossCannotResumePausedCaptureDuringStop() async throws {
        for partialFailure in [false, true] {
            let directory = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = MeetingSessionStore(rootDirectory: directory)
            let capture = StubCaptureController()
            let microphone = self.makeMicrophoneTrack(chunks: [])
            capture.startResult = .init(tracks: [microphone], firstPresentationTime: nil)
            let defaults = try XCTUnwrap(UserDefaults(suiteName: directory.lastPathComponent))
            defer { defaults.removePersistentDomain(forName: directory.lastPathComponent) }
            let settings = SettingsStore(defaults: defaults, initializeDesktop: false)
            settings.fluidMeetEnabled = true
            settings.selectedSpeechModel = .whisperSmall
            settings.meetingAudioRetentionPolicy = .never
            var configuration = self.makeConfiguration()
            configuration.languageCode = "ru"
            configuration.transcriptionBackendID = MeetingBackendID.legacyCompatibility.rawValue
            let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: StubProcessingController(),
                                                        audioArbiter: StubArbiter(), settings: settings)
            let started = try await coordinator.startRecording(configuration: configuration)
            coordinator.setPaused(true)
            XCTAssertTrue(coordinator.isPaused)
            var finished = microphone
            finished.chunks = [self.makeFinalizedChunk()]
            finished.health.status = .stopped
            var withAudio = started
            withAudio.audioTracks = [finished]
            try await self.writeFinalizedChunkFiles(of: withAudio, in: store)
            let receipt = MeetingCaptureStopResult(tracks: [finished], stoppedAt: started.startedAt.addingTimeInterval(2))
            capture.stopResult = receipt
            if partialFailure {
                capture.stopError = MeetingCaptureError.captureStopFailed("Synthetic stop failure", partialResult: receipt)
            }
            capture.onStop = { @MainActor [weak capture, weak coordinator] in
                let capture = try XCTUnwrap(capture)
                let coordinator = try XCTUnwrap(coordinator)
                var health = microphone.health
                health.status = .degraded
                health.level = 0.5
                health.droppedSampleCount = 7
                capture.emit(.trackHealth(trackID: microphone.id, health: health))
                capture.emit(.interrupted(kind: .writerFailure, trackID: microphone.id, detail: "Synthetic writer failure"))
                await self.drainCaptureEvents()
                XCTAssertEqual(coordinator.trackHealth[.microphone], health)
                XCTAssertEqual(coordinator.activeSession?.state, .stopping)
                XCTAssertEqual(coordinator.state, .stopping(started.id))
                XCTAssertFalse(coordinator.isRecording)
                coordinator.setPaused(false)
                coordinator.setPaused(true)
                XCTAssertEqual(capture.pauseChanges, [true])
            }
            if partialFailure {
                await XCTAssertThrowsErrorAsync(try await coordinator.stopAndTranscribe())
            } else {
                let completed = try await coordinator.stopAndTranscribe()
                XCTAssertEqual(completed.transcriptIsComplete, false)
            }
            let saved = try await store.loadTranscript(id: started.id)
            XCTAssertEqual(saved?.state, partialFailure ? .interrupted : .completed)
            XCTAssertEqual(saved?.events.filter { $0.kind == .writerFailure }.count, 1)
            XCTAssertEqual(saved?.endedAt, try self.sessionManifestRoundTrip(receipt.stoppedAt))
            XCTAssertEqual(saved?.audioTracks.first?.chunks.map(\.id), finished.chunks.map(\.id))
            XCTAssertEqual(saved?.audioTracks.first?.health.droppedSampleCount, 7)
            XCTAssertEqual(saved?.audioTracks.first?.health.status, .stopped)
            await coordinator.shutdownForTermination()
        }
    }

    func testPauseAppliesOnlyWhileRecordingAndDoesNotCarryIntoTheNextMeeting() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let capture = StubCaptureController()
        capture.startResult = MeetingCaptureStartResult(
            tracks: [self.makeMicrophoneTrack(chunks: [])], firstPresentationTime: nil
        )
        let recordedTrack = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        let coordinator = MeetingSessionCoordinator(
            store: MeetingSessionStore(rootDirectory: dir),
            capture: capture,
            processing: StubProcessingController(),
            audioArbiter: StubArbiter()
        )
        coordinator.setPaused(true)
        XCTAssertFalse(coordinator.isPaused)

        _ = try await coordinator.startRecording(configuration: self.makeConfiguration())
        coordinator.setPaused(true)
        XCTAssertTrue(coordinator.isPaused)
        XCTAssertTrue(coordinator.isRecording)
        coordinator.setPaused(false)
        XCTAssertFalse(coordinator.isPaused)
        coordinator.setPaused(true)
        XCTAssertEqual(capture.pauseChanges, [true, false, true])

        capture.stopResult = MeetingCaptureStopResult(tracks: [recordedTrack], stoppedAt: Date())
        _ = try await coordinator.stopAndTranscribe()
        XCTAssertFalse(coordinator.isPaused)
        for _ in 0..<200 where !coordinator.isQuiescent {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        _ = try await coordinator.startRecording(configuration: self.makeConfiguration())
        XCTAssertFalse(coordinator.isPaused)
        capture.stopResult = MeetingCaptureStopResult(tracks: [recordedTrack], stoppedAt: Date())
        _ = try await coordinator.stopAndTranscribe()
    }

    func testCaptionsKeepTheirSizeAndThePillFollowsThemWhenClosedAndReopened() async throws {
        let dir = self.makeTempDirectory()
        let settings = SettingsStore.shared
        let pill = MeetingRecordingPillController.shared
        let captions = MeetingFloatingCaptionsController.shared
        let savedFrameKey = "NSWindow Frame MeetingFloatingCaptions"
        let original = (settings.fluidMeetEnabled, settings.meetingOverlayPreference, UserDefaults.standard.object(forKey: savedFrameKey))
        defer {
            pill.deactivate()
            settings.fluidMeetEnabled = original.0
            settings.meetingOverlayPreference = original.1
            UserDefaults.standard.set(original.2, forKey: savedFrameKey)
            try? FileManager.default.removeItem(at: dir)
        }
        pill.deactivate()
        settings.fluidMeetEnabled = true
        settings.meetingOverlayPreference = .pill
        let capture = StubCaptureController()
        capture.startResult = MeetingCaptureStartResult(
            tracks: [self.makeMicrophoneTrack(chunks: [])], firstPresentationTime: nil
        )
        let coordinator = MeetingSessionCoordinator(
            store: MeetingSessionStore(rootDirectory: dir),
            capture: capture,
            processing: StubProcessingController(),
            audioArbiter: StubArbiter()
        )
        func waitUntil(_ condition: () -> Bool) async throws {
            for _ in 0..<300 where !condition() {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertTrue(condition())
        }
        pill.activate(coordinator: coordinator)
        _ = try await coordinator.startRecording(configuration: self.makeConfiguration())
        try await waitUntil { pill.currentOverlayFrame != nil }
        let home = try XCTUnwrap(pill.currentOverlayFrame)

        pill.expand()
        try await waitUntil { captions.isSettled }
        let window = try XCTUnwrap(NSApp.windows.first { $0.isVisible && $0.frame == captions.visibleFrame })
        XCTAssertEqual(window.frame.midX, home.midX, accuracy: 1)
        let resized = NSRect(x: window.frame.midX - 260 - 100, y: window.frame.minY + 40, width: 520, height: 400)
        window.setFrame(resized, display: false)

        pill.collapse()
        try await waitUntil { pill.currentOverlayFrame != nil }
        XCTAssertNil(captions.visibleFrame)
        let moved = try XCTUnwrap(pill.currentOverlayFrame)
        XCTAssertEqual(moved.midX, home.midX - 100, accuracy: 1)
        XCTAssertEqual(moved.minY, home.minY + 40, accuracy: 1)

        // Reopening mid-close must win over the close.
        pill.expand()
        try await waitUntil { captions.isSettled }
        pill.collapse()
        pill.expand()
        try await waitUntil { captions.isSettled }
        XCTAssertEqual(captions.visibleFrame?.size, resized.size)
        XCTAssertNil(pill.currentOverlayFrame)
        await coordinator.shutdownForTermination()
    }

    private func makeSpeechActivityPreparationConfiguration() -> MeetingCaptureConfiguration {
        var configuration = self.makeConfiguration()
        configuration.speakerLabelsEnabled = false
        return configuration
    }

    func testSpeechActivityPreparationRunsBeforeEachPermissionPreflight() async throws {
        let settings = SettingsStore.shared
        let original = settings.fluidMeetEnabled
        defer { settings.fluidMeetEnabled = original }
        settings.fluidMeetEnabled = true
        let directory = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let capture = StubCaptureController()
        capture.preflightError = CocoaError(.fileReadUnknown)
        let arbiter = StubArbiter()
        var preparations = 0
        let coordinator = MeetingSessionCoordinator(
            store: MeetingSessionStore(rootDirectory: directory), capture: capture,
            processing: StubProcessingController(), audioArbiter: arbiter,
            speechActivityModel: { throw CocoaError(.fileNoSuchFile) },
            prepareSpeechActivity: {
                XCTAssertEqual(capture.preflightCount, preparations)
                XCTAssertEqual(arbiter.acquireCount, 0)
                preparations += 1
            })
        for _ in 0..<2 {
            do {
                _ = try await coordinator.startRecording(configuration: self.makeSpeechActivityPreparationConfiguration())
                XCTFail("The synthetic permission boundary must stop capture")
            } catch {
                XCTAssertEqual((error as? CocoaError)?.code, .fileReadUnknown)
            }
        }
        XCTAssertEqual(preparations, 2, "Activity preparation is not conditional on an ASR download or speaker setup")
        XCTAssertEqual(capture.preflightCount, 2)
        XCTAssertEqual(capture.startCount, 0)
        XCTAssertEqual(arbiter.acquireCount, 0)
        XCTAssertFalse(coordinator.hasPendingStart)
    }

    func testSpeechActivityPreparationFailureIsFailOpenButCancellationIsNot() async throws {
        let settings = SettingsStore.shared
        let original = settings.fluidMeetEnabled
        defer { settings.fluidMeetEnabled = original }
        settings.fluidMeetEnabled = true
        for cancelled in [false, true] {
            let directory = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let capture = StubCaptureController()
            capture.preflightError = CocoaError(.fileReadUnknown)
            let arbiter = StubArbiter()
            let coordinator = MeetingSessionCoordinator(
                store: MeetingSessionStore(rootDirectory: directory), capture: capture,
                processing: StubProcessingController(), audioArbiter: arbiter,
                speechActivityModel: { throw CocoaError(.fileNoSuchFile) },
                prepareSpeechActivity: {
                    if cancelled { throw CancellationError() }
                    throw CocoaError(.fileNoSuchFile)
                })
            do {
                _ = try await coordinator.startRecording(configuration: self.makeSpeechActivityPreparationConfiguration())
                XCTFail("A cancelled start or the synthetic permission boundary must stop capture")
            } catch {
                if cancelled { XCTAssertTrue(error is CancellationError) }
                else { XCTAssertEqual((error as? CocoaError)?.code, .fileReadUnknown) }
            }
            XCTAssertEqual(capture.preflightCount, cancelled ? 0 : 1,
                "Unavailable optional activity evidence cannot block ordinary capture")
            XCTAssertEqual(capture.startCount, 0)
            XCTAssertEqual(arbiter.acquireCount, 0)
            XCTAssertFalse(coordinator.hasPendingStart)
        }
    }

    func testCancellingSpeechActivityPreparationCannotAcquireAudioOrCapture() async throws {
        let settings = SettingsStore.shared
        let original = settings.fluidMeetEnabled
        defer { settings.fluidMeetEnabled = original }
        settings.fluidMeetEnabled = true
        let directory = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let capture = StubCaptureController()
        let arbiter = StubArbiter()
        let entered = expectation(description: "Activity resources are being prepared")
        let gate = PermissionPreflightGate()
        let coordinator = MeetingSessionCoordinator(
            store: MeetingSessionStore(rootDirectory: directory), capture: capture,
            processing: StubProcessingController(), audioArbiter: arbiter,
            speechActivityModel: { throw CocoaError(.fileNoSuchFile) },
            prepareSpeechActivity: { entered.fulfill(); await gate.wait() })
        let start = Task { try await coordinator.startRecording(configuration: self.makeSpeechActivityPreparationConfiguration()) }
        self.addTeardownBlock { await gate.open(); _ = await start.result }
        await fulfillment(of: [entered], timeout: 2)
        start.cancel()
        await gate.open()
        do { _ = try await start.value; XCTFail("Cancellation must survive optional resource preparation") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(capture.preflightCount, 0)
        XCTAssertEqual(capture.startCount, 0)
        XCTAssertEqual(arbiter.acquireCount, 0)
        XCTAssertFalse(coordinator.hasPendingStart)
    }

    func testSelectionChangeDuringSpeechActivityPreparationCancelsFrozenAdmission() async throws {
        let settings = SettingsStore.shared
        let originalEnabled = settings.fluidMeetEnabled
        let originalModel = settings.selectedSpeechModel
        defer { settings.fluidMeetEnabled = originalEnabled; settings.selectedSpeechModel = originalModel }
        settings.fluidMeetEnabled = true
        settings.selectedSpeechModel = .whisperTiny
        let directory = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let capture = StubCaptureController()
        let arbiter = StubArbiter()
        let coordinator = MeetingSessionCoordinator(
            store: MeetingSessionStore(rootDirectory: directory), capture: capture,
            processing: StubProcessingController(), audioArbiter: arbiter,
            speechActivityModel: { throw CocoaError(.fileNoSuchFile) },
            prepareSpeechActivity: { settings.selectedSpeechModel = .parakeetTDTv2 })
        do {
            _ = try await coordinator.startRecording(configuration: self.makeSpeechActivityPreparationConfiguration())
            XCTFail("Activity preparation cannot revive a stale recording selection")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(capture.preflightCount, 0)
        XCTAssertEqual(capture.startCount, 0)
        XCTAssertEqual(arbiter.acquireCount, 0)
        XCTAssertFalse(coordinator.hasPendingStart)
    }

    func testNoSpeechActivityProviderDoesNotPrepareItsResources() async throws {
        let settings = SettingsStore.shared
        let original = settings.fluidMeetEnabled
        defer { settings.fluidMeetEnabled = original }
        settings.fluidMeetEnabled = true
        let directory = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let capture = StubCaptureController()
        capture.preflightError = CocoaError(.fileReadUnknown)
        let coordinator = MeetingSessionCoordinator(
            store: MeetingSessionStore(rootDirectory: directory), capture: capture,
            processing: StubProcessingController(), audioArbiter: StubArbiter(),
            prepareSpeechActivity: { XCTFail("A composition without activity inference has nothing to prepare") })
        do {
            _ = try await coordinator.startRecording(configuration: self.makeSpeechActivityPreparationConfiguration())
            XCTFail("The synthetic permission boundary must stop capture")
        } catch { XCTAssertEqual((error as? CocoaError)?.code, .fileReadUnknown) }
        XCTAssertEqual(capture.preflightCount, 1)
        XCTAssertEqual(capture.startCount, 0)
        XCTAssertFalse(coordinator.hasPendingStart)
    }

    /// The meeting app disappearing (for example the host ends a Zoom call, or Zoom quits) is the
    /// normal end of a meeting. The preserved audio must be transcribed without a manual retry.
    func testSourceApplicationEndedTranscribesPreservedAudioWithoutManualRetry() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let microphone = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        let arbiter = StubArbiter()
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: capture, processing: StubProcessingController(), audioArbiter: arbiter
        )
        let session = try await coordinator.startRecording(configuration: self.makeConfiguration())
        try await Task.sleep(nanoseconds: 100_000_000) // Let startup retention maintenance finish.
        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        capture.emit(.sourceApplicationEnded(detail: "Zoom is no longer available to record."))
        for _ in 0..<400 {
            if coordinator.state == .completed(session.id) { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(coordinator.state, .completed(session.id), "Ended source must not wait for Retry")
        XCTAssertEqual(capture.stopCount, 1)
        let loaded = try await store.load(id: session.id)
        let saved = try XCTUnwrap(loaded)
        XCTAssertEqual(saved.state, .completed)
        XCTAssertEqual(
            saved.events.filter { $0.kind == .captureStoppedUnexpectedly }.map(\.detail),
            ["Zoom is no longer available to record."],
            "The persisted event history keeps today's schema"
        )
        XCTAssertTrue(saved.processingAttempts.allSatisfy { $0.completedAt != nil }, "No attempt may stay pending")
        XCTAssertEqual(saved.processingAttempts.last?.stage, .completed)
        XCTAssertEqual(arbiter.acquireCount, arbiter.releaseCount)
        await coordinator.shutdownForTermination()
    }

    /// The capture engine's give-up decision: only a meeting app that can no longer be found ends the
    /// meeting. Every other exhausted recovery stays an unexpected stop that waits for Retry.
    func testExhaustedRecoveryEndsMeetingOnlyWhenTheMeetingAppIsUnavailable() {
        let ended = MeetingCaptureEvent.rebuildExhausted(MeetingCaptureError.applicationUnavailable("Zoom"))
        guard case let .sourceApplicationEnded(detail) = ended else {
            return XCTFail("An unavailable meeting app must end the meeting, got \(ended)")
        }
        XCTAssertEqual(detail, "Zoom is no longer available to record.")
        let others: [Error] = [
            MeetingCaptureError.applicationAmbiguous("Zoom"),
            MeetingCaptureError.noCaptureDisplay,
            NSError(domain: "Fixture", code: -3808),
        ]
        for error in others {
            let stopped = MeetingCaptureEvent.rebuildExhausted(error)
            guard case let .interrupted(kind, trackID, detail) = stopped else {
                return XCTFail("\(error) must stay an unexpected stop, got \(stopped)")
            }
            XCTAssertEqual(kind, .captureStoppedUnexpectedly)
            XCTAssertNil(trackID)
            XCTAssertEqual(detail, error.localizedDescription)
        }
    }

    /// Without finalized audio there is nothing to transcribe, so the session stays an interrupted
    /// offer exactly as before.
    func testSourceApplicationEndedWithoutFinalizedAudioStaysInterrupted() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        capture.startResult = MeetingCaptureStartResult(
            tracks: [self.makeMicrophoneTrack(chunks: [])], firstPresentationTime: nil
        )
        let arbiter = StubArbiter()
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: capture, processing: StubProcessingController(), audioArbiter: arbiter
        )
        let session = try await coordinator.startRecording(configuration: self.makeConfiguration())
        capture.emit(.sourceApplicationEnded(detail: "Zoom is no longer available to record."))
        for _ in 0..<200 {
            if coordinator.isQuiescent, coordinator.state == .interrupted(session.id) { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(coordinator.state, .interrupted(session.id))
        let saved = try await store.load(id: session.id)
        XCTAssertEqual(saved?.state, .interrupted)
        XCTAssertEqual(arbiter.acquireCount, arbiter.releaseCount)
        await coordinator.shutdownForTermination()
    }

    func testEchoWarningRendersWithoutInvokingRecordingActions() throws {
        var session = self.makeSession(state: .recording)
        session.mode = .onlineCall
        session.events = [.init(id: UUID(), occurredAt: Date(), kind: .echoFilteringUnavailable, trackID: nil, detail: nil)]
        var actions = 0
        for (width, scheme): (CGFloat, ColorScheme) in [(640, .dark), (960, .light)] {
            let canvas = MeetingRecordingCanvas(
                session: session,
                trackHealth: [:],
                liveTranscript: .empty,
                isStopping: false,
                notes: self.makeUnsavedNotesModel(),
                onStop: { actions += 1 }
            )
            try self.renderMeetingUI(canvas, name: "echo-warning", width: width, height: 700, scheme: scheme)
        }
        XCTAssertEqual(actions, 0)
    }

    func testEchoWarningDoesNotRestartCaptureOrChangeItsSource() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let capture = StubCaptureController()
        let microphone = self.makeMicrophoneTrack(chunks: [])
        var application = self.makeMicrophoneTrack(chunks: [])
        application.kind = .applicationAudio
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone, application], firstPresentationTime: nil)
        let coordinator = MeetingSessionCoordinator(
            store: MeetingSessionStore(rootDirectory: dir),
            capture: capture,
            processing: StubProcessingController(),
            audioArbiter: StubArbiter()
        )
        var configuration = self.makeConfiguration()
        configuration.mode = .onlineCall
        configuration.application = MeetingApplicationIdentity(bundleIdentifier: "com.apple.Safari", displayName: "Safari")
        let started = try await coordinator.startRecording(configuration: configuration)
        let originalSource = coordinator.activeSession?.selectedMicrophone
        for _ in 0..<3 {
            capture.emit(.microphoneEchoProtectionChanged(.unfiltered))
        }
        await self.drainCaptureEvents()
        XCTAssertEqual(coordinator.state, .recording(started.id))
        XCTAssertEqual(capture.startCount, 1)
        XCTAssertEqual(coordinator.activeSession?.selectedMicrophone, originalSource)
        XCTAssertEqual(coordinator.activeSession?.events.filter { $0.kind == .echoFilteringUnavailable }.count, 1)
        XCTAssertNotNil(coordinator.activeSession?.microphoneEchoWarning)
        capture.emit(.microphoneEchoProtectionChanged(.softwareEchoCancelled))
        await self.drainCaptureEvents()
        XCTAssertNil(coordinator.activeSession?.microphoneEchoWarning)
        XCTAssertEqual(coordinator.state, .recording(started.id))
        XCTAssertEqual(capture.startCount, 1)
        await coordinator.shutdownForTermination()
    }

    private var englishBackendFixture: EnglishBackendFixture?

    override func setUp() {
        super.setUp()
        // Recovery fixtures use English and mocked capture/ASR. A fresh installation's
        // Russian-only model must not reject them before their injected controllers run.
        self.englishBackendFixture = EnglishBackendFixture(defaults: .standard)
    }

    override func tearDown() {
        self.englishBackendFixture?.restore()
        self.englishBackendFixture = nil
        super.tearDown()
    }

    private struct EnglishBackendFixture {
        private let defaults: UserDefaults
        private let originalValues: [Any?]
        private static let keys = ["SelectedSpeechModel", "MeetingTranscriptionBackendID"]

        init(defaults: UserDefaults) {
            self.defaults = defaults
            self.originalValues = Self.keys.map { defaults.object(forKey: $0) }
            defaults.set(SettingsStore.SpeechModel.parakeetTDTv2.rawValue, forKey: Self.keys[0])
            defaults.set(MeetingBackendID.productionDefault.rawValue, forKey: Self.keys[1])
        }

        func restore() {
            for (key, value) in zip(Self.keys, self.originalValues) {
                if let value { self.defaults.set(value, forKey: key) }
                else { self.defaults.removeObject(forKey: key) }
            }
        }
    }

    func testEnglishBackendFixtureRestoresAbsentAndGigaAMSelections() throws {
        let suite = "MeetingRecoveryFixtureTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let originals: [(String?, String?)] = [
            (nil, nil),
            (SettingsStore.SpeechModel.gigaam.rawValue, MeetingBackendID.gigaam.rawValue),
            ("future-model", "future-backend"),
        ]
        for (model, backend) in originals {
            defaults.set(model, forKey: "SelectedSpeechModel")
            defaults.set(backend, forKey: "MeetingTranscriptionBackendID")
            let fixture = EnglishBackendFixture(defaults: defaults)
            XCTAssertEqual(defaults.string(forKey: "SelectedSpeechModel"), SettingsStore.SpeechModel.parakeetTDTv2.rawValue)
            XCTAssertEqual(defaults.string(forKey: "MeetingTranscriptionBackendID"), MeetingBackendID.productionDefault.rawValue)
            fixture.restore()
            XCTAssertEqual(defaults.string(forKey: "SelectedSpeechModel"), model, "Restore the stored choice and absence exactly")
            XCTAssertEqual(defaults.string(forKey: "MeetingTranscriptionBackendID"), backend)
        }
    }

    func testEnglishRecoveryFixtureReachesMockCaptureWithCompatibleModel() async throws {
        XCTAssertEqual(UserDefaults.standard.string(forKey: "SelectedSpeechModel"), SettingsStore.SpeechModel.parakeetTDTv2.rawValue)
        XCTAssertEqual(SettingsStore.shared.meetingTranscriptionBackendID, .productionDefault)
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        capture.startResult = MeetingCaptureStartResult(tracks: [self.makeMicrophoneTrack(chunks: [])], firstPresentationTime: nil)
        let arbiter = StubArbiter()
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: capture, processing: StubProcessingController(), audioArbiter: arbiter
        )
        self.addTeardownBlock { @MainActor in await coordinator.shutdownForTermination() }
        let session = try await coordinator.startRecording(configuration: self.makeConfiguration())
        XCTAssertEqual(session.languageCode, "en")
        XCTAssertEqual(session.recordingBackendID, MeetingBackendID.parakeetV2.rawValue)
        XCTAssertEqual(session.state, .recording)
        XCTAssertEqual(capture.startCount, 1)
        XCTAssertEqual(arbiter.acquireCount, 1)
        await coordinator.shutdownForTermination()
        XCTAssertEqual(arbiter.releaseCount, 1)
    }

    func testStrictBackendInputRefusedBeforeDownloadPermissionLeaseOrPersistence() async throws {
        let settings = SettingsStore.shared
        let originalModel = settings.selectedSpeechModel
        let originalBackend = settings.meetingTranscriptionBackendID
        defer { settings.selectedSpeechModel = originalModel; settings.meetingTranscriptionBackendID = originalBackend }
        settings.selectedSpeechModel = .whisperTiny
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let arbiter = StubArbiter()
        var modelChecks = 0
        var dependencyPreparations = 0
        let processing = MeetingProcessingPipeline(asrServiceProvider: { XCTFail("Refused strict input cannot reach ASR"); return ASRService() },
            managesModelResidency: false, meetingRuntimeFactory: { _ in XCTFail("Refused strict input cannot build runtime"); throw CancellationError() },
            prepareDiarizationDependencies: { _ in XCTFail("Refused strict input cannot prepare pipeline dependencies") })
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: processing, audioArbiter: arbiter,
            validateRecordingModels: { modelChecks += 1 }, prepareRecordingDependencies: { _ in dependencyPreparations += 1 })
        var configuration = self.makeConfiguration()
        configuration.audioStorageMode = .memoryOnly
        configuration.mode = .inRoom
        configuration.languageCode = "en"
        for backendID in [MeetingBackendID.legacyCompatibility, .init(rawValue: "synthetic-unknown")] {
            settings.meetingTranscriptionBackendID = .productionDefault
            configuration.transcriptionBackendID = backendID.rawValue
            do { _ = try await coordinator.startRecording(configuration: configuration); XCTFail("Unsupported strict selection must fail before admission") }
            catch {
                let expected: MeetingBackendError = backendID == .legacyCompatibility
                    ? .unsupportedInput(backend: backendID, input: .boundedMicrophonePCM) : .unknownBackend(backendID)
                XCTAssertEqual(error as? MeetingBackendError, expected)
            }
        }
        XCTAssertEqual(modelChecks, 0)
        XCTAssertEqual(dependencyPreparations, 0)
        XCTAssertEqual(capture.preflightCount, 0)
        XCTAssertEqual(capture.startCount, 0)
        XCTAssertEqual(arbiter.acquireCount, 0)
        let sessions = try await store.loadAll()
        XCTAssertTrue(sessions.isEmpty)
        XCTAssertTrue(coordinator.isQuiescent)
    }

    func testUnsupportedStreamingModeIsRefusedBeforePreparationForEitherStoragePolicy() async throws {
        let suite = "UnsupportedStreamingCapture.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        // An explicit legacy backend remains after-recording-only. Selecting Parakeet v2
        // normally uses its new live registration instead of this saved compatibility route.
        settings.selectedSpeechModel = .parakeetTDTv2
        settings.meetingTranscriptionBackendID = .parakeetNemotron
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let arbiter = StubArbiter()
        var preparations = 0
        let pipeline = MeetingProcessingPipeline(asrServiceProvider: {
            XCTFail("Unsupported streaming must not reach ASR"); return ASRService()
        }, managesModelResidency: false, settings: settings)
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: pipeline,
            audioArbiter: arbiter, settings: settings, validateRecordingModels: { preparations += 1 },
            prepareRecordingDependencies: { _ in XCTFail("Unsupported streaming cannot prepare speaker models") })
        for storage in [MeetingAudioStorageMode.memoryOnly, .retainedFiles] {
            var configuration = self.makeConfiguration()
            configuration.mode = .inRoom
            configuration.languageCode = "en"
            configuration.audioStorageMode = storage
            configuration.speakerLabelsEnabled = true
            configuration.speakerProcessingMode = .streaming
            configuration.transcriptionBackendID = MeetingBackendID.parakeetNemotron.rawValue
            do {
                _ = try await coordinator.startRecording(configuration: configuration)
                XCTFail("A saved recording must not silently downgrade unsupported streaming")
            } catch {
                XCTAssertEqual(error as? MeetingBackendError,
                    .unsupportedSpeakerProcessingMode(backend: .parakeetNemotron, mode: .streaming))
            }
        }
        XCTAssertEqual(preparations, 0)
        XCTAssertEqual(capture.preflightCount, 0)
        XCTAssertEqual(capture.startCount, 0)
        XCTAssertEqual(arbiter.acquireCount, 0)
        let sessions = try await store.loadAll()
        XCTAssertTrue(sessions.isEmpty)
        XCTAssertTrue(coordinator.isQuiescent)
    }

    func testExplicitRetainedBackendRefusedBeforePreparationOrPermission() async throws {
        let suite = "ExplicitRetainedBackend.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.selectedSpeechModel = .gigaam
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let arbiter = StubArbiter()
        var preparations = 0
        let pipeline = MeetingProcessingPipeline(asrServiceProvider: { XCTFail("Refused request cannot load ASR"); return ASRService() },
            managesModelResidency: false, settings: settings)
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: pipeline,
            audioArbiter: arbiter, settings: settings, validateRecordingModels: { preparations += 1 },
            prepareRecordingDependencies: { _ in XCTFail("Refused request cannot prepare speaker models") })
        let unknown = MeetingBackendID(rawValue: "explicit-unknown")
        for (backend, language, expected) in [
            (unknown, "en", MeetingBackendError.unknownBackend(unknown)),
            (.legacyCompatibility, "ru", .unsupportedLanguage(backend: .legacyCompatibility, languageCode: "ru")),
        ] {
            var configuration = self.makeConfiguration()
            configuration.mode = .inRoom
            configuration.languageCode = language
            configuration.transcriptionBackendID = backend.rawValue
            do { _ = try await coordinator.startRecording(configuration: configuration); XCTFail("Explicit invalid request must be rejected") }
            catch { XCTAssertEqual(error as? MeetingBackendError, expected) }
        }
        XCTAssertEqual(preparations, 0)
        XCTAssertEqual(capture.preflightCount, 0)
        XCTAssertEqual(capture.startCount, 0)
        XCTAssertEqual(arbiter.acquireCount, 0)
        let sessions = try await store.loadAll()
        XCTAssertTrue(sessions.isEmpty)
        XCTAssertTrue(coordinator.isQuiescent)
    }

    func testUnavailableExplicitTinyArtifactRejectsBeforeAnyPreparationOrCapture() async throws {
        for language in ["en", "auto"] {
            let suite = "UnavailableExplicitTiny.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = SettingsStore(defaults: defaults)
            settings.selectedSpeechModel = .gigaam
            let ambient = MeetingBackendID(rawValue: "ambient-future-backend")
            settings.meetingTranscriptionBackendID = ambient
            let dir = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MeetingSessionStore(rootDirectory: dir)
            let capture = StubCaptureController()
            let arbiter = StubArbiter()
            var preparations = 0
            var dependencies = 0
            let pipeline = MeetingProcessingPipeline(asrServiceProvider: { XCTFail("Unavailable artifact cannot reach ASR residency"); return ASRService() },
                managesModelResidency: false, settings: settings,
                meetingRuntimeFactory: { _ in XCTFail("Unavailable artifact cannot construct a runtime"); throw CancellationError() })
            let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: pipeline,
                audioArbiter: arbiter, settings: settings, validateRecordingModels: { preparations += 1 },
                prepareRecordingDependencies: { _ in dependencies += 1 },
                validateFrozenRecordingConfiguration: { _ in
                    // Keep a controlled unavailable-resource outcome even if the developer
                    // cache is populated. The existing validation boundary fails closed too.
                    throw MeetingProcessingError.modelUnavailable
                })
            var configuration = self.makeConfiguration()
            configuration.mode = .inRoom
            configuration.languageCode = language
            configuration.audioStorageMode = .memoryOnly
            configuration.transcriptionBackendID = MeetingBackendID.whisperTiny.rawValue
            // The requested Tiny language/input contract is valid even while GigaAM is selected.
            XCTAssertNoThrow(try pipeline.validateRecordingInput(configuration: configuration, backendID: .whisperTiny))
            do { _ = try await coordinator.startRecording(configuration: configuration); XCTFail("Unavailable explicit artifact must be rejected") }
            catch {
                if case .modelUnavailable? = error as? MeetingProcessingError { }
                else { XCTFail("Expected modelUnavailable, got \(error)") }
            }
            XCTAssertEqual(preparations, 0)
            XCTAssertEqual(dependencies, 0)
            XCTAssertEqual(capture.preflightCount, 0)
            XCTAssertEqual(capture.startCount, 0)
            XCTAssertEqual(arbiter.acquireCount, 0)
            XCTAssertEqual(arbiter.releaseCount, 0)
            XCTAssertEqual(settings.selectedSpeechModel, .gigaam)
            XCTAssertEqual(settings.meetingTranscriptionBackendID, ambient)
            let sessions = try await store.loadAll()
            XCTAssertTrue(sessions.isEmpty)
            XCTAssertTrue(pipeline.memoryAttempts.isEmpty)
            XCTAssertTrue(coordinator.isQuiescent)
        }
    }

    func testExplicitArtifactValidationRequiresNonemptyFrozenIdentity() throws {
        for language in ["en", "auto"] {
            for fingerprint in [nil, "", " \n"] as [String?] {
                let configuration = MeetingFinalProcessingConfiguration(asrModel: PichiMeetingProviderFactory.whisperTinyModelID,
                    asrArtifactFingerprint: fingerprint, languageCode: language, speakerLabelsEnabled: false)
                XCTAssertNoThrow(try PichiMeetingProviderFactory.validateRecordingConfiguration(configuration, isAppleSilicon: true))
                XCTAssertThrowsError(try PichiMeetingProviderFactory.validateRecordingConfiguration(configuration,
                    isAppleSilicon: true, requiresInstalledArtifact: true)) {
                    if case .modelUnavailable? = $0 as? MeetingProcessingError { }
                    else { XCTFail("Expected modelUnavailable, got \($0)") }
                }
            }
            let pinned = MeetingFinalProcessingConfiguration(asrModel: PichiMeetingProviderFactory.whisperTinyModelID,
                asrArtifactFingerprint: "approved-synthetic-tiny-identity", languageCode: language, speakerLabelsEnabled: false)
            XCTAssertNoThrow(try PichiMeetingProviderFactory.validateRecordingConfiguration(pinned,
                isAppleSilicon: true, requiresInstalledArtifact: true))
        }
    }

    func testExplicitBackendRequestRoundTripsWithoutChangingLegacyDefault() throws {
        var configuration = self.makeConfiguration()
        let legacy = try JSONDecoder().decode(MeetingCaptureConfiguration.self,
            from: JSONEncoder().encode(configuration))
        XCTAssertNil(legacy.transcriptionBackendID)
        configuration.transcriptionBackendID = "explicit-request"
        let pinned = try JSONDecoder().decode(MeetingCaptureConfiguration.self,
            from: JSONEncoder().encode(configuration))
        XCTAssertEqual(pinned.transcriptionBackendID, "explicit-request")
    }

    func testBackendChangeDuringPromptCancelsFrozenAdmission() async throws {
        let settings = SettingsStore.shared
        let originalModel = settings.selectedSpeechModel
        let originalBackend = settings.meetingTranscriptionBackendID
        defer { settings.selectedSpeechModel = originalModel; settings.meetingTranscriptionBackendID = originalBackend }
        settings.selectedSpeechModel = .whisperTiny
        settings.meetingTranscriptionBackendID = .productionDefault
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        capture.onPreflight = { await MainActor.run { settings.meetingTranscriptionBackendID = .legacyCompatibility } }
        let arbiter = StubArbiter()
        var modelChecks = 0
        let processing = MeetingProcessingPipeline(asrServiceProvider: { XCTFail("Changed unsupported input cannot reach ASR"); return ASRService() },
            managesModelResidency: false, meetingRuntimeFactory: { _ in XCTFail("Changed unsupported input cannot create a runtime"); throw CancellationError() })
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: processing, audioArbiter: arbiter,
            validateRecordingModels: { modelChecks += 1 }, prepareRecordingDependencies: { _ in XCTFail("Disabled speaker labels cannot prepare dependencies") })
        var configuration = self.makeConfiguration()
        configuration.audioStorageMode = .memoryOnly
        configuration.mode = .inRoom
        configuration.languageCode = "en"
        configuration.speakerLabelsEnabled = false
        do { _ = try await coordinator.startRecording(configuration: configuration); XCTFail("Changed backend must be revalidated") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(modelChecks, 1)
        XCTAssertEqual(capture.preflightCount, 1)
        XCTAssertEqual(capture.startCount, 0)
        XCTAssertEqual(arbiter.acquireCount, 0)
        XCTAssertEqual(arbiter.releaseCount, 0)
        let sessions = try await store.loadAll()
        XCTAssertTrue(sessions.isEmpty)
        XCTAssertTrue(coordinator.isQuiescent)
    }

    func testOwnedBackendAndFrozenModelIgnoreAnotherSettingsOwnersExplicitSelection() async throws {
        let shared = SettingsStore.shared
        let previousModel = shared.selectedSpeechModel
        let previousBackend = shared.meetingTranscriptionBackendID
        defer { shared.selectedSpeechModel = previousModel; shared.meetingTranscriptionBackendID = previousBackend }
        shared.selectedSpeechModel = .whisperTiny
        shared.meetingTranscriptionBackendID = .whisperTiny
        let suite = "OwnedMeetingBackend.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.selectedSpeechModel = .gigaam
        settings.meetingTranscriptionBackendID = .legacyCompatibility
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let track = self.makeMicrophoneTrack(chunks: [])
        capture.startResult = .init(tracks: [track], firstPresentationTime: nil)
        let processing = MemoryCheckpointProcessingController()
        var frozen: MeetingFinalProcessingConfiguration?
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: processing,
            audioArbiter: StubArbiter(), settings: settings,
            validateFrozenRecordingConfiguration: { frozen = $0 })
        var configuration = self.makeConfiguration()
        configuration.mode = .inRoom
        configuration.languageCode = "ru"
        configuration.audioStorageMode = .memoryOnly
        configuration.speakerLabelsEnabled = false
        let session = try await coordinator.startRecording(configuration: configuration)
        capture.stopResult = .init(tracks: [track], stoppedAt: Date())
        let prepared = try XCTUnwrap(processing.preparedSession)
        let frozenConfiguration = try XCTUnwrap(frozen)
        XCTAssertEqual(processing.validatedBackendIDs, [.gigaam, .gigaam])
        XCTAssertEqual(session.recordingBackendID, MeetingBackendID.gigaam.rawValue)
        XCTAssertEqual(prepared.recordingBackendID, session.recordingBackendID)
        XCTAssertEqual(frozenConfiguration.asrModel, PichiMeetingProviderFactory.gigaamModelID)
        XCTAssertEqual(session.recordingASRArtifactFingerprint, frozenConfiguration.asrArtifactFingerprint)
        XCTAssertEqual(prepared.recordingASRArtifactFingerprint, session.recordingASRArtifactFingerprint)
        let completed = try await coordinator.stopAndTranscribe()
        XCTAssertEqual(completed.recordingBackendID, session.recordingBackendID)
        let persisted = try await store.load(id: session.id)
        XCTAssertEqual(persisted?.recordingBackendID, session.recordingBackendID)
        XCTAssertEqual(shared.meetingTranscriptionBackendID, .whisperTiny)
        XCTAssertEqual(settings.meetingTranscriptionBackendID, .legacyCompatibility)
    }

    func testOrdinaryCaptureRemainsUsableAfterUnavailableExplicitArtifact() async throws {
        let suite = "ExplicitCapturedBackend.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.selectedSpeechModel = .whisperTiny
        let ambient = MeetingBackendID(rawValue: "ambient-future-backend")
        settings.meetingTranscriptionBackendID = ambient
        let dir = self.makeTempDirectory()
        let loadEntered = (1...4).map { self.expectation(description: "Retention loadAll \($0) entered") }
        let store = GatedLoadAllStore(inner: MeetingSessionStore(rootDirectory: dir)) { index in
            guard loadEntered.indices.contains(index - 1) else { return XCTFail("Unexpected retention loadAll \(index)") }
            loadEntered[index - 1].fulfill()
        }
        let capture = StubCaptureController()
        let track = self.makeMicrophoneTrack(chunks: [])
        capture.startResult = .init(tracks: [track], firstPresentationTime: nil)
        let processing = MemoryCheckpointProcessingController()
        let arbiter = StubArbiter()
        var preparations = 0
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: processing,
            audioArbiter: arbiter, settings: settings, validateRecordingModels: { preparations += 1 }, validateFrozenRecordingConfiguration: { configuration in
                if configuration.asrModel == PichiMeetingProviderFactory.gigaamModelID { throw MeetingProcessingError.modelUnavailable }
            })
        self.addTeardownBlock { @MainActor in
            await store.openAllGates()
            await coordinator.shutdownForTermination()
            try? FileManager.default.removeItem(at: dir)
        }
        // A future change that incorrectly joins held maintenance inside Stop must fail
        // a bounded expectation, then release its controlled store wait before cleanup.
        func stopWithDeadline() async throws -> MeetingSession {
            let returned = self.expectation(description: "Stop returns with joined audio handback")
            var outcome: Result<MeetingSession, Error>?
            let stop = Task { @MainActor in
                do { outcome = .success(try await coordinator.stopAndTranscribe()) }
                catch { outcome = .failure(error) }
                returned.fulfill()
            }
            await self.fulfillment(of: [returned], timeout: 2)
            guard let outcome else {
                await store.openAllGates()
                stop.cancel()
                await stop.value
                throw GateTimeoutError()
            }
            await stop.value
            return try outcome.get()
        }
        var configuration = self.makeConfiguration()
        configuration.mode = .inRoom
        configuration.languageCode = "ru"
        configuration.audioStorageMode = .memoryOnly
        configuration.speakerLabelsEnabled = false
        configuration.transcriptionBackendID = MeetingBackendID.gigaam.rawValue
        do { _ = try await coordinator.startRecording(configuration: configuration); XCTFail("Expected unavailable explicit artifact") }
        catch {
                if case .modelUnavailable? = error as? MeetingProcessingError { }
                else { XCTFail("Expected modelUnavailable, got \(error)") }
            }
        XCTAssertTrue(processing.validatedBackendIDs.allSatisfy { $0 == .gigaam })
        XCTAssertEqual(settings.selectedSpeechModel, .whisperTiny)
        XCTAssertEqual(settings.meetingTranscriptionBackendID, ambient)
        XCTAssertTrue(coordinator.isQuiescent)
        XCTAssertEqual(preparations, 0)
        // A subsequent ordinary request still uses the selected model and its normal owner.
        configuration.transcriptionBackendID = nil
        configuration.languageCode = "auto"
        for attempt in 1...2 {
            let normal = try await coordinator.startRecording(configuration: configuration)
            XCTAssertEqual(normal.recordingBackendID, MeetingBackendID.whisperTiny.rawValue)
            XCTAssertEqual(capture.startCount, attempt)
            XCTAssertEqual(preparations, attempt)
            let startSweep = (attempt - 1) * 2 + 1
            let stopSweep = startSweep + 1
            // Successful Start also schedules retention. Hold it explicitly so the Stop
            // sweep cannot hide behind a transient quiescent gap between queued tasks.
            await self.fulfillment(of: [loadEntered[startSweep - 1]], timeout: 2)
            capture.stopResult = .init(tracks: [track], stoppedAt: Date())
            let completed = try await stopWithDeadline()
            XCTAssertEqual(completed.state, .completed)
            XCTAssertEqual(coordinator.state, .completed(normal.id))
            XCTAssertEqual(capture.stopCount, attempt)
            XCTAssertEqual(arbiter.acquireCount, attempt)
            XCTAssertEqual(arbiter.releaseCount, attempt, "Stop joins each audio handback exactly once")
            XCTAssertFalse(coordinator.isRecording)
            XCTAssertFalse(coordinator.isProcessing)
            // Retention decodes manifests before its mutation gate, so a held read never holds Start.
            XCTAssertTrue(coordinator.isQuiescent, "A held retention read must leave the mutation gate open")
            await store.openGate(startSweep)
            await self.fulfillment(of: [loadEntered[stopSweep - 1]], timeout: 2)
            XCTAssertTrue(coordinator.isQuiescent, "Post-processing retention reads stay outside the mutation gate")
            await store.openGate(stopSweep)
            XCTAssertTrue(coordinator.isQuiescent)
            XCTAssertEqual(arbiter.releaseCount, attempt)
        }
        XCTAssertEqual(settings.selectedSpeechModel, .whisperTiny)
        XCTAssertEqual(settings.meetingTranscriptionBackendID, ambient)
    }

    func testOwnedBackendChangeDuringPromptCancelsThatOwnersAdmission() async throws {
        let shared = SettingsStore.shared
        let previousBackend = shared.meetingTranscriptionBackendID
        defer { shared.meetingTranscriptionBackendID = previousBackend }
        shared.meetingTranscriptionBackendID = .whisperTiny
        let suite = "OwnedMeetingBackendPrompt.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.selectedSpeechModel = .whisperTiny
        settings.meetingTranscriptionBackendID = .productionDefault
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        capture.onPreflight = { await MainActor.run { settings.meetingTranscriptionBackendID = .legacyCompatibility } }
        let arbiter = StubArbiter()
        let pipeline = MeetingProcessingPipeline(asrServiceProvider: { XCTFail("Refused input cannot prepare models"); return ASRService() },
            managesModelResidency: false, settings: settings)
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: pipeline,
            audioArbiter: arbiter, settings: settings)
        var configuration = self.makeConfiguration()
        configuration.mode = .inRoom
        configuration.languageCode = "en"
        configuration.audioStorageMode = .memoryOnly
        configuration.speakerLabelsEnabled = false
        do { _ = try await coordinator.startRecording(configuration: configuration); XCTFail("Owned backend change must be revalidated") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(capture.preflightCount, 1)
        XCTAssertEqual(capture.startCount, 0)
        XCTAssertEqual(arbiter.acquireCount, 0)
        XCTAssertEqual(arbiter.releaseCount, 0)
        let sessions = try await store.loadAll()
        XCTAssertTrue(sessions.isEmpty)
        XCTAssertEqual(shared.meetingTranscriptionBackendID, .whisperTiny)
    }

    func testMemoryTailCheckpointSurvivesPartialStopFailure() async throws {
        try await self.assertMemoryTailSurvivesTerminalPath("partialFailure")
    }
    func testMemoryTailCheckpointSurvivesUnexpectedStopGenerationInvalidation() async throws {
        try await self.assertMemoryTailSurvivesTerminalPath("unexpected")
    }
    func testMemoryTailCheckpointSurvivesTerminationGenerationInvalidation() async throws {
        try await self.assertMemoryTailSurvivesTerminalPath("termination")
    }
    func testMemoryTailCheckpointSurvivesNormalStop() async throws {
        try await self.assertMemoryTailSurvivesTerminalPath("normal")
    }

    func testSessionManifestRoundTripPreservesMediaTimesAndExactWallClockDates() async throws {
        let directory = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingSessionStore(rootDirectory: directory)
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000.125)
        let stoppedAt = startedAt.addingTimeInterval(1.5)
        var track = self.makeMicrophoneTrack(chunks: [])
        track.health.status = .stopped
        track.health.lastSampleAt = stoppedAt
        var session = self.makeSession(state: .completed, startedAt: startedAt, endedAt: stoppedAt, audioTracks: [track])
        var segment = self.makeTranscriptSegment(sourceTrackID: track.id, speakerID: nil)
        segment.start = .init(value: 125, timescale: 1000)
        segment.end = .init(value: 875, timescale: 1000)
        session.transcriptSegments = [segment]
        try await store.create(session)
        let persisted = try await store.load(id: session.id)
        let saved = try XCTUnwrap(persisted)
        XCTAssertEqual(saved.startedAt, startedAt)
        XCTAssertEqual(saved.endedAt, stoppedAt)
        XCTAssertEqual(saved, session, "Every persisted field, including fractional wall-clock dates, survives exactly")
        XCTAssertEqual(saved.endedAt, try self.sessionManifestRoundTrip(stoppedAt))
        XCTAssertNotEqual(saved.endedAt, try self.sessionManifestRoundTrip(stoppedAt.addingTimeInterval(2)),
            "Exact date expectations reject substituting model-drain completion for audio Stop")
        XCTAssertEqual(saved.duration, 1.5)
        XCTAssertEqual(saved.audioTracks, try self.sessionManifestRoundTrip([track]))
        XCTAssertEqual(saved.transcriptSegments, [segment], "Fractional media times and every other transcript field remain exact")
    }

    func testEveryMeetingModelPublishesLiveSpeakersAndReleasesDictationAfterStop() async throws {
        // Retained audio never waits for speaker preparation before capture; the strict no-file path still
        // prepares and pins each model's speaker resources before admission. Both publish live speakers.
        for (model, saveAudio) in PichiMeetingProviderFactory.retranscriptionModels.flatMap({ model in [true, false].map { (model, $0) } }) {
            let suite = "LiveMeetingModel.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let directory = self.makeTempDirectory()
            defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
            let settings = SettingsStore(defaults: defaults, initializeDesktop: false)
            settings.fluidMeetEnabled = true
            settings.selectedSpeechModel = model
            settings.meetingSaveAudio = saveAudio
            settings.meetingSpeakerProcessingMode = .afterRecording
            settings.meetingAudioRetentionPolicy = .never
            let microphone = self.makeMicrophoneTrack(chunks: [])
            var application = self.makeMicrophoneTrack(chunks: [])
            application.kind = .applicationAudio
            let capture = StubCaptureController()
            capture.startResult = .init(tracks: [microphone, application], firstPresentationTime: nil)
            let store = MeetingSessionStore(rootDirectory: directory)
            let processing = MemoryCheckpointProcessingController()
            let leasing = FakeASRActivityLeasing()
            let arbiter = AudioActivityArbiter { leasing }
            var preparedConfigurations: [MeetingFinalProcessingConfiguration] = []
            let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: processing,
                audioArbiter: arbiter, settings: settings,
                prepareRegisteredSpeakerResources: { preparedConfigurations.append($0) },
                // The synthetic container has no model files; installed models are admitted for live captions.
                registeredModelsExistOnDisk: { _ in true })
            self.addTeardownBlock { @MainActor in await coordinator.shutdownForTermination() }
            var requested = self.makeConfiguration()
            requested.mode = .onlineCall
            requested.application = .init(bundleIdentifier: "com.google.Chrome", displayName: "Synthetic browser")
            requested.languageCode = try XCTUnwrap(PichiMeetingProviderFactory.defaultLanguageCode(for: model.rawValue))
            let configuration = settings.applyingMeetingRecordingPreferences(to: requested)
            XCTAssertEqual(configuration.effectiveSpeakerProcessingMode, .streaming)
            let recording = try await coordinator.startRecording(configuration: configuration)
            XCTAssertEqual(recording.recordingASRModel, model.rawValue)
            XCTAssertEqual(recording.effectiveSpeakerProcessingMode, .streaming)
            XCTAssertEqual(processing.preparedSession?.id, recording.id)
            XCTAssertEqual(recording.audioStorageMode == .memoryOnly, !saveAudio)
            XCTAssertEqual(preparedConfigurations.isEmpty, saveAudio, "Only the strict path prepares speaker resources before capture")
            XCTAssertTrue(preparedConfigurations.allSatisfy { $0.asrModel == model.rawValue && $0.effectiveSpeakerProcessingMode == .streaming })
            capture.stopResult = .init(tracks: [microphone, application], stoppedAt: recording.startedAt.addingTimeInterval(2))
            let rendered = expectation(description: "Protected speakers from both tracks are displayed")
            let observation = coordinator.$liveTranscript
                .first { $0.utterances.count == 2 }
                .sink { _ in rendered.fulfill() }
            defer { observation.cancel() }
            for track in [microphone, application] {
                let speaker = MeetingSessionSpeaker(id: UUID(), displayName: "Participant",
                    diarizationClusterID: "synthetic-\(track.kind.rawValue)", trackKind: track.kind,
                    isLocalUser: false, identityCandidates: [])
                let segment = MeetingTranscriptSegment(id: UUID(), start: .init(value: 0, timescale: 1),
                    end: .init(value: 1, timescale: 1), sourceTrackID: track.id, speakerID: speaker.id,
                    text: "Live protected phrase", revision: 0, status: .final, overlap: .none, completeness: .complete)
                try await processing.checkpoint(.init(segments: [segment], speakers: [speaker]))
            }
            // Retained streaming acknowledges queue admission before updating the view.
            await fulfillment(of: [rendered], timeout: 5)
            let live = try XCTUnwrap(coordinator.activeSession)
            XCTAssertEqual(live.state, .recording)
            XCTAssertEqual(live.transcriptSegments.count, 2)
            XCTAssertTrue(live.transcriptSegments.allSatisfy { $0.speakerID != nil })
            XCTAssertEqual(coordinator.liveTranscript.utterances.count, 2)
            let completed = try await coordinator.stopAndTranscribe()
            XCTAssertEqual(completed.state, .completed)
            XCTAssertEqual(completed.transcriptSegments, live.transcriptSegments)
            XCTAssertEqual(leasing.handbackCount, 1)
            let dictation = try leasing.acquireExclusiveActivity(.dictation)
            leasing.releaseExclusiveActivity(dictation)
            let saved = try await store.load(id: recording.id)
            XCTAssertEqual(saved?.transcriptSegments, completed.transcriptSegments)
            await coordinator.shutdownForTermination()
        }
    }

    func testCompletedPCMAllowsAliasUndoAndNewCaptureBeforeTermination() async throws {
        let suite = "CompletedPCMLifecycle.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.selectedSpeechModel = .parakeetTDTv2
        settings.meetingTranscriptionBackendID = .productionDefault
        settings.meetingAudioRetentionPolicy = .never
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let track = self.makeMicrophoneTrack(chunks: [])
        capture.startResult = .init(tracks: [track], firstPresentationTime: nil)
        capture.stopResult = .init(tracks: [track], stoppedAt: Date())
        let processing = MemoryCheckpointProcessingController()
        let arbiter = StubArbiter()
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture,
            processing: processing, audioArbiter: arbiter, settings: settings)
        self.addTeardownBlock { @MainActor in await coordinator.shutdownForTermination() }
        var configuration = self.makeConfiguration()
        configuration.audioStorageMode = .memoryOnly
        configuration.languageCode = "en"
        let session = try await coordinator.startRecording(configuration: configuration)
        // The synthetic Stop must follow this session's admission, not the setup Date
        // captured before startRecording, and cover its one-second checkpoint.
        capture.stopResult = .init(tracks: [track], stoppedAt: session.startedAt.addingTimeInterval(2))
        let speaker = MeetingSessionSpeaker(id: UUID(), displayName: "Participant",
            diarizationClusterID: "synthetic-voice", trackKind: .microphone,
            isLocalUser: false, identityCandidates: [])
        let segment = MeetingTranscriptSegment(id: UUID(), start: .init(value: 0, timescale: 1),
            end: .init(value: 1, timescale: 1), sourceTrackID: track.id, speakerID: speaker.id,
            text: "Protected checkpoint", revision: 0, status: .final, overlap: .none, completeness: .complete)
        try await processing.checkpoint(.init(segments: [segment], speakers: [speaker]))
        let completed = try await coordinator.stopAndTranscribe()
        XCTAssertEqual(completed.state, .completed)
        XCTAssertEqual(completed.duration, 2, accuracy: 0.000_001)
        XCTAssertEqual(completed.endedAt, capture.stopResult?.stoppedAt)
        let savedCompleted = try await store.load(id: session.id)
        XCTAssertEqual(savedCompleted?.endedAt, try self.sessionManifestRoundTrip(capture.stopResult?.stoppedAt))
        XCTAssertEqual(arbiter.releaseCount, 1)
        // Retention has its own mutation gate. This lifecycle test excludes that separate
        // background operation instead of weakening its serialization or using termination.
        for _ in 0..<200 {
            if coordinator.isQuiescent { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(coordinator.isQuiescent)
        let renamed = try await coordinator.renameSpeaker(sessionID: session.id, speakerID: speaker.id, to: "Explicit alias")
        XCTAssertEqual(renamed.speakers.first?.displayName, "Explicit alias")
        XCTAssertEqual(renamed.transcriptSegments, completed.transcriptSegments)
        let undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(undone.speakers, completed.speakers)
        XCTAssertEqual(undone.transcriptSegments, completed.transcriptSegments)
        let next = try await coordinator.startRecording(configuration: configuration)
        XCTAssertNotEqual(next.id, session.id)
        XCTAssertEqual(arbiter.acquireCount, 2)
        await coordinator.shutdownForTermination()
        XCTAssertEqual(arbiter.releaseCount, 2)
        do {
            _ = try await coordinator.renameSpeaker(sessionID: session.id, speakerID: speaker.id, to: "After termination")
            XCTFail("Termination permanently closes this coordinator's mutation owner")
        } catch let error as MeetingCoordinatorError {
            guard case .activityInProgress = error else { return XCTFail("Expected activityInProgress, got \(error)") }
        }
        let persisted = try await store.load(id: session.id)
        XCTAssertEqual(persisted?.speakers, completed.speakers)
        XCTAssertEqual(persisted?.transcriptSegments, completed.transcriptSegments)
    }

    func testTerminationConsumesJoinedCaptureFactsWhenStopIsAlreadyDraining() async throws {
        for partialFailure in [false, true] {
            for cancelCaller in [false, true] {
                try await self.assertTerminationConsumesJoinedCapture(partialFailure: partialFailure, cancelCaller: cancelCaller)
            }
        }
    }

    private func assertTerminationConsumesJoinedCapture(partialFailure: Bool, cancelCaller: Bool) async throws {
        let settings = SettingsStore.shared
        let originalModel = settings.selectedSpeechModel, originalBackend = settings.meetingTranscriptionBackendID
        defer { settings.selectedSpeechModel = originalModel; settings.meetingTranscriptionBackendID = originalBackend }
        settings.selectedSpeechModel = .whisperTiny
        settings.meetingTranscriptionBackendID = .productionDefault
        let directory = self.makeTempDirectory()
        let store = MeetingSessionStore(rootDirectory: directory)
        let initialTrack = self.makeMicrophoneTrack(chunks: [])
        let capture = SingleUseDrainingCaptureController(track: initialTrack)
        let processing = MemoryCheckpointProcessingController(), arbiter = StubArbiter()
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: processing, audioArbiter: arbiter)
        self.addTeardownBlock { @MainActor in
            await capture.releaseRuntimeStop(); await capture.releaseModelDrain()
            await coordinator.shutdownForTermination()
            try? FileManager.default.removeItem(at: directory)
        }
        var configuration = self.makeConfiguration()
        configuration.audioStorageMode = .memoryOnly; configuration.languageCode = "en"
        let session = try await coordinator.startRecording(configuration: configuration)
        var finalTrack = initialTrack
        finalTrack.health.status = .stopped
        finalTrack.health.level = 0.37
        finalTrack.health.lastSampleAt = session.startedAt.addingTimeInterval(2)
        let stopResult = MeetingCaptureStopResult(tracks: [finalTrack], stoppedAt: session.startedAt.addingTimeInterval(2))
        let first = MeetingTranscriptSegment(id: UUID(), start: .init(value: 0, timescale: 1), end: .init(value: 1, timescale: 1),
            sourceTrackID: initialTrack.id, speakerID: nil, text: "Protected before Stop", revision: 0,
            status: .final, overlap: .none, completeness: .complete)
        var tail = first; tail.id = UUID(); tail.text = "Protected joined tail"
        tail.start = .init(value: 1, timescale: 1); tail.end = .init(value: 2, timescale: 1)
        try await processing.checkpoint(.init(segments: [first]))
        let finalTail = tail
        await capture.configure(result: stopResult, partialFailure: partialFailure) {
            try await processing.checkpoint(.init(segments: [finalTail]))
        }
        let stop = Task { @MainActor in try await coordinator.stopAndTranscribe() }
        try await capture.waitForRuntimeStop()
        await capture.releaseRuntimeStop()
        try await capture.waitForModelDrain()
        if cancelCaller { stop.cancel() }
        let termination = Task { @MainActor in await coordinator.shutdownForTermination() }
        // This signal is raised by cancellation of the coordinator's owned Stop waiter,
        // after termination invalidates its generation. No scheduler timing assumption.
        try await capture.waitForStopWaiterCancellation()
        await capture.releaseModelDrain()
        await termination.value
        do { _ = try await stop.value; XCTFail("Termination must supersede the old processing generation") }
        catch is CancellationError { XCTAssertFalse(partialFailure) }
        catch let error as MeetingCaptureError {
            guard case .captureStopFailed = error, partialFailure else { return XCTFail("Unexpected capture error: \(error)") }
        }
        let persisted = try await store.load(id: session.id)
        let saved = try XCTUnwrap(persisted)
        XCTAssertEqual(saved.endedAt, try self.sessionManifestRoundTrip(stopResult.stoppedAt))
        XCTAssertEqual(saved.duration, 2, accuracy: 0.000_001)
        XCTAssertEqual(saved.audioTracks, try self.sessionManifestRoundTrip(stopResult.tracks),
            "All final stopped-track facts survive the generation handoff at the manifest's wall-clock precision")
        XCTAssertEqual(saved.transcriptSegments.map(\.text), [first.text, tail.text], "The latest protected drain checkpoint cannot be replaced by an old session copy")
        XCTAssertEqual(saved.state, .interrupted)
        XCTAssertEqual(saved.failures.count, partialFailure ? 1 : 0, "A real partial failure is retained; no synthetic second-stop failure is introduced")
        XCTAssertTrue(saved.events.contains { $0.kind == .appTermination })
        let stopCalls = await capture.stopCalls, shutdownCalls = await capture.shutdownCalls
        XCTAssertEqual(stopCalls, 1, "A consumed capture must not receive a second Stop")
        XCTAssertEqual(shutdownCalls, 1)
        XCTAssertEqual(arbiter.releaseCount, 1)
    }

    func testCheckpointCannotOverwriteDurableCaptureLossAfterQueuedPersistenceFlush() async throws {
        let settings = SettingsStore.shared
        let originalModel = settings.selectedSpeechModel, originalBackend = settings.meetingTranscriptionBackendID
        defer { settings.selectedSpeechModel = originalModel; settings.meetingTranscriptionBackendID = originalBackend }
        settings.selectedSpeechModel = .whisperTiny
        settings.meetingTranscriptionBackendID = .productionDefault
        let directory = self.makeTempDirectory(), disk = MeetingSessionStore(rootDirectory: directory)
        let store = GatedCheckpointFlushStore(inner: disk)
        let track = self.makeMicrophoneTrack(chunks: [])
        let capture = StubCaptureController()
        capture.startResult = .init(tracks: [track], firstPresentationTime: nil)
        let processing = MemoryCheckpointProcessingController(), arbiter = StubArbiter()
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: processing, audioArbiter: arbiter)
        self.addTeardownBlock { @MainActor in
            await store.releaseAll()
            await coordinator.shutdownForTermination()
            try? FileManager.default.removeItem(at: directory)
        }
        var configuration = self.makeConfiguration()
        configuration.audioStorageMode = .memoryOnly; configuration.languageCode = "en"
        let session = try await coordinator.startRecording(configuration: configuration)
        capture.stopResult = .init(tracks: [track], stoppedAt: session.startedAt.addingTimeInterval(3))
        let first = MeetingTranscriptSegment(id: UUID(), start: .init(value: 0, timescale: 1), end: .init(value: 1, timescale: 1),
            sourceTrackID: track.id, speakerID: nil, text: "Protected first word", revision: 0,
            status: .final, overlap: .none, completeness: .complete)
        try await processing.checkpoint(.init(segments: [first], isComplete: true))
        await store.arm()
        capture.emit(.interrupted(kind: .voiceProcessingDeclined, trackID: track.id, detail: "Synthetic queued benign capture event"))
        try await store.waitForQueuedSave()
        let speaker = MeetingSessionSpeaker(id: UUID(), displayName: "Retained manual alias", diarizationClusterID: "synthetic-owner",
            trackKind: .microphone, isLocalUser: false, identityCandidates: [])
        var assignedFirst = first; assignedFirst.speakerID = speaker.id
        var tail = first; tail.id = UUID(); tail.text = "Protected new word"
        tail.start = .init(value: 1, timescale: 1); tail.end = .init(value: 2, timescale: 1); tail.speakerID = speaker.id
        var batch = MeetingPCMTranscriptBatch(segments: [tail], speakers: [speaker], isComplete: true)
        batch.speakerRevisions = [.init(assignedFirst)]
        let protectedBatch = batch, expectedTail = tail
        let checkpoint = Task { @MainActor in try await processing.checkpoint(protectedBatch) }
        for _ in 0..<5_000 {
            if coordinator.currentSession?.transcriptSegments.contains(where: { $0.id == expectedTail.id }) == true { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(coordinator.currentSession?.transcriptSegments.count, 2, "The checkpoint has merged its batch before awaiting flush")
        capture.emit(.interrupted(kind: .writerBackpressure, trackID: track.id, detail: "Synthetic rejected memory PCM"))
        for _ in 0..<5_000 {
            if coordinator.currentSession?.transcriptIsComplete == false { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(coordinator.currentSession?.transcriptIsComplete, false)
        await store.releaseQueuedSave()
        try await store.waitForDurableLoss()
        let savedBeforeResume = try await disk.load(id: session.id)
        XCTAssertEqual(savedBeforeResume?.transcriptIsComplete, false, "Loss is already durable while the older checkpoint is still in flush")
        XCTAssertTrue(savedBeforeResume?.events.contains(where: { $0.kind == .writerBackpressure }) == true)
        XCTAssertFalse(savedBeforeResume?.events.contains(where: { $0.kind == .captureStoppedUnexpectedly }) == true,
            "This regression observes persistence before a terminal join can repair an older save")
        XCTAssertEqual(coordinator.liveTranscript.utterances.map(\.id), [first.id])
        await store.releaseDurableLoss()
        try await store.waitForCheckpointSave()
        XCTAssertEqual(
            coordinator.liveTranscript.utterances.map(\.id),
            [first.id],
            "Projected text must wait for its own successful save"
        )
        await store.releaseCheckpointSave()
        try await checkpoint.value
        XCTAssertEqual(coordinator.liveTranscript.utterances.map(\.id), [first.id, expectedTail.id])
        let savedAfterResume = try await disk.load(id: session.id)
        XCTAssertEqual(savedAfterResume?.transcriptIsComplete, false)
        XCTAssertTrue(savedAfterResume?.events.contains(where: { $0.kind == .writerBackpressure }) == true)
        XCTAssertEqual(savedAfterResume?.state, .recordingDegraded, "The old local batch cannot restore pre-loss capture state")
        XCTAssertEqual(savedAfterResume?.transcriptSegments.map(\.text), [first.text, expectedTail.text])
        XCTAssertEqual(savedAfterResume?.transcriptSegments.map(\.id), [first.id, expectedTail.id])
        XCTAssertEqual(savedAfterResume?.transcriptSegments.first?.revision, 1, "Reading the latest state must not apply the speaker patch twice")
        XCTAssertEqual(savedAfterResume?.transcriptSegments.first?.speakerID, speaker.id)
        XCTAssertEqual(savedAfterResume?.speakers.first?.displayName, speaker.displayName)
        let history = await store.savedSnapshots
        let lossIndex = try XCTUnwrap(history.firstIndex { $0.transcriptIsComplete == false })
        XCTAssertTrue(history[lossIndex...].allSatisfy { $0.transcriptIsComplete == false
            && $0.events.contains(where: { $0.kind == .writerBackpressure }) },
            "No subsequent save can erase the already durable loss flag or its event")
    }

    func testRejectedMemoryCaptureRemainsIncompleteAcrossFinalCheckpointAndTerminalPaths() async throws {
        for path in ["unexpected", "termination", "partialFailure"] {
            try await self.assertRejectedMemoryCaptureIncomplete(path)
        }
    }

    private func assertRejectedMemoryCaptureIncomplete(_ path: String) async throws {
        let settings = SettingsStore.shared
        let originalModel = settings.selectedSpeechModel, originalBackend = settings.meetingTranscriptionBackendID
        defer { settings.selectedSpeechModel = originalModel; settings.meetingTranscriptionBackendID = originalBackend }
        settings.selectedSpeechModel = .whisperTiny
        settings.meetingTranscriptionBackendID = .productionDefault
        let directory = self.makeTempDirectory(), store = MeetingSessionStore(rootDirectory: directory)
        let track = self.makeMicrophoneTrack(chunks: [])
        let capture = SingleUseDrainingCaptureController(track: track)
        let processing = MemoryCheckpointProcessingController(), arbiter = StubArbiter()
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: processing, audioArbiter: arbiter)
        self.addTeardownBlock { @MainActor in
            await capture.releaseRuntimeStop(); await capture.releaseModelDrain()
            await coordinator.shutdownForTermination()
            try? FileManager.default.removeItem(at: directory)
        }
        var configuration = self.makeConfiguration()
        configuration.audioStorageMode = .memoryOnly; configuration.languageCode = "en"
        let session = try await coordinator.startRecording(configuration: configuration)
        let first = MeetingTranscriptSegment(id: UUID(), start: .init(value: 0, timescale: 1), end: .init(value: 1, timescale: 1),
            sourceTrackID: track.id, speakerID: nil, text: "Protected before rejection", revision: 0,
            status: .final, overlap: .none, completeness: .complete)
        var tail = first; tail.id = UUID(); tail.text = "Protected joined accepted tail"
        tail.start = .init(value: 1, timescale: 1); tail.end = .init(value: 2, timescale: 1)
        let acceptedTail = tail
        try await processing.checkpoint(.init(segments: [first], isComplete: true))
        XCTAssertEqual(coordinator.currentSession?.transcriptIsComplete, true)
        let stopResult = MeetingCaptureStopResult(tracks: [track], stoppedAt: session.startedAt.addingTimeInterval(5))
        await capture.configure(result: stopResult, partialFailure: path == "partialFailure") {
            try await processing.checkpoint(.init(segments: [acceptedTail], isComplete: true))
        }
        await capture.emit(.interrupted(kind: .writerBackpressure, trackID: track.id, detail: "Synthetic rejected PCM"))
        for _ in 0..<1_000 {
            if coordinator.currentSession?.events.contains(where: { $0.kind == .writerBackpressure }) == true { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(coordinator.currentSession?.transcriptIsComplete, false,
            "A rejected memory-only PCM block has no replay source")
        await capture.emit(.interrupted(kind: .captureStoppedUnexpectedly, trackID: track.id, detail: "Synthetic stop after rejection"))
        try await capture.waitForRuntimeStop(); await capture.releaseRuntimeStop()
        try await capture.waitForModelDrain()
        if path == "termination" {
            let termination = Task { @MainActor in await coordinator.shutdownForTermination() }
            try await capture.waitForStopWaiterCancellation()
            await capture.releaseModelDrain()
            await termination.value
        } else {
            await capture.releaseModelDrain()
            for _ in 0..<1_000 {
                if arbiter.releaseCount > 0 { break }
                try await Task.sleep(nanoseconds: 1_000_000)
            }
        }
        let persisted = try await store.load(id: session.id)
        let saved = try XCTUnwrap(persisted)
        XCTAssertEqual(saved.state, .interrupted)
        XCTAssertEqual(saved.transcriptSegments.map(\.text), [first.text, acceptedTail.text])
        XCTAssertEqual(saved.transcriptIsComplete, false,
            "A locally complete final batch cannot erase discarded capture coverage")
        XCTAssertTrue(saved.events.contains { $0.kind == .writerBackpressure })
        XCTAssertTrue(saved.events.contains { $0.kind == .captureStoppedUnexpectedly })
        XCTAssertEqual(saved.endedAt, try self.sessionManifestRoundTrip(stopResult.stoppedAt))
        XCTAssertEqual(saved.failures.count, path == "partialFailure" ? 1 : 0)
        XCTAssertEqual(arbiter.releaseCount, 1)
    }

    private func assertMemoryTailSurvivesTerminalPath(_ path: String) async throws {
        let settings = SettingsStore.shared
        let originalModel = settings.selectedSpeechModel
        let originalBackend = settings.meetingTranscriptionBackendID
        defer { settings.selectedSpeechModel = originalModel; settings.meetingTranscriptionBackendID = originalBackend }
        settings.selectedSpeechModel = .whisperTiny
        settings.meetingTranscriptionBackendID = .productionDefault
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let track = self.makeMicrophoneTrack(chunks: [])
        capture.startResult = MeetingCaptureStartResult(tracks: [track], firstPresentationTime: nil)
        capture.stopResult = MeetingCaptureStopResult(tracks: [track], stoppedAt: Date().addingTimeInterval(1))
        let processing = MemoryCheckpointProcessingController()
        let arbiter = StubArbiter()
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: processing, audioArbiter: arbiter)
        var configuration = self.makeConfiguration()
        configuration.audioStorageMode = .memoryOnly
        configuration.languageCode = "en"
        let session = try await coordinator.startRecording(configuration: configuration)
        // Optional disk-backed captions must never receive memory-only tee audio.
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000, channels: 1, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600))
        buffer.frameLength = 1600
        try XCTUnwrap(buffer.floatChannelData?[0]).update(repeating: 0.1, count: 1600)
        let tee = try XCTUnwrap(meetingMicrophoneSynthesizeSampleBuffer(from: buffer, presentationTime: .zero))
        let beforeTee = coordinator.liveTranscript
        capture.emitLive(kind: .microphone, sampleBuffer: tee)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(coordinator.liveTranscript, beforeTee,
            "Memory-only tee audio must not publish optional captions")
        let first = MeetingTranscriptSegment(id: UUID(), start: .init(value: 0, timescale: 1), end: .init(value: 1, timescale: 1),
            sourceTrackID: track.id, speakerID: nil, text: "Already durable", revision: 0, status: .final, overlap: .none, completeness: .complete)
        let tail = MeetingTranscriptSegment(id: UUID(), start: .init(value: 1, timescale: 1), end: .init(value: 2, timescale: 1),
            sourceTrackID: track.id, speakerID: nil, text: "Joined final tail", revision: 0, status: .final, overlap: .none, completeness: .complete)
        try await processing.checkpoint(.init(segments: [first]))
        let protectedCheckpoint = coordinator.liveTranscript
        capture.emitLive(kind: .microphone, sampleBuffer: tee)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(coordinator.liveTranscript, protectedCheckpoint,
            "Tee audio cannot replace the existing protected PCM projection")
        let speaker = MeetingSessionSpeaker(id: UUID(), displayName: "Synthetic participant",
            diarizationClusterID: "synthetic-voice", trackKind: .microphone, isLocalUser: false, identityCandidates: [])
        var attributedFirst = first
        attributedFirst.speakerID = speaker.id
        let firstRevision = MeetingPCMTranscriptBatch.SpeakerRevision(attributedFirst)
        if case let .estimated(name)? = coordinator.liveTranscript.utterances.first?.participant?.label {
            XCTAssertTrue(name.isProvisional,
                "The common reading policy supplies a provisional participant until acoustic attribution arrives")
        } else {
            XCTFail("Protected PCM speech must retain its provisional participant before attribution")
        }
        capture.onStop = { [weak coordinator] in
            let coordinator = try XCTUnwrap(coordinator)
            let elapsedAtStop = await coordinator.elapsedTime
            try await Task.sleep(nanoseconds: 30_000_000)
            if path == "normal" || path == "partialFailure" {
                let elapsedAfterDelay = await coordinator.elapsedTime
                XCTAssertEqual(elapsedAfterDelay, elapsedAtStop, accuracy: 0.000_001,
                    "The live Stop timer stays frozen while the captured model tail drains")
            }
            try await processing.checkpoint(.init(segments: [tail], speakers: [speaker]))
            var revisionOnly = MeetingPCMTranscriptBatch(segments: [])
            revisionOnly.speakerRevisions = [firstRevision]
            try await processing.checkpoint(revisionOnly)
        }
        if path == "partialFailure" {
            capture.stopError = MeetingCaptureError.captureStopFailed("Synthetic partial stop", partialResult: try XCTUnwrap(capture.stopResult))
            do { _ = try await coordinator.stopAndTranscribe(); XCTFail("Expected partial failure") } catch { }
        } else if path == "unexpected" {
            capture.emit(.interrupted(kind: .captureStoppedUnexpectedly, trackID: track.id, detail: "Synthetic stop"))
            for _ in 0..<200 { if arbiter.releaseCount > 0 { break }; try await Task.sleep(nanoseconds: 5_000_000) }
        } else if path == "termination" {
            await coordinator.shutdownForTermination()
        } else {
            let completed = try await coordinator.stopAndTranscribe()
            XCTAssertEqual(completed.transcriptSegments.map(\.text), [first.text, tail.text])
            XCTAssertEqual(completed.transcriptTimeDomain, .meetingRelative)
            XCTAssertEqual(completed.transcriptIsComplete, true)
        }
        let persisted = try await store.load(id: session.id)
        XCTAssertEqual(persisted?.transcriptSegments.map(\.text), [first.text, tail.text], "Terminal snapshot must never roll back joined durable text")
        XCTAssertEqual(persisted?.endedAt, try self.sessionManifestRoundTrip(capture.stopResult?.stoppedAt),
            "Every terminal path retains the audio-stop timestamp through final checkpoint publication")
        XCTAssertEqual(persisted?.transcriptIsComplete, true,
            "An unexpected Stop alone does not imply missing protected text when the complete tail joined")
        let patchedFirst = try XCTUnwrap(persisted?.transcriptSegments.first)
        XCTAssertEqual(patchedFirst.speakerID, speaker.id, "Joined speaker-only tail revisions must survive every terminal path")
        XCTAssertEqual(patchedFirst.revision, first.revision + 1)
        XCTAssertEqual(patchedFirst.start, first.start)
        XCTAssertEqual(patchedFirst.end, first.end)
        XCTAssertEqual(patchedFirst.status, first.status)
        XCTAssertEqual(patchedFirst.completeness, first.completeness)
        XCTAssertEqual(arbiter.releaseCount, 1)
        XCTAssertEqual(processing.cancelCount, path == "normal" ? 0 : 1)
    }

    func testSavedTranscriptIsReadableWhileStopJoinsAudioHandback() async throws {
        let suite = "ReadableDuringHandback.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults, initializeDesktop: false)
        settings.fluidMeetEnabled = true
        settings.selectedSpeechModel = .parakeetTDTv2
        settings.meetingTranscriptionBackendID = .productionDefault
        let directory = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingSessionStore(rootDirectory: directory)
        let track = self.makeMicrophoneTrack(chunks: [])
        let capture = StubCaptureController()
        capture.startResult = .init(tracks: [track], firstPresentationTime: nil)
        let processing = MemoryCheckpointProcessingController()
        let leasing = SuspendedHandbackASRActivityLeasing(holdFirstHandback: false)
        var logs: [String] = []
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: processing,
            audioArbiter: AudioActivityArbiter { leasing }, settings: settings, registeredModelsExistOnDisk: { _ in true },
            processingLogger: { logs.append($0) })
        var configuration = self.makeConfiguration()
        configuration.audioStorageMode = .memoryOnly
        configuration.speakerLabelsEnabled = false
        configuration.languageCode = "en"
        let session = try await coordinator.startRecording(configuration: configuration)
        leasing.holdNextHandback()
        defer { leasing.resumeHandback() }
        let segment = self.makeTranscriptSegment(sourceTrackID: track.id, speakerID: nil)
        try await processing.checkpoint(.init(segments: [segment], speakers: []))
        capture.stopResult = .init(tracks: [track], stoppedAt: session.startedAt.addingTimeInterval(2))
        let stop = Task { try await coordinator.stopAndTranscribe() }

        for _ in 0..<200 {
            if leasing.handbackStarted { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(leasing.handbackStarted)
        XCTAssertEqual(coordinator.state, .completed(session.id))
        XCTAssertEqual(coordinator.latestCompletedSession?.transcriptSegments.map(\.text), [segment.text])
        let saved = try await store.load(id: session.id)
        XCTAssertEqual(saved?.transcriptSegments.map(\.text), [segment.text])
        XCTAssertFalse(coordinator.isQuiescent)
        XCTAssertThrowsError(try leasing.acquireExclusiveActivity(.dictation))

        leasing.resumeHandback()
        let completed = try await stop.value
        XCTAssertEqual(completed.id, session.id)
        XCTAssertTrue(logs.contains { $0.contains("outcome=completed") && $0.contains("handbackMs=") })
        let next = try leasing.acquireExclusiveActivity(.dictation)
        leasing.releaseExclusiveActivity(next)
    }

    func testUnexpectedStopPublishesQuiescenceAfterDelayedAudioHandback() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        capture.startResult = MeetingCaptureStartResult(
            tracks: [self.makeMicrophoneTrack(chunks: [])], firstPresentationTime: nil
        )
        let leasing = SuspendedHandbackASRActivityLeasing()
        defer { leasing.resumeHandback() }
        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: capture,
            processing: StubProcessingController(),
            audioArbiter: AudioActivityArbiter { leasing }
        )
        let session = try await coordinator.startRecording(configuration: self.makeConfiguration())
        capture.emit(.interrupted(kind: .captureStoppedUnexpectedly, trackID: nil, detail: "Fixture stop"))
        for _ in 0..<200 {
            if leasing.handbackStarted { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(leasing.handbackStarted, "Unexpected stop must reach audio handback")
        XCTAssertEqual(coordinator.state, .interrupted(session.id))
        XCTAssertFalse(coordinator.isQuiescent, "Retry/settings refresh must wait for handback")
        await self.drainCaptureEvents()
        var notifications = 0
        let subscription = coordinator.objectWillChange.sink { notifications += 1 }
        defer { subscription.cancel() }
        leasing.resumeHandback()
        for _ in 0..<200 {
            if coordinator.isQuiescent { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(coordinator.isQuiescent)
        XCTAssertGreaterThan(notifications, 0, "Views must be told when retry/settings refresh becomes safe")
        XCTAssertEqual(coordinator.state, .interrupted(session.id), "Completion must not restart recording")
        XCTAssertEqual(capture.startCount, 1)
        XCTAssertEqual(leasing.handbackCount, 1)
        let saved = try await store.load(id: session.id)
        XCTAssertEqual(saved?.state, .interrupted)
        XCTAssertTrue(saved?.failures.isEmpty == true)
    }

    func testProtectedPCMDeliveryKeepsCanonicalOrderWhenPresentationIsStalled() async throws {
        let entered = PermissionPreflightGate(), release = PermissionPreflightGate()
        let microphone = self.makeMicrophoneTrack(chunks: [])
        let words = (0..<3).map { _ in self.makeTranscriptSegment(sourceTrackID: microphone.id, speakerID: nil) }
        var committed: [UUID] = []
        let delivery = MeetingProtectedPCMDelivery(capacity: 2, consume: { event in
            guard case let .checkpoint(batch) = event else { return }
            if committed.isEmpty {
                await entered.open()
                await release.wait()
            }
            committed.append(contentsOf: batch.segments.map(\.id))
        }, failed: { error in XCTFail("Unexpected delivery error: \(error)") })
        self.addTeardownBlock { await release.open(); await delivery.finish() }
        try delivery.checkpoint(.init(segments: [words[0]]))
        await entered.wait()
        try delivery.checkpoint(.init(segments: [words[1]]))
        for _ in 0..<100 { try delivery.preview(.applicationAudio, nil) }
        try delivery.checkpoint(.init(segments: [words[2]]))
        XCTAssertTrue(committed.isEmpty, "Checkpoint admission does not wait for the presenter")
        XCTAssertThrowsError(try delivery.checkpoint(.init(segments: [words[2]]))) {
            XCTAssertEqual($0 as? MeetingProtectedPCMDelivery.Failure, .saturated)
        }
        await release.open()
        await delivery.finish()
        XCTAssertEqual(committed, words.map(\.id), "Every admitted checkpoint drains in order even when admission closes")
    }

    func testMergedPreviewsKeepTheEndOfTheRecording() async throws {
        let entered = PermissionPreflightGate(), release = PermissionPreflightGate()
        var shown: [MeetingLivePartial?] = []
        let delivery = MeetingProtectedPCMDelivery(consume: { event in
            guard case let .preview(_, partial) = event else {
                await entered.open()
                await release.wait()
                return
            }
            shown.append(partial)
        }, failed: { error in XCTFail("Unexpected delivery error: \(error)") })
        self.addTeardownBlock { await release.open(); await delivery.finish() }
        try delivery.checkpoint(.init(segments: []))
        await entered.wait()
        var last = MeetingLivePartial(id: UUID(), text: "the last words", start: 1)
        last.endsRecording = true
        for kind in [MeetingAudioTrackKind.microphone, .applicationAudio] { try delivery.preview(kind, last) }
        try delivery.preview(.microphone, .init(id: last.id, text: "newer", start: 1))
        try delivery.preview(.applicationAudio, nil)
        await release.open()
        await delivery.finish()
        XCTAssertEqual(shown.map { $0?.text }, ["newer", ""], "the newest words win")
        XCTAssertEqual(shown.map { $0?.endsRecording }, [true, true])
    }

    func testRetainedPCMContinuesAndStopsCaptureWhileTranscriptStorageIsBlocked() async throws {
        let suite = "RetainedPCMStorageIndependence.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.fluidMeetEnabled = true
        settings.selectedSpeechModel = .parakeetTDTv2
        settings.meetingTranscriptionBackendID = .productionDefault
        let directory = self.makeTempDirectory()
        let disk = MeetingSessionStore(rootDirectory: directory)
        let store = GatedHealthPersistenceStore(inner: disk)
        let capture = StubCaptureController(), processing = MemoryCheckpointProcessingController()
        let microphone = self.makeMicrophoneTrack(chunks: [])
        var application = self.makeMicrophoneTrack(chunks: [])
        application.kind = .applicationAudio
        capture.startResult = .init(tracks: [microphone, application], firstPresentationTime: nil)
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture,
            processing: processing, audioArbiter: StubArbiter(), settings: settings,
            registeredModelsExistOnDisk: { _ in true })
        self.addTeardownBlock { @MainActor in
            await store.release()
            await coordinator.shutdownForTermination()
            try? FileManager.default.removeItem(at: directory)
        }
        var configuration = self.makeConfiguration()
        configuration.mode = .onlineCall
        configuration.application = .init(bundleIdentifier: "us.zoom.xos", displayName: "Synthetic Zoom")
        configuration.audioStorageMode = .retainedFiles
        configuration.languageCode = "en"
        configuration.speakerProcessingMode = .streaming
        let session = try await coordinator.startRecording(configuration: configuration)
        XCTAssertEqual(processing.preparedSession?.id, session.id)
        XCTAssertFalse(session.events.contains { $0.kind == .liveTranscriptionDeferred })

        await store.arm()
        let first = self.makeTranscriptSegment(sourceTrackID: microphone.id, speakerID: nil)
        var firstBatch = MeetingPCMTranscriptBatch(segments: [first])
        firstBatch.sourceTrack = microphone
        try await processing.checkpoint(firstBatch)
        try await store.waitUntilHeld()
        let second = self.makeTranscriptSegment(sourceTrackID: application.id, speakerID: nil)
        var secondBatch = MeetingPCMTranscriptBatch(segments: [second])
        secondBatch.sourceTrack = application
        try await processing.checkpoint(secondBatch)
        for _ in 0..<2_000 {
            if coordinator.liveTranscript.utterances.count == 2 { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(Set(coordinator.liveTranscript.utterances.map(\.id)), Set([first.id, second.id]))
        let whileHeld = try await disk.load(id: session.id)
        XCTAssertTrue(whileHeld?.transcriptSegments.isEmpty == true)

        capture.stopResult = .init(tracks: [microphone, application], stoppedAt: session.startedAt.addingTimeInterval(5))
        let stoppedCapture = PermissionPreflightGate()
        capture.onStop = { await stoppedCapture.open() }
        let stop = Task { try await coordinator.stopAndTranscribe() }
        for _ in 0..<2_000 {
            if await stoppedCapture.hasOpened() { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        let captureClosed = await stoppedCapture.hasOpened()
        XCTAssertTrue(captureClosed, "A blocked transcript save cannot hold the microphone open")
        await store.release()
        let completed = try await stop.value
        XCTAssertEqual(completed.transcriptSegments.map(\.id), [first.id, second.id])
        let persisted = try await disk.load(id: session.id)
        XCTAssertEqual(persisted?.transcriptSegments.map(\.id), [first.id, second.id])
    }

    func testTransientHealthTicksDoNotReplenishPersistenceWhileCanonicalCheckpointWaits() async throws {
        let settings = SettingsStore.shared
        let originalModel = settings.selectedSpeechModel, originalBackend = settings.meetingTranscriptionBackendID
        defer { settings.selectedSpeechModel = originalModel; settings.meetingTranscriptionBackendID = originalBackend }
        settings.selectedSpeechModel = .whisperTiny
        settings.meetingTranscriptionBackendID = .productionDefault
        let directory = self.makeTempDirectory(), disk = MeetingSessionStore(rootDirectory: directory)
        let store = GatedHealthPersistenceStore(inner: disk)
        let capture = StubCaptureController(), processing = MemoryCheckpointProcessingController()
        var track = self.makeMicrophoneTrack(chunks: [])
        track.health.status = .healthy
        capture.startResult = .init(tracks: [track], firstPresentationTime: nil)
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture,
            processing: processing, audioArbiter: StubArbiter())
        self.addTeardownBlock { @MainActor in
            await store.release()
            await coordinator.shutdownForTermination()
            try? FileManager.default.removeItem(at: directory)
        }
        var configuration = self.makeConfiguration()
        configuration.audioStorageMode = .memoryOnly
        let session = try await coordinator.startRecording(configuration: configuration)
        await store.arm()
        var health = track.health
        health.detail = "Synthetic meaningful capture detail"
        capture.emit(.trackHealth(trackID: track.id, health: health))
        try await store.waitUntilHeld()
        let word = self.makeTranscriptSegment(sourceTrackID: track.id, speakerID: nil)
        let checkpoint = Task { @MainActor in
            try await processing.checkpoint(.init(segments: [word], isComplete: true))
        }
        for _ in 0..<5_000 {
            if coordinator.currentSession?.transcriptSegments.count == 1 { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(coordinator.currentSession?.transcriptSegments.count, 1)
        // A gated slow save receives 100 successive 10 Hz capture snapshots. A meter
        // producer must not create pending full-session writes behind that save.
        for tick in 1...100 {
            health.lastSampleAt = session.startedAt.addingTimeInterval(Double(tick) / 10)
            health.lastPresentationTime = .init(value: Int64(tick), timescale: 10)
            health.level = Float(tick % 10) / 10
            health.silentForSeconds = Double(tick) / 10
            capture.emit(.trackHealth(trackID: track.id, health: health))
        }
        capture.emit(.trackHealth(trackID: UUID(), health: .waiting))
        await self.drainCaptureEvents()
        XCTAssertEqual(coordinator.trackHealth[.microphone], health)
        // The session takes a plain tick every five seconds, because publishing it recomputes the window.
        let taken = try XCTUnwrap(coordinator.currentSession?.audioTracks.first?.health)
        XCTAssertEqual(try XCTUnwrap(taken.lastSampleAt).timeIntervalSince(session.startedAt), 5.1, accuracy: 0.11)
        await store.release()
        try await checkpoint.value
        let snapshots = await store.snapshots
        XCTAssertEqual(snapshots.count, 3, "Only settled start, meaningful detail and canonical checkpoint save; transient ticks cannot prolong flush")
        XCTAssertEqual(snapshots.last?.audioTracks.first?.health, taken,
            "The canonical checkpoint takes the session's latest health after the owned persistence flush")
        XCTAssertEqual(snapshots.last?.transcriptSegments.map(\.id), [word.id])
        track.health = health
        capture.stopResult = .init(tracks: [track], stoppedAt: session.startedAt.addingTimeInterval(10))
        await coordinator.shutdownForTermination()
        let stopped = try await disk.load(id: session.id)
        XCTAssertEqual(stopped?.audioTracks.first?.health, try self.sessionManifestRoundTrip(health))
        let savedAfterStop = await store.snapshots.count
        capture.emit(.trackHealth(trackID: track.id, health: .waiting))
        await self.drainCaptureEvents()
        let savedAfterStaleTick = await store.snapshots.count
        XCTAssertEqual(savedAfterStaleTick, savedAfterStop, "A retired capture generation cannot enqueue health")
    }

    func testHealthStatusDetailAndSilenceRecoveryRemainDurableAcrossTracks() async throws {
        let directory = self.makeTempDirectory(), disk = MeetingSessionStore(rootDirectory: directory)
        let store = GatedHealthPersistenceStore(inner: disk), capture = StubCaptureController()
        var microphone = self.makeMicrophoneTrack(chunks: []), application = self.makeMicrophoneTrack(chunks: [])
        microphone.health.status = .healthy; microphone.health.silentForSeconds = 0
        application.kind = .applicationAudio; application.health.status = .healthy; application.health.silentForSeconds = 0
        capture.startResult = .init(tracks: [microphone, application], firstPresentationTime: nil)
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture,
            processing: StubProcessingController(), audioArbiter: StubArbiter())
        self.addTeardownBlock { @MainActor in
            await coordinator.shutdownForTermination()
            try? FileManager.default.removeItem(at: directory)
        }
        var configuration = self.makeConfiguration()
        configuration.mode = .onlineCall
        configuration.application = .init(bundleIdentifier: "synthetic.call", displayName: "Synthetic call")
        let session = try await coordinator.startRecording(configuration: configuration)
        // The silence watchdog waits for a known unmuted microphone in an online call.
        capture.emit(.microphoneMuteStateChanged(.unmuted))
        await self.drainCaptureEvents()
        var silent = application.health; silent.silentForSeconds = 100
        capture.emit(.trackHealth(trackID: application.id, health: silent))
        await self.drainCaptureEvents()
        try await store.waitForSnapshotCount(2)
        let degraded = try await disk.load(id: session.id)
        XCTAssertEqual(degraded?.state, .recordingDegraded)
        XCTAssertEqual(degraded?.audioTracks.first(where: { $0.id == application.id })?.health.status, .degraded)
        XCTAssertNotNil(degraded?.audioTracks.first(where: { $0.id == application.id })?.health.detail)
        capture.emit(.trackHealth(trackID: application.id, health: application.health))
        await self.drainCaptureEvents()
        try await store.waitForSnapshotCount(3)
        let recovered = try await disk.load(id: session.id)
        XCTAssertEqual(recovered?.state, .recording)
        XCTAssertEqual(recovered?.audioTracks.first(where: { $0.id == application.id })?.health.status, .healthy)
        XCTAssertNil(recovered?.audioTracks.first(where: { $0.id == application.id })?.health.detail)
        var detail = microphone.health; detail.detail = "Synthetic route observation"
        capture.emit(.trackHealth(trackID: microphone.id, health: detail))
        await self.drainCaptureEvents()
        try await store.waitForSnapshotCount(4)
        let detailed = try await disk.load(id: session.id)
        XCTAssertEqual(detailed?.audioTracks.first(where: { $0.id == microphone.id })?.health.detail, detail.detail,
            "A detail-only change is durable even when status and recording state stay healthy")
        detail.droppedSampleCount = 1
        capture.emit(.trackHealth(trackID: microphone.id, health: detail))
        await self.drainCaptureEvents()
        try await store.waitForSnapshotCount(5)
        let dropped = try await disk.load(id: session.id)
        XCTAssertEqual(dropped?.audioTracks.first(where: { $0.id == microphone.id })?.health.droppedSampleCount, 1,
            "A counter-only change is durable even when health status and detail do not change")
        XCTAssertEqual(dropped?.audioTracks.first(where: { $0.id == microphone.id })?.health.status, .healthy)
        XCTAssertEqual(dropped?.audioTracks.first(where: { $0.id == microphone.id })?.health.detail, detail.detail)
    }

    func testVoiceProcessingFallbackDoesNotDegradeHealthyRecording() async throws {
        for deliverDuringStart in [false, true] {
            let dir = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MeetingSessionStore(rootDirectory: dir)
            let capture = StubCaptureController()
            var microphone = self.makeMicrophoneTrack(chunks: [])
            microphone.health.status = .healthy
            var applicationAudio = self.makeMicrophoneTrack(chunks: [])
            applicationAudio.kind = .applicationAudio
            applicationAudio.health.status = .healthy
            capture.startResult = MeetingCaptureStartResult(tracks: [microphone, applicationAudio], firstPresentationTime: nil)
            let fallback = MeetingCaptureEvent.interrupted(kind: .voiceProcessingDeclined, trackID: nil, detail: "The output device is Bluetooth.")
            if deliverDuringStart { capture.startupEvents = [fallback] }
            capture.onStart = { @MainActor in await self.drainCaptureEvents() }
            let coordinator = MeetingSessionCoordinator(
                store: store, capture: capture, processing: StubProcessingController(), audioArbiter: StubArbiter()
            )
            var configuration = self.makeConfiguration()
            configuration.mode = .onlineCall
            configuration.application = MeetingApplicationIdentity(bundleIdentifier: "us.zoom.xos", displayName: "Zoom")

            let started = try await coordinator.startRecording(configuration: configuration)
            XCTAssertEqual(started.state, .recording)
            let persisted = try await store.load(id: started.id)
            XCTAssertEqual(persisted?.state, .recording)
            if !deliverDuringStart {
                capture.emit(fallback)
                await self.drainCaptureEvents()
            }
            XCTAssertEqual(coordinator.state, .recording(started.id), "Selecting a supported fallback is not a capture failure")
            XCTAssertEqual(coordinator.activeSession?.events.map(\.kind), [.voiceProcessingDeclined])
            capture.emit(.trackHealth(trackID: microphone.id, health: microphone.health))
            capture.emit(.trackHealth(trackID: applicationAudio.id, health: applicationAudio.health))
            await self.drainCaptureEvents()
            XCTAssertEqual(coordinator.state, .recording(started.id))
            XCTAssertEqual(coordinator.trackHealth[.microphone]?.status, .healthy)
            XCTAssertEqual(coordinator.trackHealth[.applicationAudio]?.status, .healthy)
            await coordinator.shutdownForTermination()
        }
    }

    func testWriterFailureDuringStartPreservesEventAndDegradedHealth() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let microphone = self.makeMicrophoneTrack(chunks: [])
        var degradedHealth = microphone.health
        degradedHealth.status = .degraded
        degradedHealth.detail = "Unsupported PCM format"
        // The snapshot can precede the writer failure while capture.start is still suspended.
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        capture.startupEvents = [
            .trackHealth(trackID: microphone.id, health: degradedHealth),
            .interrupted(kind: .writerFailure, trackID: microphone.id, detail: degradedHealth.detail),
        ]
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: capture, processing: StubProcessingController(), audioArbiter: StubArbiter()
        )
        capture.onStart = { @MainActor in
            for _ in 0..<100 {
                if coordinator.activeSession?.events.count == 1 { break }
                await Task.yield()
            }
            XCTAssertEqual(coordinator.activeSession?.events.count, 1, "Deliver the failure while capture.start is suspended")
        }
        let started = try await coordinator.startRecording(configuration: self.makeConfiguration())
        XCTAssertEqual(started.events.map(\.kind), [.writerFailure])
        XCTAssertEqual(started.audioTracks.first?.health.status, .degraded)
        XCTAssertEqual(coordinator.state, .recordingDegraded(started.id))
        XCTAssertEqual(coordinator.trackHealth[.microphone]?.status, .degraded)
        let persisted = try await store.load(id: started.id)
        XCTAssertEqual(persisted?.state, .recordingDegraded)
        XCTAssertEqual(persisted?.events.map(\.kind), [.writerFailure])
        XCTAssertEqual(persisted?.audioTracks.first?.health.status, .degraded)
        await coordinator.shutdownForTermination()
    }

    func testRecoveredWriterDuringStartKeepsHistoryWithoutDegradingRecording() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        var microphone = self.makeMicrophoneTrack(chunks: [])
        microphone.health.status = .healthy
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        capture.startupEvents = [
            .interrupted(kind: .writerFailure, trackID: microphone.id, detail: "Temporary writer failure"),
            .trackHealth(trackID: microphone.id, health: microphone.health),
        ]
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: capture, processing: StubProcessingController(), audioArbiter: StubArbiter()
        )
        capture.onStart = { @MainActor in
            for _ in 0..<100 {
                if coordinator.activeSession?.events.count == 1 { break }
                await Task.yield()
            }
            XCTAssertEqual(coordinator.activeSession?.events.count, 1)
        }

        let started = try await coordinator.startRecording(configuration: self.makeConfiguration())
        XCTAssertEqual(started.events.map(\.kind), [.writerFailure])
        XCTAssertEqual(started.state, .recording)
        XCTAssertEqual(coordinator.state, .recording(started.id))
        XCTAssertEqual(coordinator.trackHealth[.microphone]?.status, .healthy)
        let persisted = try await store.load(id: started.id)
        XCTAssertEqual(persisted?.state, .recording)
        XCTAssertEqual(persisted?.events.map(\.kind), [.writerFailure])
        await coordinator.shutdownForTermination()
    }

    func testStartupWriterFailureWithoutHealthyTrackRemainsDegraded() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let microphone = self.makeMicrophoneTrack(chunks: [])
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        capture.startupEvents = [
            .interrupted(kind: .writerFailure, trackID: microphone.id, detail: "No successful writes yet"),
        ]
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: capture, processing: StubProcessingController(), audioArbiter: StubArbiter()
        )
        capture.onStart = { @MainActor in
            for _ in 0..<100 {
                if coordinator.activeSession?.events.count == 1 { break }
                await Task.yield()
            }
            XCTAssertEqual(coordinator.activeSession?.events.count, 1)
        }

        let started = try await coordinator.startRecording(configuration: self.makeConfiguration())
        XCTAssertEqual(started.state, .recordingDegraded)
        XCTAssertEqual(coordinator.state, .recordingDegraded(started.id))
        let persisted = try await store.load(id: started.id)
        XCTAssertEqual(persisted?.state, .recordingDegraded)
        XCTAssertEqual(persisted?.events.map(\.kind), [.writerFailure])
        await coordinator.shutdownForTermination()
    }

    func testStaleStartupHealthDoesNotClearFailureAndLaterHealthCanRecover() async throws {
        for emitEarlierHealth in [false, true] {
            let dir = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MeetingSessionStore(rootDirectory: dir)
            let capture = StubCaptureController()
            var microphone = self.makeMicrophoneTrack(chunks: [])
            microphone.health.status = .healthy
            capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
            if emitEarlierHealth {
                capture.startupEvents.append(.trackHealth(trackID: microphone.id, health: microphone.health))
            }
            capture.startupEvents.append(.interrupted(kind: .writerFailure, trackID: microphone.id, detail: "New writer failure"))
            let coordinator = MeetingSessionCoordinator(
                store: store, capture: capture, processing: StubProcessingController(), audioArbiter: StubArbiter()
            )
            capture.onStart = { @MainActor in
                for _ in 0..<100 {
                    if coordinator.activeSession?.events.count == 1 { break }
                    await Task.yield()
                }
                XCTAssertEqual(coordinator.activeSession?.events.count, 1)
            }

            let started = try await coordinator.startRecording(configuration: self.makeConfiguration())
            XCTAssertEqual(started.state, .recordingDegraded, "An older healthy snapshot or event cannot prove recovery")
            XCTAssertEqual(coordinator.trackHealth[.microphone]?.status, .degraded)
            var degraded = microphone.health
            degraded.status = .degraded
            degraded.detail = "Delayed failure health"
            capture.emit(.trackHealth(trackID: microphone.id, health: degraded))
            for _ in 0..<100 {
                if coordinator.trackHealth[.microphone]?.detail == degraded.detail { break }
                await Task.yield()
            }
            XCTAssertEqual(coordinator.state, .recordingDegraded(started.id))
            capture.emit(.trackHealth(trackID: microphone.id, health: microphone.health))
            for _ in 0..<100 {
                if coordinator.state == .recording(started.id) { break }
                await Task.yield()
            }
            XCTAssertEqual(coordinator.state, .recording(started.id), "A later healthy callback resolves the startup failure")
            XCTAssertEqual(coordinator.activeSession?.events.map(\.kind), [.writerFailure])
            await coordinator.shutdownForTermination()
        }
    }

    func testStartupWriterRecoveryDoesNotClearAnotherInterruption() async throws {
        for (interruptDuringStart, sourceLost) in [(false, false), (true, false), (false, true), (true, true)] {
            let dir = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MeetingSessionStore(rootDirectory: dir)
            let capture = StubCaptureController()
            let microphone = self.makeMicrophoneTrack(chunks: [])
            capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
            capture.startupEvents = [.interrupted(kind: .writerFailure, trackID: microphone.id, detail: "Startup failure")]
            if sourceLost { capture.startupEvents.append(.interrupted(kind: .sourceLost, trackID: nil, detail: nil)) }
            let diskFull = MeetingCaptureEvent.interrupted(kind: .diskExhausted, trackID: nil, detail: "Disk full")
            if interruptDuringStart { capture.startupEvents.append(diskFull) }
            capture.onStart = { @MainActor in await self.drainCaptureEvents() }
            let coordinator = MeetingSessionCoordinator(
                store: store, capture: capture, processing: StubProcessingController(), audioArbiter: StubArbiter()
            )
            let started = try await coordinator.startRecording(configuration: self.makeConfiguration())
            if !interruptDuringStart {
                capture.emit(diskFull)
                await self.drainCaptureEvents()
            }
            XCTAssertEqual(coordinator.activeSession?.events.count, sourceLost ? 3 : 2)
            var healthy = microphone.health
            healthy.status = .healthy
            capture.emit(.trackHealth(trackID: microphone.id, health: healthy))
            await self.drainCaptureEvents()
            XCTAssertEqual(coordinator.trackHealth[.microphone]?.status, .healthy)
            XCTAssertEqual(coordinator.state, .recordingDegraded(started.id))
            if sourceLost {
                capture.emit(.interrupted(kind: .sourceRecovered, trackID: nil, detail: nil))
                await self.drainCaptureEvents()
                XCTAssertEqual(coordinator.state, .recordingDegraded(started.id), "Source recovery cannot clear a disk failure")
            }
            await coordinator.shutdownForTermination()
        }
    }

    func testStartupSourceLossAndWriterFailureRequireBothRecoveries() async throws {
        for (writerDuringStart, sourceDuringStart) in [(false, false), (true, false), (false, true), (true, true)] {
            for sourceRecoversFirst in [false, true] {
                let dir = self.makeTempDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MeetingSessionStore(rootDirectory: dir)
                let capture = StubCaptureController()
                var microphone = self.makeMicrophoneTrack(chunks: [])
                microphone.health.status = .healthy
                var applicationAudio = self.makeMicrophoneTrack(chunks: [])
                applicationAudio.kind = .applicationAudio
                applicationAudio.health.status = .healthy
                capture.startResult = MeetingCaptureStartResult(tracks: [microphone, applicationAudio], firstPresentationTime: nil)
                capture.startupEvents = [
                    .interrupted(kind: .writerFailure, trackID: microphone.id, detail: "Startup writer failure"),
                    .interrupted(kind: .sourceLost, trackID: nil, detail: "Application audio source lost"),
                ]
                let writerRecovery = MeetingCaptureEvent.trackHealth(trackID: microphone.id, health: microphone.health)
                let sourceRecovery = MeetingCaptureEvent.interrupted(kind: .sourceRecovered, trackID: nil, detail: nil)
                let recoveries: [(event: MeetingCaptureEvent, duringStart: Bool)] = sourceRecoversFirst
                    ? [(sourceRecovery, sourceDuringStart), (writerRecovery, writerDuringStart)]
                    : [(writerRecovery, writerDuringStart), (sourceRecovery, sourceDuringStart)]
                capture.startupEvents += recoveries.filter(\.duringStart).map(\.event)
                capture.onStart = { @MainActor in await self.drainCaptureEvents() }
                let coordinator = MeetingSessionCoordinator(
                    store: store, capture: capture, processing: StubProcessingController(), audioArbiter: StubArbiter()
                )

                var configuration = self.makeConfiguration()
                configuration.mode = .onlineCall
                configuration.application = MeetingApplicationIdentity(bundleIdentifier: "us.zoom.xos", displayName: "Zoom")
                let started = try await coordinator.startRecording(configuration: configuration)
                let expectedStart: MeetingSessionState = writerDuringStart && sourceDuringStart ? .recording : .recordingDegraded
                XCTAssertEqual(started.state, expectedStart)
                let persisted = try await store.load(id: started.id)
                XCTAssertEqual(persisted?.state, expectedStart)
                if !writerDuringStart {
                    var degraded = microphone.health
                    degraded.status = .degraded
                    capture.emit(.trackHealth(trackID: microphone.id, health: degraded))
                    await self.drainCaptureEvents()
                    XCTAssertEqual(coordinator.state, .recordingDegraded(started.id))
                }
                let pendingRecoveries = recoveries.filter { !$0.duringStart }
                for (index, recovery) in pendingRecoveries.enumerated() {
                    capture.emit(recovery.event)
                    await self.drainCaptureEvents()
                    let expected: MeetingCoordinatorState = index == pendingRecoveries.count - 1
                        ? .recording(started.id) : .recordingDegraded(started.id)
                    XCTAssertEqual(coordinator.state, expected, "Both the writer and the lost source must recover")
                }
                XCTAssertEqual(coordinator.state, .recording(started.id))
                XCTAssertEqual(coordinator.activeSession?.events.map(\.kind), [.writerFailure, .sourceLost, .sourceRecovered])
                await coordinator.shutdownForTermination()
            }
        }
    }

    func testSourceRecoveryPreservesSilenceWatchdogRecovery() async throws {
        for sourceLostFirst in [false, true] {
            for sourceRecoversFirst in [false, true] {
                let dir = self.makeTempDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let capture = StubCaptureController()
                var microphone = self.makeMicrophoneTrack(chunks: [])
                microphone.health.status = .healthy
                microphone.health.silentForSeconds = 0
                var applicationAudio = self.makeMicrophoneTrack(chunks: [])
                applicationAudio.kind = .applicationAudio
                applicationAudio.health.status = .healthy
                applicationAudio.health.silentForSeconds = 0
                capture.startResult = MeetingCaptureStartResult(tracks: [microphone, applicationAudio], firstPresentationTime: nil)
                let coordinator = MeetingSessionCoordinator(
                    store: MeetingSessionStore(rootDirectory: dir),
                    capture: capture,
                    processing: StubProcessingController(),
                    audioArbiter: StubArbiter()
                )
                var configuration = self.makeConfiguration()
                configuration.mode = .onlineCall
                configuration.application = MeetingApplicationIdentity(bundleIdentifier: "us.zoom.xos", displayName: "Zoom")
                let started = try await coordinator.startRecording(configuration: configuration)
                // The silence watchdog waits for a known unmuted microphone in an online call.
                capture.emit(.microphoneMuteStateChanged(.unmuted))
                await self.drainCaptureEvents()
                var silentHealth = applicationAudio.health
                silentHealth.silentForSeconds = 100
                let silence = MeetingCaptureEvent.trackHealth(trackID: applicationAudio.id, health: silentHealth)
                let sourceLoss = MeetingCaptureEvent.interrupted(kind: .sourceLost, trackID: nil, detail: nil)
                for event in sourceLostFirst ? [sourceLoss, silence] : [silence, sourceLoss] {
                    capture.emit(event)
                    await self.drainCaptureEvents()
                    XCTAssertEqual(coordinator.state, .recordingDegraded(started.id))
                }
                XCTAssertEqual(coordinator.trackHealth[.applicationAudio]?.status, .degraded)
                let audioRecovery = MeetingCaptureEvent.trackHealth(trackID: applicationAudio.id, health: applicationAudio.health)
                let sourceRecovery = MeetingCaptureEvent.interrupted(kind: .sourceRecovered, trackID: nil, detail: nil)
                let recoveries = sourceRecoversFirst ? [sourceRecovery, audioRecovery] : [audioRecovery, sourceRecovery]
                capture.emit(recoveries[0])
                await self.drainCaptureEvents()
                XCTAssertEqual(coordinator.state, .recordingDegraded(started.id), "Both the source and captured audio must recover")
                capture.emit(recoveries[1])
                await self.drainCaptureEvents()
                XCTAssertEqual(coordinator.state, .recording(started.id))
                await coordinator.shutdownForTermination()
            }
        }
    }

    func testSilenceWatchdogStaysOffWhileTheMicrophoneIsMuted() async throws {
        for muteState in [MeetingMicrophoneMuteState.muted, .manuallyMuted] {
            let dir = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let capture = StubCaptureController()
            var microphone = self.makeMicrophoneTrack(chunks: [])
            microphone.health.status = .healthy
            microphone.health.silentForSeconds = 0
            var applicationAudio = self.makeMicrophoneTrack(chunks: [])
            applicationAudio.kind = .applicationAudio
            applicationAudio.health.status = .healthy
            applicationAudio.health.silentForSeconds = 0
            capture.startResult = MeetingCaptureStartResult(tracks: [microphone, applicationAudio], firstPresentationTime: nil)
            let coordinator = MeetingSessionCoordinator(
                store: MeetingSessionStore(rootDirectory: dir),
                capture: capture,
                processing: StubProcessingController(),
                audioArbiter: StubArbiter()
            )
            var configuration = self.makeConfiguration()
            configuration.mode = .onlineCall
            configuration.application = MeetingApplicationIdentity(bundleIdentifier: "us.zoom.xos", displayName: "Zoom")
            let started = try await coordinator.startRecording(configuration: configuration)
            capture.emit(.microphoneMuteStateChanged(muteState))
            await self.drainCaptureEvents()
            var silentHealth = applicationAudio.health
            silentHealth.silentForSeconds = 100
            capture.emit(.trackHealth(trackID: applicationAudio.id, health: silentHealth))
            await self.drainCaptureEvents()
            XCTAssertEqual(coordinator.state, .recording(started.id), "\(muteState)")
            XCTAssertEqual(coordinator.trackHealth[.applicationAudio]?.status, .healthy, "\(muteState)")
            await coordinator.shutdownForTermination()
        }
    }

    private func drainCaptureEvents() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    func testCaptureStartFailurePersistsStartupWriterEvent() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let trackID = UUID()
        capture.startError = MeetingCaptureError.captureStartFailed("Capture could not finish starting")
        capture.startupEvents = [
            .interrupted(kind: .writerFailure, trackID: trackID, detail: "Unsupported PCM format"),
        ]
        var acceptedStarts = 0
        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: capture,
            processing: StubProcessingController(),
            audioArbiter: StubArbiter(),
            onRecordingStarted: { acceptedStarts += 1 }
        )
        capture.onStart = { @MainActor in
            for _ in 0..<100 {
                if coordinator.activeSession?.events.count == 1 { break }
                await Task.yield()
            }
            XCTAssertEqual(coordinator.activeSession?.events.count, 1)
        }

        do {
            _ = try await coordinator.startRecording(configuration: self.makeConfiguration())
            XCTFail("Expected capture startup to fail")
        } catch let error as MeetingCaptureError {
            guard case .captureStartFailed = error else { return XCTFail("Unexpected capture error: \(error)") }
        }
        let sessions = try await store.loadAll()
        XCTAssertEqual(sessions.count, 1)
        let failed = try XCTUnwrap(sessions.first)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.events.map(\.kind), [.writerFailure])
        XCTAssertEqual(failed.events.first?.trackID, trackID)
        XCTAssertEqual(failed.events.first?.detail, "Unsupported PCM format")
        XCTAssertEqual(failed.failures.last?.domain, .capture)
        XCTAssertNil(coordinator.activeSession)
        XCTAssertEqual(acceptedStarts, 0)
    }

    func testCancellationBeforeCaptureStartIsAcceptedDoesNotNotifyObserver() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "CancelledMeetingStart.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults, initializeDesktop: false)
        settings.fluidMeetEnabled = true
        let capture = StubCaptureController()
        let captureReached = self.expectation(description: "capture start is pending")
        let releaseStart = PermissionPreflightGate()
        capture.onStart = {
            captureReached.fulfill()
            await releaseStart.wait()
        }
        var acceptedStarts = 0
        let coordinator = MeetingSessionCoordinator(
            store: MeetingSessionStore(rootDirectory: dir),
            capture: capture,
            processing: StubProcessingController(),
            audioArbiter: StubArbiter(),
            settings: settings,
            onRecordingStarted: { acceptedStarts += 1 }
        )

        var configuration = self.makeConfiguration()
        configuration.languageCode = "es"
        configuration.speakerLabelsEnabled = false
        let start = Task { try await coordinator.startRecording(configuration: configuration) }
        await self.fulfillment(of: [captureReached], timeout: 2)
        XCTAssertEqual(acceptedStarts, 0)
        start.cancel()
        await releaseStart.open()
        do {
            _ = try await start.value
            XCTFail("Expected the cancelled start to throw")
        } catch is CancellationError {}

        XCTAssertEqual(capture.startCount, 1)
        XCTAssertEqual(capture.stopCount, 1)
        XCTAssertEqual(acceptedStarts, 0)
    }

    func testPersistenceCoalescesSlowStoreAndFlushesNewestSnapshot() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let realStore = MeetingSessionStore(rootDirectory: dir)
        let recorder = EventRecorder()
        let store = GatedThrowingSaveStore(inner: realStore, recorder: recorder)
        let queue = MeetingSessionPersistenceQueue(store: store)
        var session = self.makeSession(state: .recording, audioTracks: [self.makeMicrophoneTrack(chunks: [])])
        session.events.append(MeetingSessionEvent(id: UUID(), occurredAt: Date(), kind: .writerFailure, trackID: nil, detail: "First failure"))
        await store.closeGate()
        queue.enqueue(session)
        for _ in 0..<100 {
            if await recorder.events.contains("store.save.start") { break }
            await Task.yield()
        }
        let started = await recorder.events.contains("store.save.start")
        XCTAssertTrue(started, "The first snapshot must be in flight before the burst")
        for index in 1..<1000 {
            session.events.append(MeetingSessionEvent(id: UUID(), occurredAt: Date(), kind: .writerFailure, trackID: nil, detail: "Failure \(index)"))
            queue.enqueue(session)
        }
        let firstFlush = Task { await queue.flush() }
        let secondFlush = Task { await queue.flush() }
        await store.openGate()
        await firstFlush.value
        await secondFlush.value

        let savedCounts = await store.savedEventCounts
        XCTAssertEqual(savedCounts, [1, 1000], "Slow storage must not save or retain every intermediate snapshot")
        let persisted = try await store.load(id: session.id)
        XCTAssertEqual(persisted?.events.map(\.id), session.events.map(\.id))
        XCTAssertEqual(persisted?.events.last?.detail, session.events.last?.detail)

        // A direct terminal save after flush must never be overwritten by an older queued state.
        session.state = .interrupted
        session.endedAt = Date()
        try await store.save(session)
        await queue.flush()
        let terminal = try await store.load(id: session.id)
        XCTAssertEqual(terminal?.state, .interrupted)

        session.title = "Worker restarted"
        queue.enqueue(session)
        await queue.flush()
        let restarted = try await store.load(id: session.id)
        XCTAssertEqual(restarted?.title, "Worker restarted")
    }

    func testPersistenceKeepsLatestSnapshotForEachSession() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let recorder = EventRecorder()
        let store = GatedThrowingSaveStore(inner: MeetingSessionStore(rootDirectory: dir), recorder: recorder)
        let queue = MeetingSessionPersistenceQueue(store: store)
        var previous = self.makeSession(state: .interrupted, endedAt: Date(), audioTracks: [self.makeMicrophoneTrack(chunks: [])])
        var current = self.makeSession(state: .recording, audioTracks: [self.makeMicrophoneTrack(chunks: [])])
        await store.closeGate()
        queue.enqueue(previous)
        for _ in 0..<100 {
            if await recorder.events.contains("store.save.start") { break }
            await Task.yield()
        }
        let started = await recorder.events.contains("store.save.start")
        XCTAssertTrue(started)
        queue.enqueue(current)
        previous.recoveryResolvedAt = Date()
        queue.enqueue(previous)
        current.title = "Newest recording snapshot"
        queue.enqueue(current)
        await store.openGate()
        await queue.flush()
        let persistedPrevious = try await store.load(id: previous.id)
        let persistedCurrent = try await store.load(id: current.id)
        XCTAssertNotNil(persistedPrevious?.recoveryResolvedAt)
        XCTAssertEqual(persistedCurrent?.title, current.title)
        let savedCounts = await store.savedEventCounts
        XCTAssertEqual(savedCounts.count, 3, "One in-flight save and one pending save per session")
    }

    func testPersistenceContinuesAfterSaveFailure() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let recorder = EventRecorder()
        let store = GatedThrowingSaveStore(inner: MeetingSessionStore(rootDirectory: dir), recorder: recorder)
        let queue = MeetingSessionPersistenceQueue(store: store)
        var session = self.makeSession(state: .recording, audioTracks: [self.makeMicrophoneTrack(chunks: [])])
        let nextSession = self.makeSession(state: .recording, audioTracks: [self.makeMicrophoneTrack(chunks: [])])
        await store.throwOnNextSave()
        queue.enqueue(session)
        queue.enqueue(nextSession)
        await queue.flush()
        let savedNext = try await store.load(id: nextSession.id)
        XCTAssertEqual(savedNext?.id, nextSession.id, "A failed save must not strand another pending session")
        session.title = "Recovered save"
        queue.enqueue(session)
        await queue.flush()
        let persisted = try await store.load(id: session.id)
        XCTAssertEqual(persisted?.title, session.title)
    }

    func testFileTranscriptRenamePreservesSourceAndSelection() throws {
        let suite = "FileRenameTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = FileTranscriptionHistoryStore(defaults: defaults)
        let result = TranscriptionResult(text: "Unchanged transcript", confidence: 0.9, duration: 12, processingTime: 1, fileName: "original.wav")
        store.addEntry(result)
        let original = try XCTUnwrap(store.selectedEntry)
        store.renameEntry(id: original.id, to: "  Weekly review  ")
        let renamed = try XCTUnwrap(store.selectedEntry)
        XCTAssertEqual(renamed.displayTitle, "Weekly review")
        XCTAssertEqual(renamed.fileName, "original.wav")
        XCTAssertEqual(renamed.text, original.text)
        XCTAssertEqual(renamed.speakerSegments, original.speakerSegments)
        XCTAssertEqual(renamed.toTranscriptionResult().fileName, original.fileName)
        XCTAssertEqual(renamed.timestamp, original.timestamp)
        XCTAssertEqual(renamed.searchRevision, 2)
        store.renameEntry(id: original.id, to: "  ")
        store.renameEntry(id: UUID(), to: "Missing")
        store.renameEntry(id: original.id, to: "Weekly review")
        XCTAssertEqual(store.selectedEntry, renamed)
        let reloaded = FileTranscriptionHistoryStore(defaults: defaults)
        XCTAssertEqual(reloaded.entries, [renamed])
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(renamed)) as? [String: Any])
        legacy.removeValue(forKey: "customTitle")
        legacy.removeValue(forKey: "searchRevision")
        let decoded = try JSONDecoder().decode(FileTranscriptionEntry.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(decoded.displayTitle, "original.wav")
    }

    func testFluidMeetSettingsOnlyShowSaveForEditsOrFirstRecordingSetup() {
        typealias Settings = MeetingRecordingSettings
        XCTAssertFalse(Settings.showsSaveActions(isFirstSetup: false, hasUnsavedChanges: false))
        XCTAssertTrue(Settings.showsSaveActions(isFirstSetup: true, hasUnsavedChanges: false))
        XCTAssertTrue(Settings.showsSaveActions(isFirstSetup: false, hasUnsavedChanges: true))
    }

    func testNotesSetupDraftDoesNotPersistDetectionChanges() {
        let native = SettingsStore.shared.meetingAutoDetectEnabled
        let browser = SettingsStore.shared.meetingAutoDetectBrowserEnabled
        let original = MeetingTranscriptionSetupDraft()
        var draft = original
        draft.autoDetectEnabled = !native
        draft.browserDetectionEnabled = !browser
        draft.title = "Unsaved meeting"
        XCTAssertEqual(SettingsStore.shared.meetingAutoDetectEnabled, native)
        XCTAssertEqual(SettingsStore.shared.meetingAutoDetectBrowserEnabled, browser)
        draft = original
        XCTAssertEqual(draft.autoDetectEnabled, native)
        XCTAssertEqual(draft.browserDetectionEnabled, browser)
        XCTAssertEqual(draft.title, original.title)
    }

    func testNotesCanvasStatesRenderWithoutInvokingActions() {
        let preferences = MeetingUIPreferences()
        var session = self.makeCorrectionSession(state: .completed).session
        session.title = "Design review"
        session.transcriptSegments[0].text = "The meeting workspace should keep recording sources visible and make the transcript easy to read."
        let live = MeetingLiveTranscriptSnapshot.empty.inserting(MeetingLiveUtterance(
            id: UUID(), speaker: .you, text: "Let's keep the important controls within reach.", start: 0, end: 4
        ))
        let states: [MeetingTranscriptionCanvasState] = [
            .setup(isStarting: false, recentSession: nil),
            .setup(isStarting: true, recentSession: nil),
            .recording(session: session, trackHealth: [:], liveTranscript: live),
            .stopping(session: session, trackHealth: [:], liveTranscript: live),
            .processing(session: session, stage: .pending),
            .processing(session: session, stage: .saving),
            .processing(session: session, stage: .identifyingSpeakers),
            .processing(session: session, stage: .transcribing),
            .processing(session: session, stage: .finalizing),
            .processing(session: session, stage: .completed),
            .result(session),
            .failed(session: session, message: "Transcription could not finish. Try again."),
            .failed(session: nil, message: "Choose an available microphone."),
        ]
        var actionCount = 0
        let action = { actionCount += 1 }
        for scheme in [ColorScheme.dark, .light] {
            for width in [CGFloat(375), 520, 1280, 2400] {
                for state in states {
                    let canvas = MeetingTranscriptionCanvas(
                        setupDraft: .constant(MeetingTranscriptionSetupDraft()),
                        state: state,
                        applications: [],
                        microphones: [],
                        readiness: .checking,
                        errorMessage: nil,
                        notes: self.makeUnsavedNotesModel(),
                        onStart: action,
                        onStop: action,
                        onRetrySession: { _ in action() },
                        onRevealAudio: { _ in action() },
                        onRecordAgain: { _ in action() },
                        onCopyTranscript: { _, _ in action(); return true },
                        onExportTranscript: { _, _, _ in action() },
                        onReassignSegments: { _, _, _ in action() },
                        onNameUnknownSegment: { _, _, _ in action() },
                        onUndoCorrection: { _ in action(); return false },
                        onRenameSession: { _, _ in action() },
                        onAssignSpeakers: { _, _ in action(); return nil },
                        canUndoCorrection: { _ in false },
                        isQuiescent: true,
                        onRepairSetup: action,
                        isRetrying: false,
                        onCloseSelection: action
                    )
                    .frame(width: width, height: 680)
                    .appTheme(.adaptive(accent: FluidBrandColors.blue, colorScheme: scheme))
                    .environment(\.colorScheme, scheme)
                    let host = NSHostingView(rootView: canvas)
                    let window = NSWindow(
                        contentRect: NSRect(x: 0, y: 0, width: width, height: 680),
                        styleMask: [.borderless],
                        backing: .buffered,
                        defer: false
                    )
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    window.contentView = host
                    host.layoutSubtreeIfNeeded()
                    host.displayIfNeeded()
                }
            }
        }
        XCTAssertEqual(actionCount, 0, "Rendering must not start capture, persist settings, export or modify a transcript")
        XCTAssertEqual(MeetingUIPreferences(), preferences, "Rendering must not change saved meeting or audio-device preferences")
    }

    func testMacRecoveryRestartDispatchesExistingActionOnlyForRetainedAudio() {
        var retained = self.makeSession(state: .interrupted, endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])])
        retained.audioStorageMode = .retainedFiles
        var restartedIDs: [MeetingSessionID] = []
        func canvas(_ session: MeetingSession, busy: Bool = false) -> MeetingFailureCanvas {
            MeetingFailureCanvas(session: session, message: "Synthetic failed checkpoint", isRetrying: busy,
                onRetrySession: { _ in XCTFail("Restart must not dispatch the resume callback") },
                onRestartSession: { restartedIDs.append($0.id) },
                onRevealAudio: { _ in XCTFail("Restart must not reveal or rewrite audio") },
                onRecordAgain: { _ in XCTFail("Restart must not start a new recording") }, onClose: nil,
                notes: self.makeUnsavedNotesModel())
        }
        let recovery = canvas(retained)
        XCTAssertTrue(recovery.canRestartProcessing)
        recovery.restartProcessing()
        XCTAssertEqual(restartedIDs, [retained.id])
        canvas(retained, busy: true).restartProcessing()
        XCTAssertEqual(restartedIDs, [retained.id], "An active operation disables restart dispatch")
        var strict = retained; strict.audioStorageMode = .memoryOnly
        XCTAssertFalse(canvas(strict).canRestartProcessing)
        canvas(strict).restartProcessing()
        var deleted = retained; deleted.retention.audioDeletedAt = Date()
        XCTAssertFalse(canvas(deleted).canRestartProcessing)
        canvas(deleted).restartProcessing()
        XCTAssertEqual(restartedIDs, [retained.id], "Missing or strict input never reaches the durable restart service")
    }

    func testRecoveryTranscriptAdmissionExcludesConcealedEmptyAndEchoOnlyMeetings() throws {
        let track = self.makeMicrophoneTrack(chunks: [])
        var session = self.makeSession(state: .failed, endedAt: Date(), audioTracks: [track])
        session.audioStorageMode = .memoryOnly
        XCTAssertNil(MeetingRecoveryTranscript(session: session))
        var segment = self.makeTranscriptSegment(sourceTrackID: track.id, speakerID: nil)
        segment.isLikelyEcho = true
        session.transcriptSegments = [segment]
        XCTAssertNil(MeetingRecoveryTranscript(session: session))
        segment.isLikelyEcho = false
        session.transcriptSegments = [segment]
        guard case let .failed(failed, _) = MeetingTranscriptionCanvasState.history(session) else {
            return XCTFail("Failed history entries must retain the recovery screen")
        }
        XCTAssertEqual(failed?.id, session.id)
        XCTAssertNotNil(MeetingRecoveryTranscript(session: session))

        session.requiresEncryptedPersistence = true
        session.profileOwnership = .init(profileID: "protected", issuer: nil, subject: nil,
            internalUserID: nil, organizationID: nil, workspaceID: nil)
        XCTAssertNil(MeetingRecoveryTranscript(session: session))
        session.profileOwnership = .guest
        XCTAssertNotNil(MeetingRecoveryTranscript(session: session), "Encrypted device guest history remains readable")

        guard case let .failed(_, message) = MeetingTranscriptionCanvasState.interrupted(session) else {
            return XCTFail("An interrupted meeting remains on the recovery screen")
        }
        XCTAssertEqual(message, "Recording was interrupted.", "A no-file recording interruption must not claim transcription or retryable audio")

        // Wording follows the title predicate: transcription only once a processing attempt exists.
        var transcribing = session
        transcribing.endedAt = Date()
        transcribing.processingAttempts = [MeetingProcessingAttempt(
            id: UUID(), startedAt: Date(), completedAt: nil, stage: .transcribing,
            pipelineVersion: MeetingProcessingPipeline.pipelineVersion, asrProvider: nil, asrModel: nil,
            diarizationModel: nil, lastCompletedTrackID: nil, errorCode: nil
        )]
        XCTAssertEqual(MeetingTranscriptionCanvasState.interruptedMessage(for: transcribing), "Transcription was interrupted.")
        XCTAssertEqual(MeetingTranscriptionCanvasState.interruptedMessage(for: nil), "Transcription was interrupted.")
        var emptyRows = session
        var blank = emptyRows.transcriptSegments[0]
        blank.text = "   "
        emptyRows.transcriptSegments = [blank]
        XCTAssertNil(MeetingRecoveryTranscript(session: emptyRows), "Blank segments must not show a saved-transcript header with no rows")
    }

    func testCompletedPartialHistoryShowsStoredWordsBeforeSpeakerGrouping() throws {
        let track = self.makeMicrophoneTrack(chunks: [])
        var session = self.makeSession(state: .completed, endedAt: Date(), audioTracks: [track])
        session.transcriptIsComplete = false
        var last = self.makeTranscriptSegment(sourceTrackID: track.id, speakerID: nil)
        last.start = .init(value: 39 * 60, timescale: 1)
        last.end = .init(value: 39 * 60 + 1, timescale: 1)
        let first = self.makeTranscriptSegment(sourceTrackID: track.id, speakerID: nil)
        var echo = self.makeTranscriptSegment(sourceTrackID: track.id, speakerID: nil)
        echo.isLikelyEcho = true
        session.transcriptSegments = [last, echo, first]
        guard case let .result(saved) = MeetingTranscriptionCanvasState.history(session) else {
            return XCTFail("A completed partial keeps its result screen after reopening")
        }
        let reader = try XCTUnwrap(MeetingStoredTranscriptRows(session: saved))
        XCTAssertEqual(reader.segments.map(\.id), [first.id, last.id])
        session.requiresEncryptedPersistence = true
        session.profileOwnership = .init(profileID: "concealed", issuer: nil, subject: nil, internalUserID: nil, organizationID: nil, workspaceID: nil)
        XCTAssertNil(MeetingStoredTranscriptRows(session: session))
    }

    func testRecoveryHistoryRestoresBeforeReadingPersistedTranscript() async throws {
        let directory = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingSessionStore(rootDirectory: directory)
        let track = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        var session = self.makeSession(state: .processing, endedAt: Date(), audioTracks: [track])
        session.transcriptIsComplete = false
        var saved = self.makeTranscriptSegment(sourceTrackID: track.id, speakerID: nil)
        saved.text = "Retained synthetic words"
        var echo = self.makeTranscriptSegment(sourceTrackID: track.id, speakerID: nil)
        echo.isLikelyEcho = true
        session.transcriptSegments = [saved, echo]
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)

        let reopened = MeetingSessionStore(rootDirectory: directory)
        let coordinator = MeetingSessionCoordinator(store: reopened, capture: StubCaptureController(),
            processing: StubProcessingController(), audioArbiter: StubArbiter())
        let history = MeetingHistorySnapshot { try await reopened.loadHistory() }
        await history.refresh(afterRestoring: coordinator)
        let restored = try XCTUnwrap(history.sessions.first { $0.id == session.id })
        XCTAssertEqual(coordinator.state, .interrupted(session.id))
        XCTAssertEqual(restored.state, .interrupted)
        guard case let .failed(selected, message) = MeetingTranscriptionCanvasState.history(restored) else {
            return XCTFail("Selecting a recovered record must show its saved text alongside recovery actions")
        }
        let canvas = MeetingFailureCanvas(session: selected, message: message, isRetrying: false,
            onRetrySession: { _ in XCTFail("Reading must not retry") }, onRestartSession: { _ in XCTFail("Reading must not restart") },
            onRevealAudio: { _ in XCTFail("Reading must not reveal audio") }, onRecordAgain: { _ in XCTFail("Reading must not record") },
            onClose: nil, notes: self.makeUnsavedNotesModel())
        XCTAssertTrue(canvas.canRestartProcessing)
        let reader = try XCTUnwrap(canvas.savedTranscript)
        let projection = try await MeetingResultTranscriptProjection.make(for: reader.session)
        XCTAssertEqual(projection.rows(matching: .init(reader.session), includeEchoes: false).map(\.paragraph.text), [saved.text])
        let persisted = try await reopened.load(id: session.id)
        XCTAssertEqual(persisted?.transcriptSegments, [saved, echo])
        XCTAssertEqual(persisted?.transcriptIsComplete, false)
    }

    func testRetainedRecoveryCanvasNativeVisuals() throws {
        guard let path = ProcessInfo.processInfo.environment["PICHI_RETAINED_RECOVERY_VISUAL_DIR"] else {
            throw XCTSkip("Opt-in native retained recovery visual check")
        }
        XCTAssertTrue(path.hasPrefix("/"), "The caller supplies an absolute ignored artifact directory")
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let previousLanguage = ProcessInfo.processInfo.environment["PICHI_INTERFACE_LANGUAGE"]
        defer {
            if let previousLanguage { setenv("PICHI_INTERFACE_LANGUAGE", previousLanguage, 1) }
            else { unsetenv("PICHI_INTERFACE_LANGUAGE") }
        }
        let preferences = MeetingUIPreferences()
        var session = self.makeSession(state: .interrupted, endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])])
        session.audioStorageMode = .retainedFiles
        session.title = "Retained meeting Ёё"
        session.failures = [.init(id: UUID(), occurredAt: Date(), domain: .processing,
            code: "syntheticCheckpointFailure", message: "Synthetic interrupted processing", recoverable: true)]
        try session.validateForPersistence()
        var actions = 0
        let cases: [(PichiInterfaceLanguage, ColorScheme)] = [(.english, .light), (.russian, .dark)]
        for (language, scheme) in cases {
            setenv("PICHI_INTERFACE_LANGUAGE", language.rawValue, 1)
            XCTAssertEqual(AppLocalization.language, language)
            let view = MeetingFailureCanvas(session: session,
                message: "The saved processing checkpoint is damaged. Keep the recording and restart processing.",
                isRetrying: false, onRetrySession: { _ in actions += 1 }, onRestartSession: { _ in actions += 1 },
                onRevealAudio: { _ in actions += 1 }, onRecordAgain: { _ in actions += 1 }, onClose: { actions += 1 },
                notes: self.makeUnsavedNotesModel())
                .padding(32)
                .frame(width: 760, height: 640, alignment: .topLeading)
                .appTheme(.adaptive(accent: FluidBrandColors.blue, colorScheme: scheme))
                .environment(\.colorScheme, scheme)
                .environment(\.locale, language.locale)
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 640),
                styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            host.appearance = window.appearance
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil); window.close() }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            XCTAssertGreaterThanOrEqual(bitmap.pixelsWide, 760)
            XCTAssertGreaterThanOrEqual(bitmap.pixelsHigh, 640)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 10_000, "The actual native canvas must produce a populated image")
            try png.write(to: output.appendingPathComponent("retained-recovery-\(language.rawValue)-\(scheme).png"))
        }
        XCTAssertEqual(actions, 0, "Rendering cannot retry, reset progress, reveal audio or begin recording")
        XCTAssertEqual(MeetingUIPreferences(), preferences, "Visual verification preserves meeting and audio preferences")
    }

    func testMeetingProcessingPresentationAlwaysHasOneActiveStep() {
        let stages: [MeetingProcessingStage] = [
            .pending,
            .saving,
            .identifyingSpeakers,
            .transcribing,
            .finalizing,
            .completed,
        ]
        var previousStepRank = 0
        for stage in stages {
            let presentation = MeetingProcessingPresentation(stage: stage)
            XCTAssertGreaterThanOrEqual(
                presentation.activeStep.rawValue,
                previousStepRank,
                "Active step must never move backward during \(stage.rawValue)"
            )
            previousStepRank = presentation.activeStep.rawValue

            let statuses = MeetingProcessingStep.allCases.map { presentation.status(for: $0) }
            XCTAssertEqual(
                statuses.filter { $0 == .active }.count,
                1,
                "Stage \(stage.rawValue) must always highlight exactly one active step"
            )
            for step in MeetingProcessingStep.allCases {
                let expected: MeetingProcessingStepStatus = if step.rawValue < presentation.activeStep.rawValue {
                    .completed
                } else if step == presentation.activeStep {
                    .active
                } else {
                    .pending
                }
                XCTAssertEqual(presentation.status(for: step), expected)
            }
        }
    }

    func testStopAndTranscribeEntersProcessingSavingBeforeBackendEmitsStage() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let microphone = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        let processing = GatedProcessingController()
        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: capture,
            processing: processing,
            audioArbiter: StubArbiter()
        )
        let started = try await coordinator.startRecording(configuration: self.makeConfiguration())
        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        let stopTask = Task { try await coordinator.stopAndTranscribe() }
        for _ in 0..<200 where !processing.didStart {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(processing.didStart)
        XCTAssertEqual(
            coordinator.state,
            .processing(started.id, .saving),
            "Stopping capture must immediately enter .processing(.saving) instead of lingering on .stopping"
        )
        processing.openGate()
        let finished = try await stopTask.value
        XCTAssertEqual(finished.state, .completed)
    }

    func testFluidMeetSetupReadinessStatesRenderWithoutSideEffects() throws {
        let preferences = MeetingUIPreferences()
        let actions = MeetingUIActionRecorder()
        let fixture = self.makeMeetingUISetupFixture()

        var waitingDraft = fixture.draft
        waitingDraft.selectedApplicationID = nil

        var microphoneDenied = fixture.readiness
        microphoneDenied.microphoneReady = false
        microphoneDenied.microphoneStatus = "Access denied"
        microphoneDenied.showMicrophoneSettingsAction = true
        microphoneDenied.blockingMessage = "Allow microphone access, then refresh sources."

        var meetingAudioDenied = fixture.readiness
        meetingAudioDenied.meetingAudioReady = false
        meetingAudioDenied.meetingAudioStatus = "Access required"
        meetingAudioDenied.showScreenRecordingSettingsAction = true
        meetingAudioDenied.blockingMessage = "Allow Screen & System Audio access, then refresh sources."

        var modelMissing = fixture.readiness
        modelMissing.modelReady = false
        modelMissing.modelStatus = "Load speaker model in Settings"
        modelMissing.blockingMessage = "Load the supplied speaker separation model in FluidMeet settings before recording."

        var inRoomDraft = fixture.draft
        inRoomDraft.mode = .inRoom
        inRoomDraft.selectedApplicationID = nil
        inRoomDraft.title = "In-room planning session"

        let scenarios: [(String, MeetingTranscriptionSetupDraft, MeetingSetupReadiness)] = [
            ("setup-ready", fixture.draft, fixture.readiness),
            ("setup-waiting", waitingDraft, fixture.readiness),
            ("setup-microphone-denied", fixture.draft, microphoneDenied),
            ("setup-meeting-audio-denied", fixture.draft, meetingAudioDenied),
            ("setup-model-missing", fixture.draft, modelMissing),
            ("setup-in-room", inRoomDraft, fixture.readiness),
        ]
        for (name, draft, readiness) in scenarios {
            for scheme in [ColorScheme.dark, .light] {
                for width in [CGFloat(520), 1000] {
                    try self.renderMeetingUI(
                        self.meetingUICanvas(draft: draft, readiness: readiness, fixture: fixture, actions: actions),
                        name: name,
                        width: width,
                        scheme: scheme
                    )
                }
            }
        }
        XCTAssertEqual(actions.count, 0, "Readiness rendering must not invoke actions or write the setup draft")
        XCTAssertEqual(MeetingUIPreferences(), preferences, "Readiness rendering must not persist settings or change audio routing")
    }

    func testMeetSummaryComingSoonRendersWithoutChangingPreferences() throws {
        let preferences = MeetingUIPreferences()
        for scheme in [ColorScheme.dark, .light] {
            for width in [CGFloat(520), 1000] {
                try self.renderMeetingUI(MeetingSummaryComingSoon(), name: "summary-coming-soon", width: width, scheme: scheme)
            }
        }
        XCTAssertEqual(MeetingUIPreferences(), preferences, "The planned summary feature must not change settings")
    }

    func testFluidMeetDocumentTabBaselineStaysHorizontalInBothStackAxes() throws {
        let preferences = MeetingUIPreferences()
        let actions = MeetingUIActionRecorder()
        let tabWidth: CGFloat = 420
        for scheme in [ColorScheme.dark, .light] {
            let base = AppTheme.adaptive(accent: FluidBrandColors.blue, colorScheme: scheme)
            var probeLook = base.look
            probeLook.divider = Color(red: 1, green: 0, blue: 1)
            // Distinct probe colors isolate geometry from text rasterization and native materials.
            let probeTheme = AppTheme(
                palette: AppTheme.Palette(
                    windowBackground: base.palette.windowBackground,
                    contentBackground: base.palette.contentBackground,
                    sidebarBackground: base.palette.sidebarBackground,
                    cardBackground: base.palette.cardBackground,
                    elevatedCardBackground: base.palette.elevatedCardBackground,
                    toolbarBackground: base.palette.toolbarBackground,
                    cardBorder: base.palette.cardBorder,
                    separator: Color(red: 1, green: 0, blue: 1),
                    primaryText: Color(red: 0, green: 1, blue: 1),
                    secondaryText: base.palette.secondaryText,
                    tertiaryText: base.palette.tertiaryText,
                    accent: base.palette.accent,
                    warning: base.palette.warning,
                    success: base.palette.success
                ),
                typography: base.typography,
                metrics: base.metrics,
                materials: base.materials,
                look: probeLook
            )
            for section in [MeetingDocumentSection.transcript, .summary] {
                for horizontal in [true, false] {
                    let tabs = MeetingDocumentTabs(selection: Binding(get: { section }, set: { _ in actions.record() }))
                        .frame(width: tabWidth)
                    let ancestor: AnyView
                    if horizontal {
                        ancestor = AnyView(HStack(spacing: 0) {
                            tabs
                            Color.clear.frame(width: 40, height: 64)
                        })
                    } else {
                        ancestor = AnyView(VStack(spacing: 0) {
                            tabs
                            Color.clear.frame(height: 24)
                        })
                    }
                    let context = "\(horizontal ? "hstack" : "vstack")-\(section)-\(scheme)"
                    let bitmap = try self.renderMeetingUI(
                        ancestor.appTheme(probeTheme),
                        name: "tabs-baseline-\(context)",
                        width: 500,
                        height: 140,
                        scheme: scheme
                    )
                    let scale = CGFloat(bitmap.pixelsWide) / 500
                    // Color-managed capture can shift RGB values; classify hue, not exact pixels.
                    let baseline = try XCTUnwrap(self.meetingUIPixelBounds(in: bitmap) { color, _ in
                        color.alphaComponent > 0.5 && min(color.redComponent, color.blueComponent) - color.greenComponent > 0.3
                    }, "\(context): the document baseline must render")
                    XCTAssertEqual(baseline.width / scale, tabWidth, accuracy: 2, "\(context): baseline must span both tabs, not turn vertical")
                    XCTAssertLessThanOrEqual(baseline.height / scale, 2, "\(context): baseline must stay one point tall, allowing pixel antialiasing")
                }
            }
        }
        XCTAssertEqual(actions.count, 0, "Layout must not select a document tab")
        XCTAssertEqual(MeetingUIPreferences(), preferences, "Tab layout must not change meeting or audio-device preferences")
    }

    func testFluidMeetHoverHighlightRespectsDisabledAndReducedMotionStates() throws {
        let preferences = MeetingUIPreferences()
        for scheme in [ColorScheme.dark, .light] {
            for enabled in [true, false] {
                for hovered in [true, false] {
                    for reducedMotion in [true, false] {
                        let highlight = MeetingHoverHighlight(isHovered: hovered, cornerRadius: 8, reduceMotion: reducedMotion)
                            .frame(width: 120, height: 36)
                            .disabled(!enabled)
                        let bitmap = try self.renderMeetingUI(
                            highlight,
                            name: "hover-\(enabled)-\(hovered)-\(reducedMotion)",
                            width: 160,
                            height: 80,
                            scheme: scheme
                        )
                        let bounds = self.meetingUIPixelBounds(in: bitmap) { color, _ in color.alphaComponent > 0.01 }
                        if enabled, hovered {
                            let visible = try XCTUnwrap(bounds, "Enabled hover must provide feedback even with Reduce Motion")
                            let scale = CGFloat(bitmap.pixelsWide) / 160
                            XCTAssertEqual(visible.width / scale, 120, accuracy: 1, "Hover must not expand the control")
                            XCTAssertEqual(visible.height / scale, 36, accuracy: 1, "Hover must not change control height")
                        } else {
                            XCTAssertNil(bounds, "Idle and disabled controls must not show a hover highlight")
                        }
                    }
                }
            }
        }
        XCTAssertEqual(MeetingUIPreferences(), preferences, "Hover rendering must not change settings or audio routing")
    }

    func testFluidMeetSettingsSectionsRenderWithoutSideEffects() throws {
        let preferences = MeetingUIPreferences()
        let actions = MeetingUIActionRecorder()
        let fixture = self.makeMeetingUISetupFixture()
        let sheet = MeetingRecordingSettings(
            draft: Binding(get: { fixture.draft }, set: { _ in actions.record() }),
            retentionPolicy: Binding(get: { .days7 }, set: { _ in actions.record() }),
            applications: fixture.applications,
            microphones: fixture.microphones,
            readiness: fixture.readiness,
            isFirstSetup: false,
            onRefreshSources: { actions.record() },
            onOpenMicrophoneSettings: { actions.record() },
            onOpenScreenRecordingSettings: { actions.record() },
            onOpenVoiceEngine: { actions.record() },
            onCancel: { actions.record() },
            onSave: { actions.record(); return true }
        )
        for scheme in [ColorScheme.dark, .light] {
            try self.renderMeetingUI(sheet, name: "fluidmeet-settings", width: 570, height: 700, scheme: scheme)
        }
        XCTAssertEqual(actions.count, 0, "Opening settings sections must not save, request permissions, or write draft bindings")
        XCTAssertEqual(MeetingUIPreferences(), preferences, "Opening settings must not change retention, detection, or audio routing")
    }

    func testMeetingSourceMatchesCaptureModeWithoutChangingSession() throws {
        var configuration = self.makeConfiguration()
        for mode in MeetingCaptureMode.allCases {
            configuration.mode = mode
            configuration.application = mode == .onlineCall ? MeetingApplicationIdentity(bundleIdentifier: "us.zoom.xos", displayName: "Zoom") : nil
            let session = MeetingSession(configuration: configuration, startedAt: Date(), timebase: self.makeTimebase())
            let restored = try JSONDecoder().decode(MeetingSession.self, from: JSONEncoder().encode(session))
            let expected = switch mode {
            case .onlineCall: "Zoom"
            case .systemAudio: "Computer audio"
            case .inRoom: "In-room meeting"
            }
            XCTAssertEqual(session.captureSourceName, expected)
            XCTAssertEqual(restored.captureSourceName, expected)
            XCTAssertEqual(restored.mode, mode)
            XCTAssertEqual(restored.capturedApplication, configuration.application)
        }
    }

    func testFluidMeetCompletedActionErrorRendersWithoutSideEffects() throws {
        let preferences = MeetingUIPreferences()
        let actions = MeetingUIActionRecorder()
        let fixture = self.makeMeetingUISetupFixture()
        let session = self.makeCorrectionSession(state: .completed).session
        for scheme in [ColorScheme.dark, .light] {
            for width in [CGFloat(520), 1000] {
                let bitmaps = try [String?.none, "Export failed: the destination is read-only."].map { message in
                    try self.renderMeetingUI(
                        self.meetingUICanvas(
                            draft: fixture.draft,
                            readiness: fixture.readiness,
                            fixture: fixture,
                            actions: actions,
                            state: .result(session),
                            errorMessage: message
                        )
                        // The page paints the background, not the canvas.
                        .background((scheme == .dark ? AppTheme.Look.dark : .light).canvas),
                        name: message == nil ? "result-no-action-error" : "result-action-error",
                        width: width,
                        scheme: scheme
                    )
                }
                let scale = CGFloat(bitmaps[0].pixelsWide) / width
                let top = Int(100 * scale)
                var changedRows = 0
                for y in 0..<top {
                    let changed = (0..<bitmaps[0].pixelsWide).contains { x in
                        guard let before = bitmaps[0].colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                              let after = bitmaps[1].colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                        return abs(before.brightnessComponent - after.brightnessComponent) > 0.3
                    }
                    if changed { changedRows += 1 }
                }
                XCTAssertGreaterThan(CGFloat(changedRows) / scale, 8, "Completed actions must visibly report errors above the transcript")
            }
        }
        XCTAssertEqual(actions.count, 0, "Showing an action failure must not retry, export, or change the transcript")
        XCTAssertEqual(MeetingUIPreferences(), preferences, "Showing an action failure must not change recording settings")
    }

    func testFluidMeetLongTranscriptRendersWithoutSideEffects() throws {
        let preferences = MeetingUIPreferences()
        let actions = MeetingUIActionRecorder()
        let fixture = self.makeMeetingUISetupFixture()
        let session = self.makeLongMeetingUIResult()
        let echo = try XCTUnwrap(session.transcriptSegments.first(where: \.isEcho))
        let visibleText = MeetingTranscriptExporter.text(for: session)
        XCTAssertFalse(visibleText.contains(echo.text), "Probable echo is hidden from the default transcript output")
        XCTAssertTrue(MeetingTranscriptExporter.text(for: session, includeEchoes: true).contains(echo.text))
        XCTAssertTrue(visibleText.contains("Amelia Richardson"))
        XCTAssertTrue(visibleText.contains("Rafael Moreno"))
        let anonymous = try XCTUnwrap(session.transcriptSegments.first { !$0.isEcho && $0.speakerID == nil })
        // #115 (609e715e): the unresolved passage gets a reading participant. Amelia is the dominant anchored
        // participant of its source in the surrounding window, so it joins her turn instead of opening a
        // caption-less "[02:40]" paragraph. Its text stays complete and its canonical speaker stays unresolved.
        let previous = try XCTUnwrap(session.transcriptSegments.filter { !$0.isEcho && $0.start < anonymous.start }
            .max { $0.start < $1.start })
        XCTAssertEqual(previous.speakerID, session.speakers.first { $0.displayName == "Amelia Richardson" }?.id)
        let readingTimestamp = MeetingTranscriptExporter.timestampText(previous.start.seconds)
        XCTAssertTrue(
            visibleText.components(separatedBy: "\n\n")
                .contains("[\(readingTimestamp)] Amelia Richardson: \(previous.text) \(anonymous.text)"),
            "The complete unresolved passage reads under the continuing participant"
        )
        XCTAssertFalse(visibleText.contains("[02:40]"), "An unresolved passage no longer opens a caption-less paragraph")
        XCTAssertFalse(visibleText.contains("Unknown speaker"))
        for segment in session.transcriptSegments where !segment.isEcho {
            XCTAssertTrue(visibleText.contains(segment.text), "Reading captions must not remove any protected source text")
        }

        var echoOnly = session
        echoOnly.title = "Meeting with only probable echo remaining"
        echoOnly.transcriptSegments = [echo]
        XCTAssertTrue(MeetingTranscriptExporter.text(for: echoOnly).isEmpty)

        for (name, result) in [("result-long-conversation", session), ("result-echo-only", echoOnly)] {
            for scheme in [ColorScheme.dark, .light] {
                for width in [CGFloat(520), 1000] {
                    try self.renderMeetingUI(
                        self.meetingUICanvas(
                            draft: fixture.draft,
                            readiness: fixture.readiness,
                            fixture: fixture,
                            actions: actions,
                            state: .result(result)
                        ),
                        name: name,
                        width: width,
                        scheme: scheme
                    )
                }
            }
        }
        XCTAssertEqual(actions.count, 0, "Reading a long transcript must not start audio, export, or modify speakers and transcript text")
        XCTAssertEqual(MeetingUIPreferences(), preferences, "Transcript rendering must not change saved meeting settings or audio routing")
    }

    func testFluidMeetShortRecordingRendersWithoutSideEffects() throws {
        let preferences = MeetingUIPreferences()
        let actions = MeetingUIActionRecorder()
        let fixture = self.makeMeetingUISetupFixture()
        var session = self.makeLongMeetingUIResult()
        session.state = .recording
        session.startedAt = Date(timeIntervalSinceNow: -94)
        session.endedAt = nil
        session.transcriptSegments = []
        let state = MeetingTranscriptionCanvasState.recording(
            session: session,
            trackHealth: [.microphone: .waiting, .applicationAudio: .waiting],
            liveTranscript: .empty
        )
        for scheme in [ColorScheme.dark, .light] {
            try self.renderMeetingUI(
                self.meetingUICanvas(
                    draft: fixture.draft,
                    readiness: fixture.readiness,
                    fixture: fixture,
                    actions: actions,
                    state: state
                ),
                name: "recording-short-window",
                width: 520,
                height: 500,
                scheme: scheme
            )
        }
        XCTAssertEqual(actions.count, 0, "Rendering recording controls must not start or stop real audio capture")
        XCTAssertEqual(MeetingUIPreferences(), preferences, "Recording presentation must not change saved settings or audio routing")
    }

    func testFluidMeetDocumentTabsReserveTrailingHeightWithoutBaselineShift() {
        let theme = AppTheme.adaptive(accent: FluidBrandColors.blue, colorScheme: .dark)
        func measureHeight<V: View>(_ view: V, width: CGFloat) -> CGFloat {
            let host = NSHostingView(
                rootView: view
                    .frame(width: width)
                    .fixedSize(horizontal: false, vertical: true)
                    .appTheme(theme)
            )
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }

        for width in [CGFloat(520), 220] {
            let withoutTrailing = MeetingDocumentTabs(selection: .constant(.summary))
            let withTrailing = MeetingDocumentTabs(selection: .constant(.notes)) {
                FluidCopyButton(help: "Copy notes", quiet: true) { true }
            }
            XCTAssertEqual(
                measureHeight(withTrailing, width: width),
                measureHeight(withoutTrailing, width: width),
                accuracy: 0.5,
                "Trailing action must not shift tab bar height at width \(Int(width))"
            )
        }
    }

    // MARK: - Fixtures

    @MainActor
    private final class MeetingUIActionRecorder {
        var count = 0
        func record() {
            self.count += 1
        }
    }

    private struct MeetingUIPreferences: Equatable {
        let recording: MeetingRecordingDefaults
        let retention: MeetingAudioRetentionPolicy
        let nativeDetection: Bool
        let browserDetection: Bool
        let inputDeviceUID: String?
        let outputDeviceUID: String?

        @MainActor
        init() {
            let settings = SettingsStore.shared
            self.recording = settings.meetingRecordingDefaults
            self.retention = settings.meetingAudioRetentionPolicy
            self.nativeDetection = settings.meetingAutoDetectEnabled
            self.browserDetection = settings.meetingAutoDetectBrowserEnabled
            self.inputDeviceUID = settings.preferredInputDeviceUID
            self.outputDeviceUID = settings.preferredOutputDeviceUID
        }
    }

    private struct MeetingUISetupFixture {
        let draft: MeetingTranscriptionSetupDraft
        let applications: [MeetingApplicationOption]
        let microphones: [MeetingMicrophoneOption]
        let readiness: MeetingSetupReadiness
    }

    private func makeMeetingUISetupFixture() -> MeetingUISetupFixture {
        let application = MeetingApplicationOption(identity: MeetingApplicationIdentity(
            bundleIdentifier: "us.zoom.xos", processID: 42, displayName: "Zoom Workplace"
        ))
        let microphone = MeetingMicrophoneOption(identity: MeetingMicrophoneIdentity(
            captureDeviceID: "meeting-ui-fixture-microphone", displayName: "MacBook Pro Microphone"
        ))
        var draft = MeetingTranscriptionSetupDraft()
        draft.mode = .onlineCall
        draft.title = "Product design review and launch planning"
        draft.titleWasEdited = true
        draft.selectedApplicationID = application.id
        draft.usesAutomaticApplication = true
        draft.selectedMicrophoneID = microphone.id
        draft.autoDetectEnabled = true
        draft.browserDetectionEnabled = true
        return MeetingUISetupFixture(
            draft: draft,
            applications: [application],
            microphones: [microphone],
            readiness: MeetingSetupReadiness(
                isCheckingSources: false,
                meetingAudioStatus: "Ready",
                meetingAudioReady: true,
                microphoneStatus: "Ready",
                microphoneReady: true,
                modelStatus: "Speaker model installed",
                modelReady: true,
                storageStatus: "120 GB available",
                storageReady: true,
                activityStatus: "Ready",
                activityReady: true,
                showMicrophoneSettingsAction: false,
                showScreenRecordingSettingsAction: false,
                blockingMessage: nil
            )
        )
    }

    private func meetingUICanvas(
        draft: MeetingTranscriptionSetupDraft,
        readiness: MeetingSetupReadiness,
        fixture: MeetingUISetupFixture,
        actions: MeetingUIActionRecorder,
        state: MeetingTranscriptionCanvasState = .setup(isStarting: false, recentSession: nil),
        errorMessage: String? = nil
    ) -> some View {
        MeetingTranscriptionCanvas(
            setupDraft: Binding(get: { draft }, set: { _ in actions.record() }),
            state: state,
            applications: fixture.applications,
            microphones: fixture.microphones,
            readiness: readiness,
            errorMessage: errorMessage,
            notes: self.makeUnsavedNotesModel(),
            onStart: { actions.record() },
            onStop: { actions.record() },
            onRetrySession: { _ in actions.record() },
            onRevealAudio: { _ in actions.record() },
            onRecordAgain: { _ in actions.record() },
            onCopyTranscript: { _, _ in actions.record(); return true },
            onExportTranscript: { _, _, _ in actions.record() },
            onReassignSegments: { _, _, _ in actions.record() },
            onNameUnknownSegment: { _, _, _ in actions.record() },
            onUndoCorrection: { _ in actions.record(); return false },
            onRenameSession: { _, _ in actions.record() },
            onAssignSpeakers: { _, _ in actions.record(); return nil },
            canUndoCorrection: { _ in false },
            isQuiescent: true,
            onRepairSetup: { actions.record() },
            onEditSetup: { actions.record() },
            isRetrying: false,
            onCloseSelection: { actions.record() }
        )
    }

    private func makeLongMeetingUIResult() -> MeetingSession {
        var microphone = self.makeMicrophoneTrack(chunks: [])
        microphone.sourceDisplayName = "MacBook Pro Microphone"
        var application = self.makeMicrophoneTrack(chunks: [])
        application.kind = .applicationAudio
        application.sourceIdentifier = "us.zoom.xos"
        application.sourceDisplayName = "Zoom Workplace"
        let startedAt = Date(timeIntervalSince1970: 1_789_996_800)
        var session = self.makeSession(
            state: .completed,
            startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(32 * 60 + 18),
            audioTracks: [microphone, application]
        )
        session.title = "Product design review — simplifying the first meeting experience before our autumn launch"
        session.mode = .onlineCall
        session.capturedApplication = MeetingApplicationIdentity(bundleIdentifier: "us.zoom.xos", displayName: "Zoom Workplace")
        session.selectedMicrophone.displayName = microphone.sourceDisplayName
        session.transcriptTimeDomain = .meetingRelative
        session.transcriptIsComplete = true
        let local = self.makeSpeaker(name: "You", isLocalUser: true)
        let amelia = self.makeSpeaker(name: "Amelia Richardson", trackKind: .applicationAudio)
        let rafael = self.makeSpeaker(name: "Rafael Moreno", trackKind: .applicationAudio)
        session.speakers = [local, amelia, rafael]

        let turns: [(MeetingSessionSpeaker?, String)] = [
            (
                local,
                "Let's start with what someone needs in their first thirty seconds. They should know which meeting we are capturing, see that their microphone is ready, and find the recording control without having to read a settings page."
            ),
            (
                local,
                "Once a conversation has finished, the transcript should read like a document. Keep the title and date nearby, but let the words take up most of the space. We can move less common actions into the menu."
            ),
            (
                amelia,
                // Keep the exact fixture text or diagnostic output together for comparison.
                // swiftlint:disable:next line_length
                "I agree. In the interviews, people went back to a meeting because they remembered a decision, not because they wanted to inspect a recording. The first screen should help them recognize the conversation and pick up where they left off."
            ),
            (
                rafael,
                "The longer examples matter here. A one-line transcript looks fine in almost any layout. We need to see what happens with several speakers, names that wrap, and a paragraph that takes more than two lines on a small laptop."
            ),
            (
                amelia,
                "For speaker corrections, I would keep the name close to the passage. If I notice that the wrong person has been assigned, I should be able to fix it there and continue reading without losing my place."
            ),
            (
                nil,
                "Could we also make it clear when the recording contains an overlap that the model cannot confidently assign? An honest unknown label is more useful than attributing the statement to the wrong person."
            ),
            (
                local,
                // Keep the exact fixture text or diagnostic output together for comparison.
                // swiftlint:disable:next line_length
                "Yes. We should preserve uncertain attribution and avoid making the interface look more confident than the transcript is. The correction remains a deliberate action, and the original recording stays available until the retention policy removes it."
            ),
            (
                rafael,
                "For the launch review, I will test the smallest supported window and both appearances. I will also check a meeting that has no readable transcript, so the recovery action is still obvious when someone needs it."
            ),
            (
                amelia,
                "I'll collect three longer conversations for the design review. We should compare the same content each time, including one where the speaker names are much longer than the labels in our initial mockup."
            ),
            (
                local,
                "The next step is to review those examples together on Thursday. We can then decide whether the meeting list, transcript width, and primary actions feel consistent with the rest of the app."
            ),
        ]
        session.transcriptSegments = turns.enumerated().map { index, turn in
            let trackID = turn.0?.isLocalUser == true ? microphone.id : application.id
            var segment = self.makeTranscriptSegment(sourceTrackID: trackID, speakerID: turn.0?.id)
            segment.start = MeetingMediaTime(value: Int64(index * 32_000), timescale: 1000)
            segment.end = MeetingMediaTime(value: Int64(index * 32_000 + 27_000), timescale: 1000)
            segment.text = turn.1
            segment.attributionState = turn.0 == nil ? .unassigned : .assigned
            return segment
        }
        var echo = self.makeTranscriptSegment(sourceTrackID: microphone.id, speakerID: local.id)
        echo.start = MeetingMediaTime(value: 66_000, timescale: 1000)
        echo.end = MeetingMediaTime(value: 70_000, timescale: 1000)
        echo.text = "This repeated phrase was captured through the speakers and is marked as probable echo."
        echo.isLikelyEcho = true
        echo.attributionState = .assigned
        session.transcriptSegments.append(echo)
        return session
    }

    private func meetingUIPixelBounds(
        in bitmap: NSBitmapImageRep,
        matching predicate: (NSColor, Int) -> Bool
    ) -> CGRect? {
        var bounds: CGRect?
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), predicate(color, y) else { continue }
                let pixel = CGRect(x: x, y: y, width: 1, height: 1)
                bounds = bounds.map { $0.union(pixel) } ?? pixel
            }
        }
        return bounds
    }

    /// Rendering never edits notes, so a save is a test failure.
    private func makeUnsavedNotesModel() -> MeetingNotesModel {
        MeetingNotesModel { _, _ in
            XCTFail("Rendering must not save notes")
            throw CancellationError()
        }
    }

    @discardableResult
    private func renderMeetingUI<Content: View>(
        _ content: Content,
        name: String,
        width: CGFloat,
        height: CGFloat = 680,
        scheme: ColorScheme
    ) throws -> NSBitmapImageRep {
        let canvas = content
            .frame(width: width, height: height)
            .appTheme(.adaptive(accent: FluidBrandColors.blue, colorScheme: scheme))
            .environment(\.colorScheme, scheme)
        let host = NSHostingView(rootView: canvas)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        defer { window.close() }
        // AppKit-backed scroll views and native menus need hosting-view capture.
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds), "\(name) must render")
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    // Use the shared persistence codec without normalizing any expected field.
    // Exact source-value assertions separately guard against lossy codec changes.
    private func sessionManifestRoundTrip<Value: Codable>(_ value: Value) throws -> Value {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = MeetingSessionDateCodec.encodingStrategy
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = MeetingSessionDateCodec.decodingStrategy
        return try decoder.decode(Value.self, from: encoder.encode(value))
    }

    func makeTempDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingRecoveryTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func makeConfiguration(title: String = "Test") -> MeetingCaptureConfiguration {
        MeetingCaptureConfiguration(
            mode: .inRoom,
            title: title,
            microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")
        )
    }

    private func makeTimebase() -> MeetingTimebaseMetadata {
        MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
    }

    func testDefaultMeetingStoreIsIsolatedFromRealRecordingsInTestHost() async throws {
        let first = MeetingSessionStore()
        let second = MeetingSessionStore()
        let id = UUID()
        let firstDirectory = try await first.sessionDirectory(for: id)
        let secondDirectory = try await second.sessionDirectory(for: id)
        let temporaryDirectory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path + "/"
        XCTAssertTrue(firstDirectory.resolvingSymlinksInPath().path.hasPrefix(temporaryDirectory))
        XCTAssertTrue(firstDirectory.path.contains("FluidVoice-XCTest-"))
        XCTAssertEqual(firstDirectory, secondDirectory, "test-host views and coordinators share one isolated store")
        let explicitRoot = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: explicitRoot) }
        let explicit = MeetingSessionStore(rootDirectory: explicitRoot)
        let explicitDirectory = try await explicit.sessionDirectory(for: id)
        XCTAssertEqual(explicitDirectory, explicitRoot.appendingPathComponent(id.uuidString, isDirectory: true))
    }

    func testCoverageWarningUsesCurrentResultAndPreservesRealGaps() {
        var session = self.makeSession(state: .completed)
        let warning = MeetingSessionEvent(id: UUID(), occurredAt: Date(), kind: .transcriptCoverageIncomplete, trackID: nil, detail: "old result")
        session.events = [warning]
        XCTAssertTrue(session.hasIncompleteTranscriptCoverage, "legacy warnings remain visible")
        session.transcriptIsComplete = true
        XCTAssertFalse(session.hasIncompleteTranscriptCoverage, "old diagnostic events cannot override the latest verified result")
        session.transcriptIsComplete = false
        session.events = []
        XCTAssertTrue(session.hasIncompleteTranscriptCoverage, "quarantined text must warn even without a timed gap")
        session.transcriptIsComplete = nil
        for reason in [MeetingTranscriptCoverageGapReason.processingFailed, .providerTruncated, .missingOrUnreadableAudio, .inadmissibleCaptureEra] {
            session.transcriptCoverageGaps = [.init(trackID: UUID(), start: 0, end: 0.01, reason: reason)]
            XCTAssertTrue(session.hasIncompleteTranscriptCoverage, "short duration is not proof that a real loss is harmless")
        }
    }

    func testSuccessfulRetryClearsOldCoverageWarningButKeepsCaptureEvents() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var session = self.makeSession(state: .interrupted, endedAt: Date(), audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])])
        let captureEvent = MeetingSessionEvent(id: UUID(), occurredAt: Date(), kind: .microphoneDisconnected, trackID: nil, detail: "capture interruption")
        session.events = [captureEvent, MeetingSessionEvent(id: UUID(), occurredAt: Date(), kind: .transcriptCoverageIncomplete, trackID: nil, detail: "previous attempt")]
        try await store.create(session)
        let sessionDirectory = try await store.sessionDirectory(for: session.id)
        let audio = session.audioTracks[0].chunks[0].fileURL(relativeTo: sessionDirectory)
        try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
        let audioBytes = try self.writeExportTone(to: audio)
        session.audioTracks[0].chunks[0].byteCount = Int64(audioBytes.count)
        session.audioTracks[0].chunks[0].sha256 = try XCTUnwrap(MeetingChunkPathConfinement.sha256Hex(contentsOf: audio))
        XCTAssertEqual(try AVAudioFile(forReading: audio).length, 16_000)
        try await store.save(session)
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter())
        self.addTeardownBlock { @MainActor in await coordinator.shutdownForTermination() }
        await coordinator.ensureRestored()
        let result = try await coordinator.retryProcessing()
        XCTAssertFalse(result.hasIncompleteTranscriptCoverage)
        XCTAssertEqual(result.events.map(\.id), [captureEvent.id])
        let saved = try await store.load(id: session.id)
        XCTAssertEqual(saved?.hasIncompleteTranscriptCoverage, false)
        XCTAssertEqual(saved?.events.map(\.id), [captureEvent.id])
        XCTAssertEqual(saved?.audioTracks, session.audioTracks)
        XCTAssertEqual(try Data(contentsOf: audio), audioBytes)
        await coordinator.shutdownForTermination()
    }

    func testFailedRetryRetainsCoverageWarning() async throws {
        for error: Error in [CancellationError(), NSError(domain: "test", code: 1)] {
            let dir = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MeetingSessionStore(rootDirectory: dir)
            var session = self.makeSession(state: .interrupted, endedAt: Date(), audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])])
            let warning = MeetingSessionEvent(id: UUID(), occurredAt: Date(), kind: .transcriptCoverageIncomplete, trackID: nil, detail: "previous attempt")
            session.events = [warning]
            session.transcriptIsComplete = false
            try await store.create(session)
            let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(), processing: DiagnosticFailingProcessingController(error: error), audioArbiter: StubArbiter())
            await coordinator.ensureRestored()
            do {
                _ = try await coordinator.retryProcessing()
                XCTFail("Expected processing to fail")
            } catch {}
            let saved = try await store.load(id: session.id)
            XCTAssertEqual(saved?.hasIncompleteTranscriptCoverage, true)
            XCTAssertEqual(saved?.events.filter { $0.kind == .transcriptCoverageIncomplete }.map(\.id), [warning.id])
        }
    }

    func makeFinalizedChunk(
        sequence: Int = 0,
        path: String = "tracks/microphone/chunk_0.caf"
    ) -> MeetingAudioChunk {
        MeetingAudioChunk(
            id: UUID(),
            sequence: sequence,
            relativeFilePath: path,
            presentationStart: MeetingMediaTime(value: 0, timescale: 1000),
            presentationEnd: MeetingMediaTime(value: 1000, timescale: 1000),
            discontinuities: [],
            sha256: "abc123",
            byteCount: 128,
            finalizationState: .finalized
        )
    }

    /// A finalized chunk of a real recording has its file on disk, and the store checks chunk
    /// files when it restores a session. Fixtures that describe finalized audio write the files too.
    private func writeFinalizedChunkFiles(of session: MeetingSession, in store: MeetingSessionStore) async throws {
        try self.writeFinalizedChunkFiles(of: session, inSessionDirectory: try await store.sessionDirectory(for: session.id))
    }

    func writeFinalizedChunkFiles(of session: MeetingSession, inSessionDirectory sessionDirectory: URL) throws {
        for track in session.audioTracks {
            for chunk in track.chunks where chunk.finalizationState == .finalized {
                let fileURL = chunk.fileURL(relativeTo: sessionDirectory)
                guard !FileManager.default.fileExists(atPath: fileURL.path) else { continue }
                try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(repeating: 7, count: Int(max(chunk.byteCount, 1))).write(to: fileURL)
            }
        }
    }

    func makeMicrophoneTrack(chunks: [MeetingAudioChunk]) -> MeetingAudioTrack {
        MeetingAudioTrack(
            id: UUID(),
            kind: .microphone,
            sourceIdentifier: "mic-1",
            sourceDisplayName: "Mic",
            format: nil,
            timebase: self.makeTimebase(),
            health: .waiting,
            chunks: chunks
        )
    }

    private func makeSession(
        state: MeetingSessionState,
        startedAt: Date = Date(timeIntervalSinceNow: -3600),
        endedAt: Date? = nil,
        audioTracks: [MeetingAudioTrack] = [],
        failures: [MeetingSessionFailure] = [],
        processingAttempts: [MeetingProcessingAttempt] = [],
        recoveryResolvedAt: Date? = nil
    ) -> MeetingSession {
        var session = MeetingSession(configuration: self.makeConfiguration(), startedAt: startedAt, timebase: self.makeTimebase())
        session.state = state
        session.endedAt = endedAt
        session.audioTracks = audioTracks
        session.failures = failures
        session.processingAttempts = processingAttempts
        session.recoveryResolvedAt = recoveryResolvedAt
        session.updatedAt = startedAt
        return session
    }

    // MARK: - Transcript correction fixtures

    private func makeSpeaker(
        id: SessionSpeakerID = UUID(),
        name: String = "Speaker",
        trackKind: MeetingAudioTrackKind = .microphone,
        isLocalUser: Bool = false
    ) -> MeetingSessionSpeaker {
        MeetingSessionSpeaker(
            id: id,
            displayName: name,
            diarizationClusterID: nil,
            trackKind: trackKind,
            isLocalUser: isLocalUser,
            identityCandidates: []
        )
    }

    private func makeTranscriptSegment(
        sourceTrackID: MeetingAudioTrackID,
        speakerID: SessionSpeakerID?
    ) -> MeetingTranscriptSegment {
        MeetingTranscriptSegment(
            id: UUID(),
            start: MeetingMediaTime(value: 0, timescale: 1000),
            end: MeetingMediaTime(value: 1000, timescale: 1000),
            sourceTrackID: sourceTrackID,
            speakerID: speakerID,
            text: "Hello",
            revision: 1,
            status: .final,
            overlap: .none,
            completeness: .complete
        )
    }

    /// A session with two same-track, non-local speakers and one segment on the first speaker —
    /// enough to exercise rename/reassign/merge without tripping their guards.
    private func makeCorrectionSession(
        state: MeetingSessionState
    ) -> (session: MeetingSession, speakerA: SessionSpeakerID, speakerB: SessionSpeakerID, segmentID: MeetingTranscriptSegmentID) {
        let track = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        var session = self.makeSession(state: state, endedAt: Date(), audioTracks: [track])
        let speakerA = self.makeSpeaker(name: "Speaker A")
        let speakerB = self.makeSpeaker(name: "Speaker B")
        let segment = self.makeTranscriptSegment(sourceTrackID: track.id, speakerID: speakerA.id)
        session.speakers = [speakerA, speakerB]
        session.transcriptSegments = [segment]
        return (session, speakerA.id, speakerB.id, segment.id)
    }

    // MARK: - Catalog read failures

    func testCatalogThrowsWhenEveryManifestIsCorrupt() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeSession(state: .completed, audioTracks: [self.makeMicrophoneTrack(chunks: [])])
        try await store.create(session)
        let directory = try await store.sessionDirectory(for: session.id)
        let manifest = directory.appendingPathComponent("session.json")
        let corruptData = Data("{invalid session".utf8)
        try corruptData.write(to: manifest)

        let reads: [@Sendable () async throws -> [MeetingSession]] = [
            { try await store.loadHistory() },
            { try await store.loadAll() },
            { try await store.loadRecoverable() },
        ]
        for read in reads {
            do {
                _ = try await read()
                XCTFail("An unreadable catalog must not look like empty history")
            } catch {
                if case MeetingSessionStoreError.historyUnavailable = error {
                    XCTAssertEqual(error.localizedDescription, AppLocalization.text("Meeting history could not be loaded."))
                } else {
                    XCTFail("An unreadable catalog must report the generic history-unavailable error")
                }
            }
            XCTAssertEqual(try Data(contentsOf: manifest), corruptData)
        }
    }

    func testHistorySnapshotRetainsRowsWhenStoredManifestBecomesCorrupt() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeSession(state: .completed, audioTracks: [self.makeMicrophoneTrack(chunks: [])])
        try await store.create(session)
        let directory = try await store.sessionDirectory(for: session.id)
        let manifest = directory.appendingPathComponent("session.json")
        let originalData = try Data(contentsOf: manifest)
        let snapshot = MeetingHistorySnapshot { try await store.loadHistory() }
        await snapshot.refresh()
        XCTAssertEqual(snapshot.sessions.map(\.id), [session.id])
        let retainedSnapshot = snapshot.sessions

        let corruptData = Data("{invalid session".utf8)
        try corruptData.write(to: manifest)
        await snapshot.refresh()
        XCTAssertEqual(snapshot.sessions, retainedSnapshot, "A failed read must retain the entire last good snapshot")
        XCTAssertEqual(snapshot.errorMessage, AppLocalization.text("Meeting history could not be loaded."))
        XCTAssertTrue(snapshot.hasLoaded)
        XCTAssertEqual(try Data(contentsOf: manifest), corruptData)

        try originalData.write(to: manifest)
        await snapshot.refresh()
        XCTAssertEqual(snapshot.sessions.map(\.id), [session.id])
        XCTAssertNil(snapshot.errorMessage)
    }

    func testCatalogKeepsValidSessionsWhenAnotherManifestIsCorrupt() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let track = self.makeMicrophoneTrack(chunks: [])
        let older = self.makeSession(state: .completed, startedAt: Date(timeIntervalSince1970: 100), audioTracks: [track])
        let newer = self.makeSession(state: .completed, startedAt: Date(timeIntervalSince1970: 200), audioTracks: [track])
        let corrupt = self.makeSession(state: .completed, audioTracks: [track])
        for session in [older, newer, corrupt] {
            try await store.create(session)
        }
        let directory = try await store.sessionDirectory(for: corrupt.id)
        let manifest = directory.appendingPathComponent("session.json")
        let corruptData = Data("{invalid session".utf8)
        try corruptData.write(to: manifest)

        let history = try await store.loadHistory()
        let all = try await store.loadAll()
        XCTAssertEqual(history.map(\.id), [newer.id, older.id])
        XCTAssertEqual(all.map(\.id), [newer.id, older.id])
        XCTAssertEqual(try Data(contentsOf: manifest), corruptData)
    }

    func testCatalogWithStaleIndexAndMissingManifestsIsEmpty() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let track = self.makeMicrophoneTrack(chunks: [])
        let missingManifest = self.makeSession(state: .completed, audioTracks: [track])
        let missingDirectory = self.makeSession(state: .completed, audioTracks: [track])
        try await store.create(missingManifest)
        try await store.create(missingDirectory)
        let firstDirectory = try await store.sessionDirectory(for: missingManifest.id)
        let secondDirectory = try await store.sessionDirectory(for: missingDirectory.id)
        try FileManager.default.removeItem(at: firstDirectory.appendingPathComponent("session.json"))
        try FileManager.default.removeItem(at: secondDirectory)

        let history = try await store.loadHistory()
        let all = try await store.loadAll()
        XCTAssertTrue(history.isEmpty)
        XCTAssertTrue(all.isEmpty)
    }

    func testNewCatalogIsEmpty() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir.appendingPathComponent("Meetings", isDirectory: true))
        let history = try await store.loadHistory()
        let all = try await store.loadAll()
        XCTAssertTrue(history.isEmpty)
        XCTAssertTrue(all.isEmpty)
    }

    // MARK: - Test 1: loadRecoverable classification

    func testLoadRecoverableClassification() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)

        let track = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])

        let recording = self.makeSession(state: .recording, audioTracks: [track])
        let stopping = self.makeSession(state: .stopping, audioTracks: [track])
        let processing = self.makeSession(state: .processing, endedAt: Date(), audioTracks: [track])
        let interrupted = self.makeSession(state: .interrupted, endedAt: Date(), audioTracks: [track])
        let completed = self.makeSession(state: .completed, endedAt: Date(), audioTracks: [track])
        let recoverableFailed = self.makeSession(
            state: .failed,
            endedAt: Date(),
            audioTracks: [track],
            failures: [MeetingSessionFailure(id: UUID(), occurredAt: Date(), domain: .capture, code: "x", message: "m", recoverable: true)]
        )
        let unrecoverableFailed = self.makeSession(
            state: .failed,
            endedAt: Date(),
            audioTracks: [track],
            failures: [MeetingSessionFailure(id: UUID(), occurredAt: Date(), domain: .persistence, code: "x", message: "m", recoverable: false)]
        )
        let dismissedInterrupted = self.makeSession(
            state: .interrupted,
            endedAt: Date(),
            audioTracks: [track],
            recoveryResolvedAt: Date()
        )

        for session in [recording, stopping, processing, interrupted, completed, recoverableFailed, unrecoverableFailed, dismissedInterrupted] {
            do {
                try await store.create(session)
                try await self.writeFinalizedChunkFiles(of: session, in: store)
            } catch {
                XCTFail("create failed for state \(session.state): \(error)")
                throw error
            }
        }

        let recoverable = try await store.loadRecoverable()
        let ids = Set(recoverable.map(\.id))

        XCTAssertTrue(ids.contains(recording.id))
        XCTAssertTrue(ids.contains(stopping.id))
        XCTAssertTrue(ids.contains(processing.id))
        XCTAssertTrue(ids.contains(interrupted.id))
        XCTAssertTrue(ids.contains(recoverableFailed.id))
        XCTAssertFalse(ids.contains(completed.id))
        XCTAssertFalse(ids.contains(unrecoverableFailed.id))
        XCTAssertFalse(ids.contains(dismissedInterrupted.id))
    }

    // MARK: - Test 2: multi-session restore

    func testRecoveryInspectsFinalizedTrackMissingFromFailedSessionSnapshot() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeSession(
            state: .failed,
            endedAt: Date(),
            failures: [MeetingSessionFailure(
                id: UUID(),
                occurredAt: Date(),
                domain: .capture,
                code: "interrupted",
                message: "Interrupted",
                recoverable: true
            )]
        )
        try await store.create(session)
        let directory = try await store.sessionDirectory(for: session.id)
        let chunk = self.makeFinalizedChunk()
        let track = self.makeMicrophoneTrack(chunks: [chunk])
        let fileURL = chunk.fileURL(relativeTo: directory)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1, 2, 3, 4]).write(to: fileURL)
        try JSONEncoder().encode(track).write(to: fileURL.deletingLastPathComponent().appendingPathComponent("track.json"))

        let history = try await store.loadHistory()
        XCTAssertEqual(history.first?.audioTracks, [], "browsing does not reconcile crash-window audio")
        let recovered = try await store.loadRecoverable()
        XCTAssertEqual(recovered.map(\.id), [session.id])
        XCTAssertEqual(recovered.first?.audioTracks.first?.chunks.first?.byteCount, 4)
    }

    func testMultiSessionRestoreSelectsNewestViableAndDefersOthers() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)

        let now = Date()
        let track = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])

        let older = self.makeSession(
            state: .interrupted,
            startedAt: now.addingTimeInterval(-600),
            endedAt: now.addingTimeInterval(-590),
            audioTracks: [track]
        )
        let newer = self.makeSession(
            state: .recording,
            startedAt: now.addingTimeInterval(-60),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        let emptyPreparing = self.makeSession(state: .preparing, startedAt: now.addingTimeInterval(-30))

        for session in [older, newer, emptyPreparing] {
            try await store.create(session)
            try await self.writeFinalizedChunkFiles(of: session, in: store)
        }

        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: StubCaptureController(),
            processing: StubProcessingController(),
            audioArbiter: StubArbiter()
        )
        await coordinator.ensureRestored()

        XCTAssertEqual(coordinator.activeSession?.id, newer.id)
        XCTAssertEqual(coordinator.state, .interrupted(newer.id))

        let persistedOlder = try await store.load(id: older.id)
        XCTAssertEqual(persistedOlder?.state, .interrupted)
        XCTAssertTrue(persistedOlder?.processingAttempts.isEmpty == true)
        XCTAssertEqual(persistedOlder?.events.count, older.events.count)

        let persistedPreparing = try await store.load(id: emptyPreparing.id)
        XCTAssertEqual(persistedPreparing?.state, .failed)
        XCTAssertEqual(persistedPreparing?.failures.last?.recoverable, false)
        XCTAssertEqual(persistedPreparing?.audioTracks.isEmpty, true)

        // Idempotent within the same launch: a second ensureRestored is a no-op.
        await coordinator.ensureRestored()
        XCTAssertEqual(coordinator.activeSession?.id, newer.id)

        // Dismiss the active recovery and simulate the next launch with a fresh coordinator.
        try coordinator.resetForNewMeeting()
        for _ in 0..<100 {
            if let persisted = try await store.load(id: newer.id), persisted.recoveryResolvedAt != nil { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let coordinator2 = MeetingSessionCoordinator(
            store: store,
            capture: StubCaptureController(),
            processing: StubProcessingController(),
            audioArbiter: StubArbiter()
        )
        await coordinator2.ensureRestored()
        XCTAssertEqual(coordinator2.activeSession?.id, older.id)
        XCTAssertEqual(coordinator2.state, .interrupted(older.id))
    }

    // MARK: - Test 3: dismissal persists recoveryResolvedAt

    func testDismissalPersistsRecoveryResolvedAt() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)

        let track = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        let session = self.makeSession(state: .interrupted, endedAt: Date(), audioTracks: [track])
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)

        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: StubCaptureController(),
            processing: StubProcessingController(),
            audioArbiter: StubArbiter()
        )
        await coordinator.ensureRestored()
        XCTAssertEqual(coordinator.activeSession?.id, session.id)

        try coordinator.resetForNewMeeting()

        var persisted: MeetingSession?
        for _ in 0..<40 {
            persisted = try await store.load(id: session.id)
            if persisted?.recoveryResolvedAt != nil { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertNotNil(persisted?.recoveryResolvedAt)

        let coordinator2 = MeetingSessionCoordinator(
            store: store,
            capture: StubCaptureController(),
            processing: StubProcessingController(),
            audioArbiter: StubArbiter()
        )
        await coordinator2.ensureRestored()
        XCTAssertNil(coordinator2.activeSession)
        XCTAssertEqual(coordinator2.state, .idle)
    }

    // MARK: - Test 4: retry hygiene

    func testRetryProcessingClosesStaleAttemptAndRejectsWhileProcessing() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)

        let track = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        let staleAttempt = MeetingProcessingAttempt(
            id: UUID(),
            startedAt: Date().addingTimeInterval(-120),
            completedAt: nil,
            stage: .transcribing,
            pipelineVersion: MeetingProcessingPipeline.pipelineVersion,
            asrProvider: nil,
            asrModel: nil,
            diarizationModel: nil,
            lastCompletedTrackID: nil,
            errorCode: nil
        )
        let session = self.makeSession(
            state: .interrupted,
            endedAt: Date(),
            audioTracks: [track],
            processingAttempts: [staleAttempt]
        )
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)

        let processing = GatedProcessingController()
        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: StubCaptureController(),
            processing: processing,
            audioArbiter: StubArbiter()
        )
        await coordinator.ensureRestored()
        XCTAssertEqual(coordinator.activeSession?.processingAttempts.count, 1)

        let retryTask = Task { try await coordinator.retryProcessing() }

        for _ in 0..<40 {
            if case .processing = coordinator.state { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        guard case .processing = coordinator.state else {
            XCTFail("retryProcessing did not reach .processing state")
            return
        }

        let midFlightAttempts = coordinator.activeSession?.processingAttempts ?? []
        XCTAssertEqual(midFlightAttempts.count, 2)
        XCTAssertEqual(midFlightAttempts.filter { $0.completedAt == nil }.count, 1)
        XCTAssertNotNil(midFlightAttempts.first(where: { $0.id == staleAttempt.id })?.completedAt)

        do {
            _ = try await coordinator.retryProcessing()
            XCTFail("Expected retryProcessing to throw while already processing")
        } catch let error as MeetingCoordinatorError {
            guard case .activityInProgress = error else {
                XCTFail("Expected .activityInProgress, got \(error)")
                return
            }
        }

        processing.openGate()
        let finalSession = try await retryTask.value
        XCTAssertEqual(finalSession.state, .completed)
        XCTAssertEqual(finalSession.processingAttempts.count, 2)
        XCTAssertTrue(finalSession.processingAttempts.allSatisfy { $0.completedAt != nil })
    }

    // MARK: - Test 5: launch race

    func testStartRecordingAwaitsRestoreBeforeCapturing() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let realStore = MeetingSessionStore(rootDirectory: dir)
        let recorder = EventRecorder()
        let gatedStore = GatedRecoverableStore(inner: realStore, recorder: recorder)

        let capture = StubCaptureController()
        capture.startResult = MeetingCaptureStartResult(tracks: [self.makeMicrophoneTrack(chunks: [])], firstPresentationTime: nil)
        capture.onStart = { await recorder.record("capture.start") }

        let coordinator = MeetingSessionCoordinator(
            store: gatedStore,
            capture: capture,
            processing: StubProcessingController(),
            audioArbiter: StubArbiter()
        )

        let startTask = Task { try await coordinator.startRecording(configuration: self.makeConfiguration(title: "Race")) }

        for _ in 0..<40 {
            if await recorder.events.contains("restore.loadRecoverable.start") { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let eventsBeforeGate = await recorder.events
        XCTAssertTrue(eventsBeforeGate.contains("restore.loadRecoverable.start"))
        XCTAssertFalse(eventsBeforeGate.contains("capture.start"))

        await gatedStore.openGate()
        _ = try await startTask.value

        let finalEvents = await recorder.events
        guard let restoreIndex = finalEvents.firstIndex(of: "restore.loadRecoverable.start"),
              let captureIndex = finalEvents.firstIndex(of: "capture.start")
        else {
            XCTFail("Expected both restore and capture events to be recorded")
            return
        }
        XCTAssertLessThan(restoreIndex, captureIndex)
    }

    /// Upstream FluidVoice v1.6.13 inputs. Under the #157 contract a missing model no longer blocks a
    /// retained-audio recording: capture starts, speech is deferred and the start reservation is cleared.
    func testMissingModelBlocksCaptureAndClearsStartReservation() async throws {
        let settingsName = "MissingMeetingModel.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: settingsName))
        defer { defaults.removePersistentDomain(forName: settingsName) }
        let settings = SettingsStore(defaults: defaults)
        settings.selectedSpeechModel = .whisperTiny
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let capture = StubCaptureController()
        let microphone = self.makeMicrophoneTrack(chunks: [])
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        let recorder = EventRecorder()
        capture.onStart = { await recorder.record("capture.start") }
        let coordinator = MeetingSessionCoordinator(
            store: MeetingSessionStore(rootDirectory: dir),
            capture: capture,
            processing: StubProcessingController(),
            audioArbiter: StubArbiter(),
            settings: settings,
            validateRecordingModels: { throw MeetingModelInstaller.InstallError.wrongPackage }
        )
        self.addTeardownBlock { @MainActor in await coordinator.shutdownForTermination() }
        for attempt in 1...2 {
            let session = try await coordinator.startRecording(configuration: self.makeConfiguration(title: "Missing model"))
            // Both attempts must reach validation, not a stale recording-already-active gate.
            XCTAssertEqual(session.state, .recordingDegraded)
            XCTAssertFalse(coordinator.hasPendingStart)
            XCTAssertTrue(coordinator.isRecording)
            XCTAssertEqual(capture.startCount, attempt)
            capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: session.startedAt.addingTimeInterval(1))
            _ = try? await coordinator.stopAndTranscribe()
            XCTAssertFalse(coordinator.isRecording)
        }
        let events = await recorder.events
        XCTAssertEqual(events.filter { $0 == "capture.start" }.count, 2)
    }

    /// Pichi strict no-file variant of the upstream missing-model test: with no retained audio to
    /// recover, a missing model still blocks capture and clears the start reservation.
    func testMissingModelBlocksStrictMemoryOnlyCaptureAndClearsStartReservation() async throws {
        let settingsName = "MissingMeetingModelStrict.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: settingsName))
        defer { defaults.removePersistentDomain(forName: settingsName) }
        let settings = SettingsStore(defaults: defaults)
        settings.selectedSpeechModel = .whisperTiny
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let capture = StubCaptureController()
        let recorder = EventRecorder()
        capture.onStart = { await recorder.record("capture.start") }
        let coordinator = MeetingSessionCoordinator(
            store: MeetingSessionStore(rootDirectory: dir),
            capture: capture,
            processing: MemoryCheckpointProcessingController(),
            audioArbiter: StubArbiter(),
            settings: settings,
            validateRecordingModels: { throw MeetingModelInstaller.InstallError.wrongPackage },
            // Independent of whether this machine's test container happens to hold the Whisper Tiny file.
            registeredModelsExistOnDisk: { _ in false }
        )
        var strict = self.makeConfiguration(title: "Missing model")
        strict.audioStorageMode = .memoryOnly
        for _ in 0..<2 {
            do {
                _ = try await coordinator.startRecording(configuration: strict)
                XCTFail("Recording must not start without the required model")
            } catch is MeetingModelInstaller.InstallError {
                // Both attempts must reach validation, not a stale recording-already-active gate.
            }
            XCTAssertFalse(coordinator.hasPendingStart)
            XCTAssertFalse(coordinator.isRecording)
        }
        let events = await recorder.events
        XCTAssertFalse(events.contains("capture.start"))
    }

    /// File-backed audio is authoritative: a missing optional recognizer defers speech and never blocks capture.
    func testMissingModelDefersSpeechButKeepsRetainedCaptureAndClearsStartReservation() async throws {
        let settingsName = "MissingMeetingModelRetained.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: settingsName))
        defer { defaults.removePersistentDomain(forName: settingsName) }
        let settings = SettingsStore(defaults: defaults)
        settings.selectedSpeechModel = .whisperTiny
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let capture = StubCaptureController()
        let microphone = self.makeMicrophoneTrack(chunks: [])
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        let recorder = EventRecorder()
        capture.onStart = { await recorder.record("capture.start") }
        var validations = 0
        let arbiter = StubArbiter()
        let store = MeetingSessionStore(rootDirectory: dir)
        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: capture,
            processing: StubProcessingController(),
            audioArbiter: arbiter,
            settings: settings,
            validateRecordingModels: { validations += 1; throw MeetingModelInstaller.InstallError.wrongPackage },
            // Independent of whether this machine's test container happens to hold the Whisper Tiny file.
            registeredModelsExistOnDisk: { _ in false }
        )
        self.addTeardownBlock { @MainActor in await coordinator.shutdownForTermination() }
        for attempt in 1...2 {
            let session = try await coordinator.startRecording(configuration: self.makeConfiguration(title: "Missing model"))
            // Each attempt reaches validation, not a stale recording-already-active gate.
            XCTAssertEqual(validations, attempt)
            XCTAssertEqual(session.state, .recordingDegraded)
            XCTAssertTrue(session.events.contains { $0.kind == .liveTranscriptionDeferred })
            XCTAssertEqual(coordinator.state, .recordingDegraded(session.id))
            XCTAssertTrue(coordinator.isRecording)
            XCTAssertFalse(coordinator.hasPendingStart)
            XCTAssertEqual(capture.startCount, attempt)
            XCTAssertEqual(arbiter.acquireCount, attempt)
            XCTAssertEqual(arbiter.releaseCount, attempt - 1, "The lease stays owned while the recording runs")
            // The recorder finalized real audio for this attempt; its file is on disk like a real capture.
            let recorded = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
            var withAudio = session
            withAudio.audioTracks = [recorded]
            try self.writeFinalizedChunkFiles(of: withAudio, inSessionDirectory: try await store.sessionDirectory(for: session.id))
            capture.stopResult = MeetingCaptureStopResult(tracks: [recorded], stoppedAt: session.startedAt.addingTimeInterval(1))
            do { _ = try await coordinator.stopAndTranscribe(); XCTFail("An empty transcript must not be presented as ready") }
            catch MeetingCoordinatorError.retainedTranscriptionDeferred { }
            XCTAssertFalse(coordinator.isRecording)
            XCTAssertEqual(coordinator.activeSession?.state, .interrupted)
            XCTAssertEqual(coordinator.activeSession?.transcriptIsComplete, false)
            XCTAssertEqual(coordinator.activeSession?.hasRetryableAudio, true)
            XCTAssertEqual(arbiter.releaseCount, attempt)
        }
        let events = await recorder.events
        XCTAssertEqual(events.filter { $0 == "capture.start" }.count, 2)
    }

    func testLateLiveDeferralJoinsItsOwnerBeforeSavedAudioRecovery() async throws {
        let suite = "RetainedLateDeferral.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.selectedSpeechModel = .parakeetTDTv2
        settings.meetingTranscriptionBackendID = .productionDefault
        let directory = self.makeTempDirectory()
        let store = MeetingSessionStore(rootDirectory: directory)
        let capture = StubCaptureController(), processing = MemoryCheckpointProcessingController()
        let track = self.makeMicrophoneTrack(chunks: [])
        capture.startResult = .init(tracks: [track], firstPresentationTime: nil)
        let vadEntered = DispatchSemaphore(value: 0), releaseVAD = DispatchSemaphore(value: 0)
        let cancelEntered = PermissionPreflightGate(), releaseCancel = PermissionPreflightGate()
        processing.onCancel = {
            await cancelEntered.open()
            await releaseCancel.wait()
        }
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: processing,
            audioArbiter: StubArbiter(), speechActivityModel: {
                vadEntered.signal()
                _ = releaseVAD.wait(timeout: .now() + 10)
                throw CocoaError(.fileNoSuchFile)
            }, settings: settings, registeredModelsExistOnDisk: { _ in true })
        self.addTeardownBlock { @MainActor in
            releaseVAD.signal()
            await releaseCancel.open()
            await coordinator.shutdownForTermination()
            try? FileManager.default.removeItem(at: directory)
        }
        var configuration = self.makeConfiguration()
        configuration.audioStorageMode = .retainedFiles
        configuration.speakerProcessingMode = .streaming
        configuration.languageCode = "en"
        let session = try await coordinator.startRecording(configuration: configuration)
        XCTAssertEqual(vadEntered.wait(timeout: .now() + 2), .success)
        var finalized = track
        finalized.chunks = [self.makeFinalizedChunk()]
        var recording = session
        recording.audioTracks = [finalized]
        try await self.writeFinalizedChunkFiles(of: recording, in: store)
        capture.stopResult = .init(tracks: [finalized], stoppedAt: session.startedAt.addingTimeInterval(2))
        let stop = Task { try await coordinator.stopAndTranscribe() }
        for _ in 0..<500 {
            if !coordinator.pendingSpeech.isCapturing { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertFalse(coordinator.pendingSpeech.isCapturing, "Stop has taken ownership of pending speech teardown")
        capture.emit(.interrupted(kind: .liveTranscriptionDeferred, trackID: track.id, detail: nil))
        for _ in 0..<500 {
            if await cancelEntered.hasOpened() { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        let cancellationStarted = await cancelEntered.hasOpened()
        XCTAssertTrue(cancellationStarted)
        releaseVAD.signal()
        // Let the earlier joined teardown complete while the late cancellation stays parked.
        for _ in 0..<50 {
            if processing.processCount > 0 { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertEqual(processing.processCount, 0, "The saved-audio executor must wait for the late live owner")
        await releaseCancel.open()
        let result = try await stop.value
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(processing.cancelCount, 1)
        XCTAssertEqual(processing.processCount, 1)
    }

    func testRetainedStreamingAutomaticallyRecoversAfterStopAndPreservesPartialOnRetryFailure() async throws {
        for failFallback in [false, true] {
            let suite = "DeferredRetainedCheckpoint.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = SettingsStore(defaults: defaults)
            settings.selectedSpeechModel = .parakeetTDTv2
            settings.meetingTranscriptionBackendID = .productionDefault
            settings.meetingAudioRetentionPolicy = .afterTranscription
            let directory = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = MeetingSessionStore(rootDirectory: directory)
            let queuedStore = GatedHealthPersistenceStore(inner: store)
            let capture = StubCaptureController()
            let track = self.makeMicrophoneTrack(chunks: [])
            capture.startResult = .init(tracks: [track], firstPresentationTime: nil)
            let processing = MemoryCheckpointProcessingController()
            if failFallback { processing.processError = MeetingCoordinatorError.noRecoverableAudio }
            let arbiter = StubArbiter()
            let coordinator = MeetingSessionCoordinator(store: queuedStore, capture: capture, processing: processing,
                audioArbiter: arbiter, settings: settings, registeredModelsExistOnDisk: { _ in true })
            self.addTeardownBlock { @MainActor in await coordinator.shutdownForTermination() }
            var configuration = self.makeConfiguration()
            configuration.audioStorageMode = .retainedFiles
            configuration.speakerProcessingMode = .streaming
            configuration.languageCode = "en"
            let session = try await coordinator.startRecording(configuration: configuration)
            let segment = MeetingTranscriptSegment(id: UUID(), start: .init(value: 0, timescale: 1),
                end: .init(value: 1, timescale: 1), sourceTrackID: track.id, speakerID: nil,
                text: "Protected checkpoint", revision: 0, status: .final, overlap: .none, completeness: .complete)
            try await processing.checkpoint(.init(segments: [segment]))
            var finalized = track
            finalized.chunks = [self.makeFinalizedChunk()]
            var withAudio = session
            withAudio.audioTracks = [finalized]
            try await self.writeFinalizedChunkFiles(of: withAudio, in: store)
            capture.stopResult = .init(tracks: [finalized], stoppedAt: session.startedAt.addingTimeInterval(2),
                transcriptionDeferred: true)

            capture.onStop = {
                await queuedStore.arm()
                capture.emit(.interrupted(kind: .voiceProcessingDeclined, trackID: track.id, detail: nil))
                try await queuedStore.waitUntilHeld()
            }
            let stopping = Task { try await coordinator.stopAndTranscribe() }
            // A delayed capture-event save must not prevent Stop from joining the live owner.
            for _ in 0..<1_000 where processing.cancelCount == 0 {
                try await Task.sleep(for: .milliseconds(2))
            }
            let workerJoined = processing.cancelCount == 1
            await queuedStore.release()
            let result = try await stopping.value
            XCTAssertTrue(workerJoined)
            let saved = await queuedStore.snapshots
            XCTAssertTrue(saved.contains { $0.state == .stopping && $0.events.contains { $0.kind == .voiceProcessingDeclined } })
            XCTAssertEqual(saved.last?.state, failFallback ? .interrupted : .completed)
            XCTAssertEqual(result.state, failFallback ? .interrupted : .completed)
            XCTAssertEqual(result.transcriptSegments, [segment])
            XCTAssertEqual(arbiter.releaseCount, 1)
            XCTAssertEqual(processing.cancelCount, 1, "The failed stream was joined exactly once")
            XCTAssertEqual(processing.processCount, 1, "Stop starts a single file-backed recovery")
            let readBack = try await store.load(id: session.id)
            XCTAssertEqual(readBack?.state, result.state)
            XCTAssertEqual(readBack?.transcriptSegments, [segment])
            if failFallback {
                XCTAssertEqual(result.transcriptIsComplete, false)
                XCTAssertTrue(result.hasRetryableAudio)
                processing.processError = nil
                let recovered = try await coordinator.retryProcessing(sessionID: session.id)
                XCTAssertEqual(recovered.state, .completed)
                XCTAssertEqual(processing.processCount, 2)
            }
        }
    }

    /// Deferred speech must not start the live recognizer: it would begin the very model installation or
    /// inference whose failure deferred it. A non-English meeting with an unregistered live route makes a
    /// start visible without loading any engine: the recognizer would replace the deferral availability.
    /// (A control without deferral is deliberately absent: it would reach real model installation.)
    func testDeferredSpeechNeverStartsLiveCaptionEngines() async throws {
        let settingsName = "DeferredLiveCaptions.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: settingsName))
        defer { defaults.removePersistentDomain(forName: settingsName) }
        let settings = SettingsStore(defaults: defaults)
        settings.selectedSpeechModel = .whisperTiny
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let capture = StubCaptureController()
        let microphone = self.makeMicrophoneTrack(chunks: [])
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        let coordinator = MeetingSessionCoordinator(
            store: MeetingSessionStore(rootDirectory: dir), capture: capture, processing: StubProcessingController(),
            audioArbiter: StubArbiter(), settings: settings,
            // A missing recognizer is reported by the injected check and the model is never installed.
            validateRecordingModels: { throw MeetingModelInstaller.InstallError.wrongPackage },
            registeredModelsExistOnDisk: { _ in false })
        self.addTeardownBlock { @MainActor in await coordinator.shutdownForTermination() }
        // The deferral tears a started recognizer down again, so the final value alone cannot show a start.
        // Every published value is recorded instead.
        var availabilities: [MeetingLiveAvailability] = []
        let observation = coordinator.$liveTranscript.sink { availabilities.append($0.availability) }
        defer { observation.cancel() }
        var configuration = self.makeConfiguration(title: "Deferred live captions")
        configuration.languageCode = "ru"
        let session = try await coordinator.startRecording(configuration: configuration)
        XCTAssertTrue(session.events.contains { $0.kind == .liveTranscriptionDeferred })
        XCTAssertTrue(coordinator.isRecording)
        // Caption snapshots reach the coordinator through a main run loop hop; give a start time to arrive.
        try await Task.sleep(nanoseconds: 400_000_000)
        let allowed: [MeetingLiveAvailability] = [
            MeetingLiveTranscriptSnapshot.empty.availability,
            .unavailable(reason: AppLocalization.text("Audio recording continues. Live transcription will be retried later.")),
        ]
        XCTAssertTrue(availabilities.allSatisfy(allowed.contains),
            "A live recognizer started for deferred speech would publish its own availability: \(availabilities)")
        XCTAssertEqual(coordinator.liveTranscript.availability,
            .unavailable(reason: AppLocalization.text("Audio recording continues. Live transcription will be retried later.")))
    }

    /// A refused recording input that does not name an unsupported request is a recognition failure, not
    /// a refusal contract. It refuses the strict no-file policy before any preparation, but a retained
    /// recording keeps capturing with deferred speech.
    func testNonExplicitRecordingInputErrorRefusesMemoryOnlyAndDefersRetainedRecording() async throws {
        let backend = MeetingBackendID.whisperTiny
        let refusal = MeetingBackendError.backendIdentityMismatch(requested: backend, produced: .legacyCompatibility)
        for storage in [MeetingAudioStorageMode.memoryOnly, .retainedFiles] {
            let settingsName = "RecordingInputRefusal.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: settingsName))
            defer { defaults.removePersistentDomain(forName: settingsName) }
            let settings = SettingsStore(defaults: defaults)
            settings.selectedSpeechModel = .whisperTiny
            let dir = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let capture = StubCaptureController()
            let microphone = self.makeMicrophoneTrack(chunks: [])
            capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
            let arbiter = StubArbiter()
            let coordinator = MeetingSessionCoordinator(
                store: MeetingSessionStore(rootDirectory: dir), capture: capture,
                processing: RecordingInputRefusingProcessingController(error: refusal), audioArbiter: arbiter, settings: settings,
                validateRecordingModels: { }, prepareRecordingDependencies: { _ in })
            self.addTeardownBlock { @MainActor in await coordinator.shutdownForTermination() }
            var configuration = self.makeConfiguration(title: "Refused recording input")
            configuration.audioStorageMode = storage
            configuration.transcriptionBackendID = backend.rawValue
            switch storage {
            case .memoryOnly:
                do { _ = try await coordinator.startRecording(configuration: configuration); XCTFail("Strict policy must refuse a recording whose input was refused") }
                catch { XCTAssertEqual(error as? MeetingBackendError, refusal) }
                XCTAssertEqual(capture.startCount, 0)
                XCTAssertEqual(capture.preflightCount, 0)
                XCTAssertEqual(arbiter.acquireCount, 0)
                XCTAssertFalse(coordinator.isRecording)
            case .retainedFiles:
                let session = try await coordinator.startRecording(configuration: configuration)
                XCTAssertEqual(session.state, .recordingDegraded)
                XCTAssertTrue(session.events.contains { $0.kind == .liveTranscriptionDeferred })
                XCTAssertEqual(capture.startCount, 1, "Retained audio keeps recording")
                XCTAssertTrue(coordinator.isRecording)
                XCTAssertFalse(coordinator.hasPendingStart)
            }
            XCTAssertFalse(coordinator.hasPendingStart)
        }
    }

    // MARK: - Test 6: salvage current behavior pin

    func testMissingChunkFileIsRetainedAsFailedNotDropped() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)

        let chunk = self.makeFinalizedChunk(path: "tracks/microphone/missing.caf")
        let track = self.makeMicrophoneTrack(chunks: [chunk])
        let session = self.makeSession(state: .interrupted, endedAt: Date(), audioTracks: [track])
        try await store.create(session)

        let sessionDirectory = try await store.sessionDirectory(for: session.id)
        let trackManifestDirectory = sessionDirectory
            .appendingPathComponent("tracks", isDirectory: true)
            .appendingPathComponent("microphone", isDirectory: true)
        try FileManager.default.createDirectory(at: trackManifestDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(track).write(to: trackManifestDirectory.appendingPathComponent("track.json", isDirectory: false))
        // Deliberately do not write the chunk's audio file, to simulate a missing chunk on disk.

        let loaded = try await store.load(id: session.id)
        let loadedChunk = loaded?.audioTracks.first(where: { $0.kind == .microphone })?.chunks.first

        XCTAssertNotNil(loadedChunk, "A manifest chunk whose file is missing must be retained, not dropped")
        XCTAssertEqual(loadedChunk?.id, chunk.id)
        XCTAssertEqual(loadedChunk?.finalizationState, .failed)
        XCTAssertEqual(loadedChunk?.byteCount, 0)
        XCTAssertEqual(loadedChunk?.sha256, "")
    }

    func testInvalidCrashWindowTrackManifestDoesNotMakeValidSessionSnapshotUnloadable() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)

        let validTrack = self.makeMicrophoneTrack(chunks: [])
        let session = self.makeSession(state: .interrupted, endedAt: Date(), audioTracks: [validTrack])
        try await store.create(session)

        var invalidTrack = validTrack
        invalidTrack.chunks = [MeetingAudioChunk(
            id: UUID(),
            sequence: 0,
            relativeFilePath: "tracks/microphone/invalid.m4a",
            presentationStart: MeetingMediaTime(value: 2000, timescale: 1000),
            presentationEnd: MeetingMediaTime(value: 1000, timescale: 1000),
            discontinuities: [],
            sha256: "invalid",
            byteCount: 1,
            finalizationState: .finalized
        )]
        let sessionDirectory = try await store.sessionDirectory(for: session.id)
        let manifestDirectory = sessionDirectory.appendingPathComponent("tracks/microphone", isDirectory: true)
        try FileManager.default.createDirectory(at: manifestDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(invalidTrack).write(
            to: manifestDirectory.appendingPathComponent("track.json", isDirectory: false)
        )

        let loadedValue = try await store.load(id: session.id)
        let loaded = try XCTUnwrap(loadedValue)
        XCTAssertEqual(loaded.id, session.id)
        XCTAssertEqual(loaded.audioTracks.first?.id, validTrack.id)
        XCTAssertEqual(loaded.audioTracks.first?.chunks, [])
    }

    // MARK: - Test 7: pre-slice JSON without recoveryResolvedAt decodes

    func testPreSliceSessionJSONWithoutResolvedAtDecodes() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeSession(
            state: .interrupted,
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        try await store.create(session)

        let url = dir.appendingPathComponent(session.id.uuidString).appendingPathComponent("session.json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json.removeValue(forKey: "recoveryResolvedAt")
        try JSONSerialization.data(withJSONObject: json).write(to: url)

        let reloaded = try await store.load(id: session.id)
        XCTAssertNotNil(reloaded)
        XCTAssertNil(reloaded?.recoveryResolvedAt)
        let recoverable = try await store.loadRecoverable()
        XCTAssertTrue(recoverable.contains(where: { $0.id == session.id }))
    }

    // MARK: - Test 8: retry failure before the pipeline leaves a recoverable state

    func testRetryFailureLeavesRecoverableStateAndReleasesGuards() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ThrowingDirectoryStore(wrapping: MeetingSessionStore(rootDirectory: dir))
        let session = self.makeSession(
            state: .interrupted,
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        try await store.create(session)
        try self.writeFinalizedChunkFiles(of: session, inSessionDirectory: dir.appendingPathComponent(session.id.uuidString))

        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: StubCaptureController(),
            processing: StubProcessingController(),
            audioArbiter: StubArbiter()
        )
        await coordinator.ensureRestored()
        XCTAssertNotNil(coordinator.activeSession)

        do {
            _ = try await coordinator.retryProcessing()
            XCTFail("Expected retryProcessing to throw")
        } catch {}

        guard case .failed = coordinator.state else {
            return XCTFail("Expected .failed after sessionDirectory throw, got \(coordinator.state)")
        }
    }

    // MARK: - Test 9: store delete removes directory + index, idempotent, resurrection-proof

    func testStoreDeleteRemovesSessionIdempotently() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeSession(
            state: .interrupted,
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        try await store.create(session)
        let sessionDirectory = try await store.sessionDirectory(for: session.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sessionDirectory.path))

        try await store.delete(id: session.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionDirectory.path))

        try await store.delete(id: session.id) // idempotent

        do {
            try await store.save(session)
            XCTFail("Expected save after delete to throw")
        } catch {}

        do {
            _ = try await store.sessionDirectory(for: session.id)
            XCTFail("Expected sessionDirectory after delete to throw")
        } catch {}

        let all = try await store.loadAll()
        XCTAssertFalse(all.contains(where: { $0.id == session.id }))
    }

    // MARK: - Test 10: retry-by-id on a non-active history session

    func testRetryByIDOnNonActiveHistorySessionCompletes() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeSession(
            state: .interrupted,
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)

        let hook = RecordingMeetingHook()
        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: StubCaptureController(),
            processing: StubProcessingController(),
            audioArbiter: StubArbiter(), hooks: [hook]
        )
        await coordinator.ensureRestored()
        XCTAssertEqual(coordinator.activeSession?.id, session.id)
        try coordinator.resetForNewMeeting()

        for _ in 0..<40 {
            if let persisted = try await store.load(id: session.id), persisted.recoveryResolvedAt != nil { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertNil(coordinator.activeSession)

        // The reset also starts an audio retention sweep, which holds the mutation gate until it finishes.
        var retried: MeetingSession?
        for _ in 0..<200 where retried == nil {
            do {
                retried = try await coordinator.retryProcessing(sessionID: session.id)
            } catch MeetingCoordinatorError.maintenanceInProgress {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        let result = try XCTUnwrap(retried, "The retention sweep never released the mutation gate")
        XCTAssertEqual(result.state, .completed)
        XCTAssertTrue(hook.edited.isEmpty)
        XCTAssertEqual(hook.finished, [session.id], "An interrupted first pass still completes for the first time")
        XCTAssertEqual(coordinator.latestCompletedSession?.id, session.id)
        XCTAssertEqual(coordinator.state, .completed(session.id))
        XCTAssertNil(coordinator.activeSession)
    }

    // MARK: - Test 11: retry-by-id displaces a passive recovery offer

    func testRetryByIDDisplacesPassiveOffer() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)

        let now = Date()
        let older = self.makeSession(
            state: .interrupted,
            startedAt: now.addingTimeInterval(-600),
            endedAt: now.addingTimeInterval(-590),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        let newer = self.makeSession(
            state: .interrupted,
            startedAt: now.addingTimeInterval(-60),
            endedAt: now.addingTimeInterval(-50),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        try await store.create(older)
        try await self.writeFinalizedChunkFiles(of: older, in: store)
        try await store.create(newer)
        try await self.writeFinalizedChunkFiles(of: newer, in: store)

        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: StubCaptureController(),
            processing: StubProcessingController(),
            audioArbiter: StubArbiter()
        )
        await coordinator.ensureRestored()
        XCTAssertEqual(coordinator.activeSession?.id, newer.id)

        let result = try await coordinator.retryProcessing(sessionID: older.id)
        XCTAssertEqual(result.id, older.id)
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(coordinator.latestCompletedSession?.id, older.id)

        let persistedOffer = try await store.load(id: newer.id)
        XCTAssertNotNil(persistedOffer?.recoveryResolvedAt)
    }

    // MARK: - Test 12: retry-by-id refused while recording, and while another retry is in-flight

    func testRetryByIDRefusedWhileRecordingAndWhileRetryInFlight() async throws {
        let recordingDir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: recordingDir) }
        let recordingStore = MeetingSessionStore(rootDirectory: recordingDir)
        let capture = StubCaptureController()
        capture.startResult = MeetingCaptureStartResult(tracks: [self.makeMicrophoneTrack(chunks: [])], firstPresentationTime: nil)
        let recordingCoordinator = MeetingSessionCoordinator(
            store: recordingStore,
            capture: capture,
            processing: StubProcessingController(),
            audioArbiter: StubArbiter()
        )
        let recordingSession = try await recordingCoordinator.startRecording(configuration: self.makeConfiguration())
        do {
            _ = try await recordingCoordinator.retryProcessing(sessionID: recordingSession.id)
            XCTFail("Expected retryProcessing to throw while recording")
        } catch let error as MeetingCoordinatorError {
            guard case .activityInProgress = error else {
                return XCTFail("Expected .activityInProgress, got \(error)")
            }
        }

        let retryDir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: retryDir) }
        let retryStore = MeetingSessionStore(rootDirectory: retryDir)
        let session = self.makeSession(
            state: .interrupted,
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        try await retryStore.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: retryStore)
        let gatedProcessing = GatedProcessingController()
        let retryCoordinator = MeetingSessionCoordinator(
            store: retryStore,
            capture: StubCaptureController(),
            processing: gatedProcessing,
            audioArbiter: StubArbiter()
        )
        await retryCoordinator.ensureRestored()
        let retryTask = Task { try await retryCoordinator.retryProcessing(sessionID: session.id) }

        for _ in 0..<40 {
            if case .processing = retryCoordinator.state { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        guard case .processing = retryCoordinator.state else {
            return XCTFail("First retry did not reach .processing")
        }

        do {
            _ = try await retryCoordinator.retryProcessing(sessionID: session.id)
            XCTFail("Expected second retryProcessing to throw while first is in-flight")
        } catch let error as MeetingCoordinatorError {
            guard case .activityInProgress = error else {
                return XCTFail("Expected .activityInProgress, got \(error)")
            }
        }

        gatedProcessing.openGate()
        let finalSession = try await retryTask.value
        XCTAssertEqual(finalSession.state, .completed)
    }

    // MARK: - Test 13: deleteSession on the active recovery offer

    func testDeleteSessionOnActiveRecoveryOffer() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeSession(
            state: .interrupted,
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)

        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: StubCaptureController(),
            processing: StubProcessingController(),
            audioArbiter: StubArbiter()
        )
        await coordinator.ensureRestored()
        XCTAssertEqual(coordinator.activeSession?.id, session.id)

        let sessionDirectory = try await store.sessionDirectory(for: session.id)
        try await coordinator.deleteSession(id: session.id)

        XCTAssertNil(coordinator.activeSession)
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionDirectory.path))
    }

    // MARK: - Test 14: deleteSession refused mid-processing

    func testDeleteSessionRefusedMidProcessing() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeSession(
            state: .interrupted,
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)

        let gatedProcessing = GatedProcessingController()
        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: StubCaptureController(),
            processing: gatedProcessing,
            audioArbiter: StubArbiter()
        )
        await coordinator.ensureRestored()
        let retryTask = Task { try await coordinator.retryProcessing() }

        for _ in 0..<40 {
            if case .processing = coordinator.state { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        guard case .processing = coordinator.state else {
            return XCTFail("retryProcessing did not reach .processing")
        }

        do {
            try await coordinator.deleteSession(id: session.id)
            XCTFail("Expected deleteSession to throw while processing")
        } catch let error as MeetingCoordinatorError {
            guard case .activityInProgress = error else {
                return XCTFail("Expected .activityInProgress, got \(error)")
            }
        }

        gatedProcessing.openGate()
        _ = try await retryTask.value
    }

    // MARK: - Test 15: delete-resurrection guard

    func testStoreDeleteResurrectionGuard() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeSession(
            state: .interrupted,
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        try await store.create(session)

        try await store.delete(id: session.id)

        do {
            try await store.save(session)
            XCTFail("Expected save after delete to throw")
        } catch {}

        let sessionDirectory = try await store.existingSessionDirectory(for: session.id)
        XCTAssertNil(sessionDirectory)
    }

    // MARK: - Test 16: recordAgain from a passive offer

    func testRecordAgainFromPassiveOfferSucceeds() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeSession(
            state: .interrupted,
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)

        let capture = StubCaptureController()
        capture.startResult = MeetingCaptureStartResult(tracks: [self.makeMicrophoneTrack(chunks: [])], firstPresentationTime: nil)
        var acceptedStarts = 0
        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: capture,
            processing: StubProcessingController(),
            audioArbiter: StubArbiter(),
            onRecordingStarted: { acceptedStarts += 1 }
        )
        await coordinator.ensureRestored()
        XCTAssertEqual(coordinator.activeSession?.id, session.id)
        XCTAssertEqual(acceptedStarts, 0)

        let newSession = try await coordinator.recordAgain(
            from: session.id,
            configuration: self.makeConfiguration(title: "Again")
        )
        XCTAssertNotEqual(newSession.id, session.id)
        XCTAssertEqual(coordinator.activeSession?.id, newSession.id)
        XCTAssertEqual(acceptedStarts, 1)
        guard case .recording = coordinator.state else {
            return XCTFail("Expected .recording after recordAgain, got \(coordinator.state)")
        }

        var persistedOld: MeetingSession?
        for _ in 0..<40 {
            persistedOld = try await store.load(id: session.id)
            if persistedOld?.recoveryResolvedAt != nil { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertNotNil(persistedOld?.recoveryResolvedAt)
        await coordinator.shutdownForTermination()
    }

    func testRecordAgainFromPassiveOfferRestoresOnCaptureFailure() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeSession(
            state: .interrupted,
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)

        let capture = StubCaptureController()
        capture.startError = MeetingCaptureError.applicationNotSelected
        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: capture,
            processing: StubProcessingController(),
            audioArbiter: StubArbiter()
        )
        await coordinator.ensureRestored()
        XCTAssertEqual(coordinator.activeSession?.id, session.id)

        do {
            _ = try await coordinator.recordAgain(from: session.id, configuration: self.makeConfiguration(title: "Again"))
            XCTFail("Expected recordAgain to throw when capture start fails")
        } catch {}

        XCTAssertEqual(coordinator.activeSession?.id, session.id)
        XCTAssertEqual(coordinator.activeSession?.state, .interrupted)
        XCTAssertEqual(coordinator.state, .interrupted(session.id))

        let persistedOld = try await store.load(id: session.id)
        XCTAssertNil(persistedOld?.recoveryResolvedAt)
    }

    /// A recoverable failed capture is passive after its lease is released; a later
    /// auto-detected start must be allowed to replace it without resolving its audio.
    func testOrdinaryStartReplacesPassiveFailedOfferWithoutResolvingIt() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let old = self.makeSession(
            state: .failed,
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])],
            failures: [MeetingSessionFailure(id: UUID(), occurredAt: Date(), domain: .capture, code: "teams.noSpeech", message: "No speech", recoverable: true)]
        )
        try await store.create(old)
        try await self.writeFinalizedChunkFiles(of: old, in: store)

        let capture = StubCaptureController()
        capture.startResult = MeetingCaptureStartResult(tracks: [self.makeMicrophoneTrack(chunks: [])], firstPresentationTime: nil)
        let arbiter = StubArbiter()
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: capture, processing: StubProcessingController(), audioArbiter: arbiter
        )
        await coordinator.ensureRestored()
        XCTAssertEqual(coordinator.activeSession?.id, old.id)

        let fresh = try await coordinator.startRecording(configuration: self.makeConfiguration(title: "Zoom"))
        XCTAssertNotEqual(fresh.id, old.id)
        XCTAssertEqual(coordinator.activeSession?.id, fresh.id)
        let persistedOld = try await store.load(id: old.id)
        XCTAssertNil(persistedOld?.recoveryResolvedAt)
        XCTAssertTrue(persistedOld?.hasFinalizedAudio == true)
    }

    func testStartFailureRestoresPassiveOfferUnchanged() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let old = self.makeSession(
            state: .interrupted,
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        try await store.create(old)
        try await self.writeFinalizedChunkFiles(of: old, in: store)
        let capture = StubCaptureController()
        capture.startError = MeetingCaptureError.applicationNotSelected
        let arbiter = StubArbiter()
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: capture, processing: StubProcessingController(), audioArbiter: arbiter
        )
        await coordinator.ensureRestored()
        do {
            _ = try await coordinator.startRecording(configuration: self.makeConfiguration(title: "Retry"))
            XCTFail("expected capture start to fail")
        } catch {}
        XCTAssertEqual(coordinator.activeSession?.id, old.id)
        XCTAssertEqual(coordinator.activeSession?.audioTracks, old.audioTracks)
        XCTAssertEqual(coordinator.state, .interrupted(old.id))
        let persistedOld = try await store.load(id: old.id)
        XCTAssertNil(persistedOld?.recoveryResolvedAt)
    }

    func testOrdinaryStartPreservesExpiredInterruptedAudioAndPendingAttempt() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let past = Date(timeIntervalSinceNow: -40 * 24 * 60 * 60)
        let old = self.makeSession(
            state: .interrupted,
            startedAt: past,
            endedAt: past,
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])],
            processingAttempts: [MeetingProcessingAttempt(
                id: UUID(),
                startedAt: past,
                completedAt: nil,
                stage: .pending,
                pipelineVersion: MeetingProcessingPipeline.pipelineVersion,
                asrProvider: nil,
                asrModel: nil,
                diarizationModel: nil,
                lastCompletedTrackID: nil,
                errorCode: nil
            )]
        )
        try await store.create(old)
        let sessionDirectory = try await store.sessionDirectory(for: old.id)
        let audio = sessionDirectory.appendingPathComponent("tracks/microphone/chunk_0.caf")
        try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 128).write(to: audio)
        let capture = StubCaptureController()
        capture.startResult = MeetingCaptureStartResult(tracks: [self.makeMicrophoneTrack(chunks: [])], firstPresentationTime: nil)
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: capture, processing: StubProcessingController(), audioArbiter: StubArbiter()
        )
        await coordinator.ensureRestored()
        let before = try await store.load(id: old.id)
        _ = try await coordinator.startRecording(configuration: self.makeConfiguration(title: "Next app"))
        await coordinator.sweepExpiredAudio()
        let after = try await store.load(id: old.id)
        XCTAssertNil(after?.recoveryResolvedAt)
        XCTAssertNil(after?.retention.audioDeletedAt)
        XCTAssertEqual(after?.processingAttempts, before?.processingAttempts)
        XCTAssertEqual(after?.audioTracks, before?.audioTracks)
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertFalse(coordinator.hasPendingStart)
    }

    func testDeniedPermissionPreservesPassiveOfferAndReleasesStartReservation() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let old = self.makeSession(
            state: .interrupted,
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        try await store.create(old)
        let capture = StubCaptureController()
        capture.preflightError = MeetingCaptureError.microphonePermissionDenied
        capture.startResult = MeetingCaptureStartResult(tracks: [self.makeMicrophoneTrack(chunks: [])], firstPresentationTime: nil)
        let arbiter = StubArbiter()
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: capture, processing: StubProcessingController(), audioArbiter: arbiter
        )
        await coordinator.ensureRestored()
        let before = coordinator.activeSession
        do {
            _ = try await coordinator.startRecording(configuration: self.makeConfiguration())
            XCTFail("Permission denial must reject the new recording")
        } catch {
            guard case MeetingCaptureError.microphonePermissionDenied = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertEqual(coordinator.activeSession?.id, before?.id)
        XCTAssertEqual(coordinator.activeSession?.audioTracks, before?.audioTracks)
        XCTAssertEqual(arbiter.acquireCount, 0)
        XCTAssertFalse(coordinator.hasPendingStart)
        capture.preflightError = nil
        let fresh = try await coordinator.startRecording(configuration: self.makeConfiguration())
        XCTAssertNotEqual(fresh.id, old.id)
        XCTAssertFalse(coordinator.hasPendingStart)
    }

    func testConcurrentStartAndRecoveryActionsAreBlockedDuringPermissionPreflight() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        capture.startResult = MeetingCaptureStartResult(tracks: [self.makeMicrophoneTrack(chunks: [])], firstPresentationTime: nil)
        var continuation: CheckedContinuation<Void, Never>?
        let preflightReached = self.expectation(description: "preflight suspended")
        capture.onPreflight = {
            await withCheckedContinuation {
                continuation = $0
                preflightReached.fulfill()
            }
        }
        let arbiter = StubArbiter()
        var acceptedStarts = 0
        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: capture,
            processing: StubProcessingController(),
            audioArbiter: arbiter,
            onRecordingStarted: { acceptedStarts += 1 }
        )
        let start = Task { try await coordinator.startRecording(configuration: self.makeConfiguration()) }
        await self.fulfillment(of: [preflightReached], timeout: 2)

        do {
            _ = try await coordinator.retryProcessing(sessionID: UUID())
            XCTFail("retry must be rejected while start is reserved")
        } catch let error as MeetingCoordinatorError {
            guard case .activityInProgress = error else { return XCTFail("expected activityInProgress, got \(error)") }
        }
        XCTAssertEqual(arbiter.acquireCount, 0)

        do {
            _ = try await coordinator.startRecording(configuration: self.makeConfiguration(title: "Second"))
            XCTFail("duplicate start must be rejected while preflight is suspended")
        } catch let error as MeetingCoordinatorError {
            guard case .recordingAlreadyActive = error else {
                return XCTFail("expected recordingAlreadyActive, got \(error)")
            }
        }
        do {
            try coordinator.resetForNewMeeting()
            XCTFail("reset must be rejected while start is reserved")
        } catch let error as MeetingCoordinatorError {
            guard case .activityInProgress = error else {
                return XCTFail("expected activityInProgress, got \(error)")
            }
        }
        do {
            try await coordinator.deleteSession(id: UUID())
            XCTFail("delete must be rejected while start is reserved")
        } catch let error as MeetingCoordinatorError {
            guard case .activityInProgress = error else {
                return XCTFail("expected activityInProgress, got \(error)")
            }
        }
        XCTAssertEqual(acceptedStarts, 0)
        continuation?.resume()
        _ = try await start.value
        XCTAssertEqual(capture.preflightCount, 1)
        XCTAssertEqual(acceptedStarts, 1)
        await coordinator.shutdownForTermination()
    }

    func testTerminationInvalidatesSuspendedStartBeforePermissionReturns() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let capture = StubCaptureController()
        var continuation: CheckedContinuation<Void, Never>?
        let preflightReached = self.expectation(description: "preflight suspended")
        capture.onPreflight = {
            await withCheckedContinuation {
                continuation = $0
                preflightReached.fulfill()
            }
        }
        let coordinator = MeetingSessionCoordinator(
            store: MeetingSessionStore(rootDirectory: dir),
            capture: capture,
            processing: StubProcessingController(),
            audioArbiter: StubArbiter()
        )
        let start = Task { try await coordinator.startRecording(configuration: self.makeConfiguration()) }
        await self.fulfillment(of: [preflightReached], timeout: 2)
        await coordinator.shutdownForTermination()
        continuation?.resume()
        do {
            _ = try await start.value
            XCTFail("terminated coordinator must not start capture after preflight")
        } catch {}
        XCTAssertEqual(capture.preflightCount, 1)
        XCTAssertEqual(capture.startCount, 0)
    }

    // MARK: - Slice 3: checkpoint fixtures

    private func makeCheckpoint(
        sessionID: MeetingSessionID = UUID(),
        completedTrackID: MeetingAudioTrackID = UUID(),
        trackFingerprints: [MeetingAudioTrackID: [MeetingProcessingCheckpoint.ChunkFingerprint]] = [:],
        asrModel: String = "base"
    ) -> MeetingProcessingCheckpoint {
        MeetingProcessingCheckpoint(
            version: MeetingProcessingCheckpoint.currentVersion,
            sessionID: sessionID,
            pipelineVersion: MeetingProcessingPipeline.pipelineVersion,
            asrProvider: "apple",
            asrModel: asrModel,
            languageCode: "en",
            diarizationFingerprint: MeetingProcessingCheckpoint.currentDiarizationFingerprint,
            completedTrackID: completedTrackID,
            trackFingerprints: trackFingerprints,
            speakers: [],
            segments: [],
            remoteSpeech: [MeetingProcessingCheckpoint.SpeechInterval(start: 0, end: 1.5)],
            speakerIDByKey: ["remote-cluster:x": UUID()],
            nextRemoteSpeaker: 2,
            nextMicrophoneSpeaker: 1
        )
    }

    // MARK: - Slice 3, test 1: checkpoint round-trip

    func testCheckpointRoundTripEncodesAndDecodesEqual() throws {
        let checkpoint = self.makeCheckpoint(trackFingerprints: [
            UUID(): [MeetingProcessingCheckpoint.ChunkFingerprint(id: UUID(), byteCount: 100, sha256: "abc")],
        ])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let data = try encoder.encode(checkpoint)
        let decoded = try decoder.decode(MeetingProcessingCheckpoint.self, from: data)
        XCTAssertEqual(decoded, checkpoint)
    }

    // MARK: - Slice 3, test 2: checkpoint validity matrix

    func testCheckpointValidityMatrix() {
        let session = self.makeSession(state: .interrupted, endedAt: Date())
        let trackID = UUID()
        let fingerprint = MeetingProcessingCheckpoint.ChunkFingerprint(id: UUID(), byteCount: 128, sha256: "abc123")
        let fingerprints: [MeetingAudioTrackID: [MeetingProcessingCheckpoint.ChunkFingerprint]] = [trackID: [fingerprint]]
        let checkpoint = self.makeCheckpoint(sessionID: session.id, completedTrackID: trackID, trackFingerprints: fingerprints)

        func isValid(
            pipelineVersion: Int = MeetingProcessingPipeline.pipelineVersion,
            provider: String = "apple",
            model: String = "base",
            language: String = "en",
            diarizationFingerprint: String = MeetingProcessingCheckpoint.currentDiarizationFingerprint,
            completedTrackID: MeetingAudioTrackID = trackID,
            expectedFingerprints: [MeetingAudioTrackID: [MeetingProcessingCheckpoint.ChunkFingerprint]] = fingerprints,
            session: MeetingSession = session
        ) -> Bool {
            checkpoint.isValid(
                session: session,
                pipelineVersion: pipelineVersion,
                provider: provider,
                model: model,
                language: language,
                diarizationFingerprint: diarizationFingerprint,
                completedTrackID: completedTrackID,
                expectedFingerprints: expectedFingerprints
            )
        }

        XCTAssertTrue(isValid())
        XCTAssertFalse(isValid(pipelineVersion: MeetingProcessingPipeline.pipelineVersion + 1))
        XCTAssertFalse(isValid(provider: "other"))
        XCTAssertFalse(isValid(model: "other"))
        XCTAssertFalse(isValid(language: "fr"))
        XCTAssertFalse(isValid(diarizationFingerprint: "different-diarizer"))
        XCTAssertFalse(isValid(completedTrackID: UUID()))
        var otherSession = session
        otherSession.id = UUID()
        XCTAssertFalse(isValid(session: otherSession))

        var mutatedByteCount = fingerprints
        mutatedByteCount[trackID]?[0].byteCount = 999
        XCTAssertFalse(isValid(expectedFingerprints: mutatedByteCount))

        var mutatedSha = fingerprints
        mutatedSha[trackID]?[0].sha256 = "different"
        XCTAssertFalse(isValid(expectedFingerprints: mutatedSha))

        var extraChunk = fingerprints
        extraChunk[trackID]?.append(MeetingProcessingCheckpoint.ChunkFingerprint(id: UUID(), byteCount: 1, sha256: "x"))
        XCTAssertFalse(isValid(expectedFingerprints: extraChunk))

        XCTAssertFalse(isValid(expectedFingerprints: [trackID: []]))

        var versionMismatch = checkpoint
        versionMismatch.version = MeetingProcessingCheckpoint.currentVersion + 1
        XCTAssertFalse(versionMismatch.isValid(
            session: session,
            pipelineVersion: MeetingProcessingPipeline.pipelineVersion,
            provider: "apple",
            model: "base",
            language: "en",
            completedTrackID: trackID,
            expectedFingerprints: fingerprints
        ))
    }

    /// A checkpoint must validate a resume on the same model and be invalidated by a model
    /// switch, so a resume can never continue from a stale, wrong-model checkpoint.
    func testResumedVersusCleanCheckpointEquivalenceAcrossAModelSwitch() {
        let session = self.makeSession(state: .interrupted, endedAt: Date())
        let trackID = UUID()
        let fingerprint = MeetingProcessingCheckpoint.ChunkFingerprint(id: UUID(), byteCount: 128, sha256: "abc123")
        let fingerprints: [MeetingAudioTrackID: [MeetingProcessingCheckpoint.ChunkFingerprint]] = [trackID: [fingerprint]]

        let checkpoint = self.makeCheckpoint(
            sessionID: session.id,
            completedTrackID: trackID,
            trackFingerprints: fingerprints,
            asrModel: "parakeet-tdt-v2"
        )

        XCTAssertTrue(checkpoint.isValid(
            session: session,
            pipelineVersion: MeetingProcessingPipeline.pipelineVersion,
            provider: checkpoint.asrProvider,
            model: "parakeet-tdt-v2",
            language: "en",
            completedTrackID: trackID,
            expectedFingerprints: fingerprints
        ), "resuming with the same resolved model as the clean run must validate")

        XCTAssertFalse(checkpoint.isValid(
            session: session,
            pipelineVersion: MeetingProcessingPipeline.pipelineVersion,
            provider: checkpoint.asrProvider,
            model: "whisper-large-turbo",
            language: "en",
            completedTrackID: trackID,
            expectedFingerprints: fingerprints
        ), "a model switch between runs must invalidate the checkpoint rather than resume stale speaker/segment state")
    }

    // MARK: - Slice 3, test 3: coordinator deletes checkpoint after success

    func testCoordinatorDeletesCheckpointAfterProcessingSuccess() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeSession(
            state: .interrupted,
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)

        let sessionDirectory = try await store.sessionDirectory(for: session.id)
        let checkpointURL = sessionDirectory.appendingPathComponent("checkpoint.json", isDirectory: false)
        try Data("{}".utf8).write(to: checkpointURL)
        let retainedCheckpoint = sessionDirectory.appendingPathComponent(MeetingRetainedProcessingCheckpoint.fileName)
        let retainedKey = sessionDirectory.appendingPathComponent(MeetingRetainedProcessingCheckpoint.keyFileName)
        try Data("synthetic working state".utf8).write(to: retainedCheckpoint)
        try Data(repeating: 1, count: 32).write(to: retainedKey)
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkpointURL.path))

        var lines: [String] = []
        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: StubCaptureController(),
            processing: StubProcessingController(),
            audioArbiter: StubArbiter(),
            processingLogger: { if $0.hasPrefix("Meeting processing outcome=") { lines.append($0) } }
        )
        await coordinator.ensureRestored()
        let result = try await coordinator.retryProcessing()

        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines.first?.contains("outcome=completed") == true)
        XCTAssertTrue(lines.first?.contains("stage=completed") == true)
        XCTAssertFalse(lines.first?.contains("errorCode=") == true)
        XCTAssertEqual(result.state, .completed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkpointURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: retainedCheckpoint.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: retainedKey.path))
    }

    func testExplicitRestartDiscardsCorruptWorkingStateAndPreservesRetainedAudio() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeSession(state: .interrupted, endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])])
        try await store.create(session)
        let directory = try await store.sessionDirectory(for: session.id)
        let checkpoint = directory.appendingPathComponent(MeetingRetainedProcessingCheckpoint.fileName)
        let key = directory.appendingPathComponent(MeetingRetainedProcessingCheckpoint.keyFileName)
        try Data("damaged checkpoint".utf8).write(to: checkpoint)
        try Data(repeating: 1, count: 32).write(to: key)
        let legacyCheckpoint = directory.appendingPathComponent("checkpoint.json")
        try Data("legacy progress".utf8).write(to: legacyCheckpoint)
        let audio = directory.appendingPathComponent("tracks/microphone/chunk_0.caf")
        try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sourceBytes = Data(repeating: 7, count: 128); try sourceBytes.write(to: audio)
        let processing = RestartCheckingProcessingController()
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
            processing: processing, audioArbiter: StubArbiter())
        await coordinator.ensureRestored()
        let completed = try await coordinator.restartProcessing(sessionID: session.id)
        XCTAssertEqual(completed.id, session.id)
        XCTAssertTrue(processing.sawCleanWorkingState)
        XCTAssertEqual(try Data(contentsOf: audio), sourceBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkpoint.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: key.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyCheckpoint.path))
    }

    func testStrictRecordingCannotRestartWithDurableWorkingState() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var session = self.makeSession(state: .interrupted, endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [])])
        session.audioStorageMode = .memoryOnly
        try await store.create(session)
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
            processing: StubProcessingController(), audioArbiter: StubArbiter())
        do { _ = try await coordinator.restartProcessing(sessionID: session.id); XCTFail("Strict mode has no retained input") }
        catch MeetingCoordinatorError.noRecoverableAudio {}
        let directory = try await store.sessionDirectory(for: session.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(MeetingRetainedProcessingCheckpoint.fileName).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(MeetingRetainedProcessingCheckpoint.keyFileName).path))
    }

    func testTerminationJoinsCancelledRetainedInferenceBeforeRecoveryIsIdle() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeSession(state: .interrupted, endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])])
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)
        let processing = GatedProcessingController()
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
            processing: processing, audioArbiter: StubArbiter())
        await coordinator.ensureRestored()
        let retry = Task { try await coordinator.retryProcessing(sessionID: session.id) }
        for _ in 0..<40 {
            if case .processing = coordinator.state { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        guard case .processing = coordinator.state else { return XCTFail("Processing did not start") }
        do { _ = try await coordinator.restartProcessing(sessionID: session.id); XCTFail("In-flight work owns its checkpoint") }
        catch {}
        var finishedShutdown = false
        let shutdown = Task { await coordinator.shutdownForTermination(); finishedShutdown = true }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertFalse(finishedShutdown, "Cancellation cannot declare a non-drained model scope idle")
        processing.openGate()
        await shutdown.value
        _ = try? await retry.value
        XCTAssertTrue(finishedShutdown)
        XCTAssertEqual(coordinator.activeSession?.state, .interrupted)
    }

    private func completedEnglishRetranscriptionFixture() throws -> MeetingSession {
        let started = Date(timeIntervalSinceNow: -120)
        var session = self.makeSession(
            state: .completed,
            startedAt: started,
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])],
            processingAttempts: [MeetingProcessingAttempt(
                id: UUID(),
                startedAt: started,
                completedAt: started.addingTimeInterval(10),
                stage: .completed,
                pipelineVersion: MeetingProcessingPipeline.pipelineVersion,
                asrProvider: "fixture",
                asrModel: "parakeet-tdt-v2",
                languageCode: "en",
                diarizationModel: nil,
                lastCompletedTrackID: nil,
                errorCode: nil
            )]
        )
        session.languageCode = "en"
        let trackID = try XCTUnwrap(session.audioTracks.first?.id)
        session.transcriptSegments = [self.makeTranscriptSegment(sourceTrackID: trackID, speakerID: nil)]
        session.transcriptSegments[0].text = "Existing English transcript"
        return session
    }

    func testLanguageRetryKeepsStoredLanguageUntilSuccessfulReplacement() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = try self.completedEnglishRetranscriptionFixture()
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)
        let processing = GatedProcessingController()
        var dutch = try XCTUnwrap(session.transcriptSegments.first)
        dutch.text = "Nieuwe transcript"
        processing.completedSegments = [dutch]
        let hook = RecordingMeetingHook()
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(), processing: processing,
                                                    audioArbiter: StubArbiter(), hooks: [hook])
        await coordinator.ensureRestored()
        let retry = Task { try await coordinator.retryProcessing(sessionID: session.id, languageCode: "nl") }
        for _ in 0..<1000 {
            if processing.didStart { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        guard processing.didStart else {
            processing.openGate()
            _ = try? await retry.value
            return XCTFail("Processing did not start")
        }
        let pendingSaved = try await store.load(id: session.id)
        let pending = try XCTUnwrap(pendingSaved)
        XCTAssertEqual(pending.languageCode, "en")
        XCTAssertEqual(pending.transcriptSegments.map(\.text), ["Existing English transcript"])
        XCTAssertEqual(pending.processingAttempts.last?.languageCode, "nl")
        XCTAssertEqual(pending.processingAttempts.last?.retainedTranscriptLanguageCode, "en")
        XCTAssertEqual(processing.receivedLanguageCode, "nl", "Only the model input uses the requested language before success")
        processing.openGate()
        let result = try await retry.value
        XCTAssertEqual(result.languageCode, "nl")
        XCTAssertTrue(hook.finished.isEmpty)
        XCTAssertEqual(hook.edited, [session.id])
        XCTAssertEqual(result.transcriptSegments.map(\.text), ["Nieuwe transcript"])
        XCTAssertNil(result.processingAttempts.last?.retainedTranscriptLanguageCode)
        let saved = try await store.load(id: session.id)
        XCTAssertEqual(saved?.languageCode, "nl")
        XCTAssertEqual(saved?.transcriptSegments.map(\.text), ["Nieuwe transcript"])
    }

    func testLanguageRetryReplacesActualRetainedCheckpointWithoutLosingPriorResult() async throws {
        for state: MeetingSessionState in [.completed, .failed] {
            for outcome in LanguageCheckpointProcessingController.Outcome.allCases {
                let dir = self.makeTempDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MeetingSessionStore(rootDirectory: dir)
                var session = try self.completedEnglishRetranscriptionFixture()
                session.state = state
                session.transcriptIsComplete = false
                var owner = self.makeSpeaker(name: "Manual participant")
                owner.isLocalUser = true
                owner.usesCustomDisplayName = true
                owner.identityIsProvisional = false
                session.speakers = [owner]
                session.transcriptSegments[0].speakerID = owner.id
                session.transcriptSegments[0].isUserSpeakerAssigned = true
                try await store.create(session)
                let directory = try await store.sessionDirectory(for: session.id)
                let checkpoint = MeetingRetainedProcessingCheckpoint(sessionDirectory: directory)
                try LanguageCheckpointProcessingController.writeCheckpoint(session: session, directory: directory,
                    payload: Data("English inference progress".utf8))
                XCTAssertEqual(try checkpoint.read(session: session)?.pin.configuration.languageCode, "en")
                var dutchInput = session
                dutchInput.languageCode = "nl"
                XCTAssertThrowsError(try checkpoint.read(session: dutchInput))
                let audio = directory.appendingPathComponent("tracks/microphone/chunk_0.caf")
                try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
                let audioBytes = Data(repeating: 7, count: 128)
                try audioBytes.write(to: audio)
                let processing = LanguageCheckpointProcessingController(outcome: outcome)
                let arbiter = StubArbiter()
                let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
                    processing: processing, audioArbiter: arbiter)
                await coordinator.ensureRestored()
                do {
                    _ = try await coordinator.retryProcessing(sessionID: session.id, languageCode: " nl ")
                    XCTAssertEqual(outcome, .succeed)
                } catch {
                    XCTAssertNotEqual(outcome, .succeed)
                    XCTAssertEqual(error is CancellationError, outcome == .cancel)
                    if outcome == .fail { XCTAssertTrue(error is ProcessingFailure) }
                }
                XCTAssertTrue(processing.didReadCheckpoint, "The real checkpoint reader must admit the new language")
                XCTAssertNil(processing.resumedLanguage, "Old-language inference must be removed before the new attempt")
                XCTAssertEqual(try checkpoint.read(session: dutchInput)?.pin.configuration.languageCode, "nl")
                XCTAssertEqual(try checkpoint.retainedLanguageCode(session: session), "nl")
                XCTAssertEqual(try Data(contentsOf: audio), audioBytes)
                XCTAssertEqual(arbiter.acquireCount, arbiter.releaseCount)
                await coordinator.shutdownForTermination()

                let reopened = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
                    processing: StubProcessingController(), audioArbiter: StubArbiter())
                await reopened.ensureRestored()
                let saved = try await store.loadTranscript(id: session.id)
                let result = try XCTUnwrap(saved)
                XCTAssertEqual(result.languageCode, outcome == .succeed ? "nl" : "en")
                XCTAssertEqual(result.transcriptSegments.map(\.text),
                    outcome == .succeed ? ["Synthetic Dutch replacement"] : ["Existing English transcript"])
                XCTAssertEqual(result.speakers, session.speakers)
                XCTAssertEqual(result.transcriptSegments.first?.speakerID, owner.id)
                XCTAssertEqual(result.transcriptSegments.first?.isUserSpeakerAssigned, true)
                XCTAssertEqual(result.state, .completed)
                XCTAssertEqual(try Data(contentsOf: audio), audioBytes)
                await reopened.shutdownForTermination()
                if outcome != .succeed {
                    // The visible transcript is still English while retained inference is Dutch.
                    // Retrying Dutch must resume its pin; choosing English must start new inference.
                    for language in ["nl", "en"] {
                        let next = LanguageCheckpointProcessingController(outcome: outcome)
                        let retryCoordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
                            processing: next, audioArbiter: StubArbiter())
                        await retryCoordinator.ensureRestored()
                        do {
                            _ = try await retryCoordinator.retryProcessing(sessionID: session.id, languageCode: language)
                            XCTFail("The controlled redo must fail or cancel")
                        } catch {
                            XCTAssertEqual(error is CancellationError, outcome == .cancel)
                            if outcome == .fail { XCTAssertTrue(error is ProcessingFailure) }
                        }
                        XCTAssertTrue(next.didReadCheckpoint)
                        XCTAssertEqual(next.resumedLanguage, language == "nl" ? "nl" : nil)
                        XCTAssertEqual(try checkpoint.retainedLanguageCode(session: session), language)
                        let retained = try await store.loadTranscript(id: session.id)
                        XCTAssertEqual(retained?.languageCode, "en")
                        XCTAssertEqual(retained?.transcriptSegments, session.transcriptSegments)
                        XCTAssertEqual(retained?.speakers, session.speakers)
                        XCTAssertEqual(try Data(contentsOf: audio), audioBytes)
                        await retryCoordinator.shutdownForTermination()
                    }
                }
            }
        }
    }

    func testSameLanguageRetryKeepsActualRetainedInferenceCheckpoint() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var session = try self.completedEnglishRetranscriptionFixture()
        session.transcriptIsComplete = false
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)
        let directory = try await store.sessionDirectory(for: session.id)
        try LanguageCheckpointProcessingController.writeCheckpoint(session: session, directory: directory,
            payload: Data("English inference progress".utf8))
        let processing = LanguageCheckpointProcessingController(outcome: .fail)
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
            processing: processing, audioArbiter: StubArbiter())
        await coordinator.ensureRestored()
        do { _ = try await coordinator.retryProcessing(sessionID: session.id, languageCode: "en"); XCTFail("Expected failure") }
        catch { XCTAssertTrue(error is ProcessingFailure) }
        XCTAssertTrue(processing.didReadCheckpoint)
        XCTAssertEqual(processing.resumedLanguage, "en", "A same-language retry must retain resumable inference")
        await coordinator.shutdownForTermination()
    }

    func testLanguageRetryUsesActualCheckpointOverLegacyFailedAttemptMetadata() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var session = try self.completedEnglishRetranscriptionFixture()
        session.transcriptIsComplete = false
        var failed = try XCTUnwrap(session.processingAttempts.last)
        failed.id = UUID()
        failed.languageCode = "nl"
        failed.errorCode = "legacy-language-mismatch"
        session.processingAttempts.append(failed)
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)
        let directory = try await store.sessionDirectory(for: session.id)
        try LanguageCheckpointProcessingController.writeCheckpoint(session: session, directory: directory,
            payload: Data("English inference predates the failed Dutch attempt".utf8))
        let processing = LanguageCheckpointProcessingController(outcome: .fail)
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
            processing: processing, audioArbiter: StubArbiter())
        await coordinator.ensureRestored()
        do { _ = try await coordinator.retryProcessing(sessionID: session.id, languageCode: "nl"); XCTFail("Expected failure") }
        catch { XCTAssertTrue(error is ProcessingFailure) }
        XCTAssertTrue(processing.didReadCheckpoint)
        XCTAssertNil(processing.resumedLanguage, "Authenticated English inference wins over legacy Dutch attempt metadata")
        await coordinator.shutdownForTermination()
    }

    func testCancelledLanguageRetryRetainsCompletedResultAndReleasesLease() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = try self.completedEnglishRetranscriptionFixture()
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)
        let arbiter = StubArbiter()
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(), processing: DiagnosticFailingProcessingController(error: CancellationError()), audioArbiter: arbiter)
        await coordinator.ensureRestored()
        do {
            _ = try await coordinator.retryProcessing(sessionID: session.id, languageCode: "nl")
            XCTFail("Expected cancellation")
        } catch { XCTAssertTrue(error is CancellationError) }
        let saved = try await store.load(id: session.id)
        XCTAssertEqual(saved?.state, .completed)
        XCTAssertEqual(saved?.languageCode, "en")
        XCTAssertEqual(saved?.transcriptSegments.map(\.text), ["Existing English transcript"])
        XCTAssertEqual(saved?.processingAttempts.last?.languageCode, "nl")
        XCTAssertEqual(saved?.processingAttempts.last?.errorCode, "cancelled")
        XCTAssertNotNil(saved?.processingAttempts.last?.completedAt)
        XCTAssertEqual(arbiter.acquireCount, arbiter.releaseCount)
    }

    func testRestartRestoresLegacyCompletedTextWithoutAttemptLanguageMetadata() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var session = try self.completedEnglishRetranscriptionFixture()
        session.state = .processing
        session.processingAttempts = [MeetingProcessingAttempt(
            id: UUID(),
            startedAt: Date(),
            completedAt: nil,
            stage: .pending,
            pipelineVersion: MeetingProcessingPipeline.pipelineVersion,
            asrProvider: nil,
            asrModel: nil,
            languageCode: "nl",
            retainedTranscriptLanguageCode: "en",
            diarizationModel: nil,
            lastCompletedTrackID: nil,
            errorCode: nil
        )]
        try await store.create(session)
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter())
        await coordinator.ensureRestored()
        let saved = try await store.load(id: session.id)
        XCTAssertEqual(saved?.state, .completed)
        XCTAssertEqual(saved?.languageCode, "en")
        XCTAssertEqual(saved?.transcriptSegments.map(\.text), ["Existing English transcript"])
        XCTAssertEqual(saved?.processingAttempts.last?.languageCode, "nl")
        XCTAssertNotNil(saved?.processingAttempts.last?.completedAt)
        XCTAssertNil(coordinator.activeSession)
    }

    func testRestartRepairsTheOlderPRPendingLanguageSnapshot() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var session = try self.completedEnglishRetranscriptionFixture()
        session.state = .processing
        session.languageCode = "nl"
        session.processingAttempts.append(MeetingProcessingAttempt(
            id: UUID(),
            startedAt: Date(),
            completedAt: nil,
            stage: .pending,
            pipelineVersion: MeetingProcessingPipeline.pipelineVersion,
            asrProvider: nil,
            asrModel: nil,
            languageCode: "nl",
            diarizationModel: nil,
            lastCompletedTrackID: nil,
            errorCode: nil
        ))
        try await store.create(session)
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter())
        await coordinator.ensureRestored()
        let saved = try await store.load(id: session.id)
        XCTAssertEqual(saved?.state, .completed)
        XCTAssertEqual(saved?.languageCode, "en")
        XCTAssertEqual(saved?.transcriptSegments.map(\.text), ["Existing English transcript"])
        XCTAssertNil(coordinator.activeSession)
    }

    func testRetryAfterInterruptedEmptyResultDoesNotCommitAbandonedLanguage() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var session = try self.completedEnglishRetranscriptionFixture()
        session.transcriptSegments = []
        session.state = .interrupted
        var abandoned = try XCTUnwrap(session.processingAttempts.last)
        abandoned.id = UUID()
        abandoned.completedAt = nil
        abandoned.languageCode = "nl"
        abandoned.stage = .completed
        session.processingAttempts.append(abandoned)
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)
        let arbiter = StubArbiter()
        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: StubCaptureController(),
            processing: DiagnosticFailingProcessingController(error: ProcessingFailure()),
            audioArbiter: arbiter
        )
        await coordinator.ensureRestored()
        do {
            _ = try await coordinator.retryProcessing(sessionID: session.id, languageCode: "nl")
            XCTFail("Expected processing failure")
        } catch { XCTAssertTrue(error is ProcessingFailure) }
        let saved = try await store.load(id: session.id)
        let result = try XCTUnwrap(saved)
        XCTAssertEqual(result.languageCode, "en")
        XCTAssertEqual(MeetingRetranscriptionLanguage.failedAttemptLanguage(for: result), "nl")
        XCTAssertEqual(result.state, .failed)
        XCTAssertEqual(result.processingAttempts.first(where: { $0.id == abandoned.id })?.errorCode, "interrupted")
        XCTAssertNotNil(result.processingAttempts.last?.errorCode)
        XCTAssertFalse(result.failures.isEmpty)
        XCTAssertEqual(arbiter.acquireCount, arbiter.releaseCount)
        await coordinator.shutdownForTermination()
    }

    func testMalformedRetranscriptionLanguageIsRejectedBeforeAudioLeaseOrProcessing() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = try self.completedEnglishRetranscriptionFixture()
        try await store.create(session)
        let capture = StubCaptureController()
        let processing = GatedProcessingController()
        processing.openGate()
        let arbiter = StubArbiter()
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: processing, audioArbiter: arbiter)
        self.addTeardownBlock { @MainActor in await coordinator.shutdownForTermination() }
        await coordinator.ensureRestored()
        let baseline = try await store.load(id: session.id)
        do {
            _ = try await coordinator.retryProcessing(sessionID: session.id, languageCode: "not a language")
            XCTFail("A malformed language identifier should fail")
        } catch {
            guard case MeetingCoordinatorError.unsupportedRetranscriptionLanguage = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertFalse(processing.didStart)
        XCTAssertEqual(capture.preflightCount, 0)
        XCTAssertEqual(capture.startCount, 0)
        XCTAssertEqual(arbiter.acquireCount, 0)
        XCTAssertEqual(arbiter.releaseCount, 0, "Malformed input cannot acquire an audio lease")
        let saved = try await store.load(id: session.id)
        XCTAssertEqual(saved, baseline)
        await coordinator.shutdownForTermination()
    }

    func testValidRetranscriptionLanguageUnsupportedByFixedBackendReleasesAudioLease() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = try self.completedEnglishRetranscriptionFixture()
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)
        let registry = MeetingTranscriptionBackendRegistry.makeDefault()
        XCTAssertEqual(MeetingRetranscriptionLanguage.canonicalCode("zh"), "zh")
        let whisper = try XCTUnwrap(registry.descriptor(for: .whisperTiny))
        XCTAssertTrue(whisper.supportedLanguageCodes.contains("zh"), "Valid language support belongs to the selected backend")
        let capture = StubCaptureController()
        let arbiter = StubArbiter()
        let processing = MeetingProcessingPipeline(
            asrServiceProvider: { XCTFail("Unsupported backend language cannot reach ASR"); return ASRService() },
            managesModelResidency: false,
            serializationGate: MeetingProcessingSerializationGate(),
            backendRegistry: registry,
            backendID: .parakeetNemotron,
            meetingRuntimeFactory: { _ in XCTFail("Unsupported backend language cannot construct a runtime"); throw CancellationError() },
            prepareDiarizationDependencies: { _ in XCTFail("Unsupported backend language cannot prepare dependencies") },
            preferredASRModelProvider: { XCTFail("Language admission precedes model selection"); return .parakeetTDTv2 }
        )
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: processing, audioArbiter: arbiter)
        self.addTeardownBlock { @MainActor in await coordinator.shutdownForTermination() }
        await coordinator.ensureRestored()
        do {
            _ = try await coordinator.retryProcessing(sessionID: session.id, languageCode: "zh")
            XCTFail("The fixed European-language backend must reject Chinese")
        } catch {
            XCTAssertEqual(error as? MeetingBackendError, .unsupportedLanguage(backend: .parakeetNemotron, languageCode: "zh"))
        }
        XCTAssertEqual(capture.preflightCount, 0)
        XCTAssertEqual(capture.startCount, 0)
        XCTAssertEqual(arbiter.acquireCount, 1, "Valid identifiers reach the processing admission boundary")
        XCTAssertEqual(arbiter.releaseCount, 1, "A backend capability failure must not leave dictation blocked")
        let saved = try await store.load(id: session.id)
        let result = try XCTUnwrap(saved)
        XCTAssertEqual(result.languageCode, "en")
        XCTAssertEqual(result.transcriptSegments, session.transcriptSegments)
        XCTAssertEqual(result.state, .completed, "A failed replacement preserves the completed transcript")
        XCTAssertEqual(result.processingAttempts.last?.languageCode, "zh")
        XCTAssertNotNil(result.processingAttempts.last?.errorCode)
        XCTAssertFalse(result.failures.isEmpty)
        await coordinator.shutdownForTermination()
    }

    func testInterruptedLanguageRetryPreservesCompletedTranscriptAndFailure() async throws {
        let dir = self.makeTempDirectory()
        // XCTest runs teardown blocks in reverse order, after every owned task has joined.
        self.addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = try self.completedEnglishRetranscriptionFixture()
        try await store.create(session)
        let directory = try await store.sessionDirectory(for: session.id)
        let audio = directory.appendingPathComponent("tracks/microphone/chunk_0.caf")
        try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
        let audioBytes = Data(repeating: 7, count: 128)
        try audioBytes.write(to: audio)
        let processing = GatedProcessingController()
        processing.stageBeforeGate = .completed
        let arbiter = StubArbiter()
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(), processing: processing, audioArbiter: arbiter)
        await coordinator.ensureRestored()
        let retry = Task { try await coordinator.retryProcessing(sessionID: session.id, languageCode: "nl") }
        self.addTeardownBlock { @MainActor in
            // The pause is deliberately uncancellable. Open it even after a failed wait/assertion.
            processing.openGate()
            await coordinator.shutdownForTermination()
            _ = try? await retry.value
        }
        for _ in 0..<1000 {
            if processing.didStart { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        guard processing.didStart else {
            return XCTFail("Processing never reached the controlled pause")
        }
        var finishedShutdown = false
        let shutdown = Task { @MainActor in
            await coordinator.shutdownForTermination()
            finishedShutdown = true
        }
        self.addTeardownBlock { @MainActor in
            processing.openGate()
            await shutdown.value
        }
        try await processing.waitForCancellation()
        XCTAssertFalse(finishedShutdown, "Termination must join the paused retry before declaring shutdown complete")
        XCTAssertEqual(arbiter.acquireCount, 1)
        XCTAssertEqual(arbiter.releaseCount, 0, "The paused inference still owns its audio lease")
        processing.openGate()
        await shutdown.value
        do {
            _ = try await retry.value
            XCTFail("Termination must cancel the abandoned language retry")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(finishedShutdown)
        XCTAssertEqual(arbiter.acquireCount, arbiter.releaseCount)
        let interruptedSaved = try await store.load(id: session.id)
        let interrupted = try XCTUnwrap(interruptedSaved)
        XCTAssertEqual(interrupted.languageCode, "en", "Stored English text must keep its English label across restart")
        XCTAssertEqual(interrupted.state, .completed, "The previous usable transcript must remain available")
        XCTAssertEqual(interrupted.transcriptSegments.map(\.text), ["Existing English transcript"])
        XCTAssertEqual(interrupted.title, session.title)
        XCTAssertEqual(interrupted.audioTracks, session.audioTracks)
        XCTAssertEqual(try Data(contentsOf: audio), audioBytes)

        let restarted = MeetingSessionCoordinator(store: store, capture: StubCaptureController(), processing: DiagnosticFailingProcessingController(error: ProcessingFailure()), audioArbiter: StubArbiter())
        self.addTeardownBlock { @MainActor in await restarted.shutdownForTermination() }
        await restarted.ensureRestored()
        do {
            _ = try await restarted.retryProcessing(sessionID: session.id, languageCode: "nl")
            XCTFail("Expected processing failure")
        } catch { XCTAssertTrue(error is ProcessingFailure) }
        let failureSaved = try await store.load(id: session.id)
        let afterFailure = try XCTUnwrap(failureSaved)
        XCTAssertNotNil(afterFailure.processingAttempts.last?.errorCode, "Failure after reopening must be persisted")
        XCTAssertFalse(afterFailure.failures.isEmpty, "The new failure must survive another restart")
        XCTAssertEqual(afterFailure.languageCode, "en")
        XCTAssertEqual(afterFailure.state, .completed)
        XCTAssertEqual(afterFailure.transcriptSegments.map(\.text), ["Existing English transcript"])
        XCTAssertEqual(afterFailure.title, session.title)
        XCTAssertEqual(afterFailure.audioTracks, session.audioTracks)
        XCTAssertEqual(try Data(contentsOf: audio), audioBytes)
        await restarted.shutdownForTermination()
    }

    func testFailedSameLanguageRedoKeepsSavedTranscriptAndReleasesAudio() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var original = try self.completedEnglishRetranscriptionFixture()
        try await store.create(original)
        let sessionDirectory = try await store.sessionDirectory(for: original.id)
        let audio = original.audioTracks[0].chunks[0].fileURL(relativeTo: sessionDirectory)
        try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
        let audioBytes = try self.writeExportTone(to: audio)
        original.audioTracks[0].chunks[0].byteCount = Int64(audioBytes.count)
        original.audioTracks[0].chunks[0].sha256 = try XCTUnwrap(MeetingChunkPathConfinement.sha256Hex(contentsOf: audio))
        XCTAssertEqual(try AVAudioFile(forReading: audio).length, 16_000)
        try await store.save(original)
        let arbiter = StubArbiter()
        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: StubCaptureController(),
            processing: DiagnosticFailingProcessingController(error: ProcessingFailure()),
            audioArbiter: arbiter
        )
        self.addTeardownBlock { @MainActor in await coordinator.shutdownForTermination() }
        await coordinator.ensureRestored()
        do {
            _ = try await coordinator.retryProcessing(sessionID: original.id, languageCode: "en")
            XCTFail("Expected fixture failure")
        } catch { XCTAssertTrue(error is ProcessingFailure) }
        let saved = try await store.load(id: original.id)
        let restored = try XCTUnwrap(saved)
        XCTAssertEqual(restored.state, .completed)
        XCTAssertEqual(restored.languageCode, original.languageCode)
        XCTAssertEqual(restored.transcriptSegments, original.transcriptSegments)
        XCTAssertEqual(restored.speakers, original.speakers)
        XCTAssertEqual(restored.audioTracks, original.audioTracks)
        XCTAssertEqual(restored.postProcessing, original.postProcessing)
        XCTAssertEqual(try Data(contentsOf: audio), audioBytes)
        XCTAssertGreaterThan(arbiter.acquireCount, 0)
        XCTAssertEqual(arbiter.acquireCount, arbiter.releaseCount)
        XCTAssertNil(MeetingRetranscriptionLanguage.failedAttemptLanguage(for: restored))
        await coordinator.shutdownForTermination()
    }

    func testFailedLanguageChangeRetryKeepsChosenLanguage() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let started = Date(timeIntervalSinceNow: -120)
        var session = self.makeSession(
            state: .completed,
            startedAt: started,
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])],
            processingAttempts: [MeetingProcessingAttempt(
                id: UUID(),
                startedAt: started,
                completedAt: started.addingTimeInterval(10),
                stage: .completed,
                pipelineVersion: MeetingProcessingPipeline.pipelineVersion,
                asrProvider: "fixture",
                asrModel: "parakeet-tdt-v2",
                languageCode: "en",
                diarizationModel: nil,
                lastCompletedTrackID: nil,
                errorCode: nil
            )]
        )
        session.languageCode = "en"
        let trackID = try XCTUnwrap(session.audioTracks.first?.id)
        session.transcriptSegments = [self.makeTranscriptSegment(sourceTrackID: trackID, speakerID: nil)]
        session.transcriptSegments[0].text = "English transcript"
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)

        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: StubCaptureController(),
            processing: DiagnosticFailingProcessingController(error: ProcessingFailure()),
            audioArbiter: StubArbiter()
        )
        await coordinator.ensureRestored()
        do {
            _ = try await coordinator.retryProcessing(sessionID: session.id, languageCode: "nl")
            XCTFail("Expected the language-changing retry to fail during transcription")
        } catch {
            XCTAssertTrue(error is ProcessingFailure)
        }

        let saved = try await store.load(id: session.id)
        let persisted = try XCTUnwrap(saved)
        XCTAssertEqual(persisted.languageCode, "en")
        XCTAssertEqual(persisted.state, .completed)
        XCTAssertEqual(persisted.transcriptSegments.map(\.text), ["English transcript"])
        XCTAssertEqual(persisted.processingAttempts.map(\.languageCode), ["en", "nl"])
        XCTAssertNotNil(persisted.processingAttempts.last?.errorCode)
        let exported = try JSONSerialization.jsonObject(with: MeetingTranscriptExporter.json(for: persisted)) as? [String: Any]
        XCTAssertEqual(exported?["languageCode"] as? String, "en")
    }

    func testFailedLanguageChangeOfEmptyTranscriptStillPersists() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let started = Date(timeIntervalSinceNow: -120)
        var session = self.makeSession(
            state: .completed,
            startedAt: started,
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])],
            processingAttempts: [MeetingProcessingAttempt(
                id: UUID(),
                startedAt: started,
                completedAt: started.addingTimeInterval(10),
                stage: .completed,
                pipelineVersion: MeetingProcessingPipeline.pipelineVersion,
                asrProvider: "fixture",
                asrModel: "parakeet-tdt-v2",
                languageCode: "en",
                diarizationModel: nil,
                lastCompletedTrackID: nil,
                errorCode: nil
            )]
        )
        session.languageCode = "en"
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)

        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: StubCaptureController(),
            processing: DiagnosticFailingProcessingController(error: ProcessingFailure()),
            audioArbiter: StubArbiter()
        )
        await coordinator.ensureRestored()
        do {
            _ = try await coordinator.retryProcessing(sessionID: session.id, languageCode: "nl")
            XCTFail("Expected the language-changing retry to fail during transcription")
        } catch {
            XCTAssertTrue(error is ProcessingFailure)
        }

        let saved = try await store.load(id: session.id)
        let persisted = try XCTUnwrap(saved)
        XCTAssertEqual(persisted.languageCode, "en")
        XCTAssertEqual(persisted.state, .failed)
        XCTAssertTrue(persisted.transcriptSegments.isEmpty)
        XCTAssertFalse(persisted.failures.isEmpty)
        XCTAssertEqual(persisted.processingAttempts.map(\.languageCode), ["en", "nl"])
        XCTAssertNotNil(persisted.processingAttempts.last?.errorCode)
        XCTAssertEqual(MeetingRetranscriptionLanguage.failedAttemptLanguage(for: persisted), "nl")
    }

    func testFailedAttemptLanguageUsesLatestAttemptNotAnOlderError() {
        var session = self.makeSession(state: .completed, endedAt: Date())
        session.languageCode = "en"
        session.transcriptSegments = []
        let started = Date(timeIntervalSinceNow: -60)
        session.processingAttempts = [
            MeetingProcessingAttempt(
                id: UUID(),
                startedAt: started,
                completedAt: started.addingTimeInterval(5),
                stage: .completed,
                pipelineVersion: 1,
                asrProvider: nil,
                asrModel: nil,
                languageCode: "nl",
                diarizationModel: nil,
                lastCompletedTrackID: nil,
                errorCode: "failed"
            ),
            MeetingProcessingAttempt(
                id: UUID(),
                startedAt: Date(),
                completedAt: nil,
                stage: .pending,
                pipelineVersion: 1,
                asrProvider: nil,
                asrModel: nil,
                languageCode: "de",
                diarizationModel: nil,
                lastCompletedTrackID: nil,
                errorCode: nil
            ),
        ]
        XCTAssertEqual(MeetingRetranscriptionLanguage.failedAttemptLanguage(for: session), "de")
        session.processingAttempts.append(MeetingProcessingAttempt(
            id: UUID(),
            startedAt: Date(),
            completedAt: nil,
            stage: .pending,
            pipelineVersion: 1,
            asrProvider: nil,
            asrModel: nil,
            languageCode: nil,
            diarizationModel: nil,
            lastCompletedTrackID: nil,
            errorCode: nil
        ))
        XCTAssertEqual(MeetingRetranscriptionLanguage.failedAttemptLanguage(for: session), "de")
    }

    func testFailedLanguageChangeWithoutAttemptMetadataKeepsOriginalLanguage() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var session = self.makeSession(
            state: .completed,
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        session.languageCode = "en"
        session.processingAttempts = []
        let trackID = try XCTUnwrap(session.audioTracks.first?.id)
        session.transcriptSegments = [self.makeTranscriptSegment(sourceTrackID: trackID, speakerID: nil)]
        session.transcriptSegments[0].text = "Legacy transcript"
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)

        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: StubCaptureController(),
            processing: DiagnosticFailingProcessingController(error: ProcessingFailure()),
            audioArbiter: StubArbiter()
        )
        await coordinator.ensureRestored()
        do {
            _ = try await coordinator.retryProcessing(sessionID: session.id, languageCode: "nl")
            XCTFail("Expected the language-changing retry to fail during transcription")
        } catch {
            XCTAssertTrue(error is ProcessingFailure)
        }

        let saved = try await store.load(id: session.id)
        let persisted = try XCTUnwrap(saved)
        XCTAssertEqual(persisted.languageCode, "en")
        XCTAssertEqual(persisted.state, .completed)
        XCTAssertEqual(persisted.transcriptSegments.map(\.text), ["Legacy transcript"])
        let exported = try JSONSerialization.jsonObject(with: MeetingTranscriptExporter.json(for: persisted)) as? [String: Any]
        XCTAssertEqual(exported?["languageCode"] as? String, "en")
    }

    func testProcessingDiagnosticsPreserveFailureAndTranscriptAcrossRetries() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var session = self.makeCorrectionSession(state: .interrupted).session
        session.title = "Private meeting title"
        session.transcriptSegments[0].text = "Private transcript content"
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)
        let message = "Missing model\n" + String(repeating: "x", count: 1000)
        let error = NSError(domain: "MeetingProbe\r", code: 42, userInfo: [NSLocalizedDescriptionKey: message])
        var lines: [String] = []
        let arbiter = StubArbiter()
        let processing = DiagnosticFailingProcessingController(error: error)
        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: StubCaptureController(),
            processing: processing,
            audioArbiter: arbiter,
            processingLogger: { if $0.hasPrefix("Meeting processing outcome=") { lines.append($0) } }
        )
        await coordinator.ensureRestored()
        for attempt in 1...2 {
            do {
                _ = try await coordinator.retryProcessing(sessionID: session.id)
                XCTFail("Expected the processing error")
            } catch {
                XCTAssertEqual((error as NSError).code, 42)
            }
            XCTAssertEqual(lines.count, attempt, "Exactly one terminal diagnostic per attempt")
            let line = try XCTUnwrap(lines.last)
            XCTAssertTrue(line.contains("outcome=failed"))
            XCTAssertTrue(line.contains("stage=transcribing"))
            // An unknown domain can carry private text, so only its code is logged.
            XCTAssertTrue(line.contains("errorCode=other.42"))
            XCTAssertFalse(line.contains("MeetingProbe"))
            XCTAssertTrue(line.contains("elapsedMs="))
            XCTAssertLessThan(line.count, 800)
            XCTAssertFalse(line.contains("\n"))
            XCTAssertFalse(line.contains("\r"))
            XCTAssertFalse(line.contains(session.title))
            XCTAssertFalse(line.contains("Private transcript content"))
            let saved = try await store.load(id: session.id)
            let persisted = try XCTUnwrap(saved)
            XCTAssertEqual(persisted.state, .failed)
            XCTAssertEqual(persisted.failures.last?.message, message, "Only log details are shortened")
            XCTAssertEqual(persisted.transcriptSegments, session.transcriptSegments)
            XCTAssertEqual(persisted.audioTracks, session.audioTracks)
            XCTAssertEqual(arbiter.releaseCount, attempt)
        }
        XCTAssertEqual(arbiter.acquireCount, 2)
        processing.emitLateProgress(.completed)
        XCTAssertEqual(lines.count, 2, "Stale progress must not produce a second outcome")
        XCTAssertEqual(coordinator.activeSession?.state, .failed)
        XCTAssertEqual(coordinator.activeSession?.transcriptSegments, session.transcriptSegments)
    }

    func testProcessingCancellationLogsWithoutAddingFailureOrLosingTranscript() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeCorrectionSession(state: .interrupted).session
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)
        var lines: [String] = []
        let arbiter = StubArbiter()
        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: StubCaptureController(),
            processing: DiagnosticFailingProcessingController(error: CancellationError()),
            audioArbiter: arbiter,
            processingLogger: { if $0.hasPrefix("Meeting processing outcome=") { lines.append($0) } }
        )
        await coordinator.ensureRestored()
        do {
            _ = try await coordinator.retryProcessing(sessionID: session.id)
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines.first?.contains("outcome=cancelled") == true)
        XCTAssertFalse(lines.first?.contains("errorCode=") == true)
        let saved = try await store.load(id: session.id)
        let persisted = try XCTUnwrap(saved)
        XCTAssertEqual(persisted.state, .interrupted)
        XCTAssertTrue(persisted.failures.isEmpty)
        XCTAssertEqual(persisted.transcriptSegments, session.transcriptSegments)
        XCTAssertEqual(persisted.audioTracks, session.audioTracks)
        XCTAssertEqual(arbiter.releaseCount, 1)
    }

    func testRejectedCompletedSaveRestoresAutomaticTitleWithItsTranscript() async throws {
        for cancellation in [false, true] {
            let dir = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let inner = MeetingSessionStore(rootDirectory: dir)
            var session = self.makeCorrectionSession(state: .interrupted).session
            session.defaultTitleBase = "Meeting"
            session.endedAt = session.startedAt.addingTimeInterval(1_800)
            try await inner.create(session)
            try await self.writeFinalizedChunkFiles(of: session, in: inner)
            let store = RejectCompletedTitleStore(inner: inner, cancellation: cancellation)
            let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
                processing: TitleFixtureProcessingController(), audioArbiter: StubArbiter())
            do {
                _ = try await coordinator.retryProcessing(sessionID: session.id)
                XCTFail("The fixture must reject the completed publication")
            } catch {
                XCTAssertEqual(error is CancellationError, cancellation)
            }
            let rejected = await store.rejected
            XCTAssertNotNil(rejected?.automaticTitle, "The failure must happen after a new title was generated")
            XCTAssertNotEqual(rejected?.title, session.title)
            let saved = try await inner.loadTranscript(id: session.id)
            XCTAssertEqual(saved?.title, session.title)
            XCTAssertEqual(saved?.defaultTitleBase, session.defaultTitleBase)
            XCTAssertEqual(saved?.automaticTitle, session.automaticTitle)
            XCTAssertEqual(saved?.transcriptSegments, session.transcriptSegments)
            XCTAssertEqual(saved?.state, cancellation ? .interrupted : .failed)

            let retried = try await coordinator.retryProcessing(sessionID: session.id)
            XCTAssertNotNil(retried.automaticTitle, "A discarded title cannot suppress naming the successful retry")
            XCTAssertEqual(retried.automaticTitle?.previousTitle, session.title)
        }
    }

    // MARK: - Slice 3, test 4: checkpoint survives a failed retry

    func testCheckpointSurvivesProcessingFailure() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeSession(
            state: .interrupted,
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        try await store.create(session)

        let sessionDirectory = try await store.sessionDirectory(for: session.id)
        let checkpointURL = sessionDirectory.appendingPathComponent("checkpoint.json", isDirectory: false)
        try Data("{}".utf8).write(to: checkpointURL)

        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: StubCaptureController(),
            processing: ThrowingProcessingController(),
            audioArbiter: StubArbiter()
        )
        await coordinator.ensureRestored()
        do {
            _ = try await coordinator.retryProcessing()
            XCTFail("Expected retryProcessing to throw")
        } catch {}

        XCTAssertTrue(FileManager.default.fileExists(atPath: checkpointURL.path))
    }

    // MARK: - Slice 3, test 5: skipped-chunk event and chunk failure marking

    func testSkippedChunksProduceEventAndMarkChunksFailed() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let chunk = self.makeFinalizedChunk(sequence: 0, path: "tracks/microphone/chunk_0.caf")
        // A second finalized chunk keeps the skip count below the total, so the
        // success+skip combination this test asserts is actually realizable.
        let survivingChunk = self.makeFinalizedChunk(sequence: 1, path: "tracks/microphone/chunk_1.caf")
        let session = self.makeSession(
            state: .interrupted,
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [chunk, survivingChunk])]
        )
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)

        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: StubCaptureController(),
            processing: SkippedChunkProcessingController(skippedChunkIDs: [chunk.id]),
            audioArbiter: StubArbiter()
        )
        await coordinator.ensureRestored()
        let result = try await coordinator.retryProcessing()

        XCTAssertEqual(result.state, .completed)
        XCTAssertTrue(result.events.contains {
            $0.detail == "1 audio chunk(s) could not be read and were skipped."
        })
        let persistedChunk = result.audioTracks.first?.chunks.first(where: { $0.id == chunk.id })
        XCTAssertEqual(persistedChunk?.finalizationState, .failed)
        let persistedSurvivor = result.audioTracks.first?.chunks.first(where: { $0.id == survivingChunk.id })
        XCTAssertEqual(persistedSurvivor?.finalizationState, .finalized)

        let reloaded = try await store.load(id: session.id)
        let reloadedChunk = reloaded?.audioTracks.first?.chunks.first(where: { $0.id == chunk.id })
        XCTAssertEqual(reloadedChunk?.finalizationState, .failed)
    }

    // MARK: - Slice 3, test 6: unreadable-chunk classification

    // MARK: - Regression: arbiter failure during history retry must not strand activeSession

    func testRetryByIDArbiterFailureDoesNotStrandActiveSession() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)

        let now = Date()
        let older = self.makeSession(
            state: .interrupted,
            startedAt: now.addingTimeInterval(-600),
            endedAt: now.addingTimeInterval(-590),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        let newer = self.makeSession(
            state: .interrupted,
            startedAt: now.addingTimeInterval(-60),
            endedAt: now.addingTimeInterval(-50),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        try await store.create(older)
        try await self.writeFinalizedChunkFiles(of: older, in: store)
        try await store.create(newer)
        try await self.writeFinalizedChunkFiles(of: newer, in: store)

        let arbiter = ThrowOnceArbiter()
        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: StubCaptureController(),
            processing: StubProcessingController(),
            audioArbiter: arbiter
        )
        await coordinator.ensureRestored()
        XCTAssertEqual(coordinator.activeSession?.id, newer.id)

        do {
            _ = try await coordinator.retryProcessing(sessionID: older.id)
            XCTFail("Expected retryProcessing to throw when the arbiter refuses the lease")
        } catch {}

        // Not wedged: the passive offer was never displaced/adopted, so state and activeSession
        // stay consistent with each other instead of activeSession != nil with state == .idle.
        XCTAssertEqual(coordinator.activeSession?.id, newer.id)
        XCTAssertEqual(coordinator.state, .interrupted(newer.id))

        // A subsequent recording is not permanently blocked by a stranded activeSession.
        try coordinator.resetForNewMeeting()
        for _ in 0..<40 {
            if let persisted = try await store.load(id: newer.id), persisted.recoveryResolvedAt != nil { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        // `older` was never resolved (the failed retry targeted it but never adopted it); clear
        // it too so a fresh coordinator's restore scan has nothing left to re-offer.
        try await store.delete(id: older.id)
        let capture = StubCaptureController()
        capture.startResult = MeetingCaptureStartResult(tracks: [self.makeMicrophoneTrack(chunks: [])], firstPresentationTime: nil)
        let workingCoordinator = MeetingSessionCoordinator(
            store: store,
            capture: capture,
            processing: StubProcessingController(),
            audioArbiter: StubArbiter()
        )
        let started = try await workingCoordinator.startRecording(configuration: self.makeConfiguration(title: "Recovered"))
        guard case .recording = workingCoordinator.state else {
            return XCTFail("Expected .recording, got \(workingCoordinator.state)")
        }
        XCTAssertEqual(workingCoordinator.activeSession?.id, started.id)
    }

    // MARK: - Regression: deleteSession re-checks quiescence after the persistence flush

    func testDeleteSessionBlocksRetryUntilComplete() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let realStore = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeSession(
            state: .interrupted,
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        try await realStore.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: realStore)

        let recorder = EventRecorder()
        let gatedStore = GatedDeleteStore(inner: realStore, recorder: recorder)
        let coordinator = MeetingSessionCoordinator(
            store: gatedStore,
            capture: StubCaptureController(),
            processing: StubProcessingController(),
            audioArbiter: StubArbiter()
        )
        await coordinator.ensureRestored()
        XCTAssertEqual(coordinator.activeSession?.id, session.id)

        let deleteTask = Task { try await coordinator.deleteSession(id: session.id) }

        for _ in 0..<40 {
            if await recorder.events.contains("store.delete.start") { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let eventsSoFar = await recorder.events
        XCTAssertTrue(eventsSoFar.contains("store.delete.start"))

        do {
            _ = try await coordinator.retryProcessing(sessionID: session.id)
            XCTFail("Expected retryProcessing to throw while deleteSession is mid-flight")
        } catch let error as MeetingCoordinatorError {
            guard case .activityInProgress = error else {
                return XCTFail("Expected .activityInProgress, got \(error)")
            }
        }

        await gatedStore.openGate()
        try await deleteTask.value

        XCTAssertNil(coordinator.activeSession)
        let reloaded = try? await realStore.load(id: session.id)
        XCTAssertNil(reloaded)
    }

    func testReadSamplesThrowsAudioUnreadableForGarbageFile() throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("garbage.m4a", isDirectory: false)
        try Data((0..<256).map { _ in UInt8.random(in: 0...255) }).write(to: url)

        XCTAssertThrowsError(
            try MeetingProcessingPipeline.readSamples(fileURL: url, startSeconds: 0, endSeconds: nil)
        ) { error in
            guard case MeetingProcessingError.audioUnreadable = error else {
                XCTFail("Expected .audioUnreadable, got \(error)")
                return
            }
        }
    }

    // MARK: - Transcript corrections: persistence, undo, gating

    func testTranscriptTextEditPersistsExportsAndUndoesWithoutChangingRecording() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var (session, _, _, segmentID) = self.makeCorrectionSession(state: .completed)
        var other = session.transcriptSegments[0]
        other.id = UUID()
        session.transcriptSegments.append(other)
        try await store.create(session)
        let baseline = try await store.load(id: session.id)
        session = try XCTUnwrap(baseline)
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )
        let original = session.transcriptSegments[0]
        let edited = try await coordinator.editTranscriptText(
            sessionID: session.id, segmentID: segmentID, text: "  Corrected words  ", expectedRevision: original.revision
        )
        var expected = session
        expected.transcriptSegments[0].text = "Corrected words"
        expected.transcriptSegments[0].originalText = original.text
        expected.transcriptSegments[0].isUserTextEdited = true
        expected.transcriptSegments[0].revision += 1
        expected.updatedAt = edited.updatedAt
        XCTAssertEqual(edited, expected, "Only this paragraph's text, correction metadata and update time change")
        XCTAssertEqual(edited.transcriptSegments[0].isUserTextEdited, true)
        let loaded = try await store.load(id: session.id)
        let reloaded = try XCTUnwrap(loaded)
        XCTAssertEqual(reloaded.updatedAt, edited.updatedAt)
        XCTAssertEqual(reloaded, expected)
        XCTAssertTrue(MeetingTranscriptExporter.text(for: reloaded).contains("Corrected words"))
        let exportedJSON = try XCTUnwrap(String(data: MeetingTranscriptExporter.json(for: reloaded), encoding: .utf8))
        XCTAssertTrue(exportedJSON.contains("Corrected words"))
        XCTAssertNil(coordinator.activeSession, "Editing history must not start or adopt a recording")

        let editedAgain = try await coordinator.editTranscriptText(
            sessionID: session.id, segmentID: segmentID, text: "Second correction", expectedRevision: original.revision + 1
        )
        XCTAssertEqual(editedAgain.transcriptSegments[0].originalText, original.text)
        let undoSecond = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(undoSecond.transcriptSegments, edited.transcriptSegments)
        let undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(undone.transcriptSegments, session.transcriptSegments)
        XCTAssertEqual(undone.audioTracks, session.audioTracks)
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
    }

    func testTranscriptTextEditRejectsBlankStaleAndIgnoresNoOp() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var (session, _, _, segmentID) = self.makeCorrectionSession(state: .completed)
        try await store.create(session)
        let baseline = try await store.load(id: session.id)
        session = try XCTUnwrap(baseline)
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )
        let original = session.transcriptSegments[0]
        for (text, revision, expectedError) in [
            (" \n ", original.revision, MeetingDomainError.emptyTranscriptText),
            ("New text", original.revision - 1, MeetingDomainError.staleTranscriptEdit),
        ] {
            do {
                _ = try await coordinator.editTranscriptText(sessionID: session.id, segmentID: segmentID, text: text, expectedRevision: revision)
                XCTFail("Invalid correction must fail")
            } catch let error as MeetingDomainError {
                XCTAssertEqual(error, expectedError)
            }
        }
        _ = try await coordinator.editTranscriptText(
            sessionID: session.id, segmentID: segmentID, text: "  \(original.text)  ", expectedRevision: original.revision
        )
        let reloaded = try await store.load(id: session.id)
        XCTAssertEqual(reloaded, session)
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
    }

    func testTranscriptTextFailedSaveKeepsOriginalAndAllowsRetry() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var (session, _, _, segmentID) = self.makeCorrectionSession(state: .completed)
        try await store.create(session)
        let baseline = try await store.load(id: session.id)
        session = try XCTUnwrap(baseline)
        let gated = GatedThrowingSaveStore(inner: store, recorder: EventRecorder())
        await gated.throwOnNextSave()
        let coordinator = MeetingSessionCoordinator(
            store: gated, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )
        do {
            _ = try await coordinator.editTranscriptText(sessionID: session.id, segmentID: segmentID, text: "Corrected", expectedRevision: 1)
            XCTFail("Save failure must propagate")
        } catch {}
        let reloaded = try await store.load(id: session.id)
        XCTAssertEqual(reloaded, session)
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
        let retried = try await coordinator.editTranscriptText(sessionID: session.id, segmentID: segmentID, text: "Corrected", expectedRevision: 1)
        XCTAssertEqual(retried.transcriptSegments[0].text, "Corrected")
        XCTAssertTrue(coordinator.canUndoCorrection(sessionID: session.id))
    }

    func testTranscriptEditorRendersWithoutInvokingSaveOrCancel() throws {
        guard let path = ProcessInfo.processInfo.environment["FLUIDVOICE_MEETING_EDIT_SNAPSHOT"] else {
            throw XCTSkip("Opt-in transcript editor visual check")
        }
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        var actions = 0
        for scheme in [ColorScheme.light, .dark] {
            let view = MeetingTranscriptTextEditor(
                text: "Today we reviewed the project timeline. Our next meeting is on Friday.",
                onSave: { _ in actions += 1; return nil },
                onCancel: { actions += 1 }
            )
            .appTheme(.adaptive(accent: FluidBrandColors.blue, colorScheme: scheme))
            .environment(\.colorScheme, scheme)
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 440), styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            host.appearance = window.appearance
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            defer { window.orderOut(nil) }
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("editor-\(scheme).png"))
        }
        XCTAssertEqual(actions, 0)
    }

    func testEachCorrectionOpOnHistorySessionPersists() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let (session, speakerA, speakerB, segmentID) = self.makeCorrectionSession(state: .completed)
        try await store.create(session)

        let hook = RecordingMeetingHook()
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter(), hooks: [hook]
        )

        _ = try await coordinator.renameSpeaker(sessionID: session.id, speakerID: speakerA, to: "Renamed A")
        var reloaded = try await store.load(id: session.id)
        XCTAssertEqual(reloaded?.speakers.first(where: { $0.id == speakerA })?.displayName, "Renamed A")

        _ = try await coordinator.reassignSegment(sessionID: session.id, segmentID: segmentID, to: speakerB)
        reloaded = try await store.load(id: session.id)
        XCTAssertEqual(reloaded?.transcriptSegments.first(where: { $0.id == segmentID })?.speakerID, speakerB)

        _ = try await coordinator.mergeSpeakers(sessionID: session.id, source: speakerB, into: speakerA)
        reloaded = try await store.load(id: session.id)
        XCTAssertEqual(reloaded?.speakers.first(where: { $0.id == speakerB })?.mergedIntoSpeakerID, speakerA)
        XCTAssertEqual(reloaded?.transcriptSegments.first(where: { $0.id == segmentID })?.speakerID, speakerA)

        _ = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        _ = try await coordinator.renameSession(sessionID: session.id, to: "Renamed meeting")
        XCTAssertEqual(hook.edited, Array(repeating: session.id, count: 5), "Every saved change reaches exports")

        // A history-scoped correction never adopts the session into a coordinator slot.
        XCTAssertNil(coordinator.activeSession)
        XCTAssertNil(coordinator.latestCompletedSession)
    }

    func testMeetingLocalUserRoleCanSelectReplaceClearPersistExportAndUndoWithoutChangingSources() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let realStore = MeetingSessionStore(rootDirectory: dir)
        var (session, speakerA, speakerB, _) = self.makeCorrectionSession(state: .completed)
        session.speakers[0].generatedParticipantNumber = 1
        session.speakers[1].displayName = "Synthetic preserved alias"
        session.speakers[1].usesCustomDisplayName = true
        session.speakers[1].generatedParticipantNumber = nil
        session.speakers[0].identityCandidates = [.init(id: UUID(), displayName: "Synthetic identity suggestion",
            source: "synthetic", rejected: false, confirmedAt: nil)]
        session.piiRedactionEnabled = true
        try await realStore.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: realStore)
        let store = GatedThrowingSaveStore(inner: realStore, recorder: EventRecorder())
        let redactor = ColdCorrectionRedactor()
        redactor.behavior = .preparationFailure
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
            processing: StubProcessingController(), audioArbiter: StubArbiter(), redactorProvider: { redactor })
        let first = try await coordinator.setLocalUserSpeaker(sessionID: session.id, speakerID: speakerA)
        var expectedSpeakers = session.speakers
        expectedSpeakers[0].isLocalUser = true
        expectedSpeakers[0].generatedParticipantNumber = 1
        XCTAssertEqual(first.speakers, expectedSpeakers)
        XCTAssertTrue(MeetingTranscriptExporter.text(for: first).contains("You:"))
        let repeated = try await coordinator.setLocalUserSpeaker(sessionID: session.id, speakerID: speakerA)
        XCTAssertEqual(repeated.speakers, first.speakers)
        let savesAfterRepeatedSelection = await store.savedEventCounts.count
        XCTAssertEqual(savesAfterRepeatedSelection, 1, "Selecting the current role is a true no-op")
        let replaced = try await coordinator.setLocalUserSpeaker(sessionID: session.id, speakerID: speakerB)
        expectedSpeakers[0].isLocalUser = false
        expectedSpeakers[0].generatedParticipantNumber = 1
        expectedSpeakers[0].displayName = String(format: AppLocalization.text("Speaker %lld"), Int64(1))
        expectedSpeakers[1].isLocalUser = true
        expectedSpeakers[1].usesCustomDisplayName = false
        expectedSpeakers[1].generatedParticipantNumber = 0
        XCTAssertEqual(replaced.speakers, expectedSpeakers)
        XCTAssertEqual(MeetingTranscriptExporter.speakerDisplayName(replaced.speakers[1]), "You",
                       "An explicit owner choice replaces even a custom alias with You")
        XCTAssertEqual(replaced.activeSpeakers.filter(\.isLocalUser).map(\.id), [speakerB])
        let disk = try await realStore.load(id: session.id)
        XCTAssertEqual(disk?.speakers, replaced.speakers)
        let export = try XCTUnwrap(JSONSerialization.jsonObject(with: MeetingTranscriptExporter.json(for: replaced)) as? [String: Any])
        let exportedSpeakers = try XCTUnwrap(export["speakers"] as? [[String: Any]])
        let exportedLocalUsers = exportedSpeakers.filter { $0["isLocalUser"] as? Bool == true }
        XCTAssertEqual(exportedLocalUsers.count, 1)
        XCTAssertEqual(exportedLocalUsers[0]["id"] as? String, speakerB.uuidString)
        let cleared = try await coordinator.setLocalUserSpeaker(sessionID: session.id, speakerID: nil)
        expectedSpeakers[1].isLocalUser = false
        expectedSpeakers[1].generatedParticipantNumber = 2
        expectedSpeakers[1].displayName = String(format: AppLocalization.text("Speaker %lld"), Int64(2))
        XCTAssertEqual(cleared.speakers, expectedSpeakers)
        for changed in [first, replaced, cleared] {
            XCTAssertEqual(changed.transcriptSegments, session.transcriptSegments)
            XCTAssertEqual(changed.audioTracks, session.audioTracks)
            XCTAssertEqual(changed.processingAttempts, session.processingAttempts)
            XCTAssertEqual(changed.resultSidecarReference, session.resultSidecarReference)
            XCTAssertEqual(changed.speakers.map(\.identityCandidates), session.speakers.map(\.identityCandidates))
        }
        var undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(undone.speakers, replaced.speakers)
        undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(undone.speakers, first.speakers)
        undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(undone.speakers, session.speakers)
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
        XCTAssertEqual(redactor.preparations, 0, "A roster role is user metadata and requires no transcript NER")
        XCTAssertTrue(redactor.inputs.isEmpty)
    }

    func testProvisionalParticipantOwnerChoicePersistsAndUndoRestoresUncertainty() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var (session, speakerA, _, _) = self.makeCorrectionSession(state: .completed)
        session.speakers[0].identityIsProvisional = true
        for index in session.transcriptSegments.indices where session.transcriptSegments[index].speakerID == speakerA {
            session.transcriptSegments[index].speakerIdentityIsProvisional = true
            session.transcriptSegments[index].nativeSpeakerAssignment = .unassigned
            session.transcriptSegments[index].attributionState = .unassigned
        }
        try await store.create(session)
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
            processing: StubProcessingController(), audioArbiter: StubArbiter())
        let selected = try await coordinator.setLocalUserSpeaker(sessionID: session.id, speakerID: speakerA)
        XCTAssertEqual(selected.speakers[0].identityIsProvisional, false)
        XCTAssertTrue(MeetingTranscriptExporter.text(for: selected).contains("You:"))
        let saved = try await store.load(id: session.id)
        XCTAssertEqual(saved?.speakers, selected.speakers)
        XCTAssertEqual(saved?.transcriptSegments, session.transcriptSegments, "A role choice never rewrites native evidence")
        let undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(undone.speakers, session.speakers)
        XCTAssertEqual(undone.transcriptSegments, session.transcriptSegments)
        XCTAssertTrue(undone.speakers[0].identityIsProvisional == true)
        XCTAssertFalse(MeetingTranscriptExporter.text(for: undone).contains("(provisional)"),
            "Undo restores internal uncertainty without adding a user-visible qualifier")
    }

    func testMeetingLocalUserRoleSurvivesPrivacyTextCorrectionAndItsUndo() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var (session, _, speakerB, segmentID) = self.makeCorrectionSession(state: .completed)
        session.piiRedactionEnabled = true
        try await store.create(session)
        let redactor = ColdCorrectionRedactor()
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
            processing: StubProcessingController(), audioArbiter: StubArbiter(), redactorProvider: { redactor })
        let asserted = try await coordinator.setLocalUserSpeaker(sessionID: session.id, speakerID: speakerB)
        let edited = try await coordinator.editTranscriptText(sessionID: session.id, segmentID: segmentID,
            text: "New synthetic-secret speech", expectedRevision: asserted.transcriptSegments[0].revision)
        XCTAssertEqual(edited.transcriptSegments[0].text, "New [PRIVATE] speech")
        XCTAssertEqual(edited.transcriptSegments[0].containsPrivacyReplacement, true)
        XCTAssertEqual(edited.speakers, asserted.speakers,
                       "Privacy publication preserves the already saved meeting-local participant assertion")
        let textUndone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(textUndone.speakers, asserted.speakers)
        let roleUndone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(roleUndone.speakers, session.speakers)
        XCTAssertEqual(redactor.preparations, 2, "Only text correction and text undo require privacy preparation")
    }

    func testMeetingLocalUserRoleRejectsUnknownAndMergedTargetsBeforeSave() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let realStore = MeetingSessionStore(rootDirectory: dir)
        var (session, speakerA, speakerB, _) = self.makeCorrectionSession(state: .completed)
        session.speakers[0].isLocalUser = true
        session.speakers[1].mergedIntoSpeakerID = speakerA
        try await realStore.create(session)
        let store = GatedThrowingSaveStore(inner: realStore, recorder: EventRecorder())
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
            processing: StubProcessingController(), audioArbiter: StubArbiter())
        for invalid in [UUID(), speakerB] {
            do {
                _ = try await coordinator.setLocalUserSpeaker(sessionID: session.id, speakerID: invalid)
                XCTFail("An absent or merged participant cannot own the role")
            } catch let error as MeetingDomainError {
                XCTAssertEqual(error, .speakerNotFound)
            }
        }
        let saves = await store.savedEventCounts.count
        XCTAssertEqual(saves, 0)
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
        let disk = try await realStore.load(id: session.id)
        XCTAssertEqual(disk?.speakers, session.speakers)
    }

    func testMeetingLocalUserRoleAndUndoSaveFailuresKeepRosterAndInverseAtomic() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let realStore = MeetingSessionStore(rootDirectory: dir)
        var (session, speakerA, speakerB, _) = self.makeCorrectionSession(state: .completed)
        session.speakers[0].isLocalUser = true
        session.speakers[0].usesCustomDisplayName = true
        session.speakers[0].displayName = "Former owner alias Ёё"
        session.speakers[0].generatedParticipantNumber = nil
        session.speakers[1].usesCustomDisplayName = true
        session.speakers[1].displayName = "Selected alias Ёё"
        session.speakers[1].generatedParticipantNumber = 1
        try await realStore.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: realStore)
        let store = GatedThrowingSaveStore(inner: realStore, recorder: EventRecorder())
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
            processing: StubProcessingController(), audioArbiter: StubArbiter())
        await store.throwOnNextSave()
        do {
            _ = try await coordinator.setLocalUserSpeaker(sessionID: session.id, speakerID: speakerB)
            XCTFail("Expected failed roster save")
        } catch {}
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
        let originalDisk = try await realStore.load(id: session.id)
        XCTAssertEqual(originalDisk?.speakers, session.speakers)
        let corrected = try await coordinator.setLocalUserSpeaker(sessionID: session.id, speakerID: speakerB)
        XCTAssertEqual(corrected.activeSpeakers.filter(\.isLocalUser).map(\.id), [speakerB])
        XCTAssertFalse(corrected.speakers.first(where: { $0.id == speakerA })?.isLocalUser == true)
        XCTAssertEqual(corrected.speakers[0].displayName,
                       String(format: AppLocalization.text("Speaker %lld"), Int64(2)))
        XCTAssertEqual(corrected.speakers[0].generatedParticipantNumber, 2)
        XCTAssertEqual(corrected.speakers[0].usesCustomDisplayName, false)
        XCTAssertEqual(MeetingTranscriptExporter.speakerDisplayName(corrected.speakers[1]), "You")
        XCTAssertEqual(corrected.speakers[1].generatedParticipantNumber, 1)
        await store.throwOnNextSave()
        do {
            _ = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
            XCTFail("Expected failed roster undo save")
        } catch {}
        XCTAssertTrue(coordinator.canUndoCorrection(sessionID: session.id))
        let correctedDisk = try await realStore.load(id: session.id)
        XCTAssertEqual(correctedDisk?.speakers, corrected.speakers)
        let undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(undone.speakers, session.speakers)
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
        let restoredDisk = try await realStore.load(id: session.id)
        XCTAssertEqual(restoredDisk?.speakers, session.speakers,
                       "Successful undo durably restores both custom aliases and their exact number provenance")
        XCTAssertEqual(restoredDisk?.transcriptSegments, session.transcriptSegments)
        XCTAssertEqual(restoredDisk?.audioTracks, session.audioTracks)
    }

    func testSharedGuestCorrectionAndUndoCannotRetargetCollidingAccountSource() async throws {
        let originalProfile = PrivateProfileStorage.current
        let dir = self.makeTempDirectory()
        defer { PrivateProfileStorage.select(originalProfile); try? FileManager.default.removeItem(at: dir) }
        let guest = try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: dir)
        let account = try PrivateProfileStorage.proposed(context: .init(identity: .init(
            issuer: "https://identity.invalid/correction", subject: "source", internalUserID: "source"),
            organizationID: "organization", workspaceID: "workspace", generation: UUID()),
            generation: UUID(), legacyRootDirectory: dir)
        let guestStore = MeetingSessionStore(rootDirectory: guest.directory("Meetings"))
        let accountStore = MeetingSessionStore(rootDirectory: account.directory("Meetings"))
        let (legacy, speakerA, speakerB, memberID) = self.makeCorrectionSession(state: .completed)
        try await guestStore.create(legacy)
        PrivateProfileStorage.select(guest)
        let guestFacade = PrivateProfileMeetingStore()
        let guestCoordinator = MeetingSessionCoordinator(store: guestFacade, capture: StubCaptureController(),
            processing: StubProcessingController(), audioArbiter: StubArbiter())
        _ = try await guestCoordinator.editTranscriptText(sessionID: legacy.id, segmentID: memberID,
            text: "Guest mode edit", expectedRevision: legacy.transcriptSegments[0].revision, expectedOwnership: .guest)
        let legacyUndo = try await guestCoordinator.undoTranscriptCorrection(sessionID: legacy.id, expectedOwnership: .guest)
        XCTAssertEqual(legacyUndo.transcriptSegments, legacy.transcriptSegments,
                       "A nil legacy guest edit can undo after persistence makes its guest owner explicit")
        await guestCoordinator.shutdownForTermination()
        await guestFacade.finishProfileTransition()
        PrivateProfileStorage.select(account)
        let facade = PrivateProfileMeetingStore()
        let coordinator = MeetingSessionCoordinator(store: facade, capture: StubCaptureController(),
            processing: StubProcessingController(), audioArbiter: StubArbiter())
        let loaded = try await facade.loadTranscript(id: legacy.id)
        let displayed = try XCTUnwrap(loaded)
        let edited = try await coordinator.editTranscriptText(sessionID: legacy.id, segmentID: memberID,
            text: "Edited guest words", expectedRevision: displayed.transcriptSegments[0].revision,
            expectedOwnership: .guest)
        XCTAssertNil(coordinator.activeSession)
        XCTAssertNil(coordinator.latestCompletedSession, "The regression must reload historical sources on undo")
        var replacement = edited
        replacement.profileOwnership = .init(profile: account)
        replacement.title = "Same UUID and same member identities"
        try await accountStore.create(replacement)
        let guestURL = guest.directory("Meetings").appendingPathComponent(legacy.id.uuidString).appendingPathComponent("session.json")
        let accountURL = account.directory("Meetings").appendingPathComponent(legacy.id.uuidString).appendingPathComponent("session.json")
        let guestMarker = guestURL.deletingLastPathComponent().appendingPathComponent("tracks/source-marker.bin")
        let accountMarker = accountURL.deletingLastPathComponent().appendingPathComponent("tracks/source-marker.bin")
        let guestAudio = Data("synthetic guest audio".utf8), accountAudio = Data("synthetic private audio".utf8)
        try guestAudio.write(to: guestMarker); try accountAudio.write(to: accountMarker)
        let guestBefore = try Data(contentsOf: guestURL), accountBefore = try Data(contentsOf: accountURL)
        // Even a compatibility caller without a displayed-owner argument cannot replay a
        // guest inverse into an account source with matching member IDs and revisions.
        do { _ = try await coordinator.undoTranscriptCorrection(sessionID: legacy.id); XCTFail("Undo must remain guest-owned") }
        catch { XCTAssertEqual(error as? AccountError, .staleOperation) }
        XCTAssertTrue(coordinator.canUndoCorrection(sessionID: legacy.id), "Rejected source replacement keeps the original inverse retryable")
        let expectedRevision = replacement.transcriptSegments[0].revision
        let operations: [() async throws -> MeetingSession] = [
            { try await coordinator.editTranscriptText(sessionID: legacy.id, segmentID: memberID, text: "Stale guest edit",
                expectedRevision: expectedRevision, expectedOwnership: .guest) },
            { try await coordinator.reassignSegments(sessionID: legacy.id, segmentIDs: [memberID], to: speakerB, expectedOwnership: .guest) },
            { try await coordinator.renameSpeaker(sessionID: legacy.id, speakerID: speakerA, to: "Stale name", expectedOwnership: .guest) },
            { try await coordinator.nameUnknownSegment(sessionID: legacy.id, segmentID: memberID, displayName: "Stale new participant", expectedOwnership: .guest) },
            { try await coordinator.editSpeakers(sessionID: legacy.id, edits: .init(names: [speakerA: "Stale roster"]), expectedOwnership: .guest) },
            { try await coordinator.setLocalUserSpeaker(sessionID: legacy.id, speakerID: speakerA, expectedOwnership: .guest) },
            { try await coordinator.renameSession(sessionID: legacy.id, to: "Stale title", expectedOwnership: .guest) },
            { try await coordinator.deleteAudio(sessionID: legacy.id, expectedOwnership: .guest) }
        ]
        for operation in operations {
            do { _ = try await operation(); XCTFail("Displayed guest commands cannot enter the account source") }
            catch { XCTAssertEqual(error as? AccountError, .staleOperation) }
        }
        do { try await coordinator.deleteSession(id: legacy.id, expectedOwnership: .guest); XCTFail("Stale guest confirmation cannot delete the account source") }
        catch { XCTAssertEqual(error as? AccountError, .staleOperation) }
        XCTAssertEqual(try Data(contentsOf: guestMarker), guestAudio)
        XCTAssertEqual(try Data(contentsOf: accountMarker), accountAudio)
        XCTAssertEqual(try Data(contentsOf: guestURL), guestBefore)
        XCTAssertEqual(try Data(contentsOf: accountURL), accountBefore)
        try await accountStore.delete(id: legacy.id)
        let restored = try await coordinator.undoTranscriptCorrection(sessionID: legacy.id, expectedOwnership: .guest)
        XCTAssertEqual(restored.transcriptSegments, legacy.transcriptSegments,
                       "After the original source becomes visible, its retained inverse still restores only guest words")
        await coordinator.shutdownForTermination()
        await facade.finishProfileTransition()
    }

    func testDesktopParagraphActionsKeepMemberEditsAndBatchSpeakerUndo() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let disk = MeetingSessionStore(rootDirectory: dir)
        var (session, _, speakerB, _) = self.makeCorrectionSession(state: .completed)
        let template = session.transcriptSegments[0]
        session.transcriptSegments = ["Первое", "второе", "третье", "слово."].enumerated().map { index, text in
            var member = template
            member.id = UUID(); member.text = text
            member.start = .init(value: Int64(index * 500), timescale: 1000)
            member.end = .init(value: Int64(index * 500 + 400), timescale: 1000)
            member.nativePrecision = .word; member.nativeUnitID = "synthetic-desktop-word-\(index)"
            member.nativeTiming = .init(start: Double(index) / 2, end: Double(index) / 2 + 0.4)
            return member
        }
        try await disk.create(session)
        let store = GatedThrowingSaveStore(inner: disk, recorder: EventRecorder())
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
            processing: StubProcessingController(), audioArbiter: StubArbiter())
        let paragraphs = try await MeetingTranscriptExporter.readingParagraphs(for: session)
        let projection = MeetingResultTranscriptProjection(session: session, paragraphs: paragraphs)
        let row = try XCTUnwrap(projection.rows(matching: .init(session), includeEchoes: false).first)
        XCTAssertEqual(row.memberIDs, session.transcriptSegments.map(\.id))
        let text = row.paragraph.text, member = session.transcriptSegments[1]
        let edit = try XCTUnwrap(DictionaryInlineTextEdit(sourceText: text, range: (text as NSString).range(of: "второе")))
        let edits = try MeetingTranscriptTextCorrection.edits(in: row.paragraph, at: 0, for: edit, replacement: "Исправлено")
        XCTAssertEqual(edits, [.init(segmentID: member.id, text: "Исправлено", expectedRevision: member.revision)])
        let unchanged = try await disk.load(id: session.id)
        XCTAssertEqual(unchanged?.transcriptSegments, session.transcriptSegments)
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id), "An abandoned field creates no correction")
        let edited = try await coordinator.editTranscriptTexts(sessionID: session.id, edits: edits)
        XCTAssertEqual(edited.transcriptSegments[0], session.transcriptSegments[0])
        XCTAssertEqual(edited.transcriptSegments[2], session.transcriptSegments[2])
        XCTAssertEqual(edited.transcriptSegments[1].text, "Исправлено")
        XCTAssertEqual(edited.transcriptSegments[1].nativeTiming, member.nativeTiming)
        XCTAssertEqual(edited.transcriptSegments[1].nativeUnitID, member.nativeUnitID)
        let restored = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(restored.transcriptSegments, session.transcriptSegments)
        let savesBeforeBatch = await store.savedEventCounts.count
        let assigned = try await coordinator.reassignSegments(sessionID: session.id, segmentIDs: row.memberIDs, to: speakerB)
        let savesAfterBatch = await store.savedEventCounts.count
        XCTAssertEqual(savesAfterBatch, savesBeforeBatch + 1)
        XCTAssertTrue(assigned.transcriptSegments.allSatisfy { $0.speakerID == speakerB })
        XCTAssertEqual(assigned.transcriptSegments.map(\.nativeTiming), session.transcriptSegments.map(\.nativeTiming))
        let undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(undone.transcriptSegments, session.transcriptSegments)
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id), "The paragraph assignment is exactly one undo")
    }

    func testBatchSpeakerCorrectionIsOneSaveAndUndoIncludingOwnerAndManualProvenance() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let realStore = MeetingSessionStore(rootDirectory: dir)
        var (session, speakerA, speakerB, _) = self.makeCorrectionSession(state: .completed)
        session.speakers[0].isLocalUser = true
        let template = session.transcriptSegments[0]
        let flags: [Bool?] = [nil, false, true, nil]
        session.transcriptSegments = flags.enumerated().map { index, flag in
            var segment = template
            segment.id = UUID()
            segment.start = .init(value: Int64(index * 2), timescale: 1)
            segment.end = .init(value: Int64(index * 2 + 1), timescale: 1)
            segment.isUserSpeakerAssigned = flag
            segment.speakerID = index == 3 ? speakerB : speakerA
            return segment
        }
        try await realStore.create(session)
        let store = GatedThrowingSaveStore(inner: realStore, recorder: EventRecorder())
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
            processing: StubProcessingController(), audioArbiter: StubArbiter())
        let selected = Array(session.transcriptSegments.prefix(3).map(\.id))
        let corrected = try await coordinator.reassignSegments(sessionID: session.id,
            segmentIDs: selected + [selected[0]], to: speakerB)
        let savesAfterCorrection = await store.savedEventCounts.count
        XCTAssertEqual(savesAfterCorrection, 1, "One selection must produce one durable transaction")
        XCTAssertEqual(corrected.speakers, session.speakers, "Fragment corrections cannot change owner recognition")
        for index in session.transcriptSegments.indices {
            var expected = session.transcriptSegments[index]
            if index < 3 {
                expected.speakerID = speakerB
                expected.speakerAttribution = nil
                expected.speakerAttributionInference = nil
                expected.attributionState = .assigned
                expected.overlap = .none
                expected.isUserSpeakerAssigned = true
                expected.revision += 1
            }
            XCTAssertEqual(corrected.transcriptSegments[index], expected)
        }
        let disk = try await realStore.load(id: session.id)
        XCTAssertEqual(disk?.transcriptSegments, corrected.transcriptSegments)
        let repeated = try await coordinator.reassignSegments(sessionID: session.id, segmentIDs: selected, to: speakerB)
        XCTAssertEqual(repeated.transcriptSegments, corrected.transcriptSegments)
        let savesAfterRepeat = await store.savedEventCounts.count
        XCTAssertEqual(savesAfterRepeat, 1)
        let undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(undone.transcriptSegments, session.transcriptSegments,
                       "One undo restores nil, false and true provenance exactly")
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
        let ownerCorrected = try await coordinator.reassignSegment(sessionID: session.id,
            segmentID: session.transcriptSegments[3].id, to: speakerA)
        XCTAssertEqual(ownerCorrected.transcriptSegments[3].speakerID, speakerA)
        XCTAssertTrue(ownerCorrected.transcriptSegments[3].isUserSpeakerAssigned == true)
        XCTAssertEqual(ownerCorrected.speakers.filter(\.isLocalUser).map(\.id), [speakerA])
    }

    func testThousandWordParticipantCorrectionKeepsNativeMembersAndUsesOneTransactionAndUndo() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let realStore = MeetingSessionStore(rootDirectory: dir)
        var (session, _, speakerB, _) = self.makeCorrectionSession(state: .completed)
        let template = session.transcriptSegments[0]
        let epoch = MeetingAnalysisEpochID(trackID: template.sourceTrackID, ordinal: 0)
        let token = MeetingBackendSpeakerToken(analysisEpochID: epoch, label: "synthetic-owner")
        let selectedCount = 1_000
        let flags: [Bool?] = [nil, false, true]
        session.endedAt = session.startedAt.addingTimeInterval(Double(selectedCount + 1))
        session.transcriptSegments = (0...selectedCount).map { index in
            var word = template
            word.id = UUID()
            word.start = .init(value: Int64(index), timescale: 1)
            word.end = .init(value: Int64(index + 1), timescale: 1)
            word.text = "Synthetic \(index)"
            word.isUserSpeakerAssigned = flags[index % flags.count]
            word.attributionState = .assigned
            word.nativePrecision = .word
            word.nativeUnitID = "synthetic-native-\(index)"
            word.nativeSpeakerAssignment = .assigned(token)
            word.nativeTiming = .init(start: Double(index), end: Double(index + 1))
            return word
        }
        try await realStore.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: realStore)
        let store = GatedThrowingSaveStore(inner: realStore, recorder: EventRecorder())
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
            processing: StubProcessingController(), audioArbiter: StubArbiter())
        let selectedIDs = Array(session.transcriptSegments.prefix(selectedCount).map(\.id).reversed())
        let corrected = try await coordinator.reassignSegments(sessionID: session.id,
            segmentIDs: selectedIDs + [selectedIDs[0]], to: speakerB)
        var expected = session.transcriptSegments
        for index in 0..<selectedCount {
            expected[index].speakerID = speakerB
            expected[index].isUserSpeakerAssigned = true
            expected[index].revision += 1
        }
        XCTAssertEqual(corrected.transcriptSegments, expected,
                       "Selected words change participant provenance only; the unselected sentinel stays exact")
        XCTAssertEqual(corrected.audioTracks, session.audioTracks)
        XCTAssertEqual(corrected.speakers, session.speakers)
        let savesAfterCorrection = await store.savedEventCounts.count
        XCTAssertEqual(savesAfterCorrection, 1, "A long group still owns one save")
        let saved = try await realStore.load(id: session.id)
        XCTAssertEqual(saved?.transcriptSegments, expected)
        let undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(undone.transcriptSegments, session.transcriptSegments,
                       "One gesture has one inverse for all selected words and their prior optional flags")
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
        let savesAfterUndo = await store.savedEventCounts.count
        XCTAssertEqual(savesAfterUndo, 2)
        let restored = try await realStore.load(id: session.id)
        XCTAssertEqual(restored?.transcriptSegments, session.transcriptSegments)
    }

    func testBatchSpeakerCorrectionValidatesAllMembersAndTargetBeforeSaving() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let realStore = MeetingSessionStore(rootDirectory: dir)
        let (session, _, speakerB, segmentID) = self.makeCorrectionSession(state: .completed)
        try await realStore.create(session)
        let store = GatedThrowingSaveStore(inner: realStore, recorder: EventRecorder())
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
            processing: StubProcessingController(), audioArbiter: StubArbiter())
        for missingMember in [true, false] {
            do {
                _ = try await coordinator.reassignSegments(sessionID: session.id,
                    segmentIDs: missingMember ? [segmentID, UUID()] : [segmentID],
                    to: missingMember ? speakerB : UUID())
                XCTFail("Invalid batch must fail")
            } catch let error as MeetingDomainError {
                XCTAssertEqual(error, missingMember ? .segmentNotFound : .speakerNotFound)
            }
        }
        let saveCount = await store.savedEventCounts.count
        XCTAssertEqual(saveCount, 0)
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
        let disk = try await realStore.load(id: session.id)
        XCTAssertEqual(disk?.transcriptSegments, session.transcriptSegments)
    }

    func testBatchSpeakerCorrectionAndUndoSaveFailuresKeepDiskAndInverseAtomic() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let realStore = MeetingSessionStore(rootDirectory: dir)
        var (session, _, speakerB, _) = self.makeCorrectionSession(state: .completed)
        var second = session.transcriptSegments[0]
        second.id = UUID(); second.start = .init(value: 3, timescale: 1); second.end = .init(value: 4, timescale: 1)
        second.isUserSpeakerAssigned = false
        session.transcriptSegments.append(second)
        try await realStore.create(session)
        let store = GatedThrowingSaveStore(inner: realStore, recorder: EventRecorder())
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
            processing: StubProcessingController(), audioArbiter: StubArbiter())
        let ids = session.transcriptSegments.map(\.id)
        await store.throwOnNextSave()
        do {
            _ = try await coordinator.reassignSegments(sessionID: session.id, segmentIDs: ids, to: speakerB)
            XCTFail("Expected failed correction save")
        } catch {}
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
        let originalDisk = try await realStore.load(id: session.id)
        XCTAssertEqual(originalDisk?.transcriptSegments, session.transcriptSegments)
        let corrected = try await coordinator.reassignSegments(sessionID: session.id, segmentIDs: ids, to: speakerB)
        await store.throwOnNextSave()
        do {
            _ = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
            XCTFail("Expected failed undo save")
        } catch {}
        XCTAssertTrue(coordinator.canUndoCorrection(sessionID: session.id))
        let correctedDisk = try await realStore.load(id: session.id)
        XCTAssertEqual(correctedDisk?.transcriptSegments, corrected.transcriptSegments)
        let undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(undone.transcriptSegments, session.transcriptSegments)
        XCTAssertNil(undone.transcriptSegments[0].containsPrivacyReplacement,
                     "A mask introduced by the edit cannot become evidence for the original wording")
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
    }

    func testOwnerAliasProvenanceIsExplicitAndUndoRestoresEveryLegacyValue() async throws {
        for originalFlag: Bool? in [nil, false, true] {
            let dir = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MeetingSessionStore(rootDirectory: dir)
            var (session, speakerA, speakerB, _) = self.makeCorrectionSession(state: .completed)
            session.speakers[0].isLocalUser = true
            session.speakers[0].usesCustomDisplayName = originalFlag
            session.speakers[1].usesCustomDisplayName = originalFlag
            try await store.create(session)
            let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
                processing: StubProcessingController(), audioArbiter: StubArbiter())
            let renamed = try await coordinator.renameSpeaker(sessionID: session.id, speakerID: speakerA, to: "Synthetic alias")
            XCTAssertEqual(renamed.speakers[0].usesCustomDisplayName, true)
            XCTAssertTrue(renamed.speakers[0].isLocalUser)
            var restored = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
            XCTAssertEqual(restored.speakers, session.speakers)
            let batch = try await coordinator.renameSpeakers(sessionID: session.id,
                names: [speakerA: "Synthetic owner", speakerB: "Synthetic guest"])
            XCTAssertTrue(batch.speakers.allSatisfy { $0.usesCustomDisplayName == true })
            restored = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
            XCTAssertEqual(restored.speakers, session.speakers)
            XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
        }
    }

    func testCorrectingProjectedOwnerToRawSpeakerPersistsAndUndoRestoresReading() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var (session, speakerA, speakerB, _) = self.makeCorrectionSession(state: .completed)
        session.transcriptCoverageGaps = nil
        session.transcriptTimeDomain = .meetingRelative
        session.transcriptIsComplete = true
        let template = session.transcriptSegments[0]
        session.transcriptSegments = (0..<5).map { index in
            var word = template
            word.id = UUID()
            word.start = .init(value: Int64(index * 4), timescale: 10)
            word.end = .init(value: Int64(index * 4 + 3), timescale: 10)
            word.text = "Synthetic \(index)"
            word.originalText = nil
            word.revision = 0
            word.status = .final
            word.completeness = .complete
            word.speakerID = index == 2 ? speakerB : speakerA
            word.overlap = .none
            word.attributionState = .assigned
            if index == 1 || index == 2 || index == 3 {
                if index != 2 { word.speakerID = nil }
                word.overlap = .ambiguous
                word.attributionState = .overlappingSpeakers
            }
            return word
        }
        let targetID = session.transcriptSegments[2].id
        XCTAssertEqual(MeetingTranscriptExporter.speakerPresentations(in: session)[targetID]?.participantID, speakerA)
        XCTAssertEqual(session.transcriptSegments[2].speakerID, speakerB)
        XCTAssertNil(session.transcriptSegments[2].speakerAttribution)
        try await store.create(session)
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        let corrected = try await coordinator.reassignSegment(sessionID: session.id, segmentID: targetID, to: speakerB)
        XCTAssertEqual(corrected.transcriptSegments[2].speakerID, speakerB)
        XCTAssertEqual(corrected.transcriptSegments[2].revision, 1)
        XCTAssertEqual(MeetingTranscriptExporter.speakerPresentations(in: corrected)[targetID]?.participantID, speakerB)
        for index in session.transcriptSegments.indices {
            var expected = session.transcriptSegments[index]
            if index == 2 {
                expected.revision = 1
                expected.isUserSpeakerAssigned = true
                expected.overlap = .none
                expected.attributionState = .assigned
            }
            XCTAssertEqual(corrected.transcriptSegments[index], expected)
        }
        let persisted = try await store.load(id: session.id)
        // The archive preserves dates and correction evidence exactly.
        XCTAssertEqual(persisted?.updatedAt, corrected.updatedAt)
        XCTAssertEqual(persisted?.transcriptSegments, corrected.transcriptSegments)
        XCTAssertEqual(persisted?.speakers, corrected.speakers)

        let repeated = try await coordinator.reassignSegment(sessionID: session.id, segmentID: targetID, to: speakerB)
        XCTAssertEqual(repeated, persisted)
        let undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(undone.transcriptSegments, session.transcriptSegments)
        XCTAssertEqual(MeetingTranscriptExporter.speakerPresentations(in: undone)[targetID]?.participantID, speakerA)
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id), "A no-op selection must not add another undo entry")
        let persistedUndo = try await store.load(id: session.id)
        XCTAssertEqual(persistedUndo?.transcriptSegments, session.transcriptSegments)
    }

    func testUndoRestoresExactPriorStateForEachCorrectionType() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var (session, speakerA, speakerB, segmentID) = self.makeCorrectionSession(state: .completed)
        let targetIndex = try XCTUnwrap(session.transcriptSegments.firstIndex { $0.id == segmentID })
        session.transcriptSegments[targetIndex].isUserSpeakerAssigned = false
        session.transcriptSegments[targetIndex].speakerAttributionInference = .init(rule: .incomingSpeaker,
            originalState: .unassigned, originalOverlap: .none, precedingSegmentID: UUID(), followingSegmentID: UUID())
        try await store.create(session)

        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        _ = try await coordinator.renameSpeaker(sessionID: session.id, speakerID: speakerA, to: "Renamed")
        var undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(undone.speakers, session.speakers)
        XCTAssertEqual(undone.transcriptSegments, session.transcriptSegments)

        let reassigned = try await coordinator.reassignSegment(sessionID: session.id, segmentID: segmentID, to: speakerB)
        XCTAssertNil(reassigned.transcriptSegments.first { $0.id == segmentID }?.speakerAttributionInference)
        undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(undone.speakers, session.speakers)
        XCTAssertEqual(undone.transcriptSegments, session.transcriptSegments)

        let merged = try await coordinator.mergeSpeakers(sessionID: session.id, source: speakerA, into: speakerB)
        XCTAssertNil(merged.transcriptSegments.first { $0.id == segmentID }?.speakerAttributionInference)
        undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(undone.speakers, session.speakers)
        XCTAssertEqual(undone.transcriptSegments, session.transcriptSegments)

        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
    }

    func testUndoNamingUnknownRestoresOnlyThatUnknownSegment() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let fixture = self.makeCorrectionSession(state: .completed)
        var session = fixture.0
        let segmentID = fixture.3
        session.transcriptSegments[0].speakerID = nil
        session.transcriptSegments[0].isUserSpeakerAssigned = false
        session.transcriptSegments[0].overlap = .ambiguous
        session.transcriptSegments[0].attributionState = .overlappingSpeakers
        let original = session.transcriptSegments[0]
        try await store.create(session)
        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: StubCaptureController(),
            processing: StubProcessingController(),
            audioArbiter: StubArbiter()
        )

        let named = try await coordinator.nameUnknownSegment(
            sessionID: session.id,
            segmentID: segmentID,
            displayName: "Guest"
        )
        XCTAssertEqual(named.speakers.count, session.speakers.count + 1)
        XCTAssertEqual(named.transcriptSegments[0].attributionState, .assigned)
        XCTAssertEqual(named.transcriptSegments[0].isUserSpeakerAssigned, true)
        XCTAssertEqual(named.speakers.last?.usesCustomDisplayName, true)

        let undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(undone.transcriptSegments[0], original)
        XCTAssertEqual(undone.speakers, session.speakers)
    }

    func testFailedCorrectionSaveLeavesNoUndoEntryAndDiskUnchanged() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let realStore = MeetingSessionStore(rootDirectory: dir)
        let (session, speakerA, _, _) = self.makeCorrectionSession(state: .completed)
        try await realStore.create(session)

        let recorder = EventRecorder()
        let gatedStore = GatedThrowingSaveStore(inner: realStore, recorder: recorder)
        await gatedStore.throwOnNextSave()
        let coordinator = MeetingSessionCoordinator(
            store: gatedStore, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        do {
            _ = try await coordinator.renameSpeaker(sessionID: session.id, speakerID: speakerA, to: "Renamed")
            XCTFail("Expected the save failure to propagate")
        } catch {}

        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
        let reloaded = try await realStore.load(id: session.id)
        XCTAssertEqual(reloaded?.speakers.first(where: { $0.id == speakerA })?.displayName, "Speaker A")
    }

    func testFailedUndoSaveRePushesCorrectionAndCanUndoStaysTrue() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let realStore = MeetingSessionStore(rootDirectory: dir)
        let (session, speakerA, _, _) = self.makeCorrectionSession(state: .completed)
        try await realStore.create(session)

        let recorder = EventRecorder()
        let gatedStore = GatedThrowingSaveStore(inner: realStore, recorder: recorder)
        let coordinator = MeetingSessionCoordinator(
            store: gatedStore, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        _ = try await coordinator.renameSpeaker(sessionID: session.id, speakerID: speakerA, to: "Renamed")
        XCTAssertTrue(coordinator.canUndoCorrection(sessionID: session.id))

        await gatedStore.throwOnNextSave()
        do {
            _ = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
            XCTFail("Expected the undo save failure to propagate")
        } catch {}

        XCTAssertTrue(coordinator.canUndoCorrection(sessionID: session.id))
        let reloaded = try await realStore.load(id: session.id)
        XCTAssertEqual(reloaded?.speakers.first(where: { $0.id == speakerA })?.displayName, "Renamed")

        let undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(undone.speakers.first(where: { $0.id == speakerA })?.displayName, "Speaker A")
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
    }

    /// When the inverse's target is gone, undo drops the stale entry, throws
    /// `.noCorrectionToUndo`, and never saves — whatever other mutation produced is left as-is.
    func testUndoWithGoneInverseTargetDropsEntryAndSavesNothing() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let (session, _, speakerB, segmentID) = self.makeCorrectionSession(state: .completed)
        try await store.create(session)

        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        _ = try await coordinator.reassignSegment(sessionID: session.id, segmentID: segmentID, to: speakerB)
        XCTAssertTrue(coordinator.canUndoCorrection(sessionID: session.id))

        // Segment vanishes from under the undo stack: save without it, bypassing the coordinator.
        let loaded = try await store.load(id: session.id)
        var mutated = try XCTUnwrap(loaded)
        mutated.transcriptSegments.removeAll { $0.id == segmentID }
        try await store.save(mutated)

        do {
            _ = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
            XCTFail("Expected undo to throw when the inverse target no longer exists")
        } catch let error as MeetingCoordinatorError {
            guard case .noCorrectionToUndo = error else {
                return XCTFail("Expected .noCorrectionToUndo, got \(error)")
            }
        }

        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id), "the stale entry must be dropped")
        let reloaded = try await store.load(id: session.id)
        XCTAssertEqual(reloaded?.transcriptSegments.count, mutated.transcriptSegments.count, "undo must never save on a dropped entry")
        XCTAssertFalse(reloaded?.transcriptSegments.contains { $0.id == segmentID } ?? true)
    }

    func testCorrectionRefusedWhileProcessingSameSession() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let (session, speakerA, _, _) = self.makeCorrectionSession(state: .interrupted)
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)

        let processing = GatedProcessingController()
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: processing, audioArbiter: StubArbiter()
        )
        await coordinator.ensureRestored()
        let retryTask = Task { try await coordinator.retryProcessing(sessionID: session.id) }

        for _ in 0..<40 {
            if case .processing = coordinator.state { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        guard case .processing = coordinator.state else {
            return XCTFail("retryProcessing did not reach .processing")
        }

        do {
            _ = try await coordinator.renameSpeaker(sessionID: session.id, speakerID: speakerA, to: "Renamed")
            XCTFail("Expected correction to throw while processing")
        } catch let error as MeetingCoordinatorError {
            guard case .activityInProgress = error else {
                return XCTFail("Expected .activityInProgress, got \(error)")
            }
        }

        do {
            _ = try await coordinator.editTranscriptText(sessionID: session.id, segmentID: session.transcriptSegments[0].id, text: "Correction", expectedRevision: 1)
            XCTFail("Text edit must fail while processing")
        } catch let error as MeetingCoordinatorError {
            guard case .activityInProgress = error else { return XCTFail("Expected activityInProgress, got \(error)") }
        }
        processing.openGate()
        _ = try await retryTask.value
    }

    func testSecondCorrectionRefusedWhileFirstInFlight() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let realStore = MeetingSessionStore(rootDirectory: dir)
        let (session, speakerA, speakerB, _) = self.makeCorrectionSession(state: .completed)
        try await realStore.create(session)

        let recorder = EventRecorder()
        let gatedStore = GatedThrowingSaveStore(inner: realStore, recorder: recorder)
        await gatedStore.closeGate()
        let coordinator = MeetingSessionCoordinator(
            store: gatedStore, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        let firstTask = Task { try await coordinator.renameSpeaker(sessionID: session.id, speakerID: speakerA, to: "First") }

        for _ in 0..<40 {
            if await recorder.events.contains("store.save.start") { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let eventsSoFar = await recorder.events
        XCTAssertTrue(eventsSoFar.contains("store.save.start"))

        do {
            _ = try await coordinator.renameSpeaker(sessionID: session.id, speakerID: speakerB, to: "Second")
            XCTFail("Expected the second correction to throw while the first is in flight")
        } catch let error as MeetingCoordinatorError {
            guard case .activityInProgress = error else {
                return XCTFail("Expected .activityInProgress, got \(error)")
            }
        }

        await gatedStore.openGate()
        _ = try await firstTask.value
    }

    func testRetryByIDRefusedWhileCorrectionIsParked() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let realStore = MeetingSessionStore(rootDirectory: dir)
        let (session, speakerA, _, _) = self.makeCorrectionSession(state: .interrupted)
        try await realStore.create(session)

        let recorder = EventRecorder()
        let gatedStore = GatedThrowingSaveStore(inner: realStore, recorder: recorder)
        let coordinator = MeetingSessionCoordinator(
            store: gatedStore, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )
        // Restore first (it saves the reclassified session itself) so closing the gate below
        // only blocks the correction's save, not ensureRestored's own.
        await coordinator.ensureRestored()
        await gatedStore.closeGate()
        // ensureRestored() already recorded a save start, so only a start after this point shows the correction parked.
        let saveStartsBeforeCorrection = await recorder.events.filter { $0 == "store.save.start" }.count

        let correctionTask = Task { try await coordinator.renameSpeaker(sessionID: session.id, speakerID: speakerA, to: "Held") }

        var saveStartsAfterParking = saveStartsBeforeCorrection
        for _ in 0..<400 {
            saveStartsAfterParking = await recorder.events.filter { $0 == "store.save.start" }.count
            if saveStartsAfterParking > saveStartsBeforeCorrection { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertGreaterThan(saveStartsAfterParking, saveStartsBeforeCorrection)

        do {
            _ = try await coordinator.retryProcessing(sessionID: session.id)
            XCTFail("Expected retryProcessing to throw while a correction is parked")
        } catch let error as MeetingCoordinatorError {
            // O3: the mutation gate, not real activity, is the blocker here.
            guard case .maintenanceInProgress = error else {
                return XCTFail("Expected .maintenanceInProgress, got \(error)")
            }
        }

        await gatedStore.openGate()
        _ = try await correctionTask.value
    }

    func testDeleteSessionRefusedWhileCorrectionInFlightAndCorrectionRefusedWhileDeleting() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let realStore = MeetingSessionStore(rootDirectory: dir)
        let (session, speakerA, _, _) = self.makeCorrectionSession(state: .completed)
        try await realStore.create(session)

        // Part 1: deleteSession refused while a correction is in flight.
        let recorder = EventRecorder()
        let gatedStore = GatedThrowingSaveStore(inner: realStore, recorder: recorder)
        await gatedStore.closeGate()
        let coordinator = MeetingSessionCoordinator(
            store: gatedStore, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        let correctionTask = Task { try await coordinator.renameSpeaker(sessionID: session.id, speakerID: speakerA, to: "Held") }
        for _ in 0..<40 {
            if await recorder.events.contains("store.save.start") { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let eventsAfterParking = await recorder.events
        XCTAssertTrue(eventsAfterParking.contains("store.save.start"))

        do {
            try await coordinator.deleteSession(id: session.id)
            XCTFail("Expected deleteSession to throw while a correction is in flight")
        } catch let error as MeetingCoordinatorError {
            guard case .maintenanceInProgress = error else {
                return XCTFail("Expected .maintenanceInProgress, got \(error)")
            }
        }

        await gatedStore.openGate()
        _ = try await correctionTask.value

        // Part 2: correction refused while a delete is mid-flight (isDeleting).
        let deleteGateStore = GatedDeleteStore(inner: realStore, recorder: recorder)
        let deleteCoordinator = MeetingSessionCoordinator(
            store: deleteGateStore, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        let deleteTask = Task { try await deleteCoordinator.deleteSession(id: session.id) }
        for _ in 0..<40 {
            if await recorder.events.contains("store.delete.start") { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let eventsAfterDeleteStart = await recorder.events
        XCTAssertTrue(eventsAfterDeleteStart.contains("store.delete.start"))

        do {
            _ = try await deleteCoordinator.renameSpeaker(sessionID: session.id, speakerID: speakerA, to: "During delete")
            XCTFail("Expected correction to throw while deleteSession is mid-flight")
        } catch let error as MeetingCoordinatorError {
            guard case .activityInProgress = error else {
                return XCTFail("Expected .activityInProgress, got \(error)")
            }
        }

        await deleteGateStore.openGate()
        try await deleteTask.value
    }

    // MARK: - Regression: correction flushes a queued stale-copy persistence before mutating

    func testCorrectionFlushesQueuedPersistenceBeforeMutating() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let (session, speakerA, _, _) = self.makeCorrectionSession(state: .interrupted)
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)

        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )
        await coordinator.ensureRestored()
        XCTAssertEqual(coordinator.activeSession?.id, session.id)

        // Dismiss the active offer: enqueues a stale-copy persistence write stamping recoveryResolvedAt.
        try coordinator.resetForNewMeeting()

        let corrected = try await coordinator.renameSpeaker(sessionID: session.id, speakerID: speakerA, to: "Renamed")
        XCTAssertEqual(corrected.speakers.first(where: { $0.id == speakerA })?.displayName, "Renamed")

        let reloaded = try await store.load(id: session.id)
        XCTAssertNotNil(reloaded?.recoveryResolvedAt)
        XCTAssertEqual(reloaded?.speakers.first(where: { $0.id == speakerA })?.displayName, "Renamed")
    }

    func testUndoStackClearedByRetryProcessing() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let (session, speakerA, _, _) = self.makeCorrectionSession(state: .interrupted)
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)

        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )
        await coordinator.ensureRestored()

        _ = try await coordinator.renameSpeaker(sessionID: session.id, speakerID: speakerA, to: "Renamed")
        XCTAssertTrue(coordinator.canUndoCorrection(sessionID: session.id))

        _ = try await coordinator.retryProcessing(sessionID: session.id)
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
    }

    func testArbiterThrowingRetryLeavesUndoStackIntact() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let (session, speakerA, _, _) = self.makeCorrectionSession(state: .interrupted)
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)

        let arbiter = ThrowOnceArbiter()
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: arbiter
        )
        await coordinator.ensureRestored()
        XCTAssertEqual(coordinator.activeSession?.id, session.id)

        _ = try await coordinator.renameSpeaker(sessionID: session.id, speakerID: speakerA, to: "Renamed")
        XCTAssertTrue(coordinator.canUndoCorrection(sessionID: session.id))

        do {
            _ = try await coordinator.retryProcessing()
            XCTFail("Expected retryProcessing to throw when the arbiter refuses the lease")
        } catch {}

        XCTAssertTrue(
            coordinator.canUndoCorrection(sessionID: session.id),
            "a lease failure before the undo stack is cleared must leave the prior correction undoable"
        )
    }

    func testUndoStackCapsAt50Entries() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let (session, speakerA, _, _) = self.makeCorrectionSession(state: .completed)
        try await store.create(session)

        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        for index in 0..<51 {
            _ = try await coordinator.renameSpeaker(sessionID: session.id, speakerID: speakerA, to: "Name \(index)")
        }

        var undoCount = 0
        while coordinator.canUndoCorrection(sessionID: session.id) {
            _ = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
            undoCount += 1
        }
        XCTAssertEqual(undoCount, 50)
    }

    // MARK: - Batched speaker rename (Assign speakers sheet)

    private nonisolated final class CorrectionPrivacyIdentity: @unchecked Sendable {
        private let lock = NSLock()
        private var value = "synthetic-correction-privacy-v1"
        var current: String { self.lock.withLock { self.value } }
        func change() { self.lock.withLock { self.value = "synthetic-correction-privacy-v2" } }
    }

    @MainActor
    private final class ColdCorrectionRedactor: TranscriptTextRedacting {
        enum Behavior: CaseIterable {
            case ready, preparationFailure, suspendedPreparation, changedPreparationIdentity
            case changedRedactionIdentity, cancelledRedaction
        }
        enum Failure: Error { case preparation, notPrepared }
        private nonisolated let identity = CorrectionPrivacyIdentity()
        nonisolated var checkpointIdentity: String? { self.identity.current }
        var behavior = Behavior.ready
        var isReady = false
        var started: AsyncStream<Void>.Continuation?
        private var waiter: CheckedContinuation<Void, Never>?
        private(set) var preparations = 0
        private(set) var inputs: [String] = []
        @MainActor func prepareForMeeting() async throws {
            self.preparations += 1
            switch self.behavior {
            case .preparationFailure: throw Failure.preparation
            case .suspendedPreparation:
                self.started?.yield(())
                // Native preparation can ignore cancellation until it has drained.
                await withCheckedContinuation { self.waiter = $0 }
            case .changedPreparationIdentity: self.identity.change()
            default: break
            }
            self.isReady = true
        }
        func release() { self.waiter?.resume(); self.waiter = nil }
        @MainActor func redactWithSpans(_ text: String) async throws -> TranscriptTextRedaction {
            guard self.isReady else { throw Failure.notPrepared }
            self.inputs.append(text)
            if self.behavior == .changedRedactionIdentity { self.identity.change() }
            if self.behavior == .cancelledRedaction { withUnsafeCurrentTask { $0?.cancel() } }
            let source = text as NSString
            let range = source.range(of: "synthetic-secret")
            guard range.location != NSNotFound else { return .init(text: text, spans: []) }
            return .init(text: source.replacingCharacters(in: range, with: "[PRIVATE]"),
                spans: [.init(range: range, replacement: "[PRIVATE]")])
        }
    }

    func testColdTranscriptCorrectionAndUndoPreparePrivacyBeforePublication() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let fixture = self.makeCorrectionSession(state: .completed)
        var session = fixture.session
        session.piiRedactionEnabled = true
        try await store.create(session)
        let redactor = ColdCorrectionRedactor()
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
            processing: StubProcessingController(), audioArbiter: StubArbiter(), redactorProvider: { redactor })
        let edited = try await coordinator.editTranscriptText(sessionID: session.id, segmentID: fixture.segmentID,
            text: "New synthetic-secret speech", expectedRevision: session.transcriptSegments[0].revision)
        XCTAssertEqual(redactor.preparations, 1)
        XCTAssertEqual(edited.transcriptSegments[0].text, "New [PRIVATE] speech")
        XCTAssertNil(edited.transcriptSegments[0].originalText)
        XCTAssertEqual(edited.transcriptSegments[0].isUserTextEdited, true)
        XCTAssertEqual(edited.transcriptSegments[0].start, session.transcriptSegments[0].start)
        XCTAssertEqual(edited.transcriptSegments[0].end, session.transcriptSegments[0].end)
        redactor.isReady = false
        let undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(redactor.preparations, 2, "Undo after model eviction is another privacy publication")
        XCTAssertEqual(undone.transcriptSegments, session.transcriptSegments)
        XCTAssertEqual(undone.transcriptSegments[0].isUserTextEdited, session.transcriptSegments[0].isUserTextEdited,
                       "Undo restores provenance together with wording and revision")
        let persisted = try await store.load(id: session.id)
        XCTAssertEqual(persisted?.transcriptSegments, session.transcriptSegments)
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
    }

    func testTranscriptCorrectionUndoRestoresEveryPrivacyReplacementState() async throws {
        for priorReplacement: Bool? in [nil, false, true] {
            let dir = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MeetingSessionStore(rootDirectory: dir)
            let fixture = self.makeCorrectionSession(state: .completed)
            var session = fixture.session
            session.piiRedactionEnabled = true
            session.transcriptSegments[0].containsPrivacyReplacement = priorReplacement
            try await store.create(session)
            let redactor = ColdCorrectionRedactor()
            let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
                processing: StubProcessingController(), audioArbiter: StubArbiter(), redactorProvider: { redactor })
            let edited = try await coordinator.editTranscriptText(sessionID: session.id, segmentID: fixture.segmentID,
                text: "New synthetic-secret speech", expectedRevision: session.transcriptSegments[0].revision)
            XCTAssertEqual(edited.transcriptSegments[0].containsPrivacyReplacement, true)
            XCTAssertEqual(edited.transcriptSegments[0].text, "New [PRIVATE] speech")
            let undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
            XCTAssertEqual(undone.transcriptSegments, session.transcriptSegments)
            XCTAssertEqual(undone.transcriptSegments[0].containsPrivacyReplacement, priorReplacement)
            let persisted = try await store.load(id: session.id)
            XCTAssertEqual(persisted?.transcriptSegments, session.transcriptSegments)
            XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
        }
    }

    func testColdTranscriptCorrectionFailureCancellationAndIdentityChangesAreAtomic() async throws {
        for undo in [false, true] {
            for behavior in ColdCorrectionRedactor.Behavior.allCases where behavior != .ready {
                let dir = self.makeTempDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MeetingSessionStore(rootDirectory: dir)
                let fixture = self.makeCorrectionSession(state: .completed)
                var session = fixture.session
                session.piiRedactionEnabled = true
                try await store.create(session)
                let redactor = ColdCorrectionRedactor()
                let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
                    processing: StubProcessingController(), audioArbiter: StubArbiter(), redactorProvider: { redactor })
                if undo {
                    _ = try await coordinator.editTranscriptText(sessionID: session.id, segmentID: fixture.segmentID,
                        text: "New synthetic-secret speech", expectedRevision: session.transcriptSegments[0].revision)
                }
                let before = try await store.load(id: session.id)
                let inputsBefore = redactor.inputs.count
                redactor.isReady = false
                redactor.behavior = behavior
                let readiness = AsyncStream<Void>.makeStream()
                redactor.started = readiness.continuation
                let operation = Task { @MainActor in
                    if undo { return try await coordinator.undoTranscriptCorrection(sessionID: session.id) }
                    return try await coordinator.editTranscriptText(sessionID: session.id, segmentID: fixture.segmentID,
                        text: "New synthetic-secret speech", expectedRevision: session.transcriptSegments[0].revision)
                }
                if behavior == .suspendedPreparation {
                    var iterator = readiness.stream.makeAsyncIterator()
                    await iterator.next()
                    operation.cancel()
                    redactor.release()
                }
                do { _ = try await operation.value; XCTFail("Invalid privacy preparation/publication must fail") }
                catch {
                    if behavior == .suspendedPreparation || behavior == .cancelledRedaction {
                        XCTAssertTrue(error is CancellationError)
                    } else if behavior == .changedPreparationIdentity || behavior == .changedRedactionIdentity {
                        guard case .changedConfiguration? = error as? MeetingRetainedProcessingCheckpoint.Failure else {
                            return XCTFail("Expected changedConfiguration, got \(error)")
                        }
                    } else { XCTAssertTrue(error is ColdCorrectionRedactor.Failure) }
                }
                readiness.continuation.finish()
                let persisted = try await store.load(id: session.id)
                XCTAssertEqual(persisted, before, "Failed edits/undo must preserve every durable source field")
                XCTAssertEqual(coordinator.canUndoCorrection(sessionID: session.id), undo)
                if behavior == .preparationFailure || behavior == .suspendedPreparation || behavior == .changedPreparationIdentity {
                    XCTAssertEqual(redactor.inputs.count, inputsBefore, "Unprepared or stale resources cannot see transcript text")
                }
                if undo {
                    redactor.behavior = .ready
                    redactor.isReady = false
                    let restored = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
                    XCTAssertEqual(restored.transcriptSegments, session.transcriptSegments)
                    XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id), "Failed undo cannot consume or duplicate its inverse")
                }
            }
        }
    }

    func testSpeakerAttributionCorrectionsAndUndoNeverRequireTranscriptPrivacyModel() async throws {
        for operation in ["reassign", "nameUnknown", "merge"] {
            let dir = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MeetingSessionStore(rootDirectory: dir)
            let fixture = self.makeCorrectionSession(state: .completed)
            var session = fixture.session
            session.piiRedactionEnabled = true
            session.transcriptSegments[0].originalText = "Protected original"
            session.transcriptSegments[0].nativeUnitID = "synthetic-native-word"
            session.transcriptSegments[0].nativePrecision = .word
            session.transcriptSegments[0].nativeTiming = .init(start: 0.1234, end: 0.9876)
            // Native timing and its media-time projection must describe the same word.
            session.transcriptSegments[0].start = .init(value: 123_400, timescale: 1_000_000)
            session.transcriptSegments[0].end = .init(value: 987_600, timescale: 1_000_000)
            if operation == "nameUnknown" { session.transcriptSegments[0].speakerID = nil }
            try session.validateForPersistence()
            try await store.create(session)
            let redactor = ColdCorrectionRedactor()
            redactor.behavior = .preparationFailure
            let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
                processing: StubProcessingController(), audioArbiter: StubArbiter(), redactorProvider: { redactor })
            let corrected: MeetingSession
            switch operation {
            case "reassign": corrected = try await coordinator.reassignSegment(sessionID: session.id,
                segmentID: fixture.segmentID, to: fixture.speakerB)
            case "nameUnknown": corrected = try await coordinator.nameUnknownSegment(sessionID: session.id,
                segmentID: fixture.segmentID, displayName: "Иван Тестов")
            default: corrected = try await coordinator.mergeSpeakers(sessionID: session.id,
                source: fixture.speakerA, into: fixture.speakerB)
            }
            for (original, changed) in zip(session.transcriptSegments, corrected.transcriptSegments) {
                XCTAssertEqual(changed.id, original.id)
                XCTAssertEqual(changed.text, original.text)
                XCTAssertEqual(changed.originalText, original.originalText)
                XCTAssertEqual(changed.start, original.start)
                XCTAssertEqual(changed.end, original.end)
                XCTAssertEqual(changed.nativeUnitID, original.nativeUnitID)
                XCTAssertEqual(changed.nativePrecision, original.nativePrecision)
                XCTAssertEqual(changed.nativeTiming, original.nativeTiming)
                XCTAssertEqual(changed.sourceTrackID, original.sourceTrackID)
            }
            let undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
            XCTAssertEqual(undone.transcriptSegments, session.transcriptSegments)
            XCTAssertEqual(undone.speakers, session.speakers)
            XCTAssertEqual(redactor.preparations, 0)
            XCTAssertTrue(redactor.inputs.isEmpty)
        }
    }

    @MainActor
    private final class SpeakerAliasRedactor: TranscriptTextRedacting {
        private(set) var inputs: [String] = []
        func redactWithSpans(_ text: String) async throws -> TranscriptTextRedaction {
            await MainActor.run { self.inputs.append(text) }
            let source = text as NSString
            let range = source.range(of: "Иван Тестов")
            guard range.location != NSNotFound else { return .init(text: text, spans: []) }
            return .init(text: source.replacingCharacters(in: range, with: "[PERSON]"),
                spans: [.init(range: range, replacement: "[PERSON]")])
        }
    }

    func testSpeakerAliasesAreExplicitMetadataWithAndWithoutTranscriptRedaction() async throws {
        for privacyEnabled in [false, true] {
            let dir = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MeetingSessionStore(rootDirectory: dir)
            let fixture = self.makeCorrectionSession(state: .completed)
            var session = fixture.session
            session.piiRedactionEnabled = privacyEnabled
            session.transcriptSegments[0].text = "Врач Иван Тестов просит инструкцию."
            session.transcriptSegments[0].originalText = "Иван Тестов"
            let redactor = SpeakerAliasRedactor()
            if privacyEnabled {
                session = try await MeetingTranscriptPrivacyPolicy.redactedCopy(session: session, using: redactor)
            }
            try await store.create(session)
            let admittedCalls = redactor.inputs.count
            let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
                processing: StubProcessingController(), audioArbiter: StubArbiter(),
                redactorProvider: { redactor })

            let renamed = try await coordinator.renameSpeaker(sessionID: session.id,
                speakerID: fixture.speakerA, to: "  Иван Тестов  ")
            XCTAssertEqual(renamed.speakers[0].displayName, "Иван Тестов")
            XCTAssertEqual(renamed.transcriptSegments[0].text,
                privacyEnabled ? "Врач [PERSON] просит инструкцию." : session.transcriptSegments[0].text)
            XCTAssertEqual(renamed.transcriptSegments[0].originalText, privacyEnabled ? nil : "Иван Тестов")
            XCTAssertEqual(renamed.transcriptSegments[0].start, session.transcriptSegments[0].start)
            XCTAssertEqual(renamed.transcriptSegments[0].end, session.transcriptSegments[0].end)
            XCTAssertEqual(renamed.transcriptSegments, session.transcriptSegments)

            let assigned = try await coordinator.renameSpeakers(sessionID: session.id,
                names: [fixture.speakerB: "Иван Тестов"])
            XCTAssertTrue(assigned.speakers.allSatisfy { $0.displayName == "Иван Тестов" })
            let undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
            XCTAssertEqual(undone.speakers[0].displayName, "Иван Тестов")
            XCTAssertEqual(undone.speakers[1].displayName, "Speaker B")

            // A new coordinator must read the durable alias, then preserve it through
            // another whole-session privacy publication and a transcript correction.
            let restoredCoordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
                processing: StubProcessingController(), audioArbiter: StubArbiter(),
                redactorProvider: { redactor })
            let retitled = try await restoredCoordinator.renameSession(sessionID: session.id, to: "Встреча: Иван Тестов")
            XCTAssertEqual(retitled.title, "Встреча: Иван Тестов")
            XCTAssertEqual(retitled.transcriptSegments, session.transcriptSegments)
            XCTAssertEqual(redactor.inputs.count, admittedCalls, "Metadata-only corrections and undo cannot rerun transcript NER")
            let corrected = try await restoredCoordinator.editTranscriptText(sessionID: session.id,
                segmentID: fixture.segmentID, text: "Иван Тестов просит копию.",
                expectedRevision: undone.transcriptSegments[0].revision)
            XCTAssertEqual(corrected.speakers[0].displayName, "Иван Тестов")
            XCTAssertEqual(corrected.transcriptSegments[0].text,
                privacyEnabled ? "[PERSON] просит копию." : "Иван Тестов просит копию.")
            let value = try await store.load(id: session.id)
            let saved = try XCTUnwrap(value)
            XCTAssertEqual(saved.speakers[0].displayName, "Иван Тестов")
            XCTAssertEqual(saved.transcriptSegments, corrected.transcriptSegments)
            XCTAssertTrue(MeetingTranscriptExporter.text(for: saved).contains("Иван Тестов:"))
            XCTAssertEqual(redactor.inputs.count > admittedCalls, privacyEnabled, "Actual transcript edits keep the privacy gate")
        }
    }

    func testParticipantRenameDoesNotRequireAResidentPrivacyModel() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let fixture = self.makeCorrectionSession(state: .completed)
        var session = fixture.session
        session.piiRedactionEnabled = true
        session.transcriptSegments[0].text = "[PERSON] просит копию."
        try await store.create(session)
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
            processing: StubProcessingController(), audioArbiter: StubArbiter(), redactorProvider: {
                XCTFail("Manual display metadata cannot require a loaded privacy model")
                return nil
            })
        _ = try await coordinator.renameSpeaker(sessionID: session.id, speakerID: fixture.speakerA, to: "Иван Тестов")
        _ = try await coordinator.renameSpeakers(sessionID: session.id, names: [fixture.speakerB: "Анна Тестова"])
        _ = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        _ = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        let retitled = try await coordinator.renameSession(sessionID: session.id, to: "Встреча: Иван Тестов")
        XCTAssertEqual(retitled.title, "Встреча: Иван Тестов")
        XCTAssertEqual(retitled.transcriptSegments, session.transcriptSegments)
    }

    func testSummaryWithSourcesStaysOnScreenAfterRenamingTheMeeting() async throws {
        // The summary panel reads through the shared store, so a unique synthetic
        // session is created there and removed again.
        let store = MeetingSessionStore.shared
        let fixture = self.makeCorrectionSession(state: .completed)
        try await store.create(fixture.session)
        do {
            let loaded = try await store.load(id: fixture.session.id)
            let session = try XCTUnwrap(loaded)
            let existing = try await store.existingSessionDirectory(for: session.id)
            let url = try XCTUnwrap(existing).appendingPathComponent("pichi-meeting-summary.json")
            let configuration = PichiMeetingSummaryConfiguration(providerID: "fixture", modelID: "fixture-model",
                baseURL: "http://127.0.0.1:11434/v1", apiKey: "", language: "ru")
            let segment = session.transcriptSegments[0]
            let document = PichiMeetingSummaryDocument(summary: [.init(text: "Synthetic summary.",
                evidence: [.init(segmentID: segment.id, quote: segment.text)])], decisions: [], actions: [], openQuestions: [])
            // An older build's file: its fingerprint still includes the title.
            try JSONEncoder().encode(PichiMeetingSummaryArtifact(version: 6,
                transcriptHash: PichiMeetingSummaryInput.titledFingerprint(session),
                configurationIdentity: configuration.cacheIdentity, generatedAt: Date(), document: document,
                baseConfigurationIdentity: configuration.baseCacheIdentity)).write(to: url, options: .atomic)
            let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
                processing: StubProcessingController(), audioArbiter: StubArbiter(), redactorProvider: { nil })
            let controller = PichiMeetingSummaryController(generator: .init { _ in
                XCTFail("Opening a saved summary cannot call a model")
                throw CancellationError()
            })

            let renamed = try await coordinator.renameSession(sessionID: session.id, to: "Встреча: Иван Тестов")
            await controller.refresh(session: renamed, configuration: configuration)
            XCTAssertEqual(controller.document, document)

            var corrected = renamed
            corrected.transcriptSegments[0].text = "Совсем другие слова."
            await controller.refresh(session: corrected, configuration: configuration)
            XCTAssertNil(controller.document, "Changed words still outdate the summary")
        } catch {
            try await store.delete(id: fixture.session.id)
            throw error
        }
        try await store.delete(id: fixture.session.id)
    }

    func testRenameSpeakersAppliesEveryChangedNameInOneCall() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let (session, speakerA, speakerB, _) = self.makeCorrectionSession(state: .completed)
        try await store.create(session)

        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        let result = try await coordinator.renameSpeakers(
            sessionID: session.id,
            names: [speakerA: "Erik", speakerB: "Maya"]
        )

        let namesByID = Dictionary(uniqueKeysWithValues: result.speakers.map { ($0.id, $0.displayName) })
        XCTAssertEqual(namesByID[speakerA], "Erik")
        XCTAssertEqual(namesByID[speakerB], "Maya")
    }

    func testRenameSpeakersSkipsBlankAndUnchangedAndNoOpsIfAllSkipped() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let (session, speakerA, speakerB, _) = self.makeCorrectionSession(state: .completed)
        try await store.create(session)

        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        // Every entry is either blank or equal to the current name: nothing should change or save.
        _ = try await coordinator.renameSpeakers(
            sessionID: session.id,
            names: [speakerA: "  ", speakerB: "Speaker B"]
        )

        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
        let reloaded = try await store.load(id: session.id)
        let namesByID = Dictionary(uniqueKeysWithValues: reloaded?.speakers.map { ($0.id, $0.displayName) } ?? [])
        XCTAssertEqual(namesByID[speakerA], "Speaker A")
        XCTAssertEqual(namesByID[speakerB], "Speaker B")
    }

    func testRenameSpeakersSkipsBlankPartiallyAndAppliesTheRest() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let (session, speakerA, speakerB, _) = self.makeCorrectionSession(state: .completed)
        try await store.create(session)

        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        let result = try await coordinator.renameSpeakers(
            sessionID: session.id,
            names: [speakerA: "Erik", speakerB: ""]
        )

        let namesByID = Dictionary(uniqueKeysWithValues: result.speakers.map { ($0.id, $0.displayName) })
        XCTAssertEqual(namesByID[speakerA], "Erik")
        XCTAssertEqual(namesByID[speakerB], "Speaker B")
        XCTAssertTrue(coordinator.canUndoCorrection(sessionID: session.id))
    }

    func testUndoAfterBatchRenameRestoresAllPreviousNames() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var (session, speakerA, speakerB, _) = self.makeCorrectionSession(state: .completed)
        session.speakers[0].generatedParticipantNumber = 1
        session.speakers[1].generatedParticipantNumber = 2
        try await store.create(session)

        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        let renamed = try await coordinator.renameSpeakers(
            sessionID: session.id,
            names: [speakerA: "Erik", speakerB: "Maya"]
        )
        XCTAssertEqual(renamed.speakers.map(\.generatedParticipantNumber), [1, 2])
        let undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)

        let namesByID = Dictionary(uniqueKeysWithValues: undone.speakers.map { ($0.id, $0.displayName) })
        XCTAssertEqual(namesByID[speakerA], "Speaker A")
        XCTAssertEqual(namesByID[speakerB], "Speaker B")
        XCTAssertEqual(undone.speakers.map(\.generatedParticipantNumber), [1, 2])
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
    }

    func testRenameSpeakersIgnoresAMergedSpeakerInTheMap() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let (session, speakerA, speakerB, _) = self.makeCorrectionSession(state: .completed)
        try await store.create(session)

        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        _ = try await coordinator.mergeSpeakers(sessionID: session.id, source: speakerB, into: speakerA)

        let result = try await coordinator.renameSpeakers(
            sessionID: session.id,
            names: [speakerA: "Erik", speakerB: "ShouldBeIgnored"]
        )

        let namesByID = Dictionary(uniqueKeysWithValues: result.speakers.map { ($0.id, $0.displayName) })
        XCTAssertEqual(namesByID[speakerA], "Erik")
        XCTAssertEqual(namesByID[speakerB], "Speaker B")
    }

    func testBatchRenameThenSingleRenameThenTwoUndosRestoreInLIFOOrder() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let (session, speakerA, speakerB, _) = self.makeCorrectionSession(state: .completed)
        try await store.create(session)

        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        _ = try await coordinator.renameSpeakers(
            sessionID: session.id,
            names: [speakerA: "Erik", speakerB: "Maya"]
        )
        _ = try await coordinator.renameSpeaker(sessionID: session.id, speakerID: speakerA, to: "Erik II")

        var undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        var namesByID = Dictionary(uniqueKeysWithValues: undone.speakers.map { ($0.id, $0.displayName) })
        XCTAssertEqual(namesByID[speakerA], "Erik")
        XCTAssertEqual(namesByID[speakerB], "Maya")

        undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        namesByID = Dictionary(uniqueKeysWithValues: undone.speakers.map { ($0.id, $0.displayName) })
        XCTAssertEqual(namesByID[speakerA], "Speaker A")
        XCTAssertEqual(namesByID[speakerB], "Speaker B")
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
    }

    // MARK: - MeetingSpeakerPalette.tintIndices

    func testTintIndicesRenamingUnknownMicPlaceholderDoesNotShiftOtherIndices() {
        let speakerA = self.makeSpeaker(name: "Speaker A")
        let placeholder = self.makeSpeaker(name: MeetingSpeakerPalette.unknownMicrophoneSpeakerName)
        let speakerC = self.makeSpeaker(name: "Speaker C")

        let before = MeetingSpeakerPalette.tintIndices(for: [speakerA, placeholder, speakerC])
        XCTAssertEqual(before[speakerA.id], 0)
        XCTAssertEqual(before[placeholder.id], 1)
        XCTAssertEqual(before[speakerC.id], 2)
        let beforeTints = MeetingSpeakerPalette.tints(for: [speakerA, placeholder, speakerC], isDark: false)

        var renamedPlaceholder = placeholder
        renamedPlaceholder.displayName = "Jordan"
        let canonical = [speakerA, renamedPlaceholder, speakerC]
        XCTAssertEqual(MeetingSpeakerPalette.tintIndices(for: canonical), before)
        XCTAssertEqual(MeetingSpeakerPalette.tints(for: canonical, isDark: false), beforeTints)
    }

    func testSpeakerEditDraftFlattensMergesAndRejectsCycles() throws {
        let first = UUID(); let second = UUID(); let third = UUID()
        var edits = MeetingSpeakerEdits(names: [:])
        edits.setMerge(source: first, into: second)
        edits.setMerge(source: second, into: third)
        XCTAssertEqual(try edits.resolvedMerges(), [first: third, second: third])
        edits.setMerge(source: first, into: nil)
        XCTAssertEqual(edits.merges, [second: third])
        edits.merges = [first: second, second: first]
        XCTAssertThrowsError(try edits.resolvedMerges())
    }

    func testSpeakerEditorRendersSmallAndLargeListsWithoutSaving() throws {
        var actions = 0
        let variants: [(count: Int, width: CGFloat, scheme: ColorScheme)] = [
            (3, 560, .dark), (8, 480, .light), (20, 480, .dark),
        ]
        for variant in variants {
            let speakers = (1...variant.count).map {
                self.makeSpeaker(name: "Speaker \($0)", trackKind: $0 == variant.count ? .microphone : .applicationAudio)
            }
            let editor = MeetingAssignSpeakersSheet(
                speakers: speakers,
                quotesBySpeaker: Dictionary(uniqueKeysWithValues: speakers.map {
                    ($0.id, [MeetingAssignSpeakersQuoteSource.Quote(segmentID: UUID(), text: "A short sample of this speaker's words.")])
                }),
                // One variant renders the per-quote play buttons.
                audioPlayback: variant.count == 3 ? (MeetingSegmentPlayback(), UUID()) : nil,
                tints: [:],
                onSave: { _ in actions += 1; return nil },
                onCancel: { actions += 1 }
            )
            try self.renderMeetingUI(
                editor,
                name: "speaker-editor-\(variant.count)",
                width: variant.width,
                height: 560,
                scheme: variant.scheme
            )
        }
        XCTAssertEqual(actions, 0, "opening or rendering the speaker editor must not save a draft")
    }

    func testSpeakerEditorSavesNamesAndMergesTogetherAndUndoesOnce() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var (session, first, second, _) = self.makeCorrectionSession(state: .completed)
        session.transcriptSegments[0].isUserSpeakerAssigned = false
        session.transcriptSegments[0].speakerAttributionInference = .init(rule: .incomingSpeaker,
            originalState: .unassigned, originalOverlap: .none, precedingSegmentID: UUID(), followingSegmentID: UUID())
        try await store.create(session)
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )
        let edits = MeetingSpeakerEdits(names: [first: "Removed voice", second: "Combined"], merges: [first: second])
        let saved = try await coordinator.editSpeakers(sessionID: session.id, edits: edits)
        XCTAssertEqual(saved.activeSpeakers.map(\.displayName), ["Combined"])
        XCTAssertEqual(saved.transcriptSegments.map(\.speakerID), [second])
        XCTAssertEqual(saved.transcriptSegments.map(\.text), session.transcriptSegments.map(\.text))
        XCTAssertEqual(saved.transcriptSegments.map(\.sourceTrackID), session.transcriptSegments.map(\.sourceTrackID))
        XCTAssertEqual(saved.audioTracks, session.audioTracks)
        let undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(undone.speakers, session.speakers)
        XCTAssertEqual(undone.transcriptSegments, session.transcriptSegments)
        XCTAssertEqual(undone.audioTracks, session.audioTracks)
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id), "one editor save is one correction")
    }

    func testSpeakerEditorInvalidMergeDoesNotSaveNamesOrTouchAudio() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var (session, first, second, _) = self.makeCorrectionSession(state: .completed)
        session.speakers[1].isLocalUser = true
        try await store.create(session)
        let before = try await store.loadTranscript(id: session.id)
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )
        do {
            _ = try await coordinator.editSpeakers(sessionID: session.id, edits: .init(names: [second: "Wrong"], merges: [first: second]))
            XCTFail("protected speakers cannot be merged")
        } catch {}
        let after = try await store.loadTranscript(id: session.id)
        XCTAssertEqual(after, before)
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
        XCTAssertTrue(coordinator.isQuiescent)
    }

    func testSpeakerEditorFailedSaveCanRetryAndNoOpDoesNotAddUndo() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let realStore = MeetingSessionStore(rootDirectory: dir)
        let (session, first, second, _) = self.makeCorrectionSession(state: .completed)
        try await realStore.create(session)
        let store = GatedThrowingSaveStore(inner: realStore, recorder: EventRecorder())
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )
        _ = try await coordinator.editSpeakers(sessionID: session.id, edits: .init(names: [:]))
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
        await store.throwOnNextSave()
        let edits = MeetingSpeakerEdits(names: [second: "Combined"], merges: [first: second])
        do {
            _ = try await coordinator.editSpeakers(sessionID: session.id, edits: edits)
            XCTFail("expected save failure")
        } catch {}
        let unchanged = try await realStore.loadTranscript(id: session.id)
        XCTAssertEqual(unchanged?.speakers, session.speakers)
        XCTAssertEqual(unchanged?.transcriptSegments, session.transcriptSegments)
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
        let retried = try await coordinator.editSpeakers(sessionID: session.id, edits: edits)
        XCTAssertEqual(retried.activeSpeakers.map(\.displayName), ["Combined"])
    }

    // MARK: - MeetingAssignSpeakersValidation.duplicateName

    func testDuplicateNameIgnoresACollisionTheUserDidNotCreate() {
        let first = self.makeSpeaker(name: "Speaker")
        let second = self.makeSpeaker(name: "Speaker")
        let current = [(id: first.id, displayName: first.displayName), (id: second.id, displayName: second.displayName)]

        XCTAssertNil(MeetingAssignSpeakersValidation.duplicateName(current: current, drafts: [:]))
        XCTAssertNil(
            MeetingAssignSpeakersValidation.duplicateName(
                current: current,
                drafts: [first.id: "Speaker", second.id: "   "]
            ),
            "a blank draft means leave unchanged, so the pre-existing collision must stay savable"
        )
        XCTAssertNil(
            MeetingAssignSpeakersValidation.duplicateName(
                current: current,
                drafts: [first.id: "Erik"]
            ),
            "resolving one half of a pre-existing collision must not be blocked by the other half"
        )
    }

    func testDuplicateNameFlagsACollisionTheUserCreatedRegardlessOfCaseOrPadding() {
        let first = self.makeSpeaker(name: "Erik")
        let second = self.makeSpeaker(name: "Speaker 2")
        let current = [(id: first.id, displayName: first.displayName), (id: second.id, displayName: second.displayName)]

        XCTAssertEqual(
            MeetingAssignSpeakersValidation.duplicateName(current: current, drafts: [second.id: "  erik "]),
            "erik"
        )
    }

    // MARK: - MeetingAssignSpeakersQuoteSource.sampleQuotes

    func testSampleQuotesExcludesEchoAndNonFinalOrdersByStartTimeCapsAtTwo() {
        let track = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        let speakerID = SessionSpeakerID()

        func segment(
            text: String,
            startSeconds: Int64,
            status: MeetingTranscriptStatus = .final,
            isEcho: Bool = false
        ) -> MeetingTranscriptSegment {
            var segment = self.makeTranscriptSegment(sourceTrackID: track.id, speakerID: speakerID)
            segment.text = text
            segment.start = MeetingMediaTime(value: startSeconds, timescale: 1)
            segment.status = status
            segment.isLikelyEcho = isEcho
            return segment
        }

        let segments = [
            segment(text: "Third, out of order", startSeconds: 30),
            segment(text: "An echoed line", startSeconds: 5, isEcho: true),
            segment(text: "A provisional line", startSeconds: 8, status: .provisional),
            segment(text: "First thing said", startSeconds: 10),
            segment(text: "Second thing said", startSeconds: 20),
        ]

        let quotes = MeetingAssignSpeakersQuoteSource.sampleQuotes(for: speakerID, in: segments)
        XCTAssertEqual(quotes.map(\.text), ["First thing said", "Second thing said"])
        // Each quote keeps its source paragraph so the sheet can play that audio.
        XCTAssertEqual(quotes.map(\.segmentID), [segments[3].id, segments[4].id])
    }

    func testSampleQuotesTruncatesLongTextOnAWordBoundary() {
        let track = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        let speakerID = SessionSpeakerID()
        var segment = self.makeTranscriptSegment(sourceTrackID: track.id, speakerID: speakerID)
        segment.text = Array(repeating: "word", count: 60).joined(separator: " ")

        let quotes = MeetingAssignSpeakersQuoteSource.sampleQuotes(for: speakerID, in: [segment])
        XCTAssertEqual(quotes.count, 1)
        XCTAssertTrue(quotes[0].text.hasSuffix("…"))
        XCTAssertLessThanOrEqual(quotes[0].text.count, 181)
        XCTAssertFalse(quotes[0].text.dropLast().contains(" …"))
    }

    // MARK: - Audio retention & delete audio

    private func withRetentionPolicy<T>(
        _ policy: MeetingAudioRetentionPolicy,
        _ body: () async throws -> T
    ) async rethrows -> T {
        let previous = SettingsStore.shared.meetingAudioRetentionPolicy
        SettingsStore.shared.meetingAudioRetentionPolicy = policy
        // Belt-and-suspenders: a mid-test crash still restores the developer's real setting.
        self.addTeardownBlock { SettingsStore.shared.meetingAudioRetentionPolicy = previous }
        defer { SettingsStore.shared.meetingAudioRetentionPolicy = previous }
        return try await body()
    }

    func testDeleteAudioClearsFilesAndChunksKeepsTranscriptIdempotent() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let (session, _, _, _) = self.makeCorrectionSession(state: .completed)
        try await store.create(session)
        let sessionDirectory = try await store.sessionDirectory(for: session.id)
        let tracksURL = sessionDirectory.appendingPathComponent("tracks", isDirectory: true)
        let checkpointURL = sessionDirectory.appendingPathComponent("checkpoint.json", isDirectory: false)
        try Data("{}".utf8).write(to: checkpointURL)

        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        let result = try await coordinator.deleteAudio(sessionID: session.id)

        XCTAssertFalse(FileManager.default.fileExists(atPath: tracksURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkpointURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sessionDirectory.appendingPathComponent("session.json").path))
        XCTAssertNotNil(result.retention.audioDeletedAt)
        XCTAssertTrue(result.audioTracks.allSatisfy { $0.chunks.isEmpty })
        XCTAssertFalse(result.hasRetryableAudio)
        XCTAssertEqual(result.transcriptSegments.count, session.transcriptSegments.count)

        // Idempotent: a second call is a no-op, not a throw. (The reloaded copy round-trips
        // through ISO8601 seconds-precision, so compare with a sub-second tolerance.)
        let second = try await coordinator.deleteAudio(sessionID: session.id)
        let firstDeletedAt = try XCTUnwrap(result.retention.audioDeletedAt)
        let secondDeletedAt = try XCTUnwrap(second.retention.audioDeletedAt)
        XCTAssertEqual(secondDeletedAt.timeIntervalSince1970, firstDeletedAt.timeIntervalSince1970, accuracy: 1.0)
    }

    func testSweepHealsLeftoverAudioAfterManifestFirstCrash() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let (session, _, _, _) = self.makeCorrectionSession(state: .completed)
        try await store.create(session)
        let sessionDirectory = try await store.sessionDirectory(for: session.id)
        let tracksURL = sessionDirectory.appendingPathComponent("tracks", isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tracksURL.path))

        // Simulate the crash window: the cleared manifest was saved, but file removal never ran —
        // leave an actual leftover file behind (an empty recreated tracks/ is not a leftover).
        var cleared = session
        for index in cleared.audioTracks.indices {
            cleared.audioTracks[index].chunks = []
        }
        cleared.retention.audioDeletedAt = Date()
        try await store.save(cleared)
        try Data("leftover".utf8).write(to: tracksURL.appendingPathComponent("stray.caf", isDirectory: false))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tracksURL.path))

        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )
        await coordinator.sweepExpiredAudio()

        XCTAssertFalse(FileManager.default.fileExists(atPath: tracksURL.path))
    }

    func testSweepHealsDeletedAudioWorkingStateWithoutTrackContent() async throws {
        for missingTracks in [false, true] {
            for residue in [MeetingRetainedProcessingCheckpoint.fileName,
                            MeetingRetainedProcessingCheckpoint.keyFileName,
                            ".processing-resume-\(UUID().uuidString).tmp"] {
                let dir = self.makeTempDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MeetingSessionStore(rootDirectory: dir)
                var session = self.makeSession(state: .interrupted, endedAt: Date(),
                    audioTracks: [self.makeMicrophoneTrack(chunks: [])])
                session.retention.audioDeletedAt = Date()
                try await store.create(session)
                let directory = try await store.sessionDirectory(for: session.id)
                let tracks = directory.appendingPathComponent("tracks", isDirectory: true)
                if missingTracks { try FileManager.default.removeItem(at: tracks) }
                try Data("synthetic interrupted cleanup".utf8).write(to: directory.appendingPathComponent(residue))
                let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
                    processing: StubProcessingController(), audioArbiter: StubArbiter())
                await coordinator.sweepExpiredAudio()
                XCTAssertFalse(try MeetingRetainedProcessingCheckpoint.hasWorkingState(in: directory))
                let preserved = try await store.load(id: session.id)
                XCTAssertNotNil(preserved?.retention.audioDeletedAt)
            }
        }
    }

    func testSweepHealsCompletedWorkingStateWithoutDeletingRetainedAudio() async throws {
        try await self.withRetentionPolicy(.never) {
            for complete in [false, true] {
                let dir = self.makeTempDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MeetingSessionStore(rootDirectory: dir)
                var session = self.makeSession(state: .completed, endedAt: Date(),
                    audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])])
                session.transcriptIsComplete = complete
                try await store.create(session)
                let directory = try await store.sessionDirectory(for: session.id)
                let audio = directory.appendingPathComponent("tracks/preserved.caf")
                let audioBytes = Data("synthetic retained audio".utf8)
                try audioBytes.write(to: audio)
                for name in [MeetingRetainedProcessingCheckpoint.fileName,
                             MeetingRetainedProcessingCheckpoint.keyFileName,
                             ".processing-resume-\(UUID().uuidString).tmp"] {
                    try Data("synthetic working state".utf8).write(to: directory.appendingPathComponent(name))
                }
                let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
                    processing: StubProcessingController(), audioArbiter: StubArbiter())
                await coordinator.sweepExpiredAudio()
                XCTAssertEqual(try MeetingRetainedProcessingCheckpoint.hasWorkingState(in: directory), !complete,
                    "An incomplete result must retain progress; a durable complete result must discard it")
                XCTAssertEqual(try Data(contentsOf: audio), audioBytes)
                let preserved = try await store.load(id: session.id)
                XCTAssertNil(preserved?.retention.audioDeletedAt)
            }
        }
    }

    /// O9: a `tracks/` directory recreated empty by `store.save`/`sessionDirectory` is not a
    /// leftover from the manifest-first crash window and must not trigger a heal.
    func testSweepDoesNotHealAnEmptyRecreatedTracksDirectory() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let (session, _, _, _) = self.makeCorrectionSession(state: .completed)
        try await store.create(session)
        let sessionDirectory = try await store.sessionDirectory(for: session.id)
        let tracksURL = sessionDirectory.appendingPathComponent("tracks", isDirectory: true)

        var cleared = session
        for index in cleared.audioTracks.indices {
            cleared.audioTracks[index].chunks = []
        }
        cleared.retention.audioDeletedAt = Date()
        try await store.save(cleared)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tracksURL.path))
        let contentsBeforeSweep = try FileManager.default.contentsOfDirectory(atPath: tracksURL.path)
        XCTAssertTrue(contentsBeforeSweep.isEmpty)

        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )
        await coordinator.sweepExpiredAudio()

        XCTAssertTrue(FileManager.default.fileExists(atPath: tracksURL.path), "an empty tracks/ dir is not a leftover to heal")
    }

    func testAudioDeletedAtIsAuthoritativeAcrossLoadAndRecoverable() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let track = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        let session = self.makeSession(state: .interrupted, endedAt: Date(), audioTracks: [track])
        try await store.create(session)
        let sessionDirectory = try await store.sessionDirectory(for: session.id)
        let tracksURL = sessionDirectory.appendingPathComponent("tracks", isDirectory: true)

        // Simulate the crash window: the cleared manifest was saved, but tracks/ removal never ran.
        var cleared = session
        for index in cleared.audioTracks.indices {
            cleared.audioTracks[index].chunks = []
        }
        cleared.retention.audioDeletedAt = Date()
        try await store.save(cleared)

        // Recreate the leftover track.json with the OLD (pre-clear) chunks — store.load's
        // reconciliation must not re-import from it once audioDeletedAt is set.
        let trackManifestDirectory = tracksURL.appendingPathComponent("microphone", isDirectory: true)
        try FileManager.default.createDirectory(at: trackManifestDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(track).write(to: trackManifestDirectory.appendingPathComponent("track.json", isDirectory: false))

        let reloaded = try await store.load(id: session.id)
        XCTAssertTrue(
            reloaded?.audioTracks.allSatisfy { $0.chunks.isEmpty } == true,
            "audioDeletedAt must be authoritative: never re-import a leftover manifest's chunks"
        )

        let recoverable = try await store.loadRecoverable()
        XCTAssertFalse(
            recoverable.contains(where: { $0.id == session.id }),
            "a session with audio already deleted must never be offered as recoverable, even though it's otherwise .interrupted"
        )
    }

    func testSweepEligibilityMatrix() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let past = Date().addingTimeInterval(-8 * 24 * 60 * 60)
        let future = Date()

        let completedPast = self.makeSession(
            state: .completed,
            startedAt: past,
            endedAt: past,
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        let completedFuture = self.makeSession(
            state: .completed,
            startedAt: future,
            endedAt: future,
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        let interruptedUnresolvedPast = self.makeSession(
            state: .interrupted,
            startedAt: past,
            endedAt: past,
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        let failedResolvedPast = self.makeSession(
            state: .failed,
            startedAt: past,
            endedAt: past,
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])],
            recoveryResolvedAt: Date()
        )
        let failedUnresolvedPast = self.makeSession(
            state: .failed,
            startedAt: past,
            endedAt: past,
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        for session in [completedPast, completedFuture, interruptedUnresolvedPast, failedResolvedPast, failedUnresolvedPast] {
            try await store.create(session)
        }

        try await self.withRetentionPolicy(.days7) {
            let coordinator = MeetingSessionCoordinator(
                store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
            )
            await coordinator.sweepExpiredAudio()

            let reloadedCompletedPast = try await store.load(id: completedPast.id)
            let reloadedCompletedFuture = try await store.load(id: completedFuture.id)
            let reloadedInterrupted = try await store.load(id: interruptedUnresolvedPast.id)
            let reloadedFailedResolved = try await store.load(id: failedResolvedPast.id)
            let reloadedFailedUnresolved = try await store.load(id: failedUnresolvedPast.id)

            XCTAssertNotNil(reloadedCompletedPast?.retention.audioDeletedAt, "completed + past deadline must be swept")
            XCTAssertNil(reloadedCompletedFuture?.retention.audioDeletedAt, "completed + future deadline must be kept")
            XCTAssertNil(reloadedInterrupted?.retention.audioDeletedAt, "unresolved interrupted must never be swept")
            XCTAssertNotNil(reloadedFailedResolved?.retention.audioDeletedAt, "failed + resolved + past deadline must be swept")
            XCTAssertNil(reloadedFailedUnresolved?.retention.audioDeletedAt, "failed + unresolved + past deadline must never be swept")
        }
    }

    func testNeverPolicySweepsNothingAndAfterTranscriptionSweepsImmediately() async throws {
        let dir1 = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir1) }
        let store1 = MeetingSessionStore(rootDirectory: dir1)
        let veryOld = self.makeSession(
            state: .completed,
            startedAt: Date(timeIntervalSinceNow: -365 * 24 * 60 * 60),
            endedAt: Date(timeIntervalSinceNow: -365 * 24 * 60 * 60),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        try await store1.create(veryOld)
        try await self.withRetentionPolicy(.never) {
            let coordinator = MeetingSessionCoordinator(
                store: store1, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
            )
            await coordinator.sweepExpiredAudio()
            let reloaded = try await store1.load(id: veryOld.id)
            XCTAssertNil(reloaded?.retention.audioDeletedAt)
        }

        let dir2 = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir2) }
        let store2 = MeetingSessionStore(rootDirectory: dir2)
        let justCompleted = self.makeSession(
            state: .completed,
            startedAt: Date(),
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        try await store2.create(justCompleted)
        try await self.withRetentionPolicy(.afterTranscription) {
            let coordinator = MeetingSessionCoordinator(
                store: store2, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
            )
            await coordinator.sweepExpiredAudio()
            let reloaded = try await store2.load(id: justCompleted.id)
            XCTAssertNotNil(reloaded?.retention.audioDeletedAt)
        }
    }

    func testRetentionIsAppliedRetroactivelyFromCurrentPolicy() async throws {
        // 10 days old: past the 7-day deadline, still under the 30-day one.
        let endedAt = Date().addingTimeInterval(-10 * 24 * 60 * 60)
        for (policy, expectSwept) in [(MeetingAudioRetentionPolicy.days30, false), (.days7, true)] {
            let dir = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MeetingSessionStore(rootDirectory: dir)
            let session = self.makeSession(
                state: .completed,
                startedAt: endedAt,
                endedAt: endedAt,
                audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
            )
            try await store.create(session)

            try await self.withRetentionPolicy(policy) {
                let coordinator = MeetingSessionCoordinator(
                    store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
                )
                await coordinator.sweepExpiredAudio()
                let reloaded = try await store.load(id: session.id)
                if expectSwept {
                    XCTAssertNotNil(reloaded?.retention.audioDeletedAt, "\(policy) should sweep a 10-day-old session")
                } else {
                    XCTAssertNil(reloaded?.retention.audioDeletedAt, "\(policy) should keep a 10-day-old session")
                }
            }
        }
    }

    func testAfterTranscriptionKeepsAudioOfCompletedSessionWithIncompleteCoverageUntilRetrySucceeds() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var session = self.makeSession(
            state: .completed,
            startedAt: Date(),
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        session.transcriptIsComplete = false
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)

        try await self.withRetentionPolicy(.afterTranscription) {
            let coordinator = MeetingSessionCoordinator(
                store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
            )
            await coordinator.sweepExpiredAudio()
            let kept = try await store.load(id: session.id)
            XCTAssertNil(kept?.retention.audioDeletedAt, "The retry promise needs the saved audio of an incomplete transcript")

            // A successful retry settles the transcript; only then does the policy delete the audio.
            var retried = try XCTUnwrap(kept)
            retried.transcriptIsComplete = true
            try await store.save(retried)
            await coordinator.sweepExpiredAudio()
            let swept = try await store.load(id: session.id)
            XCTAssertNotNil(swept?.retention.audioDeletedAt)
        }
    }

    func testDatedRetentionStillExpiresCompletedSessionWithIncompleteCoverage() async throws {
        let endedAt = Date().addingTimeInterval(-10 * 24 * 60 * 60)
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var session = self.makeSession(
            state: .completed,
            startedAt: endedAt,
            endedAt: endedAt,
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        session.transcriptIsComplete = false
        try await store.create(session)
        try await self.withRetentionPolicy(.days7) {
            let coordinator = MeetingSessionCoordinator(
                store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
            )
            await coordinator.sweepExpiredAudio()
            let reloaded = try await store.load(id: session.id)
            XCTAssertNotNil(reloaded?.retention.audioDeletedAt, "Only delete-after-transcription holds audio for an incomplete transcript")
        }
    }

    func testAfterTranscriptionPolicyDeletesAudioThroughRealProcessSuccessPath() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeSession(
            state: .interrupted,
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)
        let sessionDirectory = try await store.sessionDirectory(for: session.id)
        let tracksURL = sessionDirectory.appendingPathComponent("tracks", isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tracksURL.path))

        try await self.withRetentionPolicy(.afterTranscription) {
            let coordinator = MeetingSessionCoordinator(
                store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
            )
            await coordinator.ensureRestored()
            let result = try await coordinator.retryProcessing()
            XCTAssertEqual(result.state, .completed)

            // The sweep saves the deletion date before it removes the files. Wait for both steps.
            var reloaded: MeetingSession?
            for _ in 0..<80 {
                reloaded = try await store.load(id: session.id)
                if reloaded?.retention.audioDeletedAt != nil, !FileManager.default.fileExists(atPath: tracksURL.path) { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertNotNil(reloaded?.retention.audioDeletedAt)
            XCTAssertFalse(FileManager.default.fileExists(atPath: tracksURL.path))
        }
    }

    func testDeleteAudioRefusedWhileProcessing() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeSession(
            state: .interrupted,
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)

        let gatedProcessing = GatedProcessingController()
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: gatedProcessing, audioArbiter: StubArbiter()
        )
        await coordinator.ensureRestored()
        let retryTask = Task { try await coordinator.retryProcessing() }

        for _ in 0..<40 {
            if case .processing = coordinator.state { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        guard case .processing = coordinator.state else {
            return XCTFail("retryProcessing did not reach .processing")
        }

        do {
            _ = try await coordinator.deleteAudio(sessionID: session.id)
            XCTFail("Expected deleteAudio to throw while processing")
        } catch let error as MeetingCoordinatorError {
            guard case .activityInProgress = error else {
                return XCTFail("Expected .activityInProgress, got \(error)")
            }
        }

        gatedProcessing.openGate()
        _ = try await retryTask.value
    }

    func testSweepPendingFlagRunsOnceTheMutationGateReleases() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let realStore = MeetingSessionStore(rootDirectory: dir)
        let (session, speakerA, _, _) = self.makeCorrectionSession(state: .completed)
        // Force the session past its retention deadline so a run of the sweep deletes its audio.
        var expired = session
        expired.startedAt = Date().addingTimeInterval(-30 * 24 * 60 * 60)
        expired.endedAt = expired.startedAt
        try await realStore.create(expired)

        let recorder = EventRecorder()
        let gatedStore = GatedThrowingSaveStore(inner: realStore, recorder: recorder)
        await gatedStore.closeGate()
        let coordinator = MeetingSessionCoordinator(
            store: gatedStore, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        try await self.withRetentionPolicy(.days7) {
            let correctionTask = Task { try await coordinator.renameSpeaker(sessionID: expired.id, speakerID: speakerA, to: "Held") }

            for _ in 0..<40 {
                if await recorder.events.contains("store.save.start") { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            let hasSaveStarted = await recorder.events.contains("store.save.start")
            XCTAssertTrue(hasSaveStarted)

            await coordinator.sweepExpiredAudio() // gate held: must be a no-op right now, marks pending instead
            let reloadedWhileHeld = try await realStore.load(id: expired.id)
            XCTAssertNil(reloadedWhileHeld?.retention.audioDeletedAt, "the sweep must not run while the gate is held")

            await gatedStore.openGate()
            _ = try await correctionTask.value

            // The correction's gate release reschedules the pending sweep as a detached Task; poll for it.
            var reloadedAfterRelease: MeetingSession?
            for _ in 0..<80 {
                reloadedAfterRelease = try await realStore.load(id: expired.id)
                if reloadedAfterRelease?.retention.audioDeletedAt != nil { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertNotNil(reloadedAfterRelease?.retention.audioDeletedAt, "a pending sweep must run once the mutation gate is released")
        }
    }

    /// A long history is decoded before the mutation gate: Start stays available, a correction made
    /// during the read survives the later deletion, and a request during the read gets one follow-up.
    func testRetentionReadLeavesTheMutationGateOpenAndSignalsCommittedDeletions() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let realStore = MeetingSessionStore(rootDirectory: dir)
        func expired(_ session: MeetingSession) -> MeetingSession {
            var expired = session
            expired.startedAt = Date().addingTimeInterval(-30 * 24 * 60 * 60)
            expired.endedAt = expired.startedAt
            return expired
        }
        let first = expired(self.makeCorrectionSession(state: .completed).session)
        try await realStore.create(first)
        let entered = (1...2).map { self.expectation(description: "Retention read \($0) entered") }
        let store = GatedLoadAllStore(inner: realStore, readsBeforeHolding: true) { index in
            guard entered.indices.contains(index - 1) else { return XCTFail("Unexpected retention read \(index)") }
            entered[index - 1].fulfill()
        }
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        try await self.withRetentionPolicy(.days7) {
            let sweep = Task { await coordinator.sweepExpiredAudio() }
            await self.fulfillment(of: [entered[0]], timeout: 2)
            XCTAssertTrue(coordinator.isQuiescent, "Decoding stored manifests must not hold Start")
            _ = try await coordinator.renameSession(sessionID: first.id, to: "Renamed during the read")
            let second = expired(self.makeCorrectionSession(state: .completed).session)
            try await realStore.create(second)
            await coordinator.sweepExpiredAudio() // Coalesced into one follow-up after this read.

            await store.openGate(1)
            await sweep.value
            let swept = try await realStore.load(id: first.id)
            XCTAssertNotNil(swept?.retention.audioDeletedAt)
            XCTAssertEqual(swept?.title, "Renamed during the read", "Deletion must revalidate the current manifest")
            XCTAssertEqual(coordinator.retentionSweepRevision, 1)
            let notYetRead = try await realStore.load(id: second.id)
            XCTAssertNil(notYetRead?.retention.audioDeletedAt)

            await self.fulfillment(of: [entered[1]], timeout: 2)
            await store.openGate(2)
            for _ in 0..<200 where coordinator.retentionSweepRevision < 2 {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(coordinator.retentionSweepRevision, 2)
            let followUp = try await realStore.load(id: second.id)
            XCTAssertNotNil(followUp?.retention.audioDeletedAt)
            XCTAssertTrue(coordinator.isQuiescent)
        }
    }

    /// Recording admission preempts maintenance: a sweep whose read finishes during a pending Start
    /// leaves the gate to Start and re-arms itself instead of failing Start as maintenance.
    func testRetentionCatalogCannotHealAudioInAFallbackGuestWithTheSameUUID() async throws {
        let originalProfile = PrivateProfileStorage.current
        let dir = self.makeTempDirectory()
        defer { PrivateProfileStorage.select(originalProfile); try? FileManager.default.removeItem(at: dir) }
        let guest = try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: dir)
        let account = try PrivateProfileStorage.proposed(context: .init(identity: .init(
            issuer: "https://identity.invalid/maintenance", subject: "source", internalUserID: "source"),
            organizationID: "organization", workspaceID: "workspace", generation: UUID()),
            generation: UUID(), legacyRootDirectory: dir)
        let guestStore = MeetingSessionStore(rootDirectory: guest.directory("Meetings"))
        let accountStore = MeetingSessionStore(rootDirectory: account.directory("Meetings"))
        let legacy = self.makeCorrectionSession(state: .completed).session
        try await guestStore.create(legacy)
        var owned = legacy
        owned.profileOwnership = .init(profile: account); owned.retention.audioDeletedAt = Date()
        owned.audioTracks[0].chunks = []
        try await accountStore.create(owned)
        let guestDirectory = guest.directory("Meetings").appendingPathComponent(legacy.id.uuidString)
        let marker = guestDirectory.appendingPathComponent("tracks/source-marker.bin")
        let bytes = Data("preserve original guest audio".utf8)
        try bytes.write(to: marker)
        let originalManifest = try Data(contentsOf: guestDirectory.appendingPathComponent("session.json"))
        PrivateProfileStorage.select(account)
        let facade = PrivateProfileMeetingStore()
        let entered = self.expectation(description: "Owned maintenance catalog captured")
        let store = GatedLoadAllStore(inner: facade, readsBeforeHolding: true) { index in
            if index == 1 { entered.fulfill() }
        }
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
            processing: StubProcessingController(), audioArbiter: StubArbiter())
        self.addTeardownBlock { @MainActor in await store.openAllGates(); await coordinator.shutdownForTermination() }
        let sweep = Task { await coordinator.sweepExpiredAudio() }
        await self.fulfillment(of: [entered], timeout: 2)
        try await accountStore.delete(id: owned.id)
        await store.openGate(1)
        await sweep.value
        XCTAssertEqual(try Data(contentsOf: marker), bytes)
        XCTAssertEqual(try Data(contentsOf: guestDirectory.appendingPathComponent("session.json")), originalManifest,
                       "A removed account source cannot send its stale cleanup into shared guest data")
        await coordinator.shutdownForTermination()
        await facade.finishProfileTransition()
    }

    func testPendingStartPreemptsRetentionSweepAndReArmsIt() async throws {
        let dir = self.makeTempDirectory()
        let realStore = MeetingSessionStore(rootDirectory: dir)
        var session = self.makeCorrectionSession(state: .completed).session
        session.startedAt = Date().addingTimeInterval(-30 * 24 * 60 * 60)
        session.endedAt = session.startedAt
        try await realStore.create(session)
        let readEntered = self.expectation(description: "Retention read entered")
        let store = GatedLoadAllStore(inner: realStore) { index in if index == 1 { readEntered.fulfill() } }
        let capture = StubCaptureController()
        capture.startResult = MeetingCaptureStartResult(tracks: [self.makeMicrophoneTrack(chunks: [])], firstPresentationTime: nil)
        let permission = PermissionPreflightGate()
        let preflightReached = self.expectation(description: "Start waits in its permission prompt")
        capture.onPreflight = {
            preflightReached.fulfill()
            await permission.wait()
        }
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: capture, processing: StubProcessingController(), audioArbiter: StubArbiter()
        )
        self.addTeardownBlock { @MainActor in
            await permission.open()
            await store.openAllGates()
            await coordinator.shutdownForTermination()
            try? FileManager.default.removeItem(at: dir)
        }

        try await self.withRetentionPolicy(.days7) {
            let sweep = Task { await coordinator.sweepExpiredAudio() }
            await self.fulfillment(of: [readEntered], timeout: 2)
            let start = Task { try await coordinator.startRecording(configuration: self.makeConfiguration(title: "Preempts")) }
            await self.fulfillment(of: [preflightReached], timeout: 2)
            XCTAssertTrue(coordinator.hasPendingStart)

            await store.openGate(1)
            await sweep.value
            let deferred = try await realStore.load(id: session.id)
            XCTAssertNil(deferred?.retention.audioDeletedAt, "Maintenance must not take the gate from a pending Start")
            XCTAssertTrue(coordinator.hasScheduledRetentionSweep, "The deferred sweep must re-arm itself")
            XCTAssertEqual(coordinator.retentionSweepRevision, 0)

            await permission.open()
            let started = try await start.value
            XCTAssertEqual(started.title, "Preempts")
            XCTAssertTrue(coordinator.isRecording)
        }
    }

    func testDeleteAudioLeavesSessionFailingTheFreshLoadExportGuard() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let (session, _, _, _) = self.makeCorrectionSession(state: .completed)
        try await store.create(session)

        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )
        _ = try await coordinator.deleteAudio(sessionID: session.id)

        // Mirrors MeetingTranscriptionView.exportAudio's fresh-load guard: it reloads via
        // store.load and refuses to export when either condition below holds.
        let fresh = try await store.load(id: session.id)
        let hasFinalizedAudio = (fresh?.audioTracks ?? []).flatMap(\.chunks).contains {
            $0.finalizationState == .finalized && $0.byteCount > 0
        }
        XCTAssertNotNil(fresh?.retention.audioDeletedAt)
        XCTAssertFalse(hasFinalizedAudio)
    }

    // Invented sine waves only. These exercise the real native decoder and AAC encoder.
    @discardableResult
    private func writeExportTone(to url: URL, frequency: Double = 440, duration: Double = 1) throws -> Data {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let count = AVAudioFrameCount(duration * 16_000)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count))
            buffer.frameLength = count
            let channel = try XCTUnwrap(buffer.floatChannelData?[0])
            for index in 0..<Int(count) { channel[index] = Float(sin(Double(index) * 2 * .pi * frequency / 16_000) * 0.3) }
            try file.write(from: buffer)
        }
        return try Data(contentsOf: url)
    }

    private func exportSamples(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: try XCTUnwrap(buffer.floatChannelData?[0]), count: Int(buffer.frameLength)))
    }

    private func exportToneEnergy(_ samples: [Float], frequency: Double, interval: Range<Int>) -> Double {
        var real = 0.0, imaginary = 0.0
        for index in interval {
            let phase = Double(index) * 2 * .pi * frequency / 16_000
            real += Double(samples[index]) * cos(phase)
            imaginary += Double(samples[index]) * sin(phase)
        }
        return hypot(real, imaginary) / Double(interval.count)
    }

    func testMeetingAudioExportKeepsMainActorAvailableDuringCopy() async throws {
        let preferences = MeetingUIPreferences()
        let source = self.makeTempDirectory()
        let destination = self.makeTempDirectory()
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        let chunk = self.makeFinalizedChunk(path: "fixture.caf")
        let sourceFile = chunk.fileURL(relativeTo: source)
        let bytes = try writeExportTone(to: sourceFile)
        let session = self.makeSession(state: .completed, audioTracks: [self.makeMicrophoneTrack(chunks: [chunk])])
        let started = self.expectation(description: "copy started on worker")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let export = Task {
            try await MeetingTranscriptionView.exportAudioFiles(of: session, from: source, into: destination) { from, to in
                XCTAssertFalse(Thread.isMainThread, "Copying meeting audio must not block the UI thread")
                started.fulfill()
                guard release.wait(timeout: .now() + 5) == .success else {
                    throw CocoaError(.fileWriteUnknown)
                }
                try FileManager.default.copyItem(at: from, to: to)
            }
        }
        await self.fulfillment(of: [started], timeout: 2)
        // Reaching the main actor while the worker is held proves UI actions can still run.
        MainActor.assertIsolated()
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("Test.m4a").path), "Do not publish a partially copied export")
        release.signal()
        try await export.value
        XCTAssertEqual(try AVAudioFile(forReading: destination.appendingPathComponent("Test.m4a")).length, 16_000)
        XCTAssertEqual(try Data(contentsOf: sourceFile), bytes, "Export must not alter the recording")
        XCTAssertEqual(MeetingUIPreferences(), preferences, "Export must not change capture or retention settings")
    }

    func testMeetingAudioExportRemovesStagingAfterCopyFailure() async throws {
        let source = self.makeTempDirectory()
        let destination = self.makeTempDirectory()
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        let chunk = self.makeFinalizedChunk(path: "fixture.caf")
        let session = self.makeSession(state: .completed, audioTracks: [self.makeMicrophoneTrack(chunks: [chunk])])
        do {
            try await MeetingTranscriptionView.exportAudioFiles(of: session, from: source, into: destination) { _, _ in
                throw CocoaError(.fileWriteNoPermission)
            }
            XCTFail("Copy errors must reach the UI caller")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileWriteNoPermission)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [], "Failed export must not leave partial files")
    }

    func testMeetingAudioExportRepeatedRequestsPreserveExistingExportAndSource() async throws {
        let source = self.makeTempDirectory()
        let destination = self.makeTempDirectory()
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        let chunk = self.makeFinalizedChunk(path: "fixture.caf")
        let sourceFile = chunk.fileURL(relativeTo: source)
        let first = try writeExportTone(to: sourceFile, frequency: 440)
        let session = self.makeSession(state: .completed, audioTracks: [self.makeMicrophoneTrack(chunks: [chunk])])
        try await MeetingTranscriptionView.exportAudioFiles(of: session, from: source, into: destination)
        let firstExport = try Data(contentsOf: destination.appendingPathComponent("Test.m4a"))
        let second = try writeExportTone(to: sourceFile, frequency: 880)
        try await MeetingTranscriptionView.exportAudioFiles(of: session, from: source, into: destination)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("Test.m4a")), firstExport)
        XCTAssertNotEqual(try Data(contentsOf: destination.appendingPathComponent("Test 2.m4a")), firstExport)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try Data(contentsOf: sourceFile), second)
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: destination.path)), ["Test.m4a", "Test 2.m4a"])
    }

    func testMeetingAudioExportConcurrentRequestsPreserveEveryExport() async throws {
        let source = self.makeTempDirectory()
        let destination = self.makeTempDirectory()
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        let chunk = self.makeFinalizedChunk(path: "fixture.caf")
        let sourceFile = chunk.fileURL(relativeTo: source)
        let bytes = try writeExportTone(to: sourceFile)
        let session = self.makeSession(state: .completed, audioTracks: [self.makeMicrophoneTrack(chunks: [chunk])])
        let started = self.expectation(description: "first export copying")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let first = Task {
            try await MeetingTranscriptionView.exportAudioFiles(of: session, from: source, into: destination) { from, to in
                started.fulfill()
                guard release.wait(timeout: .now() + 5) == .success else { throw CocoaError(.fileWriteUnknown) }
                try FileManager.default.copyItem(at: from, to: to)
            }
        }
        await self.fulfillment(of: [started], timeout: 2)
        let queued = self.expectation(description: "three more exports requested while first is copying")
        queued.expectedFulfillmentCount = 3
        let following = (0..<3).map { _ in
            Task {
                queued.fulfill()
                try await MeetingTranscriptionView.exportAudioFiles(of: session, from: source, into: destination)
            }
        }
        await self.fulfillment(of: [queued], timeout: 2)
        release.signal()
        try await first.value
        for task in following {
            try await task.value
        }
        let names = ["Test.m4a", "Test 2.m4a", "Test 3.m4a", "Test 4.m4a"]
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: destination.path)), Set(names))
        for name in names {
            XCTAssertEqual(try AVAudioFile(forReading: destination.appendingPathComponent(name)).length, 16_000)
        }
        XCTAssertEqual(try Data(contentsOf: sourceFile), bytes, "Concurrent exports must leave the recording intact")
    }

    func testMeetingAudioExportDeletionDuringCopyRemovesPartialExport() async throws {
        let source = self.makeTempDirectory()
        let destination = self.makeTempDirectory()
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        let chunks = [self.makeFinalizedChunk(path: "first.caf"), self.makeFinalizedChunk(sequence: 1, path: "second.caf")]
        for chunk in chunks {
            _ = try writeExportTone(to: chunk.fileURL(relativeTo: source))
        }
        let session = self.makeSession(state: .completed, audioTracks: [self.makeMicrophoneTrack(chunks: chunks)])
        let started = self.expectation(description: "first chunk copied, second chunk waiting")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let export = Task {
            try await MeetingTranscriptionView.exportAudioFiles(of: session, from: source, into: destination) { from, to in
                if from.lastPathComponent == "second.caf" {
                    started.fulfill()
                    guard release.wait(timeout: .now() + 5) == .success else { throw CocoaError(.fileWriteUnknown) }
                }
                try FileManager.default.copyItem(at: from, to: to)
            }
        }
        await self.fulfillment(of: [started], timeout: 2)
        try FileManager.default.removeItem(at: source)
        release.signal()
        do {
            try await export.value
            XCTFail("A source deleted during export must report failure")
        } catch {
            XCTAssertTrue(error is CocoaError)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [], "The earlier copied chunk must not survive as a partial export")
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path), "Export must not recreate deleted source audio")
    }

    func testMeetingAudioExportCombinesOrderedChunksGapsAndSimultaneousTracksIntoOneAAC() async throws {
        let source = makeTempDirectory(), destination = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: destination) }
        var first = makeFinalizedChunk(path: "first.caf")
        var last = makeFinalizedChunk(sequence: 1, path: "last.caf")
        last.presentationStart = .init(value: 2_000, timescale: 1_000)
        last.presentationEnd = .init(value: 3_000, timescale: 1_000)
        first.byteCount = Int64(try writeExportTone(to: first.fileURL(relativeTo: source), frequency: 440).count)
        last.byteCount = Int64(try writeExportTone(to: last.fileURL(relativeTo: source), frequency: 880).count)
        var simultaneous = makeFinalizedChunk(path: "system.caf")
        simultaneous.byteCount = Int64(try writeExportTone(to: simultaneous.fileURL(relativeTo: source), frequency: 660).count)
        var system = makeMicrophoneTrack(chunks: [simultaneous]); system.kind = .applicationAudio
        let session = makeSession(state: .completed, audioTracks: [makeMicrophoneTrack(chunks: [last, first]), system])
        let url = try await MeetingTranscriptionView.exportAudioFiles(of: session, from: source, into: destination)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), ["Test.m4a"])
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 1, "Popular players receive one mixed audio stream")
        let descriptions = try await XCTUnwrap(tracks.first).load(.formatDescriptions)
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(try XCTUnwrap(descriptions.first)), kAudioFormatMPEG4AAC)
        let samples = try exportSamples(url)
        XCTAssertEqual(samples.count, 48_000)
        XCTAssertGreaterThan(exportToneEnergy(samples, frequency: 440, interval: 3_200..<12_800), 0.05)
        XCTAssertGreaterThan(exportToneEnergy(samples, frequency: 660, interval: 3_200..<12_800), 0.05)
        XCTAssertLessThan(samples[20_000..<28_000].map { abs($0) }.max() ?? 1, 0.005, "Missing capture time stays silent")
        XCTAssertGreaterThan(exportToneEnergy(samples, frequency: 880, interval: 35_200..<44_800), 0.05)
        let size = try Data(contentsOf: url).count
        XCTAssertLessThan(size, Int(first.byteCount + last.byteCount + simultaneous.byteCount) / 2)
    }

    func testMeetingAudioExportHostClockSpansKeepAnInternalPause() async throws {
        let source = makeTempDirectory(), destination = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: destination) }
        var chunk = makeFinalizedChunk(path: "host.caf")
        let bytes = try writeExportTone(to: chunk.fileURL(relativeTo: source), duration: 2)
        chunk.presentationStart = .init(value: 10, timescale: 1)
        chunk.presentationEnd = .init(value: 13, timescale: 1)
        chunk.captureAnalysisAsset = .init(role: .captureAnalysis, encoding: .linearPCMFloat32CAFV1, presence: .ready,
            relativeFilePath: chunk.relativeFilePath, byteCount: Int64(bytes.count), sha256: "synthetic", sampleRate: 16_000, channelCount: 1, frameCount: 32_000)
        chunk.clockMapping = .init(frameCount: 32_000, spans: [
            .init(frameStart: 0, frameEnd: 16_000, hostStart: .init(value: 10, timescale: 1), hostEnd: .init(value: 11, timescale: 1)),
            .init(frameStart: 16_000, frameEnd: 32_000, hostStart: .init(value: 12, timescale: 1), hostEnd: .init(value: 13, timescale: 1), discontinuityBefore: true)
        ])
        var session = makeSession(state: .completed, audioTracks: [makeMicrophoneTrack(chunks: [chunk])])
        session.timebase.recordingTimePolicy = .hostMonotonicV1
        session.timebase.startedHostTime = 10_000_000_000
        let url = try await MeetingAudioExporter.export(of: session, from: source, into: destination)
        let samples = try exportSamples(url)
        XCTAssertEqual(samples.count, 48_000)
        XCTAssertGreaterThan(exportToneEnergy(samples, frequency: 440, interval: 3_200..<12_800), 0.1)
        XCTAssertLessThan(samples[20_000..<28_000].map { abs($0) }.max() ?? 1, 0.005)
        XCTAssertGreaterThan(exportToneEnergy(samples, frequency: 440, interval: 35_200..<44_800), 0.1)
    }

    func testMeetingAudioExportKeepsAllSoundWhenTheClockIsMeasuredInShortPieces() async throws {
        // Two files of three seconds. Voice processing reports 30 ms at a time, each about two microseconds
        // long or short; a microphone on its own clock adds the same difference to every piece.
        for drift in [Int64(10), 30_000, -30_000] {
            let source = makeTempDirectory(), destination = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: destination) }
            func host(_ nanoseconds: Int64) -> MeetingMediaTime { .init(value: nanoseconds, timescale: 1_000_000_000) }
            var hostEnd: Int64 = 10_000_000_000
            var chunks: [MeetingAudioChunk] = []
            for file in 0..<2 {
                var chunk = makeFinalizedChunk(sequence: file, path: "voice-\(file).caf")
                let bytes = try writeExportTone(to: chunk.fileURL(relativeTo: source), duration: 3)
                chunk.presentationStart = host(hostEnd)
                let spans = (0..<100).map { index in
                    let hostStart = hostEnd
                    hostEnd += 30_000_000 + drift + (index.isMultiple(of: 2) ? 2_000 : -2_000)
                    return MeetingAudioClockSpan(frameStart: Double(index * 480), frameEnd: Double((index + 1) * 480),
                                                 hostStart: host(hostStart), hostEnd: host(hostEnd))
                }
                chunk.presentationEnd = host(hostEnd)
                chunk.captureAnalysisAsset = .init(role: .captureAnalysis, encoding: .linearPCMFloat32CAFV1, presence: .ready,
                    relativeFilePath: chunk.relativeFilePath, byteCount: Int64(bytes.count), sha256: "synthetic", sampleRate: 16_000, channelCount: 1, frameCount: 48_000)
                chunk.clockMapping = .init(frameCount: 48_000, spans: spans)
                chunks.append(chunk)
            }
            var session = makeSession(state: .completed, audioTracks: [makeMicrophoneTrack(chunks: chunks)])
            session.timebase.recordingTimePolicy = .hostMonotonicV1
            session.timebase.startedHostTime = 10_000_000_000

            let samples = try await exportSamples(MeetingAudioExporter.export(of: session, from: source, into: destination))

            XCTAssertEqual(Double(samples.count), Double(hostEnd - 10_000_000_000) * 16_000 / 1_000_000_000, accuracy: 17,
                           "The file lasts as long as the clock says, to a millisecond. Drift \(drift)")
            // A window of 25 ms holds eleven whole periods, so an untouched tone of 0.3 measures 0.15 in each.
            let quiet = stride(from: 400, to: samples.count - 800, by: 400).filter {
                exportToneEnergy(samples, frequency: 440, interval: $0..<($0 + 400)) < 0.12
            }
            XCTAssertEqual(quiet.map { $0 / 16 }, [], "Sound is missing at these milliseconds, drift \(drift)")
        }
    }

    func testMeetingAudioExportStartsEveryFileOnTimeWhateverLengthThePreviousOneHas() async throws {
        let source = makeTempDirectory(), destination = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: destination) }
        // A compressed file may decode to a little more than was recorded, and a damaged one to less.
        let chunks = try [(440.0, 1.05), (880, 0.7), (660, 1)].enumerated().map { index, tone in
            var chunk = makeFinalizedChunk(sequence: index, path: "chunk-\(index).caf")
            chunk.presentationStart = .init(value: Int64(index) * 1_000, timescale: 1_000)
            chunk.presentationEnd = .init(value: Int64(index + 1) * 1_000, timescale: 1_000)
            _ = try writeExportTone(to: chunk.fileURL(relativeTo: source), frequency: tone.0, duration: tone.1)
            return chunk
        }
        let session = makeSession(state: .completed, audioTracks: [makeMicrophoneTrack(chunks: chunks)])

        let samples = try await exportSamples(MeetingAudioExporter.export(of: session, from: source, into: destination))

        XCTAssertEqual(samples.count, 48_000)
        XCTAssertGreaterThan(exportToneEnergy(samples, frequency: 440, interval: 800..<15_200), 0.14)
        XCTAssertGreaterThan(exportToneEnergy(samples, frequency: 880, interval: 16_400..<26_400), 0.14)
        XCTAssertLessThan(exportToneEnergy(samples, frequency: 440, interval: 16_400..<17_200), 0.02, "Extra sound is cut")
        XCTAssertLessThan(samples[28_800..<30_400].map { abs($0) }.max() ?? 1, 0.005, "Lost sound stays silent")
        XCTAssertGreaterThan(exportToneEnergy(samples, frequency: 660, interval: 32_400..<47_200), 0.14)
    }

    func testMeetingAudioExportRefusesUnreadableEscapingDeletedAndConcealedSources() async throws {
        let source = makeTempDirectory(), destination = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: destination) }
        let valid = makeFinalizedChunk(path: "valid.caf")
        _ = try writeExportTone(to: valid.fileURL(relativeTo: source))
        try Data("invalid audio".utf8).write(to: source.appendingPathComponent("corrupt.caf"))
        try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("link.caf"), withDestinationURL: valid.fileURL(relativeTo: source))
        for path in ["missing.caf", "corrupt.caf", "../escape.caf", "link.caf"] {
            let chunk = makeFinalizedChunk(path: path)
            let session = makeSession(state: .completed, audioTracks: [makeMicrophoneTrack(chunks: [chunk])])
            do { _ = try await MeetingAudioExporter.export(of: session, from: source, into: destination); XCTFail(path) } catch {}
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
        }
        var session = makeSession(state: .completed, audioTracks: [makeMicrophoneTrack(chunks: [valid])])
        session.retention.audioDeletedAt = Date()
        do { _ = try await MeetingAudioExporter.export(of: session, from: source, into: destination); XCTFail("Deleted audio") } catch {}
        session.retention.audioDeletedAt = nil
        session.requiresEncryptedPersistence = true
        // Non-guest protected sessions are concealed by the existing model contract.
        session.profileOwnership = nil
        XCTAssertTrue(session.isLocalContentConcealed)
        do { _ = try await MeetingAudioExporter.export(of: session, from: source, into: destination); XCTFail("Concealed audio") } catch {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
    }

    func testMeetingAudioExportCancellationJoinsCopyAndRemovesPrivateStaging() async throws {
        let source = makeTempDirectory(), destination = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: destination) }
        let chunk = makeFinalizedChunk(path: "fixture.caf")
        let original = try writeExportTone(to: chunk.fileURL(relativeTo: source))
        let session = makeSession(state: .completed, audioTracks: [makeMicrophoneTrack(chunks: [chunk, chunk])])
        let started = expectation(description: "Copy owns staging")
        let gate = MeetingAudioExportTestGate()
        defer { gate.release.signal() }
        var finished = false
        let task = Task {
            defer { finished = true }
            return try await MeetingAudioExporter.export(of: session, from: source, into: destination) { from, to in
                try FileManager.default.copyItem(at: from, to: to)
                gate.recordCopy(); started.fulfill()
                guard gate.release.wait(timeout: .now() + 5) == .success else { throw CocoaError(.fileWriteUnknown) }
            }
        }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertFalse(finished, "Cancellation joins a synchronous copy before returning")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).allSatisfy { $0.hasSuffix(".export-tmp") })
        gate.release.signal()
        do { _ = try await task.value; XCTFail("Cancelled export") } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(finished)
        XCTAssertEqual(gate.copyCount, 1, "Do not start the next chunk after cancellation")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
        XCTAssertEqual(try Data(contentsOf: chunk.fileURL(relativeTo: source)), original)
    }

    func testMeetingAudioExportPreCancellationAndRevokedPublicationLeaveNoOutput() async throws {
        let source = makeTempDirectory(), destination = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: destination) }
        let chunk = makeFinalizedChunk(path: "fixture.caf")
        _ = try writeExportTone(to: chunk.fileURL(relativeTo: source))
        let session = makeSession(state: .completed, audioTracks: [makeMicrophoneTrack(chunks: [chunk])])
        let task = Task { try await MeetingAudioExporter.export(of: session, from: source, into: destination) }
        task.cancel()
        do { _ = try await task.value; XCTFail("Pre-cancelled export") } catch { XCTAssertTrue(error is CancellationError) }
        do {
            _ = try await MeetingTranscriptionView.exportAudioFiles(of: session, from: source, into: destination,
                validatePublication: { throw CancellationError() })
            XCTFail("Revoked publication")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
    }

    func testMeetingAudioExportPublicationCollisionAndLateCancellationPreserveBothFiles() async throws {
        let source = makeTempDirectory(), destination = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: destination) }
        let chunk = makeFinalizedChunk(path: "fixture.caf")
        _ = try writeExportTone(to: chunk.fileURL(relativeTo: source))
        let session = makeSession(state: .completed, audioTracks: [makeMicrophoneTrack(chunks: [chunk])])
        let sentinel = destination.appendingPathComponent("Test.m4a")
        let bytes = Data("existing user file".utf8)
        let task = Task {
            try await MeetingAudioExporter.export(of: session, from: source, into: destination, validatePublication: {
                if !FileManager.default.fileExists(atPath: sentinel.path) { try bytes.write(to: sentinel, options: .withoutOverwriting) }
            })
        }
        let url = try await task.value
        task.cancel()
        XCTAssertEqual(url.lastPathComponent, "Test 2.m4a")
        XCTAssertEqual(try Data(contentsOf: sentinel), bytes)
        XCTAssertEqual(try AVAudioFile(forReading: url).length, 16_000)
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: destination.path)), ["Test.m4a", "Test 2.m4a"])
    }

    // MARK: - ASR activity arbiter

    func testPermissionPreflightCompletesBeforeMeetingLeaseAcquisition() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let capture = StubCaptureController()
        capture.startResult = MeetingCaptureStartResult(tracks: [self.makeMicrophoneTrack(chunks: [])], firstPresentationTime: nil)
        let arbiter = StubArbiter()
        var continuation: CheckedContinuation<Void, Never>?
        let preflightReached = self.expectation(description: "preflight suspended")
        capture.onPreflight = {
            await withCheckedContinuation {
                continuation = $0
                preflightReached.fulfill()
            }
        }
        let coordinator = MeetingSessionCoordinator(
            store: MeetingSessionStore(rootDirectory: dir),
            capture: capture,
            processing: StubProcessingController(),
            audioArbiter: arbiter
        )

        let start = Task { try await coordinator.startRecording(configuration: self.makeConfiguration()) }
        await self.fulfillment(of: [preflightReached], timeout: 2)
        XCTAssertEqual(arbiter.acquireCount, 0, "permission prompt must not hold the meeting audio lease")

        continuation?.resume()
        _ = try await start.value
        XCTAssertEqual(arbiter.acquireCount, 1)
    }

    func testModelChangedDuringAdmittedDependencyPreparationRollsBackBeforeCapture() async throws {
        let settings = SettingsStore.shared
        let previous = settings.selectedSpeechModel
        let previousBackend = settings.meetingTranscriptionBackendID
        defer { settings.selectedSpeechModel = previous; settings.meetingTranscriptionBackendID = previousBackend }
        settings.selectedSpeechModel = .parakeetTDT
        settings.meetingTranscriptionBackendID = .productionDefault
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let arbiter = StubArbiter()
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: MemoryCheckpointProcessingController(), audioArbiter: arbiter,
            prepareRecordingDependencies: { dependencies in
                XCTAssertEqual(dependencies, [.speakerSeparation, .voiceMatching])
                if arbiter.acquireCount > 0 { settings.selectedSpeechModel = .gigaam }
            })
        var configuration = self.makeConfiguration()
        configuration.languageCode = "en"
        // Retained audio never waits for speaker models (their failure defers speech), so only the
        // strict no-file path still prepares dependencies under the lease and must roll back.
        configuration.audioStorageMode = .memoryOnly
        do {
            _ = try await coordinator.startRecording(configuration: configuration)
            XCTFail("A changed admitted model must not be published")
        } catch is CancellationError { }
        XCTAssertEqual(capture.startCount, 0)
        XCTAssertEqual(arbiter.acquireCount, 1)
        XCTAssertEqual(arbiter.releaseCount, 1)
        let sessions = try await store.loadAll()
        XCTAssertTrue(sessions.isEmpty)
        XCTAssertTrue(coordinator.isQuiescent)
    }

    func testCancellationDuringAdmittedDependencyPreparationJoinsBeforeLeaseRelease() async throws {
        let settings = SettingsStore.shared
        let previous = settings.selectedSpeechModel
        let previousBackend = settings.meetingTranscriptionBackendID
        defer { settings.selectedSpeechModel = previous; settings.meetingTranscriptionBackendID = previousBackend }
        settings.selectedSpeechModel = .parakeetTDT
        settings.meetingTranscriptionBackendID = .productionDefault
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let arbiter = StubArbiter()
        let gate = PermissionPreflightGate()
        let reached = self.expectation(description: "admitted preparation waiting")
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: MemoryCheckpointProcessingController(), audioArbiter: arbiter,
            prepareRecordingDependencies: { _ in
                if arbiter.acquireCount > 0 { reached.fulfill(); await gate.wait() }
            })
        var configuration = self.makeConfiguration()
        configuration.languageCode = "en"
        // Only the strict no-file path prepares dependencies under the lease (see the sibling rollback test).
        configuration.audioStorageMode = .memoryOnly
        let task = Task { try await coordinator.startRecording(configuration: configuration) }
        await self.fulfillment(of: [reached], timeout: 2)
        task.cancel()
        XCTAssertEqual(arbiter.releaseCount, 0, "Noncooperative dependency work still owns admission")
        await gate.open()
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch is CancellationError { }
        XCTAssertEqual(arbiter.releaseCount, 1)
        XCTAssertEqual(capture.startCount, 0)
        let sessions = try await store.loadAll()
        XCTAssertTrue(sessions.isEmpty)
    }

    func testModelChangedDuringPermissionPromptIsValidatedBeforeCaptureAllocation() async throws {
        let settings = SettingsStore.shared
        let originalModel = settings.selectedSpeechModel
        defer { settings.selectedSpeechModel = originalModel }
        settings.selectedSpeechModel = .parakeetTDT
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let capture = StubCaptureController()
        capture.startResult = MeetingCaptureStartResult(tracks: [self.makeMicrophoneTrack(chunks: [])], firstPresentationTime: nil)
        let arbiter = StubArbiter()
        let gate = PermissionPreflightGate()
        let preflightReached = self.expectation(description: "permission prompt suspended")
        capture.onPreflight = {
            preflightReached.fulfill()
            await gate.wait()
        }
        let store = MeetingSessionStore(rootDirectory: dir)
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: capture, processing: StubProcessingController(), audioArbiter: arbiter
        )
        self.addTeardownBlock { @MainActor in
            await gate.open()
            await coordinator.shutdownForTermination()
        }
        var configuration = self.makeConfiguration()
        configuration.languageCode = "en"
        let start = Task { try await coordinator.startRecording(configuration: configuration) }
        await self.fulfillment(of: [preflightReached], timeout: 2)
        XCTAssertEqual(arbiter.acquireCount, 0)
        settings.selectedSpeechModel = .gigaam
        await gate.open()
        do {
            _ = try await start.value
            XCTFail("The prepared model cannot be replaced while its permission prompt is open")
        } catch is CancellationError { }
        XCTAssertEqual(arbiter.acquireCount, 0)
        XCTAssertEqual(arbiter.releaseCount, 0, "Changed preparation must stop before acquiring capture")
        XCTAssertEqual(capture.startCount, 0, "Capture and captions cannot start with the stale preflight model")
        XCTAssertEqual(coordinator.liveTranscript, .empty)
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertTrue(coordinator.isQuiescent)
        let sessions = try await store.loadAll()
        XCTAssertTrue(sessions.isEmpty, "No invalid session may be persisted before final configuration validation")
    }

    func testFrozenHostCapabilitiesRejectModelChangedDuringIntelPermissionPrompt() async throws {
        let settings = SettingsStore.shared
        let originalModel = settings.selectedSpeechModel
        defer { settings.selectedSpeechModel = originalModel }
        settings.selectedSpeechModel = .gigaam
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let capture = StubCaptureController()
        capture.startResult = MeetingCaptureStartResult(tracks: [self.makeMicrophoneTrack(chunks: [])], firstPresentationTime: nil)
        let arbiter = StubArbiter()
        let gate = PermissionPreflightGate()
        let preflightReached = self.expectation(description: "Intel permission prompt suspended")
        capture.onPreflight = {
            preflightReached.fulfill()
            await gate.wait()
        }
        let store = MeetingSessionStore(rootDirectory: dir)
        var frozenConfigurations: [MeetingFinalProcessingConfiguration] = []
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: capture, processing: StubProcessingController(), audioArbiter: arbiter,
            validateFrozenRecordingConfiguration: { configuration in
                frozenConfigurations.append(configuration)
                try PichiMeetingProviderFactory.validateRecordingConfiguration(configuration, isAppleSilicon: false)
            }
        )
        self.addTeardownBlock { @MainActor in
            await gate.open()
            await coordinator.shutdownForTermination()
        }
        var configuration = self.makeConfiguration()
        configuration.languageCode = "ru"
        let start = Task { try await coordinator.startRecording(configuration: configuration) }
        await self.fulfillment(of: [preflightReached], timeout: 2)
        XCTAssertEqual(arbiter.acquireCount, 0)
        settings.selectedSpeechModel = .parakeetTDT
        await gate.open()
        do {
            _ = try await start.value
            XCTFail("The chosen model cannot change between preparation and capture")
        } catch is CancellationError { }
        XCTAssertTrue(frozenConfigurations.isEmpty)
        XCTAssertEqual(arbiter.acquireCount, 0)
        XCTAssertEqual(arbiter.releaseCount, 0)
        XCTAssertEqual(capture.startCount, 0)
        XCTAssertEqual(coordinator.liveTranscript, .empty)
        XCTAssertTrue(coordinator.isQuiescent)
        let sessions = try await store.loadAll()
        XCTAssertTrue(sessions.isEmpty)
    }

    func testFrozenHostCapabilitiesStillRejectPreparedModelBeforeCapture() async throws {
        let settings = SettingsStore.shared
        let originalModel = settings.selectedSpeechModel
        defer { settings.selectedSpeechModel = originalModel }
        settings.selectedSpeechModel = .parakeetTDT
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let capture = StubCaptureController()
        let arbiter = StubArbiter()
        let store = MeetingSessionStore(rootDirectory: dir)
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: StubProcessingController(), audioArbiter: arbiter,
            validateFrozenRecordingConfiguration: { try PichiMeetingProviderFactory.validateRecordingConfiguration($0, isAppleSilicon: false) })
        var configuration = self.makeConfiguration()
        configuration.languageCode = "ru"
        do { _ = try await coordinator.startRecording(configuration: configuration); XCTFail("Unsupported frozen hardware must reject capture") }
        catch { XCTAssertEqual(error as? MeetingProviderOptionsError, .unsupportedArchitecture) }
        XCTAssertEqual(arbiter.acquireCount, 1)
        XCTAssertEqual(arbiter.releaseCount, 1)
        XCTAssertEqual(capture.startCount, 0)
        let sessions = try await store.loadAll()
        XCTAssertTrue(sessions.isEmpty)
    }

    func testDeniedPermissionNeverAcquiresMeetingLease() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let capture = StubCaptureController()
        capture.preflightError = MeetingCaptureError.microphonePermissionDenied
        let arbiter = StubArbiter()
        let coordinator = MeetingSessionCoordinator(
            store: MeetingSessionStore(rootDirectory: dir),
            capture: capture,
            processing: StubProcessingController(),
            audioArbiter: arbiter
        )

        do {
            _ = try await coordinator.startRecording(configuration: self.makeConfiguration())
            XCTFail("denied microphone permission must fail before audio ownership")
        } catch {
            guard case MeetingCaptureError.microphonePermissionDenied = error else {
                return XCTFail("Expected microphonePermissionDenied, got \(error)")
            }
        }
        XCTAssertEqual(arbiter.acquireCount, 0)
        XCTAssertNil(coordinator.activeSession)
        XCTAssertEqual(coordinator.state, .idle)
    }

    func testArbiterDoubleAcquireThrowsRecordingAlreadyActive() async throws {
        let leasing = FakeASRActivityLeasing()
        let arbiter = AudioActivityArbiter { leasing }

        _ = try await arbiter.acquireMeetingCapture()
        do {
            _ = try await arbiter.acquireMeetingCapture()
            XCTFail("Expected .recordingAlreadyActive")
        } catch {
            guard case MeetingCoordinatorError.recordingAlreadyActive = error else {
                return XCTFail("Expected .recordingAlreadyActive, got \(error)")
            }
        }
        XCTAssertEqual(leasing.acquireCount, 1)
        XCTAssertEqual(leasing.prepareCount, 1)
    }

    func testArbiterRejectsSecondAcquireWhileFirstHandoffIsSuspended() async throws {
        let leasing = SuspendedHandoffASRActivityLeasing()
        let arbiter = AudioActivityArbiter { leasing }
        let firstAcquire = Task { try await arbiter.acquireMeetingCapture() }

        while leasing.prepareStarted == false {
            await Task.yield()
        }
        do {
            _ = try await arbiter.acquireMeetingCapture()
            XCTFail("Expected the published preparing lease to reject re-entrant acquisition")
        } catch {
            guard case MeetingCoordinatorError.recordingAlreadyActive = error else {
                return XCTFail("Expected .recordingAlreadyActive, got \(error)")
            }
        }

        leasing.resumePrepare()
        let lease = try await firstAcquire.value
        await arbiter.release(lease)
        XCTAssertEqual(leasing.handbackCount, 1)
    }

    func testCancelledSuspendedHandoffRollsBackBeforeReturningLease() async throws {
        let leasing = SuspendedHandoffASRActivityLeasing()
        let arbiter = AudioActivityArbiter { leasing }
        let acquire = Task { try await arbiter.acquireMeetingCapture() }

        while leasing.prepareStarted == false {
            await Task.yield()
        }
        acquire.cancel()
        leasing.resumePrepare()

        do {
            _ = try await acquire.value
            XCTFail("Canceled handoff must not return a usable meeting lease")
        } catch is CancellationError {}
        XCTAssertEqual(leasing.handbackCount, 1)

        let replacement = try await arbiter.acquireMeetingCapture()
        await arbiter.release(replacement)
    }

    func testArbiterReleaseThenReacquireSucceeds() async throws {
        let leasing = FakeASRActivityLeasing()
        let arbiter = AudioActivityArbiter { leasing }

        let lease = try await arbiter.acquireMeetingCapture()
        await arbiter.release(lease)
        XCTAssertEqual(leasing.releaseCount, 1)
        XCTAssertEqual(leasing.handbackCount, 1)

        let reacquired = try await arbiter.acquireMeetingCapture()
        XCTAssertNotEqual(lease, reacquired)
        XCTAssertEqual(leasing.acquireCount, 2)
    }

    func testConcurrentDuplicateReleaseCoalescesUntilHandbackCompletes() async throws {
        let leasing = SuspendedHandbackASRActivityLeasing()
        let arbiter = AudioActivityArbiter { leasing }
        let lease = try await arbiter.acquireMeetingCapture()

        let firstRelease = Task { await arbiter.release(lease) }
        while leasing.handbackStarted == false {
            await Task.yield()
        }
        let duplicateRelease = Task { await arbiter.release(lease) }
        await Task.yield()

        XCTAssertEqual(leasing.handbackCount, 1, "duplicate release must await the retained handback")
        do {
            _ = try await arbiter.acquireMeetingCapture()
            XCTFail("meeting ownership must remain published until handback finishes")
        } catch {
            guard case MeetingCoordinatorError.recordingAlreadyActive = error else {
                return XCTFail("Expected .recordingAlreadyActive, got \(error)")
            }
        }

        leasing.resumeHandback()
        await firstRelease.value
        await duplicateRelease.value
        XCTAssertEqual(leasing.handbackCount, 1)

        let replacement = try await arbiter.acquireMeetingCapture()
        await arbiter.release(replacement)
    }

    func testArbiterReleaseWithStaleLeaseIsNoOp() async throws {
        let leasing = FakeASRActivityLeasing()
        let arbiter = AudioActivityArbiter { leasing }

        let lease = try await arbiter.acquireMeetingCapture()
        await arbiter.release(MeetingAudioActivityLease(id: UUID())) // stale, not the held lease
        XCTAssertEqual(leasing.releaseCount, 0, "a stale lease must not release the real ASR activity")

        await arbiter.release(lease)
        XCTAssertEqual(leasing.releaseCount, 1)
    }

    func testArbiterProviderThrowingLeavesCoordinatorStateUntouched() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let arbiter = AudioActivityArbiter { throw MeetingCoordinatorError.dictationActive }
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: arbiter
        )

        do {
            _ = try await coordinator.startRecording(configuration: self.makeConfiguration(title: "Blocked"))
            XCTFail("Expected startRecording to throw when the ASR provider is unavailable")
        } catch {}

        XCTAssertNil(coordinator.activeSession)
        XCTAssertEqual(coordinator.state, .idle)
    }

    // MARK: - Final-review regressions (O1/O2/O3/O4/O5/O10)

    /// O1: `resetForNewMeeting` enqueues a fire-and-forget save stamping `recoveryResolvedAt`;
    /// a sweep that races it must flush that queued write before reading sessions from disk, or
    /// it sees the pre-stamp copy and skips a session that's actually eligible.
    func testSweepFlushesQueuedPersistenceBeforeReadingSessionsOnDisk() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let realStore = MeetingSessionStore(rootDirectory: dir)
        let track = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        let session = self.makeSession(state: .interrupted, endedAt: Date(timeIntervalSinceNow: -10), audioTracks: [track])
        try await realStore.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: realStore)

        try await self.withRetentionPolicy(.afterTranscription) {
            let recorder = EventRecorder()
            let gatedStore = GatedThrowingSaveStore(inner: realStore, recorder: recorder)
            let coordinator = MeetingSessionCoordinator(
                store: gatedStore, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
            )
            await coordinator.ensureRestored()
            XCTAssertEqual(coordinator.activeSession?.id, session.id)

            await gatedStore.closeGate()
            let saveCountBeforeReset = await recorder.events.filter { $0 == "store.save.start" }.count
            // Enqueues the recoveryResolvedAt stamp (parked at the gate) and schedules a sweep.
            try coordinator.resetForNewMeeting()

            for _ in 0..<40 {
                let count = await recorder.events.filter { $0 == "store.save.start" }.count
                if count > saveCountBeforeReset { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            await gatedStore.openGate()

            var persisted: MeetingSession?
            for _ in 0..<60 {
                persisted = try await realStore.load(id: session.id)
                if persisted?.retention.audioDeletedAt != nil { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertNotNil(persisted?.recoveryResolvedAt, "the queued stamp must have landed")
            XCTAssertNotNil(persisted?.retention.audioDeletedAt, "the sweep must have seen the stamped copy, not a stale one")
            XCTAssertTrue(persisted?.audioTracks.allSatisfy { $0.chunks.isEmpty } ?? false)
        }
    }

    /// O3: when the mutation gate (not real capture/stop/retry activity) is the only blocker,
    /// startRecording must surface the more honest `.maintenanceInProgress`.
    func testStartRecordingThrowsMaintenanceInProgressWhileGateHeld() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let realStore = MeetingSessionStore(rootDirectory: dir)
        let (session, speakerA, _, _) = self.makeCorrectionSession(state: .completed)
        try await realStore.create(session)

        let recorder = EventRecorder()
        let gatedStore = GatedThrowingSaveStore(inner: realStore, recorder: recorder)
        await gatedStore.closeGate()
        let coordinator = MeetingSessionCoordinator(
            store: gatedStore, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        let correctionTask = Task { try await coordinator.renameSpeaker(sessionID: session.id, speakerID: speakerA, to: "Held") }
        for _ in 0..<40 {
            if await recorder.events.contains("store.save.start") { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        do {
            _ = try await coordinator.startRecording(configuration: self.makeConfiguration(title: "Blocked"))
            XCTFail("Expected startRecording to throw while the mutation gate is held")
        } catch let error as MeetingCoordinatorError {
            guard case .maintenanceInProgress = error else {
                return XCTFail("Expected .maintenanceInProgress, got \(error)")
            }
        }

        await gatedStore.openGate()
        _ = try await correctionTask.value
    }

    /// O2: termination must not spin forever behind a parked correction/audio-mutation save;
    /// it waits a bounded amount of time and then proceeds regardless.
    func testShutdownForTerminationCompletesWhileCorrectionIsParked() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let realStore = MeetingSessionStore(rootDirectory: dir)
        let (session, speakerA, _, _) = self.makeCorrectionSession(state: .completed)
        try await realStore.create(session)

        let recorder = EventRecorder()
        let gatedStore = GatedThrowingSaveStore(inner: realStore, recorder: recorder)
        await gatedStore.closeGate()
        let coordinator = MeetingSessionCoordinator(
            store: gatedStore, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        let correctionTask = Task { try? await coordinator.renameSpeaker(sessionID: session.id, speakerID: speakerA, to: "Held") }
        for _ in 0..<40 {
            if await recorder.events.contains("store.save.start") { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        // The gate never opens here; returning at all (instead of hanging) is the assertion.
        await coordinator.shutdownForTermination()

        await gatedStore.openGate()
        _ = try? await correctionTask.value
    }

    /// O10: the retention timer is scheduled when a future deadline exists and cleared otherwise.
    func testHasScheduledRetentionSweepReflectsTimerState() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let track = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        let session = self.makeSession(state: .completed, endedAt: Date(), audioTracks: [track])
        try await store.create(session)

        try await self.withRetentionPolicy(.days7) {
            let coordinator = MeetingSessionCoordinator(
                store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
            )
            await coordinator.sweepExpiredAudio()
            XCTAssertTrue(coordinator.hasScheduledRetentionSweep, "a 7-day deadline is in the future and should be scheduled")
        }

        try await self.withRetentionPolicy(.never) {
            let coordinator = MeetingSessionCoordinator(
                store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
            )
            await coordinator.sweepExpiredAudio()
            XCTAssertFalse(coordinator.hasScheduledRetentionSweep, "policy .never has no deadline to schedule against")
        }
    }

    /// A contended past-deadline session must re-arm within 60s instead of being skipped forever.
    /// Caught mid-`retryProcessing`: the sweep reads disk state (`.completed`, eligible) while
    /// `isSafeToSweep` reads in-memory state (`.processing`, contended) — the race the re-arm exists for.
    func testContendedSweepPastDeadlineSessionReArmsWithinSixtySeconds() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let realStore = MeetingSessionStore(rootDirectory: dir)
        var (session, _, _, _) = self.makeCorrectionSession(state: .completed)
        session.startedAt = Date().addingTimeInterval(-30 * 24 * 60 * 60)
        session.endedAt = session.startedAt
        try await realStore.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: realStore)

        let recorder = EventRecorder()
        let gatedStore = GatedThrowingSaveStore(inner: realStore, recorder: recorder)
        await gatedStore.closeGate()
        let coordinator = MeetingSessionCoordinator(
            store: gatedStore, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )
        await coordinator.ensureRestored()

        try await self.withRetentionPolicy(.days7) {
            let retryTask = Task { try await coordinator.retryProcessing(sessionID: session.id) }

            for _ in 0..<40 {
                if await recorder.events.contains("store.save.start") { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            let eventsSoFar = await recorder.events
            XCTAssertTrue(eventsSoFar.contains("store.save.start"))
            guard case .processing = coordinator.state else {
                await gatedStore.openGate()
                _ = try? await retryTask.value
                return XCTFail("retryProcessing did not reach .processing before its save landed")
            }

            await coordinator.sweepExpiredAudio()
            let reloaded = try await realStore.load(id: session.id)
            XCTAssertNil(reloaded?.retention.audioDeletedAt, "a contended session must not be swept")
            XCTAssertTrue(coordinator.hasScheduledRetentionSweep, "a contended past-deadline session must re-arm a retry")

            await gatedStore.openGate()
            _ = try await retryTask.value
        }
    }

    /// deleteSession racing shutdownForTermination must never resurrect the session as an
    /// interrupted offer: delete wins, coordinator settles at `.idle`, session gone from disk.
    func testDeleteVersusTerminationLeavesNoResurrectionAndSettlesAtIdle() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let realStore = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeSession(
            state: .interrupted,
            endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])]
        )
        try await realStore.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: realStore)

        let recorder = EventRecorder()
        let gatedStore = GatedDeleteStore(inner: realStore, recorder: recorder)
        let coordinator = MeetingSessionCoordinator(
            store: gatedStore, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )
        await coordinator.ensureRestored()
        XCTAssertEqual(coordinator.activeSession?.id, session.id)

        let deleteTask = Task { try await coordinator.deleteSession(id: session.id) }
        for _ in 0..<40 {
            if await recorder.events.contains("store.delete.start") { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let eventsSoFar = await recorder.events
        XCTAssertTrue(eventsSoFar.contains("store.delete.start"))

        // Returns promptly mid-delete: it waits on isMutatingSession, not isDeleting.
        await coordinator.shutdownForTermination()

        await gatedStore.openGate()
        try await deleteTask.value

        XCTAssertNil(coordinator.activeSession)
        XCTAssertEqual(coordinator.state, .idle)
        let reloaded = try? await realStore.load(id: session.id)
        XCTAssertNil(reloaded, "deleteSession must have the final say; termination must not resurrect it")
    }

    /// O5: renaming a speaker to its current name must be a true no-op — no save, no undo entry.
    func testNoOpRenameDoesNotPushUndoOrTouchStore() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let (session, speakerA, _, _) = self.makeCorrectionSession(state: .completed)
        try await store.create(session)
        let before = try await store.load(id: session.id)

        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )
        let currentName = try XCTUnwrap(before?.speakers.first(where: { $0.id == speakerA })?.displayName)

        let result = try await coordinator.renameSpeaker(sessionID: session.id, speakerID: speakerA, to: currentName)
        XCTAssertEqual(result, before)
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))

        let reloaded = try await store.load(id: session.id)
        XCTAssertEqual(reloaded, before)
    }

    // MARK: - Call module of a recording

    func testRecordingKeepsItsCallModuleFromStartAndLaterDetection() async throws {
        // Speech is deferred at start, so this recording never downloads the selected model.
        let suite = "CallModuleRecording.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(SettingsStore.SpeechModel.parakeetTDTv2.rawValue, forKey: SettingsStore.Keys.selectedSpeechModel)
        defaults.set(MeetingBackendID.productionDefault.rawValue, forKey: SettingsStore.Keys.meetingTranscriptionBackendID)
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let microphone = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        var application = self.makeMicrophoneTrack(chunks: [])
        application.kind = .applicationAudio
        capture.startResult = .init(tracks: [microphone, application], firstPresentationTime: nil)
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture,
            processing: StubProcessingController(), audioArbiter: StubArbiter(),
            settings: SettingsStore(defaults: defaults, initializeDesktop: false),
            validateRecordingModels: { throw NSError(domain: "MeetingProbe", code: 9) },
            registeredModelsExistOnDisk: { _ in false })
        self.addTeardownBlock { @MainActor in await coordinator.shutdownForTermination() }
        var configuration = self.makeConfiguration()
        configuration.mode = .onlineCall
        configuration.application = .init(bundleIdentifier: "us.zoom.xos", displayName: "Synthetic Zoom")
        // After a deferred start only streaming mode transcribes the saved audio at Stop.
        configuration.speakerProcessingMode = .streaming
        let session = try await coordinator.startRecording(configuration: configuration)
        XCTAssertEqual(coordinator.state, .recordingDegraded(session.id), "The recording must run without preparing a model")
        XCTAssertEqual(session.communicationModuleID, "zoom", "The selected native call app names the module at start")

        coordinator.noteCommunicationModule("google-meet", for: UUID())
        XCTAssertEqual(coordinator.activeSession?.communicationModuleID, "zoom", "Another recording's call cannot rename this one")
        coordinator.noteCommunicationModule("yandex-telemost", for: session.id)
        XCTAssertEqual(coordinator.activeSession?.communicationModuleID, "yandex-telemost")

        capture.stopResult = .init(tracks: [microphone, application], stoppedAt: session.startedAt.addingTimeInterval(2))
        let completed = try await coordinator.stopAndTranscribe()
        XCTAssertEqual(completed.communicationModuleID, "yandex-telemost", "Stop must preserve the latest call module")
        coordinator.noteCommunicationModule("zoom", for: session.id)
        let saved = try await store.load(id: session.id)
        XCTAssertEqual(saved?.communicationModuleID, "yandex-telemost", "A stopped recording cannot be renamed by late detection")
    }

    // MARK: - Meeting location lifecycle

    func testLocationLookupWaitsForCaptureAndDoesNotDelayRecordingStart() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let track = self.makeMicrophoneTrack(chunks: [])
        capture.startResult = .init(tracks: [track], firstPresentationTime: nil)
        let captureEntered = PermissionPreflightGate(), captureReleased = PermissionPreflightGate()
        capture.onStart = { await captureEntered.open(); await captureReleased.wait() }
        let resolver = GatedMeetingLocationResolver()
        defer {
            resolver.finishAll(with: nil)
            Task { await captureReleased.open() }
        }
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture,
            processing: StubProcessingController(), audioArbiter: StubArbiter(), settings: try self.makeLocationSettings(), locationResolver: resolver)
        self.addTeardownBlock { @MainActor in await coordinator.shutdownForTermination() }
        var startReturned = false
        let start = Task { @MainActor in
            defer { startReturned = true }
            return try await coordinator.startRecording(configuration: self.makeConfiguration())
        }
        defer { start.cancel() }
        try await self.waitForLocationCondition("Capture must enter its suspended start") {
            await captureEntered.hasOpened()
        }
        await self.drainCaptureEvents()
        XCTAssertTrue(resolver.requests.isEmpty, "Location authorization cannot run before capture starts")
        await captureReleased.open()
        try await self.waitForLocationCondition("Recording start must return while location is unresolved") { startReturned }
        let session = try await start.value
        try await self.waitForLocationCondition("A started in-room recording must request its location") {
            resolver.requests.count == 1
        }
        XCTAssertEqual(coordinator.state, .recording(session.id))
        XCTAssertNil(coordinator.activeSession?.location)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(resolver.requests.first?.startedAt), session.startedAt)
        XCTAssertFalse(resolver.requests.first?.languages.isEmpty ?? true)

        let location = self.makeSyntheticMeetingLocation()
        resolver.finishRequest(0, with: location)
        try await self.waitForLocationCondition("The active recording must publish its resolved location") {
            coordinator.activeSession?.location == location
        }
        capture.stopResult = .init(tracks: [track], stoppedAt: session.startedAt.addingTimeInterval(2))
        let completed = try await coordinator.stopAndTranscribe()
        XCTAssertEqual(completed.state, .completed)
        XCTAssertEqual(completed.location, location, "Stop must preserve the latest location snapshot")
        let saved = try await store.load(id: session.id)
        XCTAssertEqual(saved?.location, location, "The existing persistence queue must retain the location")
    }

    func testStopJoinsLocationLookupAndRejectsItsCancelledResultBeforeNextSession() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let track = self.makeMicrophoneTrack(chunks: [])
        capture.startResult = .init(tracks: [track], firstPresentationTime: nil)
        let resolver = GatedMeetingLocationResolver()
        defer { resolver.finishAll(with: nil) }
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture,
            processing: StubProcessingController(), audioArbiter: StubArbiter(), settings: try self.makeLocationSettings(), locationResolver: resolver)
        self.addTeardownBlock { @MainActor in await coordinator.shutdownForTermination() }
        let first = try await coordinator.startRecording(configuration: self.makeConfiguration())
        try await self.waitForLocationCondition("The first location lookup must be in flight") { resolver.requests.count == 1 }
        capture.stopResult = .init(tracks: [track], stoppedAt: first.startedAt.addingTimeInterval(2))
        var stopReturned = false
        let stop = Task { @MainActor in
            defer { stopReturned = true }
            return try await coordinator.stopAndTranscribe()
        }
        try await self.waitForLocationCondition("Stop must cancel its location owner") { resolver.cancelledRequests.contains(0) }
        XCTAssertFalse(stopReturned, "Stop must join location cleanup before completing")
        resolver.finishRequest(0, with: self.makeSyntheticMeetingLocation())
        let completed = try await stop.value
        XCTAssertTrue(resolver.returnedAfterCancellation[0] == true)
        XCTAssertNil(completed.location, "A resolver that ignores cancellation cannot change the stopped snapshot")
        let savedFirst = try await store.load(id: first.id)
        XCTAssertNil(savedFirst?.location)

        try await self.waitForLocationCondition("The completed coordinator must become ready for another recording") {
            coordinator.isQuiescent
        }
        let second = try await coordinator.startRecording(configuration: self.makeConfiguration())
        try await self.waitForLocationCondition("The next session must own a separate lookup") { resolver.requests.count == 2 }
        XCTAssertNotEqual(second.id, first.id)
        XCTAssertNil(coordinator.activeSession?.location, "The cancelled previous lookup cannot leak into a new recording")
        let secondLocation = self.makeSyntheticMeetingLocation(address: "20 Second Example Street, Sample City")
        resolver.finishRequest(1, with: secondLocation)
        try await self.waitForLocationCondition("Only the current lookup may update the next recording") {
            coordinator.activeSession?.location == secondLocation
        }
        capture.stopResult = .init(tracks: [track], stoppedAt: second.startedAt.addingTimeInterval(2))
        let secondCompleted = try await coordinator.stopAndTranscribe()
        XCTAssertEqual(secondCompleted.location, secondLocation)
        let unchangedFirst = try await store.load(id: first.id)
        let savedSecond = try await store.load(id: second.id)
        XCTAssertNil(unchangedFirst?.location)
        XCTAssertEqual(savedSecond?.location, secondLocation)
    }

    func testTerminationJoinsLocationLookupAndRejectsItsCancelledResult() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let track = self.makeMicrophoneTrack(chunks: [])
        capture.startResult = .init(tracks: [track], firstPresentationTime: nil)
        let resolver = GatedMeetingLocationResolver()
        defer { resolver.finishAll(with: nil) }
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture,
            processing: StubProcessingController(), audioArbiter: StubArbiter(), settings: try self.makeLocationSettings(), locationResolver: resolver)
        self.addTeardownBlock { @MainActor in await coordinator.shutdownForTermination() }
        let session = try await coordinator.startRecording(configuration: self.makeConfiguration())
        try await self.waitForLocationCondition("Location must be pending before termination") { resolver.requests.count == 1 }
        capture.stopResult = .init(tracks: [track], stoppedAt: session.startedAt.addingTimeInterval(2))
        var terminationReturned = false
        let termination = Task { @MainActor in
            await coordinator.shutdownForTermination()
            terminationReturned = true
        }
        try await self.waitForLocationCondition("Termination must cancel its location owner") { resolver.cancelledRequests.contains(0) }
        XCTAssertFalse(terminationReturned, "Termination cannot finish with a detached location task")
        resolver.finishRequest(0, with: self.makeSyntheticMeetingLocation())
        await termination.value
        XCTAssertTrue(resolver.returnedAfterCancellation[0] == true)
        XCTAssertNil(coordinator.currentSession?.location)
        let saved = try await store.load(id: session.id)
        XCTAssertEqual(saved?.state, .interrupted)
        XCTAssertNil(saved?.location, "A cancelled result cannot rewrite the termination manifest")
    }

    func testOnlineCallNeverRequestsMeetingLocation() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let track = self.makeMicrophoneTrack(chunks: [])
        var applicationTrack = track
        applicationTrack.id = UUID()
        applicationTrack.kind = .applicationAudio
        applicationTrack.sourceIdentifier = "system-audio"
        let tracks = [track, applicationTrack]
        capture.startResult = .init(tracks: tracks, firstPresentationTime: nil)
        let resolver = GatedMeetingLocationResolver()
        defer { resolver.finishAll(with: nil) }
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture,
            processing: StubProcessingController(), audioArbiter: StubArbiter(), settings: try self.makeLocationSettings(), locationResolver: resolver)
        self.addTeardownBlock { @MainActor in await coordinator.shutdownForTermination() }
        var configuration = self.makeConfiguration()
        configuration.mode = .onlineCall
        configuration.applicationAudioScope = .systemAudio
        let session = try await coordinator.startRecording(configuration: configuration)
        await self.drainCaptureEvents()
        XCTAssertTrue(resolver.requests.isEmpty, "Online calls must not request a physical meeting address")
        capture.stopResult = .init(tracks: tracks, stoppedAt: session.startedAt.addingTimeInterval(2))
        let completed = try await coordinator.stopAndTranscribe()
        XCTAssertTrue(resolver.requests.isEmpty)
        XCTAssertNil(completed.location)
        let saved = try await store.load(id: session.id)
        XCTAssertNil(saved?.location)
    }

    func testDisabledMeetingLocationNeverStartsLookup() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let track = self.makeMicrophoneTrack(chunks: [])
        capture.startResult = .init(tracks: [track], firstPresentationTime: nil)
        let settings = try self.makeLocationSettings(enabled: false)
        let resolver = GatedMeetingLocationResolver()
        defer { resolver.finishAll(with: nil) }
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture,
            processing: StubProcessingController(), audioArbiter: StubArbiter(), settings: settings, locationResolver: resolver)
        self.addTeardownBlock { @MainActor in await coordinator.shutdownForTermination() }
        let session = try await coordinator.startRecording(configuration: self.makeConfiguration())
        await self.drainCaptureEvents()
        XCTAssertTrue(resolver.requests.isEmpty, "No location request or authorization without opt-in")
        settings.meetingLocationEnabled = true
        await self.drainCaptureEvents()
        XCTAssertTrue(resolver.requests.isEmpty, "Enabling location only affects future recordings")
        capture.stopResult = .init(tracks: [track], stoppedAt: session.startedAt.addingTimeInterval(2))
        let completed = try await coordinator.stopAndTranscribe()
        XCTAssertNil(completed.location)
    }

    /// An app that starts a recording through the Local API can name its place: the name is saved
    /// with the recording and the device is not asked where it is. So is the reason when Pichi ends
    /// the recording because that app went silent.
    func testMeetingPlaceNamedByTheCallerIsSavedWithoutALookup() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let track = self.makeMicrophoneTrack(chunks: [])
        capture.startResult = .init(tracks: [track], firstPresentationTime: nil)
        let resolver = GatedMeetingLocationResolver()
        defer { resolver.finishAll(with: nil) }
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture,
            processing: StubProcessingController(), audioArbiter: StubArbiter(), settings: try self.makeLocationSettings(), locationResolver: resolver)
        self.addTeardownBlock { @MainActor in await coordinator.shutdownForTermination() }
        var configuration = self.makeConfiguration()
        configuration.locationName = "Office, floor 3"
        configuration.externalID = "42/7"
        let session = try await coordinator.startRecording(configuration: configuration)
        await self.drainCaptureEvents()
        XCTAssertNil(session.expiredKeepAliveSeconds)
        capture.stopResult = .init(tracks: [track], stoppedAt: session.startedAt.addingTimeInterval(2))
        _ = try await coordinator.stopAndTranscribe(expiredKeepAliveSeconds: 300)
        XCTAssertTrue(resolver.requests.isEmpty, "The caller already said where the recording is made")
        let loaded = try await store.load(id: session.id)
        var saved = try XCTUnwrap(loaded)
        XCTAssertNil(saved.location)
        XCTAssertEqual(saved.locationName, "Office, floor 3")
        XCTAssertEqual(saved.externalID, "42/7")
        XCTAssertEqual(saved.expiredKeepAliveSeconds, 300)
        XCTAssertEqual(saved.savedLocationLabel(language: .english), "Office, floor 3")
        saved.requiresEncryptedPersistence = true
        saved.profileOwnership = nil
        XCTAssertNil(saved.savedLocationLabel(language: .english), "A concealed recording does not show its place")
    }

    func testDisablingMeetingLocationCancelsAndRejectsPendingLookup() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let track = self.makeMicrophoneTrack(chunks: [])
        capture.startResult = .init(tracks: [track], firstPresentationTime: nil)
        let settings = try self.makeLocationSettings()
        let resolver = GatedMeetingLocationResolver()
        defer { resolver.finishAll(with: nil) }
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture,
            processing: StubProcessingController(), audioArbiter: StubArbiter(), settings: settings, locationResolver: resolver)
        self.addTeardownBlock { @MainActor in await coordinator.shutdownForTermination() }
        let session = try await coordinator.startRecording(configuration: self.makeConfiguration())
        try await self.waitForLocationCondition("The opted-in recording must own its lookup") { resolver.requests.count == 1 }
        settings.meetingLocationEnabled = false
        try await self.waitForLocationCondition("Turning location off must cancel the lookup") { resolver.cancelledRequests.contains(0) }
        resolver.finishRequest(0, with: self.makeSyntheticMeetingLocation())
        await self.drainCaptureEvents()
        XCTAssertNil(coordinator.activeSession?.location)
        capture.stopResult = .init(tracks: [track], stoppedAt: session.startedAt.addingTimeInterval(2))
        let completed = try await coordinator.stopAndTranscribe()
        XCTAssertNil(completed.location)
        let saved = try await store.load(id: session.id)
        XCTAssertNil(saved?.location)
    }

    private func makeLocationSettings(enabled: Bool = true) throws -> SettingsStore {
        let name = "MeetingLocationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        self.addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        let settings = SettingsStore(defaults: defaults)
        settings.selectedSpeechModel = .parakeetTDTv2
        settings.meetingTranscriptionBackendID = .productionDefault
        settings.meetingLocationEnabled = enabled
        return settings
    }

    private func makeSyntheticMeetingLocation(address: String = "10 Example Street, Sample City") -> MeetingLocation {
        MeetingLocation(latitude: 51.5, longitude: -0.1, horizontalAccuracy: 25,
            capturedAt: Date(timeIntervalSince1970: 1_800_000_000),
            addresses: ["en": address, "ru": "Примерная улица, 10, Тестовый город"])
    }

    private func waitForLocationCondition(
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @MainActor () async -> Bool
    ) async throws {
        for _ in 0..<1_000 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail(message, file: file, line: line)
        throw NSError(domain: "MeetingLocationTestTimeout", code: 1)
    }

    // MARK: - Default meeting title

    func testDefaultTitleUsesApplicationName() {
        let title = MeetingTranscriptionSetupDraft.defaultTitle(mode: .onlineCall, applicationDisplayName: "Zoom")
        XCTAssertEqual(title, "Zoom call")
        let meetTitle = MeetingTranscriptionSetupDraft.defaultTitle(mode: .onlineCall, applicationDisplayName: "Google Meet")
        XCTAssertEqual(meetTitle, "Google Meet call")
    }

    func testDefaultTitleForInRoomIgnoresApplicationName() {
        XCTAssertEqual(
            MeetingTranscriptionSetupDraft.defaultTitle(mode: .inRoom, applicationDisplayName: "Zoom"),
            "In-room meeting"
        )
        XCTAssertEqual(
            MeetingTranscriptionSetupDraft.defaultTitle(mode: .inRoom, applicationDisplayName: nil),
            "In-room meeting"
        )
    }

    func testDefaultTitleFallsBackWhenNoApplicationSelected() {
        XCTAssertEqual(MeetingTranscriptionSetupDraft.defaultTitle(mode: .onlineCall, applicationDisplayName: nil), "Meeting")
    }

    func testAutomaticMeetingTitleUsesRecordingStartAndPreservesCustomNames() throws {
        let timebase = MeetingTimebaseMetadata(startedHostTime: 1, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let configuration = MeetingCaptureConfiguration(
            mode: .inRoom,
            title: "Meeting",
            microphone: .init(captureDeviceID: "fixture", displayName: "Fixture"),
            timestampDefaultTitle: true
        )
        let first = MeetingSession(configuration: configuration, startedAt: startedAt, timebase: timebase)
        let later = MeetingSession(configuration: configuration, startedAt: startedAt.addingTimeInterval(3600), timebase: timebase)
        XCTAssertTrue(first.title.hasPrefix("Meeting · "))
        XCTAssertNotEqual(first.title, later.title)
        XCTAssertEqual(first.defaultTitleBase, "Meeting")
        XCTAssertEqual(first.startedAt, startedAt)
        XCTAssertEqual(first.selectedMicrophone, configuration.microphone)
        var custom = configuration
        custom.title = "Weekly planning"
        custom.timestampDefaultTitle = false
        let named = MeetingSession(configuration: custom, startedAt: startedAt, timebase: timebase)
        XCTAssertEqual(named.title, "Weekly planning")
        XCTAssertNil(named.defaultTitleBase)
        let restored = try JSONDecoder().decode(MeetingSession.self, from: JSONEncoder().encode(first))
        XCTAssertEqual(restored.title, first.title)
        XCTAssertEqual(restored.defaultTitleBase, "Meeting")
        // Screens show the date beside the name, so the shown name drops the stamp.
        XCTAssertEqual(first.displayTitle, "Meeting")
        XCTAssertEqual(named.displayTitle, "Weekly planning")
    }

    func testOldDefaultTitleWithoutMetadataShowsWithoutItsStamp() throws {
        var (session, _, _, _) = self.makeCorrectionSession(state: .completed)
        session.title = "ChatGPT call" + MeetingSession.defaultTitleStamp(session.startedAt)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(session)) as? [String: Any])
        json.removeValue(forKey: "defaultTitleBase")
        let restored = try JSONDecoder().decode(MeetingSession.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(restored.displayTitle, "ChatGPT call")
        // The stored title is untouched; only what screens show changes.
        XCTAssertEqual(restored.title, session.title)

        session.title = "Standup · Dec 4"
        XCTAssertEqual(session.displayTitle, "Standup · Dec 4")
    }

    func testGeneratedTitleKeepsTranscriptLanguageAndExcludesStartInEitherInterface() throws {
        var (session, _, _, _) = self.makeCorrectionSession(state: .completed)
        session.defaultTitleBase = "Meeting"
        session.automaticTitle = .init(algorithmVersion: MeetingUniversalTitleEngine.algorithmVersion,
            candidateID: "discussion__questions", localizationKey: "Discussion of questions",
            previousTitle: "Meeting with an old start", previousDefaultTitleBase: "Meeting", languageCode: "ru")
        XCTAssertEqual(session.displayTitle(language: .russian), "Обсуждение вопросов")
        XCTAssertEqual(session.displayTitle(language: .english), "Обсуждение вопросов")
        session.automaticTitle = .init(algorithmVersion: MeetingUniversalTitleEngine.algorithmVersion,
            candidateID: "discussion__questions", localizationKey: "Discussion of questions",
            previousTitle: "Meeting with an old start", previousDefaultTitleBase: "Meeting", languageCode: "en")
        XCTAssertEqual(session.displayTitle(language: .russian), "Discussion of questions")
        XCTAssertEqual(session.displayTitle(language: .english), "Discussion of questions")
    }

    func testOldMeetingWithoutAutomaticTitleMetadataKeepsItsTitle() throws {
        let (session, _, _, _) = self.makeCorrectionSession(state: .completed)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(session)) as? [String: Any])
        json.removeValue(forKey: "defaultTitleBase")
        let restored = try JSONDecoder().decode(MeetingSession.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(restored.title, session.title)
        XCTAssertNil(restored.defaultTitleBase)
    }

    // MARK: - Rename session

    func testAwaitedPersistenceSurvivesCoalescingAndFailure() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let recorder = EventRecorder()
        let store = GatedThrowingSaveStore(inner: MeetingSessionStore(rootDirectory: dir), recorder: recorder)
        let queue = MeetingSessionPersistenceQueue(store: store)
        var session = self.makeSession(state: .recording, audioTracks: [self.makeMicrophoneTrack(chunks: [])])
        await store.closeGate()
        queue.enqueue(session)
        for _ in 0..<100 {
            if await recorder.events.contains("store.save.start") { break }
            await Task.yield()
        }
        session.title = "Renamed"
        let titleSnapshot = session
        let rename = Task { try await queue.save(titleSnapshot) }
        for _ in 0..<20 {
            await Task.yield()
        }
        session.events = [.init(id: UUID(), occurredAt: Date(timeIntervalSince1970: 1000), kind: .echoFilteringUnavailable, trackID: nil, detail: nil)]
        queue.enqueue(session)
        await store.openGate()
        try await rename.value
        await queue.flush()
        let saved = try await store.load(id: session.id)
        XCTAssertEqual(saved?.title, "Renamed")
        XCTAssertEqual(saved?.events, session.events)
        await store.throwOnNextSave()
        await XCTAssertThrowsErrorAsync(try await queue.save(session))
        try await queue.save(session)
        let counts = await store.savedEventCounts
        XCTAssertEqual(counts, [0, 1, 1], "Coalescing must retain the waiter and failure must not strand the worker")
    }

    func testRenameWhileRecordingPreservesCaptureAndFinalTitle() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let microphone = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: StubProcessingController(), audioArbiter: StubArbiter())
        let started = try await coordinator.startRecording(configuration: self.makeConfiguration())
        try await Task.sleep(nanoseconds: 100_000_000) // Let startup retention maintenance finish before gating saves.
        let renamed = try await coordinator.renameSession(sessionID: started.id, to: "  Weekly planning  ")
        XCTAssertEqual(renamed.title, "Weekly planning")
        XCTAssertNil(renamed.defaultTitleBase)
        XCTAssertEqual(coordinator.state, .recording(started.id))
        XCTAssertEqual(capture.startCount, 1)
        XCTAssertEqual(capture.stopCount, 0)
        XCTAssertEqual(renamed.audioTracks, started.audioTracks)
        XCTAssertEqual(renamed.selectedMicrophone, started.selectedMicrophone)
        XCTAssertEqual(renamed.events, started.events)
        XCTAssertEqual(renamed.startedAt, started.startedAt)
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: started.id))
        let saved = try await store.load(id: started.id)
        XCTAssertEqual(saved?.title, renamed.title)
        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        let completed = try await coordinator.stopAndTranscribe()
        XCTAssertEqual(completed.title, renamed.title)
        let reloaded = try await store.load(id: started.id)
        XCTAssertEqual(reloaded?.title, renamed.title)
        XCTAssertEqual(reloaded?.state, .completed)
    }

    func testNotesWhileRecordingSaveWithoutStoppingCaptureAndSurviveStop() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let microphone = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        let hook = RecordingMeetingHook()
        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: capture,
            processing: StubProcessingController(),
            audioArbiter: StubArbiter(),
            hooks: [hook]
        )
        let started = try await coordinator.startRecording(configuration: self.makeConfiguration())
        let updated = try await coordinator.updateNotes(sessionID: started.id, to: "## Agenda\n- budget\n\n")
        XCTAssertEqual(updated.notes, "## Agenda\n- budget")
        XCTAssertEqual(coordinator.state, .recording(started.id))
        XCTAssertEqual(capture.stopCount, 0)
        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        let completed = try await coordinator.stopAndTranscribe()
        XCTAssertEqual(completed.notes, "## Agenda\n- budget")
        let reloaded = try await store.load(id: started.id)
        XCTAssertEqual(reloaded?.notes, "## Agenda\n- budget")
        XCTAssertEqual(hook.finished, [started.id])
        XCTAssertEqual(hook.edited, [], "Notes typed while recording belong to the finished meeting")
        _ = try await coordinator.updateNotes(sessionID: started.id, to: "Follow up")
        XCTAssertEqual(hook.edited, [started.id])
    }

    func testNotesTypedWhileStartingOrStoppingAreNotOverwrittenBySnapshots() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let microphone = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: StubProcessingController(), audioArbiter: StubArbiter())
        capture.onStart = { @MainActor in
            guard let id = coordinator.activeSession?.id else { return XCTFail("Start must publish the session first") }
            do { _ = try await coordinator.updateNotes(sessionID: id, to: "typed while starting") } catch { XCTFail("\(error)") }
        }
        let started = try await coordinator.startRecording(configuration: self.makeConfiguration())
        XCTAssertEqual(started.notes, "typed while starting")
        let persistedAtStart = try await store.load(id: started.id)
        XCTAssertEqual(persistedAtStart?.notes, "typed while starting")
        capture.onStop = { @MainActor in
            do { _ = try await coordinator.updateNotes(sessionID: started.id, to: "typed while stopping") } catch { XCTFail("\(error)") }
        }
        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        let completed = try await coordinator.stopAndTranscribe()
        XCTAssertEqual(completed.notes, "typed while stopping")
        let reloaded = try await store.load(id: started.id)
        XCTAssertEqual(reloaded?.notes, "typed while stopping")
    }

    func testNotesEditedDuringProcessingAreKeptInTheCompletedMeeting() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let microphone = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        let processing = GatedProcessingController()
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: processing, audioArbiter: StubArbiter())
        let started = try await coordinator.startRecording(configuration: self.makeConfiguration())
        _ = try await coordinator.updateNotes(sessionID: started.id, to: "first")
        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        let stopping = Task { try await coordinator.stopAndTranscribe() }
        for _ in 0..<200 where !processing.didStart {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(processing.didStart)
        _ = try await coordinator.updateNotes(sessionID: started.id, to: "first\n- typed while processing")
        processing.openGate()
        let completed = try await stopping.value
        XCTAssertEqual(completed.notes, "first\n- typed while processing")
        let reloaded = try await store.load(id: started.id)
        XCTAssertEqual(reloaded?.notes, "first\n- typed while processing")
    }

    func testNotesTypedBeforeAFailedStartAreSavedWithoutRecoverableAudio() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        capture.startError = MeetingCaptureError.captureStartFailed("Capture could not finish starting")
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: StubProcessingController(), audioArbiter: StubArbiter())
        capture.onStart = { @MainActor in
            guard let id = coordinator.activeSession?.id else { return XCTFail("Start must publish the session first") }
            do { _ = try await coordinator.updateNotes(sessionID: id, to: "typed while preparing") } catch { XCTFail("\(error)") }
        }
        await XCTAssertThrowsErrorAsync(try await coordinator.startRecording(configuration: self.makeConfiguration()))
        // No recoverable audio: the failed manifest is still written, but no offer stays in memory.
        XCTAssertNil(coordinator.activeSession)
        let sessions = try await store.loadAll()
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.state, .failed)
        XCTAssertEqual(sessions.first?.notes, "typed while preparing")
    }

    func testNotesTypedDuringAFailedStartSurviveOnTheRecoverableOffer() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = GatedThrowingSaveStore(inner: MeetingSessionStore(rootDirectory: dir), recorder: EventRecorder())
        let capture = StubCaptureController()
        let microphone = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: StubProcessingController(), audioArbiter: StubArbiter())
        capture.onStart = { @MainActor in
            guard let id = coordinator.activeSession?.id else { return XCTFail("Start must publish the session first") }
            do { _ = try await coordinator.updateNotes(sessionID: id, to: "typed while preparing") } catch { XCTFail("\(error)") }
            capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
            withUnsafeCurrentTask { $0?.cancel() }
        }
        capture.onStop = { @MainActor in
            guard let id = coordinator.activeSession?.id else { return XCTFail("The failing start must still own the session") }
            do { _ = try await coordinator.updateNotes(sessionID: id, to: "typed while start failed") } catch { XCTFail("\(error)") }
        }
        // onStart cancels the capture attempt. The subsequent disk read belongs to the caller.
        let starting = Task { try await coordinator.startRecording(configuration: self.makeConfiguration()) }
        await XCTAssertThrowsErrorAsync(try await starting.value) { XCTAssertTrue($0 is CancellationError) }
        let offer = try XCTUnwrap(coordinator.activeSession)
        XCTAssertEqual(offer.state, .failed)
        XCTAssertEqual(offer.notes, "typed while start failed")
        let reloaded = try await store.load(id: offer.id)
        XCTAssertEqual(reloaded?.state, .failed)
        XCTAssertEqual(reloaded?.notes, "typed while start failed")
    }

    func testNotesEditedDuringFailedProcessingAreKept() async throws {
        try await self.assertNotesSurviveProcessingError(ProcessingFailure(), expectedState: .failed)
    }

    func testNotesEditedDuringCancelledProcessingAreKept() async throws {
        try await self.assertNotesSurviveProcessingError(CancellationError(), expectedState: .interrupted)
    }

    private func assertNotesSurviveProcessingError(_ error: Error, expectedState: MeetingSessionState) async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let microphone = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        let processing = GatedFailingProcessingController(error: error)
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: processing, audioArbiter: StubArbiter())
        let started = try await coordinator.startRecording(configuration: self.makeConfiguration())
        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        let stopping = Task { try await coordinator.stopAndTranscribe() }
        for _ in 0..<500 where !processing.didStart {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(processing.didStart)
        _ = try await coordinator.updateNotes(sessionID: started.id, to: "typed while processing")
        processing.openGate()
        await XCTAssertThrowsErrorAsync(try await stopping.value)
        XCTAssertEqual(coordinator.activeSession?.state, expectedState)
        XCTAssertEqual(coordinator.activeSession?.notes, "typed while processing")
        let reloaded = try await store.load(id: started.id)
        XCTAssertEqual(reloaded?.state, expectedState)
        XCTAssertEqual(reloaded?.notes, "typed while processing")
    }

    func testNotesEditedDuringTheFinalSaveAreSaved() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let recorder = EventRecorder()
        let store = GatedThrowingSaveStore(inner: MeetingSessionStore(rootDirectory: dir), recorder: recorder)
        let capture = StubCaptureController()
        let microphone = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        let processing = GatedProcessingController()
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: processing, audioArbiter: StubArbiter())
        let started = try await coordinator.startRecording(configuration: self.makeConfiguration())
        _ = try await coordinator.updateNotes(sessionID: started.id, to: "before the final save")
        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        let stopping = Task { try await coordinator.stopAndTranscribe() }
        for _ in 0..<500 where !processing.didStart {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(processing.didStart)
        // Hold the completed-state save open, the only save after processing returns.
        await store.closeGate()
        let savesBefore = await recorder.events.count
        processing.openGate()
        for _ in 0..<500 {
            if await recorder.events.count > savesBefore { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let savesStarted = await recorder.events.count
        XCTAssertEqual(savesStarted, savesBefore + 1, "The completed-state save must be held")
        _ = try await coordinator.updateNotes(sessionID: started.id, to: "typed during the final save")
        await store.openGate()
        let completed = try await stopping.value
        XCTAssertEqual(completed.notes, "typed during the final save")
        XCTAssertEqual(coordinator.latestCompletedSession?.notes, "typed during the final save")
        let reloaded = try await store.load(id: started.id)
        XCTAssertEqual(reloaded?.state, .completed)
        XCTAssertEqual(reloaded?.notes, "typed during the final save")
    }

    func testNotesOnFinishedMeetingSaveAndClearToNil() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let saved = self.makeSession(state: .completed, audioTracks: [self.makeMicrophoneTrack(chunks: [])])
        try await store.create(saved)
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter())
        let updated = try await coordinator.updateNotes(sessionID: saved.id, to: "- [ ] follow up")
        XCTAssertEqual(updated.notes, "- [ ] follow up")
        let persisted = try await store.load(id: saved.id)
        XCTAssertEqual(persisted?.notes, "- [ ] follow up")
        let cleared = try await coordinator.updateNotes(sessionID: saved.id, to: "  \n")
        XCTAssertNil(cleared.notes)
        let reloaded = try await store.load(id: saved.id)
        XCTAssertNil(reloaded?.notes)
    }

    func testNotesForADeletedMeetingThrowAndDoNotRecreateIt() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let saved = self.makeSession(state: .completed, audioTracks: [self.makeMicrophoneTrack(chunks: [])])
        try await store.create(saved)
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter())
        let sessionDirectory = try await store.sessionDirectory(for: saved.id)
        try await coordinator.deleteSession(id: saved.id)

        do {
            _ = try await coordinator.updateNotes(sessionID: saved.id, to: "late notes")
            XCTFail("notes for a deleted meeting must not save")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionDirectory.path))
        let reloaded = try await store.load(id: saved.id)
        XCTAssertNil(reloaded)
    }

    func testNotesOnInterruptedRecoveryOfferAreSaved() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = StubCaptureController()
        let microphone = self.makeMicrophoneTrack(chunks: [])
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: StubProcessingController(), audioArbiter: StubArbiter())
        let session = try await coordinator.startRecording(configuration: self.makeConfiguration())
        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        capture.emit(.sourceApplicationEnded(detail: "Zoom is no longer available to record."))
        for _ in 0..<1000 {
            if coordinator.isQuiescent, coordinator.state == .interrupted(session.id) { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(coordinator.state, .interrupted(session.id))
        XCTAssertEqual(coordinator.activeSession?.id, session.id)
        let updated = try await coordinator.updateNotes(sessionID: session.id, to: "after the drop")
        XCTAssertEqual(updated.notes, "after the drop")
        XCTAssertEqual(coordinator.activeSession?.notes, "after the drop")
        let reloaded = try await store.load(id: session.id)
        XCTAssertEqual(reloaded?.notes, "after the drop")
    }

    func testRenameWhileRecordingRejectsBlankAndRecoversAfterSaveFailure() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = GatedThrowingSaveStore(inner: MeetingSessionStore(rootDirectory: dir), recorder: EventRecorder())
        let capture = StubCaptureController()
        capture.startResult = MeetingCaptureStartResult(tracks: [self.makeMicrophoneTrack(chunks: [])], firstPresentationTime: nil)
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: StubProcessingController(), audioArbiter: StubArbiter())
        let started = try await coordinator.startRecording(configuration: self.makeConfiguration())
        try await Task.sleep(nanoseconds: 100_000_000) // Let startup retention maintenance finish before gating saves.
        await XCTAssertThrowsErrorAsync(try await coordinator.renameSession(sessionID: started.id, to: " \n "))
        XCTAssertEqual(coordinator.activeSession?.title, started.title)
        await store.throwOnNextSave()
        await XCTAssertThrowsErrorAsync(try await coordinator.renameSession(sessionID: started.id, to: "Planning"))
        XCTAssertTrue(coordinator.isRecording)
        XCTAssertEqual(capture.startCount, 1)
        XCTAssertEqual(capture.stopCount, 0)
        _ = try await coordinator.renameSession(sessionID: started.id, to: "Planning")
        let reloaded = try await store.load(id: started.id)
        XCTAssertEqual(reloaded?.title, "Planning")
        await coordinator.shutdownForTermination()
    }

    func testRenameWhileRecordingKeepsIncomingEventsAndAllowsStopDuringSave() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let recorder = EventRecorder()
        let store = GatedThrowingSaveStore(inner: MeetingSessionStore(rootDirectory: dir), recorder: recorder)
        let capture = StubCaptureController()
        let microphone = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: StubProcessingController(), audioArbiter: StubArbiter())
        let started = try await coordinator.startRecording(configuration: self.makeConfiguration())
        try await Task.sleep(nanoseconds: 100_000_000) // Let startup retention maintenance finish before gating saves.
        await store.closeGate()
        let rename = Task { try await coordinator.renameSession(sessionID: started.id, to: "Live planning") }
        for _ in 0..<200 where coordinator.activeSession?.title != "Live planning" {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(coordinator.activeSession?.title, "Live planning")
        await XCTAssertThrowsErrorAsync(try await coordinator.renameSession(sessionID: started.id, to: "Overlapping edit"))
        capture.emit(.microphoneEchoProtectionChanged(.unfiltered))
        await self.drainCaptureEvents()
        let events = try XCTUnwrap(coordinator.activeSession).events
        XCTAssertFalse(events.isEmpty)
        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        let stop = Task { try await coordinator.stopAndTranscribe() }
        for _ in 0..<100 where coordinator.state != .stopping(started.id) {
            await Task.yield()
        }
        XCTAssertEqual(coordinator.state, .stopping(started.id), "Stop must be accepted while the title save is pending")
        await store.openGate()
        _ = try await rename.value
        let completed = try await stop.value
        XCTAssertEqual(completed.title, "Live planning")
        XCTAssertEqual(completed.events, events)
        let saved = try await store.load(id: started.id)
        XCTAssertEqual(saved?.state, .completed, "A queued rename must never overwrite terminal state")
        XCTAssertEqual(saved?.events.map(\.id), events.map(\.id))
        XCTAssertEqual(saved?.title, "Live planning")
    }

    func testRenameSessionRejectsEmptyOrWhitespaceTitle() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let (session, _, _, _) = self.makeCorrectionSession(state: .completed)
        try await store.create(session)

        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        for invalidTitle in ["", "   ", "\n\t"] {
            await XCTAssertThrowsErrorAsync(
                try await coordinator.renameSession(sessionID: session.id, to: invalidTitle)
            ) { error in
                XCTAssertEqual(error as? MeetingDomainError, .emptyMeetingTitle)
            }
        }

        let reloaded = try await store.load(id: session.id)
        XCTAssertEqual(reloaded?.title, session.title)
    }

    func testRenameSessionTrimsAndPersistsWithoutTouchingUndoStack() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var (session, _, _, _) = self.makeCorrectionSession(state: .completed)
        session.defaultTitleBase = "Meeting"
        try await store.create(session)

        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        let renamed = try await coordinator.renameSession(sessionID: session.id, to: "  Weekly Sync  ")
        XCTAssertEqual(renamed.title, "Weekly Sync")
        XCTAssertNil(renamed.defaultTitleBase)

        let reloaded = try await store.load(id: session.id)
        XCTAssertEqual(reloaded?.title, "Weekly Sync")
        XCTAssertNil(reloaded?.defaultTitleBase)
        // A title rename must not consume the transcript-correction undo stack.
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
    }

    func testRenameGeneratedSessionToVisibleTitleBecomesExplicit() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var (session, _, _, _) = self.makeCorrectionSession(state: .completed)
        session.defaultTitleBase = "Meeting"
        session.automaticTitle = .init(algorithmVersion: MeetingUniversalTitleEngine.algorithmVersion,
            candidateID: "discussion__questions", localizationKey: "Discussion of questions",
            previousTitle: "Original automatic title", previousDefaultTitleBase: "Meeting", languageCode: "ru")
        try await store.create(session)
        let visible = session.displayTitle
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        let renamed = try await coordinator.renameSession(sessionID: session.id, to: visible)
        XCTAssertEqual(renamed.title, visible)
        XCTAssertNil(renamed.defaultTitleBase)
        XCTAssertNil(renamed.automaticTitle)
        let saved = try await store.loadTranscript(id: session.id)
        XCTAssertEqual(saved?.title, visible)
        XCTAssertNil(saved?.automaticTitle)
        XCTAssertNil(saved?.defaultTitleBase)
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
    }

    func testRenameLocatedSessionToStoredTitleBecomesExplicitAndSurvivesReload() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var (session, _, _, _) = self.makeCorrectionSession(state: .completed)
        session.mode = .inRoom
        session.defaultTitleBase = "Meeting"
        session.location = self.makeSyntheticMeetingLocation()
        let requestedTitle = session.title
        XCTAssertNotEqual(session.displayTitle(language: .english), requestedTitle)
        XCTAssertNotEqual(session.displayTitle(language: .russian), requestedTitle)
        try await store.create(session)
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        let renamed = try await coordinator.renameSession(sessionID: session.id, to: requestedTitle)
        XCTAssertNil(renamed.defaultTitleBase)
        let saved = try await store.load(id: session.id)
        let reloaded = try XCTUnwrap(saved)
        XCTAssertNil(reloaded.defaultTitleBase)
        XCTAssertEqual(reloaded.location, session.location)
        XCTAssertEqual(reloaded.displayTitle(language: .english), requestedTitle)
        XCTAssertEqual(reloaded.displayTitle(language: .russian), requestedTitle)
        let exported = try XCTUnwrap(JSONSerialization.jsonObject(
            with: MeetingTranscriptExporter.json(for: reloaded)) as? [String: Any])
        XCTAssertEqual(exported["title"] as? String, requestedTitle)
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
    }

    func testRenamingToTheShownNameKeepsADefaultTitleDefault() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        var (session, _, _, _) = self.makeCorrectionSession(state: .completed)
        session.defaultTitleBase = "Meeting"
        session.title = "Meeting" + MeetingSession.defaultTitleStamp(session.startedAt)
        try await store.create(session)

        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        let unchanged = try await coordinator.renameSession(sessionID: session.id, to: " Meeting ")
        XCTAssertEqual(unchanged.title, session.title)
        XCTAssertEqual(unchanged.defaultTitleBase, "Meeting")

        let renamed = try await coordinator.renameSession(sessionID: session.id, to: "Meeting notes")
        XCTAssertEqual(renamed.title, "Meeting notes")
        XCTAssertEqual(renamed.displayTitle, "Meeting notes")
        XCTAssertNil(renamed.defaultTitleBase)
    }

    func testRenameSessionNoOpWhenTitleIsIdentical() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let (session, _, _, _) = self.makeCorrectionSession(state: .completed)
        try await store.create(session)
        let before = try await store.load(id: session.id)

        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )

        let result = try await coordinator.renameSession(sessionID: session.id, to: session.title)
        XCTAssertEqual(result, before)
        let reloaded = try await store.load(id: session.id)
        XCTAssertEqual(reloaded, before)
    }

    func testRenameSessionPreservesLegacySummaryKindsAcrossReloads() async throws {
        let root = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let prompt = "List risks by owner."
        let generatedAt = Date(timeIntervalSince1970: 1_700_000_000)

        for provider in ["fixture", MeetingSummaryOnDevice.providerID] {
            let dir = root.appendingPathComponent(provider, isDirectory: true)
            let store = MeetingSessionStore(rootDirectory: dir)
            let (session, _, _, _) = self.makeCorrectionSession(state: .completed)
            try await store.create(session)
            let directory = try await store.sessionDirectory(for: session.id)
            let legacyHash = MeetingSummaryInput.fingerprint(MeetingSummaryInput.transcript(for: session))
            for kind in MeetingSummaryKind.allCases {
                let saved = MeetingSummaryController.SavedSummary(
                    transcriptHash: legacyHash,
                    modelID: "fixture-model",
                    text: "Saved \(kind.rawValue) summary",
                    providerID: provider,
                    providerName: "Fixture provider",
                    promptVersion: MeetingSummaryInput.currentPromptVersion,
                    generatedAt: generatedAt,
                    promptHash: kind == .custom ? MeetingSummaryInput.fingerprint(prompt) : nil
                )
                let file = directory.appendingPathComponent("manual-summary-\(kind.rawValue).json")
                try JSONEncoder().encode(saved).write(to: file, options: .atomic)
                let controller = MeetingSummaryController(store: store)
                await controller.refresh(session: session, kind: kind)
                XCTAssertEqual(controller.output, saved.text, "Legacy \(kind) summary should load before rename")
            }

            let coordinator = MeetingSessionCoordinator(
                store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
            )
            _ = try await coordinator.renameSession(sessionID: session.id, to: "Weekly Sync")

            // A new store and controller must recover the summaries from disk, without live state.
            let reloadedStore = MeetingSessionStore(rootDirectory: dir)
            let loaded = try await reloadedStore.loadTranscript(id: session.id)
            let renamed = try XCTUnwrap(loaded)
            XCTAssertEqual(renamed.title, "Weekly Sync")
            let controller = MeetingSummaryController(store: reloadedStore)
            var upgradedFiles: [MeetingSummaryKind: Data] = [:]
            for kind in MeetingSummaryKind.allCases {
                await controller.refresh(session: renamed, kind: kind)
                XCTAssertEqual(controller.output, "Saved \(kind.rawValue) summary", "\(provider): \(kind)")
                XCTAssertEqual(controller.outputProvenance, "Fixture provider · fixture-model")
                let file = directory.appendingPathComponent("manual-summary-\(kind.rawValue).json")
                let data = try Data(contentsOf: file)
                upgradedFiles[kind] = data
                let saved = try JSONDecoder().decode(MeetingSummaryController.SavedSummary.self, from: data)
                XCTAssertEqual(saved.transcriptHashVersion, MeetingSummaryController.SavedSummary.currentTranscriptHashVersion)
                XCTAssertEqual(saved.generatedAt, generatedAt)
                XCTAssertEqual(saved.providerID, provider)
            }

            // Already-upgraded summaries survive another rename without rewriting their files.
            let secondRename = try await coordinator.renameSession(sessionID: session.id, to: "New Weekly Sync")
            for kind in MeetingSummaryKind.allCases {
                await controller.refresh(session: secondRename, kind: kind)
                XCTAssertEqual(controller.output, "Saved \(kind.rawValue) summary")
                let file = directory.appendingPathComponent("manual-summary-\(kind.rawValue).json")
                XCTAssertEqual(try Data(contentsOf: file), upgradedFiles[kind])
            }
            XCTAssertFalse(controller.outputIsOutdated, "A title change does not make a summary outdated")
            var corrected = secondRename
            corrected.transcriptSegments[0].text += " A transcript correction."
            await controller.refresh(session: corrected, kind: .detailed)
            XCTAssertEqual(controller.output, "Saved detailed summary")
            XCTAssertTrue(controller.outputIsOutdated, "Renaming must not disable transcript change detection")
            corrected = secondRename
            corrected.speakers[0].displayName = "Corrected speaker"
            await controller.refresh(session: corrected, kind: .participants)
            XCTAssertEqual(controller.output, "Saved participants summary")
            XCTAssertTrue(controller.outputIsOutdated, "Renaming must not disable speaker change detection")
        }
    }

    func testRenameSessionDoesNotUpgradeOutdatedOrInvalidSavedSummaries() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let (session, _, _, _) = self.makeCorrectionSession(state: .completed)
        try await store.create(session)
        let directory = try await store.sessionDirectory(for: session.id)
        let hash = MeetingSummaryInput.fingerprint(MeetingSummaryInput.transcript(for: session))
        let stale = MeetingSummaryController.SavedSummary(transcriptHash: "old transcript", modelID: "fixture", text: "Stale", providerID: "fixture", promptVersion: MeetingSummaryInput.currentPromptVersion)
        let retired = MeetingSummaryController.SavedSummary(transcriptHash: hash, modelID: "old-model", text: "Retired")
        let unknownVersion = MeetingSummaryController.SavedSummary(transcriptHash: hash, modelID: "fixture", text: "Future", providerID: "fixture", promptVersion: MeetingSummaryInput.currentPromptVersion, transcriptHashVersion: 99)
        let missingPrompt = MeetingSummaryController.SavedSummary(transcriptHash: hash, modelID: "fixture", text: "Missing prompt contract", providerID: "fixture", promptVersion: nil)
        let oldPrompt = MeetingSummaryController.SavedSummary(transcriptHash: hash, modelID: "fixture", text: "Old prompt contract", providerID: "fixture", promptVersion: MeetingSummaryInput.currentPromptVersion - 1)
        let futurePrompt = MeetingSummaryController.SavedSummary(transcriptHash: hash, modelID: "fixture", text: "Future prompt contract", providerID: "fixture", promptVersion: MeetingSummaryInput.currentPromptVersion + 1)
        let files: [MeetingSummaryKind: Data] = try [
            .executive: JSONEncoder().encode(stale),
            .detailed: JSONEncoder().encode(retired),
            .actions: Data("corrupt summary".utf8),
            .decisions: JSONEncoder().encode(unknownVersion),
            .topics: JSONEncoder().encode(missingPrompt),
            .participants: JSONEncoder().encode(oldPrompt),
            .custom: JSONEncoder().encode(futurePrompt),
        ]
        for (kind, data) in files {
            try data.write(to: directory.appendingPathComponent("manual-summary-\(kind.rawValue).json"), options: .atomic)
        }
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )
        let renamed = try await coordinator.renameSession(sessionID: session.id, to: "Weekly Sync")
        let controller = MeetingSummaryController(store: store)
        let shownAsOutdated: [MeetingSummaryKind: String] = [.executive: "Stale", .decisions: "Future"]
        for (kind, data) in files {
            await controller.refresh(session: renamed, kind: kind)
            if let text = shownAsOutdated[kind] {
                XCTAssertEqual(controller.output, text, "\(kind) stays visible")
                XCTAssertTrue(controller.outputIsOutdated, "\(kind) is marked outdated")
            } else {
                XCTAssertTrue(controller.output.isEmpty, "\(kind) must stay hidden")
            }
            let file = directory.appendingPathComponent("manual-summary-\(kind.rawValue).json")
            XCTAssertEqual(try Data(contentsOf: file), data, "An invalid file must not be upgraded")
        }
    }

    func testFailedRenameKeepsMigratedSummaryVisibleAndAllowsRetry() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let (session, _, _, _) = self.makeCorrectionSession(state: .completed)
        try await store.create(session)
        let directory = try await store.sessionDirectory(for: session.id)
        let file = directory.appendingPathComponent("manual-summary-detailed.json")
        let saved = MeetingSummaryController.SavedSummary(
            transcriptHash: MeetingSummaryInput.fingerprint(MeetingSummaryInput.transcript(for: session)),
            modelID: "fixture",
            text: "Detailed summary",
            providerID: "fixture",
            promptVersion: MeetingSummaryInput.currentPromptVersion
        )
        try JSONEncoder().encode(saved).write(to: file, options: .atomic)
        let failingStore = GatedThrowingSaveStore(inner: store, recorder: EventRecorder())
        await failingStore.throwOnNextSave()
        let coordinator = MeetingSessionCoordinator(
            store: failingStore, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter()
        )
        await XCTAssertThrowsErrorAsync(try await coordinator.renameSession(sessionID: session.id, to: "Weekly Sync"))
        let loaded = try await store.loadTranscript(id: session.id)
        let unchanged = try XCTUnwrap(loaded)
        XCTAssertEqual(unchanged.title, session.title)
        let controller = MeetingSummaryController(store: store)
        await controller.refresh(session: unchanged, kind: .detailed)
        XCTAssertEqual(controller.output, saved.text)

        let renamed = try await coordinator.renameSession(sessionID: session.id, to: "Weekly Sync")
        await controller.refresh(session: renamed, kind: .detailed)
        XCTAssertEqual(controller.output, saved.text)
    }
}

/// XCTAssertThrowsError has no async overload; this bridges an async throwing expression.
private func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    _ errorHandler: (Error) -> Void = { _ in },
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("Expected an error to be thrown", file: file, line: line)
    } catch {
        errorHandler(error)
    }
}

// MARK: - Test doubles

private final class ThrowingDirectoryStore: MeetingSessionStoring, @unchecked Sendable {
    private let wrapped: MeetingSessionStore
    var throwOnSessionDirectory = true

    init(wrapping wrapped: MeetingSessionStore) {
        self.wrapped = wrapped
    }

    func create(_ session: MeetingSession) async throws {
        try await self.wrapped.create(session)
    }

    func save(_ session: MeetingSession) async throws {
        try await self.wrapped.save(session)
    }

    func load(id: MeetingSessionID) async throws -> MeetingSession? {
        try await self.wrapped.load(id: id)
    }

    func loadAll() async throws -> [MeetingSession] {
        try await self.wrapped.loadAll()
    }

    func loadRecoverable() async throws -> [MeetingSession] {
        try await self.wrapped.loadRecoverable()
    }

    func sessionDirectory(for id: MeetingSessionID) async throws -> URL {
        if self.throwOnSessionDirectory { throw CocoaError(.fileWriteNoPermission) }
        return try await self.wrapped.sessionDirectory(for: id)
    }

    func existingSessionDirectory(for id: MeetingSessionID) async throws -> URL? {
        try await self.wrapped.existingSessionDirectory(for: id)
    }

    func delete(id: MeetingSessionID) async throws {
        try await self.wrapped.delete(id: id)
    }

    func deleteAudioFiles(for id: MeetingSessionID) async throws {
        try await self.wrapped.deleteAudioFiles(for: id)
    }
}

private actor PermissionPreflightGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if self.isOpen { return }
        await withCheckedContinuation { self.waiters.append($0) }
    }
    func hasOpened() -> Bool { self.isOpen }
    func open() {
        self.isOpen = true
        let pending = self.waiters
        self.waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

actor EventRecorder {
    private(set) var events: [String] = []
    func record(_ event: String) {
        self.events.append(event)
    }
}

/// Mirrors capture's one consumed owner and its separately joined runtime/model stages.
/// A second Stop after completion fails exactly as the shipping capture engines do.
private actor SingleUseDrainingCaptureController: MeetingCaptureControlling {
    private let initialTrack: MeetingAudioTrack
    private var activeID: UUID?
    private var result: MeetingCaptureStopResult?
    private var partialFailure = false
    private var checkpoint: (@Sendable () async throws -> Void)?
    private var eventHandler: (@Sendable (MeetingCaptureEvent) -> Void)?
    private var stopTask: Task<MeetingCaptureStopResult, Error>?
    private let runtimeEntered = PermissionPreflightGate(), runtimeReleased = PermissionPreflightGate()
    private let modelEntered = PermissionPreflightGate(), modelReleased = PermissionPreflightGate()
    private let waiterCancelled = PermissionPreflightGate()
    private(set) var stopCalls = 0
    private(set) var shutdownCalls = 0
    init(track: MeetingAudioTrack) { initialTrack = track }
    func configure(result: MeetingCaptureStopResult, partialFailure: Bool,
                   checkpoint: @escaping @Sendable () async throws -> Void) {
        self.result = result; self.partialFailure = partialFailure; self.checkpoint = checkpoint
    }
    func preflightPermissions() async throws {}
    func start(session: MeetingSession, configuration: MeetingCaptureConfiguration, sessionDirectory: URL,
               eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
               liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?) async throws -> MeetingCaptureStartResult {
        activeID = session.id
        self.eventHandler = eventHandler
        return .init(tracks: [initialTrack], firstPresentationTime: nil)
    }
    func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult {
        stopCalls += 1
        if let stopTask { return try await stopTask.value }
        guard let activeID else { throw MeetingCaptureError.noActiveCapture }
        guard activeID == sessionID else { throw MeetingCaptureError.wrongActiveSession }
        let result = try XCTUnwrap(self.result), partialFailure = self.partialFailure, checkpoint = self.checkpoint
        let runtimeEntered = self.runtimeEntered, runtimeReleased = self.runtimeReleased
        let modelEntered = self.modelEntered, modelReleased = self.modelReleased
        let task = Task {
            await runtimeEntered.open(); await runtimeReleased.wait()
            await modelEntered.open(); await modelReleased.wait()
            try await checkpoint?()
            if partialFailure { throw MeetingCaptureError.captureStopFailed("Synthetic joined model failure", partialResult: result) }
            return result
        }
        stopTask = task
        let cancelled = waiterCancelled
        defer { self.activeID = nil; self.stopTask = nil }
        return try await withTaskCancellationHandler { try await task.value } onCancel: {
            Task { await cancelled.open() }
        }
    }
    func emit(_ event: MeetingCaptureEvent) { eventHandler?(event) }
    func shutdownForTermination() async { shutdownCalls += 1 }
    func waitForRuntimeStop() async throws { try await waitUntilOpen(runtimeEntered) }
    func releaseRuntimeStop() async { await runtimeReleased.open() }
    func waitForModelDrain() async throws { try await waitUntilOpen(modelEntered) }
    func releaseModelDrain() async { await modelReleased.open() }
    func waitForStopWaiterCancellation() async throws { try await waitUntilOpen(waiterCancelled) }
    private func waitUntilOpen(_ gate: PermissionPreflightGate) async throws {
        for _ in 0..<5_000 {
            if await gate.hasOpened() { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        throw NSError(domain: "SingleUseCaptureGateTimeout", code: 1)
    }
}

private final class StubCaptureController: MeetingCaptureControlling, @unchecked Sendable {
    var recordingTimePolicy: MeetingRecordingTimePolicy? = nil
    var usesMicrophoneControl = false
    private var microphoneControl: MeetingMicrophoneRecordingControl?
    private var microphoneGate: MeetingMicrophonePrivacyGate?
    private var controlledSessionID: MeetingSessionID?

    func setMicrophoneManuallyMuted(_ muted: Bool, sessionID: MeetingSessionID) async throws {
        guard sessionID == self.controlledSessionID, let control = self.microphoneControl else { throw MeetingCaptureError.wrongActiveSession }
        control.setManuallyMuted(muted)
    }

    func observeMeetingMute(_ state: MeetingMicrophoneMuteState) {
        self.microphoneControl?.observe(.init(state: state, observedAtHostTime: mach_absolute_time(), generation: 1))
    }
    var startResult = MeetingCaptureStartResult(tracks: [], firstPresentationTime: nil)
    var startError: Error?
    var startupEvents: [MeetingCaptureEvent] = []
    var onStart: (@Sendable () async -> Void)?
    var onStop: (@Sendable () async throws -> Void)?
    var stopResult: MeetingCaptureStopResult?
    var stopError: Error?
    var preflightError: Error?
    var onPreflight: (@Sendable () async -> Void)?
    private(set) var pauseChanges: [Bool] = []
    private(set) var preflightCount = 0
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private var eventHandler: (@Sendable (MeetingCaptureEvent) -> Void)?
    private var liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?

    func emitLive(kind: MeetingAudioTrackKind, sampleBuffer: CMSampleBuffer) {
        self.liveAudioHandler?(kind, sampleBuffer)
    }

    func emit(_ event: MeetingCaptureEvent) {
        self.eventHandler?(event)
    }

    func setPaused(_ paused: Bool) {
        self.pauseChanges.append(paused)
    }

    func preflightPermissions() async throws {
        self.preflightCount += 1
        await self.onPreflight?()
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
        self.eventHandler = eventHandler
        self.liveAudioHandler = liveAudioHandler
        if self.usesMicrophoneControl {
            let gate = MeetingMicrophonePrivacyGate(configuration: .init(admissionPolicy: .latchedTransitions), automaticWatchdog: false)
            self.microphoneGate = gate
            self.controlledSessionID = session.id
            self.microphoneControl = MeetingMicrophoneRecordingControl(gate: gate) { eventHandler(.microphoneMuteStateChanged($0)) }
        }
        for event in self.startupEvents {
            eventHandler(event)
        }
        await self.onStart?()
        if let startError { throw startError }
        return self.startResult
    }

    func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult {
        self.stopCount += 1
        self.microphoneControl?.finish()
        await self.microphoneGate?.stop()
        self.microphoneControl = nil
        self.microphoneGate = nil
        self.controlledSessionID = nil
        try await self.onStop?()
        if let stopError { throw stopError }
        return self.stopResult ?? MeetingCaptureStopResult(tracks: [], stoppedAt: Date())
    }

    func shutdownForTermination() async {}
}

/// Deliberately ignores cancellation until the test releases the response. The owner must
/// join it and reject that response rather than relying on the system adapter to cooperate.
@MainActor
private final class GatedMeetingLocationResolver: MeetingLocationResolving {
    struct Request {
        let startedAt: Date
        let languages: [PichiInterfaceLanguage]
    }

    private(set) var requests: [Request] = []
    private(set) var cancelledRequests: Set<Int> = []
    private(set) var returnedAfterCancellation: [Int: Bool] = [:]
    private var continuations: [Int: CheckedContinuation<MeetingLocation?, Never>] = [:]

    func locate(startedAt: Date, languages: [PichiInterfaceLanguage]) async -> MeetingLocation? {
        let request = self.requests.count
        self.requests.append(Request(startedAt: startedAt, languages: languages))
        return await withTaskCancellationHandler {
            let result = await withCheckedContinuation { self.continuations[request] = $0 }
            self.returnedAfterCancellation[request] = Task.isCancelled
            return result
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelledRequests.insert(request) }
        }
    }

    func finishRequest(_ request: Int, with location: MeetingLocation?) {
        self.continuations.removeValue(forKey: request)?.resume(returning: location)
    }

    func finishAll(with location: MeetingLocation?) {
        let pending = self.continuations.values
        self.continuations.removeAll()
        for continuation in pending { continuation.resume(returning: location) }
    }
}

private actor RejectCompletedTitleStore: MeetingSessionStoring {
    private let inner: MeetingSessionStore
    private let cancellation: Bool
    private(set) var rejected: MeetingSession?

    init(inner: MeetingSessionStore, cancellation: Bool) {
        self.inner = inner; self.cancellation = cancellation
    }

    func create(_ session: MeetingSession) async throws { try await self.inner.create(session) }
    func save(_ session: MeetingSession) async throws {
        if session.state == .completed, self.rejected == nil {
            self.rejected = session
            if self.cancellation { throw CancellationError() }
            throw CocoaError(.fileWriteUnknown)
        }
        try await self.inner.save(session)
    }
    func load(id: MeetingSessionID) async throws -> MeetingSession? { try await self.inner.load(id: id) }
    func loadAll() async throws -> [MeetingSession] { try await self.inner.loadAll() }
    func loadRecoverable() async throws -> [MeetingSession] { try await self.inner.loadRecoverable() }
    func sessionDirectory(for id: MeetingSessionID) async throws -> URL { try await self.inner.sessionDirectory(for: id) }
    func existingSessionDirectory(for id: MeetingSessionID) async throws -> URL? { try await self.inner.existingSessionDirectory(for: id) }
    func delete(id: MeetingSessionID) async throws { try await self.inner.delete(id: id) }
    func deleteAudioFiles(for id: MeetingSessionID) async throws { try await self.inner.deleteAudioFiles(for: id) }
}

@MainActor
private final class TitleFixtureProcessingController: MeetingProcessingControlling {
    func process(session: MeetingSession, sessionDirectory: URL,
                 progress: @escaping @MainActor (MeetingProcessingStage) -> Void) async throws -> MeetingProcessingResult {
        var segment = session.transcriptSegments[0]
        segment.text = String(repeating: "Я думаю о вопросе, почему возникает этот вопрос. ", count: 60)
        return MeetingProcessingResult(speakers: session.speakers, segments: [segment],
            attempt: .init(id: UUID(), startedAt: Date(), completedAt: Date(), stage: .completed,
                pipelineVersion: MeetingProcessingPipeline.pipelineVersion, asrProvider: nil, asrModel: nil,
                diarizationModel: nil, lastCompletedTrackID: nil, errorCode: nil))
    }
}

@MainActor
private final class StubProcessingController: MeetingProcessingControlling {
    func process(
        session: MeetingSession,
        sessionDirectory: URL,
        progress: @escaping @MainActor (MeetingProcessingStage) -> Void
    ) async throws -> MeetingProcessingResult {
        MeetingProcessingResult(
            speakers: [],
            segments: [],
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

/// Blocks `process(...)` until `openGate()` is called, then throws.
@MainActor
private final class GatedFailingProcessingController: MeetingProcessingControlling {
    private let error: Error
    private(set) var didStart = false
    private var continuation: CheckedContinuation<Void, Never>?

    init(error: Error) {
        self.error = error
    }

    func openGate() {
        self.continuation?.resume()
        self.continuation = nil
    }

    func process(
        session: MeetingSession,
        sessionDirectory: URL,
        progress: @escaping @MainActor (MeetingProcessingStage) -> Void
    ) async throws -> MeetingProcessingResult {
        self.didStart = true
        await withCheckedContinuation { self.continuation = $0 }
        throw self.error
    }
}

@MainActor
/// Refuses recording input with a fixed backend error, like a registration that no longer matches the request.
private final class RecordingInputRefusingProcessingController: MeetingProcessingControlling {
    let error: Error
    init(error: Error) { self.error = error }
    func validateRecordingInput(configuration: MeetingCaptureConfiguration, backendID: MeetingBackendID) throws -> MeetingBackendDescriptor? {
        throw self.error
    }
    func process(session: MeetingSession, sessionDirectory: URL, progress: @escaping @MainActor (MeetingProcessingStage) -> Void) async throws -> MeetingProcessingResult {
        throw MeetingProcessingError.noRecoverableAudio
    }
}

private final class RestartCheckingProcessingController: MeetingProcessingControlling {
    var sawCleanWorkingState = false
    func process(session: MeetingSession, sessionDirectory: URL,
                 progress: @escaping @MainActor (MeetingProcessingStage) -> Void) async throws -> MeetingProcessingResult {
        self.sawCleanWorkingState = [MeetingRetainedProcessingCheckpoint.fileName, MeetingRetainedProcessingCheckpoint.keyFileName, "checkpoint.json"]
            .allSatisfy { !FileManager.default.fileExists(atPath: sessionDirectory.appendingPathComponent($0).path) }
        return try await StubProcessingController().process(session: session, sessionDirectory: sessionDirectory, progress: progress)
    }
}

/// Uses the production encrypted checkpoint codec at the processing boundary. A stale language
/// pin throws before this fixture can report admission or write the new attempt's working state.
@MainActor
private final class LanguageCheckpointProcessingController: MeetingProcessingControlling {
    enum Outcome: CaseIterable { case succeed, fail, cancel }
    let outcome: Outcome
    private(set) var didReadCheckpoint = false
    private(set) var resumedLanguage: String?

    init(outcome: Outcome) { self.outcome = outcome }

    static func writeCheckpoint(session: MeetingSession, directory: URL, payload: Data) throws {
        let configuration = MeetingFinalProcessingConfiguration(asrModel: "parakeet-tdt-v2", languageCode: session.languageCode,
            speakerLabelsEnabled: session.speakerLabelsEnabled ?? true, speakerProcessingMode: session.effectiveSpeakerProcessingMode)
        let pin = MeetingRetainedProcessingCheckpoint.Pin(schema: 1, sessionID: session.id,
            backendID: .init(rawValue: "synthetic-language-retry"), backendVersion: "1", configuration: configuration,
            piiRedactionEnabled: session.piiRedactionEnabled == true, privacyFingerprint: nil)
        try MeetingRetainedProcessingCheckpoint(sessionDirectory: directory).write(
            .init(pin: pin, inputFingerprint: "synthetic-audio", ownerVoiceIdentity: nil, runtimeFingerprint: nil, payload: payload),
            session: session)
    }

    func process(session: MeetingSession, sessionDirectory: URL,
                 progress: @escaping @MainActor (MeetingProcessingStage) -> Void) async throws -> MeetingProcessingResult {
        let checkpoint = MeetingRetainedProcessingCheckpoint(sessionDirectory: sessionDirectory)
        self.resumedLanguage = try checkpoint.read(session: session)?.pin.configuration.languageCode
        self.didReadCheckpoint = true
        try Self.writeCheckpoint(session: session, directory: sessionDirectory, payload: Data("New inference progress".utf8))
        switch self.outcome {
        case .fail: throw ProcessingFailure()
        case .cancel: throw CancellationError()
        case .succeed:
            var result = try await StubProcessingController().process(session: session, sessionDirectory: sessionDirectory, progress: progress)
            result.speakers = session.speakers
            result.segments = session.transcriptSegments
            result.segments[0].text = "Synthetic Dutch replacement"
            result.isComplete = false
            return result
        }
    }
}

@MainActor
private final class DiagnosticFailingProcessingController: MeetingProcessingControlling {
    private let error: Error
    private var lastProgress: (@MainActor (MeetingProcessingStage) -> Void)?

    init(error: Error) {
        self.error = error
    }

    func emitLateProgress(_ stage: MeetingProcessingStage) {
        self.lastProgress?(stage)
    }

    func process(
        session: MeetingSession,
        sessionDirectory: URL,
        progress: @escaping @MainActor (MeetingProcessingStage) -> Void
    ) async throws -> MeetingProcessingResult {
        self.lastProgress = progress
        progress(.identifyingSpeakers)
        progress(.transcribing)
        throw self.error
    }
}

private struct ProcessingFailure: Error {}

@MainActor
private final class ThrowingProcessingController: MeetingProcessingControlling {
    func process(
        session: MeetingSession,
        sessionDirectory: URL,
        progress: @escaping @MainActor (MeetingProcessingStage) -> Void
    ) async throws -> MeetingProcessingResult {
        throw ProcessingFailure()
    }
}

@MainActor
private final class SkippedChunkProcessingController: MeetingProcessingControlling {
    private let skippedChunkIDs: [MeetingAudioChunkID]

    init(skippedChunkIDs: [MeetingAudioChunkID]) {
        self.skippedChunkIDs = skippedChunkIDs
    }

    func process(
        session: MeetingSession,
        sessionDirectory: URL,
        progress: @escaping @MainActor (MeetingProcessingStage) -> Void
    ) async throws -> MeetingProcessingResult {
        MeetingProcessingResult(
            speakers: [],
            segments: [],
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
            ),
            skippedChunkIDs: self.skippedChunkIDs
        )
    }
}

/// Blocks `process(...)` until `openGate()` is called, so tests can inspect mid-flight state.
@MainActor
private final class GatedProcessingController: MeetingProcessingControlling {
    private(set) var didStart = false
    private(set) var receivedLanguageCode: String?
    var completedSegments: [MeetingTranscriptSegment] = []
    var stageBeforeGate: MeetingProcessingStage?
    private var isOpen = false
    private var continuation: CheckedContinuation<Void, Never>?
    private let cancellation = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

    /// Observe actual owner cancellation, rather than guessing when a nested shutdown task ran.
    func waitForCancellation() async throws {
        let stream = self.cancellation.stream
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for await _ in stream { return }
                throw CancellationError()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                throw GateTimeoutError()
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    func openGate() {
        self.isOpen = true
        self.continuation?.resume()
        self.continuation = nil
    }

    func process(
        session: MeetingSession,
        sessionDirectory: URL,
        progress: @escaping @MainActor (MeetingProcessingStage) -> Void
    ) async throws -> MeetingProcessingResult {
        self.didStart = true
        self.receivedLanguageCode = session.languageCode
        if let stageBeforeGate { progress(stageBeforeGate) }
        // Mirrors the real pipeline's convention of reusing the still-open attempt's id.
        let attemptID = session.processingAttempts.last(where: { $0.completedAt == nil })?.id ?? UUID()
        if !self.isOpen {
            let cancellation = self.cancellation.continuation
            await withTaskCancellationHandler {
                await withCheckedContinuation { self.continuation = $0 }
            } onCancel: {
                cancellation.yield(())
            }
        }
        return MeetingProcessingResult(
            speakers: [],
            segments: self.completedSegments,
            attempt: MeetingProcessingAttempt(
                id: attemptID,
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
private final class StubArbiter: MeetingAudioActivityArbitrating {
    private(set) var acquireCount = 0
    private(set) var releaseCount = 0
    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease {
        self.acquireCount += 1
        return MeetingAudioActivityLease(id: UUID())
    }

    func release(_ lease: MeetingAudioActivityLease) async {
        self.releaseCount += 1
    }
}

/// Records acquire/release calls without touching a real ASRService.
@MainActor
private final class FakeASRActivityLeasing: ASRActivityLeasing {
    private(set) var acquireCount = 0
    private(set) var releaseCount = 0
    private(set) var prepareCount = 0
    private(set) var handbackCount = 0
    private var activeLease: ASRActivityLease?

    func acquireExclusiveActivity(_ activity: ASRExclusiveActivity) throws -> ASRActivityLease {
        self.acquireCount += 1
        guard self.activeLease == nil else {
            throw ASRActivityError.activityInProgress(activity)
        }
        let lease = ASRActivityLease(id: UUID(), activity: activity)
        self.activeLease = lease
        return lease
    }

    func releaseExclusiveActivity(_ lease: ASRActivityLease) {
        guard self.activeLease == lease else { return }
        self.releaseCount += 1
        self.activeLease = nil
    }

    func prepareMeetingAudioHandoff(_ lease: ASRActivityLease) async throws {
        self.prepareCount += 1
    }

    func completeMeetingAudioHandback(_ lease: ASRActivityLease) async {
        self.handbackCount += 1
        self.releaseExclusiveActivity(lease)
    }
}

@MainActor
private final class SuspendedHandoffASRActivityLeasing: ASRActivityLeasing {
    private(set) var prepareStarted = false
    private(set) var handbackCount = 0
    private var activeLease: ASRActivityLease?
    private var prepareContinuation: CheckedContinuation<Void, Never>?
    private var prepareInvocationCount = 0

    func acquireExclusiveActivity(_ activity: ASRExclusiveActivity) throws -> ASRActivityLease {
        guard self.activeLease == nil else { throw ASRActivityError.activityInProgress(activity) }
        let lease = ASRActivityLease(id: UUID(), activity: activity)
        self.activeLease = lease
        return lease
    }

    func releaseExclusiveActivity(_ lease: ASRActivityLease) {
        guard self.activeLease == lease else { return }
        self.activeLease = nil
    }

    func prepareMeetingAudioHandoff(_ lease: ASRActivityLease) async throws {
        self.prepareInvocationCount += 1
        self.prepareStarted = true
        if self.prepareInvocationCount == 1 {
            await withCheckedContinuation { self.prepareContinuation = $0 }
        }
    }

    func resumePrepare() {
        let continuation = self.prepareContinuation
        self.prepareContinuation = nil
        continuation?.resume()
    }

    func completeMeetingAudioHandback(_ lease: ASRActivityLease) async {
        self.handbackCount += 1
        self.releaseExclusiveActivity(lease)
    }
}

@MainActor
private final class SuspendedHandbackASRActivityLeasing: ASRActivityLeasing {
    private(set) var handbackStarted = false
    private(set) var handbackCount = 0
    private var activeLease: ASRActivityLease?
    private var handbackContinuation: CheckedContinuation<Void, Never>?
    private var shouldHoldHandback: Bool

    init(holdFirstHandback: Bool = true) {
        self.shouldHoldHandback = holdFirstHandback
    }

    func holdNextHandback() { self.shouldHoldHandback = true }

    func acquireExclusiveActivity(_ activity: ASRExclusiveActivity) throws -> ASRActivityLease {
        guard self.activeLease == nil else { throw ASRActivityError.activityInProgress(activity) }
        let lease = ASRActivityLease(id: UUID(), activity: activity)
        self.activeLease = lease
        return lease
    }

    func releaseExclusiveActivity(_ lease: ASRActivityLease) {
        guard self.activeLease == lease else { return }
        self.activeLease = nil
    }

    func prepareMeetingAudioHandoff(_ lease: ASRActivityLease) async throws {}

    func completeMeetingAudioHandback(_ lease: ASRActivityLease) async {
        self.handbackCount += 1
        self.handbackStarted = true
        if self.shouldHoldHandback {
            await withCheckedContinuation { self.handbackContinuation = $0 }
        }
        self.releaseExclusiveActivity(lease)
    }

    func resumeHandback() {
        self.shouldHoldHandback = false
        let continuation = self.handbackContinuation
        self.handbackContinuation = nil
        continuation?.resume()
    }
}

/// Throws on the first `acquireMeetingCapture()` call, then succeeds on every subsequent call.
@MainActor
private final class ThrowOnceArbiter: MeetingAudioActivityArbitrating {
    private var hasThrown = false
    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease {
        guard self.hasThrown else {
            self.hasThrown = true
            throw MeetingCoordinatorError.dictationActive
        }
        return MeetingAudioActivityLease(id: UUID())
    }

    func release(_ lease: MeetingAudioActivityLease) async {}
}

/// Wraps a real `MeetingSessionStore`, suspending `delete(id:)` until `openGate()` is called —
/// used to hold `deleteSession` mid-flight so a racing retry can be observed.
private actor GatedDeleteStore: MeetingSessionStoring {
    private let inner: MeetingSessionStore
    private let recorder: EventRecorder
    private var isOpen = false
    private var continuation: CheckedContinuation<Void, Never>?

    init(inner: MeetingSessionStore, recorder: EventRecorder) {
        self.inner = inner
        self.recorder = recorder
    }

    func openGate() {
        self.isOpen = true
        self.continuation?.resume()
        self.continuation = nil
    }

    func create(_ session: MeetingSession) async throws {
        try await self.inner.create(session)
    }

    func save(_ session: MeetingSession) async throws {
        try await self.inner.save(session)
    }

    func load(id: MeetingSessionID) async throws -> MeetingSession? {
        try await self.inner.load(id: id)
    }

    func loadAll() async throws -> [MeetingSession] {
        try await self.inner.loadAll()
    }

    func loadRecoverable() async throws -> [MeetingSession] {
        try await self.inner.loadRecoverable()
    }

    func sessionDirectory(for id: MeetingSessionID) async throws -> URL {
        try await self.inner.sessionDirectory(for: id)
    }

    func existingSessionDirectory(for id: MeetingSessionID) async throws -> URL? {
        try await self.inner.existingSessionDirectory(for: id)
    }

    func delete(id: MeetingSessionID) async throws {
        await self.recorder.record("store.delete.start")
        if !self.isOpen {
            await withCheckedContinuation { self.continuation = $0 }
        }
        try await self.inner.delete(id: id)
    }

    func deleteAudioFiles(for id: MeetingSessionID) async throws {
        try await self.inner.deleteAudioFiles(for: id)
    }
}

/// Wraps a real `MeetingSessionStore`, suspending `loadRecoverable()` until `openGate()` is
/// called — used to prove `startRecording` waits for the launch restore barrier.
private actor GatedRecoverableStore: MeetingSessionStoring {
    private let inner: MeetingSessionStore
    private let recorder: EventRecorder
    private var isOpen = false
    private var continuation: CheckedContinuation<Void, Never>?

    init(inner: MeetingSessionStore, recorder: EventRecorder) {
        self.inner = inner
        self.recorder = recorder
    }

    func openGate() {
        self.isOpen = true
        self.continuation?.resume()
        self.continuation = nil
    }

    func create(_ session: MeetingSession) async throws {
        try await self.inner.create(session)
    }

    func save(_ session: MeetingSession) async throws {
        try await self.inner.save(session)
    }

    func load(id: MeetingSessionID) async throws -> MeetingSession? {
        try await self.inner.load(id: id)
    }

    func loadAll() async throws -> [MeetingSession] {
        try await self.inner.loadAll()
    }

    func sessionDirectory(for id: MeetingSessionID) async throws -> URL {
        try await self.inner.sessionDirectory(for: id)
    }

    func existingSessionDirectory(for id: MeetingSessionID) async throws -> URL? {
        try await self.inner.existingSessionDirectory(for: id)
    }

    func delete(id: MeetingSessionID) async throws {
        try await self.inner.delete(id: id)
    }

    func deleteAudioFiles(for id: MeetingSessionID) async throws {
        try await self.inner.deleteAudioFiles(for: id)
    }

    func loadRecoverable() async throws -> [MeetingSession] {
        await self.recorder.record("restore.loadRecoverable.start")
        if !self.isOpen {
            await withCheckedContinuation { self.continuation = $0 }
        }
        return try await self.inner.loadRecoverable()
    }
}

/// Holds each real retention `loadAll` until the test releases that exact invocation.
/// Other storage operations remain real, so capture and audio handback can finish while held.
/// `readsBeforeHolding` returns the snapshot taken when the call entered, as a slow decode would.
private actor GatedLoadAllStore: MeetingSessionStoring {
    private let inner: any MeetingSessionStoring
    private let entered: @Sendable (Int) -> Void
    private let readsBeforeHolding: Bool
    private var nextIndex = 0
    private var openIndices = Set<Int>()
    private var allOpen = false
    private var continuations: [Int: CheckedContinuation<Void, Never>] = [:]

    init(inner: any MeetingSessionStoring, readsBeforeHolding: Bool = false, entered: @escaping @Sendable (Int) -> Void) {
        self.inner = inner; self.readsBeforeHolding = readsBeforeHolding; self.entered = entered
    }

    func openGate(_ index: Int) {
        self.openIndices.insert(index)
        self.continuations.removeValue(forKey: index)?.resume()
    }

    func openAllGates() {
        self.allOpen = true
        let pending = Array(self.continuations.values)
        self.continuations.removeAll()
        for continuation in pending { continuation.resume() }
    }

    func loadAll() async throws -> [MeetingSession] { try await readCatalog(maintenance: false) }
    func loadHistoryForMaintenance() async throws -> [MeetingSession] { try await readCatalog(maintenance: true) }
    private func readCatalog(maintenance: Bool) async throws -> [MeetingSession] {
        self.nextIndex += 1
        let index = self.nextIndex
        let snapshot: [MeetingSession]?
        if self.readsBeforeHolding {
            if maintenance { snapshot = try await self.inner.loadHistoryForMaintenance() }
            else { snapshot = try await self.inner.loadAll() }
        } else { snapshot = nil }
        if !self.allOpen, !self.openIndices.contains(index) {
            await withCheckedContinuation { continuation in
                self.continuations[index] = continuation
                self.entered(index)
            }
        }
        if let snapshot { return snapshot }
        if maintenance { return try await self.inner.loadHistoryForMaintenance() }
        return try await self.inner.loadAll()
    }

    func loadExistingSource(id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership) async throws -> (session: MeetingSession, directory: URL)? {
        try await inner.loadExistingSource(id: id, expectedOwnership: expectedOwnership)
    }
    func deleteAudioFiles(for id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership) async throws {
        try await inner.deleteAudioFiles(for: id, expectedOwnership: expectedOwnership)
    }
    func create(_ session: MeetingSession) async throws { try await self.inner.create(session) }
    func save(_ session: MeetingSession) async throws { try await self.inner.save(session) }
    func load(id: MeetingSessionID) async throws -> MeetingSession? { try await self.inner.load(id: id) }
    func loadRecoverable() async throws -> [MeetingSession] { try await self.inner.loadRecoverable() }
    func sessionDirectory(for id: MeetingSessionID) async throws -> URL { try await self.inner.sessionDirectory(for: id) }
    func existingSessionDirectory(for id: MeetingSessionID) async throws -> URL? { try await self.inner.existingSessionDirectory(for: id) }
    func delete(id: MeetingSessionID) async throws { try await self.inner.delete(id: id) }
    func deleteAudioFiles(for id: MeetingSessionID) async throws { try await self.inner.deleteAudioFiles(for: id) }
}

/// Holds one meaningful health write while capture continues, using the real disk store.
private actor GatedHealthPersistenceStore: MeetingSessionStoring {
    private let inner: MeetingSessionStore
    private var armed = false
    private let entered = PermissionPreflightGate(), released = PermissionPreflightGate()
    private(set) var snapshots: [MeetingSession] = []
    init(inner: MeetingSessionStore) { self.inner = inner }
    func arm() { armed = true }
    func release() async { await released.open() }
    func waitUntilHeld() async throws { try await waitUntil { await self.entered.hasOpened() } }
    func waitForSnapshotCount(_ count: Int) async throws { try await waitUntil { await self.snapshots.count >= count } }
    private func waitUntil(_ condition: () async -> Bool) async throws {
        for _ in 0..<5_000 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        throw NSError(domain: "HealthPersistenceGateTimeout", code: 1)
    }
    func create(_ session: MeetingSession) async throws { try await inner.create(session) }
    func save(_ session: MeetingSession) async throws {
        if armed { armed = false; await entered.open(); await released.wait() }
        try await inner.save(session)
        snapshots.append(session)
    }
    func load(id: MeetingSessionID) async throws -> MeetingSession? { try await inner.load(id: id) }
    func loadAll() async throws -> [MeetingSession] { try await inner.loadAll() }
    func loadRecoverable() async throws -> [MeetingSession] { try await inner.loadRecoverable() }
    func sessionDirectory(for id: MeetingSessionID) async throws -> URL { try await inner.sessionDirectory(for: id) }
    func existingSessionDirectory(for id: MeetingSessionID) async throws -> URL? { try await inner.existingSessionDirectory(for: id) }
    func delete(id: MeetingSessionID) async throws { try await inner.delete(id: id) }
    func deleteAudioFiles(for id: MeetingSessionID) async throws { try await inner.deleteAudioFiles(for: id) }
}

/// Holds one queued pre-loss save, then holds a loss snapshot only AFTER the real
/// filesystem store has written it. This exposes the post-flush stale-save window.
private actor GatedCheckpointFlushStore: MeetingSessionStoring {
    private let inner: MeetingSessionStore
    private let checkpointEntered = PermissionPreflightGate(), checkpointReleased = PermissionPreflightGate()
    private var armed = false, queuedHeld = false, lossHeld = false
    private let queuedEntered = PermissionPreflightGate(), queuedReleased = PermissionPreflightGate()
    private let lossDurable = PermissionPreflightGate(), lossReleased = PermissionPreflightGate()
    private(set) var savedSnapshots: [MeetingSession] = []
    init(inner: MeetingSessionStore) { self.inner = inner }
    func arm() { armed = true }
    func releaseQueuedSave() async { await queuedReleased.open() }
    func releaseDurableLoss() async { await lossReleased.open() }
    func releaseCheckpointSave() async { await checkpointReleased.open() }
    func waitForCheckpointSave() async throws { try await waitUntilOpen(checkpointEntered) }
    func releaseAll() async {
        armed = false
        await queuedReleased.open()
        await lossReleased.open()
        await checkpointReleased.open()
    }
    func waitForQueuedSave() async throws { try await waitUntilOpen(queuedEntered) }
    func waitForDurableLoss() async throws { try await waitUntilOpen(lossDurable) }
    private func waitUntilOpen(_ gate: PermissionPreflightGate) async throws {
        for _ in 0..<5_000 {
            if await gate.hasOpened() { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        throw NSError(domain: "CheckpointFlushGateTimeout", code: 1)
    }
    func create(_ session: MeetingSession) async throws { try await inner.create(session) }
    func save(_ session: MeetingSession) async throws {
        if armed, !queuedHeld, session.events.contains(where: { $0.kind == .voiceProcessingDeclined }) {
            queuedHeld = true
            await queuedEntered.open(); await queuedReleased.wait()
        }
        let holdLoss = armed && !lossHeld && session.transcriptIsComplete == false
            && session.events.contains(where: { $0.kind == .writerBackpressure })
        if holdLoss { lossHeld = true }
        else if armed, lossHeld, session.transcriptSegments.count == 2 {
            await checkpointEntered.open()
            await checkpointReleased.wait()
        }
        try await inner.save(session)
        savedSnapshots.append(session)
        if holdLoss { await lossDurable.open(); await lossReleased.wait() }
    }
    func load(id: MeetingSessionID) async throws -> MeetingSession? { try await inner.load(id: id) }
    func loadAll() async throws -> [MeetingSession] { try await inner.loadAll() }
    func loadRecoverable() async throws -> [MeetingSession] { try await inner.loadRecoverable() }
    func sessionDirectory(for id: MeetingSessionID) async throws -> URL { try await inner.sessionDirectory(for: id) }
    func existingSessionDirectory(for id: MeetingSessionID) async throws -> URL? { try await inner.existingSessionDirectory(for: id) }
    func delete(id: MeetingSessionID) async throws { try await inner.delete(id: id) }
    func deleteAudioFiles(for id: MeetingSessionID) async throws { try await inner.deleteAudioFiles(for: id) }
}

/// Wraps a real `MeetingSessionStore`; `save(_:)` records a "store.save.start" event, then either
/// throws a queued failure or (until `openGate()`) suspends — used to test performCorrection's
/// commit-only-on-save discipline and the single-in-flight-correction gate.
actor GatedThrowingSaveStore: MeetingSessionStoring {
    private let inner: MeetingSessionStore
    private let recorder: EventRecorder
    private var isOpen = true
    private var continuation: CheckedContinuation<Void, Never>?
    private var throwOnNextSaveCount = 0
    private(set) var savedEventCounts: [Int] = []

    init(inner: MeetingSessionStore, recorder: EventRecorder) {
        self.inner = inner
        self.recorder = recorder
    }

    func throwOnNextSave(_ count: Int = 1) {
        self.throwOnNextSaveCount = count
    }

    func closeGate() {
        self.isOpen = false
    }

    func openGate() {
        self.isOpen = true
        self.continuation?.resume()
        self.continuation = nil
    }

    func create(_ session: MeetingSession) async throws {
        try await self.inner.create(session)
    }

    func save(_ session: MeetingSession) async throws {
        await self.recorder.record("store.save.start")
        if self.throwOnNextSaveCount > 0 {
            self.throwOnNextSaveCount -= 1
            throw CocoaError(.fileWriteUnknown)
        }
        if !self.isOpen {
            await withCheckedContinuation { self.continuation = $0 }
        }
        try await self.inner.save(session)
        self.savedEventCounts.append(session.events.count)
    }

    func load(id: MeetingSessionID) async throws -> MeetingSession? {
        try await self.inner.load(id: id)
    }

    func loadAll() async throws -> [MeetingSession] {
        try await self.inner.loadAll()
    }

    func loadRecoverable() async throws -> [MeetingSession] {
        try await self.inner.loadRecoverable()
    }

    func sessionDirectory(for id: MeetingSessionID) async throws -> URL {
        try await self.inner.sessionDirectory(for: id)
    }

    func existingSessionDirectory(for id: MeetingSessionID) async throws -> URL? {
        try await self.inner.existingSessionDirectory(for: id)
    }

    func delete(id: MeetingSessionID) async throws {
        try await self.inner.delete(id: id)
    }

    func deleteAudioFiles(for id: MeetingSessionID) async throws {
        try await self.inner.deleteAudioFiles(for: id)
    }
}

// MARK: - MeetingProcessingSerializationGate (REL-010)

private struct GateTimeoutError: Error {}

final class MeetingProcessingSerializationGateTests: XCTestCase {
    /// Races `gate.acquire()` against a timeout so a regression that re-introduces a deadlock
    /// fails the test instead of hanging the whole suite.
    private func acquireOrTimeout(
        _ gate: MeetingProcessingSerializationGate,
        timeoutNanoseconds: UInt64 = 500_000_000
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await gate.acquire() }
            group.addTask {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
                throw GateTimeoutError()
            }
            try await group.next()
            group.cancelAll()
        }
    }

    func testSecondAcquireWaitsUntilFirstRelease() async throws {
        let gate = MeetingProcessingSerializationGate()
        try await gate.acquire()

        let recorder = EventRecorder()
        let waiter = Task {
            try await gate.acquire()
            await recorder.record("acquired")
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        let eventsBeforeRelease = await recorder.events
        XCTAssertTrue(eventsBeforeRelease.isEmpty, "second acquire must not resume before release")

        await gate.release()
        try await waiter.value
        let eventsAfterRelease = await recorder.events
        XCTAssertEqual(eventsAfterRelease, ["acquired"])
    }

    func testThreeWaitersResumeInFIFOOrder() async throws {
        let gate = MeetingProcessingSerializationGate()
        try await gate.acquire()

        let recorder = EventRecorder()
        let waiter1 = Task { try await gate.acquire(); await recorder.record("1") }
        try await Task.sleep(nanoseconds: 20_000_000)
        let waiter2 = Task { try await gate.acquire(); await recorder.record("2") }
        try await Task.sleep(nanoseconds: 20_000_000)
        let waiter3 = Task { try await gate.acquire(); await recorder.record("3") }
        try await Task.sleep(nanoseconds: 20_000_000)

        await gate.release()
        try await waiter1.value
        await gate.release()
        try await waiter2.value
        await gate.release()
        try await waiter3.value

        let events = await recorder.events
        XCTAssertEqual(events, ["1", "2", "3"])
    }

    func testCancelledWaiterThrowsAndDoesNotStrandTheLeaseForLaterWaiters() async throws {
        let gate = MeetingProcessingSerializationGate()
        try await gate.acquire()

        let cancelledWaiter = Task { try await gate.acquire() }
        try await Task.sleep(nanoseconds: 20_000_000)
        cancelledWaiter.cancel()

        do {
            try await cancelledWaiter.value
            XCTFail("Expected the cancelled waiter to throw")
        } catch is CancellationError {
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        let laterWaiter = Task { try await gate.acquire() }
        try await Task.sleep(nanoseconds: 20_000_000)
        await gate.release() // still holding the original lease; must go to laterWaiter, not the cancelled one
        try await laterWaiter.value // no deadlock: the cancelled waiter didn't strand the lease
    }

    func testReleaseWithNoWaitersResetsForFreshAcquire() async throws {
        let gate = MeetingProcessingSerializationGate()
        try await gate.acquire()
        await gate.release()

        try await self.acquireOrTimeout(gate)
    }

    func testPreCancelledAcquireThrowsImmediatelyAndLeavesGateFreeForNextAcquire() async throws {
        let gate = MeetingProcessingSerializationGate()
        let task = Task<Void, Error> { try await gate.acquire() }
        task.cancel()

        do {
            try await task.value
            XCTFail("Expected a pre-cancelled acquire to throw")
        } catch is CancellationError {
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        // The cancelled acquire never took the lease: a fresh acquire must proceed unblocked.
        try await self.acquireOrTimeout(gate)
        await gate.release()
    }

    /// Races a waiter's cancellation against the moment `release()` hands it the lease — the
    /// exact window a stale tombstone could otherwise strand. Kept behavioral (no introspection
    /// of the gate's private tombstone set): a fresh acquire/release cycle afterward must still
    /// make progress within the timeout.
    func testCancelRacingHandoffLeavesGateUsableAfterward() async throws {
        let gate = MeetingProcessingSerializationGate()
        try await gate.acquire()

        let waiter = Task { try? await gate.acquire() }
        try await Task.sleep(nanoseconds: 20_000_000)

        await gate.release()
        waiter.cancel()
        _ = await waiter.value
        await gate.release() // frees the lease regardless of which side of the race the waiter landed on

        try await self.acquireOrTimeout(gate)
        await gate.release()
    }
}

@MainActor
private final class MemoryCheckpointProcessingController: MeetingProcessingControlling {
    private(set) var validatedBackendIDs: [MeetingBackendID] = []
    private(set) var preparedSession: MeetingSession?
    func validateMemoryAudioInput(configuration: MeetingCaptureConfiguration, backendID: MeetingBackendID) throws -> MeetingBackendDescriptor {
        // This explicit synthetic processor implements the memory checkpoint path under test.
        self.validatedBackendIDs.append(backendID)
        guard let descriptor = MeetingTranscriptionBackendRegistry.makeDefault().descriptor(for: backendID) else {
            throw MeetingBackendError.unknownBackend(backendID)
        }
        return descriptor
    }
    private var operation: (@MainActor (MeetingPCMTranscriptBatch) async throws -> Void)?
    private(set) var cancelCount = 0
    var processError: Error?
    private(set) var processCount = 0
    func prepareMemoryAudio(session: MeetingSession, sessionDirectory: URL, checkpoint: @escaping @MainActor (MeetingPCMTranscriptBatch) async throws -> Void) async throws { preparedSession = session; operation = checkpoint }
    func checkpoint(_ batch: MeetingPCMTranscriptBatch) async throws { try await operation?(batch) }
    var onCancel: (@MainActor () async -> Void)?
    func cancelMemoryAudio(sessionID: MeetingSessionID) async {
        cancelCount += 1
        await onCancel?()
        operation = nil
    }
    func process(session: MeetingSession, sessionDirectory: URL, progress: @escaping @MainActor (MeetingProcessingStage) -> Void) async throws -> MeetingProcessingResult {
        processCount += 1
        if let processError { throw processError }
        let attempt = MeetingProcessingAttempt(id: UUID(), startedAt: session.startedAt, completedAt: Date(), stage: .completed,
            pipelineVersion: 13, asrProvider: "synthetic", asrModel: "synthetic", languageCode: session.languageCode,
            diarizationModel: nil, lastCompletedTrackID: nil, errorCode: nil)
        return MeetingProcessingResult(speakers: session.speakers, segments: session.transcriptSegments, attempt: attempt)
    }
}

/// Synchronizes the injected synchronous copy without sharing mutable test state unsafely.
nonisolated private final class MeetingAudioExportTestGate: @unchecked Sendable {
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var copies = 0
    var copyCount: Int { lock.withLock { copies } }
    func recordCopy() { lock.withLock { copies += 1 } }
}
