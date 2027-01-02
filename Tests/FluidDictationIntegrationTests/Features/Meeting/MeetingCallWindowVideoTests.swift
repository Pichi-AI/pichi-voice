import ApplicationServices
@preconcurrency import AVFoundation
@testable import FluidVoice_Debug
import ScreenCaptureKit
import SwiftUI
import XCTest

/// The automatic call window through the real source, capture loop and movie. Only macOS is replaced.
@MainActor
final class MeetingCallWindowVideoTests: XCTestCase {
    private typealias Status = MeetingWindowMovie.Status
    private typealias Fixture = MeetingVideoWindowFixture

    func testTheFoundWindowIsRecordedByItselfOnTheFixedCanvas() async throws {
        let call = try CallVideo(self)
        try await call.search(at: 0)
        XCTAssertEqual(call.system.opened, [], "No window, no capture")
        XCTAssertFalse(FileManager.default.fileExists(atPath: MeetingWindowMovie.url(in: call.folder).path))
        try await call.wait { call.states == [.starting, .waiting] }
        XCTAssertEqual(call.source.reason, .windowNotFound)

        call.world.show(["Leave"])
        try await call.search(at: 2)
        XCTAssertEqual(call.system.opened, [Fixture.window])
        try await call.show(.red, at: 3)
        try await call.wait { call.states.last == .recording }
        XCTAssertNil(call.source.reason)
        let status = await call.finish(at: 4)
        XCTAssertEqual(status, .completed)

        XCTAssertEqual(try XCTUnwrap(MeetingWindowMovie.read(in: call.folder)).startSeconds, 3, accuracy: 0.01)
        let pictures = try await call.pictures()
        XCTAssertEqual(pictures.map(\.color).first, .red)
        XCTAssertEqual(Set(pictures.map(\.color)), [.red])
        let asset = AVURLAsset(url: MeetingWindowMovie.url(in: call.folder))
        let tracks = try await asset.load(.tracks)
        XCTAssertEqual(tracks.map(\.mediaType), [.video])
        let size = try await tracks[0].load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 1920, height: 1080))
        let format = try await tracks[0].load(.formatDescriptions)
        let matrix = format.first.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix) } as? String
        XCTAssertEqual(matrix, kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2 as String)
        XCTAssertNil(call.service.pollingIntervalNanoseconds, "The search ends with the recording")
        XCTAssertEqual(call.system.stops, 1)
    }

    func testANewTitleNeitherStopsNorRenewsTheVideo() async throws {
        let call = try CallVideo(self)
        call.world.windowTitle = "Zoom Meeting"
        try await call.record(.red, at: 1)
        call.world.windowTitle = "Weekly planning"
        try await call.search(at: 12)
        call.world.windowTitle = nil
        try await call.search(at: 24)
        try await call.show(.green, at: 25)
        try await call.tick(at: 27)
        XCTAssertEqual(call.states, [.starting, .waiting, .recording], "The title is not looked at")
        XCTAssertEqual(call.system.opened.count, 1)
        let status = await call.finish(at: 28)
        XCTAssertEqual(status, .completed)
        try await call.assertShown([.red, .green])
    }

    func testALostWindowHoldsTheLastPictureAndAnotherOneGoesOnInTheSameFile() async throws {
        let call = try CallVideo(self)
        try await call.record(.red, at: 1)
        call.world.windowExists = false
        try await call.search(at: 12)
        XCTAssertEqual(call.system.stops, 1)
        XCTAssertEqual(call.source.reason, .windowNotFound)
        // The capture of the old window is late.
        try call.system.send(CallVideo.Color.blue.rgb, at: 113)
        try await call.tick(at: 14)
        try await call.wait { call.states.last == .waiting }
        XCTAssertNil(call.input.end)

        let next = MeetingCallWindow(windowID: 8, processID: 42, bundleIdentifier: Fixture.calls)
        call.system.show([Fixture.window, next])
        call.world.windowID = 8
        call.world.windowExists = true
        try await call.search(at: 24)
        XCTAssertEqual(call.system.opened, [Fixture.window, next])
        try await call.show(.green, at: 25)
        try await call.wait { call.states.last == .recording }
        try await call.tick(at: 26)
        let status = await call.finish(at: 27)
        XCTAssertEqual(status, .completed)
        let pictures = try await call.assertShown([.red, .green])
        XCTAssertGreaterThanOrEqual(pictures.filter { $0.color == .red }.count, 2, "The last picture stays while there is no window")
        let files = try FileManager.default.contentsOfDirectory(atPath: call.folder.appendingPathComponent("tracks").path)
        XCTAssertEqual(Set(files), ["window.mov", "window.json"])
    }

    func testAMinimizedWindowKeepsItsPictureAndOneThatStartsMinimizedIsWaitedFor() async throws {
        let call = try CallVideo(self)
        call.world.show(["Leave"])
        try await call.search(at: 0)
        // More than the five seconds that a source chosen by hand has for its first picture.
        call.clock.set(call.time(9))
        try await call.wait { call.source.reason == .windowHidden && call.states.last == .waiting }
        XCTAssertNil(call.input.end)
        try await call.show(.red, at: 10)
        try await call.wait { call.states.last == .recording }
        for status in [SCFrameStatus.idle, .blank, .suspended] { try call.system.send(status: status, at: 111) }
        try await call.tick(at: 12)
        try await call.tick(at: 14)
        XCTAssertEqual(call.states.last, .recording)
        let status = await call.finish(at: 15)
        XCTAssertEqual(status, .completed)
        let pictures = try await call.assertShown([.red])
        XCTAssertGreaterThanOrEqual(pictures.count, 2)
    }

    func testMissingAccessIsNamedAndTheVideoBeginsOnceItIsThere() async throws {
        let call = try CallVideo(self)
        call.world.accessibilityTrusted = false
        call.world.show(["Leave"])
        try await call.search(at: 0)
        XCTAssertEqual(call.source.reason, .accessibilityDenied)
        XCTAssertEqual(call.reasons.values, [.accessibilityDenied])
        call.world.accessibilityTrusted = true
        try await call.record(.red, at: 2)
        let status = await call.finish(at: 4)
        XCTAssertEqual(status, .completed)

        let denied = try CallVideo(self, isStarted: false)
        denied.access.isAllowed = false
        denied.start()
        try await denied.wait { denied.states.last == .permission }
        XCTAssertNil(denied.service.pollingIntervalNanoseconds, "Nothing is searched for in vain")
        XCTAssertEqual(denied.world.lookups, 0)
        XCTAssertEqual(denied.system.opened, [])
    }

    func testAFailedCaptureIsTriedAgainLessOftenAndTheVideoGoesOn() async throws {
        let call = try CallVideo(self)
        try await call.record(.red, at: 1)
        call.system.end(SCStreamError(.internalError))
        XCTAssertEqual(call.source.reason, .failed)
        try await call.tick(at: 2)
        XCTAssertEqual(call.system.opened.count, 1)
        try await call.tick(at: 4)
        XCTAssertEqual(call.system.opened.count, 2, "After two seconds")
        call.system.end(SCStreamError(.internalError))
        try await call.tick(at: 7)
        XCTAssertEqual(call.system.opened.count, 2)
        try await call.tick(at: 9)
        XCTAssertEqual(call.system.opened.count, 3, "After four seconds")
        try await call.show(.green, at: 10)
        try await call.wait { call.states.last == .recording }
        try await call.tick(at: 11)
        let status = await call.finish(at: 12)
        XCTAssertEqual(status, .completed)
        try await call.assertShown([.red, .green])
    }

    func testTheWaitAfterFailuresGrowsToAMinuteAndStartsOverAfterAPicture() async throws {
        let call = try CallVideo(self, isStarted: false)
        call.world.show(["Leave"])
        await call.startSourceOnly()
        try await call.search(at: 0)
        var time = 0.0, opened = 1
        func fail(waits seconds: Double, line: UInt = #line) {
            call.system.end(SCStreamError(.internalError))
            XCTAssertEqual(call.source.reason, .failed, line: line)
            for (moment, isRenewed) in [(time + seconds - 0.1, false), (time + seconds, true)] {
                call.clock.set(call.time(moment))
                try? call.source.verify()
                if isRenewed { opened += 1 }
                XCTAssertEqual(call.system.opened.count, opened, "\(seconds) s at \(moment)", line: line)
            }
            time += seconds
        }
        for seconds in [2.0, 4, 8, 16, 32, 60, 60] { fail(waits: seconds) }
        time += 1
        try await call.show(.red, at: time)
        XCTAssertNil(call.source.reason)
        fail(waits: 2)

        call.system.end(SCStreamError(.internalError))
        call.system.show([])
        call.clock.set(call.time(time + 4))
        try? call.source.verify()
        XCTAssertEqual(call.source.reason, .windowNotFound, "The system does not know the window")
        XCTAssertEqual(call.system.opened.count, opened)
        call.system.show([Fixture.window])
        call.clock.set(call.time(time + 11.9))
        try? call.source.verify()
        XCTAssertEqual(call.system.opened.count, opened)
        call.clock.set(call.time(time + 12))
        try? call.source.verify()
        XCTAssertEqual(call.system.opened.count, opened + 1)
        XCTAssertEqual(call.source.reason, .windowHidden)
        await call.source.stop()
    }

    func testScreenAccessTakenAwayEndsTheVideoAsForAChosenWindow() async throws {
        let call = try CallVideo(self)
        try await call.record(.red, at: 1)
        call.access.isAllowed = false
        call.input.offer(nil, at: call.time(2))
        try await call.wait { call.states.last == .permission }
        XCTAssertEqual(call.system.stops, 1)
        XCTAssertNil(call.service.pollingIntervalNanoseconds)
        XCTAssertEqual(MeetingWindowMovie.read(in: call.folder)?.status, .permission)
    }

    func testEventsOfAStoppedCaptureChangeNothing() async throws {
        let captures = Captures(), call = try CallVideo(self, isStarted: false, open: captures.open)
        call.world.show(["Leave"])
        await call.startSourceOnly()
        try await call.search(at: 0)
        call.pause(true, at: 1)
        call.pause(false, at: 2)
        XCTAssertEqual(captures.reports.count, 2)
        let picture = try VideoFrames.buffer(CallVideo.Color.blue.rgb, width: 1920, height: 1080)
        call.clock.set(call.time(3))
        captures.reports[0](.picture(picture, capturedAt: call.time(3)))
        XCTAssertEqual(call.source.reason, .windowHidden)
        XCTAssertThrowsError(try call.source.verify()) { XCTAssertEqual($0 as? Status, .waiting) }
        captures.reports[0](.failed(code: SCStreamError.Code.userStopped.rawValue))
        XCTAssertNil(call.input.end)
        XCTAssertEqual(call.source.reason, .windowHidden)
        captures.reports[1](.picture(picture, capturedAt: call.time(3)))
        XCTAssertNil(call.source.reason)
        captures.reports[0](.failed(code: SCStreamError.Code.internalError.rawValue))
        XCTAssertNil(call.source.reason, "The present capture goes on")
        XCTAssertNoThrow(try call.source.verify())
        await call.source.stop()
    }

    func testTheSystemEndsTheVideoForGood() async throws {
        for (error, expected, reason) in [
            (SCStreamError(.userStopped), Status.windowChanged, MeetingCallVideoReason?.some(.stoppedInSystem)),
            (SCStreamError(.userDeclined), .permission, nil),
        ] {
            let call = try CallVideo(self)
            try await call.record(.red, at: 1)
            call.system.end(error)
            try await call.wait { call.states.last == expected }
            XCTAssertEqual(call.source.reason, reason)
            XCTAssertEqual(call.system.opened.count, 1)
            XCTAssertNil(call.service.pollingIntervalNanoseconds)
            XCTAssertEqual(MeetingWindowMovie.read(in: call.folder)?.status, expected)
            try await call.assertShown([.red])
        }
    }

    func testAFailedVideoLeavesTheMeetingRecording() async throws {
        let recording = try Recording(self)
        recording.world.show(["Leave"])
        let (coordinator, capture) = try recording.meeting()
        let started = try await coordinator.startRecording(configuration: recording.configuration)
        let video = try XCTUnwrap(try recording.begin(try XCTUnwrap(coordinator.activeSession)))
        let indicator = MeetingWindowVideoIndicator.shared
        try await recording.search()
        try await recording.show(.red)
        for (error, reason) in [(SCStreamError(.internalError), MeetingCallVideoReason.failed), (SCStreamError(.userStopped), .stoppedInSystem)] {
            recording.system.end(error)
            try await recording.wait { indicator.session == started.id && indicator.reason == reason }
            XCTAssertTrue(coordinator.isRecording, "\(reason)")
            XCTAssertEqual(coordinator.activeSession?.id, started.id, "\(reason)")
            XCTAssertEqual(coordinator.activeSession?.failures, [], "\(reason)")
            XCTAssertEqual(capture.pauses, [], "\(reason)")
            if reason == .failed { try await recording.wait { recording.system.opened.count == 2 } }
        }
        let status = await video.finish()
        XCTAssertEqual(status, .windowChanged)
        let saved = try await coordinator.stopAndTranscribe()
        XCTAssertEqual(saved.id, started.id)
        XCTAssertEqual(saved.audioTracks.map(\.chunks), capture.stopResult?.tracks.map(\.chunks))
        XCTAssertEqual(saved.audioTracks.count, 2)
    }

    // MARK: - A shared screen or window

    func testOneFileFollowsTheCallTheScreenAndTheWindow() async throws {
        let captures = Captures(), call = try CallVideo(self, sharingFrameTitle: Fixture.frameTitle, open: captures.open)
        let area = CGRect(x: 300, y: 80, width: 1000, height: 700)
        func send(_ color: CallVideo.Color, from capture: Int, at seconds: Double) throws {
            call.clock.set(call.time(seconds))
            let picture = try VideoFrames.buffer(color.rgb, width: 1920, height: 1080)
            captures.reports[capture](.picture(picture, capturedAt: call.time(seconds)))
        }
        call.world.show(["Leave"])
        try await call.search(at: 0)
        try send(.red, from: 0, at: 1)
        try await call.wait { call.states.last == .recording }

        let steps: [(shared: [MeetingVideoListedWindow]?, reason: MeetingCallVideoReason, color: CallVideo.Color, late: CallVideo.Color)] = [
            ([Fixture.frame()], .starting, .green, .blue),
            (nil, .windowHidden, .red, .blue),
            ([Fixture.frame(area), Fixture.sharedRow(area)], .starting, .blue, .green),
            (nil, .windowHidden, .red, .green),
        ]
        for (index, step) in steps.enumerated() {
            let start = Double(index + 1) * 10
            call.world.share(step.shared)
            try await call.search(at: start)
            XCTAssertEqual(captures.sources.count, index + 2)
            XCTAssertEqual(captures.stopped, Array(0...index))
            XCTAssertEqual(call.source.reason, step.reason, "step \(index)")
            try send(step.late, from: index, at: start + 1)
            XCTAssertEqual(call.source.reason, step.reason, "A late picture of the capture before, step \(index)")
            try await call.tick(at: start + 2)
            try await call.wait { call.states.last == .waiting }
            try send(step.color, from: index + 1, at: start + 3)
            XCTAssertNil(call.source.reason)
            try await call.wait { call.states.last == .recording }
            try await call.tick(at: start + 4)
            try send(step.late, from: index, at: start + 5)
            try await call.tick(at: start + 6)
        }
        let status = await call.finish(at: 48)
        XCTAssertEqual(status, .completed)

        let callWindow = MeetingVideoSource.window(Fixture.window)
        XCTAssertEqual(captures.sources, [callWindow, Fixture.display, callWindow, .window(Fixture.shared), callWindow])
        XCTAssertEqual(captures.stopped, [0, 1, 2, 3, 4])
        try await call.assertShown([.red, .green, .red, .blue, .red])
        let files = try FileManager.default.contentsOfDirectory(atPath: call.folder.appendingPathComponent("tracks").path)
        XCTAssertEqual(Set(files), ["window.mov", "window.json"])
    }

    func testSharingThatBeganBeforeTheRecordingComesFirstInTheFile() async throws {
        let call = try CallVideo(self, sharingFrameTitle: Fixture.frameTitle)
        call.world.accessibilityOmitsHiddenWindow = true
        call.world.show(["Leave"])
        call.world.share([Fixture.frame()])
        try await call.search(at: 0)
        XCTAssertEqual(call.system.openedDisplays, [1])
        XCTAssertEqual(call.system.hidden, [[Fixture.callProgram]])
        XCTAssertEqual(call.system.opened, [])
        XCTAssertEqual(call.source.reason, .starting)
        try await call.show(.green, at: 1)
        try await call.wait { call.states.last == .recording }

        call.world.share(nil)
        try await call.search(at: 3)
        XCTAssertEqual(call.system.opened, [Fixture.window])
        XCTAssertEqual(call.system.stops, 1)
        try await call.show(.red, at: 5)
        try await call.tick(at: 6)
        try await call.wait { call.states.last == .recording }
        try await call.tick(at: 7)
        let status = await call.finish(at: 8)
        XCTAssertEqual(status, .completed)
        XCTAssertEqual(call.system.openedDisplays, [1])
        XCTAssertEqual(try XCTUnwrap(MeetingWindowMovie.read(in: call.folder)).startSeconds, 1, accuracy: 0.01)
        try await call.assertShown([.green, .red])
    }

    func testSharingThatBeginsOrEndsInAPauseIsKnownAfterIt() async throws {
        let call = try CallVideo(self, sharingFrameTitle: Fixture.frameTitle)
        try await call.record(.red, at: 1)
        let steps: [(shared: [MeetingVideoListedWindow]?, reason: MeetingCallVideoReason, color: CallVideo.Color)] = [
            ([Fixture.frame()], .starting, .green), (nil, .windowHidden, .blue),
        ]
        for (index, step) in steps.enumerated() {
            let start = Double(index + 1) * 10
            call.pause(true, at: start)
            call.world.share(step.shared)
            try await call.search(at: start + 2)
            XCTAssertEqual(call.system.starts, index + 1, "Nothing is captured in a pause")
            XCTAssertEqual(call.system.stops, index + 1)
            XCTAssertEqual(call.source.reason, .paused)
            try await call.tick(at: start + 3)
            try await call.wait { call.states.last == .waiting }
            call.pause(false, at: start + 5)
            XCTAssertEqual(call.system.starts, index + 2)
            XCTAssertEqual(call.source.reason, step.reason)
            try await call.show(step.color, at: start + 6)
            try await call.wait { call.states.last == .recording }
            try await call.tick(at: start + 7)
        }
        let status = await call.finish(at: 28)
        XCTAssertEqual(status, .completed)
        XCTAssertEqual(call.system.openedDisplays, [1])
        XCTAssertEqual(call.system.opened, [Fixture.window, Fixture.window])
        try await call.assertShown([.red, .green, .blue])
    }

    func testAMonitorThatIsGoneIsAskedForAgain() async throws {
        let call = try CallVideo(self, sharingFrameTitle: Fixture.frameTitle)
        call.system.show(displays: [2])
        try await call.record(.red, at: 1)
        call.world.share([Fixture.frame()])
        try await call.search(at: 3)
        XCTAssertEqual(call.source.reason, .failed)
        XCTAssertEqual(call.reasons.values.last, .failed)
        call.system.show(displays: [1, 2])
        try await call.tick(at: 4.9)
        XCTAssertEqual(call.system.openedDisplays, [])
        try await call.tick(at: 5)
        XCTAssertEqual(call.system.openedDisplays, [1], "After two seconds")
        XCTAssertEqual(call.source.reason, .starting)
        try await call.show(.green, at: 6)
        try await call.wait { call.states.last == .recording }
        try await call.tick(at: 7)

        call.system.show(displays: [2])
        call.system.end(SCStreamError(.noCaptureSource))
        XCTAssertEqual(call.source.reason, .failed)
        try await call.tick(at: 9)
        XCTAssertEqual(call.system.openedDisplays, [1], "Another monitor never takes its place")
        XCTAssertEqual(call.source.reason, .failed)
        XCTAssertEqual(call.system.opened, [Fixture.window])
        let status = await call.finish(at: 10)
        XCTAssertEqual(status, .completed)
        try await call.assertShown([.red, .green])
    }

    func testASharedWindowThatIsGoneIsAskedForAgain() async throws {
        let call = try CallVideo(self, sharingFrameTitle: Fixture.frameTitle)
        let area = CGRect(x: 300, y: 80, width: 1000, height: 700)
        call.system.show([Fixture.window])
        try await call.record(.red, at: 1)
        call.world.share([Fixture.frame(area), Fixture.sharedRow(area)])
        try await call.search(at: 3)
        XCTAssertEqual(call.system.opened, [Fixture.window])
        XCTAssertEqual(call.source.reason, .failed)
        XCTAssertEqual(call.reasons.values.last, .failed)
        call.system.show([Fixture.window, Fixture.shared])
        try await call.tick(at: 5)
        XCTAssertEqual(call.system.opened, [Fixture.window, Fixture.shared], "After two seconds")
        XCTAssertEqual(call.source.reason, .starting)
        try await call.show(.blue, at: 6)
        try await call.wait { call.states.last == .recording }

        call.system.end(SCStreamError(.noCaptureSource))
        XCTAssertEqual(call.source.reason, .failed)
        let status = await call.finish(at: 7)
        XCTAssertEqual(status, .completed)
        try await call.assertShown([.red, .blue])
    }

    func testFailuresOfTheMonitorDoNotDelayTheCallWindow() async throws {
        let call = try CallVideo(self, isStarted: false, sharingFrameTitle: Fixture.frameTitle)
        call.world.show(["Leave"])
        await call.startSourceOnly()
        try await call.search(at: 0)
        call.world.share([Fixture.frame()])
        try await call.search(at: 2)
        var time = 2.0
        func fail(waits seconds: Double, line: UInt = #line) {
            let starts = call.system.starts
            call.system.end(SCStreamError(.internalError))
            XCTAssertEqual(call.source.reason, .failed, line: line)
            for (moment, expected) in [(time + seconds - 0.1, starts), (time + seconds, starts + 1)] {
                call.clock.set(call.time(moment))
                try? call.source.verify()
                XCTAssertEqual(call.system.starts, expected, "\(seconds) s at \(moment)", line: line)
            }
            time += seconds
        }
        for seconds in [2.0, 4, 8, 16] { fail(waits: seconds) }
        XCTAssertEqual(call.system.openedDisplays.count, 5)
        XCTAssertEqual(call.system.opened, [Fixture.window])

        call.system.end(SCStreamError(.internalError))
        call.world.share(nil)
        time += 1
        try await call.search(at: time)
        XCTAssertEqual(call.system.opened, [Fixture.window, Fixture.window], "The wait of the monitor is not the window's")
        XCTAssertEqual(call.source.reason, .windowHidden)
        fail(waits: 2)
        XCTAssertEqual(call.system.opened.count, 3)
        XCTAssertEqual(call.system.openedDisplays.count, 5)
        await call.source.stop()
    }

    func testLogOfSharingNamesNothing() async throws {
        let lines = LogLines(self), recording = try Recording(self), indicator = MeetingWindowVideoIndicator.shared
        let area = CGRect(x: 300, y: 80, width: 1000, height: 700)
        func waits() async throws { try await recording.wait { indicator.session == recording.session.id && indicator.status == .waiting } }
        recording.configuration.title = "Private title"
        recording.world.windowTitle = "Private window"
        recording.world.sharingFrameTitle = Fixture.frameTitle
        recording.world.show(["Leave"])
        let capture = try XCTUnwrap(try recording.begin())
        try await waits()
        try await recording.search()
        try await recording.show(.red)
        recording.world.share([Fixture.frame()])
        try await recording.search(at: 2)
        try await waits()
        try await recording.show(.green)
        recording.clock.hold()
        recording.system.end(NSError(domain: "Private", code: 5, userInfo: [NSLocalizedDescriptionKey: "Private"]))
        recording.world.share([Fixture.frame(area), Fixture.sharedRow(area)])
        try await recording.search(at: 4)
        recording.clock.release()
        try await waits()
        try await recording.show(.blue)
        let status = await capture.finish()
        XCTAssertEqual(status, .completed)

        XCTAssertEqual(lines.all.filter { $0.message.contains("Private") }.map(\.source), [])
        let video = lines.all.filter { $0.source == "MeetingWindowVideoCapture" }.map(\.message)
        let reasons = video.filter { $0.contains("reason=") }, states = video.filter { $0.contains("state=") }
        let totals = video.filter { $0.contains("frames=") }
        XCTAssertEqual(totals.count, 1)
        XCTAssertNotNil(totals.first?.range(of: #"^Meeting window_video target=callWindow frames=[1-9][0-9]* longestGapMs=[0-9]+ latePictures=0$"#, options: .regularExpression))
        XCTAssertEqual(video.count, reasons.count + states.count + totals.count)
        XCTAssertEqual(reasons, ["windowHidden", "starting", "failed", "starting"].map { "Meeting window_video target=callWindow reason=\($0)" })
        XCTAssertEqual(
            states,
            ["starting", "waiting", "recording", "waiting", "recording", "waiting", "recording", "completed"]
                .map { "Meeting window_video target=callWindow state=\($0)" }
        )
    }

    func testTurnedOffWhileSharingTheScreenIsLetGoAndTheSoundGoesOn() async throws {
        let recording = try Recording(self), indicator = MeetingWindowVideoIndicator.shared
        recording.world.sharingFrameTitle = Fixture.frameTitle
        recording.world.show(["Leave"])
        let (coordinator, capture) = try recording.meeting()
        let started = try await coordinator.startRecording(configuration: recording.configuration)
        let video = try XCTUnwrap(try recording.begin(try XCTUnwrap(coordinator.activeSession)))
        try await recording.search()
        try await recording.show(.red)
        recording.world.share([Fixture.frame()])
        try await recording.search(at: 2)
        try await recording.show(.green)
        XCTAssertEqual(recording.system.openedDisplays, [1])
        XCTAssertEqual(recording.system.stops, 1)

        indicator.stop(session: started.id)
        let status = await video.finish()
        XCTAssertEqual(status, .completed, "What was recorded is whole")
        XCTAssertEqual(recording.system.stops, 2)
        XCTAssertEqual(indicator.reason, .turnedOff)
        XCTAssertNil(recording.service.pollingIntervalNanoseconds)
        recording.world.share(nil)
        recording.service.pollOnce(at: 20)
        await recording.service.videoWindowPoll?.value
        XCTAssertEqual(recording.system.starts, 2, "Nothing is captured again")
        XCTAssertTrue(coordinator.isRecording)
        XCTAssertEqual(coordinator.activeSession?.failures, [])
        XCTAssertEqual(capture.pauses, [])
        let saved = try await coordinator.stopAndTranscribe()
        XCTAssertEqual(saved.audioTracks.map(\.chunks), capture.stopResult?.tracks.map(\.chunks))
    }

    func testFailedOrHungCaptureOfTheScreenHoldsUpNothing() async throws {
        let recording = try Recording(self), indicator = MeetingWindowVideoIndicator.shared
        recording.world.sharingFrameTitle = Fixture.frameTitle
        recording.world.show(["Leave"])
        let (coordinator, capture) = try recording.meeting()
        let started = try await coordinator.startRecording(configuration: recording.configuration)
        let video = try XCTUnwrap(try recording.begin(try XCTUnwrap(coordinator.activeSession)))
        try await recording.search()
        try await recording.show(.red)
        recording.system.answersStop = false
        recording.world.share([Fixture.frame()])
        try await recording.search(at: 2)
        XCTAssertEqual(recording.system.openedDisplays, [1], "The end of the capture before is not waited for")
        recording.system.answersStart = false
        recording.clock.hold()
        recording.system.end(SCStreamError(.internalError))
        try await recording.wait { indicator.session == started.id && indicator.reason == .failed }
        XCTAssertTrue(coordinator.isRecording)
        XCTAssertEqual(coordinator.activeSession?.failures, [])
        XCTAssertEqual(recording.system.starts, 2)
        recording.clock.advance(by: 2)
        try await recording.wait { recording.system.starts == 3 }
        XCTAssertEqual(recording.system.openedDisplays, [1, 1])

        let status = await video.finish()
        XCTAssertEqual(status, .completed)
        XCTAssertEqual(recording.system.stops, 1, "The system refuses to stop what is still starting")
        XCTAssertTrue(coordinator.isRecording)
        XCTAssertEqual(coordinator.activeSession?.failures, [])
        XCTAssertEqual(capture.pauses, [])
        let saved = try await coordinator.stopAndTranscribe()
        XCTAssertEqual(saved.audioTracks.map(\.chunks), capture.stopResult?.tracks.map(\.chunks))
        recording.system.answerStart(nil)
        XCTAssertEqual(recording.system.stops, 2, "A screen that starts too late is let go")
    }

    /// Its only picture is older than the moment when the loop looks at the window again.
    func testAStillWindowComesBackAfterAPauseAndAfterItWasLost() async throws {
        for isPause in [true, false] {
            let call = try CallVideo(self)
            try await call.record(.red, at: 1)
            if isPause {
                call.pause(true, at: 12)
            } else {
                call.world.windowExists = false
                try await call.search(at: 12)
            }
            try await call.tick(at: 13)
            try await call.wait { call.states.last == .waiting }
            if isPause {
                call.pause(false, at: 20)
            } else {
                call.world.windowExists = true
                try await call.search(at: 20)
            }
            XCTAssertEqual(call.system.opened.count, 2)
            call.clock.set(call.time(23))
            try call.system.send(CallVideo.Color.green.rgb, at: 120.5)
            try await call.wait { call.states.last == .recording }
            try await call.tick(at: 25)
            let status = await call.finish(at: 26)
            XCTAssertEqual(status, .completed)
            try await call.assertShown([.red, .green])
        }
    }

    func testAPictureTakenBeforeTheRestartAndDeliveredAfterItIsKept() async throws {
        let call = try CallVideo(self, isStarted: false)
        call.world.show(["Leave"])
        await call.startSourceOnly()
        try await call.search(at: 0)
        var frames = call.input.frames.makeAsyncIterator()
        try await call.show(.red, at: 1)
        let red = await frames.next()
        XCTAssertEqual(red?.time, call.time(1))
        call.clock.set(call.time(10))
        try await call.source.restart(call.input)
        let green = try call.system.send(CallVideo.Color.green.rgb, at: 109.9)
        let kept = await frames.next()
        XCTAssertTrue(kept?.pixels === green)
        XCTAssertGreaterThan(try XCTUnwrap(kept).time, call.time(10), "The loop refuses what is older than the restart")
        let blue = try call.system.send(CallVideo.Color.blue.rgb, at: 109.95)
        let next = await frames.next()
        XCTAssertTrue(next?.pixels === blue)
        XCTAssertGreaterThan(try XCTUnwrap(next).time, try XCTUnwrap(kept).time)

        call.pause(true, at: 11)
        call.pause(false, at: 12)
        try call.system.send(CallVideo.Color.red.rgb, at: 111.9)
        XCTAssertEqual(call.source.reason, .windowHidden, "A picture taken before the capture opened stays out")
        await call.source.stop()
    }

    func testPicturesOfAPauseStayOutAndTheVideoGoesOnAfterIt() async throws {
        let call = try CallVideo(self)
        try await call.record(.red, at: 1)
        call.pause(true, at: 3)
        XCTAssertEqual(call.system.stops, 1)
        XCTAssertEqual(call.source.reason, .paused)
        try call.system.send(CallVideo.Color.blue.rgb, at: 104)
        try await call.tick(at: 5)
        try await call.wait { call.states.last == .waiting }
        XCTAssertNil(call.input.end)
        call.pause(false, at: 8)
        XCTAssertEqual(call.system.opened.count, 2)
        try call.system.send(CallVideo.Color.blue.rgb, at: 107.9)
        try await call.tick(at: 9)
        XCTAssertEqual(call.states.last, .waiting, "A picture taken before the resume does not end the hold")
        try await call.show(.green, at: 10)
        try await call.wait { call.states.last == .recording }
        try await call.tick(at: 11)
        let status = await call.finish(at: 12)
        XCTAssertEqual(status, .completed)
        let pictures = try await call.assertShown([.red, .green])
        XCTAssertEqual(try XCTUnwrap(pictures.first { $0.color == .green }).time, 9, accuracy: 0.3, "The time of the pause stays in the video")
    }

    /// The loop looks at the source once a second and may miss the whole pause.
    func testAPauseShorterThanATickStillKeepsItsPicturesOut() async throws {
        let call = try CallVideo(self)
        try await call.record(.red, at: 1)
        call.pause(true, at: 3)
        try call.system.send(CallVideo.Color.blue.rgb, at: 103.05)
        call.pause(false, at: 3.1)
        try call.system.send(CallVideo.Color.blue.rgb, at: 103.05)
        XCTAssertEqual(call.system.opened.count, 2, "A still window sends its picture only to a new capture")
        try await call.show(.green, at: 3.3)
        try await call.tick(at: 5)
        try await call.wait { call.states.last == .recording }
        try await call.tick(at: 6)
        let status = await call.finish(at: 7)
        XCTAssertEqual(status, .completed)
        try await call.assertShown([.red, .green])
    }

    func testAPauseBeforeTheFirstPictureOnlyPutsTheVideoOff() async throws {
        let call = try CallVideo(self)
        try await call.search(at: 0)
        call.pause(true, at: 1)
        call.world.show(["Leave"])
        try await call.search(at: 2)
        XCTAssertEqual(call.system.opened, [], "Nothing is captured during a pause")
        XCTAssertEqual(call.source.reason, .paused)
        call.pause(false, at: 5)
        XCTAssertEqual(call.system.opened, [Fixture.window])
        try await call.show(.green, at: 6)
        try await call.wait { call.states.last == .recording }
        let status = await call.finish(at: 8)
        XCTAssertEqual(status, .completed)
        XCTAssertEqual(try XCTUnwrap(MeetingWindowMovie.read(in: call.folder)).startSeconds, 6, accuracy: 0.01)
        try await call.assertShown([.green])
    }

    func testAPauseBeforeTheFirstStatusReachesOnlyTheCallWindow() async throws {
        let session = UUID()
        for resumes in [false, true] {
            let indicator = MeetingWindowVideoIndicator(), call = try CallVideo(self, isStarted: false)
            indicator.setPaused(true, session: session)
            if resumes { indicator.setPaused(false, session: session) }
            let input = MeetingWindowVideoInput()
            indicator.show(session: session, status: .starting, nearLimit: false, input: input, callWindow: call.source)
            XCTAssertNil(input.end)
            XCTAssertEqual(call.source.reason, resumes ? .windowNotFound : .paused)

            let byHand = MeetingWindowVideoInput(), other = MeetingWindowVideoIndicator()
            other.setPaused(true, session: session)
            if resumes { other.setPaused(false, session: session) }
            other.show(session: session, status: .starting, nearLimit: false, input: byHand)
            XCTAssertEqual(byHand.end?.0, .paused, "A resume never renews the consent for a chosen source")
        }
    }

    func testOnlyThePageOfTheCallIsInTheFileAndItsLastPictureStays() async throws {
        let call = try CallVideo(self, isPage: true)
        try await call.openPage(at: 1)
        XCTAssertEqual(call.source.reason, .windowHidden, "Nothing of the page is known to be safe yet")
        XCTAssertEqual(call.system.configurations.last?.sourceRect, Fixture.placedPage.area)
        try await call.show(.red, at: 2)
        try await call.checkPage(at: 2.1)
        try await call.checkPage(at: 2.4)
        XCTAssertNotEqual(call.states.last, .recording)
        try await call.checkPage(at: 2.6)
        try await call.wait { call.states.last == .recording }

        try await call.show(.blue, at: 3)
        call.world.pageReading = .elsewhere
        try await call.checkPage(at: 3.02)
        XCTAssertEqual(call.system.stops, 1)
        try call.system.send(CallVideo.Color.blue.rgb, at: 103.1)
        for second in 4...7 {
            try await call.checkPage(at: Double(second))
            try await call.tick(at: Double(second))
        }
        XCTAssertEqual(call.states.last, .waiting)
        XCTAssertEqual(call.system.opened.count, 1, "Another tab is not captured")

        call.world.pageReading = Fixture.shownPage
        try await call.openPage(at: 8)
        XCTAssertEqual(call.system.opened.count, 2)
        try await call.showPage(.green, at: 9)
        try await call.tick(at: 10)
        try await call.wait { call.states.last == .recording }
        try await call.tick(at: 11.5)
        let status = await call.finish(at: 12)
        XCTAssertEqual(status, .completed)
        let pictures = try await call.assertShown([.red, .green])
        XCTAssertEqual(try XCTUnwrap(MeetingWindowMovie.read(in: call.folder)).startSeconds, 2, accuracy: 0.01, "The time of the picture, not of its release")
        XCTAssertGreaterThan(try XCTUnwrap(pictures.last { $0.color == .red }).time, 4, "The last picture is repeated")
    }

    func testARepeatDoesNotOvertakeAPictureThatWaits() async throws {
        let call = try CallVideo(self, isPage: true)
        try await call.openPage(at: 1)
        try await call.showPage(.red, at: 2)
        try await call.wait { call.states.last == .recording }
        try await call.tick(at: 4)
        try await call.checkPage(at: 4)
        try await call.show(.green, at: 5)
        try await call.show(.blue, at: 5.3)
        call.input.offer(nil, at: call.time(5.4))
        try await call.checkPage(at: 5.3)
        try await call.checkPage(at: 5.55)
        call.input.offer(nil, at: call.time(5.6))
        // The encoder takes the green picture first. While it is busy, the next one is written with the following heartbeat.
        try await Task.sleep(for: .milliseconds(200))
        try await call.checkPage(at: 5.8)
        XCTAssertFalse(call.source.needsPageChecks)
        try await call.tick(at: 7)
        let status = await call.finish(at: 8)
        XCTAssertEqual(status, .completed)
        let shown = try await call.pictures()
        XCTAssertEqual(shown.last?.color, .blue)
        let last = try XCTUnwrap(shown.first { $0.color == .blue })
        XCTAssertEqual(last.time, 3.3, accuracy: 0.05, "It keeps its own time")
    }

    func testAPictureTakenJustBeforeARepeatIsNotLost() async throws {
        let call = try CallVideo(self, isPage: true)
        try await call.openPage(at: 1)
        try await call.showPage(.red, at: 2)
        try await call.wait { call.states.last == .recording }
        try await call.checkPage(at: 4)
        try await call.tick(at: 5)
        try call.system.send(CallVideo.Color.green.rgb, at: 104.96)
        try await call.checkPage(at: 5.2)
        try await call.checkPage(at: 5.5)
        try await call.tick(at: 7)
        let status = await call.finish(at: 8)
        XCTAssertEqual(status, .completed)
        try await call.assertShown([.red, .green])
    }

    func testAPauseAndTheEndDropWhatWaits() async throws {
        let call = try CallVideo(self, isPage: true)
        try await call.openPage(at: 1)
        try await call.showPage(.red, at: 2)
        try await call.wait { call.states.last == .recording }
        try await call.show(.blue, at: 4)
        XCTAssertTrue(call.source.needsPageChecks)
        call.pause(true, at: 4.1)
        XCTAssertFalse(call.source.needsPageChecks)
        for time in [4.3, 4.6, 5] { try await call.checkPage(at: time) }
        try await call.tick(at: 5)
        try await call.wait { call.states.last == .waiting }
        XCTAssertEqual(call.system.opened.count, 1)
        call.pause(false, at: 6)
        try await call.openPage(at: 6)
        try await call.showPage(.green, at: 7)
        try await call.tick(at: 8)
        try await call.wait { call.states.last == .recording }
        try await call.tick(at: 9.5)
        try await call.show(.blue, at: 10)
        try await call.checkPage(at: 10.1)
        let status = await call.finish(at: 10.2)
        XCTAssertEqual(status, .completed)
        try await call.checkPage(at: 10.6)
        try await call.assertShown([.red, .green])
    }

    func testAnotherPlaceOfThePageIsCapturedAnew() async throws {
        let call = try CallVideo(self, isPage: true)
        try await call.openPage(at: 1)
        try await call.showPage(.red, at: 2)
        try await call.wait { call.states.last == .recording }
        let lower = CGRect(x: 0, y: 143, width: 1400, height: 757)
        try await call.show(.blue, at: 4)
        call.world.pageReading = .shown(windowSize: Fixture.placedPage.windowSize, area: lower)
        try await call.openPage(at: 4.02)
        XCTAssertEqual(call.system.configurations.map(\.sourceRect), [Fixture.placedPage.area, lower])
        try await call.showPage(.green, at: 5)
        try await call.tick(at: 6)
        try await call.wait { call.states.last == .recording }
        try await call.tick(at: 7.5)
        let status = await call.finish(at: 8)
        XCTAssertEqual(status, .completed)
        try await call.assertShown([.red, .green])
    }

    func testAWindowSharedFromThePageTakesItsPlaceAndGivesItBackThroughTheChecks() async throws {
        let call = try CallVideo(self, isPage: true), area = CGRect(x: 300, y: 80, width: 1000, height: 700)
        try await call.openPage(at: 1)
        try await call.showPage(.red, at: 2)
        try await call.wait { call.states.last == .recording }
        try await call.show(.blue, at: 3.5)
        call.world.windows = [Fixture.sharingBar(), Fixture.sharedRow(area), Fixture.mark(at: area)]
        try await call.checkPage(at: 3.6)
        XCTAssertEqual(call.system.opened.count, 1, "The sharing is checked first")
        try await call.openPage(at: 3.85)
        XCTAssertEqual(call.system.opened.last, Fixture.shared)
        try await call.showPage(.green, at: 5)
        try await call.tick(at: 6)
        try await call.wait { call.states.last == .recording }
        try await call.tick(at: 7.5)

        try await call.show(.blue, at: 8)
        try await call.checkPage(at: 8.2)
        try await call.show(.blue, at: 8.3)
        call.world.windows = []
        try await call.checkPage(at: 8.45)
        XCTAssertEqual(call.system.opened.count, 2, "The page is checked first")
        XCTAssertEqual(call.system.stops, 2)
        try await call.openPage(at: 8.6)
        XCTAssertEqual(call.system.opened.last, Fixture.browserWindow)
        try await call.showPage(.red, at: 10)
        try await call.tick(at: 11)
        try await call.wait { call.states.last == .recording }
        try await call.tick(at: 12.5)
        let status = await call.finish(at: 13)
        XCTAssertEqual(status, .completed)
        try await call.assertShown([.red, .green, .red])
    }

    func testASharedTabIsRecordedOnlyWhileItIsOpen() async throws {
        let lines = LogLines(self), call = try CallVideo(self, isPage: true), page = Fixture.tab(element: 1), tab = Fixture.tab(), third = Fixture.tab(element: 6)
        call.world.open([(page, .absent)])
        try await call.openPage(at: 1)
        try await call.showPage(.red, at: 2)
        try await call.wait { call.states.last == .recording }
        call.world.open([(page, .absent)], picker: 50)
        try await call.checkPage(at: 4)
        call.world.pages = []
        call.world.open([(tab, .ofSharing)])
        try await call.show(.blue, at: 4.2)
        for time in [4.5, 4.75, 5, 5.3, 5.6, 5.9] { try await call.checkPage(at: time) }
        try await call.showPage(.green, at: 6.5)
        try await call.tick(at: 7.5)
        call.pause(true, at: 7.6)
        try await call.checkPage(at: 7.7)
        call.pause(false, at: 7.8)
        let opened = call.system.opened.count
        for time in [7.9, 8.2, 8.5, 8.8] { try await call.checkPage(at: time) }
        XCTAssertEqual(call.system.opened.count, opened + 1, "The tab goes on after a pause")
        try await call.showPage(.green, at: 9)
        try await call.tick(at: 10)
        try await call.wait { call.states.last == .recording }
        try await call.tick(at: 11)

        try await call.show(.blue, at: 11.2)
        call.world.open([(third, .other)])
        for time in [11.3, 11.6, 11.9, 12.2, 12.8] { try await call.checkPage(at: time) }
        try await call.tick(at: 13)
        call.world.open([(page, .ofSharing)])
        for time in [13.2, 13.5, 13.8, 14.1, 14.4, 14.7] { try await call.checkPage(at: time) }
        try await call.showPage(.red, at: 15)
        try await call.tick(at: 16)
        try await call.wait { call.states.last == .recording }
        try await call.tick(at: 17.5)
        let status = await call.finish(at: 18)
        XCTAssertEqual(status, .completed)
        let pictures = try await call.assertShown([.red, .green, .red])
        let green = try XCTUnwrap(pictures.firstIndex { $0.color == .green })
        let back = try XCTUnwrap(pictures[green...].first { $0.color == .red })
        XCTAssertGreaterThan(back.time, 12, "The last picture stays on a third tab")
        XCTAssertEqual(lines.all.filter { $0.message.contains("example.com") || $0.message.contains("AXWebArea") }.map(\.message), [])
    }

    func testAFailedCaptureDropsThePictureThatWaits() async throws {
        let call = try CallVideo(self, isPage: true)
        try await call.openPage(at: 1)
        try await call.showPage(.red, at: 2)
        try await call.wait { call.states.last == .recording }
        try await call.show(.blue, at: 4)
        try await call.checkPage(at: 4.2)
        XCTAssertTrue(call.source.needsPageChecks)
        call.system.end(NSError(domain: "Private", code: 5))
        XCTAssertEqual(call.source.reason, .failed)
        for time in [4.5, 4.8, 5.1] { try await call.checkPage(at: time) }
        try await call.tick(at: 7)
        try await call.openPage(at: 7.1)
        try await call.showPage(.green, at: 8)
        try await call.tick(at: 9)
        try await call.wait { call.states.last == .recording }
        try await call.tick(at: 10.5)
        let status = await call.finish(at: 11)
        XCTAssertEqual(status, .completed)
        let pictures = try await call.assertShown([.red, .green])
        XCTAssertGreaterThan(try XCTUnwrap(pictures.last { $0.color == .red }).time, 3, "The last picture stays through the failure")
    }

    func testAFailedCaptureOfAPageIsTriedAgainLater() async throws {
        let call = try CallVideo(self, isPage: true)
        try await call.openPage(at: 1)
        call.system.end(NSError(domain: "Private", code: 5))
        XCTAssertEqual(call.source.reason, .failed)
        XCTAssertFalse(call.source.needsPageChecks)
        for time in [2.0, 2.3, 2.6] { try await call.checkPage(at: time) }
        XCTAssertEqual(call.system.opened.count, 1)
        try await call.tick(at: 4)
        XCTAssertTrue(call.source.needsPageChecks)
        try await call.openPage(at: 4.1)
        XCTAssertEqual(call.system.opened.count, 2)
        await call.source.stop()
    }

    func testLogOfAPageNamesNothing() async throws {
        let lines = LogLines(self), recording = try Recording(self, isPage: true)
        let capture = try XCTUnwrap(try recording.begin())
        try await recording.wait { lines.all.contains { $0.message.contains("state=waiting") } }
        try await recording.search()
        await recording.settlePage()
        recording.world.pageReading = .elsewhere
        let before = recording.world.pageReads.count
        recording.world.watch.send(kAXTitleChangedNotification as String)
        await recording.settlePage(after: before)
        _ = await capture.finish()
        XCTAssertGreaterThan(recording.world.pageReads.count, 1)
        XCTAssertTrue(lines.all.contains { $0.message.contains("reason=windowHidden") })
        XCTAssertEqual(lines.all.filter { $0.message.contains("example.com") || $0.message.contains("/room") }.map(\.source), [])
    }

    func testPauseAndResumeOfARealMeetingReachItsCallWindow() async throws {
        let profile = try PichiMeetingGuestProfile()
        defer { profile.restore() }
        let directory = PichiMeetingUIFixtures.temporaryDirectory("MeetingCallWindowVideoTests")
        defer { try? FileManager.default.removeItem(at: directory) }
        let capture = PichiMeetingUIStubCapture(), microphone = PichiMeetingUICoordinators.microphoneTrack()
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        let coordinator = try PichiMeetingUICoordinators.make(store: MeetingSessionStore(rootDirectory: directory), capture: capture)
        let started = try await coordinator.startRecording(configuration: MeetingCaptureConfiguration(
            mode: .inRoom, title: "Pause", microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")
        ))
        let indicator = MeetingWindowVideoIndicator.shared, call = try CallVideo(self, isStarted: false), input = MeetingWindowVideoInput()
        indicator.show(session: started.id, status: .recording, nearLimit: false, input: input, callWindow: call.source)
        defer { indicator.show(session: started.id, status: .completed, nearLimit: false, input: nil) }
        coordinator.setPaused(true)
        XCTAssertEqual(call.source.reason, .paused)
        coordinator.setPaused(false)
        XCTAssertEqual(call.source.reason, .windowNotFound)
        XCTAssertNil(input.end)
        XCTAssertEqual(capture.pauses, [true, false])
        _ = try await coordinator.stopAndTranscribe()
    }

    func testARecordingOfACallGetsItsWindowByItself() async throws {
        let recording = try Recording(self)
        let capture = try XCTUnwrap(try recording.begin())
        recording.world.show(["Leave"])
        try await recording.search()
        XCTAssertEqual(recording.system.opened, [Fixture.window])
        try await recording.show(.red)
        let indicator = MeetingWindowVideoIndicator.shared
        XCTAssertFalse(indicator.needsAttention)
        let status = await capture.finish()
        XCTAssertEqual(status, .completed)
        XCTAssertFalse(indicator.needsAttention)
        XCTAssertEqual(indicator.message, Status.completed.message)
        let exists = await MeetingWindowMovie.exists(in: recording.directory)
        XCTAssertTrue(exists)
    }

    func testOneRecordingGetsTheCallWindowWhileTheSettingIsOff() async throws {
        let recording = try Recording(self)
        recording.isEnabled = false
        recording.configuration.recordsCallWindow = true
        let capture = try XCTUnwrap(try recording.begin())
        try await recording.wait { MeetingWindowVideoIndicator.shared.session == recording.session.id }
        _ = await capture.finish()
    }

    func testTheChoiceForTheNextRecordingIsUsedByOneRecording() async throws {
        let choice = MeetingNextVideoChoice.shared
        defer { choice.value = nil }
        let first = try Recording(self)
        choice.value = false
        XCTAssertNil(try first.begin())
        XCTAssertNil(choice.value)
        let next = try XCTUnwrap(try Recording(self).begin(), "The setting is on again")
        _ = await next.finish()

        let off = try Recording(self)
        off.isEnabled = false
        choice.value = true
        let chosen = try XCTUnwrap(try off.begin())
        _ = await chosen.finish()
        let last = try Recording(self)
        last.isEnabled = false
        XCTAssertNil(try last.begin())
    }

    func testTheReasonChangesWhileTheVideoWaits() async throws {
        let recording = try Recording(self), indicator = MeetingWindowVideoIndicator.shared
        let capture = try XCTUnwrap(try recording.begin())
        try await recording.wait { indicator.session == recording.session.id && indicator.status == .waiting }
        XCTAssertEqual(indicator.reason, .windowNotFound)
        recording.world.accessibilityTrusted = false
        try await recording.search(at: 0)
        try await recording.wait { indicator.reason == .accessibilityDenied }
        XCTAssertEqual(indicator.status, .waiting)
        recording.world.accessibilityTrusted = true
        recording.world.show(["Leave"])
        try await recording.search(at: 12)
        try await recording.wait { indicator.reason == .windowHidden }
        XCTAssertEqual(indicator.status, .waiting)
        _ = await capture.finish()
    }

    func testAVideoTurnedOffAfterItsFirstPictureSaysSoUntilTheMeetingEnds() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let recording = try Recording(self), indicator = MeetingWindowVideoIndicator.shared
        let capture = try XCTUnwrap(try recording.begin()), session = recording.session.id
        recording.world.show(["Leave"])
        try await recording.search()
        try await recording.show(.red)
        let compact = PichiMeetingUIHost(MeetingWindowVideoStatusView(session: session, compact: true), size: NSSize(width: 60, height: 40))
        let page = PichiMeetingUIHost(MeetingWindowVideoStatusView(session: session), size: NSSize(width: 700, height: 80))
        defer {
            compact.close()
            page.close()
        }
        func says(_ text: String) -> Bool { AccessibilityTree.texts(under: page.view).contains { $0.contains(text) } }
        await compact.settle(timeout: 3) { AccessibilityTree.element("meeting.video.compactStop", under: compact.view) != nil }
        AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.element("meeting.video.compactStop", under: compact.view), compact.dump()))
        let status = await capture.finish()
        XCTAssertEqual(status, .completed, "What was recorded is whole")
        await compact.settle(timeout: 3) { AccessibilityTree.element("meeting.video.attention", under: compact.view) != nil }
        XCTAssertNotNil(AccessibilityTree.element("meeting.video.attention", under: compact.view), compact.dump())
        XCTAssertNil(AccessibilityTree.element("meeting.video.compactStop", under: compact.view))
        await page.settle(timeout: 3) { says(MeetingCallVideoReason.turnedOff.message) }
        XCTAssertTrue(says(MeetingCallVideoReason.turnedOff.message), page.dump())
        XCTAssertFalse(says(Status.completed.message))
    }

    func testNoVideoStatusOrSearchWhenItIsSwitchedOffOrTheMeetingHasNoComputerAudio() async throws {
        let cases: [(String, (Recording) -> Void)] = [
            ("switched off", { $0.isEnabled = false }),
            ("turned off for this recording", { $0.configuration.recordsCallWindow = false }),
            ("in room", {
                $0.configuration.mode = .inRoom
                $0.configuration.applicationAudioScope = nil
            }),
        ]
        for (name, change) in cases {
            let recording = try Recording(self)
            change(recording)
            XCTAssertNil(try recording.begin(), name)
            await Task { @MainActor in }.value
            XCTAssertNotEqual(MeetingWindowVideoIndicator.shared.session, recording.session.id, name)
            XCTAssertNil(recording.service.pollingIntervalNanoseconds, name)
            XCTAssertEqual(recording.world.lookups, 0, name)
            XCTAssertEqual(recording.files, [], name)
        }
    }

    func testAProtectedMeetingOrAnUnknownProgramHasNoVideoAndSaysWhy() async throws {
        let cases: [(String, MeetingCallVideoReason, (Recording) -> Void)] = [
            ("encrypted", .protectedMeeting, { $0.configuration.requiresEncryptedPersistence = true }),
            ("cleaned", .protectedMeeting, { $0.configuration.piiRedactionEnabled = true }),
            ("masked", .protectedMeeting, { $0.configuration.maskSavedVoices = true }),
            ("not saved", .protectedMeeting, { $0.configuration.audioStorageMode = .memoryOnly }),
            ("unknown program", .unsupportedApplication, {
                $0.configuration.applicationAudioScope = .selectedApplication
                $0.configuration.application = Fixture.selection(Fixture.silent, processID: 42)
            }),
        ]
        let indicator = MeetingWindowVideoIndicator.shared
        for (name, reason, change) in cases {
            let recording = try Recording(self)
            change(recording)
            XCTAssertNil(try recording.begin(), name)
            try await recording.wait { indicator.session == recording.session.id }
            XCTAssertEqual(indicator.reason, reason, name)
            XCTAssertEqual(indicator.message, reason.message, name)
            XCTAssertTrue(indicator.needsAttention, name)
            XCTAssertFalse(indicator.active, name)
            XCTAssertNil(recording.service.pollingIntervalNanoseconds, name)
            XCTAssertEqual(recording.files, [], name)
        }
    }

    /// The chosen window belongs to an earlier profile, so its video is refused. The automatic one must not take its place.
    func testASourceChosenByHandIsNeverReplacedByTheCallWindow() async throws {
        let recording = try Recording(self)
        recording.world.show(["Leave"])
        recording.configuration.windowVideo = MeetingVideoWindow(
            id: 10,
            processID: 23,
            bundleID: "test",
            application: "App",
            title: "Target",
            generation: UUID()
        )
        XCTAssertNil(try recording.begin())
        let indicator = MeetingWindowVideoIndicator.shared
        try await recording.wait { indicator.session == recording.session.id }
        XCTAssertEqual(indicator.status, .restricted)
        XCTAssertNil(indicator.reason)
        XCTAssertNil(recording.service.pollingIntervalNanoseconds)
        XCTAssertEqual(recording.system.opened, [])
    }

    func testTheCallWindowHasItsOwnSettingsAndTheChosenSourcesKeepTheirs() async throws {
        let call = MeetingVideoEncoding.callWindow
        XCTAssertEqual([call.width, call.height, call.bitsPerSecond, Int(call.fps), call.keyFrameSeconds], [1920, 1080, 200_000, 5, 20])
        let settings = try PichiMeetingEnglishSpeechSettings.make()
        XCTAssertEqual(settings.meetingVideoQuality, .p720)
        for (quality, isScreen, expected) in [
            (MeetingVideoQuality.p720, false, [1280, 720, 170_000, 5, 3]), (.p1080, false, [1920, 1080, 400_000, 5, 3]),
            (.p720, true, [1280, 720, 650_000, 10, 3]), (.p1080, true, [1920, 1080, 1_400_000, 15, 3]),
        ] {
            let encoding = MeetingVideoEncoding(size: .init(width: 1920, height: 1080), quality: quality, screenRecording: isScreen)
            XCTAssertEqual([encoding.width, encoding.height, encoding.bitsPerSecond, Int(encoding.fps), encoding.keyFrameSeconds], expected)
        }

        for (encoding, longest) in [(call, 20.0), (MeetingVideoEncoding(size: .init(width: 1920, height: 1080), quality: .p1080), 3)] {
            let folder = PichiMeetingUIFixtures.temporaryDirectory("MeetingCallWindowVideoTests")
            defer { try? FileManager.default.removeItem(at: folder) }
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("tracks"), withIntermediateDirectories: true)
            let origin = CMTime(value: 100, timescale: 1)
            let writer = try MeetingWindowMovieWriter(directory: folder, origin: origin, encoding: encoding)
            let picture = try VideoFrames.buffer(CallVideo.Color.red.rgb, width: encoding.width, height: encoding.height)
            let encoder = try XCTUnwrap(Mirror(reflecting: writer).descendant("input") as? AVAssetWriterInput)
            for second in 0...44 {
                if second > 0 { try await Self.wait("the encoder") { encoder.isReadyForMoreMediaData } }
                try writer.append(second == 0 ? picture : nil, at: origin + CMTime(value: Int64(second), timescale: 1))
            }
            let status = await writer.finish(at: origin + CMTime(value: 45, timescale: 1), reason: .completed)
            XCTAssertEqual(status, .completed)
            let keys = try await Self.keyFrameTimes(MeetingWindowMovie.url(in: folder))
            let steps = zip(keys, keys.dropFirst()).map { $1 - $0 }
            XCTAssertEqual(keys.first, 0)
            XCTAssertLessThanOrEqual(try XCTUnwrap(steps.max()), longest + 0.01, "\(keys)")
            XCTAssertGreaterThan(try XCTUnwrap(steps.max()), longest / 2, "\(keys)")
        }
    }

    fileprivate static func wait(_ what: @autoclosure () -> String, line: UInt = #line, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for \(what())", line: line)
                throw Status.unavailable
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private static func keyFrameTimes(_ url: URL) async throws -> [Double] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: nil)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var times: [Double] = []
        while let sample = output.copyNextSampleBuffer() {
            guard sample.numSamples > 0 else { continue }
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
            if attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true { times.append(sample.presentationTimeStamp.seconds) }
        }
        return times
    }

    func testTheIndicatorGivesTheReasonAndTurnsTheVideoOff() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let indicator = MeetingWindowVideoIndicator.shared, session = UUID()
        let call = try CallVideo(self, isStarted: false), input = MeetingWindowVideoInput()
        let compact = PichiMeetingUIHost(MeetingWindowVideoStatusView(session: session, compact: true), size: NSSize(width: 60, height: 40))
        let page = PichiMeetingUIHost(MeetingWindowVideoStatusView(session: session), size: NSSize(width: 700, height: 80))
        defer {
            compact.close()
            page.close()
            indicator.show(session: session, status: .completed, nearLimit: false, input: nil)
        }
        func button() -> NSObject? { AccessibilityTree.element("meeting.video.compactStop", under: compact.view) }
        func says(_ text: String) -> Bool { AccessibilityTree.texts(under: page.view).contains { $0.contains(text) } }

        indicator.show(session: session, status: .waiting, nearLimit: false, input: input, callWindow: call.source)
        await compact.settle(timeout: 3) { button() != nil }
        XCTAssertNotNil(button(), compact.dump())
        XCTAssertTrue(compact.window.allowsToolTipsWhenApplicationIsInactive, "The call's app is the active one")
        await page.settle(timeout: 3) { says(MeetingCallVideoReason.windowNotFound.message) }
        XCTAssertTrue(says(MeetingCallVideoReason.windowNotFound.message), page.dump())
        XCTAssertNil(AccessibilityTree.element("meeting.video.acceptTitle", under: page.view), "There is no title to accept")

        call.source.setPaused(true)
        indicator.explain(session: session)
        XCTAssertEqual(indicator.message, MeetingCallVideoReason.paused.message)
        indicator.show(session: session, status: .recording, nearLimit: false, input: input, callWindow: call.source)
        XCTAssertEqual(indicator.message, Status.recording.message)

        AccessibilityTree.press(try XCTUnwrap(button()))
        await compact.settle(timeout: 3) { input.end != nil }
        XCTAssertEqual(input.end?.0, .completed)
        indicator.show(session: session, status: .unavailable, nearLimit: false, input: input, callWindow: call.source)
        XCTAssertEqual(indicator.message, MeetingCallVideoReason.turnedOff.message)
        await compact.settle(timeout: 3) { AccessibilityTree.element("meeting.video.attention", under: compact.view) != nil }
        XCTAssertNotNil(AccessibilityTree.element("meeting.video.attention", under: compact.view), compact.dump())

        indicator.show(session: UUID(), status: .waiting, nearLimit: false, input: nil)
        XCTAssertEqual(indicator.message, Status.waiting.message, "The reason does not pass to another recording")
        XCTAssertTrue(indicator.offersCurrentTitle)
    }
}

