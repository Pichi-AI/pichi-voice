import Combine
import CoreMedia
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

@MainActor
final class MeetingVideoRecorderTests: XCTestCase {
    private typealias Fixture = MeetingVideoWindowFixture

    // MARK: - When there is a video

    func testSwitchedOffNothingIsCreated() async throws {
        let call = try VideoCall(self, isEnabled: false)
        call.begin()
        await call.settle()
        await call.advance(by: 120)
        XCTAssertEqual(call.recorder.status, .off)
        XCTAssertEqual(call.observedApplications.count, 0)
        XCTAssertEqual(call.lookups, 0)
        XCTAssertEqual(call.capture.count, 0)
        XCTAssertEqual(call.encoder.count, 0)
        XCTAssertEqual(call.clock.queues.count, 0)
        XCTAssertEqual(call.clock.scheduled, 0)
        XCTAssertEqual(try call.files(), [])
        call.end()
        XCTAssertEqual(call.recorder.status, .off)
    }

    func testEveryStateOfTheMeeting() async throws {
        let failure = MeetingSessionFailure(id: UUID(), occurredAt: Date(), domain: .capture, code: "", message: "", recoverable: true)
        let ends: [(MeetingSessionID) -> MeetingCoordinatorState] = [
            { .stopping($0) }, { .processing($0, .pending) }, { .completed($0) }, { .interrupted($0) }, { .failed($0, failure) }, { _ in .idle },
        ]
        for makeEnd in ends {
            let call = try VideoCall(self)
            let id = call.session.id
            call.recorder.stateChanged(.preparing(id), session: call.session, isPaused: false)
            await call.settle()
            XCTAssertEqual(call.recorder.status, .off)
            XCTAssertEqual(call.lookups, 0)

            call.recorder.stateChanged(.recordingDegraded(id), session: call.session, isPaused: false)
            await call.findWindow()
            XCTAssertEqual(call.recorder.status, .recording)
            for state in [MeetingCoordinatorState.recording(id), .recordingDegraded(id), .recording(id)] {
                call.recorder.stateChanged(state, session: call.session, isPaused: false)
                await call.settle()
            }
            XCTAssertEqual(call.capture.count, 1)
            XCTAssertEqual(call.observedApplications.count, 1)
            XCTAssertEqual(call.recorder.status, .recording)

            call.recorder.stateChanged(makeEnd(id), session: call.session, isPaused: false)
            XCTAssertEqual(call.recorder.status, .off)
            await self.fulfillment(of: [call.capture.stopped(0)], timeout: 5)
            await call.settle()
            XCTAssertNil(call.service.pollingIntervalNanoseconds)
            XCTAssertEqual(call.clock.pending, 0)
        }
    }

    func testProtectedAndRoomMeetingsHaveNoVideo() async throws {
        let cases: [(MeetingVideoAbsence, (inout MeetingSession) -> Void)] = [
            (.protectedMeeting, { $0.requiresEncryptedPersistence = true }),
            (.protectedMeeting, { $0.audioStorageMode = .memoryOnly }),
            (.protectedMeeting, { $0.piiRedactionEnabled = true }),
            (.noComputerAudio, { $0.mode = .inRoom }),
        ]
        for (absence, change) in cases {
            let call = try VideoCall(self)
            change(&call.session)
            call.begin()
            await call.settle()
            XCTAssertEqual(call.recorder.status, .unavailable(absence))
            XCTAssertEqual(call.lookups, 0)
            XCTAssertEqual(call.observedApplications.count, 0)
            XCTAssertEqual(call.clock.scheduled, 0)
        }
    }

    func testOnlyAKnownProgramOrAllOfThemAreSearched() async throws {
        let chosen = try VideoCall(self)
        chosen.begin()
        await chosen.settle()
        XCTAssertEqual(chosen.observedApplications, [chosen.session.capturedApplication])

        let all = try VideoCall(self)
        all.session.capturedApplication = nil
        all.session.applicationAudioScope = .systemAudio
        all.begin()
        await all.findWindow()
        XCTAssertEqual(all.observedApplications, [nil])
        XCTAssertEqual(all.recorder.status, .recording)

        let unknown = try VideoCall(self)
        unknown.session.capturedApplication = nil
        unknown.begin()
        await unknown.settle()
        XCTAssertEqual(unknown.observedApplications.count, 0)
        XCTAssertEqual(unknown.recorder.status, .unavailable(.windowNotFound))
    }

    func testMissingAccessIsNamed() async throws {
        let screen = try VideoCall(self, hasScreenAccess: false)
        screen.begin()
        await screen.settle()
        XCTAssertEqual(screen.recorder.status, .unavailable(.screenAccessDenied))
        XCTAssertEqual(screen.observedApplications.count, 0)

        let accessibility = try VideoCall(self)
        accessibility.world.accessibilityTrusted = false
        accessibility.begin()
        await accessibility.findWindow()
        XCTAssertEqual(accessibility.recorder.status, .unavailable(.accessibilityDenied))
        XCTAssertEqual(accessibility.capture.count, 0)
        accessibility.world.accessibilityTrusted = true
        await accessibility.poll()
        XCTAssertEqual(accessibility.recorder.status, .recording)
        XCTAssertEqual(accessibility.capture.sources, [.window(Fixture.window)])
    }

    func testSystemCaptureIsRecordedAndStoppedWithTheMeeting() async throws {
        let system = VideoTestSystem(windows: [Fixture.window]), stopped = self.expectation(description: "stopped")
        system.onStop = { stopped.fulfill() }
        let call = try VideoCall(self, openCapture: MeetingVideoSystemCapture.open(among: system.find))
        call.begin()
        await call.findWindow()
        XCTAssertEqual(call.recorder.status, .recording)
        for (index, second) in [(0, 0.1), (1, 1.0)] {
            let gray = UInt8(20 + 30 * index)
            await call.advance(to: second)
            try system.send((gray, gray, gray), at: call.time(second).seconds)
            await call.settle()
        }
        await call.advance(to: 3)
        call.end()
        await self.fulfillment(of: [stopped], timeout: 5)
        await call.settle()
        let shown = try await call.shown()
        XCTAssertEqual(shown.pictures, [0, 1])
        XCTAssertEqual(system.starts, 1)
    }

    func testWindowThatTheSystemDoesNotHaveIsAskedForAgain() async throws {
        let system = VideoTestSystem(windows: [])
        let call = try VideoCall(self, openCapture: MeetingVideoSystemCapture.open(among: system.find))
        call.begin()
        await call.findWindow()
        XCTAssertEqual(call.recorder.status, .unavailable(.failed))
        XCTAssertEqual(system.starts, 0)
        XCTAssertEqual(try call.files(), [])
        system.show([Fixture.window])
        await call.advance(to: 3)
        XCTAssertEqual(system.starts, 1)
        call.end()
        await call.settle()
    }

    func testMissingFolderCreatesNothing() async throws {
        let call = try VideoCall(self)
        call.folder = nil
        call.begin()
        await call.findWindow()
        XCTAssertEqual(call.recorder.status, .unavailable(.failedForGood))
        XCTAssertEqual(call.observedApplications.count, 0)
    }

    // MARK: - Pictures

    func testFileHasThePicturesOfTheCallAndNoneOfThePause() async throws {
        let call = try VideoCall(self)
        call.begin()
        await call.findWindow()
        await call.show(0, at: 0.1)
        await call.show(1, at: 1)
        await call.advance(to: 1.9)
        await call.show(5, at: 1.9)
        call.pause(at: 2)
        let before = call.capture.count
        await call.show(5, at: 2.4)
        await call.settle()
        await self.fulfillment(of: [call.capture.stopped(0)], timeout: 5)
        XCTAssertEqual(call.recorder.status, .recording)
        XCTAssertEqual(call.clock.pending, 0)
        XCTAssertEqual(call.capture.livePictures, 0)
        let scheduled = call.clock.scheduled
        await call.advance(to: 60)
        XCTAssertEqual(call.clock.scheduled, scheduled)
        XCTAssertEqual(call.capture.count, before)

        call.resume(at: 60)
        await call.settle()
        XCTAssertEqual(call.capture.count, 2)
        await call.show(6, at: 59.9, capture: 0)
        await call.show(2, at: 30, arriving: 60.1)
        await call.show(3, at: 61)
        await call.advance(to: 63)
        call.end()
        await call.settle()

        let shown = try await call.shown()
        XCTAssertEqual(shown.pictures, [0, 1, 2, 3])
        XCTAssertEqual(shown.seconds, [0.5, 1, 60.5, 61])
        XCTAssertEqual(try call.gaps(), ["paused 2.0"])
        XCTAssertEqual(try call.timeline().events.last.map(call.second), 63)
    }

    func testPauseHoldsBackPicturesWhileTheQueueIsBusy() async throws {
        let call = try VideoCall(self)
        call.begin()
        await call.findWindow()
        await call.show(0, at: 0.1)
        await call.show(1, at: 0.9)
        await call.show(2, at: 1.2)
        let release = call.holdQueue()
        XCTAssertTrue(call.clock.fireNext(before: call.time(1.4)))
        call.capture.send(3, at: call.time(1.4))
        call.pause(at: 1.41)
        call.clock.set(call.time(5))
        release()
        await call.settle()
        call.end()
        await call.settle()
        let shown = try await call.shown()
        XCTAssertEqual(shown.pictures, [0])
    }

    func testPictureStillInTheEncoderIsWrittenBeforeThePause() async throws {
        let call = try VideoCall(self)
        call.begin()
        await call.findWindow()
        call.encoder.answerOnlyWhenFinishing()
        await call.show(0, at: 0.1)
        await call.advance(to: 0.7)
        XCTAssertEqual(try call.files(), [])
        call.pause(at: 0.8)
        await call.settle()
        let shown = try await call.shown()
        XCTAssertEqual(shown.pictures, [0])
        XCTAssertEqual(try call.gaps(), ["paused 0.8"])
    }

    func testMinimizedWindowIsStillRecordedWithoutAnyWork() async throws {
        let call = try VideoCall(self)
        call.begin()
        await call.findWindow()
        await call.show(0, at: 0.1)
        await call.advance(to: 3)
        XCTAssertEqual(call.clock.pending, 0)
        let scheduled = call.clock.scheduled, sessions = call.encoder.count, writes = call.disk.count, spaceReads = call.disk.spaceReads
        await call.advance(to: 1800)
        await call.poll()
        XCTAssertEqual(call.recorder.status, .recording)
        XCTAssertEqual(call.capture.count, 1)
        XCTAssertEqual(call.clock.scheduled, scheduled)
        XCTAssertEqual(call.encoder.count, sessions)
        XCTAssertEqual(call.disk.count, writes)
        XCTAssertEqual(call.disk.spaceReads, spaceReads)

        await call.show(1, at: 1800)
        await call.advance(to: 1802)
        call.end()
        await call.settle()
        let shown = try await call.shown()
        XCTAssertEqual(shown.pictures, [0, 1])
        XCTAssertEqual(shown.seconds, [0.5, 1800])
        XCTAssertEqual(try call.gaps(), [])
    }

    func testStillPictureReachesTheDiskWithOneCall() async throws {
        let call = try VideoCall(self)
        call.begin()
        await call.findWindow()
        XCTAssertEqual(call.clock.scheduled, 0)
        await call.show(0, at: 0.1)
        XCTAssertEqual(call.clock.pending, 1)
        await call.advance(to: 0.6)
        XCTAssertEqual(call.clock.pending, 1)
        XCTAssertEqual(try call.timeline().events.count, 0)
        await call.advance(to: 1.6)
        XCTAssertEqual(try call.timeline().events.map(\.kind), [.fragment])
        XCTAssertEqual(call.clock.scheduled, 2)
        XCTAssertEqual(call.clock.pending, 0)
        let shown = try await call.shown()
        XCTAssertEqual(shown.pictures, [0])
    }

    func testStillPictureThatTheEncoderLeftOutIsRepeated() async throws {
        let call = try VideoCall(self)
        call.begin()
        await call.findWindow()
        call.encoder.leaveOut(2)
        await call.show(0, at: 0.1)
        await call.advance(to: 20)
        XCTAssertEqual(call.clock.pending, 0)
        call.encoder.leaveOut(1)
        await call.show(1, at: 20)
        await call.advance(to: 20.6)
        call.pause(at: 20.7)
        await call.settle()
        await call.advance(to: 40)
        call.resume(at: 40)
        await call.settle()
        await call.advance(to: 60)
        call.end()
        await call.settle()
        let shown = try await call.shown()
        XCTAssertEqual(shown.pictures, [0], "A picture from before the pause is not repeated after it")
    }

