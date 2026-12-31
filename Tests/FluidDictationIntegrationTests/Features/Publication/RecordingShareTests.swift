@preconcurrency import AVFoundation
import SwiftUI
#if os(macOS)
import AppKit
@testable import FluidVoice_Debug
#else
import UIKit
@testable import PichiVoiceMobile
#endif
import XCTest

/// The production panel's action owner, wire encoder and receipt checks.
@MainActor final class RecordingShareTests: XCTestCase {
    private typealias Content = RecordingShare.Content
    private let all = Content(transcript: true, audio: true, video: true)

    func testSelectionRequiresEachMaterialAndNeverAddsTracks() {
        XCTAssertFalse(Content().allowed(by: all))
        XCTAssertFalse(Content(video: true).allowed(by: all))
        XCTAssertFalse(all.allowed(by: Content(audio: true, video: true)))
        XCTAssertFalse(Content(audio: true).allowed(by: Content(transcript: true)))
        XCTAssertTrue(Content(transcript: true).allowed(by: all))
        XCTAssertTrue(Content(audio: true).allowed(by: all))
        XCTAssertTrue(all.allowed(by: all))
    }

    func testPrivateSaveRetryAndSeparateAudioGrantDoNotRepublishVideo() async throws {
        let fixture = Fixture()
        let flow = fixture.flow()
        XCTAssertTrue(fixture.calls.isEmpty)
        flow.open()
        await flow.join()
        XCTAssertEqual(flow.step, .choose)
        XCTAssertFalse(flow.canPrepare)
        flow.selection = all
        flow.prepare()
        await flow.join()
        XCTAssertEqual(flow.step, .preview)
        let preview = try XCTUnwrap(flow.preview)
        let directory = try XCTUnwrap(preview.export.files?.directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertTrue(preview.text?.contains("Synthetic redacted") == true)
        XCTAssertEqual(fixture.calls, ["history"])
        fixture.loseSave = true
        flow.save()
        flow.save()
        await flow.join()
        XCTAssertEqual(flow.problem, .uncertain)
        XCTAssertNil(flow.saved)
        XCTAssertEqual(fixture.bodies.count, 1)
        let data = try XCTUnwrap(fixture.bodies.first)
        XCTAssertEqual(data.count, preview.totalBytes)
        XCTAssertEqual(preview.mediaBytes, Fixture.media.count)
        let multipart = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(multipart.contains("filename=\"video.mp4\""))
        XCTAssertTrue(multipart.contains("Synthetic redacted"))
        XCTAssertTrue(multipart.contains("\"audio\":true"))
        XCTAssertTrue(multipart.contains("\"video\":true"))
        XCTAssertTrue(multipart.contains("\"transcript\":true"))
        XCTAssertFalse(multipart.contains("recipientId"))
        XCTAssertFalse(multipart.contains("expiresAt"))
        XCTAssertFalse(multipart.contains(directory.path))
        XCTAssertNotEqual(preview.id, fixture.scope.sessionID)
        flow.retry()
        await flow.join()
        XCTAssertEqual(fixture.bodies, [data, data])
        XCTAssertEqual(flow.step, .saved)
        XCTAssertEqual(flow.saved?.id, fixture.recording)
        XCTAssertEqual(flow.ownerURL?.path, "/saved/recordings/" + fixture.recording)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertTrue(flow.links.isEmpty)
        XCTAssertTrue(fixture.grants.isEmpty)

        flow.manage()
        await flow.join()
        XCTAssertEqual(flow.members.map(\.id), [42])
        XCTAssertFalse(flow.canGrant)
        flow.recipient = 41
        flow.selection = Content(audio: true)
        XCTAssertFalse(flow.canGrant)
        flow.recipient = 42
        flow.days = 31
        XCTAssertFalse(flow.canGrant)
        flow.days = 7
        XCTAssertTrue(flow.canGrant)
        flow.reviewGrant()
        let grant = try XCTUnwrap(flow.grant)
        XCTAssertNotEqual(grant.id, preview.id)
        fixture.loseGrant = true
        flow.share()
        await flow.join()
        XCTAssertNil(flow.readyID)
        flow.retry()
        await flow.join()
        XCTAssertEqual(fixture.grants, [grant.id, grant.id])
        XCTAssertEqual(fixture.bodies.count, 2)
        XCTAssertEqual(flow.readyID, fixture.grant)
        let link = try XCTUnwrap(flow.links.first)
        XCTAssertEqual(link.content, Content(audio: true))
        var copy: URL?
        flow.copy(link) { copy = $0 }
        await flow.join()
        XCTAssertEqual(copy?.absoluteString, "https://workspace.example/shared/recordings/" + fixture.grant)
        fixture.invalidPath = true
        flow.copy(link) { _ in XCTFail("untrusted path reached clipboard") }
        await flow.join()
        XCTAssertNil(flow.copiedID)
        XCTAssertEqual(flow.problem, .invalid)
        fixture.invalidPath = false
        flow.revoke(link)
        await flow.join()
        XCTAssertEqual(flow.step, .revoked)
        XCTAssertTrue(flow.links.isEmpty)
        XCTAssertEqual(flow.saved?.id, fixture.recording)
        XCTAssertEqual(fixture.calls.last, "revoke")
        flow.back()
        flow.deleteSaved()
        await flow.join()
        XCTAssertEqual(flow.step, .deleted)
        XCTAssertNil(flow.saved)
        XCTAssertEqual(fixture.calls.last, "delete")
    }

    func testOwnerTextGrantAndCopyRequireCurrentSourceAndActiveAccess() async throws {
        let fixture = Fixture()
        fixture.alreadySaved = true
        let flow = fixture.flow()
        flow.open()
        await flow.join()
        flow.manage()
        await flow.join()
        flow.recipient = 42
        flow.selection = Content(transcript: true)
        flow.reviewGrant()
        flow.share()
        await flow.join()
        let link = try XCTUnwrap(flow.links.first)
        XCTAssertEqual(link.content, Content(transcript: true))
        XCTAssertTrue(fixture.bodies.isEmpty)
        fixture.recipientProjection = true
        flow.copy(link) { _ in XCTFail("Recipient projection accepted for the owner") }
        await flow.join()
        XCTAssertNil(flow.copiedID)
        fixture.recipientProjection = false
        fixture.expiry = Date().addingTimeInterval(-5)
        flow.copy(link) { _ in XCTFail("Expired link copied") }
        await flow.join()
        XCTAssertEqual(flow.problem, .invalid)
        XCTAssertNil(flow.copiedID)
    }

    func testTextAloneStaysInMemoryAndDeletionBlocksAnUpload() async throws {
        let fixture = Fixture()
        let flow = fixture.flow()
        flow.open()
        await flow.join()
        flow.selection = Content(transcript: true)
        flow.prepare()
        await flow.join()
        let preview = try XCTUnwrap(flow.preview)
        guard case .save(_, .text(let data)) = preview.request else { return XCTFail("unexpected file") }
        XCTAssertFalse(try XCTUnwrap(String(data: data, encoding: .utf8)).contains("filename="))
        XCTAssertNil(preview.export.files)
        fixture.deleted = true
        flow.save()
        await flow.join()
        XCTAssertEqual(flow.problem, .changed)
        XCTAssertTrue(fixture.bodies.isEmpty)
        await flow.close()
        XCTAssertNil(flow.preview)
    }

    func testCancellationWaitsForLateUploadAndCancelsOnlyItsOwnRequest() async throws {
        let fixture = Fixture()
        let flow = fixture.flow()
        flow.open()
        await flow.join()
        flow.selection = all
        flow.prepare()
        await flow.join()
        let preview = try XCTUnwrap(flow.preview)
        fixture.pause = true
        flow.save()
        await fixture.waitForRequest()
        flow.cancel()
        XCTAssertEqual(flow.activity, .cancelling)
        XCTAssertTrue(fixture.cancelled.isEmpty)
        fixture.resume()
        await flow.join()
        XCTAssertNil(flow.saved)
        XCTAssertEqual(fixture.cancelled, [preview.id])
        XCTAssertEqual(flow.step, .choose)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(preview.export.files?.directory.path)))
    }

    func testCommittedSaveWinsCancellationAndOnlyReadsHistoryToRecover() async throws {
        let fixture = Fixture()
        let flow = fixture.flow()
        flow.open()
        await flow.join()
        flow.selection = all
        flow.prepare()
        await flow.join()
        fixture.loseSave = true
        flow.save()
        await flow.join()
        fixture.conflict = "ALREADY_SAVED"
        fixture.alreadySaved = true
        fixture.mismatch = true
        flow.cancel()
        await flow.join()
        XCTAssertNil(flow.saved)
        XCTAssertEqual(flow.problem, .recovering)
        XCTAssertFalse(flow.canCancel)
        fixture.mismatch = false
        flow.retry()
        await flow.join()
        XCTAssertEqual(flow.step, .saved)
        XCTAssertTrue(flow.savedBeforeCancel)
        XCTAssertFalse(flow.hasAttempt)
        XCTAssertEqual(flow.saved?.id, fixture.recording)
        XCTAssertEqual(fixture.calls, ["history", "save", "conflict", "history", "history"])
        XCTAssertEqual(fixture.bodies.count, 1)
        XCTAssertNil(flow.preview)
    }

    func testUnrelatedConflictDoesNotClaimASave() async throws {
        let fixture = Fixture()
        let flow = fixture.flow()
        flow.open()
        await flow.join()
        flow.selection = all
        flow.prepare()
        await flow.join()
        fixture.loseSave = true
        flow.save()
        await flow.join()
        fixture.conflict = "SOURCE_ALREADY_SAVED"
        fixture.alreadySaved = true
        flow.cancel()
        await flow.join()
        XCTAssertEqual(flow.problem, .cancellation)
        XCTAssertNil(flow.saved)
        XCTAssertFalse(flow.savedBeforeCancel)
        XCTAssertEqual(fixture.calls, ["history", "save", "conflict"])
        await flow.close()
    }

    func testFirstQuotaRefusalKeepsSelectionUntilBackAndDoesNotRetryOrPublishText() async throws {
        let fixture = Fixture()
        fixture.saveConflict = "MEDIA_QUOTA_EXCEEDED"
        let flow = fixture.flow()
        flow.open()
        await flow.join()
        flow.selection = all
        flow.prepare()
        await flow.join()
        let preview = try XCTUnwrap(flow.preview)
        let path = try XCTUnwrap(preview.export.files?.directory.path)
        flow.save()
        await flow.join()
        XCTAssertEqual(flow.problem, .quota)
        XCTAssertEqual(flow.step, .preview)
        XCTAssertEqual(flow.preview?.id, preview.id)
        XCTAssertEqual(flow.selection, all)
        XCTAssertNil(flow.saved)
        XCTAssertFalse(flow.hasAttempt)
        XCTAssertTrue(flow.canSave)
        flow.retry()
        await flow.join()
        flow.back()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        XCTAssertEqual(flow.step, .choose)
        XCTAssertNil(flow.problem)
        flow.selection = .init(transcript: true)
        flow.prepare()
        await flow.join()
        XCTAssertNil(flow.preview?.export.mediaURL)
        XCTAssertEqual(fixture.calls, ["history", "save"])
        await flow.close()
    }

    func testQuotaOnRetryCannotResolveAnEarlierUploadAndIsNotACancelReceipt() async throws {
        let fixture = Fixture()
        fixture.loseSave = true
        let flow = fixture.flow()
        flow.open()
        await flow.join()
        flow.selection = all
        flow.prepare()
        await flow.join()
        let id = try XCTUnwrap(flow.preview?.id)
        flow.save()
        await flow.join()
        XCTAssertEqual(flow.problem, .uncertain)
        fixture.saveConflict = "MEDIA_QUOTA_EXCEEDED"
        flow.retry()
        await flow.join()
        XCTAssertEqual(flow.problem, .uncertain)
        XCTAssertTrue(flow.hasAttempt)
        XCTAssertFalse(flow.canSave)
        XCTAssertEqual(fixture.bodies.count, 2)
        XCTAssertEqual(fixture.bodies.first, fixture.bodies.last)
        fixture.conflict = fixture.saveConflict
        flow.cancel()
        await flow.join()
        XCTAssertEqual(flow.problem, .cancellation)
        fixture.conflict = nil
        flow.retry()
        await flow.join()
        XCTAssertEqual(fixture.cancelled, [id])
        XCTAssertNil(flow.saved)
        XCTAssertEqual(flow.step, .choose)
        await flow.close()
    }

    func testOtherSaveConflictsNeverOfferToStartOverAsAQuotaRefusal() async {
        let fixture = Fixture()
        fixture.saveConflict = "SOURCE_ALREADY_SAVED"
        let flow = fixture.flow()
        flow.open()
        await flow.join()
        flow.selection = all
        flow.prepare()
        await flow.join()
        flow.save()
        await flow.join()
        XCTAssertEqual(flow.problem, .invalid)
        XCTAssertTrue(flow.hasAttempt)
        XCTAssertFalse(flow.canSave)
        await flow.close()
    }

    #if os(macOS) || targetEnvironment(simulator)
    func testStorageRefusalPanelKeepsTheOwnersChoice() async throws {
        let fixture = Fixture()
        fixture.useMovie = true
        fixture.saveConflict = "MEDIA_QUOTA_EXCEEDED"
        let flow = fixture.flow()
        flow.open()
        await flow.join()
        flow.selection = all
        flow.prepare()
        await flow.join()
        XCTAssertTrue(flow.canSave)
        #if os(macOS)
        PichiHostedAccessibility.turnOn(for: self)
        let host = PichiMeetingUIHost(RecordingSharePanel(flow: flow), size: NSSize(width: 540, height: 660))
        defer { host.close() }
        await host.settle { AccessibilityTree.element("recordingShare.save", under: host.view) != nil }
        AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.element("recordingShare.save", under: host.view)))
        await host.settle { flow.problem == .quota }
        #else
        flow.save()
        #endif
        await flow.join()
        XCTAssertEqual(flow.problem, .quota)
        XCTAssertTrue(flow.canSave)
        XCTAssertFalse(flow.hasAttempt)
        // The Mac test scheme pins English before consulting preferences.
        let initial = getenv("PICHI_INTERFACE_LANGUAGE").map { String(cString: $0) }
        defer {
            if let initial { setenv("PICHI_INTERFACE_LANGUAGE", initial, 1) } else { unsetenv("PICHI_INTERFACE_LANGUAGE") }
        }
        for language in [PichiInterfaceLanguage.russian, .english] {
            setenv("PICHI_INTERFACE_LANGUAGE", language.rawValue, 1)
            XCTAssertEqual(AppLocalization.language, language)
            for dark in [false, true] {
                try await self.captureRefusal(flow, language: language, dark: dark)
            }
        }
        #if os(macOS)
        let back = try XCTUnwrap(AccessibilityTree.element("recordingShare.backToSelection", under: host.view))
        AccessibilityTree.press(back)
        await host.settle { flow.step == .choose }
        #else
        flow.back()
        #endif
        XCTAssertEqual(flow.step, .choose)
        XCTAssertNil(flow.preview)
        XCTAssertEqual(fixture.calls, ["history", "save"])
        await flow.close()
    }

    private func captureRefusal(_ flow: RecordingShareFlow, language: PichiInterfaceLanguage, dark: Bool) async throws {
        let content = RecordingSharePanel(flow: flow)
            .environment(\.locale, AppLocalization.locale)
            .background((dark ? AppTheme.dark : AppTheme.light).palette.contentBackground)
        let suffix = language.languageCode + (dark ? "-dark" : "-light")
        #if os(macOS)
        let host = PichiMeetingUIHost(content, size: NSSize(width: 510, height: 640), dark: dark)
        defer { host.close() }
        await host.settle { AccessibilityTree.element("recordingShare.error", under: host.view) != nil }
        XCTAssertNotNil(AccessibilityTree.element("recordingShare.error", under: host.view))
        let expected = AppLocalization.text("Not enough storage in your organization. Go back to change the selection or ask an administrator for more space.", language: language, bundle: .main)
        XCTAssertTrue(AccessibilityTree.texts(under: host.view).contains(expected))
        XCTAssertNotNil(AccessibilityTree.element("recordingShare.backToSelection", under: host.view))
        XCTAssertNil(AccessibilityTree.element("recordingShare.retry", under: host.view))
        let bitmap = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
        host.view.cacheDisplay(in: host.view.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let name = "quota-mac-" + suffix
        #else
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        window.rootViewController = UIHostingController(rootView: AdaptiveAppTheme(accent: SettingsStore.shared.accentColor) { content })
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(250))
        let frame = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true))
        }
        let data = try XCTUnwrap(frame.pngData())
        let name = (UIDevice.current.userInterfaceIdiom == .pad ? "quota-ipad-" : "quota-iphone-") + suffix
        #endif
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
    #endif

    func testOnlyASeparateModelDecisionCanPermitDownload() async throws {
        let fixture = Fixture()
        fixture.needsModel = true
        let flow = fixture.flow()
        flow.open()
        await flow.join()
        flow.selection = all
        flow.prepare(downloadAllowed: true)
        XCTAssertTrue(fixture.downloads.isEmpty)
        flow.prepare()
        await flow.join()
        XCTAssertEqual(flow.problem, .needsModel)
        XCTAssertNil(flow.preview)
        XCTAssertTrue(fixture.bodies.isEmpty)
        flow.prepare(downloadAllowed: true)
        await flow.join()
        XCTAssertEqual(flow.step, .preview)
        XCTAssertEqual(fixture.downloads, [false, true])
        XCTAssertFalse(flow.canSave)
        flow.save()
        await flow.join()
        XCTAssertTrue(fixture.bodies.isEmpty)
        flow.reviewedText = true
        XCTAssertTrue(flow.canSave)
        flow.back()
        XCTAssertFalse(flow.reviewedText)
        await flow.close()
    }

    func testReopeningSavedRecordingAndCancellingAnUnconfirmedGrant() async throws {
        let fixture = Fixture()
        fixture.alreadySaved = true
        let flow = fixture.flow()
        flow.open()
        await flow.join()
        XCTAssertEqual(flow.step, .saved)
        flow.manage()
        await flow.join()
        flow.selection = .init(transcript: true)
        flow.recipient = 42
        flow.reviewGrant()
        fixture.loseGrant = true
        flow.share()
        await flow.join()
        fixture.refuseCancel = true
        flow.cancel()
        await flow.join()
        XCTAssertEqual(flow.problem, .cancellation)
        fixture.refuseCancel = false
        flow.retry()
        await flow.join()
        XCTAssertEqual(flow.saved?.id, fixture.recording)
        XCTAssertTrue(fixture.bodies.isEmpty)
        XCTAssertEqual(fixture.grants.count, 1)
        XCTAssertEqual(fixture.cancelled, fixture.grants)
        XCTAssertEqual(fixture.calls.last, "cancel grant")
    }

    func testRevokedMembershipAndProfileChangeRejectLateResponse() async throws {
        let fixture = Fixture()
        let flow = fixture.flow()
        fixture.denied = true
        flow.open()
        await flow.join()
        XCTAssertEqual(flow.problem, .access)
        fixture.denied = false
        flow.open()
        await flow.join()
        flow.selection = all
        flow.prepare()
        await flow.join()
        fixture.pause = true
        flow.save()
        await fixture.waitForRequest()
        fixture.current = false
        fixture.resume()
        await flow.join()
        XCTAssertNil(flow.saved)
        XCTAssertEqual(flow.problem, .access)
        flow.retry()
        await flow.join()
        XCTAssertEqual(fixture.bodies.count, 1)
        await flow.close()
        XCTAssertNil(flow.preview)
        XCTAssertTrue(flow.members.isEmpty)
    }

    func testWrongSourceAndOriginalTextNeverEnterTheBody() async throws {
        let fixture = Fixture()
        for bad in [fixture.text.replacingOccurrences(of: fixture.scope.sessionID.uuidString, with: UUID().uuidString),
                    fixture.text.replacingOccurrences(of: "\"text\":", with: "\"originalText\":\"PRIVATE\",\"text\":")] {
            do {
                _ = try await RecordingShare.Preview.make(
                    scope: fixture.scope,
                    selection: .init(transcript: true),
                    export: .init(revision: Date(), transcript: Data(bad.utf8), files: nil, mediaURL: nil)
                )
                XCTFail("invalid transcript accepted")
            } catch { /* expected */ }
        }
    }

    func testIncompleteOrInvalidVideoTimingIsRefused() throws {
        let files = try RecordingShare.Files()
        defer { files.remove() }
        let index = files.directory.appendingPathComponent("window.json")
        let movie = files.directory.appendingPathComponent("window.mov")
        try Data("synthetic".utf8).write(to: movie)
        for bad in [("recording", 1, 2), ("interrupted", 1, 2), ("codec", 1, 2), ("storage", 1, 2),
                    ("windowChanged", 2, 1), ("completed", -1, 2), ("completed", 3, 2)] {
            try JSONSerialization.data(withJSONObject: ["version": 1, "status": bad.0, "startSeconds": bad.1, "endSeconds": bad.2]).write(to: index)
            XCTAssertThrowsError(try RecordingShareMovie.load(from: index, movie: movie))
        }
    }

    func testSyntheticWindowOnTheMeetingClockBecomesOneH264TrackAndOneAACMix() async throws {
        try await verifyMovie(status: "completed")
    }

    func testLeavingCallBeforeStoppingAudioKeepsFinalizedWindowAndFullAudio() async throws {
        try await verifyMovie(status: "windowChanged")
    }

    func testPausingBeforeStoppingAudioKeepsFinalizedVideoPrefixAndFullMix() async throws {
        try await verifyMovie(status: "paused")
    }

    private func verifyMovie(status: String) async throws {
        let files = try RecordingShare.Files()
        defer { files.remove() }
        let sound = files.directory.appendingPathComponent("mix.caf")
        let movie = files.directory.appendingPathComponent("window.mov")
        let index = files.directory.appendingPathComponent("window.json")
        let metadata = try JSONSerialization.data(withJSONObject: ["version": 1, "status": status, "startSeconds": 0.6, "endSeconds": 1.6])
        try metadata.write(to: index)
        do {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1))
            let file = try AVAudioFile(forWriting: sound, settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 48_000))
            buffer.frameLength = 48_000
            let channel = try XCTUnwrap(buffer.floatChannelData?[0])
            for i in 0..<48_000 { channel[i] = Float(sin(Double(i) * 0.08)) * 0.1 }
            try file.write(from: buffer)
        }
        let encoded = files.directory.appendingPathComponent("encoded.m4a")
        let exporter = try XCTUnwrap(AVAssetExportSession(asset: AVURLAsset(url: sound), presetName: AVAssetExportPresetAppleM4A))
        try await exporter.export(to: encoded, as: .m4a)
        try await Self.writeSyntheticMovie(to: movie)
        let timing = try RecordingShareMovie.load(from: index, movie: movie)
        XCTAssertEqual(timing.earlyVideoEnd, status == "completed" ? nil : 1.6)
        let output = files.directory.appendingPathComponent("video.mp4")
        let composition = AVMutableComposition()
        let soundTrack = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        let originalAsset = AVURLAsset(url: encoded)
        let originals = try await originalAsset.loadTracks(withMediaType: .audio)
        let original = try XCTUnwrap(originals.first)
        let originalTime = try await original.load(.timeRange)
        try soundTrack.insertTimeRange(originalTime, of: original, at: .zero)
        let parameters = AVMutableAudioMixInputParameters(track: soundTrack)
        parameters.setVolume(1, at: .zero)
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        try await timing.export(movie: movie, composition: composition, mix: mix, to: output)
        let asset = AVURLAsset(url: output)
        let tracks = try await asset.load(.tracks)
        XCTAssertEqual(tracks.count, 2)
        let video = try XCTUnwrap(tracks.first { $0.mediaType == .video })
        let audio = try XCTUnwrap(tracks.first { $0.mediaType == .audio })
        let audioTime = try await audio.load(.timeRange)
        XCTAssertEqual(audioTime.duration.seconds, originalTime.duration.seconds, accuracy: 0.005)
        // The MP4 encoder may add a black prefix. Check the first real frame
        // rather than assuming that the first packet contains a picture.
        let reader = try AVAssetReader(asset: asset)
        let frames = AVAssetReaderTrackOutput(track: video, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        reader.add(frames)
        XCTAssertTrue(reader.startReading())
        defer { reader.cancelReading() }
        var firstWhite: Double?
        while let frame = frames.copyNextSampleBuffer(), let pixels = CMSampleBufferGetImageBuffer(frame) {
            CVPixelBufferLockBaseAddress(pixels, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
            if let pixel = CVPixelBufferGetBaseAddress(pixels), pixel.load(as: UInt8.self) > 200 {
                firstWhite = CMSampleBufferGetPresentationTimeStamp(frame).seconds
                break
            }
        }
        XCTAssertEqual(try XCTUnwrap(firstWhite), 0.6, accuracy: 0.01)
        XCTAssertEqual(try Data(contentsOf: output).subdata(in: 4..<8), Data("ftyp".utf8))
    }

    static func writeSyntheticMovie(to movie: URL) async throws {
        let writer = try AVAssetWriter(outputURL: movie, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: 128, AVVideoHeightKey: 128
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var image: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 128, 128, kCVPixelFormatType_32BGRA, nil, &image), kCVReturnSuccess)
        let picture = try XCTUnwrap(image)
        CVPixelBufferLockBaseAddress(picture, [])
        memset(CVPixelBufferGetBaseAddress(picture), 0xff, CVPixelBufferGetDataSize(picture))
        CVPixelBufferUnlockBaseAddress(picture, [])
        // A busy build machine can take many seconds to start its video encoder.
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        for i in 0..<5 {
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing, ContinuousClock.now < deadline else {
                    writer.cancelWriting()
                    return XCTFail("Synthetic movie writer stopped")
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(adaptor.append(picture, withPresentationTime: CMTime(value: Int64(i), timescale: 5)))
        }
        writer.endSession(atSourceTime: CMTime(value: 1, timescale: 1))
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    @MainActor private final class Fixture {
        let scope = RecordingShare.Scope(origin: URL(string: "https://workspace.example")!, owner: 41, workspace: 9, sessionID: UUID())
        let recording = "rec_00123456789abcdefghijk"
        let grant = "grt_00123456789abcdefghijk"
        static let media = Data(repeating: 0x61, count: 300_000)
        var text: String {
            """
            {"format":"pichi-voice-transcript","schemaVersion":1,"sessionID":"\(scope.sessionID.uuidString)","title":"Test",
             "languageCode":"en","startedAt":"2026-01-01T00:00:00Z","endedAt":"2026-01-01T00:00:10Z","durationSeconds":10,
             "speakers":[],"segments":[{"id":"00000000-0000-4000-8000-000000000101","startSeconds":1,"endSeconds":2,"text":"Synthetic redacted"}],
             "privacy":{"transcriptPIIRedacted":true,"includesAudio":false,"metadataMayContainPersonalData":true}}
            """
        }
        var current = true, deleted = false, denied = false, invalidPath = false
        var downloads: [Bool] = []
        var needsModel = false
        var conflict: String?
        var saveConflict: String?
        var useMovie = false
        var mismatch = false
        var alreadySaved = false, loseSave = false, loseGrant = false, refuseCancel = false
        var calls: [String] = [], bodies: [Data] = [], grants: [UUID] = [], cancelled: [UUID] = []
        var pause = false
        var waiter: CheckedContinuation<Void, Never>?
        var gate: CheckedContinuation<Void, Never>?
        var expiry = Date()
        var transcriptGrant = false, recipientProjection = false
        func waitForRequest() async {
            if gate == nil { await withCheckedContinuation { waiter = $0 } }
        }
        func resume() { gate?.resume(); gate = nil }

        func flow() -> RecordingShareFlow {
            RecordingShareFlow(services: .init(
                scope: scope,
                workspaceName: "Test",
                current: { self.current },
                options: { .init(transcript: true, audio: true, video: true) },
                prepare: { selection, downloadAllowed in
                    self.downloads.append(downloadAllowed)
                    if selection.transcript, self.needsModel, !downloadAllowed { throw RecordingShare.Failure.needsModel }
                    let files = selection.audio ? try RecordingShare.Files() : nil
                    let url = files?.directory.appendingPathComponent("private-title.mp4")
                    if let url {
                        if self.useMovie {
                            try await RecordingShareTests.writeSyntheticMovie(to: url)
                        } else {
                            try Self.media.write(to: url)
                        }
                    }
                    return .init(
                        revision: Date(),
                        transcript: selection.transcript ? Data(self.text.utf8) : nil,
                        files: files,
                        mediaURL: url,
                        sourceFingerprint: self.needsModel ? "synthetic" : nil
                    )
                }, verify: { _ in if self.deleted { throw RecordingShare.Failure.changed } },
                send: { action, check in
                    try await check()
                    return try await self.perform(action)
                }))
        }

        func perform(_ action: RecordingShareRequest) async throws -> LegacyAccountHTTPResponse {
            func response(_ value: String = "", _ status: Int = 200) -> LegacyAccountHTTPResponse {
                .init(status: status, body: Data(value.utf8), retryAfter: nil)
            }
            if denied { return response("", 403) }
            let record = """
            {"id":"\(recording)","path":"/saved/recordings/\(recording)","sessionID":"\(scope.sessionID.uuidString)","ownerId":41,
             "workspaceId":9,"hasTranscript":true,"hasVideo":true,"hasAudio":true,"media":{"kind":"video","size":\(Self.media.count)},"transcript":\(text)}
            """
            switch action {
            case .list(.recording):
                calls.append("history")
                let value = mismatch ? record.replacingOccurrences(of: "\"workspaceId\":9", with: "\"workspaceId\":8") : record
                return response(alreadySaved ? "[\(value)]" : "[]")
            case .save(_, .multipartFile(let url, _)):
                calls.append("save")
                bodies.append(try Data(contentsOf: url))
                if pause {
                    await withCheckedContinuation { gate = $0; waiter?.resume(); waiter = nil }
                }
                if loseSave { loseSave = false; return response("", 503) }
                if let saveConflict { return response("{\"code\":\"\(saveConflict)\",\"remainingBytes\":7}", 409) }
                return response(record, 201)
            case .list(.grant): calls.append("grants"); return response("[]")
            case .recipients: return response(#"[{"id":41,"email":"self@example.invalid"},{"id":42,"email":"member@example.invalid"}]"#)
            case let .grant(id, recording, recipient, expiry, transcript, _, _):
                transcriptGrant = transcript
                XCTAssertEqual(recording, self.recording)
                XCTAssertEqual(recipient, 42)
                self.expiry = expiry
                grants.append(id)
                if loseGrant { loseGrant = false; return response("", 503) }
                fallthrough
            case .read(.grant, _):
                let suffix = invalidPath ? "?forbidden=1" : ""
                if transcriptGrant {
                    let owner = recipientProjection ? "" : #""sessionID":"\#(scope.sessionID.uuidString)","#
                    let projection = recipientProjection ? #"{"title":"Synthetic"}"# : text
                    return response("""
                    {"id":"\(grant)","recordingId":"\(self.recording)","path":"/shared/recordings/\(grant)",\(owner)
                     "ownerId":41,"workspaceId":9,"recipientId":42,"expiresAt":"\(self.expiry.ISO8601Format())",
                     "hasTranscript":true,"hasVideo":false,"hasAudio":false,"media":null,"transcript":\(projection)}
                    """)
                }
                return response("""
                {"id":"\(grant)","recordingId":"\(self.recording)","path":"/shared/recordings/\(grant)\(suffix)","sessionID":"\(scope.sessionID.uuidString)",
                 "ownerId":41,"workspaceId":9,"recipientId":42,"expiresAt":"\(self.expiry.ISO8601Format())",
                 "hasTranscript":false,"hasVideo":false,"hasAudio":true,"media":{"kind":"audio","size":100}}
                """)
            case .delete(.grant, let id): XCTAssertEqual(id, grant); calls.append("revoke"); return response("", 204)
            case .delete(.recording, let id): XCTAssertEqual(id, recording); calls.append("delete"); return response("", 204)
            case let .cancel(resource, id):
                if let conflict { calls.append("conflict"); return response("{\"code\":\"\(conflict)\"}", 409) }
                if refuseCancel { return response("", 503) }
                calls.append(resource == .grant ? "cancel grant" : "cancel save")
                cancelled.append(id)
                return response("", 204)
            default: XCTFail("unexpected request"); return response("", 400)
            }
        }
    }
}