/// One recorded call from its first second. Times are seconds of the recording, which began at second 100 of the clock.
@MainActor
private final class CallVideo {
    enum Color: CaseIterable {
        case red, green, blue
        var rgb: VideoFrames.Color {
            switch self {
            case .red: (200, 40, 40)
            case .green: (40, 200, 40)
            case .blue: (40, 40, 200)
            }
        }
    }

    final nonisolated class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var time: CMTime
        init(_ time: CMTime) { self.time = time }
        var now: CMTime { self.lock.withLock { self.time } }
        func set(_ time: CMTime) { self.lock.withLock { self.time = time } }
    }

    final nonisolated class Reasons: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [MeetingCallVideoReason] = []
        var values: [MeetingCallVideoReason] { self.lock.withLock { self.stored } }
        func add(_ reason: MeetingCallVideoReason) { self.lock.withLock { self.stored.append(reason) } }
    }

    /// Counts the pictures and heartbeats that the loop has taken: it asks for the admission of each.
    final nonisolated class Loop: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var taken: Int { self.lock.withLock { self.count } }
        func take() -> Bool {
            self.lock.withLock { self.count += 1 }
            return true
        }
    }

    final nonisolated class Access: @unchecked Sendable {
        private let lock = NSLock()
        private var value = true
        var isAllowed: Bool {
            get { self.lock.withLock { self.value } }
            set { self.lock.withLock { self.value = newValue } }
        }
    }

    private static let origin = CMTime(value: 100, timescale: 1)
    let loop = Loop()
    let access = Access()
    let clock = Clock(CallVideo.origin)
    let world = VideoWindowTestWorld()
    let service = MeetingCallObservationService(automaticScheduling: false)
    let system: VideoTestSystem
    let input = MeetingWindowVideoInput()
    private let observed = ObservedPage()
    let reasons = Reasons()
    let folder: URL
    let source: MeetingCallWindowVideoSource
    private(set) var states: [MeetingWindowMovie.Status] = []
    private var capture: MeetingWindowVideoCapture?

    init(_ test: XCTestCase, isStarted: Bool = true, sharingFrameTitle: String? = nil, isPage: Bool = false, open: MeetingVideoCapture.Open? = nil) throws {
        self.system = .forCall(isPage: isPage)
        if isPage { self.world.showPage() }
        self.world.now = { [clock] in clock.now }
        self.world.sharingFrameTitle = sharingFrameTitle
        self.folder = PichiMeetingUIFixtures.temporaryDirectory("MeetingCallWindowVideoTests")
        let folder = self.folder
        test.addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("tracks"), withIntermediateDirectories: true)
        let sources = try self.world.sources(), service = self.service, observed = self.observed
        self.source = MeetingCallWindowVideoSource(
            makeObservation: {
                let observation = MeetingVideoWindowObservation(service: service, application: nil, sources: sources, onChange: $0)
                observed.observation = observation
                return observation
            },
            hasScreenAccess: { [access] in access.isAllowed },
            open: open ?? MeetingVideoSystemCapture.open(among: self.system.find, longestStart: 600),
            now: { [clock] in clock.now },
            onReason: { [reasons] in reasons.add($0) }
        )
        if isStarted { self.start() }
    }

    func start() {
        self.capture = MeetingWindowVideoCapture(
            input: self.input,
            directory: self.folder,
            origin: Self.origin,
            source: self.source,
            quality: { .p720 },
            admitted: { [loop] in loop.take() },
            storage: { false },
            now: { [clock] in clock.now },
            progress: { [weak self] state, _ in
                if self?.states.last != state { self?.states.append(state) }
            }
        )
    }

    func startSourceOnly() async { _ = try? await self.source.start(self.input, quality: .p720) }

    func time(_ seconds: Double) -> CMTime { Self.origin + CMTime(seconds: seconds, preferredTimescale: 1000) }

    func wait(_ condition: () -> Bool, line: UInt = #line) async throws {
        try await MeetingCallWindowVideoTests.wait("\(self.states), \(String(describing: self.source.reason))", line: line, until: condition)
    }

    func search(at seconds: Double) async throws {
        try await self.wait { self.service.pollingIntervalNanoseconds != nil }
        self.clock.set(self.time(seconds))
        self.service.pollOnce(at: seconds)
        await self.service.videoWindowPoll?.value
    }

    func checkPage(at seconds: Double) async throws {
        self.clock.set(self.time(seconds))
        self.service.pollOnce(at: seconds)
        await self.service.videoWindowPoll?.value
        await self.observed.settle()
    }

    func openPage(at seconds: Double) async throws {
        try await self.wait { self.service.pollingIntervalNanoseconds != nil }
        for time in [seconds, seconds + 0.25, seconds + 0.55] { try await self.checkPage(at: time) }
    }

    func showPage(_ color: Color, at seconds: Double) async throws {
        try await self.show(color, at: seconds)
        for time in [seconds + 0.3, seconds + 0.6] { try await self.checkPage(at: time) }
    }

    func show(_ color: Color, at seconds: Double) async throws {
        self.clock.set(self.time(seconds))
        try self.system.send(color.rgb, at: 100 + seconds)
    }

    func record(_ color: Color, at seconds: Double) async throws {
        self.world.show(["Leave"])
        try await self.search(at: seconds)
        try await self.show(color, at: seconds)
        try await self.wait { self.states.last == .recording }
    }

    /// One heartbeat of the loop. A picture may wait in its place, and only the next one shows that it is done.
    func tick(at seconds: Double) async throws {
        self.clock.set(self.time(seconds))
        for _ in 0..<3 {
            let taken = self.loop.taken
            self.input.offer(nil, at: self.time(seconds))
            try await self.wait { self.loop.taken > taken }
        }
    }

    func pause(_ isPaused: Bool, at seconds: Double) {
        self.clock.set(self.time(seconds))
        self.source.setPaused(isPaused)
    }

    func finish(at seconds: Double) async -> MeetingWindowMovie.Status? {
        self.clock.set(self.time(seconds))
        self.input.stop(.completed, at: self.time(seconds))
        return await self.capture?.finish()
    }

    func pictures() async throws -> [(time: Double, color: Color)] {
        let asset = AVURLAsset(url: MeetingWindowMovie.url(in: self.folder))
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let reader = try AVAssetReader(asset: asset)
        let format = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: format)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var pictures: [(time: Double, color: Color)] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let image = sample.imageBuffer else { continue }
            CVPixelBufferLockBaseAddress(image, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(image)).assumingMemoryBound(to: UInt8.self)
            let pixel = base + CVPixelBufferGetHeight(image) / 2 * CVPixelBufferGetBytesPerRow(image) + CVPixelBufferGetWidth(image) / 2 * 4
            let strongest = [(pixel[2], Color.red), (pixel[1], .green), (pixel[0], .blue)].max { $0.0 < $1.0 }
            pictures.append((sample.presentationTimeStamp.seconds, try XCTUnwrap(strongest).1))
        }
        XCTAssertEqual(reader.status, .completed)
        return pictures
    }

    @discardableResult
    func assertShown(_ colors: [Color], line: UInt = #line) async throws -> [(time: Double, color: Color)] {
        let pictures = try await self.pictures()
        var shown: [Color] = []
        for picture in pictures where shown.last != picture.color { shown.append(picture.color) }
        XCTAssertEqual(shown, colors, "\(pictures)", line: line)
        return pictures
    }
}