    func testStillPictureWaitsForADiskThatRefuses() async throws {
        let call = try VideoCall(self)
        call.begin()
        await call.findWindow()
        let log = VideoTestLines.ofTheVideo(self)
        call.disk.refuse(true)
        await call.show(0, at: 0.1)
        await call.advance(to: 5)
        XCTAssertEqual(call.recorder.status, .recording, "Nothing is lost yet")
        XCTAssertEqual(log.all, [])
        await call.advance(to: 60)
        XCTAssertEqual(call.recorder.status, .unavailable(.failed))
        XCTAssertLessThan(call.clock.scheduled, 10, "The disk is asked less and less often")
        XCTAssertEqual(call.clock.pending, 1)
        call.disk.refuse(false)
        await call.advance(to: 125)
        XCTAssertEqual(call.recorder.status, .recording)
        XCTAssertEqual(call.clock.pending, 0)
        XCTAssertEqual(call.capture.count, 1)
        XCTAssertEqual(log.all, [
            "Meeting video failure area=disk code=\(ENOSPC)",
            "Meeting video recording=false absence=failed",
            "Meeting video recording=true absence=none",
        ])
        let shown = try await call.shown()
        XCTAssertEqual(shown.pictures, [0])
    }

    func testPauseThatWritesEverythingEndsTheErrorOfTheDisk() async throws {
        let call = try VideoCall(self)
        call.begin()
        await call.findWindow()
        call.disk.refuse(true)
        await call.show(0, at: 0.1)
        await call.advance(to: 20)
        XCTAssertEqual(call.recorder.status, .unavailable(.failed))
        call.disk.refuse(false)
        call.pause(at: 20)
        await call.settle()
        XCTAssertEqual(call.recorder.status, .recording)
        XCTAssertEqual(call.clock.pending, 0)
        XCTAssertEqual(try call.gaps(), ["paused 20.0"])
        call.resume(at: 30)
        await call.settle()
        XCTAssertEqual(call.recorder.status, .recording)
    }

    func testPauseDoesNotEndTheErrorOfTheCapture() async throws {
        let call = try VideoCall(self)
        call.begin()
        await call.findWindow()
        call.disk.refuse(true)
        await call.show(0, at: 0.1)
        await call.advance(to: 20)
        call.capture.fail(-3805)
        await call.advance(to: 23)
        XCTAssertEqual(call.capture.count, 2)
        call.disk.refuse(false)
        call.pause(at: 23)
        await call.settle()
        XCTAssertEqual(call.recorder.status, .unavailable(.failed), "No picture since the failure")
    }

    func testDiskThatRefusesThePauseIsAskedAgainUntilItHasEverything() async throws {
        let call = try VideoCall(self)
        call.begin()
        await call.findWindow()
        await call.show(0, at: 0.1)
        await call.advance(to: 1)
        call.disk.refuse(true)
        call.pause(at: 1)
        await call.settle()
        XCTAssertEqual(call.recorder.status, .recording, "Nothing is lost yet")
        XCTAssertEqual(call.clock.pending, 1)
        let scheduled = call.clock.scheduled
        await call.advance(to: 62)
        XCTAssertEqual(call.recorder.status, .unavailable(.failed))
        XCTAssertEqual(call.clock.scheduled, scheduled + 4, "After 2, 4, 8, 16 and 32 seconds")
        XCTAssertEqual(try call.timeline().events, [])
        call.disk.refuse(false)
        await call.advance(to: 63)
        XCTAssertEqual(call.recorder.status, .recording)
        XCTAssertEqual(call.clock.pending, 0)
        XCTAssertEqual(try call.timeline().events.map(\.kind), [.fragment, .gap])
        XCTAssertEqual(try call.gaps(), ["paused 1.0"])
        let writes = call.disk.count
        await call.advance(to: 600)
        XCTAssertEqual(call.disk.count, writes)
        XCTAssertEqual(call.capture.count, 1)
        let shown = try await call.shown()
        XCTAssertEqual(shown.pictures, [0])
    }

    func testDiskThatRefusesWithoutAWindowDoesNotReplaceTheReason() async throws {
        let call = try VideoCall(self)
        call.begin()
        await call.findWindow()
        await call.show(0, at: 0.1)
        await call.advance(to: 1)
        call.disk.refuse(true)
        call.world.windowExists = false
        await call.poll()
        XCTAssertEqual(call.recorder.status, .unavailable(.windowNotFound))
        XCTAssertEqual(call.clock.pending, 1)
        await call.advance(to: 40)
        XCTAssertEqual(call.recorder.status, .unavailable(.windowNotFound))
        call.disk.refuse(false)
        await call.advance(to: 80)
        XCTAssertEqual(call.recorder.status, .unavailable(.windowNotFound))
        XCTAssertEqual(call.clock.pending, 0)
        XCTAssertEqual(try call.gaps(), ["sourceUnavailable 1.0"])
    }

    func testShortRefusalOfTheDiskIsNotShown() async throws {
        let call = try VideoCall(self)
        call.begin()
        await call.findWindow()
        var changes = 0
        let observer = call.recorder.objectWillChange.sink { changes += 1 }
        defer { observer.cancel() }
        for index in 0..<50 {
            if index == 10 { call.disk.refuse(true) }
            if index == 25 { call.disk.refuse(false) }
            await call.show(index / 10, at: 1 + Double(index) / 5)
        }
        await call.advance(to: 13)
        call.end()
        XCTAssertEqual(changes, 1, "Only the end")
        await call.settle()
        let shown = try await call.shown()
        XCTAssertEqual(shown.pictures, (0..<50).map { $0 / 10 })
        XCTAssertEqual(try call.gaps(), [])
    }

    func testLostPicturesAreShownAtOnceUntilOneIsWritten() async throws {
        let call = try VideoCall(self)
        call.begin()
        await call.findWindow()
        call.encoder.enlarge(to: 3 * 1024 * 1024)
        call.disk.refuse(true)
        for index in 0..<4 { await call.show(index, at: 0.5 + Double(index) / 5) }
        XCTAssertEqual(call.recorder.status, .recording)
        await call.advance(to: 1.6)
        XCTAssertEqual(call.recorder.status, .unavailable(.failed), "The memory has no room for the third one")

        call.world.windowExists = false
        await call.poll()
        XCTAssertEqual(call.recorder.status, .unavailable(.windowNotFound))
        call.world.windowExists = true
        await call.poll()
        XCTAssertEqual(call.capture.count, 2)
        XCTAssertEqual(call.recorder.status, .unavailable(.failed), "A found window does not help the disk")

        call.disk.refuse(false)
        call.encoder.enlarge(to: 0)
        await call.show(4, at: 3)
        await call.advance(to: 3.6)
        XCTAssertEqual(call.recorder.status, .recording)
        call.end()
        await call.settle()
        XCTAssertEqual(try call.gaps().first?.hasPrefix("diskBehind"), true)
    }

    func testOneFileFollowsTheCallTheScreenAndTheWindow() async throws {
        let call = try VideoCall(self, sharingFrameTitle: Fixture.frameTitle), area = CGRect(x: 300, y: 80, width: 1000, height: 700)
        call.begin()
        await call.findWindow()
        let steps: [() -> Void] = [
            { call.share([Fixture.frame()]) },
            { call.share(nil) },
            { call.share([Fixture.frame(area), Fixture.sharedRow(area)]) },
            { call.share(nil) },
        ]
        for (index, step) in steps.enumerated() {
            let start = Double(index) * 10
            await call.show(index, at: start + 0.1)
            await call.advance(to: start + 1.9)
            await call.show(7, at: start + 1.9)
            call.clock.set(call.time(start + 2))
            step()
            await call.poll()
            XCTAssertEqual(call.recorder.status, .recording)
            XCTAssertEqual(call.capture.count, index + 2)
            await self.fulfillment(of: [call.capture.stopped(index)], timeout: 5)
            await call.show(7, at: start + 2.1, capture: index)
            await call.advance(to: start + 10)
        }
        await call.show(4, at: 40.1)
        await call.advance(to: 42)
        call.end()
        await call.settle()

        let callWindow = MeetingVideoSource.window(Fixture.window)
        XCTAssertEqual(call.capture.sources, [callWindow, Fixture.display, callWindow, .window(Fixture.shared), callWindow])
        XCTAssertEqual(try call.files().filter { $0.hasSuffix(".mp4") }.count, 1)
        let shown = try await call.shown()
        XCTAssertEqual(shown.pictures, [0, 1, 2, 3, 4])
        XCTAssertEqual(try call.gaps(), [2, 12, 22, 32].map { "sourceUnavailable \($0).0" })
    }

    func testSharingThatBeganBeforeTheRecordingComesFirstInTheFile() async throws {
        let call = try VideoCall(self, sharingFrameTitle: Fixture.frameTitle)
        call.world.accessibilityOmitsHiddenWindow = true
        call.share([Fixture.frame()])
        call.begin()
        await call.findWindow()
        XCTAssertEqual(call.recorder.status, .recording)
        await call.show(0, at: 0.1)
        await call.poll()
        XCTAssertEqual(call.capture.sources, [Fixture.display])
        await call.advance(to: 1.9)
        call.clock.set(call.time(2))
        call.share(nil)
        await call.poll()
        XCTAssertEqual(call.recorder.status, .recording)
        XCTAssertEqual(call.capture.sources, [Fixture.display, .window(Fixture.window)])
        await self.fulfillment(of: [call.capture.stopped(0)], timeout: 5)
        await call.show(7, at: 2.1, capture: 0)
        await call.advance(to: 10)
        await call.show(1, at: 10.1)
        await call.advance(to: 12)
        call.end()
        await call.settle()

        XCTAssertEqual(try call.files().filter { $0.hasSuffix(".mp4") }.count, 1)
        let shown = try await call.shown()
        XCTAssertEqual(shown.pictures, [0, 1])
        XCTAssertEqual(try call.gaps(), ["sourceUnavailable 2.0"])
    }

    func testSharingThatBeginsOrEndsInAPauseIsKnownAfterIt() async throws {
        let call = try VideoCall(self, sharingFrameTitle: Fixture.frameTitle)
        call.begin()
        await call.findWindow()
        await call.show(0, at: 0.1)
        await call.advance(to: 1)
        for (index, rows) in [[Fixture.frame()], nil].enumerated() {
            let start = Double(index + 1) * 10
            await call.advance(to: start - 1)
            call.pause(at: start)
            await call.settle()
            call.share(rows)
            await call.poll()
            call.capture.send(7, at: call.time(start + 1))
            await call.advance(to: start + 5)
            XCTAssertEqual(call.capture.count, index + 1, "Nothing is captured in a pause")
            XCTAssertEqual(call.recorder.status, .recording)
            call.resume(at: start + 5)
            await call.settle()
            XCTAssertEqual(call.capture.count, index + 2)
            await call.show(index + 1, at: start + 5.1)
            await call.advance(to: start + 6)
        }
        call.end()
        await call.settle()
        XCTAssertEqual(call.capture.sources, [.window(Fixture.window), Fixture.display, .window(Fixture.window)])
        let shown = try await call.shown()
        XCTAssertEqual(shown.pictures, [0, 1, 2])
        XCTAssertEqual(try call.gaps(), ["paused 10.0", "paused 20.0"])
    }

    func testAMonitorThatIsGoneIsAskedForAgain() async throws {
        let system = VideoTestSystem(windows: [Fixture.window], displays: [2], programs: [Fixture.callProgram])
        let call = try VideoCall(self, openCapture: MeetingVideoSystemCapture.open(among: system.find), sharingFrameTitle: Fixture.frameTitle)
        call.begin()
        await call.findWindow()
        call.share([Fixture.frame()])
        await call.poll()
        XCTAssertEqual(call.recorder.status, .unavailable(.failed))
        XCTAssertEqual(call.clock.pending, 1)
        await call.advance(to: 1.9)
        system.show(displays: [1, 2])
        XCTAssertEqual(system.openedDisplays, [])
        await call.advance(to: 2)
        await call.settle()
        XCTAssertEqual(system.openedDisplays, [1])
        XCTAssertEqual(system.opened, [Fixture.window])
        call.end()
        await call.settle()
    }

    func testLostWindowDropsWhatWaitsAndAFoundOneGoesOn() async throws {
        let call = try VideoCall(self)
        call.begin()
        await call.findWindow()
        await call.show(0, at: 0.1)
        await call.advance(to: 1.9)
        await call.show(5, at: 1.9)
        call.clock.set(call.time(2))
        call.world.windowExists = false
        await call.poll()
        await self.fulfillment(of: [call.capture.stopped(0)], timeout: 5)
        XCTAssertEqual(call.recorder.status, .unavailable(.windowNotFound))
        XCTAssertEqual(call.clock.pending, 0)

        call.world.windowExists = true
        await call.advance(to: 10)
        await call.poll()
        XCTAssertEqual(call.recorder.status, .recording)
        await call.show(1, at: 10.1)
        await call.advance(to: 12)
        call.end()
        await call.settle()
        let shown = try await call.shown()
        XCTAssertEqual(shown.pictures, [0, 1])
        XCTAssertEqual(try call.gaps(), ["sourceUnavailable 2.0"])
    }

    // MARK: - Failures

    func testFailedCaptureIsTriedAgainLessAndLessOften() async throws {
        let call = try VideoCall(self)
        call.begin()
        await call.findWindow()
        var expected = 1.0, at = 1.0
        await call.advance(to: at)
        for delay in [2.0, 4, 8, 16, 32, 60, 60] {
            call.capture.fail(-3805)
            await call.settle()
            XCTAssertEqual(call.recorder.status, .unavailable(.failed))
            XCTAssertEqual(call.clock.pending, 1)
            await call.advance(to: at + delay - 0.01)
            XCTAssertEqual(Double(call.capture.count), expected, "before \(delay) s")
            at += delay
            expected += 1
            await call.advance(to: at)
            XCTAssertEqual(Double(call.capture.count), expected, "after \(delay) s")
        }
        XCTAssertEqual(call.recorder.status, .unavailable(.failed), "No picture yet")
        await call.show(0, at: at + 0.1)
        await call.advance(to: at + 1)
        XCTAssertEqual(call.recorder.status, .recording)
        await call.advance(to: at + 61)
        call.capture.fail(-3805)
        await call.settle()
        await call.advance(to: at + 63)
        XCTAssertEqual(Double(call.capture.count), expected + 1, "A minute of work starts the schedule again")
        await call.show(1, at: at + 63.1)
        await call.advance(to: at + 64)
        call.capture.openError = NSError(domain: "Private", code: 5)
        call.capture.fail(-3805)
        await call.settle()
        await call.advance(to: at + 67.9)
        XCTAssertEqual(call.capture.refusals, 0, "One picture does not start the schedule again")
        await call.advance(to: at + 68)
        XCTAssertEqual(call.capture.refusals, 1)
        XCTAssertEqual(call.recorder.status, .unavailable(.failed))
        XCTAssertEqual(call.clock.pending, 1, "A capture that cannot be opened is tried again too")
        call.pause(at: at + 68)
        await call.settle()
        XCTAssertEqual(call.clock.pending, 0)
    }

    func testFailuresOfTheMonitorDoNotDelayTheCallWindow() async throws {
        let call = try VideoCall(self, sharingFrameTitle: Fixture.frameTitle)
        call.begin()
        await call.findWindow()
        call.share([Fixture.frame()])
        await call.poll()
        var at = 0.0
        for delay in [2.0, 4, 8, 16] {
            call.capture.fail(-3805)
            await call.poll()
            let count = call.capture.count
            await call.advance(to: at + delay - 0.01)
            XCTAssertEqual(call.capture.count, count, "before \(delay) s")
            at += delay
            await call.advance(to: at)
            await call.settle()
            XCTAssertEqual(call.capture.count, count + 1, "after \(delay) s")
        }
        call.capture.fail(-3805)
        call.share(nil)
        await call.poll()
        XCTAssertEqual(call.capture.sources.last, .window(Fixture.window))
        let count = call.capture.count
        call.capture.fail(-3805)
        await call.settle()
        await call.advance(to: at + 1.99)
        XCTAssertEqual(call.capture.count, count)
        await call.advance(to: at + 2)
        await call.settle()
        XCTAssertEqual(call.capture.count, count + 1)
        XCTAssertEqual(call.capture.sources.last, .window(Fixture.window))
        call.end()
        await call.settle()
    }

    func testFailedEncoderIsReplacedAndTheFileGoesOn() async throws {
        for isThrown in [false, true] {
            let call = try VideoCall(self)
            call.begin()
            await call.findWindow()
            await call.show(0, at: 0.1)
            await call.advance(to: 1)
            call.encoder.answer(with: -12903, isThrown: isThrown)
            await call.show(5, at: 1)
            await call.advance(to: 1.5)
            XCTAssertEqual(call.recorder.status, .unavailable(.failed))
            call.encoder.answer(with: noErr)
            call.encoder.refuseToStart(1)
            await call.advance(to: 3.5)
            XCTAssertEqual(call.capture.count, 2)
            await call.show(5, at: 3.5)
            await call.advance(to: 4)
            await call.advance(to: 8)
            XCTAssertEqual(call.capture.count, 3)
            await call.show(1, at: 8.1)
            await call.advance(to: 9)
            XCTAssertEqual(call.recorder.status, .recording)
            call.end()
            await call.settle()
            let shown = try await call.shown()
            XCTAssertEqual(shown.pictures, [0, 1])
            XCTAssertEqual(try call.gaps(), ["encodingFailed 1.5"])
        }
    }