/// The checks of a page that begin beside the schedule.
@MainActor
private final class ObservedPage {
    weak var observation: MeetingVideoWindowObservation?

    func settle() async {
        for _ in 0..<20 {
            await Task.yield()
            for check in self.observation?.pageChecks ?? [] { await check.value }
        }
    }
}

private extension VideoTestSystem {
    nonisolated static func forCall(isPage: Bool) -> VideoTestSystem {
        if isPage { return .init(windows: [MeetingVideoWindowFixture.browserWindow, MeetingVideoWindowFixture.shared], size: MeetingVideoWindowFixture.placedPage.windowSize) }
        return .init(
            windows: [MeetingVideoWindowFixture.window, MeetingVideoWindowFixture.shared],
            displays: [1],
            programs: [MeetingVideoWindowFixture.callProgram]
        )
    }
}

private final nonisolated class LogLines: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [(source: String, message: String)] = []
    var all: [(source: String, message: String)] { self.lock.withLock { self.stored } }

    init(_ test: XCTestCase) {
        DebugLogger.setTestLogObserver { [weak self] message, _, source, _ in
            guard let self else { return }
            self.lock.withLock { self.stored.append((source, message)) }
        }
        test.addTeardownBlock { DebugLogger.setTestLogObserver(nil) }
    }
}