    func testFileThatCannotBeCreatedIsTriedAgain() async throws {
        let call = try VideoCall(self)
        let tracks = try XCTUnwrap(call.folder).appendingPathComponent("tracks")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: tracks.path)
        call.begin()
        await call.findWindow()
        await call.show(5, at: 0.1)
        await call.advance(to: 1)
        XCTAssertEqual(call.recorder.status, .unavailable(.failed))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tracks.path)
        await call.advance(to: 3)
        await call.show(0, at: 3)
        await call.advance(to: 5)
        XCTAssertEqual(call.recorder.status, .recording)
        let shown = try await call.shown()
        XCTAssertEqual(shown.pictures, [0])
    }

    func testRetryThatFindsTheMeetingDeletedIsTheLast() async throws {
        let call = try VideoCall(self)
        call.begin()
        await call.findWindow()
        await call.show(0, at: 0.1)
        await call.advance(to: 1)
        call.capture.openError = NSError(domain: "Test", code: 5)
        call.capture.fail(-3805)
        await call.settle()
        try FileManager.default.removeItem(at: XCTUnwrap(call.folder))
        await call.advance(to: 3)
        XCTAssertEqual(call.capture.refusals, 1)
        XCTAssertEqual(call.clock.pending, 0)
        XCTAssertNil(call.service.pollingIntervalNanoseconds)
        XCTAssertEqual(call.recorder.status, .unavailable(.failedForGood))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(call.folder).path))
    }

    func testCaptureStoppedOrRefusedInTheSystemIsNotAskedForAgain() async throws {
        for (code, absence) in [(-3817, MeetingVideoAbsence.stoppedInSystem), (-3801, .screenAccessDenied)] {
            let call = try VideoCall(self)
            call.begin()
            await call.findWindow()
            await call.show(0, at: 0.1)
            await call.advance(to: 1)
            call.capture.fail(code)
            await call.settle()
            XCTAssertEqual(call.recorder.status, .unavailable(absence))
            XCTAssertEqual(call.clock.pending, 0)
            XCTAssertNil(call.service.pollingIntervalNanoseconds)
            call.pause(at: 2)
            call.resume(at: 3)
            await call.poll()
            await call.advance(to: 300)
            XCTAssertEqual(call.capture.count, 1)
            XCTAssertEqual(call.recorder.status, .unavailable(absence))
            let shown = try await call.shown()
            XCTAssertEqual(shown.pictures, [0])
            XCTAssertEqual(try call.timeline().events.last?.kind, .end)
        }
    }

    func testMemoryStaysBoundedWhileTheEncoderHangs() async throws {
        let call = try VideoCall(self)
        call.begin()
        await call.findWindow()
        call.encoder.hold()
        for index in 0..<100 { await call.show(1, at: 1 + Double(index) / 5) }
        XCTAssertGreaterThan(call.capture.livePictures, 4)
        // 4 wait, 4 are in the encoder, 1 is on its way to the queue and 1 can be repeated.
        XCTAssertLessThanOrEqual(call.capture.livePictures, 10)
        let release = call.holdQueue()
        for index in 0..<100 { call.capture.send(1, at: call.time(30 + Double(index) / 5)) }
        XCTAssertLessThanOrEqual(call.capture.livePictures, 10)
        release()
        call.encoder.releaseHeld()
        await call.settle()
    }

    // MARK: - Room on the disk

    func testVideoNeedsRoomBesideTheSound() async throws {
        let least = MeetingPCMStoragePolicy.requiredFreeBytes(trackCount: 2) + 1024 * 1024 * 1024
        for free in [least - 1, nil] {
            let call = try VideoCall(self)
            call.disk.free = free
            call.begin()
            await call.findWindow()
            XCTAssertEqual(call.recorder.status, .unavailable(.notEnoughSpace))
            XCTAssertEqual(call.observedApplications.count, 0)
        }

        let call = try VideoCall(self)
        call.disk.free = least
        call.begin()
        await call.findWindow()
        for index in 0..<45 { await call.show(index / 5 % 5, at: 1 + Double(index) / 5) }
        XCTAssertEqual(call.disk.spaceReads, 1, "Not before ten seconds have passed")
        for index in 45..<95 { await call.show(1, at: 1 + Double(index) / 5) }
        XCTAssertEqual(call.disk.spaceReads, 2)
        call.disk.free = least - 1024 * 1024 * 1024
        await call.advance(to: 100)
        XCTAssertEqual(call.disk.spaceReads, 2, "Without pictures the disk is not asked")
        XCTAssertEqual(call.recorder.status, .recording)
        await call.show(5, at: 100)
        XCTAssertEqual(call.recorder.status, .unavailable(.notEnoughSpace))
        XCTAssertEqual(call.clock.pending, 0)
        XCTAssertNil(call.service.pollingIntervalNanoseconds)
        XCTAssertEqual(try call.timeline().events.last?.kind, .end)
        let shown = try await call.shown()
        XCTAssertFalse(shown.pictures.contains(5))
    }

    // MARK: - Ends

    func testTurnedOffVideoStaysOffUntilTheNextMeeting() async throws {
        let call = try VideoCall(self)
        call.begin()
        await call.findWindow()
        await call.show(0, at: 0.1)
        await call.advance(to: 1)
        await call.show(5, at: 1)
        call.recorder.turnOff()
        XCTAssertEqual(call.recorder.status, .unavailable(.turnedOff))
        await call.settle()
        call.recorder.stateChanged(.recordingDegraded(call.session.id), session: call.session, isPaused: false)
        await call.poll()
        await call.advance(to: 100)
        XCTAssertEqual(call.recorder.status, .unavailable(.turnedOff))
        XCTAssertEqual(call.capture.count, 1)
        XCTAssertEqual(call.clock.pending, 0)
        XCTAssertNil(call.service.pollingIntervalNanoseconds)
        let shown = try await call.shown()
        XCTAssertEqual(shown.pictures, [0])
        call.end()

        try call.startNextMeeting()
        call.begin()
        await call.findWindow()
        XCTAssertEqual(call.recorder.status, .recording)
        XCTAssertEqual(call.capture.count, 2)
    }

    func testVideoThatHasNotBegunCanBeTurnedOff() async throws {
        func expectNoVideo(_ call: VideoCall, line: UInt = #line) async throws {
            let captures = call.capture.count, lookups = call.lookups
            call.recorder.turnOff()
            XCTAssertEqual(call.recorder.status, .unavailable(.turnedOff), line: line)
            call.world.accessibilityTrusted = true
            await call.findWindow()
            await call.advance(by: 100)
            XCTAssertEqual(call.recorder.status, .unavailable(.turnedOff), line: line)
            XCTAssertEqual(call.capture.count, captures, line: line)
            XCTAssertLessThanOrEqual(call.lookups, max(lookups, 1), line: line)
            XCTAssertNil(call.service.pollingIntervalNanoseconds, line: line)
            XCTAssertEqual(call.clock.pending, 0, line: line)
            XCTAssertEqual(try call.files(), [], line: line)
            call.end()
            XCTAssertEqual(call.recorder.status, .off, line: line)
        }

        let beforeTheFolder = try VideoCall(self)
        beforeTheFolder.begin()
        try await expectNoVideo(beforeTheFolder)
        XCTAssertEqual(beforeTheFolder.observedApplications.count, 0)

        let beforeTheWriter = try VideoCall(self)
        beforeTheWriter.begin()
        let release = beforeTheWriter.holdQueue()
        await beforeTheWriter.settle(isFirstHeld: true)
        XCTAssertEqual(beforeTheWriter.lookups, 1)
        beforeTheWriter.recorder.turnOff()
        release()
        await beforeTheWriter.findWindow()
        XCTAssertEqual(beforeTheWriter.recorder.status, .unavailable(.turnedOff))
        XCTAssertEqual(beforeTheWriter.observedApplications.count, 0)
        XCTAssertEqual(beforeTheWriter.capture.count, 0)

        let searching = try VideoCall(self)
        searching.begin()
        await searching.settle()
        XCTAssertNotNil(searching.service.pollingIntervalNanoseconds)
        try await expectNoVideo(searching)

        let unknownProgram = try VideoCall(self)
        unknownProgram.session.capturedApplication = nil
        unknownProgram.begin()
        XCTAssertEqual(unknownProgram.recorder.status, .unavailable(.windowNotFound))
        try await expectNoVideo(unknownProgram)

        let withoutAccess = try VideoCall(self)
        withoutAccess.world.accessibilityTrusted = false
        withoutAccess.begin()
        await withoutAccess.findWindow()
        XCTAssertEqual(withoutAccess.recorder.status, .unavailable(.accessibilityDenied))
        try await expectNoVideo(withoutAccess)

        let retrying = try VideoCall(self)
        retrying.begin()
        await retrying.findWindow()
        retrying.capture.fail(-3805)
        await retrying.settle()
        XCTAssertEqual(retrying.clock.pending, 1)
        try await expectNoVideo(retrying)
    }

    func testReasonOfAVideoThatCannotBeginIsNotReplaced() async throws {
        let withoutAccess = try VideoCall(self, hasScreenAccess: false), full = try VideoCall(self), room = try VideoCall(self)
        full.disk.free = 0
        room.session.mode = .inRoom
        for (call, absence) in [(withoutAccess, MeetingVideoAbsence.screenAccessDenied), (full, .notEnoughSpace), (room, .noComputerAudio)] {
            call.begin()
            await call.settle()
            call.recorder.turnOff()
            XCTAssertEqual(call.recorder.status, .unavailable(absence))
        }
        let withoutFolder = try VideoCall(self)
        withoutFolder.folderError = NSError(domain: "Test", code: 5)
        withoutFolder.begin()
        await withoutFolder.settle()
        try await withoutFolder.recorder.prepareForPrivateProfileTransition()
        XCTAssertEqual(withoutFolder.recorder.status, .unavailable(.failedForGood))
        let ended = try VideoCall(self)
        ended.recorder.turnOff()
        XCTAssertEqual(ended.recorder.status, .off)
    }

    // MARK: - A disk that refuses the end

    func testEndThatTheDiskRefusesIsWrittenLater() async throws {
        let call = try VideoCall(self)
        call.begin()
        await call.findWindow()
        await call.show(0, at: 0.1)
        await call.advance(to: 1)
        call.disk.refuse(true)
        call.end()
        XCTAssertEqual(call.recorder.status, .off)
        await self.fulfillment(of: [call.capture.stopped(0)], timeout: 5)
        await call.settle()
        XCTAssertEqual(call.capture.livePictures, 0)
        XCTAssertEqual(call.encoder.live, 0, "Only the file waits for the disk")
        XCTAssertEqual(call.clock.pending, 1)
        await call.advance(to: 3.9)
        XCTAssertEqual(call.clock.pending, 1)

        let folder = try XCTUnwrap(call.folder)
        XCTAssertFalse(try Self.hasIndex(folder))
        try call.startNextMeeting(keepsFolder: true)
        call.disk.refuse(false)
        call.begin()
        await call.findWindow()
        XCTAssertEqual(call.recorder.status, .recording, "The next meeting does not wait")
        await call.advance(to: 4)
        XCTAssertTrue(try Self.hasIndex(folder))
        XCTAssertEqual(call.clock.pending, 0)
        XCTAssertEqual(call.recorder.status, .recording)
        call.end()
        await call.settle()
        try FileManager.default.removeItem(at: XCTUnwrap(call.folder))
        call.folder = folder
        let shown = try await call.shown()
        XCTAssertEqual(shown.pictures, [0])
        XCTAssertEqual(try call.timeline().events.last.map(call.second), 1)
    }

    func testEndThatTheDiskGoesOnRefusingIsGivenUp() async throws {
        let call = try VideoCall(self), log = VideoTestLines.ofTheVideo(self)
        call.begin()
        await call.findWindow()
        await call.show(0, at: 0.1)
        let start = 12.0
        await call.advance(to: start)
        call.disk.refuse(true)
        call.disk.free = 0
        await call.show(1, at: start)
        let folder = try XCTUnwrap(call.folder)
        for delay in [0.0, 1, 3] {
            await call.advance(to: start + delay)
            XCTAssertEqual(call.recorder.status, .unavailable(.notEnoughSpace))
            XCTAssertEqual(call.clock.pending, 1)
            XCTAssertTrue(try Self.isHeld(folder))
        }
        await call.advance(to: start + 7)
        XCTAssertEqual(call.recorder.status, .unavailable(.notEnoughSpace))
        XCTAssertEqual(call.clock.pending, 0)
        XCTAssertFalse(try Self.isHeld(folder), "The file is let go")
        let writes = call.disk.count
        await call.advance(to: 300)
        XCTAssertEqual(call.disk.count, writes)
        XCTAssertEqual(log.all.filter { $0.contains("area=close") }, [" retrySeconds=1", " retrySeconds=2", " retrySeconds=4", ""].map {
            "Meeting video failure area=close code=\(ENOSPC)\($0)"
        })
        let shown = try await call.shown()
        XCTAssertEqual(shown.pictures, [0], "What was written before still plays")
    }

    func testEndOfADeletedVideoIsNotTriedAgain() async throws {
        let call = try VideoCall(self)
        call.begin()
        await call.findWindow()
        await call.show(0, at: 0.1)
        await call.advance(to: 1)
        call.disk.refuse(true)
        call.recorder.turnOff()
        await call.settle()
        XCTAssertEqual(call.clock.pending, 1)
        let tracks = try XCTUnwrap(call.folder).appendingPathComponent("tracks")
        try FileManager.default.removeItem(at: tracks)
        let writes = call.disk.count
        await call.advance(to: 2)
        XCTAssertEqual(call.clock.pending, 0)
        XCTAssertEqual(call.disk.count, writes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tracks.path))
        XCTAssertEqual(call.recorder.status, .unavailable(.turnedOff))
    }

    func testChangeOfTheProfileWaitsForTheLastTryButNotLongerThanItsLimit() async throws {
        for (isGivenUp, hasEnded) in [(false, false), (false, true), (true, false)] {
            let call = try VideoCall(self)
            call.begin()
            await call.findWindow()
            await call.show(0, at: 0.1)
            await call.advance(to: 1)
            call.disk.refuse(true)
            if hasEnded {
                call.end()
                await call.settle()
            }
            let waits = call.clock.expectCall(after: MeetingVideoRecorder.longestClosing), recorder = call.recorder
            var isReady = false
            let transition = Task {
                try await recorder.prepareForPrivateProfileTransition()
                isReady = true
            }
            await self.fulfillment(of: [waits], timeout: 5)
            await call.advance(to: 2)
            await call.settle()
            XCTAssertFalse(isReady, "The second try is still to come")
            let folder = try XCTUnwrap(call.folder)
            if isGivenUp {
                call.clock.fire(after: MeetingVideoRecorder.longestClosing)
                try await transition.value
            }
            call.disk.refuse(false)
            let writes = call.disk.count
            await call.advance(to: 4)
            try await transition.value
            XCTAssertEqual(try Self.hasIndex(folder), !isGivenUp)
            if isGivenUp { XCTAssertEqual(call.disk.count, writes, "Nothing is written into the profile that was left") }
            XCTAssertFalse(try Self.isHeld(folder))
            await call.settle()
            XCTAssertEqual(call.clock.pending, 0)
        }
    }

    private static func hasIndex(_ folder: URL) throws -> Bool {
        let video = try Data(contentsOf: MeetingVideoFile.url(in: folder))
        guard let last = video.range(of: Data("moov".utf8), options: .backwards) else { return false }
        return video[..<last.lowerBound].range(of: Data("moov".utf8)) != nil
    }

    /// Whoever writes the file keeps it locked.
    private static func isHeld(_ folder: URL) throws -> Bool {
        let file = open(MeetingVideoFile.url(in: folder).path, O_RDONLY)
        XCTAssertGreaterThanOrEqual(file, 0)
        defer { close(file) }
        return flock(file, LOCK_EX | LOCK_NB) != 0
    }

    // MARK: - Another profile

    func testChangeOfTheProfileWaitsForTheFile() async throws {
        let call = try VideoCall(self)
        call.begin()
        await call.findWindow()
        await call.show(0, at: 0.1)
        await call.advance(to: 1)
        let writing = call.disk.hold()
        let recorder = call.recorder
        var isReady = false
        let transition = Task {
            try await recorder.prepareForPrivateProfileTransition()
            isReady = true
        }
        await self.fulfillment(of: [writing], timeout: 5)
        XCTAssertFalse(isReady)
        XCTAssertEqual(recorder.status, .unavailable(.turnedOff))
        call.disk.release()
        try await transition.value
        XCTAssertEqual(try call.timeline().events.last?.kind, .end)
        await call.settle()
        XCTAssertEqual(call.clock.pending, 0)
        recorder.stateChanged(.recordingDegraded(call.session.id), session: call.session, isPaused: false)
        await call.settle()
        XCTAssertEqual(call.observedApplications.count, 1, "The rest of the meeting has no video")
        XCTAssertEqual(recorder.status, .unavailable(.turnedOff))
        call.end()
        XCTAssertEqual(recorder.status, .off)
    }

    func testChangeOfTheProfileWithoutAVideoChangesNothing() async throws {
        let call = try VideoCall(self)
        try await call.recorder.prepareForPrivateProfileTransition()
        XCTAssertEqual(call.recorder.status, .off)
        call.session.piiRedactionEnabled = true
        call.begin()
        try await call.recorder.prepareForPrivateProfileTransition()
        XCTAssertEqual(call.recorder.status, .unavailable(.protectedMeeting))
    }

    func testFolderOfTheMeetingIsReadAsItsOwner() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MeetingVideoRecorderTests-\(UUID().uuidString)")
        self.addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = MeetingSessionStore(rootDirectory: root)
        func owner(_ id: String) -> MeetingProfileOwnership {
            .init(profileID: id, issuer: nil, subject: nil, internalUserID: nil, organizationID: nil, workspaceID: nil)
        }
        var session = try VideoCall(self).session
        session.profileOwnership = owner("first")
        let missing = try await MeetingVideoRecorder.storedDirectory(of: session, in: store)
        XCTAssertNil(missing)
        try await store.create(session)
        let stored = try await store.existingSessionDirectory(for: session.id)
        XCTAssertNotNil(stored)
        let own = try await MeetingVideoRecorder.storedDirectory(of: session, in: store)
        XCTAssertEqual(own, stored)

        session.profileOwnership = nil
        let withoutOwner = try await MeetingVideoRecorder.storedDirectory(of: session, in: store)
        XCTAssertEqual(withoutOwner, stored)

        session.profileOwnership = owner("second")
        do {
            _ = try await MeetingVideoRecorder.storedDirectory(of: session, in: store)
            XCTFail("The folder belongs to another profile")
        } catch {
            XCTAssertEqual((error as? CocoaError)?.code, .fileReadNoPermission)
        }
    }

    func testChangeOfTheProfileGivesUpAVideoThatHangs() async throws {
        let call = try VideoCall(self)
        call.begin()
        await call.findWindow()
        await call.show(0, at: 0.1)
        await call.advance(to: 1)
        let writing = call.disk.hold()
        let waits = call.clock.expectCall(after: MeetingVideoRecorder.longestClosing)
        let recorder = call.recorder
        let transition = Task { try await recorder.prepareForPrivateProfileTransition() }
        await self.fulfillment(of: [writing, waits], timeout: 5)
        call.clock.fire(after: MeetingVideoRecorder.longestClosing)
        try await transition.value
        call.disk.release()
        await call.settle()
        let shown = try await call.shown()
        XCTAssertEqual(shown.pictures, [0])
    }

    func testNothingIsWrittenIntoAProfileThatWasLeftWhileTheEncoderHung() async throws {
        let call = try VideoCall(self)
        call.begin()
        await call.findWindow()
        await call.show(0, at: 0.1)
        await call.advance(to: 1)
        let folder = try XCTUnwrap(call.folder), finishing = call.encoder.holdFinish()
        let waits = call.clock.expectCall(after: MeetingVideoRecorder.longestClosing), recorder = call.recorder
        let transition = Task { try await recorder.prepareForPrivateProfileTransition() }
        await self.fulfillment(of: [finishing, waits], timeout: 5)
        call.clock.fire(after: MeetingVideoRecorder.longestClosing)
        try await transition.value
        let video = try Data(contentsOf: MeetingVideoFile.url(in: folder)), writes = call.disk.count
        XCTAssertTrue(try Self.isHeld(folder))
        call.encoder.releaseHeld()
        await call.settle()
        XCTAssertEqual(call.disk.count, writes)
        XCTAssertEqual(try Data(contentsOf: MeetingVideoFile.url(in: folder)), video)
        XCTAssertEqual(try call.timeline().events, [])
        XCTAssertFalse(try Self.isHeld(folder))
        XCTAssertEqual(call.clock.pending, 0)
    }

    func testInterruptedMeetingGetsItsIndexOnce() async throws {
        let call = try VideoCall(self)
        try autoreleasepool {
            let file = MeetingVideoFile(sessionDirectory: try XCTUnwrap(call.folder))
            for frame in try VideoFrames.numbered(12) { try file.append(frame) }
        }
        let url = MeetingVideoFile.url(in: try XCTUnwrap(call.folder))
        let torn = try Data(contentsOf: url)
        for state in [MeetingCoordinatorState.idle, .completed(call.session.id)] {
            call.recorder.stateChanged(state, session: call.session, isPaused: false)
            XCTAssertNil(call.recorder.recovery)
        }
        for _ in 0..<3 {
            call.recorder.stateChanged(.interrupted(call.session.id), session: call.session, isPaused: false)
            await call.recorder.recovery?.value
        }
        XCTAssertEqual(call.lookups, 1)
        XCTAssertNotEqual(try Data(contentsOf: url), torn)
        let pictures = try await VideoFrames.pictures(url)
        XCTAssertEqual(pictures.count, 10)
        XCTAssertEqual(call.capture.count, 0)
    }

    func testDelayedCallOfTheSystemComesOnItsQueue() async {
        let sources = MeetingVideoSources(), queue = sources.makeQueue()
        let called = self.expectation(description: "called")
        let before = sources.now()
        let cancel = sources.after(0.01, queue) {
            dispatchPrecondition(condition: .onQueue(queue))
            called.fulfill()
        }
        await self.fulfillment(of: [called], timeout: 5)
        cancel()
        XCTAssertGreaterThanOrEqual((sources.now() - before).seconds, 0.01)
    }

    func testLogHasOnlyCodesAndNumbers() async throws {
        let lines = VideoTestLines.ofTheVideo(self)
        let call = try VideoCall(self)
        call.session.title = "Private title"
        call.begin()
        await call.findWindow()
        await call.show(0, at: 0.1)
        await call.advance(to: 1)
        call.capture.openError = NSError(domain: "Private", code: 5, userInfo: [NSLocalizedDescriptionKey: "Private \(call.folder?.path ?? "")"])
        call.capture.fail(-3805)
        await call.settle()
        await call.advance(to: 3)
        call.capture.openError = nil
        try FileManager.default.removeItem(at: XCTUnwrap(call.folder))
        await call.advance(to: 7)
        await call.show(1, at: 7)
        await call.advance(to: 10)
        call.end()
        await call.settle()
        call.folderError = NSError(domain: "Private", code: 9, userInfo: [NSLocalizedDescriptionKey: "Private"])
        call.recorder.stateChanged(.interrupted(call.session.id), session: call.session, isPaused: false)
        await call.recorder.recovery?.value

        XCTAssertEqual(lines.all, [
            "Meeting video recording=false absence=windowNotFound",
            "Meeting video recording=true absence=none",
            "Meeting video failure area=captureFailed code=-3805 retrySeconds=2",
            "Meeting video recording=false absence=failed",
            "Meeting video failure area=captureFailed code=5 retrySeconds=4",
            "Meeting video recording=true absence=none",
            "Meeting video failure area=file code=\(Self.removedCode)",
            "Meeting video recording=false absence=failedForGood",
            "Meeting video recording=false absence=none",
            "Meeting video failure area=recovery code=9",
        ])
    }

    func testLogOfSharingNamesNothing() async throws {
        let lines = VideoTestLines.ofTheVideo(self)
        let call = try VideoCall(self, sharingFrameTitle: Fixture.frameTitle), area = CGRect(x: 300, y: 80, width: 1000, height: 700)
        call.session.title = "Private title"
        call.begin()
        await call.findWindow()
        call.share([Fixture.frame()])
        await call.poll()
        call.capture.openError = NSError(domain: "Private", code: 5, userInfo: [NSLocalizedDescriptionKey: "Private"])
        call.capture.fail(-3805)
        await call.settle()
        call.share([Fixture.frame(area), Fixture.sharedRow(area)])
        await call.poll()
        call.end()
        await call.settle()
        XCTAssertEqual(lines.all, [
            "Meeting video recording=false absence=windowNotFound",
            "Meeting video recording=true absence=none",
            "Meeting video failure area=captureFailed code=-3805 retrySeconds=2",
            "Meeting video recording=false absence=failed",
            "Meeting video failure area=captureFailed code=5 retrySeconds=2",
            "Meeting video recording=false absence=none",
        ])
    }

    private static let removedCode = (MeetingVideoFile.Failure.removed as NSError).code

    // MARK: - With the real meeting

    func testTheAppGivesItsMeetingsToTheRecorder() {
        _ = AppServices.shared.meetingSessionCoordinator
        XCTAssertFalse(MeetingVideoRecorder.shared.subscriptions.isEmpty)
        XCTAssertEqual(MeetingVideoRecorder.shared.status, .off)
    }

    func testRealMeetingWithVideoSwitchedOffCapturesNothing() async throws {
        let meeting = try await VideoMeeting(self, isEnabled: false)
        _ = try await meeting.coordinator.startRecording(configuration: VideoMeeting.configuration)
        XCTAssertTrue(meeting.coordinator.isRecording)
        await meeting.call.findWindow()
        XCTAssertEqual(meeting.call.recorder.status, .off)
        XCTAssertEqual(meeting.call.capture.count, 0)
        XCTAssertEqual(meeting.call.lookups, 0)
        XCTAssertEqual(meeting.call.clock.scheduled, 0)
        XCTAssertNil(meeting.call.service.pollingIntervalNanoseconds)
        _ = try? await meeting.coordinator.stopAndTranscribe()
        await meeting.coordinator.shutdownForTermination()
    }

    func testPauseAndStopOfARealMeeting() async throws {
        let meeting = try await VideoMeeting(self)
        let call = meeting.call
        let session = try await meeting.start()
        await call.findWindow()
        XCTAssertEqual(call.recorder.status, .recording)
        await call.show(0, at: 0.1)
        await call.advance(to: 1.9)
        await call.show(5, at: 1.9)
        call.clock.set(call.time(2))
        meeting.coordinator.setPaused(true)
        await call.show(5, at: 2.1)
        await call.advance(to: 10)
        meeting.coordinator.setPaused(false)
        await call.settle()
        await call.show(1, at: 10.1)
        await call.advance(to: 12)
        call.recorder.turnOff()
        await call.settle()
        XCTAssertTrue(meeting.coordinator.isRecording, "The sound goes on")
        _ = try? await meeting.coordinator.stopAndTranscribe()
        XCTAssertEqual(call.recorder.status, .off)

        let directory = try await meeting.store.existingSessionDirectory(for: session.id)
        call.folder = try XCTUnwrap(directory)
        let shown = try await call.shown()
        XCTAssertEqual(shown.pictures, [0, 1])
        XCTAssertEqual(try call.gaps(), ["paused 2.0"])
        await meeting.coordinator.shutdownForTermination()
    }

    func testSigningOutDuringAMeetingEndsItsVideoAndNotTheMeeting() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MeetingVideoRecorderTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let previous = PrivateProfileStorage.current, wasAdmitted = PrivateProfileStorage.acceptsNewWork
        defer {
            PrivateProfileStorage.select(previous)
            if !wasAdmitted { PrivateProfileStorage.closeAdmission() }
            try? FileManager.default.removeItem(at: root)
        }
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root))
        let meeting = try await VideoMeeting(self), call = meeting.call, coordinator = meeting.coordinator
        try meeting.profiles.configure(isBusy: { coordinator.isRecording }, prepare: {}, activate: { _ in })
        let session = try await meeting.start()
        await call.findWindow()
        await call.show(0, at: 0.1)
        await call.advance(to: 1)

        let writing = call.disk.hold(), profiles = meeting.profiles
        var isDone = false
        let signingOut = Task {
            defer { isDone = true }
            try await profiles.transition(from: nil, to: nil, generation: UUID())
        }
        await self.fulfillment(of: [writing], timeout: 5)
        XCTAssertFalse(isDone, "The profile is left after its file is closed")
        XCTAssertEqual(call.recorder.status, .unavailable(.turnedOff))
        call.disk.release()
        do {
            try await signingOut.value
            XCTFail("The meeting is still recorded")
        } catch {
            XCTAssertEqual(error as? AccountError, .busy)
        }
        XCTAssertTrue(coordinator.isRecording)
        XCTAssertEqual(call.recorder.status, .unavailable(.turnedOff))
        let directory = try await meeting.store.existingSessionDirectory(for: session.id)
        call.folder = try XCTUnwrap(directory)
        XCTAssertEqual(try call.timeline().events.last?.kind, .end)
        _ = try? await coordinator.stopAndTranscribe()
        XCTAssertEqual(call.recorder.status, .off)
        await coordinator.shutdownForTermination()
    }

    func testVideoSwitchCountsFromTheNextMeeting() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let settings = try self.makeVideoSettingsStore()
        let meeting = try await VideoMeeting(self, isEnabled: settings.meetingVideoEnabled)
        let host = PichiMeetingUIHost(
            MeetingVideoSwitch(
                mode: .onlineCall,
                isStarting: false,
                pageOffersScreenAccess: false,
                settings: settings
            )
            .environment(\.meetingVideoAccess, .init(
                makeScreenAccess: { .init(check: { true }, request: { false }) },
                checkAccessibility: { true }
            )),
            size: NSSize(width: 664, height: 500)
        )
        defer { host.close() }
        func press() async throws {
            let isOn = settings.meetingVideoEnabled
            await host.settle { AccessibilityTree.element("meeting.setup.video", under: host.view) != nil }
            AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.element("meeting.setup.video", under: host.view)))
            await host.settle { settings.meetingVideoEnabled != isOn }
            XCTAssertNotEqual(settings.meetingVideoEnabled, isOn)
        }

        _ = try await meeting.start(expectsVideo: false)
        try await press()
        await meeting.call.findWindow()
        XCTAssertEqual(meeting.call.recorder.status, .off)
        _ = try? await meeting.coordinator.stopAndTranscribe()

        _ = try await meeting.start()
        await meeting.call.findWindow()
        XCTAssertEqual(meeting.call.recorder.status, .recording)
        try await press()
        XCTAssertEqual(meeting.call.recorder.status, .recording)
        _ = try? await meeting.coordinator.stopAndTranscribe()

        _ = try await meeting.start(expectsVideo: false)
        XCTAssertEqual(meeting.call.recorder.status, .off)
        XCTAssertEqual(meeting.call.capture.count, 1)
        await meeting.coordinator.shutdownForTermination()
    }

    func testPressedIndicatorEndsTheVideoAndNotTheMeeting() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let meeting = try await VideoMeeting(self)
        let call = meeting.call
        let host = PichiMeetingUIHost(MeetingVideoIndicator(recorder: call.recorder), size: NSSize(width: 40, height: 36))
        defer { host.close() }
        let center = NSPoint(x: 20, y: 18)
        func shows(_ identifier: String) async -> Bool {
            await host.settle { AccessibilityTree.element(identifier, under: host.view) != nil }
        }
        XCTAssertEqual(NSHostingView(rootView: MeetingVideoIndicator(recorder: call.recorder)).fittingSize, .zero, "Without a video it takes no room")

        let session = try await meeting.start()
        let isAbsent = await shows("meeting.video.unavailable")
        XCTAssertTrue(isAbsent)
        XCTAssertEqual(call.recorder.status, .unavailable(.windowNotFound))

        await call.findWindow()
        let isRecording = await shows("meeting.video.turn-off")
        XCTAssertTrue(isRecording)
        XCTAssertTrue(host.window.allowsToolTipsWhenApplicationIsInactive, "The reason can be read while the call's app is active")
        await call.show(0, at: 0.1)
        await call.advance(to: 1)
        host.click(center)
        await host.settle { call.recorder.status != .recording }
        XCTAssertEqual(call.recorder.status, .unavailable(.turnedOff))
        let isOff = await shows("meeting.video.unavailable")
        XCTAssertTrue(isOff)
        XCTAssertNil(AccessibilityTree.element("meeting.video.turn-off", under: host.view))
        await call.settle()
        XCTAssertTrue(meeting.coordinator.isRecording)
        XCTAssertEqual(meeting.coordinator.activeSession?.id, session.id)
        XCTAssertEqual(meeting.coordinator.activeSession?.failures, [])

        let directory = try await meeting.store.existingSessionDirectory(for: session.id)
        call.folder = try XCTUnwrap(directory)
        let shown = try await call.shown()
        XCTAssertEqual(shown.pictures, [0])
        await meeting.coordinator.shutdownForTermination()
    }

    func testPressedIndicatorEndsTheSearchForTheWindow() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        for isPressedByVoiceOver in [false, true] {
            let meeting = try await VideoMeeting(self), call = meeting.call
            let host = PichiMeetingUIHost(
                MeetingVideoIndicator(recorder: call.recorder).environment(\.locale, Locale(identifier: "en")),
                size: NSSize(width: 40, height: 36)
            )
            defer { host.close() }
            func element() -> NSObject? { AccessibilityTree.element("meeting.video.unavailable", under: host.view) }
            func press() throws {
                if isPressedByVoiceOver { AccessibilityTree.press(try XCTUnwrap(element())) } else { host.click(NSPoint(x: 20, y: 18)) }
            }
            _ = try await meeting.start()
            await call.settle()
            await host.settle { element() != nil }
            XCTAssertNotNil(call.service.pollingIntervalNanoseconds)
            let click = "Click to turn off video until the end of the meeting."
            XCTAssertTrue(AccessibilityTree.texts(under: host.view).contains { $0.hasSuffix(click) })
            XCTAssertEqual(AccessibilityTree.controls(naming: "Turn off video until the end of the meeting", under: host.view).count, 1)

            let deadline = Date().addingTimeInterval(5)
            while call.recorder.status != .unavailable(.turnedOff), Date() < deadline {
                try press()
                await host.settle(atMost: 0.1) { call.recorder.status == .unavailable(.turnedOff) }
            }
            XCTAssertEqual(call.recorder.status, .unavailable(.turnedOff), "VoiceOver: \(isPressedByVoiceOver)")
            await host.settle { !AccessibilityTree.texts(under: host.view).contains { $0.hasSuffix(click) } }
            XCTAssertFalse(AccessibilityTree.texts(under: host.view).contains { $0.hasSuffix(click) }, "There is nothing left to turn off")
            XCTAssertEqual(AccessibilityTree.controls(naming: "Turn off video until the end of the meeting", under: host.view).count, 0)
            XCTAssertNil(call.service.pollingIntervalNanoseconds)
            await call.findWindow()
            XCTAssertEqual(call.capture.count, 0)
            XCTAssertEqual(call.recorder.status, .unavailable(.turnedOff))
            XCTAssertTrue(meeting.coordinator.isRecording)
            await meeting.coordinator.shutdownForTermination()
        }
    }

    func testIndicatorOffersToTurnOffOnlyAVideoThatCanStillBegin() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let call = try VideoCall(self)
        let host = PichiMeetingUIHost(
            MeetingVideoIndicator(recorder: call.recorder).environment(\.locale, Locale(identifier: "en")),
            size: NSSize(width: 40, height: 36)
        )
        defer { host.close() }
        func buttons() -> Int { AccessibilityTree.controls(naming: "Turn off video until the end of the meeting", under: host.view).count }
        let reason = "No video because of an error. The sound is not affected."
        call.begin()
        await call.findWindow()
        await call.show(0, at: 0.1)
        await call.advance(to: 1)
        call.capture.fail(-3805)
        await call.settle()
        await host.settle { AccessibilityTree.element("meeting.video.unavailable", under: host.view) != nil }
        XCTAssertEqual(call.recorder.status, .unavailable(.failed))
        XCTAssertEqual(buttons(), 1)

        try FileManager.default.removeItem(at: XCTUnwrap(call.folder))
        await call.advance(to: 3)
        await call.show(1, at: 3.1)
        await call.advance(to: 6)
        XCTAssertEqual(call.recorder.status, .unavailable(.failedForGood))
        await host.settle { buttons() == 0 }
        XCTAssertEqual(buttons(), 0)
        XCTAssertNotNil(AccessibilityTree.element("meeting.video.unavailable", under: host.view))
        XCTAssertTrue(AccessibilityTree.texts(under: host.view).contains(reason))
    }

    func testBarOfTheRecordingShowsItsVideo() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let defaults = SettingsStore.shared.defaults, key = SettingsStore.Keys.meetingVideoEnabled
        let saved = defaults.object(forKey: key)
        defer { if let saved { defaults.set(saved, forKey: key) } else { defaults.removeObject(forKey: key) } }
        defaults.set(true, forKey: key)
        let meeting = try await VideoMeeting(self)
        let host = PichiMeetingUIHost(
            MeetingOverlayControlBar(coordinator: meeting.coordinator) { EmptyView() },
            size: NSSize(width: 158, height: 36),
            dark: true
        )
        defer { host.close() }
        func isShown(_ identifier: String) -> Bool { AccessibilityTree.element(identifier, under: host.view) != nil }
        await host.settle { isShown("meeting.recording.pause") }
        XCTAssertFalse(isShown("meeting.video.unavailable"))

        // The app's own recorder, which looks for no window in a protected meeting.
        var session = meeting.call.session
        session.piiRedactionEnabled = true
        MeetingVideoRecorder.shared.stateChanged(.recording(session.id), session: session, isPaused: false)
        await host.settle { isShown("meeting.video.unavailable") }
        XCTAssertTrue(isShown("meeting.video.unavailable"))
        MeetingVideoRecorder.shared.stateChanged(.completed(session.id), session: session, isPaused: false)
        await host.settle { !isShown("meeting.video.unavailable") }
        XCTAssertFalse(isShown("meeting.video.unavailable"))
        await meeting.coordinator.shutdownForTermination()
    }

    func testIndicatorIsDrawnAgainOnlyWhenTheStatusChanges() async throws {
        let call = try VideoCall(self)
        var changes = 0
        let observer = call.recorder.objectWillChange.sink { changes += 1 }
        defer { observer.cancel() }
        call.begin()
        await call.findWindow()
        XCTAssertEqual(changes, 2, "Looking for the window, then recording")
        for index in 0..<4 { await call.show(index, at: 0.1 + Double(index)) }
        call.pause(at: 5)
        await call.advance(to: 60)
        call.resume(at: 60)
        await call.show(4, at: 61)
        await call.advance(to: 120)
        await call.poll()
        XCTAssertEqual(changes, 2)
        call.end()
        XCTAssertEqual(changes, 3)
        await call.settle()
    }

    private func makeVideoSettingsStore() throws -> SettingsStore {
        let name = "MeetingVideoRecorderTests-settings-\(UUID().uuidString)"
        self.addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return SettingsStore(defaults: try XCTUnwrap(UserDefaults(suiteName: name)), initializeDesktop: false)
    }

    func testFailedVideoLeavesTheMeetingRecording() async throws {
        let meeting = try await VideoMeeting(self)
        let call = meeting.call
        let session = try await meeting.start()
        await call.findWindow()
        for code in [-3805, -3817] {
            call.capture.fail(code)
            await call.settle()
            XCTAssertTrue(meeting.coordinator.isRecording)
            XCTAssertEqual(meeting.coordinator.activeSession?.id, session.id)
            XCTAssertEqual(meeting.coordinator.activeSession?.failures, [])
        }
        XCTAssertEqual(call.recorder.status, .unavailable(.stoppedInSystem))
        await meeting.coordinator.shutdownForTermination()
    }

    func testTurnedOffWhileSharingTheScreenIsLetGoAndTheSoundGoesOn() async throws {
        let meeting = try await VideoMeeting(self, sharingFrameTitle: Fixture.frameTitle)
        let call = meeting.call
        _ = try await meeting.start()
        await call.findWindow()
        call.share([Fixture.frame()])
        await call.poll()
        XCTAssertEqual(call.capture.sources, [.window(Fixture.window), Fixture.display])
        call.recorder.turnOff()
        await self.fulfillment(of: [call.capture.stopped(1)], timeout: 5)
        XCTAssertEqual(call.recorder.status, .unavailable(.turnedOff))
        call.share(nil)
        await call.poll()
        await call.advance(by: 100)
        XCTAssertEqual(call.capture.count, 2)
        XCTAssertNil(call.service.pollingIntervalNanoseconds)
        XCTAssertTrue(meeting.coordinator.isRecording)
        XCTAssertEqual(meeting.coordinator.activeSession?.failures, [])
        await meeting.coordinator.shutdownForTermination()
    }

    func testFailedOrHungCaptureOfTheScreenHoldsUpNothing() async throws {
        let meeting = try await VideoMeeting(self, sharingFrameTitle: Fixture.frameTitle)
        let call = meeting.call
        _ = try await meeting.start()
        await call.findWindow()
        call.share([Fixture.frame()])
        await call.poll()
        call.capture.fail(-3805)
        await call.settle()
        XCTAssertEqual(call.recorder.status, .unavailable(.failed))
        XCTAssertTrue(meeting.coordinator.isRecording)
        XCTAssertEqual(meeting.coordinator.activeSession?.failures, [])
        await call.advance(by: 2)
        await call.settle()
        XCTAssertEqual(call.capture.sources, [.window(Fixture.window), Fixture.display, Fixture.display])

        let hangs = call.capture.holdStops()
        _ = try? await meeting.coordinator.stopAndTranscribe()
        XCTAssertFalse(meeting.coordinator.isRecording)
        await self.fulfillment(of: [hangs], timeout: 5)
        XCTAssertEqual(call.recorder.status, .off)
        call.capture.releaseStops()
        await call.settle()
        await meeting.coordinator.shutdownForTermination()
    }

    func testStopAndTheNextMeetingDoNotWaitForAVideoThatHangs() async throws {
        let meeting = try await VideoMeeting(self)
        let call = meeting.call
        let first = try await meeting.start()
        await call.findWindow()
        await call.show(0, at: 0.1)
        await call.advance(to: 1)
        let captureHangs = call.capture.holdStops(), diskHangs = call.disk.hold()
        _ = try? await meeting.coordinator.stopAndTranscribe()
        XCTAssertFalse(meeting.coordinator.isRecording)
        await self.fulfillment(of: [captureHangs, diskHangs], timeout: 5)

        let second = try await meeting.start()
        await call.settle(isFirstHeld: true)
        await call.poll(isFirstHeld: true)
        XCTAssertEqual(call.capture.count, 2)
        XCTAssertEqual(call.recorder.status, .recording)
        call.capture.send(5, at: call.time(1.2), capture: 0)
        call.clock.set(call.time(2))
        call.capture.send(1, at: call.time(2))
        await call.settle(isFirstHeld: true)
        await call.advance(to: 4, isFirstHeld: true)
        _ = try? await meeting.coordinator.stopAndTranscribe()
        XCTAssertFalse(meeting.coordinator.isRecording)
        call.capture.releaseStops()
        call.disk.release()
        await call.settle()

        for (id, pictures) in [(first.id, [0]), (second.id, [1])] {
            let directory = try await meeting.store.existingSessionDirectory(for: id)
            call.folder = try XCTUnwrap(directory)
            let shown = try await call.shown()
            XCTAssertEqual(shown.pictures, pictures)
            XCTAssertEqual(try call.timeline().events.last?.kind, .end)
        }
        await meeting.coordinator.shutdownForTermination()
    }

    func testDeletedSoundOrMeetingDoesNotComeBack() async throws {
        for deletesMeeting in [false, true] {
            for whileClosing in [false, true] {
                let meeting = try await VideoMeeting(self)
                let call = meeting.call, store = meeting.store
                let session = try await meeting.start()
                await call.findWindow()
                let found = try await store.existingSessionDirectory(for: session.id)
                let folder = try XCTUnwrap(found)
                await call.show(0, at: 0.1)
                await call.advance(to: 1)
                XCTAssertTrue(FileManager.default.fileExists(atPath: MeetingVideoFile.url(in: folder).path))
                if whileClosing {
                    let closing = call.disk.hold()
                    call.recorder.turnOff()
                    await self.fulfillment(of: [closing], timeout: 5)
                }
                if deletesMeeting { try await store.delete(id: session.id) } else { try await store.deleteAudioFiles(for: session.id) }
                call.disk.release()
                if !whileClosing {
                    await call.show(1, at: 1.5)
                    await call.advance(to: 4)
                    XCTAssertEqual(call.recorder.status, .unavailable(.failedForGood))
                    XCTAssertEqual(call.clock.pending, 0)
                }
                await call.settle()
                await call.advance(to: 200)
                let deleted = deletesMeeting ? folder : folder.appendingPathComponent("tracks")
                XCTAssertFalse(FileManager.default.fileExists(atPath: deleted.path))
                XCTAssertTrue(meeting.coordinator.isRecording)
                await meeting.coordinator.shutdownForTermination()
            }
        }
    }
}

// MARK: - A call with everything around it in the test's hands

@MainActor
private final class VideoCall {
    let recorder: MeetingVideoRecorder
    let service = MeetingCallObservationService(automaticScheduling: false)
    let world = VideoWindowTestWorld()
    let clock = VideoTestClock()
    let capture = VideoTestCapture()
    let encoder = VideoTestEncoder()
    let disk = VideoTestDisk()
    var session: MeetingSession
    private let state: State
    private var uptime = 0.0

    private final class State {
        var folder: URL?
        var folderError: (any Error)?
        var lookups = 0
        var applications: [MeetingApplicationIdentity?] = []
        var store: MeetingSessionStore?
    }

    var folder: URL? {
        get { self.state.folder }
        set { self.state.folder = newValue }
    }
    var folderError: (any Error)? {
        get { self.state.folderError }
        set { self.state.folderError = newValue }
    }
    var lookups: Int { self.state.lookups }
    var observedApplications: [MeetingApplicationIdentity?] { self.state.applications }

    init(
        _ test: XCTestCase,
        isEnabled: @escaping @MainActor @Sendable @autoclosure () -> Bool = true,
        hasScreenAccess: Bool = true,
        openCapture: MeetingVideoCapture.Open? = nil,
        store: MeetingSessionStore? = nil,
        sharingFrameTitle: String? = nil
    ) throws {
        let state = State()
        self.state = state
        self.session = Self.makeSession()
        state.store = store
        self.world.show(["Leave"])
        self.world.sharingFrameTitle = sharingFrameTitle
        let sources = try self.world.sources(), service = self.service
        self.recorder = MeetingVideoRecorder(
            isEnabled: isEnabled,
            hasScreenAccess: { hasScreenAccess },
            findDirectory: { session in
                state.lookups += 1
                if let error = state.folderError { throw error }
                if let store = state.store { return try await store.existingSessionDirectory(for: session.id) }
                return state.folder
            },
            makeObservation: { application, onChange in
                state.applications.append(application)
                return MeetingVideoWindowObservation(service: service, application: application, sources: sources, onChange: onChange)
            },
            sources: .init(
                openCapture: openCapture ?? self.capture.open,
                makeEncoderSession: self.encoder.makeSession,
                write: self.disk.write,
                freeBytes: self.disk.freeBytes,
                now: self.clock.read,
                makeQueue: self.clock.makeQueue,
                after: self.clock.after
            )
        )
        if store == nil { try self.makeFolder() }
        test.addTeardownBlock { [state, disk = self.disk, capture = self.capture, encoder = self.encoder] in
            disk.release()
            capture.releaseStops()
            encoder.releaseHeld()
            if let folder = state.folder { try? FileManager.default.removeItem(at: folder) }
        }
    }