/// Captures that say only what the test tells them to say.
private final nonisolated class Captures: @unchecked Sendable {
    private final class Stream: MeetingVideoCaptureStream {
        private let onStop: @Sendable () -> Void
        init(onStop: @escaping @Sendable () -> Void) { self.onStop = onStop }
        func stop() { self.onStop() }
    }

    private let lock = NSLock()
    private var opened: [(source: MeetingVideoSource, report: @Sendable (MeetingVideoCaptureEvent) -> Void)] = []
    private var stops: [Int] = []
    var reports: [@Sendable (MeetingVideoCaptureEvent) -> Void] { self.lock.withLock { self.opened.map(\.report) } }
    var sources: [MeetingVideoSource] { self.lock.withLock { self.opened.map(\.source) } }
    /// The numbers of the captures that were stopped, in the order of the stops.
    var stopped: [Int] { self.lock.withLock { self.stops } }
    var open: MeetingVideoCapture.Open {
        { source, report in
            let index = self.lock.withLock {
                self.opened.append((source, report))
                return self.opened.count - 1
            }
            return Stream { self.lock.withLock { self.stops.append(index) } }
        }
    }
}

/// The place where a recording decides about its video, with the storage of a guest's own meeting.
@MainActor
private final class Recording {
    /// Real time, because the loop of a recording has no other. The source's waits stand still while it is held.
    final nonisolated class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var held: CMTime?
        var now: CMTime { self.lock.withLock { self.held } ?? CMClockGetTime(CMClockGetHostTimeClock()) }
        func hold() { self.lock.withLock { self.held = CMClockGetTime(CMClockGetHostTimeClock()) } }
        func advance(by seconds: Int64) { self.lock.withLock { self.held = self.held.map { $0 + CMTime(value: seconds, timescale: 1) } } }
        func release() { self.lock.withLock { self.held = nil } }
    }

    let clock = Clock()
    let world = VideoWindowTestWorld()
    let service = MeetingCallObservationService(automaticScheduling: false)
    let system: VideoTestSystem
    var isEnabled = true
    var configuration = MeetingCaptureConfiguration(
        mode: .onlineCall,
        title: "Call",
        applicationAudioScope: .systemAudio,
        microphone: .init(captureDeviceID: "mic", displayName: "Synthetic")
    )
    private(set) var session: MeetingSession

    init(_ test: XCTestCase, isPage: Bool = false) throws {
        self.system = .forCall(isPage: isPage)
        if isPage { self.world.showPage() }
        self.world.now = { [clock] in clock.now }
        // The space check follows no symbolic link, and the temporary folder is behind one.
        let physical = try XCTUnwrap(realpath(PichiMeetingUIFixtures.temporaryDirectory("MeetingCallWindowVideoTests").path, nil))
        defer { free(physical) }
        let root = URL(fileURLWithPath: String(cString: physical), isDirectory: true)
        let previous = PrivateProfileStorage.current, wasAdmitted = PrivateProfileStorage.acceptsNewWork
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root))
        self.session = MeetingSession(configuration: self.configuration, timebase: PichiMeetingUIFixtures.timebase)
        test.addTeardownBlock { @MainActor in
            PrivateProfileStorage.select(previous)
            if !wasAdmitted { PrivateProfileStorage.closeAdmission() }
            try? FileManager.default.removeItem(at: root)
        }
    }

    var directory: URL {
        PrivateProfileStorage.current.directory("Meetings").appendingPathComponent(self.session.id.uuidString, isDirectory: true)
    }

    var files: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: self.directory.appendingPathComponent("tracks").path)) ?? []
    }

    func search(at seconds: Double = 0) async throws {
        try await self.wait { self.service.pollingIntervalNanoseconds != nil }
        self.service.pollOnce(at: seconds)
        await self.service.videoWindowPoll?.value
    }

    func settlePage(after count: Int = 0) async {
        for _ in 0..<1000 where self.world.pageReads.count <= count { await Task.yield() }
    }

    func show(_ color: CallVideo.Color) async throws {
        try self.system.send(color.rgb, at: CMClockGetTime(CMClockGetHostTimeClock()).seconds + 0.01)
        try await self.wait { MeetingWindowVideoIndicator.shared.session == self.session.id && MeetingWindowVideoIndicator.shared.status == .recording }
    }

    /// The meeting itself, with the sound of the computer and a microphone.
    func meeting() throws -> (coordinator: MeetingSessionCoordinator, capture: PichiMeetingUIStubCapture) {
        let capture = PichiMeetingUIStubCapture(), microphone = PichiMeetingUICoordinators.microphoneTrack()
        var computer = PichiMeetingUICoordinators.microphoneTrack()
        computer.kind = .applicationAudio
        computer.sourceIdentifier = "system-audio"
        computer.chunks[0].relativeFilePath = "tracks/application/chunk_0.caf"
        capture.startResult = MeetingCaptureStartResult(tracks: [computer, microphone], firstPresentationTime: nil)
        capture.stopResult = MeetingCaptureStopResult(tracks: [computer, microphone], stoppedAt: Date())
        let store = MeetingSessionStore(rootDirectory: PrivateProfileStorage.current.directory("Meetings"))
        return (try PichiMeetingUICoordinators.make(store: store, capture: capture), capture)
    }

    func begin(_ session: MeetingSession? = nil) throws -> MeetingWindowVideoCapture? {
        if let session {
            self.session = session
            self.session.profileOwnership = session.profileOwnership ?? MeetingProfileOwnership(profile: PrivateProfileStorage.current)
        } else {
            self.session = MeetingSession(configuration: self.configuration, timebase: PichiMeetingUIFixtures.timebase)
            self.session.profileOwnership = MeetingProfileOwnership(profile: PrivateProfileStorage.current)
        }
        try FileManager.default.createDirectory(at: self.directory.appendingPathComponent("tracks"), withIntermediateDirectories: true)
        let isEnabled = self.isEnabled, service = self.service, clock = self.clock
        return MeetingWindowVideoCapture.begin(
            session: self.session,
            configuration: self.configuration,
            directory: self.directory,
            origin: CMClockGetTime(CMClockGetHostTimeClock()),
            callVideo: .init(
                isEnabled: { isEnabled },
                windows: try self.world.sources(),
                service: { service },
                hasScreenAccess: { true },
                open: MeetingVideoSystemCapture.open(among: self.system.find, longestStart: 600),
                now: { clock.now }
            )
        )
    }

    func wait(_ condition: () -> Bool, line: UInt = #line) async throws {
        try await MeetingCallWindowVideoTests.wait(
            "\(MeetingWindowVideoIndicator.shared.status), \(String(describing: MeetingWindowVideoIndicator.shared.reason))",
            line: line,
            until: condition
        )
    }
}