    private static func makeSession() -> MeetingSession {
        MeetingSession(
            configuration: VideoMeeting.configuration,
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
        )
    }

    private func makeFolder() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-video-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("tracks"), withIntermediateDirectories: true)
        self.folder = folder
    }

    func startNextMeeting(keepsFolder: Bool = false) throws {
        if !keepsFolder, let folder = self.folder { try FileManager.default.removeItem(at: folder) }
        self.session = Self.makeSession()
        try self.makeFolder()
    }

    func begin() { self.recorder.stateChanged(.recording(self.session.id), session: self.session, isPaused: false) }
    func end() { self.recorder.stateChanged(.stopping(self.session.id), session: self.session, isPaused: false) }

    /// The coordinator's own pause is covered with the real meeting.
    func pause(at seconds: Double) {
        self.clock.set(self.time(seconds))
        self.recorder.pauseChanged(true)
    }

    func resume(at seconds: Double) {
        self.clock.set(self.time(seconds))
        self.recorder.pauseChanged(false)
    }

    func time(_ seconds: Double) -> CMTime { VideoTestClock.start + CMTime(seconds: seconds, preferredTimescale: 1000) }

    /// Everything that was asked for so far is done, also what it asked for in turn.
    func settle(isFirstHeld: Bool = false) async {
        for _ in 0..<8 {
            for queue in self.clock.queues.dropFirst(isFirstHeld ? 1 : 0) { await Self.reach(queue) }
            await Self.reach(.main)
            await Task.yield()
        }
    }

    private static func reach(_ queue: DispatchQueue) async {
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }

    func holdQueue() -> () -> Void {
        let held = DispatchSemaphore(value: 0)
        self.clock.queues.last?.async { held.wait() }
        return { held.signal() }
    }

    func poll(isFirstHeld: Bool = false) async {
        self.uptime += 10
        self.service.pollOnce(at: self.uptime)
        await self.service.videoWindowPoll?.value
        await self.settle(isFirstHeld: isFirstHeld)
    }

    func share(_ windows: [MeetingVideoListedWindow]?) {
        self.world.isOnScreen = windows == nil
        self.world.windows = windows ?? []
    }

    func findWindow() async {
        await self.settle()
        await self.poll()
    }

    func advance(by seconds: Double) async { await self.advance(until: self.clock.read() + CMTime(seconds: seconds, preferredTimescale: 1000)) }
    func advance(to seconds: Double, isFirstHeld: Bool = false) async { await self.advance(until: self.time(seconds), isFirstHeld: isFirstHeld) }

    private func advance(until time: CMTime, isFirstHeld: Bool = false) async {
        await self.settle(isFirstHeld: isFirstHeld)
        while self.clock.fireNext(before: time) { await self.settle(isFirstHeld: isFirstHeld) }
        self.clock.set(time)
    }

    func show(_ index: Int, at seconds: Double, arriving: Double? = nil, capture: Int? = nil) async {
        await self.advance(to: max(arriving ?? seconds, (self.clock.read() - VideoTestClock.start).seconds))
        self.capture.send(index, at: self.time(seconds), capture: capture)
        await self.settle()
    }

    func files() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: XCTUnwrap(self.folder).appendingPathComponent("tracks").path)
    }

    func timeline() throws -> MeetingVideoFile.Timeline {
        try JSONDecoder().decode(MeetingVideoFile.Timeline.self, from: Data(contentsOf: MeetingVideoFile.timelineURL(in: XCTUnwrap(self.folder))))
    }

    func second(_ event: MeetingVideoFile.Timeline.Event) -> Double { Double(event.at) / 90_000 - VideoTestClock.start.seconds }

    func gaps() throws -> [String] {
        try self.timeline().events.filter { $0.kind == .gap }.map { "\($0.reason?.rawValue ?? "") \((self.second($0) * 1000).rounded() / 1000)" }
    }

    /// The seconds are since the start of the test, not of the file.
    func shown() async throws -> (pictures: [Int], seconds: [Double]) {
        let pictures = try await VideoFrames.pictures(MeetingVideoFile.url(in: XCTUnwrap(self.folder)))
        let origin = try Double(self.timeline().origin) / 90_000 - VideoTestClock.start.seconds
        return (
            pictures.map { Int(((Double($0.green) - 20) / 30).rounded()) },
            pictures.map { ((origin + $0.time.seconds) * 1000).rounded() / 1000 }
        )
    }
}

/// The recorder beside the real coordinator and the real store.
@MainActor
private final class VideoMeeting {
    static var configuration: MeetingCaptureConfiguration {
        .init(
            mode: .onlineCall,
            title: "Test",
            application: MeetingVideoWindowFixture.selection(),
            microphone: .init(captureDeviceID: "mic-1", displayName: "Mic")
        )
    }

    let store: MeetingSessionStore
    let coordinator: MeetingSessionCoordinator
    let call: VideoCall
    let profiles = PrivateProfileService()

    init(
        _ test: XCTestCase,
        isEnabled: @escaping @MainActor @Sendable @autoclosure () -> Bool = true,
        sharingFrameTitle: String? = nil
    ) async throws {
        let name = "MeetingVideoRecorderTests-\(UUID().uuidString)"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defaults.set(SettingsStore.SpeechModel.parakeetTDTv2.rawValue, forKey: SettingsStore.Keys.selectedSpeechModel)
        defaults.set(MeetingBackendID.productionDefault.rawValue, forKey: SettingsStore.Keys.meetingTranscriptionBackendID)
        test.addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
        }
        self.store = MeetingSessionStore(rootDirectory: root)
        self.coordinator = MeetingSessionCoordinator(
            store: self.store,
            capture: VideoTestSound(),
            processing: VideoTestProcessing(),
            audioArbiter: VideoTestArbiter(),
            settings: SettingsStore(defaults: defaults, initializeDesktop: false),
            redactorProvider: { nil },
            validateRecordingModels: { throw NSError(domain: "MeetingProbe", code: 9) },
            registeredModelsExistOnDisk: { _ in false },
            processingLogger: { _ in },
            failureReporter: { _, _ in },
            activityReporter: { _ in }
        )
        self.call = try VideoCall(test, isEnabled: isEnabled(), store: self.store, sharingFrameTitle: sharingFrameTitle)
        self.call.recorder.observe(self.coordinator, profiles: self.profiles)
    }

    func start(expectsVideo: Bool = true) async throws -> MeetingSession {
        let lookups = self.call.lookups
        let session = try await self.coordinator.startRecording(configuration: Self.configuration)
        XCTAssertEqual(self.call.lookups, lookups + (expectsVideo ? 1 : 0))
        // The store answers after the start's own saves.
        _ = try await self.store.existingSessionDirectory(for: session.id)
        return session
    }
}

private final nonisolated class VideoTestClock: @unchecked Sendable {
    static let start = CMTime(value: 5000, timescale: 1)

    private struct Call {
        var id: Int
        var at: CMTime
        var seconds: Double
        var queue: DispatchQueue
        var run: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var now = VideoTestClock.start
    private var calls: [Call] = []
    private var count = 0
    private var made: [DispatchQueue] = []
    private var expected: (seconds: Double, expectation: XCTestExpectation)?

    var scheduled: Int { self.lock.withLock { self.count } }
    var pending: Int { self.lock.withLock { self.calls.count } }
    var queues: [DispatchQueue] { self.lock.withLock { self.made } }

    var read: @Sendable () -> CMTime { { self.lock.withLock { self.now } } }
    var makeQueue: @Sendable () -> DispatchQueue {
        {
            let queue = DispatchQueue(label: "meeting-video-test")
            self.lock.withLock { self.made.append(queue) }
            return queue
        }
    }
    var after: @Sendable (Double, DispatchQueue, @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        { seconds, queue, run in
            let id = self.lock.withLock {
                self.count += 1
                let at = self.now + CMTime(seconds: seconds, preferredTimescale: 1_000_000)
                self.calls.append(.init(id: self.count, at: at, seconds: seconds, queue: queue, run: run))
                if let expected = self.expected, expected.seconds == seconds { expected.expectation.fulfill() }
                return self.count
            }
            return { self.lock.withLock { self.calls.removeAll { $0.id == id } } }
        }
    }

    func set(_ time: CMTime) { self.lock.withLock { self.now = max(self.now, time) } }

    func expectCall(after seconds: Double) -> XCTestExpectation {
        let expectation = XCTestExpectation(description: "a call after \(seconds) s")
        self.lock.withLock { self.expected = (seconds, expectation) }
        return expectation
    }

    func fire(after seconds: Double) {
        let calls = self.lock.withLock {
            defer { self.calls.removeAll { $0.seconds == seconds } }
            return self.calls.filter { $0.seconds == seconds }
        }
        calls.forEach { $0.queue.async(execute: $0.run) }
    }

    func fireNext(before time: CMTime) -> Bool {
        let next = self.lock.withLock { () -> Call? in
            guard let next = self.calls.min(by: { $0.at < $1.at }), next.at <= time else { return nil }
            self.calls.removeAll { $0.id == next.id }
            self.now = max(self.now, next.at)
            return next
        }
        guard let next else { return false }
        next.queue.async(execute: next.run)
        return true
    }
}

private final nonisolated class VideoTestCapture: @unchecked Sendable {
    private final class Stream: MeetingVideoCaptureStream, @unchecked Sendable {
        let stopped = XCTestExpectation(description: "capture stopped")
        let onStop: @Sendable () -> Void
        init(onStop: @escaping @Sendable () -> Void) { self.onStop = onStop }
        func stop() {
            self.stopped.fulfill()
            self.onStop()
        }
    }

    private final class Mark: NSObject {
        let onEnd: () -> Void
        init(_ onEnd: @escaping () -> Void) { self.onEnd = onEnd }
        deinit { self.onEnd() }
    }

    private let lock = NSLock()
    private var opened: [(source: MeetingVideoSource, stream: Stream, report: @Sendable (MeetingVideoCaptureEvent) -> Void)] = []
    private var live = 0
    private var error: (any Error)?
    private var refused = 0
    private var held: (stops: DispatchSemaphore, isReached: XCTestExpectation)?

    var count: Int { self.lock.withLock { self.opened.count } }
    var sources: [MeetingVideoSource] { self.lock.withLock { self.opened.map(\.source) } }
    var livePictures: Int { self.lock.withLock { self.live } }
    var refusals: Int { self.lock.withLock { self.refused } }
    var openError: (any Error)? {
        get { self.lock.withLock { self.error } }
        set { self.lock.withLock { self.error = newValue } }
    }

    func stopped(_ index: Int) -> XCTestExpectation { self.lock.withLock { self.opened[index].stream.stopped } }

    var open: MeetingVideoCapture.Open {
        { source, report in
            if let error = self.openError {
                self.lock.withLock { self.refused += 1 }
                throw error
            }
            let stream = Stream {
                guard let held = self.lock.withLock({ self.held }) else { return }
                held.isReached.fulfill()
                held.stops.wait()
                held.stops.signal()
            }
            self.lock.withLock { self.opened.append((source, stream, report)) }
            report(.started)
            return stream
        }
    }

    func holdStops() -> XCTestExpectation {
        let isReached = XCTestExpectation(description: "a stop hangs")
        isReached.assertForOverFulfill = false
        self.lock.withLock { self.held = (DispatchSemaphore(value: 0), isReached) }
        return isReached
    }

    func releaseStops() {
        self.lock.withLock {
            self.held?.stops.signal()
            self.held = nil
        }
    }

    func send(_ index: Int, at time: CMTime, capture: Int? = nil) {
        let gray = UInt8(20 + 30 * index)
        guard let picture = try? VideoFrames.buffer((gray, gray, gray), width: 1920, height: 1080) else { return XCTFail("No picture") }
        self.lock.withLock { self.live += 1 }
        let mark = Mark { self.lock.withLock { self.live -= 1 } }
        CVBufferSetAttachment(picture, "mark" as CFString, mark, .shouldNotPropagate)
        self.report(at: capture)?(.picture(picture, capturedAt: time))
    }

    func fail(_ code: Int) { self.report(at: nil)?(.failed(code: code)) }

    private func report(at index: Int?) -> (@Sendable (MeetingVideoCaptureEvent) -> Void)? {
        self.lock.withLock { index.map { self.opened[$0] } ?? self.opened.last }?.report
    }
}

/// The system's software encoder that has answered when `encode` returns, unless told otherwise.
private final nonisolated class VideoTestEncoder: @unchecked Sendable {
    private typealias Reply = @Sendable (OSStatus, CMSampleBuffer?) -> Void

    private final class Session: MeetingVideoEncoder.Session {
        private let owner: VideoTestEncoder
        private let system: MeetingVideoEncoder.HardwareSession
        private var late: [() -> Void] = []
        init(_ owner: VideoTestEncoder) throws {
            self.owner = owner
            self.system = try .init(requiresHardware: false)
            owner.lock.withLock { owner.living += 1 }
        }

        deinit { self.owner.lock.withLock { self.owner.living -= 1 } }

        func encode(_ picture: CVPixelBuffer, at time: CMTime, isKey: Bool, reply: @escaping @Sendable (OSStatus, CMSampleBuffer?) -> Void) -> OSStatus {
            switch self.owner.nextAnswer(picture, reply) {
            case .held: return noErr
            case .leftOut:
                reply(noErr, nil)
                return noErr
            case let .refused(status):
                return status
            case let .failure(status):
                reply(status, nil)
                return noErr
            case .late:
                _ = self.system.encode(picture, at: time, isKey: isKey) { status, sample in self.late.append { reply(status, sample) } }
                return self.system.complete()
            case .frame:
                let length = self.owner.lock.withLock { self.owner.length }
                let status = self.system.encode(picture, at: time, isKey: isKey) { reply($0, length > 0 ? $1?.enlarged(to: length) : $1) }
                return status == noErr ? self.system.complete() : status
            }
        }

        func complete() -> OSStatus {
            self.owner.waitWhileFinishIsHeld()
            self.late.forEach { $0() }
            self.late = []
            return noErr
        }

        func invalidate() { self.system.invalidate() }
    }

    private enum Answer { case frame, late, leftOut, held, failure(OSStatus), refused(OSStatus) }

    private let lock = NSLock()
    private var made = 0
    private var living = 0
    private var length = 0
    private var leftOut = 0
    private var status = noErr
    private var isThrown = false
    private var refusals = 0
    private var isHolding = false
    private var isLate = false
    private var held: [(picture: CVPixelBuffer, reply: Reply)] = []
    private var finish: (holds: DispatchSemaphore, isReached: XCTestExpectation)?

    var count: Int { self.lock.withLock { self.made } }
    var live: Int { self.lock.withLock { self.living } }
    var makeSession: @Sendable () throws -> any MeetingVideoEncoder.Session {
        {
            let isRefused = self.lock.withLock {
                self.made += 1
                guard self.refusals > 0 else { return false }
                self.refusals -= 1
                return true
            }
            if isRefused { throw MeetingVideoEncoder.Failure.cannotStart(-12908) }
            return try Session(self)
        }
    }

    func enlarge(to length: Int) { self.lock.withLock { self.length = length } }
    func leaveOut(_ count: Int) { self.lock.withLock { self.leftOut = count } }
    func answer(with status: OSStatus, isThrown: Bool = false) {
        self.lock.withLock {
            self.status = status
            self.isThrown = isThrown
        }
    }

    func refuseToStart(_ count: Int) { self.lock.withLock { self.refusals = count } }
    func hold() { self.lock.withLock { self.isHolding = true } }
    func answerOnlyWhenFinishing() { self.lock.withLock { self.isLate = true } }

    func holdFinish() -> XCTestExpectation {
        let isReached = XCTestExpectation(description: "the encoder hangs")
        self.lock.withLock { self.finish = (DispatchSemaphore(value: 0), isReached) }
        return isReached
    }

    private func waitWhileFinishIsHeld() {
        guard let finish = self.lock.withLock({ self.finish }) else { return }
        finish.isReached.fulfill()
        finish.holds.wait()
    }

    func releaseHeld() {
        let held = self.lock.withLock {
            self.finish?.holds.signal()
            self.finish = nil
            defer { self.held = []; self.isHolding = false }
            return self.held
        }
        held.forEach { $0.reply(noErr, nil) }
    }

    private func nextAnswer(_ picture: CVPixelBuffer, _ reply: @escaping Reply) -> Answer {
        self.lock.withLock {
            if self.isHolding {
                self.held.append((picture, reply))
                return .held
            }
            if self.leftOut > 0 {
                self.leftOut -= 1
                return .leftOut
            }
            guard self.status == noErr else { return self.isThrown ? .refused(self.status) : .failure(self.status) }
            return self.isLate ? .late : .frame
        }
    }
}

private nonisolated extension CMSampleBuffer {
    /// Too large for the memory after a few, which real pictures become only after minutes.
    func enlarged(to length: Int) -> CMSampleBuffer? {
        guard let format = self.formatDescription, var bytes = try? self.dataBuffer?.dataBytes() else { return nil }
        bytes.append(Data(count: max(0, length - bytes.count)))
        guard let block = try? CMBlockBuffer(length: bytes.count, flags: .assureMemoryNow), (try? bytes.withUnsafeBytes { try block.replaceDataBytes(with: $0) }) != nil else { return nil }
        return try? CMSampleBuffer(
            dataBuffer: block,
            formatDescription: format,
            numSamples: 1,
            sampleTimings: [.init(duration: .invalid, presentationTimeStamp: self.presentationTimeStamp, decodeTimeStamp: .invalid)],
            sampleSizes: [bytes.count]
        )
    }
}

private final nonisolated class VideoTestDisk: @unchecked Sendable {
    private let lock = NSLock()
    private var writes = 0
    private var reads = 0
    private var room: Int64? = 100_000_000_000
    private var isRefusing = false
    private var held: (writes: DispatchSemaphore, isReached: XCTestExpectation)?

    var count: Int { self.lock.withLock { self.writes } }
    var spaceReads: Int { self.lock.withLock { self.reads } }
    var free: Int64? {
        get { self.lock.withLock { self.room } }
        set { self.lock.withLock { self.room = newValue } }
    }

    var freeBytes: @Sendable (URL) -> Int64? {
        { _ in
            self.lock.withLock {
                self.reads += 1
                return self.room
            }
        }
    }

    var write: MeetingVideoFile.Write {
        { file, bytes, offset in
            let (isRefusing, held) = self.lock.withLock { () -> (Bool, (writes: DispatchSemaphore, isReached: XCTestExpectation)?) in
                defer { self.held = nil }
                self.writes += 1
                return (self.isRefusing, self.held)
            }
            if let held {
                held.isReached.fulfill()
                self.lock.withLock { self.released = held.writes }
                held.writes.wait()
            }
            guard !isRefusing else {
                errno = ENOSPC
                return -1
            }
            return pwrite(file, bytes.baseAddress, bytes.count, offset)
        }
    }

    private var released: DispatchSemaphore?

    func refuse(_ refuses: Bool) { self.lock.withLock { self.isRefusing = refuses } }

    /// The next write hangs. The later ones do not, so another file is not touched.
    func hold() -> XCTestExpectation {
        let isReached = XCTestExpectation(description: "a write hangs")
        self.lock.withLock { self.held = (DispatchSemaphore(value: 0), isReached) }
        return isReached
    }

    func release() {
        self.lock.withLock {
            self.held?.writes.signal()
            self.released?.signal()
            self.held = nil
            self.released = nil
        }
    }
}

private final nonisolated class VideoTestLines: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    var all: [String] { self.lock.withLock { self.stored } }
    func add(_ line: String) { self.lock.withLock { self.stored.append(line) } }

    static func ofTheVideo(_ test: XCTestCase) -> VideoTestLines {
        let lines = VideoTestLines()
        DebugLogger.setTestLogObserver { message, _, source, _ in if source == "MeetingVideo" { lines.add(message) } }
        test.addTeardownBlock { DebugLogger.setTestLogObserver(nil) }
        return lines
    }
}

@MainActor
private final class VideoTestSound: MeetingCaptureControlling, @unchecked Sendable {
    func preflightPermissions() async throws {}
    func start(
        session: MeetingSession,
        configuration: MeetingCaptureConfiguration,
        sessionDirectory: URL,
        eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
        liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?
    ) async throws -> MeetingCaptureStartResult { .init(tracks: [], firstPresentationTime: nil) }

    func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult { .init(tracks: [], stoppedAt: Date()) }
    func setMicrophoneManuallyMuted(_ muted: Bool, sessionID: MeetingSessionID) async throws {}
    func shutdownForTermination() async {}
}

@MainActor
private final class VideoTestProcessing: MeetingProcessingControlling {
    func process(
        session: MeetingSession,
        sessionDirectory: URL,
        progress: @escaping @MainActor (MeetingProcessingStage) -> Void
    ) async throws -> MeetingProcessingResult { throw NSError(domain: "MeetingProbe", code: 42) }
}

@MainActor
private final class VideoTestArbiter: MeetingAudioActivityArbitrating {
    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease { .init(id: UUID()) }
    func release(_ lease: MeetingAudioActivityLease) async {}
}
